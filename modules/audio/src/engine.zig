//! High-level ergonomic `AudioEngine` managing clips, streaming music, buses,
//! 2D/3D spatial voices, and lock-free mixer synchronization.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("gamique_options");
const core = @import("gamique_core");
const math = @import("gamique_math");
const clip_mod = @import("clip.zig");
const codecs_mod = @import("codecs.zig");
const spatial = @import("spatial.zig");
const dsp = @import("dsp.zig");
const mixer_mod = @import("mixer.zig");
const backend_null = @import("backend_null.zig");
const backend_sdl3 = @import("backend_sdl3.zig");

pub const AudioBackend = switch (build_options.audio_backend) {
    .sdl3 => backend_sdl3.Sdl3AudioBackend,
    .null => backend_null.NullAudioBackend,
};

pub const AudioConfig = struct {
    sample_rate: u32 = mixer_mod.default_sample_rate,
    master_gain: f32 = 1.0,
};

pub const SfxPlayOptions = struct {
    bus: dsp.BusId = .sfx,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
    pan: f32 = 0.0,
    looping: bool = false,
};

pub const SpatialPlayOptions = struct {
    bus: dsp.BusId = .sfx,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
    looping: bool = false,
    min_distance: f32 = 1.0,
    max_distance: f32 = 50.0,
    rolloff: f32 = 1.0,
    attenuation: spatial.AttenuationModel = .inverse_distance,
    doppler_factor: f32 = 0.0,
    velocity: math.Vec3 = math.Vec3.zero,
};

const RetiredClip = struct {
    clip: clip_mod.AudioClip,
    clip_id: u64,
    stop_seq: ?u64,
};

const ActiveStreamEntry = struct {
    handle: mixer_mod.StreamHandle,
    source: *clip_mod.AudioStreamSource,
};

const RetiredStream = struct {
    handle: mixer_mod.StreamHandle,
    source: *clip_mod.AudioStreamSource,
    stop_seq: ?u64,
};

pub const AudioEngine = struct {
    gpa: Allocator,
    io: core.Io,
    mixer: *mixer_mod.Mixer,
    backend: AudioBackend,
    clips: core.HandlePool(mixer_mod.ClipTag, clip_mod.AudioClip) = .{},
    retired_clips: std.ArrayList(RetiredClip) = .empty,
    streams: std.ArrayList(ActiveStreamEntry) = .empty,
    retired_streams: std.ArrayList(RetiredStream) = .empty,
    bus_params: [dsp.max_buses]dsp.BusParams = @splat(.{}),

    pub fn init(gpa: Allocator, io: core.Io, config: AudioConfig) !AudioEngine {
        const mixer = try mixer_mod.Mixer.init(gpa, config.sample_rate);
        errdefer mixer.deinit();

        var backend = try AudioBackend.init(mixer, mixer.output_sample_rate);
        errdefer backend.deinit();

        var engine: AudioEngine = .{
            .gpa = gpa,
            .io = io,
            .mixer = mixer,
            .backend = backend,
        };
        engine.setMasterGain(config.master_gain);
        return engine;
    }

    pub fn deinit(self: *AudioEngine) void {
        // Stop audio device/stream FIRST so no callback can run after this point.
        _ = self.mixer.pushCommand(.{ .stop_all = {} });
        self.backend.deinit();

        for (self.streams.items) |entry| {
            entry.source.deinit();
        }
        self.streams.deinit(self.gpa);

        for (self.retired_streams.items) |rs| {
            rs.source.deinit();
        }
        self.retired_streams.deinit(self.gpa);

        for (self.retired_clips.items) |*rc| {
            rc.clip.deinit(self.gpa);
        }
        self.retired_clips.deinit(self.gpa);

        for (self.clips.slots.items) |*slot| {
            if (slot.occupied) {
                slot.value.deinit(self.gpa);
            }
        }
        self.clips.deinit(self.gpa);
        self.mixer.deinit();
    }

    /// Pumps streaming music refills and safely reclaims retired clip and stream memory.
    pub fn update(self: *AudioEngine) void {
        var si: usize = 0;
        while (si < self.streams.items.len) {
            const entry = self.streams.items[si];
            if (entry.source.mixer_done.load(.acquire)) {
                const finished = self.streams.swapRemove(si);
                self.retired_streams.appendAssumeCapacity(.{
                    .handle = finished.handle,
                    .source = finished.source,
                    .stop_seq = 0,
                });
                continue;
            }
            entry.source.refill() catch |err| {
                core.log.audio.warn("audio stream refill error: {t}", .{err});
            };
            si += 1;
        }

        // Retry stopping voices/streams for any retired entries whose stop command was dropped.
        for (self.retired_clips.items) |*rc| {
            if (rc.stop_seq == null) {
                rc.stop_seq = self.mixer.pushCommand(.{ .stop_clip_voices = rc.clip_id });
            }
        }
        for (self.retired_streams.items) |*rs| {
            if (rs.stop_seq == null) {
                rs.stop_seq = self.mixer.pushCommand(.{ .stop_stream = rs.handle });
            }
        }

        // Reclaim retired clips and streams once the mixer processed their stop commands and is outside `mixBlock`.
        const proc_seq = self.mixer.processed_cmd_seq.load(.acquire);
        const epoch = self.mixer.mix_epoch.load(.acquire);
        if ((epoch & 1) == 0) {
            var i: usize = 0;
            while (i < self.retired_clips.items.len) {
                if (self.retired_clips.items[i].stop_seq) |stop_seq| {
                    if (proc_seq >= stop_seq) {
                        var rc = self.retired_clips.swapRemove(i);
                        rc.clip.deinit(self.gpa);
                        continue;
                    }
                }
                i += 1;
            }

            var j: usize = 0;
            while (j < self.retired_streams.items.len) {
                if (self.retired_streams.items[j].stop_seq) |stop_seq| {
                    if (proc_seq >= stop_seq) {
                        const rs = self.retired_streams.swapRemove(j);
                        rs.source.deinit();
                        continue;
                    }
                }
                j += 1;
            }
        }
    }

    /// Renders `out_stereo.len / 2` interleaved stereo `f32` frames synchronously
    /// (useful for headless testing or offline bounce).
    pub fn renderFrames(self: *AudioEngine, out_stereo: []f32) void {
        self.backend.renderFrames(self.mixer, out_stereo);
        self.update();
    }

    pub fn registerClip(self: *AudioEngine, clip: clip_mod.AudioClip) !mixer_mod.ClipHandle {
        if (clip.channels == 0 or clip.sample_rate == 0) return error.InvalidClip;
        const required_samples = std.math.mul(usize, clip.frame_count, @as(usize, clip.channels)) catch return error.InvalidClip;
        if (clip.samples.len < required_samples) return error.InvalidClip;
        try self.retired_clips.ensureTotalCapacity(self.gpa, self.clips.count() + self.retired_clips.items.len + 1);
        return try self.clips.insert(self.gpa, clip);
    }

    pub fn loadClipWav(self: *AudioEngine, path: []const u8) !mixer_mod.ClipHandle {
        const bytes = try core.compat.readFileAlloc(self.io, self.gpa, path, 64 * 1024 * 1024);
        defer self.gpa.free(bytes);
        var clip = try clip_mod.decodeWav(self.gpa, bytes);
        errdefer clip.deinit(self.gpa);
        return try self.registerClip(clip);
    }

    pub fn loadClipWavFromMemory(self: *AudioEngine, wav_bytes: []const u8) !mixer_mod.ClipHandle {
        var clip = try clip_mod.decodeWav(self.gpa, wav_bytes);
        errdefer clip.deinit(self.gpa);
        return try self.registerClip(clip);
    }

    /// Auto-detects WAV (`RIFF`), FLAC (`fLaC`), or Ogg Vorbis (`OggS`) and registers as an SFX clip.
    pub fn loadClipFromMemory(self: *AudioEngine, bytes: []const u8) !mixer_mod.ClipHandle {
        var clip = try codecs_mod.decodeAudio(self.gpa, bytes);
        errdefer clip.deinit(self.gpa);
        return try self.registerClip(clip);
    }

    pub fn loadClip(self: *AudioEngine, path: []const u8) !mixer_mod.ClipHandle {
        const bytes = try core.compat.readFileAlloc(self.io, self.gpa, path, 64 * 1024 * 1024);
        defer self.gpa.free(bytes);
        return self.loadClipFromMemory(bytes);
    }

    pub fn destroyClip(self: *AudioEngine, handle: mixer_mod.ClipHandle) void {
        const removed = self.clips.remove(self.gpa, handle) orelse return;
        const clip_id = handle.toU64();
        const stop_seq = self.mixer.pushCommand(.{ .stop_clip_voices = clip_id });
        self.retired_clips.appendAssumeCapacity(.{
            .clip = removed,
            .clip_id = clip_id,
            .stop_seq = stop_seq,
        });
    }

    pub fn playSfx(self: *AudioEngine, clip_h: mixer_mod.ClipHandle, opts: SfxPlayOptions) !mixer_mod.VoiceHandle {
        const clip = self.clips.getConst(clip_h) orelse return error.InvalidHandle;
        const vh = self.mixer.allocVoiceHandle();
        _ = self.mixer.pushCommand(.{
            .play_voice = .{
                .handle = vh,
                .desc = .{
                    .clip_id = clip_h.toU64(),
                    .samples = clip.samples,
                    .frame_count = clip.frame_count,
                    .sample_rate = clip.sample_rate,
                    .channels = clip.channels,
                    .bus = opts.bus,
                    .gain = opts.gain,
                    .pitch = opts.pitch,
                    .looping = opts.looping,
                    .spatial = .{ .mode = .none, .pan = opts.pan },
                },
            },
        });
        return vh;
    }

    pub fn playSfx2D(
        self: *AudioEngine,
        clip_h: mixer_mod.ClipHandle,
        pos: math.Vec2,
        opts: SpatialPlayOptions,
    ) !mixer_mod.VoiceHandle {
        const clip = self.clips.getConst(clip_h) orelse return error.InvalidHandle;
        const vh = self.mixer.allocVoiceHandle();
        _ = self.mixer.pushCommand(.{
            .play_voice = .{
                .handle = vh,
                .desc = .{
                    .clip_id = clip_h.toU64(),
                    .samples = clip.samples,
                    .frame_count = clip.frame_count,
                    .sample_rate = clip.sample_rate,
                    .channels = clip.channels,
                    .bus = opts.bus,
                    .gain = opts.gain,
                    .pitch = opts.pitch,
                    .looping = opts.looping,
                    .spatial = .{
                        .mode = .spatial_2d,
                        .position = math.Vec3.init(pos.x, pos.y, 0.0),
                        .velocity = opts.velocity,
                        .min_distance = opts.min_distance,
                        .max_distance = opts.max_distance,
                        .rolloff = opts.rolloff,
                        .attenuation = opts.attenuation,
                        .doppler_factor = opts.doppler_factor,
                    },
                },
            },
        });
        return vh;
    }

    pub fn playSfx3D(
        self: *AudioEngine,
        clip_h: mixer_mod.ClipHandle,
        pos: math.Vec3,
        opts: SpatialPlayOptions,
    ) !mixer_mod.VoiceHandle {
        const clip = self.clips.getConst(clip_h) orelse return error.InvalidHandle;
        const vh = self.mixer.allocVoiceHandle();
        _ = self.mixer.pushCommand(.{
            .play_voice = .{
                .handle = vh,
                .desc = .{
                    .clip_id = clip_h.toU64(),
                    .samples = clip.samples,
                    .frame_count = clip.frame_count,
                    .sample_rate = clip.sample_rate,
                    .channels = clip.channels,
                    .bus = opts.bus,
                    .gain = opts.gain,
                    .pitch = opts.pitch,
                    .looping = opts.looping,
                    .spatial = .{
                        .mode = .spatial_3d,
                        .position = pos,
                        .velocity = opts.velocity,
                        .min_distance = opts.min_distance,
                        .max_distance = opts.max_distance,
                        .rolloff = opts.rolloff,
                        .attenuation = opts.attenuation,
                        .doppler_factor = opts.doppler_factor,
                    },
                },
            },
        });
        return vh;
    }

    pub fn playMusicWav(
        self: *AudioEngine,
        path: []const u8,
        looping: bool,
        gain: f32,
        bus: dsp.BusId,
    ) !mixer_mod.StreamHandle {
        const src = try clip_mod.AudioStreamSource.openFile(self.gpa, self.io, path, looping);
        errdefer src.deinit();
        return self.attachStreamSource(src, gain, bus);
    }

    pub fn playMusicFromMemory(
        self: *AudioEngine,
        wav_bytes: []const u8,
        looping: bool,
        gain: f32,
        bus: dsp.BusId,
    ) !mixer_mod.StreamHandle {
        const src = try clip_mod.AudioStreamSource.fromWavBytes(self.gpa, self.io, wav_bytes, looping);
        errdefer src.deinit();
        return self.attachStreamSource(src, gain, bus);
    }

    fn attachStreamSource(
        self: *AudioEngine,
        src: *clip_mod.AudioStreamSource,
        gain: f32,
        bus: dsp.BusId,
    ) !mixer_mod.StreamHandle {
        try self.retired_streams.ensureTotalCapacity(self.gpa, self.streams.items.len + self.retired_streams.items.len + 1);
        try self.streams.ensureUnusedCapacity(self.gpa, 1);

        const sh = self.mixer.allocStreamHandle();
        src.attached = true;
        const attach_seq = self.mixer.pushCommand(.{
            .attach_stream = .{
                .handle = sh,
                .desc = .{
                    .stream_id = sh.toU64(),
                    .ring = src.ring,
                    .sample_rate = src.info.sample_rate,
                    .finished_flag = &src.finished,
                    .flush_requested = &src.flush_requested,
                    .flush_acked = &src.flush_acked,
                    .mixer_done = &src.mixer_done,
                    .bus = bus,
                    .gain = gain,
                },
            },
        }) orelse {
            src.attached = false;
            return error.CommandQueueFull;
        };

        // If the mixer stream slot wrapped past `max_streams`, retire the displaced entry safely.
        var i: usize = 0;
        while (i < self.streams.items.len) {
            if (self.streams.items[i].handle.index == sh.index) {
                const displaced = self.streams.swapRemove(i);
                self.retired_streams.appendAssumeCapacity(.{
                    .handle = displaced.handle,
                    .source = displaced.source,
                    .stop_seq = attach_seq,
                });
                continue;
            }
            i += 1;
        }

        self.streams.appendAssumeCapacity(.{ .handle = sh, .source = src });
        return sh;
    }

    pub fn stopVoice(self: *AudioEngine, vh: mixer_mod.VoiceHandle) void {
        _ = self.mixer.pushCommand(.{ .stop_voice = vh });
    }

    pub fn pauseVoice(self: *AudioEngine, vh: mixer_mod.VoiceHandle, paused: bool) void {
        _ = self.mixer.pushCommand(.{ .pause_voice = .{ .handle = vh, .paused = paused } });
    }

    pub fn setVoiceGain(self: *AudioEngine, vh: mixer_mod.VoiceHandle, gain: f32) void {
        _ = self.mixer.pushCommand(.{ .set_voice_gain = .{ .handle = vh, .gain = gain } });
    }

    pub fn setVoicePitch(self: *AudioEngine, vh: mixer_mod.VoiceHandle, pitch: f32) void {
        _ = self.mixer.pushCommand(.{ .set_voice_pitch = .{ .handle = vh, .pitch = pitch } });
    }

    pub fn setVoiceSpatial2D(self: *AudioEngine, vh: mixer_mod.VoiceHandle, pos: math.Vec2, vel: math.Vec2) void {
        _ = self.mixer.pushCommand(.{
            .set_voice_spatial_pose = .{
                .handle = vh,
                .mode = .spatial_2d,
                .position = math.Vec3.init(pos.x, pos.y, 0.0),
                .velocity = math.Vec3.init(vel.x, vel.y, 0.0),
            },
        });
    }

    pub fn setVoiceSpatial3D(self: *AudioEngine, vh: mixer_mod.VoiceHandle, source: spatial.SpatialSource) void {
        _ = self.mixer.pushCommand(.{
            .set_voice_spatial = .{
                .handle = vh,
                .source = source,
            },
        });
    }

    pub fn stopStream(self: *AudioEngine, sh: mixer_mod.StreamHandle) void {
        const stop_seq = self.mixer.pushCommand(.{ .stop_stream = sh });
        for (self.streams.items, 0..) |entry, i| {
            if (entry.handle.eql(sh)) {
                const removed = self.streams.swapRemove(i);
                self.retired_streams.appendAssumeCapacity(.{
                    .handle = removed.handle,
                    .source = removed.source,
                    .stop_seq = stop_seq,
                });
                return;
            }
        }
    }

    pub fn seekStream(self: *AudioEngine, sh: mixer_mod.StreamHandle, frame: usize) void {
        for (self.streams.items) |entry| {
            if (entry.handle.eql(sh)) {
                if (entry.source.mixer_done.load(.acquire)) return;
                entry.source.seekFrame(frame);
                _ = self.mixer.pushCommand(.{ .flush_stream = sh });
                return;
            }
        }
    }

    pub fn pauseStream(self: *AudioEngine, sh: mixer_mod.StreamHandle, paused: bool) void {
        _ = self.mixer.pushCommand(.{ .pause_stream = .{ .handle = sh, .paused = paused } });
    }

    pub fn setStreamGain(self: *AudioEngine, sh: mixer_mod.StreamHandle, gain: f32) void {
        _ = self.mixer.pushCommand(.{ .set_stream_gain = .{ .handle = sh, .gain = gain } });
    }

    pub fn setListener2D(self: *AudioEngine, pos: math.Vec2, vel: math.Vec2, rotation_rad: f32) void {
        _ = self.mixer.pushCommand(.{ .set_listener = spatial.ListenerState.from2D(pos, vel, rotation_rad) });
    }

    pub fn setListener3D(self: *AudioEngine, listener: spatial.ListenerState) void {
        _ = self.mixer.pushCommand(.{ .set_listener = listener });
    }

    pub fn setBusParams(self: *AudioEngine, bus: dsp.BusId, params: dsp.BusParams) void {
        var sanitized = params;
        sanitized.gain = if (std.math.isFinite(sanitized.gain)) @max(sanitized.gain, 0.0) else 0.0;
        sanitized.limiter_threshold = if (std.math.isFinite(sanitized.limiter_threshold))
            std.math.clamp(sanitized.limiter_threshold, 0.05, 1.0)
        else
            0.95;
        self.bus_params[@intFromEnum(bus)] = sanitized;
        _ = self.mixer.pushCommand(.{ .set_bus_params = .{ .bus = bus, .params = sanitized } });
    }

    pub fn setBusGain(self: *AudioEngine, bus: dsp.BusId, gain: f32) void {
        var p = self.bus_params[@intFromEnum(bus)];
        p.gain = if (std.math.isFinite(gain)) @max(gain, 0.0) else 0.0;
        self.setBusParams(bus, p);
    }

    pub fn setBusMute(self: *AudioEngine, bus: dsp.BusId, mute: bool) void {
        var p = self.bus_params[@intFromEnum(bus)];
        p.mute = mute;
        self.setBusParams(bus, p);
    }

    pub fn setBusFilter(self: *AudioEngine, bus: dsp.BusId, kind: dsp.FilterKind, cutoff_hz: f32, q: f32) void {
        var p = self.bus_params[@intFromEnum(bus)];
        p.filter_kind = kind;
        p.filter_cutoff_hz = cutoff_hz;
        p.filter_q = q;
        self.setBusParams(bus, p);
    }

    pub fn setBusDelay(self: *AudioEngine, bus: dsp.BusId, enabled: bool, delay_ms: f32, feedback: f32, wet_mix: f32) void {
        var p = self.bus_params[@intFromEnum(bus)];
        p.delay_enabled = enabled;
        p.delay_ms = delay_ms;
        p.delay_feedback = feedback;
        p.delay_wet = wet_mix;
        self.setBusParams(bus, p);
    }

    pub fn setMasterGain(self: *AudioEngine, gain: f32) void {
        self.setBusGain(.master, gain);
    }

    pub fn stats(self: *const AudioEngine) mixer_mod.MixerTelemetry {
        return self.mixer.telemetry();
    }
};
