//! Zero-overhead built-in CPU profiling zones and per-frame telemetry.
//!
//! When `-Dprofile=false`, `Zone` compiles away to a zero-cost no-op while
//! keeping identical instrumentation calls in game and engine code.

const std = @import("std");
const compat = @import("compat.zig");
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

    pub inline fn gpuFrameTimeMs(self: FrameStats) f64 {
        return @as(f64, @floatFromInt(self.gpu_frame_time_ns)) / 1_000_000.0;
    }

    pub inline fn fps(self: FrameStats) f64 {
        if (self.frame_time_ns == 0) return 0.0;
        return @as(f64, @floatFromInt(std.time.ns_per_s)) / @as(f64, @floatFromInt(self.frame_time_ns));
    }
};

pub const ZoneSample = struct {
    name: []const u8,
    total_ns: u64 = 0,
    call_count: u32 = 0,
};

/// Fixed-capacity per-frame profiler (zero dynamic heap allocations).
pub const Profiler = struct {
    pub const max_zones = 64;

    samples: [max_zones]ZoneSample = undefined,
    sample_count: usize = 0,

    pub const Zone = if (enabled) struct {
        profiler: *Profiler,
        name: []const u8,
        start_ts: compat.Timestamp,

        pub inline fn end(self: @This(), io: compat.Io) void {
            const end_ts = compat.now(io);
            self.profiler.recordSample(self.name, compat.elapsedNs(self.start_ts, end_ts));
        }
    } else struct {
        pub inline fn end(_: @This(), _: compat.Io) void {}
    };

    pub fn init() Profiler {
        return .{};
    }

    pub fn beginFrame(self: *Profiler) void {
        self.sample_count = 0;
    }

    pub inline fn beginZone(self: *Profiler, io: compat.Io, comptime name: []const u8) Zone {
        if (comptime enabled) {
            return .{
                .profiler = self,
                .name = name,
                .start_ts = compat.now(io),
            };
        } else {
            return .{};
        }
    }

    pub fn recordSample(self: *Profiler, name: []const u8, duration_ns: u64) void {
        for (self.samples[0..self.sample_count]) |*s| {
            if (std.mem.eql(u8, s.name, name)) {
                s.total_ns += duration_ns;
                s.call_count += 1;
                return;
            }
        }
        if (self.sample_count < max_zones) {
            self.samples[self.sample_count] = .{
                .name = name,
                .total_ns = duration_ns,
                .call_count = 1,
            };
            self.sample_count += 1;
        }
    }

    pub fn slice(self: *const Profiler) []const ZoneSample {
        return self.samples[0..self.sample_count];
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

    if (enabled) {
        try std.testing.expectEqual(@as(usize, 1), prof.slice().len);
        try std.testing.expectEqual(@as(u32, 2), prof.slice()[0].call_count);
    } else {
        try std.testing.expectEqual(@as(usize, 0), prof.slice().len);
    }
}
