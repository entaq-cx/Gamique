//! Ergonomic 2D and 3D transform value types.

const std = @import("std");
const vec = @import("vec.zig");
const quat_mod = @import("quat.zig");
const mat = @import("mat.zig");

const Vec2 = vec.Vec2;
const Vec3 = vec.Vec3;
const Quat = quat_mod.Quat;
const Mat4 = mat.Mat4;

pub const Transform2D = struct {
    position: Vec2 = Vec2.zero,
    rotation: f32 = 0.0,
    scale: Vec2 = Vec2.one,

    pub const identity: Transform2D = .{};

    pub fn fromPosition(pos: Vec2) Transform2D {
        return .{ .position = pos };
    }

    pub fn toMat4(self: Transform2D, z_depth: f32) Mat4 {
        const c = @cos(self.rotation);
        const s = @sin(self.rotation);
        return .{
            .cols = .{
                .{ c * self.scale.x, s * self.scale.x, 0.0, 0.0 },
                .{ -s * self.scale.y, c * self.scale.y, 0.0, 0.0 },
                .{ 0.0, 0.0, 1.0, 0.0 },
                .{ self.position.x, self.position.y, z_depth, 1.0 },
            },
        };
    }
};

pub const Transform3D = struct {
    position: Vec3 = Vec3.zero,
    rotation: Quat = Quat.identity,
    scale: Vec3 = Vec3.one,

    pub const identity: Transform3D = .{};

    pub fn fromPosition(pos: Vec3) Transform3D {
        return .{ .position = pos };
    }

    pub fn fromRotationY(radians: f32) Transform3D {
        return .{ .rotation = Quat.fromAxisAngle(Vec3.unit_y, radians) };
    }

    pub fn fromEulerXYZ(rx: f32, ry: f32, rz: f32) Transform3D {
        return .{ .rotation = Quat.fromEulerXYZ(rx, ry, rz) };
    }

    pub fn toMat4(self: Transform3D) Mat4 {
        return Mat4.fromTRS(self.position, self.rotation, self.scale);
    }
};

test "Transform2D identity matches Mat4 identity at z=0" {
    const m = Transform2D.identity.toMat4(0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), m.cols[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), m.cols[1][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), m.cols[3][3], 1e-6);
}
