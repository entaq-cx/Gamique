//! Priority-stacked `InputMappingContext` storing action bindings.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const types = @import("types.zig");

pub const ContextBinding = struct {
    action_id: types.ActionId,
    binding: types.KeyBinding,
};

pub const InputMappingContext = struct {
    name: []const u8,
    priority: i32 = 0,
    enabled: bool = true,
    bindings: std.ArrayList(ContextBinding) = .empty,
    alloc: ?Allocator = null,

    pub fn init(name: []const u8, priority: i32) InputMappingContext {
        return .{
            .name = name,
            .priority = priority,
            .enabled = true,
        };
    }

    pub fn deinit(self: *InputMappingContext, gpa: Allocator) void {
        self.bindings.deinit(self.alloc orelse gpa);
        self.alloc = null;
    }

    pub fn addBinding(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        binding: types.KeyBinding,
    ) !void {
        const a = self.alloc orelse gpa;
        try self.bindings.append(a, .{
            .action_id = types.actionId(action_name),
            .binding = binding,
        });
        self.alloc = a;
    }

    pub fn bindKey(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        key: platform.Key,
    ) !void {
        try self.addBinding(gpa, action_name, .{
            .source = .{ .key = key },
            .scale_vec = math.Vec2.init(1.0, 0.0),
        });
    }

    pub fn bindKeyAxis1D(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        key: platform.Key,
        scale: f32,
    ) !void {
        try self.addBinding(gpa, action_name, .{
            .source = .{ .key = key },
            .scale_vec = math.Vec2.init(scale, 0.0),
        });
    }

    /// Binds 4 directional keys into a 2D action vector (+X right, -X left, +Y up, -Y down).
    pub fn bindKey2D(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        up: platform.Key,
        down: platform.Key,
        left: platform.Key,
        right: platform.Key,
    ) !void {
        const id = types.actionId(action_name);
        const a = self.alloc orelse gpa;
        try self.bindings.append(a, .{ .action_id = id, .binding = .{ .source = .{ .key = right }, .scale_vec = math.Vec2.init(1.0, 0.0) } });
        self.alloc = a;
        try self.bindings.append(a, .{ .action_id = id, .binding = .{ .source = .{ .key = left }, .scale_vec = math.Vec2.init(-1.0, 0.0) } });
        try self.bindings.append(a, .{ .action_id = id, .binding = .{ .source = .{ .key = up }, .scale_vec = math.Vec2.init(0.0, 1.0) } });
        try self.bindings.append(a, .{ .action_id = id, .binding = .{ .source = .{ .key = down }, .scale_vec = math.Vec2.init(0.0, -1.0) } });
    }

    pub fn bindMouseButton(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        btn: platform.MouseButton,
    ) !void {
        try self.addBinding(gpa, action_name, .{
            .source = .{ .mouse_button = btn },
            .scale_vec = math.Vec2.init(1.0, 0.0),
        });
    }

    pub fn bindMouseAxis(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        source: types.InputSource,
        scale_vec: math.Vec2,
        mods: []const types.Modifier,
    ) !void {
        try self.addBinding(gpa, action_name, types.KeyBinding.withModifiers(source, scale_vec, mods));
    }

    pub fn bindGamepadButton(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        slot: u8,
        btn: platform.GamepadButton,
    ) !void {
        try self.addBinding(gpa, action_name, .{
            .source = .{ .gamepad_button = .{ .slot = slot, .button = btn } },
            .scale_vec = math.Vec2.init(1.0, 0.0),
        });
    }

    pub fn bindGamepadAxis(
        self: *InputMappingContext,
        gpa: Allocator,
        action_name: []const u8,
        slot: u8,
        axis: platform.GamepadAxis,
        scale_vec: math.Vec2,
        mods: []const types.Modifier,
    ) !void {
        try self.addBinding(gpa, action_name, types.KeyBinding.withModifiers(
            .{ .gamepad_axis = .{ .slot = slot, .axis = axis } },
            scale_vec,
            mods,
        ));
    }

    /// Rebinds the `binding_index`-th binding of `action_id` to `new_source`.
    pub fn rebind(self: *InputMappingContext, action_id: types.ActionId, binding_index: usize, new_source: types.InputSource) bool {
        var seen: usize = 0;
        for (self.bindings.items) |*cb| {
            if (cb.action_id == action_id) {
                if (seen == binding_index) {
                    cb.binding.source = new_source;
                    return true;
                }
                seen += 1;
            }
        }
        return false;
    }

    pub fn clearActionBindings(self: *InputMappingContext, action_id: types.ActionId) void {
        var i: usize = 0;
        while (i < self.bindings.items.len) {
            if (self.bindings.items[i].action_id == action_id) {
                _ = self.bindings.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }
};
