//! Right-handed 3D camera using Zero-to-One `[0, 1]` clip-space depth.

const std = @import("std");
const math = @import("gamique_math");

pub const Camera3D = struct {
    pub const Projection = enum(u8) {
        perspective = 0,
        orthographic = 1,
    };

    position: math.Vec3 = math.Vec3.init(0.0, 2.0, 5.0),
    target: math.Vec3 = math.Vec3.zero,
    up: math.Vec3 = math.Vec3.up,
    projection: Projection = .perspective,
    ortho_half_height: f32 = 5.0,
    fov_y_degrees: f32 = 60.0,
    near: f32 = 0.1,
    far: f32 = 500.0,

    pub fn viewMatrix(self: Camera3D) math.Mat4 {
        return math.Mat4.lookAtRH(self.position, self.target, self.up);
    }

    pub fn projMatrix(self: Camera3D, aspect: f32) math.Mat4 {
        const safe_aspect = if (aspect <= 0.001) 1.0 else aspect;
        if (self.projection == .orthographic) {
            const hh = @max(self.ortho_half_height, 0.001);
            const hw = hh * safe_aspect;
            return math.Mat4.orthographicRH_ZO(-hw, hw, -hh, hh, self.near, self.far);
        }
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

    pub fn forward(self: Camera3D) math.Vec3 {
        return self.target.sub(self.position).normalize();
    }

    pub fn right(self: Camera3D) math.Vec3 {
        return self.forward().cross(self.up).normalize();
    }

    pub fn upDir(self: Camera3D) math.Vec3 {
        return self.right().cross(self.forward()).normalize();
    }

    /// Computes the 8 world-space frustum corners for a depth sub-range `[slice_near, slice_far]`.
    pub fn frustumCornersWorld(self: Camera3D, aspect: f32, slice_near: f32, slice_far: f32) [8]math.Vec3 {
        const safe_aspect = if (aspect <= 0.001) 1.0 else aspect;
        const proj = if (self.projection == .orthographic) blk: {
            const hh = @max(self.ortho_half_height, 0.001);
            const hw = hh * safe_aspect;
            break :blk math.Mat4.orthographicRH_ZO(
                -hw,
                hw,
                -hh,
                hh,
                @max(slice_near, 1e-4),
                @max(slice_far, slice_near + 1e-3),
            );
        } else math.Mat4.perspectiveRH_ZO(
            math.radians(self.fov_y_degrees),
            safe_aspect,
            @max(slice_near, 1e-4),
            @max(slice_far, slice_near + 1e-3),
        );
        const inv_vp = proj.mul(self.viewMatrix()).inverse() orelse math.Mat4.identity;
        const ndc_corners = [8]math.Vec3{
            math.Vec3.init(-1, -1, 0),
            math.Vec3.init(1, -1, 0),
            math.Vec3.init(1, 1, 0),
            math.Vec3.init(-1, 1, 0),
            math.Vec3.init(-1, -1, 1),
            math.Vec3.init(1, -1, 1),
            math.Vec3.init(1, 1, 1),
            math.Vec3.init(-1, 1, 1),
        };
        var out: [8]math.Vec3 = undefined;
        for (ndc_corners, 0..) |nc, i| {
            const w = inv_vp.mulVec4(nc.extend(1.0));
            const inv_w = if (@abs(w.w) > 1e-6) 1.0 / w.w else 1.0;
            out[i] = w.xyz().scale(inv_w);
        }
        return out;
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

    const corners = cam.frustumCornersWorld(16.0 / 9.0, 0.1, 10.0);
    // Far plane corners should be farther from camera than near plane corners
    const d_near = corners[0].sub(cam.position).length();
    const d_far = corners[4].sub(cam.position).length();
    try std.testing.expect(d_far > d_near);
}
