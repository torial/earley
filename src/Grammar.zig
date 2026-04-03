//! A compiled, read-only context-free grammar.
//!
//! ## Concepts
//!
//! A **context-free grammar** (CFG) is a set of *production rules*. Each rule
//! has the form:
//!
//!     Nonterminal → Symbol Symbol … Symbol
//!
//! where each Symbol is either:
//!   - a **terminal**: a concrete token from the input (e.g. `+`, `42`, `if`)
//!   - a **nonterminal**: the name of another rule (e.g. `Expr`, `Statement`)
//!
//! The grammar has a designated **start symbol** — the nonterminal that must
//! match the entire input for the parse to succeed.
//!
//! ## This module
//!
//! `Grammar` is the compiled, immutable form. You build one via `GrammarBuilder`
//! and then call `.compile(allocator)`. The result is owned by the caller and
//! must be released with `.deinit(allocator)`.
//!
//! The `Grammar` type is parameterised on `Token`, which must be a non-void
//! type whose values can be compared for equality. Typically this is an enum
//! whose variants name the token *kinds* produced by your lexer:
//!
//!     const MyToken = enum { plus, minus, number, lparen, rparen };
//!
//! ## Limits
//!
//! These limits are checked at compile time when using the comptime DSL and at
//! runtime when using `GrammarBuilder`:
//!
//!   - Max nonterminals:  65 535  (fits in u16)
//!   - Max rules:         65 535  (fits in u16)
//!   - Max RHS length:       255  (fits in u8)
//!   - Max total symbols: 16 777 215 (fits in u24, stored as u32 offset)

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

// ── Public limits ─────────────────────────────────────────────────────────────

pub const max_nonterminals = std.math.maxInt(u16);
pub const max_rules = std.math.maxInt(u16);
pub const max_rhs_len = std.math.maxInt(u8);

// ── Symbol ────────────────────────────────────────────────────────────────────

/// A single symbol on the right-hand side of a rule.
///
/// Symbols are stored as tagged u32s: the high bit discriminates terminal from
/// nonterminal, and the low 31 bits carry the index.
///
/// We use a plain `packed struct` rather than a tagged union so that arrays of
/// symbols are flat in memory (no padding, no pointers).
pub const Symbol = packed struct(u32) {
    index: u31,
    /// `false` = nonterminal (refers to another rule by index)
    /// `true`  = terminal    (refers to a token kind by index)
    is_terminal: bool,

    pub fn terminal(index: u31) Symbol {
        return .{ .index = index, .is_terminal = true };
    }

    pub fn nonterminal(index: u31) Symbol {
        return .{ .index = index, .is_terminal = false };
    }

    pub fn eql(a: Symbol, b: Symbol) bool {
        return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
    }
};

// ── Rule ──────────────────────────────────────────────────────────────────────

/// One production rule: `lhs → rhs[0] rhs[1] … rhs[len-1]`.
///
/// The RHS symbols are stored in a flat `symbol_buf` slice owned by the
/// `Grammar`; `rhs_start` and `rhs_len` index into that slice.  This avoids
/// a slice-of-slices allocation and keeps cache locality high when scanning
/// rules in order.
pub const Rule = struct {
    /// Index of the left-hand-side nonterminal.
    lhs: u16,
    /// Offset into `Grammar.symbol_buf` where the RHS symbols begin.
    rhs_start: u32,
    /// Number of symbols in the RHS.  Zero means this is an ε-rule (the
    /// nonterminal can derive the empty string).
    rhs_len: u8,
};

// ── Grammar ───────────────────────────────────────────────────────────────────

/// A compiled, read-only grammar parameterised on a token type.
///
/// `Token` must satisfy:
///   - it is not `void`
///   - `std.meta.eql` works on it  (true for enums, integers, and packed structs
///     with integer backing; for anything else supply a custom `eqlFn`)
///
/// After construction via `GrammarBuilder.compile`, this value is immutable and
/// may be shared across threads without synchronisation.
pub fn Grammar(comptime Token: type) type {
    // Validate Token at comptime.
    comptime {
        if (Token == void) @compileError("Grammar: Token type must not be void");
        // Single-variant enums (and other zero-sized types) carry no
        // information and cannot represent distinct terminal symbols.
        if (@sizeOf(Token) == 0) @compileError(
            "Grammar: Token type '" ++ @typeName(Token) ++ "' has size 0. " ++
                "Single-variant enums are not valid token types — a lexer " ++
                "must be able to produce at least two distinct token kinds.",
        );
        // Ensure we can compare tokens.  If the type has a custom eql we'll use
        // it; otherwise we fall back to std.meta.eql which works for enums and
        // integers.
        if (!@hasDecl(Token, "eql") and @typeInfo(Token) == .@"struct") {
            @compileError(
                "Grammar: Token type '" ++ @typeName(Token) ++
                    "' is a struct but has no `pub fn eql(a: Token, b: Token) bool`. " ++
                    "Add one, or use an enum/integer token type.",
            );
        }
    }

    return struct {
        const Self = @This();

        // ── Stored data ───────────────────────────────────────────────────────

        /// All rules in definition order.
        rules: []const Rule,

        /// Flat buffer of all RHS symbols for all rules.
        /// Rule `i` uses `symbol_buf[rules[i].rhs_start..][0..rules[i].rhs_len]`.
        symbol_buf: []const Symbol,

        /// Maps each terminal index to the `Token` value it represents.
        /// `terminals[i]` is the token that `Symbol.terminal(i)` matches.
        terminals: []const Token,

        /// Maps each nonterminal index to its human-readable name.
        /// Used only for error messages and debugging.
        nonterminal_names: []const []const u8,

        /// The index (into `nonterminal_names` / the nonterminal address space)
        /// of the start symbol.
        start: u16,

        /// For each nonterminal `n`, `rules_by_nt[n]` is the slice of rule
        /// indices (into `rules`) whose LHS is `n`.  Stored as a flattened
        /// array + index to avoid a slice-of-slices.
        rules_by_nt: []const u32, // flattened rule indices
        rules_by_nt_start: []const u32, // rules_by_nt_start[n]..rules_by_nt_start[n+1]

        /// True when all slices are backed by comptime-allocated (rodata) memory
        /// produced by `defineGrammar`.  When set, `deinit` is a safe no-op —
        /// there is no heap memory to free.
        comptime_backed: bool = false,

        // ── Helpers ───────────────────────────────────────────────────────────

        /// Returns the RHS symbol slice for rule `rule_idx`.
        pub fn rhs(self: Self, rule_idx: u16) []const Symbol {
            const r = self.rules[rule_idx];
            return self.symbol_buf[r.rhs_start..][0..r.rhs_len];
        }

        /// Returns all rule indices whose LHS is nonterminal `nt`.
        pub fn rulesFor(self: Self, nt: u16) []const u32 {
            const lo = self.rules_by_nt_start[nt];
            const hi = self.rules_by_nt_start[nt + 1];
            return self.rules_by_nt[lo..hi];
        }

        /// Returns true if `tok` matches the terminal at `sym`.
        pub fn matchesTerminal(self: Self, sym: Symbol, tok: Token) bool {
            assert(sym.is_terminal);
            const expected = self.terminals[sym.index];
            if (@hasDecl(Token, "eql")) return Token.eql(expected, tok);
            return std.meta.eql(expected, tok);
        }

        /// Returns the name of a nonterminal (for diagnostics).
        pub fn ntName(self: Self, nt: u16) []const u8 {
            return self.nonterminal_names[nt];
        }

        /// Returns the number of nonterminals in this grammar.
        pub fn ntCount(self: Self) u16 {
            return @intCast(self.nonterminal_names.len);
        }

        /// Returns the number of rules in this grammar.
        pub fn ruleCount(self: Self) u16 {
            return @intCast(self.rules.len);
        }

        /// Release all memory allocated by `GrammarBuilder.compile`.
        ///
        /// No-op when `comptime_backed` is true — comptime grammars are backed
        /// by rodata and have no heap allocations to free.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.comptime_backed) return;
            allocator.free(self.rules);
            allocator.free(self.symbol_buf);
            allocator.free(self.terminals);
            for (self.nonterminal_names) |name| allocator.free(name);
            allocator.free(self.nonterminal_names);
            allocator.free(self.rules_by_nt);
            allocator.free(self.rules_by_nt_start);
        }
    };
}

// ── GrammarBuilder ────────────────────────────────────────────────────────────

/// Constructs a `Grammar` incrementally at runtime.
///
/// ## Usage
///
/// ```zig
/// var b = GrammarBuilder(MyToken).init(allocator);
/// defer b.deinit();
///
/// const expr = try b.addNonterminal("Expr");
/// const term = try b.addNonterminal("Term");
/// const plus = try b.addTerminal(.plus);
///
/// try b.addRule(expr, &.{ .nonterminal(expr), .terminal(plus), .nonterminal(term) });
/// try b.addRule(expr, &.{ .nonterminal(term) });
///
/// var g = try b.compile(expr, allocator);
/// defer g.deinit(allocator);
/// ```
pub fn GrammarBuilder(comptime Token: type) type {
    return struct {
        const Self = @This();
        const G = Grammar(Token);

        allocator: Allocator,

        // Accumulated nonterminals and their names.
        nt_names: std.ArrayListUnmanaged([]u8),

        // Accumulated terminals (token values).
        terminal_values: std.ArrayListUnmanaged(Token),

        // Accumulated rules (lhs + rhs symbols).
        rules: std.ArrayListUnmanaged(BuildRule),

        const BuildRule = struct {
            lhs: u16,
            rhs: []Symbol, // owned slice
        };

        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .nt_names = .empty,
                .terminal_values = .empty,
                .rules = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.nt_names.items) |name| self.allocator.free(name);
            self.nt_names.deinit(self.allocator);
            self.terminal_values.deinit(self.allocator);
            for (self.rules.items) |r| self.allocator.free(r.rhs);
            self.rules.deinit(self.allocator);
        }

        /// Register a nonterminal and return its index.
        /// Duplicate names are allowed (returns the same index for the same name).
        pub fn addNonterminal(self: *Self, name: []const u8) !u16 {
            // Check for existing nonterminal with this name.
            for (self.nt_names.items, 0..) |existing, i| {
                if (std.mem.eql(u8, existing, name)) return @intCast(i);
            }
            if (self.nt_names.items.len >= max_nonterminals)
                return error.TooManyNonterminals;
            const owned = try self.allocator.dupe(u8, name);
            const idx: u16 = @intCast(self.nt_names.items.len);
            try self.nt_names.append(self.allocator, owned);
            return idx;
        }

        /// Register a terminal token value and return its index.
        /// Duplicate token values are de-duplicated.
        pub fn addTerminal(self: *Self, tok: Token) !u31 {
            for (self.terminal_values.items, 0..) |existing, i| {
                const matches = if (@hasDecl(Token, "eql"))
                    Token.eql(existing, tok)
                else
                    std.meta.eql(existing, tok);
                if (matches) return @intCast(i);
            }
            const idx: u31 = @intCast(self.terminal_values.items.len);
            try self.terminal_values.append(self.allocator, tok);
            return idx;
        }

        /// Add a production rule.  The `rhs` slice is copied.
        pub fn addRule(self: *Self, lhs: u16, rhs_syms: []const Symbol) !void {
            if (self.rules.items.len >= max_rules)
                return error.TooManyRules;
            if (rhs_syms.len > max_rhs_len)
                return error.RhsTooLong;
            const owned_rhs = try self.allocator.dupe(Symbol, rhs_syms);
            try self.rules.append(self.allocator, .{ .lhs = lhs, .rhs = owned_rhs });
        }

        /// Compile the accumulated definitions into an immutable `Grammar`.
        ///
        /// All returned memory is allocated from `dest_allocator` and owned by
        /// the caller.  The `GrammarBuilder` itself can be deinitialized after
        /// this call.
        pub fn compile(self: *Self, start: u16, dest_allocator: Allocator) !G {
            const nt_count: u16 = @intCast(self.nt_names.items.len);
            const rule_count: u16 = @intCast(self.rules.items.len);

            if (start >= nt_count) return error.InvalidStartSymbol;

            // ── Flatten rules into Rule + symbol_buf ──────────────────────────
            var total_syms: usize = 0;
            for (self.rules.items) |r| total_syms += r.rhs.len;

            const rules_out = try dest_allocator.alloc(Rule, rule_count);
            errdefer dest_allocator.free(rules_out);

            const sym_buf = try dest_allocator.alloc(Symbol, total_syms);
            errdefer dest_allocator.free(sym_buf);

            var sym_cursor: u32 = 0;
            for (self.rules.items, 0..) |r, i| {
                rules_out[i] = .{
                    .lhs = r.lhs,
                    .rhs_start = sym_cursor,
                    .rhs_len = @intCast(r.rhs.len),
                };
                @memcpy(sym_buf[sym_cursor..][0..r.rhs.len], r.rhs);
                sym_cursor += @intCast(r.rhs.len);
            }

            // ── Copy terminal values ──────────────────────────────────────────
            const terminals_out = try dest_allocator.dupe(Token, self.terminal_values.items);
            errdefer dest_allocator.free(terminals_out);

            // ── Copy nonterminal names ────────────────────────────────────────
            const names_out = try dest_allocator.alloc([]u8, nt_count);
            errdefer {
                for (names_out) |n| dest_allocator.free(n);
                dest_allocator.free(names_out);
            }
            for (self.nt_names.items, 0..) |name, i| {
                names_out[i] = try dest_allocator.dupe(u8, name);
            }

            // ── Build rules_by_nt index (CSR format) ──────────────────────────
            //
            // CSR = Compressed Sparse Row, the same layout used in sparse
            // matrices and in std.zig.Ast's extra_data.  We store:
            //   rules_by_nt_start[n] .. rules_by_nt_start[n+1]  →  rule indices for nt n
            //
            // First pass: count rules per nonterminal.
            const rbn_start = try dest_allocator.alloc(u32, nt_count + 1);
            errdefer dest_allocator.free(rbn_start);
            @memset(rbn_start, 0);

            for (rules_out) |r| rbn_start[r.lhs] += 1;

            // Prefix-sum to turn counts into start offsets.
            var acc: u32 = 0;
            for (rbn_start) |*s| {
                const count = s.*;
                s.* = acc;
                acc += count;
            }
            // rbn_start[nt_count] is now total rule count — leave it as the sentinel.

            // Second pass: fill the flattened rule-index array.
            const rbn = try dest_allocator.alloc(u32, rule_count);
            errdefer dest_allocator.free(rbn);

            // Temporary cursor array (we'll reuse rbn_start after resetting it below).
            var cursors = try dest_allocator.alloc(u32, nt_count);
            defer dest_allocator.free(cursors);
            @memcpy(cursors, rbn_start[0..nt_count]);

            for (rules_out, 0..) |r, i| {
                rbn[cursors[r.lhs]] = @intCast(i);
                cursors[r.lhs] += 1;
            }

            return G{
                .rules = rules_out,
                .symbol_buf = sym_buf,
                .terminals = terminals_out,
                .nonterminal_names = @ptrCast(names_out),
                .start = start,
                .rules_by_nt = rbn,
                .rules_by_nt_start = rbn_start,
            };
        }
    };
}

// ── Tests ─────────────────────────────────────────────────────────────────────

test "Symbol packing" {
    const t = Symbol.terminal(42);
    const nt = Symbol.nonterminal(7);
    try std.testing.expect(t.is_terminal);
    try std.testing.expect(!nt.is_terminal);
    try std.testing.expectEqual(@as(u31, 42), t.index);
    try std.testing.expectEqual(@as(u31, 7), nt.index);
    try std.testing.expect(t.eql(Symbol.terminal(42)));
    try std.testing.expect(!t.eql(nt));
}

test "GrammarBuilder: simple arithmetic grammar" {
    // Grammar:
    //   Sum  → Sum '+' Product
    //   Sum  → Product
    //   Product → Product '*' Factor
    //   Product → Factor
    //   Factor  → '(' Sum ')'
    //   Factor  → 'n'           (a number literal)
    const allocator = std.testing.allocator;

    const Token = enum { plus, star, lparen, rparen, n };

    var builder = GrammarBuilder(Token).init(allocator);
    defer builder.deinit();

    const sum = try builder.addNonterminal("Sum");
    const product = try builder.addNonterminal("Product");
    const factor = try builder.addNonterminal("Factor");

    const t_plus = Symbol.terminal(try builder.addTerminal(.plus));
    const t_star = Symbol.terminal(try builder.addTerminal(.star));
    const t_lp = Symbol.terminal(try builder.addTerminal(.lparen));
    const t_rp = Symbol.terminal(try builder.addTerminal(.rparen));
    const t_n = Symbol.terminal(try builder.addTerminal(.n));

    const nt_sum = Symbol.nonterminal(sum);
    const nt_prod = Symbol.nonterminal(product);
    const nt_fac = Symbol.nonterminal(factor);

    // Sum → Sum + Product
    try builder.addRule(sum, &.{ nt_sum, t_plus, nt_prod });
    // Sum → Product
    try builder.addRule(sum, &.{nt_prod});
    // Product → Product * Factor
    try builder.addRule(product, &.{ nt_prod, t_star, nt_fac });
    // Product → Factor
    try builder.addRule(product, &.{nt_fac});
    // Factor → ( Sum )
    try builder.addRule(factor, &.{ t_lp, nt_sum, t_rp });
    // Factor → n
    try builder.addRule(factor, &.{t_n});

    var g = try builder.compile(sum, allocator);
    defer g.deinit(allocator);

    try std.testing.expectEqual(@as(u16, 3), g.ntCount());
    try std.testing.expectEqual(@as(u16, 6), g.ruleCount());
    try std.testing.expectEqualStrings("Sum", g.ntName(sum));
    try std.testing.expectEqualStrings("Product", g.ntName(product));

    // Sum has 2 rules; Product has 2; Factor has 2.
    try std.testing.expectEqual(@as(usize, 2), g.rulesFor(sum).len);
    try std.testing.expectEqual(@as(usize, 2), g.rulesFor(product).len);
    try std.testing.expectEqual(@as(usize, 2), g.rulesFor(factor).len);

    // Check RHS of Sum → Sum + Product (rule index 0)
    const rhs0 = g.rhs(0);
    try std.testing.expectEqual(@as(usize, 3), rhs0.len);
    try std.testing.expect(!rhs0[0].is_terminal); // Sum
    try std.testing.expect(rhs0[1].is_terminal);  // +
    try std.testing.expect(!rhs0[2].is_terminal); // Product

    // Verify terminal matching
    try std.testing.expect(g.matchesTerminal(rhs0[1], .plus));
    try std.testing.expect(!g.matchesTerminal(rhs0[1], .star));
}

test "GrammarBuilder: epsilon rule" {
    const allocator = std.testing.allocator;
    // Note: single-variant enums have size 0 and are rejected at comptime.
    // Use at least two variants so the type carries meaningful information.
    const Token = enum { x, eof };

    var builder = GrammarBuilder(Token).init(allocator);
    defer builder.deinit();

    const a = try builder.addNonterminal("A");
    const t_x = Symbol.terminal(try builder.addTerminal(.x));

    try builder.addRule(a, &.{t_x}); // A → x
    try builder.addRule(a, &.{});    // A → ε  (empty RHS)

    var g = try builder.compile(a, allocator);
    defer g.deinit(allocator);

    try std.testing.expectEqual(@as(u16, 2), g.ruleCount());
    try std.testing.expectEqual(@as(u8, 0), g.rules[1].rhs_len); // second rule is ε
}

test "GrammarBuilder: duplicate nonterminal returns same index" {
    const allocator = std.testing.allocator;
    const Token = enum { x, eof };

    var builder = GrammarBuilder(Token).init(allocator);
    defer builder.deinit();

    const a1 = try builder.addNonterminal("Foo");
    const a2 = try builder.addNonterminal("Foo");
    try std.testing.expectEqual(a1, a2);
}
