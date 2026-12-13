//! Zero-allocation per-frame snapshot input state (keyboard & mouse).
//!
//! `Key` values match USB HID / `SDL_Scancode` integers directly so translation
//! from SDL3 events is a zero-cost cast.

const std = @import("std");

pub const Key = enum(u16) {
    unknown = 0,
    a = 4,
    b = 5,
    c = 6,
    d = 7,
    e = 8,
    f = 9,
    g = 10,
    h = 11,
    i = 12,
    j = 13,
    k = 14,
    l = 15,
    m = 16,
    n = 17,
    o = 18,
    p = 19,
    q = 20,
    r = 21,
    s = 22,
    t = 23,
    u = 24,
    v = 25,
    w = 26,
    x = 27,
    y = 28,
    z = 29,
    num_1 = 30,
    num_2 = 31,
    num_3 = 32,
    num_4 = 33,
    num_5 = 34,
    num_6 = 35,
    num_7 = 36,
    num_8 = 37,
    num_9 = 38,
    num_0 = 39,
    enter = 40,
    escape = 41,
    backspace = 42,
    tab = 43,
    space = 44,
    f1 = 58,
    f2 = 59,
    f3 = 60,
    f4 = 61,
    f5 = 62,
    f6 = 63,
    f7 = 64,
    f8 = 65,
    f9 = 66,
    f10 = 67,
    f11 = 68,
    f12 = 69,
    right = 79,
    left = 80,
    down = 81,
    up = 82,
    lctrl = 224,
    lshift = 225,
    lalt = 226,
    rctrl = 228,
    rshift = 229,
    ralt = 230,
    _,
};

pub const MouseButton = enum(u8) {
    left = 1,
    middle = 2,
    right = 3,
    x1 = 4,
    x2 = 5,
    _,
};

pub const InputState = struct {
    pub const max_keys = 512;
    pub const max_mouse_buttons = 8;

    keys_down: std.bit_set.StaticBitSet(max_keys) = .empty,
    keys_prev: std.bit_set.StaticBitSet(max_keys) = .empty,
    mouse_down: std.bit_set.StaticBitSet(max_mouse_buttons) = .empty,
    mouse_prev: std.bit_set.StaticBitSet(max_mouse_buttons) = .empty,

    mouse_x: f32 = 0.0,
    mouse_y: f32 = 0.0,
    mouse_dx: f32 = 0.0,
    mouse_dy: f32 = 0.0,
    scroll_x: f32 = 0.0,
    scroll_y: f32 = 0.0,

    /// Advances previous-frame bitsets and zeroes per-frame deltas before polling events.
    pub fn beginFrame(self: *InputState) void {
        self.keys_prev = self.keys_down;
        self.mouse_prev = self.mouse_down;
        self.mouse_dx = 0.0;
        self.mouse_dy = 0.0;
        self.scroll_x = 0.0;
        self.scroll_y = 0.0;
    }

    pub fn onKeyEvent(self: *InputState, scancode: u32, down: bool) void {
        if (scancode < max_keys) {
            self.keys_down.setValue(scancode, down);
        }
    }

    pub fn setMousePos(self: *InputState, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
    }

    pub fn onMouseMove(self: *InputState, x: f32, y: f32, dx: f32, dy: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_dx += dx;
        self.mouse_dy += dy;
    }

    /// Releases all currently held keys and mouse buttons (e.g. on OS focus loss or
    /// window minimization) so inputs do not remain stuck after Alt+Tab.
    pub fn onFocusLost(self: *InputState) void {
        self.keys_down = .empty;
        self.mouse_down = .empty;
        self.mouse_dx = 0.0;
        self.mouse_dy = 0.0;
    }

    pub fn onMouseButton(self: *InputState, button: u8, down: bool) void {
        if (button < max_mouse_buttons) {
            self.mouse_down.setValue(button, down);
        }
    }

    pub fn onMouseWheel(self: *InputState, sx: f32, sy: f32) void {
        self.scroll_x += sx;
        self.scroll_y += sy;
    }

    pub inline fn isKeyDown(self: *const InputState, key: Key) bool {
        const idx = @backingInt(key);
        return idx < max_keys and self.keys_down.isSet(idx);
    }

    pub inline fn isKeyJustPressed(self: *const InputState, key: Key) bool {
        const idx = @backingInt(key);
        return idx < max_keys and self.keys_down.isSet(idx) and !self.keys_prev.isSet(idx);
    }

    pub inline fn isKeyJustReleased(self: *const InputState, key: Key) bool {
        const idx = @backingInt(key);
        return idx < max_keys and !self.keys_down.isSet(idx) and self.keys_prev.isSet(idx);
    }

    pub inline fn isMouseDown(self: *const InputState, button: MouseButton) bool {
        const idx = @backingInt(button);
        return idx < max_mouse_buttons and self.mouse_down.isSet(idx);
    }

    pub inline fn isMouseJustPressed(self: *const InputState, button: MouseButton) bool {
        const idx = @backingInt(button);
        return idx < max_mouse_buttons and self.mouse_down.isSet(idx) and !self.mouse_prev.isSet(idx);
    }

    pub inline fn isMouseJustReleased(self: *const InputState, button: MouseButton) bool {
        const idx = @backingInt(button);
        return idx < max_mouse_buttons and !self.mouse_down.isSet(idx) and self.mouse_prev.isSet(idx);
    }
};

test "InputState tracks just_pressed, down, and just_released across frames" {
    var input: InputState = .{};

    // Frame 1: key pressed
    input.beginFrame();
    input.onKeyEvent(@backingInt(Key.space), true);
    try std.testing.expect(input.isKeyJustPressed(.space));
    try std.testing.expect(input.isKeyDown(.space));
    try std.testing.expect(!input.isKeyJustReleased(.space));

    // Frame 2: key held
    input.beginFrame();
    try std.testing.expect(!input.isKeyJustPressed(.space));
    try std.testing.expect(input.isKeyDown(.space));

    // Frame 3: key released
    input.beginFrame();
    input.onKeyEvent(@backingInt(Key.space), false);
    try std.testing.expect(!input.isKeyDown(.space));
    try std.testing.expect(input.isKeyJustReleased(.space));

    // Mouse button press -> hold -> release
    input.beginFrame();
    input.onMouseButton(@backingInt(MouseButton.right), true);
    try std.testing.expect(input.isMouseJustPressed(.right));
    try std.testing.expect(input.isMouseDown(.right));
    try std.testing.expect(!input.isMouseJustReleased(.right));

    input.beginFrame();
    try std.testing.expect(!input.isMouseJustPressed(.right));
    try std.testing.expect(input.isMouseDown(.right));
    try std.testing.expect(!input.isMouseJustReleased(.right));

    input.beginFrame();
    input.onMouseButton(@backingInt(MouseButton.right), false);
    try std.testing.expect(!input.isMouseDown(.right));
    try std.testing.expect(input.isMouseJustReleased(.right));
}

test "InputState onFocusLost releases held keys and mouse buttons cleanly" {
    var input: InputState = .{};

    input.beginFrame();
    input.onKeyEvent(@backingInt(Key.w), true);
    input.onMouseButton(@backingInt(MouseButton.left), true);
    input.onMouseMove(100.0, 200.0, 12.0, -5.0);
    try std.testing.expect(input.isKeyDown(.w));
    try std.testing.expect(input.isMouseDown(.left));

    input.beginFrame();
    input.onFocusLost();
    try std.testing.expect(!input.isKeyDown(.w));
    try std.testing.expect(input.isKeyJustReleased(.w));
    try std.testing.expect(!input.isMouseDown(.left));
    try std.testing.expect(input.isMouseJustReleased(.left));
    try std.testing.expectEqual(@as(f32, 0.0), input.mouse_dx);
    try std.testing.expectEqual(@as(f32, 0.0), input.mouse_dy);
}
