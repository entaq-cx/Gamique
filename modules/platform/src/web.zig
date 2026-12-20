//! Exploratory Web/WASM Platform Window & `requestAnimationFrame` MainLoopRunner.
//!
//! Provides a canvas-backed `WebWindow` matching `SdlWindow` and `MockWindow`'s
//! exact API contract, plus `MainLoopRunner(State)` to bridge Gamique's
//! user-owned `while (app.beginFrame())` loop onto Emscripten's callback loop.

const std = @import("std");
const builtin = @import("builtin");
const input_mod = @import("input.zig");
const window_mod = @import("window.zig");
const desktop = @import("desktop.zig");

pub const InputState = input_mod.InputState;
pub const WindowDesc = window_mod.WindowDesc;
pub const PollResult = window_mod.PollResult;

extern "c" fn emscripten_set_main_loop_arg(
    func: *const fn (?*anyopaque) callconv(.c) void,
    arg: ?*anyopaque,
    fps: c_int,
    simulate_infinite_loop: c_int,
) void;
extern "c" fn emscripten_cancel_main_loop() void;

pub const DomEvent = union(enum) {
    key: struct { scancode: u32, down: bool },
    mouse_move: struct { x: f32, y: f32, dx: f32, dy: f32 },
    mouse_button: struct { button: u8, down: bool },
    mouse_wheel: struct { sx: f32, sy: f32 },
    focus_lost: void,
};

var next_web_window_id: std.atomic.Value(u32) = .init(1);

pub const WebWindow = struct {
    pub const max_queued_events: usize = 256;

    window_id: u32 = 0,
    logical_width: u32,
    logical_height: u32,
    pixel_width: u32,
    pixel_height: u32,
    pixel_density: f32 = 1.0,
    minimized: bool = false,
    quit_requested: bool = false,
    resized_pending: bool = false,
    title: [:0]const u8 = "Gamique Web",
    canvas_selector: [:0]const u8 = "#canvas",
    event_queue: [max_queued_events]DomEvent = undefined,
    event_head: usize = 0,
    event_count: usize = 0,
    dropped_events: u64 = 0,

    pub fn init(desc: WindowDesc) !WebWindow {
        var wid = next_web_window_id.fetchAdd(1, .monotonic);
        if (wid == 0) wid = next_web_window_id.fetchAdd(1, .monotonic);
        return .{
            .window_id = wid,
            .logical_width = @max(desc.width, 1),
            .logical_height = @max(desc.height, 1),
            .pixel_width = @max(desc.width, 1),
            .pixel_height = @max(desc.height, 1),
            .title = desc.title,
        };
    }

    pub fn deinit(_: *WebWindow) void {}

    pub fn setTitle(self: *WebWindow, title: [:0]const u8) void {
        self.title = title;
    }

    pub fn startTextInput(_: *WebWindow, _: ?desktop.TextInputRect) void {}
    pub fn stopTextInput(_: *WebWindow) void {}
    pub fn isTextInputActive(_: *const WebWindow) bool {
        return false;
    }
    pub fn setTextInputArea(_: *WebWindow, _: desktop.TextInputRect) void {}
    pub fn setClipboardText(_: *WebWindow, _: [:0]const u8) bool {
        return false;
    }
    pub fn hasClipboardText(_: *const WebWindow) bool {
        return false;
    }
    pub fn getClipboardText(_: *const WebWindow, _: std.mem.Allocator) !?[]u8 {
        return null;
    }
    pub fn setCursor(_: *WebWindow, _: desktop.CursorShape) void {}
    pub fn setRelativeMouseMode(_: *WebWindow, _: bool) bool {
        return false;
    }
    pub fn isRelativeMouseMode(_: *const WebWindow) bool {
        return false;
    }
    pub fn setMouseCapture(_: *WebWindow, _: bool) bool {
        return false;
    }
    pub fn setHitTest(_: *WebWindow, _: ?desktop.HitTestCallback, _: ?*anyopaque) bool {
        return false;
    }
    pub fn showOpenFileDialog(_: *WebWindow, _: []const desktop.FileDialogFilter, _: ?[:0]const u8, _: bool, cb: desktop.FileDialogCallback, ctx: ?*anyopaque) void {
        cb(.{ .cancelled = true }, ctx);
    }
    pub fn showSaveFileDialog(_: *WebWindow, _: []const desktop.FileDialogFilter, _: ?[:0]const u8, cb: desktop.FileDialogCallback, ctx: ?*anyopaque) void {
        cb(.{ .cancelled = true }, ctx);
    }
    pub fn showOpenFolderDialog(_: *WebWindow, _: ?[:0]const u8, _: bool, cb: desktop.FileDialogCallback, ctx: ?*anyopaque) void {
        cb(.{ .cancelled = true }, ctx);
    }
    pub fn rumbleGamepad(_: *WebWindow, _: usize, _: u16, _: u16, _: u32) bool {
        return false;
    }
    pub fn rumbleGamepadTriggers(_: *WebWindow, _: usize, _: u16, _: u16, _: u32) bool {
        return false;
    }

    pub fn notifyResize(self: *WebWindow, logical_w: u32, logical_h: u32, dpr: f32) void {
        const clamped_dpr: f32 = if (std.math.isFinite(dpr) and dpr > 0.0)
            std.math.clamp(dpr, 0.25, 16.0)
        else
            1.0;
        self.logical_width = @max(logical_w, 1);
        self.logical_height = @max(logical_h, 1);
        self.pixel_density = clamped_dpr;
        const raw_pw: f64 = @as(f64, @floatFromInt(self.logical_width)) * @as(f64, clamped_dpr);
        const raw_ph: f64 = @as(f64, @floatFromInt(self.logical_height)) * @as(f64, clamped_dpr);
        self.pixel_width = @intFromFloat(std.math.clamp(@round(raw_pw), 1.0, 65536.0));
        self.pixel_height = @intFromFloat(std.math.clamp(@round(raw_ph), 1.0, 65536.0));
        self.resized_pending = true;
    }

    pub fn pushEvent(self: *WebWindow, ev: DomEvent) void {
        if (self.event_count > 0) {
            const tail_idx = (self.event_head + self.event_count - 1) % max_queued_events;
            switch (ev) {
                .mouse_move => |mm| switch (self.event_queue[tail_idx]) {
                    .mouse_move => |*prev| {
                        prev.x = mm.x;
                        prev.y = mm.y;
                        prev.dx += mm.dx;
                        prev.dy += mm.dy;
                        return;
                    },
                    else => {},
                },
                .mouse_wheel => |mw| switch (self.event_queue[tail_idx]) {
                    .mouse_wheel => |*prev| {
                        prev.sx += mw.sx;
                        prev.sy += mw.sy;
                        return;
                    },
                    else => {},
                },
                else => {},
            }
        }
        if (self.event_count == max_queued_events) {
            self.event_head = (self.event_head + 1) % max_queued_events;
            self.event_count -= 1;
            self.dropped_events += 1;
        }
        const write_idx = (self.event_head + self.event_count) % max_queued_events;
        self.event_queue[write_idx] = ev;
        self.event_count += 1;
    }

    pub fn pushKeyEvent(self: *WebWindow, scancode: u32, down: bool) void {
        self.pushEvent(.{ .key = .{ .scancode = scancode, .down = down } });
    }

    pub fn pushMouseMove(self: *WebWindow, x: f32, y: f32, dx: f32, dy: f32) void {
        self.pushEvent(.{ .mouse_move = .{ .x = x, .y = y, .dx = dx, .dy = dy } });
    }

    pub fn pushMouseButton(self: *WebWindow, button: u8, down: bool) void {
        self.pushEvent(.{ .mouse_button = .{ .button = button, .down = down } });
    }

    pub fn pushMouseWheel(self: *WebWindow, sx: f32, sy: f32) void {
        self.pushEvent(.{ .mouse_wheel = .{ .sx = sx, .sy = sy } });
    }

    pub fn pushFocusLost(self: *WebWindow) void {
        self.pushEvent(.focus_lost);
    }

    pub inline fn queuedEventCount(self: *const WebWindow) usize {
        return self.event_count;
    }

    pub fn pixelScaleX(self: *const WebWindow) f32 {
        if (self.logical_width > 0 and self.pixel_width > 0) {
            return @as(f32, @floatFromInt(self.pixel_width)) / @as(f32, @floatFromInt(self.logical_width));
        }
        return self.pixel_density;
    }

    pub fn pixelScaleY(self: *const WebWindow) f32 {
        if (self.logical_height > 0 and self.pixel_height > 0) {
            return @as(f32, @floatFromInt(self.pixel_height)) / @as(f32, @floatFromInt(self.logical_height));
        }
        return self.pixel_density;
    }

    pub fn pollEvents(self: *WebWindow, input: *InputState) PollResult {
        input.beginFrame();
        var i: usize = 0;
        while (i < self.event_count) : (i += 1) {
            const idx = (self.event_head + i) % max_queued_events;
            switch (self.event_queue[idx]) {
                .key => |k| input.onKeyEvent(k.scancode, k.down),
                .mouse_move => |mm| input.onMouseMove(mm.x, mm.y, mm.dx, mm.dy),
                .mouse_button => |mb| input.onMouseButton(mb.button, mb.down),
                .mouse_wheel => |mw| input.onMouseWheel(mw.sx, mw.sy),
                .focus_lost => input.onFocusLost(),
            }
        }
        self.event_head = 0;
        self.event_count = 0;
        const resized = self.resized_pending;
        self.resized_pending = false;
        return .{
            .quit_requested = self.quit_requested,
            .resized = resized,
            .minimized = self.minimized,
        };
    }

    pub fn pollEventsMulti(
        windows: []*WebWindow,
        inputs: []*InputState,
        results: []PollResult,
    ) void {
        std.debug.assert(windows.len == inputs.len and windows.len == results.len);
        for (windows, inputs, results) |w, inp, *res| {
            res.* = w.pollEvents(inp);
        }
    }
};

/// Bridges a synchronous `stepFn(*State) bool` onto Emscripten's `requestAnimationFrame`
/// loop on Web targets and a normal `while` loop on desktop targets.
pub fn MainLoopRunner(comptime State: type) type {
    return struct {
        pub fn run(state: *State, comptime stepFn: fn (*State) bool) void {
            if (comptime builtin.os.tag == .emscripten) {
                const Trampoline = struct {
                    fn tick(raw: ?*anyopaque) callconv(.c) void {
                        const s: *State = @ptrCast(@alignCast(raw.?));
                        if (!stepFn(s)) {
                            emscripten_cancel_main_loop();
                        }
                    }
                };
                emscripten_set_main_loop_arg(Trampoline.tick, state, 0, 1);
            } else {
                while (stepFn(state)) {}
            }
        }
    };
}

test "WebWindow matches Window contract and MainLoopRunner runs natively" {
    var win = try WebWindow.init(.{ .title = "Web Test", .width = 800, .height = 600 });
    defer win.deinit();

    var input: InputState = .{};
    win.notifyResize(1024, 768, 2.0);
    const res = win.pollEvents(&input);
    try std.testing.expect(res.resized);
    try std.testing.expectEqual(@as(u32, 2048), win.pixel_width);
    try std.testing.expectEqual(@as(u32, 1536), win.pixel_height);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), win.pixelScaleX(), 1e-4);

    const LoopState = struct { frames: u32 = 0 };
    var st: LoopState = .{};
    MainLoopRunner(LoopState).run(&st, struct {
        fn step(s: *LoopState) bool {
            s.frames += 1;
            return s.frames < 5;
        }
    }.step);
    try std.testing.expectEqual(@as(u32, 5), st.frames);
}

test "WebWindow buffers async DOM input across pollEvents and safely clamps extreme DPR/resize values" {
    var win = try WebWindow.init(.{ .title = "Web Input Test", .width = 800, .height = 600 });
    defer win.deinit();
    var input: InputState = .{};

    // Async events arrive between animation frames
    win.pushKeyEvent(@backingInt(input_mod.Key.space), true);
    win.pushMouseButton(@backingInt(input_mod.MouseButton.left), true);
    win.pushMouseMove(100.0, 200.0, 5.0, -3.0);
    win.pushMouseMove(110.0, 204.0, 10.0, 4.0); // coalesced into previous move
    win.pushMouseWheel(0.0, 1.5);
    win.pushMouseWheel(0.5, 2.0); // coalesced
    try std.testing.expectEqual(@as(usize, 4), win.queuedEventCount());

    _ = win.pollEvents(&input);
    try std.testing.expectEqual(@as(usize, 0), win.queuedEventCount());
    try std.testing.expect(input.isKeyJustPressed(.space));
    try std.testing.expect(input.isMouseJustPressed(.left));
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), input.mouse_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 15.0), input.mouse_dx, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), input.mouse_dy, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), input.scroll_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), input.scroll_y, 1e-4);

    // Next frame clears transient deltas/just_pressed while keeping held state
    _ = win.pollEvents(&input);
    try std.testing.expect(!input.isKeyJustPressed(.space));
    try std.testing.expect(input.isKeyDown(.space));
    try std.testing.expectEqual(@as(f32, 0.0), input.mouse_dx);
    try std.testing.expectEqual(@as(f32, 0.0), input.scroll_y);

    // Focus loss releases held keys/buttons
    win.pushFocusLost();
    _ = win.pollEvents(&input);
    try std.testing.expect(!input.isKeyDown(.space));
    try std.testing.expect(input.isKeyJustReleased(.space));
    try std.testing.expect(!input.isMouseDown(.left));

    // Ring overflow drops oldest and preserves newest event
    for (0..WebWindow.max_queued_events + 5) |i| {
        win.pushKeyEvent(@intCast(i % 256), (i & 1) == 0);
    }
    try std.testing.expectEqual(WebWindow.max_queued_events, win.queuedEventCount());
    try std.testing.expectEqual(@as(u64, 5), win.dropped_events);
    _ = win.pollEvents(&input);

    // Extreme/malformed resize and DPR values must never panic
    const bad_dprs = [_]f32{ 0.0, -2.0, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1000.0, 0.01 };
    for (bad_dprs) |dpr| {
        win.notifyResize(0, std.math.maxInt(u32), dpr);
        try std.testing.expect(win.pixel_width >= 1 and win.pixel_width <= 65536);
        try std.testing.expect(win.pixel_height >= 1 and win.pixel_height <= 65536);
        try std.testing.expect(win.pixel_density >= 0.25 and win.pixel_density <= 16.0);
    }
}
