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
        const fc = if (std.math.isFinite(cutoff_hz))
            std.math.clamp(cutoff_hz, 20.0, sr * 0.45)
        else
            std.math.clamp(2000.0, 20.0, sr * 0.45);
        const q = if (std.math.isFinite(q_in)) std.math.clamp(q_in, 0.1, 18.0) else 0.707;
        const safe_gain_db = if (std.math.isFinite(gain_db)) std.math.clamp(gain_db, -48.0, 48.0) else 0.0;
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
                const amp = std.math.pow(f32, 10.0, safe_gain_db / 40.0);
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
                const amp = std.math.pow(f32, 10.0, safe_gain_db / 40.0);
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

        if (!std.math.isFinite(a0) or @abs(a0) < 1e-12) {
            self.b0 = 1.0;
            self.b1 = 0.0;
            self.b2 = 0.0;
            self.a1 = 0.0;
            self.a2 = 0.0;
            return;
        }
        const inv_a0 = 1.0 / a0;
        const nb0 = b0 * inv_a0;
        const nb1 = b1 * inv_a0;
        const nb2 = b2 * inv_a0;
        const na1 = a1 * inv_a0;
        const na2 = a2 * inv_a0;
        if (!std.math.isFinite(nb0) or !std.math.isFinite(nb1) or !std.math.isFinite(nb2) or
            !std.math.isFinite(na1) or !std.math.isFinite(na2))
        {
            self.b0 = 1.0;
            self.b1 = 0.0;
            self.b2 = 0.0;
            self.a1 = 0.0;
            self.a2 = 0.0;
            return;
        }
        self.b0 = nb0;
        self.b1 = nb1;
        self.b2 = nb2;
        self.a1 = na1;
        self.a2 = na2;
    }

    pub inline fn processFrame(self: *BiquadFilter, l_in: f32, r_in: f32) [2]f32 {
        const in_l = if (std.math.isFinite(l_in)) l_in else 0.0;
        const in_r = if (std.math.isFinite(r_in)) r_in else 0.0;
        if (!self.enabled) return .{ in_l, in_r };

        // Direct Form II Transposed
        var out_l = self.b0 * in_l + self.z1_l;
        var z1_l = self.b1 * in_l - self.a1 * out_l + self.z2_l;
        var z2_l = self.b2 * in_l - self.a2 * out_l;

        var out_r = self.b0 * in_r + self.z1_r;
        var z1_r = self.b1 * in_r - self.a1 * out_r + self.z2_r;
        var z2_r = self.b2 * in_r - self.a2 * out_r;

        // Flush non-finite values and denormals to zero
        if (!std.math.isFinite(out_l) or !std.math.isFinite(z1_l) or !std.math.isFinite(z2_l)) {
            out_l = 0.0;
            z1_l = 0.0;
            z2_l = 0.0;
        } else {
            if (@abs(z1_l) < 1e-24) z1_l = 0.0;
            if (@abs(z2_l) < 1e-24) z2_l = 0.0;
            if (@abs(out_l) < 1e-24) out_l = 0.0;
        }
        if (!std.math.isFinite(out_r) or !std.math.isFinite(z1_r) or !std.math.isFinite(z2_r)) {
            out_r = 0.0;
            z1_r = 0.0;
            z2_r = 0.0;
        } else {
            if (@abs(z1_r) < 1e-24) z1_r = 0.0;
            if (@abs(z2_r) < 1e-24) z2_r = 0.0;
            if (@abs(out_r) < 1e-24) out_r = 0.0;
        }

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
        const safe_ms: f32 = if (std.math.isFinite(delay_ms)) std.math.clamp(delay_ms, 1.0, 950.0) else 180.0;
        const sr: f32 = @floatFromInt(@max(sample_rate, 8000));
        const frames_f = @min((sr * safe_ms) / 1000.0, @as(f32, @floatFromInt(max_delay_frames - 1)));
        self.delay_frames = std.math.clamp(@as(usize, @intFromFloat(frames_f)), 1, max_delay_frames - 1);
        self.feedback = if (std.math.isFinite(feedback)) std.math.clamp(feedback, 0.0, 0.92) else 0.0;
        self.wet_mix = if (std.math.isFinite(wet_mix)) std.math.clamp(wet_mix, 0.0, 1.0) else 0.0;
    }

    pub inline fn processFrame(self: *StereoDelay, l_in: f32, r_in: f32) [2]f32 {
        const in_l = if (std.math.isFinite(l_in)) l_in else 0.0;
        const in_r = if (std.math.isFinite(r_in)) r_in else 0.0;
        if (!self.enabled or self.buf_l.len == 0) return .{ in_l, in_r };

        const read_pos = (self.write_pos + max_delay_frames - self.delay_frames) % max_delay_frames;
        const raw_dl = self.buf_l[read_pos];
        const raw_dr = self.buf_r[read_pos];
        const delayed_l = if (std.math.isFinite(raw_dl)) raw_dl else 0.0;
        const delayed_r = if (std.math.isFinite(raw_dr)) raw_dr else 0.0;

        // Independent dual-mono feedback with non-finite and denormal flush
        var next_l = in_l + delayed_l * self.feedback;
        var next_r = in_r + delayed_r * self.feedback;
        if (!std.math.isFinite(next_l) or @abs(next_l) < 1e-24) next_l = 0.0;
        if (!std.math.isFinite(next_r) or @abs(next_r) < 1e-24) next_r = 0.0;

        self.buf_l[self.write_pos] = next_l;
        self.buf_r[self.write_pos] = next_r;
        self.write_pos = (self.write_pos + 1) % max_delay_frames;

        const dry = 1.0 - self.wet_mix;
        const out_l = in_l * dry + delayed_l * self.wet_mix;
        const out_r = in_r * dry + delayed_r * self.wet_mix;
        return .{
            if (std.math.isFinite(out_l)) out_l else 0.0,
            if (std.math.isFinite(out_r)) out_r else 0.0,
        };
    }
};

/// Smooth soft-knee saturating limiter preventing digital clipping above `threshold`.
pub const SoftLimiter = struct {
    enabled: bool = true,
    threshold: f32 = 0.95,

    pub inline fn processSample(self: SoftLimiter, x: f32) f32 {
        if (!std.math.isFinite(x)) return 0.0;
        if (!self.enabled) return x;
        const t: f32 = if (std.math.isFinite(self.threshold)) std.math.clamp(self.threshold, 0.05, 1.0) else 0.95;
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

test "StereoDelay.configure safely handles non-finite and extreme inputs" {
    var delay = try StereoDelay.init(std.testing.allocator);
    defer delay.deinit(std.testing.allocator);

    const bad_floats = [_]f32{
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
        -100.0,
    };
    for (bad_floats) |val| {
        delay.configure(true, std.math.maxInt(u32), val, val, val);
        try std.testing.expect(delay.delay_frames >= 1 and delay.delay_frames <= StereoDelay.max_delay_frames - 1);
        try std.testing.expect(delay.feedback >= 0.0 and delay.feedback <= 0.92);
        try std.testing.expect(delay.wet_mix >= 0.0 and delay.wet_mix <= 1.0);
        const out = delay.processFrame(0.5, -0.5);
        try std.testing.expect(std.math.isFinite(out[0]) and std.math.isFinite(out[1]));
    }

    // Non-finite audio samples fed directly into processFrame (enabled and disabled) stay finite across wrap-around.
    const non_finite = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) };
    delay.configure(false, 48_000, 1.0, 0.5, 0.5);
    for (non_finite) |nf| {
        const out_dis = delay.processFrame(nf, -nf);
        try std.testing.expectEqual(@as(f32, 0.0), out_dis[0]);
        try std.testing.expectEqual(@as(f32, 0.0), out_dis[1]);
    }
    delay.configure(true, 48_000, 1.0, 0.5, 0.5); // 48 frames
    for (non_finite) |nf| {
        const out_en = delay.processFrame(nf, -nf);
        try std.testing.expect(std.math.isFinite(out_en[0]) and std.math.isFinite(out_en[1]));
    }
    for (0..64) |_| {
        const out_after = delay.processFrame(0.25, -0.25);
        try std.testing.expect(std.math.isFinite(out_after[0]) and std.math.isFinite(out_after[1]));
    }
}

test "BiquadFilter and SoftLimiter sanitize non-finite and extreme shelf/threshold parameters" {
    const bad_floats = [_]f32{
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
        1.0e6,
        -1.0e6,
    };
    const kinds = [_]FilterKind{ .lowpass, .highpass, .bandpass, .low_shelf, .high_shelf };
    for (kinds) |kind| {
        for (bad_floats) |val| {
            var filt: BiquadFilter = .{};
            filt.configure(kind, 48_000, val, val, val);
            try std.testing.expect(std.math.isFinite(filt.b0));
            try std.testing.expect(std.math.isFinite(filt.b1));
            try std.testing.expect(std.math.isFinite(filt.b2));
            try std.testing.expect(std.math.isFinite(filt.a1));
            try std.testing.expect(std.math.isFinite(filt.a2));
            const out_bad = filt.processFrame(val, -val);
            try std.testing.expect(std.math.isFinite(out_bad[0]) and std.math.isFinite(out_bad[1]));
            const out_ok = filt.processFrame(0.5, -0.25);
            try std.testing.expect(std.math.isFinite(out_ok[0]) and std.math.isFinite(out_ok[1]));
        }
    }

    for (bad_floats) |val| {
        const lim_on: SoftLimiter = .{ .enabled = true, .threshold = val };
        const lim_off: SoftLimiter = .{ .enabled = false, .threshold = val };
        try std.testing.expect(std.math.isFinite(lim_on.processSample(val)));
        try std.testing.expect(std.math.isFinite(lim_on.processSample(0.5)));
        try std.testing.expect(std.math.isFinite(lim_off.processSample(val)));
    }
    const lim_nan: SoftLimiter = .{ .enabled = true, .threshold = std.math.nan(f32) };
    try std.testing.expectEqual(@as(f32, 0.0), lim_nan.processSample(std.math.nan(f32)));
}
