//! 3D vertex format (`VertexPBR`) and procedural mesh generators (cube, plane, UV sphere).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");

/// Standard 3D PBR-ready vertex layout (48 bytes tightly packed, GPU ABI compatible).
pub const VertexPBR = extern struct {
    pos: math.Vec3,
    normal: math.Vec3,
    uv: math.Vec2,
    color: math.Color = math.Color.white,
};

comptime {
    std.debug.assert(@sizeOf(VertexPBR) == 48);
    std.debug.assert(@offsetOf(VertexPBR, "pos") == 0);
    std.debug.assert(@offsetOf(VertexPBR, "normal") == 12);
    std.debug.assert(@offsetOf(VertexPBR, "uv") == 24);
    std.debug.assert(@offsetOf(VertexPBR, "color") == 32);
}

pub const MeshData = struct {
    vertices: []VertexPBR,
    indices: []u32,
    bounds: math.Aabb,

    pub fn deinit(self: *MeshData, gpa: Allocator) void {
        gpa.free(self.vertices);
        gpa.free(self.indices);
        self.vertices = &.{};
        self.indices = &.{};
    }

    pub fn computeBounds(verts: []const VertexPBR) math.Aabb {
        if (verts.len == 0) return .{};
        var min_p = verts[0].pos;
        var max_p = verts[0].pos;
        for (verts[1..]) |v| {
            min_p = min_p.min(v.pos);
            max_p = max_p.max(v.pos);
        }
        return .{ .min = min_p, .max = max_p };
    }
};

/// Generates a unit-normal, CCW outward-facing cube centered at the origin.
pub fn generateCube(gpa: Allocator, size: f32) !MeshData {
    const h = size * 0.5;

    const Face = struct {
        n: math.Vec3,
        c: math.Color,
        p: [4]math.Vec3,
    };

    const faces = [_]Face{
        // +Z Front
        .{
            .n = math.Vec3.init(0, 0, 1),
            .c = math.Color.rgb(0.95, 0.96, 1.0),
            .p = .{ math.Vec3.init(-h, -h, h), math.Vec3.init(h, -h, h), math.Vec3.init(h, h, h), math.Vec3.init(-h, h, h) },
        },
        // -Z Back
        .{
            .n = math.Vec3.init(0, 0, -1),
            .c = math.Color.rgb(0.88, 0.92, 0.98),
            .p = .{ math.Vec3.init(h, -h, -h), math.Vec3.init(-h, -h, -h), math.Vec3.init(-h, h, -h), math.Vec3.init(h, h, -h) },
        },
        // +X Right
        .{
            .n = math.Vec3.init(1, 0, 0),
            .c = math.Color.rgb(0.92, 0.95, 1.0),
            .p = .{ math.Vec3.init(h, -h, h), math.Vec3.init(h, -h, -h), math.Vec3.init(h, h, -h), math.Vec3.init(h, h, h) },
        },
        // -X Left
        .{
            .n = math.Vec3.init(-1, 0, 0),
            .c = math.Color.rgb(0.86, 0.90, 0.96),
            .p = .{ math.Vec3.init(-h, -h, -h), math.Vec3.init(-h, -h, h), math.Vec3.init(-h, h, h), math.Vec3.init(-h, h, -h) },
        },
        // +Y Top
        .{
            .n = math.Vec3.init(0, 1, 0),
            .c = math.Color.white,
            .p = .{ math.Vec3.init(-h, h, h), math.Vec3.init(h, h, h), math.Vec3.init(h, h, -h), math.Vec3.init(-h, h, -h) },
        },
        // -Y Bottom
        .{
            .n = math.Vec3.init(0, -1, 0),
            .c = math.Color.rgb(0.75, 0.80, 0.88),
            .p = .{ math.Vec3.init(-h, -h, -h), math.Vec3.init(h, -h, -h), math.Vec3.init(h, -h, h), math.Vec3.init(-h, -h, h) },
        },
    };

    const uvs = [_]math.Vec2{
        math.Vec2.init(0, 1),
        math.Vec2.init(1, 1),
        math.Vec2.init(1, 0),
        math.Vec2.init(0, 0),
    };

    const verts = try gpa.alloc(VertexPBR, 24);
    errdefer gpa.free(verts);
    const indices = try gpa.alloc(u32, 36);
    errdefer gpa.free(indices);

    for (faces, 0..) |face, fi| {
        const vbase: u32 = @intCast(fi * 4);
        for (0..4) |vi| {
            verts[vbase + vi] = .{
                .pos = face.p[vi],
                .normal = face.n,
                .uv = uvs[vi],
                .color = face.c,
            };
        }
        const ibase = fi * 6;
        indices[ibase + 0] = vbase + 0;
        indices[ibase + 1] = vbase + 1;
        indices[ibase + 2] = vbase + 2;
        indices[ibase + 3] = vbase + 0;
        indices[ibase + 4] = vbase + 2;
        indices[ibase + 5] = vbase + 3;
    }

    return .{
        .vertices = verts,
        .indices = indices,
        .bounds = math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.splat(h)),
    };
}

/// Generates an XZ ground plane centered at the origin with +Y normal.
pub fn generatePlane(gpa: Allocator, width: f32, depth: f32) !MeshData {
    const hw = width * 0.5;
    const hd = depth * 0.5;

    const verts = try gpa.alloc(VertexPBR, 4);
    errdefer gpa.free(verts);
    const indices = try gpa.alloc(u32, 6);
    errdefer gpa.free(indices);

    verts[0] = .{ .pos = math.Vec3.init(-hw, 0, hd), .normal = math.Vec3.up, .uv = math.Vec2.init(0, 1) };
    verts[1] = .{ .pos = math.Vec3.init(hw, 0, hd), .normal = math.Vec3.up, .uv = math.Vec2.init(1, 1) };
    verts[2] = .{ .pos = math.Vec3.init(hw, 0, -hd), .normal = math.Vec3.up, .uv = math.Vec2.init(1, 0) };
    verts[3] = .{ .pos = math.Vec3.init(-hw, 0, -hd), .normal = math.Vec3.up, .uv = math.Vec2.init(0, 0) };

    indices[0] = 0;
    indices[1] = 1;
    indices[2] = 2;
    indices[3] = 0;
    indices[4] = 2;
    indices[5] = 3;

    return .{
        .vertices = verts,
        .indices = indices,
        .bounds = .{
            .min = math.Vec3.init(-hw, -0.01, -hd),
            .max = math.Vec3.init(hw, 0.01, hd),
        },
    };
}

/// Generates a smooth-normal UV sphere centered at the origin.
pub fn generateUvSphere(gpa: Allocator, radius: f32, rings: u32, sectors: u32) !MeshData {
    const r_count = @max(rings, 4);
    const s_count = @max(sectors, 6);

    const vert_count = (r_count + 1) * (s_count + 1);
    const idx_count = r_count * s_count * 6;

    const verts = try gpa.alloc(VertexPBR, vert_count);
    errdefer gpa.free(verts);
    const indices = try gpa.alloc(u32, idx_count);
    errdefer gpa.free(indices);

    var vi: usize = 0;
    for (0..r_count + 1) |r| {
        const v_frac = @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(r_count));
        const phi = v_frac * std.math.pi;
        const sin_phi = @sin(phi);
        const cos_phi = @cos(phi);

        for (0..s_count + 1) |s| {
            const u_frac = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(s_count));
            const theta = u_frac * std.math.tau;
            const n = math.Vec3.init(sin_phi * @cos(theta), cos_phi, sin_phi * @sin(theta));
            verts[vi] = .{
                .pos = n.scale(radius),
                .normal = n,
                .uv = math.Vec2.init(u_frac, v_frac),
            };
            vi += 1;
        }
    }

    var ii: usize = 0;
    const stride = s_count + 1;
    for (0..r_count) |r| {
        for (0..s_count) |s| {
            const a: u32 = @intCast(r * stride + s);
            const b: u32 = @intCast((r + 1) * stride + s);
            const c: u32 = @intCast((r + 1) * stride + s + 1);
            const d: u32 = @intCast(r * stride + s + 1);
            indices[ii + 0] = a;
            indices[ii + 1] = d;
            indices[ii + 2] = b;
            indices[ii + 3] = d;
            indices[ii + 4] = c;
            indices[ii + 5] = b;
            ii += 6;
        }
    }

    return .{
        .vertices = verts,
        .indices = indices,
        .bounds = math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.splat(radius)),
    };
}

test "Procedural cube, plane, and UV sphere generate valid geometry and bounds" {
    var cube = try generateCube(std.testing.allocator, 2.0);
    defer cube.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 24), cube.vertices.len);
    try std.testing.expectEqual(@as(usize, 36), cube.indices.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cube.bounds.max.x, 1e-5);

    var plane = try generatePlane(std.testing.allocator, 10.0, 10.0);
    defer plane.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 6), plane.indices.len);

    var sphere = try generateUvSphere(std.testing.allocator, 1.5, 8, 12);
    defer sphere.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 8 * 12 * 6), sphere.indices.len);
    for (sphere.indices) |idx| {
        try std.testing.expect(idx < sphere.vertices.len);
    }
}
