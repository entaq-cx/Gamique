//! `gamique_physics3d` — Modular 3D rigid body physics & character controller
//! bridging Jolt Physics v5.7.0 (`-Dphysics3d=jolt`) or pure-Zig fallback (`-Dphysics3d=builtin`).

const std = @import("std");
const build_options = @import("gamique_options");
const math = @import("gamique_math");

pub const types = @import("types.zig");
pub const jolt_c_api = @import("jolt_c_api.zig");
pub const backend_jolt = @import("backend_jolt.zig");
pub const backend_builtin = @import("backend_builtin.zig");

pub const BodyHandle = types.BodyHandle;
pub const CharacterHandle = types.CharacterHandle;
pub const MotionType = types.MotionType;
pub const ObjectLayer = types.ObjectLayer;
pub const WorldConfig = types.WorldConfig;
pub const Shape3D = types.Shape3D;
pub const BodyDesc = types.BodyDesc;
pub const CharacterDesc = types.CharacterDesc;
pub const GroundState = types.GroundState;
pub const CharacterState = types.CharacterState;
pub const RayCastHit3D = types.RayCastHit3D;
pub const BroadPhaseHit3D = types.BroadPhaseHit3D;
pub const Physics3DStats = types.Physics3DStats;

pub const World = switch (build_options.physics3d_backend) {
    .jolt => backend_jolt.JoltWorld,
    .builtin => backend_builtin.BuiltinWorld,
};

pub fn runWorldConformanceTests(comptime W: type) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Vec3 = math.Vec3;

    var world = try W.init(gpa, io, .{
        .gravity = Vec3.init(0.0, -9.81, 0.0),
        .worker_count = 2,
    });
    defer world.deinit();

    // 1. Static ground floor + dynamic falling sphere
    const floor = try world.createBody(.{
        .shape = .{ .box = .{ .half_extents = Vec3.init(25.0, 1.0, 25.0) } },
        .motion_type = .static,
        .position = Vec3.init(0.0, -1.0, 0.0),
        .user_data = 1001,
    });

    const sphere = try world.createBody(.{
        .shape = .{ .sphere = .{ .radius = 0.5 } },
        .motion_type = .dynamic,
        .position = Vec3.init(0.0, 4.0, 0.0),
        .restitution = 0.3,
        .mass_override = 1.0,
        .user_data = 2002,
    });
    try std.testing.expectEqual(@as(?u64, 2002), world.getUserData(sphere));

    // Step obstacle for CharacterVirtual stair climbing
    const step_block = try world.createBody(.{
        .shape = .{ .box = .{ .half_extents = Vec3.init(2.0, 0.15, 2.0) } },
        .motion_type = .static,
        .position = Vec3.init(5.0, 0.15, 0.0),
        .user_data = 3003,
    });
    _ = step_block;

    // Wall obstacle for CharacterVirtual sliding / blocking
    _ = try world.createBody(.{
        .shape = .{ .box = .{ .half_extents = Vec3.init(0.5, 2.0, 5.0) } },
        .motion_type = .static,
        .position = Vec3.init(10.0, 2.0, 0.0),
    });

    for (0..90) |_| {
        world.step(1.0 / 60.0);
    }

    const sp = world.getPosition(sphere).?;
    try std.testing.expect(sp.y >= 0.4 and sp.y <= 0.9);

    // Impulse lifts sphere cleanly
    world.addImpulse(sphere, Vec3.init(0.0, 6.0, 0.0));
    world.step(1.0 / 60.0);
    try std.testing.expect(world.getLinearVelocity(sphere).?.y > 1.0);

    // 2. CharacterVirtual: land on ground, walk onto 0.3m step, hit wall
    const ch = try world.createCharacter(.{
        .position = Vec3.init(2.0, 0.5, 0.0),
        .capsule_half_height = 0.5,
        .capsule_radius = 0.35,
        .step_up_height = 0.45,
        .stick_to_floor_down = 0.5,
    });
    defer world.destroyCharacter(ch);

    // Drop onto floor
    for (0..30) |_| {
        world.setCharacterVelocity(ch, Vec3.init(0.0, -5.0, 0.0));
        world.updateCharacter(ch, 1.0 / 60.0);
    }
    const st_landed = world.getCharacterState(ch).?;
    try std.testing.expectEqual(GroundState.on_ground, st_landed.ground_state);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), st_landed.position.y, 0.08);

    // Walk +X across the 0.3m high step block (at x in [3..7], top at y = 0.3)
    for (0..45) |_| {
        world.setCharacterVelocity(ch, Vec3.init(4.0, -1.0, 0.0));
        world.updateCharacter(ch, 1.0 / 60.0);
    }
    const st_step = world.getCharacterState(ch).?;
    try std.testing.expect(st_step.position.x > 3.5);
    try std.testing.expect(st_step.position.y >= 0.25);

    // Walk into wall at x = 9.5 -> blocked before wall center (x = 10)
    for (0..90) |_| {
        world.setCharacterVelocity(ch, Vec3.init(6.0, -1.0, 0.0));
        world.updateCharacter(ch, 1.0 / 60.0);
    }
    const st_wall = world.getCharacterState(ch).?;
    try std.testing.expect(st_wall.position.x < 9.6);

    // 3. Narrow-phase raycast closest & all
    const r_hit = world.castRayClosest(Vec3.init(0.0, 5.0, 0.0), Vec3.init(0.0, -10.0, 0.0));
    try std.testing.expect(r_hit != null);
    try std.testing.expect(r_hit.?.body.eql(sphere));
    try std.testing.expectEqual(@as(u64, 2002), r_hit.?.user_data);

    const all_hits = try world.castRayAll(gpa, Vec3.init(0.0, 5.0, 0.0), Vec3.init(0.0, -10.0, 0.0));
    defer gpa.free(all_hits);
    try std.testing.expect(all_hits.len >= 2);

    // 4. Broadphase AABB & sphere queries
    const bp_box = try world.queryBroadphaseAabb(gpa, Vec3.init(-2.0, -2.5, -2.0), Vec3.init(2.0, 2.0, 2.0));
    defer gpa.free(bp_box);
    try std.testing.expect(bp_box.len >= 2);

    const bp_sph = try world.queryBroadphaseSphere(gpa, Vec3.init(0.0, 0.5, 0.0), 2.0);
    defer gpa.free(bp_sph);
    try std.testing.expect(bp_sph.len >= 2);

    // 5. Destroy body & handle invalidation
    world.destroyBody(sphere);
    try std.testing.expect(!world.isBodyValid(sphere));
    try std.testing.expect(world.getPosition(sphere) == null);
    _ = floor;
}

test "Physics3D active World conformance" {
    try runWorldConformanceTests(World);
}
