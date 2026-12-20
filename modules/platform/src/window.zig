//! Window & OS event pumping supporting both SDL3 desktop windows and headless MockPlatform.

const std = @import("std");
const core = @import("gamique_core");
const sdl3 = @import("gamique_sdl3");
const input_mod = @import("input.zig");
const desktop = @import("desktop.zig");

pub const InputState = input_mod.InputState;

pub const WindowDesc = struct {
    title: [:0]const u8 = "Gamique",
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
    high_dpi: bool = true,
    fullscreen: bool = false,
    borderless: bool = false,
    enable_gamepads: bool = true,
};

pub const PollResult = struct {
    quit_requested: bool = false,
    resized: bool = false,
    minimized: bool = false,
};

const window_subsystems: sdl3.c.InitFlags = sdl3.c.INIT_VIDEO | sdl3.c.INIT_EVENTS;
var active_sdl_windows: std.atomic.Value(u32) = .init(0);

const cursor_count = @typeInfo(desktop.CursorShape).@"enum".field_names.len;

const SdlDialogBridge = struct {
    gpa: std.mem.Allocator,
    callback: desktop.FileDialogCallback,
    user_ctx: ?*anyopaque,
    sdl_filters: []sdl3.c.DialogFileFilter = &.{},
    owned_names: [][:0]u8 = &.{},
    owned_patterns: [][:0]u8 = &.{},
    default_location: ?[:0]u8 = null,

    fn create(
        gpa: std.mem.Allocator,
        filters: []const desktop.FileDialogFilter,
        default_location: ?[:0]const u8,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) !*SdlDialogBridge {
        if (filters.len > std.math.maxInt(c_int)) return error.TooManyFilters;

        const self = try gpa.create(SdlDialogBridge);
        self.* = .{
            .gpa = gpa,
            .callback = callback,
            .user_ctx = user_ctx,
        };
        errdefer self.destroy();

        if (default_location) |loc| {
            self.default_location = try gpa.dupeSentinel(u8, loc, 0);
        }

        if (filters.len > 0) {
            const sdl_filters = try gpa.alloc(sdl3.c.DialogFileFilter, filters.len);
            errdefer gpa.free(sdl_filters);
            const names = try gpa.alloc([:0]u8, filters.len);
            errdefer gpa.free(names);
            const patterns = try gpa.alloc([:0]u8, filters.len);
            errdefer gpa.free(patterns);

            var init_count: usize = 0;
            errdefer for (0..init_count) |i| {
                gpa.free(names[i]);
                gpa.free(patterns[i]);
            };

            for (filters, 0..) |f, i| {
                const name_z = try gpa.dupeSentinel(u8, f.name, 0);
                errdefer gpa.free(name_z);
                const pattern_z = try gpa.dupeSentinel(u8, f.pattern, 0);
                names[i] = name_z;
                patterns[i] = pattern_z;
                sdl_filters[i] = .{ .name = name_z.ptr, .pattern = pattern_z.ptr };
                init_count = i + 1;
            }

            self.sdl_filters = sdl_filters;
            self.owned_names = names;
            self.owned_patterns = patterns;
        }

        return self;
    }

    fn destroy(self: *SdlDialogBridge) void {
        const gpa = self.gpa;
        for (self.owned_names) |s| gpa.free(s);
        for (self.owned_patterns) |s| gpa.free(s);
        if (self.owned_names.len > 0) gpa.free(self.owned_names);
        if (self.owned_patterns.len > 0) gpa.free(self.owned_patterns);
        if (self.sdl_filters.len > 0) gpa.free(self.sdl_filters);
        if (self.default_location) |loc| gpa.free(loc);
        gpa.destroy(self);
    }

    fn filtersPtr(self: *const SdlDialogBridge) ?[*]const sdl3.c.DialogFileFilter {
        return if (self.sdl_filters.len > 0) self.sdl_filters.ptr else null;
    }

    fn filterCount(self: *const SdlDialogBridge) c_int {
        return @intCast(self.sdl_filters.len);
    }

    fn defaultLocationPtr(self: *const SdlDialogBridge) ?[*:0]const u8 {
        return if (self.default_location) |loc| loc.ptr else null;
    }

    fn invoke(
        userdata: ?*anyopaque,
        filelist: ?[*:null]const ?[*:0]const u8,
        filter: c_int,
    ) callconv(.c) void {
        const self: *SdlDialogBridge = @ptrCast(@alignCast(userdata.?));
        defer self.destroy();

        if (filelist == null) {
            self.callback(.{ .failed = true, .filter_index = filter }, self.user_ctx);
            return;
        }
        const list = filelist.?;
        if (list[0] == null) {
            self.callback(.{ .cancelled = true, .filter_index = filter }, self.user_ctx);
            return;
        }

        var count: usize = 0;
        while (list[count] != null) : (count += 1) {}

        var stack_paths: [16][]const u8 = undefined;
        var heap_paths: ?[][]const u8 = null;
        defer if (heap_paths) |hp| self.gpa.free(hp);

        const paths: [][]const u8 = if (count <= stack_paths.len)
            stack_paths[0..count]
        else blk: {
            const hp = self.gpa.alloc([]const u8, count) catch {
                self.callback(.{ .failed = true, .filter_index = filter }, self.user_ctx);
                return;
            };
            heap_paths = hp;
            break :blk hp;
        };

        for (0..count) |i| {
            paths[i] = std.mem.span(list[i].?);
        }
        self.callback(.{
            .paths = paths,
            .filter_index = filter,
            .cancelled = false,
            .failed = false,
        }, self.user_ctx);
    }
};

fn toSdlCursor(shape: desktop.CursorShape) sdl3.c.SystemCursor {
    return switch (shape) {
        .default => .default,
        .text => .text,
        .wait => .wait,
        .crosshair => .crosshair,
        .progress => .progress,
        .resize_nwse => .nwse_resize,
        .resize_nesw => .nesw_resize,
        .resize_ew => .ew_resize,
        .resize_ns => .ns_resize,
        .move => .move,
        .not_allowed => .not_allowed,
        .pointer => .pointer,
    };
}

fn toSdlHitTestResult(region: desktop.HitTestRegion) sdl3.c.HitTestResult {
    return switch (region) {
        .normal => .normal,
        .draggable => .draggable,
        .resize_top_left => .resize_topleft,
        .resize_top => .resize_top,
        .resize_top_right => .resize_topright,
        .resize_right => .resize_right,
        .resize_bottom_right => .resize_bottomright,
        .resize_bottom => .resize_bottom,
        .resize_bottom_left => .resize_bottomleft,
        .resize_left => .resize_left,
    };
}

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
    cursor_cache: [cursor_count]?*sdl3.c.Cursor = @splat(null),
    current_cursor: desktop.CursorShape = .default,
    hit_test_cb: ?desktop.HitTestCallback = null,
    hit_test_ctx: ?*anyopaque = null,
    gamepads_enabled: bool = false,
    open_gamepads: [InputState.max_gamepads]?*sdl3.c.Gamepad = @splat(null),
    open_gamepad_ids: [InputState.max_gamepads]sdl3.c.JoystickID = @splat(0),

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

        var gamepads_ok = false;
        if (desc.enable_gamepads) {
            gamepads_ok = sdl3.c.SDL_InitSubSystem(sdl3.c.INIT_GAMEPAD | sdl3.c.INIT_HAPTIC);
        }
        errdefer if (gamepads_ok) sdl3.c.SDL_QuitSubSystem(sdl3.c.INIT_GAMEPAD | sdl3.c.INIT_HAPTIC);

        var flags: sdl3.c.WindowFlags = 0;
        if (desc.resizable) flags |= sdl3.c.WINDOW_RESIZABLE;
        if (desc.high_dpi) flags |= sdl3.c.WINDOW_HIGH_PIXEL_DENSITY;
        if (desc.fullscreen) flags |= sdl3.c.WINDOW_FULLSCREEN;
        if (desc.borderless) flags |= sdl3.c.WINDOW_BORDERLESS;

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
            .gamepads_enabled = gamepads_ok,
        };
        self.syncMetrics();
        self.logical_width = @max(self.logical_width, 1);
        self.logical_height = @max(self.logical_height, 1);
        self.pixel_width = @max(self.pixel_width, 1);
        self.pixel_height = @max(self.pixel_height, 1);
        return self;
    }

    pub fn deinit(self: *SdlWindow) void {
        for (&self.open_gamepads) |*gp| {
            if (gp.*) |handle| {
                sdl3.c.SDL_CloseGamepad(handle);
                gp.* = null;
            }
        }
        for (&self.cursor_cache) |*cur| {
            if (cur.*) |handle| {
                sdl3.c.SDL_DestroyCursor(handle);
                cur.* = null;
            }
        }
        if (self.hit_test_cb != null) {
            _ = sdl3.c.SDL_SetWindowHitTest(self.handle, null, null);
            self.hit_test_cb = null;
        }
        sdl3.c.SDL_DestroyWindow(self.handle);
        if (self.gamepads_enabled) {
            sdl3.c.SDL_QuitSubSystem(sdl3.c.INIT_GAMEPAD | sdl3.c.INIT_HAPTIC);
            self.gamepads_enabled = false;
        }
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

    pub fn startTextInput(self: *SdlWindow, rect: ?desktop.TextInputRect) void {
        if (rect) |r| self.setTextInputArea(r);
        _ = sdl3.c.SDL_StartTextInput(self.handle);
    }

    pub fn stopTextInput(self: *SdlWindow) void {
        _ = sdl3.c.SDL_StopTextInput(self.handle);
    }

    pub fn isTextInputActive(self: *const SdlWindow) bool {
        return sdl3.c.SDL_TextInputActive(self.handle);
    }

    pub fn setTextInputArea(self: *SdlWindow, rect: desktop.TextInputRect) void {
        const sdl_rect: sdl3.c.Rect = .{
            .x = rect.x,
            .y = rect.y,
            .w = rect.width,
            .h = rect.height,
        };
        _ = sdl3.c.SDL_SetTextInputArea(self.handle, &sdl_rect, rect.cursor_offset);
    }

    pub fn setClipboardText(_: *SdlWindow, text: [:0]const u8) bool {
        return sdl3.c.SDL_SetClipboardText(text.ptr);
    }

    pub fn hasClipboardText(_: *const SdlWindow) bool {
        return sdl3.c.SDL_HasClipboardText();
    }

    pub fn getClipboardText(_: *const SdlWindow, gpa: std.mem.Allocator) !?[]u8 {
        const raw = sdl3.c.SDL_GetClipboardText() orelse return null;
        defer sdl3.c.SDL_free(raw);
        const span = std.mem.span(raw);
        if (span.len == 0) return null;
        return try gpa.dupe(u8, span);
    }

    pub fn setCursor(self: *SdlWindow, shape: desktop.CursorShape) void {
        if (shape == self.current_cursor and self.cursor_cache[@backingInt(shape)] != null) return;
        const idx = @backingInt(shape);
        if (self.cursor_cache[idx] == null) {
            self.cursor_cache[idx] = sdl3.c.SDL_CreateSystemCursor(toSdlCursor(shape));
        }
        if (self.cursor_cache[idx]) |cur| {
            _ = sdl3.c.SDL_SetCursor(cur);
            self.current_cursor = shape;
        }
    }

    pub fn setRelativeMouseMode(self: *SdlWindow, enabled: bool) bool {
        return sdl3.c.SDL_SetWindowRelativeMouseMode(self.handle, enabled);
    }

    pub fn isRelativeMouseMode(self: *const SdlWindow) bool {
        return sdl3.c.SDL_GetWindowRelativeMouseMode(self.handle);
    }

    pub fn setMouseCapture(_: *SdlWindow, enabled: bool) bool {
        return sdl3.c.SDL_CaptureMouse(enabled);
    }

    fn hitTestTrampoline(_: *sdl3.c.Window, area: *const sdl3.c.Point, data: ?*anyopaque) callconv(.c) sdl3.c.HitTestResult {
        const self: *SdlWindow = @ptrCast(@alignCast(data.?));
        const cb = self.hit_test_cb orelse return .normal;
        return toSdlHitTestResult(cb(area.x, area.y, self.hit_test_ctx));
    }

    pub fn setHitTest(self: *SdlWindow, callback: ?desktop.HitTestCallback, user_ctx: ?*anyopaque) bool {
        self.hit_test_cb = callback;
        self.hit_test_ctx = user_ctx;
        if (callback == null) {
            return sdl3.c.SDL_SetWindowHitTest(self.handle, null, null);
        }
        return sdl3.c.SDL_SetWindowHitTest(self.handle, hitTestTrampoline, self);
    }

    pub fn showOpenFileDialog(
        self: *SdlWindow,
        filters: []const desktop.FileDialogFilter,
        default_location: ?[:0]const u8,
        allow_many: bool,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        const bridge = SdlDialogBridge.create(
            std.heap.c_allocator,
            filters,
            default_location,
            callback,
            user_ctx,
        ) catch {
            callback(.{ .failed = true }, user_ctx);
            return;
        };

        sdl3.c.SDL_ShowOpenFileDialog(
            SdlDialogBridge.invoke,
            bridge,
            self.handle,
            bridge.filtersPtr(),
            bridge.filterCount(),
            bridge.defaultLocationPtr(),
            allow_many,
        );
    }

    pub fn showSaveFileDialog(
        self: *SdlWindow,
        filters: []const desktop.FileDialogFilter,
        default_location: ?[:0]const u8,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        const bridge = SdlDialogBridge.create(
            std.heap.c_allocator,
            filters,
            default_location,
            callback,
            user_ctx,
        ) catch {
            callback(.{ .failed = true }, user_ctx);
            return;
        };

        sdl3.c.SDL_ShowSaveFileDialog(
            SdlDialogBridge.invoke,
            bridge,
            self.handle,
            bridge.filtersPtr(),
            bridge.filterCount(),
            bridge.defaultLocationPtr(),
        );
    }

    pub fn showOpenFolderDialog(
        self: *SdlWindow,
        default_location: ?[:0]const u8,
        allow_many: bool,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        const bridge = SdlDialogBridge.create(
            std.heap.c_allocator,
            &.{},
            default_location,
            callback,
            user_ctx,
        ) catch {
            callback(.{ .failed = true }, user_ctx);
            return;
        };

        sdl3.c.SDL_ShowOpenFolderDialog(
            SdlDialogBridge.invoke,
            bridge,
            self.handle,
            bridge.defaultLocationPtr(),
            allow_many,
        );
    }

    pub fn rumbleGamepad(self: *SdlWindow, slot: usize, low_freq: u16, high_freq: u16, duration_ms: u32) bool {
        if (slot >= InputState.max_gamepads) return false;
        const gp = self.open_gamepads[slot] orelse return false;
        return sdl3.c.SDL_RumbleGamepad(gp, low_freq, high_freq, duration_ms);
    }

    pub fn rumbleGamepadTriggers(self: *SdlWindow, slot: usize, left: u16, right: u16, duration_ms: u32) bool {
        if (slot >= InputState.max_gamepads) return false;
        const gp = self.open_gamepads[slot] orelse return false;
        return sdl3.c.SDL_RumbleGamepadTriggers(gp, left, right, duration_ms);
    }

    fn openGamepadById(self: *SdlWindow, id: sdl3.c.JoystickID, input: *InputState) void {
        const slot_idx = input.onGamepadConnected(id) orelse return;
        if (!self.gamepads_enabled) return;
        if (self.open_gamepads[slot_idx] != null and self.open_gamepad_ids[slot_idx] == id) return;
        if (self.open_gamepads[slot_idx]) |old_gp| {
            sdl3.c.SDL_CloseGamepad(old_gp);
            self.open_gamepads[slot_idx] = null;
            self.open_gamepad_ids[slot_idx] = 0;
        }
        const gp = sdl3.c.SDL_OpenGamepad(id) orelse return;
        self.open_gamepads[slot_idx] = gp;
        self.open_gamepad_ids[slot_idx] = id;
    }

    fn closeGamepadById(self: *SdlWindow, id: sdl3.c.JoystickID, input: *InputState) void {
        for (&self.open_gamepads, 0..) |*slot, i| {
            if (slot.* != null and self.open_gamepad_ids[i] == id) {
                sdl3.c.SDL_CloseGamepad(slot.*.?);
                slot.* = null;
                self.open_gamepad_ids[i] = 0;
                break;
            }
        }
        input.onGamepadDisconnected(id);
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
            .text_input => {
                if (self.matchesWindow(ev.text.windowID)) {
                    if (ev.text.text) |ptr| {
                        input.onTextInput(std.mem.span(ptr));
                    }
                }
            },
            .text_editing => {
                if (self.matchesWindow(ev.edit.windowID)) {
                    const txt: []const u8 = if (ev.edit.text) |ptr| std.mem.span(ptr) else "";
                    input.onTextEditing(txt, ev.edit.start, ev.edit.length);
                }
            },
            .drop_begin => {
                if (self.matchesWindow(ev.drop.windowID)) {
                    input.onDropEvent(.begin, ev.drop.x * self.pixelScaleX(), ev.drop.y * self.pixelScaleY(), "");
                }
            },
            .drop_file => {
                if (self.matchesWindow(ev.drop.windowID)) {
                    const payload: []const u8 = if (ev.drop.data) |ptr| std.mem.span(ptr) else "";
                    input.onDropEvent(.file, ev.drop.x * self.pixelScaleX(), ev.drop.y * self.pixelScaleY(), payload);
                }
            },
            .drop_text => {
                if (self.matchesWindow(ev.drop.windowID)) {
                    const payload: []const u8 = if (ev.drop.data) |ptr| std.mem.span(ptr) else "";
                    input.onDropEvent(.text, ev.drop.x * self.pixelScaleX(), ev.drop.y * self.pixelScaleY(), payload);
                }
            },
            .drop_position => {
                if (self.matchesWindow(ev.drop.windowID)) {
                    input.onDropEvent(.position, ev.drop.x * self.pixelScaleX(), ev.drop.y * self.pixelScaleY(), "");
                }
            },
            .drop_complete => {
                if (self.matchesWindow(ev.drop.windowID)) {
                    input.onDropEvent(.complete, ev.drop.x * self.pixelScaleX(), ev.drop.y * self.pixelScaleY(), "");
                }
            },
            .gamepad_added => {
                _ = input.onGamepadConnected(ev.gdevice.which);
            },
            .gamepad_removed => {
                input.onGamepadDisconnected(ev.gdevice.which);
            },
            .gamepad_button_down => {
                input.onGamepadButton(ev.gbutton.which, ev.gbutton.button, true);
            },
            .gamepad_button_up => {
                input.onGamepadButton(ev.gbutton.which, ev.gbutton.button, false);
            },
            .gamepad_axis_motion => {
                input.onGamepadAxis(ev.gaxis.which, ev.gaxis.axis, ev.gaxis.value);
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

    /// Polls all pending OS/SDL events for a single-window application.
    /// Drains the global SDL event queue; for multi-window apps, use `pollEventsMulti`.
    pub fn pollEvents(self: *SdlWindow, input: *InputState) PollResult {
        input.beginFrame();
        var result: PollResult = .{
            .quit_requested = self.quit_requested,
            .minimized = self.minimized,
        };

        var ev: sdl3.c.Event = undefined;
        while (sdl3.c.SDL_PollEvent(&ev)) {
            const ev_kind: sdl3.c.EventType = @fromBackingInt(@intCast(ev.type));
            if (ev_kind == .gamepad_added) {
                self.openGamepadById(ev.gdevice.which, input);
            } else if (ev_kind == .gamepad_removed) {
                self.closeGamepadById(ev.gdevice.which, input);
            } else if (self.handleEvent(&ev, input, &result)) {
                self.syncMetrics();
            }
        }
        return result;
    }

    fn eventWindowId(ev: *const sdl3.c.Event) ?sdl3.c.WindowID {
        const kind: sdl3.c.EventType = @fromBackingInt(@intCast(ev.type));
        return switch (kind) {
            .quit => null,
            .window_close_requested,
            .window_resized,
            .window_pixel_size_changed,
            .window_display_changed,
            .window_display_scale_changed,
            .window_minimized,
            .window_restored,
            .window_maximized,
            .window_shown,
            .window_focus_lost,
            => if (ev.window.windowID != 0) ev.window.windowID else null,
            .key_down, .key_up => if (ev.key.windowID != 0) ev.key.windowID else null,
            .text_input => if (ev.text.windowID != 0) ev.text.windowID else null,
            .text_editing => if (ev.edit.windowID != 0) ev.edit.windowID else null,
            .drop_begin, .drop_file, .drop_text, .drop_position, .drop_complete => if (ev.drop.windowID != 0) ev.drop.windowID else null,
            .mouse_motion => if (ev.motion.windowID != 0) ev.motion.windowID else null,
            .mouse_button_down, .mouse_button_up => if (ev.button.windowID != 0) ev.button.windowID else null,
            .mouse_wheel => if (ev.wheel.windowID != 0) ev.wheel.windowID else null,
            else => null,
        };
    }

    pub fn dispatchEventMulti(
        ev: *const sdl3.c.Event,
        windows: []*SdlWindow,
        inputs: []*InputState,
        results: []PollResult,
        comptime sync_metrics: bool,
    ) void {
        std.debug.assert(windows.len == inputs.len and windows.len == results.len);
        if (sync_metrics and windows.len > 0) {
            const ev_kind: sdl3.c.EventType = @fromBackingInt(@intCast(ev.type));
            if (ev_kind == .gamepad_added) {
                for (windows, inputs) |w, inp| {
                    w.openGamepadById(ev.gdevice.which, inp);
                }
                return;
            } else if (ev_kind == .gamepad_removed) {
                for (windows, inputs) |w, inp| {
                    w.closeGamepadById(ev.gdevice.which, inp);
                }
                return;
            }
        }
        const target_id = eventWindowId(ev);
        for (windows, inputs, results) |w, inp, *res| {
            if (target_id) |tid| {
                if (w.window_id != 0 and w.window_id != tid) continue;
            }
            if (w.handleEvent(ev, inp, res) and sync_metrics) {
                w.syncMetrics();
            }
        }
    }

    /// Drains the global SDL event queue once and dispatches each event by `windowID`
    /// across all registered windows, broadcasting global `.quit` events to every window.
    pub fn pollEventsMulti(
        windows: []*SdlWindow,
        inputs: []*InputState,
        results: []PollResult,
    ) void {
        std.debug.assert(windows.len == inputs.len and windows.len == results.len);
        for (windows, inputs, results) |w, inp, *res| {
            inp.beginFrame();
            res.* = .{
                .quit_requested = w.quit_requested,
                .minimized = w.minimized,
            };
        }

        var ev: sdl3.c.Event = undefined;
        while (sdl3.c.SDL_PollEvent(&ev)) {
            dispatchEventMulti(&ev, windows, inputs, results, true);
        }
    }
};

var next_mock_window_id: std.atomic.Value(u32) = .init(1);

/// Zero-dependency headless window for automated unit tests and CI verification.
pub const MockWindow = struct {
    window_id: u32 = 0,
    logical_width: u32,
    logical_height: u32,
    pixel_width: u32,
    pixel_height: u32,
    pixel_density: f32 = 1.0,
    minimized: bool = false,
    quit_requested: bool = false,
    title: [:0]const u8 = "MockWindow",
    text_input_active: bool = false,
    text_input_area: desktop.TextInputRect = .{},
    relative_mouse_mode: bool = false,
    mouse_captured: bool = false,
    current_cursor: desktop.CursorShape = .default,
    clipboard_buf: [1024]u8 = @splat(0),
    clipboard_len: usize = 0,
    hit_test_cb: ?desktop.HitTestCallback = null,
    hit_test_ctx: ?*anyopaque = null,
    last_rumble_low: u16 = 0,
    last_rumble_high: u16 = 0,
    last_rumble_ms: u32 = 0,
    mock_dialog_response: desktop.FileDialogResponse = .{ .cancelled = true },

    pub fn init(desc: WindowDesc) !MockWindow {
        const w = @max(desc.width, 1);
        const h = @max(desc.height, 1);
        return .{
            .window_id = next_mock_window_id.fetchAdd(1, .monotonic),
            .logical_width = w,
            .logical_height = h,
            .pixel_width = w,
            .pixel_height = h,
            .title = desc.title,
        };
    }

    pub fn deinit(_: *MockWindow) void {}

    pub fn setTitle(self: *MockWindow, title: [:0]const u8) void {
        self.title = title;
    }

    pub fn startTextInput(self: *MockWindow, rect: ?desktop.TextInputRect) void {
        if (rect) |r| self.text_input_area = r;
        self.text_input_active = true;
    }

    pub fn stopTextInput(self: *MockWindow) void {
        self.text_input_active = false;
    }

    pub fn isTextInputActive(self: *const MockWindow) bool {
        return self.text_input_active;
    }

    pub fn setTextInputArea(self: *MockWindow, rect: desktop.TextInputRect) void {
        self.text_input_area = rect;
    }

    pub fn setClipboardText(self: *MockWindow, text: [:0]const u8) bool {
        const n = @min(text.len, self.clipboard_buf.len);
        @memcpy(self.clipboard_buf[0..n], text[0..n]);
        self.clipboard_len = n;
        return true;
    }

    pub fn hasClipboardText(self: *const MockWindow) bool {
        return self.clipboard_len > 0;
    }

    pub fn getClipboardText(self: *const MockWindow, gpa: std.mem.Allocator) !?[]u8 {
        if (self.clipboard_len == 0) return null;
        return try gpa.dupe(u8, self.clipboard_buf[0..self.clipboard_len]);
    }

    pub fn setCursor(self: *MockWindow, shape: desktop.CursorShape) void {
        self.current_cursor = shape;
    }

    pub fn setRelativeMouseMode(self: *MockWindow, enabled: bool) bool {
        self.relative_mouse_mode = enabled;
        return true;
    }

    pub fn isRelativeMouseMode(self: *const MockWindow) bool {
        return self.relative_mouse_mode;
    }

    pub fn setMouseCapture(self: *MockWindow, enabled: bool) bool {
        self.mouse_captured = enabled;
        return true;
    }

    pub fn setHitTest(self: *MockWindow, callback: ?desktop.HitTestCallback, user_ctx: ?*anyopaque) bool {
        self.hit_test_cb = callback;
        self.hit_test_ctx = user_ctx;
        return true;
    }

    pub fn showOpenFileDialog(
        self: *MockWindow,
        _: []const desktop.FileDialogFilter,
        _: ?[:0]const u8,
        _: bool,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        callback(self.mock_dialog_response, user_ctx);
    }

    pub fn showSaveFileDialog(
        self: *MockWindow,
        _: []const desktop.FileDialogFilter,
        _: ?[:0]const u8,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        callback(self.mock_dialog_response, user_ctx);
    }

    pub fn showOpenFolderDialog(
        self: *MockWindow,
        _: ?[:0]const u8,
        _: bool,
        callback: desktop.FileDialogCallback,
        user_ctx: ?*anyopaque,
    ) void {
        callback(self.mock_dialog_response, user_ctx);
    }

    pub fn rumbleGamepad(self: *MockWindow, _: usize, low_freq: u16, high_freq: u16, duration_ms: u32) bool {
        self.last_rumble_low = low_freq;
        self.last_rumble_high = high_freq;
        self.last_rumble_ms = duration_ms;
        return true;
    }

    pub fn rumbleGamepadTriggers(self: *MockWindow, _: usize, left: u16, right: u16, duration_ms: u32) bool {
        self.last_rumble_low = left;
        self.last_rumble_high = right;
        self.last_rumble_ms = duration_ms;
        return true;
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

    pub fn pollEventsMulti(
        windows: []*MockWindow,
        inputs: []*InputState,
        results: []PollResult,
    ) void {
        std.debug.assert(windows.len == inputs.len and windows.len == results.len);
        for (windows, inputs, results) |w, inp, *res| {
            res.* = w.pollEvents(inp);
        }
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

    var zero_win = try MockWindow.init(.{ .width = 0, .height = 0 });
    defer zero_win.deinit();
    try std.testing.expectEqual(@as(u32, 1), zero_win.logical_width);
    try std.testing.expectEqual(@as(u32, 1), zero_win.logical_height);
    try std.testing.expectEqual(@as(u32, 1), zero_win.pixel_width);
    try std.testing.expectEqual(@as(u32, 1), zero_win.pixel_height);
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

test "SdlWindow.dispatchEventMulti and MockWindow.pollEventsMulti route events per window without dropping" {
    var dummy_a: u8 = 0;
    var dummy_b: u8 = 0;
    var win_a: SdlWindow = .{
        .handle = @ptrCast(&dummy_a),
        .window_id = 101,
        .logical_width = 800,
        .logical_height = 600,
        .pixel_width = 800,
        .pixel_height = 600,
    };
    var win_b: SdlWindow = .{
        .handle = @ptrCast(&dummy_b),
        .window_id = 202,
        .logical_width = 1024,
        .logical_height = 768,
        .pixel_width = 1024,
        .pixel_height = 768,
    };
    var inp_a: InputState = .{};
    var inp_b: InputState = .{};
    inp_a.beginFrame();
    inp_b.beginFrame();
    var windows = [_]*SdlWindow{ &win_a, &win_b };
    var inputs = [_]*InputState{ &inp_a, &inp_b };
    var results = [_]PollResult{ .{}, .{} };

    // Key down targeted at window B does not affect window A.
    var key_b: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    key_b.key = .{
        .type = @backingInt(sdl3.c.EventType.key_down),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 202,
        .which = 1,
        .scancode = @backingInt(input_mod.Key.space),
        .key = 0,
        .mod = 0,
        .raw = 0,
        .down = true,
        .repeat = false,
    };
    SdlWindow.dispatchEventMulti(&key_b, &windows, &inputs, &results, false);
    try std.testing.expect(!inp_a.isKeyDown(.space));
    try std.testing.expect(inp_b.isKeyDown(.space));

    // Close request on window A sets quit only for window A.
    var close_a: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    close_a.window = .{
        .type = @backingInt(sdl3.c.EventType.window_close_requested),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 101,
        .data1 = 0,
        .data2 = 0,
    };
    SdlWindow.dispatchEventMulti(&close_a, &windows, &inputs, &results, false);
    try std.testing.expect(results[0].quit_requested);
    try std.testing.expect(!results[1].quit_requested);

    // Global quit broadcasts to both windows.
    var quit_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    quit_ev.type = @backingInt(sdl3.c.EventType.quit);
    SdlWindow.dispatchEventMulti(&quit_ev, &windows, &inputs, &results, false);
    try std.testing.expect(results[1].quit_requested);

    // MockWindow.pollEventsMulti works identically
    var m1 = try MockWindow.init(.{ .width = 640, .height = 480 });
    defer m1.deinit();
    var m2 = try MockWindow.init(.{ .width = 800, .height = 600 });
    defer m2.deinit();
    m2.quit_requested = true;
    var mi1: InputState = .{};
    var mi2: InputState = .{};
    var m_wins = [_]*MockWindow{ &m1, &m2 };
    var m_inps = [_]*InputState{ &mi1, &mi2 };
    var m_res: [2]PollResult = undefined;
    MockWindow.pollEventsMulti(&m_wins, &m_inps, &m_res);
    try std.testing.expect(!m_res[0].quit_requested);
    try std.testing.expect(m_res[1].quit_requested);
}

test "MockWindow and SdlWindow handle desktop OS integration and text/drop/gamepad events" {
    var mwin = try MockWindow.init(.{ .width = 800, .height = 600, .borderless = true });
    defer mwin.deinit();

    mwin.startTextInput(.{ .x = 10, .y = 20, .width = 200, .height = 30, .cursor_offset = 4 });
    try std.testing.expect(mwin.isTextInputActive());
    mwin.stopTextInput();
    try std.testing.expect(!mwin.isTextInputActive());

    try std.testing.expect(mwin.setClipboardText("Gamique M0.7"));
    try std.testing.expect(mwin.hasClipboardText());
    const clip = (try mwin.getClipboardText(std.testing.allocator)).?;
    defer std.testing.allocator.free(clip);
    try std.testing.expectEqualStrings("Gamique M0.7", clip);

    mwin.setCursor(.resize_ew);
    try std.testing.expectEqual(desktop.CursorShape.resize_ew, mwin.current_cursor);
    try std.testing.expect(mwin.setRelativeMouseMode(true));
    try std.testing.expect(mwin.isRelativeMouseMode());
    try std.testing.expect(mwin.setMouseCapture(true));
    try std.testing.expect(mwin.rumbleGamepad(0, 1000, 2000, 250));
    try std.testing.expectEqual(@as(u16, 1000), mwin.last_rumble_low);

    const mock_paths = [_][]const u8{"scenes/main.gscene"};
    mwin.mock_dialog_response = .{ .paths = &mock_paths, .filter_index = 0 };
    var got_path: bool = false;
    mwin.showOpenFileDialog(&.{.{ .name = "Scene", .pattern = "gscene" }}, null, false, struct {
        fn cb(resp: desktop.FileDialogResponse, ctx: ?*anyopaque) void {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            flag.* = (!resp.cancelled and !resp.failed and resp.paths.len == 1);
        }
    }.cb, &got_path);
    try std.testing.expect(got_path);

    // SdlWindow handles text, drop, and gamepad events without touching live SDL C APIs.
    var dummy: u8 = 0;
    var swin: SdlWindow = .{
        .handle = @ptrCast(&dummy),
        .window_id = 3,
        .logical_width = 800,
        .logical_height = 600,
        .pixel_width = 1600,
        .pixel_height = 1200,
        .pixel_density = 2.0,
    };
    var inp: InputState = .{};
    var res: PollResult = .{};
    inp.beginFrame();

    var txt_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    txt_ev.text = .{
        .type = @backingInt(sdl3.c.EventType.text_input),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 3,
        .text = "abc",
    };
    _ = swin.handleEvent(&txt_ev, &inp, &res);
    try std.testing.expectEqualStrings("abc", inp.textInputSlice()[0].slice());

    var drop_ev: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    drop_ev.drop = .{
        .type = @backingInt(sdl3.c.EventType.drop_file),
        .reserved = 0,
        .timestamp = 0,
        .windowID = 3,
        .x = 50.0,
        .y = 25.0,
        .source = null,
        .data = "model.glb",
    };
    _ = swin.handleEvent(&drop_ev, &inp, &res);
    try std.testing.expectEqualStrings("model.glb", inp.dropEventSlice()[0].data());
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), inp.dropEventSlice()[0].x, 1e-4);

    var gp_add: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    gp_add.gdevice = .{
        .type = @backingInt(sdl3.c.EventType.gamepad_added),
        .reserved = 0,
        .timestamp = 0,
        .which = 9,
    };
    _ = swin.handleEvent(&gp_add, &inp, &res);
    try std.testing.expectEqual(@as(usize, 1), inp.connectedGamepadCount());

    var gp_btn: sdl3.c.Event = std.mem.zeroes(sdl3.c.Event);
    gp_btn.gbutton = .{
        .type = @backingInt(sdl3.c.EventType.gamepad_button_down),
        .reserved = 0,
        .timestamp = 0,
        .which = 9,
        .button = @backingInt(sdl3.c.GamepadButton.south),
        .down = true,
        .padding1 = 0,
        .padding2 = 0,
    };
    _ = swin.handleEvent(&gp_btn, &inp, &res);
    try std.testing.expect(inp.gamepad(0).?.isButtonDown(.south));
}

test "SdlDialogBridge deep-copies >8 filters and default_location and handles >16 paths and OOM" {
    const gpa = std.testing.allocator;

    const Capture = struct {
        called: bool = false,
        failed: bool = false,
        cancelled: bool = false,
        filter_index: i32 = -1,
        path_count: usize = 0,
        first_path_buf: [64]u8 = @splat(0),
        first_path_len: usize = 0,
        last_path_buf: [64]u8 = @splat(0),
        last_path_len: usize = 0,

        fn cb(resp: desktop.FileDialogResponse, raw_ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            self.called = true;
            self.failed = resp.failed;
            self.cancelled = resp.cancelled;
            self.filter_index = resp.filter_index;
            self.path_count = resp.paths.len;
            if (resp.paths.len > 0) {
                const first = resp.paths[0];
                const fn_len = @min(first.len, self.first_path_buf.len);
                @memcpy(self.first_path_buf[0..fn_len], first[0..fn_len]);
                self.first_path_len = fn_len;
                const last = resp.paths[resp.paths.len - 1];
                const ln_len = @min(last.len, self.last_path_buf.len);
                @memcpy(self.last_path_buf[0..ln_len], last[0..ln_len]);
                self.last_path_len = ln_len;
            }
        }
    };

    // 1. Deep-copy >8 filters (10 filters) and default_location; caller buffers mutated immediately.
    var name_bufs: [10][16:0]u8 = undefined;
    var pat_bufs: [10][16:0]u8 = undefined;
    var filters: [10]desktop.FileDialogFilter = undefined;
    var expected_names: [10][16]u8 = undefined;
    var expected_name_lens: [10]usize = undefined;
    var expected_pats: [10][16]u8 = undefined;
    var expected_pat_lens: [10]usize = undefined;
    for (0..10) |i| {
        const n = try std.mem.printSentinel(&name_bufs[i], "Filter {d}", .{i}, 0);
        const p = try std.mem.printSentinel(&pat_bufs[i], "ext{d};all{d}", .{ i, i }, 0);
        @memcpy(expected_names[i][0..n.len], n);
        expected_name_lens[i] = n.len;
        @memcpy(expected_pats[i][0..p.len], p);
        expected_pat_lens[i] = p.len;
        filters[i] = .{ .name = n, .pattern = p };
    }
    var loc_buf: [32:0]u8 = undefined;
    const loc = try std.mem.printSentinel(&loc_buf, "assets/scenes/demo", .{}, 0);

    var cap: Capture = .{};
    const bridge = try SdlDialogBridge.create(gpa, &filters, loc, Capture.cb, &cap);

    // Overwrite all caller-owned buffers to simulate stack frame destruction / reuse.
    for (0..10) |i| {
        @memset(&name_bufs[i], 'X');
        @memset(&pat_bufs[i], 'Y');
    }
    @memset(&loc_buf, 'Z');

    try std.testing.expectEqual(@as(c_int, 10), bridge.filterCount());
    const c_filters = bridge.filtersPtr().?;
    for (0..10) |i| {
        try std.testing.expectEqualStrings(
            expected_names[i][0..expected_name_lens[i]],
            std.mem.span(c_filters[i].name),
        );
        try std.testing.expectEqualStrings(
            expected_pats[i][0..expected_pat_lens[i]],
            std.mem.span(c_filters[i].pattern),
        );
    }
    try std.testing.expectEqualStrings("assets/scenes/demo", std.mem.span(bridge.defaultLocationPtr().?));

    // Invoke with 20 paths (> 16 stack fast-path).
    var path_storage: [20][32:0]u8 = undefined;
    var path_list: [20:null]?[*:0]const u8 = @splat(null);
    for (0..20) |i| {
        const s = try std.mem.printSentinel(&path_storage[i], "dir/file_{d}.gscene", .{i}, 0);
        path_list[i] = s.ptr;
    }
    SdlDialogBridge.invoke(bridge, &path_list, 3);
    try std.testing.expect(cap.called);
    try std.testing.expect(!cap.failed);
    try std.testing.expect(!cap.cancelled);
    try std.testing.expectEqual(@as(i32, 3), cap.filter_index);
    try std.testing.expectEqual(@as(usize, 20), cap.path_count);
    try std.testing.expectEqualStrings("dir/file_0.gscene", cap.first_path_buf[0..cap.first_path_len]);
    try std.testing.expectEqualStrings("dir/file_19.gscene", cap.last_path_buf[0..cap.last_path_len]);

    // 2. Null filelist reports failed = true.
    cap = .{};
    const bridge_fail = try SdlDialogBridge.create(gpa, &.{}, null, Capture.cb, &cap);
    SdlDialogBridge.invoke(bridge_fail, null, -1);
    try std.testing.expect(cap.called);
    try std.testing.expect(cap.failed);
    try std.testing.expect(!cap.cancelled);

    // 3. Empty filelist reports cancelled = true.
    cap = .{};
    const bridge_cancel = try SdlDialogBridge.create(gpa, &.{}, null, Capture.cb, &cap);
    var empty_list: [0:null]?[*:0]const u8 = .{};
    SdlDialogBridge.invoke(bridge_cancel, &empty_list, 0);
    try std.testing.expect(cap.called);
    try std.testing.expect(!cap.failed);
    try std.testing.expect(cap.cancelled);

    // 4. OOM during >16 path list allocation reports failed = true and leaks nothing.
    var invoke_fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
    cap = .{};
    const bridge_oom_paths = try SdlDialogBridge.create(invoke_fa.allocator(), &.{}, null, Capture.cb, &cap);
    invoke_fa.fail_index = invoke_fa.alloc_index;
    SdlDialogBridge.invoke(bridge_oom_paths, &path_list, 1);
    try std.testing.expect(cap.called);
    try std.testing.expect(cap.failed);
    try std.testing.expectEqual(@as(usize, 0), cap.path_count);

    // 5. OOM sweep across every allocation inside SdlDialogBridge.create.
    const oom_filters = [_]desktop.FileDialogFilter{
        .{ .name = "Scene", .pattern = "gscene" },
        .{ .name = "Prefab", .pattern = "gprefab" },
        .{ .name = "All", .pattern = "*" },
    };
    var fail_idx: usize = 0;
    while (true) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        if (SdlDialogBridge.create(fa.allocator(), &oom_filters, "assets/scenes", Capture.cb, &cap)) |b| {
            b.destroy();
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        if (fail_idx > 64) return error.TestUnexpectedResult;
    }
}
