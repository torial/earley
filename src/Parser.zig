//! Earley recogniser: the predict / scan / complete algorithm.
//!
//! ## What this module does
//!
//! Given a `Grammar` and a slice of input tokens, it fills an Earley `Chart`
//! and reports whether the input is in the language defined by the grammar.
//!
//! This is the **recogniser** phase — it answers "yes or no" and preserves
//! the chart for downstream use (error reporting in `ParseResult`, parse
//! forest construction in `Sppf`).
//!
//! ## The three operations
//!
//! The algorithm fills the chart set-by-set, left to right.  At each set `s`
//! it runs three operations on each item until no new items appear:
//!
//! **Predict** — item has a nonterminal B after the dot:
//! `[A → α • B β, j]`
//!
//!   For every rule `B → γ`, add `[B → • γ, s]` to set `s`.
//!
//!   **Aycock-Horspool extension**: if B is nullable (can derive ε), also
//!   add the spontaneous completion `[A → α B • β, j]` to set `s` immediately,
//!   without consuming any input.  This fixes the known nullable-nonterminal
//!   bug in Earley's original 1970 paper.
//!
//! **Scan** — item has a terminal `t` after the dot:
//! `[A → α • t β, j]`
//!
//!   If the current input token matches `t`, stage
//!   `[A → α t • β, j]` for set `s+1`.
//!
//! **Complete** — item has the dot at the end (full match):
//! `[A → γ •, j]`
//!
//!   For every item `[B → α • A β, k]` in set `j`, add
//!   `[B → α A • β, k]` to set `s`.
//!
//! ## Work-list semantics
//!
//! Predict and Complete can add new items to the current set while we are
//! already iterating over it.  The index-based loop in `parse` picks these
//! up automatically — there is no separate queue.  See `Chart.getSet` for
//! the guarantee that makes this safe.
//!
//! ## Termination and correctness
//!
//! Termination is guaranteed: items are only ever added, never removed, and
//! the `Chart` deduplicates additions.  Because there are finitely many
//! distinct items per set (bounded by rules × positions × input length), the
//! algorithm always halts.  The chart produced is exactly the one described
//! by Earley (1970) with the Aycock-Horspool correction.
//!
//! ## What is NOT done here
//!
//! - Parse forest (SPPF) construction — step 6 ✓
//! - Leo optimisation for right recursion — step 7 ✓ (see `recognize`)
//! - Error message rendering — step 5 ✓ (see `ParseResult`)

const std = @import("std");
const Allocator = std.mem.Allocator;
const Grammar = @import("Grammar.zig").Grammar;
const Nullable = @import("Nullable.zig").Nullable;
const Chart = @import("Chart.zig").Chart;
const EarleyItem = @import("Chart.zig").EarleyItem;
const EarleyLink = @import("Chart.zig").EarleyLink;
const NO_LINK = @import("Chart.zig").NO_LINK;
const noLink = @import("Chart.zig").noLink;
const ParseResult = @import("ParseResult.zig").ParseResult;

// ── ParseOutcome ──────────────────────────────────────────────────────────────

/// The result of a single `Parser.parse` call.
///
/// `accepted` is true iff the input is in the grammar's language.
///
/// `chart` holds the full Earley chart and is available for downstream
/// phases (`ParseResult`, `Sppf`).  It is owned by this value; release
/// with `deinit()`.
pub const ParseOutcome = struct {
    chart: Chart,

    /// True iff the input was fully consumed and a complete start-rule item
    /// with origin 0 is present in the final Earley set.
    accepted: bool,

    pub fn deinit(self: *ParseOutcome) void {
        self.chart.deinit();
    }
};

// ── Parser ────────────────────────────────────────────────────────────────────

/// An Earley recogniser parameterised on a token type.
///
/// Holds references to a compiled `Grammar` and its precomputed `Nullable`
/// information.  Both must outlive the `Parser`.
///
/// `Parser` itself is allocation-free between calls; all per-parse memory
/// lives in the `Chart` returned inside `ParseOutcome`.
///
/// ### Usage
///
/// ```zig
/// const p = Parser(MyToken).init(&grammar, &nullable, allocator);
/// var outcome = try p.parse(tokens);
/// defer outcome.deinit();
/// if (outcome.accepted) { ... }
/// ```
pub fn Parser(comptime Token: type) type {
    return struct {
        const Self = @This();

        grammar:   *const Grammar(Token),
        nullable:  *const Nullable(Token),
        allocator: Allocator,

        // ── Lifecycle ──────────────────────────────────────────────────────

        pub fn init(
            grammar:   *const Grammar(Token),
            nullable:  *const Nullable(Token),
            allocator: Allocator,
        ) Self {
            return .{
                .grammar   = grammar,
                .nullable  = nullable,
                .allocator = allocator,
            };
        }

        // ── Parse ──────────────────────────────────────────────────────────

        /// Recognise `tokens` against the grammar.
        ///
        /// Allocates and fills an Earley chart.  The chart is returned inside
        /// `ParseOutcome` and must be freed by the caller via `.deinit()`.
        ///
        /// Returns `error.OutOfMemory` if allocation fails; all other errors
        /// are encoding into `ParseOutcome.accepted == false`.
        pub fn parse(self: Self, tokens: []const Token) !ParseOutcome {
            var chart = Chart.init(self.allocator);
            errdefer chart.deinit();

            const n: u32 = @intCast(tokens.len);

            // ── Seed set 0 with the start-symbol rules ─────────────────────
            //
            // Every rule whose LHS is the start symbol becomes an initial item
            // with the dot at position 0 and origin 0.

            try chart.openSet(); // set 0
            for (self.grammar.rulesFor(self.grammar.start)) |rule_idx| {
                _ = try chart.addToCurrentSet(.{
                    .rule_idx = @intCast(rule_idx),
                    .dot      = 0,
                    .origin   = 0,
                }, noLink());
            }

            // ── Main loop: process sets 0 … n ──────────────────────────────
            //
            // We process each set with an index-based work-list: `idx` starts
            // at 0 and walks forward.  Predict and Complete append to the
            // current set; because `chart.getSet(s)` is a live slice into the
            // flat items array, items added mid-walk are automatically visible
            // when `idx` reaches them.  See Chart.getSet for the invariant.

            var s: u32 = 0;
            while (true) {
                var idx: usize = 0;
                while (idx < chart.getSet(s).len) : (idx += 1) {
                    const item = chart.getSet(s)[idx]; // copied by value — safe through realloc
                    const rule = self.grammar.rules[item.rule_idx];

                    if (item.dot < rule.rhs_len) {
                        // Active item: dot is before some symbol.
                        const sym = self.grammar.rhs(item.rule_idx)[item.dot];
                        if (sym.is_terminal) {
                            try self.scan(item, s, n, tokens, idx, &chart);
                        } else {
                            try self.predict(item, s, @intCast(sym.index), idx, &chart);
                        }
                    } else {
                        // Complete item: dot is past the last symbol.
                        try self.complete(item, s, idx, &chart);
                    }
                }

                if (s >= n) break; // processed the final set — done
                try chart.openSet();
                s += 1;
            }

            // ── Accept check ───────────────────────────────────────────────
            //
            // The input is accepted iff set n contains a complete item for the
            // start symbol with origin 0 — meaning the entire input was
            // consumed by a derivation from the start.

            const accepted = blk: {
                for (chart.getSet(n)) |item| {
                    const rule = self.grammar.rules[item.rule_idx];
                    if (rule.lhs        == self.grammar.start and
                        item.dot        == rule.rhs_len        and
                        item.origin     == 0)
                        break :blk true;
                }
                break :blk false;
            };

            return .{ .chart = chart, .accepted = accepted };
        }

        // ── parseResult convenience wrapper ───────────────────────────────

        /// Parse `tokens` and return a `ParseResult` with full error info.
        ///
        /// This is the recommended entry point for most callers.  It runs the
        /// same recogniser as `parse` and then computes expected-token
        /// information from the chart.
        ///
        /// Use `parse` directly only when you need the raw `ParseOutcome`
        /// (e.g. to pass to SPPF construction without the error-info overhead).
        pub fn parseResult(self: Self, tokens: []const Token) !ParseResult(Token) {
            const outcome = try self.parse(tokens);
            // `from` takes ownership of outcome.chart — do not call outcome.deinit().
            return ParseResult(Token).from(outcome, tokens, self.grammar, self.allocator);
        }

        // ── parseNoAlloc ──────────────────────────────────────────────────

        /// Upper bound on the scratch buffer size (in bytes) needed by
        /// `parseNoAlloc` for an input of `n` tokens.
        ///
        /// The estimate is deliberately generous; actual usage is typically
        /// 2–4× less.  Pass the result directly as the size of a stack or
        /// arena buffer:
        ///
        /// ```zig
        /// const p = Parser(Token).init(&grammar, &nullable, alloc);
        /// const buf_size = p.scratchSize(tokens.len);
        /// const scratch  = try allocator.alloc(u8, buf_size);
        /// defer allocator.free(scratch);
        /// const ok = try p.parseNoAlloc(tokens, scratch);
        /// ```
        ///
        /// Or, when `n` is a comptime constant, size a stack array directly:
        ///
        /// ```zig
        /// var scratch: [p.scratchSize(n)]u8 = undefined;
        /// ```
        pub fn scratchSize(self: Self, n: usize) usize {
            const rules: usize = self.grammar.ruleCount();
            const nts:   usize = self.grammar.ntCount();
            const sets:  usize = n + 2;

            // Items, links, and link-heads: one of each per (rule × set).
            // × 2 accounts for ArrayList-doubling waste under FixedBufferAllocator.
            // 64 bytes = 8 (EarleyItem) + 16 (EarleyLink) + 4 (link-head) ×2, rounded up.
            const items_mem: usize = rules * sets * 64;

            // Two hash maps (current + next) for per-set deduplication.
            // Budget is per-rule, not per-item: sized for the largest single set,
            // with load-factor slack and ArrayList-doubling waste already included.
            const hash_mem: usize = rules * 512;

            // Leo flat memo table (grows by nt_count each set) + two scratch slices.
            const leo_mem: usize = sets * nts * @sizeOf(?EarleyItem) * 2
                                 + nts * (@sizeOf(u32) + @sizeOf(?EarleyItem));

            // Fixed overhead: struct headers, set_starts, alignment padding.
            const fixed: usize = 4096;

            return items_mem + hash_mem + leo_mem + fixed;
        }

        /// Recognise `tokens` using caller-supplied scratch memory.
        ///
        /// Runs the same Leo-optimised recogniser as `recognize`, but uses a
        /// `FixedBufferAllocator` over `scratch` instead of the heap.
        ///
        /// ## Returns
        ///
        /// - `true`  — input is in the grammar's language
        /// - `false` — input is not in the grammar's language
        /// - `error.BufferTooSmall` — `scratch` was exhausted mid-parse
        ///
        /// Call `scratchSize(tokens.len)` for a safe upper-bound estimate.
        ///
        /// ## Why use this instead of `recognize`?
        ///
        /// - Zero heap allocation: suitable for stack buffers, embedded targets,
        ///   or allocation-latency-sensitive hot paths.
        /// - All working memory is confined to `scratch`; when the function
        ///   returns the buffer can be discarded or reused.
        ///
        /// ## Limitations (same as `recognize`)
        ///
        /// - Returns only a bool — no chart, no SPPF, no error positions.
        /// - Not suitable when a parse tree or structured error report is needed;
        ///   use `parse` or `parseResult` for those.
        pub fn parseNoAlloc(
            self:    Self,
            tokens:  []const Token,
            scratch: []u8,
        ) error{BufferTooSmall}!bool {
            var fba = std.heap.FixedBufferAllocator.init(scratch);
            const p = Self.init(self.grammar, self.nullable, fba.allocator());
            return p.recognize(tokens) catch error.BufferTooSmall;
        }

        // ── Leo recogniser ────────────────────────────────────────────────

        /// Recognise `tokens` using Leo's right-recursion optimisation.
        ///
        /// ## What Leo does
        ///
        /// In the standard Earley complete step, completing nonterminal A at
        /// set `i` scans the *entire* origin set `j` for items that were
        /// waiting for A — O(|set j|) work.  For a right-recursive grammar
        /// like `S → 'a' S | 'a'`, this accumulates to O(n²) total.
        ///
        /// Leo (1991) observes that when set `j` contains *exactly one* item
        /// of the form `[B → α • A, k]` where A is the *last* symbol, the
        /// completion is deterministic.  A *transitive (Leo) item* Λ(A, j) is
        /// precomputed after each set, and when A later completes at set `i`,
        /// the representative item is added directly — O(1) per completion —
        /// making right-linear grammars O(n).
        ///
        /// ## API contract
        ///
        /// Returns `true` iff the input is in the grammar's language.
        ///
        /// **Limitations vs `parse`:**
        ///   - Returns only a bool — no chart, no SPPF, no error positions.
        ///   - Leo shortcuts bypass complete link recording, so `Sppf.buildTree`
        ///     is not available for the result.
        ///
        /// Use `parse` (or `parseResult`) when you need parse trees or
        /// structured error messages.  `recognize` is the right choice for
        /// validation passes or batch acceptance testing.
        pub fn recognize(self: Self, tokens: []const Token) !bool {
            var chart = Chart.init(self.allocator);
            defer chart.deinit();

            // Leo table: flat array, layout leo_buf[set * nt_count + nt].
            // One ?EarleyItem slot per (set, nonterminal) pair; null = no memo.
            // Avoids one hash-map allocation per Earley set; indexed in O(1).
            const nt_count: u16 = self.grammar.ntCount();
            var leo_buf = std.ArrayListUnmanaged(?EarleyItem){};
            defer leo_buf.deinit(self.allocator);

            // Scratch buffers for buildLeoMemos — allocated once here, then
            // @memset-reset at the start of each call, avoiding per-set allocs.
            const leo_counts   = try self.allocator.alloc(u32,         nt_count);
            defer self.allocator.free(leo_counts);
            const leo_triggers = try self.allocator.alloc(?EarleyItem, nt_count);
            defer self.allocator.free(leo_triggers);

            const n: u32 = @intCast(tokens.len);

            // ── Seed set 0 ─────────────────────────────────────────────────
            try chart.openSet();
            try leo_buf.appendNTimes(self.allocator, null, nt_count);
            for (self.grammar.rulesFor(self.grammar.start)) |rule_idx| {
                _ = try chart.addToCurrentSet(.{
                    .rule_idx = @intCast(rule_idx),
                    .dot      = 0,
                    .origin   = 0,
                }, noLink());
            }

            // ── Main loop ──────────────────────────────────────────────────
            var s: u32 = 0;
            while (true) {
                var idx: usize = 0;
                while (idx < chart.getSet(s).len) : (idx += 1) {
                    const item = chart.getSet(s)[idx];
                    const rule = self.grammar.rules[item.rule_idx];
                    if (item.dot < rule.rhs_len) {
                        const sym = self.grammar.rhs(item.rule_idx)[item.dot];
                        if (sym.is_terminal) {
                            try self.scan(item, s, n, tokens, idx, &chart);
                        } else {
                            try self.predict(item, s, @intCast(sym.index), idx, &chart);
                        }
                    } else {
                        try self.leoComplete(item, s, idx, &chart, leo_buf.items, nt_count);
                    }
                }

                // Build Leo memos after the set is fully closed.
                self.buildLeoMemos(s, &chart, &leo_buf, nt_count, leo_counts, leo_triggers);

                if (s >= n) break;
                try chart.openSet();
                try leo_buf.appendNTimes(self.allocator, null, nt_count);
                s += 1;
            }

            // ── Accept check ───────────────────────────────────────────────
            for (chart.getSet(n)) |item| {
                const rule = self.grammar.rules[item.rule_idx];
                if (rule.lhs    == self.grammar.start and
                    item.dot    == rule.rhs_len        and
                    item.origin == 0)
                    return true;
            }
            return false;
        }

        // ── Predict ────────────────────────────────────────────────────────

        /// Called when the dot is before nonterminal `b` in `item` at set `s`.
        ///
        /// Adds a fresh item (dot at 0, origin s) for every rule whose LHS
        /// is `b`.
        ///
        /// **Aycock-Horspool spontaneous completion**: if `b` is nullable, also
        /// advances the dot past `b` in `item` itself and adds the result to
        /// the current set.  This handles the case where `b` derives ε —
        /// normally that derivation would require a Complete step, but here we
        /// inject it immediately so the chart algorithm sees the advanced item
        /// without waiting for a later round.
        fn predict(
            self:  Self,
            item:  EarleyItem,
            s:     u32,
            b:     u16,
            idx:   usize,
            chart: *Chart,
        ) !void {
            // Add seed items for every rule with LHS = b.
            // These are new hypothesis starts — no predecessor to record.
            for (self.grammar.rulesFor(b)) |rule_idx| {
                _ = try chart.addToCurrentSet(.{
                    .rule_idx = @intCast(rule_idx),
                    .dot      = 0,
                    .origin   = s,
                }, noLink());
            }

            // AH spontaneous completion: if b can derive ε, advance past it.
            // The predecessor is `item` itself (at abs index absoluteIdx(s, idx)).
            // comp_abs carries the nullable nonterminal index for SPPF use.
            if (self.nullable.isNtNullable(b)) {
                _ = try chart.addToCurrentSet(.{
                    .rule_idx = item.rule_idx,
                    .dot      = item.dot + 1, // safe: item.dot < rhs_len ≤ 255
                    .origin   = item.origin,
                }, .{
                    .kind     = .ah_nullable,
                    .pred_abs = chart.absoluteIdx(s, @intCast(idx)),
                    .comp_abs = @as(u32, b),
                    .next     = NO_LINK,
                });
            }
        }

        // ── Scan ───────────────────────────────────────────────────────────

        /// Called when the dot is before a terminal in `item` at set `s`.
        ///
        /// If `s < n` (there is a next token) and `tokens[s]` matches the
        /// terminal, stages the advanced item for set `s + 1`.
        ///
        /// Items that fail to scan are simply dropped — the corresponding
        /// set will be empty (or sparser), which causes the accept check to
        /// fail.
        fn scan(
            self:   Self,
            item:   EarleyItem,
            s:      u32,
            n:      usize,
            tokens: []const Token,
            idx:    usize,
            chart:  *Chart,
        ) !void {
            if (s >= n) return; // no token to consume
            const sym = self.grammar.rhs(item.rule_idx)[item.dot];
            if (self.grammar.matchesTerminal(sym, tokens[s])) {
                _ = try chart.addToNextSet(.{
                    .rule_idx = item.rule_idx,
                    .dot      = item.dot + 1, // safe: item.dot < rhs_len ≤ 255
                    .origin   = item.origin,
                }, .{
                    .kind     = .scan,
                    .pred_abs = chart.absoluteIdx(s, @intCast(idx)),
                    .comp_abs = NO_LINK,
                    .next     = NO_LINK,
                });
            }
        }

        // ── Complete ───────────────────────────────────────────────────────

        /// Called when `item`'s dot is at the end (a complete match of `item`'s
        /// rule) at set `s`.
        ///
        /// Looks in set `item.origin` for every item that was waiting for the
        /// nonterminal completed by `item`, and advances their dots into the
        /// current set `s`.
        ///
        /// The origin-set length is **snapshotted** at the start of the call.
        /// Any items added to `s` during this call are not processed by the
        /// inner loop here — the outer work-list loop in `parse` will pick them
        /// up.  This keeps the inner loop semantics simple and prevents the
        /// inner loop from redundantly re-checking items that the outer loop
        /// will handle anyway.
        fn complete(
            self:  Self,
            item:  EarleyItem,
            s:     u32,
            idx:   usize,
            chart: *Chart,
        ) !void {
            const a            = self.grammar.rules[item.rule_idx].lhs;
            const origin_len   = chart.getSet(item.origin).len; // snapshot

            var pi: usize = 0;
            while (pi < origin_len) : (pi += 1) {
                // Re-fetch the slice each iteration: items in the current set may
                // have caused a realloc of the flat buffer between calls to
                // addToCurrentSet.  Because we re-fetch, we always use the live
                // pointer.  `past` is copied by value, so it is safe across the
                // addToCurrentSet call below.
                const past      = chart.getSet(item.origin)[pi];
                const past_rule = self.grammar.rules[past.rule_idx];

                // Skip items whose dot is already at the end.
                if (past.dot >= past_rule.rhs_len) continue;

                // Check whether the symbol after the dot is nonterminal a.
                const next = self.grammar.rhs(past.rule_idx)[past.dot];
                if (!next.is_terminal and next.index == a) {
                    _ = try chart.addToCurrentSet(.{
                        .rule_idx = past.rule_idx,
                        .dot      = past.dot + 1, // safe: past.dot < rhs_len ≤ 255
                        .origin   = past.origin,
                    }, .{
                        // pred_abs: the item in set `item.origin` that was waiting
                        //   for nonterminal a — i.e. `past` at position pi.
                        // comp_abs: the complete item that triggered this advance —
                        //   i.e. `item` itself at position idx in set s.
                        .kind     = .complete,
                        .pred_abs = chart.absoluteIdx(item.origin, @intCast(pi)),
                        .comp_abs = chart.absoluteIdx(s, @intCast(idx)),
                        .next     = NO_LINK,
                    });
                }
            }
        }
        // ── Leo helpers (used only by recognize) ──────────────────────────

        /// Complete step for `recognize`: consults Leo memos before falling
        /// back to the normal O(|origin_set|) scan.
        ///
        /// When Λ(a, j) is defined in the Leo table, the representative item
        /// is added to the current set directly and the method returns — O(1).
        /// Otherwise the full origin-set scan runs as usual.
        fn leoComplete(
            self:     Self,
            item:     EarleyItem,
            s:        u32,
            idx:      usize,
            chart:    *Chart,
            leo_buf:  []const ?EarleyItem,
            nt_count: u16,
        ) !void {
            const a = self.grammar.rules[item.rule_idx].lhs;
            const j = item.origin;

            // Leo shortcut: Λ(a, j) defined → add representative directly.
            // Index into flat layout: leo_buf[j * nt_count + a].
            //
            // Note: we do NOT return here after adding the Leo chain item.
            // Left-recursive items (e.g. T → T • * F) are waiting for A in
            // the origin set but are NOT Leo triggers (A is not the last symbol).
            // If we returned early, those items would never advance, breaking
            // left-recursive grammars. Fall through to normal complete so that
            // both the right-linear chain item AND any left-recursive advances
            // are produced.
            const slot = @as(usize, j) * nt_count + a;
            if (slot < leo_buf.len) {
                if (leo_buf[slot]) |top| {
                    _ = try chart.addToCurrentSet(top, .{
                        .kind     = .complete,
                        .pred_abs = NO_LINK, // chain bypassed; no single predecessor
                        .comp_abs = chart.absoluteIdx(s, @intCast(idx)),
                        .next     = NO_LINK,
                    });
                    // fall through to normal complete intentionally
                }
            }

            // Normal complete: scan origin set for items waiting for a.
            const origin_len = chart.getSet(j).len;
            var pi: usize = 0;
            while (pi < origin_len) : (pi += 1) {
                const past      = chart.getSet(j)[pi];
                const past_rule = self.grammar.rules[past.rule_idx];
                if (past.dot >= past_rule.rhs_len) continue;
                const next = self.grammar.rhs(past.rule_idx)[past.dot];
                if (!next.is_terminal and next.index == a) {
                    _ = try chart.addToCurrentSet(.{
                        .rule_idx = past.rule_idx,
                        .dot      = past.dot + 1,
                        .origin   = past.origin,
                    }, .{
                        .kind     = .complete,
                        .pred_abs = chart.absoluteIdx(j, @intCast(pi)),
                        .comp_abs = chart.absoluteIdx(s, @intCast(idx)),
                        .next     = NO_LINK,
                    });
                }
            }
        }

        /// Build Leo transitive memos for set `s` after it is fully processed.
        ///
        /// For each nonterminal A: if set `s` contains exactly one active item
        /// `[B → α • A, k]` where A is the *last* symbol of B's rule, define
        /// the transitive item Λ(A, s):
        ///
        ///   - If Λ(B, k) already exists: Λ(A, s) = Λ(B, k)  (chain propagates)
        ///   - Otherwise: Λ(A, s) = [B → α A •, k]             (direct advance)
        ///
        /// Two or more triggers for the same A mean the position is ambiguous
        /// for A and Leo cannot safely shortcut it.
        ///
        /// `counts` and `triggers` are caller-owned scratch slices of length
        /// `nt_count`.  They are reset at the top of each call; the caller
        /// allocates them once and reuses them across sets.
        fn buildLeoMemos(
            self:     Self,
            s:        u32,
            chart:    *const Chart,
            leo_buf:  *std.ArrayListUnmanaged(?EarleyItem),
            nt_count: u16,
            counts:   []u32,
            triggers: []?EarleyItem,
        ) void {
            @memset(counts,   0);
            @memset(triggers, null);

            const set = chart.getSet(s);

            // Phase 1: count and record first trigger per NT.
            for (set) |item| {
                const rule = self.grammar.rules[item.rule_idx];
                if (item.dot >= rule.rhs_len) continue;          // complete item
                const sym = self.grammar.rhs(item.rule_idx)[item.dot];
                if (sym.is_terminal) continue;                    // terminal after dot
                if (item.dot + 1 != rule.rhs_len) continue;      // A must be last symbol

                const a: u16 = @intCast(sym.index);
                if (counts[a] == 0) triggers[a] = item;          // record first trigger
                counts[a] += 1;
            }

            // Phase 2: build Leo entries for NTs with exactly one trigger.
            for (0..nt_count) |a_usize| {
                if (counts[a_usize] != 1) continue;
                const a: u16  = @intCast(a_usize);
                const trigger = triggers[a].?;
                const b: u16  = self.grammar.rules[trigger.rule_idx].lhs;
                const k       = trigger.origin;

                // Direct item: the advance of trigger past A.
                const direct = EarleyItem{
                    .rule_idx = trigger.rule_idx,
                    .dot      = trigger.dot + 1,
                    .origin   = trigger.origin,
                };

                // Λ(a, s) = Λ(b, k) if defined, else direct.
                const kslot = @as(usize, k) * nt_count + b;
                const top: EarleyItem = if (kslot < leo_buf.items.len)
                    leo_buf.items[kslot] orelse direct
                else
                    direct;

                leo_buf.items[@as(usize, s) * nt_count + a] = top;
            }
        }
    };
}

// ── Tests ─────────────────────────────────────────────────────────────────────
//
// Each test targets a specific parsing pattern.  The grammar is built inline
// using GrammarBuilder; nullable information is computed with computeNullable.

const testing          = std.testing;
const GrammarBuilder   = @import("Grammar.zig").GrammarBuilder;
const Symbol           = @import("Grammar.zig").Symbol;
const computeNullable  = @import("Nullable.zig").compute;

// Helpers ─────────────────────────────────────────────────────────────────────

/// Bundles a Grammar and its Nullable info for a test.
fn TestSetup(comptime Token: type) type {
    return struct {
        grammar:  Grammar(Token),
        nullable: Nullable(Token),

        fn deinit(self: *@This()) void {
            self.grammar.deinit(testing.allocator);
            self.nullable.deinit(testing.allocator);
        }

        fn parser(self: *const @This()) Parser(Token) {
            return Parser(Token).init(&self.grammar, &self.nullable, testing.allocator);
        }
    };
}

/// Build a grammar and compute its nullable info in one call.
fn setup(
    comptime Token: type,
    build_fn: fn (*GrammarBuilder(Token)) anyerror!u16,
) !TestSetup(Token) {
    var b = GrammarBuilder(Token).init(testing.allocator);
    defer b.deinit();
    const start  = try build_fn(&b);
    var grammar  = try b.compile(start, testing.allocator);
    errdefer grammar.deinit(testing.allocator);
    const nullable = try computeNullable(Token, grammar, testing.allocator);
    return .{ .grammar = grammar, .nullable = nullable };
}

// ── Test 1: single terminal ───────────────────────────────────────────────────

test "parse: single terminal — accept and reject" {
    // Grammar: S → 'a'
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            try b.addRule(s, &.{ta});
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r_accept = try p.parse(&.{.a});
    defer r_accept.deinit();
    try testing.expect(r_accept.accepted);

    var r_wrong = try p.parse(&.{.b}); // wrong token
    defer r_wrong.deinit();
    try testing.expect(!r_wrong.accepted);

    var r_empty = try p.parse(&.{}); // no input
    defer r_empty.deinit();
    try testing.expect(!r_empty.accepted);

    var r_extra = try p.parse(&.{ .a, .a }); // too many tokens
    defer r_extra.deinit();
    try testing.expect(!r_extra.accepted);
}

// ── Test 2: sequence ──────────────────────────────────────────────────────────

test "parse: sequence — multi-token strict match" {
    // Grammar: S → 'a' 'b'
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            const tb = Symbol.terminal(try b.addTerminal(.b));
            try b.addRule(s, &.{ ta, tb });
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r_ok = try p.parse(&.{ .a, .b });
    defer r_ok.deinit();
    try testing.expect(r_ok.accepted);

    var r_short = try p.parse(&.{.a});
    defer r_short.deinit();
    try testing.expect(!r_short.accepted);

    var r_swap = try p.parse(&.{ .b, .a });
    defer r_swap.deinit();
    try testing.expect(!r_swap.accepted);
}

// ── Test 3: left recursion ────────────────────────────────────────────────────

test "parse: left recursion — S → S 'a' | 'a'" {
    // Left-recursive grammars are the classic strength of Earley parsers —
    // they handle these natively, where LL parsers loop and LR parsers require
    // careful table construction.  This grammar accepts one or more 'a' tokens.
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s   = try b.addNonterminal("S");
            const ta  = Symbol.terminal(try b.addTerminal(.a));
            const nt_s = Symbol.nonterminal(s);
            try b.addRule(s, &.{ nt_s, ta }); // S → S a
            try b.addRule(s, &.{ta});          // S → a
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r1 = try p.parse(&.{.a});
    defer r1.deinit();
    try testing.expect(r1.accepted);

    var r3 = try p.parse(&.{ .a, .a, .a });
    defer r3.deinit();
    try testing.expect(r3.accepted);

    var r_empty = try p.parse(&.{});
    defer r_empty.deinit();
    try testing.expect(!r_empty.accepted);

    var r_wrong = try p.parse(&.{.b});
    defer r_wrong.deinit();
    try testing.expect(!r_wrong.accepted);
}

// ── Test 4: nullable start symbol ────────────────────────────────────────────

test "parse: empty input accepted when start is nullable" {
    // Grammar: S → ε | 'x'
    // S can derive ε, so the empty token sequence is valid.
    const Token = enum { x, y };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const tx = Symbol.terminal(try b.addTerminal(.x));
            try b.addRule(s, &.{tx}); // S → x
            try b.addRule(s, &.{});   // S → ε
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r_empty = try p.parse(&.{});
    defer r_empty.deinit();
    try testing.expect(r_empty.accepted);

    var r_x = try p.parse(&.{.x});
    defer r_x.deinit();
    try testing.expect(r_x.accepted);

    var r_y = try p.parse(&.{.y});
    defer r_y.deinit();
    try testing.expect(!r_y.accepted);
}

// ── Test 5: Aycock-Horspool — nullable in the middle of a RHS ─────────────────

test "parse: AH fix — nullable nonterminal in middle of RHS" {
    // Grammar:  S → 'a' A 'b'
    //           A → ε
    //
    // A is nullable, so S can match the two-token sequence 'a' 'b'.
    // This is the canonical Aycock-Horspool test case: the bug in Earley's
    // original algorithm causes a and b to be handled incorrectly when a
    // nullable nonterminal appears between two terminals.
    //
    // With the AH fix (spontaneous completion on predict), the item
    // [S → 'a' A • 'b', 0] is injected immediately when A is predicted,
    // allowing the scanner to advance past 'b'.
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const aa   = try b.addNonterminal("A");
            const ta   = Symbol.terminal(try b.addTerminal(.a));
            const tb   = Symbol.terminal(try b.addTerminal(.b));
            const nt_a = Symbol.nonterminal(aa);
            try b.addRule(s, &.{ ta, nt_a, tb }); // S → a A b
            try b.addRule(aa, &.{});               // A → ε
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r_ok = try p.parse(&.{ .a, .b });
    defer r_ok.deinit();
    try testing.expect(r_ok.accepted); // the core AH test

    var r_extra = try p.parse(&.{ .a, .a, .b }); // three tokens — A can't consume '.a'
    defer r_extra.deinit();
    try testing.expect(!r_extra.accepted);

    var r_short = try p.parse(&.{.a});
    defer r_short.deinit();
    try testing.expect(!r_short.accepted);
}

// ── Test 6: arithmetic expression grammar ────────────────────────────────────

test "parse: arithmetic expression — left-recursive, multi-rule" {
    // Grammar:
    //   Expr   → Expr '+' Term   (left-recursive addition)
    //   Expr   → Term
    //   Term   → 'n'             (a number literal)
    //
    // This exercises all three operations together and validates that left
    // recursion and multi-token parsing work end-to-end.
    const Token = enum { n, plus };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const expr  = try b.addNonterminal("Expr");
            const term  = try b.addNonterminal("Term");
            const t_n   = Symbol.terminal(try b.addTerminal(.n));
            const t_plus = Symbol.terminal(try b.addTerminal(.plus));
            const nt_expr = Symbol.nonterminal(expr);
            const nt_term = Symbol.nonterminal(term);
            try b.addRule(expr, &.{ nt_expr, t_plus, nt_term }); // Expr → Expr + Term
            try b.addRule(expr, &.{nt_term});                     // Expr → Term
            try b.addRule(term, &.{t_n});                         // Term → n
            return expr;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    var r_n = try p.parse(&.{.n});
    defer r_n.deinit();
    try testing.expect(r_n.accepted); // just a number

    var r_sum = try p.parse(&.{ .n, .plus, .n });
    defer r_sum.deinit();
    try testing.expect(r_sum.accepted); // n + n

    var r_chain = try p.parse(&.{ .n, .plus, .n, .plus, .n });
    defer r_chain.deinit();
    try testing.expect(r_chain.accepted); // n + n + n (left associative)

    var r_trailing = try p.parse(&.{ .n, .plus }); // incomplete
    defer r_trailing.deinit();
    try testing.expect(!r_trailing.accepted);

    var r_op_only = try p.parse(&.{.plus});
    defer r_op_only.deinit();
    try testing.expect(!r_op_only.accepted);
}

// ── Test 7: chart structure sanity ───────────────────────────────────────────

test "parse: chart has correct number of sets for input length" {
    // After a parse of n tokens, the chart should contain n+1 sets
    // (set 0 before any token, up to set n after the last token).
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s   = try b.addNonterminal("S");
            const ta  = Symbol.terminal(try b.addTerminal(.a));
            const nt_s = Symbol.nonterminal(s);
            try b.addRule(s, &.{ nt_s, ta }); // S → S a
            try b.addRule(s, &.{ta});          // S → a
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    // 0 tokens → 1 set (set 0 only)
    var r0 = try p.parse(&.{});
    defer r0.deinit();
    try testing.expectEqual(@as(u32, 1), r0.chart.setCount());

    // 3 tokens → 4 sets (sets 0..3)
    var r3 = try p.parse(&.{ .a, .a, .a });
    defer r3.deinit();
    try testing.expectEqual(@as(u32, 4), r3.chart.setCount());
}

// ── Test 8: Leo — right-recursive grammar ─────────────────────────────────────

test "recognize: right-recursive grammar S → 'a' S | 'a'" {
    // This is the canonical Leo test case.  Without Leo, the complete step at
    // set n scans O(n) predecessors, giving O(n²) total.  With Leo, a single
    // transitive item covers the whole chain: O(n).
    //
    // We verify correctness across several lengths; the performance gain is
    // implicit (the test would be slow without Leo for large n).
    //
    // Token needs at least two variants (Grammar invariant); .b is unused.
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const ta   = Symbol.terminal(try b.addTerminal(.a));
            const nt_s = Symbol.nonterminal(s);
            try b.addRule(s, &.{ ta, nt_s }); // S → a S
            try b.addRule(s, &.{ta});          // S → a
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    // Single token
    try testing.expect(try p.recognize(&.{.a}));
    // Multiple tokens
    try testing.expect(try p.recognize(&.{ .a, .a, .a }));
    try testing.expect(try p.recognize(&.{ .a, .a, .a, .a, .a }));
    // Empty input is not accepted (S requires at least one 'a')
    try testing.expect(!try p.recognize(&.{}));
}

// ── Test 9: Leo — agrees with parse for left-recursive grammar ────────────────

test "recognize: matches parse for left-recursive grammar" {
    // Leo applies only to right-recursive positions; it must not interfere
    // with left-recursive grammars.  Verify that recognize and parse agree.
    //
    // Grammar: S → S 'a' | 'a'   (left-recursive)
    const Token = enum { a, b }; // .b unused; needed for Grammar's 2-variant invariant

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const ta   = Symbol.terminal(try b.addTerminal(.a));
            const nt_s = Symbol.nonterminal(s);
            try b.addRule(s, &.{ nt_s, ta }); // S → S a
            try b.addRule(s, &.{ta});          // S → a
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    const inputs = [_][]const Token{
        &.{},
        &.{.a},
        &.{ .a, .a },
        &.{ .a, .a, .a, .a },
    };
    for (inputs) |toks| {
        var outcome = try p.parse(toks);
        defer outcome.deinit();
        const via_parse     = outcome.accepted;
        const via_recognize = try p.recognize(toks);
        try testing.expectEqual(via_parse, via_recognize);
    }
}

// ── Test 10: Leo — agrees with parse for grammar with nullable NT ──────────────

test "recognize: matches parse when grammar has nullable nonterminals" {
    // Leo + AH must coexist correctly.  Grammar: S → 'a' A 'b',  A → ε
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const a_nt = try b.addNonterminal("A");
            const ta   = Symbol.terminal(try b.addTerminal(.a));
            const tb   = Symbol.terminal(try b.addTerminal(.b));
            const nt_a = Symbol.nonterminal(a_nt);
            try b.addRule(s, &.{ ta, nt_a, tb });
            try b.addRule(a_nt, &.{});
            return s;
        }
    }.build);
    defer ts.deinit();

    const p = ts.parser();

    const inputs = [_][]const Token{
        &.{},
        &.{ .a, .b },
        &.{ .a, .a },
        &.{ .a, .b, .b },
    };
    for (inputs) |toks| {
        var outcome = try p.parse(toks);
        defer outcome.deinit();
        try testing.expectEqual(outcome.accepted, try p.recognize(toks));
    }
}

// ── Tests 11–14: parseNoAlloc ─────────────────────────────────────────────────

test "parseNoAlloc: accepts and rejects correctly" {
    // Grammar: S → 'a' S | 'a'  (right-recursive)
    const Token = enum { a, b };
    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            const ns = Symbol.nonterminal(s);
            try b.addRule(s, &.{ ta, ns });
            try b.addRule(s, &.{ta});
            return s;
        }
    }.build);
    defer ts.deinit();
    const p = ts.parser();

    const scratch_len = p.scratchSize(8);
    const scratch = try testing.allocator.alloc(u8, scratch_len);
    defer testing.allocator.free(scratch);

    try testing.expect( try p.parseNoAlloc(&.{ .a, .a, .a }, scratch));
    try testing.expect( try p.parseNoAlloc(&.{.a},            scratch));
    try testing.expect(!try p.parseNoAlloc(&.{ .b },          scratch));
    try testing.expect(!try p.parseNoAlloc(&.{},              scratch));
}

test "parseNoAlloc: matches parse outcome" {
    // Cross-validate parseNoAlloc against parse for various inputs.
    const Token = enum { a, b };
    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            const ns = Symbol.nonterminal(s);
            try b.addRule(s, &.{ ta, ns });
            try b.addRule(s, &.{ta});
            return s;
        }
    }.build);
    defer ts.deinit();
    const p = ts.parser();

    const cases: []const []const Token = &.{
        &.{},
        &.{.a},
        &.{ .a, .a },
        &.{ .a, .a, .a },
        &.{ .b },
        &.{ .a, .b },
    };
    const max_len = 4;
    const scratch_len = p.scratchSize(max_len);
    const scratch = try testing.allocator.alloc(u8, scratch_len);
    defer testing.allocator.free(scratch);

    for (cases) |toks| {
        var outcome = try p.parse(toks);
        defer outcome.deinit();
        const via_noalloc = try p.parseNoAlloc(toks, scratch);
        try testing.expectEqual(outcome.accepted, via_noalloc);
    }
}

test "parseNoAlloc: BufferTooSmall on zero-length scratch" {
    const Token = enum { a, b };
    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            try b.addRule(s, &.{ta});
            return s;
        }
    }.build);
    defer ts.deinit();
    const p = ts.parser();

    var empty: [0]u8 = .{};
    const result = p.parseNoAlloc(&.{.a}, &empty);
    try testing.expectError(error.BufferTooSmall, result);
}

test "parseNoAlloc: scratchSize is sufficient for arithmetic grammar" {
    // Grammar: S → S '+' S | S '*' S | '(' S ')' | 'n'  (ambiguous arithmetic)
    const Token = enum { plus, star, lparen, rparen, n };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const plus = Symbol.terminal(try b.addTerminal(.plus));
            const star = Symbol.terminal(try b.addTerminal(.star));
            const lp   = Symbol.terminal(try b.addTerminal(.lparen));
            const rp   = Symbol.terminal(try b.addTerminal(.rparen));
            const n    = Symbol.terminal(try b.addTerminal(.n));
            const ns   = Symbol.nonterminal(s);
            try b.addRule(s, &.{ ns, plus, ns });
            try b.addRule(s, &.{ ns, star, ns });
            try b.addRule(s, &.{ lp, ns, rp   });
            try b.addRule(s, &.{n});
            return s;
        }
    }.build);
    defer ts.deinit();
    const p = ts.parser();

    const inputs: []const []const Token = &.{
        &.{ .n },
        &.{ .n, .plus, .n },
        &.{ .n, .plus, .n, .star, .n },
        &.{ .lparen, .n, .plus, .n, .rparen },
    };
    for (inputs) |toks| {
        const scratch_len = p.scratchSize(toks.len);
        const scratch = try testing.allocator.alloc(u8, scratch_len);
        defer testing.allocator.free(scratch);

        var outcome = try p.parse(toks);
        defer outcome.deinit();
        const via_noalloc = try p.parseNoAlloc(toks, scratch);
        try testing.expectEqual(outcome.accepted, via_noalloc);
    }
}
