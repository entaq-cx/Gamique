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

test "FLAC decoder/encoder handle wasted_bits, overflow, 32-bit stereo, shrunk block_size, >127 frames, and NaN/Inf" {
    const gpa = std.testing.allocator;

    const crc8 = struct {
        fn calc(bytes: []const u8) u8 {
            var crc: u8 = 0;
            for (bytes) |b| {
                crc ^= b;
                for (0..8) |_| crc = if ((crc & 0x80) != 0) (crc << 1) ^ 0x07 else crc << 1;
            }
            return crc;
        }
    }.calc;

    const crc16 = struct {
        fn calc(bytes: []const u8) u16 {
            var crc: u16 = 0;
            for (bytes) |b| {
                crc ^= @as(u16, b) << 8;
                for (0..8) |_| crc = if ((crc & 0x8000) != 0) (crc << 1) ^ 0x8005 else crc << 1;
            }
            return crc;
        }
    }.calc;

    const BitWriterMsb = struct {
        list: std.ArrayList(u8) = .empty,
        buf: u64 = 0,
        bits: u6 = 0,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.list.deinit(alloc);
        }

        fn writeBits(self: *@This(), alloc: std.mem.Allocator, val: u64, count: u6) !void {
            var i: u6 = count;
            while (i > 0) {
                i -= 1;
                const bit: u64 = (val >> @intCast(i)) & 1;
                self.buf = (self.buf << 1) | bit;
                self.bits += 1;
                if (self.bits == 8) {
                    try self.list.append(alloc, @intCast(self.buf & 0xFF));
                    self.buf = 0;
                    self.bits = 0;
                }
            }
        }

        fn alignByte(self: *@This(), alloc: std.mem.Allocator) !void {
            if (self.bits > 0) {
                const shift: u3 = @intCast(8 - self.bits);
                try self.list.append(alloc, @intCast((self.buf << shift) & 0xFF));
                self.buf = 0;
                self.bits = 0;
            }
        }
    };

    const appendStreamInfo = struct {
        fn push(out: *std.ArrayList(u8), alloc: std.mem.Allocator, sr: u32, ch: u8, bps: u8, total: u64) !void {
            try out.appendSlice(alloc, "fLaC");
            try out.appendSlice(alloc, &.{ 0x80, 0x00, 0x00, 34 });
            var si: [34]u8 = @splat(0);
            si[10] = @intCast((sr >> 12) & 0xFF);
            si[11] = @intCast((sr >> 4) & 0xFF);
            si[12] = @intCast(((sr & 0x0F) << 4) | (@as(u32, ch - 1) << 1) | ((@as(u32, bps - 1) >> 4) & 1));
            si[13] = @intCast((((bps - 1) & 0x0F) << 4) | @as(u32, @intCast((total >> 32) & 0x0F)));
            std.mem.writeInt(u32, si[14..18], @intCast(total & 0xFFFFFFFF), .big);
            try out.appendSlice(alloc, &si);
        }
    }.push;

    // 1. Corrupt FLAC with wasted_bits >= 64 -> error.InvalidFlacStream (no @intCast panic)
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try appendStreamInfo(&out, gpa, 48_000, 1, 16, 4);
        const f_start = out.items.len;
        // sync=0xFFF8, bs_code=7 (16-bit), sr_code=0, ch_assign=0 (1ch), bps=0, frame=0, bs-1=3
        try out.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x00, 0x00, 0x00, 0x03 });
        try out.append(gpa, crc8(out.items[f_start..]));
        // Subframe: 0 pad | type=0 (CONSTANT) | wasted_flag=1 | 70 zeros + 1 stop bit
        try out.append(gpa, 0x01); // 0_000000_1
        try out.appendNTimes(gpa, 0x00, 9); // 72 zeros
        try out.append(gpa, 0x80); // stop bit + pad
        try std.testing.expectError(error.InvalidFlacStream, decodeFlac(gpa, out.items));
    }

    // 2. Corrupt FLAC with FIXED order 2 prediction overflow -> error.InvalidFlacStream
    {
        var bw: BitWriterMsb = .{};
        defer bw.deinit(gpa);
        try appendStreamInfo(&bw.list, gpa, 48_000, 1, 8, 4);
        const f_start = bw.list.items.len;
        try bw.list.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x00, 0x00, 0x00, 0x03 });
        try bw.list.append(gpa, crc8(bw.list.items[f_start..]));
        // Subframe: 0 pad | type=10 (FIXED order 2) | wasted=0
        try bw.writeBits(gpa, 0, 1);
        try bw.writeBits(gpa, 10, 6);
        try bw.writeBits(gpa, 0, 1);
        // Warmup samples: -128, +127 (8-bit signed) -> pred = 2*127 - (-128) = 382 (overflows 8-bit)
        try bw.writeBits(gpa, 0x80, 8);
        try bw.writeBits(gpa, 0x7F, 8);
        // RICE method 0, part_order 0 (part_size=4, count=2), rice_param=0, residuals=0, 0
        try bw.writeBits(gpa, 0, 2);
        try bw.writeBits(gpa, 0, 4);
        try bw.writeBits(gpa, 0, 4);
        try bw.writeBits(gpa, 1, 1);
        try bw.writeBits(gpa, 1, 1);
        try bw.alignByte(gpa);
        try std.testing.expectError(error.InvalidFlacStream, decodeFlac(gpa, bw.list.items));
    }

    // 3. Valid 32-bit stereo left-side frame (33-bit side channel) decodes cleanly
    {
        var bw: BitWriterMsb = .{};
        defer bw.deinit(gpa);
        try appendStreamInfo(&bw.list, gpa, 48_000, 2, 32, 2);
        const f_start = bw.list.items.len;
        // ch_assign = 8 (left/side), bps_code = 0 (32-bit)
        try bw.list.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x80, 0x00, 0x00, 0x01 });
        try bw.list.append(gpa, crc8(bw.list.items[f_start..]));
        // Subframe 0 (left, 32-bit CONSTANT): +0x40000000 (0.5)
        try bw.writeBits(gpa, 0, 8);
        try bw.writeBits(gpa, 0x4000_0000, 32);
        // Subframe 1 (side = L - R, 33-bit CONSTANT): +0x60000000 (so R = L - side = -0x20000000 = -0.25)
        try bw.writeBits(gpa, 0, 8);
        try bw.writeBits(gpa, 0x6000_0000, 33);
        try bw.alignByte(gpa);
        const c16 = crc16(bw.list.items[f_start..]);
        try bw.list.appendSlice(gpa, &.{ @intCast(c16 >> 8), @intCast(c16 & 0xFF) });

        var decoded = try decodeFlac(gpa, bw.list.items);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), decoded.frame_count);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), decoded.samples[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, -0.25), decoded.samples[1], 1e-5);
    }

    // 4. Shrunk block_size with part_size < predictor_order -> error.InvalidFlacStream
    {
        var bw: BitWriterMsb = .{};
        defer bw.deinit(gpa);
        try appendStreamInfo(&bw.list, gpa, 48_000, 1, 8, 6);
        // Frame 0: block_size = 4, CONSTANT 0
        {
            const fs = bw.list.items.len;
            try bw.list.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x00, 0x00, 0x00, 0x03 });
            try bw.list.append(gpa, crc8(bw.list.items[fs..]));
            try bw.writeBits(gpa, 0, 8);
            try bw.writeBits(gpa, 0, 8);
            try bw.alignByte(gpa);
            const c16 = crc16(bw.list.items[fs..]);
            try bw.list.appendSlice(gpa, &.{ @intCast(c16 >> 8), @intCast(c16 & 0xFF) });
        }
        // Frame 1: block_size = 2, FIXED order 2, part_order = 1 (num_parts=2, part_size=1 < order=2!)
        {
            const fs = bw.list.items.len;
            try bw.list.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x00, 0x01, 0x00, 0x01 });
            try bw.list.append(gpa, crc8(bw.list.items[fs..]));
            try bw.writeBits(gpa, 0, 1);
            try bw.writeBits(gpa, 10, 6); // FIXED order 2
            try bw.writeBits(gpa, 0, 1);
            try bw.writeBits(gpa, 0, 8);
            try bw.writeBits(gpa, 0, 8);
            try bw.writeBits(gpa, 0, 2); // RICE
            try bw.writeBits(gpa, 1, 4); // part_order = 1 -> part_size = 1 < 2
            try bw.alignByte(gpa);
        }
        try std.testing.expectError(error.InvalidFlacStream, decodeFlac(gpa, bw.list.items));
    }

    // 5. encodeFlacVerbatim16 with >127 frames (34,000 samples) & NaN/Inf round-trips cleanly
    {
        const n: usize = 34_000;
        const samples = try gpa.alloc(f32, n);
        defer gpa.free(samples);
        for (samples, 0..) |*s, i| {
            if (i == 100) {
                s.* = std.math.nan(f32);
            } else if (i == 101) {
                s.* = std.math.inf(f32);
            } else if (i == 102) {
                s.* = -std.math.inf(f32);
            } else {
                s.* = 0.25 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
            }
        }
        const encoded = try encodeFlacVerbatim16(gpa, samples, 48_000, 1);
        defer gpa.free(encoded);
        var decoded = try decodeFlac(gpa, encoded);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(n, decoded.frame_count);
        try std.testing.expectEqual(@as(f32, 0.0), decoded.samples[100]);
        try std.testing.expectEqual(@as(f32, 0.0), decoded.samples[101]);
        try std.testing.expectEqual(@as(f32, 0.0), decoded.samples[102]);
        try std.testing.expectApproxEqAbs(samples[33_900], decoded.samples[33_900], 0.001);
    }
}

test "Ogg Vorbis setup parser handles coupling_steps=256 and rejects overflow/infinite-loop headers" {
    const gpa = std.testing.allocator;

    const oggCrc = struct {
        fn calc(bytes: []const u8) u32 {
            var crc: u32 = 0;
            for (bytes) |b| {
                crc ^= @as(u32, b) << 24;
                for (0..8) |_| crc = if ((crc & 0x8000_0000) != 0) (crc << 1) ^ 0x04C11DB7 else crc << 1;
            }
            return crc;
        }
    }.calc;

    const appendPage = struct {
        fn push(list: *std.ArrayList(u8), alloc: std.mem.Allocator, p_seq: *u32, header_type: u8, payload: []const u8) !void {
            const p_start = list.items.len;
            try list.appendSlice(alloc, "OggS");
            try list.append(alloc, 0);
            try list.append(alloc, header_type);
            var gran: [8]u8 = @splat(0);
            try list.appendSlice(alloc, &gran);
            var ser: [4]u8 = undefined;
            std.mem.writeInt(u32, &ser, 0x11223344, .little);
            try list.appendSlice(alloc, &ser);
            var seq_b: [4]u8 = undefined;
            std.mem.writeInt(u32, &seq_b, p_seq.*, .little);
            p_seq.* += 1;
            try list.appendSlice(alloc, &seq_b);
            try list.appendSlice(alloc, &.{ 0, 0, 0, 0 });
            var rem = payload.len;
            var segs: std.ArrayList(u8) = .empty;
            defer segs.deinit(alloc);
            while (rem >= 255) : (rem -= 255) try segs.append(alloc, 255);
            try segs.append(alloc, @intCast(rem));
            try list.append(alloc, @intCast(segs.items.len));
            try list.appendSlice(alloc, segs.items);
            try list.appendSlice(alloc, payload);
            const crc = oggCrc(list.items[p_start..]);
            std.mem.writeInt(u32, list.items[p_start + 22 ..][0..4], crc, .little);
        }
    }.push;

    const BitWriterLsb = struct {
        list: std.ArrayList(u8) = .empty,
        buf: u64 = 0,
        bits: u6 = 0,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.list.deinit(alloc);
        }
        fn write(self: *@This(), alloc: std.mem.Allocator, val: u32, count: u6) !void {
            self.buf |= @as(u64, val) << self.bits;
            self.bits += count;
            while (self.bits >= 8) {
                try self.list.append(alloc, @intCast(self.buf & 0xFF));
                self.buf >>= 8;
                self.bits -= 8;
            }
        }
        fn flush(self: *@This(), alloc: std.mem.Allocator) !void {
            if (self.bits > 0) {
                try self.list.append(alloc, @intCast(self.buf & 0xFF));
                self.buf = 0;
                self.bits = 0;
            }
        }
    };

    const makeIdAndComment = struct {
        fn push(out: *std.ArrayList(u8), alloc: std.mem.Allocator, seq: *u32, ch: u8) !void {
            var id_pkt: [30]u8 = @splat(0);
            id_pkt[0] = 1;
            @memcpy(id_pkt[1..7], "vorbis");
            id_pkt[11] = ch;
            std.mem.writeInt(u32, id_pkt[12..16], 44_100, .little);
            id_pkt[28] = (7 << 4) | 6;
            id_pkt[29] = 1;
            try appendPage(out, alloc, seq, 0x02, &id_pkt);
            const cmt_pkt = [_]u8{ 3, 'v', 'o', 'r', 'b', 'i', 's', 0, 0, 0, 0, 0, 0, 0, 0, 1 };
            try appendPage(out, alloc, seq, 0x00, &cmt_pkt);
        }
    }.push;

    // 1. coupling_steps = 256 (raw byte 255) on 2-channel stream parses cleanly without panic
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var seq: u32 = 0;
        try makeIdAndComment(&out, gpa, &seq, 2);
        var bw: BitWriterLsb = .{};
        defer bw.deinit(gpa);
        try bw.list.appendSlice(gpa, &.{ 5, 'v', 'o', 'r', 'b', 'i', 's' });
        try bw.write(gpa, 0, 8); // 1 codebook
        try bw.write(gpa, 0x564342, 24);
        try bw.write(gpa, 1, 16); // dim
        try bw.write(gpa, 1, 24); // entries
        try bw.write(gpa, 1, 1); // ordered
        try bw.write(gpa, 0, 5); // cur_len=1
        try bw.write(gpa, 1, 1); // n=1
        try bw.write(gpa, 0, 4); // lookup_type=0
        try bw.write(gpa, 0, 6); // 1 time
        try bw.write(gpa, 0, 16);
        try bw.write(gpa, 0, 6); // 1 floor
        try bw.write(gpa, 1, 16);
        try bw.write(gpa, 0, 5); // 0 partitions
        try bw.write(gpa, 0, 2); // mult=1
        try bw.write(gpa, 7, 4); // rangebits
        try bw.write(gpa, 0, 6); // 1 residue
        try bw.write(gpa, 0, 16);
        try bw.write(gpa, 0, 24);
        try bw.write(gpa, 32, 24);
        try bw.write(gpa, 31, 24);
        try bw.write(gpa, 0, 6);
        try bw.write(gpa, 0, 8);
        try bw.write(gpa, 0, 3);
        try bw.write(gpa, 0, 1);
        try bw.write(gpa, 0, 6); // 1 mapping
        try bw.write(gpa, 0, 16);
        try bw.write(gpa, 0, 1); // 1 submap
        try bw.write(gpa, 1, 1); // coupling_flag = 1
        try bw.write(gpa, 255, 8); // coupling_steps = 256!
        for (0..256) |_| {
            try bw.write(gpa, 0, 1); // mag
            try bw.write(gpa, 1, 1); // ang
        }
        try bw.write(gpa, 0, 2); // reserved
        try bw.write(gpa, 0, 8); // time
        try bw.write(gpa, 0, 8); // floor
        try bw.write(gpa, 0, 8); // res
        try bw.write(gpa, 0, 6); // 1 mode
        try bw.write(gpa, 0, 1);
        try bw.write(gpa, 0, 16);
        try bw.write(gpa, 0, 16);
        try bw.write(gpa, 0, 8);
        try bw.write(gpa, 1, 1); // framing
        try bw.flush(gpa);
        try appendPage(&out, gpa, &seq, 0x04, bw.list.items);

        var decoded = try decodeOggVorbis(gpa, out.items);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), decoded.channels);
    }

    // 2. Codebook with lookup_type=2 and overflowing entries * dim -> error.InvalidVorbisStream
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var seq: u32 = 0;
        try makeIdAndComment(&out, gpa, &seq, 1);
        var bw: BitWriterLsb = .{};
        defer bw.deinit(gpa);
        try bw.list.appendSlice(gpa, &.{ 5, 'v', 'o', 'r', 'b', 'i', 's' });
        try bw.write(gpa, 0, 8); // 1 codebook
        try bw.write(gpa, 0x564342, 24);
        try bw.write(gpa, 65535, 16); // dim = 65535
        try bw.write(gpa, 100_000, 24); // entries = 100,000 -> entries * dim > u32 max
        try bw.write(gpa, 1, 1); // ordered
        try bw.write(gpa, 0, 5); // cur_len=1
        try bw.write(gpa, 100_000, 17); // n = 100,000 (ilog(100000)=17)
        try bw.write(gpa, 2, 4); // lookup_type = 2
        try bw.write(gpa, 0, 32); // min_val
        try bw.write(gpa, 0, 32); // delta_val
        try bw.write(gpa, 0, 4); // val_bits
        try bw.write(gpa, 0, 1); // seq_p
        try bw.flush(gpa);
        try appendPage(&out, gpa, &seq, 0x04, bw.list.items);
        try std.testing.expectError(error.InvalidVorbisStream, decodeOggVorbis(gpa, out.items));
    }

    // 3. Ordered codebook with repeated n=0 pushing cur_len > 32 -> error.InvalidVorbisStream
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var seq: u32 = 0;
        try makeIdAndComment(&out, gpa, &seq, 1);
        var bw: BitWriterLsb = .{};
        defer bw.deinit(gpa);
        try bw.list.appendSlice(gpa, &.{ 5, 'v', 'o', 'r', 'b', 'i', 's' });
        try bw.write(gpa, 0, 8); // 1 codebook
        try bw.write(gpa, 0x564342, 24);
        try bw.write(gpa, 1, 16); // dim
        try bw.write(gpa, 1, 24); // entries
        try bw.write(gpa, 1, 1); // ordered
        try bw.write(gpa, 31, 5); // cur_len = 32
        try bw.write(gpa, 0, 1); // n = 0 -> cur_len becomes 33 > 32!
        try bw.flush(gpa);
        try appendPage(&out, gpa, &seq, 0x04, bw.list.items);
        try std.testing.expectError(error.InvalidVorbisStream, decodeOggVorbis(gpa, out.items));
    }
}

test "FLAC per-frame bps scaling, sr_code=15 rejection, and corrupt first sync rejection" {
    const gpa = std.testing.allocator;

    const crc8 = struct {
        fn calc(bytes: []const u8) u8 {
            var crc: u8 = 0;
            for (bytes) |b| {
                crc ^= b;
                for (0..8) |_| crc = if ((crc & 0x80) != 0) (crc << 1) ^ 0x07 else crc << 1;
            }
            return crc;
        }
    }.calc;

    const crc16 = struct {
        fn calc(bytes: []const u8) u16 {
            var crc: u16 = 0;
            for (bytes) |b| {
                crc ^= @as(u16, b) << 8;
                for (0..8) |_| crc = if ((crc & 0x8000) != 0) (crc << 1) ^ 0x8005 else crc << 1;
            }
            return crc;
        }
    }.calc;

    const appendStreamInfo = struct {
        fn push(out: *std.ArrayList(u8), alloc: std.mem.Allocator, sr: u32, ch: u8, bps: u8, total: u64) !void {
            try out.appendSlice(alloc, "fLaC");
            try out.appendSlice(alloc, &.{ 0x80, 0x00, 0x00, 34 });
            var si: [34]u8 = @splat(0);
            si[10] = @intCast((sr >> 12) & 0xFF);
            si[11] = @intCast((sr >> 4) & 0xFF);
            si[12] = @intCast(((sr & 0x0F) << 4) | (@as(u32, ch - 1) << 1) | ((@as(u32, bps - 1) >> 4) & 1));
            si[13] = @intCast((((bps - 1) & 0x0F) << 4) | @as(u32, @intCast((total >> 32) & 0x0F)));
            std.mem.writeInt(u32, si[14..18], @intCast(total & 0xFFFFFFFF), .big);
            try out.appendSlice(alloc, &si);
        }
    }.push;

    // 1. STREAMINFO says 16-bit, frame overrides bps_code=1 (8-bit) with CONSTANT +64 -> 0.5
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try appendStreamInfo(&out, gpa, 48_000, 1, 16, 4);
        const fs = out.items.len;
        // bps_code=1 -> byte 3 = (0 << 4) | (1 << 1) = 0x02
        try out.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x70, 0x02, 0x00, 0x00, 0x03 });
        try out.append(gpa, crc8(out.items[fs..]));
        try out.appendSlice(gpa, &.{ 0x00, 64 }); // CONSTANT 64 in 8-bit = +0.5
        const c16 = crc16(out.items[fs..]);
        try out.appendSlice(gpa, &.{ @intCast(c16 >> 8), @intCast(c16 & 0xFF) });

        var decoded = try decodeFlac(gpa, out.items);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 4), decoded.frame_count);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), decoded.samples[0], 1e-4);
    }

    // 2. Forbidden sr_code == 15 -> error.InvalidFlacStream
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try appendStreamInfo(&out, gpa, 48_000, 1, 16, 4);
        const fs = out.items.len;
        try out.appendSlice(gpa, &.{ 0xFF, 0xF8, 0x7F, 0x00, 0x00, 0x00, 0x03 });
        try out.append(gpa, crc8(out.items[fs..]));
        try out.appendSlice(gpa, &.{ 0, 0, 0, 0 });
        try std.testing.expectError(error.InvalidFlacStream, decodeFlac(gpa, out.items));
    }

    // 3. Corrupt first sync word -> error.InvalidFlacStream (never silently 0 frames)
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try appendStreamInfo(&out, gpa, 48_000, 1, 16, 4);
        try out.appendSlice(gpa, &.{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22 });
        try std.testing.expectError(error.InvalidFlacStream, decodeFlac(gpa, out.items));
    }
}
