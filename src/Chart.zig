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
//! ## Storage layout (flat / CSR)
//!
//! All items from all sets live in a single flat `items` array.  Each set
//! is the contiguous slice `items[set_starts[i] .. set_starts[i+1]]`.
//!
//! ## Deduplication
//!
//! Within each set, items must be unique.  A hash map keyed on the raw
//! 64-bit item bit-pattern rejects duplicates in O(1).  The hash map
//! value is the item's absolute index in `items`, which is needed to
//! attach additional Earley links to already-present items.
//!
//! ## Earley links
//!
//! Every item addition records *why* the item was added — which earlier
//! items caused it.  This information is needed by `Sppf` to reconstruct
//! parse trees.
//!
//! One item can have *multiple* links (in an ambiguous grammar the same
//! item may be reachable via different derivations).  Links are stored in
//! a flat `link_pool` array; each item has a singly-linked list of links
//! rooted at `item_link_head[abs_idx]`.
//!
//! ## Work-list semantics
//!
//! Predict and Complete add items to the *current* set while the parser is
//! already iterating over it.  Because items are appended to the same flat
//! array, an index-based loop automatically picks them up with no separate
//! queue.

const std = @import("std");
const Allocator = std.mem.Allocator;

// ── EarleyItem ────────────────────────────────────────────────────────────────

/// One Earley item: the `(rule_idx, dot, origin)` triple.
///
/// Packed into `u64` so equality is one integer compare and the value
/// serves directly as a hash-map key.
pub const EarleyItem = packed struct(u64) {
    /// Input position at which this item's rule match began.
    origin: u32,
    /// Index into `grammar.rules`.
    rule_idx: u16,
    /// Number of RHS symbols already matched.  Ranges 0 .. `rule.rhs_len`.
    dot: u8,
    /// Reserved; always zero.  Stabilises the u64 hash key.
    _pad: u8 = 0,

    pub fn eql(a: EarleyItem, b: EarleyItem) bool {
        return a.bits() == b.bits();
    }

    pub fn bits(self: EarleyItem) u64 {
        return @as(u64, @bitCast(self));
    }
};

// ── EarleyLink ────────────────────────────────────────────────────────────────

/// Why an Earley item was added to the chart.
///
/// Used by `Sppf` to walk backward through derivations and reconstruct
/// parse trees.
pub const LinkKind = enum(u8) {
    /// Seed or predict item (dot = 0): no predecessor, no SPPF contribution.
    none,
    /// Advanced by scanning a terminal from the previous set.
    scan,
    /// Advanced because a nonterminal completed (Complete operation).
    complete,
    /// Advanced by Aycock-Horspool spontaneous completion of a nullable nt.
    ah_nullable,
};

/// A single reason why an item was added.
///
/// Items may have more than one link (in ambiguous grammars); links form a
/// singly-linked list via `next` (index into `Chart.link_pool`;
/// `NO_LINK` = end of list).
pub const EarleyLink = struct {
    kind: LinkKind,

    /// Absolute index (in `Chart.items`) of the item that was the
    /// "left context" — i.e. the predecessor item with dot one less.
    /// `NO_LINK` for `.none` seeds.
    pred_abs: u32,

    /// Meaning depends on `kind`:
    ///
    ///   - `.complete`:    absolute index of the completing item `[A→γ•,k]`
    ///   - `.ah_nullable`: the nullable nonterminal index (cast from u32)
    ///   - `.scan`, `.none`: unused (`NO_LINK`)
    comp_abs: u32,

    /// Index of the next link for the same item, or `NO_LINK`.
    next: u32,
};

/// Sentinel value meaning "no link" or "end of list".
pub const NO_LINK: u32 = std.math.maxInt(u32);

/// Convenience constructor for a link-less item add (seeds and predicted items).
pub fn noLink() EarleyLink {
    return .{ .kind = .none, .pred_abs = NO_LINK, .comp_abs = NO_LINK, .next = NO_LINK };
}

// ── EarleyLinkIter ────────────────────────────────────────────────────────────

/// Iterator over all links for one item.
pub const EarleyLinkIter = struct {
    pool:    []const EarleyLink,
    current: u32,

    pub fn next(self: *EarleyLinkIter) ?EarleyLink {
        if (self.current == NO_LINK) return null;
        const link = self.pool[self.current];
        self.current = link.next;
        return link;
    }
};

// ── Chart ─────────────────────────────────────────────────────────────────────

pub const Chart = struct {
    const Self = @This();

    // ── Flat item storage ──────────────────────────────────────────────────

    /// All Earley items, all sets, packed end-to-end.
    items: std.ArrayListUnmanaged(EarleyItem),

    /// `set_starts.items[i]` = index of the first item of set `i`.
    set_starts: std.ArrayListUnmanaged(u32),

    // ── Link storage ───────────────────────────────────────────────────────

    /// All Earley links, all items.  Each link may chain to another via `next`.
    link_pool: std.ArrayListUnmanaged(EarleyLink),

    /// `item_link_head.items[abs_idx]` = index in `link_pool` of the first
    /// link for the item at absolute position `abs_idx` in `items`.
    item_link_head: std.ArrayListUnmanaged(u32),

    // ── Active-set deduplication ───────────────────────────────────────────

    /// Key: item bits.  Value: absolute index in `items`.
    current_hash: std.AutoHashMapUnmanaged(u64, u32),

    // ── Next-set staging area (filled by Scan) ─────────────────────────────

    next_items: std.ArrayListUnmanaged(EarleyItem),
    /// Per-next-item link heads (parallel to `next_items`).
    next_item_link_head: std.ArrayListUnmanaged(u32),
    /// Key: item bits.  Value: index in `next_items`.
    next_hash: std.AutoHashMapUnmanaged(u64, u32),

    allocator: Allocator,

    // ── Lifecycle ──────────────────────────────────────────────────────────

    pub fn init(allocator: Allocator) Self {
        return .{
            .items               = .empty,
            .set_starts          = .empty,
            .link_pool           = .empty,
            .item_link_head      = .empty,
            .current_hash        = .{},
            .next_items          = .empty,
            .next_item_link_head = .empty,
            .next_hash           = .{},
            .allocator           = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.items.deinit(self.allocator);
        self.set_starts.deinit(self.allocator);
        self.link_pool.deinit(self.allocator);
        self.item_link_head.deinit(self.allocator);
        self.current_hash.deinit(self.allocator);
        self.next_items.deinit(self.allocator);
        self.next_item_link_head.deinit(self.allocator);
        self.next_hash.deinit(self.allocator);
    }

    // ── Set management ─────────────────────────────────────────────────────

    /// Open the next Earley set.
    ///
    /// Flushes staged next-set items (from Scan) into the flat buffer,
    /// rebuilds `current_hash` with their absolute indices, and clears the
    /// staging area.
    pub fn openSet(self: *Self) !void {
        const start: u32 = @intCast(self.items.items.len);
        try self.set_starts.append(self.allocator, start);

        self.current_hash.clearRetainingCapacity();
        for (self.next_items.items, 0..) |nitem, ni| {
            const abs_idx: u32 = @intCast(self.items.items.len);
            try self.items.append(self.allocator, nitem);
            try self.item_link_head.append(self.allocator, self.next_item_link_head.items[ni]);
            try self.current_hash.put(self.allocator, nitem.bits(), abs_idx);
        }
        self.next_items.clearRetainingCapacity();
        self.next_item_link_head.clearRetainingCapacity();
        self.next_hash.clearRetainingCapacity();
    }

    // ── Item insertion ─────────────────────────────────────────────────────

    /// Add `item` to the current set, recording `link` as the reason.
    ///
    /// If `item` is new: appends it and returns `true`.
    /// If `item` already exists: prepends `link` to its existing link list
    /// (recording the additional derivation) and returns `false`.
    ///
    /// Callers always record a link regardless of whether the item is new,
    /// which is what allows `Sppf` to discover all derivations.
    pub fn addToCurrentSet(self: *Self, item: EarleyItem, link: EarleyLink) !bool {
        const r = try self.current_hash.getOrPut(self.allocator, item.bits());
        if (r.found_existing) {
            // Item exists — prepend an additional link to record this derivation.
            const item_abs = r.value_ptr.*;
            const link_idx: u32 = @intCast(self.link_pool.items.len);
            var new_link = link;
            new_link.next = self.item_link_head.items[item_abs];
            try self.link_pool.append(self.allocator, new_link);
            self.item_link_head.items[item_abs] = link_idx;
            return false;
        }
        // New item — record it and its first link.
        const abs_idx: u32 = @intCast(self.items.items.len);
        r.value_ptr.* = abs_idx;
        try self.items.append(self.allocator, item);
        const link_idx: u32 = @intCast(self.link_pool.items.len);
        var first_link = link;
        first_link.next = NO_LINK;
        try self.link_pool.append(self.allocator, first_link);
        try self.item_link_head.append(self.allocator, link_idx);
        return true;
    }

    /// Stage `item` for the *next* set (used by Scan).
    ///
    /// If `item` is new in the staging area: stages it and returns `true`.
    /// If already staged: prepends `link` to its link list and returns `false`.
    pub fn addToNextSet(self: *Self, item: EarleyItem, link: EarleyLink) !bool {
        const r = try self.next_hash.getOrPut(self.allocator, item.bits());
        if (r.found_existing) {
            const next_item_idx = r.value_ptr.*;
            const link_idx: u32 = @intCast(self.link_pool.items.len);
            var new_link = link;
            new_link.next = self.next_item_link_head.items[next_item_idx];
            try self.link_pool.append(self.allocator, new_link);
            self.next_item_link_head.items[next_item_idx] = link_idx;
            return false;
        }
        const next_item_idx: u32 = @intCast(self.next_items.items.len);
        r.value_ptr.* = next_item_idx;
        try self.next_items.append(self.allocator, item);
        const link_idx: u32 = @intCast(self.link_pool.items.len);
        var first_link = link;
        first_link.next = NO_LINK;
        try self.link_pool.append(self.allocator, first_link);
        try self.next_item_link_head.append(self.allocator, link_idx);
        return true;
    }

    // ── Item access ────────────────────────────────────────────────────────

    /// Return a slice of all items in set `set_idx`.
    ///
    /// For the current (active) set the slice grows live as items are added —
    /// the Parser's work-list loop uses this property.
    pub fn getSet(self: *const Self, set_idx: u32) []const EarleyItem {
        std.debug.assert(set_idx < self.set_starts.items.len);
        const start = self.set_starts.items[set_idx];
        const end: u32 = if (set_idx + 1 < self.set_starts.items.len)
            self.set_starts.items[set_idx + 1]
        else
            @intCast(self.items.items.len);
        return self.items.items[start..end];
    }

    /// Absolute index of item `rel_idx` within set `set_idx`.
    ///
    /// Used by `Parser` to build links: each link needs the absolute index
    /// of the predecessor/completer item, not the relative position within
    /// its set.
    pub fn absoluteIdx(self: *const Self, set_idx: u32, rel_idx: u32) u32 {
        return self.set_starts.items[set_idx] + rel_idx;
    }

    /// Return an iterator over all links for the item at `abs_idx`.
    pub fn linksOf(self: *const Self, abs_idx: u32) EarleyLinkIter {
        return .{
            .pool    = self.link_pool.items,
            .current = self.item_link_head.items[abs_idx],
        };
    }

    /// Number of Earley sets opened so far (including the current one).
    pub fn setCount(self: *const Self) u32 {
        return @intCast(self.set_starts.items.len);
    }
};

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn eItem(rule: u16, dot: u8, origin: u32) EarleyItem {
    return .{ .rule_idx = rule, .dot = dot, .origin = origin };
}

// ── Test 1: EarleyItem ────────────────────────────────────────────────────────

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
    const c = eItem(1, 2, 4);
    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(c));
    try testing.expectEqual(a.bits(), b.bits());
    try testing.expect(a.bits() != c.bits());
}

// ── Test 2: basic add and retrieval ──────────────────────────────────────────

test "Chart: addToCurrentSet and getSet" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(0, 0, 0), noLink());
    _ = try chart.addToCurrentSet(eItem(1, 0, 0), noLink());

    const s0 = chart.getSet(0);
    try testing.expectEqual(@as(usize, 2), s0.len);
    try testing.expect(s0[0].eql(eItem(0, 0, 0)));
    try testing.expect(s0[1].eql(eItem(1, 0, 0)));
}

// ── Test 3: deduplication ────────────────────────────────────────────────────

test "Chart: duplicate items are rejected but links are recorded" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    const r1 = try chart.addToCurrentSet(eItem(0, 0, 0), noLink());
    const r2 = try chart.addToCurrentSet(eItem(0, 0, 0), noLink()); // duplicate
    const r3 = try chart.addToCurrentSet(eItem(0, 1, 0), noLink()); // different dot

    try testing.expect(r1);
    try testing.expect(!r2); // rejected — but link was recorded
    try testing.expect(r3);

    // Only 2 items in the set (dedup works).
    try testing.expectEqual(@as(usize, 2), chart.getSet(0).len);

    // The first item (abs index 0) now has 2 links chained together.
    var iter = chart.linksOf(0);
    _ = iter.next().?; // first link (from r2 add, prepended)
    _ = iter.next().?; // second link (from r1 add)
    try testing.expect(iter.next() == null);
}

// ── Test 4: work-list semantics ───────────────────────────────────────────────

test "Chart: items added mid-walk are visible to the same loop" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(0, 0, 0), noLink());

    var idx: usize = 0;
    while (idx < chart.getSet(0).len) : (idx += 1) {
        if (idx == 0) _ = try chart.addToCurrentSet(eItem(1, 0, 0), noLink());
        if (idx == 1) _ = try chart.addToCurrentSet(eItem(2, 0, 0), noLink());
    }

    try testing.expectEqual(@as(usize, 3), chart.getSet(0).len);
    try testing.expect(chart.getSet(0)[2].eql(eItem(2, 0, 0)));
}

// ── Test 5: next-set staging ──────────────────────────────────────────────────

test "Chart: addToNextSet items appear in the next set after openSet" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(0, 0, 0), noLink());

    const s1 = try chart.addToNextSet(eItem(0, 1, 0), noLink());
    const s2 = try chart.addToNextSet(eItem(0, 1, 0), noLink()); // duplicate
    try testing.expect(s1);
    try testing.expect(!s2);

    try chart.openSet();

    try testing.expectEqual(@as(usize, 2), chart.setCount());
    try testing.expectEqual(@as(usize, 1), chart.getSet(0).len);
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
    try testing.expect(chart.getSet(1)[0].eql(eItem(0, 1, 0)));
}

// ── Test 6: scanned items seed current_hash ───────────────────────────────────

test "Chart: Scan-staged items are already in current_hash after openSet" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToNextSet(eItem(5, 0, 0), noLink());

    try chart.openSet();

    const added = try chart.addToCurrentSet(eItem(5, 0, 0), noLink());
    try testing.expect(!added);
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
}

// ── Test 7: past sets are sealed ─────────────────────────────────────────────

test "Chart: past set slices are stable after openSet" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(0, 0, 0), noLink());
    _ = try chart.addToCurrentSet(eItem(1, 0, 0), noLink());
    const snapshot_len = chart.getSet(0).len;

    try chart.openSet();
    _ = try chart.addToCurrentSet(eItem(2, 0, 1), noLink());

    try testing.expectEqual(snapshot_len, chart.getSet(0).len);
    try testing.expectEqual(@as(usize, 2), chart.getSet(0).len);
    try testing.expectEqual(@as(usize, 1), chart.getSet(1).len);
    try testing.expect(chart.getSet(1)[0].eql(eItem(2, 0, 1)));
}

// ── Test 8: absoluteIdx ───────────────────────────────────────────────────────

test "Chart: absoluteIdx maps set+relative to flat index" {
    var chart = Chart.init(testing.allocator);
    defer chart.deinit();

    try chart.openSet(); // set 0
    _ = try chart.addToCurrentSet(eItem(0, 0, 0), noLink()); // abs 0
    _ = try chart.addToCurrentSet(eItem(1, 0, 0), noLink()); // abs 1

    _ = try chart.addToNextSet(eItem(0, 1, 0), noLink()); // will be abs 2

    try chart.openSet(); // set 1
    _ = try chart.addToCurrentSet(eItem(2, 0, 1), noLink()); // abs 3

    try testing.expectEqual(@as(u32, 0), chart.absoluteIdx(0, 0));
    try testing.expectEqual(@as(u32, 1), chart.absoluteIdx(0, 1));
    try testing.expectEqual(@as(u32, 2), chart.absoluteIdx(1, 0));
    try testing.expectEqual(@as(u32, 3), chart.absoluteIdx(1, 1));
}
