//! JSON array validator — real-world terminals with the runtime GrammarBuilder.
//!
//! Demonstrates:
//!   - `GrammarBuilder` runtime API (contrast with `defineGrammar` in arithmetic)
//!   - Left-recursive rule: Items → Items ',' Value
//!   - `parseResult` for structural error messages
//!
//! Supported JSON subset: arrays and integers only.
//!
//!   Value → num | Array
//!   Array → '[' ']'  |  '[' Items ']'
//!   Items → Value  |  Items ',' Value
//!
//! Tokens are whitespace-separated for easy tokenization.
//! Example valid input:  "[ 1 , 2 , [ 3 , 4 ] ]"

const std    = @import("std");
const earley = @import("earley");

// ── Token type ────────────────────────────────────────────────────────────────

const Token = enum { lb, rb, comma, num };

// ── Grammar (runtime) ─────────────────────────────────────────────────────────

fn buildGrammar(alloc: std.mem.Allocator) !earley.Grammar(Token) {
    var b = earley.GrammarBuilder(Token).init(alloc);
    defer b.deinit();

    const value = try b.addNonterminal("Value");
    const array = try b.addNonterminal("Array");
    const items = try b.addNonterminal("Items");

    const t_lb    = earley.Symbol.terminal(try b.addTerminal(.lb));
    const t_rb    = earley.Symbol.terminal(try b.addTerminal(.rb));
    const t_comma = earley.Symbol.terminal(try b.addTerminal(.comma));
    const t_num   = earley.Symbol.terminal(try b.addTerminal(.num));

    const nt_val   = earley.Symbol.nonterminal(value);
    const nt_arr   = earley.Symbol.nonterminal(array);
    const nt_items = earley.Symbol.nonterminal(items);

    // Value → num | Array
    try b.addRule(value, &.{t_num});
    try b.addRule(value, &.{nt_arr});

    // Array → '[' ']'  |  '[' Items ']'
    try b.addRule(array, &.{ t_lb, t_rb });
    try b.addRule(array, &.{ t_lb, nt_items, t_rb });

    // Items → Value  |  Items ',' Value   (left-recursive)
    try b.addRule(items, &.{nt_val});
    try b.addRule(items, &.{ nt_items, t_comma, nt_val });

    return b.compile(value, alloc);
}

// ── Tokenizer ─────────────────────────────────────────────────────────────────

/// Split `src` on whitespace and map each word to a `Token`.
/// Recognises `[`, `]`, `,`, and any string of digits as `num`.
fn tokenize(src: []const u8, out: *std.ArrayList(Token), alloc: std.mem.Allocator) !void {
    var it = std.mem.splitAny(u8, src, " \t");
    while (it.next()) |word| {
        if (word.len == 0) continue;
        const tok: Token = blk: {
            if (std.mem.eql(u8, word, "["))   break :blk .lb;
            if (std.mem.eql(u8, word, "]"))   break :blk .rb;
            if (std.mem.eql(u8, word, ","))   break :blk .comma;
            // Accept anything that looks like an integer.
            for (word) |ch| if (ch < '0' or ch > '9') return error.BadToken;
            break :blk .num;
        };
        try out.append(alloc, tok);
    }
}

// ── Main ──────────────────────────────────────────────────────────────────────

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const out = std.fs.File.stdout().deprecatedWriter();

    var grammar = try buildGrammar(alloc);
    defer grammar.deinit(alloc);

    var nullable = try earley.computeNullable(Token, grammar, alloc);
    defer nullable.deinit(alloc);

    const parser = earley.Parser(Token).init(&grammar, &nullable, alloc);

    const inputs = [_][]const u8{
        "[ 1 , 2 , 3 ]",                    // flat array
        "[ 1 , [ 2 , 3 ] , 4 ]",            // nested array
        "[ ]",                               // empty array
        "42",                                // bare integer (valid Value)
        "[ 1 , ]",                           // trailing comma — error
        "[ 1 2 ]",                           // missing comma — error
        "[ [ ] , [ 1 , [ 2 ] ] ]",          // deeply nested
    };

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);

    try out.writeAll("── JSON array validator ──────────────────────────────\n\n");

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
            try out.print("  ✓  valid ({d} tokens)\n\n", .{tokens.items.len});
        } else {
            try out.writeAll("  ✗  ");
            try result.format(out);
            try out.writeAll("\n\n");
        }
    }
}
