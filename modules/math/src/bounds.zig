//! Geometric bounds (`Rect`, `Aabb`) and 6-plane `[0, 1]` frustum culling.

const std = @import("std");
const vec = @import("vec.zig");
const mat = @import("mat.zig");

const Vec2 = vec.Vec2;
const Vec3 = vec.Vec3;
const Vec4 = vec.Vec4;
const Mat4 = mat.Mat4;

pub const Rect = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,

    pub inline fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub inline fn contains(r: Rect, p: Vec2) bool {
        return p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h;
    }

    pub inline fn intersects(a: Rect, b: Rect) bool {
        return a.x < b.x + b.w and a.x + a.w > b.x and a.y < b.y + b.h and a.y + a.h > b.y;
    }
};

pub const Aabb = extern struct {
    min: Vec3 = Vec3.zero,
    max: Vec3 = Vec3.zero,

    pub fn fromCenterExtents(center_pt: Vec3, half_extents: Vec3) Aabb {
        return .{
            .min = center_pt.sub(half_extents),
            .max = center_pt.add(half_extents),
        };
    }

    pub inline fn center(b: Aabb) Vec3 {
        return b.min.add(b.max).scale(0.5);
    }

    pub inline fn extents(b: Aabb) Vec3 {
        return b.max.sub(b.min).scale(0.5);
    }

    pub inline fn containsPoint(b: Aabb, p: Vec3) bool {
        return p.x >= b.min.x and p.x <= b.max.x and
            p.y >= b.min.y and p.y <= b.max.y and
            p.z >= b.min.z and p.z <= b.max.z;
    }

    pub inline fn intersects(a: Aabb, b: Aabb) bool {
        return a.min.x <= b.max.x and a.max.x >= b.min.x and
            a.min.y <= b.max.y and a.max.y >= b.min.y and
            a.min.z <= b.max.z and a.max.z >= b.min.z;
    }

    /// Computes tight world-space AABB for a transformed local AABB (Arvo's method).
    pub fn transform(b: Aabb, m: Mat4) Aabb {
        const c = b.center();
        const e = b.extents();
        const world_c = m.mulVec4(c.extend(1.0)).xyz();

        const ex = @abs(m.cols[0][0]) * e.x + @abs(m.cols[1][0]) * e.y + @abs(m.cols[2][0]) * e.z;
        const ey = @abs(m.cols[0][1]) * e.x + @abs(m.cols[1][1]) * e.y + @abs(m.cols[2][1]) * e.z;
        const ez = @abs(m.cols[0][2]) * e.x + @abs(m.cols[1][2]) * e.y + @abs(m.cols[2][2]) * e.z;

        return fromCenterExtents(world_c, Vec3.init(ex, ey, ez));
    }
};

pub const Plane = struct {
    normal: Vec3,
    d: f32,

    pub fn fromVec4Normalized(v: Vec4) Plane {
        const len = v.xyz().length();
        if (len <= 1e-6) return .{ .normal = Vec3.unit_y, .d = 0.0 };
        const inv = 1.0 / len;
        return .{
            .normal = v.xyz().scale(inv),
            .d = v.w * inv,
        };
    }

    pub inline fn signedDistance(self: Plane, p: Vec3) f32 {
        return self.normal.dot(p) + self.d;
    }
};

/// 6-plane camera frustum extracted from a column-major view-projection matrix
/// using Zero-to-One `[0, 1]` NDC depth (Vulkan / D3D12 / Metal).
pub const Frustum = struct {
    planes: [6]Plane, // left, right, bottom, top, near, far

    pub fn fromViewProjZO(vp: Mat4) Frustum {
        const r0 = vp.row(0);
        const r1 = vp.row(1);
        const r2 = vp.row(2);
        const r3 = vp.row(3);

        return .{
            .planes = .{
                Plane.fromVec4Normalized(r3.add(r0)), // Left:   x + w >= 0
                Plane.fromVec4Normalized(r3.sub(r0)), // Right:  w - x >= 0
                Plane.fromVec4Normalized(r3.add(r1)), // Bottom: y + w >= 0
                Plane.fromVec4Normalized(r3.sub(r1)), // Top:    w - y >= 0
                Plane.fromVec4Normalized(r2), // Near:   z >= 0 (ZO clip space)
                Plane.fromVec4Normalized(r3.sub(r2)), // Far:    w - z >= 0
            },
        };
    }

    /// Returns true if the world-space AABB is partially or fully inside the frustum.
    pub fn intersectsAabb(self: Frustum, box: Aabb) bool {
        const c = box.center();
        const e = box.extents();
        for (self.planes) |plane| {
            const r = e.x * @abs(plane.normal.x) +
                e.y * @abs(plane.normal.y) +
                e.z * @abs(plane.normal.z);
            const dist = plane.signedDistance(c);
            if (dist + r < 0.0) return false;
        }
        return true;
    }
};

test "Frustum fromViewProjZO culls boxes behind and outside camera" {
    const view = Mat4.lookAtRH(Vec3.init(0, 0, 5), Vec3.zero, Vec3.up);
    const proj = Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), 1.0, 0.1, 50.0);
    const frustum = Frustum.fromViewProjZO(proj.mul(view));

    const visible_box = Aabb.fromCenterExtents(Vec3.zero, Vec3.splat(0.5));
    try std.testing.expect(frustum.intersectsAabb(visible_box));

    const behind_camera = Aabb.fromCenterExtents(Vec3.init(0, 0, 12), Vec3.splat(1.0));
    try std.testing.expect(!frustum.intersectsAabb(behind_camera));

    const far_away = Aabb.fromCenterExtents(Vec3.init(0, 0, -200), Vec3.splat(1.0));
    try std.testing.expect(!frustum.intersectsAabb(far_away));
}
