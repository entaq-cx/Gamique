//! Double-buffered frame event queues (`EventQueue(T)`) and type-erased `EventBus`.
//!
//! Swapping buffers retains allocated capacity across frames so steady-state
//! event dispatch performs zero heap allocations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const world_mod = @import("world.zig");

/// Monotonic per-consumer cursor into an `EventQueue(T)`.
pub fn EventReader(comptime T: type) type {
    return struct {
        const Self = @This();
        next_seq: u64 = 0,

        pub fn next(self: *Self, q: *const EventQueue(T)) ?*const T {
            const oldest = q.prev_start_seq;
            if (self.next_seq < oldest) {
                self.next_seq = oldest;
            }
            if (self.next_seq >= q.total_emitted) return null;

            const seq = self.next_seq;
            self.next_seq += 1;

            if (seq < q.curr_start_seq) {
                const idx: usize = @intCast(seq - q.prev_start_seq);
                if (idx < q.prev_frame.items.len) return &q.prev_frame.items[idx];
            }
            const cidx: usize = @intCast(seq - q.curr_start_seq);
            if (cidx < q.curr_frame.items.len) return &q.curr_frame.items[cidx];
            return null;
        }

        pub fn unreadCount(self: *const Self, q: *const EventQueue(T)) usize {
            const effective = @max(self.next_seq, q.prev_start_seq);
            if (effective >= q.total_emitted) return 0;
            return @intCast(q.total_emitted - effective);
        }

        pub fn skipToEnd(self: *Self, q: *const EventQueue(T)) void {
            self.next_seq = q.total_emitted;
        }
    };
}

/// Double-buffered frame event queue retaining capacity across `swapBuffers`.
pub fn EventQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        prev_frame: std.ArrayList(T) = .empty,
        curr_frame: std.ArrayList(T) = .empty,
        total_emitted: u64 = 0,
        prev_start_seq: u64 = 0,
        curr_start_seq: u64 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.prev_frame.deinit(gpa);
            self.curr_frame.deinit(gpa);
        }

        pub fn emit(self: *Self, gpa: Allocator, event: T) !void {
            try self.curr_frame.append(gpa, event);
            self.total_emitted += 1;
        }

        pub fn emitSlice(self: *Self, gpa: Allocator, items: []const T) !void {
            try self.curr_frame.appendSlice(gpa, items);
            self.total_emitted += @intCast(items.len);
        }

        /// Rotates `curr_frame` into `prev_frame` and clears old `prev_frame`,
        /// preserving backing storage so steady-state frames do zero allocations.
        pub fn swapBuffers(self: *Self) void {
            const old_prev = self.prev_frame;
            self.prev_frame = self.curr_frame;
            self.curr_frame = old_prev;
            self.curr_frame.clearRetainingCapacity();

            self.prev_start_seq = self.curr_start_seq;
            self.curr_start_seq = self.total_emitted;
        }

        pub fn clear(self: *Self) void {
            self.prev_frame.clearRetainingCapacity();
            self.curr_frame.clearRetainingCapacity();
            self.prev_start_seq = self.total_emitted;
            self.curr_start_seq = self.total_emitted;
        }

        pub inline fn currentSlice(self: *const Self) []const T {
            return self.curr_frame.items;
        }

        pub inline fn previousSlice(self: *const Self) []const T {
            return self.prev_frame.items;
        }

        pub inline fn len(self: *const Self) usize {
            return self.prev_frame.items.len + self.curr_frame.items.len;
        }

        pub fn reader(self: *const Self) EventReader(T) {
            return .{ .next_seq = self.prev_start_seq };
        }
    };
}

const ErasedQueue = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (*anyopaque, Allocator) void,
    swap_fn: *const fn (*anyopaque) void,
    clear_fn: *const fn (*anyopaque) void,
};

/// Type-erased registry of `EventQueue(T)` keyed by stable 64-bit `world.typeId(T)`.
pub const EventBus = struct {
    gpa: Allocator,
    queues: std.AutoHashMapUnmanaged(u64, ErasedQueue) = .empty,

    pub fn init(gpa: Allocator) EventBus {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *EventBus) void {
        var it = self.queues.valueIterator();
        while (it.next()) |erased| {
            erased.deinit_fn(erased.ptr, self.gpa);
        }
        self.queues.deinit(self.gpa);
    }

    pub fn ensureQueue(self: *EventBus, comptime T: type) !*EventQueue(T) {
        const id = world_mod.typeId(T);
        if (self.queues.get(id)) |erased| {
            return @ptrCast(@alignCast(erased.ptr));
        }

        const QT = EventQueue(T);
        const typed = try self.gpa.create(QT);
        errdefer self.gpa.destroy(typed);
        typed.* = QT.init();

        const Thunks = struct {
            fn deinitFn(ptr: *anyopaque, gpa: Allocator) void {
                const q: *QT = @ptrCast(@alignCast(ptr));
                q.deinit(gpa);
                gpa.destroy(q);
            }
            fn swapFn(ptr: *anyopaque) void {
                const q: *QT = @ptrCast(@alignCast(ptr));
                q.swapBuffers();
            }
            fn clearFn(ptr: *anyopaque) void {
                const q: *QT = @ptrCast(@alignCast(ptr));
                q.clear();
            }
        };

        try self.queues.put(self.gpa, id, .{
            .ptr = typed,
            .deinit_fn = Thunks.deinitFn,
            .swap_fn = Thunks.swapFn,
            .clear_fn = Thunks.clearFn,
        });
        return typed;
    }

    pub fn queue(self: *EventBus, comptime T: type) ?*EventQueue(T) {
        const erased = self.queues.get(world_mod.typeId(T)) orelse return null;
        return @ptrCast(@alignCast(erased.ptr));
    }

    pub fn queueConst(self: *const EventBus, comptime T: type) ?*const EventQueue(T) {
        const erased = self.queues.get(world_mod.typeId(T)) orelse return null;
        return @ptrCast(@alignCast(erased.ptr));
    }

    pub fn emit(self: *EventBus, event: anytype) !void {
        const T = @TypeOf(event);
        const q = try self.ensureQueue(T);
        try q.emit(self.gpa, event);
    }

    pub fn swapAllBuffers(self: *EventBus) void {
        var it = self.queues.valueIterator();
        while (it.next()) |erased| {
            erased.swap_fn(erased.ptr);
        }
    }

    pub fn clearAll(self: *EventBus) void {
        var it = self.queues.valueIterator();
        while (it.next()) |erased| {
            erased.clear_fn(erased.ptr);
        }
    }
};

test "EventQueue supports multiple readers across frame swaps and clamps aged cursors" {
    const DamageEvent = struct { target: u32, amount: f32 };
    var q = EventQueue(DamageEvent).init();
    defer q.deinit(std.testing.allocator);

    var r_a = q.reader();
    var r_b = q.reader();

    // Frame 0: emit 2 events
    try q.emit(std.testing.allocator, .{ .target = 1, .amount = 10.0 });
    try q.emit(std.testing.allocator, .{ .target = 2, .amount = 20.0 });
    try std.testing.expectEqual(@as(usize, 2), r_a.unreadCount(&q));
    try std.testing.expectEqual(@as(usize, 2), r_b.unreadCount(&q));

    // Reader A consumes immediately in frame 0
    try std.testing.expectEqual(@as(u32, 1), r_a.next(&q).?.target);
    try std.testing.expectEqual(@as(u32, 2), r_a.next(&q).?.target);
    try std.testing.expect(r_a.next(&q) == null);

    // Frame 1: swapBuffers keeps frame 0 in prev_frame for late Reader B
    q.swapBuffers();
    try q.emit(std.testing.allocator, .{ .target = 3, .amount = 30.0 });
    try std.testing.expectEqual(@as(usize, 1), r_a.unreadCount(&q));
    try std.testing.expectEqual(@as(usize, 3), r_b.unreadCount(&q));
    try std.testing.expectEqual(@as(u32, 3), r_a.next(&q).?.target);
    try std.testing.expectEqual(@as(u32, 1), r_b.next(&q).?.target);
    try std.testing.expectEqual(@as(u32, 2), r_b.next(&q).?.target);
    try std.testing.expectEqual(@as(u32, 3), r_b.next(&q).?.target);
    try std.testing.expect(r_b.next(&q) == null);

    // Advance 2 frames without reading -> stale reader clamps forward cleanly
    var r_stale: EventReader(DamageEvent) = .{ .next_seq = 0 };
    q.swapBuffers();
    q.swapBuffers();
    try q.emit(std.testing.allocator, .{ .target = 99, .amount = 1.0 });
    try std.testing.expectEqual(@as(usize, 1), r_stale.unreadCount(&q));
    try std.testing.expectEqual(@as(u32, 99), r_stale.next(&q).?.target);
    try std.testing.expect(r_stale.next(&q) == null);
}

test "EventQueue performs zero steady-state heap allocations after warmup" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        var q = EventQueue(u32).init();
        defer q.deinit(tracker.allocator());

        // Warmup both backing buffers
        for (0..16) |i| try q.emit(tracker.allocator(), @intCast(i));
        q.swapBuffers();
        for (0..16) |i| try q.emit(tracker.allocator(), @intCast(i));
        q.swapBuffers();

        const allocs_before = tracker.snapshot().total_allocations;
        for (0..20) |_| {
            for (0..16) |i| try q.emit(tracker.allocator(), @intCast(i));
            q.swapBuffers();
        }
        try std.testing.expectEqual(allocs_before, tracker.snapshot().total_allocations);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "EventBus manages multiple event types with swap and clear" {
    const SpawnEv = struct { id: u32 };
    const ScoreEv = struct { delta: i32 };

    var bus = EventBus.init(std.testing.allocator);
    defer bus.deinit();

    try bus.emit(SpawnEv{ .id = 10 });
    try bus.emit(ScoreEv{ .delta = 50 });
    try bus.emit(ScoreEv{ .delta = 25 });

    var r_score = bus.queue(ScoreEv).?.reader();
    try std.testing.expectEqual(@as(i32, 50), r_score.next(bus.queueConst(ScoreEv).?).?.delta);
    try std.testing.expectEqual(@as(i32, 25), r_score.next(bus.queueConst(ScoreEv).?).?.delta);
    try std.testing.expect(bus.queue(SpawnEv).?.currentSlice().len == 1);

    bus.swapAllBuffers();
    try std.testing.expect(bus.queue(SpawnEv).?.currentSlice().len == 0);
    try std.testing.expect(bus.queue(SpawnEv).?.previousSlice().len == 1);

    bus.clearAll();
    try std.testing.expectEqual(@as(usize, 0), bus.queue(SpawnEv).?.len());
}
