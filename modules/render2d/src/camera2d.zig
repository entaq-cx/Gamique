//! Orthographic 2D camera supporting screen-space pixel overlays and world-space 2D views.

const std = @import("std");
const math = @import("gamique_math");

pub const Camera2D = struct {
    pub const Mode = enum {
        /// `(0, 0)` at top-left, `(width, height)` at bottom-right (ideal for HUD/UI & classic 2D).
        screen_pixels,
        /// World-centered orthographic camera with pan (`position`) and `zoom`.
        world_ortho,
    };

    mode: Mode = .screen_pixels,
    position: math.Vec2 = math.Vec2.zero,
    zoom: f32 = 1.0,
    rotation: f32 = 0.0,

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
        };
    }
};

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
