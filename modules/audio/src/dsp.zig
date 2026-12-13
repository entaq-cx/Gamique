//! Real-time audio DSP effects (`BiquadFilter`, `StereoDelay`, `SoftLimiter`)
//! and bus effect configurations. Zero heap allocation during audio processing.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const BusId = enum(u8) {
    master = 0,
    sfx = 1,
    music = 2,
    ambience = 3,
    ui = 4,
    aux0 = 5,
    aux1 = 6,
    aux2 = 7,
};

pub const max_buses: usize = 8;

pub const FilterKind = enum(u8) {
    bypass = 0,
    lowpass = 1,
    highpass = 2,
    bandpass = 3,
    low_shelf = 4,
    high_shelf = 5,
};

pub const BusParams = struct {
    gain: f32 = 1.0,
    mute: bool = false,
    filter_kind: FilterKind = .bypass,
    filter_cutoff_hz: f32 = 2000.0,
    filter_q: f32 = 0.707,
    filter_gain_db: f32 = 0.0,
    delay_enabled: bool = false,
    delay_ms: f32 = 180.0,
    delay_feedback: f32 = 0.35,
    delay_wet: f32 = 0.25,
    limiter_enabled: bool = true,
    limiter_threshold: f32 = 0.95,
};

/// Stereo biquad IIR filter (RBJ Audio EQ Cookbook).
pub const BiquadFilter = struct {
    b0: f32 = 1.0,
    b1: f32 = 0.0,
    b2: f32 = 0.0,
    a1: f32 = 0.0,
    a2: f32 = 0.0,
    z1_l: f32 = 0.0,
    z2_l: f32 = 0.0,
    z1_r: f32 = 0.0,
    z2_r: f32 = 0.0,
    enabled: bool = false,

    pub fn resetState(self: *BiquadFilter) void {
        self.z1_l = 0.0;
        self.z2_l = 0.0;
        self.z1_r = 0.0;
        self.z2_r = 0.0;
    }

    pub fn configure(
        self: *BiquadFilter,
        kind: FilterKind,
        sample_rate: u32,
        cutoff_hz: f32,
        q_in: f32,
        gain_db: f32,
    ) void {
        if (kind == .bypass) {
            self.enabled = false;
            self.b0 = 1.0;
            self.b1 = 0.0;
            self.b2 = 0.0;
            self.a1 = 0.0;
            self.a2 = 0.0;
            return;
        }
        self.enabled = true;

        const sr: f32 = @floatFromInt(@max(sample_rate, 8000));
        const fc = std.math.clamp(cutoff_hz, 20.0, sr * 0.45);
        const q = std.math.clamp(q_in, 0.1, 18.0);
        const w0 = 2.0 * std.math.pi * (fc / sr);
        const cos_w0 = @cos(w0);
        const sin_w0 = @sin(w0);
        const alpha = sin_w0 / (2.0 * q);

        var b0: f32 = 1.0;
        var b1: f32 = 0.0;
        var b2: f32 = 0.0;
        var a0: f32 = 1.0;
        var a1: f32 = 0.0;
        var a2: f32 = 0.0;

        switch (kind) {
            .bypass => unreachable,
            .lowpass => {
                b0 = (1.0 - cos_w0) * 0.5;
                b1 = 1.0 - cos_w0;
                b2 = (1.0 - cos_w0) * 0.5;
                a0 = 1.0 + alpha;
                a1 = -2.0 * cos_w0;
                a2 = 1.0 - alpha;
            },
            .highpass => {
                b0 = (1.0 + cos_w0) * 0.5;
                b1 = -(1.0 + cos_w0);
                b2 = (1.0 + cos_w0) * 0.5;
                a0 = 1.0 + alpha;
                a1 = -2.0 * cos_w0;
                a2 = 1.0 - alpha;
            },
            .bandpass => {
                b0 = alpha;
                b1 = 0.0;
                b2 = -alpha;
                a0 = 1.0 + alpha;
                a1 = -2.0 * cos_w0;
                a2 = 1.0 - alpha;
            },
            .low_shelf => {
                const amp = std.math.pow(f32, 10.0, gain_db / 40.0);
                const sqrt_a = @sqrt(amp);
                const beta = 2.0 * sqrt_a * alpha;
                b0 = amp * ((amp + 1.0) - (amp - 1.0) * cos_w0 + beta);
                b1 = 2.0 * amp * ((amp - 1.0) - (amp + 1.0) * cos_w0);
                b2 = amp * ((amp + 1.0) - (amp - 1.0) * cos_w0 - beta);
                a0 = (amp + 1.0) + (amp - 1.0) * cos_w0 + beta;
                a1 = -2.0 * ((amp - 1.0) + (amp + 1.0) * cos_w0);
                a2 = (amp + 1.0) + (amp - 1.0) * cos_w0 - beta;
            },
            .high_shelf => {
                const amp = std.math.pow(f32, 10.0, gain_db / 40.0);
                const sqrt_a = @sqrt(amp);
                const beta = 2.0 * sqrt_a * alpha;
                b0 = amp * ((amp + 1.0) + (amp - 1.0) * cos_w0 + beta);
                b1 = -2.0 * amp * ((amp - 1.0) + (amp + 1.0) * cos_w0);
                b2 = amp * ((amp + 1.0) + (amp - 1.0) * cos_w0 - beta);
                a0 = (amp + 1.0) - (amp - 1.0) * cos_w0 + beta;
                a1 = 2.0 * ((amp - 1.0) - (amp + 1.0) * cos_w0);
                a2 = (amp + 1.0) - (amp - 1.0) * cos_w0 - beta;
            },
        }

        const inv_a0 = 1.0 / a0;
        self.b0 = b0 * inv_a0;
        self.b1 = b1 * inv_a0;
        self.b2 = b2 * inv_a0;
        self.a1 = a1 * inv_a0;
        self.a2 = a2 * inv_a0;
    }

    pub inline fn processFrame(self: *BiquadFilter, l_in: f32, r_in: f32) [2]f32 {
        if (!self.enabled) return .{ l_in, r_in };

        // Direct Form II Transposed
        var out_l = self.b0 * l_in + self.z1_l;
        var z1_l = self.b1 * l_in - self.a1 * out_l + self.z2_l;
        var z2_l = self.b2 * l_in - self.a2 * out_l;

        var out_r = self.b0 * r_in + self.z1_r;
        var z1_r = self.b1 * r_in - self.a1 * out_r + self.z2_r;
        var z2_r = self.b2 * r_in - self.a2 * out_r;

        // Flush denormals to zero
        if (@abs(z1_l) < 1e-24) z1_l = 0.0;
        if (@abs(z2_l) < 1e-24) z2_l = 0.0;
        if (@abs(z1_r) < 1e-24) z1_r = 0.0;
        if (@abs(z2_r) < 1e-24) z2_r = 0.0;
        if (@abs(out_l) < 1e-24) out_l = 0.0;
        if (@abs(out_r) < 1e-24) out_r = 0.0;

        self.z1_l = z1_l;
        self.z2_l = z2_l;
        self.z1_r = z1_r;
        self.z2_r = z2_r;
        return .{ out_l, out_r };
    }
};

/// Fixed pre-allocated stereo feedback delay line (max 1 second at 48 kHz).
pub const StereoDelay = struct {
    pub const max_delay_frames: usize = 48_000;

    buf_l: []f32 = &.{},
    buf_r: []f32 = &.{},
    write_pos: usize = 0,
    delay_frames: usize = 8640,
    feedback: f32 = 0.35,
    wet_mix: f32 = 0.25,
    enabled: bool = false,

    pub fn init(gpa: Allocator) !StereoDelay {
        const l = try gpa.alloc(f32, max_delay_frames);
        errdefer gpa.free(l);
        const r = try gpa.alloc(f32, max_delay_frames);
        @memset(l, 0.0);
        @memset(r, 0.0);
        return .{
            .buf_l = l,
            .buf_r = r,
        };
    }

    pub fn deinit(self: *StereoDelay, gpa: Allocator) void {
        if (self.buf_l.len > 0) gpa.free(self.buf_l);
        if (self.buf_r.len > 0) gpa.free(self.buf_r);
        self.buf_l = &.{};
        self.buf_r = &.{};
    }

    pub fn configure(self: *StereoDelay, enabled: bool, sample_rate: u32, delay_ms: f32, feedback: f32, wet_mix: f32) void {
        self.enabled = enabled;
        const frames_f = (@as(f32, @floatFromInt(sample_rate)) * std.math.clamp(delay_ms, 1.0, 950.0)) / 1000.0;
        self.delay_frames = std.math.clamp(@as(usize, @intFromFloat(frames_f)), 1, max_delay_frames - 1);
        self.feedback = std.math.clamp(feedback, 0.0, 0.92);
        self.wet_mix = std.math.clamp(wet_mix, 0.0, 1.0);
    }

    pub inline fn processFrame(self: *StereoDelay, l_in: f32, r_in: f32) [2]f32 {
        if (!self.enabled or self.buf_l.len == 0) return .{ l_in, r_in };

        const read_pos = (self.write_pos + max_delay_frames - self.delay_frames) % max_delay_frames;
        const delayed_l = self.buf_l[read_pos];
        const delayed_r = self.buf_r[read_pos];

        // Cross-feedback subtle ping-pong blend for wider stereo tail
        var next_l = l_in + delayed_l * self.feedback;
        var next_r = r_in + delayed_r * self.feedback;
        if (@abs(next_l) < 1e-24) next_l = 0.0;
        if (@abs(next_r) < 1e-24) next_r = 0.0;

        self.buf_l[self.write_pos] = next_l;
        self.buf_r[self.write_pos] = next_r;
        self.write_pos = (self.write_pos + 1) % max_delay_frames;

        const dry = 1.0 - self.wet_mix;
        return .{
            l_in * dry + delayed_l * self.wet_mix,
            r_in * dry + delayed_r * self.wet_mix,
        };
    }
};

/// Smooth soft-knee saturating limiter preventing digital clipping above `threshold`.
pub const SoftLimiter = struct {
    enabled: bool = true,
    threshold: f32 = 0.95,

    pub inline fn processSample(self: SoftLimiter, x: f32) f32 {
        if (!self.enabled) return x;
        const t = std.math.clamp(self.threshold, 0.1, 1.0);
        const ax = @abs(x);
        if (ax <= t) return x;
        const excess = ax - t;
        const headroom = @max(1.0 - t, 0.02);
        const compressed = t + headroom * std.math.tanh(excess / headroom);
        return if (x >= 0.0) compressed else -compressed;
    }
};

test "BiquadFilter lowpass attenuates high frequency while passing low frequency" {
    var lp: BiquadFilter = .{};
    lp.configure(.lowpass, 48_000, 400.0, 0.707, 0.0);

    // Measure steady-state peak for 100 Hz vs 8000 Hz
    var low_peak: f32 = 0.0;
    for (0..2000) |i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000.0;
        const s = @sin(2.0 * std.math.pi * 100.0 * t);
        const out = lp.processFrame(s, s);
        if (i >= 1000) low_peak = @max(low_peak, @abs(out[0]));
    }

    lp.resetState();
    var high_peak: f32 = 0.0;
    for (0..2000) |i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000.0;
        const s = @sin(2.0 * std.math.pi * 8000.0 * t);
        const out = lp.processFrame(s, s);
        if (i >= 1000) high_peak = @max(high_peak, @abs(out[0]));
    }

    try std.testing.expect(low_peak > 0.9);
    try std.testing.expect(high_peak < 0.05);
}

test "StereoDelay produces echo at configured sample offset and SoftLimiter bounds peaks" {
    var delay = try StereoDelay.init(std.testing.allocator);
    defer delay.deinit(std.testing.allocator);
    delay.configure(true, 48_000, 10.0, 0.5, 0.5); // 480 frames delay

    const first = delay.processFrame(1.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), first[0], 1e-4);

    for (1..480) |_| {
        _ = delay.processFrame(0.0, 0.0);
    }
    const echo = delay.processFrame(0.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), echo[0], 1e-4);

    const limiter: SoftLimiter = .{ .enabled = true, .threshold = 0.9 };
    try std.testing.expect(limiter.processSample(5.0) <= 1.0);
    try std.testing.expect(limiter.processSample(-5.0) >= -1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), limiter.processSample(0.5), 1e-6);
}
