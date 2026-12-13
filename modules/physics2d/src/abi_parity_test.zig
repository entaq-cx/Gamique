//! Automated C-header ABI parity test comparing `box2d_c_api.zig` directly against `<box2d/box2d.h>`.

const std = @import("std");
const c = @import("box2d_c_api.zig");

const CAbiEntry = extern struct {
    name: [*:0]const u8,
    value: i64,
};

extern "c" fn gamique_box2d_abi_entries(out_count: *usize) [*]const CAbiEntry;

const ZigAbiEntry = struct {
    name: []const u8,
    value: i64,
};

fn eVal(comptime name: []const u8, value: anytype) ZigAbiEntry {
    return .{ .name = name, .value = @intCast(value) };
}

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

test "box2d_c_api.zig matches <box2d/box2d.h> enum ordinals and struct layouts" {
    const zig_entries = [_]ZigAbiEntry{
        eVal("B2_MAX_POLYGON_VERTICES", c.MAX_POLYGON_VERTICES),
        eEnum("b2_staticBody", c.BodyType.static),
        eEnum("b2_kinematicBody", c.BodyType.kinematic),
        eEnum("b2_dynamicBody", c.BodyType.dynamic),
        eEnum("b2_circleShape", c.ShapeType.circle),
        eEnum("b2_capsuleShape", c.ShapeType.capsule),
        eEnum("b2_segmentShape", c.ShapeType.segment),
        eEnum("b2_polygonShape", c.ShapeType.polygon),
        eEnum("b2_chainSegmentShape", c.ShapeType.chain_segment),
        eEnum("b2_distanceJoint", c.JointType.distance),
        eEnum("b2_prismaticJoint", c.JointType.prismatic),
        eEnum("b2_revoluteJoint", c.JointType.revolute),
        eEnum("b2_weldJoint", c.JointType.weld),

        eSize("b2WorldId", c.WorldId), eAlign("b2WorldId", c.WorldId),
        eSize("b2BodyId", c.BodyId), eAlign("b2BodyId", c.BodyId),
        eSize("b2ShapeId", c.ShapeId), eAlign("b2ShapeId", c.ShapeId),
        eSize("b2JointId", c.JointId), eAlign("b2JointId", c.JointId),
        eSize("b2ContactId", c.ContactId), eAlign("b2ContactId", c.ContactId),
        eSize("b2Vec2", c.Vec2), eAlign("b2Vec2", c.Vec2),
        eSize("b2Rot", c.Rot), eAlign("b2Rot", c.Rot),
        eSize("b2Transform", c.Transform), eAlign("b2Transform", c.Transform),
        eSize("b2AABB", c.AABB), eAlign("b2AABB", c.AABB),
        eSize("b2RayResult", c.RayResult), eAlign("b2RayResult", c.RayResult),
        eSize("b2WorldDef", c.WorldDef), eAlign("b2WorldDef", c.WorldDef),
        eSize("b2MotionLocks", c.MotionLocks), eAlign("b2MotionLocks", c.MotionLocks),
        eSize("b2BodyDef", c.BodyDef), eAlign("b2BodyDef", c.BodyDef),
        eSize("b2Filter", c.Filter), eAlign("b2Filter", c.Filter),
        eSize("b2QueryFilter", c.QueryFilter), eAlign("b2QueryFilter", c.QueryFilter),
        eSize("b2SurfaceMaterial", c.SurfaceMaterial), eAlign("b2SurfaceMaterial", c.SurfaceMaterial),
        eSize("b2ShapeDef", c.ShapeDef), eAlign("b2ShapeDef", c.ShapeDef),
        eSize("b2Circle", c.Circle), eAlign("b2Circle", c.Circle),
        eSize("b2Capsule", c.Capsule), eAlign("b2Capsule", c.Capsule),
        eSize("b2Segment", c.Segment), eAlign("b2Segment", c.Segment),
        eSize("b2Polygon", c.Polygon), eAlign("b2Polygon", c.Polygon),
        eSize("b2Hull", c.Hull), eAlign("b2Hull", c.Hull),
        eSize("b2JointDef", c.JointDef), eAlign("b2JointDef", c.JointDef),
        eSize("b2DistanceJointDef", c.DistanceJointDef), eAlign("b2DistanceJointDef", c.DistanceJointDef),
        eSize("b2PrismaticJointDef", c.PrismaticJointDef), eAlign("b2PrismaticJointDef", c.PrismaticJointDef),
        eSize("b2RevoluteJointDef", c.RevoluteJointDef), eAlign("b2RevoluteJointDef", c.RevoluteJointDef),
        eSize("b2WeldJointDef", c.WeldJointDef), eAlign("b2WeldJointDef", c.WeldJointDef),
        eSize("b2SensorEvents", c.SensorEvents), eAlign("b2SensorEvents", c.SensorEvents),
        eSize("b2ContactEvents", c.ContactEvents), eAlign("b2ContactEvents", c.ContactEvents),

        eOff("b2WorldDef", c.WorldDef, "enableRestitutionPropagation"),
        eOff("b2WorldDef", c.WorldDef, "workerCount"),
        eOff("b2WorldDef", c.WorldDef, "internalValue"),
        eOff("b2BodyDef", c.BodyDef, "motionLocks"),
        eOff("b2BodyDef", c.BodyDef, "enableContactRecycling"),
        eOff("b2BodyDef", c.BodyDef, "internalValue"),
        eOff("b2ShapeDef", c.ShapeDef, "enableCustomFiltering"),
        eOff("b2ShapeDef", c.ShapeDef, "updateBodyMass"),
        eOff("b2ShapeDef", c.ShapeDef, "internalValue"),
        eOff("b2Polygon", c.Polygon, "count"),
        eOff("b2JointDef", c.JointDef, "localFrameA"),
        eOff("b2JointDef", c.JointDef, "collideConnected"),
        eOff("b2DistanceJointDef", c.DistanceJointDef, "internalValue"),
        eOff("b2PrismaticJointDef", c.PrismaticJointDef, "internalValue"),
        eOff("b2RevoluteJointDef", c.RevoluteJointDef, "internalValue"),
        eOff("b2WeldJointDef", c.WeldJointDef, "internalValue"),
    };

    var c_count: usize = 0;
    const c_ptr = gamique_box2d_abi_entries(&c_count);
    const c_entries = c_ptr[0..c_count];

    try std.testing.expectEqual(c_entries.len, zig_entries.len);
    for (c_entries, zig_entries) |c_entry, z_entry| {
        const c_name = std.mem.span(c_entry.name);
        try std.testing.expectEqualStrings(c_name, z_entry.name);
        if (c_entry.value != z_entry.value) {
            std.debug.print("Box2D ABI mismatch for {s}: C={d}, Zig={d}\n", .{
                c_name,
                c_entry.value,
                z_entry.value,
            });
            return error.Box2dAbiMismatch;
        }
    }
}
