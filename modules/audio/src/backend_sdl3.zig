//! SDL3 `SDL_AudioStream` callback backend for `gamique_audio`.

const std = @import("std");
const core = @import("gamique_core");
const sdl3 = @import("gamique_sdl3");
const mixer_mod = @import("mixer.zig");

const c = sdl3.c;

var active_sdl_audio_backends: std.atomic.Value(u32) = .init(0);

pub const Sdl3AudioBackend = struct {
    stream: *c.AudioStream,
    sample_rate: u32,

    pub fn init(mixer: *mixer_mod.Mixer, sample_rate: u32) !Sdl3AudioBackend {
        if (!c.SDL_InitSubSystem(c.INIT_AUDIO)) {
            core.log.audio.err("SDL_InitSubSystem(AUDIO) failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.AudioDeviceInitFailed;
        }
        errdefer releaseAudioSubsystem(false);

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

        _ = active_sdl_audio_backends.fetchAdd(1, .acq_rel);

        return .{
            .stream = stream,
            .sample_rate = sample_rate,
        };
    }

    pub fn deinit(self: *Sdl3AudioBackend) void {
        // Destroying the stream waits for any active SDL audio callback to finish.
        c.SDL_DestroyAudioStream(self.stream);
        releaseAudioSubsystem(true);
    }

    fn releaseAudioSubsystem(decrement_count: bool) void {
        c.SDL_QuitSubSystem(c.INIT_AUDIO);
        const remaining = if (decrement_count)
            active_sdl_audio_backends.fetchSub(1, .acq_rel) - 1
        else
            active_sdl_audio_backends.load(.acquire);
        if (remaining == 0 and c.SDL_WasInit(0) == 0) {
            c.SDL_Quit();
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
