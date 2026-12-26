//! Unit quaternion rotations with SIMD helpers and spherical linear interpolation.

const std = @import("std");
const vec = @import("vec.zig");
const Vec3 = vec.Vec3;
const Simd4 = vec.Simd4;

pub const Quat = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
    w: f32 = 1.0,

    pub const identity: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 1 };

    pub inline fn init(x: f32, y: f32, z: f32, w: f32) Quat {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        const len = axis.length();
        if (len <= 1e-6) return Quat.identity;
        const n = axis.scale(1.0 / len);
        const half = radians * 0.5;
        const s = @sin(half);
        const c = @cos(half);
        return .{
            .x = n.x * s,
            .y = n.y * s,
            .z = n.z * s,
            .w = c,
        };
    }

    pub fn fromEulerXYZ(rx: f32, ry: f32, rz: f32) Quat {
        const qx = fromAxisAngle(Vec3.unit_x, rx);
        const qy = fromAxisAngle(Vec3.unit_y, ry);
        const qz = fromAxisAngle(Vec3.unit_z, rz);
        return qz.mul(qy).mul(qx).normalize();
    }

    /// Converts a unit quaternion into intrinsic/extrinsic XYZ Euler angles `(rx, ry, rz)`
    /// in radians matching `fromEulerXYZ(rx, ry, rz)` (`qz * qy * qx`).
    pub fn toEulerXYZ(q_in: Quat) Vec3 {
        const q = q_in.normalize();
        const sinp = 2.0 * (q.w * q.y - q.z * q.x);
        if (@abs(sinp) >= 0.9999) {
            // Gimbal lock: ry = ±pi/2; absorb combined roll/yaw into rx with rz = 0.
            const ry: f32 = if (sinp >= 0.0) std.math.pi * 0.5 else -std.math.pi * 0.5;
            const rx = 2.0 * std.math.atan2(q.x, q.w);
            return Vec3.init(rx, ry, 0.0);
        }
        // Roll (X)
        const sinr_cosp = 2.0 * (q.w * q.x + q.y * q.z);
        const cosr_cosp = 1.0 - 2.0 * (q.x * q.x + q.y * q.y);
        const rx = std.math.atan2(sinr_cosp, cosr_cosp);
        // Pitch (Y)
        const ry = std.math.asin(std.math.clamp(sinp, -1.0, 1.0));
        // Yaw (Z)
        const siny_cosp = 2.0 * (q.w * q.z + q.x * q.y);
        const cosy_cosp = 1.0 - 2.0 * (q.y * q.y + q.z * q.z);
        const rz = std.math.atan2(siny_cosp, cosy_cosp);
        return Vec3.init(rx, ry, rz);
    }

    pub inline fn toSimd(q: Quat) Simd4 {
        return .{ q.x, q.y, q.z, q.w };
    }

    pub inline fn fromSimd(v: Simd4) Quat {
        return .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] };
    }

    pub inline fn dot(a: Quat, b: Quat) f32 {
        return @reduce(.Add, a.toSimd() * b.toSimd());
    }

    pub inline fn normalize(q: Quat) Quat {
        const len = @sqrt(q.dot(q));
        if (len <= 1e-6) return Quat.identity;
        return fromSimd(q.toSimd() * @as(Simd4, @splat(1.0 / len)));
    }

    pub inline fn conjugate(q: Quat) Quat {
        return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
    }

    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn rotateVec3(q: Quat, v: Vec3) Vec3 {
        const u = Vec3.init(q.x, q.y, q.z);
        const t = u.cross(v).scale(2.0);
        return v.add(t.scale(q.w)).add(u.cross(t));
    }

    pub fn slerp(a: Quat, b_in: Quat, t: f32) Quat {
        var b = b_in;
        var cos_theta = a.dot(b);
        if (cos_theta < 0.0) {
            b = fromSimd(-b.toSimd());
            cos_theta = -cos_theta;
        }
        if (cos_theta > 0.9995) {
            const blend = a.toSimd() + (b.toSimd() - a.toSimd()) * @as(Simd4, @splat(t));
            return fromSimd(blend).normalize();
        }
        const theta = std.math.acos(std.math.clamp(cos_theta, -1.0, 1.0));
        const sin_theta = @sin(theta);
        const w_a = @sin((1.0 - t) * theta) / sin_theta;
        const w_b = @sin(t * theta) / sin_theta;
        const res = a.toSimd() * @as(Simd4, @splat(w_a)) + b.toSimd() * @as(Simd4, @splat(w_b));
        return fromSimd(res);
    }
};

test "Quat 90-degree Y rotation maps +X to -Z (right-handed)" {
    const q = Quat.fromAxisAngle(Vec3.unit_y, std.math.pi * 0.5);
    const v = q.rotateVec3(Vec3.unit_x);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), v.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), v.y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), v.z, 1e-5);
}

test "Quat.fromAxisAngle returns identity for zero-length axis" {
    for ([_]f32{ 0.0, std.math.pi * 0.5, std.math.pi }) |angle| {
        const q = Quat.fromAxisAngle(Vec3.zero, angle);
        try std.testing.expectEqual(@as(f32, 0.0), q.x);
        try std.testing.expectEqual(@as(f32, 0.0), q.y);
        try std.testing.expectEqual(@as(f32, 0.0), q.z);
        try std.testing.expectEqual(@as(f32, 1.0), q.w);
    }
}

test "Quat.toEulerXYZ round-trips with fromEulerXYZ including gimbal poles" {
    const cases = [_]Vec3{
        Vec3.init(0.0, 0.0, 0.0),
        Vec3.init(0.4, -0.35, 0.7),
        Vec3.init(-1.1, 0.5, -0.8),
        Vec3.init(0.2, std.math.pi * 0.5, 0.0),
        Vec3.init(0.0, -std.math.pi * 0.5, 0.3),
    };
    for (cases) |e| {
        const q1 = Quat.fromEulerXYZ(e.x, e.y, e.z);
        const back = q1.toEulerXYZ();
        try std.testing.expect(std.math.isFinite(back.x) and std.math.isFinite(back.y) and std.math.isFinite(back.z));
        const q2 = Quat.fromEulerXYZ(back.x, back.y, back.z);
        const dot_abs = @abs(q1.dot(q2));
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), dot_abs, 1e-4);
    }
}
