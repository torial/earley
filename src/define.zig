//! Compile-time grammar construction via `defineGrammar`.
//!
//! ## Why comptime?
//!
//! `GrammarBuilder` builds a grammar at runtime, which requires an allocator
//! and produces heap-allocated slices.  For grammars that are fixed at compile
//! time — the common case in a compiler or parser library — all of that work
//! can be done once at compile time instead.  `defineGrammar` produces a
//! `Grammar(Token)` whose internal arrays are baked into the binary's read-only
//! data section.  No allocator is needed and no heap memory is ever touched.
//!
//! ## Usage
//!
//! Define two enums: one for your lexer tokens (as usual) and one for your
//! nonterminals.  Then describe the grammar as a `comptime` slice of rules:
//!
//! ```zig
//! const Token = enum { plus, star, lparen, rparen, n };
//! const NT    = enum { Sum, Product, Factor };
//!
//! const grammar = comptime earley.defineGrammar(Token, NT, .Sum, &.{
//!     .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum },     .{ .t = .plus }, .{ .nt = .Product } } },
//!     .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Product }                                       } },
//!     .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .star }, .{ .nt = .Factor  } } },
//!     .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Factor  }                                       } },
//!     .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .lparen }, .{ .nt = .Sum  }, .{ .t = .rparen  } } },
//!     .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .n      }                                       } },
//! });
//! ```
//!
//! The resulting `grammar` is a module-level constant.  Pass `&grammar` to
//! `Parser.init` and `computeNullable` exactly as you would a runtime grammar.
//!
//! **Do not call `.deinit()` on the result** — there is nothing to free.
//! (If called by accident, `Grammar.deinit` detects `comptime_backed = true`
//! and returns immediately.)
//!
//! ## NT enum constraints
//!
//! - Must be a plain enum (`@typeInfo(NT) == .@"enum"`)
//! - Variants are mapped to nonterminal indices by their declaration order
//!   (ordinal), not by their underlying integer values.  Simple auto-valued
//!   enums (`enum { A, B, C }`) therefore map to indices 0, 1, 2.
//! - The enum name of each variant becomes the nonterminal name used in
//!   diagnostics.

const std    = @import("std");
const Grammar = @import("Grammar.zig").Grammar;
const Rule    = @import("Grammar.zig").Rule;
const Symbol  = @import("Grammar.zig").Symbol;
const max_nonterminals = @import("Grammar.zig").max_nonterminals;
const max_rules        = @import("Grammar.zig").max_rules;
const max_rhs_len      = @import("Grammar.zig").max_rhs_len;

// ── DSL types ─────────────────────────────────────────────────────────────────

/// A symbol on the RHS of a `defineGrammar` rule.
///
/// Write terminal symbols as `.{ .t = .some_token }` and nonterminal
/// references as `.{ .nt = .SomeRule }`.  Zig infers the type from the
/// `rhs` field's declared type, so no explicit constructor is needed.
pub fn GrammarSym(comptime Token: type, comptime NT: type) type {
    return union(enum) {
        /// A terminal token value.
        t: Token,
        /// A nonterminal reference.
        nt: NT,
    };
}

/// One rule for `defineGrammar`.
///
/// Write as `.{ .lhs = .MyNT, .rhs = &.{ ... } }`.
/// Zig infers the type from the `rules` parameter of `defineGrammar`.
pub fn GrammarRule(comptime Token: type, comptime NT: type) type {
    return struct {
        lhs: NT,
        rhs: []const GrammarSym(Token, NT),
    };
}

// ── defineGrammar ─────────────────────────────────────────────────────────────

/// Build a `Grammar(Token)` entirely at compile time.
///
/// All parameters must be `comptime`-known (the function is always evaluated
/// at compile time).  Returns a grammar whose slices point into the binary's
/// read-only data — no allocator required, zero runtime overhead.
///
/// See the module doc-comment for a full example.
pub fn defineGrammar(
    comptime Token:     type,
    comptime NT:        type,
    comptime start:     NT,
    comptime rule_defs: []const GrammarRule(Token, NT),
) Grammar(Token) {
    // Large grammars with many token kinds require more comptime branches.
    // 10 M accommodates full-featured grammars; the actual work is O(rules × tokens).
    @setEvalBranchQuota(10_000_000);

    // ── Validation ────────────────────────────────────────────────────────
    comptime {
        if (@typeInfo(NT) != .@"enum")
            @compileError("defineGrammar: NT must be an enum type, got '" ++
                @typeName(NT) ++ "'");
        if (@typeInfo(NT).@"enum".fields.len == 0)
            @compileError("defineGrammar: NT enum must have at least one variant");
        if (@typeInfo(NT).@"enum".fields.len > max_nonterminals)
            @compileError("defineGrammar: NT enum exceeds max nonterminal count");
        if (rule_defs.len == 0)
            @compileError("defineGrammar: grammar must have at least one rule");
        if (rule_defs.len > max_rules)
            @compileError("defineGrammar: too many rules");
        for (rule_defs) |r| {
            if (r.rhs.len > max_rhs_len)
                @compileError("defineGrammar: a rule RHS exceeds max length");
        }
    }

    const G          = Grammar(Token);
    const nt_fields  = @typeInfo(NT).@"enum".fields;
    const nt_count: usize   = nt_fields.len;
    const rule_count: usize = rule_defs.len;

    // ── Count total RHS symbols ───────────────────────────────────────────
    const total_syms: usize = comptime blk: {
        var n: usize = 0;
        for (rule_defs) |r| n += r.rhs.len;
        break :blk n;
    };

    // ── Collect terminals ─────────────────────────────────────────────────
    //
    // Scan Token's enum fields in declaration order; mark which values appear
    // in any rule RHS.  This gives a compact, stable mapping:
    //   token field ordinal → terminal index in Grammar (skipping unused tokens).

    const tok_fields       = @typeInfo(Token).@"enum".fields;
    const tok_field_count: usize = tok_fields.len;

    const terms_used: [tok_field_count]bool = comptime blk: {
        var used = [_]bool{false} ** tok_field_count;
        for (rule_defs) |r| {
            for (r.rhs) |sym| {
                switch (sym) {
                    .t  => |tok| used[tokenOrdinal(Token, tok)] = true,
                    .nt => {},
                }
            }
        }
        break :blk used;
    };

    const term_count: usize = comptime blk: {
        var n: usize = 0;
        for (terms_used) |u| { if (u) n += 1; }
        break :blk n;
    };

    // tok_to_term[token_ordinal] = terminal index in Grammar.
    const tok_to_term: [tok_field_count]u31 = comptime blk: {
        var map: [tok_field_count]u31 = undefined;
        var idx: u31 = 0;
        for (&map, 0..) |*m, ord| {
            m.* = idx;
            if (terms_used[ord]) idx += 1;
        }
        break :blk map;
    };

    // ── Build the static arrays ───────────────────────────────────────────

    const terminals_arr: [term_count]Token = comptime blk: {
        var arr: [term_count]Token = undefined;
        var idx: usize = 0;
        for (terms_used, 0..) |used, ord| {
            if (used) {
                arr[idx] = @enumFromInt(tok_fields[ord].value);
                idx += 1;
            }
        }
        break :blk arr;
    };

    const nt_names_arr: [nt_count][]const u8 = comptime blk: {
        var arr: [nt_count][]const u8 = undefined;
        for (nt_fields, 0..) |f, i| arr[i] = f.name;
        break :blk arr;
    };

    const rules_arr: [rule_count]Rule = comptime blk: {
        var arr: [rule_count]Rule = undefined;
        var cursor: u32 = 0;
        for (rule_defs, 0..) |r, i| {
            arr[i] = .{
                .lhs       = @intCast(ntOrdinal(NT, r.lhs)),
                .rhs_start = cursor,
                .rhs_len   = @intCast(r.rhs.len),
            };
            cursor += @intCast(r.rhs.len);
        }
        break :blk arr;
    };

    const sym_arr: [total_syms]Symbol = comptime blk: {
        var arr: [total_syms]Symbol = undefined;
        var cursor: usize = 0;
        for (rule_defs) |r| {
            for (r.rhs) |sym| {
                arr[cursor] = switch (sym) {
                    .t  => |tok| Symbol.terminal(
                        tok_to_term[tokenOrdinal(Token, tok)],
                    ),
                    .nt => |n| Symbol.nonterminal(
                        @intCast(ntOrdinal(NT, n)),
                    ),
                };
                cursor += 1;
            }
        }
        break :blk arr;
    };

    // CSR (Compressed Sparse Row) index: rules_by_nt_start[n]..rules_by_nt_start[n+1]
    // gives the slice of rule indices whose LHS is nonterminal n.
    const rbn_start: [nt_count + 1]u32 = comptime blk: {
        var starts = [_]u32{0} ** (nt_count + 1);
        for (rules_arr) |r| starts[r.lhs] += 1;
        var acc: u32 = 0;
        for (&starts) |*s| {
            const c = s.*;
            s.* = acc;
            acc += c;
        }
        break :blk starts;
    };

    const rbn: [rule_count]u32 = comptime blk: {
        var arr: [rule_count]u32 = undefined;
        // Copy the per-NT start offsets as cursors; increment each as we fill.
        var cursors: [nt_count]u32 = undefined;
        for (&cursors, 0..) |*c, i| c.* = rbn_start[i];
        for (rules_arr, 0..) |r, i| {
            arr[cursors[r.lhs]] = @intCast(i);
            cursors[r.lhs] += 1;
        }
        break :blk arr;
    };

    return G{
        .rules             = &rules_arr,
        .symbol_buf        = &sym_arr,
        .terminals         = &terminals_arr,
        .nonterminal_names = &nt_names_arr,
        .start             = @intCast(ntOrdinal(NT, start)),
        .rules_by_nt       = &rbn,
        .rules_by_nt_start = &rbn_start,
        .comptime_backed   = true,
    };
}

// ── Private helpers ───────────────────────────────────────────────────────────

/// Returns the declaration ordinal (0-based position among enum fields) of
/// `tok` within `Token`.  Distinct from `@intFromEnum` when the enum uses
/// explicit integer values.
fn tokenOrdinal(comptime Token: type, comptime tok: Token) usize {
    const tok_int = @intFromEnum(tok);
    for (@typeInfo(Token).@"enum".fields, 0..) |f, i| {
        if (f.value == tok_int) return i;
    }
    unreachable;
}

/// Returns the declaration ordinal of `nt` within `NT`.
fn ntOrdinal(comptime NT: type, comptime nt: NT) usize {
    const nt_int = @intFromEnum(nt);
    for (@typeInfo(NT).@"enum".fields, 0..) |f, i| {
        if (f.value == nt_int) return i;
    }
    unreachable;
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing         = std.testing;
const GrammarBuilder  = @import("Grammar.zig").GrammarBuilder;
const computeNullable = @import("Nullable.zig").compute;
const Parser          = @import("Parser.zig").Parser;

// Test 1: comptime grammar has same shape as the equivalent runtime grammar ────

test "defineGrammar: structure matches GrammarBuilder" {
    // Grammar:  S → 'a' S | 'a'   (right-recursive)
    const Token = enum { a, b }; // .b unused; Grammar requires ≥ 2-variant enum

    const NT = enum { S };
    const cg = comptime defineGrammar(Token, NT, .S, &.{
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }, .{ .nt = .S } } },
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }                } },
    });

    // Build the same grammar at runtime.
    var b = GrammarBuilder(Token).init(testing.allocator);
    defer b.deinit();
    const s  = try b.addNonterminal("S");
    const ta = Symbol.terminal(try b.addTerminal(.a));
    const ns = Symbol.nonterminal(s);
    try b.addRule(s, &.{ ta, ns });
    try b.addRule(s, &.{ ta });
    var rg = try b.compile(s, testing.allocator);
    defer rg.deinit(testing.allocator);

    try testing.expectEqual(rg.ntCount(),   cg.ntCount());
    try testing.expectEqual(rg.ruleCount(), cg.ruleCount());
    try testing.expectEqualStrings("S", cg.ntName(0));

    // Both grammars should have the same rules_by_nt structure for S.
    try testing.expectEqual(rg.rulesFor(0).len, cg.rulesFor(0).len);
}

// Test 2: parse succeeds for a valid input ────────────────────────────────────

test "defineGrammar: parse accepts valid input" {
    const Token = enum { a, b };
    const NT    = enum { S };

    const grammar = comptime defineGrammar(Token, NT, .S, &.{
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }, .{ .nt = .S } } },
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }                } },
    });
    const nullable = try computeNullable(Token, grammar, testing.allocator);
    defer @constCast(&nullable).deinit(testing.allocator);

    const p = Parser(Token).init(&grammar, &nullable, testing.allocator);
    var result = try p.parse(&.{ .a, .a, .a });
    defer result.deinit();
    try testing.expect(result.accepted);
}

// Test 3: parse rejects an invalid input ─────────────────────────────────────

test "defineGrammar: parse rejects invalid input" {
    const Token = enum { a, b };
    const NT    = enum { S };

    const grammar = comptime defineGrammar(Token, NT, .S, &.{
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a } } },
    });
    const nullable = try computeNullable(Token, grammar, testing.allocator);
    defer @constCast(&nullable).deinit(testing.allocator);

    const p = Parser(Token).init(&grammar, &nullable, testing.allocator);
    var result = try p.parse(&.{ .b });
    defer result.deinit();
    try testing.expect(!result.accepted);
}

// Test 4: epsilon rule parsed correctly ───────────────────────────────────────

test "defineGrammar: epsilon rule" {
    // Grammar:  S → 'a' E 'b'
    //           E → ε
    const Token = enum { a, b };
    const NT    = enum { S, E };

    const grammar = comptime defineGrammar(Token, NT, .S, &.{
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }, .{ .nt = .E }, .{ .t = .b } } },
        .{ .lhs = .E, .rhs = &.{} }, // ε
    });
    const nullable = try computeNullable(Token, grammar, testing.allocator);
    defer @constCast(&nullable).deinit(testing.allocator);

    const p = Parser(Token).init(&grammar, &nullable, testing.allocator);

    var r1 = try p.parse(&.{ .a, .b }); // E derives ε
    defer r1.deinit();
    try testing.expect(r1.accepted);

    var r2 = try p.parse(&.{ .a }); // incomplete
    defer r2.deinit();
    try testing.expect(!r2.accepted);
}

// Test 5: comptime and runtime grammars produce identical parse outcomes ───────

test "defineGrammar: identical outcomes to GrammarBuilder" {
    // Arithmetic grammar: Sum → Sum '+' Product | Product
    //                     Product → Product '*' Factor | Factor
    //                     Factor → '(' Sum ')' | 'n'
    const Token = enum { plus, star, lparen, rparen, n };
    const NT    = enum { Sum, Product, Factor };

    const cg = comptime defineGrammar(Token, NT, .Sum, &.{
        .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum },     .{ .t = .plus }, .{ .nt = .Product } } },
        .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Product }                                       } },
        .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .star }, .{ .nt = .Factor  } } },
        .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Factor  }                                       } },
        .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .lparen }, .{ .nt = .Sum  }, .{ .t = .rparen  } } },
        .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .n      }                                       } },
    });

    var b = GrammarBuilder(Token).init(testing.allocator);
    defer b.deinit();
    const sum     = try b.addNonterminal("Sum");
    const product = try b.addNonterminal("Product");
    const factor  = try b.addNonterminal("Factor");
    const t_plus  = Symbol.terminal(try b.addTerminal(.plus));
    const t_star  = Symbol.terminal(try b.addTerminal(.star));
    const t_lp    = Symbol.terminal(try b.addTerminal(.lparen));
    const t_rp    = Symbol.terminal(try b.addTerminal(.rparen));
    const t_n     = Symbol.terminal(try b.addTerminal(.n));
    const nt_sum  = Symbol.nonterminal(sum);
    const nt_prod = Symbol.nonterminal(product);
    const nt_fac  = Symbol.nonterminal(factor);
    try b.addRule(sum,     &.{ nt_sum,  t_plus, nt_prod });
    try b.addRule(sum,     &.{ nt_prod });
    try b.addRule(product, &.{ nt_prod, t_star, nt_fac  });
    try b.addRule(product, &.{ nt_fac  });
    try b.addRule(factor,  &.{ t_lp,   nt_sum, t_rp    });
    try b.addRule(factor,  &.{ t_n     });
    var rg = try b.compile(sum, testing.allocator);
    defer rg.deinit(testing.allocator);

    const cn = try computeNullable(Token, cg, testing.allocator);
    defer @constCast(&cn).deinit(testing.allocator);
    const rn = try computeNullable(Token, rg, testing.allocator);
    defer @constCast(&rn).deinit(testing.allocator);

    const cp = Parser(Token).init(&cg, &cn, testing.allocator);
    const rp = Parser(Token).init(&rg, &rn, testing.allocator);

    const cases: []const []const Token = &.{
        &.{ .n },
        &.{ .n, .plus, .n },
        &.{ .n, .star, .n, .plus, .n },
        &.{ .lparen, .n, .plus, .n, .rparen, .star, .n },
        &.{ .plus },   // invalid
        &.{},          // invalid (empty)
    };

    for (cases) |toks| {
        var cr = try cp.parse(toks);
        defer cr.deinit();
        var rr = try rp.parse(toks);
        defer rr.deinit();
        try testing.expectEqual(rr.accepted, cr.accepted);
    }
}
