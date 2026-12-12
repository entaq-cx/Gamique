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

        var packed_lights: usize = 0;
        for (self.lights.items) |light| {
            if (packed_lights >= Lighting2DUniform.max_gpu_lights) break;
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

            const signed_intensity = if (light.casts_shadows) @abs(light.intensity) else -@abs(light.intensity);
            u.light_pos_rad[packed_lights] = .{
                light.position.x,
                light.position.y,
                light.height,
                1.0 / light.radius,
            };
            u.light_col_int[packed_lights] = .{
                light.color.r,
                light.color.g,
                light.color.b,
                signed_intensity,
            };

            if (light.kind == .spot) {
                const dir = light.direction.normalize();
                const inner = @min(light.inner_cone_rad, light.outer_cone_rad);
                const outer = @max(light.inner_cone_rad, light.outer_cone_rad);
                u.light_spot[packed_lights] = .{
                    dir.x,
                    dir.y,
                    @cos(inner),
                    @cos(outer),
                };
            } else {
                u.light_spot[packed_lights] = .{ 1.0, 0.0, -2.0, -3.0 };
            }
            packed_lights += 1;
        }

        var packed_segs: usize = 0;
        for (self.shadow_segments.items) |seg| {
            if (packed_segs >= Lighting2DUniform.max_gpu_shadow_segments) break;
            if (view_bounds) |vb| {
                const min_x = @min(seg.a.x, seg.b.x);
                const min_y = @min(seg.a.y, seg.b.y);
                const max_x = @max(seg.a.x, seg.b.x);
                const max_y = @max(seg.a.y, seg.b.y);
                const pad: f32 = 300.0;
                const seg_rect: math.Rect = .{
                    .x = min_x - pad,
                    .y = min_y - pad,
                    .w = (max_x - min_x) + pad * 2.0,
                    .h = (max_y - min_y) + pad * 2.0,
                };
                if (!vb.intersects(seg_rect)) continue;
            }
            u.shadow_segs[packed_segs] = .{ seg.a.x, seg.a.y, seg.b.x, seg.b.y };
            packed_segs += 1;
        }

        u.counts_and_bias[0] = @floatFromInt(packed_lights);
        u.counts_and_bias[1] = @floatFromInt(packed_segs);
        return u;
    }
};

/// Casts a 2D ray from `origin` along `dir` (need not be unit length) up to `max_dist`.
pub fn raycast(
    origin: math.Vec2,
    dir: math.Vec2,
    max_dist: f32,
    segments: []const ShadowSegment,
) ?RayHit {
    const unit_dir = dir.normalize();
    if (unit_dir.lengthSq() <= 1e-8) return null;

    var best_t: f32 = max_dist;
    var best_hit: ?RayHit = null;

    for (segments, 0..) |seg, idx| {
        const s = seg.b.sub(seg.a);
        const denom = unit_dir.cross(s);
        if (@abs(denom) <= 1e-7) continue;

        const q_minus_p = seg.a.sub(origin);
        const t = q_minus_p.cross(s) / denom;
        if (t < 0.0 or t > best_t) continue;

        const u = q_minus_p.cross(unit_dir) / denom;
        if (u < -1e-4 or u > 1.0 + 1e-4) continue;

        best_t = t;
        var n = s.perp().normalize();
        if (n.dot(unit_dir) > 0.0) {
            n = n.scale(-1.0);
        }
        best_hit = .{
            .point = origin.add(unit_dir.scale(t)),
            .normal = n,
            .distance = t,
            .segment_index = @intCast(idx),
        };
    }

    return best_hit;
}

const RaySample = struct {
    angle: f32,
    point: math.Vec2,
};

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

    var angles: std.ArrayList(f32) = .empty;
    defer angles.deinit(gpa);

    const circle_samples: usize = 32;
    try angles.ensureTotalCapacity(gpa, circle_samples + segments.len * 6);
    for (0..circle_samples) |i| {
        const fi: f32 = @floatFromInt(i);
        const ang = -std.math.pi + (fi / @as(f32, @floatFromInt(circle_samples))) * std.math.tau;
        angles.appendAssumeCapacity(ang);
    }

    const r_sq = (radius * 1.5) * (radius * 1.5);
    const eps: f32 = 1e-4;
    for (segments) |seg| {
        const pts = [_]math.Vec2{ seg.a, seg.b };
        for (pts) |pt| {
            const delta = pt.sub(origin);
            if (delta.lengthSq() > r_sq) continue;
            const ang = std.math.atan2(delta.y, delta.x);
            try angles.append(gpa, ang - eps);
            try angles.append(gpa, ang);
            try angles.append(gpa, ang + eps);
        }
    }

    var samples: std.ArrayList(RaySample) = .empty;
    defer samples.deinit(gpa);
    try samples.ensureTotalCapacity(gpa, angles.items.len);

    for (angles.items) |ang| {
        const norm_ang = std.math.atan2(@sin(ang), @cos(ang));
        const dir = math.Vec2.init(@cos(norm_ang), @sin(norm_ang));
        const hit_pt = if (raycast(origin, dir, radius, segments)) |hit|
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

/// Computes extruded 2D shadow quads `[a, b, b_extruded, a_extruded]` for back-facing occluder segments.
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
        const mid = seg.a.add(seg.b).scale(0.5);
        if (mid.sub(light_pos).lengthSq() > r_sq * 2.25) continue;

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
