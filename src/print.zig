//! Grammar pretty-printer.
//!
//! Renders a compiled `Grammar` as a human-readable BNF-style listing.
//! Intended for visual reference and documentation — has no effect on
//! parsing behaviour.
//!
//! ## Output format
//!
//! Rules are grouped by left-hand-side nonterminal in NT-index order
//! (which matches declaration order when using `defineGrammar`).
//! Alternative productions share the NT column, separated by `|`.
//! ε-rules are shown as `ε`.
//!
//! Example output for the classic arithmetic grammar:
//!
//! ```
//! Sum        →  Sum plus Product
//!            |  Product
//!
//! Product    →  Product star Factor
//!            |  Factor
//!
//! Factor     →  lparen Sum rparen
//!            |  n
//! ```
//!
//! ## Usage
//!
//! ```zig
//! const print = @import("earley").printGrammar;
//! const w = std.io.getStdOut().writer();  // or any std.io.Writer
//! try print(MyToken, my_grammar, w);
//! ```

const std     = @import("std");
const Grammar = @import("Grammar.zig").Grammar;

/// Write a BNF-style grammar listing to `writer`.
///
/// `Token` must be an enum so that `@tagName` can convert terminal values
/// to readable names.  `g` is a `Grammar(Token)` — pass by value.
pub fn printGrammar(
    comptime Token: type,
    g:      Grammar(Token),
    writer: anytype,
) !void {
    // Measure the longest NT name for column alignment.
    var col_width: usize = 0;
    for (g.nonterminal_names) |name| {
        if (name.len > col_width) col_width = name.len;
    }

    const arrow = "→ ";

    // Iterate nonterminals in index order (= declaration order for comptime grammars).
    for (0..g.ntCount()) |nt_idx| {
        const rule_idxs = g.rulesFor(@intCast(nt_idx));
        if (rule_idxs.len == 0) continue;

        const nt_name = g.ntName(@intCast(nt_idx));
        var first_rule = true;

        for (rule_idxs) |rule_idx| {
            const rhs_syms = g.rhs(@intCast(rule_idx));

            if (first_rule) {
                // "NTName    →  ..."
                try writer.writeAll(nt_name);
                const pad = col_width - nt_name.len + 1;
                for (0..pad) |_| try writer.writeByte(' ');
                try writer.writeAll(arrow);
                first_rule = false;
            } else {
                // "          |  ..."
                for (0..col_width + 1) |_| try writer.writeByte(' ');
                try writer.writeAll("|  ");
            }

            if (rhs_syms.len == 0) {
                try writer.writeAll("ε");
            } else {
                for (rhs_syms, 0..) |sym, i| {
                    if (i > 0) try writer.writeByte(' ');
                    if (sym.is_terminal) {
                        try writer.writeAll(@tagName(g.terminals[sym.index]));
                    } else {
                        try writer.writeAll(g.ntName(@intCast(sym.index)));
                    }
                }
            }

            try writer.writeByte('\n');
        }

        try writer.writeByte('\n'); // blank line between NT groups
    }
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing       = std.testing;
const defineGrammar = @import("define.zig").defineGrammar;

test "printGrammar: arithmetic grammar output contains expected substrings" {
    const Token = enum { plus, star, lparen, rparen, n };
    const NT    = enum { Sum, Product, Factor };

    const g = comptime defineGrammar(Token, NT, .Sum, &.{
        .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum },     .{ .t = .plus }, .{ .nt = .Product } } },
        .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Product }                                       } },
        .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .star }, .{ .nt = .Factor  } } },
        .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Factor  }                                       } },
        .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .lparen }, .{ .nt = .Sum  }, .{ .t = .rparen  } } },
        .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .n      }                                       } },
    });

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(testing.allocator);

    try printGrammar(Token, g, buf.writer(testing.allocator));

    const out = buf.items;

    // Each NT should appear as a rule heading.
    try testing.expect(std.mem.indexOf(u8, out, "Sum") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Product") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Factor") != null);

    // Terminal names should appear.
    try testing.expect(std.mem.indexOf(u8, out, "plus") != null);
    try testing.expect(std.mem.indexOf(u8, out, "star") != null);
    try testing.expect(std.mem.indexOf(u8, out, "lparen") != null);

    // Epsilon rule marker should NOT appear (this grammar has none).
    try testing.expect(std.mem.indexOf(u8, out, "ε") == null);
}

test "printGrammar: epsilon rule is rendered as ε" {
    const Token = enum { a, b };
    const NT    = enum { S, E };

    const g = comptime defineGrammar(Token, NT, .S, &.{
        .{ .lhs = .S, .rhs = &.{ .{ .t = .a }, .{ .nt = .E }, .{ .t = .b } } },
        .{ .lhs = .E, .rhs = &.{} },
    });

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(testing.allocator);

    try printGrammar(Token, g, buf.writer(testing.allocator));

    try testing.expect(std.mem.indexOf(u8, buf.items, "ε") != null);
}
