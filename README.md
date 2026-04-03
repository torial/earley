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
practice, programming language grammars are unambiguous, and this
implementation's Leo optimization makes right-recursive rules O(n).

## Status

| Step | Module | Status |
|------|--------|--------|
| 1 | `Grammar` — data types, `GrammarBuilder` | ✅ complete |
| 2 | `Nullable` — Aycock-Horspool ε preprocessing | ✅ complete |
| 3 | `Chart` — Earley item storage, flat hash set | 🔲 next |
| 4 | `Parser` — recogniser (predict/scan/complete) | 🔲 |
| 5 | `ParseResult` — error collection and rendering | 🔲 |
| 6 | `Sppf` — full parse forest construction | 🔲 |
| 7 | Leo optimisation — O(n) right recursion | 🔲 |
| 8 | Comptime grammar DSL | 🔲 |
| 9 | `parseNoAlloc` — allocation-free fast path | 🔲 |
| 10 | Examples | 🔲 |

## Quick start

```zig
const earley = @import("earley");

const Token = enum { plus, star, lparen, rparen, number };

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 1. Define a grammar
    var b = earley.GrammarBuilder(Token).init(allocator);
    defer b.deinit();

    const sum     = try b.addNonterminal("Sum");
    const product = try b.addNonterminal("Product");
    const factor  = try b.addNonterminal("Factor");

    const t_plus  = earley.Symbol.terminal(try b.addTerminal(.plus));
    const t_star  = earley.Symbol.terminal(try b.addTerminal(.star));
    const t_lp    = earley.Symbol.terminal(try b.addTerminal(.lparen));
    const t_rp    = earley.Symbol.terminal(try b.addTerminal(.rparen));
    const t_num   = earley.Symbol.terminal(try b.addTerminal(.number));

    const nt_sum  = earley.Symbol.nonterminal(sum);
    const nt_prod = earley.Symbol.nonterminal(product);
    const nt_fac  = earley.Symbol.nonterminal(factor);

    try b.addRule(sum,     &.{ nt_sum, t_plus, nt_prod }); // Sum → Sum + Product
    try b.addRule(sum,     &.{ nt_prod });                  // Sum → Product
    try b.addRule(product, &.{ nt_prod, t_star, nt_fac });  // Product → Product * Factor
    try b.addRule(product, &.{ nt_fac });                   // Product → Factor
    try b.addRule(factor,  &.{ t_lp, nt_sum, t_rp });       // Factor → ( Sum )
    try b.addRule(factor,  &.{ t_num });                     // Factor → number

    var grammar = try b.compile(sum, allocator);
    defer grammar.deinit(allocator);

    // 2. Parse (coming in step 4)
    // var parser = earley.Parser(Token).init(allocator, &grammar);
    // defer parser.deinit();
    // const result = try parser.parse(&.{ .number, .plus, .number });
    // defer result.deinit();
}
```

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

## Algorithm

This library implements the full algorithm stack for correct, efficient
parsing of arbitrary context-free grammars:

### Aycock-Horspool nullable preprocessing (step 2)

Earley's original 1970 paper has a known bug with **nullable nonterminals**
— rules that can derive the empty string (e.g. `A → ε`, or `A → B C` where
both B and C are nullable). The naive fix breaks subtle cases; the
Aycock-Horspool (2002) solution computes the complete nullable set at grammar
compilation time and injects "spontaneous completion" items during prediction,
making the runtime chart algorithm correct without special cases.

### Leo optimisation (step 7)

Right-recursive grammars — where a rule's last symbol refers back to its own
LHS, like `List → Item List | ε` — cause the Earley completer to produce
O(n²) items. Leo (1991) detects this pattern and replaces the cascade with a
single transitive pointer, restoring O(n) time. The optimisation is invisible
to library users.

### SPPF — Shared Packed Parse Forest (step 6)

Rather than discarding ambiguity by picking one parse arbitrarily, the parser
builds a **Shared Packed Parse Forest**: a single compact structure that
encodes every valid parse tree. For unambiguous grammars this degenerates to
a single tree at no extra cost. For ambiguous grammars it avoids exponential
blowup while preserving all information.

## Limits

| Resource | Limit |
|----------|-------|
| Nonterminals | 65 535 |
| Rules | 65 535 |
| Symbols per RHS | 255 |
| Input length | 4 294 967 295 tokens |

These are checked at comptime (when using the comptime DSL) or at runtime
(when using `GrammarBuilder`).

## Requirements

- Zig ≥ 0.15.0
- Zero external dependencies

## License

MIT. See [LICENSE](LICENSE).

[earley-wiki]: https://en.wikipedia.org/wiki/Earley_parser
