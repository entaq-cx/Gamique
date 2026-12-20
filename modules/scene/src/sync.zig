//! Automatic ECS <-> Render / Physics / Audio sync systems and schedule helper.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");
const audio_mod = @import("gamique_audio");
const physics2d = @import("gamique_physics2d");
const physics3d = @import("gamique_physics3d");
const hierarchy = @import("hierarchy.zig");
const comp = @import("components.zig");

pub const SceneSyncContext = struct {
    propagator: *hierarchy.TransformPropagator,
    jobs: ?*core.JobSystem = null,
    physics2d_world: ?*physics2d.World = null,
    physics3d_world: ?*physics3d.World = null,
    audio_engine: ?*audio_mod.AudioEngine = null,
    renderer2d: ?*render2d.Render2D = null,
    renderer3d: ?*render3d.Render3D = null,
    lights3d: ?*render3d.ClusteredLightGrid = null,
    directional_light: ?*render3d.DirectionalLight = null,
    camera2d: ?*render2d.Camera2D = null,
    camera3d: ?*render3d.Camera3D = null,
    active_bodies_2d: std.AutoHashMapUnmanaged(ecs.Entity, physics2d.BodyHandle) = .empty,
    active_bodies_3d: std.AutoHashMapUnmanaged(ecs.Entity, physics3d.BodyHandle) = .empty,
    stale_entities: std.ArrayList(ecs.Entity) = .empty,

    pub fn deinit(self: *SceneSyncContext) void {
        const gpa = self.propagator.gpa;
        self.active_bodies_2d.deinit(gpa);
        self.active_bodies_3d.deinit(gpa);
        self.stale_entities.deinit(gpa);
    }
};

fn bodyHandleFromFields(index: u32, gen: u32) physics2d.BodyHandle {
    if (index == std.math.maxInt(u32) or gen == 0) return .invalid;
    return .{ .index = index, .generation = gen };
}

fn body3DHandleFromFields(index: u32, gen: u32) physics3d.BodyHandle {
    if (index == std.math.maxInt(u32) or gen == 0) return .invalid;
    return .{ .index = index, .generation = gen };
}

pub fn syncTransformsSystem(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    try ctx.propagator.propagate(world, ctx.jobs);
}

pub fn syncPhysics2DPreStep(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    const pw = ctx.physics2d_world orelse return;
    const gpa = ctx.propagator.gpa;

    // Destroy orphaned 2D physics bodies for despawned entities or removed components.
    ctx.stale_entities.clearRetainingCapacity();
    var it = ctx.active_bodies_2d.iterator();
    while (it.next()) |entry| {
        const ent = entry.key_ptr.*;
        if (!world.isAlive(ent) or !world.has(comp.RigidBody2D, ent) or !world.has(math.Transform2D, ent)) {
            try ctx.stale_entities.append(gpa, ent);
        }
    }
    for (ctx.stale_entities.items) |ent| {
        if (ctx.active_bodies_2d.fetchRemove(ent)) |kv| {
            if (pw.isBodyValid(kv.value)) pw.destroyBody(kv.value);
        }
    }

    var view = world.view2(math.Transform2D, comp.RigidBody2D);
    while (view.next()) |item| {
        const rb = item.b;
        const tx = item.a;
        const world_pos: math.Vec2 = if (world.get(hierarchy.GlobalTransform2D, item.entity)) |gt| gt.world_pos else tx.position;
        const world_rot: f32 = if (world.get(hierarchy.GlobalTransform2D, item.entity)) |gt| gt.world_rot else tx.rotation;

        const bh = bodyHandleFromFields(rb.runtime_body_index, rb.runtime_body_gen);
        if (!bh.isValid() or !pw.isBodyValid(bh)) {
            const bt: physics2d.BodyType = switch (rb.motion_type) {
                .static => .static,
                .kinematic => .kinematic,
                .dynamic => .dynamic,
            };
            const new_body = try pw.createBody(.{
                .body_type = bt,
                .position = world_pos,
                .rotation = world_rot,
                .gravity_scale = rb.gravity_scale,
                .linear_damping = rb.linear_damping,
                .fixed_rotation = rb.fixed_rotation,
                .user_data = item.entity.toU64(),
            });
            errdefer pw.destroyBody(new_body);
            if (world.get(comp.Collider2D, item.entity)) |col| {
                const geom: physics2d.ShapeGeometry = switch (col.shape) {
                    .circle => .{ .circle = .{ .radius = col.radius } },
                    .box => .{ .box = .{ .half_width = col.half_extents.x, .half_height = col.half_extents.y } },
                };
                _ = try pw.addShape(new_body, .{
                    .geometry = geom,
                    .material = .{
                        .friction = col.friction,
                        .restitution = col.restitution,
                        .density = col.density,
                    },
                    .is_sensor = col.is_sensor,
                    .user_data = item.entity.toU64(),
                });
            }
            try ctx.active_bodies_2d.put(gpa, item.entity, new_body);
            rb.runtime_body_index = new_body.index;
            rb.runtime_body_gen = new_body.generation;
        } else {
            if (!ctx.active_bodies_2d.contains(item.entity)) {
                try ctx.active_bodies_2d.put(gpa, item.entity, bh);
            }
            if (rb.motion_type == .kinematic) {
                pw.setTransform(bh, world_pos, world_rot);
            }
        }
    }
}

pub fn syncPhysics2DPostStep(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    const pw = ctx.physics2d_world orelse return;

    var view = world.view2(math.Transform2D, comp.RigidBody2D);
    while (view.next()) |item| {
        const rb = item.b;
        if (rb.motion_type != .dynamic) continue;
        const bh = bodyHandleFromFields(rb.runtime_body_index, rb.runtime_body_gen);
        if (!pw.isBodyValid(bh)) continue;
        const world_pos = pw.getPosition(bh) orelse item.a.position;
        const world_rot = pw.getRotation(bh) orelse item.a.rotation;
        if (hierarchy.findAncestorGlobalTransform2D(world, item.entity)) |pgt| {
            const delta = world_pos.sub(pgt.world_pos);
            const c = @cos(-pgt.world_rot);
            const s = @sin(-pgt.world_rot);
            const rx = c * delta.x - s * delta.y;
            const ry = s * delta.x + c * delta.y;
            item.a.position = math.Vec2.init(
                if (@abs(pgt.world_scale.x) > 1e-6) rx / pgt.world_scale.x else rx,
                if (@abs(pgt.world_scale.y) > 1e-6) ry / pgt.world_scale.y else ry,
            );
            item.a.rotation = world_rot - pgt.world_rot;
        } else {
            item.a.position = world_pos;
            item.a.rotation = world_rot;
        }
    }
}

pub fn syncPhysics3DPreStep(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    const pw = ctx.physics3d_world orelse return;
    const gpa = ctx.propagator.gpa;

    // Destroy orphaned 3D physics bodies for despawned entities or removed components.
    ctx.stale_entities.clearRetainingCapacity();
    var it = ctx.active_bodies_3d.iterator();
    while (it.next()) |entry| {
        const ent = entry.key_ptr.*;
        if (!world.isAlive(ent) or !world.has(comp.RigidBody3D, ent) or !world.has(math.Transform3D, ent)) {
            try ctx.stale_entities.append(gpa, ent);
        }
    }
    for (ctx.stale_entities.items) |ent| {
        if (ctx.active_bodies_3d.fetchRemove(ent)) |kv| {
            if (pw.isBodyValid(kv.value)) pw.destroyBody(kv.value);
        }
    }

    var view = world.view2(math.Transform3D, comp.RigidBody3D);
    while (view.next()) |item| {
        const rb = item.b;
        const tx = item.a;
        const world_pos: math.Vec3 = if (world.get(hierarchy.GlobalTransform3D, item.entity)) |gt| gt.world_pos else tx.position;
        const world_rot: math.Quat = if (world.get(hierarchy.GlobalTransform3D, item.entity)) |gt| gt.world_rot else tx.rotation;

        const bh = body3DHandleFromFields(rb.runtime_body_index, rb.runtime_body_gen);
        if (!bh.isValid() or !pw.isBodyValid(bh)) {
            const mt: physics3d.MotionType = switch (rb.motion_type) {
                .static => .static,
                .kinematic => .kinematic,
                .dynamic => .dynamic,
            };
            const shape: physics3d.Shape3D = if (world.get(comp.Collider3D, item.entity)) |col| switch (col.shape) {
                .sphere => .{ .sphere = .{ .radius = col.radius } },
                .box => .{ .box = .{ .half_extents = col.half_extents } },
                .capsule => .{ .capsule = .{ .half_height = col.half_height, .radius = col.radius } },
            } else .{ .box = .{ .half_extents = math.Vec3.splat(0.5) } };

            const col_opt = world.get(comp.Collider3D, item.entity);
            const new_body = try pw.createBody(.{
                .shape = shape,
                .motion_type = mt,
                .position = world_pos,
                .rotation = world_rot,
                .gravity_factor = rb.gravity_factor,
                .linear_damping = rb.linear_damping,
                .angular_damping = rb.angular_damping,
                .mass_override = if (rb.mass_override > 0.0) rb.mass_override else 0.0,
                .friction = if (col_opt) |c| c.friction else 0.5,
                .restitution = if (col_opt) |c| c.restitution else 0.1,
                .user_data = item.entity.toU64(),
            });
            errdefer pw.destroyBody(new_body);
            try ctx.active_bodies_3d.put(gpa, item.entity, new_body);
            rb.runtime_body_index = new_body.index;
            rb.runtime_body_gen = new_body.generation;
        } else {
            if (!ctx.active_bodies_3d.contains(item.entity)) {
                try ctx.active_bodies_3d.put(gpa, item.entity, bh);
            }
            if (rb.motion_type == .kinematic) {
                pw.setTransform(bh, world_pos, world_rot);
            }
        }
    }
}

pub fn syncPhysics3DPostStep(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    const pw = ctx.physics3d_world orelse return;

    var view = world.view2(math.Transform3D, comp.RigidBody3D);
    while (view.next()) |item| {
        const rb = item.b;
        if (rb.motion_type != .dynamic) continue;
        const bh = body3DHandleFromFields(rb.runtime_body_index, rb.runtime_body_gen);
        if (!pw.isBodyValid(bh)) continue;
        const world_pos = pw.getPosition(bh) orelse item.a.position;
        const world_rot = pw.getRotation(bh) orelse item.a.rotation;
        if (hierarchy.findAncestorGlobalTransform3D(world, item.entity)) |pgt| {
            const inv_rot = pgt.world_rot.normalize().conjugate();
            const local_unscaled = inv_rot.rotateVec3(world_pos.sub(pgt.world_pos));
            item.a.position = math.Vec3.init(
                if (@abs(pgt.world_scale.x) > 1e-6) local_unscaled.x / pgt.world_scale.x else local_unscaled.x,
                if (@abs(pgt.world_scale.y) > 1e-6) local_unscaled.y / pgt.world_scale.y else local_unscaled.y,
                if (@abs(pgt.world_scale.z) > 1e-6) local_unscaled.z / pgt.world_scale.z else local_unscaled.z,
            );
            item.a.rotation = inv_rot.mul(world_rot).normalize();
        } else {
            item.a.position = world_pos;
            item.a.rotation = world_rot;
        }
    }
}

pub fn syncAudioSystem(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));
    const ae = ctx.audio_engine orelse return;

    // Update listener from first active AudioListenerComponent
    var lview = world.view2(hierarchy.GlobalTransform3D, comp.AudioListenerComponent);
    while (lview.next()) |item| {
        if (!item.b.active) continue;
        const fwd = item.a.world_rot.rotateVec3(math.Vec3.init(0.0, 0.0, -1.0));
        const up = item.a.world_rot.rotateVec3(math.Vec3.unit_y);
        ae.setListener3D(.{
            .position = item.a.world_pos,
            .forward = fwd,
            .up = up,
            .velocity = math.Vec3.zero,
        });
        break;
    }

    // Update active spatial voice positions from GlobalTransform3D
    var sview = world.view2(hierarchy.GlobalTransform3D, comp.AudioSourceComponent);
    while (sview.next()) |item| {
        const src = item.b;
        if (src.runtime_voice_index == std.math.maxInt(u32) or src.runtime_voice_gen == 0) continue;
        const vh: audio_mod.VoiceHandle = .{
            .index = src.runtime_voice_index,
            .generation = src.runtime_voice_gen,
        };
        if (src.spatial_3d) {
            ae.setVoiceSpatial3D(vh, .{
                .mode = .spatial_3d,
                .position = item.a.world_pos,
                .velocity = math.Vec3.zero,
                .min_distance = src.min_distance,
                .max_distance = src.max_distance,
            });
        } else {
            ae.setVoiceSpatial2D(vh, math.Vec2.init(item.a.world_pos.x, item.a.world_pos.y), math.Vec2.zero);
        }
    }
}

pub fn syncRenderExtractSystem(world: *ecs.World, user_ctx: ?*anyopaque, _: f32) !void {
    const ctx: *SceneSyncContext = @ptrCast(@alignCast(user_ctx orelse return));

    // 1. Active cameras (supports simultaneous 3D world camera + 2D HUD/world camera)
    if (world.storeConst(comp.CameraComponent)) |cs| {
        const ents = cs.entities();
        const vals = cs.valuesConst();
        var found_3d = (ctx.camera3d == null);
        var found_2d = (ctx.camera2d == null);
        for (ents, vals) |ent, cam| {
            if (!cam.active) continue;
            if (!found_3d) {
                if (ctx.camera3d) |c3| {
                    if (world.get(hierarchy.GlobalTransform3D, ent)) |gt| {
                        c3.position = gt.world_pos;
                        c3.target = gt.world_pos.add(gt.world_rot.rotateVec3(math.Vec3.init(0.0, 0.0, -1.0)));
                        c3.up = gt.world_rot.rotateVec3(math.Vec3.unit_y);
                        c3.projection = if (cam.projection == .orthographic) .orthographic else .perspective;
                        c3.ortho_half_height = 5.0 / @max(cam.ortho_zoom, 0.01);
                        c3.fov_y_degrees = cam.fov_deg;
                        c3.near = cam.near;
                        c3.far = cam.far;
                        found_3d = true;
                    }
                }
            }
            if (!found_2d) {
                if (ctx.camera2d) |c2| {
                    if (world.get(hierarchy.GlobalTransform2D, ent)) |gt2| {
                        c2.position = gt2.world_pos;
                        c2.rotation = gt2.world_rot;
                        c2.zoom = @max(cam.ortho_zoom, 0.01);
                        c2.mode = switch (cam.projection) {
                            .orthographic => .world_ortho,
                            .pixel_perfect => .pixel_perfect,
                            .hd2d => .hd2d,
                            .perspective => c2.mode,
                        };
                        found_2d = true;
                    }
                }
            }
            if (found_3d and found_2d) break;
        }
    }

    // 2. Sprites -> Render2D
    if (ctx.renderer2d) |r2| {
        const TexHandle = @TypeOf(@as(render2d.QuadDesc, undefined).texture);
        var sview = world.view2(hierarchy.GlobalTransform2D, comp.SpriteComponent);
        while (sview.next()) |item| {
            if (world.get(hierarchy.Visibility, item.entity)) |vis| {
                if (!vis.inherited_visible) continue;
            }
            const sp = item.b;
            const gt = item.a;
            const uv_u0 = if (sp.flip_x) sp.uv_max.x else sp.uv_min.x;
            const uv_u1 = if (sp.flip_x) sp.uv_min.x else sp.uv_max.x;
            const uv_v0 = if (sp.flip_y) sp.uv_max.y else sp.uv_min.y;
            const uv_v1 = if (sp.flip_y) sp.uv_min.y else sp.uv_max.y;
            r2.drawQuad(.{
                .pos = gt.world_pos,
                .size = math.Vec2.init(sp.size.x * gt.world_scale.x, sp.size.y * gt.world_scale.y),
                .rotation = gt.world_rot,
                .color = sp.tint,
                .texture = TexHandle.fromU64(sp.texture_handle),
                .uv_rect = .{ uv_u0, uv_v0, uv_u1, uv_v1 },
                .layer = sp.layer,
            });
        }
    }

    // 3. Meshes -> Render3D
    if (ctx.renderer3d) |r3| {
        var mview = world.view2(hierarchy.GlobalTransform3D, comp.MeshComponent);
        while (mview.next()) |item| {
            if (world.get(hierarchy.Visibility, item.entity)) |vis| {
                if (!vis.inherited_visible) continue;
            }
            const mc = item.b;
            const mh = render3d.MeshHandle.fromU64(mc.mesh_handle);
            if (!mh.isValid()) continue;
            r3.drawMesh(mh, .{
                .transform = .{
                    .position = item.a.world_pos,
                    .rotation = item.a.world_rot,
                    .scale = item.a.world_scale,
                },
                .color = mc.color,
            });
        }
    }

    // 4. Lights -> ClusteredLightGrid
    if (ctx.lights3d) |grid| {
        grid.clear();
        var lview = world.view2(hierarchy.GlobalTransform3D, comp.LightComponent);
        while (lview.next()) |item| {
            if (world.get(hierarchy.Visibility, item.entity)) |vis| {
                if (!vis.inherited_visible) continue;
            }
            const lc = item.b;
            const gt = item.a;
            const dir = gt.world_rot.rotateVec3(math.Vec3.init(0.0, 0.0, -1.0));
            switch (lc.kind) {
                .directional => {
                    if (ctx.directional_light) |dl| {
                        dl.* = .{
                            .direction = dir,
                            .color = lc.color,
                            .intensity = lc.intensity,
                            .cast_shadows = lc.cast_shadows,
                        };
                    }
                },
                .point => grid.addPointLight(.{
                    .position = gt.world_pos,
                    .range = lc.range,
                    .color = lc.color,
                    .intensity = lc.intensity,
                    .cast_shadows = lc.cast_shadows,
                }, null),
                .spot => grid.addSpotLight(.{
                    .position = gt.world_pos,
                    .direction = dir,
                    .range = lc.range,
                    .color = lc.color,
                    .intensity = lc.intensity,
                    .inner_cone_radians = math.radians(lc.inner_cone_deg),
                    .outer_cone_radians = math.radians(lc.outer_cone_deg),
                    .cast_shadows = lc.cast_shadows,
                }, null),
            }
        }
    }
}

pub fn registerSyncSchedule(schedule: *ecs.Schedule, gpa: Allocator) !void {
    try schedule.addSystem(gpa, .fixed_update, "scene.physics2d_pre", syncPhysics2DPreStep);
    try schedule.addSystem(gpa, .fixed_update, "scene.physics3d_pre", syncPhysics3DPreStep);
    try schedule.addSystem(gpa, .post_update, "scene.physics2d_post", syncPhysics2DPostStep);
    try schedule.addSystem(gpa, .post_update, "scene.physics3d_post", syncPhysics3DPostStep);
    try schedule.addSystem(gpa, .post_update, "scene.transforms", syncTransformsSystem);
    try schedule.addSystem(gpa, .post_update, "scene.audio", syncAudioSystem);
    try schedule.addSystem(gpa, .render_extract, "scene.render_extract", syncRenderExtractSystem);
}
