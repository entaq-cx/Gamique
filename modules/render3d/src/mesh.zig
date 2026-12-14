//! 3D vertex format (`VertexPBR`) and procedural mesh generators (cube, plane, UV sphere).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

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

    /// Promotes a `MeshData` (`VertexPBR`) into a `PbrMeshData` (`PbrVertex`) with computed tangents.
    pub fn toPbrMeshData(self: *const MeshData, gpa: Allocator) !PbrMeshData {
        const verts = try gpa.alloc(PbrVertex, self.vertices.len);
        errdefer gpa.free(verts);
        const indices = try gpa.alloc(u32, self.indices.len);
        errdefer gpa.free(indices);

        for (self.vertices, 0..) |v, i| {
            verts[i] = .{
                .pos = v.pos.toArray(),
                .normal = v.normal.toArray(),
                .tangent = .{ 1, 0, 0, 1 },
                .uv = v.uv.toArray(),
                .color = .{ v.color.r, v.color.g, v.color.b, v.color.a },
                .joints = .{ 0, 0, 0, 0 },
                .weights = .{ 1, 0, 0, 0 },
            };
        }
        @memcpy(indices, self.indices);
        computeTangents(verts, indices);
        return .{
            .vertices = verts,
            .indices = indices,
            .bounds = self.bounds,
        };
    }
};

/// Milestone 0.4 full PBR + skeletal skinning vertex layout (88 bytes tightly packed).
pub const PbrVertex = extern struct {
    pos: [3]f32,
    normal: [3]f32,
    tangent: [4]f32 = .{ 1, 0, 0, 1 },
    uv: [2]f32 = .{ 0, 0 },
    color: [4]f32 = .{ 1, 1, 1, 1 },
    joints: [4]u16 = .{ 0, 0, 0, 0 },
    weights: [4]f32 = .{ 1, 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(PbrVertex) == 88);
    std.debug.assert(@offsetOf(PbrVertex, "pos") == 0);
    std.debug.assert(@offsetOf(PbrVertex, "normal") == 12);
    std.debug.assert(@offsetOf(PbrVertex, "tangent") == 24);
    std.debug.assert(@offsetOf(PbrVertex, "uv") == 40);
    std.debug.assert(@offsetOf(PbrVertex, "color") == 48);
    std.debug.assert(@offsetOf(PbrVertex, "joints") == 64);
    std.debug.assert(@offsetOf(PbrVertex, "weights") == 72);
}

pub const PbrMeshData = struct {
    vertices: []PbrVertex,
    indices: []u32,
    bounds: math.Aabb,

    pub fn deinit(self: *PbrMeshData, gpa: Allocator) void {
        gpa.free(self.vertices);
        gpa.free(self.indices);
        self.vertices = &.{};
        self.indices = &.{};
    }

    pub fn computeBounds(verts: []const PbrVertex) math.Aabb {
        if (verts.len == 0) return .{};
        var min_p = math.Vec3.fromArray(verts[0].pos);
        var max_p = min_p;
        for (verts[1..]) |v| {
            const p = math.Vec3.fromArray(v.pos);
            min_p = min_p.min(p);
            max_p = max_p.max(p);
        }
        return .{ .min = min_p, .max = max_p };
    }
};

/// Computes smooth, orthogonalized tangents and bitangent handedness (`w` = +1 or -1)
/// from triangle positions, normals, and UVs.
pub fn computeTangents(verts: []PbrVertex, indices: []const u32) void {
    if (verts.len == 0) return;
    for (verts) |*v| {
        v.tangent = .{ 0, 0, 0, 0 };
    }

    // Accumulate weighted face tangents & bitangents cleanly in-place using a fixed/stack or simple pass.
    // To avoid heap allocation, accumulate T in tangent.xyz and handedness vote in tangent.w.
    var i: usize = 0;
    while (i + 2 < indices.len) : (i += 3) {
        const idx0 = indices[i + 0];
        const idx1 = indices[i + 1];
        const idx2 = indices[i + 2];
        if (idx0 >= verts.len or idx1 >= verts.len or idx2 >= verts.len) continue;

        const p0 = math.Vec3.fromArray(verts[idx0].pos);
        const p1 = math.Vec3.fromArray(verts[idx1].pos);
        const p2 = math.Vec3.fromArray(verts[idx2].pos);

        const uv0 = verts[idx0].uv;
        const uv1 = verts[idx1].uv;
        const uv2 = verts[idx2].uv;

        const e1 = p1.sub(p0);
        const e2 = p2.sub(p0);
        const du1 = uv1[0] - uv0[0];
        const dv1 = uv1[1] - uv0[1];
        const du2 = uv2[0] - uv0[0];
        const dv2 = uv2[1] - uv0[1];

        const det = du1 * dv2 - du2 * dv1;
        if (@abs(det) < 1e-8) continue;
        const inv_det = 1.0 / det;

        const tx = (e1.x * dv2 - e2.x * dv1) * inv_det;
        const ty = (e1.y * dv2 - e2.y * dv1) * inv_det;
        const tz = (e1.z * dv2 - e2.z * dv1) * inv_det;

        const bx = (e2.x * du1 - e1.x * du2) * inv_det;
        const by = (e2.y * du1 - e1.y * du2) * inv_det;
        const bz = (e2.z * du1 - e1.z * du2) * inv_det;

        const t_vec = math.Vec3.init(tx, ty, tz);
        const b_vec = math.Vec3.init(bx, by, bz);

        for ([_]u32{ idx0, idx1, idx2 }) |vi| {
            verts[vi].tangent[0] += t_vec.x;
            verts[vi].tangent[1] += t_vec.y;
            verts[vi].tangent[2] += t_vec.z;
            const n = math.Vec3.fromArray(verts[vi].normal);
            const sign: f32 = if (n.cross(t_vec).dot(b_vec) < 0.0) -1.0 else 1.0;
            verts[vi].tangent[3] += sign;
        }
    }

    for (verts) |*v| {
        const n = math.Vec3.fromArray(v.normal).normalize();
        const t_raw = math.Vec3.init(v.tangent[0], v.tangent[1], v.tangent[2]);
        const t_ortho = t_raw.sub(n.scale(n.dot(t_raw)));
        const t_final = if (t_ortho.lengthSq() > 1e-8) t_ortho.normalize() else blk: {
            const up_ref = if (@abs(n.y) < 0.99) math.Vec3.unit_y else math.Vec3.unit_x;
            break :blk up_ref.cross(n).normalize();
        };
        const handedness: f32 = if (v.tangent[3] < 0.0) -1.0 else 1.0;
        v.tangent = .{ t_final.x, t_final.y, t_final.z, handedness };
    }
}

pub fn generatePbrCube(gpa: Allocator, size: f32) !PbrMeshData {
    var base = try generateCube(gpa, size);
    defer base.deinit(gpa);
    return base.toPbrMeshData(gpa);
}

pub fn generatePbrPlane(gpa: Allocator, width: f32, depth: f32) !PbrMeshData {
    var base = try generatePlane(gpa, width, depth);
    defer base.deinit(gpa);
    return base.toPbrMeshData(gpa);
}

pub fn generatePbrUvSphere(gpa: Allocator, radius: f32, rings: u32, sectors: u32) !PbrMeshData {
    var base = try generateUvSphere(gpa, radius, rings, sectors);
    defer base.deinit(gpa);
    return base.toPbrMeshData(gpa);
}

/// Generates an articulated 3-bone skinned column mesh along +Y (`[0, height]`)
/// for skeletal skinning verification and showcases.
pub fn generatePbrSkinnedColumn(gpa: Allocator, radius: f32, height: f32, segments_y: u32, sectors: u32) !PbrMeshData {
    const sy = @max(segments_y, 6);
    const sc = @max(sectors, 8);
    const vert_count = (sy + 1) * (sc + 1);
    const idx_count = sy * sc * 6;

    const verts = try gpa.alloc(PbrVertex, vert_count);
    errdefer gpa.free(verts);
    const indices = try gpa.alloc(u32, idx_count);
    errdefer gpa.free(indices);

    var vi: usize = 0;
    for (0..sy + 1) |y_i| {
        const fy = @as(f32, @floatFromInt(y_i)) / @as(f32, @floatFromInt(sy));
        const y = fy * height;

        // Smooth 3-bone skin weights across [0, 0.5, 1.0]
        var j0: u16 = 0;
        var j1: u16 = 1;
        var w0: f32 = 1.0;
        var w1: f32 = 0.0;
        if (fy <= 0.5) {
            j0 = 0;
            j1 = 1;
            w1 = std.math.clamp(fy * 2.0, 0.0, 1.0);
            w0 = 1.0 - w1;
        } else {
            j0 = 1;
            j1 = 2;
            w1 = std.math.clamp((fy - 0.5) * 2.0, 0.0, 1.0);
            w0 = 1.0 - w1;
        }

        for (0..sc + 1) |s_i| {
            const fu = @as(f32, @floatFromInt(s_i)) / @as(f32, @floatFromInt(sc));
            const theta = fu * std.math.tau;
            const nx = @cos(theta);
            const nz = @sin(theta);
            verts[vi] = .{
                .pos = .{ nx * radius, y, nz * radius },
                .normal = .{ nx, 0.0, nz },
                .uv = .{ fu * 2.0, fy * 2.0 },
                .color = .{ 1, 1, 1, 1 },
                .joints = .{ j0, j1, 0, 0 },
                .weights = .{ w0, w1, 0.0, 0.0 },
            };
            vi += 1;
        }
    }

    var ii: usize = 0;
    const stride = sc + 1;
    for (0..sy) |y_i| {
        for (0..sc) |s_i| {
            const a: u32 = @intCast(y_i * stride + s_i);
            const b: u32 = @intCast((y_i + 1) * stride + s_i);
            const c: u32 = @intCast((y_i + 1) * stride + s_i + 1);
            const d: u32 = @intCast(y_i * stride + s_i + 1);
            indices[ii + 0] = a;
            indices[ii + 1] = b;
            indices[ii + 2] = d;
            indices[ii + 3] = d;
            indices[ii + 4] = b;
            indices[ii + 5] = c;
            ii += 6;
        }
    }

    computeTangents(verts, indices);
    return .{
        .vertices = verts,
        .indices = indices,
        .bounds = .{
            .min = math.Vec3.init(-radius, 0.0, -radius),
            .max = math.Vec3.init(radius, height, radius),
        },
    };
}

/// Handle referencing a sub-mesh stored inside a unified `GeometryPool`.
pub const MeshSlice = struct {
    vertex_offset: i32 = 0,
    first_index: u32 = 0,
    index_count: u32 = 0,
    bounds: math.Aabb = .{},
};

/// Unified vertex/index buffer pool enabling single-bind GPU-driven indirect drawing.
pub const GeometryPool = struct {
    gpa: Allocator,
    cpu_vertices: std.ArrayList(PbrVertex) = .empty,
    cpu_indices: std.ArrayList(u32) = .empty,
    vertex_buffer: rhi.BufferHandle = .invalid,
    index_buffer: rhi.BufferHandle = .invalid,
    gpu_vertex_capacity: usize = 0,
    gpu_index_capacity: usize = 0,
    dirty_vertex_start: usize = 0,
    dirty_index_start: usize = 0,

    pub fn init(gpa: Allocator) GeometryPool {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *GeometryPool, device: *rhi.Device) void {
        if (self.vertex_buffer.isValid()) {
            device.destroyBuffer(self.vertex_buffer);
            self.vertex_buffer = .invalid;
        }
        if (self.index_buffer.isValid()) {
            device.destroyBuffer(self.index_buffer);
            self.index_buffer = .invalid;
        }
        self.cpu_vertices.deinit(self.gpa);
        self.cpu_indices.deinit(self.gpa);
    }

    pub fn appendMesh(self: *GeometryPool, data: *const PbrMeshData) !MeshSlice {
        const v_base = self.cpu_vertices.items.len;
        const i_base = self.cpu_indices.items.len;
        try self.cpu_vertices.appendSlice(self.gpa, data.vertices);
        errdefer self.cpu_vertices.shrinkRetainingCapacity(v_base);
        try self.cpu_indices.appendSlice(self.gpa, data.indices);

        return .{
            .vertex_offset = @intCast(v_base),
            .first_index = @intCast(i_base),
            .index_count = @intCast(data.indices.len),
            .bounds = data.bounds,
        };
    }

    pub fn uploadIfDirty(self: *GeometryPool, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        const v_count = self.cpu_vertices.items.len;
        const i_count = self.cpu_indices.items.len;
        if (v_count == 0 or i_count == 0) return;

        var full_vb_upload = false;
        if (!self.vertex_buffer.isValid() or v_count > self.gpu_vertex_capacity) {
            const new_cap = @max(v_count, @max(self.gpu_vertex_capacity * 2, 1024));
            const new_vb = try device.createBuffer(.{
                .size = @intCast(new_cap * @sizeOf(PbrVertex)),
                .usage = .{ .vertex = true },
                .label = "render3d.geometry_pool_vb",
            });
            if (self.vertex_buffer.isValid()) device.destroyBuffer(self.vertex_buffer);
            self.vertex_buffer = new_vb;
            self.gpu_vertex_capacity = new_cap;
            self.dirty_vertex_start = 0;
            full_vb_upload = true;
        }

        var full_ib_upload = false;
        if (!self.index_buffer.isValid() or i_count > self.gpu_index_capacity) {
            const new_cap = @max(i_count, @max(self.gpu_index_capacity * 2, 2048));
            const new_ib = try device.createBuffer(.{
                .size = @intCast(new_cap * @sizeOf(u32)),
                .usage = .{ .index = true },
                .label = "render3d.geometry_pool_ib",
            });
            if (self.index_buffer.isValid()) device.destroyBuffer(self.index_buffer);
            self.index_buffer = new_ib;
            self.gpu_index_capacity = new_cap;
            self.dirty_index_start = 0;
            full_ib_upload = true;
        }

        if (self.dirty_vertex_start < v_count) {
            const bytes = std.mem.sliceAsBytes(self.cpu_vertices.items[self.dirty_vertex_start..v_count]);
            const offset: u32 = @intCast(self.dirty_vertex_start * @sizeOf(PbrVertex));
            try copy_pass.uploadBufferWithCycle(self.vertex_buffer, offset, bytes, full_vb_upload);
            self.dirty_vertex_start = v_count;
        }

        if (self.dirty_index_start < i_count) {
            const bytes = std.mem.sliceAsBytes(self.cpu_indices.items[self.dirty_index_start..i_count]);
            const offset: u32 = @intCast(self.dirty_index_start * @sizeOf(u32));
            try copy_pass.uploadBufferWithCycle(self.index_buffer, offset, bytes, full_ib_upload);
            self.dirty_index_start = i_count;
        }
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

test "PbrVertex tangent computation and GeometryPool batch upload" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var cube = try generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    for (cube.vertices) |v| {
        const n = math.Vec3.fromArray(v.normal);
        const t = math.Vec3.init(v.tangent[0], v.tangent[1], v.tangent[2]);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), t.length(), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), n.dot(t), 1e-4);
    }

    var col = try generatePbrSkinnedColumn(std.testing.allocator, 0.5, 2.0, 6, 8);
    defer col.deinit(std.testing.allocator);
    try std.testing.expect(col.vertices.len > 0);
    try std.testing.expect(col.indices.len > 0);

    var pool = GeometryPool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    const s1 = try pool.appendMesh(&cube);
    const s2 = try pool.appendMesh(&col);
    try std.testing.expectEqual(@as(i32, 0), s1.vertex_offset);
    try std.testing.expectEqual(@as(i32, @intCast(cube.vertices.len)), s2.vertex_offset);
    try std.testing.expectEqual(@as(u32, @intCast(cube.indices.len)), s2.first_index);

    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try pool.uploadIfDirty(&dev, &cp);
    cp.end();
    try dev.submit(&cmd);
    try std.testing.expect(pool.vertex_buffer.isValid());
    try std.testing.expect(pool.index_buffer.isValid());
}

test "computeTangents computes accurate handedness for standard, mirrored, and degenerate UVs" {
    // 1. Standard UV orientation -> +1 handedness
    var std_verts = [_]PbrVertex{
        .{ .pos = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 0, 0 } },
        .{ .pos = .{ 1, 0, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ 0, 1, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 0, 1 } },
    };
    const tri = [_]u32{ 0, 1, 2 };
    computeTangents(&std_verts, &tri);
    for (std_verts) |v| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), v.tangent[3], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), v.tangent[0], 1e-5);
    }

    // 2. Single mirrored-UV triangle -> -1 handedness (previously masked by +1 init bias)
    var mir_verts = [_]PbrVertex{
        .{ .pos = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ 1, 0, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 0, 0 } },
        .{ .pos = .{ 0, 1, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 1, 1 } },
    };
    computeTangents(&mir_verts, &tri);
    for (mir_verts) |v| {
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), v.tangent[3], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), v.tangent[0], 1e-5);
    }

    // 3. Degenerate UVs -> orthogonal fallback tangent with +1 handedness
    var deg_verts = [_]PbrVertex{
        .{ .pos = .{ 0, 0, 0 }, .normal = .{ 0, 1, 0 }, .uv = .{ 0, 0 } },
        .{ .pos = .{ 1, 0, 0 }, .normal = .{ 0, 1, 0 }, .uv = .{ 0, 0 } },
        .{ .pos = .{ 0, 0, 1 }, .normal = .{ 0, 1, 0 }, .uv = .{ 0, 0 } },
    };
    computeTangents(&deg_verts, &tri);
    for (deg_verts) |v| {
        const n = math.Vec3.fromArray(v.normal);
        const t = math.Vec3.init(v.tangent[0], v.tangent[1], v.tangent[2]);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), t.length(), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), n.dot(t), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), v.tangent[3], 1e-5);
    }
}
