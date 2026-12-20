//! `gamique_audio` — Lock-free DSP mixer over `SDL_AudioStream` with
//! streaming WAV music, SFX voices, bus effects, and 2D/3D spatialization.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");

pub const ring_buffer = @import("ring_buffer.zig");
pub const clip = @import("clip.zig");
pub const codecs = @import("codecs.zig");
pub const spatial = @import("spatial.zig");
pub const dsp = @import("dsp.zig");
pub const mixer = @import("mixer.zig");
pub const backend_null = @import("backend_null.zig");
pub const backend_sdl3 = @import("backend_sdl3.zig");
pub const engine = @import("engine.zig");

pub const AudioClip = clip.AudioClip;
pub const AudioStreamSource = clip.AudioStreamSource;
pub const decodeAudio = codecs.decodeAudio;
pub const decodeFlac = codecs.decodeFlac;
pub const encodeFlacVerbatim16 = codecs.encodeFlacVerbatim16;
pub const decodeOggVorbis = codecs.decodeOggVorbis;
pub const buildTestOggVorbis = codecs.buildTestOggVorbis;
pub const AttenuationModel = spatial.AttenuationModel;
pub const SpatialMode = spatial.SpatialMode;
pub const ListenerState = spatial.ListenerState;
pub const SpatialSource = spatial.SpatialSource;
pub const BusId = dsp.BusId;
pub const FilterKind = dsp.FilterKind;
pub const BusParams = dsp.BusParams;
pub const VoiceHandle = mixer.VoiceHandle;
pub const ClipHandle = mixer.ClipHandle;
pub const StreamHandle = mixer.StreamHandle;
pub const Mixer = mixer.Mixer;
pub const MixerTelemetry = mixer.MixerTelemetry;
pub const AudioConfig = engine.AudioConfig;
pub const SfxPlayOptions = engine.SfxPlayOptions;
pub const SpatialPlayOptions = engine.SpatialPlayOptions;
pub const AudioEngine = engine.AudioEngine;

test {
    _ = ring_buffer;
    _ = clip;
    _ = codecs;
    _ = spatial;
    _ = dsp;
    _ = mixer;
    _ = engine;
}

test "AudioEngine renders 2D/3D spatial SFX, streaming music, and bus muting lock-free" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{
        .sample_rate = 48_000,
        .master_gain = 1.0,
    });
    defer audio.deinit();

    const tone = try clip.generateSine(std.testing.allocator, 440.0, 0.25, 48_000, 0.5);
    const clip_h = try audio.registerClip(tone);

    // 1. Play SFX panned hard right in 3D space
    const vh = try audio.playSfx3D(clip_h, math.Vec3.init(5.0, 0.0, 0.0), .{
        .bus = .sfx,
        .min_distance = 1.0,
        .max_distance = 20.0,
    });

    var out: [512 * 2]f32 = undefined;
    audio.renderFrames(&out);

    var rms_l: f32 = 0.0;
    var rms_r: f32 = 0.0;
    for (0..512) |i| {
        rms_l += out[i * 2] * out[i * 2];
        rms_r += out[i * 2 + 1] * out[i * 2 + 1];
    }
    try std.testing.expect(rms_r > 0.001);
    try std.testing.expect(rms_l < 1e-6);

    // 2. Mute SFX bus -> silence
    audio.setBusMute(.sfx, true);
    audio.renderFrames(&out);
    var muted_energy: f32 = 0.0;
    for (out) |s| muted_energy += s * s;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), muted_energy, 1e-6);
    audio.stopVoice(vh);

    // 3. Streaming music WAV playback
    var music_clip = try clip.generateSine(std.testing.allocator, 220.0, 0.1, 48_000, 0.4);
    defer music_clip.deinit(std.testing.allocator);
    const wav_bytes = try clip.encodeWavPcm16(std.testing.allocator, music_clip.samples, music_clip.sample_rate, 1);
    defer std.testing.allocator.free(wav_bytes);

    const sh = try audio.playMusicFromMemory(wav_bytes, true, 0.8, .music);
    audio.renderFrames(&out);
    var music_energy: f32 = 0.0;
    for (out) |s| music_energy += s * s;
    try std.testing.expect(music_energy > 0.01);
    audio.stopStream(sh);

    // 4. Destroy clip safely via epoch retirement
    audio.destroyClip(clip_h);
    audio.renderFrames(&out);
    try std.testing.expectEqual(@as(u64, 0), audio.stats().command_drops);
}

test "AudioEngine defers retired clip reclamation when command queue is saturated" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{
        .sample_rate = 48_000,
        .master_gain = 1.0,
    });
    defer audio.deinit();

    const tone = try clip.generateSine(std.testing.allocator, 440.0, 0.25, 48_000, 0.5);
    const clip_h = try audio.registerClip(tone);
    _ = try audio.playSfx(clip_h, .{ .looping = true });

    // Saturate the 512-entry SPSC command ring so stop_clip_voices is dropped.
    var filled: usize = 0;
    while (filled < 1024) : (filled += 1) {
        if (audio.mixer.pushCommand(.{ .set_listener = .{} }) == null) break;
    }
    try std.testing.expect(audio.stats().command_drops >= 1);

    audio.destroyClip(clip_h);
    try std.testing.expectEqual(@as(usize, 1), audio.retired_clips.items.len);
    try std.testing.expect(audio.retired_clips.items[0].stop_seq == null);

    // Calling update() while queue is still full must keep clip alive (not freed).
    audio.update();
    try std.testing.expectEqual(@as(usize, 1), audio.retired_clips.items.len);
    try std.testing.expect(audio.retired_clips.items[0].stop_seq == null);

    // First renderFrames drains the saturated queue while clip samples are still valid,
    // then update() enqueues the deferred stop_clip_voices command.
    var out: [256 * 2]f32 = undefined;
    audio.renderFrames(&out);
    try std.testing.expectEqual(@as(usize, 1), audio.retired_clips.items.len);
    try std.testing.expect(audio.retired_clips.items[0].stop_seq != null);

    // Second renderFrames processes stop_clip_voices and safely reclaims the clip.
    audio.renderFrames(&out);
    try std.testing.expectEqual(@as(usize, 0), audio.retired_clips.items.len);
    try std.testing.expectEqual(@as(u32, 0), audio.stats().active_voices);
}

test "AudioEngine.destroyClip allocates zero memory so OOM cannot trigger immediate free" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        var audio = try AudioEngine.init(tracker.allocator(), std.testing.io, .{
            .sample_rate = 48_000,
        });
        defer audio.deinit();

        const tone = try clip.generateSine(tracker.allocator(), 440.0, 0.1, 48_000, 0.4);
        const clip_h = try audio.registerClip(tone);
        _ = try audio.playSfx(clip_h, .{ .looping = true });

        const allocs_before = tracker.snapshot().total_allocations;
        audio.destroyClip(clip_h);
        try std.testing.expectEqual(allocs_before, tracker.snapshot().total_allocations);
        try std.testing.expectEqual(@as(usize, 1), audio.retired_clips.items.len);

        var out: [128 * 2]f32 = undefined;
        audio.renderFrames(&out);
        try std.testing.expectEqual(@as(usize, 0), audio.retired_clips.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "AudioEngine.seekStream flushes old buffered samples and seeks cleanly" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{
        .sample_rate = 48_000,
        .master_gain = 1.0,
    });
    defer audio.deinit();

    // First half (2400 frames = 50 ms) is silence; second half (2400 frames) is 440 Hz tone.
    const total_frames: usize = 4800;
    const samples = try std.testing.allocator.alloc(f32, total_frames);
    defer std.testing.allocator.free(samples);
    for (samples, 0..) |*s, i| {
        if (i < 2400) {
            s.* = 0.0;
        } else {
            const t = @as(f32, @floatFromInt(i - 2400)) / 48_000.0;
            s.* = 0.6 * @sin(2.0 * std.math.pi * 440.0 * t);
        }
    }

    const wav_bytes = try clip.encodeWavPcm16(std.testing.allocator, samples, 48_000, 1);
    defer std.testing.allocator.free(wav_bytes);

    const sh = try audio.playMusicFromMemory(wav_bytes, false, 1.0, .music);

    // Initial render plays from the silent half.
    var out: [512 * 2]f32 = undefined;
    audio.renderFrames(&out);
    var silent_energy: f32 = 0.0;
    for (out) |v| silent_energy += v * v;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), silent_energy, 1e-6);

    // Seek directly into the tone half -> flush on mixer thread, refill on update, then tone plays.
    audio.seekStream(sh, 2400);
    audio.renderFrames(&out); // processes flush_stream + update() refills from frame 2400
    audio.renderFrames(&out); // mixes newly refilled tone
    var tone_energy: f32 = 0.0;
    for (out) |v| tone_energy += v * v;
    try std.testing.expect(tone_energy > 0.1);

    // Seek back to silent half -> flushes tone and returns to silence.
    audio.seekStream(sh, 0);
    audio.renderFrames(&out);
    audio.renderFrames(&out);
    var back_to_silence: f32 = 0.0;
    for (out) |v| back_to_silence += v * v;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), back_to_silence, 1e-6);

    audio.stopStream(sh);
}

test "AudioEngine.seekStream and concurrent mixer.mixBlock are race-free" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{
        .sample_rate = 48_000,
        .master_gain = 1.0,
    });
    defer audio.deinit();

    var music_clip = try clip.generateSine(std.testing.allocator, 330.0, 0.5, 48_000, 0.5);
    defer music_clip.deinit(std.testing.allocator);
    const wav_bytes = try clip.encodeWavPcm16(std.testing.allocator, music_clip.samples, music_clip.sample_rate, 1);
    defer std.testing.allocator.free(wav_bytes);

    const sh = try audio.playMusicFromMemory(wav_bytes, true, 0.7, .music);

    var stop_audio = std.atomic.Value(bool).init(false);
    const consumer = try core.compat.Thread.spawn(.{}, struct {
        fn run(m: *Mixer, stop_flag: *const std.atomic.Value(bool)) void {
            var buf: [256 * 2]f32 = undefined;
            while (!stop_flag.load(.acquire)) {
                m.mixBlock(&buf);
            }
        }
    }.run, .{ audio.mixer, &stop_audio });

    for (0..300) |i| {
        audio.seekStream(sh, (i * 97) % music_clip.frame_count);
        audio.update();
        core.compat.sleepNs(std.testing.io, 100_000);
    }

    stop_audio.store(true, .release);
    consumer.join();

    const stream_ring = audio.streams.items[0].source.ring;
    try std.testing.expect(stream_ring.availableRead() <= clip.StreamRing.capacity);
    try std.testing.expect(stream_ring.availableWrite() <= clip.StreamRing.capacity);
    audio.stopStream(sh);
}

test "AudioEngine.stopStream and finished streams reclaim memory and close OS file handles" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const wav_path = ".zig-cache/test_stop_stream_fd.wav";

    var tone = try clip.generateSine(std.testing.allocator, 440.0, 0.25, 48_000, 0.5);
    defer tone.deinit(std.testing.allocator);
    const wav_bytes = try clip.encodeWavPcm16(std.testing.allocator, tone.samples, tone.sample_rate, 1);
    defer std.testing.allocator.free(wav_bytes);
    try core.compat.writeFileAll(io, wav_path, wav_bytes);
    defer std.Io.Dir.cwd().deleteFile(io, wav_path) catch {};

    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        var audio = try AudioEngine.init(tracker.allocator(), io, .{ .sample_rate = 48_000 });
        defer audio.deinit();

        const base_live = tracker.snapshot().live_bytes;
        const sh = try audio.playMusicWav(wav_path, true, 0.8, .music);
        try std.testing.expectEqual(@as(usize, 1), audio.streams.items.len);
        try std.testing.expect(tracker.snapshot().live_bytes > base_live + 100_000);

        var out: [256 * 2]f32 = undefined;
        audio.renderFrames(&out);
        audio.stopStream(sh);
        try std.testing.expectEqual(@as(usize, 0), audio.streams.items.len);
        try std.testing.expectEqual(@as(usize, 1), audio.retired_streams.items.len);

        // renderFrames processes stop_stream and frees the AudioStreamSource + closes file FD.
        audio.renderFrames(&out);
        try std.testing.expectEqual(@as(usize, 0), audio.retired_streams.items.len);
        try std.testing.expect(tracker.snapshot().live_bytes < base_live + 1024);
        const warmed_live = tracker.snapshot().live_bytes;

        // Deleting the file here proves the OS file descriptor was closed before engine shutdown.
        try std.Io.Dir.cwd().deleteFile(io, wav_path);

        // Non-looping stream reaching EOF is reaped automatically without calling stopStream.
        var short_tone = try clip.generateSine(std.testing.allocator, 330.0, 0.03, 48_000, 0.5);
        defer short_tone.deinit(std.testing.allocator);
        const short_wav = try clip.encodeWavPcm16(std.testing.allocator, short_tone.samples, short_tone.sample_rate, 1);
        defer std.testing.allocator.free(short_wav);

        _ = try audio.playMusicFromMemory(short_wav, false, 0.8, .music);
        try std.testing.expectEqual(@as(usize, 1), audio.streams.items.len);
        for (0..8) |_| {
            audio.renderFrames(&out);
        }
        try std.testing.expectEqual(@as(usize, 0), audio.streams.items.len);
        try std.testing.expectEqual(@as(usize, 0), audio.retired_streams.items.len);
        try std.testing.expectEqual(warmed_live, tracker.snapshot().live_bytes);

        // Saturated command queue defers stopStream reclamation safely.
        const sh2 = try audio.playMusicFromMemory(wav_bytes, true, 0.8, .music);
        while (audio.mixer.pushCommand(.{ .set_listener = .{} }) != null) {}
        audio.stopStream(sh2);
        try std.testing.expectEqual(@as(usize, 1), audio.retired_streams.items.len);
        try std.testing.expect(audio.retired_streams.items[0].stop_seq == null);
        audio.update();
        try std.testing.expectEqual(@as(usize, 1), audio.retired_streams.items.len);

        audio.renderFrames(&out); // drains queue -> update retries stop_stream
        try std.testing.expect(audio.retired_streams.items[0].stop_seq != null);
        audio.renderFrames(&out); // processes stop_stream -> reclaims source
        try std.testing.expectEqual(@as(usize, 0), audio.retired_streams.items.len);
        try std.testing.expectEqual(warmed_live, tracker.snapshot().live_bytes);

        // Wrapping past max_streams retires displaced stream entries cleanly.
        for (0..mixer.max_streams + 2) |_| {
            _ = try audio.playMusicFromMemory(wav_bytes, true, 0.5, .music);
        }
        try std.testing.expect(audio.streams.items.len <= mixer.max_streams);
        audio.renderFrames(&out);
        try std.testing.expectEqual(@as(usize, 0), audio.retired_streams.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "AudioEngine & Mixer clamp invalid pitch/gain, validate clips, and emit silence on stream underrun" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{ .sample_rate = 48_000 });
    defer audio.deinit();

    // 1. registerClip rejects malformed clips.
    var bad_samples = [_]f32{ 0.1, 0.2 };
    try std.testing.expectError(error.InvalidClip, audio.registerClip(.{
        .samples = &bad_samples,
        .sample_rate = 48_000,
        .channels = 0,
        .frame_count = 1,
    }));
    try std.testing.expectError(error.InvalidClip, audio.registerClip(.{
        .samples = &bad_samples,
        .sample_rate = 0,
        .channels = 1,
        .frame_count = 1,
    }));
    try std.testing.expectError(error.InvalidClip, audio.registerClip(.{
        .samples = &bad_samples,
        .sample_rate = 48_000,
        .channels = 2,
        .frame_count = 4, // needs 8 samples, only 2 provided
    }));

    // 2. Negative, zero, and NaN pitch/gain on playSfx clamp safely without panicking or stalling.
    const tone = try clip.generateSine(std.testing.allocator, 440.0, 0.01, 48_000, 0.5);
    const ch = try audio.registerClip(tone);
    _ = try audio.playSfx(ch, .{ .pitch = -2.0, .gain = -1.0 });
    _ = try audio.playSfx(ch, .{ .pitch = 0.0, .gain = std.math.nan(f32) });
    _ = try audio.playSfx(ch, .{ .pitch = std.math.nan(f32), .gain = 0.5 });

    var out: [512 * 2]f32 = undefined;
    // 480 frames @ min clamped pitch 0.05 takes 9600 frames (~19 blocks of 512) to finish.
    for (0..24) |_| {
        audio.renderFrames(&out);
        for (out) |s| try std.testing.expect(std.math.isFinite(s));
    }
    try std.testing.expectEqual(@as(u32, 0), audio.stats().active_voices);

    // 3. Stream underrun with phase_inc > 1.0 emits pure silence (0.0), resets phase, and recovers.
    var m = try Mixer.init(std.testing.allocator, 48_000);
    defer m.deinit();

    var ring = clip.StreamRing.init();
    const initial_frames = [_]f32{ 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5 }; // 4 stereo frames
    try std.testing.expectEqual(@as(usize, initial_frames.len), ring.pushSlice(&initial_frames));

    var finished = std.atomic.Value(bool).init(false);
    const sh = m.allocStreamHandle();
    _ = m.pushCommand(.{
        .attach_stream = .{
            .handle = sh,
            .desc = .{
                .stream_id = sh.toU64(),
                .ring = &ring,
                .sample_rate = 96_000, // 2x output rate -> phase_inc = 4.0 with pitch 2.0
                .finished_flag = &finished,
                .gain = 1.0,
                .pitch = 2.0,
            },
        },
    });

    var block: [64 * 2]f32 = undefined;
    m.mixBlock(&block);
    try std.testing.expect(m.telemetry().stream_underruns >= 1);
    try std.testing.expectEqual(@as(f64, 0.0), m.streams[sh.index].phase);
    // Subsequent block during continued underrun must output exact 0.0 silence (no DC / extrapolation).
    m.mixBlock(&block);
    for (block) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }

    // Refilling the ring resumes clean audio playback.
    var refill_frames: [64]f32 = undefined;
    for (0..32) |fi| {
        refill_frames[fi * 2] = 0.25;
        refill_frames[fi * 2 + 1] = -0.25;
    }
    try std.testing.expectEqual(@as(usize, refill_frames.len), ring.pushSlice(&refill_frames));
    m.mixBlock(&block);
    var energy: f32 = 0.0;
    for (block) |s| energy += s * s;
    try std.testing.expect(energy > 0.01);
}

test "AudioEngine.setVoiceSpatial2D preserves attenuation config and Mixer.init cleans up on OOM" {
    // 1. setVoiceSpatial2D updates position/velocity without wiping min_distance/max_distance/rolloff/attenuation/doppler
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{ .sample_rate = 48_000 });
    defer audio.deinit();

    const tone = try clip.generateSine(std.testing.allocator, 440.0, 0.25, 48_000, 0.5);
    const ch = try audio.registerClip(tone);
    const vh = try audio.playSfx2D(ch, math.Vec2.init(2.0, 0.0), .{
        .min_distance = 3.0,
        .max_distance = 120.0,
        .rolloff = 2.5,
        .attenuation = .exponential,
        .doppler_factor = 0.75,
        .looping = true,
    });
    audio.setVoiceSpatial2D(vh, math.Vec2.init(6.0, 4.0), math.Vec2.init(1.0, -2.0));

    var out: [128 * 2]f32 = undefined;
    audio.renderFrames(&out);

    const slot = audio.mixer.voices[vh.index];
    try std.testing.expect(slot.active);
    try std.testing.expectEqual(SpatialMode.spatial_2d, slot.spatial_source.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), slot.spatial_source.position.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), slot.spatial_source.position.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), slot.spatial_source.velocity.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), slot.spatial_source.velocity.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), slot.spatial_source.min_distance, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), slot.spatial_source.max_distance, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), slot.spatial_source.rolloff, 1e-6);
    try std.testing.expectEqual(AttenuationModel.exponential, slot.spatial_source.attenuation);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), slot.spatial_source.doppler_factor, 1e-6);

    // 2. Exhaustive OOM injection across Mixer.init leaks zero bytes.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var step: usize = 0;
    var saw_oom = false;
    while (true) : (step += 1) {
        failing.fail_index = failing.alloc_index + step;
        if (Mixer.init(failing.allocator(), 48_000)) |m| {
            failing.fail_index = std.math.maxInt(usize);
            m.deinit();
            break;
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}

test "AudioEngine.init passes clamped mixer sample rate to audio backend" {
    var audio = try AudioEngine.init(std.testing.allocator, std.testing.io, .{ .sample_rate = 1000 });
    defer audio.deinit();

    try std.testing.expectEqual(@as(u32, 8000), audio.mixer.output_sample_rate);
    try std.testing.expectEqual(@as(u32, 8000), audio.backend.sample_rate);
}

test "FLAC and Ogg Vorbis decoders decode valid streams and auto-detect via decodeAudio" {
    const gpa = std.testing.allocator;

    // 1. FLAC round-trip (VERBATIM 16-bit stereo sine wave)
    var src_tone = try clip.generateSine(gpa, 440.0, 0.02, 48_000, 0.5);
    defer src_tone.deinit(gpa);
    const flac_bytes = try encodeFlacVerbatim16(gpa, src_tone.samples, src_tone.sample_rate, 1);
    defer gpa.free(flac_bytes);

    var decoded_flac = try decodeAudio(gpa, flac_bytes);
    defer decoded_flac.deinit(gpa);
    try std.testing.expectEqual(src_tone.sample_rate, decoded_flac.sample_rate);
    try std.testing.expectEqual(src_tone.frame_count, decoded_flac.frame_count);
    for (src_tone.samples, decoded_flac.samples) |a, b| {
        try std.testing.expectApproxEqAbs(a, b, 0.001);
    }

    // Tampered FLAC CRC-16 must fail
    var bad_flac = try gpa.dupe(u8, flac_bytes);
    defer gpa.free(bad_flac);
    bad_flac[bad_flac.len - 1] ^= 0xFF;
    try std.testing.expectError(error.CorruptFlacChecksum, decodeFlac(gpa, bad_flac));

    // 2. Ogg Vorbis I synthetic stream decode + overlap-add synthesis
    const ogg_bytes = try buildTestOggVorbis(gpa, 44_100, 1, 4);
    defer gpa.free(ogg_bytes);
    var decoded_ogg = try decodeAudio(gpa, ogg_bytes);
    defer decoded_ogg.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 44_100), decoded_ogg.sample_rate);
    try std.testing.expectEqual(@as(u8, 1), decoded_ogg.channels);
    try std.testing.expect(decoded_ogg.frame_count >= 96);

    // 3. AudioEngine.loadClipFromMemory accepts FLAC directly
    var audio = try AudioEngine.init(gpa, std.testing.io, .{ .sample_rate = 48_000 });
    defer audio.deinit();
    const ch = try audio.loadClipFromMemory(flac_bytes);
    _ = try audio.playSfx(ch, .{});
    var mix_out: [128 * 2]f32 = undefined;
    audio.renderFrames(&mix_out);
}
