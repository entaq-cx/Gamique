//! Lock-free real-time DSP mixer.
//!
//! All state mutations from the game thread enter via an SPSC command queue.
//! `mixBlock()` executes with ZERO heap allocations, ZERO mutexes, and ZERO syscalls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ring_buffer = @import("ring_buffer.zig");
const clip_mod = @import("clip.zig");
const spatial = @import("spatial.zig");
const dsp = @import("dsp.zig");

pub const VoiceTag = struct {};
pub const ClipTag = struct {};
pub const StreamTag = struct {};

pub const VoiceHandle = core.Handle(VoiceTag);
pub const ClipHandle = core.Handle(ClipTag);
pub const StreamHandle = core.Handle(StreamTag);

pub const max_voices: usize = 64;
pub const max_streams: usize = 4;
pub const max_block_frames: usize = 1024;
pub const default_sample_rate: u32 = 48_000;

pub const VoicePlayDesc = struct {
    clip_id: u64,
    samples: []const f32,
    frame_count: usize,
    sample_rate: u32,
    channels: u8,
    bus: dsp.BusId = .sfx,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
    looping: bool = false,
    spatial: spatial.SpatialSource = .{},
};

pub const StreamAttachDesc = struct {
    stream_id: u64,
    ring: *clip_mod.StreamRing,
    sample_rate: u32,
    finished_flag: *const std.atomic.Value(bool),
    flush_requested: ?*const std.atomic.Value(u64) = null,
    flush_acked: ?*std.atomic.Value(u64) = null,
    mixer_done: ?*std.atomic.Value(bool) = null,
    bus: dsp.BusId = .music,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
};

pub const AudioCommand = struct {
    seq: u64,
    payload: Payload,

    pub const Payload = union(enum) {
        play_voice: struct {
            handle: VoiceHandle,
            desc: VoicePlayDesc,
        },
        stop_voice: VoiceHandle,
        pause_voice: struct {
            handle: VoiceHandle,
            paused: bool,
        },
        set_voice_gain: struct {
            handle: VoiceHandle,
            gain: f32,
        },
        set_voice_pitch: struct {
            handle: VoiceHandle,
            pitch: f32,
        },
        set_voice_spatial: struct {
            handle: VoiceHandle,
            source: spatial.SpatialSource,
        },
        set_voice_spatial_pose: struct {
            handle: VoiceHandle,
            mode: spatial.SpatialMode,
            position: math.Vec3,
            velocity: math.Vec3,
        },
        stop_clip_voices: u64,
        attach_stream: struct {
            handle: StreamHandle,
            desc: StreamAttachDesc,
        },
        stop_stream: StreamHandle,
        flush_stream: StreamHandle,
        pause_stream: struct {
            handle: StreamHandle,
            paused: bool,
        },
        set_stream_gain: struct {
            handle: StreamHandle,
            gain: f32,
        },
        set_listener: spatial.ListenerState,
        set_bus_params: struct {
            bus: dsp.BusId,
            params: dsp.BusParams,
        },
        stop_all: void,
    };
};

pub const CommandQueue = ring_buffer.SpscRingBuffer(AudioCommand, 512);

const VoiceSlot = struct {
    active: bool = false,
    paused: bool = false,
    looping: bool = false,
    generation: u32 = 1,
    clip_id: u64 = 0,
    samples: []const f32 = &.{},
    frame_count: usize = 0,
    sample_rate: u32 = default_sample_rate,
    channels: u8 = 1,
    bus: dsp.BusId = .sfx,
    phase: f64 = 0.0,
    gain: f32 = 1.0,
    current_gain_l: f32 = 0.0,
    current_gain_r: f32 = 0.0,
    pitch: f32 = 1.0,
    spatial_source: spatial.SpatialSource = .{},
};

const StreamSlot = struct {
    active: bool = false,
    paused: bool = false,
    generation: u32 = 1,
    stream_id: u64 = 0,
    ring: ?*clip_mod.StreamRing = null,
    finished_flag: ?*const std.atomic.Value(bool) = null,
    flush_requested: ?*const std.atomic.Value(u64) = null,
    flush_acked: ?*std.atomic.Value(u64) = null,
    mixer_done: ?*std.atomic.Value(bool) = null,
    sample_rate: u32 = default_sample_rate,
    bus: dsp.BusId = .music,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
    // Fractional resampling state across blocks
    phase: f64 = 0.0,
    prev_l: f32 = 0.0,
    prev_r: f32 = 0.0,
    curr_l: f32 = 0.0,
    curr_r: f32 = 0.0,
    primed: bool = false,
};

const BusState = struct {
    params: dsp.BusParams = .{},
    filter: dsp.BiquadFilter = .{},
    delay: dsp.StereoDelay = .{},
    limiter: dsp.SoftLimiter = .{},
    scratch_l: []f32 = &.{},
    scratch_r: []f32 = &.{},
};

pub const MixerTelemetry = struct {
    active_voices: u32 = 0,
    active_streams: u32 = 0,
    frames_mixed: u64 = 0,
    command_drops: u64 = 0,
    stream_underruns: u64 = 0,
    master_peak_l: f32 = 0.0,
    master_peak_r: f32 = 0.0,
};

pub const Mixer = struct {
    gpa: Allocator,
    output_sample_rate: u32,
    commands: CommandQueue = CommandQueue.init(),
    voices: [max_voices]VoiceSlot = @splat(.{}),
    streams: [max_streams]StreamSlot = @splat(.{}),
    buses: [dsp.max_buses]BusState = @splat(.{}),
    listener: spatial.ListenerState = .{},

    // Allocation cursor state on game thread for lock-free Voice/Stream handle assignment
    voice_generations: [max_voices]u32 = @splat(1),
    next_voice_cursor: usize = 0,
    stream_generations: [max_streams]u32 = @splat(1),
    next_stream_cursor: usize = 0,
    next_cmd_seq: u64 = 1,

    // Lock-free atomic telemetry & epoch reclamation
    mix_epoch: std.atomic.Value(u64) = .init(0),
    processed_cmd_seq: std.atomic.Value(u64) = .init(0),
    active_voices_atomic: std.atomic.Value(u32) = .init(0),
    active_streams_atomic: std.atomic.Value(u32) = .init(0),
    frames_mixed_atomic: std.atomic.Value(u64) = .init(0),
    command_drops_atomic: std.atomic.Value(u64) = .init(0),
    stream_underruns_atomic: std.atomic.Value(u64) = .init(0),
    peak_l_bits: std.atomic.Value(u32) = .init(0),
    peak_r_bits: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: Allocator, output_sample_rate: u32) !*Mixer {
        const self = try gpa.create(Mixer);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .output_sample_rate = @max(output_sample_rate, 8000),
        };

        var inited_buses: usize = 0;
        errdefer {
            for (self.buses[0..inited_buses]) |*b| {
                b.delay.deinit(gpa);
                if (b.scratch_l.len > 0) gpa.free(b.scratch_l);
                if (b.scratch_r.len > 0) gpa.free(b.scratch_r);
            }
        }

        for (&self.buses) |*b| {
            b.delay = try dsp.StereoDelay.init(gpa);
            errdefer b.delay.deinit(gpa);
            b.scratch_l = try gpa.alloc(f32, max_block_frames);
            errdefer {
                gpa.free(b.scratch_l);
                b.scratch_l = &.{};
            }
            b.scratch_r = try gpa.alloc(f32, max_block_frames);
            @memset(b.scratch_l, 0.0);
            @memset(b.scratch_r, 0.0);
            inited_buses += 1;
        }

        return self;
    }

    pub fn deinit(self: *Mixer) void {
        for (&self.buses) |*b| {
            b.delay.deinit(self.gpa);
            if (b.scratch_l.len > 0) self.gpa.free(b.scratch_l);
            if (b.scratch_r.len > 0) self.gpa.free(b.scratch_r);
        }
        self.gpa.destroy(self);
    }

    pub fn allocVoiceHandle(self: *Mixer) VoiceHandle {
        const idx = self.next_voice_cursor;
        self.next_voice_cursor = (self.next_voice_cursor + 1) % max_voices;
        var gen = self.voice_generations[idx];
        gen +%= 1;
        if (gen == 0) gen = 1;
        self.voice_generations[idx] = gen;
        return .{ .index = @intCast(idx), .generation = gen };
    }

    pub fn allocStreamHandle(self: *Mixer) StreamHandle {
        const idx = self.next_stream_cursor;
        self.next_stream_cursor = (self.next_stream_cursor + 1) % max_streams;
        var gen = self.stream_generations[idx];
        gen +%= 1;
        if (gen == 0) gen = 1;
        self.stream_generations[idx] = gen;
        return .{ .index = @intCast(idx), .generation = gen };
    }

    pub fn pushCommand(self: *Mixer, payload: AudioCommand.Payload) ?u64 {
        const seq = self.next_cmd_seq;
        if (!self.commands.push(.{ .seq = seq, .payload = payload })) {
            _ = self.command_drops_atomic.fetchAdd(1, .monotonic);
            return null;
        }
        self.next_cmd_seq +%= 1;
        if (self.next_cmd_seq == 0) self.next_cmd_seq = 1;
        return seq;
    }

    pub fn telemetry(self: *const Mixer) MixerTelemetry {
        return .{
            .active_voices = self.active_voices_atomic.load(.acquire),
            .active_streams = self.active_streams_atomic.load(.acquire),
            .frames_mixed = self.frames_mixed_atomic.load(.acquire),
            .command_drops = self.command_drops_atomic.load(.acquire),
            .stream_underruns = self.stream_underruns_atomic.load(.acquire),
            .master_peak_l = @bitCast(self.peak_l_bits.load(.acquire)),
            .master_peak_r = @bitCast(self.peak_r_bits.load(.acquire)),
        };
    }

    /// Real-time audio thread entry point: mixes `frames = out_stereo.len / 2` stereo `f32` samples.
    /// Zero allocations, zero locks, zero syscalls.
    pub fn mixBlock(self: *Mixer, out_stereo: []f32) void {
        const total_frames = out_stereo.len / 2;
        if (total_frames == 0) return;

        _ = self.mix_epoch.fetchAdd(1, .acq_rel);
        defer _ = self.mix_epoch.fetchAdd(1, .release);

        var offset_frames: usize = 0;
        while (offset_frames < total_frames) {
            const chunk = @min(max_block_frames, total_frames - offset_frames);
            self.mixChunk(chunk, out_stereo[offset_frames * 2 .. (offset_frames + chunk) * 2]);
            offset_frames += chunk;
        }
    }

    fn mixChunk(self: *Mixer, frames: usize, out_stereo: []f32) void {
        self.drainCommands();

        for (&self.buses) |*b| {
            @memset(b.scratch_l[0..frames], 0.0);
            @memset(b.scratch_r[0..frames], 0.0);
        }

        // 1. Mix active SFX voices into target bus buffers
        var active_voices: u32 = 0;
        for (&self.voices) |*v| {
            if (!v.active) continue;
            if (v.paused or v.frame_count == 0 or v.samples.len == 0) {
                if (!v.paused) v.active = false;
                continue;
            }
            active_voices += 1;
            self.mixVoice(v, frames);
        }

        // 2. Mix active music/ambience streams into target bus buffers
        var active_streams: u32 = 0;
        for (&self.streams) |*s| {
            if (!s.active) continue;
            if (s.paused) continue;
            active_streams += 1;
            self.mixStream(s, frames);
        }

        // 3. Apply per-bus DSP (gain, mute, biquad filter, stereo delay, limiter) and sum into master
        const master_idx = @intFromEnum(dsp.BusId.master);
        const master_bus = &self.buses[master_idx];

        for (&self.buses, 0..) |*b, idx| {
            if (idx == master_idx) continue;
            if (b.params.mute or b.params.gain <= 0.0001) {
                // Still advance delay state with silence so tails decay naturally when muted
                if (b.delay.enabled) {
                    for (0..frames) |_| {
                        _ = b.delay.processFrame(0.0, 0.0);
                    }
                }
                continue;
            }

            const bus_gain = b.params.gain;
            for (0..frames) |i| {
                var l = b.scratch_l[i] * bus_gain;
                var r = b.scratch_r[i] * bus_gain;
                const filtered = b.filter.processFrame(l, r);
                const delayed = b.delay.processFrame(filtered[0], filtered[1]);
                l = b.limiter.processSample(delayed[0]);
                r = b.limiter.processSample(delayed[1]);
                master_bus.scratch_l[i] += l;
                master_bus.scratch_r[i] += r;
            }
        }

        // 4. Master bus DSP -> interleaved stereo output
        var peak_l: f32 = 0.0;
        var peak_r: f32 = 0.0;
        const m_gain = if (master_bus.params.mute) 0.0 else master_bus.params.gain;

        for (0..frames) |i| {
            const raw_l = master_bus.scratch_l[i] * m_gain;
            const raw_r = master_bus.scratch_r[i] * m_gain;
            const filtered = master_bus.filter.processFrame(raw_l, raw_r);
            const delayed = master_bus.delay.processFrame(filtered[0], filtered[1]);
            const out_l = master_bus.limiter.processSample(delayed[0]);
            const out_r = master_bus.limiter.processSample(delayed[1]);

            out_stereo[i * 2] = out_l;
            out_stereo[i * 2 + 1] = out_r;
            peak_l = @max(peak_l, @abs(out_l));
            peak_r = @max(peak_r, @abs(out_r));
        }

        self.active_voices_atomic.store(active_voices, .release);
        self.active_streams_atomic.store(active_streams, .release);
        _ = self.frames_mixed_atomic.fetchAdd(frames, .release);
        self.peak_l_bits.store(@bitCast(peak_l), .release);
        self.peak_r_bits.store(@bitCast(peak_r), .release);
    }

    fn sanitizePitch(pitch: f32) f32 {
        if (!std.math.isFinite(pitch)) return 1.0;
        return std.math.clamp(pitch, 0.05, 8.0);
    }

    fn sanitizeGain(gain: f32) f32 {
        if (!std.math.isFinite(gain)) return 0.0;
        return @max(gain, 0.0);
    }

    fn sanitizeLimiterThreshold(threshold: f32) f32 {
        if (!std.math.isFinite(threshold)) return 0.95;
        return std.math.clamp(threshold, 0.05, 1.0);
    }

    fn drainCommands(self: *Mixer) void {
        var last_seq: u64 = self.processed_cmd_seq.load(.monotonic);
        while (self.commands.pop()) |cmd| {
            last_seq = cmd.seq;
            switch (cmd.payload) {
                .play_voice => |pv| {
                    const idx = pv.handle.index;
                    if (idx < max_voices) {
                        const sp = spatial.computeSpatial(self.listener, pv.desc.spatial);
                        const ch = @max(pv.desc.channels, 1);
                        const max_frames = pv.desc.samples.len / @as(usize, ch);
                        const safe_gain = sanitizeGain(pv.desc.gain);
                        const safe_pitch = sanitizePitch(pv.desc.pitch);
                        self.voices[idx] = .{
                            .active = true,
                            .paused = false,
                            .looping = pv.desc.looping,
                            .generation = pv.handle.generation,
                            .clip_id = pv.desc.clip_id,
                            .samples = pv.desc.samples,
                            .frame_count = @min(pv.desc.frame_count, max_frames),
                            .sample_rate = @max(pv.desc.sample_rate, 8000),
                            .channels = ch,
                            .bus = pv.desc.bus,
                            .phase = 0.0,
                            .gain = safe_gain,
                            .current_gain_l = safe_gain * sp.gain_l,
                            .current_gain_r = safe_gain * sp.gain_r,
                            .pitch = safe_pitch,
                            .spatial_source = pv.desc.spatial,
                        };
                    }
                },
                .stop_voice => |h| {
                    if (h.index < max_voices and self.voices[h.index].generation == h.generation) {
                        self.voices[h.index].active = false;
                    }
                },
                .pause_voice => |pv| {
                    if (pv.handle.index < max_voices and self.voices[pv.handle.index].generation == pv.handle.generation) {
                        self.voices[pv.handle.index].paused = pv.paused;
                    }
                },
                .set_voice_gain => |vg| {
                    if (vg.handle.index < max_voices and self.voices[vg.handle.index].generation == vg.handle.generation) {
                        self.voices[vg.handle.index].gain = sanitizeGain(vg.gain);
                    }
                },
                .set_voice_pitch => |vp| {
                    if (vp.handle.index < max_voices and self.voices[vp.handle.index].generation == vp.handle.generation) {
                        self.voices[vp.handle.index].pitch = sanitizePitch(vp.pitch);
                    }
                },
                .set_voice_spatial => |vs| {
                    if (vs.handle.index < max_voices and self.voices[vs.handle.index].generation == vs.handle.generation) {
                        self.voices[vs.handle.index].spatial_source = vs.source;
                    }
                },
                .set_voice_spatial_pose => |vs| {
                    if (vs.handle.index < max_voices and self.voices[vs.handle.index].generation == vs.handle.generation) {
                        self.voices[vs.handle.index].spatial_source.mode = vs.mode;
                        self.voices[vs.handle.index].spatial_source.position = vs.position;
                        self.voices[vs.handle.index].spatial_source.velocity = vs.velocity;
                    }
                },
                .stop_clip_voices => |clip_id| {
                    for (&self.voices) |*v| {
                        if (v.active and v.clip_id == clip_id) {
                            v.active = false;
                            v.samples = &.{};
                            v.frame_count = 0;
                        }
                    }
                },
                .attach_stream => |as| {
                    const idx = as.handle.index;
                    if (idx < max_streams) {
                        self.streams[idx] = .{
                            .active = true,
                            .paused = false,
                            .generation = as.handle.generation,
                            .stream_id = as.desc.stream_id,
                            .ring = as.desc.ring,
                            .finished_flag = as.desc.finished_flag,
                            .flush_requested = as.desc.flush_requested,
                            .flush_acked = as.desc.flush_acked,
                            .mixer_done = as.desc.mixer_done,
                            .sample_rate = @max(as.desc.sample_rate, 8000),
                            .bus = as.desc.bus,
                            .gain = sanitizeGain(as.desc.gain),
                            .pitch = sanitizePitch(as.desc.pitch),
                        };
                    }
                },
                .stop_stream => |h| {
                    if (h.index < max_streams and self.streams[h.index].generation == h.generation) {
                        self.streams[h.index].active = false;
                        self.streams[h.index].ring = null;
                        self.streams[h.index].finished_flag = null;
                        self.streams[h.index].flush_requested = null;
                        self.streams[h.index].flush_acked = null;
                        self.streams[h.index].mixer_done = null;
                    }
                },
                .flush_stream => |h| {
                    if (h.index < max_streams and self.streams[h.index].generation == h.generation) {
                        const s = &self.streams[h.index];
                        flushStreamSlot(s);
                        if (s.ring != null) {
                            s.active = true;
                        }
                    }
                },
                .pause_stream => |ps| {
                    if (ps.handle.index < max_streams and self.streams[ps.handle.index].generation == ps.handle.generation) {
                        self.streams[ps.handle.index].paused = ps.paused;
                    }
                },
                .set_stream_gain => |sg| {
                    if (sg.handle.index < max_streams and self.streams[sg.handle.index].generation == sg.handle.generation) {
                        self.streams[sg.handle.index].gain = sanitizeGain(sg.gain);
                    }
                },
                .set_listener => |lst| {
                    self.listener = lst;
                },
                .set_bus_params => |bp| {
                    const b = &self.buses[@intFromEnum(bp.bus)];
                    var sanitized = bp.params;
                    sanitized.gain = sanitizeGain(sanitized.gain);
                    sanitized.limiter_threshold = sanitizeLimiterThreshold(sanitized.limiter_threshold);
                    b.params = sanitized;
                    b.filter.configure(
                        sanitized.filter_kind,
                        self.output_sample_rate,
                        sanitized.filter_cutoff_hz,
                        sanitized.filter_q,
                        sanitized.filter_gain_db,
                    );
                    b.delay.configure(
                        sanitized.delay_enabled,
                        self.output_sample_rate,
                        sanitized.delay_ms,
                        sanitized.delay_feedback,
                        sanitized.delay_wet,
                    );
                    b.limiter = .{
                        .enabled = sanitized.limiter_enabled,
                        .threshold = sanitized.limiter_threshold,
                    };
                },
                .stop_all => {
                    for (&self.voices) |*v| v.active = false;
                    for (&self.streams) |*s| {
                        s.active = false;
                        s.ring = null;
                        s.finished_flag = null;
                        s.flush_requested = null;
                        s.flush_acked = null;
                        s.mixer_done = null;
                    }
                },
            }
        }
        self.processed_cmd_seq.store(last_seq, .release);
    }

    fn mixVoice(self: *Mixer, v: *VoiceSlot, frames: usize) void {
        const sp = spatial.computeSpatial(self.listener, v.spatial_source);
        const target_gain_l = v.gain * sp.gain_l;
        const target_gain_r = v.gain * sp.gain_r;

        const bus = &self.buses[@intFromEnum(v.bus)];
        const out_l = bus.scratch_l[0..frames];
        const out_r = bus.scratch_r[0..frames];

        const src_rate: f64 = @floatFromInt(v.sample_rate);
        const dst_rate: f64 = @floatFromInt(self.output_sample_rate);
        const phase_inc: f64 = (src_rate / dst_rate) * @as(f64, v.pitch) * @as(f64, sp.pitch_scale);
        const safe_phase_inc: f64 = if (std.math.isFinite(phase_inc) and phase_inc > 0.0) phase_inc else 1.0;
        const inv_frames: f32 = 1.0 / @as(f32, @floatFromInt(frames));
        const step_l = (target_gain_l - v.current_gain_l) * inv_frames;
        const step_r = (target_gain_r - v.current_gain_r) * inv_frames;
        var gl = v.current_gain_l;
        var gr = v.current_gain_r;

        const fc = v.frame_count;
        const ch: usize = v.channels;
        const samples = v.samples;
        if (!std.math.isFinite(v.phase) or v.phase < 0.0) v.phase = 0.0;

        for (0..frames) |i| {
            if (v.phase >= @as(f64, @floatFromInt(fc))) {
                if (v.looping) {
                    v.phase = @mod(v.phase, @as(f64, @floatFromInt(fc)));
                } else {
                    v.active = false;
                    break;
                }
            }

            const idx0: usize = @intFromFloat(v.phase);
            const frac: f32 = @floatCast(v.phase - @as(f64, @floatFromInt(idx0)));
            const idx1: usize = if (idx0 + 1 < fc) idx0 + 1 else (if (v.looping) 0 else idx0);

            var sl: f32 = 0.0;
            var sr: f32 = 0.0;
            if (ch == 1) {
                const s0 = samples[idx0];
                const s1 = samples[idx1];
                const m = s0 + (s1 - s0) * frac;
                sl = m;
                sr = m;
            } else {
                const l0 = samples[idx0 * ch];
                const r0 = samples[idx0 * ch + 1];
                const l1 = samples[idx1 * ch];
                const r1 = samples[idx1 * ch + 1];
                sl = l0 + (l1 - l0) * frac;
                sr = r0 + (r1 - r0) * frac;
            }

            out_l[i] += sl * gl;
            out_r[i] += sr * gr;
            gl += step_l;
            gr += step_r;
            v.phase += safe_phase_inc;
        }

        v.current_gain_l = target_gain_l;
        v.current_gain_r = target_gain_r;
    }

    fn finishStreamSlot(s: *StreamSlot) void {
        const done_flag = s.mixer_done;
        s.active = false;
        s.ring = null;
        s.finished_flag = null;
        s.flush_requested = null;
        s.flush_acked = null;
        s.mixer_done = null;
        if (done_flag) |md| {
            md.store(true, .release);
        }
    }

    fn flushStreamSlot(s: *StreamSlot) void {
        if (s.flush_requested) |fr| {
            if (s.flush_acked) |fa| {
                const req = fr.load(.acquire);
                const ack = fa.load(.monotonic);
                if (req == ack) return;
                if (s.ring) |ring| {
                    _ = ring.discardAll();
                }
                s.phase = 0.0;
                s.prev_l = 0.0;
                s.prev_r = 0.0;
                s.curr_l = 0.0;
                s.curr_r = 0.0;
                s.primed = false;
                fa.store(req, .release);
                return;
            }
        }
        if (s.ring) |ring| {
            _ = ring.discardAll();
        }
        s.phase = 0.0;
        s.prev_l = 0.0;
        s.prev_r = 0.0;
        s.curr_l = 0.0;
        s.curr_r = 0.0;
        s.primed = false;
    }

    fn mixStream(self: *Mixer, s: *StreamSlot, frames: usize) void {
        if (s.flush_requested) |fr| {
            if (s.flush_acked) |fa| {
                if (fr.load(.acquire) != fa.load(.monotonic)) {
                    flushStreamSlot(s);
                    return;
                }
            }
        }
        const ring = s.ring orelse {
            s.active = false;
            return;
        };
        const bus = &self.buses[@intFromEnum(s.bus)];
        const out_l = bus.scratch_l[0..frames];
        const out_r = bus.scratch_r[0..frames];

        const phase_inc: f64 = (@as(f64, @floatFromInt(s.sample_rate)) / @as(f64, @floatFromInt(self.output_sample_rate))) * @as(f64, s.pitch);
        const safe_phase_inc: f64 = if (std.math.isFinite(phase_inc) and phase_inc > 0.0) phase_inc else 1.0;

        if (!s.primed) {
            var pair: [2]f32 = undefined;
            if (ring.popSlice(&pair) == 2) {
                s.prev_l = pair[0];
                s.prev_r = pair[1];
                if (ring.popSlice(&pair) == 2) {
                    s.curr_l = pair[0];
                    s.curr_r = pair[1];
                } else {
                    s.curr_l = s.prev_l;
                    s.curr_r = s.prev_r;
                }
                s.primed = true;
            } else {
                if (s.finished_flag) |ff| {
                    if (ff.load(.acquire)) {
                        finishStreamSlot(s);
                        return;
                    }
                }
                _ = self.stream_underruns_atomic.fetchAdd(1, .monotonic);
                return;
            }
        }

        for (0..frames) |i| {
            while (s.phase >= 1.0) {
                s.phase -= 1.0;
                var pair: [2]f32 = undefined;
                if (ring.popSlice(&pair) == 2) {
                    s.prev_l = s.curr_l;
                    s.prev_r = s.curr_r;
                    s.curr_l = pair[0];
                    s.curr_r = pair[1];
                } else {
                    if (s.finished_flag) |ff| {
                        if (ff.load(.acquire)) {
                            finishStreamSlot(s);
                            return;
                        }
                    }
                    _ = self.stream_underruns_atomic.fetchAdd(1, .monotonic);
                    s.phase = 0.0;
                    s.prev_l = 0.0;
                    s.prev_r = 0.0;
                    s.curr_l = 0.0;
                    s.curr_r = 0.0;
                    s.primed = false;
                    return;
                }
            }

            const t: f32 = @floatCast(s.phase);
            const sl = s.prev_l + (s.curr_l - s.prev_l) * t;
            const sr = s.prev_r + (s.curr_r - s.prev_r) * t;
            out_l[i] += sl * s.gain;
            out_r[i] += sr * s.gain;
            s.phase += safe_phase_inc;
        }
    }
};

test "Mixer.set_bus_params sanitizes non-finite gain, shelf gain_db, and limiter threshold" {
    var mixer = try Mixer.init(std.testing.allocator, default_sample_rate);
    defer mixer.deinit();

    const samples = [_]f32{ 0.5, 0.5, 0.5, 0.5, -0.5, -0.5, -0.5, -0.5 };
    const vh = mixer.allocVoiceHandle();
    _ = mixer.pushCommand(.{ .play_voice = .{
        .handle = vh,
        .desc = .{
            .clip_id = 1,
            .samples = &samples,
            .frame_count = samples.len,
            .sample_rate = default_sample_rate,
            .channels = 1,
            .bus = .sfx,
            .gain = 1.0,
            .looping = true,
        },
    } });
    _ = mixer.pushCommand(.{ .set_bus_params = .{
        .bus = .sfx,
        .params = .{
            .gain = std.math.nan(f32),
            .filter_kind = .low_shelf,
            .filter_cutoff_hz = std.math.nan(f32),
            .filter_q = std.math.inf(f32),
            .filter_gain_db = std.math.inf(f32),
            .limiter_enabled = true,
            .limiter_threshold = std.math.nan(f32),
        },
    } });
    _ = mixer.pushCommand(.{ .set_bus_params = .{
        .bus = .master,
        .params = .{
            .gain = std.math.inf(f32),
            .filter_kind = .high_shelf,
            .filter_gain_db = std.math.nan(f32),
            .limiter_enabled = true,
            .limiter_threshold = -std.math.inf(f32),
        },
    } });

    var out: [64]f32 = undefined;
    mixer.mixBlock(&out);
    for (out) |s| {
        try std.testing.expect(std.math.isFinite(s));
    }
    try std.testing.expectEqual(@as(f32, 0.0), mixer.buses[@intFromEnum(dsp.BusId.sfx)].params.gain);
    try std.testing.expectEqual(@as(f32, 0.0), mixer.buses[@intFromEnum(dsp.BusId.master)].params.gain);
    try std.testing.expect(mixer.buses[@intFromEnum(dsp.BusId.sfx)].limiter.threshold >= 0.05);
    try std.testing.expect(mixer.buses[@intFromEnum(dsp.BusId.master)].limiter.threshold >= 0.05);
}
