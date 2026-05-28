//! SPPF: parse forest inspection and concrete tree extraction.
//!
//! ## Overview
//!
//! After a successful Earley parse the `Chart` contains every possible
//! derivation encoded as Earley-link chains.  `Sppf` wraps a finished chart
//! and provides two services:
//!
//!   1. **Ambiguity detection** — `isAmbiguous()` returns `true` if any item
//!      has more than one distinct derivation recorded.
//!
//!   2. **Tree extraction** — `buildTree(selector, allocator)` walks the link
//!      chains backward from the accepting item and reconstructs a single
//!      concrete `ParseTree`.  When the parse is ambiguous the supplied
//!      `TreeSelector` decides which derivation to follow at each fork.
//!
//! ## Link chains and ambiguity
//!
//! Every Earley item in the chart has a singly-linked list of `EarleyLink`
//! records (see `Chart.linksOf`).  A seed or predicted item has one link of
//! kind `.none`.  A scanned, completed, or AH-nullable item has one link of
//! kind `.scan`, `.complete`, or `.ah_nullable`.  When the **same item** is
//! reached via two different derivations (as happens in ambiguous grammars)
//! the chart prepends a second link to the list, so the list has length ≥ 2
//! and both derivations are recoverable.
//!
//! ## Extraction algorithm
//!
//! Tree extraction is a recursive descent over the link chains:
//!
//!   - **`.scan`** — the last RHS symbol was a terminal.  Add a `Leaf` node
//!     and recurse leftward on the predecessor.
//!   - **`.complete`** — the last RHS symbol was a nonterminal.  Recurse
//!     leftward on the predecessor, then build an `Inner` child by recursing
//!     into the completing sub-item.
//!   - **`.ah_nullable`** — the last RHS symbol was a nullable nonterminal
//!     that derived ε.  Add an `Epsilon` node and recurse leftward.
//!   - **`.none`** — dot = 0, no more symbols.  Base case, return.
//!
//! ## TreeSelector semantics
//!
//! At each item with multiple links `bestLink` picks the "winner" by calling
//! `preferCandidate` for every alternative.  The selector uses one of several
//! metrics derived from the link fields:
//!
//! | Selector | Metric | Effect |
//! |---|---|---|
//! | `left_assoc`        | larger pivot wins              | left-leaning tree  |
//! | `right_assoc`       | smaller pivot wins             | right-leaning tree |
//! | `min_depth`         | smaller right-child span wins  | flatter subtrees   |
//! | `max_depth`         | larger right-child span wins   | deeper subtrees    |
//! | `by_rule_priority`  | `priority[rule_idx]` wins      | user-defined prec  |
//! | `custom`            | user comparator                | fully custom       |
//!
//! "Pivot" for a `.complete` link is `comp_item.origin`: the token position
//! where the completing sub-item started.  A **larger** pivot means the right
//! subtree spans fewer tokens (left-leaning tree).

const std    = @import("std");
const Allocator = std.mem.Allocator;
const Grammar   = @import("Grammar.zig").Grammar;
const Chart     = @import("Chart.zig").Chart;
const EarleyLink = @import("Chart.zig").EarleyLink;
const NO_LINK    = @import("Chart.zig").NO_LINK;
const noLink     = @import("Chart.zig").noLink;

// ── PackedRef ─────────────────────────────────────────────────────────────────

/// Coarse description of one derivation alternative at an ambiguous point.
///
/// Used exclusively by `TreeSelector.custom` comparators.  The fields are
/// derived from a single `EarleyLink` in O(1); they deliberately avoid deep
/// recursion so that custom comparators stay cheap.
pub const PackedRef = struct {
    /// The grammar rule being built by the item that holds this link.
    rule_idx: u16,

    /// The split point.
    ///
    /// For `.complete` links: the origin (start position) of the completing
    /// sub-item.  A larger value means a smaller right subtree — useful for
    /// encoding left- vs. right-associativity.
    ///
    /// For `.scan` links: `span_end - 1` (position of the scanned token).
    ///
    /// For other kinds: 0.
    pivot: u32,

    /// Start of the span covered by the item holding this link.
    span_start: u32,

    /// End of the span covered by the item holding this link.
    span_end: u32,
};

// ── TreeSelector ──────────────────────────────────────────────────────────────

/// Tie-breaking strategy when the grammar is ambiguous.
///
/// Passed to `Sppf.buildTree`; applied at every item that has more than one
/// non-seed link.  See the module doc for per-variant semantics.
pub fn TreeSelector(comptime Token: type) type {
    _ = Token; // reserved for future token-aware selectors
    return union(enum) {
        /// Prefer the derivation with the largest split pivot.
        ///
        /// Yields a left-leaning tree — correct for left-associative operators
        /// such as `E → E '+' E` where `1+2+3` should parse as `(1+2)+3`.
        left_assoc,

        /// Prefer the derivation with the smallest split pivot.
        ///
        /// Yields a right-leaning tree — correct for right-associative operators.
        right_assoc,

        /// Prefer the derivation whose right child covers fewer tokens.
        ///
        /// A heuristic for producing shallower (flatter) trees.  Useful for
        /// prose grammars where you want to minimise nesting.
        min_depth,

        /// Prefer the derivation whose right child covers more tokens.
        ///
        /// Rarely useful in practice; included for completeness.
        max_depth,

        /// Priority table indexed by `rule_idx`; higher value wins.
        ///
        /// Rules whose index is beyond the slice end score 0.  Use this to
        /// encode operator-precedence rules: assign a higher priority to rules
        /// that should bind tighter.
        by_rule_priority: []const i32,

        /// Fully custom comparator.
        ///
        /// `f(a, b)` should return `true` if derivation `a` is preferred over
        /// derivation `b`.  Both arguments are `PackedRef` values computed in
        /// O(1) from the respective `EarleyLink`.
        custom: *const fn (a: PackedRef, b: PackedRef) bool,
    };
}

// ── TreeNode ──────────────────────────────────────────────────────────────────

/// One node in a concrete parse tree.
pub fn TreeNode(comptime Token: type) type {
    return union(enum) {
        const Self = @This();

        /// An internal node: a nonterminal matched by a grammar rule.
        inner: Inner,
        /// A leaf: a terminal token consumed from the input.
        leaf: Leaf,
        /// An epsilon leaf: a nonterminal that derived the empty string.
        epsilon: Epsilon,

        pub const Inner = struct {
            /// Nonterminal index (into `Grammar.nonterminal_names`).
            nt: u16,
            /// Grammar rule used for this derivation.
            rule_idx: u16,
            /// Token span `[start, end)`.
            start: u32,
            end:   u32,
            /// Children in left-to-right order.  Owned by this node; freed by `deinit`.
            children: []TreeNode(Token),
        };

        pub const Leaf = struct {
            /// The token value.
            token: Token,
            /// Index of this token in the original input slice.
            position: u32,
        };

        pub const Epsilon = struct {
            /// The nonterminal that derived ε.
            nt: u16,
            /// Input position at which the ε derivation occurred.
            position: u32,
        };

        /// Free all memory owned by this node and its subtree.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            switch (self.*) {
                .inner => |*node| {
                    for (node.children) |*child| child.deinit(allocator);
                    allocator.free(node.children);
                },
                .leaf, .epsilon => {},
            }
        }
    };
}

// ── ParseTree ─────────────────────────────────────────────────────────────────

/// A single concrete parse tree extracted from the Earley chart.
///
/// Owns all `TreeNode` memory for this tree.  Free with `deinit`.
pub fn ParseTree(comptime Token: type) type {
    return struct {
        const Self = @This();

        root:      TreeNode(Token),
        allocator: Allocator,

        pub fn deinit(self: *Self) void {
            self.root.deinit(self.allocator);
        }
    };
}

// ── Sppf ─────────────────────────────────────────────────────────────────────

/// Wraps an Earley chart and exposes ambiguity detection + tree extraction.
///
/// Holds references to the chart, grammar, and token slice; does **not** own
/// any of them.  Typically constructed from a successful `ParseOutcome`:
///
/// ```zig
/// var outcome = try parser.parse(tokens);
/// defer outcome.deinit();
/// if (outcome.accepted) {
///     const sppf = Sppf(Token).init(&outcome.chart, &grammar, tokens);
///     if (sppf.isAmbiguous()) { ... }
///     var tree = try sppf.buildTree(.left_assoc, allocator);
///     defer tree.deinit();
/// }
/// ```
pub fn Sppf(comptime Token: type) type {
    return struct {
        const Self = @This();

        chart:   *const Chart,
        grammar: *const Grammar(Token),
        tokens:  []const Token,

        // ── Lifecycle ──────────────────────────────────────────────────────

        pub fn init(
            chart:   *const Chart,
            grammar: *const Grammar(Token),
            tokens:  []const Token,
        ) Self {
            return .{ .chart = chart, .grammar = grammar, .tokens = tokens };
        }

        // ── Ambiguity detection ────────────────────────────────────────────

        /// Return `true` if at least one item in the chart has two or more
        /// distinct non-seed derivations.
        ///
        /// A "distinct derivation" is any `EarleyLink` with `kind != .none`.
        /// If the same item is reached via two `complete`, `scan`, or
        /// `ah_nullable` steps, its link list has length ≥ 2 — which means
        /// `buildTree` had to make a choice, and a different `TreeSelector`
        /// might produce a different tree.
        pub fn isAmbiguous(self: Self) bool {
            // An item is genuinely ambiguous when it has two or more `.complete`
            // links — meaning it was reached by two distinct complete operations
            // with different completing sub-items.
            //
            // We deliberately ignore the co-presence of `.ah_nullable` and
            // `.complete` links on the same item.  The Aycock-Horspool mechanism
            // adds a spontaneous completion for every nullable NT at predict time;
            // the regular Earley `complete` step later adds the same item again
            // via an explicit empty-rule completion.  Both links encode the same
            // structural choice (the nullable NT derives ε) and do not represent
            // distinct parse trees.  Counting them would produce false positives
            // for every grammar with a nullable nonterminal.
            const n = self.chart.item_link_head.items.len;
            for (0..n) |abs_idx| {
                var complete_links: u32 = 0;
                var it = self.chart.linksOf(@intCast(abs_idx));
                while (it.next()) |link| {
                    if (link.kind == .complete) {
                        complete_links += 1;
                        if (complete_links >= 2) return true;
                    }
                }
            }
            return false;
        }

        // ── Tree extraction ────────────────────────────────────────────────

        /// Extract one concrete parse tree from the chart.
        ///
        /// When the parse was unambiguous the result is deterministic.  When
        /// ambiguous, `selector` governs which derivation is chosen at each
        /// conflict point.
        ///
        /// Returns `error.ParseFailed` if the chart does not contain an
        /// accepted parse (`ParseOutcome.accepted` was `false`).
        ///
        /// Returns `error.OutOfMemory` if node allocation fails.
        pub fn buildTree(
            self:      Self,
            selector:  TreeSelector(Token),
            allocator: Allocator,
        ) !ParseTree(Token) {
            var ex = Extractor{
                .chart     = self.chart,
                .grammar   = self.grammar,
                .tokens    = self.tokens,
                .selector  = selector,
                .allocator = allocator,
            };
            return ex.build();
        }

        // ── Extractor (private) ────────────────────────────────────────────
        //
        // A short-lived value created per `buildTree` call.  All recursive
        // tree-building passes through this type so that the `selector` and
        // `allocator` don't need to be threaded as parameters everywhere.

        const Extractor = struct {
            chart:     *const Chart,
            grammar:   *const Grammar(Token),
            tokens:    []const Token,
            selector:  TreeSelector(Token),
            allocator: Allocator,

            // ── Entry point ────────────────────────────────────────────────

            fn build(self: *Extractor) !ParseTree(Token) {
                const n: u32    = @intCast(self.tokens.len);
                const final_set = self.chart.getSet(n);

                // When the grammar is unambiguous there is exactly one root
                // candidate and this loop is trivial.  When ambiguous the start
                // symbol may complete via several different rules (e.g.
                // E → E '+' E and E → E '*' E for the same span), each producing
                // a distinct item in the final set.  The selector must be applied
                // here — not just inside bestLink — to choose which root item to
                // start extraction from.
                var best_abs:  ?u32 = null;
                var best_pivot: u32 = 0;
                var best_ri:   u16  = 0;

                for (final_set, 0..) |item, rel| {
                    const rule = self.grammar.rules[item.rule_idx];
                    if (rule.lhs    != self.grammar.start) continue;
                    if (item.dot    != rule.rhs_len)        continue;
                    if (item.origin != 0)                   continue;

                    const abs_idx = self.chart.absoluteIdx(n, @intCast(rel));

                    // The pivot for this root candidate: origin of its rightmost
                    // nonterminal child.  Obtained from its first .complete link.
                    // Falls back to 0 when the rule ends in a terminal (scan).
                    const pivot: u32 = blk: {
                        var it = self.chart.linksOf(abs_idx);
                        while (it.next()) |lnk| {
                            if (lnk.kind == .complete)
                                break :blk self.chart.items.items[lnk.comp_abs].origin;
                        }
                        break :blk 0;
                    };

                    const replace = if (best_abs == null) true else switch (self.selector) {
                        .left_assoc  => pivot > best_pivot,
                        .right_assoc => pivot < best_pivot,
                        .min_depth   => (n -| pivot) < (n -| best_pivot),
                        .max_depth   => (n -| pivot) > (n -| best_pivot),
                        .by_rule_priority => |prios| blk: {
                            const p1: i32 = if (item.rule_idx < prios.len) prios[item.rule_idx] else 0;
                            const p2: i32 = if (best_ri        < prios.len) prios[best_ri]        else 0;
                            break :blk p1 > p2;
                        },
                        .custom => |f| f(
                            PackedRef{ .rule_idx = item.rule_idx,  .pivot = pivot,      .span_start = 0, .span_end = n },
                            PackedRef{ .rule_idx = best_ri,         .pivot = best_pivot, .span_start = 0, .span_end = n },
                        ),
                    };

                    if (replace) {
                        best_abs   = abs_idx;
                        best_pivot = pivot;
                        best_ri    = item.rule_idx;
                    }
                }

                if (best_abs) |abs_idx| {
                    const root = try self.extractComplete(abs_idx, n);
                    return .{ .root = root, .allocator = self.allocator };
                }
                return error.ParseFailed;
            }

            // ── Tree construction ──────────────────────────────────────────

            /// Build an `.inner` `TreeNode` for the complete item at `abs_idx`
            /// that spans `[item.origin, span_end)` in the token stream.
            ///
            /// `anyerror!` is required because `traceBack` and `extractComplete`
            /// are mutually recursive; Zig cannot infer the error set.
            fn extractComplete(
                self:     *Extractor,
                abs_idx:  u32,
                span_end: u32,
            ) anyerror!TreeNode(Token) {
                const item = self.chart.items.items[abs_idx];
                const rule = self.grammar.rules[item.rule_idx];

                var buf = std.ArrayListUnmanaged(TreeNode(Token)).empty;
                errdefer {
                    for (buf.items) |*child| child.deinit(self.allocator);
                    buf.deinit(self.allocator);
                }

                try self.traceBack(abs_idx, span_end, &buf);

                return .{ .inner = .{
                    .nt       = rule.lhs,
                    .rule_idx = item.rule_idx,
                    .start    = item.origin,
                    .end      = span_end,
                    .children = try buf.toOwnedSlice(self.allocator),
                }};
            }

            /// Walk the link chain for `abs_idx` backward and append child
            /// nodes in **left-to-right** order into `out`.
            ///
            /// `cur_end` is the right edge of the span still to be explained.
            /// It decreases as we peel off symbols from the right.
            fn traceBack(
                self:    *Extractor,
                abs_idx: u32,
                cur_end: u32,
                out:     *std.ArrayListUnmanaged(TreeNode(Token)),
            ) anyerror!void {
                const link = self.bestLink(abs_idx, cur_end);
                switch (link.kind) {
                    .none => return, // dot = 0; no more symbols to process

                    .scan => {
                        // Rightmost symbol was a terminal at position cur_end-1.
                        // Recurse left (predecessor covers [origin, cur_end-1)),
                        // then append the leaf.
                        try self.traceBack(link.pred_abs, cur_end - 1, out);
                        try out.append(self.allocator, .{ .leaf = .{
                            .token    = self.tokens[cur_end - 1],
                            .position = cur_end - 1,
                        }});
                    },

                    .complete => {
                        // Rightmost symbol was a nonterminal completed by comp_abs.
                        // comp_item.origin is the pivot: where the right child starts.
                        // Recurse left (predecessor covers [origin, pivot)),
                        // then build the right Inner child.
                        const comp_item = self.chart.items.items[link.comp_abs];
                        try self.traceBack(link.pred_abs, comp_item.origin, out);
                        const child = try self.extractComplete(link.comp_abs, cur_end);
                        try out.append(self.allocator, child);
                    },

                    .ah_nullable => {
                        // Rightmost symbol was a nullable nonterminal that derived ε.
                        // No tokens consumed; append an Epsilon node.
                        try self.traceBack(link.pred_abs, cur_end, out);
                        try out.append(self.allocator, .{ .epsilon = .{
                            .nt       = @intCast(link.comp_abs), // comp_abs stores NT index
                            .position = cur_end,
                        }});
                    },
                }
            }

            // ── Selector dispatch ──────────────────────────────────────────

            /// Return the preferred link for `abs_idx` according to the selector.
            ///
            /// Two-phase design:
            ///
            /// **Phase 1 — collect AH NT indices.**  Walk the link list once
            /// to record which nullable nonterminals have already been covered
            /// by an `.ah_nullable` link.
            ///
            /// **Phase 2 — apply selector, skipping phantom completes.**  Walk
            /// the list again; for each `.complete` link check whether it is a
            /// "phantom" — a zero-width completion of the same NT that phase 1
            /// already recorded.  Phantom links arise because the
            /// Aycock-Horspool mechanism adds a spontaneous completion at
            /// predict time, and the standard Earley `complete` step later adds
            /// the same item via an explicit empty-rule completion.  Both
            /// encode the same structural derivation (nullable NT deriving ε);
            /// suppressing the phantom means `preferCandidate` and all the
            /// selector variants below have no knowledge of AH internals.
            ///
            /// **Bound on `ah_nts`:** each unique parent item triggers at most
            /// one AH advance to a given target item (since the parent is
            /// deduplicated before predict fires).  A capacity of 8 is
            /// therefore unreachable in practice; `appendAssumeCapacity` is safe.
            fn bestLink(self: *Extractor, abs_idx: u32, cur_end: u32) EarleyLink {
                // Phase 1: record NT indices covered by ah_nullable links.
                // Capacity 8: each unique parent item can contribute at most
                // one ah_nullable to a given target item, and a single RHS
                // position can only hold one nullable NT symbol.
                var ah_nts_buf: [8]u32 = undefined;
                var ah_nts_len: usize  = 0;
                {
                    var it = self.chart.linksOf(abs_idx);
                    while (it.next()) |link| {
                        if (link.kind == .ah_nullable and ah_nts_len < ah_nts_buf.len) {
                            ah_nts_buf[ah_nts_len] = link.comp_abs;
                            ah_nts_len += 1;
                        }
                    }
                }
                const ah_nts = ah_nts_buf[0..ah_nts_len];

                // Phase 2: pick best non-phantom link via selector.
                var best: ?EarleyLink = null;
                var it = self.chart.linksOf(abs_idx);
                while (it.next()) |link| {
                    // Suppress a complete link that is the phantom duplicate of
                    // an ah_nullable: zero-width span for the same nullable NT.
                    if (link.kind == .complete and ah_nts_len > 0) {
                        const comp     = self.chart.items.items[link.comp_abs];
                        const lhs: u32 = self.grammar.rules[comp.rule_idx].lhs;
                        if (comp.origin == cur_end and
                            std.mem.indexOfScalar(u32, ah_nts, lhs) != null)
                            continue;
                    }
                    if (best == null or self.preferCandidate(link, best.?, cur_end))
                        best = link;
                }
                return best orelse noLink();
            }

            /// Return `true` if `candidate` should replace `current` as best.
            fn preferCandidate(
                self:      *Extractor,
                candidate: EarleyLink,
                current:   EarleyLink,
                cur_end:   u32,
            ) bool {
                return switch (self.selector) {
                    .left_assoc  => pivotOf(candidate, self.chart) > pivotOf(current, self.chart),
                    .right_assoc => pivotOf(candidate, self.chart) < pivotOf(current, self.chart),
                    .min_depth   => rightSpanOf(candidate, self.chart, cur_end) < rightSpanOf(current, self.chart, cur_end),
                    .max_depth   => rightSpanOf(candidate, self.chart, cur_end) > rightSpanOf(current, self.chart, cur_end),
                    .by_rule_priority => |prios| rulePrioOf(candidate, self.chart, prios) > rulePrioOf(current, self.chart, prios),
                    .custom      => |f| f(packedRefOf(candidate, self.chart, cur_end), packedRefOf(current, self.chart, cur_end)),
                };
            }

            // ── Link metric helpers ────────────────────────────────────────

            /// Split pivot of a link: origin of the completing item for
            /// `.complete` links; 0 for everything else.
            fn pivotOf(link: EarleyLink, chart: *const Chart) u32 {
                return if (link.kind == .complete)
                    chart.items.items[link.comp_abs].origin
                else
                    0;
            }

            /// Span length covered by the right-most child.
            ///
            /// For `.complete`: `cur_end - comp_item.origin`.
            /// For `.scan` / `.ah_nullable`: 1 (trivially small).
            ///
            /// Used as a depth proxy for `min_depth` / `max_depth`.
            fn rightSpanOf(link: EarleyLink, chart: *const Chart, cur_end: u32) u32 {
                return if (link.kind == .complete)
                    cur_end - chart.items.items[link.comp_abs].origin
                else
                    1;
            }

            /// Priority from `prios[completing_rule_idx]`, or 0 if out of bounds.
            fn rulePrioOf(link: EarleyLink, chart: *const Chart, prios: []const i32) i32 {
                if (link.kind != .complete) return 0;
                const ri = chart.items.items[link.comp_abs].rule_idx;
                return if (ri < prios.len) prios[ri] else 0;
            }

            /// Build a `PackedRef` for a link (for use by `custom` selectors).
            fn packedRefOf(link: EarleyLink, chart: *const Chart, cur_end: u32) PackedRef {
                switch (link.kind) {
                    .complete => {
                        const comp = chart.items.items[link.comp_abs];
                        const pred = chart.items.items[link.pred_abs];
                        return .{
                            .rule_idx   = pred.rule_idx,
                            .pivot      = comp.origin,
                            .span_start = pred.origin,
                            .span_end   = cur_end,
                        };
                    },
                    .scan => {
                        const pred = chart.items.items[link.pred_abs];
                        return .{
                            .rule_idx   = pred.rule_idx,
                            .pivot      = cur_end -| 1,
                            .span_start = pred.origin,
                            .span_end   = cur_end,
                        };
                    },
                    else => return .{
                        .rule_idx   = 0,
                        .pivot      = 0,
                        .span_start = 0,
                        .span_end   = cur_end,
                    },
                }
            }
        };
    };
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing         = std.testing;
const GrammarBuilder  = @import("Grammar.zig").GrammarBuilder;
const Symbol          = @import("Grammar.zig").Symbol;
const computeNullable = @import("Nullable.zig").compute;
const Nullable        = @import("Nullable.zig").Nullable;
const Parser          = @import("Parser.zig").Parser;

// ── Test helpers ──────────────────────────────────────────────────────────────

fn TestSetup(comptime Token: type) type {
    return struct {
        grammar:  Grammar(Token),
        nullable: Nullable(Token),

        fn deinit(self: *@This()) void {
            self.grammar.deinit(testing.allocator);
            self.nullable.deinit(testing.allocator);
        }

        fn parseOutcome(self: *const @This(), tokens: []const Token) !@import("Parser.zig").ParseOutcome {
            const p = Parser(Token).init(&self.grammar, &self.nullable, testing.allocator);
            return p.parse(tokens);
        }
    };
}

fn setup(
    comptime Token: type,
    build_fn: fn (*GrammarBuilder(Token)) anyerror!u16,
) !TestSetup(Token) {
    var b = GrammarBuilder(Token).init(testing.allocator);
    defer b.deinit();
    const start    = try build_fn(&b);
    var grammar    = try b.compile(start, testing.allocator);
    errdefer grammar.deinit(testing.allocator);
    const nullable = try computeNullable(Token, grammar, testing.allocator);
    return .{ .grammar = grammar, .nullable = nullable };
}

// ── Test 1: simple sequence ───────────────────────────────────────────────────

test "Sppf: simple sequence builds correct leaf children" {
    // Grammar: S → 'a' 'b'
    // Input:   [a, b]
    // Expected tree: inner(S, 0, 2) [ leaf(a,0)  leaf(b,1) ]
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

    const toks = [_]Token{ .a, .b };
    var outcome = try ts.parseOutcome(&toks);
    defer outcome.deinit();
    try testing.expect(outcome.accepted);

    const sppf = Sppf(Token).init(&outcome.chart, &ts.grammar, &toks);
    try testing.expect(!sppf.isAmbiguous());

    var tree = try sppf.buildTree(.left_assoc, testing.allocator);
    defer tree.deinit();

    const root = tree.root.inner;
    try testing.expectEqual(@as(u32, 0), root.start);
    try testing.expectEqual(@as(u32, 2), root.end);
    try testing.expectEqual(@as(usize, 2), root.children.len);
    try testing.expectEqual(Token.a, root.children[0].leaf.token);
    try testing.expectEqual(@as(u32, 0), root.children[0].leaf.position);
    try testing.expectEqual(Token.b, root.children[1].leaf.token);
    try testing.expectEqual(@as(u32, 1), root.children[1].leaf.position);
}

// ── Test 2: nullable nonterminal → epsilon child ──────────────────────────────

test "Sppf: nullable nonterminal produces epsilon child" {
    // Grammar: S → 'a' A 'b',  A → ε
    // Input:   [a, b]
    // Expected tree: inner(S, 0, 2) [ leaf(a,0)  epsilon(A,1)  leaf(b,1) ]
    const Token = enum { a, b };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s    = try b.addNonterminal("S");
            const a_nt = try b.addNonterminal("A");
            const ta   = Symbol.terminal(try b.addTerminal(.a));
            const tb   = Symbol.terminal(try b.addTerminal(.b));
            const nt_a = Symbol.nonterminal(a_nt);
            try b.addRule(s, &.{ ta, nt_a, tb }); // S → a A b
            try b.addRule(a_nt, &.{});              // A → ε
            return s;
        }
    }.build);
    defer ts.deinit();

    const toks = [_]Token{ .a, .b };
    var outcome = try ts.parseOutcome(&toks);
    defer outcome.deinit();
    try testing.expect(outcome.accepted);

    const sppf = Sppf(Token).init(&outcome.chart, &ts.grammar, &toks);
    try testing.expect(!sppf.isAmbiguous());

    var tree = try sppf.buildTree(.left_assoc, testing.allocator);
    defer tree.deinit();

    const root = tree.root.inner;
    try testing.expectEqual(@as(usize, 3), root.children.len);
    try testing.expectEqual(Token.a, root.children[0].leaf.token);
    // Middle child is the epsilon node for A.
    try testing.expectEqual(@as(u32, 1), root.children[1].epsilon.position);
    try testing.expectEqual(Token.b, root.children[2].leaf.token);
}

// ── Test 3: ambiguous grammar — isAmbiguous ───────────────────────────────────

test "Sppf: ambiguous grammar is detected" {
    // Grammar: E → E '+' E | 'n'
    // Input:   n + n + n   — two parse trees: (n+n)+n and n+(n+n)
    const Token = enum { n, plus };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const e    = try b.addNonterminal("E");
            const t_n  = Symbol.terminal(try b.addTerminal(.n));
            const t_p  = Symbol.terminal(try b.addTerminal(.plus));
            const nt_e = Symbol.nonterminal(e);
            try b.addRule(e, &.{ nt_e, t_p, nt_e }); // E → E '+' E
            try b.addRule(e, &.{t_n});                 // E → 'n'
            return e;
        }
    }.build);
    defer ts.deinit();

    const toks = [_]Token{ .n, .plus, .n, .plus, .n };
    var outcome = try ts.parseOutcome(&toks);
    defer outcome.deinit();
    try testing.expect(outcome.accepted);

    const sppf = Sppf(Token).init(&outcome.chart, &ts.grammar, &toks);
    try testing.expect(sppf.isAmbiguous());
}

// ── Test 4: left_assoc → left-leaning tree ────────────────────────────────────

test "Sppf: left_assoc produces left-leaning tree for n+n+n" {
    // Left tree:  (n+n)+n   →   E[0,5) → E[0,3)  '+'@3  E[4,5)
    //   Token positions:  n=0  +=1  n=2  +=3  n=4
    //   Sets 0-5.
    const Token = enum { n, plus };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const e    = try b.addNonterminal("E");
            const t_n  = Symbol.terminal(try b.addTerminal(.n));
            const t_p  = Symbol.terminal(try b.addTerminal(.plus));
            const nt_e = Symbol.nonterminal(e);
            try b.addRule(e, &.{ nt_e, t_p, nt_e });
            try b.addRule(e, &.{t_n});
            return e;
        }
    }.build);
    defer ts.deinit();

    const toks = [_]Token{ .n, .plus, .n, .plus, .n };
    var outcome = try ts.parseOutcome(&toks);
    defer outcome.deinit();
    try testing.expect(outcome.accepted);

    const sppf = Sppf(Token).init(&outcome.chart, &ts.grammar, &toks);
    var tree = try sppf.buildTree(.left_assoc, testing.allocator);
    defer tree.deinit();

    // Root: E[0,5) with 3 children: E[0,3)  leaf(+,3)  E[4,5)
    const root = tree.root.inner;
    try testing.expectEqual(@as(u32, 0), root.start);
    try testing.expectEqual(@as(u32, 5), root.end);
    try testing.expectEqual(@as(usize, 3), root.children.len);

    // Left child is the heavier sub-expression covering [0,3) = n+n.
    const left = root.children[0].inner;
    try testing.expectEqual(@as(u32, 0), left.start);
    try testing.expectEqual(@as(u32, 3), left.end);

    // Middle child is the '+' at position 3.
    try testing.expectEqual(Token.plus, root.children[1].leaf.token);
    try testing.expectEqual(@as(u32, 3), root.children[1].leaf.position);

    // Right child is the single 'n' at [4,5).
    const right = root.children[2].inner;
    try testing.expectEqual(@as(u32, 4), right.start);
    try testing.expectEqual(@as(u32, 5), right.end);
}

// ── Test 5: right_assoc → right-leaning tree ─────────────────────────────────

test "Sppf: right_assoc produces right-leaning tree for n+n+n" {
    // Right tree: n+(n+n)   →   E[0,5) → E[0,1)  '+'@1  E[2,5)
    const Token = enum { n, plus };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const e    = try b.addNonterminal("E");
            const t_n  = Symbol.terminal(try b.addTerminal(.n));
            const t_p  = Symbol.terminal(try b.addTerminal(.plus));
            const nt_e = Symbol.nonterminal(e);
            try b.addRule(e, &.{ nt_e, t_p, nt_e });
            try b.addRule(e, &.{t_n});
            return e;
        }
    }.build);
    defer ts.deinit();

    const toks = [_]Token{ .n, .plus, .n, .plus, .n };
    var outcome = try ts.parseOutcome(&toks);
    defer outcome.deinit();
    try testing.expect(outcome.accepted);

    const sppf = Sppf(Token).init(&outcome.chart, &ts.grammar, &toks);
    var tree = try sppf.buildTree(.right_assoc, testing.allocator);
    defer tree.deinit();

    // Root: E[0,5) with 3 children: E[0,1)  leaf(+,1)  E[2,5)
    const root = tree.root.inner;
    try testing.expectEqual(@as(u32, 0), root.start);
    try testing.expectEqual(@as(u32, 5), root.end);
    try testing.expectEqual(@as(usize, 3), root.children.len);

    // Left child is the single 'n' at [0,1).
    const left = root.children[0].inner;
    try testing.expectEqual(@as(u32, 0), left.start);
    try testing.expectEqual(@as(u32, 1), left.end);

    // Middle child is the '+' at position 1.
    try testing.expectEqual(Token.plus, root.children[1].leaf.token);
    try testing.expectEqual(@as(u32, 1), root.children[1].leaf.position);

    // Right child is the heavier sub-expression covering [2,5) = n+n.
    const right = root.children[2].inner;
    try testing.expectEqual(@as(u32, 2), right.start);
    try testing.expectEqual(@as(u32, 5), right.end);
}
