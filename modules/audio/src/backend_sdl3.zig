//! SDL3 `SDL_AudioStream` callback backend for `gamique_audio`.

const std = @import("std");
const core = @import("gamique_core");
const sdl3 = @import("gamique_sdl3");
const mixer_mod = @import("mixer.zig");

const c = sdl3.c;

pub const Sdl3AudioBackend = struct {
    stream: *c.AudioStream,
    owns_audio_subsystem: bool,
    sample_rate: u32,

    pub fn init(mixer: *mixer_mod.Mixer, sample_rate: u32) !Sdl3AudioBackend {
        const was_init = (c.SDL_WasInit(c.INIT_AUDIO) & c.INIT_AUDIO) != 0;
        if (!was_init) {
            if (!c.SDL_InitSubSystem(c.INIT_AUDIO)) {
                core.log.audio.err("SDL_InitSubSystem(AUDIO) failed: {s}", .{std.mem.span(c.SDL_GetError())});
                return error.AudioDeviceInitFailed;
            }
        }
        errdefer if (!was_init) c.SDL_QuitSubSystem(c.INIT_AUDIO);

        const spec: c.AudioSpec = .{
            .format = .@"f32",
            .channels = 2,
            .freq = @intCast(sample_rate),
        };

        const stream = c.SDL_OpenAudioDeviceStream(
            c.AUDIO_DEVICE_DEFAULT_PLAYBACK,
            &spec,
            audioCallback,
            @ptrCast(mixer),
        ) orelse {
            core.log.audio.err("SDL_OpenAudioDeviceStream failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.AudioDeviceInitFailed;
        };
        errdefer c.SDL_DestroyAudioStream(stream);

        if (!c.SDL_ResumeAudioStreamDevice(stream)) {
            core.log.audio.err("SDL_ResumeAudioStreamDevice failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.AudioDeviceInitFailed;
        }

        return .{
            .stream = stream,
            .owns_audio_subsystem = !was_init,
            .sample_rate = sample_rate,
        };
    }

    pub fn deinit(self: *Sdl3AudioBackend) void {
        // Destroying the stream waits for any active SDL audio callback to finish.
        c.SDL_DestroyAudioStream(self.stream);
        if (self.owns_audio_subsystem) {
            c.SDL_QuitSubSystem(c.INIT_AUDIO);
        }
    }

    pub fn renderFrames(self: *Sdl3AudioBackend, mixer: *mixer_mod.Mixer, out_stereo: []f32) void {
        if (!c.SDL_LockAudioStream(self.stream)) {
            core.log.audio.warn("SDL_LockAudioStream failed in renderFrames: {s}", .{std.mem.span(c.SDL_GetError())});
            @memset(out_stereo, 0.0);
            return;
        }
        defer _ = c.SDL_UnlockAudioStream(self.stream);
        mixer.mixBlock(out_stereo);
    }

    fn audioCallback(
        userdata: ?*anyopaque,
        stream: *c.AudioStream,
        additional_amount: c_int,
        _: c_int,
    ) callconv(.c) void {
        if (userdata == null or additional_amount <= 0) return;
        const mixer: *mixer_mod.Mixer = @ptrCast(@alignCast(userdata.?));

        const bytes_per_frame: usize = 2 * @sizeOf(f32);
        var remaining_frames: usize = (@as(usize, @intCast(additional_amount)) + bytes_per_frame - 1) / bytes_per_frame;
        var scratch: [512 * 2]f32 = undefined;

        while (remaining_frames > 0) {
            const chunk_frames = @min(@as(usize, 512), remaining_frames);
            const slice = scratch[0 .. chunk_frames * 2];
            mixer.mixBlock(slice);
            _ = c.SDL_PutAudioStreamData(stream, slice.ptr, @intCast(slice.len * @sizeOf(f32)));
            remaining_frames -= chunk_frames;
        }
    }
};
