//! Lock-free single-producer single-consumer (SPSC) ring buffer for real-time audio.
//!
//! Uses cache-line-separated atomic head/tail indices with acquire/release ordering,
//! zero heap allocations, and zero mutexes.

const std = @import("std");
const core = @import("gamique_core");

pub fn SpscRingBuffer(comptime T: type, comptime capacity_pow2: usize) type {
    comptime {
        if (capacity_pow2 < 2 or !std.math.isPowerOfTwo(capacity_pow2)) {
            @compileError("SpscRingBuffer capacity must be a power of two >= 2");
        }
    }

    return struct {
        const Self = @This();
        pub const capacity: usize = capacity_pow2;
        const mask: usize = capacity_pow2 - 1;

        // Separate cache lines to eliminate false sharing between producer (head) and consumer (tail).
        head: std.atomic.Value(usize) align(64) = .init(0),
        tail: std.atomic.Value(usize) align(64) = .init(0),
        storage: [capacity_pow2]T align(64) = undefined,

        pub fn init() Self {
            return .{};
        }

        /// Resets both head and tail to zero. Only safe when no producer or consumer
        /// thread is concurrently accessing the ring buffer (quiescent/single-threaded).
        pub inline fn clear(self: *Self) void {
            self.head.store(0, .release);
            self.tail.store(0, .release);
        }

        /// Consumer-only lock-free flush advancing `tail` to the current `head`.
        /// Safe to call from the consumer thread concurrently with an active producer.
        pub inline fn discardAll(self: *Self) usize {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            const dropped = h -% t;
            self.tail.store(h, .release);
            return dropped;
        }

        pub inline fn availableRead(self: *const Self) usize {
            const h = self.head.load(.acquire);
            const t = self.tail.load(.acquire);
            return h -% t;
        }

        pub inline fn availableWrite(self: *const Self) usize {
            return capacity_pow2 - self.availableRead();
        }

        pub fn push(self: *Self, item: T) bool {
            const h = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            if ((h -% t) >= capacity_pow2) return false;
            self.storage[h & mask] = item;
            self.head.store(h +% 1, .release);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            if (h == t) return null;
            const item = self.storage[t & mask];
            self.tail.store(t +% 1, .release);
            return item;
        }

        pub fn pushSlice(self: *Self, items: []const T) usize {
            const h = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            const free = capacity_pow2 - (h -% t);
            const n = @min(items.len, free);
            if (n == 0) return 0;

            const start = h & mask;
            const first = @min(n, capacity_pow2 - start);
            @memcpy(self.storage[start .. start + first], items[0..first]);
            if (n > first) {
                const rest = n - first;
                @memcpy(self.storage[0..rest], items[first .. first + rest]);
            }
            self.head.store(h +% n, .release);
            return n;
        }

        pub fn popSlice(self: *Self, out: []T) usize {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            const avail = h -% t;
            const n = @min(out.len, avail);
            if (n == 0) return 0;

            const start = t & mask;
            const first = @min(n, capacity_pow2 - start);
            @memcpy(out[0..first], self.storage[start .. start + first]);
            if (n > first) {
                const rest = n - first;
                @memcpy(out[first .. first + rest], self.storage[0..rest]);
            }
            self.tail.store(t +% n, .release);
            return n;
        }
    };
}

test "SpscRingBuffer push/pop and wrap-around slice transfer preserve FIFO order" {
    var rb = SpscRingBuffer(u32, 8).init();
    try std.testing.expectEqual(@as(usize, 8), rb.availableWrite());

    const batch1 = [_]u32{ 1, 2, 3, 4, 5 };
    try std.testing.expectEqual(@as(usize, 5), rb.pushSlice(&batch1));
    var out1: [3]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 3), rb.popSlice(&out1));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &out1);

    // Push past wrap-around boundary
    const batch2 = [_]u32{ 6, 7, 8, 9, 10, 11 };
    try std.testing.expectEqual(@as(usize, 6), rb.pushSlice(&batch2));
    try std.testing.expect(!rb.push(999)); // Full

    var out2: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 8), rb.popSlice(&out2));
    try std.testing.expectEqualSlices(u32, &.{ 4, 5, 6, 7, 8, 9, 10, 11 }, &out2);
    try std.testing.expect(rb.pop() == null);
}

test "SpscRingBuffer concurrent producer/consumer thread stress test" {
    var rb = SpscRingBuffer(u64, 1024).init();
    const total_items: u64 = 50_000;

    const producer = try core.compat.Thread.spawn(.{}, struct {
        fn run(q: *SpscRingBuffer(u64, 1024), count: u64) void {
            var i: u64 = 0;
            while (i < count) {
                if (q.push(i)) {
                    i += 1;
                } else {
                    std.atomic.spinLoopHint();
                }
            }
        }
    }.run, .{ &rb, total_items });

    var expected: u64 = 0;
    while (expected < total_items) {
        if (rb.pop()) |v| {
            try std.testing.expectEqual(expected, v);
            expected += 1;
        } else {
            std.atomic.spinLoopHint();
        }
    }
    producer.join();
}

test "SpscRingBuffer consumer discardAll never wraps under concurrent producer" {
    var rb = SpscRingBuffer(u64, 256).init();
    var done = std.atomic.Value(bool).init(false);

    const producer = try core.compat.Thread.spawn(.{}, struct {
        fn run(q: *SpscRingBuffer(u64, 256), stop_flag: *const std.atomic.Value(bool)) void {
            var batch: [16]u64 = undefined;
            var val: u64 = 0;
            while (!stop_flag.load(.acquire)) {
                for (&batch) |*b| {
                    b.* = val;
                    val +%= 1;
                }
                _ = q.pushSlice(&batch);
                const avail_w = q.availableWrite();
                std.debug.assert(avail_w <= @TypeOf(q.*).capacity);
            }
        }
    }.run, .{ &rb, &done });

    var scratch: [8]u64 = undefined;
    var iter: usize = 0;
    while (iter < 10_000) : (iter += 1) {
        const avail_r = rb.availableRead();
        try std.testing.expect(avail_r <= 256);
        _ = rb.popSlice(&scratch);
        if ((iter % 7) == 0) {
            const dropped = rb.discardAll();
            try std.testing.expect(dropped <= 256);
        }
    }
    done.store(true, .release);
    producer.join();
    try std.testing.expect(rb.availableRead() <= 256);
    try std.testing.expect(rb.availableWrite() <= 256);
}
