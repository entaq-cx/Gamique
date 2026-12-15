//! Jolt Physics v5.7.0 C-ABI backend for `gamique_physics3d`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const types = @import("types.zig");
const c = @import("jolt_c_api.zig");

const Vec3 = math.Vec3;
const Quat = math.Quat;

const BodyEntry = struct {
    jph_id: u32,
    user_data: u64,
};

const CharacterEntry = struct {
    ptr: *c.Character,
    user_data: u64,
};

pub const JoltWorld = struct {
    gpa: Allocator,
    world: *c.World,
    bodies: core.HandlePool(types.BodyTag, BodyEntry) = .{},
    characters: core.HandlePool(types.CharacterTag, CharacterEntry) = .{},
    step_count: u64 = 0,

    pub fn init(gpa: Allocator, _: core.Io, config: types.WorldConfig) !JoltWorld {
        const c_cfg: c.WorldConfig = .{
            .gravity = toJphVec3(config.gravity),
            .max_bodies = config.max_bodies,
            .max_body_pairs = config.max_body_pairs,
            .max_contact_constraints = config.max_contact_constraints,
            .temp_allocator_bytes = config.temp_allocator_bytes,
            .worker_count = config.worker_count,
            .collision_steps = config.collision_steps,
        };
        const world = c.gamique_jph_world_create(&c_cfg) orelse return error.PhysicsInitFailed;
        return .{
            .gpa = gpa,
            .world = world,
        };
    }

    pub fn deinit(self: *JoltWorld) void {
        for (self.characters.slots.items) |*slot| {
            if (slot.occupied) {
                c.gamique_jph_character_destroy(slot.value.ptr);
            }
        }
        self.characters.deinit(self.gpa);

        for (self.bodies.slots.items) |*slot| {
            if (slot.occupied) {
                c.gamique_jph_body_destroy(self.world, slot.value.jph_id);
            }
        }
        self.bodies.deinit(self.gpa);

        c.gamique_jph_world_destroy(self.world);
    }

    pub fn step(self: *JoltWorld, dt: f32) void {
        if (dt <= 0.0) return;
        c.gamique_jph_world_step(self.world, dt);
        self.step_count += 1;
    }

    pub fn setGravity(self: *JoltWorld, gravity: Vec3) void {
        c.gamique_jph_world_set_gravity(self.world, toJphVec3(gravity));
    }

    pub fn getGravity(self: *const JoltWorld) Vec3 {
        return fromJphVec3(c.gamique_jph_world_get_gravity(self.world));
    }

    pub fn createBody(self: *JoltWorld, desc: types.BodyDesc) !types.BodyHandle {
        const handle = try self.bodies.insert(self.gpa, .{
            .jph_id = 0xFFFF_FFFF,
            .user_data = desc.user_data,
        });
        errdefer _ = self.bodies.remove(self.gpa, handle);

        const shape_kind: c.ShapeKind = switch (desc.shape) {
            .box => .box,
            .sphere => .sphere,
            .capsule => .capsule,
            .cylinder => .cylinder,
        };
        const shape_extents: c.Vec3 = switch (desc.shape) {
            .box => |b| toJphVec3(b.half_extents),
            .sphere => |s| .{ .x = s.radius, .y = 0, .z = 0 },
            .capsule => |cap| .{ .x = cap.half_height, .y = cap.radius, .z = 0 },
            .cylinder => |cyl| .{ .x = cyl.half_height, .y = cyl.radius, .z = 0 },
        };
        const motion: c.MotionType = switch (desc.motion_type) {
            .static => .static,
            .kinematic => .kinematic,
            .dynamic => .dynamic,
        };
        const layer: u16 = desc.object_layer orelse if (desc.motion_type == .static)
            types.ObjectLayer.non_moving
        else
            types.ObjectLayer.moving;

        const c_desc: c.BodyDesc = .{
            .shape_kind = shape_kind,
            .shape_extents = shape_extents,
            .motion_type = motion,
            .object_layer = layer,
            .is_sensor = if (desc.is_sensor) 1 else 0,
            .allow_sleeping = if (desc.allow_sleeping) 1 else 0,
            .position = toJphVec3(desc.position),
            .rotation = toJphQuat(desc.rotation),
            .linear_velocity = toJphVec3(desc.linear_velocity),
            .angular_velocity = toJphVec3(desc.angular_velocity),
            .friction = desc.friction,
            .restitution = desc.restitution,
            .linear_damping = desc.linear_damping,
            .angular_damping = desc.angular_damping,
            .gravity_factor = desc.gravity_factor,
            .mass_override = desc.mass_override,
            .user_data = handle.toU64(),
        };

        const jph_id = c.gamique_jph_body_create(self.world, &c_desc);
        if (jph_id == 0xFFFF_FFFF) return error.BodyCreationFailed;
        self.bodies.get(handle).?.jph_id = jph_id;
        return handle;
    }

    pub fn destroyBody(self: *JoltWorld, handle: types.BodyHandle) void {
        const entry = self.bodies.remove(self.gpa, handle) orelse return;
        c.gamique_jph_body_destroy(self.world, entry.jph_id);
    }

    pub fn isBodyValid(self: *const JoltWorld, handle: types.BodyHandle) bool {
        const entry = self.bodies.getConst(handle) orelse return false;
        return c.gamique_jph_body_is_valid(self.world, entry.jph_id);
    }

    pub fn getPosition(self: *const JoltWorld, handle: types.BodyHandle) ?Vec3 {
        const entry = self.bodies.getConst(handle) orelse return null;
        var pos: c.Vec3 = undefined;
        var rot: c.Quat = undefined;
        c.gamique_jph_body_get_transform(self.world, entry.jph_id, &pos, &rot);
        return fromJphVec3(pos);
    }

    pub fn getRotation(self: *const JoltWorld, handle: types.BodyHandle) ?Quat {
        const entry = self.bodies.getConst(handle) orelse return null;
        var pos: c.Vec3 = undefined;
        var rot: c.Quat = undefined;
        c.gamique_jph_body_get_transform(self.world, entry.jph_id, &pos, &rot);
        return fromJphQuat(rot);
    }

    pub fn setTransform(self: *JoltWorld, handle: types.BodyHandle, pos: Vec3, rot: Quat) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.gamique_jph_body_set_transform(self.world, entry.jph_id, toJphVec3(pos), toJphQuat(rot));
    }

    pub fn getLinearVelocity(self: *const JoltWorld, handle: types.BodyHandle) ?Vec3 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return fromJphVec3(c.gamique_jph_body_get_linear_velocity(self.world, entry.jph_id));
    }

    pub fn setLinearVelocity(self: *JoltWorld, handle: types.BodyHandle, vel: Vec3) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.gamique_jph_body_set_linear_velocity(self.world, entry.jph_id, toJphVec3(vel));
    }

    pub fn getAngularVelocity(self: *const JoltWorld, handle: types.BodyHandle) ?Vec3 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return fromJphVec3(c.gamique_jph_body_get_angular_velocity(self.world, entry.jph_id));
    }

    pub fn setAngularVelocity(self: *JoltWorld, handle: types.BodyHandle, vel: Vec3) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.gamique_jph_body_set_angular_velocity(self.world, entry.jph_id, toJphVec3(vel));
    }

    pub fn addForce(self: *JoltWorld, handle: types.BodyHandle, force: Vec3) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.gamique_jph_body_add_force(self.world, entry.jph_id, toJphVec3(force));
    }

    pub fn addImpulse(self: *JoltWorld, handle: types.BodyHandle, impulse: Vec3) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.gamique_jph_body_add_impulse(self.world, entry.jph_id, toJphVec3(impulse));
    }

    pub fn getUserData(self: *const JoltWorld, handle: types.BodyHandle) ?u64 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return entry.user_data;
    }

    // -----------------------------------------------------------------------
    // CharacterVirtual
    // -----------------------------------------------------------------------

    pub fn createCharacter(self: *JoltWorld, desc: types.CharacterDesc) !types.CharacterHandle {
        const c_desc: c.CharacterDesc = .{
            .position = toJphVec3(desc.position),
            .rotation = toJphQuat(desc.rotation),
            .capsule_half_height = desc.capsule_half_height,
            .capsule_radius = desc.capsule_radius,
            .mass = desc.mass,
            .max_strength = desc.max_strength,
            .max_slope_angle_rad = desc.max_slope_angle_rad,
            .step_up_height = desc.step_up_height,
            .stick_to_floor_down = desc.stick_to_floor_down,
            .character_padding = desc.character_padding,
            .user_data = desc.user_data,
        };
        const ptr = c.gamique_jph_character_create(self.world, &c_desc) orelse return error.CharacterCreationFailed;
        errdefer c.gamique_jph_character_destroy(ptr);

        return try self.characters.insert(self.gpa, .{
            .ptr = ptr,
            .user_data = desc.user_data,
        });
    }

    pub fn destroyCharacter(self: *JoltWorld, handle: types.CharacterHandle) void {
        const entry = self.characters.remove(self.gpa, handle) orelse return;
        c.gamique_jph_character_destroy(entry.ptr);
    }

    pub fn setCharacterVelocity(self: *JoltWorld, handle: types.CharacterHandle, vel: Vec3) void {
        const entry = self.characters.getConst(handle) orelse return;
        c.gamique_jph_character_set_velocity(entry.ptr, toJphVec3(vel));
    }

    pub fn setCharacterPosition(self: *JoltWorld, handle: types.CharacterHandle, pos: Vec3) void {
        const entry = self.characters.getConst(handle) orelse return;
        c.gamique_jph_character_set_position(entry.ptr, toJphVec3(pos));
    }

    pub fn updateCharacter(self: *JoltWorld, handle: types.CharacterHandle, dt: f32) void {
        const entry = self.characters.getConst(handle) orelse return;
        const g = c.gamique_jph_world_get_gravity(self.world);
        c.gamique_jph_character_update(self.world, entry.ptr, dt, g);
    }

    pub fn getCharacterState(self: *const JoltWorld, handle: types.CharacterHandle) ?types.CharacterState {
        const entry = self.characters.getConst(handle) orelse return null;
        var st: c.CharacterState = .{};
        c.gamique_jph_character_get_state(self.world, entry.ptr, &st);
        const gb = if (st.ground_body_user_data != 0)
            types.BodyHandle.fromU64(st.ground_body_user_data)
        else
            types.BodyHandle.invalid;
        return .{
            .position = fromJphVec3(st.position),
            .linear_velocity = fromJphVec3(st.linear_velocity),
            .ground_state = switch (st.ground_state) {
                .on_ground => .on_ground,
                .on_steep_ground => .on_steep_ground,
                .not_supported => .not_supported,
                .in_air => .in_air,
            },
            .ground_normal = fromJphVec3(st.ground_normal),
            .ground_velocity = fromJphVec3(st.ground_velocity),
            .ground_body = gb,
        };
    }

    // -----------------------------------------------------------------------
    // Narrow-Phase & Broad-Phase Queries
    // -----------------------------------------------------------------------

    pub fn castRayClosest(self: *const JoltWorld, origin: Vec3, direction: Vec3) ?types.RayCastHit3D {
        const hit = c.gamique_jph_cast_ray_closest(self.world, toJphVec3(origin), toJphVec3(direction));
        if (!hit.hit) return null;
        const bh = types.BodyHandle.fromU64(hit.body_user_data);
        const ud = if (self.bodies.getConst(bh)) |be| be.user_data else 0;
        return .{
            .body = bh,
            .point = fromJphVec3(hit.point),
            .normal = fromJphVec3(hit.normal),
            .fraction = hit.fraction,
            .user_data = ud,
        };
    }

    pub fn castRayAll(
        self: *const JoltWorld,
        gpa: Allocator,
        origin: Vec3,
        direction: Vec3,
    ) ![]types.RayCastHit3D {
        const Ctx = struct {
            world: *const JoltWorld,
            gpa: Allocator,
            hits: std.ArrayList(types.RayCastHit3D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(hit: *const c.RayHit, raw_ctx: ?*anyopaque) callconv(.c) void {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                if (st.failed_oom) return;
                const bh = types.BodyHandle.fromU64(hit.body_user_data);
                const ud = if (st.world.bodies.getConst(bh)) |be| be.user_data else 0;
                st.hits.append(st.gpa, .{
                    .body = bh,
                    .point = fromJphVec3(hit.point),
                    .normal = fromJphVec3(hit.normal),
                    .fraction = hit.fraction,
                    .user_data = ud,
                }) catch {
                    st.failed_oom = true;
                };
            }
        }.fcn;

        c.gamique_jph_cast_ray_all(self.world, toJphVec3(origin), toJphVec3(direction), cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;
        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn queryBroadphaseAabb(
        self: *const JoltWorld,
        gpa: Allocator,
        min_pt: Vec3,
        max_pt: Vec3,
    ) ![]types.BroadPhaseHit3D {
        const Ctx = struct {
            world: *const JoltWorld,
            gpa: Allocator,
            hits: std.ArrayList(types.BroadPhaseHit3D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(hit: *const c.BroadPhaseHit, raw_ctx: ?*anyopaque) callconv(.c) void {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                if (st.failed_oom) return;
                const bh = types.BodyHandle.fromU64(hit.body_user_data);
                const ud = if (st.world.bodies.getConst(bh)) |be| be.user_data else 0;
                st.hits.append(st.gpa, .{ .body = bh, .user_data = ud }) catch {
                    st.failed_oom = true;
                };
            }
        }.fcn;

        c.gamique_jph_broadphase_aabb(self.world, toJphVec3(min_pt), toJphVec3(max_pt), cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;
        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn queryBroadphaseSphere(
        self: *const JoltWorld,
        gpa: Allocator,
        center: Vec3,
        radius: f32,
    ) ![]types.BroadPhaseHit3D {
        const Ctx = struct {
            world: *const JoltWorld,
            gpa: Allocator,
            hits: std.ArrayList(types.BroadPhaseHit3D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(hit: *const c.BroadPhaseHit, raw_ctx: ?*anyopaque) callconv(.c) void {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                if (st.failed_oom) return;
                const bh = types.BodyHandle.fromU64(hit.body_user_data);
                const ud = if (st.world.bodies.getConst(bh)) |be| be.user_data else 0;
                st.hits.append(st.gpa, .{ .body = bh, .user_data = ud }) catch {
                    st.failed_oom = true;
                };
            }
        }.fcn;

        c.gamique_jph_broadphase_sphere(self.world, toJphVec3(center), radius, cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;
        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn stats(self: *const JoltWorld) types.Physics3DStats {
        return .{
            .body_count = self.bodies.count(),
            .character_count = self.characters.count(),
            .active_bodies = @intCast(c.gamique_jph_world_get_num_active_bodies(self.world)),
            .step_count = self.step_count,
        };
    }

    inline fn toJphVec3(v: Vec3) c.Vec3 {
        return .{ .x = v.x, .y = v.y, .z = v.z };
    }

    inline fn fromJphVec3(v: c.Vec3) Vec3 {
        return Vec3.init(v.x, v.y, v.z);
    }

    inline fn toJphQuat(q: Quat) c.Quat {
        return .{ .x = q.x, .y = q.y, .z = q.z, .w = q.w };
    }

    inline fn fromJphQuat(q: c.Quat) Quat {
        return Quat.init(q.x, q.y, q.z, q.w);
    }
};
