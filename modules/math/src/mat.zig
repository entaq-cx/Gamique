//! Column-major 4x4 matrix with SIMD multiply and Right-Handed [0, 1] depth projections
//! (natively aligned with Vulkan, Direct3D 12, and Metal via SDL_GPU).

const std = @import("std");
const vec = @import("vec.zig");
const quat_mod = @import("quat.zig");

const Vec3 = vec.Vec3;
const Vec4 = vec.Vec4;
const Simd4 = vec.Simd4;
const Quat = quat_mod.Quat;

/// Column-major 4x4 matrix (`cols[col][row]`).
pub const Mat4 = extern struct {
    cols: [4][4]f32,

    pub const identity: Mat4 = .{
        .cols = .{
            .{ 1, 0, 0, 0 },
            .{ 0, 1, 0, 0 },
            .{ 0, 0, 1, 0 },
            .{ 0, 0, 0, 1 },
        },
    };

    pub inline fn colSimd(m: Mat4, c: usize) Simd4 {
        return .{ m.cols[c][0], m.cols[c][1], m.cols[c][2], m.cols[c][3] };
    }

    pub inline fn fromSimdCols(c0: Simd4, c1: Simd4, c2: Simd4, c3: Simd4) Mat4 {
        return .{
            .cols = .{
                .{ c0[0], c0[1], c0[2], c0[3] },
                .{ c1[0], c1[1], c1[2], c1[3] },
                .{ c2[0], c2[1], c2[2], c2[3] },
                .{ c3[0], c3[1], c3[2], c3[3] },
            },
        };
    }

    pub fn mulVec4(m: Mat4, v: Vec4) Vec4 {
        const c0 = m.colSimd(0) * @as(Simd4, @splat(v.x));
        const c1 = m.colSimd(1) * @as(Simd4, @splat(v.y));
        const c2 = m.colSimd(2) * @as(Simd4, @splat(v.z));
        const c3 = m.colSimd(3) * @as(Simd4, @splat(v.w));
        return Vec4.fromSimd(c0 + c1 + c2 + c3);
    }

    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        const a0 = a.colSimd(0);
        const a1 = a.colSimd(1);
        const a2 = a.colSimd(2);
        const a3 = a.colSimd(3);

        var out: Mat4 = undefined;
        inline for (0..4) |c| {
            const bc = b.cols[c];
            const res =
                a0 * @as(Simd4, @splat(bc[0])) +
                a1 * @as(Simd4, @splat(bc[1])) +
                a2 * @as(Simd4, @splat(bc[2])) +
                a3 * @as(Simd4, @splat(bc[3]));
            out.cols[c] = .{ res[0], res[1], res[2], res[3] };
        }
        return out;
    }

    pub fn transpose(m: Mat4) Mat4 {
        var out: Mat4 = undefined;
        inline for (0..4) |c| {
            inline for (0..4) |r| {
                out.cols[c][r] = m.cols[r][c];
            }
        }
        return out;
    }

    pub fn translation(t: Vec3) Mat4 {
        return .{
            .cols = .{
                .{ 1, 0, 0, 0 },
                .{ 0, 1, 0, 0 },
                .{ 0, 0, 1, 0 },
                .{ t.x, t.y, t.z, 1 },
            },
        };
    }

    pub fn scaling(s: Vec3) Mat4 {
        return .{
            .cols = .{
                .{ s.x, 0, 0, 0 },
                .{ 0, s.y, 0, 0 },
                .{ 0, 0, s.z, 0 },
                .{ 0, 0, 0, 1 },
            },
        };
    }

    pub fn rotationX(radians: f32) Mat4 {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{
            .cols = .{
                .{ 1, 0, 0, 0 },
                .{ 0, c, s, 0 },
                .{ 0, -s, c, 0 },
                .{ 0, 0, 0, 1 },
            },
        };
    }

    pub fn rotationY(radians: f32) Mat4 {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{
            .cols = .{
                .{ c, 0, -s, 0 },
                .{ 0, 1, 0, 0 },
                .{ s, 0, c, 0 },
                .{ 0, 0, 0, 1 },
            },
        };
    }

    pub fn rotationZ(radians: f32) Mat4 {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{
            .cols = .{
                .{ c, s, 0, 0 },
                .{ -s, c, 0, 0 },
                .{ 0, 0, 1, 0 },
                .{ 0, 0, 0, 1 },
            },
        };
    }

    pub fn fromQuat(q_in: Quat) Mat4 {
        const q = q_in.normalize();
        const xx = q.x * q.x;
        const yy = q.y * q.y;
        const zz = q.z * q.z;
        const xy = q.x * q.y;
        const xz = q.x * q.z;
        const yz = q.y * q.z;
        const wx = q.w * q.x;
        const wy = q.w * q.y;
        const wz = q.w * q.z;

        return .{
            .cols = .{
                .{ 1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy), 0.0 },
                .{ 2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx), 0.0 },
                .{ 2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy), 0.0 },
                .{ 0.0, 0.0, 0.0, 1.0 },
            },
        };
    }

    pub fn fromTRS(t: Vec3, r: Quat, s: Vec3) Mat4 {
        var m = fromQuat(r);
        inline for (0..3) |i| {
            m.cols[0][i] *= s.x;
            m.cols[1][i] *= s.y;
            m.cols[2][i] *= s.z;
        }
        m.cols[3] = .{ t.x, t.y, t.z, 1.0 };
        return m;
    }

    /// Right-handed look-at view matrix (camera looks down -Z in view space).
    pub fn lookAtRH(eye: Vec3, target: Vec3, up_vec: Vec3) Mat4 {
        const f = target.sub(eye).normalize();
        const s = f.cross(up_vec).normalize();
        const u = s.cross(f);

        return .{
            .cols = .{
                .{ s.x, u.x, -f.x, 0.0 },
                .{ s.y, u.y, -f.y, 0.0 },
                .{ s.z, u.z, -f.z, 0.0 },
                .{ -s.dot(eye), -u.dot(eye), f.dot(eye), 1.0 },
            },
        };
    }

    /// Right-handed perspective projection mapping view Z in [-near, -far] to NDC Z in [0, 1].
    pub fn perspectiveRH_ZO(fov_y_radians: f32, aspect: f32, near: f32, far: f32) Mat4 {
        std.debug.assert(aspect > 0.0);
        std.debug.assert(near > 0.0 and far > near);
        const f = 1.0 / @tan(fov_y_radians * 0.5);
        const inv_range = 1.0 / (near - far);

        return .{
            .cols = .{
                .{ f / aspect, 0.0, 0.0, 0.0 },
                .{ 0.0, f, 0.0, 0.0 },
                .{ 0.0, 0.0, far * inv_range, -1.0 },
                .{ 0.0, 0.0, near * far * inv_range, 0.0 },
            },
        };
    }

    /// Right-handed orthographic projection mapping view Z in [-near, -far] to NDC Z in [0, 1].
    pub fn orthographicRH_ZO(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) Mat4 {
        const inv_rl = 1.0 / (right - left);
        const inv_tb = 1.0 / (top - bottom);
        const inv_fn = 1.0 / (far - near);

        return .{
            .cols = .{
                .{ 2.0 * inv_rl, 0.0, 0.0, 0.0 },
                .{ 0.0, 2.0 * inv_tb, 0.0, 0.0 },
                .{ 0.0, 0.0, -inv_fn, 0.0 },
                .{ -(right + left) * inv_rl, -(top + bottom) * inv_tb, -near * inv_fn, 1.0 },
            },
        };
    }

    pub fn row(m: Mat4, r: usize) Vec4 {
        return .{
            .x = m.cols[0][r],
            .y = m.cols[1][r],
            .z = m.cols[2][r],
            .w = m.cols[3][r],
        };
    }

    /// Standard 4x4 matrix inverse via cofactor/adjugate expansion. Returns `null` if singular.
    pub fn inverse(m: Mat4) ?Mat4 {
        const c0 = m.cols[0];
        const c1 = m.cols[1];
        const c2 = m.cols[2];
        const c3 = m.cols[3];

        const s0 = c0[0] * c1[1] - c1[0] * c0[1];
        const s1 = c0[0] * c2[1] - c2[0] * c0[1];
        const s2 = c0[0] * c3[1] - c3[0] * c0[1];
        const s3 = c1[0] * c2[1] - c2[0] * c1[1];
        const s4 = c1[0] * c3[1] - c3[0] * c1[1];
        const s5 = c2[0] * c3[1] - c3[0] * c2[1];

        const c5_pair = c2[2] * c3[3] - c3[2] * c2[3];
        const c4_pair = c1[2] * c3[3] - c3[2] * c1[3];
        const c3_pair = c1[2] * c2[3] - c2[2] * c1[3];
        const c2_pair = c0[2] * c3[3] - c3[2] * c0[3];
        const c1_pair = c0[2] * c2[3] - c2[2] * c0[3];
        const c0_pair = c0[2] * c1[3] - c1[2] * c0[3];

        const det = s0 * c5_pair - s1 * c4_pair + s2 * c3_pair + s3 * c2_pair - s4 * c1_pair + s5 * c0_pair;
        if (@abs(det) < 1e-10) return null;
        const inv_det = 1.0 / det;

        return .{
            .cols = .{
                .{
                    (c1[1] * c5_pair - c2[1] * c4_pair + c3[1] * c3_pair) * inv_det,
                    (-c0[1] * c5_pair + c2[1] * c2_pair - c3[1] * c1_pair) * inv_det,
                    (c0[1] * c4_pair - c1[1] * c2_pair + c3[1] * c0_pair) * inv_det,
                    (-c0[1] * c3_pair + c1[1] * c1_pair - c2[1] * c0_pair) * inv_det,
                },
                .{
                    (-c1[0] * c5_pair + c2[0] * c4_pair - c3[0] * c3_pair) * inv_det,
                    (c0[0] * c5_pair - c2[0] * c2_pair + c3[0] * c1_pair) * inv_det,
                    (-c0[0] * c4_pair + c1[0] * c2_pair - c3[0] * c0_pair) * inv_det,
                    (c0[0] * c3_pair - c1[0] * c1_pair + c2[0] * c0_pair) * inv_det,
                },
                .{
                    (c1[3] * s5 - c2[3] * s4 + c3[3] * s3) * inv_det,
                    (-c0[3] * s5 + c2[3] * s2 - c3[3] * s1) * inv_det,
                    (c0[3] * s4 - c1[3] * s2 + c3[3] * s0) * inv_det,
                    (-c0[3] * s3 + c1[3] * s1 - c2[3] * s0) * inv_det,
                },
                .{
                    (-c1[2] * s5 + c2[2] * s4 - c3[2] * s3) * inv_det,
                    (c0[2] * s5 - c2[2] * s2 + c3[2] * s1) * inv_det,
                    (-c0[2] * s4 + c1[2] * s2 - c3[2] * s0) * inv_det,
                    (c0[2] * s3 - c1[2] * s1 + c2[2] * s0) * inv_det,
                },
            },
        };
    }
};

test "Mat4 perspectiveRH_ZO maps near -> 0.0 and far -> 1.0" {
    const near: f32 = 0.1;
    const far: f32 = 100.0;
    const proj = Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), 16.0 / 9.0, near, far);

    const p_near = proj.mulVec4(Vec4.init(0, 0, -near, 1));
    const z_near = p_near.z / p_near.w;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), z_near, 1e-5);

    const p_far = proj.mulVec4(Vec4.init(0, 0, -far, 1));
    const z_far = p_far.z / p_far.w;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), z_far, 1e-5);
}

test "Mat4 fromTRS transforms point accurately" {
    const t = Mat4.fromTRS(
        Vec3.init(10, 0, 0),
        Quat.fromAxisAngle(Vec3.unit_y, std.math.pi * 0.5),
        Vec3.splat(2.0),
    );
    const out = t.mulVec4(Vec4.init(1, 0, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), out.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), out.y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), out.z, 1e-5);
}

test "Mat4 inverse satisfies M * M^-1 == I for perspective, ortho, and TRS" {
    const cases = [_]Mat4{
        Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), 16.0 / 9.0, 0.1, 250.0),
        Mat4.orthographicRH_ZO(-640.0, 640.0, -360.0, 360.0, -10.0, 100.0),
        Mat4.fromTRS(
            Vec3.init(3.5, -2.0, 7.25),
            Quat.fromAxisAngle(Vec3.init(1.0, 2.0, -0.5).normalize(), 0.75),
            Vec3.init(1.5, 2.0, 0.75),
        ),
    };

    for (cases) |m| {
        const inv = m.inverse().?;
        const prod = m.mul(inv);
        inline for (0..4) |c| {
            inline for (0..4) |r| {
                const expected: f32 = if (c == r) 1.0 else 0.0;
                try std.testing.expectApproxEqAbs(expected, prod.cols[c][r], 1e-4);
            }
        }
    }

    const singular = Mat4.scaling(Vec3.init(1.0, 0.0, 1.0));
    try std.testing.expect(singular.inverse() == null);
}
