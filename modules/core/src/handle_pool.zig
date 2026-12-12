//! Generational handles and contiguous slot pools.
//!
//! Replaces heap-allocated objects and reference counting with cache-friendly
//! value-typed `Handle(Tag)` IDs that catch use-after-free in O(1).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Strongly-typed 64-bit generational handle (`index` + `generation`).
/// Generation `0` is reserved as the invalid sentinel.
pub fn Handle(comptime Tag: type) type {
    return packed struct(u64) {
        const Self = @This();
        pub const tag_type = Tag;

        index: u32,
        generation: u32,

        pub const invalid: Self = .{ .index = 0, .generation = 0 };

        pub inline fn isValid(self: Self) bool {
            return self.generation != 0;
        }

        pub inline fn eql(a: Self, b: Self) bool {
            return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
        }

        pub inline fn toU64(self: Self) u64 {
            return @bitCast(self);
        }

        pub inline fn fromU64(raw: u64) Self {
            return @bitCast(raw);
        }
    };
}

/// Contiguous generational resource pool with O(1) insert, lookup, and removal.
pub fn HandlePool(comptime Tag: type, comptime T: type) type {
    return struct {
        const Self = @This();
        pub const HandleType = Handle(Tag);

        const free_sentinel: u32 = std.math.maxInt(u32);

        const Slot = struct {
            generation: u32 = 1,
            occupied: bool = false,
            next_free: u32 = free_sentinel,
            value: T = undefined,
        };

        slots: std.ArrayList(Slot) = .empty,
        free_head: u32 = free_sentinel,
        live_count: usize = 0,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.slots.deinit(gpa);
            self.free_head = free_sentinel;
            self.live_count = 0;
        }

        pub fn count(self: *const Self) usize {
            return self.live_count;
        }

        pub fn insert(self: *Self, gpa: Allocator, value: T) !HandleType {
            if (self.free_head != free_sentinel) {
                const idx = self.free_head;
                const slot = &self.slots.items[idx];
                std.debug.assert(!slot.occupied);
                self.free_head = slot.next_free;
                slot.next_free = free_sentinel;
                slot.occupied = true;
                slot.value = value;
                self.live_count += 1;
                return .{ .index = idx, .generation = slot.generation };
            }

            if (self.slots.items.len >= free_sentinel) return error.OutOfMemory;
            const idx: u32 = @intCast(self.slots.items.len);
            try self.slots.append(gpa, .{
                .generation = 1,
                .occupied = true,
                .next_free = free_sentinel,
                .value = value,
            });
            self.live_count += 1;
            return .{ .index = idx, .generation = 1 };
        }

        pub fn isValid(self: *const Self, handle: HandleType) bool {
            if (!handle.isValid()) return false;
            if (handle.index >= self.slots.items.len) return false;
            const slot = &self.slots.items[handle.index];
            return slot.occupied and slot.generation == handle.generation;
        }

        pub fn get(self: *Self, handle: HandleType) ?*T {
            if (!self.isValid(handle)) return null;
            return &self.slots.items[handle.index].value;
        }

        pub fn getConst(self: *const Self, handle: HandleType) ?*const T {
            if (!self.isValid(handle)) return null;
            return &self.slots.items[handle.index].value;
        }

        pub fn remove(self: *Self, gpa: Allocator, handle: HandleType) ?T {
            _ = gpa;
            if (!self.isValid(handle)) return null;
            const slot = &self.slots.items[handle.index];
            const removed = slot.value;
            slot.occupied = false;
            slot.value = undefined;
            // Bump generation, skipping 0 (reserved for invalid sentinel).
            slot.generation +%= 1;
            if (slot.generation == 0) slot.generation = 1;
            slot.next_free = self.free_head;
            self.free_head = handle.index;
            self.live_count -= 1;
            return removed;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            const len = self.slots.items.len;
            if (len == 0) {
                self.free_head = free_sentinel;
                self.live_count = 0;
                return;
            }
            for (self.slots.items, 0..) |*slot, i| {
                if (slot.occupied) {
                    slot.occupied = false;
                    slot.value = undefined;
                    slot.generation +%= 1;
                    if (slot.generation == 0) slot.generation = 1;
                }
                slot.next_free = if (i + 1 < len) @intCast(i + 1) else free_sentinel;
            }
            self.free_head = 0;
            self.live_count = 0;
        }
    };
}

test "HandlePool inserts, recycles slots, and rejects stale handles" {
    const DummyTag = struct {};
    var pool: HandlePool(DummyTag, u32) = .{};
    defer pool.deinit(std.testing.allocator);

    const h1 = try pool.insert(std.testing.allocator, 100);
    const h2 = try pool.insert(std.testing.allocator, 200);
    try std.testing.expectEqual(@as(usize, 2), pool.count());
    try std.testing.expectEqual(@as(u32, 100), pool.get(h1).?.*);
    try std.testing.expectEqual(@as(u32, 200), pool.get(h2).?.*);

    const removed = pool.remove(std.testing.allocator, h1);
    try std.testing.expectEqual(@as(?u32, 100), removed);
    try std.testing.expect(!pool.isValid(h1));
    try std.testing.expect(pool.get(h1) == null);

    // Reuses h1's index with bumped generation
    const h3 = try pool.insert(std.testing.allocator, 300);
    try std.testing.expectEqual(h1.index, h3.index);
    try std.testing.expect(h3.generation != h1.generation);
    try std.testing.expect(!pool.isValid(h1));
    try std.testing.expectEqual(@as(u32, 300), pool.get(h3).?.*);
}

test "HandlePool clearRetainingCapacity recycles all slots without growth and invalidates old handles" {
    const DummyTag = struct {};
    var pool: HandlePool(DummyTag, u32) = .{};
    defer pool.deinit(std.testing.allocator);

    // Clearing an empty pool is a safe no-op.
    pool.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), pool.count());
    try std.testing.expectEqual(@as(usize, 0), pool.slots.items.len);

    var prev_handles: [16]Handle(DummyTag) = undefined;
    for (0..16) |i| {
        prev_handles[i] = try pool.insert(std.testing.allocator, @intCast(i));
    }
    // Remove a couple of slots before clearing to test mixed occupied/unoccupied clear.
    _ = pool.remove(std.testing.failing_allocator, prev_handles[3]);
    _ = pool.remove(std.testing.failing_allocator, prev_handles[11]);
    try std.testing.expectEqual(@as(usize, 14), pool.count());

    const initial_len = pool.slots.items.len;
    const initial_cap = pool.slots.capacity;

    // Repeated clear + reinsert loops must reuse the existing 16 slots with zero extra allocations.
    for (0..32) |round| {
        pool.clearRetainingCapacity();
        // Repeated clear must be idempotent.
        pool.clearRetainingCapacity();
        try std.testing.expectEqual(@as(usize, 0), pool.count());

        for (prev_handles) |old_h| {
            try std.testing.expect(!pool.isValid(old_h));
        }

        for (0..16) |i| {
            // Re-inserting up to initial_len must not allocate (failing_allocator verifies zero heap ops).
            const h = try pool.insert(std.testing.failing_allocator, @intCast(round * 100 + i));
            try std.testing.expectEqual(@as(u32, @intCast(i)), h.index);
            try std.testing.expect(h.generation != prev_handles[i].generation);
            try std.testing.expect(!pool.isValid(prev_handles[i]));
            try std.testing.expectEqual(@as(u32, @intCast(round * 100 + i)), pool.get(h).?.*);
            prev_handles[i] = h;
        }

        try std.testing.expectEqual(@as(usize, 16), pool.count());
        try std.testing.expectEqual(initial_len, pool.slots.items.len);
        try std.testing.expectEqual(initial_cap, pool.slots.capacity);
    }

    // Inserting one more beyond the recycled 16 cleanly allocates slot 16.
    const extra = try pool.insert(std.testing.allocator, 9999);
    try std.testing.expectEqual(@as(u32, 16), extra.index);
    try std.testing.expectEqual(@as(usize, 17), pool.slots.items.len);
}
