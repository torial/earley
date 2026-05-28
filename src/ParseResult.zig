//! Error collection and rendering for failed parses.
//!
//! ## Why a separate module?
//!
//! `Parser` is a pure recogniser: it fills the chart and says yes or no.
//! Turning a "no" into a useful message requires interpreting the chart — work
//! that doesn't belong in the recogniser itself and isn't needed on the
//! success path.
//!
//! `ParseResult` wraps the recogniser output and adds:
//!   - The furthest input position reached before the parse stalled
//!   - The set of token kinds the parser was expecting at that position
//!   - The actual token found there (or a "found end of input" signal)
//!
//! ## Error location heuristic
//!
//! When a parse fails, the furthest non-empty Earley set is the best guess at
//! where the error is.  Earley sets shrink (or go empty) the moment the input
//! diverges from every active hypothesis.  The last set that still had active
//! items is the furthest the parser got.
//!
//! This heuristic is not perfect — in highly ambiguous grammars it can point
//! past the true error — but it is the standard approach and works well for
//! programming-language grammars.
//!
//! ## Expected tokens
//!
//! At the furthest non-empty set, every active item (`dot < rhs_len`) whose
//! next symbol is a terminal contributes to the "expected" set.  Duplicates
//! are removed.  If the expected set is empty, every active item was waiting
//! for a nonterminal to complete — which means the parser ran out of input
//! rather than hit a wrong token.
//!
//! ## Ownership
//!
//! `ParseResult` owns its `chart` and the `expected` slice.  Both are freed
//! by `deinit`.  `ParseResult.from` takes `ParseOutcome` **by value**; the
//! caller must not call `outcome.deinit()` after passing it to `from`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Grammar = @import("Grammar.zig").Grammar;
const Chart = @import("Chart.zig").Chart;
const ParseOutcome = @import("Parser.zig").ParseOutcome;

// ── ParseResult ───────────────────────────────────────────────────────────────

pub fn ParseResult(comptime Token: type) type {
    return struct {
        const Self = @This();

        // ── Core fields ───────────────────────────────────────────────────

        /// The filled Earley chart.  Available for SPPF construction (step 6).
        chart: Chart,

        /// True iff the input was fully consumed by a derivation from the
        /// start symbol.
        accepted: bool,

        // ── Error fields (meaningful only when !accepted) ─────────────────

        /// The furthest input position the parser reached.
        ///
        /// This is the index of the last Earley set that contained at least
        /// one item.  When `accepted` is true this equals the input length;
        /// when false it is the best approximation of where things went wrong.
        error_position: u32,

        /// Token kinds the parser was expecting at `error_position`.
        ///
        /// Derived from the active items in the furthest non-empty set:
        /// every item whose next symbol is a terminal contributes its token
        /// kind.  Duplicates are removed.
        ///
        /// An empty slice means no item was waiting for a terminal at that
        /// position — the parser ran out of input before completing any rule.
        ///
        /// Owned by this value; freed by `deinit`.
        expected: []const Token,

        /// The actual token found at `error_position`, or `null` if the
        /// position equals the input length (end of input).
        ///
        /// Stored at construction time so `format` can render a complete
        /// message without needing the original token slice.
        found: ?Token,

        allocator: Allocator,

        // ── Lifecycle ─────────────────────────────────────────────────────

        /// Consume a `ParseOutcome` and compute error information.
        ///
        /// Takes `outcome` **by value**.  The chart inside `outcome` is
        /// transferred to the returned `ParseResult`.  Do not call
        /// `outcome.deinit()` after this — doing so would double-free the
        /// chart.
        ///
        /// Returns `error.OutOfMemory` if the expected-token slice cannot be
        /// allocated.  On error the chart is freed.
        pub fn from(
            outcome:   ParseOutcome,
            tokens:    []const Token,
            grammar:   *const Grammar(Token),
            allocator: Allocator,
        ) !Self {
            var chart   = outcome.chart; // take ownership
            errdefer chart.deinit();

            const furthest = findFurthest(&chart);
            const expected = try collectExpected(&chart, grammar, furthest, allocator);
            errdefer allocator.free(expected);

            const found: ?Token = if (furthest < tokens.len)
                tokens[furthest]
            else
                null;

            return .{
                .chart          = chart,
                .accepted       = outcome.accepted,
                .error_position = furthest,
                .expected       = expected,
                .found          = found,
                .allocator      = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.chart.deinit();
            self.allocator.free(self.expected);
        }

        // ── Queries ───────────────────────────────────────────────────────

        pub fn isSuccess(self: Self) bool {
            return self.accepted;
        }

        // ── Formatting ────────────────────────────────────────────────────

        /// Render the parse result as a human-readable string.
        ///
        /// On success:  `"parse succeeded"`
        ///
        /// On failure:  `"parse error at position N: expected X or Y, found Z"`
        ///
        /// Examples:
        ///
        /// ```
        /// parse error at position 2: expected .n, found .plus
        /// parse error at position 1: expected .b, found end of input
        /// parse error at position 3: expected end of input, found .x
        /// ```
        ///
        /// Intended for use with `std.fmt`: `std.debug.print("{f}", .{result})`.
        pub fn format(self: Self, writer: anytype) !void {
            if (self.accepted) {
                return writer.writeAll("parse succeeded");
            }

            try writer.print("parse error at position {d}: expected ", .{self.error_position});

            if (self.expected.len == 0) {
                try writer.writeAll("end of input");
            } else {
                for (self.expected, 0..) |tok, i| {
                    if (i > 0) try writer.writeAll(" or ");
                    try writer.print("{any}", .{tok});
                }
            }

            try writer.writeAll(", found ");
            if (self.found) |tok| {
                try writer.print("{any}", .{tok});
            } else {
                try writer.writeAll("end of input");
            }
        }

        // ── Private helpers ───────────────────────────────────────────────

        /// Find the index of the last non-empty Earley set in `chart`.
        ///
        /// Walks backward from the final set.  Always returns a valid index
        /// because set 0 is always non-empty (at minimum it contains the
        /// start-symbol seed items).
        fn findFurthest(chart: *const Chart) u32 {
            var f = chart.setCount() - 1;
            while (f > 0 and chart.getSet(f).len == 0) : (f -= 1) {}
            return f;
        }

        /// Collect the distinct terminal token-kinds expected at set `pos`.
        ///
        /// Iterates every item in the set, picks out items whose next symbol
        /// is a terminal, and gathers the corresponding `Token` values.
        /// Deduplicates by terminal index.
        fn collectExpected(
            chart:     *const Chart,
            grammar:   *const Grammar(Token),
            pos:       u32,
            allocator: Allocator,
        ) ![]const Token {
            // Track which terminal indices we have already added.
            var seen = std.AutoHashMapUnmanaged(u31, void){};
            defer seen.deinit(allocator);

            var out = std.ArrayListUnmanaged(Token).empty;
            errdefer out.deinit(allocator);

            for (chart.getSet(pos)) |item| {
                const rule = grammar.rules[item.rule_idx];
                if (item.dot >= rule.rhs_len) continue; // complete — no next symbol

                const sym = grammar.rhs(item.rule_idx)[item.dot];
                if (!sym.is_terminal) continue;

                const idx: u31 = @intCast(sym.index);
                const r = try seen.getOrPut(allocator, idx);
                if (!r.found_existing) {
                    try out.append(allocator, grammar.terminals[idx]);
                }
            }

            return out.toOwnedSlice(allocator);
        }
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

        fn parseResult(self: *const @This(), tokens: []const Token) !ParseResult(Token) {
            const p       = Parser(Token).init(&self.grammar, &self.nullable, testing.allocator);
            const outcome = try p.parse(tokens);
            return ParseResult(Token).from(outcome, tokens, &self.grammar, testing.allocator);
        }
    };
}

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

// ── Test 1: success ───────────────────────────────────────────────────────────

test "ParseResult: successful parse" {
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

    var result = try ts.parseResult(&.{.a});
    defer result.deinit();

    try testing.expect(result.isSuccess());
    try testing.expectEqual(@as(usize, 0), result.expected.len);
}

// ── Test 2: wrong token at start ──────────────────────────────────────────────

test "ParseResult: wrong token — expected and found are correct" {
    // Grammar: S → 'a'
    // Input: [.b]  — wrong token at position 0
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

    var result = try ts.parseResult(&.{.b});
    defer result.deinit();

    try testing.expect(!result.isSuccess());
    try testing.expectEqual(@as(u32, 0), result.error_position);
    try testing.expectEqual(@as(usize, 1), result.expected.len);
    try testing.expectEqual(Token.a, result.expected[0]);
    try testing.expectEqual(Token.b, result.found.?);
}

// ── Test 3: unexpected end of input ──────────────────────────────────────────

test "ParseResult: input too short — expected token, found end of input" {
    // Grammar: S → 'a' 'b'
    // Input: [.a]  — truncated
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

    var result = try ts.parseResult(&.{.a});
    defer result.deinit();

    try testing.expect(!result.isSuccess());
    try testing.expectEqual(@as(u32, 1), result.error_position);
    try testing.expectEqual(@as(usize, 1), result.expected.len);
    try testing.expectEqual(Token.b, result.expected[0]);
    try testing.expect(result.found == null); // end of input
}

// ── Test 4: input too long ────────────────────────────────────────────────────

test "ParseResult: input too long — expected end of input" {
    // Grammar: S → 'a'
    // Input: [.a, .a] — extra token
    // After scanning the first .a, set 1 contains only the complete item
    // [S → 'a' •, 0].  It has no active items waiting for a terminal, so
    // no scan items are staged for set 2.  Set 2 is empty.
    // Furthest non-empty set = 1; expected = {} (no terminals expected) →
    // renders as "expected end of input".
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

    var result = try ts.parseResult(&.{ .a, .a });
    defer result.deinit();

    try testing.expect(!result.isSuccess());
    try testing.expectEqual(@as(u32, 1), result.error_position);
    try testing.expectEqual(@as(usize, 0), result.expected.len); // "expected end of input"
    try testing.expectEqual(Token.a, result.found.?);            // the extra token
}

// ── Test 5: format output ─────────────────────────────────────────────────────

test "ParseResult: format renders correct error string" {
    // Grammar: S → 'a' 'b'
    // Input: [.a]  — truncated; error at position 1, expected .b, found end of input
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

    var result = try ts.parseResult(&.{.a});
    defer result.deinit();

    var buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "{f}", .{result});

    // The rendered message must contain the position and the expected token.
    try testing.expect(std.mem.indexOf(u8, msg, "1") != null);     // position
    try testing.expect(std.mem.indexOf(u8, msg, "b") != null);     // expected token name
    try testing.expect(std.mem.indexOf(u8, msg, "end of input") != null); // found
}

// ── Test 6: multiple expected tokens ─────────────────────────────────────────

test "ParseResult: multiple expected tokens are deduplicated" {
    // Grammar:
    //   S → 'a' | 'b' | 'c'
    // Input: [.d] — none of the alternatives match
    // At set 0, items [S → • 'a', 0], [S → • 'b', 0], [S → • 'c', 0] are
    // all active.  Expected = {.a, .b, .c} — three distinct tokens.
    const Token = enum { a, b, c, d };

    var ts = try setup(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            const tb = Symbol.terminal(try b.addTerminal(.b));
            const tc = Symbol.terminal(try b.addTerminal(.c));
            try b.addRule(s, &.{ta});
            try b.addRule(s, &.{tb});
            try b.addRule(s, &.{tc});
            return s;
        }
    }.build);
    defer ts.deinit();

    var result = try ts.parseResult(&.{.d});
    defer result.deinit();

    try testing.expect(!result.isSuccess());
    try testing.expectEqual(@as(usize, 3), result.expected.len);
    // All three alternatives expected; order matches rule definition order.
    try testing.expectEqual(Token.a, result.expected[0]);
    try testing.expectEqual(Token.b, result.expected[1]);
    try testing.expectEqual(Token.c, result.expected[2]);
    try testing.expectEqual(Token.d, result.found.?);
}
