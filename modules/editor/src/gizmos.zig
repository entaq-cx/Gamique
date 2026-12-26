//! 2D/3D screen-size-invariant transform & component gizmos, raycasting drag math,
//! grid/angle/scale snapping, 2D rect tool, and `DebugDraw` rendering helpers.

const std = @import("std");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const render3d = @import("gamique_render3d");
const debug_draw = @import("gamique_debug_draw");
const scene = @import("gamique_scene");

pub const GizmoTool = enum(u8) {
    select = 0, // Q
    translate = 1, // W
    rotate = 2, // E
    scale = 3, // R
    rect_2d = 4, // T
};

pub const CoordSpace = enum(u8) {
    local = 0,
    world = 1,
};

pub const PivotMode = enum(u8) {
    pivot = 0,
    center = 1,
};

pub const GizmoAxis = enum(u8) {
    none = 0,
    x = 1,
    y = 2,
    z = 3,
    xy = 4,
    xz = 5,
    yz = 6,
    screen = 7,
    uniform = 8,
};

pub const SnapSettings = struct {
    enabled: bool = false,
    grid_step: f32 = 0.5,
    angle_deg: f32 = 15.0,
    scale_step: f32 = 0.25,
    surface_snap: bool = false,
};

pub const Ray = struct {
    origin: math.Vec3,
    dir: math.Vec3,
};

pub fn snapValue(val: f32, step: f32) f32 {
    if (step <= 1e-6 or !std.math.isFinite(val)) return val;
    return @round(val / step) * step;
}

pub fn snapVec3(v: math.Vec3, step: f32) math.Vec3 {
    return math.Vec3.init(snapValue(v.x, step), snapValue(v.y, step), snapValue(v.z, step));
}

pub fn snapAngleRad(rad: f32, angle_deg: f32) f32 {
    const step_rad = math.radians(@max(angle_deg, 0.1));
    return snapValue(rad, step_rad);
}

/// Computes world-space gizmo handle length so the gizmo stays visually constant-sized.
pub fn computeHandleScale(
    camera: render3d.Camera3D,
    target_pos: math.Vec3,
    viewport_h: f32,
    target_px: f32,
) f32 {
    const vh = @max(viewport_h, 1.0);
    if (camera.projection == .orthographic) {
        return (camera.ortho_half_height * 2.0) * (target_px / vh);
    }
    const dist = @max(target_pos.sub(camera.position).length(), 0.2);
    const half_fov = math.radians(std.math.clamp(camera.fov_y_degrees, 5.0, 170.0)) * 0.5;
    return dist * @tan(half_fov) * 2.0 * (target_px / vh);
}

/// Unprojects a screen mouse position inside `viewport_rect` into a world-space `Ray`.
pub fn screenToWorldRay(
    camera: render3d.Camera3D,
    viewport_rect: math.Rect,
    mouse_pos: math.Vec2,
) Ray {
    const vw = @max(viewport_rect.w, 1.0);
    const vh = @max(viewport_rect.h, 1.0);
    const aspect = vw / vh;
    const ndc_x = ((mouse_pos.x - viewport_rect.x) / vw) * 2.0 - 1.0;
    const ndc_y = 1.0 - ((mouse_pos.y - viewport_rect.y) / vh) * 2.0;

    const inv_vp = camera.viewProj(aspect).inverse() orelse return .{
        .origin = camera.position,
        .dir = camera.forward(),
    };
    const p_near_w = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 0.0, 1.0));
    const p_far_w = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 1.0, 1.0));
    const near_pt = p_near_w.xyz().scale(1.0 / (if (@abs(p_near_w.w) > 1e-6) p_near_w.w else 1.0));
    const far_pt = p_far_w.xyz().scale(1.0 / (if (@abs(p_far_w.w) > 1e-6) p_far_w.w else 1.0));
    const d = far_pt.sub(near_pt);
    const dir = if (d.lengthSq() > 1e-12) d.normalize() else camera.forward();
    return .{ .origin = near_pt, .dir = dir };
}

/// Closest parameter `s` along axis line `(axis_origin + axis_dir * s)` to `ray`.
pub fn closestPointOnAxis(ray: Ray, axis_origin: math.Vec3, axis_dir_in: math.Vec3) f32 {
    const axis_dir = axis_dir_in.normalize();
    const r = ray.origin.sub(axis_origin);
    const b = ray.dir.dot(axis_dir);
    const denom = 1.0 - b * b;
    if (@abs(denom) < 1e-5) return 0.0;
    const d = ray.dir.dot(r);
    const e = axis_dir.dot(r);
    return (e - b * d) / denom;
}

/// Intersects `ray` with plane `(point - plane_origin) . plane_normal = 0`.
pub fn intersectRayPlane(ray: Ray, plane_origin: math.Vec3, plane_normal_in: math.Vec3) ?math.Vec3 {
    const n = plane_normal_in.normalize();
    const denom = ray.dir.dot(n);
    if (@abs(denom) < 1e-5) return null;
    const t = plane_origin.sub(ray.origin).dot(n) / denom;
    if (t < 0.0) return null;
    return ray.origin.add(ray.dir.scale(t));
}

/// Computes signed angle delta (radians) around `axis_normal` between two hit points relative to `center`.
pub fn rotationAngleBetween(center: math.Vec3, axis_normal_in: math.Vec3, start_pt: math.Vec3, cur_pt: math.Vec3) f32 {
    const n = axis_normal_in.normalize();
    const v0 = start_pt.sub(center);
    const v1 = cur_pt.sub(center);
    const p0 = v0.sub(n.scale(v0.dot(n)));
    const p1 = v1.sub(n.scale(v1.dot(n)));
    if (p0.lengthSq() < 1e-6 or p1.lengthSq() < 1e-6) return 0.0;
    const a = p0.normalize();
    const b = p1.normalize();
    const sin_a = a.cross(b).dot(n);
    const cos_a = std.math.clamp(a.dot(b), -1.0, 1.0);
    return std.math.atan2(sin_a, cos_a);
}

/// Closest distance between `ray` and finite segment `[a, b]`.
pub fn raySegmentDistance(ray: Ray, a: math.Vec3, b: math.Vec3) f32 {
    const ab = b.sub(a);
    const ab_len_sq = ab.lengthSq();
    if (ab_len_sq < 1e-8) return ray.origin.sub(a).cross(ray.dir).length();
    const u = ab.scale(1.0 / @sqrt(ab_len_sq));
    const s = std.math.clamp(closestPointOnAxis(ray, a, u), 0.0, @sqrt(ab_len_sq));
    const p_seg = a.add(u.scale(s));
    const t = @max(0.0, p_seg.sub(ray.origin).dot(ray.dir));
    const p_ray = ray.origin.add(ray.dir.scale(t));
    return p_seg.sub(p_ray).length();
}

pub const GizmoState = struct {
    tool: GizmoTool = .translate,
    coord_space: CoordSpace = .world,
    pivot_mode: PivotMode = .pivot,
    snap: SnapSettings = .{},
    hover_axis: GizmoAxis = .none,
    active_axis: GizmoAxis = .none,

    // Cached drag baseline (including owning entity so selection changes cannot misapply deltas)
    drag_entity: ecs.Entity = .invalid,
    drag_start_tx: math.Transform3D = .identity,
    drag_start_axis_t: f32 = 0.0,
    drag_start_plane_pt: math.Vec3 = math.Vec3.zero,
    drag_rotation_angle: f32 = 0.0,
    drag_merge_key: u64 = 0,

    pub fn axisBasis(self: *const GizmoState, rot: math.Quat) [3]math.Vec3 {
        return switch (self.coord_space) {
            .world => .{ math.Vec3.unit_x, math.Vec3.unit_y, math.Vec3.unit_z },
            .local => .{
                rot.rotateVec3(math.Vec3.unit_x),
                rot.rotateVec3(math.Vec3.unit_y),
                rot.rotateVec3(math.Vec3.unit_z),
            },
        };
    }

    pub fn hitTestTransformGizmo(
        self: *const GizmoState,
        camera: render3d.Camera3D,
        viewport_rect: math.Rect,
        mouse_pos: math.Vec2,
        target: math.Transform3D,
    ) GizmoAxis {
        if (self.tool == .select) return .none;
        const scale = computeHandleScale(camera, target.position, viewport_rect.h, 85.0);
        const ray = screenToWorldRay(camera, viewport_rect, mouse_pos);
        const axes = self.axisBasis(target.rotation);
        const tol = scale * 0.14;

        switch (self.tool) {
            .translate, .scale => {
                var best_axis: GizmoAxis = .none;
                var best_d: f32 = tol;
                inline for (0..3) |i| {
                    const end = target.position.add(axes[i].scale(scale));
                    const d = raySegmentDistance(ray, target.position, end);
                    if (d < best_d) {
                        best_d = d;
                        best_axis = switch (i) {
                            0 => .x,
                            1 => .y,
                            else => .z,
                        };
                    }
                }
                if (best_axis != .none) return best_axis;
                const c_t = @max(0.0, target.position.sub(ray.origin).dot(ray.dir));
                const c_dist = target.position.sub(ray.origin.add(ray.dir.scale(c_t))).length();
                if (c_dist < tol * 1.15) return if (self.tool == .scale) .uniform else .screen;
                return .none;
            },
            .rotate => {
                var best_axis: GizmoAxis = .none;
                var best_d: f32 = tol * 1.25;
                inline for (0..3) |i| {
                    if (intersectRayPlane(ray, target.position, axes[i])) |hp| {
                        const ring_dist = @abs(hp.sub(target.position).length() - scale * 0.85);
                        if (ring_dist < best_d) {
                            best_d = ring_dist;
                            best_axis = switch (i) {
                                0 => .x,
                                1 => .y,
                                else => .z,
                            };
                        }
                    }
                }
                return best_axis;
            },
            .rect_2d => {
                const hp = intersectRayPlane(ray, target.position, math.Vec3.unit_z) orelse return .none;
                const rel = hp.sub(target.position);
                const hx = @max(0.25, @abs(target.scale.x) * 0.5);
                const hy = @max(0.25, @abs(target.scale.y) * 0.5);
                const edge_tol = @max(tol, 0.12);
                const near_x_edge = @abs(@abs(rel.x) - hx) <= edge_tol and @abs(rel.y) <= hy + edge_tol;
                const near_y_edge = @abs(@abs(rel.y) - hy) <= edge_tol and @abs(rel.x) <= hx + edge_tol;
                if (near_x_edge and near_y_edge) return .uniform;
                if (near_x_edge) return .x;
                if (near_y_edge) return .y;
                if (@abs(rel.x) <= hx and @abs(rel.y) <= hy) return .xy;
                return .none;
            },
            .select => return .none,
        }
    }

    pub fn beginDrag(
        self: *GizmoState,
        entity: ecs.Entity,
        axis: GizmoAxis,
        camera: render3d.Camera3D,
        viewport_rect: math.Rect,
        mouse_pos: math.Vec2,
        target: math.Transform3D,
        merge_key: u64,
    ) void {
        self.drag_entity = entity;
        self.active_axis = axis;
        self.drag_start_tx = target;
        self.drag_rotation_angle = 0.0;
        self.drag_merge_key = merge_key;
        const ray = screenToWorldRay(camera, viewport_rect, mouse_pos);
        const axes = self.axisBasis(target.rotation);
        switch (axis) {
            .x => {
                if (self.tool == .rect_2d) {
                    self.drag_start_plane_pt = intersectRayPlane(ray, target.position, math.Vec3.unit_z) orelse target.position;
                } else {
                    self.drag_start_axis_t = closestPointOnAxis(ray, target.position, axes[0]);
                }
            },
            .y => {
                if (self.tool == .rect_2d) {
                    self.drag_start_plane_pt = intersectRayPlane(ray, target.position, math.Vec3.unit_z) orelse target.position;
                } else {
                    self.drag_start_axis_t = closestPointOnAxis(ray, target.position, axes[1]);
                }
            },
            .z => self.drag_start_axis_t = closestPointOnAxis(ray, target.position, axes[2]),
            .xy => self.drag_start_plane_pt = intersectRayPlane(ray, target.position, axes[2]) orelse target.position,
            .xz => self.drag_start_plane_pt = intersectRayPlane(ray, target.position, axes[1]) orelse target.position,
            .yz => self.drag_start_plane_pt = intersectRayPlane(ray, target.position, axes[0]) orelse target.position,
            .screen, .uniform => {
                const n = if (self.tool == .rect_2d) math.Vec3.unit_z else camera.forward();
                self.drag_start_plane_pt = intersectRayPlane(ray, target.position, n) orelse target.position;
            },
            .none => {},
        }
        if (self.tool == .rotate) {
            const n = switch (axis) {
                .x => axes[0],
                .y => axes[1],
                .z => axes[2],
                else => camera.forward(),
            };
            self.drag_start_plane_pt = intersectRayPlane(ray, target.position, n) orelse target.position;
        }
    }

    pub fn updateDrag(
        self: *GizmoState,
        camera: render3d.Camera3D,
        viewport_rect: math.Rect,
        mouse_pos: math.Vec2,
        force_snap: bool,
    ) math.Transform3D {
        var out = self.drag_start_tx;
        if (self.active_axis == .none) return out;
        const ray = screenToWorldRay(camera, viewport_rect, mouse_pos);
        const axes = self.axisBasis(self.drag_start_tx.rotation);
        const use_snap = self.snap.enabled or force_snap;

        switch (self.tool) {
            .translate => {
                switch (self.active_axis) {
                    .x, .y, .z => {
                        const idx: usize = switch (self.active_axis) {
                            .x => 0,
                            .y => 1,
                            else => 2,
                        };
                        var delta = closestPointOnAxis(ray, self.drag_start_tx.position, axes[idx]) - self.drag_start_axis_t;
                        if (use_snap) delta = snapValue(delta, self.snap.grid_step);
                        out.position = self.drag_start_tx.position.add(axes[idx].scale(delta));
                    },
                    .xy, .xz, .yz, .screen => {
                        const n = switch (self.active_axis) {
                            .xy => axes[2],
                            .xz => axes[1],
                            .yz => axes[0],
                            else => camera.forward(),
                        };
                        if (intersectRayPlane(ray, self.drag_start_tx.position, n)) |hp| {
                            var d = hp.sub(self.drag_start_plane_pt);
                            if (use_snap) d = snapVec3(d, self.snap.grid_step);
                            out.position = self.drag_start_tx.position.add(d);
                        }
                    },
                    else => {},
                }
            },
            .rotate => {
                const n = switch (self.active_axis) {
                    .x => axes[0],
                    .y => axes[1],
                    .z => axes[2],
                    else => camera.forward(),
                };
                if (intersectRayPlane(ray, self.drag_start_tx.position, n)) |hp| {
                    var ang = rotationAngleBetween(self.drag_start_tx.position, n, self.drag_start_plane_pt, hp);
                    if (use_snap) ang = snapAngleRad(ang, self.snap.angle_deg);
                    self.drag_rotation_angle = ang;
                    const dq = math.Quat.fromAxisAngle(n, ang);
                    out.rotation = dq.mul(self.drag_start_tx.rotation).normalize();
                }
            },
            .scale => {
                switch (self.active_axis) {
                    .x, .y, .z => {
                        const idx: usize = switch (self.active_axis) {
                            .x => 0,
                            .y => 1,
                            else => 2,
                        };
                        var delta = closestPointOnAxis(ray, self.drag_start_tx.position, axes[idx]) - self.drag_start_axis_t;
                        if (use_snap) delta = snapValue(delta, self.snap.scale_step);
                        const factor = @max(0.01, 1.0 + delta);
                        switch (idx) {
                            0 => out.scale.x = self.drag_start_tx.scale.x * factor,
                            1 => out.scale.y = self.drag_start_tx.scale.y * factor,
                            else => out.scale.z = self.drag_start_tx.scale.z * factor,
                        }
                    },
                    .uniform => {
                        if (intersectRayPlane(ray, self.drag_start_tx.position, camera.forward())) |hp| {
                            var delta = hp.sub(self.drag_start_plane_pt).dot(camera.right());
                            if (use_snap) delta = snapValue(delta, self.snap.scale_step);
                            const factor = @max(0.01, 1.0 + delta);
                            out.scale = self.drag_start_tx.scale.scale(factor);
                        }
                    },
                    else => {},
                }
            },
            .rect_2d => {
                if (intersectRayPlane(ray, self.drag_start_tx.position, math.Vec3.unit_z)) |hp| {
                    var d = hp.sub(self.drag_start_plane_pt);
                    if (use_snap) d = snapVec3(d, self.snap.grid_step);
                    switch (self.active_axis) {
                        .xy => {
                            out.position = self.drag_start_tx.position.add(math.Vec3.init(d.x, d.y, 0.0));
                        },
                        .x => {
                            const sgn: f32 = if (self.drag_start_plane_pt.x >= self.drag_start_tx.position.x) 1.0 else -1.0;
                            var nx = @max(0.01, @abs(self.drag_start_tx.scale.x) + d.x * sgn);
                            if (use_snap) nx = @max(0.01, snapValue(nx, self.snap.scale_step));
                            out.scale.x = nx;
                        },
                        .y => {
                            const sgn: f32 = if (self.drag_start_plane_pt.y >= self.drag_start_tx.position.y) 1.0 else -1.0;
                            var ny = @max(0.01, @abs(self.drag_start_tx.scale.y) + d.y * sgn);
                            if (use_snap) ny = @max(0.01, snapValue(ny, self.snap.scale_step));
                            out.scale.y = ny;
                        },
                        .uniform => {
                            const sgn_x: f32 = if (self.drag_start_plane_pt.x >= self.drag_start_tx.position.x) 1.0 else -1.0;
                            const sgn_y: f32 = if (self.drag_start_plane_pt.y >= self.drag_start_tx.position.y) 1.0 else -1.0;
                            var nx = @max(0.01, @abs(self.drag_start_tx.scale.x) + d.x * sgn_x);
                            var ny = @max(0.01, @abs(self.drag_start_tx.scale.y) + d.y * sgn_y);
                            if (use_snap) {
                                nx = @max(0.01, snapValue(nx, self.snap.scale_step));
                                ny = @max(0.01, snapValue(ny, self.snap.scale_step));
                            }
                            out.scale.x = nx;
                            out.scale.y = ny;
                        },
                        else => {},
                    }
                }
            },
            .select => {},
        }
        return out;
    }

    pub fn endDrag(self: *GizmoState) void {
        self.drag_entity = .invalid;
        self.active_axis = .none;
        self.drag_rotation_angle = 0.0;
    }

    pub fn drawTransformGizmo(
        self: *const GizmoState,
        dd: *debug_draw.DebugDraw,
        camera: render3d.Camera3D,
        viewport_h: f32,
        target: math.Transform3D,
    ) void {
        if (self.tool == .select) return;
        const scale = computeHandleScale(camera, target.position, viewport_h, 85.0);
        const axes = self.axisBasis(target.rotation);
        const base_cols = [3]math.Color{
            math.Color.rgba(0.95, 0.25, 0.25, 1.0),
            math.Color.rgba(0.25, 0.90, 0.30, 1.0),
            math.Color.rgba(0.25, 0.50, 0.98, 1.0),
        };
        const hi_col = math.Color.rgba(1.0, 0.88, 0.20, 1.0);
        const hl = if (self.active_axis != .none) self.active_axis else self.hover_axis;

        switch (self.tool) {
            .translate, .scale => {
                inline for (0..3) |i| {
                    const axis_enum: GizmoAxis = switch (i) {
                        0 => .x,
                        1 => .y,
                        else => .z,
                    };
                    const col = if (hl == axis_enum) hi_col else base_cols[i];
                    const end = target.position.add(axes[i].scale(scale));
                    dd.line3D(target.position, end, col);
                    if (self.tool == .scale) {
                        dd.box3D(math.Aabb.fromCenterExtents(end, math.Vec3.splat(scale * 0.06)), col);
                    }
                }
            },
            .rotate => {
                const segs: u32 = 32;
                const r = scale * 0.85;
                inline for (0..3) |i| {
                    const axis_enum: GizmoAxis = switch (i) {
                        0 => .x,
                        1 => .y,
                        else => .z,
                    };
                    const col = if (hl == axis_enum) hi_col else base_cols[i];
                    const u = axes[(i + 1) % 3];
                    const v = axes[(i + 2) % 3];
                    var prev = target.position.add(u.scale(r));
                    for (1..segs + 1) |s| {
                        const a = (@as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(segs))) * std.math.tau;
                        const next = target.position.add(u.scale(@cos(a) * r)).add(v.scale(@sin(a) * r));
                        dd.line3D(prev, next, col);
                        prev = next;
                    }
                }
            },
            .rect_2d => {
                const hx = @max(0.25, @abs(target.scale.x) * 0.5);
                const hy = @max(0.25, @abs(target.scale.y) * 0.5);
                const p0 = target.position.add(math.Vec3.init(-hx, -hy, 0.0));
                const p1 = target.position.add(math.Vec3.init(hx, -hy, 0.0));
                const p2 = target.position.add(math.Vec3.init(hx, hy, 0.0));
                const p3 = target.position.add(math.Vec3.init(-hx, hy, 0.0));
                const edge_col = if (hl == .xy) hi_col else math.Color.rgba(0.32, 0.78, 1.0, 1.0);
                const x_col = if (hl == .x or hl == .uniform) hi_col else edge_col;
                const y_col = if (hl == .y or hl == .uniform) hi_col else edge_col;
                dd.line3D(p0, p1, y_col);
                dd.line3D(p1, p2, x_col);
                dd.line3D(p2, p3, y_col);
                dd.line3D(p3, p0, x_col);
                const hs = scale * 0.05;
                for ([_]math.Vec3{ p0, p1, p2, p3 }) |c| {
                    dd.box3D(math.Aabb.fromCenterExtents(c, math.Vec3.splat(hs)), if (hl == .uniform) hi_col else edge_col);
                }
            },
            .select => {},
        }
    }
};

/// Draws wireframe component gizmos (Lights, Colliders, Cameras, Audio spheres).
pub fn drawComponentGizmos(
    dd: *debug_draw.DebugDraw,
    world: *const ecs.World,
    selected: []const ecs.Entity,
) void {
    for (selected) |e| {
        if (!world.isAlive(e)) continue;
        var pos = math.Vec3.zero;
        var rot = math.Quat.identity;
        if (world.storeConst(scene.GlobalTransform3D)) |gs| {
            if (gs.getConst(e)) |gt| {
                pos = gt.world_pos;
                rot = gt.world_rot;
            } else if (world.storeConst(math.Transform3D)) |ts| {
                if (ts.getConst(e)) |t| {
                    pos = t.position;
                    rot = t.rotation;
                }
            }
        } else if (world.storeConst(math.Transform3D)) |ts| {
            if (ts.getConst(e)) |t| {
                pos = t.position;
                rot = t.rotation;
            }
        }

        if (world.storeConst(scene.LightComponent)) |ls| {
            if (ls.getConst(e)) |lc| {
                dd.sphere3D(pos, lc.range, 20, math.Color.rgba(1.0, 0.85, 0.3, 0.9));
            }
        }
        if (world.storeConst(scene.Collider3D)) |cs| {
            if (cs.getConst(e)) |col| {
                const green = math.Color.rgba(0.25, 0.95, 0.45, 0.95);
                switch (col.shape) {
                    .sphere => dd.sphere3D(pos, col.radius, 20, green),
                    .box => dd.box3D(math.Aabb.fromCenterExtents(pos, col.half_extents), green),
                    .capsule => dd.sphere3D(pos, @max(col.radius, col.half_height), 20, green),
                }
            }
        }
        if (world.storeConst(scene.AudioSourceComponent)) |as| {
            if (as.getConst(e)) |au| {
                dd.sphere3D(pos, au.min_distance, 16, math.Color.rgba(0.3, 0.8, 1.0, 0.9));
                dd.sphere3D(pos, au.max_distance, 16, math.Color.rgba(0.2, 0.5, 0.9, 0.6));
            }
        }
        if (world.storeConst(scene.CameraComponent)) |cams| {
            if (cams.getConst(e)) |cc| {
                const fwd = rot.rotateVec3(math.Vec3.init(0, 0, -1));
                const view = math.Mat4.lookAtRH(pos, pos.add(fwd), math.Vec3.up);
                const near_z = @max(cc.near, 0.01);
                const far_z = @max(near_z + 0.1, @min(cc.far, 12.0));
                const proj = math.Mat4.perspectiveRH_ZO(math.radians(cc.fov_deg), 16.0 / 9.0, near_z, far_z);
                dd.frustum3D(proj.mul(view), math.Color.rgba(0.9, 0.9, 1.0, 0.9));
            }
        }
    }
}

test "Gizmos ray-axis, ray-plane, rotation angle, scale invariance, rect_2d, uniform scale, and snapping math" {
    const cam: render3d.Camera3D = .{
        .position = math.Vec3.init(0, 2, 10),
        .target = math.Vec3.zero,
        .fov_y_degrees = 60.0,
    };

    // Screen-size invariance: twice the distance => twice the world handle size
    const s1 = computeHandleScale(cam, math.Vec3.init(0, 2, 5), 720.0, 80.0);
    const s2 = computeHandleScale(cam, math.Vec3.init(0, 2, 0), 720.0, 80.0);
    try std.testing.expectApproxEqAbs(s1 * 2.0, s2, 1e-4);

    // Ray-axis intersection along +X
    const ray: Ray = .{ .origin = math.Vec3.init(3.0, 0.0, 5.0), .dir = math.Vec3.init(0.0, 0.0, -1.0) };
    const sx = closestPointOnAxis(ray, math.Vec3.zero, math.Vec3.unit_x);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), sx, 1e-4);

    // Ray-plane intersection on XZ plane (y = 0)
    const ray_down: Ray = .{ .origin = math.Vec3.init(2.0, 5.0, -4.0), .dir = math.Vec3.init(0.0, -1.0, 0.0) };
    const hit = intersectRayPlane(ray_down, math.Vec3.zero, math.Vec3.unit_y).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), hit.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), hit.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -4.0), hit.z, 1e-4);

    // Rotation angle around +Y (90 deg from +X toward -Z)
    const ang = rotationAngleBetween(math.Vec3.zero, math.Vec3.unit_y, math.Vec3.unit_x, math.Vec3.init(0, 0, -1));
    try std.testing.expectApproxEqAbs(std.math.pi * 0.5, ang, 1e-4);

    // Snapping
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), snapValue(1.32, 0.5), 1e-5);
    try std.testing.expectApproxEqAbs(math.radians(30.0), snapAngleRad(math.radians(26.0), 15.0), 1e-4);

    // 2D Rect tool hit-test and drag
    const vp_rect = math.Rect.init(0, 0, 800, 600);
    const ortho_cam: render3d.Camera3D = .{
        .position = math.Vec3.init(0, 0, 10),
        .target = math.Vec3.zero,
        .projection = .orthographic,
        .ortho_half_height = 3.0,
    };
    var g: GizmoState = .{ .tool = .rect_2d };
    const tx: math.Transform3D = .{ .position = math.Vec3.zero, .scale = math.Vec3.init(2.0, 2.0, 1.0) };
    const center_axis = g.hitTestTransformGizmo(ortho_cam, vp_rect, math.Vec2.init(400, 300), tx);
    try std.testing.expectEqual(GizmoAxis.xy, center_axis);
    g.beginDrag(.{ .index = 0, .generation = 1 }, .xy, ortho_cam, vp_rect, math.Vec2.init(400, 300), tx, 1);
    const moved = g.updateDrag(ortho_cam, vp_rect, math.Vec2.init(500, 300), false);
    try std.testing.expect(moved.position.x > 0.5);
    g.endDrag();

    // Uniform scale with camera facing +X (world X is perpendicular to screen right!)
    const side_cam: render3d.Camera3D = .{
        .position = math.Vec3.init(-10, 0, 0),
        .target = math.Vec3.zero,
        .projection = .orthographic,
        .ortho_half_height = 5.0,
    };
    g.tool = .scale;
    g.beginDrag(.{ .index = 0, .generation = 1 }, .uniform, side_cam, vp_rect, math.Vec2.init(400, 300), .identity, 2);
    const scaled = g.updateDrag(side_cam, vp_rect, math.Vec2.init(520, 300), false);
    try std.testing.expect(scaled.scale.x > 1.2 and scaled.scale.y > 1.2 and scaled.scale.z > 1.2);
    g.endDrag();
}
