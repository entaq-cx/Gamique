//! GPU-layout-compatible (`extern struct`) 2D, 3D, and SIMD-accelerated 4D vectors.

const std = @import("std");

pub const Simd4 = @Vector(4, f32);

pub const Vec2 = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,

    pub const zero: Vec2 = .{ .x = 0, .y = 0 };
    pub const one: Vec2 = .{ .x = 1, .y = 1 };
    pub const unit_x: Vec2 = .{ .x = 1, .y = 0 };
    pub const unit_y: Vec2 = .{ .x = 0, .y = 1 };

    pub inline fn init(x: f32, y: f32) Vec2 {
        return .{ .x = x, .y = y };
    }

    pub inline fn splat(v: f32) Vec2 {
        return .{ .x = v, .y = v };
    }

    pub inline fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub inline fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub inline fn mul(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x * b.x, .y = a.y * b.y };
    }

    pub inline fn scale(a: Vec2, s: f32) Vec2 {
        return .{ .x = a.x * s, .y = a.y * s };
    }

    pub inline fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }

    pub inline fn lengthSq(a: Vec2) f32 {
        return a.dot(a);
    }

    pub inline fn length(a: Vec2) f32 {
        return @sqrt(a.lengthSq());
    }

    pub inline fn normalize(a: Vec2) Vec2 {
        const len = a.length();
        if (len <= 1e-6) return Vec2.zero;
        return a.scale(1.0 / len);
    }

    pub inline fn lerp(a: Vec2, b: Vec2, t: f32) Vec2 {
        return .{
            .x = a.x + (b.x - a.x) * t,
            .y = a.y + (b.y - a.y) * t,
        };
    }

    pub inline fn perp(a: Vec2) Vec2 {
        return .{ .x = -a.y, .y = a.x };
    }

    pub inline fn cross(a: Vec2, b: Vec2) f32 {
        return a.x * b.y - a.y * b.x;
    }

    pub inline fn distance(a: Vec2, b: Vec2) f32 {
        return a.sub(b).length();
    }

    pub inline fn rotate(a: Vec2, radians: f32) Vec2 {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{
            .x = a.x * c - a.y * s,
            .y = a.x * s + a.y * c,
        };
    }

    pub inline fn toArray(a: Vec2) [2]f32 {
        return .{ a.x, a.y };
    }
};

pub const Vec3 = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,

    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    pub const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };
    pub const unit_x: Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    pub const unit_y: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    pub const unit_z: Vec3 = .{ .x = 0, .y = 0, .z = 1 };
    pub const up: Vec3 = unit_y;
    pub const right: Vec3 = unit_x;
    pub const forward: Vec3 = .{ .x = 0, .y = 0, .z = -1 }; // Right-handed forward

    pub inline fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub inline fn splat(v: f32) Vec3 {
        return .{ .x = v, .y = v, .z = v };
    }

    pub inline fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub inline fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    pub inline fn mul(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }

    pub inline fn scale(a: Vec3, s: f32) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }

    pub inline fn neg(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }

    pub inline fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub inline fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    pub inline fn lengthSq(a: Vec3) f32 {
        return a.dot(a);
    }

    pub inline fn length(a: Vec3) f32 {
        return @sqrt(a.lengthSq());
    }

    pub inline fn normalize(a: Vec3) Vec3 {
        const len = a.length();
        if (len <= 1e-6) return Vec3.zero;
        return a.scale(1.0 / len);
    }

    pub inline fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return .{
            .x = a.x + (b.x - a.x) * t,
            .y = a.y + (b.y - a.y) * t,
            .z = a.z + (b.z - a.z) * t,
        };
    }

    pub inline fn min(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .z = @min(a.z, b.z) };
    }

    pub inline fn max(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @max(a.x, b.x), .y = @max(a.y, b.y), .z = @max(a.z, b.z) };
    }

    pub inline fn extend(a: Vec3, w: f32) Vec4 {
        return .{ .x = a.x, .y = a.y, .z = a.z, .w = w };
    }

    pub inline fn toArray(a: Vec3) [3]f32 {
        return .{ a.x, a.y, a.z };
    }

    pub inline fn fromArray(a: [3]f32) Vec3 {
        return .{ .x = a[0], .y = a[1], .z = a[2] };
    }
};

pub const Vec4 = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
    w: f32 = 0.0,

    pub const zero: Vec4 = .{ .x = 0, .y = 0, .z = 0, .w = 0 };
    pub const one: Vec4 = .{ .x = 1, .y = 1, .z = 1, .w = 1 };

    pub inline fn init(x: f32, y: f32, z: f32, w: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub inline fn toSimd(a: Vec4) Simd4 {
        return .{ a.x, a.y, a.z, a.w };
    }

    pub inline fn fromSimd(v: Simd4) Vec4 {
        return .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] };
    }

    pub inline fn add(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.toSimd() + b.toSimd());
    }

    pub inline fn sub(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.toSimd() - b.toSimd());
    }

    pub inline fn mul(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.toSimd() * b.toSimd());
    }

    pub inline fn scale(a: Vec4, s: f32) Vec4 {
        return fromSimd(a.toSimd() * @as(Simd4, @splat(s)));
    }

    pub inline fn dot(a: Vec4, b: Vec4) f32 {
        return @reduce(.Add, a.toSimd() * b.toSimd());
    }

    pub inline fn length(a: Vec4) f32 {
        return @sqrt(a.dot(a));
    }

    pub inline fn normalize(a: Vec4) Vec4 {
        const len = a.length();
        if (len <= 1e-6) return Vec4.zero;
        return a.scale(1.0 / len);
    }

    pub inline fn xyz(a: Vec4) Vec3 {
        return .{ .x = a.x, .y = a.y, .z = a.z };
    }
};

test "Vec3 cross product obeys right-hand rule" {
    const c = Vec3.unit_x.cross(Vec3.unit_y);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), c.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), c.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), c.z, 1e-6);
}

test "Vec4 SIMD arithmetic and dot product" {
    const a = Vec4.init(1, 2, 3, 4);
    const b = Vec4.init(5, 6, 7, 8);
    try std.testing.expectApproxEqAbs(@as(f32, 70.0), a.dot(b), 1e-5);
    const sum = a.add(b);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), sum.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), sum.w, 1e-5);
}
