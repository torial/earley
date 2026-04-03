//! Earley chart: item storage for the three-operation Earley algorithm.
//!
//! ## What is an Earley item?
//!
//! An item `[rule, dot, origin]` represents one hypothesis during parsing:
//!
//!   - **rule**: which grammar rule we are trying to match
//!   - **dot**: how many symbols of that rule's RHS have been matched so far
//!              (0 = nothing yet; rhs_len = complete match)
//!   - **origin**: the input position at which this match attempt began
//!
//! Example — rule `Expr → Expr '+' Term` starting at position 2:
//!
//! ```
//!   dot=0  [Expr → • Expr '+' Term,  2]   starting to match
//!   dot=2  [Expr → Expr '+' • Term,  2]   matched Expr and '+'
//!   dot=3  [Expr → Expr '+' Term •,  2]   complete match from position 2
//! ```
//!
//! The three operations that fill the chart are:
//!
//!   - **Predict**: when the dot is before a nonterminal B, add a fresh
//!     item for every rule `B → •…` at the current position.
//!   - **Scan**: when the dot is before a terminal and the next input token
//!     matches, advance the dot and stage the item for the *next* set.
//!   - **Complete**: when the dot is at the end (full match), find every
//!     item in the origin set that was waiting for this nonterminal, advance
//!     their dots, and add them to the current set.
//!
//! ## Chart structure
//!
//! The chart is a sequence of **Earley sets** — one per input position
//! (0 through n inclusive for input of length n).  Set `i` holds every
//! hypothesis that is live at input position `i`.
//!
//! ## Storage layout (flat / CSR)
//!
//! All items from all sets live in a single flat `items` array.  Each set
//! is the contiguous slice `items[set_starts[i] .. set_starts[i+1]]`.
//! This is the same "Compressed Sparse Row" layout used by `Grammar` for
//! its rules-by-nonterminal index: one allocation, cache-friendly random
//! access, O(1) slice for any set.
//!
//! ## Deduplication
//!
//! Within each set, items must be unique.  Without deduplication the
//! predictor loops forever on nullable or left-recursive grammars (it
//! keeps re-adding the same items, which trigger more predictions, ad
//! infinitum).
//!
//! A hash map keyed on the raw 64-bit item bit-pattern rejects duplicates
//! in O(1).  The hash map for the current set is kept live during
//! construction; the next set has a separate staging hash map.
//!
//! ## Work-list semantics
//!
//! Predict and Complete add items to the *current* set while the parser is
//! already iterating over it.  Because items are appended to the same flat
//! array, an index-based loop automatically picks them up with no separate
//! queue:
//!
//! ```zig
//! var idx: usize = 0;
//! while (idx < chart.getSet(s).len) : (idx += 1) {
//!     processItem(chart.getSet(s)[idx]); // predict/complete extend the slice
//! }
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

// ── EarleyItem ────────────────────────────────────────────────────────────────

/// One Earley item: the `(rule_idx, dot, origin)` triple.
///
/// Packed into a `u64` so that:
///   - equality is a single integer compare
///   - the raw bits serve directly as a hash-map key
///   - arrays of items are dense with no internal padding waste
///
/// Field layout within the backing `u64` (Zig packed-struct, LSB first):
///
/// ```
///  bits 31..0   bits 47..32   bits 55..48   bits 63..56
///  ──────────   ───────────   ───────────   ───────────
///  origin u32   rule_idx u16  dot u8        _pad u8 (0)
/// ```
pub const EarleyItem = packed struct(u64) {
    /// Input position at which this item's rule match began.
    origin: u32,

    /// Index into `grammar.rules`.
    rule_idx: u16,

    /// Number of RHS symbols already matched (the dot position).
    /// Ranges from 0 (dot before the first symbol) to `rule.rhs_len`
    /// (dot past the last symbol — item is complete).
    dot: u8,

    /// Reserved padding; always zero.
    ///
    /// Holding `_pad` at zero ensures `@bitCast(item)` is a stable,
    /// well-defined u64 hash key even if the struct is constructed via
    /// partial initialisation.  Never set this to a non-zero value.
    _pad: u8 = 0,

    /// True iff every field is equal (padding is always zero and does not
    /// affect the result).
    pub fn eql(a: EarleyItem, b: EarleyItem) bool {
        return a.bits() == b.bits();
    }

    /// The raw 64-bit representation.  Used as the hash-map key so that
    /// hashing is a single integer operation with no per-field dispatch.
    pub fn bits(self: EarleyItem) u64 {
        return @as(u64, @bitCast(self));
    }
};

// ── Chart ─────────────────────────────────────────────────────────────────────

/// The Earley chart: all sets and items for one parse run.
///
/// This is an internal structure consumed by `Parser`.  Users of the
/// library interact with `ParseResult` and `Sppf`, not `Chart` directly.
///
/// ### Lifecycle
///
/// ```zig
/// var chart = Chart.ineItem(allocator);
/// defer chart.deinit();
///
/// try chart.openSet();                         // open set 0
/// _ = try chart.addToCurrentSet(seed_item);
/// // ... predict / complete loop on set 0 ...
/// // ... scan items into next set ...
///
/// try chart.openSet();                         // open set 1
/// // ... and so on for each input token ...
/// ```
///
/// ### Invariants
///
/// - `openSet()` must be called before the first `addToCurrentSet`.
/// - Within one set, every `EarleyItem` is unique (enforced by dedup).
/// - Past sets (`getSet(i)` for i < current) are read-only and stable.
pub const Chart = struct {
    const Self = @This();

    // ── Flat item storage ──────────────────────────────────────────────────

    /// All Earley items, all sets, packed end-to-end.
    items: std.ArrayListUnmanaged(EarleyItem),

    /// `set_starts.items[i]` is the index of the first item of set `i`
    /// within `items`.  Length equals the number of sets opened so far.
    set_starts: std.ArrayListUnmanaged(u32),

    // ── Active-set deduplication ───────────────────────────────────────────

    /// Hash set for the current (active) set.
    ///
    /// Key: `EarleyItem.bits()`.  Cleared and re-seeded on each `openSet()`.
    /// After `openSet()` it already contains every item that Scan staged
    /// from the previous set, so Predict/Complete cannot re-add them.
    current_hash: std.AutoHashMapUnmanaged(u64, void),

    // ── Next-set staging area (filled by Scan) ─────────────────────────────

    /// Items staged for the *next* set by Scan.
    ///
    /// These are held here until `openSet()` is called, at which point they
    /// are flushed into `items` and `current_hash` in one batch.
    next_items: std.ArrayListUnmanaged(EarleyItem),

    /// Deduplication set for `next_items`.
    next_hash: std.AutoHashMapUnmanaged(u64, void),

    allocator: Allocator,

    // ── Lifecycle ──────────────────────────────────────────────────────────

    pub fn ineItem(allocator: Allocator) Self {
        return .{
            .items        = .{},
            .set_starts   = .{},
            .current_hash = .{},
            .next_items   = .{},
            .next_hash    = .{},
            .allocator    = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.items.deinit(self.allocator);
        self.set_starts.deinit(self.allocator);
        self.current_hash.deinit(self.allocator);
        self.next_items.deinit(self.allocator);
        self.next_hash.deinit(self.allocator);
    }

    // ── Set management ─────────────────────────────────────────────────────

    /// Open the next Earley set.
    ///
    /// On the first call this opens set 0 (no staged items to flush).
    /// On every subsequent call it:
    ///
    /// 1. Records `items.len` as the start of the new set in `set_starts`.
    /// 2. Flushes items staged by Scan (`next_items`) into the flat `items`
    ///    buffer.  These form the initial contents of the new set.
    /// 3. Seeds `current_hash` from the flushed items so that any item
    ///    already placed here by Scan is considered "already present" when
    ///    Predict/Complete try to add it later.
    /// 4. Clears the next-set staging area for the *following* set.
    ///
    /// After this call, `getSet(setCount() - 1)` returns a live slice that
    /// grows as items are added with `addToCurrentSet`.
    pub fn openSet(self: *Self) !void {
        const start: u32 = @intCast(self.items.items.len);
        try self.set_starts.append(self.allocator, start);

        self.current_hash.clearRetainingCapacity();
        for (self.next_items.items) |item| {
            try self.items.append(self.allocator, item);
            try self.current_hash.put(self.allocator, item.bits(), {});
        }
        self.next_items.clearRetainingCapacity();
        self.next_hash.clearRetainingCapacity();
    }

    // ── Item insertion ─────────────────────────────────────────────────────

    /// Add `item` to the current set (used by Predict and Complete).
    ///
    /// Returns `true` if the item was new and was appended to the set.
    /// Returns `false` if the item was already present; the call is a no-op.
    ///
    /// Because items are appended to the same `items` array that `getSet`
    /// returns a slice into, newly added items are immediately visible to
    /// an in-progress work-list loop without any extra bookkeeping.
    pub fn addToCurrentSet(self: *Self, item: EarleyItem) !bool {
        const r = try self.current_hash.getOrPut(self.allocator, item.bits());
        if (r.found_existing) return false;
        try self.items.append(self.allocator, item);
        return true;
    }

    /// Stage `item` for the *next* set (used by Scan).
    ///
    /// Returns `true` if the item was new and was staged.
    /// Returns `false` if an identical item was already staged; no-op.
    ///
    /// Staged items are flushed into the flat `items` array on the next
    /// `openSet()` call.
    pub fn addToNextSet(self: *Self, item: EarleyItem) !bool {
        const r = try self.next_hash.getOrPut(self.allocator, item.bits());
        if (r.found_existing) return false;
        try self.next_items.append(self.allocator, item);
        return true;
    }

    // ── Item access ────────────────────────────────────────────────────────

    /// Return a slice of all items in set `set_idx`.
    ///
    /// For the current (active) set this slice is live — it grows each time
    /// `addToCurrentSet` appends a new item.  An index-based loop over the
    /// returned slice therefore serves as the Earley work-list:
    ///
    /// ```zig
    /// const s = chart.setCount() - 1;
    /// var i: usize = 0;
    /// while (i < chart.getSet(s).len) : (i += 1) {
    ///     const it = chart.getSet(s)[i];
    ///     // predict / complete may call addToCurrentSet here; slice grows
    /// }
    /// ```
    ///
    /// For completed sets (any `set_idx` < current), the slice is stable
    /// and immutable.
    ///
    /// Asserts `set_idx < setCount()` in safe build modes.
    pub fn getSet(self: *const Self, set_idx: u32) []const EarleyItem {
        std.debug.assert(set_idx < self.set_starts.items.len);
        const start = self.set_starts.items[set_idx];
        const end: u32 = if (set_idx + 1 < self.set_starts.items.len)
            self.set_starts.items[set_idx + 1]
        else
            @intCast(self.items.items.len);
        return self.items.items[start..end];
    }

    /// Number of Earley sets opened so far (including the current one).
    pub fn setCount(self: *const Self) u32 {
        return @intCast(self.set_starts.items.len);
    }
};

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

// Convenience constructor — avoids repeating field names in every test.
fn eItem(rule: u16, dot: u8, origin: u32) EarleyItem {
    return .{ .rule_idx = rule, .dot = dot, .origin = origin };
}

// ── Test 1: EarleyItem size and field layout ──────────────────────────────────

test "EarleyItem: packed into exactly 8 bytes" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(EarleyItem));
}

test "EarleyItem: field round-trip" {
    const item = eItem(42, 3, 100_000);
    try testing.expectEqual(@as(u16, 42), item.rule_idx);
    try testing.expectEqual(@as(u8, 3), item.dot);
    try testing.expectEqual(@as(u32, 100_000), item.origin);
    try testing.expectEqual(@as(u8, 0), item._pad);
}

test "EarleyItem: eql and bits" {
    const a = eItem(1, 2, 3);
    const b = eItem(1, 2, 3);
    const c = eItem(1, 2, 4); // differs only in origin

    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(c));
    try testing.expectEqual(a.bits(), b.bits());
    try testing.expect(a.bits() != c.bits());
}

// ── Test 2: basic add and retrieval ──────────────────────────────────────────

test "Chart: addToCurrentSet and getSet" {
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet(); // set 0
    _ = try chart.addToCurrentSet(eItem(0, 0, 0));
    _ = try chart.addToCurrentSet(eItem(1, 0, 0));

    const s0 = chart.getSet(0);
    try testing.expectEqual(@as(usize, 2), s0.len);
    try testing.expect(s0[0].eql(eItem(0, 0, 0)));
    try testing.expect(s0[1].eql(eItem(1, 0, 0)));
}

// ── Test 3: deduplication within a set ───────────────────────────────────────

test "Chart: duplicate items in one set are rejected" {
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    const r1 = try chart.addToCurrentSet(eItem(0, 0, 0));
    const r2 = try chart.addToCurrentSet(eItem(0, 0, 0)); // exact duplicate
    const r3 = try chart.addToCurrentSet(eItem(0, 1, 0)); // different dot — not a dup

    try testing.expect(r1);  // new
    try testing.expect(!r2); // duplicate — rejected
    try testing.expect(r3);  // new

    try testing.expectEqual(@as(usize, 2), chart.getSet(0).len);
}

// ── Test 4: work-list semantics ───────────────────────────────────────────────

test "Chart: items added mid-walk are visible to the same loop" {
    // This is the core property the Earley algorithm depends on.
    // Predict/Complete add new items while we are already iterating the set.
    // The index-based loop must see those items on subsequent iterations.
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(0, 0, 0)); // seed item

    var idx: usize = 0;
    while (idx < chart.getSet(0).len) : (idx += 1) {
        // Simulate: processing item 0 triggers a predict that adds item 1.
        if (idx == 0) _ = try chart.addToCurrentSet(eItem(1, 0, 0));
        // Simulate: processing item 1 triggers a predict that adds item 2.
        if (idx == 1) _ = try chart.addToCurrentSet(eItem(2, 0, 0));
    }

    try testing.expectEqual(@as(usize, 3), chart.getSet(0).len);
    try testing.expect(chart.getSet(0)[2].eql(eItem(2, 0, 0)));
}

// ── Test 5: next-set staging and flushing ────────────────────────────────────

test "Chart: addToNextSet items appear in the next set after openSet" {
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet(); // set 0
    _ = try chart.addToCurrentSet(eItem(0, 0, 0));

    // Scan produces one item for set 1.
    const s1 = try chart.addToNextSet(eItem(0, 1, 0));
    const s2 = try chart.addToNextSet(eItem(0, 1, 0)); // duplicate — rejected
    try testing.expect(s1);
    try testing.expect(!s2);

    try chart.openSet(); // set 1: flushes the staged item

    try testing.expectEqual(@as(usize, 2), chart.setCount());
    try testing.expectEqual(@as(usize, 1), chart.getSet(0).len);
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
    try testing.expect(chart.getSet(1)[0].eql(eItem(0, 1, 0)));
}

// ── Test 6: scanned items block predict/complete duplicates ───────────────────

test "Chart: Scan-staged items are already in current_hash after openSet" {
    // If Scan places item X into the next-set staging area, and then after
    // openSet() the Predictor also tries to add X, the add must be a no-op.
    // This matters for Aycock-Horspool spontaneous completion: the predictor
    // and the scanner can independently produce the same item.
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet(); // set 0
    _ = try chart.addToNextSet(eItem(5, 0, 0)); // staged by Scan

    try chart.openSet(); // set 1: flushes eItem(5,0,0)

    const added = try chart.addToCurrentSet(eItem(5, 0, 0)); // Predict tries same item
    try testing.expect(!added); // already there — rejected
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
}

// ── Test 7: completed sets are sealed ────────────────────────────────────────

test "Chart: past set slices are stable after openSet" {
    var chart = Chart.ineItem(testing.allocator);
    defer chart.deinit();

    try chart.openSet(); // set 0
    _ = try chart.addToCurrentSet(eItem(0, 0, 0));
    _ = try chart.addToCurrentSet(eItem(1, 0, 0));
    const snapshot_len = chart.getSet(0).len;

    try chart.openSet(); // set 1
    _ = try chart.addToCurrentSet(eItem(2, 0, 1));

    // Set 0's slice is unchanged.
    try testing.expectEqual(snapshot_len, chart.getSet(0).len);
    try testing.expectEqual(@as(usize, 2), chart.getSet(0).len);

    // Set 1 has its own item.
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
    try testing.expect(chart.getSet(1)[0].eql(eItem(2, 0, 1)));
}
