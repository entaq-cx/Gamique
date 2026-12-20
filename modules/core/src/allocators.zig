//! Tiered explicit allocators designed to make memory optimization effortless.
//!
//! - `FrameArena`: O(1) bump-style scratch allocator reset at end-of-frame with
//!   retained capacity (zero heap syscalls in steady state).
//! - `TrackingAllocator`: Thread-safe `std.mem.Allocator` wrapper reporting exact
//!   live bytes, peak bytes, and allocation counts per subsystem.

const std = @import("std");
const tracy = @import("tracy.zig");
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

/// Shared atomic byte counter tracking true simultaneous live and peak bytes across
/// multiple `TrackingAllocator` instances belonging to an `AllocatorRegistry`.
pub const AggregateCounters = struct {
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),

    fn updatePeak(self: *AggregateCounters, current: usize) void {
        var prev = self.peak_bytes.load(.monotonic);
        while (current > prev) {
            prev = self.peak_bytes.cmpxchgWeak(prev, current, .monotonic, .monotonic) orelse break;
        }
    }

    pub fn onAdd(self: *AggregateCounters, delta: usize) void {
        if (delta == 0) return;
        const new_live = self.live_bytes.fetchAdd(delta, .monotonic) + delta;
        self.updatePeak(new_live);
    }

    pub fn onSub(self: *AggregateCounters, delta: usize) void {
        if (delta == 0) return;
        _ = self.live_bytes.fetchSub(delta, .monotonic);
    }
};

/// Thread-safe `std.mem.Allocator` decorator that records live/peak memory budgets.
pub const TrackingAllocator = struct {
    child: Allocator,
    name: ?[:0]const u8 = null,
    aggregate: ?*AggregateCounters = null,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    total_allocated_bytes: std.atomic.Value(usize) = .init(0),
    live_allocations: std.atomic.Value(usize) = .init(0),
    total_allocations: std.atomic.Value(usize) = .init(0),
    total_frees: std.atomic.Value(usize) = .init(0),

    pub fn init(child: Allocator) TrackingAllocator {
        return .{ .child = child };
    }

    pub fn initNamed(child: Allocator, name: [:0]const u8) TrackingAllocator {
        return .{ .child = child, .name = name };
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
        if (self.aggregate) |agg| agg.onAdd(len);
        _ = self.total_allocated_bytes.fetchAdd(len, .monotonic);
        _ = self.live_allocations.fetchAdd(1, .monotonic);
        _ = self.total_allocations.fetchAdd(1, .monotonic);
    }

    fn recordResize(self: *TrackingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            const diff = new_len - old_len;
            const new_live = self.live_bytes.fetchAdd(diff, .monotonic) + diff;
            self.updatePeak(new_live);
            if (self.aggregate) |agg| agg.onAdd(diff);
            _ = self.total_allocated_bytes.fetchAdd(diff, .monotonic);
        } else {
            const diff = old_len - new_len;
            _ = self.live_bytes.fetchSub(diff, .monotonic);
            if (self.aggregate) |agg| agg.onSub(diff);
        }
    }

    fn recordFree(self: *TrackingAllocator, len: usize) void {
        _ = self.live_bytes.fetchSub(len, .monotonic);
        if (self.aggregate) |agg| agg.onSub(len);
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
        if (self.name) |n| tracy.allocNamed(ptr, len, n);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.recordResize(memory.len, new_len);
            if (self.name) |n| {
                tracy.freeNamed(memory.ptr, n);
                if (new_len > 0) tracy.allocNamed(memory.ptr, new_len, n);
            }
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (comptime tracy.enabled) {
            if (self.name) |n| {
                if (memory.len > 0) {
                    // Avoid child.rawRemap relocating and freeing `memory.ptr` before
                    // `tracy.freeNamed` runs (which would race with another thread
                    // reallocating the same address). Try in-place `rawResize` first;
                    // if relocation is required, return `null` so `Allocator.realloc`
                    // takes `allocFn -> memcpy -> freeFn`, where `freeNamed` strictly
                    // precedes `rawFree`.
                    if (self.child.rawResize(memory, alignment, new_len, ret_addr)) {
                        self.recordResize(memory.len, new_len);
                        tracy.freeNamed(memory.ptr, n);
                        if (new_len > 0) tracy.allocNamed(memory.ptr, new_len, n);
                        return memory.ptr;
                    }
                    return null;
                }
                const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
                self.recordResize(memory.len, new_len);
                if (new_len > 0) tracy.allocNamed(ptr, new_len, n);
                return ptr;
            }
        }
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.recordResize(memory.len, new_len);
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (self.name) |n| tracy.freeNamed(memory.ptr, n);
        self.child.rawFree(memory, alignment, ret_addr);
        self.recordFree(memory.len);
    }
};

pub const SubsystemBudget = struct {
    name: [:0]const u8,
    budget_bytes: usize = 0,
};

pub const SubsystemSnapshot = struct {
    name: [:0]const u8,
    budget_bytes: usize = 0,
    stats: AllocStats = .{},

    pub inline fn usageRatio(self: SubsystemSnapshot) f32 {
        if (self.budget_bytes == 0) return 0.0;
        return @as(f32, @floatFromInt(self.stats.live_bytes)) / @as(f32, @floatFromInt(self.budget_bytes));
    }

    pub inline fn isOverBudget(self: SubsystemSnapshot) bool {
        return self.budget_bytes > 0 and self.stats.live_bytes > self.budget_bytes;
    }
};

/// Fixed-capacity registry of per-subsystem `TrackingAllocator` instances and memory budgets.
/// Note: must stay pinned in memory once allocators are handed out (`AllocatorRegistry` stores
/// `TrackingAllocator` structs in place).
pub const AllocatorRegistry = struct {
    pub const max_subsystems: usize = 16;

    const Entry = struct {
        name: [:0]const u8 = "",
        budget_bytes: usize = 0,
        tracker: TrackingAllocator = undefined,
    };

    entries: [max_subsystems]Entry = @splat(.{}),
    count: usize = 0,
    aggregate: AggregateCounters = .{},
    lock: std.atomic.Value(bool) = .init(false),

    pub fn init() AllocatorRegistry {
        return .{};
    }

    inline fn acquire(self: *AllocatorRegistry) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    inline fn release(self: *AllocatorRegistry) void {
        self.lock.store(false, .release);
    }

    pub fn register(
        self: *AllocatorRegistry,
        name: [:0]const u8,
        child: Allocator,
        budget_bytes: usize,
    ) error{ RegistryFull, AlreadyRegistered }!*TrackingAllocator {
        self.acquire();
        defer self.release();

        for (self.entries[0..self.count]) |*e| {
            if (std.mem.eql(u8, e.name, name)) return error.AlreadyRegistered;
        }
        if (self.count >= max_subsystems) return error.RegistryFull;

        const idx = self.count;
        self.entries[idx] = .{
            .name = name,
            .budget_bytes = budget_bytes,
            .tracker = .{
                .child = child,
                .name = name,
                .aggregate = &self.aggregate,
            },
        };
        self.count += 1;
        return &self.entries[idx].tracker;
    }

    pub fn setBudget(self: *AllocatorRegistry, name: [:0]const u8, budget_bytes: usize) bool {
        self.acquire();
        defer self.release();
        for (self.entries[0..self.count]) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                e.budget_bytes = budget_bytes;
                return true;
            }
        }
        return false;
    }

    pub fn find(self: *AllocatorRegistry, name: []const u8) ?*TrackingAllocator {
        self.acquire();
        defer self.release();
        for (self.entries[0..self.count]) |*e| {
            if (std.mem.eql(u8, e.name, name)) return &e.tracker;
        }
        return null;
    }

    pub fn snapshot(self: *AllocatorRegistry, out: *[max_subsystems]SubsystemSnapshot) []const SubsystemSnapshot {
        self.acquire();
        defer self.release();
        for (0..self.count) |i| {
            out[i] = .{
                .name = self.entries[i].name,
                .budget_bytes = self.entries[i].budget_bytes,
                .stats = self.entries[i].tracker.snapshot(),
            };
        }
        return out[0..self.count];
    }

    pub fn totalSnapshot(self: *AllocatorRegistry) AllocStats {
        self.acquire();
        defer self.release();
        var total: AllocStats = .{};
        for (self.entries[0..self.count]) |*e| {
            const st = e.tracker.snapshot();
            total.live_bytes += st.live_bytes;
            total.total_allocated_bytes += st.total_allocated_bytes;
            total.live_allocations += st.live_allocations;
            total.total_allocations += st.total_allocations;
            total.total_frees += st.total_frees;
        }
        total.peak_bytes = @max(self.aggregate.peak_bytes.load(.monotonic), total.live_bytes);
        return total;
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

test "AllocatorRegistry tracks per-subsystem budgets, ratios, and root totals" {
    var root = TrackingAllocator.init(std.testing.allocator);
    var registry = AllocatorRegistry.init();

    const r2d_tracker = try registry.register("render2d", root.allocator(), 512);
    const r3d_tracker = try registry.register("render3d", root.allocator(), 1024);
    try std.testing.expectError(error.AlreadyRegistered, registry.register("render2d", root.allocator(), 128));
    try std.testing.expect(registry.find("render2d") == r2d_tracker);
    try std.testing.expect(registry.find("missing") == null);

    const buf2d = try r2d_tracker.allocator().alloc(u8, 640); // over 512 budget
    defer r2d_tracker.allocator().free(buf2d);

    const buf3d = try r3d_tracker.allocator().alloc(u8, 256); // 25% of 1024 budget
    defer r3d_tracker.allocator().free(buf3d);

    var snaps: [AllocatorRegistry.max_subsystems]SubsystemSnapshot = undefined;
    const list = registry.snapshot(&snaps);
    try std.testing.expectEqual(@as(usize, 2), list.len);

    try std.testing.expectEqualStrings("render2d", list[0].name);
    try std.testing.expect(list[0].isOverBudget());
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), list[0].usageRatio(), 1e-4);

    try std.testing.expectEqualStrings("render3d", list[1].name);
    try std.testing.expect(!list[1].isOverBudget());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), list[1].usageRatio(), 1e-4);

    const total = registry.totalSnapshot();
    try std.testing.expectEqual(@as(usize, 896), total.live_bytes);
    try std.testing.expectEqual(root.snapshot().live_bytes, total.live_bytes);
}

test "AllocatorRegistry totalSnapshot tracks true simultaneous peak rather than sum of peaks" {
    var root = TrackingAllocator.init(std.testing.allocator);
    var registry = AllocatorRegistry.init();

    const sub_a = try registry.register("sub_a", root.allocator(), 0);
    const sub_b = try registry.register("sub_b", root.allocator(), 0);

    // Phase 1: A peaks at 1024 while B is 0 -> simultaneous peak = 1024
    const a1 = try sub_a.allocator().alloc(u8, 1024);
    sub_a.allocator().free(a1);

    // Phase 2: B peaks at 768 while A is 0 -> simultaneous peak stays 1024 (NOT 1792!)
    const b1 = try sub_b.allocator().alloc(u8, 768);
    try std.testing.expectEqual(@as(usize, 1024), registry.totalSnapshot().peak_bytes);

    // Phase 3: A holds 512 simultaneously with B's 768 -> simultaneous peak becomes 1280
    const a2 = try sub_a.allocator().alloc(u8, 512);
    try std.testing.expectEqual(@as(usize, 1280), registry.totalSnapshot().peak_bytes);
    try std.testing.expectEqual(@as(usize, 1280), registry.totalSnapshot().live_bytes);

    sub_a.allocator().free(a2);
    sub_b.allocator().free(b1);
    try std.testing.expectEqual(@as(usize, 0), registry.totalSnapshot().live_bytes);
    try std.testing.expectEqual(@as(usize, 1280), registry.totalSnapshot().peak_bytes);
}
