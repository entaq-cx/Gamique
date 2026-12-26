//! Box2D v3.2.0 C-ABI backend for `gamique_physics2d`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const types = @import("types.zig");
const c = @import("box2d_c_api.zig");

const Vec2 = math.Vec2;

const BodyEntry = struct {
    b2_id: c.BodyId,
    user_data: u64,
};

const ShapeEntry = struct {
    b2_id: c.ShapeId,
    body_handle: types.BodyHandle,
    user_data: u64,
};

const JointEntry = struct {
    b2_id: c.JointId,
    body_a: types.BodyHandle,
    body_b: types.BodyHandle,
};

const TaskNode = struct {
    task_fn: c.TaskCallbackFcn,
    task_ctx: ?*anyopaque,
    done: bool = false,
};

const TaskScheduler = struct {
    gpa: Allocator,
    io: core.Io,
    mutex: core.compat.Mutex = .init,
    queue_cond: core.compat.Condition = .init,
    done_cond: core.compat.Condition = .init,
    pending: std.ArrayList(*TaskNode) = .empty,
    workers: []core.compat.Thread,
    stopping: bool = false,

    fn init(gpa: Allocator, io: core.Io, worker_count: u32) !*TaskScheduler {
        const self = try gpa.create(TaskScheduler);
        errdefer gpa.destroy(self);

        const n_threads = @max(worker_count, 1);
        const workers = try gpa.alloc(core.compat.Thread, n_threads);
        errdefer gpa.free(workers);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .workers = workers,
        };

        var spawned: usize = 0;
        errdefer {
            self.mutex.lockUncancelable(io);
            self.stopping = true;
            self.queue_cond.broadcast(io);
            self.mutex.unlock(io);
            for (workers[0..spawned]) |w| w.join();
            self.pending.deinit(gpa);
        }

        for (workers) |*w| {
            w.* = try core.compat.Thread.spawn(.{}, workerLoop, .{self});
            spawned += 1;
        }
        return self;
    }

    fn deinit(self: *TaskScheduler) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.queue_cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (self.workers) |w| w.join();
        self.gpa.free(self.workers);
        for (self.pending.items) |node| self.gpa.destroy(node);
        self.pending.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn workerLoop(self: *TaskScheduler) void {
        while (true) {
            var node: *TaskNode = undefined;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (self.pending.items.len == 0 and !self.stopping) {
                    self.queue_cond.waitUncancelable(self.io, &self.mutex);
                }
                if (self.stopping and self.pending.items.len == 0) return;
                node = self.pending.orderedRemove(0);
            }

            node.task_fn(node.task_ctx);

            self.mutex.lockUncancelable(self.io);
            node.done = true;
            self.done_cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }

    fn enqueueCallback(
        task: c.TaskCallbackFcn,
        task_ctx: ?*anyopaque,
        user_ctx: ?*anyopaque,
    ) callconv(.c) ?*anyopaque {
        const self: *TaskScheduler = @ptrCast(@alignCast(user_ctx orelse {
            task(task_ctx);
            return null;
        }));
        const node = self.gpa.create(TaskNode) catch {
            task(task_ctx);
            return null;
        };
        node.* = .{
            .task_fn = task,
            .task_ctx = task_ctx,
            .done = false,
        };

        self.mutex.lockUncancelable(self.io);
        self.pending.append(self.gpa, node) catch {
            self.mutex.unlock(self.io);
            self.gpa.destroy(node);
            task(task_ctx);
            return null;
        };
        self.queue_cond.signal(self.io);
        self.mutex.unlock(self.io);
        return @ptrCast(node);
    }

    fn finishCallback(user_task: ?*anyopaque, user_ctx: ?*anyopaque) callconv(.c) void {
        const node_ptr = user_task orelse return;
        const self: *TaskScheduler = @ptrCast(@alignCast(user_ctx.?));
        const node: *TaskNode = @ptrCast(@alignCast(node_ptr));

        self.mutex.lockUncancelable(self.io);
        while (!node.done) {
            self.done_cond.waitUncancelable(self.io, &self.mutex);
        }
        self.mutex.unlock(self.io);
        self.gpa.destroy(node);
    }
};

pub const Box2DWorld = struct {
    gpa: Allocator,
    world_id: c.WorldId,
    scheduler: ?*TaskScheduler = null,
    sub_steps: u32,
    bodies: core.HandlePool(types.BodyTag, BodyEntry) = .{},
    shapes: core.HandlePool(types.ShapeTag, ShapeEntry) = .{},
    joints: core.HandlePool(types.JointTag, JointEntry) = .{},
    step_count: u64 = 0,

    pub fn init(gpa: Allocator, io: core.Io, config: types.WorldConfig) !Box2DWorld {
        var scheduler: ?*TaskScheduler = null;
        if (config.worker_count > 1) {
            scheduler = try TaskScheduler.init(gpa, io, config.worker_count);
        }
        errdefer if (scheduler) |sc| sc.deinit();

        var def = c.b2DefaultWorldDef();
        def.gravity = toB2Vec(config.gravity);
        def.enableSleep = config.enable_sleep;
        def.enableContinuous = config.enable_continuous;
        def.restitutionThreshold = config.restitution_threshold;
        def.workerCount = @intCast(@max(config.worker_count, 1));
        if (scheduler) |sc| {
            def.enqueueTask = TaskScheduler.enqueueCallback;
            def.finishTask = TaskScheduler.finishCallback;
            def.userTaskContext = @ptrCast(sc);
        }

        const world_id = c.b2CreateWorld(&def);
        if (!c.b2World_IsValid(world_id)) return error.PhysicsInitFailed;

        return .{
            .gpa = gpa,
            .world_id = world_id,
            .scheduler = scheduler,
            .sub_steps = @max(config.sub_steps, 1),
        };
    }

    pub fn deinit(self: *Box2DWorld) void {
        c.b2DestroyWorld(self.world_id);
        if (self.scheduler) |sc| sc.deinit();
        self.joints.deinit(self.gpa);
        self.shapes.deinit(self.gpa);
        self.bodies.deinit(self.gpa);
    }

    pub fn step(self: *Box2DWorld, dt: f32) void {
        if (dt <= 0.0) return;
        c.b2World_Step(self.world_id, dt, @intCast(self.sub_steps));
        self.step_count += 1;
    }

    pub fn setGravity(self: *Box2DWorld, gravity: Vec2) void {
        c.b2World_SetGravity(self.world_id, toB2Vec(gravity));
    }

    pub fn getGravity(self: *const Box2DWorld) Vec2 {
        return fromB2Vec(c.b2World_GetGravity(self.world_id));
    }

    pub fn createBody(self: *Box2DWorld, desc: types.BodyDesc) !types.BodyHandle {
        var bdef = c.b2DefaultBodyDef();
        bdef.type = switch (desc.body_type) {
            .static => .static,
            .kinematic => .kinematic,
            .dynamic => .dynamic,
        };
        bdef.position = toB2Vec(desc.position);
        bdef.rotation = .{ .c = @cos(desc.rotation), .s = @sin(desc.rotation) };
        bdef.linearVelocity = toB2Vec(desc.linear_velocity);
        bdef.angularVelocity = desc.angular_velocity;
        bdef.linearDamping = desc.linear_damping;
        bdef.angularDamping = desc.angular_damping;
        bdef.gravityScale = desc.gravity_scale;
        bdef.motionLocks.angularZ = desc.fixed_rotation;
        bdef.isBullet = desc.is_bullet;
        bdef.enableSleep = desc.enable_sleep;

        const handle = try self.bodies.insert(self.gpa, .{
            .b2_id = .{},
            .user_data = desc.user_data,
        });
        errdefer _ = self.bodies.remove(self.gpa, handle);

        bdef.userData = bodyHandleToUserData(handle);
        const b2_id = c.b2CreateBody(self.world_id, &bdef);
        if (!c.b2Body_IsValid(b2_id)) return error.BodyCreationFailed;
        self.bodies.get(handle).?.b2_id = b2_id;
        return handle;
    }

    pub fn destroyBody(self: *Box2DWorld, handle: types.BodyHandle) void {
        const entry = self.bodies.remove(self.gpa, handle) orelse return;
        // Remove associated shape & joint pool entries before destroying Box2D body.
        for (self.shapes.slots.items, 0..) |slot, i| {
            if (slot.occupied and slot.value.body_handle.eql(handle)) {
                const sh: types.ShapeHandle = .{ .index = @intCast(i), .generation = slot.generation };
                _ = self.shapes.remove(self.gpa, sh);
            }
        }
        for (self.joints.slots.items, 0..) |slot, i| {
            if (slot.occupied and (slot.value.body_a.eql(handle) or slot.value.body_b.eql(handle))) {
                const jh: types.JointHandle = .{ .index = @intCast(i), .generation = slot.generation };
                _ = self.joints.remove(self.gpa, jh);
            }
        }
        if (c.b2Body_IsValid(entry.b2_id)) {
            c.b2DestroyBody(entry.b2_id);
        }
    }

    pub fn addShape(self: *Box2DWorld, body: types.BodyHandle, desc: types.ShapeDesc) !types.ShapeHandle {
        const b_entry = self.bodies.getConst(body) orelse return error.InvalidHandle;
        var sdef = c.b2DefaultShapeDef();
        sdef.material.friction = desc.material.friction;
        sdef.material.restitution = desc.material.restitution;
        sdef.density = if (desc.is_sensor) 0.0 else desc.material.density;
        sdef.filter = .{
            .categoryBits = desc.filter.category_bits,
            .maskBits = desc.filter.mask_bits,
            .groupIndex = desc.filter.group_index,
        };
        sdef.isSensor = desc.is_sensor;
        sdef.enableContactEvents = desc.enable_contact_events;
        sdef.enableSensorEvents = desc.enable_sensor_events;

        const handle = try self.shapes.insert(self.gpa, .{
            .b2_id = .{},
            .body_handle = body,
            .user_data = desc.user_data,
        });
        errdefer _ = self.shapes.remove(self.gpa, handle);
        sdef.userData = shapeHandleToUserData(handle);

        const b2_shape: c.ShapeId = switch (desc.geometry) {
            .circle => |cir| blk: {
                const b2c: c.Circle = .{ .center = toB2Vec(cir.center), .radius = cir.radius };
                break :blk c.b2CreateCircleShape(b_entry.b2_id, &sdef, &b2c);
            },
            .box => |bx| blk: {
                const poly = if (bx.center.x == 0 and bx.center.y == 0 and bx.rotation == 0)
                    c.b2MakeBox(bx.half_width, bx.half_height)
                else
                    c.b2MakeOffsetBox(bx.half_width, bx.half_height, toB2Vec(bx.center), .{
                        .c = @cos(bx.rotation),
                        .s = @sin(bx.rotation),
                    });
                break :blk c.b2CreatePolygonShape(b_entry.b2_id, &sdef, &poly);
            },
            .capsule => |cap| blk: {
                const b2cap: c.Capsule = .{
                    .center1 = toB2Vec(cap.center1),
                    .center2 = toB2Vec(cap.center2),
                    .radius = cap.radius,
                };
                break :blk c.b2CreateCapsuleShape(b_entry.b2_id, &sdef, &b2cap);
            },
            .segment => |seg| blk: {
                const b2seg: c.Segment = .{ .point1 = toB2Vec(seg.point1), .point2 = toB2Vec(seg.point2) };
                break :blk c.b2CreateSegmentShape(b_entry.b2_id, &sdef, &b2seg);
            },
            .polygon => |pg| blk: {
                if (pg.vertices.len < 3 or pg.vertices.len > types.max_polygon_vertices) {
                    return error.InvalidPolygon;
                }
                var pts: [types.max_polygon_vertices]c.Vec2 = undefined;
                for (pg.vertices, 0..) |v, i| pts[i] = toB2Vec(v);
                const hull = c.b2ComputeHull(&pts, @intCast(pg.vertices.len));
                if (hull.count < 3) return error.InvalidPolygon;
                const poly = c.b2MakePolygon(&hull, pg.radius);
                break :blk c.b2CreatePolygonShape(b_entry.b2_id, &sdef, &poly);
            },
        };

        if (!c.b2Shape_IsValid(b2_shape)) return error.ShapeCreationFailed;
        self.shapes.get(handle).?.b2_id = b2_shape;
        return handle;
    }

    pub fn destroyShape(self: *Box2DWorld, handle: types.ShapeHandle) void {
        const entry = self.shapes.remove(self.gpa, handle) orelse return;
        if (c.b2Shape_IsValid(entry.b2_id)) {
            c.b2DestroyShape(entry.b2_id, true);
        }
    }

    pub fn createJoint(self: *Box2DWorld, desc: types.JointDesc) !types.JointHandle {
        const pair = switch (desc) {
            .distance => |d| .{ d.body_a, d.body_b },
            .revolute => |r| .{ r.body_a, r.body_b },
            .weld => |w| .{ w.body_a, w.body_b },
            .prismatic => |p| .{ p.body_a, p.body_b },
        };
        const ba = self.bodies.getConst(pair[0]) orelse return error.InvalidHandle;
        const bb = self.bodies.getConst(pair[1]) orelse return error.InvalidHandle;

        const b2_joint: c.JointId = switch (desc) {
            .distance => |d| blk: {
                var jd = c.b2DefaultDistanceJointDef();
                jd.base.bodyIdA = ba.b2_id;
                jd.base.bodyIdB = bb.b2_id;
                jd.base.localFrameA.p = toB2Vec(d.local_anchor_a);
                jd.base.localFrameB.p = toB2Vec(d.local_anchor_b);
                jd.base.collideConnected = d.collide_connected;
                jd.length = d.length;
                jd.enableSpring = d.enable_spring;
                jd.hertz = d.hertz;
                jd.dampingRatio = d.damping_ratio;
                jd.enableLimit = d.enable_limit;
                jd.minLength = d.min_length;
                jd.maxLength = d.max_length;
                break :blk c.b2CreateDistanceJoint(self.world_id, &jd);
            },
            .revolute => |r| blk: {
                var jd = c.b2DefaultRevoluteJointDef();
                jd.base.bodyIdA = ba.b2_id;
                jd.base.bodyIdB = bb.b2_id;
                jd.base.localFrameA.p = toB2Vec(r.local_anchor_a);
                jd.base.localFrameB.p = toB2Vec(r.local_anchor_b);
                jd.base.collideConnected = r.collide_connected;
                jd.enableLimit = r.enable_limit;
                jd.lowerAngle = r.lower_angle;
                jd.upperAngle = r.upper_angle;
                jd.enableMotor = r.enable_motor;
                jd.motorSpeed = r.motor_speed;
                jd.maxMotorTorque = r.max_motor_torque;
                break :blk c.b2CreateRevoluteJoint(self.world_id, &jd);
            },
            .weld => |w| blk: {
                var jd = c.b2DefaultWeldJointDef();
                jd.base.bodyIdA = ba.b2_id;
                jd.base.bodyIdB = bb.b2_id;
                jd.base.localFrameA.p = toB2Vec(w.local_anchor_a);
                jd.base.localFrameA.q = .{ .c = @cos(w.reference_angle), .s = @sin(w.reference_angle) };
                jd.base.localFrameB.p = toB2Vec(w.local_anchor_b);
                jd.base.collideConnected = w.collide_connected;
                jd.linearHertz = w.linear_hertz;
                jd.angularHertz = w.angular_hertz;
                break :blk c.b2CreateWeldJoint(self.world_id, &jd);
            },
            .prismatic => |p| blk: {
                var jd = c.b2DefaultPrismaticJointDef();
                const safe_axis = if (std.math.isFinite(p.local_axis_a.x) and std.math.isFinite(p.local_axis_a.y) and p.local_axis_a.lengthSq() > 1e-12)
                    p.local_axis_a
                else
                    Vec2.init(1.0, 0.0);
                const axis = safe_axis.normalize();
                jd.base.bodyIdA = ba.b2_id;
                jd.base.bodyIdB = bb.b2_id;
                jd.base.localFrameA.p = toB2Vec(p.local_anchor_a);
                jd.base.localFrameA.q = .{ .c = axis.x, .s = axis.y };
                jd.base.localFrameB.p = toB2Vec(p.local_anchor_b);
                jd.base.collideConnected = p.collide_connected;
                jd.enableLimit = p.enable_limit;
                jd.lowerTranslation = p.lower_translation;
                jd.upperTranslation = p.upper_translation;
                jd.enableMotor = p.enable_motor;
                jd.motorSpeed = p.motor_speed;
                jd.maxMotorForce = p.max_motor_force;
                break :blk c.b2CreatePrismaticJoint(self.world_id, &jd);
            },
        };

        if (!c.b2Joint_IsValid(b2_joint)) return error.JointCreationFailed;
        errdefer c.b2DestroyJoint(b2_joint);
        return try self.joints.insert(self.gpa, .{
            .b2_id = b2_joint,
            .body_a = pair[0],
            .body_b = pair[1],
        });
    }

    pub fn destroyJoint(self: *Box2DWorld, handle: types.JointHandle) void {
        const entry = self.joints.remove(self.gpa, handle) orelse return;
        if (c.b2Joint_IsValid(entry.b2_id)) {
            c.b2DestroyJoint(entry.b2_id);
        }
    }

    pub fn isBodyValid(self: *const Box2DWorld, handle: types.BodyHandle) bool {
        const entry = self.bodies.getConst(handle) orelse return false;
        return c.b2Body_IsValid(entry.b2_id);
    }

    pub fn getPosition(self: *const Box2DWorld, handle: types.BodyHandle) ?Vec2 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return fromB2Vec(c.b2Body_GetPosition(entry.b2_id));
    }

    pub fn getRotation(self: *const Box2DWorld, handle: types.BodyHandle) ?f32 {
        const entry = self.bodies.getConst(handle) orelse return null;
        const rot = c.b2Body_GetRotation(entry.b2_id);
        return std.math.atan2(rot.s, rot.c);
    }

    pub fn setTransform(self: *Box2DWorld, handle: types.BodyHandle, pos: Vec2, rot: f32) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_SetTransform(entry.b2_id, toB2Vec(pos), .{ .c = @cos(rot), .s = @sin(rot) });
    }

    pub fn getLinearVelocity(self: *const Box2DWorld, handle: types.BodyHandle) ?Vec2 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return fromB2Vec(c.b2Body_GetLinearVelocity(entry.b2_id));
    }

    pub fn setLinearVelocity(self: *Box2DWorld, handle: types.BodyHandle, vel: Vec2) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_SetLinearVelocity(entry.b2_id, toB2Vec(vel));
    }

    pub fn getAngularVelocity(self: *const Box2DWorld, handle: types.BodyHandle) ?f32 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return c.b2Body_GetAngularVelocity(entry.b2_id);
    }

    pub fn setAngularVelocity(self: *Box2DWorld, handle: types.BodyHandle, omega: f32) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_SetAngularVelocity(entry.b2_id, omega);
    }

    pub fn applyForceToCenter(self: *Box2DWorld, handle: types.BodyHandle, force: Vec2) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_ApplyForceToCenter(entry.b2_id, toB2Vec(force), true);
    }

    pub fn applyLinearImpulseToCenter(self: *Box2DWorld, handle: types.BodyHandle, impulse: Vec2) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_ApplyLinearImpulseToCenter(entry.b2_id, toB2Vec(impulse), true);
    }

    pub fn applyTorque(self: *Box2DWorld, handle: types.BodyHandle, torque: f32) void {
        const entry = self.bodies.getConst(handle) orelse return;
        c.b2Body_ApplyTorque(entry.b2_id, torque, true);
    }

    pub fn getMass(self: *const Box2DWorld, handle: types.BodyHandle) f32 {
        const entry = self.bodies.getConst(handle) orelse return 0.0;
        return c.b2Body_GetMass(entry.b2_id);
    }

    pub fn getUserData(self: *const Box2DWorld, handle: types.BodyHandle) ?u64 {
        const entry = self.bodies.getConst(handle) orelse return null;
        return entry.user_data;
    }

    pub fn castRayClosest(
        self: *const Box2DWorld,
        origin: Vec2,
        translation: Vec2,
        mask_bits: u64,
    ) ?types.RayCastHit2D {
        var qf = c.b2DefaultQueryFilter();
        qf.maskBits = mask_bits;
        const res = c.b2World_CastRayClosest(self.world_id, toB2Vec(origin), toB2Vec(translation), qf);
        if (!res.hit) return null;

        const sh = self.shapeFromB2(res.shapeId);
        const bh = self.bodyFromB2(c.b2Shape_GetBody(res.shapeId));
        const ud = if (self.shapes.getConst(sh)) |se| se.user_data else 0;
        return .{
            .shape = sh,
            .body = bh,
            .point = fromB2Vec(res.point),
            .normal = fromB2Vec(res.normal),
            .fraction = res.fraction,
            .user_data = ud,
        };
    }

    pub fn castRayAll(
        self: *const Box2DWorld,
        gpa: Allocator,
        origin: Vec2,
        translation: Vec2,
        mask_bits: u64,
    ) ![]types.RayCastHit2D {
        const Ctx = struct {
            world: *const Box2DWorld,
            gpa: Allocator,
            hits: std.ArrayList(types.RayCastHit2D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(shape_id: c.ShapeId, point: c.Vec2, normal: c.Vec2, fraction: f32, raw_ctx: ?*anyopaque) callconv(.c) f32 {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                const sh = st.world.shapeFromB2(shape_id);
                const bh = st.world.bodyFromB2(c.b2Shape_GetBody(shape_id));
                const ud = if (st.world.shapes.getConst(sh)) |se| se.user_data else 0;
                st.hits.append(st.gpa, .{
                    .shape = sh,
                    .body = bh,
                    .point = fromB2Vec(point),
                    .normal = fromB2Vec(normal),
                    .fraction = fraction,
                    .user_data = ud,
                }) catch {
                    st.failed_oom = true;
                    return 0.0;
                };
                return 1.0;
            }
        }.fcn;

        var qf = c.b2DefaultQueryFilter();
        qf.maskBits = mask_bits;
        _ = c.b2World_CastRay(self.world_id, toB2Vec(origin), toB2Vec(translation), qf, cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;

        std.mem.sort(types.RayCastHit2D, ctx.hits.items, {}, struct {
            fn lessThan(_: void, a: types.RayCastHit2D, b: types.RayCastHit2D) bool {
                return a.fraction < b.fraction;
            }
        }.lessThan);
        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn overlapAabb(
        self: *const Box2DWorld,
        gpa: Allocator,
        lower: Vec2,
        upper: Vec2,
        mask_bits: u64,
    ) ![]types.OverlapHit2D {
        const Ctx = struct {
            world: *const Box2DWorld,
            gpa: Allocator,
            hits: std.ArrayList(types.OverlapHit2D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(shape_id: c.ShapeId, raw_ctx: ?*anyopaque) callconv(.c) bool {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                const sh = st.world.shapeFromB2(shape_id);
                const bh = st.world.bodyFromB2(c.b2Shape_GetBody(shape_id));
                const ud = if (st.world.shapes.getConst(sh)) |se| se.user_data else 0;
                st.hits.append(st.gpa, .{
                    .shape = sh,
                    .body = bh,
                    .user_data = ud,
                }) catch {
                    st.failed_oom = true;
                    return false;
                };
                return true;
            }
        }.fcn;

        var qf = c.b2DefaultQueryFilter();
        qf.maskBits = mask_bits;
        _ = c.b2World_OverlapAABB(self.world_id, .{}, .{
            .lowerBound = toB2Vec(lower),
            .upperBound = toB2Vec(upper),
        }, qf, cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;

        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn overlapPoint(
        self: *const Box2DWorld,
        gpa: Allocator,
        point: Vec2,
        mask_bits: u64,
    ) ![]types.OverlapHit2D {
        const Ctx = struct {
            world: *const Box2DWorld,
            gpa: Allocator,
            pt: c.Vec2,
            hits: std.ArrayList(types.OverlapHit2D) = .empty,
            failed_oom: bool = false,
        };
        var ctx: Ctx = .{ .world = self, .gpa = gpa, .pt = toB2Vec(point) };
        errdefer ctx.hits.deinit(gpa);

        const cb = struct {
            fn fcn(shape_id: c.ShapeId, raw_ctx: ?*anyopaque) callconv(.c) bool {
                const st: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
                if (!c.b2Shape_TestPoint(shape_id, st.pt)) return true;
                const sh = st.world.shapeFromB2(shape_id);
                const bh = st.world.bodyFromB2(c.b2Shape_GetBody(shape_id));
                const ud = if (st.world.shapes.getConst(sh)) |se| se.user_data else 0;
                st.hits.append(st.gpa, .{
                    .shape = sh,
                    .body = bh,
                    .user_data = ud,
                }) catch {
                    st.failed_oom = true;
                    return false;
                };
                return true;
            }
        }.fcn;

        var qf = c.b2DefaultQueryFilter();
        qf.maskBits = mask_bits;
        const eps: f32 = 0.001;
        _ = c.b2World_OverlapAABB(self.world_id, .{}, .{
            .lowerBound = .{ .x = point.x - eps, .y = point.y - eps },
            .upperBound = .{ .x = point.x + eps, .y = point.y + eps },
        }, qf, cb, &ctx);
        if (ctx.failed_oom) return error.OutOfMemory;

        return ctx.hits.toOwnedSlice(gpa);
    }

    pub fn pollContactEvents(self: *const Box2DWorld, gpa: Allocator) ![]types.ContactEvent2D {
        const evs = c.b2World_GetContactEvents(self.world_id);
        const total = @as(usize, @intCast(@max(evs.beginCount, 0))) + @as(usize, @intCast(@max(evs.endCount, 0)));
        var out: std.ArrayList(types.ContactEvent2D) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, total);

        if (evs.beginEvents) |beg| {
            for (beg[0..@intCast(evs.beginCount)]) |e| {
                const sa = self.shapeFromB2(e.shapeIdA);
                const sb = self.shapeFromB2(e.shapeIdB);
                const ba = if (c.b2Shape_IsValid(e.shapeIdA)) self.bodyFromB2(c.b2Shape_GetBody(e.shapeIdA)) else types.BodyHandle.invalid;
                const bb = if (c.b2Shape_IsValid(e.shapeIdB)) self.bodyFromB2(c.b2Shape_GetBody(e.shapeIdB)) else types.BodyHandle.invalid;
                out.appendAssumeCapacity(.{
                    .kind = .begin_touch,
                    .shape_a = sa,
                    .shape_b = sb,
                    .body_a = ba,
                    .body_b = bb,
                });
            }
        }
        if (evs.endEvents) |end| {
            for (end[0..@intCast(evs.endCount)]) |e| {
                const sa = self.shapeFromB2(e.shapeIdA);
                const sb = self.shapeFromB2(e.shapeIdB);
                const ba = if (c.b2Shape_IsValid(e.shapeIdA)) self.bodyFromB2(c.b2Shape_GetBody(e.shapeIdA)) else types.BodyHandle.invalid;
                const bb = if (c.b2Shape_IsValid(e.shapeIdB)) self.bodyFromB2(c.b2Shape_GetBody(e.shapeIdB)) else types.BodyHandle.invalid;
                out.appendAssumeCapacity(.{
                    .kind = .end_touch,
                    .shape_a = sa,
                    .shape_b = sb,
                    .body_a = ba,
                    .body_b = bb,
                });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn pollSensorEvents(self: *const Box2DWorld, gpa: Allocator) ![]types.SensorEvent2D {
        const evs = c.b2World_GetSensorEvents(self.world_id);
        const total = @as(usize, @intCast(@max(evs.beginCount, 0))) + @as(usize, @intCast(@max(evs.endCount, 0)));
        var out: std.ArrayList(types.SensorEvent2D) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, total);

        if (evs.beginEvents) |beg| {
            for (beg[0..@intCast(evs.beginCount)]) |e| {
                const ss = self.shapeFromB2(e.sensorShapeId);
                const vs = self.shapeFromB2(e.visitorShapeId);
                const sb = if (c.b2Shape_IsValid(e.sensorShapeId)) self.bodyFromB2(c.b2Shape_GetBody(e.sensorShapeId)) else types.BodyHandle.invalid;
                const vb = if (c.b2Shape_IsValid(e.visitorShapeId)) self.bodyFromB2(c.b2Shape_GetBody(e.visitorShapeId)) else types.BodyHandle.invalid;
                out.appendAssumeCapacity(.{
                    .kind = .begin_touch,
                    .sensor_shape = ss,
                    .visitor_shape = vs,
                    .sensor_body = sb,
                    .visitor_body = vb,
                });
            }
        }
        if (evs.endEvents) |end| {
            for (end[0..@intCast(evs.endCount)]) |e| {
                const ss = self.shapeFromB2(e.sensorShapeId);
                const vs = self.shapeFromB2(e.visitorShapeId);
                const sb = if (c.b2Shape_IsValid(e.sensorShapeId)) self.bodyFromB2(c.b2Shape_GetBody(e.sensorShapeId)) else types.BodyHandle.invalid;
                const vb = if (c.b2Shape_IsValid(e.visitorShapeId)) self.bodyFromB2(c.b2Shape_GetBody(e.visitorShapeId)) else types.BodyHandle.invalid;
                out.appendAssumeCapacity(.{
                    .kind = .end_touch,
                    .sensor_shape = ss,
                    .visitor_shape = vs,
                    .sensor_body = sb,
                    .visitor_body = vb,
                });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn stats(self: *const Box2DWorld) types.Physics2DStats {
        return .{
            .body_count = self.bodies.count(),
            .shape_count = self.shapes.count(),
            .joint_count = self.joints.count(),
            .awake_bodies = @intCast(@max(c.b2World_GetAwakeBodyCount(self.world_id), 0)),
            .step_count = self.step_count,
        };
    }

    inline fn bodyHandleToUserData(handle: types.BodyHandle) ?*anyopaque {
        if (@sizeOf(usize) >= @sizeOf(u64)) {
            return @ptrFromInt(@as(usize, @intCast(handle.toU64())));
        }
        return @ptrFromInt(@as(usize, handle.index) + 1);
    }

    inline fn shapeHandleToUserData(handle: types.ShapeHandle) ?*anyopaque {
        if (@sizeOf(usize) >= @sizeOf(u64)) {
            return @ptrFromInt(@as(usize, @intCast(handle.toU64())));
        }
        return @ptrFromInt(@as(usize, handle.index) + 1);
    }

    fn bodyFromB2(self: *const Box2DWorld, b2_id: c.BodyId) types.BodyHandle {
        if (!c.b2Body_IsValid(b2_id)) return .invalid;
        const ud = c.b2Body_GetUserData(b2_id) orelse return .invalid;
        if (comptime @sizeOf(usize) >= @sizeOf(u64)) {
            return types.BodyHandle.fromU64(@intFromPtr(ud));
        } else {
            const idx: usize = @intFromPtr(ud) - 1;
            if (idx >= self.bodies.slots.items.len) return .invalid;
            const slot = self.bodies.slots.items[idx];
            if (!slot.occupied) return .invalid;
            return .{ .index = @intCast(idx), .generation = slot.generation };
        }
    }

    fn shapeFromB2(self: *const Box2DWorld, b2_id: c.ShapeId) types.ShapeHandle {
        if (!c.b2Shape_IsValid(b2_id)) return .invalid;
        const ud = c.b2Shape_GetUserData(b2_id) orelse return .invalid;
        if (comptime @sizeOf(usize) >= @sizeOf(u64)) {
            return types.ShapeHandle.fromU64(@intFromPtr(ud));
        } else {
            const idx: usize = @intFromPtr(ud) - 1;
            if (idx >= self.shapes.slots.items.len) return .invalid;
            const slot = self.shapes.slots.items[idx];
            if (!slot.occupied) return .invalid;
            return .{ .index = @intCast(idx), .generation = slot.generation };
        }
    }

    inline fn toB2Vec(v: Vec2) c.Vec2 {
        return .{ .x = v.x, .y = v.y };
    }

    inline fn fromB2Vec(v: c.Vec2) Vec2 {
        return Vec2.init(v.x, v.y);
    }
};
