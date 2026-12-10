//! Right-handed 3D camera using Zero-to-One `[0, 1]` clip-space depth.

const std = @import("std");
const math = @import("gamique_math");

pub const Camera3D = struct {
    position: math.Vec3 = math.Vec3.init(0.0, 2.0, 5.0),
    target: math.Vec3 = math.Vec3.zero,
    up: math.Vec3 = math.Vec3.up,
    fov_y_degrees: f32 = 60.0,
    near: f32 = 0.1,
    far: f32 = 500.0,

    pub fn viewMatrix(self: Camera3D) math.Mat4 {
        return math.Mat4.lookAtRH(self.position, self.target, self.up);
    }

    pub fn projMatrix(self: Camera3D, aspect: f32) math.Mat4 {
        const safe_aspect = if (aspect <= 0.001) 1.0 else aspect;
        return math.Mat4.perspectiveRH_ZO(
            math.radians(self.fov_y_degrees),
            safe_aspect,
            self.near,
            self.far,
        );
    }

    pub fn viewProj(self: Camera3D, aspect: f32) math.Mat4 {
        return self.projMatrix(aspect).mul(self.viewMatrix());
    }

    pub fn frustum(self: Camera3D, aspect: f32) math.Frustum {
        return math.Frustum.fromViewProjZO(self.viewProj(aspect));
    }
};

test "Camera3D frustum contains origin target and rejects point behind camera" {
    const cam: Camera3D = .{
        .position = math.Vec3.init(0, 1.5, 4.0),
        .target = math.Vec3.zero,
    };
    const f = cam.frustum(16.0 / 9.0);
    try std.testing.expect(f.intersectsAabb(math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.splat(0.5))));
    try std.testing.expect(!f.intersectsAabb(math.Aabb.fromCenterExtents(math.Vec3.init(0, 0, 10), math.Vec3.splat(0.5))));
}
