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
    home = 74,
    page_up = 75,
    delete = 76,
    end = 77,
    page_down = 78,
    right = 79,
    left = 80,
    down = 81,
    up = 82,
    kp_enter = 88,
    lctrl = 224,
    lshift = 225,
    lalt = 226,
    lsuper = 227,
    rctrl = 228,
    rshift = 229,
    ralt = 230,
    rsuper = 231,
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

pub const GamepadButton = enum(u8) {
    south = 0,
    east = 1,
    west = 2,
    north = 3,
    back = 4,
    guide = 5,
    start = 6,
    left_stick = 7,
    right_stick = 8,
    left_shoulder = 9,
    right_shoulder = 10,
    dpad_up = 11,
    dpad_down = 12,
    dpad_left = 13,
    dpad_right = 14,
    misc1 = 15,
    _,

    pub const max_count: usize = 32;
};

pub const GamepadAxis = enum(u8) {
    left_x = 0,
    left_y = 1,
    right_x = 2,
    right_y = 3,
    left_trigger = 4,
    right_trigger = 5,

    pub const count: usize = 6;
};

pub fn normalizeGamepadAxis(axis: GamepadAxis, raw: i16) f32 {
    return switch (axis) {
        .left_trigger, .right_trigger => if (raw <= 0) 0.0 else std.math.clamp(@as(f32, @floatFromInt(raw)) / 32767.0, 0.0, 1.0),
        else => if (raw >= 0)
            std.math.clamp(@as(f32, @floatFromInt(raw)) / 32767.0, -1.0, 1.0)
        else
            std.math.clamp(@as(f32, @floatFromInt(raw)) / 32768.0, -1.0, 1.0),
    };
}

pub const GamepadState = struct {
    connected: bool = false,
    instance_id: u32 = 0,
    buttons_down: std.bit_set.StaticBitSet(GamepadButton.max_count) = .empty,
    buttons_prev: std.bit_set.StaticBitSet(GamepadButton.max_count) = .empty,
    axes: [GamepadAxis.count]f32 = @splat(0.0),

    pub fn beginFrame(self: *GamepadState) void {
        self.buttons_prev = self.buttons_down;
    }

    pub fn clear(self: *GamepadState) void {
        self.buttons_down = .empty;
        self.axes = @splat(0.0);
    }

    pub inline fn isButtonDown(self: *const GamepadState, btn: GamepadButton) bool {
        const idx = @backingInt(btn);
        return self.connected and idx < GamepadButton.max_count and self.buttons_down.isSet(idx);
    }

    pub inline fn isButtonJustPressed(self: *const GamepadState, btn: GamepadButton) bool {
        const idx = @backingInt(btn);
        return self.connected and idx < GamepadButton.max_count and self.buttons_down.isSet(idx) and !self.buttons_prev.isSet(idx);
    }

    pub inline fn isButtonJustReleased(self: *const GamepadState, btn: GamepadButton) bool {
        const idx = @backingInt(btn);
        return self.connected and idx < GamepadButton.max_count and !self.buttons_down.isSet(idx) and self.buttons_prev.isSet(idx);
    }

    pub inline fn axis(self: *const GamepadState, a: GamepadAxis) f32 {
        if (!self.connected) return 0.0;
        return self.axes[@backingInt(a)];
    }
};

pub const TextInputEvent = struct {
    buf: [128]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromSlice(text: []const u8) TextInputEvent {
        var ev: TextInputEvent = .{};
        const n = @min(text.len, ev.buf.len);
        if (n > 0) @memcpy(ev.buf[0..n], text[0..n]);
        ev.len = @intCast(n);
        return ev;
    }

    pub inline fn slice(self: *const TextInputEvent) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const TextEditingEvent = struct {
    buf: [128]u8 = @splat(0),
    len: u8 = 0,
    start: i32 = 0,
    length: i32 = 0,

    pub fn fromSlice(text: []const u8, start: i32, length: i32) TextEditingEvent {
        var ev: TextEditingEvent = .{ .start = start, .length = length };
        const n = @min(text.len, ev.buf.len);
        if (n > 0) @memcpy(ev.buf[0..n], text[0..n]);
        ev.len = @intCast(n);
        return ev;
    }

    pub inline fn slice(self: *const TextEditingEvent) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const DropEventKind = enum(u8) {
    begin = 0,
    file = 1,
    text = 2,
    position = 3,
    complete = 4,
};

pub const DropEvent = struct {
    kind: DropEventKind = .begin,
    x: f32 = 0.0,
    y: f32 = 0.0,
    buf: [512]u8 = @splat(0),
    len: u16 = 0,

    pub fn init(kind: DropEventKind, x: f32, y: f32, payload: []const u8) DropEvent {
        var ev: DropEvent = .{ .kind = kind, .x = x, .y = y };
        const n = @min(payload.len, ev.buf.len);
        if (n > 0) @memcpy(ev.buf[0..n], payload[0..n]);
        ev.len = @intCast(n);
        return ev;
    }

    pub inline fn data(self: *const DropEvent) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const InputState = struct {
    pub const max_keys = 512;
    pub const max_mouse_buttons = 8;
    pub const max_gamepads = 4;
    pub const max_text_events = 16;
    pub const max_drop_events = 16;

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

    gamepads: [max_gamepads]GamepadState = @splat(.{}),

    text_inputs: [max_text_events]TextInputEvent = undefined,
    text_input_count: usize = 0,
    text_editing: ?TextEditingEvent = null,
    text_editing_updated: bool = false,

    drop_events: [max_drop_events]DropEvent = undefined,
    drop_event_count: usize = 0,

    /// Advances previous-frame bitsets and zeroes per-frame deltas before polling events.
    pub fn beginFrame(self: *InputState) void {
        self.keys_prev = self.keys_down;
        self.mouse_prev = self.mouse_down;
        for (&self.gamepads) |*gp| gp.beginFrame();
        self.mouse_dx = 0.0;
        self.mouse_dy = 0.0;
        self.scroll_x = 0.0;
        self.scroll_y = 0.0;
        self.text_input_count = 0;
        self.text_editing_updated = false;
        self.drop_event_count = 0;
    }

    pub fn onTextInput(self: *InputState, utf8_text: []const u8) void {
        if (utf8_text.len == 0 or self.text_input_count >= max_text_events) return;
        self.text_inputs[self.text_input_count] = TextInputEvent.fromSlice(utf8_text);
        self.text_input_count += 1;
    }

    pub fn onTextEditing(self: *InputState, utf8_text: []const u8, start: i32, length: i32) void {
        if (utf8_text.len == 0) {
            self.text_editing = null;
        } else {
            self.text_editing = TextEditingEvent.fromSlice(utf8_text, start, length);
        }
        self.text_editing_updated = true;
    }

    pub fn onDropEvent(self: *InputState, kind: DropEventKind, x: f32, y: f32, payload: []const u8) void {
        if (self.drop_event_count >= max_drop_events) return;
        self.drop_events[self.drop_event_count] = DropEvent.init(kind, x, y, payload);
        self.drop_event_count += 1;
    }

    pub inline fn textInputSlice(self: *const InputState) []const TextInputEvent {
        return self.text_inputs[0..self.text_input_count];
    }

    pub inline fn dropEventSlice(self: *const InputState) []const DropEvent {
        return self.drop_events[0..self.drop_event_count];
    }

    pub fn findGamepadSlot(self: *const InputState, instance_id: u32) ?usize {
        for (self.gamepads, 0..) |gp, i| {
            if (gp.connected and gp.instance_id == instance_id) return i;
        }
        return null;
    }

    pub fn onGamepadConnected(self: *InputState, instance_id: u32) ?usize {
        if (self.findGamepadSlot(instance_id)) |slot| return slot;
        for (&self.gamepads, 0..) |*gp, i| {
            if (!gp.connected) {
                gp.* = .{ .connected = true, .instance_id = instance_id };
                return i;
            }
        }
        return null;
    }

    pub fn onGamepadDisconnected(self: *InputState, instance_id: u32) void {
        if (self.findGamepadSlot(instance_id)) |slot| {
            self.gamepads[slot] = .{};
        }
    }

    pub fn onGamepadButton(self: *InputState, instance_id: u32, button: u8, down: bool) void {
        const slot = self.findGamepadSlot(instance_id) orelse self.onGamepadConnected(instance_id) orelse return;
        if (button < GamepadButton.max_count) {
            self.gamepads[slot].buttons_down.setValue(button, down);
        }
    }

    pub fn onGamepadAxis(self: *InputState, instance_id: u32, axis_idx: u8, raw_value: i16) void {
        if (axis_idx >= GamepadAxis.count) return;
        const slot = self.findGamepadSlot(instance_id) orelse self.onGamepadConnected(instance_id) orelse return;
        const axis_enum: GamepadAxis = @fromBackingInt(axis_idx);
        self.gamepads[slot].axes[axis_idx] = normalizeGamepadAxis(axis_enum, raw_value);
    }

    pub inline fn gamepad(self: *const InputState, slot: usize) ?*const GamepadState {
        if (slot >= max_gamepads or !self.gamepads[slot].connected) return null;
        return &self.gamepads[slot];
    }

    pub inline fn connectedGamepadCount(self: *const InputState) usize {
        var n: usize = 0;
        for (self.gamepads) |gp| {
            if (gp.connected) n += 1;
        }
        return n;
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
        for (&self.gamepads) |*gp| gp.clear();
        self.mouse_dx = 0.0;
        self.mouse_dy = 0.0;
        if (self.text_editing != null) {
            self.text_editing = null;
            self.text_editing_updated = true;
        }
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

test "InputState tracks UTF-8 text input, IME editing, drop events, and gamepads" {
    var input: InputState = .{};
    input.beginFrame();
    input.onTextInput("Hello");
    input.onTextInput("世界");
    input.onTextEditing("ni", 0, 2);
    input.onDropEvent(.file, 120.0, 240.0, "assets/hero.gprefab");

    try std.testing.expectEqual(@as(usize, 2), input.textInputSlice().len);
    try std.testing.expectEqualStrings("Hello", input.textInputSlice()[0].slice());
    try std.testing.expectEqualStrings("世界", input.textInputSlice()[1].slice());
    try std.testing.expect(input.text_editing != null);
    try std.testing.expectEqualStrings("ni", input.text_editing.?.slice());
    try std.testing.expectEqual(@as(usize, 1), input.dropEventSlice().len);
    try std.testing.expectEqualStrings("assets/hero.gprefab", input.dropEventSlice()[0].data());

    // Gamepad connect, button press, axis normalize, disconnect
    const slot = input.onGamepadConnected(42).?;
    try std.testing.expectEqual(@as(usize, 1), input.connectedGamepadCount());
    input.onGamepadButton(42, @backingInt(GamepadButton.south), true);
    input.onGamepadAxis(42, @backingInt(GamepadAxis.left_x), -32768);
    input.onGamepadAxis(42, @backingInt(GamepadAxis.right_trigger), 16384);
    try std.testing.expect(input.gamepad(slot).?.isButtonJustPressed(.south));
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), input.gamepad(slot).?.axis(.left_x), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), input.gamepad(slot).?.axis(.right_trigger), 1e-3);

    input.beginFrame();
    try std.testing.expectEqual(@as(usize, 0), input.textInputSlice().len);
    try std.testing.expectEqual(@as(usize, 0), input.dropEventSlice().len);
    try std.testing.expect(!input.gamepad(slot).?.isButtonJustPressed(.south));
    try std.testing.expect(input.gamepad(slot).?.isButtonDown(.south));

    input.onTextEditing("", 0, 0);
    try std.testing.expect(input.text_editing == null);

    input.onGamepadDisconnected(42);
    try std.testing.expectEqual(@as(usize, 0), input.connectedGamepadCount());

    input.onTextEditing("preedit", 0, 7);
    input.beginFrame();
    try std.testing.expect(!input.text_editing_updated);
    input.onFocusLost();
    try std.testing.expect(input.text_editing == null);
    try std.testing.expect(input.text_editing_updated);
}
