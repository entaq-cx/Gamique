//! Orthographic 2D, pixel-perfect, and HD-2D perspective cameras.

const std = @import("std");
const math = @import("gamique_math");

pub const Camera2D = struct {
    pub const Mode = enum {
        /// `(0, 0)` at top-left, `(width, height)` at bottom-right (ideal for HUD/UI & classic 2D).
        screen_pixels,
        /// World-centered orthographic camera (`+Y` up) with pan (`position`), `zoom`, and `rotation`.
        world_ortho,
        /// Integer-scaled virtual resolution orthographic camera with optional pixel-grid snapping.
        pixel_perfect,
        /// Tilted RH `[0, 1]` perspective camera viewing the 2D/2.5D XY world plane at an angle.
        hd2d,
    };

    mode: Mode = .screen_pixels,
    position: math.Vec2 = math.Vec2.zero,
    zoom: f32 = 1.0,
    rotation: f32 = 0.0,

    // Pixel-perfect settings
    virtual_width: f32 = 320.0,
    virtual_height: f32 = 180.0,
    pixels_per_unit: f32 = 1.0,
    integer_scale: bool = true,
    snap_to_pixel_grid: bool = true,

    // HD-2D perspective settings
    hd2d_fov_y_degrees: f32 = 38.0,
    hd2d_pitch_degrees: f32 = 32.0,
    hd2d_yaw_degrees: f32 = 0.0,
    hd2d_distance: f32 = 420.0,
    hd2d_near: f32 = 1.0,
    hd2d_far: f32 = 4000.0,

    /// Returns `true` when world `+Y` maps visually upward (`world_ortho`, `pixel_perfect`, `hd2d`),
    /// and `false` when `+Y` maps visually downward (`screen_pixels`).
    pub inline fn isYUp(self: Camera2D) bool {
        return switch (self.mode) {
            .screen_pixels => false,
            .world_ortho, .pixel_perfect, .hd2d => true,
        };
    }

    pub fn pixelScale(self: Camera2D, viewport_width: f32, viewport_height: f32) f32 {
        const w = @max(viewport_width, 1.0);
        const h = @max(viewport_height, 1.0);
        const vw = @max(self.virtual_width, 1.0);
        const vh = @max(self.virtual_height, 1.0);

        const raw_scale = @min(w / vw, h / vh);
        if (self.integer_scale) {
            return @max(1.0, @floor(raw_scale));
        }
        return @max(0.01, raw_scale);
    }

    pub fn snappedPosition(self: Camera2D) math.Vec2 {
        if (self.mode != .pixel_perfect or !self.snap_to_pixel_grid) return self.position;
        const ppu = @max(self.pixels_per_unit, 0.001);
        return .{
            .x = @round(self.position.x * ppu) / ppu,
            .y = @round(self.position.y * ppu) / ppu,
        };
    }

    pub fn viewProj(self: Camera2D, viewport_width: f32, viewport_height: f32) math.Mat4 {
        const w = @max(viewport_width, 1.0);
        const h = @max(viewport_height, 1.0);

        return switch (self.mode) {
            .screen_pixels => math.Mat4.orthographicRH_ZO(0.0, w, h, 0.0, -1.0, 1.0),
            .world_ortho => blk: {
                const z = @max(self.zoom, 0.001);
                const half_w = (w * 0.5) / z;
                const half_h = (h * 0.5) / z;
                const proj = math.Mat4.orthographicRH_ZO(-half_w, half_w, -half_h, half_h, -100.0, 100.0);
                const rot = math.Mat4.rotationZ(-self.rotation);
                const trans = math.Mat4.translation(math.Vec3.init(-self.position.x, -self.position.y, 0.0));
                break :blk proj.mul(rot).mul(trans);
            },
            .pixel_perfect => blk: {
                const scale = self.pixelScale(w, h) * @max(self.zoom, 0.001);
                const ppu = @max(self.pixels_per_unit, 0.001);
                const half_w = (w * 0.5) / (scale * ppu);
                const half_h = (h * 0.5) / (scale * ppu);
                const pos = self.snappedPosition();
                const proj = math.Mat4.orthographicRH_ZO(-half_w, half_w, -half_h, half_h, -100.0, 100.0);
                const rot = math.Mat4.rotationZ(-self.rotation);
                const trans = math.Mat4.translation(math.Vec3.init(-pos.x, -pos.y, 0.0));
                break :blk proj.mul(rot).mul(trans);
            },
            .hd2d => blk: {
                const aspect = w / h;
                const dist = @max(self.hd2d_distance / @max(self.zoom, 0.05), self.hd2d_near + 1.0);
                const pitch = math.radians(std.math.clamp(self.hd2d_pitch_degrees, 5.0, 85.0));
                const yaw = math.radians(self.hd2d_yaw_degrees);

                const target = math.Vec3.init(self.position.x, self.position.y, 0.0);
                const eye_offset = math.Vec3.init(
                    @sin(yaw) * @cos(pitch) * dist,
                    -@sin(pitch) * dist,
                    @cos(yaw) * @cos(pitch) * dist,
                );
                const eye = target.add(eye_offset);
                const view = math.Mat4.lookAtRH(eye, target, math.Vec3.up);
                const proj = math.Mat4.perspectiveRH_ZO(
                    math.radians(self.hd2d_fov_y_degrees),
                    aspect,
                    self.hd2d_near,
                    self.hd2d_far,
                );
                break :blk proj.mul(view);
            },
        };
    }

    /// Computes a conservative world-space AABB covering the visible XY plane (`z = 0`).
    pub fn visibleBounds(self: Camera2D, viewport_width: f32, viewport_height: f32) math.Rect {
        const w = @max(viewport_width, 1.0);
        const h = @max(viewport_height, 1.0);

        switch (self.mode) {
            .screen_pixels => return .{ .x = 0.0, .y = 0.0, .w = w, .h = h },
            .world_ortho, .pixel_perfect => {
                const eff_scale = if (self.mode == .pixel_perfect)
                    self.pixelScale(w, h) * @max(self.zoom, 0.001) * @max(self.pixels_per_unit, 0.001)
                else
                    @max(self.zoom, 0.001);
                const half_w = (w * 0.5) / eff_scale;
                const half_h = (h * 0.5) / eff_scale;
                const c = @abs(@cos(self.rotation));
                const s = @abs(@sin(self.rotation));
                const rot_hw = half_w * c + half_h * s;
                const rot_hh = half_w * s + half_h * c;
                const pos = self.snappedPosition();
                return .{
                    .x = pos.x - rot_hw,
                    .y = pos.y - rot_hh,
                    .w = rot_hw * 2.0,
                    .h = rot_hh * 2.0,
                };
            },
            .hd2d => {
                if (self.viewProj(w, h).inverse()) |inv_vp| {
                    const ndc_corners = [8]math.Vec4{
                        math.Vec4.init(-1.0, -1.0, 0.0, 1.0),
                        math.Vec4.init(1.0, -1.0, 0.0, 1.0),
                        math.Vec4.init(1.0, 1.0, 0.0, 1.0),
                        math.Vec4.init(-1.0, 1.0, 0.0, 1.0),
                        math.Vec4.init(-1.0, -1.0, 1.0, 1.0),
                        math.Vec4.init(1.0, -1.0, 1.0, 1.0),
                        math.Vec4.init(1.0, 1.0, 1.0, 1.0),
                        math.Vec4.init(-1.0, 1.0, 1.0, 1.0),
                    };
                    var world_corners: [8]math.Vec3 = undefined;
                    var corners_ok = true;
                    for (ndc_corners, 0..) |nc, i| {
                        const clip = inv_vp.mulVec4(nc);
                        if (@abs(clip.w) < 1e-12 or !std.math.isFinite(clip.w)) {
                            corners_ok = false;
                            break;
                        }
                        world_corners[i] = clip.xyz().scale(1.0 / clip.w);
                    }

                    if (corners_ok) {
                        const edges = [12][2]usize{
                            // 4 side rays (near -> far)
                            .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
                            // 4 near-plane edges
                            .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 },
                            // 4 far-plane edges
                            .{ 4, 5 }, .{ 5, 6 }, .{ 6, 7 }, .{ 7, 4 },
                        };
                        var min_x: f32 = std.math.inf(f32);
                        var min_y: f32 = std.math.inf(f32);
                        var max_x: f32 = -std.math.inf(f32);
                        var max_y: f32 = -std.math.inf(f32);
                        var hit_count: u32 = 0;

                        for (world_corners) |p| {
                            if (@abs(p.z) <= 1e-4) {
                                min_x = @min(min_x, p.x);
                                min_y = @min(min_y, p.y);
                                max_x = @max(max_x, p.x);
                                max_y = @max(max_y, p.y);
                                hit_count += 1;
                            }
                        }
                        for (edges) |e| {
                            const pa = world_corners[e[0]];
                            const pb = world_corners[e[1]];
                            if ((pa.z > 0.0 and pb.z < 0.0) or (pa.z < 0.0 and pb.z > 0.0)) {
                                const t = -pa.z / (pb.z - pa.z);
                                const ix = pa.x + (pb.x - pa.x) * t;
                                const iy = pa.y + (pb.y - pa.y) * t;
                                if (std.math.isFinite(ix) and std.math.isFinite(iy)) {
                                    min_x = @min(min_x, ix);
                                    min_y = @min(min_y, iy);
                                    max_x = @max(max_x, ix);
                                    max_y = @max(max_y, iy);
                                    hit_count += 1;
                                }
                            }
                        }

                        if (hit_count >= 3 and max_x > min_x and max_y > min_y) {
                            return .{
                                .x = min_x,
                                .y = min_y,
                                .w = max_x - min_x,
                                .h = max_y - min_y,
                            };
                        }
                    }
                }

                // Conservative fallback when projection is singular or does not intersect z = 0
                const dist = @max(self.hd2d_distance / @max(self.zoom, 0.05), 10.0);
                const span = dist * 2.0;
                return .{
                    .x = self.position.x - span,
                    .y = self.position.y - span,
                    .w = span * 2.0,
                    .h = span * 2.0,
                };
            },
        }
    }

    pub fn screenToWorld(self: Camera2D, screen_pos: math.Vec2, viewport_width: f32, viewport_height: f32) math.Vec2 {
        const w = @max(viewport_width, 1.0);
        const h = @max(viewport_height, 1.0);
        const vp = self.viewProj(w, h);
        const inv_vp = vp.inverse() orelse return self.position;
        return unprojectToZ0(inv_vp, screen_pos, w, h) orelse self.position;
    }

    pub fn worldToScreen(self: Camera2D, world_pos: math.Vec2, viewport_width: f32, viewport_height: f32) math.Vec2 {
        const w = @max(viewport_width, 1.0);
        const h = @max(viewport_height, 1.0);
        const vp = self.viewProj(w, h);
        const clip = vp.mulVec4(math.Vec4.init(world_pos.x, world_pos.y, 0.0, 1.0));
        const inv_w = if (@abs(clip.w) > 1e-6) 1.0 / clip.w else 1.0;
        const ndc_x = clip.x * inv_w;
        const ndc_y = clip.y * inv_w;
        return .{
            .x = (ndc_x * 0.5 + 0.5) * w,
            .y = (0.5 - ndc_y * 0.5) * h,
        };
    }
};

fn unprojectToZ0(inv_vp: math.Mat4, screen_pos: math.Vec2, w: f32, h: f32) ?math.Vec2 {
    const ndc_x = (screen_pos.x / w) * 2.0 - 1.0;
    const ndc_y = 1.0 - (screen_pos.y / h) * 2.0;

    const p0_clip = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 0.0, 1.0));
    const p1_clip = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 1.0, 1.0));
    if (@abs(p0_clip.w) < 1e-12 or @abs(p1_clip.w) < 1e-12) return null;

    const p0 = p0_clip.xyz().scale(1.0 / p0_clip.w);
    const p1 = p1_clip.xyz().scale(1.0 / p1_clip.w);
    const dz = p1.z - p0.z;
    if (@abs(dz) < 1e-6) {
        if (@abs(p0.z) <= 1e-4) return .{ .x = p0.x, .y = p0.y };
        return null;
    }
    const t = -p0.z / dz;
    if (t < -1e-6 or t > 1.0 + 1e-6) return null;
    return .{
        .x = p0.x + (p1.x - p0.x) * t,
        .y = p0.y + (p1.y - p0.y) * t,
    };
}

test "Camera2D screen_pixels maps top-left to NDC (-1, +1) and bottom-right to (+1, -1)" {
    const cam: Camera2D = .{ .mode = .screen_pixels };
    const vp = cam.viewProj(1280.0, 720.0);

    const tl = vp.mulVec4(math.Vec4.init(0, 0, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), tl.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), tl.y, 1e-5);

    const br = vp.mulVec4(math.Vec4.init(1280, 720, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), br.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), br.y, 1e-5);
}

test "Camera2D pixel_perfect computes integer scale and snaps camera position" {
    const cam: Camera2D = .{
        .mode = .pixel_perfect,
        .virtual_width = 320.0,
        .virtual_height = 180.0,
        .position = math.Vec2.init(12.37, -8.81),
        .integer_scale = true,
        .snap_to_pixel_grid = true,
    };
    try std.testing.expectEqual(@as(f32, 4.0), cam.pixelScale(1280.0, 720.0));
    try std.testing.expectEqual(@as(f32, 4.0), cam.pixelScale(1400.0, 800.0));

    const snapped = cam.snappedPosition();
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), snapped.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -9.0), snapped.y, 1e-5);

    const bounds = cam.visibleBounds(1280.0, 720.0);
    try std.testing.expectApproxEqAbs(@as(f32, 320.0), bounds.w, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), bounds.h, 1e-3);
}

test "Camera2D hd2d perspective foreshortening and screenToWorld round-trip" {
    const cam: Camera2D = .{
        .mode = .hd2d,
        .position = math.Vec2.init(100.0, 50.0),
        .hd2d_pitch_degrees = 35.0,
        .hd2d_distance = 400.0,
    };

    const s_near_left = cam.worldToScreen(math.Vec2.init(80.0, -20.0), 1280.0, 720.0);
    const s_near_right = cam.worldToScreen(math.Vec2.init(120.0, -20.0), 1280.0, 720.0);
    const s_far_left = cam.worldToScreen(math.Vec2.init(80.0, 120.0), 1280.0, 720.0);
    const s_far_right = cam.worldToScreen(math.Vec2.init(120.0, 120.0), 1280.0, 720.0);

    // Nearer row (y = -20) must span more screen pixels horizontally than further row (y = +120)
    try std.testing.expect((s_near_right.x - s_near_left.x) > (s_far_right.x - s_far_left.x));

    // screenToWorld / worldToScreen round-trip
    const world_pt = math.Vec2.init(145.0, 32.5);
    const sc = cam.worldToScreen(world_pt, 1280.0, 720.0);
    const rt = cam.screenToWorld(sc, 1280.0, 720.0);
    try std.testing.expectApproxEqAbs(world_pt.x, rt.x, 1e-2);
    try std.testing.expectApproxEqAbs(world_pt.y, rt.y, 1e-2);
}

test "Camera2D isYUp matches projected +Y NDC direction across all camera modes" {
    const cases = [_]struct { cam: Camera2D, expected_y_up: bool }{
        .{ .cam = .{ .mode = .screen_pixels }, .expected_y_up = false },
        .{ .cam = .{ .mode = .world_ortho, .zoom = 1.5 }, .expected_y_up = true },
        .{ .cam = .{ .mode = .pixel_perfect, .virtual_width = 320.0, .virtual_height = 180.0 }, .expected_y_up = true },
        .{ .cam = .{ .mode = .hd2d, .hd2d_pitch_degrees = 32.0, .hd2d_distance = 420.0 }, .expected_y_up = true },
    };

    for (cases) |c| {
        try std.testing.expectEqual(c.expected_y_up, c.cam.isYUp());
        const vp = c.cam.viewProj(1280.0, 720.0);
        const lo = vp.mulVec4(math.Vec4.init(0.0, 0.0, 0.0, 1.0));
        const hi = vp.mulVec4(math.Vec4.init(0.0, 10.0, 0.0, 1.0));
        const ndc_lo_y = lo.y / lo.w;
        const ndc_hi_y = hi.y / hi.w;
        try std.testing.expectEqual(c.expected_y_up, ndc_hi_y > ndc_lo_y);
    }
}

test "Camera2D hd2d visibleBounds and unprojectToZ0 stay valid when horizon is visible" {
    // Shallow look angle (pitch = 78 deg -> 12 deg below horizontal; half-FOV = 19 deg -> top rays point above horizon)
    const cam: Camera2D = .{
        .mode = .hd2d,
        .position = math.Vec2.init(100.0, 50.0),
        .hd2d_fov_y_degrees = 38.0,
        .hd2d_pitch_degrees = 78.0,
        .hd2d_distance = 420.0,
        .hd2d_near = 1.0,
        .hd2d_far = 3000.0,
    };

    const inv_vp = cam.viewProj(1280.0, 720.0).inverse().?;
    // Top screen corners point above the horizon: must return null instead of a behind-camera intersection!
    try std.testing.expect(unprojectToZ0(inv_vp, math.Vec2.init(0.0, 0.0), 1280.0, 720.0) == null);
    try std.testing.expect(unprojectToZ0(inv_vp, math.Vec2.init(1280.0, 0.0), 1280.0, 720.0) == null);
    // Bottom screen corners point into the ground ahead of the camera and must unproject cleanly.
    const bl = unprojectToZ0(inv_vp, math.Vec2.init(0.0, 720.0), 1280.0, 720.0).?;
    try std.testing.expect(bl.y > -400.0 and bl.y < cam.position.y);

    // screenToWorld above the horizon must safely fall back to camera position (never behind-camera garbage).
    const sky_world = cam.screenToWorld(math.Vec2.init(640.0, 0.0), 1280.0, 720.0);
    try std.testing.expectApproxEqAbs(cam.position.x, sky_world.x, 1e-4);
    try std.testing.expectApproxEqAbs(cam.position.y, sky_world.y, 1e-4);

    // visibleBounds must contain the camera target AND forward visible ground up to hd2d_far,
    // and must NOT stretch far behind the camera!
    const bounds = cam.visibleBounds(1280.0, 720.0);
    try std.testing.expect(bounds.contains(cam.position));
    try std.testing.expect(bounds.contains(math.Vec2.init(100.0, 1200.0)));
    // Camera eye sits at y = 50 - sin(78 deg) * 420 ≈ -360.8; bounds must stay in front of the eye!
    try std.testing.expect(bounds.y > -360.0);
    try std.testing.expect(!bounds.contains(math.Vec2.init(100.0, -500.0)));

    // Extreme yaw bringing horizon into view must also produce valid forward bounds covering cam.position.
    const yaw_cam: Camera2D = .{
        .mode = .hd2d,
        .position = math.Vec2.init(-40.0, 25.0),
        .hd2d_fov_y_degrees = 45.0,
        .hd2d_pitch_degrees = 32.0,
        .hd2d_yaw_degrees = 84.0,
        .hd2d_distance = 400.0,
        .hd2d_far = 2500.0,
    };
    const yaw_bounds = yaw_cam.visibleBounds(1280.0, 720.0);
    try std.testing.expect(yaw_bounds.contains(yaw_cam.position));
    try std.testing.expect(yaw_bounds.w > 0.0 and yaw_bounds.h > 0.0);
}

test "Camera2D world_ortho screenToWorld works when zoomed out (|det| < 1e-10)" {
    const cam: Camera2D = .{
        .mode = .world_ortho,
        .position = math.Vec2.init(250.0, -140.0),
        .zoom = 0.1,
    };
    // 1920x1080 at zoom = 0.1 has half_w = 9600, half_h = 5400 (|det| ≈ 9.65e-11).
    const target_world = math.Vec2.init(4250.0, 2100.0);
    const screen = cam.worldToScreen(target_world, 1920.0, 1080.0);
    const round_trip = cam.screenToWorld(screen, 1920.0, 1080.0);
    try std.testing.expectApproxEqAbs(target_world.x, round_trip.x, 1e-2);
    try std.testing.expectApproxEqAbs(target_world.y, round_trip.y, 1e-2);

    // Extreme zoom-out (zoom = 0.005) must also round-trip without collapsing to cam.position.
    const far_cam: Camera2D = .{
        .mode = .world_ortho,
        .position = math.Vec2.init(-1000.0, 500.0),
        .zoom = 0.005,
    };
    const far_world = math.Vec2.init(80_000.0, -40_000.0);
    const far_screen = far_cam.worldToScreen(far_world, 1920.0, 1080.0);
    const far_rt = far_cam.screenToWorld(far_screen, 1920.0, 1080.0);
    try std.testing.expectApproxEqAbs(far_world.x, far_rt.x, 1.0);
    try std.testing.expectApproxEqAbs(far_world.y, far_rt.y, 1.0);
}
