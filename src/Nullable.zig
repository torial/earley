//! Aycock-Horspool nullable preprocessing.
//!
//! ## The problem this solves
//!
//! A nonterminal is **nullable** if it can derive the empty string (ε):
//!
//!   - Direct:   `A → ε`
//!   - Indirect: `A → B`, `B → ε`
//!   - Mutual:   `A → B`, `B → A | ε`
//!   - Composed: `A → B C` where both B and C are nullable
//!
//! Earley's 1970 paper has a known bug with nullable nonterminals.  The naive
//! fix — "only predict if the item is not already in the set" — breaks subtle
//! cases where a nullable symbol appears in the middle of a rule's RHS.
//!
//! ## The fix: precompute, then inject
//!
//! Aycock and Horspool (2002) solve this cleanly by separating the concern
//! from the runtime chart algorithm entirely:
//!
//!  1. **At grammar compile time**: compute the full set of nullable
//!     nonterminals via fixed-point iteration.  Also flag which *rules* have a
//!     fully-nullable RHS.
//!
//!  2. **At parse time** (in the predictor): when we predict nonterminal A and
//!     A is nullable, immediately add the "spontaneous completion" item — the
//!     item with the dot advanced past A — to the *same* Earley set (consuming
//!     no input).  This is handled by `Parser` using the results computed here.
//!
//! This module is responsible for step 1 only.  The result is two flat
//! arrays that the `Parser` can consult in O(1) per lookup:
//!
//!   - `nt_nullable`:   bit i is set iff nonterminal i is nullable
//!   - `rule_nullable`: entry i is true iff every symbol in rule i's RHS is
//!                      nullable (i.e. the entire rule can derive ε)
//!
//! ## Fixed-point algorithm
//!
//! ```
//! nullable ← { nt : nt has a rule with empty RHS }
//! repeat
//!     for each rule  lhs → s₀ s₁ … sₙ
//!         if every sᵢ is a nonterminal in nullable
//!             nullable ← nullable ∪ { lhs }
//! until no change
//! ```
//!
//! Termination is guaranteed: we only ever add to `nullable`, and there are
//! finitely many nonterminals.
//!
//! ## Reference
//!
//! Aycock, J. and Horspool, R.N. (2002). "Practical Earley Parsing."
//! The Computer Journal, 45(6), pp. 620–630.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Grammar = @import("Grammar.zig").Grammar;

/// Precomputed nullable information for a grammar.
///
/// Call `compute(grammar, allocator)` to produce one of these.
/// Release with `deinit(allocator)` when done.
///
/// This value is read-only after construction and may be shared across
/// `Parser` instances that use the same grammar.
pub fn Nullable(comptime Token: type) type {
    _ = Token; // Nullable storage is Token-agnostic; Token parameterises only
               // `compute`, which takes a Grammar(Token).  We keep the parameter
               // so that `Nullable(Token)` and `Grammar(Token)` pair naturally at
               // call sites without requiring an explicit cast.
    return struct {
        const Self = @This();

        /// Bit i is set iff nonterminal i can derive the empty string.
        nt_nullable: std.DynamicBitSet,

        /// rule_nullable[i] is true iff *every* symbol in rule i's RHS is
        /// nullable — meaning the entire rule can silently produce nothing.
        ///
        /// Note: an ε-rule (empty RHS) trivially satisfies this, so
        /// `rule_nullable[i] == true` for all ε-rules.
        rule_nullable: []bool,

        // ── Queries ───────────────────────────────────────────────────────────

        /// Returns true if nonterminal `nt` can derive the empty string.
        pub fn isNtNullable(self: Self, nt: u16) bool {
            return self.nt_nullable.isSet(nt);
        }

        /// Returns true if every symbol in rule `rule_idx`'s RHS is nullable,
        /// meaning the rule itself can derive ε.
        pub fn isRuleNullable(self: Self, rule_idx: u16) bool {
            return self.rule_nullable[rule_idx];
        }

        /// Returns true if the symbol `sym` is nullable.
        /// Terminals are never nullable; nonterminals are looked up in the
        /// precomputed set.
        pub fn isSymbolNullable(self: Self, sym: @import("Grammar.zig").Symbol) bool {
            if (sym.is_terminal) return false;
            return self.isNtNullable(@intCast(sym.index));
        }

        // ── Lifecycle ─────────────────────────────────────────────────────────

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.nt_nullable.deinit();
            allocator.free(self.rule_nullable);
        }
    };
}

/// Compute nullable information for `grammar`.
///
/// Allocates two structures:
///   - a `DynamicBitSet` of length `grammar.ntCount()`
///   - a `[]bool` of length `grammar.ruleCount()`
///
/// Both are owned by the returned `Nullable` and freed by `.deinit(allocator)`.
pub fn compute(comptime Token: type, grammar: Grammar(Token), allocator: Allocator) !Nullable(Token) {
    const nt_count = grammar.ntCount();
    const rule_count = grammar.ruleCount();

    // ── Initialise result storage ─────────────────────────────────────────────

    var nt_nullable = try std.DynamicBitSet.initEmpty(allocator, nt_count);
    errdefer nt_nullable.deinit();

    const rule_nullable = try allocator.alloc(bool, rule_count);
    errdefer allocator.free(rule_nullable);
    @memset(rule_nullable, false);

    // ── Seed: ε-rules make their LHS immediately nullable ─────────────────────
    //
    // A rule `A → ε` (rhs_len == 0) is a direct ε-rule.  Mark it and its LHS
    // without waiting for the main loop.

    for (grammar.rules, 0..) |rule, i| {
        if (rule.rhs_len == 0) {
            rule_nullable[i] = true;
            nt_nullable.set(rule.lhs);
        }
    }

    // ── Fixed-point iteration ─────────────────────────────────────────────────
    //
    // Each pass through the rules may reveal new nullable nonterminals (because
    // a rule's RHS symbols might themselves have just become nullable).  We
    // repeat until a full pass finds no new information.
    //
    // Worst-case iterations: one per nonterminal (each iteration adds at least
    // one new nullable nonterminal or terminates).  In practice grammars are
    // shallow and this converges in 2-3 passes.

    var changed = true;
    while (changed) {
        changed = false;

        for (grammar.rules, 0..) |rule, i| {
            // Skip rules already known to be nullable.
            if (rule_nullable[i]) continue;

            // Check whether every symbol in this rule's RHS is nullable.
            // A terminal is never nullable; a nonterminal is nullable iff it is
            // already in our set.
            const rhs = grammar.rhs(@intCast(i));
            const all_nullable = for (rhs) |sym| {
                if (sym.is_terminal) break false;          // terminals block nullability
                if (!nt_nullable.isSet(sym.index)) break false; // unknown nonterminal
            } else true; // loop completed without breaking → all symbols nullable

            if (all_nullable) {
                rule_nullable[i] = true;
                // If the LHS is not yet known to be nullable, record it and
                // signal that another pass is needed.
                if (!nt_nullable.isSet(rule.lhs)) {
                    nt_nullable.set(rule.lhs);
                    changed = true;
                }
            }
        }
    }

    return Nullable(Token){
        .nt_nullable = nt_nullable,
        .rule_nullable = rule_nullable,
    };
}

// ── Tests ─────────────────────────────────────────────────────────────────────
//
// Each test targets a specific nullable pattern.  We cover every case that
// has historically caused bugs in Earley implementations.

const testing = std.testing;
const GrammarBuilder = @import("Grammar.zig").GrammarBuilder;
const Symbol = @import("Grammar.zig").Symbol;

// Convenience: build a grammar and compute its nullable info in one call.
fn TestGrammar(comptime Token: type) type {
    return struct {
        grammar: Grammar(Token),
        nullable: Nullable(Token),

        fn deinit(self: *@This()) void {
            self.grammar.deinit(testing.allocator);
            self.nullable.deinit(testing.allocator);
        }
    };
}

fn buildAndCompute(
    comptime Token: type,
    build_fn: fn (*GrammarBuilder(Token)) anyerror!u16,
) !TestGrammar(Token) {
    var builder = GrammarBuilder(Token).init(testing.allocator);
    defer builder.deinit();
    const start = try build_fn(&builder);
    const grammar = try builder.compile(start, testing.allocator);
    const nullable = try compute(Token, grammar, testing.allocator);
    return .{ .grammar = grammar, .nullable = nullable };
}

// ── Test 1: direct ε-rule ─────────────────────────────────────────────────────

test "nullable: direct epsilon rule" {
    // Grammar: A → ε | 'x'
    // A is nullable; 'x' is a terminal and never nullable.
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a = try b.addNonterminal("A");
            const tx = Symbol.terminal(try b.addTerminal(.x));
            try b.addRule(a, &.{tx}); // A → x
            try b.addRule(a, &.{});   // A → ε
            return a;
        }
    }.build);
    defer tg.deinit();

    // The nonterminal A is nullable.
    try testing.expect(tg.nullable.isNtNullable(0)); // A

    // The ε-rule (index 1) is nullable; the x-rule (index 0) is not.
    try testing.expect(!tg.nullable.isRuleNullable(0)); // A → x
    try testing.expect(tg.nullable.isRuleNullable(1));  // A → ε
}

// ── Test 2: indirect nullable ─────────────────────────────────────────────────

test "nullable: indirect — A → B, B → epsilon" {
    // Grammar: A → B, B → ε
    // B is directly nullable; A is nullable because its only rule's RHS (B) is
    // nullable.
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a = try b.addNonterminal("A");
            const bb = try b.addNonterminal("B");
            const nt_b = Symbol.nonterminal(bb);
            try b.addRule(a, &.{nt_b}); // A → B
            try b.addRule(bb, &.{});    // B → ε
            return a;
        }
    }.build);
    defer tg.deinit();

    try testing.expect(tg.nullable.isNtNullable(0)); // A is nullable
    try testing.expect(tg.nullable.isNtNullable(1)); // B is nullable
}

// ── Test 3: mutual nullable ───────────────────────────────────────────────────

test "nullable: mutual — A → B, B → A | epsilon" {
    // Grammar: A → B
    //          B → A | ε
    // B is directly nullable (via B → ε).
    // A is nullable because A → B and B is nullable.
    // The fixed-point must handle the cycle A → B → A correctly.
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a = try b.addNonterminal("A");
            const bb = try b.addNonterminal("B");
            const nt_a = Symbol.nonterminal(a);
            const nt_b = Symbol.nonterminal(bb);
            try b.addRule(a, &.{nt_b});  // A → B
            try b.addRule(bb, &.{nt_a}); // B → A
            try b.addRule(bb, &.{});     // B → ε
            return a;
        }
    }.build);
    defer tg.deinit();

    try testing.expect(tg.nullable.isNtNullable(0)); // A
    try testing.expect(tg.nullable.isNtNullable(1)); // B
}

// ── Test 4: composed nullable ─────────────────────────────────────────────────

test "nullable: composed — A → B C, B → epsilon, C → epsilon" {
    // Grammar: A → B C
    //          B → ε
    //          C → ε
    // Neither B nor C is directly noted in the seed pass as non-nullable, but
    // both get marked nullable in the first iteration, causing A → B C to
    // become nullable in the second iteration.
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a  = try b.addNonterminal("A");
            const bb = try b.addNonterminal("B");
            const c  = try b.addNonterminal("C");
            const nt_b = Symbol.nonterminal(bb);
            const nt_c = Symbol.nonterminal(c);
            try b.addRule(a, &.{ nt_b, nt_c }); // A → B C
            try b.addRule(bb, &.{});              // B → ε
            try b.addRule(c, &.{});               // C → ε
            return a;
        }
    }.build);
    defer tg.deinit();

    try testing.expect(tg.nullable.isNtNullable(0)); // A
    try testing.expect(tg.nullable.isNtNullable(1)); // B
    try testing.expect(tg.nullable.isNtNullable(2)); // C
    // The single rule A → B C (index 0) is nullable.
    try testing.expect(tg.nullable.isRuleNullable(0));
}

// ── Test 5: terminal blocks nullable ─────────────────────────────────────────

test "nullable: terminal in RHS blocks nullability" {
    // Grammar: A → B 'x' C
    //          B → ε
    //          C → ε
    // Even though B and C are nullable, the terminal 'x' in the middle
    // prevents A from being nullable.
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a  = try b.addNonterminal("A");
            const bb = try b.addNonterminal("B");
            const c  = try b.addNonterminal("C");
            const tx   = Symbol.terminal(try b.addTerminal(.x));
            const nt_b = Symbol.nonterminal(bb);
            const nt_c = Symbol.nonterminal(c);
            try b.addRule(a, &.{ nt_b, tx, nt_c }); // A → B x C
            try b.addRule(bb, &.{});                  // B → ε
            try b.addRule(c, &.{});                   // C → ε
            return a;
        }
    }.build);
    defer tg.deinit();

    try testing.expect(!tg.nullable.isNtNullable(0)); // A is NOT nullable
    try testing.expect(tg.nullable.isNtNullable(1));  // B is nullable
    try testing.expect(tg.nullable.isNtNullable(2));  // C is nullable
    try testing.expect(!tg.nullable.isRuleNullable(0)); // A → B x C: not nullable
}

// ── Test 6: grammar with no nullable nonterminals ────────────────────────────

test "nullable: fully non-nullable grammar" {
    // Grammar: S → 'a' | 'b'
    // No ε-rules anywhere.  All nonterminals and all rules are non-nullable.
    const Token = enum { a, b };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const s  = try b.addNonterminal("S");
            const ta = Symbol.terminal(try b.addTerminal(.a));
            const tb = Symbol.terminal(try b.addTerminal(.b));
            try b.addRule(s, &.{ta}); // S → a
            try b.addRule(s, &.{tb}); // S → b
            return s;
        }
    }.build);
    defer tg.deinit();

    try testing.expect(!tg.nullable.isNtNullable(0)); // S
    try testing.expect(!tg.nullable.isRuleNullable(0));
    try testing.expect(!tg.nullable.isRuleNullable(1));
}

// ── Test 7: isSymbolNullable helper ──────────────────────────────────────────

test "nullable: isSymbolNullable distinguishes terminals and nonterminals" {
    const Token = enum { x, eof };

    var tg = try buildAndCompute(Token, struct {
        fn build(b: *GrammarBuilder(Token)) !u16 {
            const a = try b.addNonterminal("A");
            try b.addRule(a, &.{});
            return a;
        }
    }.build);
    defer tg.deinit();

    const nt_a = Symbol.nonterminal(0);
    const t_x  = Symbol.terminal(0);

    try testing.expect(tg.nullable.isSymbolNullable(nt_a));  // nonterminal A is nullable
    try testing.expect(!tg.nullable.isSymbolNullable(t_x));  // terminals are never nullable
}
