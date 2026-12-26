//! `gamique_physics2d` — Modular 2D rigid body physics bridging Box2D v3.2.0
//! (`-Dphysics2d=box2d`) or pure-Zig deterministic fallback (`-Dphysics2d=builtin`).

const std = @import("std");
const build_options = @import("gamique_options");
const core = @import("gamique_core");
const math = @import("gamique_math");

pub const types = @import("types.zig");
pub const box2d_c_api = @import("box2d_c_api.zig");
pub const backend_box2d = @import("backend_box2d.zig");
pub const backend_builtin = @import("backend_builtin.zig");

pub const BodyHandle = types.BodyHandle;
pub const ShapeHandle = types.ShapeHandle;
pub const JointHandle = types.JointHandle;
pub const BodyType = types.BodyType;
pub const WorldConfig = types.WorldConfig;
pub const BodyDesc = types.BodyDesc;
pub const Material = types.Material;
pub const Filter = types.Filter;
pub const ShapeGeometry = types.ShapeGeometry;
pub const ShapeDesc = types.ShapeDesc;
pub const JointDesc = types.JointDesc;
pub const RayCastHit2D = types.RayCastHit2D;
pub const OverlapHit2D = types.OverlapHit2D;
pub const ContactEvent2D = types.ContactEvent2D;
pub const SensorEvent2D = types.SensorEvent2D;
pub const Physics2DStats = types.Physics2DStats;

pub const World = switch (build_options.physics2d_backend) {
    .box2d => backend_box2d.Box2DWorld,
    .builtin => backend_builtin.BuiltinWorld,
};

pub fn runWorldConformanceTests(comptime W: type) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Vec2 = math.Vec2;

    // 1. Gravity, floor collision, restitution bounce, friction, and sensor triggers
    {
        var world = try W.init(gpa, io, .{
            .gravity = Vec2.init(0.0, -10.0),
            .worker_count = 2,
            .enable_sleep = false,
        });
        defer world.deinit();

        const ground = try world.createBody(.{
            .body_type = .static,
            .position = Vec2.init(0.0, -1.0),
        });
        _ = try world.addShape(ground, .{
            .geometry = .{ .box = .{ .half_width = 20.0, .half_height = 1.0 } },
            .material = .{ .friction = 0.8, .restitution = 0.0 },
        });

        const sensor_body = try world.createBody(.{
            .body_type = .static,
            .position = Vec2.init(0.0, 2.0),
        });
        const sensor_shape = try world.addShape(sensor_body, .{
            .geometry = .{ .box = .{ .half_width = 5.0, .half_height = 0.5 } },
            .filter = .{ .category_bits = 2, .mask_bits = std.math.maxInt(u64) },
            .is_sensor = true,
            .enable_sensor_events = true,
        });

        const ball = try world.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(0.0, 5.0),
            .user_data = 777,
        });
        _ = try world.addShape(ball, .{
            .geometry = .{ .circle = .{ .radius = 0.5 } },
            .material = .{ .friction = 0.4, .restitution = 0.5, .density = 1.0 },
            .enable_sensor_events = true,
            .enable_contact_events = true,
            .user_data = 888,
        });
        try std.testing.expect(world.getMass(ball) > 0.5);
        try std.testing.expectEqual(@as(?u64, 777), world.getUserData(ball));

        var saw_sensor_begin = false;
        var saw_sensor_end = false;
        var saw_contact_begin = false;

        for (0..120) |_| {
            world.step(1.0 / 60.0);
            const sevs = try world.pollSensorEvents(gpa);
            defer gpa.free(sevs);
            for (sevs) |ev| {
                if (ev.sensor_shape.eql(sensor_shape) and ev.kind == .begin_touch) saw_sensor_begin = true;
                if (ev.sensor_shape.eql(sensor_shape) and ev.kind == .end_touch) saw_sensor_end = true;
            }
            const cevs = try world.pollContactEvents(gpa);
            defer gpa.free(cevs);
            for (cevs) |ev| {
                if (ev.kind == .begin_touch) saw_contact_begin = true;
            }
        }

        const ball_pos = world.getPosition(ball).?;
        try std.testing.expect(ball_pos.y >= 0.35 and ball_pos.y < 1.2);
        try std.testing.expect(saw_sensor_begin);
        try std.testing.expect(saw_sensor_end);
        try std.testing.expect(saw_contact_begin);

        // Raycast closest (mask_bits=1 skips sensor at category 2) & all (including sensor)
        const hit = world.castRayClosest(Vec2.init(0.0, 5.0), Vec2.init(0.0, -10.0), 1);
        try std.testing.expect(hit != null);
        try std.testing.expect(hit.?.body.eql(ball));
        try std.testing.expectEqual(@as(u64, 888), hit.?.user_data);

        // Zero prismatic axis falls back safely without assertion/crash.
        // Place the joint test right after ray/overlap checks so `ball_pos` is unchanged.
        const all_hits = try world.castRayAll(gpa, Vec2.init(0.0, 5.0), Vec2.init(0.0, -10.0), std.math.maxInt(u64));
        defer gpa.free(all_hits);
        try std.testing.expect(all_hits.len >= 2);

        // AABB & point overlap
        const aabb_hits = try world.overlapAabb(gpa, Vec2.init(-1.0, -0.5), Vec2.init(1.0, 2.5), std.math.maxInt(u64));
        defer gpa.free(aabb_hits);
        try std.testing.expect(aabb_hits.len >= 2);

        const pt_hits = try world.overlapPoint(gpa, ball_pos, std.math.maxInt(u64));
        defer gpa.free(pt_hits);
        try std.testing.expect(pt_hits.len >= 1);

        const zero_axis_j = try world.createJoint(.{ .prismatic = .{
            .body_a = sensor_body,
            .body_b = ball,
            .local_anchor_a = Vec2.zero,
            .local_anchor_b = Vec2.zero,
            .local_axis_a = Vec2.zero,
        } });
        world.step(1.0 / 60.0);
        world.destroyJoint(zero_axis_j);

        // Handle invalidation on destroy
        world.destroyBody(ball);
        try std.testing.expect(!world.isBodyValid(ball));
        try std.testing.expect(world.getPosition(ball) == null);
    }

    // 2. Joints: distance, revolute, weld, and prismatic
    {
        var world = try W.init(gpa, io, .{
            .gravity = Vec2.init(0.0, -10.0),
            .enable_sleep = false,
        });
        defer world.deinit();

        const anchor = try world.createBody(.{ .body_type = .static, .position = Vec2.init(0.0, 5.0) });
        _ = try world.addShape(anchor, .{ .geometry = .{ .circle = .{ .radius = 0.2 } } });

        const bob = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(2.0, 5.0) });
        _ = try world.addShape(bob, .{ .geometry = .{ .circle = .{ .radius = 0.3 } } });

        const dj = try world.createJoint(.{ .distance = .{
            .body_a = anchor,
            .body_b = bob,
            .length = 2.0,
        } });

        const rev_b = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(10.0, 5.0) });
        _ = try world.addShape(rev_b, .{ .geometry = .{ .box = .{ .half_width = 0.5, .half_height = 0.2 } } });
        const rj = try world.createJoint(.{ .revolute = .{
            .body_a = anchor,
            .body_b = rev_b,
            .local_anchor_a = Vec2.init(10.0, 0.0),
            .enable_motor = true,
            .motor_speed = 2.0,
            .max_motor_torque = 100.0,
        } });

        const weld_b = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(-4.0, 5.0) });
        _ = try world.addShape(weld_b, .{ .geometry = .{ .box = .{ .half_width = 0.3, .half_height = 0.3 } } });
        const wj = try world.createJoint(.{ .weld = .{
            .body_a = anchor,
            .body_b = weld_b,
            .local_anchor_a = Vec2.init(-4.0, 0.0),
        } });

        const pris_b = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(20.0, 5.0) });
        _ = try world.addShape(pris_b, .{ .geometry = .{ .box = .{ .half_width = 0.3, .half_height = 0.3 } } });
        const pj = try world.createJoint(.{ .prismatic = .{
            .body_a = anchor,
            .body_b = pris_b,
            .local_anchor_a = Vec2.init(20.0, 0.0),
            .local_axis_a = Vec2.unit_x,
            .enable_limit = true,
            .lower_translation = -1.0,
            .upper_translation = 2.0,
            .enable_motor = true,
            .motor_speed = 3.0,
            .max_motor_force = 50.0,
        } });

        for (0..60) |_| {
            world.step(1.0 / 60.0);
        }

        // Distance joint preserves ~2.0m separation from anchor (0, 5)
        const dist = world.getPosition(bob).?.distance(Vec2.init(0.0, 5.0));
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), dist, 0.15);

        // Weld joint keeps body anchored near (-4, 5)
        try std.testing.expectApproxEqAbs(@as(f32, 5.0), world.getPosition(weld_b).?.y, 0.25);

        // Prismatic joint slides along +X within limit [19, 22]
        const px = world.getPosition(pris_b).?.x;
        try std.testing.expect(px >= 20.5 and px <= 22.1);

        world.destroyJoint(dj);
        world.destroyJoint(rj);
        world.destroyJoint(wj);
        world.destroyJoint(pj);
    }

    // 3. Polygon shapes must survive HandlePool slot buffer reallocation
    {
        var world = try W.init(gpa, io, .{
            .gravity = Vec2.init(0.0, -9.81),
            .enable_sleep = false,
        });
        defer world.deinit();

        const poly_verts = [_]Vec2{
            Vec2.init(-0.5, -0.5),
            Vec2.init(0.5, -0.5),
            Vec2.init(0.5, 0.5),
            Vec2.init(-0.5, 0.5),
        };
        const poly_body = try world.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(0.0, 3.0),
            .user_data = 4242,
        });
        const poly_shape = try world.addShape(poly_body, .{
            .geometry = .{ .polygon = .{ .vertices = &poly_verts } },
            .material = .{ .density = 2.0 },
            .user_data = 4242,
        });
        const initial_mass = world.getMass(poly_body);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), initial_mass, 0.05);

        // Force multiple reallocations of the underlying shapes HandlePool array.
        const filler_body = try world.createBody(.{
            .body_type = .static,
            .position = Vec2.init(500.0, 0.0),
        });
        for (0..130) |i| {
            _ = try world.addShape(filler_body, .{
                .geometry = .{ .circle = .{
                    .center = Vec2.init(@as(f32, @floatFromInt(i)) * 5.0, 0.0),
                    .radius = 0.25,
                } },
            });
        }

        // Trigger recomputeBodyMass on poly_body after shapes buffer reallocation.
        const tmp_shape = try world.addShape(poly_body, .{
            .geometry = .{ .circle = .{ .radius = 0.1 } },
            .material = .{ .density = 0.1 },
        });
        world.destroyShape(tmp_shape);
        const recomputed_mass = world.getMass(poly_body);
        try std.testing.expect(std.math.isFinite(recomputed_mass));
        try std.testing.expectApproxEqAbs(initial_mass, recomputed_mass, 0.05);

        world.step(1.0 / 60.0);
        const pos = world.getPosition(poly_body).?;
        try std.testing.expect(std.math.isFinite(pos.x) and std.math.isFinite(pos.y));

        const ray_hit = world.castRayClosest(Vec2.init(0.0, 6.0), Vec2.init(0.0, -6.0), std.math.maxInt(u64));
        try std.testing.expect(ray_hit != null);
        try std.testing.expect(ray_hit.?.body.eql(poly_body));
        try std.testing.expect(ray_hit.?.shape.eql(poly_shape));
        try std.testing.expectEqual(@as(u64, 4242), ray_hit.?.user_data);

        const aabb_hits = try world.overlapAabb(gpa, pos.sub(Vec2.splat(1.0)), pos.add(Vec2.splat(1.0)), std.math.maxInt(u64));
        defer gpa.free(aabb_hits);
        var found_aabb = false;
        for (aabb_hits) |h| {
            if (h.shape.eql(poly_shape) and h.user_data == 4242) found_aabb = true;
        }
        try std.testing.expect(found_aabb);

        const pt_hits = try world.overlapPoint(gpa, pos, std.math.maxInt(u64));
        defer gpa.free(pt_hits);
        var found_pt = false;
        for (pt_hits) |h| {
            if (h.shape.eql(poly_shape) and h.user_data == 4242) found_pt = true;
        }
        try std.testing.expect(found_pt);
    }

    // 4. Sensor shapes do not contribute mass; collide_connected & restitution_threshold match Box2D
    {
        var world = try W.init(gpa, io, .{
            .gravity = Vec2.zero,
            .enable_sleep = false,
            .restitution_threshold = 0.1,
        });
        defer world.deinit();

        const b_mass = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(0.0, 0.0) });
        _ = try world.addShape(b_mass, .{
            .geometry = .{ .box = .{ .half_width = 0.5, .half_height = 0.5 } },
            .material = .{ .density = 1.0 },
        });
        const solid_mass = world.getMass(b_mass);
        _ = try world.addShape(b_mass, .{
            .geometry = .{ .box = .{ .half_width = 5.0, .half_height = 5.0 } },
            .material = .{ .density = 10.0 },
            .is_sensor = true,
        });
        try std.testing.expectApproxEqAbs(solid_mass, world.getMass(b_mass), 1e-4);

        // collide_connected = false allows connected bodies to overlap without separating.
        const ja = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(10.0, 0.0) });
        _ = try world.addShape(ja, .{ .geometry = .{ .circle = .{ .radius = 0.5 } } });
        const jb = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(10.4, 0.0) });
        _ = try world.addShape(jb, .{ .geometry = .{ .circle = .{ .radius = 0.5 } } });
        const j_no_col = try world.createJoint(.{ .prismatic = .{
            .body_a = ja,
            .body_b = jb,
            .local_anchor_a = Vec2.zero,
            .local_anchor_b = Vec2.zero,
            .local_axis_a = Vec2.unit_x,
            .collide_connected = false,
        } });
        for (0..10) |_| world.step(1.0 / 60.0);
        try std.testing.expect(world.getPosition(ja).?.distance(world.getPosition(jb).?) < 0.55);
        world.destroyJoint(j_no_col);

        // collide_connected = true separates the overlapping connected bodies.
        const jc = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(20.0, 0.0) });
        _ = try world.addShape(jc, .{ .geometry = .{ .circle = .{ .radius = 0.5 } } });
        const jd = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(20.4, 0.0) });
        _ = try world.addShape(jd, .{ .geometry = .{ .circle = .{ .radius = 0.5 } } });
        const j_col = try world.createJoint(.{ .prismatic = .{
            .body_a = jc,
            .body_b = jd,
            .local_anchor_a = Vec2.zero,
            .local_anchor_b = Vec2.zero,
            .local_axis_a = Vec2.unit_x,
            .collide_connected = true,
        } });
        for (0..15) |_| world.step(1.0 / 60.0);
        try std.testing.expect(world.getPosition(jc).?.distance(world.getPosition(jd).?) > 0.65);
        world.destroyJoint(j_col);
    }

    // 5. Restitution threshold governs low-speed bounce
    {
        var low_thresh_w = try W.init(gpa, io, .{
            .gravity = Vec2.init(0.0, -10.0),
            .enable_sleep = false,
            .restitution_threshold = 0.05,
        });
        defer low_thresh_w.deinit();
        const g1 = try low_thresh_w.createBody(.{ .body_type = .static, .position = Vec2.init(0.0, -1.0) });
        _ = try low_thresh_w.addShape(g1, .{ .geometry = .{ .box = .{ .half_width = 10.0, .half_height = 1.0 } } });
        const b1 = try low_thresh_w.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(0.0, 0.52),
            .linear_velocity = Vec2.init(0.0, -0.6),
        });
        _ = try low_thresh_w.addShape(b1, .{
            .geometry = .{ .circle = .{ .radius = 0.5 } },
            .material = .{ .restitution = 0.9 },
        });

        var high_thresh_w = try W.init(gpa, io, .{
            .gravity = Vec2.init(0.0, -10.0),
            .enable_sleep = false,
            .restitution_threshold = 5.0,
        });
        defer high_thresh_w.deinit();
        const g2 = try high_thresh_w.createBody(.{ .body_type = .static, .position = Vec2.init(0.0, -1.0) });
        _ = try high_thresh_w.addShape(g2, .{ .geometry = .{ .box = .{ .half_width = 10.0, .half_height = 1.0 } } });
        const b2 = try high_thresh_w.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(0.0, 0.52),
            .linear_velocity = Vec2.init(0.0, -0.6),
        });
        _ = try high_thresh_w.addShape(b2, .{
            .geometry = .{ .circle = .{ .radius = 0.5 } },
            .material = .{ .restitution = 0.9 },
        });

        var max_vy_low: f32 = -10.0;
        var max_vy_high: f32 = -10.0;
        for (0..12) |_| {
            low_thresh_w.step(1.0 / 60.0);
            high_thresh_w.step(1.0 / 60.0);
            max_vy_low = @max(max_vy_low, low_thresh_w.getLinearVelocity(b1).?.y);
            max_vy_high = @max(max_vy_high, high_thresh_w.getLinearVelocity(b2).?.y);
        }
        try std.testing.expect(max_vy_low > 0.15);
        try std.testing.expect(max_vy_high < 0.05);
    }

    // 6. Query OOM propagates error.OutOfMemory and createJoint OOM cleans up cleanly
    {
        var world = try W.init(gpa, io, .{ .gravity = Vec2.zero });
        defer world.deinit();

        const b = try world.createBody(.{ .body_type = .static, .position = Vec2.zero });
        _ = try world.addShape(b, .{ .geometry = .{ .circle = .{ .radius = 1.0 } } });
        const b2 = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(2.0, 0.0) });
        _ = try world.addShape(b2, .{ .geometry = .{ .circle = .{ .radius = 1.0 } } });

        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, world.castRayAll(failing.allocator(), Vec2.init(0.0, 5.0), Vec2.init(0.0, -10.0), std.math.maxInt(u64)));
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, world.overlapAabb(failing.allocator(), Vec2.init(-2.0, -2.0), Vec2.init(2.0, 2.0), std.math.maxInt(u64)));
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, world.overlapPoint(failing.allocator(), Vec2.zero, std.math.maxInt(u64)));

        // Inject OOM inside World.joints.insert using a failing world allocator.
        var j_fail = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var w_oom = try W.init(j_fail.allocator(), io, .{ .gravity = Vec2.zero });
        defer w_oom.deinit();
        const ja = try w_oom.createBody(.{ .body_type = .static, .position = Vec2.zero });
        const jb = try w_oom.createBody(.{ .body_type = .dynamic, .position = Vec2.init(1.0, 0.0) });
        j_fail.fail_index = j_fail.alloc_index;
        try std.testing.expectError(error.OutOfMemory, w_oom.createJoint(.{ .distance = .{ .body_a = ja, .body_b = jb } }));
        j_fail.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(usize, 0), w_oom.stats().joint_count);
    }

    // 7. Weld reference_angle parity & revolute angular limits with static body_a or static body_b
    {
        const wrapAngle = struct {
            fn f(a: f32) f32 {
                return std.math.atan2(@sin(a), @cos(a));
            }
        }.f;

        var world = try W.init(gpa, io, .{
            .gravity = Vec2.zero,
            .enable_sleep = false,
        });
        defer world.deinit();

        // Weld joint: reference_angle is absolute target relative angle (independent of creation rotation).
        const wa = try world.createBody(.{ .body_type = .static, .position = Vec2.init(0.0, 0.0), .rotation = 0.5 });
        _ = try world.addShape(wa, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.4 } } });
        const wb = try world.createBody(.{ .body_type = .dynamic, .position = Vec2.init(0.0, 0.0), .rotation = 1.2 });
        _ = try world.addShape(wb, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.4 } } });
        const wj = try world.createJoint(.{ .weld = .{
            .body_a = wa,
            .body_b = wb,
            .reference_angle = 0.25,
        } });

        // Revolute joint with static body_b and dynamic body_a.
        const rev_a_dyn = try world.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(10.0, 0.0),
            .rotation = 0.0,
            .angular_velocity = 6.0,
        });
        _ = try world.addShape(rev_a_dyn, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.2 } } });
        const rev_b_static = try world.createBody(.{
            .body_type = .static,
            .position = Vec2.init(10.0, 0.0),
            .rotation = 0.0,
        });
        _ = try world.addShape(rev_b_static, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.2 } } });
        const rj_static_b = try world.createJoint(.{ .revolute = .{
            .body_a = rev_a_dyn,
            .body_b = rev_b_static,
            .enable_limit = true,
            .lower_angle = -0.3,
            .upper_angle = 0.3,
        } });

        // Symmetric revolute joint with static body_a and dynamic body_b.
        const rev_a_static = try world.createBody(.{
            .body_type = .static,
            .position = Vec2.init(20.0, 0.0),
            .rotation = 0.0,
        });
        _ = try world.addShape(rev_a_static, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.2 } } });
        const rev_b_dyn = try world.createBody(.{
            .body_type = .dynamic,
            .position = Vec2.init(20.0, 0.0),
            .rotation = 0.0,
            .angular_velocity = 6.0,
        });
        _ = try world.addShape(rev_b_dyn, .{ .geometry = .{ .box = .{ .half_width = 0.4, .half_height = 0.2 } } });
        const rj_static_a = try world.createJoint(.{ .revolute = .{
            .body_a = rev_a_static,
            .body_b = rev_b_dyn,
            .enable_limit = true,
            .lower_angle = -0.3,
            .upper_angle = 0.3,
        } });

        for (0..60) |_| {
            world.applyTorque(rev_a_dyn, 5.0);
            world.applyTorque(rev_b_dyn, 5.0);
            world.step(1.0 / 60.0);
        }

        const weld_rel = wrapAngle(world.getRotation(wb).? - world.getRotation(wa).?);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), weld_rel, 0.08);

        const rev_rel_static_b = wrapAngle(world.getRotation(rev_b_static).? - world.getRotation(rev_a_dyn).?);
        try std.testing.expect(rev_rel_static_b >= -0.38 and rev_rel_static_b <= 0.38);

        const rev_rel_static_a = wrapAngle(world.getRotation(rev_b_dyn).? - world.getRotation(rev_a_static).?);
        try std.testing.expect(rev_rel_static_a >= -0.38 and rev_rel_static_a <= 0.38);

        world.destroyJoint(wj);
        world.destroyJoint(rj_static_b);
        world.destroyJoint(rj_static_a);
    }
}

test "Physics2D active World conformance" {
    try runWorldConformanceTests(World);
}
