//! Expression REPL — parser reuse and parseNoAlloc.
//!
//! Demonstrates:
//!   - Building a grammar and nullable table once, then reusing `Parser`
//!     across many inputs with zero per-parse grammar overhead
//!   - `parseNoAlloc` with a pre-allocated scratch buffer for heap-free
//!     validation on the fast path
//!   - `parseResult` on the slow path (only when an error message is needed)
//!
//! Grammar:  E → E '+' T | E '-' T | T
//!           T → T '*' F | T '/' F | F
//!           F → '(' E ')' | num
//!
//! Run:  zig build example-repl
//! Then type arithmetic expressions (e.g. "1 + 2 * 3") and press Enter.
//! Empty line or EOF exits.

const std    = @import("std");
const earley = @import("earley");

// ── Token and grammar (comptime) ──────────────────────────────────────────────

const Token = enum { plus, minus, star, slash, lparen, rparen, num };
const NT    = enum { E, T, F };

const grammar = earley.defineGrammar(Token, NT, .E, &.{
    .{ .lhs = .E, .rhs = &.{ .{ .nt = .E }, .{ .t = .plus  }, .{ .nt = .T } } },
    .{ .lhs = .E, .rhs = &.{ .{ .nt = .E }, .{ .t = .minus }, .{ .nt = .T } } },
    .{ .lhs = .E, .rhs = &.{ .{ .nt = .T }                                  } },
    .{ .lhs = .T, .rhs = &.{ .{ .nt = .T }, .{ .t = .star  }, .{ .nt = .F } } },
    .{ .lhs = .T, .rhs = &.{ .{ .nt = .T }, .{ .t = .slash }, .{ .nt = .F } } },
    .{ .lhs = .T, .rhs = &.{ .{ .nt = .F }                                  } },
    .{ .lhs = .F, .rhs = &.{ .{ .t = .lparen }, .{ .nt = .E }, .{ .t = .rparen } } },
    .{ .lhs = .F, .rhs = &.{ .{ .t = .num     }                                   } },
});

// ── Tokenizer ─────────────────────────────────────────────────────────────────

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
                try out.append(alloc, .num);
                while (i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9') i += 1;
            },
            ' ', '\t' => {},
            else => return error.BadChar,
        }
    }
}

// ── Main ──────────────────────────────────────────────────────────────────────

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const stdin  = std.fs.File.stdin().deprecatedReader();
    const out    = std.fs.File.stdout().deprecatedWriter();

    // Grammar is a comptime constant — only nullable needs a heap allocation.
    var nullable = try earley.computeNullable(Token, grammar, alloc);
    defer nullable.deinit(alloc);

    const parser = earley.Parser(Token).init(&grammar, &nullable, alloc);

    // Scratch buffer for parseNoAlloc, sized for inputs up to 128 tokens.
    // Allocated once before the loop — each parseNoAlloc call uses this
    // buffer and performs zero additional heap allocations.
    const max_tokens: usize = 128;
    const scratch = try alloc.alloc(u8, parser.scratchSize(max_tokens));
    defer alloc.free(scratch);

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);

    var line_buf: [1024]u8 = undefined;

    try out.writeAll("Arithmetic REPL  (empty line to quit)\n");
    try out.print("Scratch buffer: {} bytes for up to {} tokens\n\n", .{
        scratch.len, max_tokens,
    });

    while (true) {
        try out.writeAll("> ");

        const line_or_null = try stdin.readUntilDelimiterOrEof(&line_buf, '\n');
        const line = line_or_null orelse break; // EOF

        // Trim CR from Windows line endings.
        const trimmed = std.mem.trimRight(u8, line, "\r");
        if (trimmed.len == 0) break;

        tokens.clearRetainingCapacity();
        tokenize(trimmed, &tokens, alloc) catch {
            try out.writeAll("  ✗  unrecognised character\n");
            continue;
        };

        if (tokens.items.len > max_tokens) {
            try out.print("  ✗  input too long (max {} tokens)\n", .{max_tokens});
            continue;
        }

        // Fast path: parseNoAlloc — no heap allocation.
        const ok = parser.parseNoAlloc(tokens.items, scratch) catch {
            try out.writeAll("  ✗  (scratch buffer unexpectedly exhausted)\n");
            continue;
        };

        if (ok) {
            try out.print("  ✓  valid ({d} token{s})\n", .{
                tokens.items.len,
                if (tokens.items.len == 1) "" else "s",
            });
        } else {
            // Slow path: parseResult — allocates, but gives a useful error message.
            var result = try parser.parseResult(tokens.items);
            defer result.deinit();
            try out.writeAll("  ✗  ");
            try result.format(out);
            try out.writeByte('\n');
        }
    }

    try out.writeAll("\nbye\n");
}
