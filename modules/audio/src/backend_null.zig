//! Headless null audio backend for deterministic CI verification without audio hardware.

const mixer_mod = @import("mixer.zig");

pub const NullAudioBackend = struct {
    sample_rate: u32,

    pub fn init(_: *mixer_mod.Mixer, sample_rate: u32) !NullAudioBackend {
        return .{ .sample_rate = sample_rate };
    }

    pub fn deinit(_: *NullAudioBackend) void {}

    pub fn renderFrames(_: *NullAudioBackend, mixer: *mixer_mod.Mixer, out_stereo: []f32) void {
        mixer.mixBlock(out_stereo);
    }
};
