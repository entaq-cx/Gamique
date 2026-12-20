//! Pure-Zig deterministic headless 2D rigid body backend (`BuiltinWorld`).
//!
//! Used when `-Dphysics2d=builtin` (or when Box2D C sources are absent) so all
//! higher-level modules and CI tests run with zero external C dependencies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const types = @import("types.zig");

const Vec2 = math.Vec2;

const BodyState = struct {
    handle: types.BodyHandle = .invalid,
    body_type: types.BodyType,
    position: Vec2,
    rotation: f32,
    linear_velocity: Vec2,
    angular_velocity: f32,
    linear_damping: f32,
    angular_damping: f32,
    gravity_scale: f32,
    fixed_rotation: bool,
    force: Vec2 = Vec2.zero,
    torque: f32 = 0.0,
    mass: f32 = 0.0,
    inv_mass: f32 = 0.0,
    inertia: f32 = 0.0,
    inv_inertia: f32 = 0.0,
    awake: bool = true,
    user_data: u64 = 0,
};

const StoredGeometry = union(enum) {
    circle: struct {
        center: Vec2,
        radius: f32,
    },
    box: struct {
        half_width: f32,
        half_height: f32,
        center: Vec2,
        rotation: f32,
    },
    capsule: struct {
        center1: Vec2,
        center2: Vec2,
        radius: f32,
    },
    segment: struct {
        point1: Vec2,
        point2: Vec2,
    },
    polygon: struct {
        verts: [types.max_polygon_vertices]Vec2,
        count: usize,
        radius: f32,

        inline fn vertices(self: *const @This()) []const Vec2 {
            return self.verts[0..self.count];
        }
    },
};

const ShapeState = struct {
    handle: types.ShapeHandle = .invalid,
    body: types.BodyHandle,
    geometry: StoredGeometry,
    material: types.Material,
    filter: types.Filter,
    is_sensor: bool,
    enable_contact_events: bool,
    enable_sensor_events: bool,
    user_data: u64,
};

const JointState = struct {
    desc: types.JointDesc,
};

const PairKey = struct {
    a: u64,
    b: u64,
};

pub const BuiltinWorld = struct {
    gpa: Allocator,
    gravity: Vec2,
    sub_steps: u32,
    restitution_threshold: f32,
    bodies: core.HandlePool(types.BodyTag, BodyState) = .{},
    shapes: core.HandlePool(types.ShapeTag, ShapeState) = .{},
    joints: core.HandlePool(types.JointTag, JointState) = .{},
    active_contacts: std.AutoHashMapUnmanaged(PairKey, [4]u64) = .{},
    active_sensors: std.AutoHashMapUnmanaged(PairKey, [4]u64) = .{},
    contact_events: std.ArrayList(types.ContactEvent2D) = .empty,
    sensor_events: std.ArrayList(types.SensorEvent2D) = .empty,
    step_count: u64 = 0,

    pub fn init(gpa: Allocator, _: core.Io, config: types.WorldConfig) !BuiltinWorld {
        return .{
            .gpa = gpa,
            .gravity = config.gravity,
            .sub_steps = @max(config.sub_steps, 1),
            .restitution_threshold = @max(config.restitution_threshold, 0.0),
        };
    }

    pub fn deinit(self: *BuiltinWorld) void {
        self.active_contacts.deinit(self.gpa);
        self.active_sensors.deinit(self.gpa);
        self.contact_events.deinit(self.gpa);
        self.sensor_events.deinit(self.gpa);
        self.joints.deinit(self.gpa);
        self.shapes.deinit(self.gpa);
        self.bodies.deinit(self.gpa);
    }

    pub fn step(self: *BuiltinWorld, dt: f32) void {
        if (dt <= 0.0) return;
        self.contact_events.clearRetainingCapacity();
        self.sensor_events.clearRetainingCapacity();

        const sub_dt = dt / @as(f32, @floatFromInt(self.sub_steps));
        var new_contacts: std.AutoHashMapUnmanaged(PairKey, [4]u64) = .{};
        defer new_contacts.deinit(self.gpa);
        var new_sensors: std.AutoHashMapUnmanaged(PairKey, [4]u64) = .{};
        defer new_sensors.deinit(self.gpa);

        for (0..self.sub_steps) |sub_idx| {
            // 1. Integrate forces & velocities
            for (self.bodies.slots.items) |*slot| {
                if (!slot.occupied) continue;
                const b = &slot.value;
                if (b.body_type == .dynamic) {
                    b.linear_velocity = b.linear_velocity.add(
                        self.gravity.scale(b.gravity_scale).add(b.force.scale(b.inv_mass)).scale(sub_dt),
                    );
                    if (!b.fixed_rotation) {
                        b.angular_velocity += (b.torque * b.inv_inertia) * sub_dt;
                    }
                    b.linear_velocity = b.linear_velocity.scale(@max(0.0, 1.0 - b.linear_damping * sub_dt));
                    b.angular_velocity *= @max(0.0, 1.0 - b.angular_damping * sub_dt);
                }
                if (b.body_type != .static) {
                    b.position = b.position.add(b.linear_velocity.scale(sub_dt));
                    if (!b.fixed_rotation) {
                        b.rotation += b.angular_velocity * sub_dt;
                    }
                }
            }

            // 2. Solve joints (position & velocity iterations)
            for (0..4) |_| {
                self.solveJoints(sub_dt);
            }

            // 3. Collide shapes & track contacts/sensors on final substep
            const track_events = (sub_idx + 1 == self.sub_steps);
            self.solveCollisions(track_events, &new_contacts, &new_sensors);
        }

        // Clear accumulated forces
        for (self.bodies.slots.items) |*slot| {
            if (!slot.occupied) continue;
            slot.value.force = Vec2.zero;
            slot.value.torque = 0.0;
        }

        self.emitDiffEvents(&new_contacts, &new_sensors);
        self.step_count += 1;
    }

    pub fn setGravity(self: *BuiltinWorld, gravity: Vec2) void {
        self.gravity = gravity;
    }

    pub fn getGravity(self: *const BuiltinWorld) Vec2 {
        return self.gravity;
    }

    pub fn createBody(self: *BuiltinWorld, desc: types.BodyDesc) !types.BodyHandle {
        const h = try self.bodies.insert(self.gpa, .{
            .body_type = desc.body_type,
            .position = desc.position,
            .rotation = desc.rotation,
            .linear_velocity = desc.linear_velocity,
            .angular_velocity = desc.angular_velocity,
            .linear_damping = desc.linear_damping,
            .angular_damping = desc.angular_damping,
            .gravity_scale = desc.gravity_scale,
            .fixed_rotation = desc.fixed_rotation,
            .user_data = desc.user_data,
        });
        self.bodies.get(h).?.handle = h;
        return h;
    }

    pub fn destroyBody(self: *BuiltinWorld, handle: types.BodyHandle) void {
        _ = self.bodies.remove(self.gpa, handle) orelse return;
        for (self.shapes.slots.items, 0..) |slot, i| {
            if (slot.occupied and slot.value.body.eql(handle)) {
                _ = self.shapes.remove(self.gpa, .{ .index = @intCast(i), .generation = slot.generation });
            }
        }
        for (self.joints.slots.items, 0..) |slot, i| {
            if (slot.occupied and (jointBodyA(slot.value.desc).eql(handle) or jointBodyB(slot.value.desc).eql(handle))) {
                _ = self.joints.remove(self.gpa, .{ .index = @intCast(i), .generation = slot.generation });
            }
        }
    }

    pub fn addShape(self: *BuiltinWorld, body: types.BodyHandle, desc: types.ShapeDesc) !types.ShapeHandle {
        if (!self.bodies.isValid(body)) return error.InvalidHandle;
        const stored_geom: StoredGeometry = switch (desc.geometry) {
            .circle => |cir| .{ .circle = .{ .center = cir.center, .radius = cir.radius } },
            .box => |bx| .{ .box = .{
                .half_width = bx.half_width,
                .half_height = bx.half_height,
                .center = bx.center,
                .rotation = bx.rotation,
            } },
            .capsule => |cap| .{ .capsule = .{
                .center1 = cap.center1,
                .center2 = cap.center2,
                .radius = cap.radius,
            } },
            .segment => |seg| .{ .segment = .{ .point1 = seg.point1, .point2 = seg.point2 } },
            .polygon => |pg| blk: {
                if (pg.vertices.len < 3 or pg.vertices.len > types.max_polygon_vertices) {
                    return error.InvalidPolygon;
                }
                var verts: [types.max_polygon_vertices]Vec2 = undefined;
                @memcpy(verts[0..pg.vertices.len], pg.vertices);
                break :blk .{ .polygon = .{
                    .verts = verts,
                    .count = pg.vertices.len,
                    .radius = pg.radius,
                } };
            },
        };
        const st: ShapeState = .{
            .body = body,
            .geometry = stored_geom,
            .material = desc.material,
            .filter = desc.filter,
            .is_sensor = desc.is_sensor,
            .enable_contact_events = desc.enable_contact_events,
            .enable_sensor_events = desc.enable_sensor_events,
            .user_data = desc.user_data,
        };
        const h = try self.shapes.insert(self.gpa, st);
        self.shapes.get(h).?.handle = h;
        self.recomputeBodyMass(body);
        return h;
    }

    pub fn destroyShape(self: *BuiltinWorld, handle: types.ShapeHandle) void {
        const removed = self.shapes.remove(self.gpa, handle) orelse return;
        self.recomputeBodyMass(removed.body);
    }

    pub fn createJoint(self: *BuiltinWorld, desc: types.JointDesc) !types.JointHandle {
        const ba_h = jointBodyA(desc);
        const bb_h = jointBodyB(desc);
        if (!self.bodies.isValid(ba_h) or !self.bodies.isValid(bb_h)) return error.InvalidHandle;
        return try self.joints.insert(self.gpa, .{
            .desc = desc,
        });
    }

    pub fn destroyJoint(self: *BuiltinWorld, handle: types.JointHandle) void {
        _ = self.joints.remove(self.gpa, handle);
    }

    pub fn isBodyValid(self: *const BuiltinWorld, handle: types.BodyHandle) bool {
        return self.bodies.isValid(handle);
    }

    pub fn getPosition(self: *const BuiltinWorld, handle: types.BodyHandle) ?Vec2 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.position;
    }

    pub fn getRotation(self: *const BuiltinWorld, handle: types.BodyHandle) ?f32 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.rotation;
    }

    pub fn setTransform(self: *BuiltinWorld, handle: types.BodyHandle, pos: Vec2, rot: f32) void {
        const b = self.bodies.get(handle) orelse return;
        b.position = pos;
        b.rotation = rot;
    }

    pub fn getLinearVelocity(self: *const BuiltinWorld, handle: types.BodyHandle) ?Vec2 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.linear_velocity;
    }

    pub fn setLinearVelocity(self: *BuiltinWorld, handle: types.BodyHandle, vel: Vec2) void {
        const b = self.bodies.get(handle) orelse return;
        b.linear_velocity = vel;
    }

    pub fn getAngularVelocity(self: *const BuiltinWorld, handle: types.BodyHandle) ?f32 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.angular_velocity;
    }

    pub fn setAngularVelocity(self: *BuiltinWorld, handle: types.BodyHandle, omega: f32) void {
        const b = self.bodies.get(handle) orelse return;
        b.angular_velocity = omega;
    }

    pub fn applyForceToCenter(self: *BuiltinWorld, handle: types.BodyHandle, force: Vec2) void {
        const b = self.bodies.get(handle) orelse return;
        b.force = b.force.add(force);
    }

    pub fn applyLinearImpulseToCenter(self: *BuiltinWorld, handle: types.BodyHandle, impulse: Vec2) void {
        const b = self.bodies.get(handle) orelse return;
        if (b.body_type == .dynamic) {
            b.linear_velocity = b.linear_velocity.add(impulse.scale(b.inv_mass));
        }
    }

    pub fn applyTorque(self: *BuiltinWorld, handle: types.BodyHandle, torque: f32) void {
        const b = self.bodies.get(handle) orelse return;
        b.torque += torque;
    }

    pub fn getMass(self: *const BuiltinWorld, handle: types.BodyHandle) f32 {
        const b = self.bodies.getConst(handle) orelse return 0.0;
        return b.mass;
    }

    pub fn getUserData(self: *const BuiltinWorld, handle: types.BodyHandle) ?u64 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.user_data;
    }

    pub fn castRayClosest(
        self: *const BuiltinWorld,
        origin: Vec2,
        translation: Vec2,
        mask_bits: u64,
    ) ?types.RayCastHit2D {
        var best: ?types.RayCastHit2D = null;
        for (self.shapes.slots.items) |slot| {
            if (!slot.occupied) continue;
            const s = &slot.value;
            if ((s.filter.category_bits & mask_bits) == 0) continue;
            const b = self.bodies.getConst(s.body) orelse continue;
            if (raycastShape(b.*, s, origin, translation)) |hit| {
                if (best == null or hit.fraction < best.?.fraction) {
                    best = hit;
                }
            }
        }
        return best;
    }

    pub fn castRayAll(
        self: *const BuiltinWorld,
        gpa: Allocator,
        origin: Vec2,
        translation: Vec2,
        mask_bits: u64,
    ) ![]types.RayCastHit2D {
        var hits: std.ArrayList(types.RayCastHit2D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.shapes.slots.items) |slot| {
            if (!slot.occupied) continue;
            const s = &slot.value;
            if ((s.filter.category_bits & mask_bits) == 0) continue;
            const b = self.bodies.getConst(s.body) orelse continue;
            if (raycastShape(b.*, s, origin, translation)) |hit| {
                try hits.append(gpa, hit);
            }
        }
        std.mem.sort(types.RayCastHit2D, hits.items, {}, struct {
            fn lessThan(_: void, a: types.RayCastHit2D, b: types.RayCastHit2D) bool {
                return a.fraction < b.fraction;
            }
        }.lessThan);
        return hits.toOwnedSlice(gpa);
    }

    pub fn overlapAabb(
        self: *const BuiltinWorld,
        gpa: Allocator,
        lower: Vec2,
        upper: Vec2,
        mask_bits: u64,
    ) ![]types.OverlapHit2D {
        var hits: std.ArrayList(types.OverlapHit2D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.shapes.slots.items) |slot| {
            if (!slot.occupied) continue;
            const s = &slot.value;
            if ((s.filter.category_bits & mask_bits) == 0) continue;
            const b = self.bodies.getConst(s.body) orelse continue;
            const bounds = shapeAabb(b.*, s);
            if (bounds.min.x <= upper.x and bounds.max.x >= lower.x and
                bounds.min.y <= upper.y and bounds.max.y >= lower.y)
            {
                try hits.append(gpa, .{ .shape = s.handle, .body = s.body, .user_data = s.user_data });
            }
        }
        return hits.toOwnedSlice(gpa);
    }

    pub fn overlapPoint(
        self: *const BuiltinWorld,
        gpa: Allocator,
        point: Vec2,
        mask_bits: u64,
    ) ![]types.OverlapHit2D {
        var hits: std.ArrayList(types.OverlapHit2D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.shapes.slots.items) |slot| {
            if (!slot.occupied) continue;
            const s = &slot.value;
            if ((s.filter.category_bits & mask_bits) == 0) continue;
            const b = self.bodies.getConst(s.body) orelse continue;
            if (pointInShape(b.*, s, point)) {
                try hits.append(gpa, .{ .shape = s.handle, .body = s.body, .user_data = s.user_data });
            }
        }
        return hits.toOwnedSlice(gpa);
    }

    pub fn pollContactEvents(self: *const BuiltinWorld, gpa: Allocator) ![]types.ContactEvent2D {
        return try gpa.dupe(types.ContactEvent2D, self.contact_events.items);
    }

    pub fn pollSensorEvents(self: *const BuiltinWorld, gpa: Allocator) ![]types.SensorEvent2D {
        return try gpa.dupe(types.SensorEvent2D, self.sensor_events.items);
    }

    pub fn stats(self: *const BuiltinWorld) types.Physics2DStats {
        var awake: usize = 0;
        for (self.bodies.slots.items) |slot| {
            if (slot.occupied and slot.value.body_type != .static) awake += 1;
        }
        return .{
            .body_count = self.bodies.count(),
            .shape_count = self.shapes.count(),
            .joint_count = self.joints.count(),
            .awake_bodies = awake,
            .step_count = self.step_count,
        };
    }

    // -----------------------------------------------------------------------
    // Internal Solver Helpers
    // -----------------------------------------------------------------------

    fn recomputeBodyMass(self: *BuiltinWorld, body_h: types.BodyHandle) void {
        const b = self.bodies.get(body_h) orelse return;
        if (b.body_type != .dynamic) {
            b.mass = 0.0;
            b.inv_mass = 0.0;
            b.inertia = 0.0;
            b.inv_inertia = 0.0;
            return;
        }
        var total_mass: f32 = 0.0;
        var total_inertia: f32 = 0.0;
        for (self.shapes.slots.items) |*slot| {
            if (!slot.occupied or !slot.value.body.eql(body_h)) continue;
            const s = &slot.value;
            if (s.is_sensor) continue;
            const d = @max(s.material.density, 0.001);
            switch (s.geometry) {
                .circle => |cir| {
                    const m = std.math.pi * cir.radius * cir.radius * d;
                    total_mass += m;
                    total_inertia += 0.5 * m * cir.radius * cir.radius;
                },
                .box => |bx| {
                    const w = bx.half_width * 2.0;
                    const h = bx.half_height * 2.0;
                    const m = w * h * d;
                    total_mass += m;
                    total_inertia += m * (w * w + h * h) / 12.0;
                },
                .capsule => |cap| {
                    const len = cap.center1.distance(cap.center2);
                    const m = (std.math.pi * cap.radius * cap.radius + 2.0 * cap.radius * len) * d;
                    total_mass += m;
                    total_inertia += m * (cap.radius * cap.radius + len * len / 12.0);
                },
                .segment => {
                    total_mass += 1.0 * d;
                    total_inertia += 0.5 * d;
                },
                .polygon => |*pg| {
                    const verts = pg.vertices();
                    var area: f32 = 0.0;
                    for (0..verts.len) |i| {
                        const v0 = verts[i];
                        const v1 = verts[(i + 1) % verts.len];
                        area += 0.5 * v0.cross(v1);
                    }
                    const m = @max(@abs(area), 0.01) * d;
                    total_mass += m;
                    total_inertia += m * 0.25;
                },
            }
        }
        if (total_mass <= 0.0) {
            total_mass = 1.0;
            total_inertia = 0.5;
        }
        b.mass = total_mass;
        b.inv_mass = 1.0 / total_mass;
        b.inertia = @max(total_inertia, 0.05);
        b.inv_inertia = if (b.fixed_rotation) 0.0 else 1.0 / b.inertia;
    }

    fn solveJoints(self: *BuiltinWorld, dt: f32) void {
        for (self.joints.slots.items) |slot| {
            if (!slot.occupied) continue;
            const j = slot.value;
            switch (j.desc) {
                .distance => |d| {
                    const ba = self.bodies.get(d.body_a) orelse continue;
                    const bb = self.bodies.get(d.body_b) orelse continue;
                    const pa = worldPoint(ba.*, d.local_anchor_a);
                    const pb = worldPoint(bb.*, d.local_anchor_b);
                    const delta = pb.sub(pa);
                    const dist = delta.length();
                    if (dist < 1e-6) continue;
                    const dir = delta.scale(1.0 / dist);
                    const w_sum = ba.inv_mass + bb.inv_mass;
                    if (w_sum <= 0.0) continue;

                    const target_len = if (d.enable_limit)
                        std.math.clamp(dist, d.min_length, d.max_length)
                    else
                        d.length;
                    const err = dist - target_len;
                    const stiffness: f32 = if (d.enable_spring) 0.2 else 0.8;
                    const corr = dir.scale(err * stiffness / w_sum);
                    ba.position = ba.position.add(corr.scale(ba.inv_mass));
                    bb.position = bb.position.sub(corr.scale(bb.inv_mass));

                    const rel_v = bb.linear_velocity.sub(ba.linear_velocity).dot(dir);
                    const j_imp = -rel_v / w_sum;
                    ba.linear_velocity = ba.linear_velocity.sub(dir.scale(j_imp * ba.inv_mass));
                    bb.linear_velocity = bb.linear_velocity.add(dir.scale(j_imp * bb.inv_mass));
                },
                .revolute => |r| {
                    const ba = self.bodies.get(r.body_a) orelse continue;
                    const bb = self.bodies.get(r.body_b) orelse continue;
                    const pa = worldPoint(ba.*, r.local_anchor_a);
                    const pb = worldPoint(bb.*, r.local_anchor_b);
                    const w_sum = ba.inv_mass + bb.inv_mass;
                    if (w_sum > 0.0) {
                        const diff = pb.sub(pa).scale(0.85 / w_sum);
                        ba.position = ba.position.add(diff.scale(ba.inv_mass));
                        bb.position = bb.position.sub(diff.scale(bb.inv_mass));
                        const rv = bb.linear_velocity.sub(ba.linear_velocity).scale(0.5 / w_sum);
                        ba.linear_velocity = ba.linear_velocity.add(rv.scale(ba.inv_mass));
                        bb.linear_velocity = bb.linear_velocity.sub(rv.scale(bb.inv_mass));
                    }
                    const wi_sum = ba.inv_inertia + bb.inv_inertia;
                    if (r.enable_motor and wi_sum > 0.0) {
                        const target_w = r.motor_speed;
                        const dw = std.math.clamp(target_w - (bb.angular_velocity - ba.angular_velocity), -r.max_motor_torque * dt, r.max_motor_torque * dt);
                        bb.angular_velocity += dw * (bb.inv_inertia / wi_sum);
                        ba.angular_velocity -= dw * (ba.inv_inertia / wi_sum);
                    }
                    if (r.enable_limit and wi_sum > 0.0) {
                        const ang = wrapAngle(bb.rotation - ba.rotation);
                        if (ang < r.lower_angle) {
                            const corr = r.lower_angle - ang;
                            bb.rotation += corr * (bb.inv_inertia / wi_sum) * 0.8;
                            ba.rotation -= corr * (ba.inv_inertia / wi_sum) * 0.8;
                            const rel_w = bb.angular_velocity - ba.angular_velocity;
                            if (rel_w < 0.0) {
                                bb.angular_velocity -= rel_w * (bb.inv_inertia / wi_sum);
                                ba.angular_velocity += rel_w * (ba.inv_inertia / wi_sum);
                            }
                        } else if (ang > r.upper_angle) {
                            const corr = ang - r.upper_angle;
                            bb.rotation -= corr * (bb.inv_inertia / wi_sum) * 0.8;
                            ba.rotation += corr * (ba.inv_inertia / wi_sum) * 0.8;
                            const rel_w = bb.angular_velocity - ba.angular_velocity;
                            if (rel_w > 0.0) {
                                bb.angular_velocity -= rel_w * (bb.inv_inertia / wi_sum);
                                ba.angular_velocity += rel_w * (ba.inv_inertia / wi_sum);
                            }
                        }
                    }
                },
                .weld => |w| {
                    const ba = self.bodies.get(w.body_a) orelse continue;
                    const bb = self.bodies.get(w.body_b) orelse continue;
                    const pa = worldPoint(ba.*, w.local_anchor_a);
                    const pb = worldPoint(bb.*, w.local_anchor_b);
                    const w_sum = ba.inv_mass + bb.inv_mass;
                    if (w_sum > 0.0) {
                        const diff = pb.sub(pa).scale(0.9 / w_sum);
                        ba.position = ba.position.add(diff.scale(ba.inv_mass));
                        bb.position = bb.position.sub(diff.scale(bb.inv_mass));
                    }
                    const wi_sum = ba.inv_inertia + bb.inv_inertia;
                    if (wi_sum > 0.0) {
                        const a_err = wrapAngle((bb.rotation - ba.rotation) - w.reference_angle);
                        ba.rotation += a_err * (ba.inv_inertia / wi_sum) * 0.9;
                        bb.rotation -= a_err * (bb.inv_inertia / wi_sum) * 0.9;
                        const av_err = bb.angular_velocity - ba.angular_velocity;
                        ba.angular_velocity += av_err * (ba.inv_inertia / wi_sum) * 0.5;
                        bb.angular_velocity -= av_err * (bb.inv_inertia / wi_sum) * 0.5;
                    }
                },
                .prismatic => |p| {
                    const ba = self.bodies.get(p.body_a) orelse continue;
                    const bb = self.bodies.get(p.body_b) orelse continue;
                    const axis = p.local_axis_a.normalize().rotate(ba.rotation);
                    const perp = axis.perp();
                    const pa = worldPoint(ba.*, p.local_anchor_a);
                    const pb = worldPoint(bb.*, p.local_anchor_b);
                    const d = pb.sub(pa);
                    const w_sum = ba.inv_mass + bb.inv_mass;
                    if (w_sum > 0.0) {
                        // Lock perpendicular offset
                        const perp_err = d.dot(perp);
                        const corr = perp.scale(perp_err * 0.85 / w_sum);
                        ba.position = ba.position.add(corr.scale(ba.inv_mass));
                        bb.position = bb.position.sub(corr.scale(bb.inv_mass));

                        if (p.enable_limit) {
                            const proj = d.dot(axis);
                            const clamped = std.math.clamp(proj, p.lower_translation, p.upper_translation);
                            const err_ax = proj - clamped;
                            const ax_corr = axis.scale(err_ax * 0.85 / w_sum);
                            ba.position = ba.position.add(ax_corr.scale(ba.inv_mass));
                            bb.position = bb.position.sub(ax_corr.scale(bb.inv_mass));
                        }
                        if (p.enable_motor) {
                            const cur_v = bb.linear_velocity.sub(ba.linear_velocity).dot(axis);
                            const dv = std.math.clamp(p.motor_speed - cur_v, -p.max_motor_force * dt, p.max_motor_force * dt);
                            bb.linear_velocity = bb.linear_velocity.add(axis.scale(dv * bb.inv_mass / w_sum));
                            ba.linear_velocity = ba.linear_velocity.sub(axis.scale(dv * ba.inv_mass / w_sum));
                        }
                    }
                },
            }
        }
    }

    fn solveCollisions(
        self: *BuiltinWorld,
        track_events: bool,
        new_contacts: *std.AutoHashMapUnmanaged(PairKey, [4]u64),
        new_sensors: *std.AutoHashMapUnmanaged(PairKey, [4]u64),
    ) void {
        const len = self.shapes.slots.items.len;
        for (0..len) |i| {
            if (!self.shapes.slots.items[i].occupied) continue;
            for (i + 1..len) |j| {
                if (!self.shapes.slots.items[j].occupied) continue;
                const sa = &self.shapes.slots.items[i].value;
                const sb = &self.shapes.slots.items[j].value;
                if (sa.body.eql(sb.body)) continue;
                if (!filterPasses(sa.filter, sb.filter)) continue;

                const ba = self.bodies.get(sa.body) orelse continue;
                const bb = self.bodies.get(sb.body) orelse continue;
                if (ba.body_type == .static and bb.body_type == .static) continue;

                const col = collideShapes(ba.*, sa, bb.*, sb) orelse continue;
                const key: PairKey = .{ .a = sa.handle.toU64(), .b = sb.handle.toU64() };

                if (sa.is_sensor or sb.is_sensor) {
                    if (track_events and (sa.enable_sensor_events and sb.enable_sensor_events)) {
                        const s_shape = if (sa.is_sensor) sa.handle else sb.handle;
                        const v_shape = if (sa.is_sensor) sb.handle else sa.handle;
                        const s_body = if (sa.is_sensor) sa.body else sb.body;
                        const v_body = if (sa.is_sensor) sb.body else sa.body;
                        new_sensors.put(self.gpa, key, .{
                            s_shape.toU64(),
                            v_shape.toU64(),
                            s_body.toU64(),
                            v_body.toU64(),
                        }) catch {};
                    }
                    continue;
                }
                if (self.areBodiesCollisionDisabledByJoint(sa.body, sb.body)) continue;

                if (track_events and (sa.enable_contact_events or sb.enable_contact_events)) {
                    new_contacts.put(self.gpa, key, .{
                        sa.handle.toU64(),
                        sb.handle.toU64(),
                        sa.body.toU64(),
                        sb.body.toU64(),
                    }) catch {};
                }

                // Position resolution
                const inv_mass_sum = ba.inv_mass + bb.inv_mass;
                if (inv_mass_sum <= 0.0) continue;
                const slop: f32 = 0.002;
                const pen = @max(col.depth - slop, 0.0);
                const corr = col.normal.scale((pen * 0.8) / inv_mass_sum);
                ba.position = ba.position.sub(corr.scale(ba.inv_mass));
                bb.position = bb.position.add(corr.scale(bb.inv_mass));

                // Velocity impulse + restitution + Coulomb friction
                const rv = bb.linear_velocity.sub(ba.linear_velocity);
                const vel_along_normal = rv.dot(col.normal);
                if (vel_along_normal > 0.0) continue;

                const e = if (@abs(vel_along_normal) > self.restitution_threshold) @max(sa.material.restitution, sb.material.restitution) else 0.0;
                const jn = -(1.0 + e) * vel_along_normal / inv_mass_sum;
                const impulse = col.normal.scale(jn);
                ba.linear_velocity = ba.linear_velocity.sub(impulse.scale(ba.inv_mass));
                bb.linear_velocity = bb.linear_velocity.add(impulse.scale(bb.inv_mass));

                // Friction
                const rv2 = bb.linear_velocity.sub(ba.linear_velocity);
                const tang_raw = rv2.sub(col.normal.scale(rv2.dot(col.normal)));
                const tang_len = tang_raw.length();
                if (tang_len > 1e-5) {
                    const tang = tang_raw.scale(1.0 / tang_len);
                    const mu = @sqrt(@max(sa.material.friction, 0.0) * @max(sb.material.friction, 0.0));
                    var jt = -rv2.dot(tang) / inv_mass_sum;
                    const max_f = jn * mu;
                    jt = std.math.clamp(jt, -max_f, max_f);
                    const f_imp = tang.scale(jt);
                    ba.linear_velocity = ba.linear_velocity.sub(f_imp.scale(ba.inv_mass));
                    bb.linear_velocity = bb.linear_velocity.add(f_imp.scale(bb.inv_mass));
                }
            }
        }
    }

    fn emitDiffEvents(
        self: *BuiltinWorld,
        new_contacts: *const std.AutoHashMapUnmanaged(PairKey, [4]u64),
        new_sensors: *const std.AutoHashMapUnmanaged(PairKey, [4]u64),
    ) void {
        // Contacts begin
        var it_nc = new_contacts.iterator();
        while (it_nc.next()) |e| {
            if (!self.active_contacts.contains(e.key_ptr.*)) {
                const v = e.value_ptr.*;
                self.contact_events.append(self.gpa, .{
                    .kind = .begin_touch,
                    .shape_a = types.ShapeHandle.fromU64(v[0]),
                    .shape_b = types.ShapeHandle.fromU64(v[1]),
                    .body_a = types.BodyHandle.fromU64(v[2]),
                    .body_b = types.BodyHandle.fromU64(v[3]),
                }) catch {};
            }
        }
        // Contacts end
        var it_oc = self.active_contacts.iterator();
        while (it_oc.next()) |e| {
            if (!new_contacts.contains(e.key_ptr.*)) {
                const v = e.value_ptr.*;
                self.contact_events.append(self.gpa, .{
                    .kind = .end_touch,
                    .shape_a = types.ShapeHandle.fromU64(v[0]),
                    .shape_b = types.ShapeHandle.fromU64(v[1]),
                    .body_a = types.BodyHandle.fromU64(v[2]),
                    .body_b = types.BodyHandle.fromU64(v[3]),
                }) catch {};
            }
        }
        self.active_contacts.clearRetainingCapacity();
        var it_copy_c = new_contacts.iterator();
        while (it_copy_c.next()) |e| {
            self.active_contacts.put(self.gpa, e.key_ptr.*, e.value_ptr.*) catch {};
        }

        // Sensors begin
        var it_ns = new_sensors.iterator();
        while (it_ns.next()) |e| {
            if (!self.active_sensors.contains(e.key_ptr.*)) {
                const v = e.value_ptr.*;
                self.sensor_events.append(self.gpa, .{
                    .kind = .begin_touch,
                    .sensor_shape = types.ShapeHandle.fromU64(v[0]),
                    .visitor_shape = types.ShapeHandle.fromU64(v[1]),
                    .sensor_body = types.BodyHandle.fromU64(v[2]),
                    .visitor_body = types.BodyHandle.fromU64(v[3]),
                }) catch {};
            }
        }
        // Sensors end
        var it_os = self.active_sensors.iterator();
        while (it_os.next()) |e| {
            if (!new_sensors.contains(e.key_ptr.*)) {
                const v = e.value_ptr.*;
                self.sensor_events.append(self.gpa, .{
                    .kind = .end_touch,
                    .sensor_shape = types.ShapeHandle.fromU64(v[0]),
                    .visitor_shape = types.ShapeHandle.fromU64(v[1]),
                    .sensor_body = types.BodyHandle.fromU64(v[2]),
                    .visitor_body = types.BodyHandle.fromU64(v[3]),
                }) catch {};
            }
        }
        self.active_sensors.clearRetainingCapacity();
        var it_copy_s = new_sensors.iterator();
        while (it_copy_s.next()) |e| {
            self.active_sensors.put(self.gpa, e.key_ptr.*, e.value_ptr.*) catch {};
        }
    }

    fn areBodiesCollisionDisabledByJoint(self: *const BuiltinWorld, a: types.BodyHandle, b: types.BodyHandle) bool {
        for (self.joints.slots.items) |slot| {
            if (!slot.occupied) continue;
            const ja = jointBodyA(slot.value.desc);
            const jb = jointBodyB(slot.value.desc);
            if ((ja.eql(a) and jb.eql(b)) or (ja.eql(b) and jb.eql(a))) {
                if (!jointCollideConnected(slot.value.desc)) return true;
            }
        }
        return false;
    }
};

fn jointCollideConnected(desc: types.JointDesc) bool {
    return switch (desc) {
        .distance => |d| d.collide_connected,
        .revolute => |r| r.collide_connected,
        .weld => |w| w.collide_connected,
        .prismatic => |p| p.collide_connected,
    };
}

fn jointBodyA(desc: types.JointDesc) types.BodyHandle {
    return switch (desc) {
        .distance => |d| d.body_a,
        .revolute => |r| r.body_a,
        .weld => |w| w.body_a,
        .prismatic => |p| p.body_a,
    };
}

fn jointBodyB(desc: types.JointDesc) types.BodyHandle {
    return switch (desc) {
        .distance => |d| d.body_b,
        .revolute => |r| r.body_b,
        .weld => |w| w.body_b,
        .prismatic => |p| p.body_b,
    };
}

fn filterPasses(a: types.Filter, b: types.Filter) bool {
    if (a.group_index != 0 and a.group_index == b.group_index) {
        return a.group_index > 0;
    }
    return (a.mask_bits & b.category_bits) != 0 and (b.mask_bits & a.category_bits) != 0;
}

inline fn wrapAngle(angle: f32) f32 {
    return std.math.atan2(@sin(angle), @cos(angle));
}

inline fn worldPoint(b: BodyState, local: Vec2) Vec2 {
    return b.position.add(local.rotate(b.rotation));
}

const ProxyShape = union(enum) {
    circle: struct { c: Vec2, r: f32 },
    aabb: struct { min: Vec2, max: Vec2 },
};

fn toProxy(b: BodyState, s: *const ShapeState) ProxyShape {
    switch (s.geometry) {
        .circle => |cir| return .{ .circle = .{ .c = worldPoint(b, cir.center), .r = cir.radius } },
        .box => |bx| {
            const wc = worldPoint(b, bx.center);
            const rot = b.rotation + bx.rotation;
            const c = @abs(@cos(rot));
            const sn = @abs(@sin(rot));
            const ex = c * bx.half_width + sn * bx.half_height;
            const ey = sn * bx.half_width + c * bx.half_height;
            return .{ .aabb = .{ .min = wc.sub(Vec2.init(ex, ey)), .max = wc.add(Vec2.init(ex, ey)) } };
        },
        .capsule => |cap| {
            const p1 = worldPoint(b, cap.center1);
            const p2 = worldPoint(b, cap.center2);
            return .{ .aabb = .{
                .min = Vec2.init(@min(p1.x, p2.x) - cap.radius, @min(p1.y, p2.y) - cap.radius),
                .max = Vec2.init(@max(p1.x, p2.x) + cap.radius, @max(p1.y, p2.y) + cap.radius),
            } };
        },
        .segment => |seg| {
            const p1 = worldPoint(b, seg.point1);
            const p2 = worldPoint(b, seg.point2);
            return .{ .aabb = .{
                .min = Vec2.init(@min(p1.x, p2.x) - 0.01, @min(p1.y, p2.y) - 0.01),
                .max = Vec2.init(@max(p1.x, p2.x) + 0.01, @max(p1.y, p2.y) + 0.01),
            } };
        },
        .polygon => |*pg| {
            const verts = pg.vertices();
            var min_v = worldPoint(b, verts[0]);
            var max_v = min_v;
            for (verts[1..]) |v| {
                const w = worldPoint(b, v);
                min_v = Vec2.init(@min(min_v.x, w.x), @min(min_v.y, w.y));
                max_v = Vec2.init(@max(max_v.x, w.x), @max(max_v.y, w.y));
            }
            return .{ .aabb = .{
                .min = min_v.sub(Vec2.splat(pg.radius)),
                .max = max_v.add(Vec2.splat(pg.radius)),
            } };
        },
    }
}

fn shapeAabb(b: BodyState, s: *const ShapeState) struct { min: Vec2, max: Vec2 } {
    return switch (toProxy(b, s)) {
        .circle => |c| .{ .min = c.c.sub(Vec2.splat(c.r)), .max = c.c.add(Vec2.splat(c.r)) },
        .aabb => |a| .{ .min = a.min, .max = a.max },
    };
}

fn pointInShape(b: BodyState, s: *const ShapeState, pt: Vec2) bool {
    return switch (toProxy(b, s)) {
        .circle => |c| pt.sub(c.c).lengthSq() <= c.r * c.r,
        .aabb => |a| pt.x >= a.min.x and pt.x <= a.max.x and pt.y >= a.min.y and pt.y <= a.max.y,
    };
}

const CollisionInfo = struct {
    normal: Vec2, // Points A -> B
    depth: f32,
};

fn collideShapes(ba: BodyState, sa: *const ShapeState, bb: BodyState, sb: *const ShapeState) ?CollisionInfo {
    const pa = toProxy(ba, sa);
    const pb = toProxy(bb, sb);
    switch (pa) {
        .circle => |ca| switch (pb) {
            .circle => |cb| {
                const d = cb.c.sub(ca.c);
                const dist = d.length();
                const r_sum = ca.r + cb.r;
                if (dist >= r_sum) return null;
                const n = if (dist > 1e-6) d.scale(1.0 / dist) else Vec2.unit_y;
                return .{ .normal = n, .depth = r_sum - dist };
            },
            .aabb => |ab| return collideCircleAabb(ca.c, ca.r, ab.min, ab.max),
        },
        .aabb => |aa| switch (pb) {
            .circle => |cb| {
                const c = collideCircleAabb(cb.c, cb.r, aa.min, aa.max) orelse return null;
                return .{ .normal = c.normal.scale(-1.0), .depth = c.depth };
            },
            .aabb => |ab| {
                const ox = @min(aa.max.x, ab.max.x) - @max(aa.min.x, ab.min.x);
                if (ox <= 0.0) return null;
                const oy = @min(aa.max.y, ab.max.y) - @max(aa.min.y, ab.min.y);
                if (oy <= 0.0) return null;
                const ca = aa.min.add(aa.max).scale(0.5);
                const cb = ab.min.add(ab.max).scale(0.5);
                if (ox < oy) {
                    const sgn: f32 = if (cb.x >= ca.x) 1.0 else -1.0;
                    return .{ .normal = Vec2.init(sgn, 0.0), .depth = ox };
                } else {
                    const sgn: f32 = if (cb.y >= ca.y) 1.0 else -1.0;
                    return .{ .normal = Vec2.init(0.0, sgn), .depth = oy };
                }
            },
        },
    }
}

fn collideCircleAabb(c: Vec2, r: f32, bmin: Vec2, bmax: Vec2) ?CollisionInfo {
    const closest = Vec2.init(
        std.math.clamp(c.x, bmin.x, bmax.x),
        std.math.clamp(c.y, bmin.y, bmax.y),
    );
    const d = closest.sub(c);
    const dist_sq = d.lengthSq();
    if (dist_sq > r * r) return null;
    const dist = @sqrt(dist_sq);
    if (dist > 1e-6) {
        return .{ .normal = d.scale(1.0 / dist), .depth = r - dist };
    }
    // Circle center inside AABB: push out along nearest edge
    const dl = c.x - bmin.x;
    const dr = bmax.x - c.x;
    const db = c.y - bmin.y;
    const dt = bmax.y - c.y;
    const m = @min(@min(dl, dr), @min(db, dt));
    if (m == dl) return .{ .normal = Vec2.init(1.0, 0.0), .depth = r + dl };
    if (m == dr) return .{ .normal = Vec2.init(-1.0, 0.0), .depth = r + dr };
    if (m == db) return .{ .normal = Vec2.init(0.0, 1.0), .depth = r + db };
    return .{ .normal = Vec2.init(0.0, -1.0), .depth = r + dt };
}

fn raycastShape(b: BodyState, s: *const ShapeState, origin: Vec2, translation: Vec2) ?types.RayCastHit2D {
    switch (toProxy(b, s)) {
        .circle => |cir| {
            const f = origin.sub(cir.c);
            const a = translation.dot(translation);
            if (a < 1e-12) return null;
            const half_b = f.dot(translation);
            const c_val = f.dot(f) - cir.r * cir.r;
            const disc = half_b * half_b - a * c_val;
            if (disc < 0.0) return null;
            const t = (-half_b - @sqrt(disc)) / a;
            if (t < 0.0 or t > 1.0) return null;
            const pt = origin.add(translation.scale(t));
            const n = pt.sub(cir.c).normalize();
            return .{ .shape = s.handle, .body = s.body, .point = pt, .normal = n, .fraction = t, .user_data = s.user_data };
        },
        .aabb => |ab| {
            var tmin: f32 = 0.0;
            var tmax: f32 = 1.0;
            var hit_n = Vec2.zero;

            inline for (.{ 0, 1 }) |axis| {
                const o = if (axis == 0) origin.x else origin.y;
                const d = if (axis == 0) translation.x else translation.y;
                const mn = if (axis == 0) ab.min.x else ab.min.y;
                const mx = if (axis == 0) ab.max.x else ab.max.y;
                if (@abs(d) < 1e-9) {
                    if (o < mn or o > mx) return null;
                } else {
                    const inv_d = 1.0 / d;
                    var t1 = (mn - o) * inv_d;
                    var t2 = (mx - o) * inv_d;
                    var n = if (axis == 0) Vec2.init(-1.0, 0.0) else Vec2.init(0.0, -1.0);
                    if (t1 > t2) {
                        std.mem.swap(f32, &t1, &t2);
                        n = n.scale(-1.0);
                    }
                    if (t1 > tmin) {
                        tmin = t1;
                        hit_n = n;
                    }
                    if (t2 < tmax) tmax = t2;
                    if (tmin > tmax) return null;
                }
            }
            if (tmin < 0.0 or tmin > 1.0) return null;
            return .{
                .shape = s.handle,
                .body = s.body,
                .point = origin.add(translation.scale(tmin)),
                .normal = hit_n,
                .fraction = tmin,
                .user_data = s.user_data,
            };
        },
    }
}
