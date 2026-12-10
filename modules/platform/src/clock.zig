//! High-precision frame timing with clamped delta and deterministic fixed-timestep accumulator.

const std = @import("std");
const core = @import("gamique_core");

pub const FrameClock = struct {
    fixed_dt: f64,
    max_frame_dt: f64 = 0.25,
    last_ts: core.Timestamp,
    dt: f32 = 0.0,
    dt_ns: u64 = 0,
    elapsed_seconds: f64 = 0.0,
    accumulator: f64 = 0.0,
    frame_count: u64 = 0,

    pub fn init(io: core.Io, fixed_hz: u32) FrameClock {
        const hz = if (fixed_hz == 0) 60 else fixed_hz;
        return .{
            .fixed_dt = 1.0 / @as(f64, @floatFromInt(hz)),
            .last_ts = core.compat.now(io),
        };
    }

    /// Advances frame timing using the monotonic clock.
    pub fn tick(self: *FrameClock, io: core.Io) f32 {
        const now = core.compat.now(io);
        const ns = core.compat.elapsedNs(self.last_ts, now);
        self.last_ts = now;
        return self.advanceNs(ns);
    }

    /// Advances frame timing by an explicit nanosecond delta (ideal for deterministic tests).
    pub fn advanceNs(self: *FrameClock, delta_ns: u64) f32 {
        self.dt_ns = delta_ns;
        const raw_sec = @as(f64, @floatFromInt(delta_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
        const clamped = @min(raw_sec, self.max_frame_dt);
        self.dt = @floatCast(clamped);
        self.elapsed_seconds += clamped;
        self.accumulator += clamped;
        self.frame_count += 1;
        return self.dt;
    }

    /// Consumes one fixed simulation step if available.
    pub fn consumeFixedStep(self: *FrameClock) bool {
        if (self.accumulator + 1e-9 >= self.fixed_dt) {
            self.accumulator = @max(0.0, self.accumulator - self.fixed_dt);
            return true;
        }
        return false;
    }

    /// Interpolation alpha in `[0, 1]` for smooth visual rendering between fixed ticks.
    pub fn interpolationAlpha(self: *const FrameClock) f32 {
        if (self.fixed_dt <= 0.0) return 0.0;
        return @floatCast(std.math.clamp(self.accumulator / self.fixed_dt, 0.0, 1.0));
    }

    pub inline fn fixedDtF32(self: *const FrameClock) f32 {
        return @floatCast(self.fixed_dt);
    }
};

test "FrameClock fixed-step accumulator runs deterministically" {
    var clock = FrameClock.init(std.testing.io, 60);
    // Advance by 50ms -> should produce exactly 3 fixed 60Hz steps (~16.666ms each)
    _ = clock.advanceNs(50 * std.time.ns_per_ms);

    var steps: u32 = 0;
    while (clock.consumeFixedStep()) {
        steps += 1;
    }
    try std.testing.expectEqual(@as(u32, 3), steps);
    try std.testing.expect(clock.interpolationAlpha() >= 0.0 and clock.interpolationAlpha() <= 1.0);
}
