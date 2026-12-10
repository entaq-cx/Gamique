//! `gamique_math` — SIMD-accelerated 2D/3D math, right-handed `[0, 1]` matrices,
//! quaternions, transforms, bounding volumes, frustum culling, and color helpers.

const std = @import("std");

pub const vec = @import("vec.zig");
pub const quat = @import("quat.zig");
pub const mat = @import("mat.zig");
pub const transform = @import("transform.zig");
pub const bounds = @import("bounds.zig");
pub const color = @import("color.zig");

pub const Vec2 = vec.Vec2;
pub const Vec3 = vec.Vec3;
pub const Vec4 = vec.Vec4;
pub const Quat = quat.Quat;
pub const Mat4 = mat.Mat4;
pub const Transform2D = transform.Transform2D;
pub const Transform3D = transform.Transform3D;
pub const Rect = bounds.Rect;
pub const Aabb = bounds.Aabb;
pub const Plane = bounds.Plane;
pub const Frustum = bounds.Frustum;
pub const Color = color.Color;

pub inline fn radians(deg: f32) f32 {
    return std.math.degreesToRadians(deg);
}

pub inline fn degrees(rad: f32) f32 {
    return std.math.radiansToDegrees(rad);
}

test {
    std.testing.refAllDecls(@This());
}
