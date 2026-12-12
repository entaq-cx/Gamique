//! 2D Dynamic Point/Spot Lighting, Normal Mapping Uniforms, and 2D Ray/Shadow Casters.
//!
//! Provides:
//! - GPU uniform packing (`Lighting2DUniform`) for up to 16 point/spot lights and
//!   32 shadow-occluder line segments per frame, evaluated per pixel in `sprite2d.frag.hlsl`.
//! - CPU 2D segment raycasting (`raycast`), 360-degree visibility polygon construction
//!   (`computeVisibilityPolygon`), and extruded 2D shadow volume quads (`computeShadowVolumes`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");

pub const LightKind = enum(u32) {
    point = 0,
    spot = 1,
};

pub const Light2D = struct {
    kind: LightKind = .point,
    position: math.Vec2 = math.Vec2.zero,
    /// Height above the 2D XY plane for tangent-space normal-map lighting (`N·L`).
    height: f32 = 48.0,
    color: math.Color = math.Color.white,
    intensity: f32 = 1.0,
    radius: f32 = 250.0,
    /// Normalized direction for `.spot` lights.
    direction: math.Vec2 = math.Vec2.unit_x,
    inner_cone_rad: f32 = 0.35,
    outer_cone_rad: f32 = 0.65,
    casts_shadows: bool = true,
};

pub const ShadowSegment = struct {
    a: math.Vec2,
    b: math.Vec2,
};

pub const RayHit = struct {
    point: math.Vec2,
    normal: math.Vec2,
    distance: f32,
    segment_index: u32,
};

/// std140-aligned GPU uniform buffer matching `cbuffer Lighting2DUniform : register(b0, space3)`
/// in `shaders/src/sprite2d.frag.hlsl`.
pub const Lighting2DUniform = extern struct {
    pub const max_gpu_lights: usize = 16;
    pub const max_gpu_shadow_segments: usize = 32;

    ambient_and_enable: [4]f32 = .{ 0.14, 0.16, 0.22, 0.0 },
    counts_and_bias: [4]f32 = .{ 0.0, 0.0, 3.0, 0.25 },
    /// (x, y, z_height, inv_radius)
    light_pos_rad: [max_gpu_lights][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    /// (r, g, b, signed_intensity) — positive intensity casts shadows, negative skips shadows.
    light_col_int: [max_gpu_lights][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    /// (dir_x, dir_y, cos_inner, cos_outer) — point lights use cos_outer < -1.5.
    light_spot: [max_gpu_lights][4]f32 = @splat(.{ 1, 0, -2.0, -3.0 }),
    /// (ax, ay, bx, by)
    shadow_segs: [max_gpu_shadow_segments][4]f32 = @splat(.{ 0, 0, 0, 0 }),
};

comptime {
    std.debug.assert(@sizeOf(Lighting2DUniform) == (2 + 16 * 3 + 32) * 16);
}

pub const Lighting2D = struct {
    enabled: bool = false,
    ambient_color: math.Color = math.Color.rgba(0.14, 0.16, 0.22, 1.0),
    penumbra_px: f32 = 3.0,
    specular_strength: f32 = 0.25,
    lights: std.ArrayList(Light2D) = .empty,
    shadow_segments: std.ArrayList(ShadowSegment) = .empty,

    pub fn deinit(self: *Lighting2D, gpa: Allocator) void {
        self.lights.deinit(gpa);
        self.shadow_segments.deinit(gpa);
    }

    pub fn beginFrame(self: *Lighting2D) void {
        self.lights.clearRetainingCapacity();
        self.shadow_segments.clearRetainingCapacity();
    }

    pub fn addLight(self: *Lighting2D, gpa: Allocator, light: Light2D) !void {
        try self.lights.append(gpa, light);
    }

    pub fn addShadowSegment(self: *Lighting2D, gpa: Allocator, a: math.Vec2, b: math.Vec2) !void {
        try self.shadow_segments.append(gpa, .{ .a = a, .b = b });
    }

    pub fn addShadowBox(self: *Lighting2D, gpa: Allocator, rect: math.Rect) !void {
        const tl = math.Vec2.init(rect.x, rect.y);
        const tr = math.Vec2.init(rect.x + rect.w, rect.y);
        const br = math.Vec2.init(rect.x + rect.w, rect.y + rect.h);
        const bl = math.Vec2.init(rect.x, rect.y + rect.h);
        try self.addShadowSegment(gpa, tl, tr);
        try self.addShadowSegment(gpa, tr, br);
        try self.addShadowSegment(gpa, br, bl);
        try self.addShadowSegment(gpa, bl, tl);
    }

    pub fn addShadowPolygon(self: *Lighting2D, gpa: Allocator, pts: []const math.Vec2) !void {
        if (pts.len < 2) return;
        for (0..pts.len) |i| {
            const next = (i + 1) % pts.len;
            try self.addShadowSegment(gpa, pts[i], pts[next]);
        }
    }

    pub fn buildUniform(self: *const Lighting2D, view_bounds: ?math.Rect) Lighting2DUniform {
        var u: Lighting2DUniform = .{
            .ambient_and_enable = .{
                self.ambient_color.r,
                self.ambient_color.g,
                self.ambient_color.b,
                if (self.enabled) 1.0 else 0.0,
            },
            .counts_and_bias = .{
                0.0,
                0.0,
                self.penumbra_px,
                self.specular_strength,
            },
        };
        if (!self.enabled) return u;

        const ref_center: math.Vec2 = if (view_bounds) |vb|
            math.Vec2.init(vb.x + vb.w * 0.5, vb.y + vb.h * 0.5)
        else
            math.Vec2.zero;

        // 1. Select up to `max_gpu_lights` visible lights, prioritizing closest lights to
        //    the view center when more than 16 lights are visible (preserving insertion
        //    order when <= 16 lights fit).
        const SelectedLight = struct {
            index: usize,
            dist_sq: f32,
        };
        var selected_lights: [Lighting2DUniform.max_gpu_lights]SelectedLight = undefined;
        var selected_light_count: usize = 0;

        for (self.lights.items, 0..) |light, idx| {
            if (light.radius <= 0.001 or light.intensity <= 0.0) continue;

            if (view_bounds) |vb| {
                const light_rect: math.Rect = .{
                    .x = light.position.x - light.radius,
                    .y = light.position.y - light.radius,
                    .w = light.radius * 2.0,
                    .h = light.radius * 2.0,
                };
                if (!vb.intersects(light_rect)) continue;
            }

            const dist_sq = light.position.sub(ref_center).lengthSq();
            if (selected_light_count < Lighting2DUniform.max_gpu_lights) {
                selected_lights[selected_light_count] = .{ .index = idx, .dist_sq = dist_sq };
                selected_light_count += 1;
            } else {
                var worst_slot: usize = 0;
                for (1..Lighting2DUniform.max_gpu_lights) |slot| {
                    if (selected_lights[slot].dist_sq > selected_lights[worst_slot].dist_sq) {
                        worst_slot = slot;
                    }
                }
                if (dist_sq < selected_lights[worst_slot].dist_sq) {
                    selected_lights[worst_slot] = .{ .index = idx, .dist_sq = dist_sq };
                }
            }
        }

        const ShadowLightInfo = struct {
            pos: math.Vec2,
            radius: f32,
            radius_sq: f32,
        };
        var shadow_lights: [Lighting2DUniform.max_gpu_lights]ShadowLightInfo = undefined;
        var shadow_light_count: usize = 0;

        for (selected_lights[0..selected_light_count], 0..) |sel, packed_idx| {
            const light = self.lights.items[sel.index];
            const signed_intensity = if (light.casts_shadows) @abs(light.intensity) else -@abs(light.intensity);
            u.light_pos_rad[packed_idx] = .{
                light.position.x,
                light.position.y,
                light.height,
                1.0 / light.radius,
            };
            u.light_col_int[packed_idx] = .{
                light.color.r,
                light.color.g,
                light.color.b,
                signed_intensity,
            };

            if (light.kind == .spot) {
                const dir = light.direction.normalize();
                const inner = @min(light.inner_cone_rad, light.outer_cone_rad);
                const outer = @max(light.inner_cone_rad, light.outer_cone_rad);
                u.light_spot[packed_idx] = .{
                    dir.x,
                    dir.y,
                    @cos(inner),
                    @cos(outer),
                };
            } else {
                u.light_spot[packed_idx] = .{ 1.0, 0.0, -2.0, -3.0 };
            }

            if (light.casts_shadows) {
                shadow_lights[shadow_light_count] = .{
                    .pos = light.position,
                    .radius = light.radius,
                    .radius_sq = light.radius * light.radius,
                };
                shadow_light_count += 1;
            }
        }

        // 2. Select up to `max_gpu_shadow_segments` shadow segments using actual active light
        //    radii (no hardcoded pad) and prioritizing segments closest to active shadow-casting
        //    lights (or the view center when no shadow-casting lights are present).
        const SelectedSeg = struct {
            index: usize,
            dist_sq: f32,
        };
        var selected_segs: [Lighting2DUniform.max_gpu_shadow_segments]SelectedSeg = undefined;
        var selected_seg_count: usize = 0;

        for (self.shadow_segments.items, 0..) |seg, idx| {
            var eligible = false;
            var best_dist_sq: f32 = std.math.inf(f32);

            if (shadow_light_count > 0) {
                for (shadow_lights[0..shadow_light_count]) |sl| {
                    const d_sq = pointToSegmentDistSq(sl.pos, seg);
                    if (d_sq > sl.radius_sq) continue;
                    if (view_bounds) |vb| {
                        const expanded_vb: math.Rect = .{
                            .x = vb.x - sl.radius,
                            .y = vb.y - sl.radius,
                            .w = vb.w + sl.radius * 2.0,
                            .h = vb.h + sl.radius * 2.0,
                        };
                        if (!segmentAabbIntersectsRect(seg, expanded_vb)) continue;
                    }
                    eligible = true;
                    if (d_sq < best_dist_sq) best_dist_sq = d_sq;
                }
            } else {
                if (view_bounds) |vb| {
                    eligible = segmentAabbIntersectsRect(seg, vb);
                } else {
                    eligible = true;
                }
                if (eligible) {
                    best_dist_sq = pointToSegmentDistSq(ref_center, seg);
                }
            }

            if (!eligible) continue;

            if (selected_seg_count < Lighting2DUniform.max_gpu_shadow_segments) {
                selected_segs[selected_seg_count] = .{ .index = idx, .dist_sq = best_dist_sq };
                selected_seg_count += 1;
            } else {
                var worst_slot: usize = 0;
                for (1..Lighting2DUniform.max_gpu_shadow_segments) |slot| {
                    if (selected_segs[slot].dist_sq > selected_segs[worst_slot].dist_sq) {
                        worst_slot = slot;
                    }
                }
                if (best_dist_sq < selected_segs[worst_slot].dist_sq) {
                    selected_segs[worst_slot] = .{ .index = idx, .dist_sq = best_dist_sq };
                }
            }
        }

        for (selected_segs[0..selected_seg_count], 0..) |sel, packed_idx| {
            const seg = self.shadow_segments.items[sel.index];
            u.shadow_segs[packed_idx] = .{ seg.a.x, seg.a.y, seg.b.x, seg.b.y };
        }

        u.counts_and_bias[0] = @floatFromInt(selected_light_count);
        u.counts_and_bias[1] = @floatFromInt(selected_seg_count);
        return u;
    }
};

fn pointToSegmentDistSq(p: math.Vec2, seg: ShadowSegment) f32 {
    const ab = seg.b.sub(seg.a);
    const len_sq = ab.lengthSq();
    if (len_sq <= 1e-12) return p.sub(seg.a).lengthSq();
    const t = std.math.clamp(p.sub(seg.a).dot(ab) / len_sq, 0.0, 1.0);
    const closest = seg.a.add(ab.scale(t));
    return p.sub(closest).lengthSq();
}

fn segmentAabbIntersectsRect(seg: ShadowSegment, rect: math.Rect) bool {
    const seg_min_x = @min(seg.a.x, seg.b.x);
    const seg_max_x = @max(seg.a.x, seg.b.x);
    const seg_min_y = @min(seg.a.y, seg.b.y);
    const seg_max_y = @max(seg.a.y, seg.b.y);
    const r_min_x = @min(rect.x, rect.x + rect.w);
    const r_max_x = @max(rect.x, rect.x + rect.w);
    const r_min_y = @min(rect.y, rect.y + rect.h);
    const r_max_y = @max(rect.y, rect.y + rect.h);
    return seg_min_x <= r_max_x and seg_max_x >= r_min_x and
        seg_min_y <= r_max_y and seg_max_y >= r_min_y;
}

/// Casts a 2D ray from `origin` along `dir` (need not be unit length) up to `max_dist`.
pub fn raycast(
    origin: math.Vec2,
    dir: math.Vec2,
    max_dist: f32,
    segments: []const ShadowSegment,
) ?RayHit {
    const dx_raw: f64 = dir.x;
    const dy_raw: f64 = dir.y;
    const dir_len = @sqrt(dx_raw * dx_raw + dy_raw * dy_raw);
    if (dir_len <= 1e-8 or max_dist < 0.0) return null;
    const rdx = dx_raw / dir_len;
    const rdy = dy_raw / dir_len;
    const ox: f64 = origin.x;
    const oy: f64 = origin.y;

    var best_t: f64 = max_dist;
    var best_hit: ?RayHit = null;

    // Fixed tiny world-space endpoint seam epsilon (1e-6 world units) converted per-segment
    // into parametric space so long merged walls never overhang their endpoints and block
    // corner-grazing visibility rays.
    const world_endpoint_eps: f64 = 1e-6;

    for (segments, 0..) |seg, idx| {
        const sx: f64 = @as(f64, seg.b.x) - @as(f64, seg.a.x);
        const sy: f64 = @as(f64, seg.b.y) - @as(f64, seg.a.y);
        const seg_len_sq = sx * sx + sy * sy;
        if (seg_len_sq <= 1e-14) continue;

        const denom = rdx * sy - rdy * sx;
        if (@abs(denom) <= 1e-12) continue;

        const qpx: f64 = @as(f64, seg.a.x) - ox;
        const qpy: f64 = @as(f64, seg.a.y) - oy;
        const t = (qpx * sy - qpy * sx) / denom;
        if (t < 0.0 or t > best_t) continue;

        const u = (qpx * rdy - qpy * rdx) / denom;
        const seg_len = @sqrt(seg_len_sq);
        const u_eps = world_endpoint_eps / @max(seg_len, 1.0);
        if (u < -u_eps or u > 1.0 + u_eps) continue;

        best_t = t;
        var nx = -sy / seg_len;
        var ny = sx / seg_len;
        if (nx * rdx + ny * rdy > 0.0) {
            nx = -nx;
            ny = -ny;
        }
        best_hit = .{
            .point = .{
                .x = @floatCast(ox + rdx * t),
                .y = @floatCast(oy + rdy * t),
            },
            .normal = .{
                .x = @floatCast(nx),
                .y = @floatCast(ny),
            },
            .distance = @floatCast(t),
            .segment_index = @intCast(idx),
        };
    }

    return best_hit;
}

const RaySample = struct {
    angle: f32,
    point: math.Vec2,
};

fn appendCornerRays(gpa: Allocator, angles: *std.ArrayList(f32), origin: math.Vec2, pt: math.Vec2, eps: f32) !void {
    const delta = pt.sub(origin);
    if (delta.lengthSq() <= 1e-12) return;
    const ang = std.math.atan2(delta.y, delta.x);
    try angles.append(gpa, ang - eps);
    try angles.append(gpa, ang);
    try angles.append(gpa, ang + eps);
}

/// Computes a 2D visibility polygon fan (perimeter vertices sorted CCW by angle) around `origin`.
pub fn computeVisibilityPolygon(
    gpa: Allocator,
    origin: math.Vec2,
    radius: f32,
    segments: []const ShadowSegment,
    out_verts: *std.ArrayList(math.Vec2),
) !void {
    out_verts.clearRetainingCapacity();
    if (radius <= 0.001) return;

    const r_sq = radius * radius;
    const r_f64: f64 = radius;
    const r_sq_f64: f64 = r_f64 * r_f64;

    // Filter to segments that actually intersect or lie within the light circle,
    // including long walls whose endpoints lie outside `radius`.
    var active_segs: std.ArrayList(ShadowSegment) = .empty;
    defer active_segs.deinit(gpa);
    for (segments) |seg| {
        if (pointToSegmentDistSq(origin, seg) <= r_sq) {
            try active_segs.append(gpa, seg);
        }
    }

    var angles: std.ArrayList(f32) = .empty;
    defer angles.deinit(gpa);

    const circle_samples: usize = 32;
    try angles.ensureTotalCapacity(gpa, circle_samples + active_segs.items.len * 12);
    for (0..circle_samples) |i| {
        const fi: f32 = @floatFromInt(i);
        const ang = -std.math.pi + (fi / @as(f32, @floatFromInt(circle_samples))) * std.math.tau;
        angles.appendAssumeCapacity(ang);
    }

    const eps: f32 = 1e-4;
    for (active_segs.items) |seg| {
        // Emit rays toward any segment endpoints inside/on the light circle.
        const pts = [_]math.Vec2{ seg.a, seg.b };
        for (pts) |pt| {
            if (pt.sub(origin).lengthSq() <= r_sq) {
                try appendCornerRays(gpa, &angles, origin, pt, eps);
            }
        }

        // Also emit rays toward exact segment-circle boundary intersections so long walls
        // crossing through the light circle (with endpoints far outside) clip cleanly.
        const dx: f64 = @as(f64, seg.b.x) - @as(f64, seg.a.x);
        const dy: f64 = @as(f64, seg.b.y) - @as(f64, seg.a.y);
        const fx: f64 = @as(f64, seg.a.x) - @as(f64, origin.x);
        const fy: f64 = @as(f64, seg.a.y) - @as(f64, origin.y);
        const a_coeff = dx * dx + dy * dy;
        if (a_coeff > 1e-12) {
            const half_b = fx * dx + fy * dy;
            const c_coeff = fx * fx + fy * fy - r_sq_f64;
            const disc = half_b * half_b - a_coeff * c_coeff;
            if (disc >= 0.0) {
                const sqrt_disc = @sqrt(disc);
                const roots = [2]f64{
                    (-half_b - sqrt_disc) / a_coeff,
                    (-half_b + sqrt_disc) / a_coeff,
                };
                for (roots) |u| {
                    if (u >= 0.0 and u <= 1.0) {
                        const hit_pt = math.Vec2.init(
                            @floatCast(@as(f64, seg.a.x) + dx * u),
                            @floatCast(@as(f64, seg.a.y) + dy * u),
                        );
                        try appendCornerRays(gpa, &angles, origin, hit_pt, eps);
                    }
                }
            }
        }
    }

    var samples: std.ArrayList(RaySample) = .empty;
    defer samples.deinit(gpa);
    try samples.ensureTotalCapacity(gpa, angles.items.len);

    for (angles.items) |ang| {
        const norm_ang = std.math.atan2(@sin(ang), @cos(ang));
        const dir = math.Vec2.init(@cos(norm_ang), @sin(norm_ang));
        const hit_pt = if (raycast(origin, dir, radius, active_segs.items)) |hit|
            hit.point
        else
            origin.add(dir.scale(radius));
        samples.appendAssumeCapacity(.{ .angle = norm_ang, .point = hit_pt });
    }

    std.mem.sort(RaySample, samples.items, {}, struct {
        fn lessThan(_: void, a: RaySample, b: RaySample) bool {
            return a.angle < b.angle;
        }
    }.lessThan);

    try out_verts.ensureTotalCapacity(gpa, samples.items.len);
    for (samples.items) |s| {
        out_verts.appendAssumeCapacity(s.point);
    }
}

/// Computes extruded 2D shadow quads `[a, b, b_extruded, a_extruded]` for back-facing
/// occluder segments within `radius` of `light_pos`.
///
/// Assumes CCW exterior occluder winding (as produced by `Lighting2D.addShadowBox` and
/// `Tilemap.extractShadowOccluders`), where the right-hand normal `(b.y - a.y, -(b.x - a.x))`
/// points outward toward open air.
pub fn computeShadowVolumes(
    gpa: Allocator,
    light_pos: math.Vec2,
    radius: f32,
    segments: []const ShadowSegment,
    out_quads: *std.ArrayList([4]math.Vec2),
) !void {
    out_quads.clearRetainingCapacity();
    if (radius <= 0.001) return;

    const r_sq = radius * radius;
    for (segments) |seg| {
        if (pointToSegmentDistSq(light_pos, seg) > r_sq) continue;

        const edge = seg.b.sub(seg.a);
        if (edge.lengthSq() <= 1e-12) continue;

        // Right-hand outward normal for CCW boundary segments: (edge.y, -edge.x).
        // Front-facing segments (facing the light) have dot(out_normal, light - a) > 0;
        // only strictly back-facing segments (< 0) are extruded into shadow volumes.
        const out_normal = math.Vec2.init(edge.y, -edge.x);
        if (out_normal.dot(light_pos.sub(seg.a)) >= 0.0) continue;

        const da = seg.a.sub(light_pos).normalize();
        const db = seg.b.sub(light_pos).normalize();
        const a_ext = seg.a.add(da.scale(radius));
        const b_ext = seg.b.add(db.scale(radius));
        try out_quads.append(gpa, .{ seg.a, seg.b, b_ext, a_ext });
    }
}

test "raycast hits closest segment with accurate distance and opposing normal" {
    const segs = [_]ShadowSegment{
        .{ .a = math.Vec2.init(50.0, -20.0), .b = math.Vec2.init(50.0, 20.0) },
        .{ .a = math.Vec2.init(100.0, -40.0), .b = math.Vec2.init(100.0, 40.0) },
    };

    const hit = raycast(math.Vec2.zero, math.Vec2.unit_x, 200.0, &segs).?;
    try std.testing.expectEqual(@as(u32, 0), hit.segment_index);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), hit.distance, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), hit.point.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), hit.normal.x, 1e-4);

    // Parallel ray misses vertical segments
    try std.testing.expect(raycast(math.Vec2.zero, math.Vec2.unit_y, 200.0, &segs) == null);
    // Opposite ray misses
    try std.testing.expect(raycast(math.Vec2.zero, math.Vec2.init(-1, 0), 200.0, &segs) == null);
}

test "computeVisibilityPolygon blocks rays behind an occluder box" {
    var lighting: Lighting2D = .{ .enabled = true };
    defer lighting.deinit(std.testing.allocator);

    try lighting.addShadowBox(std.testing.allocator, math.Rect.init(40.0, -20.0, 20.0, 40.0));

    var poly: std.ArrayList(math.Vec2) = .empty;
    defer poly.deinit(std.testing.allocator);

    try computeVisibilityPolygon(std.testing.allocator, math.Vec2.zero, 200.0, lighting.shadow_segments.items, &poly);
    try std.testing.expect(poly.items.len >= 32);

    // Any ray pointing directly right (through box at x=40) must be clamped <= 40.1
    var saw_occluded = false;
    var saw_open = false;
    for (poly.items) |pt| {
        if (pt.x > 35.0 and @abs(pt.y) < 10.0) {
            try std.testing.expect(pt.x <= 40.5);
            saw_occluded = true;
        }
        if (pt.x < -190.0) {
            saw_open = true;
        }
    }
    try std.testing.expect(saw_occluded);
    try std.testing.expect(saw_open);
}

test "Lighting2D buildUniform packs point and spot lights and culls out-of-view lights" {
    var lighting: Lighting2D = .{ .enabled = true };
    defer lighting.deinit(std.testing.allocator);

    try lighting.addLight(std.testing.allocator, .{
        .kind = .point,
        .position = math.Vec2.init(100, 100),
        .color = math.Color.amber,
        .intensity = 1.5,
        .radius = 120.0,
        .casts_shadows = true,
    });
    try lighting.addLight(std.testing.allocator, .{
        .kind = .spot,
        .position = math.Vec2.init(150, 100),
        .direction = math.Vec2.init(0, -1),
        .intensity = 2.0,
        .radius = 100.0,
        .casts_shadows = false,
    });
    try lighting.addLight(std.testing.allocator, .{
        .kind = .point,
        .position = math.Vec2.init(5000, 5000),
        .radius = 50.0,
    });

    const u = lighting.buildUniform(math.Rect.init(0, 0, 400, 400));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), u.ambient_and_enable[3], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), u.counts_and_bias[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), u.light_col_int[0][3], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), u.light_col_int[1][3], 1e-5);
    try std.testing.expect(u.light_spot[0][3] < -1.5);
    try std.testing.expect(u.light_spot[1][3] > -1.1);
}

test "computeVisibilityPolygon passes past long wall corners and handles walls crossing circle with far endpoints" {
    // 1. Long merged wall (length 5000) ending at corner (0, 50), 50 units from origin.
    //    Old u in [-1e-4, 1+1e-4] extended the wall by 0.5 units past x=0, blocking the ang-1e-4 ray!
    const long_corner_wall = [_]ShadowSegment{
        .{ .a = math.Vec2.init(-5000.0, 50.0), .b = math.Vec2.init(0.0, 50.0) },
    };
    var poly: std.ArrayList(math.Vec2) = .empty;
    defer poly.deinit(std.testing.allocator);

    try computeVisibilityPolygon(std.testing.allocator, math.Vec2.zero, 500.0, &long_corner_wall, &poly);

    // Must contain a corner hit near (0, 50) AND an immediately adjacent grazing ray past x=0 reaching radius ~500!
    var saw_corner_hit = false;
    var saw_past_corner_far = false;
    for (poly.items) |pt| {
        if (@abs(pt.x) < 1.0 and @abs(pt.y - 50.0) < 1.0) {
            saw_corner_hit = true;
        }
        if (pt.x > 0.0 and pt.x < 2.0 and pt.y > 495.0) {
            saw_past_corner_far = true;
        }
    }
    try std.testing.expect(saw_corner_hit);
    try std.testing.expect(saw_past_corner_far);

    // 2. Long wall with BOTH endpoints far outside 1.5*radius (x = -1000..+1000, y = 40) crossing radius = 100.
    //    Circle intersections sit at (+/-sqrt(100^2 - 40^2), 40) = (+/-91.6515, 40).
    const crossing_wall = [_]ShadowSegment{
        .{ .a = math.Vec2.init(-1000.0, 40.0), .b = math.Vec2.init(1000.0, 40.0) },
    };
    try computeVisibilityPolygon(std.testing.allocator, math.Vec2.zero, 100.0, &crossing_wall, &poly);

    const expected_ix = @sqrt(@as(f32, 100.0 * 100.0 - 40.0 * 40.0));
    var saw_left_clip = false;
    var saw_right_clip = false;
    for (poly.items) |pt| {
        // No visibility vertex should penetrate beyond y = 40.5 behind the wall.
        try std.testing.expect(pt.y <= 40.5);
        if (@abs(pt.x + expected_ix) < 0.25 and @abs(pt.y - 40.0) < 0.25) saw_left_clip = true;
        if (@abs(pt.x - expected_ix) < 0.25 and @abs(pt.y - 40.0) < 0.25) saw_right_clip = true;
    }
    try std.testing.expect(saw_left_clip);
    try std.testing.expect(saw_right_clip);
}

test "computeShadowVolumes extrudes only back-facing segments and keeps long walls passing near light" {
    var lighting: Lighting2D = .{ .enabled = true };
    defer lighting.deinit(std.testing.allocator);

    // CCW box at x=[40, 60], y=[-20, 20] relative to light at (0, 0):
    // 1 front-facing edge (left face x=40) must be skipped; 3 back-facing edges must be extruded.
    try lighting.addShadowBox(std.testing.allocator, math.Rect.init(40.0, -20.0, 20.0, 40.0));

    var quads: std.ArrayList([4]math.Vec2) = .empty;
    defer quads.deinit(std.testing.allocator);

    try computeShadowVolumes(std.testing.allocator, math.Vec2.zero, 200.0, lighting.shadow_segments.items, &quads);
    try std.testing.expectEqual(@as(usize, 3), quads.items.len);

    // None of the extruded quads should be the front-facing left edge (x=40, y=20 -> x=40, y=-20).
    for (quads.items) |q| {
        const is_front_left = @abs(q[0].x - 40.0) < 1e-4 and @abs(q[1].x - 40.0) < 1e-4;
        try std.testing.expect(!is_front_left);
    }

    // Long back-facing wall whose midpoint is far away (> 200*1.5) yet passes 30 units from light:
    // Segment from (-1000, 30) to (1000, 30): edge=(+2000, 0), out_normal=(0, -2000) faces light at (0,0) (front-facing).
    // Reverse: (1000, 30) -> (-1000, 30): edge=(-2000, 0), out_normal=(0, +2000) faces away from light (back-facing!).
    // Shift segment asymmetrically so midpoint is at (400, 30) (dist 401 > 1.5*100) while segment passes (0, 30) (dist 30 <= 100).
    const long_walls = [_]ShadowSegment{
        .{ .a = math.Vec2.init(900.0, 30.0), .b = math.Vec2.init(-100.0, 30.0) }, // back-facing, closest dist = 30
        .{ .a = math.Vec2.init(-100.0, 30.0), .b = math.Vec2.init(900.0, 30.0) }, // front-facing, skipped
    };
    try computeShadowVolumes(std.testing.allocator, math.Vec2.zero, 100.0, &long_walls, &quads);
    try std.testing.expectEqual(@as(usize, 1), quads.items.len);
}

test "Lighting2D buildUniform respects large light radii and prioritizes nearest lights and shadow segments" {
    var lighting: Lighting2D = .{ .enabled = true };
    defer lighting.deinit(std.testing.allocator);

    // 1. Large light (radius = 1000) at (1450, 200) shines into view_bounds [0..1000, 0..400].
    //    Wall at x = 1350 sits 350 units outside view_bounds (would be dropped by old hardcoded pad=300!).
    try lighting.addLight(std.testing.allocator, .{
        .position = math.Vec2.init(1450.0, 200.0),
        .radius = 1000.0,
        .intensity = 1.0,
        .casts_shadows = true,
    });
    try lighting.addShadowSegment(std.testing.allocator, math.Vec2.init(1350.0, 100.0), math.Vec2.init(1350.0, 300.0));
    const u_big = lighting.buildUniform(math.Rect.init(0.0, 0.0, 1000.0, 400.0));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), u_big.counts_and_bias[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), u_big.counts_and_bias[1], 1e-5);

    // 2. >16 visible lights: far lights added first, closest lights added last -> closest 16 must win!
    lighting.beginFrame();
    const vb = math.Rect.init(-500.0, -500.0, 1000.0, 1000.0); // center (0, 0)
    // Add 20 far lights at distance ~450 first
    for (0..20) |i| {
        const fi: f32 = @floatFromInt(i);
        try lighting.addLight(std.testing.allocator, .{
            .position = math.Vec2.init(450.0, -100.0 + fi * 10.0),
            .radius = 200.0,
            .intensity = 1.0,
        });
    }
    // Add 4 very close lights near (0, 0) AFTER the 20 far lights
    for (0..4) |i| {
        const fi: f32 = @floatFromInt(i);
        try lighting.addLight(std.testing.allocator, .{
            .position = math.Vec2.init(5.0 + fi, 0.0),
            .radius = 300.0,
            .intensity = 9.0,
        });
    }

    // Add 40 shadow segments: 35 far from center (~250 away), then 5 right next to center (~15 away)
    for (0..35) |i| {
        const fi: f32 = @floatFromInt(i);
        try lighting.addShadowSegment(
            std.testing.allocator,
            math.Vec2.init(250.0, -100.0 + fi * 5.0),
            math.Vec2.init(250.0, -96.0 + fi * 5.0),
        );
    }
    for (0..5) |i| {
        const fi: f32 = @floatFromInt(i);
        try lighting.addShadowSegment(
            std.testing.allocator,
            math.Vec2.init(15.0 + fi, -5.0),
            math.Vec2.init(15.0 + fi, 5.0),
        );
    }

    const u_prio = lighting.buildUniform(vb);
    try std.testing.expectEqual(@as(f32, 16.0), u_prio.counts_and_bias[0]);
    try std.testing.expectEqual(@as(f32, 32.0), u_prio.counts_and_bias[1]);

    // All 4 close lights (intensity == 9.0) must be present in the packed 16 lights.
    var close_lights_found: usize = 0;
    for (0..16) |i| {
        if (@abs(u_prio.light_col_int[i][3] - 9.0) < 1e-4) close_lights_found += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), close_lights_found);

    // All 5 close segments (x in [15, 19]) must be present in the packed 32 shadow segments.
    var close_segs_found: usize = 0;
    for (0..32) |i| {
        if (u_prio.shadow_segs[i][0] >= 14.5 and u_prio.shadow_segs[i][0] <= 19.5) close_segs_found += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), close_segs_found);
}
