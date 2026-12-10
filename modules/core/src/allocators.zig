//! Tiered explicit allocators designed to make memory optimization effortless.
//!
//! - `FrameArena`: O(1) bump-style scratch allocator reset at end-of-frame with
//!   retained capacity (zero heap syscalls in steady state).
//! - `TrackingAllocator`: Thread-safe `std.mem.Allocator` wrapper reporting exact
//!   live bytes, peak bytes, and allocation counts per subsystem.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Snapshot of allocator telemetry.
pub const AllocStats = struct {
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    total_allocated_bytes: usize = 0,
    live_allocations: usize = 0,
    total_allocations: usize = 0,
    total_frees: usize = 0,
};

/// Frame-scoped scratch arena that retains backing memory between frames so
/// per-frame temporary allocations cost zero OS calls after warm-up.
pub const FrameArena = struct {
    arena: std.heap.ArenaAllocator,
    last_frame_capacity: usize = 0,
    peak_capacity: usize = 0,
    reset_count: u64 = 0,
    retain_limit_bytes: ?usize = null,

    pub fn init(backing: Allocator) FrameArena {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
        };
    }

    /// Optional upper bound when retaining memory across frames (e.g., 16 MiB).
    pub fn initWithLimit(backing: Allocator, retain_limit_bytes: usize) FrameArena {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .retain_limit_bytes = retain_limit_bytes,
        };
    }

    pub fn deinit(self: *FrameArena) void {
        self.arena.deinit();
    }

    pub inline fn allocator(self: *FrameArena) Allocator {
        return self.arena.allocator();
    }

    pub fn queryCapacity(self: *const FrameArena) usize {
        return self.arena.queryCapacity();
    }

    /// Resets the arena at end-of-frame while retaining its warm backing buffer.
    pub fn reset(self: *FrameArena) void {
        const cap = self.arena.queryCapacity();
        self.last_frame_capacity = cap;
        if (cap > self.peak_capacity) self.peak_capacity = cap;
        self.reset_count += 1;

        const mode: std.heap.ArenaAllocator.ResetMode = if (self.retain_limit_bytes) |limit|
            .{ .retain_with_limit = limit }
        else
            .retain_capacity;
        _ = self.arena.reset(mode);
    }
};

/// Thread-safe `std.mem.Allocator` decorator that records live/peak memory budgets.
pub const TrackingAllocator = struct {
    child: Allocator,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    total_allocated_bytes: std.atomic.Value(usize) = .init(0),
    live_allocations: std.atomic.Value(usize) = .init(0),
    total_allocations: std.atomic.Value(usize) = .init(0),
    total_frees: std.atomic.Value(usize) = .init(0),

    pub fn init(child: Allocator) TrackingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *TrackingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn snapshot(self: *const TrackingAllocator) AllocStats {
        return .{
            .live_bytes = self.live_bytes.load(.monotonic),
            .peak_bytes = self.peak_bytes.load(.monotonic),
            .total_allocated_bytes = self.total_allocated_bytes.load(.monotonic),
            .live_allocations = self.live_allocations.load(.monotonic),
            .total_allocations = self.total_allocations.load(.monotonic),
            .total_frees = self.total_frees.load(.monotonic),
        };
    }

    fn updatePeak(self: *TrackingAllocator, current: usize) void {
        var prev = self.peak_bytes.load(.monotonic);
        while (current > prev) {
            prev = self.peak_bytes.cmpxchgWeak(prev, current, .monotonic, .monotonic) orelse break;
        }
    }

    fn recordAlloc(self: *TrackingAllocator, len: usize) void {
        const new_live = self.live_bytes.fetchAdd(len, .monotonic) + len;
        self.updatePeak(new_live);
        _ = self.total_allocated_bytes.fetchAdd(len, .monotonic);
        _ = self.live_allocations.fetchAdd(1, .monotonic);
        _ = self.total_allocations.fetchAdd(1, .monotonic);
    }

    fn recordResize(self: *TrackingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            const diff = new_len - old_len;
            const new_live = self.live_bytes.fetchAdd(diff, .monotonic) + diff;
            self.updatePeak(new_live);
            _ = self.total_allocated_bytes.fetchAdd(diff, .monotonic);
        } else {
            const diff = old_len - new_len;
            _ = self.live_bytes.fetchSub(diff, .monotonic);
        }
    }

    fn recordFree(self: *TrackingAllocator, len: usize) void {
        _ = self.live_bytes.fetchSub(len, .monotonic);
        _ = self.live_allocations.fetchSub(1, .monotonic);
        _ = self.total_frees.fetchAdd(1, .monotonic);
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.recordAlloc(len);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) self.recordResize(memory.len, new_len);
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.recordResize(memory.len, new_len);
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.recordFree(memory.len);
    }
};

test "TrackingAllocator accurately records live, peak, and free counts" {
    var tracker = TrackingAllocator.init(std.testing.allocator);
    const alloc = tracker.allocator();

    const a = try alloc.alloc(u8, 256);
    const b = try alloc.alloc(u32, 64); // 256 bytes

    const mid = tracker.snapshot();
    try std.testing.expectEqual(@as(usize, 512), mid.live_bytes);
    try std.testing.expectEqual(@as(usize, 512), mid.peak_bytes);
    try std.testing.expectEqual(@as(usize, 2), mid.live_allocations);

    alloc.free(a);
    alloc.free(b);

    const end = tracker.snapshot();
    try std.testing.expectEqual(@as(usize, 0), end.live_bytes);
    try std.testing.expectEqual(@as(usize, 512), end.peak_bytes);
    try std.testing.expectEqual(@as(usize, 0), end.live_allocations);
    try std.testing.expectEqual(@as(usize, 2), end.total_allocations);
    try std.testing.expectEqual(@as(usize, 2), end.total_frees);
}

test "FrameArena resets without leaking backing memory" {
    var tracker = TrackingAllocator.init(std.testing.allocator);
    var frame_arena = FrameArena.init(tracker.allocator());
    defer frame_arena.deinit();

    for (0..5) |_| {
        const slice = try frame_arena.allocator().alloc(u64, 128);
        @memset(slice, 42);
        frame_arena.reset();
    }

    try std.testing.expectEqual(@as(u64, 5), frame_arena.reset_count);
    try std.testing.expect(frame_arena.peak_capacity >= 128 * @sizeOf(u64));
}
