//! `gamique_audio` — Lock-free DSP mixer over `SDL_AudioStream` with
//! streaming WAV music, SFX voices, bus effects, and 2D/3D spatialization.

const std = @import("std");
const math = @import("gamique_math");

pub const ring_buffer = @import("ring_buffer.zig");
pub const clip = @import("clip.zig");
pub const spatial = @import("spatial.zig");
pub const dsp = @import("dsp.zig");
pub const mixer = @import("mixer.zig");
pub const backend_null = @import("backend_null.zig");
pub const backend_sdl3 = @import("backend_sdl3.zig");
pub const engine = @import("engine.zig");

pub const AudioClip = clip.AudioClip;
pub const AudioStreamSource = clip.AudioStreamSource;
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
    _ = spatial;
    _ = dsp;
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
