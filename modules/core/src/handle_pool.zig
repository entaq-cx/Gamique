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

        const Slot = struct {
            generation: u32 = 1,
            occupied: bool = false,
            value: T = undefined,
        };

        slots: std.ArrayList(Slot) = .empty,
        free_list: std.ArrayList(u32) = .empty,
        live_count: usize = 0,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.slots.deinit(gpa);
            self.free_list.deinit(gpa);
            self.live_count = 0;
        }

        pub fn count(self: *const Self) usize {
            return self.live_count;
        }

        pub fn insert(self: *Self, gpa: Allocator, value: T) !HandleType {
            if (self.free_list.pop()) |idx| {
                const slot = &self.slots.items[idx];
                std.debug.assert(!slot.occupied);
                slot.occupied = true;
                slot.value = value;
                self.live_count += 1;
                return .{ .index = idx, .generation = slot.generation };
            }

            const idx: u32 = @intCast(self.slots.items.len);
            try self.slots.append(gpa, .{
                .generation = 1,
                .occupied = true,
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
            if (!self.isValid(handle)) return null;
            const slot = &self.slots.items[handle.index];
            const removed = slot.value;
            slot.occupied = false;
            slot.value = undefined;
            // Bump generation, skipping 0 (reserved for invalid sentinel).
            slot.generation +%= 1;
            if (slot.generation == 0) slot.generation = 1;
            self.live_count -= 1;
            self.free_list.append(gpa, handle.index) catch {};
            return removed;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.free_list.clearRetainingCapacity();
            for (self.slots.items) |*slot| {
                if (slot.occupied) {
                    slot.occupied = false;
                    slot.value = undefined;
                    slot.generation +%= 1;
                    if (slot.generation == 0) slot.generation = 1;
                }
            }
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
