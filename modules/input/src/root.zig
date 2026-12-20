//! `gamique_input` — Priority-stacked input mapping contexts, actions, triggers,
//! modifiers, and persistent user keybinds.

const std = @import("std");
const math = @import("gamique_math");
const platform = @import("gamique_platform");

pub const types = @import("types.zig");
pub const context = @import("context.zig");
pub const system = @import("system.zig");

pub const ActionId = types.ActionId;
pub const actionId = types.actionId;
pub const ActionValueType = types.ActionValueType;
pub const ActionValue = types.ActionValue;
pub const TriggerPhase = types.TriggerPhase;
pub const InputSource = types.InputSource;
pub const SwizzleKind = types.SwizzleKind;
pub const Modifier = types.Modifier;
pub const Trigger = types.Trigger;
pub const KeyBinding = types.KeyBinding;
pub const ActionDesc = types.ActionDesc;
pub const ActionState = types.ActionState;
pub const ContextBinding = context.ContextBinding;
pub const InputMappingContext = context.InputMappingContext;
pub const InputSystem = system.InputSystem;

test {
    _ = types;
    _ = context;
    _ = system;
}

test "InputSystem evaluates triggers (down/pressed/released/hold/tap/chord) and modifiers" {
    var sys = InputSystem.init(std.testing.allocator);
    defer sys.deinit();

    _ = try sys.registerAction(.{ .name = "jump", .value_type = .digital, .trigger = .pressed });
    _ = try sys.registerAction(.{ .name = "release_fire", .value_type = .digital, .trigger = .released });
    _ = try sys.registerAction(.{ .name = "charge", .value_type = .digital, .trigger = .{ .hold = .{ .duration_s = 0.2, .one_shot = true } } });
    _ = try sys.registerAction(.{ .name = "dash_tap", .value_type = .digital, .trigger = .{ .tap = .{ .max_duration_s = 0.2 } } });
    _ = try sys.registerAction(.{ .name = "mod_ctrl", .value_type = .digital, .trigger = .down });
    _ = try sys.registerAction(.{ .name = "save", .value_type = .digital, .trigger = .{ .chord = .{ .required_action = actionId("mod_ctrl") } } });
    _ = try sys.registerAction(.{
        .name = "move",
        .value_type = .axis2d,
        .trigger = .down,
        .actuation_threshold = 0.05,
        .modifiers = .{ .{ .deadzone = .{ .lower = 0.1, .upper = 1.0, .radial = true } }, null, null, null },
    });

    var ctx = InputMappingContext.init("gameplay", 10);
    try ctx.bindKey(std.testing.allocator, "jump", .space);
    try ctx.bindKey(std.testing.allocator, "release_fire", .f);
    try ctx.bindKey(std.testing.allocator, "charge", .c);
    try ctx.bindKey(std.testing.allocator, "dash_tap", .lshift);
    try ctx.bindKey(std.testing.allocator, "mod_ctrl", .lctrl);
    try ctx.bindKey(std.testing.allocator, "save", .s);
    try ctx.bindKey2D(std.testing.allocator, "move", .w, .s, .a, .d);
    try ctx.bindGamepadAxis(std.testing.allocator, "move", 0, .left_x, math.Vec2.init(1.0, 0.0), &.{
        .{ .deadzone = .{ .lower = 0.15, .upper = 0.95 } },
    });
    _ = try sys.addContext(ctx);

    var inp: platform.InputState = .{};
    _ = inp.onGamepadConnected(1);

    // Frame 1: jump pressed, move right+up, hold charge started
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.space), true);
    inp.onKeyEvent(@backingInt(platform.Key.d), true);
    inp.onKeyEvent(@backingInt(platform.Key.w), true);
    inp.onKeyEvent(@backingInt(platform.Key.c), true);
    inp.onKeyEvent(@backingInt(platform.Key.f), true);
    inp.onKeyEvent(@backingInt(platform.Key.lshift), true);
    sys.update(&inp, 0.05);
    try std.testing.expect(sys.isTriggered("jump"));
    try std.testing.expect(sys.isOngoing("charge"));
    try std.testing.expect(!sys.isTriggered("charge"));
    try std.testing.expect(sys.value2D("move").x > 0.5 and sys.value2D("move").y > 0.5);

    // Frame 2: jump no longer triggers while held; release fire & tap complete
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.f), false);
    inp.onKeyEvent(@backingInt(platform.Key.lshift), false);
    sys.update(&inp, 0.1);
    try std.testing.expect(!sys.isTriggered("jump"));
    try std.testing.expect(sys.isTriggered("release_fire"));
    try std.testing.expect(sys.isTriggered("dash_tap"));

    // Frame 3: hold reaches 0.25s -> triggers once
    inp.beginFrame();
    sys.update(&inp, 0.1);
    try std.testing.expect(sys.isTriggered("charge"));
    inp.beginFrame();
    sys.update(&inp, 0.1);
    try std.testing.expect(!sys.isTriggered("charge")); // one-shot

    // Frame 4: chord save requires mod_ctrl + s
    inp.beginFrame();
    sys.update(&inp, 0.016);
    try std.testing.expect(!sys.isTriggered("save"));
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.lctrl), true);
    sys.update(&inp, 0.016);
    try std.testing.expect(!sys.isTriggered("save"));
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.s), true);
    sys.update(&inp, 0.016);
    try std.testing.expect(sys.isTriggered("save"));

    // Modifier math checks: scale, invert, smooth, swizzle
    var smooth_st = math.Vec2.zero;
    const inv = types.applyModifier(.{ .invert = .{ .x = true, .y = false } }, math.Vec2.init(2, 3), &smooth_st);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), inv.x, 1e-6);
    const swz = types.applyModifier(.{ .swizzle = .yx }, math.Vec2.init(1, 4), &smooth_st);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), swz.x, 1e-6);
    const sm1 = types.applyModifier(.{ .smooth = .{ .alpha = 0.5 } }, math.Vec2.init(10, 0), &smooth_st);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), sm1.x, 1e-6);
}

test "InputSystem priority stack consumes input and persists user keybinds" {
    var sys = InputSystem.init(std.testing.allocator);
    defer sys.deinit();

    _ = try sys.registerAction(.{ .name = "shoot", .value_type = .digital, .consume_input = true });
    _ = try sys.registerAction(.{ .name = "ui_confirm", .value_type = .digital, .consume_input = true });

    var game_ctx = InputMappingContext.init("gameplay", 0);
    try game_ctx.bindKey(std.testing.allocator, "shoot", .space);
    _ = try sys.addContext(game_ctx);

    var ui_ctx = InputMappingContext.init("menu", 100);
    try ui_ctx.bindKey(std.testing.allocator, "ui_confirm", .space);
    ui_ctx.enabled = false;
    _ = try sys.addContext(ui_ctx);

    var inp: platform.InputState = .{};
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.space), true);

    // Menu disabled -> gameplay receives Space
    sys.update(&inp, 0.016);
    try std.testing.expect(sys.isTriggered("shoot"));
    try std.testing.expect(!sys.isTriggered("ui_confirm"));

    // Menu enabled (higher priority) -> consumes Space, blocking gameplay
    sys.setContextEnabled("menu", true);
    sys.update(&inp, 0.016);
    try std.testing.expect(sys.isTriggered("ui_confirm"));
    try std.testing.expect(!sys.isTriggered("shoot"));

    // Rebind shoot -> E, serialize, restore onto fresh system
    try std.testing.expect(sys.getContextMut("gameplay").?.rebind(actionId("shoot"), 0, .{ .key = .e }));
    const saved = try sys.serializeKeybinds(std.testing.allocator);
    defer std.testing.allocator.free(saved);

    var sys2 = InputSystem.init(std.testing.allocator);
    defer sys2.deinit();
    _ = try sys2.registerAction(.{ .name = "shoot", .value_type = .digital });
    _ = try sys2.registerAction(.{ .name = "ui_confirm", .value_type = .digital });
    var g2 = InputMappingContext.init("gameplay", 0);
    try g2.bindKey(std.testing.allocator, "shoot", .space);
    _ = try sys2.addContext(g2);
    var ui2 = InputMappingContext.init("menu", 100);
    try ui2.bindKey(std.testing.allocator, "ui_confirm", .space);
    ui2.enabled = false;
    _ = try sys2.addContext(ui2);

    try sys2.deserializeKeybinds(saved);
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.space), false);
    inp.onKeyEvent(@backingInt(platform.Key.e), true);
    sys2.update(&inp, 0.016);
    try std.testing.expect(sys2.isTriggered("shoot"));
}

test "InputSystem fixes chord/tap state machines, deferred consume_input, custom threshold, and allocator safety" {
    var main_trk = @import("gamique_core").TrackingAllocator.init(std.testing.allocator);
    var other_trk = @import("gamique_core").TrackingAllocator.init(std.testing.allocator);

    {
        var sys = InputSystem.init(main_trk.allocator());
        defer sys.deinit();

        _ = try sys.registerAction(.{ .name = "ctrl", .value_type = .digital, .trigger = .down, .consume_input = false });
        _ = try sys.registerAction(.{
            .name = "save_chord",
            .value_type = .digital,
            .trigger = .{ .chord = .{ .required_action = actionId("ctrl") } },
            .consume_input = true,
        });
        _ = try sys.registerAction(.{ .name = "move_s", .value_type = .digital, .trigger = .down, .consume_input = true });
        _ = try sys.registerAction(.{ .name = "quick_tap", .value_type = .digital, .trigger = .{ .tap = .{ .max_duration_s = 0.2 } } });
        _ = try sys.registerAction(.{ .name = "light_trig", .value_type = .axis1d, .trigger = .down, .actuation_threshold = 0.2 });

        // Build high-priority context with a DIFFERENT allocator (other_trk) to verify no mismatch on teardown.
        var hi_ctx = InputMappingContext.init("shortcuts", 100);
        try hi_ctx.bindKey(other_trk.allocator(), "ctrl", .lctrl);
        try hi_ctx.bindKey(other_trk.allocator(), "save_chord", .s);
        _ = try sys.addContext(hi_ctx);

        const game_ctx = try sys.createContext("gameplay", 0);
        try game_ctx.bindKey(main_trk.allocator(), "move_s", .s);
        try game_ctx.bindKey(main_trk.allocator(), "quick_tap", .q);
        try game_ctx.bindGamepadAxis(main_trk.allocator(), "light_trig", 0, .left_trigger, math.Vec2.init(1.0, 0.0), &.{});

        var inp: platform.InputState = .{};
        _ = inp.onGamepadConnected(1);

        // 1. Holding S without Ctrl: save_chord must NOT emit canceled, and move_s MUST NOT be consumed!
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(platform.Key.s), true);
        sys.update(&inp, 0.016);
        try std.testing.expect(!sys.isTriggered("save_chord"));
        try std.testing.expect(!sys.state("save_chord").?.canceled);
        try std.testing.expect(sys.isTriggered("move_s"));

        inp.beginFrame();
        sys.update(&inp, 0.016);
        try std.testing.expect(!sys.state("save_chord").?.canceled);
        try std.testing.expect(sys.isTriggered("move_s"));

        // 2. Pressing Ctrl while S is already held starts the chord and consumes S from gameplay!
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(platform.Key.lctrl), true);
        sys.update(&inp, 0.016);
        try std.testing.expect(sys.isTriggered("save_chord"));
        try std.testing.expect(sys.state("save_chord").?.started);
        try std.testing.expect(!sys.isTriggered("move_s"));

        // 3. Releasing chord emits completed (not canceled).
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(platform.Key.lctrl), false);
        sys.update(&inp, 0.016);
        try std.testing.expect(!sys.isTriggered("save_chord"));
        try std.testing.expect(sys.state("save_chord").?.completed);
        try std.testing.expect(!sys.state("save_chord").?.canceled);

        // 4. .tap emits canceled exactly ONCE when held past max_duration_s (not repeated or on release).
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(platform.Key.s), false);
        inp.onKeyEvent(@backingInt(platform.Key.q), true);
        sys.update(&inp, 0.1);
        try std.testing.expect(!sys.state("quick_tap").?.canceled);
        inp.beginFrame();
        sys.update(&inp, 0.2);
        try std.testing.expect(sys.state("quick_tap").?.canceled);
        inp.beginFrame();
        sys.update(&inp, 0.1);
        try std.testing.expect(!sys.state("quick_tap").?.canceled);
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(platform.Key.q), false);
        sys.update(&inp, 0.05);
        try std.testing.expect(!sys.state("quick_tap").?.canceled);
        try std.testing.expect(!sys.isTriggered("quick_tap"));

        // 5. valueDigital respects custom actuation_threshold (0.2).
        inp.beginFrame();
        inp.onGamepadAxis(1, @backingInt(platform.GamepadAxis.left_trigger), 10000); // ~0.305 > 0.2, < 0.5
        sys.update(&inp, 0.016);
        try std.testing.expect(sys.value1D("light_trig") > 0.25 and sys.value1D("light_trig") < 0.5);
        try std.testing.expect(sys.valueDigital("light_trig"));
    }

    try std.testing.expectEqual(@as(usize, 0), main_trk.snapshot().live_bytes);
    try std.testing.expectEqual(@as(usize, 0), other_trk.snapshot().live_bytes);
}
