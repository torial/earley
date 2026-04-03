# Zig Patterns in the Earley Parser

This document is aimed at someone learning Zig who wants to understand the
non-obvious decisions made in this codebase. It covers patterns that are
idiomatic in Zig but unfamiliar coming from most other languages.

---

## 1. Generic types are functions that return `type`

The core pattern throughout this library:

```zig
pub fn Parser(comptime Token: type) type {
    return struct {
        grammar:   *const Grammar(Token),
        nullable:  *const Nullable(Token),
        allocator: std.mem.Allocator,

        pub fn init(grammar: *const Grammar(Token), ...) @This() { ... }
        pub fn parseResult(self: @This(), tokens: []const Token) !ParseResult(Token) { ... }
    };
}
```

`Parser(Token)` is a function call at comptime. The result is a new struct
type specific to that `Token` enum. `Parser(MyToken)` and `Parser(OtherToken)`
are entirely distinct types — the compiler generates separate code for each.

`@This()` inside the returned struct refers to that specific instantiation.
It is the idiomatic way to write the self-type in generic Zig code.

This pattern is how Zig does generics. There is no `<T>` syntax. Instead,
`comptime` parameters are regular function parameters that happen to be
evaluated at compile time. The upside: the semantics of comptime are exactly
the same as runtime; there is nothing special to learn. The downside: function
signatures get verbose.

---

## 2. `comptime` grammar construction

`defineGrammar` builds an entire `Grammar(Token)` struct at compile time:

```zig
pub fn defineGrammar(
    comptime Token: type,
    comptime NT:    type,
    comptime start: NT,
    comptime rule_defs: []const GrammarRule(Token, NT),
) Grammar(Token) {
    const terminals_arr = comptime blk: {
        var arr: [field_count(Token)]TerminalDef = undefined;
        // ... fill at comptime ...
        break :blk arr;
    };
    // Returns a Grammar backed by rodata, not heap memory.
    return Grammar(Token){ .rules = &rules_arr, ..., .comptime_backed = true };
}
```

The key idiom is `comptime blk: { ... break :blk value; }` — a labeled block
forced to run at compile time. The `var arr` inside is a comptime variable
(mutable during comptime evaluation, fixed in the binary).

The returned `Grammar` has `comptime_backed = true`, which guards `deinit`:

```zig
pub fn deinit(self: *Self, allocator: Allocator) void {
    if (self.comptime_backed) return; // data lives in rodata, not heap
    allocator.free(self.rules);
    ...
}
```

This is the standard Zig pattern for "this value may or may not own its
memory." The ownership flag is carried in the struct itself.

**Why this matters:** you can write one `deinit` that works for both comptime
and runtime grammars, and call it unconditionally. The caller never needs to
know which kind they have.

---

## 3. `anyerror` for mutual recursion

`extractComplete` and `traceBack` in `Sppf.zig` call each other recursively:

```zig
fn extractComplete(self: *Extractor, abs_idx: u32, span_end: u32) anyerror!TreeNode(Token) {
    ...
    try self.traceBack(abs_idx, span_end, &buf);
    ...
}

fn traceBack(self: *Extractor, abs_idx: u32, cur_end: u32, out: *...) anyerror!void {
    ...
    const child = try self.extractComplete(link.comp_abs, cur_end);
    ...
}
```

Zig infers error sets automatically, but inference fails for mutually recursive
functions because each function's error set depends on the other's, creating a
cycle. The fix is to annotate both with `anyerror`, which is the union of all
possible errors. This is a known Zig limitation and `anyerror` is the accepted
workaround.

The performance cost is negligible (one extra pointer indirection per error
check). The clarity cost is mild — `anyerror` is a signal that mutual
recursion is happening, not that the error handling is undisciplined.

---

## 4. `ArrayListUnmanaged` and explicit allocators (Zig 0.15)

In Zig 0.15, `std.ArrayList(T)` is unmanaged — the allocator is not stored
in the struct. Every mutating operation takes the allocator as a parameter:

```zig
// Declaration
var items: std.ArrayList(Token) = .empty;

// Append
try items.append(alloc, value);

// Clear without freeing backing memory
items.clearRetainingCapacity();

// Free backing memory
items.deinit(alloc);
```

This is a deliberate design: storing the allocator in the struct wastes
memory when you have thousands of small lists, and makes it impossible to
switch allocators mid-lifetime. The explicit-allocator style is more verbose
but more honest.

The older `std.ArrayList(T).init(alloc)` style (which stores the allocator
internally) was removed in 0.15. If you see code using `.init(alloc)` on
an ArrayList, it was written for an older Zig version.

**The `.empty` value:** `.empty` is shorthand for the zero-initialized state
`.{ .items = &.{}, .capacity = 0 }`. It is the correct way to declare an
uninitialized list without any allocation.

---

## 5. `FixedBufferAllocator` for zero-heap paths

`parseNoAlloc` provides a heap-free recognition path:

```zig
pub fn parseNoAlloc(self: Self, tokens: []const Token, scratch: []u8) error{BufferTooSmall}!bool {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const p = Self.init(self.grammar, self.nullable, fba.allocator());
    return p.recognize(tokens) catch error.BufferTooSmall;
}
```

`FixedBufferAllocator` wraps a `[]u8` and satisfies `std.mem.Allocator` by
bumping a pointer forward. All allocations come from the slice; when it runs
out, `alloc()` returns `error.OutOfMemory`. Since `recognize` propagates that
error, it becomes `error.BufferTooSmall` at the `parseNoAlloc` boundary.

Critically: `fba` is local to `parseNoAlloc`. When the function returns, the
entire scratch buffer is logically "freed" — the FBA does not track individual
frees. This is safe because the caller owns the slice and can reuse or discard
it freely.

`scratchSize(n)` provides a conservative upper bound so callers can size the
buffer correctly:

```zig
const scratch = try alloc.alloc(u8, parser.scratchSize(128));
defer alloc.free(scratch);
// scratch can now be reused across many parseNoAlloc calls
```

---

## 6. `defer` for cleanup — including conditional cleanup

`defer` runs a statement when the enclosing scope exits, regardless of whether
that exit is normal or via error:

```zig
var nullable = try earley.computeNullable(Token, grammar, alloc);
defer nullable.deinit(alloc);  // always runs, even if later lines error
```

`errdefer` runs only on error exit:

```zig
var buf = std.ArrayListUnmanaged(TreeNode(Token)){};
errdefer {
    for (buf.items) |*child| child.deinit(self.allocator);
    buf.deinit(self.allocator);
}
// If any try below fails, errdefer frees what we built so far.
// If we succeed and return the slice, the caller owns it.
try self.traceBack(...);
return buf.toOwnedSlice(self.allocator);
```

The `errdefer` + `toOwnedSlice` pattern is idiomatic for building a collection
that you want to return on success but clean up on failure. `toOwnedSlice`
transfers ownership (and clears the list), so the `errdefer` only fires if
something between the declaration and the return fails.

---

## 7. Tagged unions as node types

`TreeNode` is a `union(enum)` — a tagged union where the tag is an anonymous
enum:

```zig
pub fn TreeNode(comptime Token: type) type {
    return union(enum) {
        inner:   Inner,
        leaf:    Leaf,
        epsilon: Epsilon,
        ...
    };
}
```

Pattern matching uses `switch`:

```zig
switch (node) {
    .inner   => |n| { ... n.start ... n.children ... },
    .leaf    => |l| { ... l.token ... l.position ... },
    .epsilon => |e| { ... e.nt ... },
}
```

The `|binding|` captures the payload. `switch` on a tagged union is exhaustive
by default — the compiler errors if you miss a case. This is the Zig
equivalent of algebraic data types / pattern matching in functional languages.

---

## 8. Struct-as-namespace for private state

The `Extractor` struct in `Sppf.zig` groups the tree-building state and
methods without being part of the public API:

```zig
pub fn Sppf(comptime Token: type) type {
    return struct {
        ...
        pub fn buildTree(self: Self, selector: ..., alloc: ...) !ParseTree(Token) {
            var ex = Extractor{ .chart = self.chart, ... };
            return ex.build();
        }

        // Private: not pub, not accessible from outside this file.
        const Extractor = struct {
            fn build(self: *Extractor) !ParseTree(Token) { ... }
            fn traceBack(...) anyerror!void { ... }
            fn bestLink(...) EarleyLink { ... }
        };
    };
}
```

Nested structs are a common Zig pattern for "helper type that exists only in
service of this function." There are no private fields in the C++ sense — Zig
privacy is file-scoped. Everything `pub` is exported to callers; everything
else is module-private. The nested `Extractor` is private because it is not
`pub`, not because it is nested.

---

## 9. `@intCast` and `@as` for explicit narrowing

Zig never silently truncates or widens integers. Every conversion that could
lose information must be explicit:

```zig
const n: u32 = @intCast(tokens.len);  // usize → u32; panics in debug if value > maxInt(u32)
const slot = @as(usize, j) * nt_count + a;  // promote j to usize before multiply
```

`@intCast` is the safe narrowing cast — it checks the value fits at runtime
(in Debug/ReleaseSafe builds) and is undefined behavior in ReleaseFast only
if you explicitly opt in.

`@as(T, value)` is a type coercion that widens or changes representation
without risk of data loss. It is often needed when mixing `u16`, `u32`, and
`usize` in arithmetic to avoid unintended truncation of intermediate results.

The pattern `@as(usize, j) * nt_count` is common: `j` is `u32`, `nt_count` is
`u16`, and without the cast the multiply would be a `u32` operation that could
overflow before being assigned to a `usize` index.

---

## 10. `@memset` for bulk initialization

```zig
@memset(counts,   0);
@memset(triggers, null);
```

`@memset` fills a slice with a single value. It maps to a memset intrinsic —
faster than a loop for large slices. The value must be a single element (not
a pattern). For optional types, `null` is the zero-initialized state, so this
works correctly.

This replaced a pattern of allocating fresh slices per Earley set. By
resetting the same slices at the start of each call, the allocator is hit only
once (before the parsing loop) instead of once per token.

---

## 11. Comptime field introspection via `@typeInfo`

`defineGrammar` needs to enumerate the fields of the `Token` and `NT` enums
to build index maps at comptime:

```zig
fn tokenOrdinal(comptime Token: type, comptime v: Token) comptime_int {
    const fields = @typeInfo(Token).@"enum".fields;
    for (fields, 0..) |field, i| {
        if (field.value == @intFromEnum(v)) return i;
    }
    @compileError("unreachable");
}
```

`@typeInfo(T)` returns a `std.builtin.Type` tagged union describing `T`.
`.@"enum"` is the field access for the `.@"enum"` variant — the `@"..."` syntax
is required because `enum` is a Zig keyword. `.fields` is a comptime slice of
`EnumField` structs, each with `.name` and `.value`.

`@intFromEnum(v)` converts an enum value to its underlying integer. This is
needed because enum field values in Zig can be non-contiguous (e.g., `enum {
a = 0, b = 5, c = 10 }`). The ordinal (declaration position) is the index
into `.fields`, which is different from the field's integer value.

`@compileError` terminates compilation with a message. It is the standard way
to signal a logic error in comptime code.

---

## 12. `inline for` in build.zig

```zig
const examples = .{
    .{ "arithmetic", "Classic expression grammar" },
    .{ "json",       "JSON grammar" },
    .{ "ambiguous",  "Ambiguous grammar" },
    .{ "repl",       "Parser reuse" },
};

inline for (examples) |ex| {
    const name = ex[0];
    const exe = b.addExecutable(.{ .name = name, ... });
    ...
}
```

`inline for` unrolls the loop at comptime. It is required here because the
loop body uses `name` as a comptime string to construct file paths
(`"examples/" ++ name ++ "/main.zig"`). String concatenation with `++` is a
comptime operation — it cannot happen at runtime. Without `inline for`, each
iteration would be a runtime step and `name` would not be available at comptime.

The `.{ ... }` with mixed-type elements is a Zig anonymous struct (tuple).
`ex[0]` accesses the first field. This is idiomatic for small, heterogeneous
data that does not need a named type.
