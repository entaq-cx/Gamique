//! Automated C-header ABI parity test comparing `jolt_c_api.zig` directly against `jolt_c_bridge.h`.

const std = @import("std");
const c = @import("jolt_c_api.zig");

const CAbiEntry = extern struct {
    name: [*:0]const u8,
    value: i64,
};

extern "c" fn gamique_jolt_abi_entries(out_count: *usize) [*]const CAbiEntry;

const ZigAbiEntry = struct {
    name: []const u8,
    value: i64,
};

fn eEnum(comptime name: []const u8, value: anytype) ZigAbiEntry {
    return .{ .name = name, .value = @intCast(@intFromEnum(value)) };
}

fn eSize(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "sizeof(" ++ name ++ ")", .value = @intCast(@sizeOf(T)) };
}

fn eAlign(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "alignof(" ++ name ++ ")", .value = @intCast(@alignOf(T)) };
}

fn eOff(comptime name: []const u8, comptime T: type, comptime field: []const u8) ZigAbiEntry {
    return .{ .name = "offsetof(" ++ name ++ "." ++ field ++ ")", .value = @intCast(@offsetOf(T, field)) };
}

test "jolt_c_api.zig matches jolt_c_bridge.h enum ordinals and struct layouts" {
    const zig_entries = [_]ZigAbiEntry{
        eEnum("GAMIQUE_JPH_MOTION_STATIC", c.MotionType.static),
        eEnum("GAMIQUE_JPH_MOTION_KINEMATIC", c.MotionType.kinematic),
        eEnum("GAMIQUE_JPH_MOTION_DYNAMIC", c.MotionType.dynamic),
        eEnum("GAMIQUE_JPH_SHAPE_BOX", c.ShapeKind.box),
        eEnum("GAMIQUE_JPH_SHAPE_SPHERE", c.ShapeKind.sphere),
        eEnum("GAMIQUE_JPH_SHAPE_CAPSULE", c.ShapeKind.capsule),
        eEnum("GAMIQUE_JPH_SHAPE_CYLINDER", c.ShapeKind.cylinder),
        eEnum("GAMIQUE_JPH_GROUND_ON_GROUND", c.GroundState.on_ground),
        eEnum("GAMIQUE_JPH_GROUND_ON_STEEP_GROUND", c.GroundState.on_steep_ground),
        eEnum("GAMIQUE_JPH_GROUND_NOT_SUPPORTED", c.GroundState.not_supported),
        eEnum("GAMIQUE_JPH_GROUND_IN_AIR", c.GroundState.in_air),

        eSize("GamiqueJphVec3", c.Vec3), eAlign("GamiqueJphVec3", c.Vec3),
        eSize("GamiqueJphQuat", c.Quat), eAlign("GamiqueJphQuat", c.Quat),
        eSize("GamiqueJphWorldConfig", c.WorldConfig), eAlign("GamiqueJphWorldConfig", c.WorldConfig),
        eSize("GamiqueJphBodyDesc", c.BodyDesc), eAlign("GamiqueJphBodyDesc", c.BodyDesc),
        eSize("GamiqueJphCharacterDesc", c.CharacterDesc), eAlign("GamiqueJphCharacterDesc", c.CharacterDesc),
        eSize("GamiqueJphCharacterState", c.CharacterState), eAlign("GamiqueJphCharacterState", c.CharacterState),
        eSize("GamiqueJphRayHit", c.RayHit), eAlign("GamiqueJphRayHit", c.RayHit),
        eSize("GamiqueJphBroadPhaseHit", c.BroadPhaseHit), eAlign("GamiqueJphBroadPhaseHit", c.BroadPhaseHit),

        eOff("GamiqueJphWorldConfig", c.WorldConfig, "collision_steps"),
        eOff("GamiqueJphBodyDesc", c.BodyDesc, "object_layer"),
        eOff("GamiqueJphBodyDesc", c.BodyDesc, "position"),
        eOff("GamiqueJphBodyDesc", c.BodyDesc, "user_data"),
        eOff("GamiqueJphCharacterDesc", c.CharacterDesc, "user_data"),
        eOff("GamiqueJphCharacterState", c.CharacterState, "ground_state"),
        eOff("GamiqueJphCharacterState", c.CharacterState, "ground_body_user_data"),
        eOff("GamiqueJphRayHit", c.RayHit, "body_user_data"),
        eOff("GamiqueJphRayHit", c.RayHit, "hit"),
    };

    var c_count: usize = 0;
    const c_ptr = gamique_jolt_abi_entries(&c_count);
    const c_entries = c_ptr[0..c_count];

    try std.testing.expectEqual(c_entries.len, zig_entries.len);
    for (c_entries, zig_entries) |c_entry, z_entry| {
        const c_name = std.mem.span(c_entry.name);
        try std.testing.expectEqualStrings(c_name, z_entry.name);
        if (c_entry.value != z_entry.value) {
            std.debug.print("Jolt ABI mismatch for {s}: C={d}, Zig={d}\n", .{
                c_name,
                c_entry.value,
                z_entry.value,
            });
            return error.JoltAbiMismatch;
        }
    }
}
