//! Ambiguous grammar — SPPF forest detection and two-tree extraction.
//!
//! Demonstrates:
//!   - `Sppf.isAmbiguous` returning true for a structurally ambiguous input
//!   - Extracting two different parse trees from the same input using
//!     `TreeSelector.left_assoc` and `TreeSelector.right_assoc`
//!   - How the same token stream can represent different operator groupings
//!
//! Grammar (intentionally ambiguous — no precedence or associativity):
//!
//!   E → E '+' E | E '*' E | 'n'
//!
//! Input:  n + n * n
//!
//! This has two structurally distinct parses:
//!   left_assoc  (larger split pivot) → (n + n) * n
//!   right_assoc (smaller split pivot) → n + (n * n)

const std    = @import("std");
const earley = @import("earley");

// ── Token and grammar (comptime) ──────────────────────────────────────────────

const Token = enum { plus, star, n };
const NT    = enum { E };

const grammar = earley.defineGrammar(Token, NT, .E, &.{
    .{ .lhs = .E, .rhs = &.{ .{ .nt = .E }, .{ .t = .plus }, .{ .nt = .E } } },
    .{ .lhs = .E, .rhs = &.{ .{ .nt = .E }, .{ .t = .star }, .{ .nt = .E } } },
    .{ .lhs = .E, .rhs = &.{ .{ .t = .n  }                                 } },
});

// ── Tree printer ──────────────────────────────────────────────────────────────

fn printTree(node: earley.TreeNode(Token), depth: usize, w: anytype) !void {
    const pad = depth * 2;
    switch (node) {
        .inner => |n| {
            try w.writeByteNTimes(' ', pad);
            try w.print("E [{d}..{d})\n", .{ n.start, n.end });
            for (n.children) |child| try printTree(child, depth + 1, w);
        },
        .leaf => |l| {
            try w.writeByteNTimes(' ', pad);
            try w.print(".{s} @{d}\n", .{ @tagName(l.token), l.position });
        },
        .epsilon => {},
    }
}

// ── Main ──────────────────────────────────────────────────────────────────────

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const out = std.fs.File.stdout().deprecatedWriter();

    var nullable = try earley.computeNullable(Token, grammar, alloc);
    defer nullable.deinit(alloc);

    const parser = earley.Parser(Token).init(&grammar, &nullable, alloc);

    // Input: n + n * n
    const tokens = [_]Token{ .n, .plus, .n, .star, .n };

    try out.writeAll("── Ambiguous grammar ────────────────────────────────\n\n");
    try out.writeAll("Grammar:  E → E '+' E | E '*' E | 'n'\n");
    try out.writeAll("Input:    n + n * n\n\n");

    var outcome = try parser.parse(&tokens);
    defer outcome.deinit();

    if (!outcome.accepted) {
        try out.writeAll("error: parse rejected (unexpected)\n");
        return;
    }

    const sppf = earley.Sppf(Token).init(&outcome.chart, &grammar, &tokens);

    try out.print("isAmbiguous: {}\n\n", .{sppf.isAmbiguous()});

    // ── Tree 1: left_assoc → (n + n) * n ─────────────────────────────────────
    {
        var tree = try sppf.buildTree(.left_assoc, alloc);
        defer tree.deinit();

        try out.writeAll("left_assoc  (larger split pivot → left-leaning):\n");
        try out.writeAll("  Interprets as: (n + n) * n\n\n");
        try printTree(tree.root, 1, out);
        try out.writeByte('\n');
    }

    // ── Tree 2: right_assoc → n + (n * n) ────────────────────────────────────
    {
        var tree = try sppf.buildTree(.right_assoc, alloc);
        defer tree.deinit();

        try out.writeAll("right_assoc (smaller split pivot → right-leaning):\n");
        try out.writeAll("  Interprets as: n + (n * n)\n\n");
        try printTree(tree.root, 1, out);
        try out.writeByte('\n');
    }

    // ── Show that different selectors give structurally different roots ────────
    {
        var t1 = try sppf.buildTree(.left_assoc,  alloc);  defer t1.deinit();
        var t2 = try sppf.buildTree(.right_assoc, alloc);  defer t2.deinit();

        const rule1 = t1.root.inner.rule_idx;
        const rule2 = t2.root.inner.rule_idx;
        try out.print(
            "Root rule: left_assoc={d} (E '*' E),  right_assoc={d} (E '+' E)\n",
            .{ rule1, rule2 },
        );
        try out.print("Different root rules: {}\n", .{rule1 != rule2});
    }
}
