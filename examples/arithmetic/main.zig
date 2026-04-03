//! Arithmetic expression parser — getting started.
//!
//! Demonstrates:
//!   - `defineGrammar` for zero-runtime-cost grammar construction
//!   - `computeNullable` + `Parser` setup
//!   - `parseResult` for structured error messages
//!   - Parse tree extraction and printing via `Sppf`
//!
//! Grammar (classic infix arithmetic):
//!
//!   Sum     → Sum '+' Product | Sum '-' Product | Product
//!   Product → Product '*' Factor | Product '/' Factor | Factor
//!   Factor  → '(' Sum ')' | num

const std    = @import("std");
const earley = @import("earley");

// ── Token and grammar (comptime) ──────────────────────────────────────────────

const Token = enum { plus, minus, star, slash, lparen, rparen, num };
const NT    = enum { Sum, Product, Factor };

const grammar = earley.defineGrammar(Token, NT, .Sum, &.{
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum     }, .{ .t = .plus  }, .{ .nt = .Product } } },
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum     }, .{ .t = .minus }, .{ .nt = .Product } } },
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Product }                                       } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .star  }, .{ .nt = .Factor  } } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .slash }, .{ .nt = .Factor  } } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Factor  }                                       } },
    .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .lparen  }, .{ .nt = .Sum  }, .{ .t = .rparen   } } },
    .{ .lhs = .Factor,  .rhs = &.{ .{ .t  = .num     }                                       } },
});

// ── Tokenizer ─────────────────────────────────────────────────────────────────

/// Scan `src` into `out`.  Digits are collapsed to a single `.num` token.
/// Whitespace is skipped.  Returns `error.BadChar` for anything else.
fn tokenize(src: []const u8, out: *std.ArrayList(Token), alloc: std.mem.Allocator) !void {
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '+' => try out.append(alloc, .plus),
            '-' => try out.append(alloc, .minus),
            '*' => try out.append(alloc, .star),
            '/' => try out.append(alloc, .slash),
            '(' => try out.append(alloc, .lparen),
            ')' => try out.append(alloc, .rparen),
            '0'...'9' => {
                // Consume all consecutive digits as one .num token.
                try out.append(alloc, .num);
                while (i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9') i += 1;
            },
            ' ', '\t' => {},
            else => return error.BadChar,
        }
    }
}

// ── Tree printer ──────────────────────────────────────────────────────────────

fn printTree(
    node:  earley.TreeNode(Token),
    depth: usize,
    w:     anytype,
) !void {
    const pad = depth * 2;
    switch (node) {
        .inner => |n| {
            try w.writeByteNTimes(' ', pad);
            try w.print("{s} [{d}..{d})\n", .{ grammar.ntName(n.nt), n.start, n.end });
            for (n.children) |child| try printTree(child, depth + 1, w);
        },
        .leaf => |l| {
            try w.writeByteNTimes(' ', pad);
            try w.print(".{s} @{d}\n", .{ @tagName(l.token), l.position });
        },
        .epsilon => |e| {
            try w.writeByteNTimes(' ', pad);
            try w.print("ε({s}) @{d}\n", .{ grammar.ntName(e.nt), e.position });
        },
    }
}

// ── Main ──────────────────────────────────────────────────────────────────────

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const out = std.fs.File.stdout().deprecatedWriter();

    // Grammar is a comptime constant; only `computeNullable` needs the heap.
    var nullable = try earley.computeNullable(Token, grammar, alloc);
    defer nullable.deinit(alloc);

    const parser = earley.Parser(Token).init(&grammar, &nullable, alloc);

    const inputs = [_][]const u8{
        "1 + 2",
        "10 * (3 - 1)",
        "1 + 2 * 3 - 4 / 2",
        "42",
        "1 +",           // trailing operator — error
        "(1 + 2",         // unclosed paren — error
    };

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);

    try out.writeAll("── Arithmetic parser ────────────────────────────────\n\n");

    for (inputs) |src| {
        tokens.clearRetainingCapacity();
        try out.print("input: \"{s}\"\n", .{src});

        tokenize(src, &tokens, alloc) catch {
            try out.writeAll("  ✗  tokenization error\n\n");
            continue;
        };

        var result = try parser.parseResult(tokens.items);
        defer result.deinit();

        if (result.isSuccess()) {
            try out.print("  ✓  accepted ({d} tokens)\n", .{tokens.items.len});

            // Extract and print the parse tree.
            const sppf = earley.Sppf(Token).init(
                &result.chart, &grammar, tokens.items,
            );
            var tree = try sppf.buildTree(.left_assoc, alloc);
            defer tree.deinit();
            try out.writeAll("  parse tree:\n");
            try printTree(tree.root, 2, out);
        } else {
            try out.writeAll("  ✗  ");
            try result.format(out);
            try out.writeByte('\n');
        }
        try out.writeByte('\n');
    }
}
