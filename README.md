# earley

A general-purpose [Earley parser][earley-wiki] for Zig. Parses any
context-free grammar — including ambiguous and left-recursive ones — without
requiring you to reshape the grammar to fit the parser.

## Authorship

This library was primarily written by **[Claude Sonnet 4.6][claude]**
(Anthropic's AI) in collaboration with [Sean McKay][torial].

The design decisions, algorithm choices, and code were developed through
sustained pair-programming sessions in which Claude acted as the primary
implementer and Sean directed the project goals and reviewed the work.
We're noting this explicitly because we think honesty about AI-generated
code matters — and because we believe the right response to skepticism is
shipping something genuinely good rather than hiding the process.

Feedback, issues, and contributions are welcome regardless of your views on
the subject.

[claude]: https://www.anthropic.com/claude
[torial]: https://github.com/torial

## Why an Earley parser?

Most parser generators require you to massage your grammar into a restricted
form — no left recursion for LL parsers, no ambiguity for LR parsers. Earley
parsers have no such restrictions. The grammar you write is the language you
get, which means:

- **The grammar is the spec.** Readable, testable, independent of
  implementation.
- **Ambiguity is surfaced, not hidden.** The parser returns a full parse
  forest; you see every valid interpretation.
- **Left-recursive grammars work naturally.** `Expr → Expr '+' Term` is fine
  as written.

The tradeoff is O(n³) worst-case time for highly ambiguous grammars. In
practice, programming language grammars are nearly always unambiguous, and
the Earley algorithm degrades gracefully.

## Quick start

Two ways to define a grammar: a **comptime DSL** (zero runtime cost, enum-backed)
or a **runtime builder** (heap-allocated, useful when the grammar is constructed
dynamically).

### Comptime grammar (recommended for static grammars)

```zig
const std    = @import("std");
const earley = @import("earley");

const Token = enum { plus, minus, star, slash, lparen, rparen, num };
const NT    = enum { Sum, Product, Factor };

const grammar = earley.defineGrammar(Token, NT, .Sum, &.{
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum     }, .{ .t = .plus  }, .{ .nt = .Product } } },
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Sum     }, .{ .t = .minus }, .{ .nt = .Product } } },
    .{ .lhs = .Sum,     .rhs = &.{ .{ .nt = .Product }                                       } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .star  }, .{ .nt = .Factor  } } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Product }, .{ .t = .slash }, .{ .nt = .Factor  } } },
    .{ .lhs = .Product, .rhs = &.{ .{ .nt = .Factor  }                                       } },
    .{ .lhs = .Factor,  .rhs = &.{ .{ .t = .lparen   }, .{ .nt = .Sum  }, .{ .t = .rparen   } } },
    .{ .lhs = .Factor,  .rhs = &.{ .{ .t = .num      }                                       } },
});

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var nullable = try earley.computeNullable(Token, grammar, alloc);
    defer nullable.deinit(alloc);

    const parser = earley.Parser(Token).init(&grammar, &nullable, alloc);

    const tokens = [_]Token{ .num, .plus, .num, .star, .num };
    var result = try parser.parseResult(&tokens);
    defer result.deinit();

    if (result.isSuccess()) {
        const sppf = earley.Sppf(Token).init(&result.chart, &grammar, &tokens);
        var tree = try sppf.buildTree(.left_assoc, alloc);
        defer tree.deinit();
        // ... walk tree.root ...
    } else {
        // result.format(writer) prints a human-readable error
    }
}
```

### Runtime grammar builder

```zig
var b = earley.GrammarBuilder(Token).init(alloc);
defer b.deinit();

const sum     = try b.addNonterminal("Sum");
const product = try b.addNonterminal("Product");

const t_plus = earley.Symbol.terminal(try b.addTerminal(.plus));
const nt_sum = earley.Symbol.nonterminal(sum);
// ... add more symbols and rules ...

var grammar = try b.compile(sum, alloc);
defer grammar.deinit(alloc);
```

## Building and running

```sh
zig build              # build everything
zig build test         # run all tests
zig build example-arithmetic   # run the arithmetic example
zig build example-json         # run the JSON validator example
zig build example-ambiguous    # run the ambiguous grammar example
zig build example-repl         # run the interactive REPL
```

## Examples

Four self-contained examples in `examples/`:

| Example | Demonstrates |
|---------|-------------|
| `arithmetic` | `defineGrammar`, parse tree via `Sppf`, error messages |
| `json` | Runtime `GrammarBuilder`, left-recursive rules |
| `ambiguous` | `isAmbiguous`, `left_assoc` vs `right_assoc` tree extraction |
| `repl` | `parseNoAlloc` fast path, parser reuse across many inputs |

## Adding as a dependency

```sh
zig fetch --save https://github.com/torial/earley/archive/<commit-or-tag>.tar.gz
```

Then in your `build.zig`:

```zig
const earley = b.dependency("earley", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("earley", earley.module("earley"));
```

## API overview

### Grammar construction

| Symbol | Description |
|--------|-------------|
| `defineGrammar(Token, NT, start, rules)` | Comptime grammar from enum types — zero runtime cost |
| `GrammarBuilder(Token)` | Runtime grammar builder |
| `Grammar(Token)` | Compiled grammar (owns its memory unless comptime-backed) |
| `computeNullable(Token, grammar, alloc)` | Compute nullable set (required before parsing) |

### Parsing

| Symbol | Description |
|--------|-------------|
| `Parser(Token).init(grammar, nullable, alloc)` | Create a parser |
| `parser.parseResult(tokens)` | Parse and return structured result with error info |
| `parser.parse(tokens)` | Parse and return raw outcome + chart |
| `parser.recognize(tokens)` | Boolean accept/reject, discards chart |
| `parser.parseNoAlloc(tokens, scratch)` | Boolean accept/reject using caller-supplied buffer |
| `parser.scratchSize(n)` | Upper bound on scratch buffer size for `n` tokens |

### Results and error reporting

`ParseResult` reports the furthest position reached and the set of expected
tokens at that position:

```zig
var result = try parser.parseResult(tokens);
defer result.deinit();

if (result.isSuccess()) {
    // result.chart is available for SPPF construction
} else {
    try result.format(writer); // "parse error at position 3: expected .plus or .num, found .rparen"
}
```

### Parse trees (SPPF)

```zig
const sppf = earley.Sppf(Token).init(&result.chart, &grammar, tokens);

// Ambiguity detection
if (sppf.isAmbiguous()) { ... }

// Tree extraction — pick a derivation when the grammar is ambiguous
var tree = try sppf.buildTree(.left_assoc, alloc);
defer tree.deinit();
```

`TreeSelector` variants:

| Variant | Effect |
|---------|--------|
| `.left_assoc` | Larger split pivot — left-leaning tree |
| `.right_assoc` | Smaller split pivot — right-leaning tree |
| `.min_depth` | Prefer shallower right subtrees |
| `.max_depth` | Prefer deeper right subtrees |
| `.by_rule_priority` | User-supplied `[]const i32` priority table |
| `.custom` | User-supplied comparator function |

`TreeNode` is a tagged union: `.inner` (nonterminal), `.leaf` (terminal), or
`.epsilon` (nonterminal that derived ε).

### Zero-allocation fast path

For validation hot paths where no error message or tree is needed:

```zig
const scratch = try alloc.alloc(u8, parser.scratchSize(max_tokens));
defer alloc.free(scratch);

const ok = try parser.parseNoAlloc(tokens, scratch);
// error.BufferTooSmall if scratch was too small (increase via scratchSize)
```

`scratchSize` returns a conservative upper bound; actual usage is typically
2–4× less.

## Algorithm notes

### Aycock-Horspool nullable preprocessing

Earley's original 1970 algorithm has a known correctness bug with nullable
nonterminals — rules that can derive the empty string. The Aycock-Horspool
(2002) fix computes the complete nullable set at grammar construction time and
injects spontaneous completion items during prediction. This is invisible to
library users: grammars with ε-rules just work.

### SPPF — Shared Packed Parse Forest

Rather than discarding ambiguity by picking one parse arbitrarily, the parser
records every derivation in the Earley chart's link chains. `Sppf` wraps a
finished chart and reconstructs concrete trees on demand. For unambiguous
grammars this degenerates to a single tree at no extra cost.

## Limits

| Resource | Limit |
|----------|-------|
| Nonterminals | 65 535 |
| Rules | 65 535 |
| Symbols per RHS | 255 |
| Input length | 4 294 967 295 tokens |

These are checked at comptime (when using `defineGrammar`) or at runtime
(when using `GrammarBuilder`).

## Requirements

- Zig 0.15.x
- Zero external dependencies

## License

MIT. See [LICENSE](LICENSE).

[earley-wiki]: https://en.wikipedia.org/wiki/Earley_parser
