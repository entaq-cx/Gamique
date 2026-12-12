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

const window_subsystems: sdl3.c.InitFlags = sdl3.c.INIT_VIDEO | sdl3.c.INIT_EVENTS;
var active_sdl_windows: std.atomic.Value(u32) = .init(0);

/// Real desktop window backed by SDL3.
pub const SdlWindow = struct {
    handle: *sdl3.c.Window,
    window_id: sdl3.c.WindowID = 0,
    logical_width: u32,
    logical_height: u32,
    pixel_width: u32,
    pixel_height: u32,
    pixel_density: f32 = 1.0,
    minimized: bool = false,
    quit_requested: bool = false,

    pub fn init(desc: WindowDesc) !SdlWindow {
        if (active_sdl_windows.load(.acquire) == 0) {
            _ = sdl3.c.SDL_SetAppMetadata("Gamique", core.engine_version.string.ptr, "dev.gamique.engine");
        }
        try sdl3.gpu.check(
            sdl3.c.SDL_InitSubSystem(window_subsystems),
            "SDL_InitSubSystem",
            sdl3.Error.InitFailed,
        );
        errdefer releaseSdlSubsystems(false);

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

        _ = active_sdl_windows.fetchAdd(1, .acq_rel);

        var self: SdlWindow = .{
            .handle = win,
            .window_id = sdl3.c.SDL_GetWindowID(win),
            .logical_width = @max(desc.width, 1),
            .logical_height = @max(desc.height, 1),
            .pixel_width = @max(desc.width, 1),
            .pixel_height = @max(desc.height, 1),
            .pixel_density = 1.0,
        };
        self.syncMetrics();
        self.logical_width = @max(self.logical_width, 1);
        self.logical_height = @max(self.logical_height, 1);
        self.pixel_width = @max(self.pixel_width, 1);
        self.pixel_height = @max(self.pixel_height, 1);
        return self;
    }

    pub fn deinit(self: *SdlWindow) void {
        sdl3.c.SDL_DestroyWindow(self.handle);
        releaseSdlSubsystems(true);
    }

    fn releaseSdlSubsystems(decrement_window_count: bool) void {
        sdl3.c.SDL_QuitSubSystem(window_subsystems);
        const remaining = if (decrement_window_count)
            active_sdl_windows.fetchSub(1, .acq_rel) - 1
        else
            active_sdl_windows.load(.acquire);
        if (remaining == 0 and sdl3.c.SDL_WasInit(0) == 0) {
            sdl3.c.SDL_Quit();
        }
    }

    /// Queries SDL3 for the authoritative logical size, physical pixel size, and pixel density.
    pub fn syncMetrics(self: *SdlWindow) void {
        var lw: c_int = 0;
        var lh: c_int = 0;
        if (sdl3.c.SDL_GetWindowSize(self.handle, &lw, &lh)) {
            self.logical_width = @intCast(@max(lw, 0));
            self.logical_height = @intCast(@max(lh, 0));
        }
        var pw: c_int = 0;
        var ph: c_int = 0;
        if (sdl3.c.SDL_GetWindowSizeInPixels(self.handle, &pw, &ph)) {
            self.pixel_width = @intCast(@max(pw, 0));
            self.pixel_height = @intCast(@max(ph, 0));
        }
        const density = sdl3.c.SDL_GetWindowPixelDensity(self.handle);
        if (density > 0.0 and std.math.isFinite(density)) {
            self.pixel_density = density;
        }
    }

    /// Horizontal scale factor from SDL logical window coordinates to physical backbuffer pixels.
    pub fn pixelScaleX(self: *const SdlWindow) f32 {
        if (self.logical_width > 0 and self.pixel_width > 0) {
            return @as(f32, @floatFromInt(self.pixel_width)) / @as(f32, @floatFromInt(self.logical_width));
        }
        return if (self.pixel_density > 0.0) self.pixel_density else 1.0;
    }

    /// Vertical scale factor from SDL logical window coordinates to physical backbuffer pixels.
    pub fn pixelScaleY(self: *const SdlWindow) f32 {
        if (self.logical_height > 0 and self.pixel_height > 0) {
            return @as(f32, @floatFromInt(self.pixel_height)) / @as(f32, @floatFromInt(self.logical_height));
        }
        return if (self.pixel_density > 0.0) self.pixel_density else 1.0;
    }

    fn matchesWindow(self: *const SdlWindow, id: sdl3.c.WindowID) bool {
        return self.window_id == 0 or id == 0 or id == self.window_id;
    }

    pub fn setTitle(self: *SdlWindow, title: [:0]const u8) void {
        _ = sdl3.c.SDL_SetWindowTitle(self.handle, title.ptr);
    }

    /// Processes a single SDL event into window/input state without calling SDL3 C APIs.
    /// Returns `true` when window dimensions or DPI scale may have changed and `syncMetrics`
    /// should be queried on a live SDL window.
    pub fn handleEvent(self: *SdlWindow, ev: *const sdl3.c.Event, input: *InputState, result: *PollResult) bool {
        const kind: sdl3.c.EventType = @fromBackingInt(@intCast(ev.type));
        switch (kind) {
            .quit => {
                self.quit_requested = true;
                result.quit_requested = true;
            },
            .window_close_requested => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.quit_requested = true;
                    result.quit_requested = true;
                }
            },
            .window_resized => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.logical_width = @intCast(@max(ev.window.data1, 0));
                    self.logical_height = @intCast(@max(ev.window.data2, 0));
                    result.resized = true;
                    return true;
                }
            },
            .window_pixel_size_changed => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.pixel_width = @intCast(@max(ev.window.data1, 0));
                    self.pixel_height = @intCast(@max(ev.window.data2, 0));
                    result.resized = true;
                    return true;
                }
            },
            .window_display_changed, .window_display_scale_changed => {
                if (self.matchesWindow(ev.window.windowID)) {
                    result.resized = true;
                    return true;
                }
            },
            .window_minimized => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.minimized = true;
                    result.minimized = true;
                    input.onFocusLost();
                }
            },
            .window_restored, .window_maximized => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.minimized = false;
                    result.minimized = false;
                    return true;
                }
            },
            .window_shown => {
                if (self.matchesWindow(ev.window.windowID)) {
                    self.minimized = false;
                    result.minimized = false;
                }
            },
            .window_focus_lost => {
                if (self.matchesWindow(ev.window.windowID)) {
                    input.onFocusLost();
                }
            },
            .key_down => {
                if (self.matchesWindow(ev.key.windowID)) {
                    input.onKeyEvent(ev.key.scancode, true);
                }
            },
            .key_up => {
                if (self.matchesWindow(ev.key.windowID)) {
                    input.onKeyEvent(ev.key.scancode, false);
                }
            },
            .mouse_motion => {
                if (self.matchesWindow(ev.motion.windowID)) {
                    const sx = self.pixelScaleX();
                    const sy = self.pixelScaleY();
                    input.onMouseMove(ev.motion.x * sx, ev.motion.y * sy, ev.motion.xrel * sx, ev.motion.yrel * sy);
                }
            },
            .mouse_button_down => {
                if (self.matchesWindow(ev.button.windowID)) {
                    const sx = self.pixelScaleX();
                    const sy = self.pixelScaleY();
                    input.setMousePos(ev.button.x * sx, ev.button.y * sy);
                    input.onMouseButton(ev.button.button, true);
                }
            },
            .mouse_button_up => {
                if (self.matchesWindow(ev.button.windowID)) {
                    const sx = self.pixelScaleX();
                    const sy = self.pixelScaleY();
                    input.setMousePos(ev.button.x * sx, ev.button.y * sy);
                    input.onMouseButton(ev.button.button, false);
                }
            },
            .mouse_wheel => {
                if (self.matchesWindow(ev.wheel.windowID)) {
                    input.onMouseWheel(ev.wheel.x, ev.wheel.y);
                }
            },
            else => {},
        }
        return false;
    }

    pub fn pollEvents(self: *SdlWindow, input: *InputState) PollResult {
        input.beginFrame();
        var result: PollResult = .{
            .quit_requested = self.quit_requested,
            .minimized = self.minimized,
        };

        var ev: sdl3.c.Event = undefined;
        while (sdl3.c.SDL_PollEvent(&ev)) {
            if (self.handleEvent(&ev, input, &result)) {
                self.syncMetrics();
            }
        }
        return result;
    }
};

/// Zero-dependency headless window for automated unit tests and CI verification.
pub const MockWindow = struct {
    logical_width: u32,
    logical_height: u32,
    pixel_width: u32,
    pixel_height: u32,
    pixel_density: f32 = 1.0,
    minimized: bool = false,
    quit_requested: bool = false,
    title: [:0]const u8 = "MockWindow",

    pub fn init(desc: WindowDesc) !MockWindow {
        return .{
            .logical_width = desc.width,
            .logical_height = desc.height,
            .pixel_width = desc.width,
            .pixel_height = desc.height,
            .title = desc.title,
        };
    }

    pub fn deinit(_: *MockWindow) void {}

    pub fn setTitle(self: *MockWindow, title: [:0]const u8) void {
        self.title = title;
    }

    pub fn pixelScaleX(self: *const MockWindow) f32 {
        if (self.logical_width > 0 and self.pixel_width > 0) {
            return @as(f32, @floatFromInt(self.pixel_width)) / @as(f32, @floatFromInt(self.logical_width));
        }
        return if (self.pixel_density > 0.0) self.pixel_density else 1.0;
    }

    pub fn pixelScaleY(self: *const MockWindow) f32 {
        if (self.logical_height > 0 and self.pixel_height > 0) {
            return @as(f32, @floatFromInt(self.pixel_height)) / @as(f32, @floatFromInt(self.logical_height));
        }
        return if (self.pixel_density > 0.0) self.pixel_density else 1.0;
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
    try std.testing.expectEqual(@as(u32, 800), win.logical_width);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), win.pixelScaleX(), 1e-6);

    win.quit_requested = true;
    const r1 = win.pollEvents(&input);
    try std.testing.expect(r1.quit_requested);
}

test "SdlWindow event handling scales HiDPI mouse coords, clears keys on focus loss, and handles minimize/maximize/quit parity" {
    var dummy_storage: u8 = 0;
    var win: SdlWindow = .{
        .handle = @ptrCast(&dummy_storage),
        .window_id = 7,
        .logical_width = 1280,
        .logical_height = 720,
        .pixel_width = 2560,
        .pixel_height = 1440,
        .pixel_density = 2.0,
    };
    var input: InputState = .{};
    var res: PollResult = .{ .quit_requested = win.quit_requested, .minimized = win.minimized };

    // 1. HiDPI 2x scaling on mouse_motion and mouse_button_down
    input.beginFrame();
    var motion_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    motion_ev.motion = .{
        .type = @backingInt(sdl3.c.EventType.mouse_motion),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .which = 1,
        .state = 0,
        .x = 640.0,
        .y = 360.0,
        .xrel = 10.0,
        .yrel = -4.0,
    };
    _ = win.handleEvent(&motion_ev, &input, &res);
    try std.testing.expectApproxEqAbs(@as(f32, 1280.0), input.mouse_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 720.0), input.mouse_y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), input.mouse_dx, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -8.0), input.mouse_dy, 1e-4);

    // 2. Focus loss clears held keyboard keys and mouse buttons
    var key_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    key_ev.key = .{
        .type = @backingInt(sdl3.c.EventType.key_down),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .which = 1,
        .scancode = @backingInt(input_mod.Key.w),
        .key = 0,
        .mod = 0,
        .raw = 0,
        .down = true,
        .repeat = false,
    };
    _ = win.handleEvent(&key_ev, &input, &res);
    var btn_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    btn_ev.button = .{
        .type = @backingInt(sdl3.c.EventType.mouse_button_down),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .which = 1,
        .button = @backingInt(input_mod.MouseButton.left),
        .down = true,
        .clicks = 1,
        .padding = 0,
        .x = 300.0,
        .y = 150.0,
    };
    _ = win.handleEvent(&btn_ev, &input, &res);
    try std.testing.expect(input.isKeyDown(.w));
    try std.testing.expect(input.isMouseDown(.left));
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), input.mouse_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 300.0), input.mouse_y, 1e-4);

    // Events for another window ID must be ignored
    var other_focus: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    other_focus.window = .{
        .type = @backingInt(sdl3.c.EventType.window_focus_lost),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 99,
        .data1 = 0,
        .data2 = 0,
    };
    _ = win.handleEvent(&other_focus, &input, &res);
    try std.testing.expect(input.isKeyDown(.w));

    // Focus loss on our window clears stuck inputs
    input.beginFrame();
    var focus_lost: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    focus_lost.window = .{
        .type = @backingInt(sdl3.c.EventType.window_focus_lost),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .data1 = 0,
        .data2 = 0,
    };
    _ = win.handleEvent(&focus_lost, &input, &res);
    try std.testing.expect(!input.isKeyDown(.w));
    try std.testing.expect(input.isKeyJustReleased(.w));
    try std.testing.expect(!input.isMouseDown(.left));

    // 3. Minimized -> Maximized and Minimized -> Shown both clear `minimized`
    var min_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    min_ev.window = .{
        .type = @backingInt(sdl3.c.EventType.window_minimized),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .data1 = 0,
        .data2 = 0,
    };
    _ = win.handleEvent(&min_ev, &input, &res);
    try std.testing.expect(win.minimized);
    try std.testing.expect(res.minimized);

    var max_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    max_ev.window = .{
        .type = @backingInt(sdl3.c.EventType.window_maximized),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .data1 = 0,
        .data2 = 0,
    };
    try std.testing.expect(win.handleEvent(&max_ev, &input, &res));
    try std.testing.expect(!win.minimized);
    try std.testing.expect(!res.minimized);

    _ = win.handleEvent(&min_ev, &input, &res);
    try std.testing.expect(win.minimized);

    var shown_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    shown_ev.window = .{
        .type = @backingInt(sdl3.c.EventType.window_shown),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .data1 = 0,
        .data2 = 0,
    };
    _ = win.handleEvent(&shown_ev, &input, &res);
    try std.testing.expect(!win.minimized);
    try std.testing.expect(!res.minimized);

    // 4. Close request sets sticky quit_requested matching MockWindow
    var close_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    close_ev.window = .{
        .type = @backingInt(sdl3.c.EventType.window_close_requested),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 7,
        .data1 = 0,
        .data2 = 0,
    };
    _ = win.handleEvent(&close_ev, &input, &res);
    try std.testing.expect(win.quit_requested);
    try std.testing.expect(res.quit_requested);

    // Subsequent poll cycle initialized from win.quit_requested remains true
    const next_res: PollResult = .{ .quit_requested = win.quit_requested, .minimized = win.minimized };
    try std.testing.expect(next_res.quit_requested);
}
