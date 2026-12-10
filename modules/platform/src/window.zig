//! Window & OS event pumping supporting both SDL3 desktop windows and headless MockPlatform.

const std = @import("std");
const core = @import("gamique_core");
const sdl3 = @import("gamique_sdl3");
const input_mod = @import("input.zig");

pub const InputState = input_mod.InputState;

pub const WindowDesc = struct {
    title: [:0]const u8 = "Gamique",
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
    high_dpi: bool = true,
    fullscreen: bool = false,
};

pub const PollResult = struct {
    quit_requested: bool = false,
    resized: bool = false,
    minimized: bool = false,
};

/// Real desktop window backed by SDL3.
pub const SdlWindow = struct {
    handle: *sdl3.c.Window,
    pixel_width: u32,
    pixel_height: u32,
    minimized: bool = false,
    quit_requested: bool = false,

    pub fn init(desc: WindowDesc) !SdlWindow {
        _ = sdl3.c.SDL_SetAppMetadata("Gamique", core.engine_version.string.ptr, "dev.gamique.engine");
        try sdl3.gpu.check(
            sdl3.c.SDL_Init(sdl3.c.INIT_VIDEO | sdl3.c.INIT_EVENTS),
            "SDL_Init",
            sdl3.Error.InitFailed,
        );
        errdefer sdl3.c.SDL_Quit();

        var flags: sdl3.c.WindowFlags = 0;
        if (desc.resizable) flags |= sdl3.c.WINDOW_RESIZABLE;
        if (desc.high_dpi) flags |= sdl3.c.WINDOW_HIGH_PIXEL_DENSITY;
        if (desc.fullscreen) flags |= sdl3.c.WINDOW_FULLSCREEN;

        const win = try sdl3.gpu.checkPtr(
            *sdl3.c.Window,
            sdl3.c.SDL_CreateWindow(desc.title.ptr, @intCast(desc.width), @intCast(desc.height), flags),
            "SDL_CreateWindow",
            sdl3.Error.WindowCreationFailed,
        );

        var pw: c_int = @intCast(desc.width);
        var ph: c_int = @intCast(desc.height);
        _ = sdl3.c.SDL_GetWindowSizeInPixels(win, &pw, &ph);

        return .{
            .handle = win,
            .pixel_width = @intCast(@max(pw, 1)),
            .pixel_height = @intCast(@max(ph, 1)),
        };
    }

    pub fn deinit(self: *SdlWindow) void {
        sdl3.c.SDL_DestroyWindow(self.handle);
        sdl3.c.SDL_Quit();
    }

    pub fn setTitle(self: *SdlWindow, title: [:0]const u8) void {
        _ = sdl3.c.SDL_SetWindowTitle(self.handle, title.ptr);
    }

    pub fn pollEvents(self: *SdlWindow, input: *InputState) PollResult {
        input.beginFrame();
        var result: PollResult = .{ .minimized = self.minimized };

        var ev: sdl3.c.Event = undefined;
        while (sdl3.c.SDL_PollEvent(&ev)) {
            const kind: sdl3.c.EventType = @fromBackingInt(@intCast(ev.type));
            switch (kind) {
                .quit, .window_close_requested => {
                    self.quit_requested = true;
                    result.quit_requested = true;
                },
                .window_resized, .window_pixel_size_changed => {
                    var pw: c_int = 0;
                    var ph: c_int = 0;
                    if (sdl3.c.SDL_GetWindowSizeInPixels(self.handle, &pw, &ph)) {
                        self.pixel_width = @intCast(@max(pw, 0));
                        self.pixel_height = @intCast(@max(ph, 0));
                    }
                    result.resized = true;
                },
                .window_minimized => {
                    self.minimized = true;
                    result.minimized = true;
                },
                .window_restored => {
                    self.minimized = false;
                    result.minimized = false;
                },
                .key_down => input.onKeyEvent(ev.key.scancode, true),
                .key_up => input.onKeyEvent(ev.key.scancode, false),
                .mouse_motion => input.onMouseMove(ev.motion.x, ev.motion.y, ev.motion.xrel, ev.motion.yrel),
                .mouse_button_down => input.onMouseButton(ev.button.button, true),
                .mouse_button_up => input.onMouseButton(ev.button.button, false),
                .mouse_wheel => input.onMouseWheel(ev.wheel.x, ev.wheel.y),
                else => {},
            }
        }
        return result;
    }
};

/// Zero-dependency headless window for automated unit tests and CI verification.
pub const MockWindow = struct {
    pixel_width: u32,
    pixel_height: u32,
    minimized: bool = false,
    quit_requested: bool = false,
    title: [:0]const u8 = "MockWindow",

    pub fn init(desc: WindowDesc) !MockWindow {
        return .{
            .pixel_width = desc.width,
            .pixel_height = desc.height,
            .title = desc.title,
        };
    }

    pub fn deinit(_: *MockWindow) void {}

    pub fn setTitle(self: *MockWindow, title: [:0]const u8) void {
        self.title = title;
    }

    pub fn pollEvents(self: *MockWindow, input: *InputState) PollResult {
        input.beginFrame();
        return .{
            .quit_requested = self.quit_requested,
            .resized = false,
            .minimized = self.minimized,
        };
    }
};

test "MockWindow initializes and polls cleanly without SDL3" {
    var win = try MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var input: InputState = .{};
    const r0 = win.pollEvents(&input);
    try std.testing.expect(!r0.quit_requested);
    try std.testing.expectEqual(@as(u32, 800), win.pixel_width);

    win.quit_requested = true;
    const r1 = win.pollEvents(&input);
    try std.testing.expect(r1.quit_requested);
}
