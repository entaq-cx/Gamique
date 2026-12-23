//! Pure-Zig deterministic headless 3D rigid body + character controller backend (`BuiltinWorld`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const types = @import("types.zig");

const Vec3 = math.Vec3;
const Quat = math.Quat;
const Aabb = math.Aabb;

const BodyState = struct {
    handle: types.BodyHandle = .invalid,
    shape: types.Shape3D,
    motion_type: types.MotionType,
    position: Vec3,
    rotation: Quat,
    linear_velocity: Vec3,
    angular_velocity: Vec3,
    friction: f32,
    restitution: f32,
    linear_damping: f32,
    angular_damping: f32,
    gravity_factor: f32,
    mass: f32,
    inv_mass: f32,
    is_sensor: bool,
    force: Vec3 = Vec3.zero,
    user_data: u64,
};

const CharacterData = struct {
    position: Vec3,
    rotation: Quat,
    linear_velocity: Vec3 = Vec3.zero,
    capsule_half_height: f32,
    capsule_radius: f32,
    max_slope_cos: f32,
    step_up_height: f32,
    stick_to_floor_down: f32,
    ground_state: types.GroundState = .in_air,
    ground_normal: Vec3 = Vec3.up,
    ground_velocity: Vec3 = Vec3.zero,
    ground_body: types.BodyHandle = .invalid,
    user_data: u64,
};

pub const BuiltinWorld = struct {
    gpa: Allocator,
    gravity: Vec3,
    collision_steps: u32,
    bodies: core.HandlePool(types.BodyTag, BodyState) = .{},
    characters: core.HandlePool(types.CharacterTag, CharacterData) = .{},
    step_count: u64 = 0,

    pub fn init(gpa: Allocator, _: core.Io, config: types.WorldConfig) !BuiltinWorld {
        return .{
            .gpa = gpa,
            .gravity = config.gravity,
            .collision_steps = @max(config.collision_steps, 1),
        };
    }

    pub fn deinit(self: *BuiltinWorld) void {
        self.characters.deinit(self.gpa);
        self.bodies.deinit(self.gpa);
    }

    pub fn step(self: *BuiltinWorld, dt: f32) void {
        if (dt <= 0.0) return;

        const sub_steps: usize = @intCast(self.collision_steps);
        const sub_dt = dt / @as(f32, @floatFromInt(sub_steps));

        for (0..sub_steps) |_| {
            for (self.bodies.slots.items) |*slot| {
                if (!slot.occupied) continue;
                const b = &slot.value;
                if (b.motion_type == .dynamic) {
                    const acc = self.gravity.scale(b.gravity_factor).add(b.force.scale(b.inv_mass));
                    b.linear_velocity = b.linear_velocity.add(acc.scale(sub_dt));
                    b.linear_velocity = b.linear_velocity.scale(@max(0.0, 1.0 - b.linear_damping * sub_dt));
                    b.angular_velocity = b.angular_velocity.scale(@max(0.0, 1.0 - b.angular_damping * sub_dt));
                }
                if (b.motion_type != .static) {
                    b.position = b.position.add(b.linear_velocity.scale(sub_dt));
                    if (b.angular_velocity.lengthSq() > 1e-12) {
                        const wq = Quat.init(b.angular_velocity.x, b.angular_velocity.y, b.angular_velocity.z, 0.0);
                        const dq = wq.mul(b.rotation);
                        const half_dt = 0.5 * sub_dt;
                        b.rotation = Quat.init(
                            b.rotation.x + dq.x * half_dt,
                            b.rotation.y + dq.y * half_dt,
                            b.rotation.z + dq.z * half_dt,
                            b.rotation.w + dq.w * half_dt,
                        ).normalize();
                    }
                }
            }

            self.solveBodyCollisions();
        }

        for (self.bodies.slots.items) |*slot| {
            if (!slot.occupied) continue;
            slot.value.force = Vec3.zero;
        }
        self.step_count += 1;
    }

    pub fn setGravity(self: *BuiltinWorld, gravity: Vec3) void {
        self.gravity = gravity;
    }

    pub fn getGravity(self: *const BuiltinWorld) Vec3 {
        return self.gravity;
    }

    pub fn createBody(self: *BuiltinWorld, desc: types.BodyDesc) !types.BodyHandle {
        const mass: f32 = if (desc.motion_type != .dynamic)
            0.0
        else if (desc.mass_override > 0.0)
            desc.mass_override
        else
            1.0;

        const h = try self.bodies.insert(self.gpa, .{
            .shape = desc.shape,
            .motion_type = desc.motion_type,
            .position = desc.position,
            .rotation = desc.rotation.normalize(),
            .linear_velocity = desc.linear_velocity,
            .angular_velocity = desc.angular_velocity,
            .friction = desc.friction,
            .restitution = desc.restitution,
            .linear_damping = desc.linear_damping,
            .angular_damping = desc.angular_damping,
            .gravity_factor = desc.gravity_factor,
            .mass = mass,
            .inv_mass = if (mass > 0.0) 1.0 / mass else 0.0,
            .is_sensor = desc.is_sensor,
            .user_data = desc.user_data,
        });
        self.bodies.get(h).?.handle = h;
        return h;
    }

    pub fn destroyBody(self: *BuiltinWorld, handle: types.BodyHandle) void {
        _ = self.bodies.remove(self.gpa, handle);
    }

    pub fn isBodyValid(self: *const BuiltinWorld, handle: types.BodyHandle) bool {
        return self.bodies.isValid(handle);
    }

    pub fn getPosition(self: *const BuiltinWorld, handle: types.BodyHandle) ?Vec3 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.position;
    }

    pub fn getRotation(self: *const BuiltinWorld, handle: types.BodyHandle) ?Quat {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.rotation;
    }

    pub fn setTransform(self: *BuiltinWorld, handle: types.BodyHandle, pos: Vec3, rot: Quat) void {
        const b = self.bodies.get(handle) orelse return;
        b.position = pos;
        b.rotation = rot.normalize();
    }

    pub fn getLinearVelocity(self: *const BuiltinWorld, handle: types.BodyHandle) ?Vec3 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.linear_velocity;
    }

    pub fn setLinearVelocity(self: *BuiltinWorld, handle: types.BodyHandle, vel: Vec3) void {
        const b = self.bodies.get(handle) orelse return;
        b.linear_velocity = vel;
    }

    pub fn getAngularVelocity(self: *const BuiltinWorld, handle: types.BodyHandle) ?Vec3 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.angular_velocity;
    }

    pub fn setAngularVelocity(self: *BuiltinWorld, handle: types.BodyHandle, vel: Vec3) void {
        const b = self.bodies.get(handle) orelse return;
        b.angular_velocity = vel;
    }

    pub fn addForce(self: *BuiltinWorld, handle: types.BodyHandle, force: Vec3) void {
        const b = self.bodies.get(handle) orelse return;
        b.force = b.force.add(force);
    }

    pub fn addImpulse(self: *BuiltinWorld, handle: types.BodyHandle, impulse: Vec3) void {
        const b = self.bodies.get(handle) orelse return;
        if (b.motion_type == .dynamic) {
            b.linear_velocity = b.linear_velocity.add(impulse.scale(b.inv_mass));
        }
    }

    pub fn getUserData(self: *const BuiltinWorld, handle: types.BodyHandle) ?u64 {
        const b = self.bodies.getConst(handle) orelse return null;
        return b.user_data;
    }

    // -----------------------------------------------------------------------
    // CharacterVirtual equivalent
    // -----------------------------------------------------------------------

    pub fn createCharacter(self: *BuiltinWorld, desc: types.CharacterDesc) !types.CharacterHandle {
        const half_h = if (std.math.isFinite(desc.capsule_half_height)) @max(desc.capsule_half_height, 0.005) else 0.005;
        const rad = if (std.math.isFinite(desc.capsule_radius)) @max(desc.capsule_radius, 0.005) else 0.005;
        const max_slope = if (std.math.isFinite(desc.max_slope_angle_rad)) std.math.clamp(desc.max_slope_angle_rad, 0.0, std.math.pi) else 0.785;
        const step_up = if (std.math.isFinite(desc.step_up_height)) @max(desc.step_up_height, 0.0) else 0.0;
        const stick_down = if (std.math.isFinite(desc.stick_to_floor_down)) @max(desc.stick_to_floor_down, 0.0) else 0.0;
        return try self.characters.insert(self.gpa, .{
            .position = desc.position,
            .rotation = desc.rotation.normalize(),
            .capsule_half_height = half_h,
            .capsule_radius = rad,
            .max_slope_cos = @cos(max_slope),
            .step_up_height = step_up,
            .stick_to_floor_down = stick_down,
            .user_data = desc.user_data,
        });
    }

    pub fn destroyCharacter(self: *BuiltinWorld, handle: types.CharacterHandle) void {
        _ = self.characters.remove(self.gpa, handle);
    }

    pub fn setCharacterVelocity(self: *BuiltinWorld, handle: types.CharacterHandle, vel: Vec3) void {
        const ch = self.characters.get(handle) orelse return;
        ch.linear_velocity = vel;
    }

    pub fn setCharacterPosition(self: *BuiltinWorld, handle: types.CharacterHandle, pos: Vec3) void {
        const ch = self.characters.get(handle) orelse return;
        ch.position = pos;
    }

    pub fn updateCharacter(self: *BuiltinWorld, handle: types.CharacterHandle, dt: f32) void {
        const ch = self.characters.get(handle) orelse return;
        if (dt <= 0.0) return;

        const total_h = 2.0 * (ch.capsule_half_height + ch.capsule_radius);
        const r = ch.capsule_radius;
        const was_on_ground = (ch.ground_state == .on_ground);

        var next_pos = ch.position.add(ch.linear_velocity.scale(dt));
        var ground_state: types.GroundState = .in_air;
        var ground_normal = Vec3.up;
        var ground_vel = Vec3.zero;
        var ground_body: types.BodyHandle = .invalid;

        for (0..3) |_| {
            for (self.bodies.slots.items) |slot| {
                if (!slot.occupied or slot.value.is_sensor) continue;
                const b = slot.value;
                const b_box = bodyAabb(b);
                const c_min = Vec3.init(next_pos.x - r, next_pos.y, next_pos.z - r);
                const c_max = Vec3.init(next_pos.x + r, next_pos.y + total_h, next_pos.z + r);

                const ox = @min(c_max.x, b_box.max.x) - @max(c_min.x, b_box.min.x);
                if (ox <= 0.0) continue;
                const oy = @min(c_max.y, b_box.max.y) - @max(c_min.y, b_box.min.y);
                if (oy <= 0.0) continue;
                const oz = @min(c_max.z, b_box.max.z) - @max(c_min.z, b_box.min.z);
                if (oz <= 0.0) continue;

                // Try stair step-up if collision is near foot and <= step_up_height
                const step_diff = b_box.max.y - next_pos.y;
                if (b.shape != .sphere and step_diff > 0.0 and step_diff <= ch.step_up_height and (ox < r or oz < r)) {
                    next_pos.y = b_box.max.y;
                    ground_state = .on_ground;
                    ground_normal = Vec3.up;
                    ground_vel = b.linear_velocity;
                    ground_body = b.handle;
                    continue;
                }

                const c_center = c_min.add(c_max).scale(0.5);
                const b_center = b_box.center();
                if (b.shape == .sphere) {
                    const seg_y = std.math.clamp(b.position.y, next_pos.y + r, next_pos.y + total_h - r);
                    const closest = Vec3.init(next_pos.x, seg_y, next_pos.z);
                    const delta = closest.sub(b.position);
                    const dist = delta.length();
                    const sum_r = r + b.shape.sphere.radius;
                    if (dist < sum_r) {
                        const n = if (dist > 1e-6) delta.scale(1.0 / dist) else Vec3.up;
                        next_pos = next_pos.add(n.scale(sum_r - dist));
                        if (n.y >= ch.max_slope_cos) {
                            const vn = ch.linear_velocity.dot(n);
                            if (vn < 0.0) ch.linear_velocity = ch.linear_velocity.sub(n.scale(vn));
                        }
                        if (n.y > 0.0) {
                            ground_normal = n;
                            ground_vel = b.linear_velocity;
                            ground_body = b.handle;
                            ground_state = if (n.y >= ch.max_slope_cos) .on_ground else .on_steep_ground;
                        }
                    }
                    continue;
                }
                if (oy <= ox and oy <= oz) {
                    if (c_center.y >= b_center.y) {
                        next_pos.y += oy;
                        if (ch.linear_velocity.y < 0.0) ch.linear_velocity.y = 0.0;
                        ground_normal = Vec3.up;
                        ground_vel = b.linear_velocity;
                        ground_body = b.handle;
                        ground_state = if (ground_normal.y >= ch.max_slope_cos) .on_ground else .on_steep_ground;
                    } else {
                        next_pos.y -= oy;
                        if (ch.linear_velocity.y > 0.0) ch.linear_velocity.y = 0.0;
                    }
                } else if (ox <= oz) {
                    const sgn: f32 = if (c_center.x >= b_center.x) 1.0 else -1.0;
                    next_pos.x += sgn * ox;
                    if (ch.linear_velocity.x * sgn < 0.0) ch.linear_velocity.x = 0.0;
                } else {
                    const sgn: f32 = if (c_center.z >= b_center.z) 1.0 else -1.0;
                    next_pos.z += sgn * oz;
                    if (ch.linear_velocity.z * sgn < 0.0) ch.linear_velocity.z = 0.0;
                }
            }
        }

        // Stick to floor if moving down slopes / small drops while grounded and not jumping
        if (ground_state == .in_air and was_on_ground and ch.linear_velocity.y <= 0.01 and ch.stick_to_floor_down > 0.0) {
            var best_y: ?f32 = null;
            var best_b: ?BodyState = null;
            for (self.bodies.slots.items) |slot| {
                if (!slot.occupied or slot.value.is_sensor or slot.value.shape == .sphere) continue;
                const b = slot.value;
                const b_box = bodyAabb(b);
                if (next_pos.x + r > b_box.min.x and next_pos.x - r < b_box.max.x and
                    next_pos.z + r > b_box.min.z and next_pos.z - r < b_box.max.z)
                {
                    const gap = next_pos.y - b_box.max.y;
                    if (gap >= -0.01 and gap <= ch.stick_to_floor_down) {
                        if (best_y == null or b_box.max.y > best_y.?) {
                            best_y = b_box.max.y;
                            best_b = b;
                        }
                    }
                }
            }
            if (best_y) |by| {
                next_pos.y = by;
                ch.linear_velocity.y = 0.0;
                ground_state = .on_ground;
                ground_normal = Vec3.up;
                if (best_b) |bb| {
                    ground_vel = bb.linear_velocity;
                    ground_body = bb.handle;
                }
            }
        }

        ch.position = next_pos;
        ch.ground_state = ground_state;
        ch.ground_normal = ground_normal;
        ch.ground_velocity = ground_vel;
        ch.ground_body = ground_body;
    }

    pub fn getCharacterState(self: *const BuiltinWorld, handle: types.CharacterHandle) ?types.CharacterState {
        const ch = self.characters.getConst(handle) orelse return null;
        return .{
            .position = ch.position,
            .linear_velocity = ch.linear_velocity,
            .ground_state = ch.ground_state,
            .ground_normal = ch.ground_normal,
            .ground_velocity = ch.ground_velocity,
            .ground_body = ch.ground_body,
        };
    }

    // -----------------------------------------------------------------------
    // Queries
    // -----------------------------------------------------------------------

    pub fn castRayClosest(self: *const BuiltinWorld, origin: Vec3, direction: Vec3) ?types.RayCastHit3D {
        var best: ?types.RayCastHit3D = null;
        for (self.bodies.slots.items) |slot| {
            if (!slot.occupied) continue;
            if (raycastBody(slot.value, origin, direction)) |hit| {
                if (best == null or hit.fraction < best.?.fraction) {
                    best = hit;
                }
            }
        }
        return best;
    }

    pub fn castRayAll(self: *const BuiltinWorld, gpa: Allocator, origin: Vec3, direction: Vec3) ![]types.RayCastHit3D {
        var hits: std.ArrayList(types.RayCastHit3D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.bodies.slots.items) |slot| {
            if (!slot.occupied) continue;
            if (raycastBody(slot.value, origin, direction)) |hit| {
                try hits.append(gpa, hit);
            }
        }
        std.mem.sort(types.RayCastHit3D, hits.items, {}, struct {
            fn lessThan(_: void, a: types.RayCastHit3D, b: types.RayCastHit3D) bool {
                return a.fraction < b.fraction;
            }
        }.lessThan);
        return hits.toOwnedSlice(gpa);
    }

    pub fn queryBroadphaseAabb(self: *const BuiltinWorld, gpa: Allocator, min_pt: Vec3, max_pt: Vec3) ![]types.BroadPhaseHit3D {
        const q_box: Aabb = .{ .min = min_pt, .max = max_pt };
        var hits: std.ArrayList(types.BroadPhaseHit3D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.bodies.slots.items) |slot| {
            if (!slot.occupied) continue;
            if (bodyAabb(slot.value).intersects(q_box)) {
                try hits.append(gpa, .{ .body = slot.value.handle, .user_data = slot.value.user_data });
            }
        }
        return hits.toOwnedSlice(gpa);
    }

    pub fn queryBroadphaseSphere(self: *const BuiltinWorld, gpa: Allocator, center: Vec3, radius: f32) ![]types.BroadPhaseHit3D {
        const r2 = radius * radius;
        var hits: std.ArrayList(types.BroadPhaseHit3D) = .empty;
        errdefer hits.deinit(gpa);
        for (self.bodies.slots.items) |slot| {
            if (!slot.occupied) continue;
            const b = bodyAabb(slot.value);
            const closest = Vec3.init(
                std.math.clamp(center.x, b.min.x, b.max.x),
                std.math.clamp(center.y, b.min.y, b.max.y),
                std.math.clamp(center.z, b.min.z, b.max.z),
            );
            if (closest.sub(center).lengthSq() <= r2) {
                try hits.append(gpa, .{ .body = slot.value.handle, .user_data = slot.value.user_data });
            }
        }
        return hits.toOwnedSlice(gpa);
    }

    pub fn stats(self: *const BuiltinWorld) types.Physics3DStats {
        var active: usize = 0;
        for (self.bodies.slots.items) |slot| {
            if (slot.occupied and slot.value.motion_type != .static) active += 1;
        }
        return .{
            .body_count = self.bodies.count(),
            .character_count = self.characters.count(),
            .active_bodies = active,
            .step_count = self.step_count,
        };
    }

    fn solveBodyCollisions(self: *BuiltinWorld) void {
        const len = self.bodies.slots.items.len;
        for (0..len) |i| {
            if (!self.bodies.slots.items[i].occupied) continue;
            for (i + 1..len) |j| {
                if (!self.bodies.slots.items[j].occupied) continue;
                const ba = &self.bodies.slots.items[i].value;
                const bb = &self.bodies.slots.items[j].value;
                if (ba.is_sensor or bb.is_sensor) continue;
                if (ba.motion_type == .static and bb.motion_type == .static) continue;

                const aa = bodyAabb(ba.*);
                const ab = bodyAabb(bb.*);
                const ox = @min(aa.max.x, ab.max.x) - @max(aa.min.x, ab.min.x);
                if (ox <= 0.0) continue;
                const oy = @min(aa.max.y, ab.max.y) - @max(aa.min.y, ab.min.y);
                if (oy <= 0.0) continue;
                const oz = @min(aa.max.z, ab.max.z) - @max(aa.min.z, ab.min.z);
                if (oz <= 0.0) continue;

                const ca = aa.center();
                const cb = ab.center();
                var n = Vec3.zero;
                var pen: f32 = 0.0;
                if (oy <= ox and oy <= oz) {
                    n = Vec3.init(0.0, if (cb.y >= ca.y) 1.0 else -1.0, 0.0);
                    pen = oy;
                } else if (ox <= oz) {
                    n = Vec3.init(if (cb.x >= ca.x) 1.0 else -1.0, 0.0, 0.0);
                    pen = ox;
                } else {
                    n = Vec3.init(0.0, 0.0, if (cb.z >= ca.z) 1.0 else -1.0);
                    pen = oz;
                }

                const inv_sum = ba.inv_mass + bb.inv_mass;
                if (inv_sum <= 0.0) continue;
                const corr = n.scale((@max(pen - 0.002, 0.0) * 0.85) / inv_sum);
                ba.position = ba.position.sub(corr.scale(ba.inv_mass));
                bb.position = bb.position.add(corr.scale(bb.inv_mass));

                const rv = bb.linear_velocity.sub(ba.linear_velocity);
                const vn = rv.dot(n);
                if (vn > 0.0) continue;
                const e = if (@abs(vn) > 1.0) @max(ba.restitution, bb.restitution) else 0.0;
                const jn = -(1.0 + e) * vn / inv_sum;
                const imp = n.scale(jn);
                ba.linear_velocity = ba.linear_velocity.sub(imp.scale(ba.inv_mass));
                bb.linear_velocity = bb.linear_velocity.add(imp.scale(bb.inv_mass));

                // Coulomb friction
                const rv2 = bb.linear_velocity.sub(ba.linear_velocity);
                const tang_raw = rv2.sub(n.scale(rv2.dot(n)));
                const tang_len = tang_raw.length();
                if (tang_len > 1e-5) {
                    const tang = tang_raw.scale(1.0 / tang_len);
                    const mu = @sqrt(@max(ba.friction, 0.0) * @max(bb.friction, 0.0));
                    var jt = -rv2.dot(tang) / inv_sum;
                    const max_f = jn * mu;
                    jt = std.math.clamp(jt, -max_f, max_f);
                    const f_imp = tang.scale(jt);
                    ba.linear_velocity = ba.linear_velocity.sub(f_imp.scale(ba.inv_mass));
                    bb.linear_velocity = bb.linear_velocity.add(f_imp.scale(bb.inv_mass));
                }
            }
        }
    }
};

fn bodyAabb(b: BodyState) Aabb {
    const local_ext = switch (b.shape) {
        .box => |bx| bx.half_extents,
        .sphere => |s| return Aabb.fromCenterExtents(b.position, Vec3.splat(s.radius)),
        .capsule => |cap| Vec3.init(cap.radius, cap.half_height + cap.radius, cap.radius),
        .cylinder => |cyl| Vec3.init(cyl.radius, cyl.half_height, cyl.radius),
    };
    const ax = b.rotation.rotateVec3(Vec3.unit_x);
    const ay = b.rotation.rotateVec3(Vec3.unit_y);
    const az = b.rotation.rotateVec3(Vec3.unit_z);
    const world_ext = Vec3.init(
        @abs(ax.x) * local_ext.x + @abs(ay.x) * local_ext.y + @abs(az.x) * local_ext.z,
        @abs(ax.y) * local_ext.x + @abs(ay.y) * local_ext.y + @abs(az.y) * local_ext.z,
        @abs(ax.z) * local_ext.x + @abs(ay.z) * local_ext.y + @abs(az.z) * local_ext.z,
    );
    return Aabb.fromCenterExtents(b.position, world_ext);
}

fn raycastBody(b: BodyState, origin: Vec3, dir: Vec3) ?types.RayCastHit3D {
    if (b.shape == .sphere) {
        const r = b.shape.sphere.radius;
        const oc = origin.sub(b.position);
        const a = dir.dot(dir);
        if (a < 1e-12) return null;
        const hb = oc.dot(dir);
        const c = oc.dot(oc) - r * r;
        const disc = hb * hb - a * c;
        if (disc < 0.0) return null;
        const t = (-hb - @sqrt(disc)) / a;
        if (t < 0.0 or t > 1.0) return null;
        const pt = origin.add(dir.scale(t));
        return .{
            .body = b.handle,
            .point = pt,
            .normal = pt.sub(b.position).normalize(),
            .fraction = t,
            .user_data = b.user_data,
        };
    }

    const ab = bodyAabb(b);
    var tmin: f32 = 0.0;
    var tmax: f32 = 1.0;
    var hit_n = Vec3.zero;
    const o_arr = [3]f32{ origin.x, origin.y, origin.z };
    const d_arr = [3]f32{ dir.x, dir.y, dir.z };
    const mn_arr = [3]f32{ ab.min.x, ab.min.y, ab.min.z };
    const mx_arr = [3]f32{ ab.max.x, ab.max.y, ab.max.z };
    const axes = [3]Vec3{ Vec3.unit_x, Vec3.unit_y, Vec3.unit_z };

    for (0..3) |ax| {
        if (@abs(d_arr[ax]) < 1e-9) {
            if (o_arr[ax] < mn_arr[ax] or o_arr[ax] > mx_arr[ax]) return null;
        } else {
            const inv_d = 1.0 / d_arr[ax];
            var t1 = (mn_arr[ax] - o_arr[ax]) * inv_d;
            var t2 = (mx_arr[ax] - o_arr[ax]) * inv_d;
            var n = axes[ax].scale(-1.0);
            if (t1 > t2) {
                std.mem.swap(f32, &t1, &t2);
                n = axes[ax];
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
        .body = b.handle,
        .point = origin.add(dir.scale(tmin)),
        .normal = hit_n,
        .fraction = tmin,
        .user_data = b.user_data,
    };
}

test "BuiltinWorld.createCharacter clamps negative/non-finite capsule dimensions" {
    var w = try BuiltinWorld.init(std.testing.allocator, std.testing.io, .{});
    defer w.deinit();

    _ = try w.createBody(.{
        .motion_type = .static,
        .position = Vec3.init(0.0, 0.0, 0.0),
        .shape = .{ .sphere = .{ .radius = 0.5 } },
    });
    const ch = try w.createCharacter(.{
        .position = Vec3.init(0.0, 0.2, 0.0),
        .capsule_half_height = -1.0,
        .capsule_radius = -0.25,
        .max_slope_angle_rad = std.math.nan(f32),
        .step_up_height = std.math.inf(f32),
        .stick_to_floor_down = std.math.nan(f32),
    });
    w.updateCharacter(ch, 1.0 / 60.0);
    const pos = w.characters.getConst(ch).?.position;
    try std.testing.expect(std.math.isFinite(pos.x));
    try std.testing.expect(std.math.isFinite(pos.y));
    try std.testing.expect(std.math.isFinite(pos.z));
}
