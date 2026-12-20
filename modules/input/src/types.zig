//! Input mapping actions, sources, modifiers, and trigger descriptors.

const std = @import("std");
const math = @import("gamique_math");
const platform = @import("gamique_platform");

pub const ActionId = u64;

pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return if (h == 0) 1 else h;
}

pub inline fn actionId(name: []const u8) ActionId {
    return fnv1a64(name);
}

pub const ActionValueType = enum(u8) {
    digital = 0,
    axis1d = 1,
    axis2d = 2,
};

pub const ActionValue = union(ActionValueType) {
    digital: bool,
    axis1d: f32,
    axis2d: math.Vec2,

    pub fn zeroFor(vt: ActionValueType) ActionValue {
        return switch (vt) {
            .digital => .{ .digital = false },
            .axis1d => .{ .axis1d = 0.0 },
            .axis2d => .{ .axis2d = math.Vec2.zero },
        };
    }

    pub fn asBool(self: ActionValue, threshold: f32) bool {
        return switch (self) {
            .digital => |b| b,
            .axis1d => |v| @abs(v) >= threshold,
            .axis2d => |v| v.lengthSq() >= threshold * threshold,
        };
    }

    pub fn asF32(self: ActionValue) f32 {
        return switch (self) {
            .digital => |b| if (b) 1.0 else 0.0,
            .axis1d => |v| v,
            .axis2d => |v| v.x,
        };
    }

    pub fn asVec2(self: ActionValue) math.Vec2 {
        return switch (self) {
            .digital => |b| math.Vec2.init(if (b) 1.0 else 0.0, 0.0),
            .axis1d => |v| math.Vec2.init(v, 0.0),
            .axis2d => |v| v,
        };
    }
};

pub const TriggerPhase = enum(u8) {
    none = 0,
    started = 1,
    ongoing = 2,
    triggered = 3,
    completed = 4,
    canceled = 5,
};

pub const InputSource = union(enum) {
    key: platform.Key,
    mouse_button: platform.MouseButton,
    mouse_axis_x,
    mouse_axis_y,
    mouse_wheel_x,
    mouse_wheel_y,
    gamepad_button: struct {
        slot: u8 = 0,
        button: platform.GamepadButton,
    },
    gamepad_axis: struct {
        slot: u8 = 0,
        axis: platform.GamepadAxis,
    },

    pub fn eql(a: InputSource, b: InputSource) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .key => |k| k == b.key,
            .mouse_button => |mb| mb == b.mouse_button,
            .mouse_axis_x, .mouse_axis_y, .mouse_wheel_x, .mouse_wheel_y => true,
            .gamepad_button => |gb| gb.slot == b.gamepad_button.slot and gb.button == b.gamepad_button.button,
            .gamepad_axis => |ga| ga.slot == b.gamepad_axis.slot and ga.axis == b.gamepad_axis.axis,
        };
    }

    pub fn keyHash(self: InputSource) u64 {
        var h: u64 = 0xcbf29ce484222325;
        const tag: u8 = @intFromEnum(std.meta.activeTag(self));
        h ^= tag;
        h *%= 0x100000001b3;
        const payload: u64 = switch (self) {
            .key => |k| @backingInt(k),
            .mouse_button => |mb| @backingInt(mb),
            .mouse_axis_x, .mouse_axis_y, .mouse_wheel_x, .mouse_wheel_y => 0,
            .gamepad_button => |gb| (@as(u64, gb.slot) << 8) | @backingInt(gb.button),
            .gamepad_axis => |ga| (@as(u64, ga.slot) << 8) | @backingInt(ga.axis),
        };
        const bytes = std.mem.asBytes(&payload);
        for (bytes) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
        return h;
    }

    pub fn sampleRaw(self: InputSource, input: *const platform.InputState) math.Vec2 {
        return switch (self) {
            .key => |k| math.Vec2.init(if (input.isKeyDown(k)) 1.0 else 0.0, 0.0),
            .mouse_button => |mb| math.Vec2.init(if (input.isMouseDown(mb)) 1.0 else 0.0, 0.0),
            .mouse_axis_x => math.Vec2.init(input.mouse_dx, 0.0),
            .mouse_axis_y => math.Vec2.init(input.mouse_dy, 0.0),
            .mouse_wheel_x => math.Vec2.init(input.scroll_x, 0.0),
            .mouse_wheel_y => math.Vec2.init(input.scroll_y, 0.0),
            .gamepad_button => |gb| blk: {
                const gp = input.gamepad(gb.slot) orelse break :blk math.Vec2.zero;
                break :blk math.Vec2.init(if (gp.isButtonDown(gb.button)) 1.0 else 0.0, 0.0);
            },
            .gamepad_axis => |ga| blk: {
                const gp = input.gamepad(ga.slot) orelse break :blk math.Vec2.zero;
                break :blk math.Vec2.init(gp.axis(ga.axis), 0.0);
            },
        };
    }

    pub fn format(self: InputSource, writer: *std.Io.Writer) !void {
        switch (self) {
            .key => |k| try writer.print("key:{d}", .{@backingInt(k)}),
            .mouse_button => |mb| try writer.print("mouse_btn:{d}", .{@backingInt(mb)}),
            .mouse_axis_x => try writer.writeAll("mouse_axis_x"),
            .mouse_axis_y => try writer.writeAll("mouse_axis_y"),
            .mouse_wheel_x => try writer.writeAll("mouse_wheel_x"),
            .mouse_wheel_y => try writer.writeAll("mouse_wheel_y"),
            .gamepad_button => |gb| try writer.print("gp_btn:{d}:{d}", .{ gb.slot, @backingInt(gb.button) }),
            .gamepad_axis => |ga| try writer.print("gp_axis:{d}:{d}", .{ ga.slot, @backingInt(ga.axis) }),
        }
    }

    pub fn parse(text: []const u8) !InputSource {
        const s = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.eql(u8, s, "mouse_axis_x")) return .mouse_axis_x;
        if (std.mem.eql(u8, s, "mouse_axis_y")) return .mouse_axis_y;
        if (std.mem.eql(u8, s, "mouse_wheel_x")) return .mouse_wheel_x;
        if (std.mem.eql(u8, s, "mouse_wheel_y")) return .mouse_wheel_y;
        if (std.mem.startsWith(u8, s, "key:")) {
            const v = try std.fmt.parseInt(u16, s["key:".len..], 10);
            return .{ .key = @fromBackingInt(v) };
        }
        if (std.mem.startsWith(u8, s, "mouse_btn:")) {
            const v = try std.fmt.parseInt(u8, s["mouse_btn:".len..], 10);
            return .{ .mouse_button = @fromBackingInt(v) };
        }
        if (std.mem.startsWith(u8, s, "gp_btn:")) {
            const rest = s["gp_btn:".len..];
            const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return error.InvalidInputSource;
            const slot = try std.fmt.parseInt(u8, rest[0..colon], 10);
            const btn = try std.fmt.parseInt(u8, rest[colon + 1 ..], 10);
            return .{ .gamepad_button = .{ .slot = slot, .button = @fromBackingInt(btn) } };
        }
        if (std.mem.startsWith(u8, s, "gp_axis:")) {
            const rest = s["gp_axis:".len..];
            const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return error.InvalidInputSource;
            const slot = try std.fmt.parseInt(u8, rest[0..colon], 10);
            const axis = try std.fmt.parseInt(u8, rest[colon + 1 ..], 10);
            if (axis >= platform.GamepadAxis.count) return error.InvalidInputSource;
            return .{ .gamepad_axis = .{ .slot = slot, .axis = @fromBackingInt(axis) } };
        }
        return error.InvalidInputSource;
    }
};

pub const SwizzleKind = enum(u8) {
    xy,
    yx,
    x_to_y,
    y_to_x,
};

pub const Modifier = union(enum) {
    deadzone: struct {
        lower: f32 = 0.15,
        upper: f32 = 0.95,
        radial: bool = false,
    },
    scale: math.Vec2,
    invert: struct {
        x: bool = true,
        y: bool = false,
    },
    smooth: struct {
        alpha: f32 = 0.5,
    },
    swizzle: SwizzleKind,
};

pub fn applyScalarDeadzone(val: f32, lower: f32, upper: f32) f32 {
    const abs_v = @abs(val);
    if (abs_v <= lower) return 0.0;
    const span = @max(upper - lower, 1e-5);
    const norm = std.math.clamp((abs_v - lower) / span, 0.0, 1.0);
    return if (val < 0.0) -norm else norm;
}

pub fn applyModifier(mod: Modifier, v_in: math.Vec2, smooth_state: *math.Vec2) math.Vec2 {
    return switch (mod) {
        .deadzone => |dz| blk: {
            if (dz.radial) {
                const len = v_in.length();
                if (len <= dz.lower) break :blk math.Vec2.zero;
                const span = @max(dz.upper - dz.lower, 1e-5);
                const norm = std.math.clamp((len - dz.lower) / span, 0.0, 1.0);
                break :blk v_in.scale(norm / len);
            }
            break :blk math.Vec2.init(
                applyScalarDeadzone(v_in.x, dz.lower, dz.upper),
                applyScalarDeadzone(v_in.y, dz.lower, dz.upper),
            );
        },
        .scale => |s| math.Vec2.init(v_in.x * s.x, v_in.y * s.y),
        .invert => |inv| math.Vec2.init(
            if (inv.x) -v_in.x else v_in.x,
            if (inv.y) -v_in.y else v_in.y,
        ),
        .smooth => |sm| blk: {
            const a = std.math.clamp(sm.alpha, 0.0, 1.0);
            smooth_state.* = math.Vec2.init(
                smooth_state.x + (v_in.x - smooth_state.x) * a,
                smooth_state.y + (v_in.y - smooth_state.y) * a,
            );
            break :blk smooth_state.*;
        },
        .swizzle => |sw| switch (sw) {
            .xy => v_in,
            .yx => math.Vec2.init(v_in.y, v_in.x),
            .x_to_y => math.Vec2.init(0.0, v_in.x),
            .y_to_x => math.Vec2.init(v_in.y, 0.0),
        },
    };
}

pub const Trigger = union(enum) {
    down,
    pressed,
    released,
    hold: struct {
        duration_s: f32 = 0.4,
        one_shot: bool = true,
    },
    tap: struct {
        max_duration_s: f32 = 0.25,
    },
    chord: struct {
        required_action: ActionId,
    },
};

pub const max_modifiers_per_binding: usize = 4;

pub const KeyBinding = struct {
    source: InputSource,
    scale_vec: math.Vec2 = math.Vec2.init(1.0, 0.0),
    modifiers: [max_modifiers_per_binding]?Modifier = @splat(null),

    pub fn withModifiers(source: InputSource, scale_vec: math.Vec2, mods: []const Modifier) KeyBinding {
        var b: KeyBinding = .{ .source = source, .scale_vec = scale_vec };
        const n = @min(mods.len, max_modifiers_per_binding);
        for (0..n) |i| b.modifiers[i] = mods[i];
        return b;
    }
};

pub const ActionDesc = struct {
    name: []const u8,
    value_type: ActionValueType = .digital,
    trigger: Trigger = .down,
    actuation_threshold: f32 = 0.5,
    consume_input: bool = true,
    modifiers: [max_modifiers_per_binding]?Modifier = @splat(null),
};

pub const ActionState = struct {
    value: ActionValue = .{ .digital = false },
    phase: TriggerPhase = .none,
    triggered: bool = false,
    started: bool = false,
    ongoing: bool = false,
    completed: bool = false,
    canceled: bool = false,
    elapsed_s: f32 = 0.0,
    triggered_elapsed_s: f32 = 0.0,
};
