//! Zero-overhead built-in CPU profiling zones and per-frame telemetry.
//!
//! When `-Dprofile=false`, `Profiler` internal zone tracking compiles away to a
//! zero-cost no-op while keeping identical instrumentation calls in game and engine code.
//! When `-Dtracy=true`, zones, frame marks, plots, and messages automatically forward
//! to the Tracy C-API profiler bridge (`tracy.zig`).

const std = @import("std");
const compat = @import("compat.zig");
const tracy = @import("tracy.zig");
const build_options = @import("gamique_options");

pub const enabled: bool = build_options.enable_profile;

/// Aggregated per-frame engine metrics surfaced directly to the developer.
pub const FrameStats = struct {
    frame_index: u64 = 0,
    frame_time_ns: u64 = 0,
    cpu_update_ns: u64 = 0,
    cpu_render_ns: u64 = 0,
    /// Blocking time (ns) spent inside `acquireSwapchain` (e.g. VSync wait), excluded from `cpu_render_ns`.
    swapchain_wait_ns: u64 = 0,
    /// Fence-based submit-to-completion wall latency (ns) observed on the CPU.
    /// Includes VSync/presentation wait and polling cadence until hardware GPU
    /// timestamp queries are available.
    gpu_frame_time_ns: u64 = 0,
    draw_calls: u32 = 0,
    instances: u32 = 0,
    triangles: u32 = 0,
    upload_bytes: usize = 0,
    render_passes: u32 = 0,
    transient_virtual_textures: u32 = 0,
    transient_physical_textures: u32 = 0,
    transient_aliased_textures: u32 = 0,
    frame_arena_bytes: usize = 0,
    live_heap_bytes: usize = 0,
    peak_heap_bytes: usize = 0,

    pub inline fn frameTimeMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.frame_time_ns)) / 1_000_000.0;
    }

    pub inline fn cpuUpdateMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.cpu_update_ns)) / 1_000_000.0;
    }

    pub inline fn cpuRenderMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.cpu_render_ns)) / 1_000_000.0;
    }

    pub inline fn swapchainWaitMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.swapchain_wait_ns)) / 1_000_000.0;
    }

    pub inline fn gpuFrameTimeMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.gpu_frame_time_ns)) / 1_000_000.0;
    }

    pub inline fn fps(self: FrameStats) f64 {
        if (self.frame_time_ns == 0) return 0.0;
        return @as(f64, @floatFromInt(std.time.ns_per_s)) / @as(f64, @floatFromInt(self.frame_time_ns));
    }
};

pub const ZoneSample = struct {
    pub const max_name_len = 64;

    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    total_ns: u64 = 0,
    call_count: u32 = 0,

    pub fn init(name_slice: []const u8, total_ns: u64, call_count: u32) ZoneSample {
        var sample: ZoneSample = .{
            .total_ns = total_ns,
            .call_count = call_count,
        };
        const len = @min(name_slice.len, max_name_len);
        if (len > 0) {
            @memcpy(sample.name_buf[0..len], name_slice[0..len]);
        }
        sample.name_len = @intCast(len);
        return sample;
    }

    pub inline fn name(self: *const ZoneSample) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn comptimeZ(comptime s: []const u8) [:0]const u8 {
    comptime {
        const Holder = struct {
            const bytes: [s.len:0]u8 = blk: {
                var b: [s.len:0]u8 = undefined;
                @memcpy(b[0..s.len], s);
                b[s.len] = 0;
                break :blk b;
            };
        };
        return &Holder.bytes;
    }
}

/// Fixed-capacity per-frame profiler (zero dynamic heap allocations).
/// Thread-safe across worker threads via an atomic lock on `recordSample`,
/// `snapshot`, and `prevSnapshot`.
pub const Profiler = struct {
    pub const max_zones = 64;

    const no_source_location: compat.SourceLocation = .{
        .module = "",
        .file = "",
        .fn_name = "",
        .line = 0,
        .column = 0,
    };

    samples: [max_zones]ZoneSample = undefined,
    sample_count: usize = 0,
    prev_samples: [max_zones]ZoneSample = undefined,
    prev_sample_count: usize = 0,
    frame_ended: bool = false,
    sample_lock: std.atomic.Value(bool) = .init(false),

    pub const Zone = struct {
        profiler: if (enabled) *Profiler else void = if (enabled) undefined else {},
        name: if (enabled) []const u8 else void = if (enabled) "" else {},
        start_ts: if (enabled) compat.Timestamp else void = if (enabled) undefined else {},
        tracy_ctx: tracy.ZoneCtx = .{},

        pub inline fn end(self: Zone, io: compat.Io) void {
            if (comptime tracy.enabled) {
                tracy.endZone(self.tracy_ctx);
            }
            if (comptime enabled) {
                const end_ts = compat.now(io);
                self.profiler.recordSample(self.name, compat.elapsedNs(self.start_ts, end_ts));
            }
        }
    };

    pub const DynamicZone = struct {
        profiler: if (enabled) *Profiler else void = if (enabled) undefined else {},
        name_buf: if (enabled) [ZoneSample.max_name_len]u8 else void = if (enabled) @splat(0) else {},
        name_len: if (enabled) u8 else void = if (enabled) 0 else {},
        start_ts: if (enabled) compat.Timestamp else void = if (enabled) undefined else {},
        tracy_ctx: tracy.ZoneCtx = .{},

        pub inline fn end(self: *const DynamicZone, io: compat.Io) void {
            if (comptime tracy.enabled) {
                tracy.endZone(self.tracy_ctx);
            }
            if (comptime enabled) {
                const end_ts = compat.now(io);
                self.profiler.recordSample(self.name_buf[0..self.name_len], compat.elapsedNs(self.start_ts, end_ts));
            }
        }
    };

    pub fn init() Profiler {
        return .{};
    }

    pub fn beginFrame(self: *Profiler) void {
        self.acquireLock();
        defer self.releaseLock();
        if (!self.frame_ended and self.sample_count > 0) {
            @memcpy(self.prev_samples[0..self.sample_count], self.samples[0..self.sample_count]);
            self.prev_sample_count = self.sample_count;
        }
        self.sample_count = 0;
        self.frame_ended = false;
    }

    pub fn endFrame(self: *Profiler) void {
        {
            self.acquireLock();
            defer self.releaseLock();
            @memcpy(self.prev_samples[0..self.sample_count], self.samples[0..self.sample_count]);
            self.prev_sample_count = self.sample_count;
            self.frame_ended = true;
        }
        tracy.frameMark(null);
    }

    pub inline fn beginZoneSrc(
        self: *Profiler,
        io: compat.Io,
        comptime name: []const u8,
        comptime src: compat.SourceLocation,
    ) Zone {
        const z_tracy = if (comptime tracy.enabled)
            tracy.beginZone(comptime comptimeZ(name), src, 0)
        else
            tracy.ZoneCtx{};

        if (comptime enabled) {
            return .{
                .profiler = self,
                .name = name,
                .start_ts = compat.now(io),
                .tracy_ctx = z_tracy,
            };
        } else {
            return .{ .tracy_ctx = z_tracy };
        }
    }

    /// Convenience shorthand for `beginZoneSrc` with no Tracy source location.
    /// Prefer `beginZoneSrc(io, name, @src())` to report exact caller file/line in Tracy.
    pub inline fn beginZone(self: *Profiler, io: compat.Io, comptime name: []const u8) Zone {
        return self.beginZoneSrc(io, name, no_source_location);
    }

    pub inline fn beginZoneDynamicSrc(
        self: *Profiler,
        io: compat.Io,
        name: []const u8,
        src: compat.SourceLocation,
    ) DynamicZone {
        const z_tracy = if (comptime tracy.enabled)
            tracy.beginZoneDynamic(name, src, 0)
        else
            tracy.ZoneCtx{};

        if (comptime enabled) {
            var zone: DynamicZone = .{
                .profiler = self,
                .start_ts = compat.now(io),
                .tracy_ctx = z_tracy,
            };
            const len = @min(name.len, ZoneSample.max_name_len);
            if (len > 0) {
                @memcpy(zone.name_buf[0..len], name[0..len]);
            }
            zone.name_len = @intCast(len);
            return zone;
        } else {
            return .{ .tracy_ctx = z_tracy };
        }
    }

    /// Convenience shorthand for `beginZoneDynamicSrc` with no Tracy source location.
    /// Prefer `beginZoneDynamicSrc(io, name, @src())` to report exact caller file/line in Tracy.
    pub inline fn beginZoneDynamic(self: *Profiler, io: compat.Io, name: []const u8) DynamicZone {
        return self.beginZoneDynamicSrc(io, name, no_source_location);
    }

    pub inline fn plot(comptime name: [:0]const u8, val: f64) void {
        tracy.plot(name, val);
    }

    pub inline fn message(text: []const u8) void {
        tracy.message(text);
    }

    pub inline fn setThreadName(name: [:0]const u8) void {
        tracy.setThreadName(name);
    }

    inline fn acquireLock(self: *Profiler) void {
        while (self.sample_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    inline fn releaseLock(self: *Profiler) void {
        self.sample_lock.store(false, .release);
    }

    pub fn recordSample(self: *Profiler, name_slice: []const u8, duration_ns: u64) void {
        const truncated = name_slice[0..@min(name_slice.len, ZoneSample.max_name_len)];
        self.acquireLock();
        defer self.releaseLock();

        for (self.samples[0..self.sample_count]) |*s| {
            if (std.mem.eql(u8, s.name(), truncated)) {
                s.total_ns += duration_ns;
                s.call_count += 1;
                return;
            }
        }
        if (self.sample_count < max_zones) {
            self.samples[self.sample_count] = ZoneSample.init(truncated, duration_ns, 1);
            self.sample_count += 1;
        }
    }

    /// Thread-safe copy of the active frame's recorded zone samples.
    pub fn snapshot(self: *Profiler, out: *[max_zones]ZoneSample) []const ZoneSample {
        self.acquireLock();
        defer self.releaseLock();
        const count = self.sample_count;
        if (count > 0) {
            @memcpy(out[0..count], self.samples[0..count]);
        }
        return out[0..count];
    }

    /// Thread-safe copy of the previous completed frame's recorded zone samples.
    pub fn prevSnapshot(self: *Profiler, out: *[max_zones]ZoneSample) []const ZoneSample {
        self.acquireLock();
        defer self.releaseLock();
        const count = self.prev_sample_count;
        if (count > 0) {
            @memcpy(out[0..count], self.prev_samples[0..count]);
        }
        return out[0..count];
    }

    /// Returns a raw view of the active buffer. Quiescent/single-threaded use only;
    /// prefer `snapshot` / `prevSnapshot` when worker threads may record concurrently.
    pub fn slice(self: *const Profiler) []const ZoneSample {
        return self.samples[0..self.sample_count];
    }
};

pub const FrameSample = struct {
    frame_index: u64 = 0,
    frame_ms: f64 = 0.0,
    cpu_update_ms: f64 = 0.0,
    cpu_render_ms: f64 = 0.0,
    swapchain_wait_ms: f64 = 0.0,
    gpu_ms: f64 = 0.0,
};

pub const FrameHistorySummary = struct {
    sample_count: usize = 0,
    latest_ms: f64 = 0.0,
    avg_ms: f64 = 0.0,
    min_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    p95_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    fps_avg: f64 = 0.0,
    one_percent_low_fps: f64 = 0.0,
};

/// Zero-allocation fixed-capacity ring buffer of the last 120 frames for live HUD graphs.
pub const FrameHistory = struct {
    pub const capacity: usize = 120;

    samples: [capacity]FrameSample = @splat(.{}),
    head: usize = 0,
    count: usize = 0,

    pub fn pushStats(self: *FrameHistory, st: FrameStats) void {
        self.push(.{
            .frame_index = st.frame_index,
            .frame_ms = st.frameTimeMs(),
            .cpu_update_ms = st.cpuUpdateMs(),
            .cpu_render_ms = st.cpuRenderMs(),
            .swapchain_wait_ms = st.swapchainWaitMs(),
            .gpu_ms = st.gpuFrameTimeMs(),
        });
    }

    pub fn push(self: *FrameHistory, sample: FrameSample) void {
        self.samples[self.head] = sample;
        self.head = (self.head + 1) % capacity;
        if (self.count < capacity) self.count += 1;
    }

    pub fn len(self: *const FrameHistory) usize {
        return self.count;
    }

    /// Returns sample `i` in chronological order (`0` = oldest, `len() - 1` = newest).
    pub fn getChronological(self: *const FrameHistory, i: usize) FrameSample {
        std.debug.assert(i < self.count);
        const start = if (self.count == capacity) self.head else 0;
        return self.samples[(start + i) % capacity];
    }

    pub fn latest(self: *const FrameHistory) ?FrameSample {
        if (self.count == 0) return null;
        return self.getChronological(self.count - 1);
    }

    pub fn summary(self: *const FrameHistory) FrameHistorySummary {
        if (self.count == 0) return .{};

        var sorted: [capacity]f64 = undefined;
        var sum: f64 = 0.0;
        for (0..self.count) |i| {
            const ms = self.getChronological(i).frame_ms;
            sorted[i] = ms;
            sum += ms;
        }
        std.sort.pdq(f64, sorted[0..self.count], {}, std.sort.asc(f64));

        const n = self.count;
        const avg_ms = sum / @as(f64, @floatFromInt(n));
        const p95_idx = @min(n - 1, ((n - 1) * 95) / 100);
        const p99_idx = @min(n - 1, ((n - 1) * 99) / 100);

        const slow_count = @max(@as(usize, 1), n / 100);
        var slow_sum: f64 = 0.0;
        for (sorted[n - slow_count .. n]) |ms| {
            slow_sum += ms;
        }
        const slow_avg_ms = slow_sum / @as(f64, @floatFromInt(slow_count));

        return .{
            .sample_count = n,
            .latest_ms = self.latest().?.frame_ms,
            .avg_ms = avg_ms,
            .min_ms = sorted[0],
            .max_ms = sorted[n - 1],
            .p95_ms = sorted[p95_idx],
            .p99_ms = sorted[p99_idx],
            .fps_avg = if (avg_ms > 0.0) 1000.0 / avg_ms else 0.0,
            .one_percent_low_fps = if (slow_avg_ms > 0.0) 1000.0 / slow_avg_ms else 0.0,
        };
    }
};

test "Profiler aggregates named zones without allocations" {
    const io = std.testing.io;
    var prof = Profiler.init();
    prof.beginFrame();

    const z1 = prof.beginZone(io, "update.physics");
    z1.end(io);
    const z2 = prof.beginZone(io, "update.physics");
    z2.end(io);
    const zd = prof.beginZoneDynamic(io, "pass.dynamic");
    zd.end(io);
    prof.endFrame();

    if (enabled) {
        try std.testing.expectEqual(@as(usize, 2), prof.slice().len);
        try std.testing.expectEqual(@as(u32, 2), prof.slice()[0].call_count);
        try std.testing.expectEqual(@as(u32, 1), prof.slice()[1].call_count);
    } else {
        try std.testing.expectEqual(@as(usize, 0), prof.slice().len);
    }
}

test "Profiler.recordSample and snapshot are thread-safe across concurrent threads" {
    var prof = Profiler.init();
    prof.beginFrame();

    const Worker = struct {
        fn run(p: *Profiler) void {
            for (0..250) |_| {
                p.recordSample("worker.zone", 100);
            }
        }
    };
    const Reader = struct {
        fn run(p: *Profiler, done: *const std.atomic.Value(bool)) void {
            var buf: [Profiler.max_zones]ZoneSample = undefined;
            while (!done.load(.acquire)) {
                const snap = p.snapshot(&buf);
                if (snap.len > 0) {
                    std.debug.assert(std.mem.eql(u8, snap[0].name(), "worker.zone"));
                }
            }
        }
    };

    var done = std.atomic.Value(bool).init(false);
    var reader = try compat.Thread.spawn(.{}, Reader.run, .{ &prof, &done });
    var threads: [4]compat.Thread = undefined;
    for (&threads) |*t| {
        t.* = try compat.Thread.spawn(.{}, Worker.run, .{&prof});
    }
    for (threads) |t| t.join();
    done.store(true, .release);
    reader.join();

    var snap_buf: [Profiler.max_zones]ZoneSample = undefined;
    const snap = prof.snapshot(&snap_buf);
    try std.testing.expectEqual(@as(usize, 1), snap.len);
    try std.testing.expectEqual(@as(u32, 1000), snap[0].call_count);
    try std.testing.expectEqual(@as(u64, 100_000), snap[0].total_ns);
}

test "Profiler copies dynamic zone names inline and double-buffers previous frame" {
    const io = std.testing.io;
    var prof = Profiler.init();
    prof.beginFrame();

    var stack_buf: [64]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&stack_buf, "pass.{d}", .{42});
    const zd = prof.beginZoneDynamicSrc(io, formatted, @src());
    // Overwrite stack storage BEFORE ending the zone and reading snapshots!
    @memset(&stack_buf, 'X');
    zd.end(io);

    // Also record a sample directly using a temporary buffer that is immediately clobbered.
    var temp_buf: [32]u8 = undefined;
    const temp_name = try std.fmt.bufPrint(&temp_buf, "upload.{s}", .{"mesh"});
    prof.recordSample(temp_name, 1234);
    @memset(&temp_buf, 'Z');

    prof.endFrame();
    prof.beginFrame();

    var prev_buf: [Profiler.max_zones]ZoneSample = undefined;
    const prev = prof.prevSnapshot(&prev_buf);
    var cur_buf: [Profiler.max_zones]ZoneSample = undefined;
    const cur = prof.snapshot(&cur_buf);

    try std.testing.expectEqual(@as(usize, 0), cur.len);
    if (enabled) {
        try std.testing.expectEqual(@as(usize, 2), prev.len);
        try std.testing.expectEqualStrings("pass.42", prev[0].name());
        try std.testing.expectEqualStrings("upload.mesh", prev[1].name());
    } else {
        try std.testing.expectEqual(@as(usize, 1), prev.len);
        try std.testing.expectEqualStrings("upload.mesh", prev[0].name());
    }
}

test "FrameHistory ring wrap-around, chronological order, and percentiles" {
    var hist: FrameHistory = .{};
    try std.testing.expectEqual(@as(usize, 0), hist.len());
    try std.testing.expect(hist.latest() == null);

    // Push 140 frames (wraps 120-frame capacity by 20 frames): frame 21..140 remain.
    for (1..141) |i| {
        hist.push(.{
            .frame_index = i,
            .frame_ms = @floatFromInt(i),
        });
    }

    try std.testing.expectEqual(FrameHistory.capacity, hist.len());
    try std.testing.expectEqual(@as(u64, 21), hist.getChronological(0).frame_index);
    try std.testing.expectEqual(@as(u64, 140), hist.latest().?.frame_index);

    const sum = hist.summary();
    try std.testing.expectEqual(@as(usize, 120), sum.sample_count);
    try std.testing.expectApproxEqAbs(@as(f64, 140.0), sum.latest_ms, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 21.0), sum.min_ms, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 140.0), sum.max_ms, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 80.5), sum.avg_ms, 1e-6);
    try std.testing.expect(sum.p95_ms >= 133.0 and sum.p95_ms <= 135.0);
    try std.testing.expect(sum.p99_ms >= 138.0 and sum.p99_ms <= 140.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.0 / 140.0), sum.one_percent_low_fps, 1e-6);
}
