//! Immediate-mode 2D and 3D debug draw overlay (lines, boxes, circles,
//! spheres, grids, axes, polygons, and wireframe camera frustums).
//!
//! Uses retained-capacity CPU vertex buffers and a single dynamic GPU vertex
//! buffer per dimension (`2D` / `3D`) with zero steady-state heap allocations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

pub const DebugVertex = extern struct {
    pos: [3]f32,
    color: math.Color,
};

comptime {
    std.debug.assert(@sizeOf(DebugVertex) == 28);
}

pub const DebugUniform = extern struct {
    view_proj: math.Mat4,
};

pub const ShaderBundle = struct {
    vertex: rhi.ShaderDesc,
    fragment: rhi.ShaderDesc,
};

pub const DebugDraw = struct {
    gpa: Allocator,

    vb_2d: rhi.BufferHandle = .invalid,
    cap_2d: u32 = 0,
    vb_3d: rhi.BufferHandle = .invalid,
    cap_3d: u32 = 0,

    vs: rhi.ShaderHandle = .invalid,
    fs: rhi.ShaderHandle = .invalid,
    pipeline_2d: rhi.PipelineHandle = .invalid,
    pipeline_3d: rhi.PipelineHandle = .invalid,

    target_2d_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_2d_depth_format: ?rhi.TextureFormat = null,
    target_2d_sample_count: rhi.SampleCount = .x1,

    target_3d_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_3d_depth_format: rhi.TextureFormat = .d32_float,
    target_3d_sample_count: rhi.SampleCount = .x1,

    verts_2d: std.ArrayList(DebugVertex) = .empty,
    verts_3d: std.ArrayList(DebugVertex) = .empty,

    pub const max_grid_lines_per_axis: usize = 4096;

    pub const vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(DebugVertex, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(DebugVertex, "color") },
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?ShaderBundle) !DebugDraw {
        var self: DebugDraw = .{
            .gpa = gpa,
            .target_2d_color_format = device.swapchainFormat(),
            .target_3d_color_format = device.swapchainFormat(),
            .target_3d_depth_format = device.depthFormat(),
        };
        errdefer self.deinit(device);

        try self.ensureBuffer2D(device, 2048);
        try self.ensureBuffer3D(device, 2048);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }
        return self;
    }

    pub fn deinit(self: *DebugDraw, device: *rhi.Device) void {
        self.destroyPipelines(device);
        if (self.vs.isValid()) {
            device.destroyShader(self.vs);
            self.vs = .invalid;
        }
        if (self.fs.isValid()) {
            device.destroyShader(self.fs);
            self.fs = .invalid;
        }
        if (self.vb_2d.isValid()) {
            device.destroyBuffer(self.vb_2d);
            self.vb_2d = .invalid;
            self.cap_2d = 0;
        }
        if (self.vb_3d.isValid()) {
            device.destroyBuffer(self.vb_3d);
            self.vb_3d = .invalid;
            self.cap_3d = 0;
        }

        self.verts_2d.deinit(self.gpa);
        self.verts_3d.deinit(self.gpa);
    }

    fn destroyPipelines(self: *DebugDraw, device: *rhi.Device) void {
        if (self.pipeline_2d.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_2d);
            self.pipeline_2d = .invalid;
        }
        if (self.pipeline_3d.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_3d);
            self.pipeline_3d = .invalid;
        }
    }

    pub fn setShaders(self: *DebugDraw, device: *rhi.Device, bundle: ShaderBundle) !void {
        const new_vs = try device.createShader(bundle.vertex);
        errdefer device.destroyShader(new_vs);

        const new_fs = try device.createShader(bundle.fragment);
        errdefer device.destroyShader(new_fs);

        const new_p2d = try buildPipeline2D(
            device,
            new_vs,
            new_fs,
            self.target_2d_color_format,
            self.target_2d_depth_format,
            self.target_2d_sample_count,
        );
        errdefer device.destroyGraphicsPipeline(new_p2d);

        const new_p3d = try buildPipeline3D(
            device,
            new_vs,
            new_fs,
            self.target_3d_color_format,
            self.target_3d_depth_format,
            self.target_3d_sample_count,
        );

        self.destroyPipelines(device);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = new_vs;
        self.fs = new_fs;
        self.pipeline_2d = new_p2d;
        self.pipeline_3d = new_p3d;
    }

    pub fn configure2DTarget(
        self: *DebugDraw,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !void {
        if (color_format == self.target_2d_color_format and
            depth_format == self.target_2d_depth_format and
            sample_count == self.target_2d_sample_count)
        {
            return;
        }
        device.waitIdle();
        if (self.vs.isValid() and self.fs.isValid()) {
            const new_p2d = try buildPipeline2D(device, self.vs, self.fs, color_format, depth_format, sample_count);
            if (self.pipeline_2d.isValid()) device.destroyGraphicsPipeline(self.pipeline_2d);
            self.pipeline_2d = new_p2d;
        }
        self.target_2d_color_format = color_format;
        self.target_2d_depth_format = depth_format;
        self.target_2d_sample_count = sample_count;
    }

    pub fn configure3DTarget(
        self: *DebugDraw,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !void {
        if (color_format == self.target_3d_color_format and
            depth_format == self.target_3d_depth_format and
            sample_count == self.target_3d_sample_count)
        {
            return;
        }
        device.waitIdle();
        if (self.vs.isValid() and self.fs.isValid()) {
            const new_p3d = try buildPipeline3D(device, self.vs, self.fs, color_format, depth_format, sample_count);
            if (self.pipeline_3d.isValid()) device.destroyGraphicsPipeline(self.pipeline_3d);
            self.pipeline_3d = new_p3d;
        }
        self.target_3d_color_format = color_format;
        self.target_3d_depth_format = depth_format;
        self.target_3d_sample_count = sample_count;
    }

    fn buildPipeline2D(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !rhi.PipelineHandle {
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(DebugVertex), .input_rate = .vertex },
        };
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .line_list,
            .cull_mode = .none,
            .sample_count = sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .alpha_blend,
            .label = "debug_draw.pipeline_2d",
        });
    }

    fn buildPipeline3D(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !rhi.PipelineHandle {
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(DebugVertex), .input_rate = .vertex },
        };
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .line_list,
            .cull_mode = .none,
            .sample_count = sample_count,
            .depth_test = true,
            .depth_write = false,
            .depth_compare = .less_or_equal,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .alpha_blend,
            .label = "debug_draw.pipeline_3d",
        });
    }

    fn ensureBuffer2D(self: *DebugDraw, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.cap_2d) return;
        const doubled = std.math.mul(u32, self.cap_2d, 2) catch needed;
        const new_cap = @max(needed, @max(doubled, 2048));
        const byte_size = std.math.mul(u32, new_cap, @sizeOf(DebugVertex)) catch return rhi.Error.ResourceCreationFailed;
        const new_vb = try device.createBuffer(.{
            .size = byte_size,
            .usage = .{ .vertex = true },
            .label = "debug_draw.vb_2d",
        });
        if (self.vb_2d.isValid()) device.destroyBuffer(self.vb_2d);
        self.vb_2d = new_vb;
        self.cap_2d = new_cap;
    }

    fn ensureBuffer3D(self: *DebugDraw, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.cap_3d) return;
        const doubled = std.math.mul(u32, self.cap_3d, 2) catch needed;
        const new_cap = @max(needed, @max(doubled, 2048));
        const byte_size = std.math.mul(u32, new_cap, @sizeOf(DebugVertex)) catch return rhi.Error.ResourceCreationFailed;
        const new_vb = try device.createBuffer(.{
            .size = byte_size,
            .usage = .{ .vertex = true },
            .label = "debug_draw.vb_3d",
        });
        if (self.vb_3d.isValid()) device.destroyBuffer(self.vb_3d);
        self.vb_3d = new_vb;
        self.cap_3d = new_cap;
    }

    pub fn beginFrame(self: *DebugDraw) void {
        self.verts_2d.clearRetainingCapacity();
        self.verts_3d.clearRetainingCapacity();
    }

    pub inline fn vertexCount2D(self: *const DebugDraw) usize {
        return self.verts_2d.items.len;
    }

    pub inline fn vertexCount3D(self: *const DebugDraw) usize {
        return self.verts_3d.items.len;
    }

    pub inline fn lineCount2D(self: *const DebugDraw) usize {
        return self.verts_2d.items.len / 2;
    }

    pub inline fn lineCount3D(self: *const DebugDraw) usize {
        return self.verts_3d.items.len / 2;
    }

    // -----------------------------------------------------------------------
    // 2D Immediate-Mode Primitives
    // -----------------------------------------------------------------------

    pub fn line2D(self: *DebugDraw, a: math.Vec2, b: math.Vec2, color: math.Color) void {
        self.verts_2d.appendSlice(self.gpa, &.{
            .{ .pos = .{ a.x, a.y, 0.0 }, .color = color },
            .{ .pos = .{ b.x, b.y, 0.0 }, .color = color },
        }) catch return;
    }

    pub fn rect2D(self: *DebugDraw, rect: math.Rect, color: math.Color) void {
        const tl = math.Vec2.init(rect.x, rect.y);
        const tr = math.Vec2.init(rect.x + rect.w, rect.y);
        const br = math.Vec2.init(rect.x + rect.w, rect.y + rect.h);
        const bl = math.Vec2.init(rect.x, rect.y + rect.h);
        self.line2D(tl, tr, color);
        self.line2D(tr, br, color);
        self.line2D(br, bl, color);
        self.line2D(bl, tl, color);
    }

    pub fn rectRotated2D(self: *DebugDraw, center: math.Vec2, size: math.Vec2, rotation_rad: f32, color: math.Color) void {
        const hw = size.x * 0.5;
        const hh = size.y * 0.5;
        const c0 = center.add(math.Vec2.init(-hw, -hh).rotate(rotation_rad));
        const c1 = center.add(math.Vec2.init(hw, -hh).rotate(rotation_rad));
        const c2 = center.add(math.Vec2.init(hw, hh).rotate(rotation_rad));
        const c3 = center.add(math.Vec2.init(-hw, hh).rotate(rotation_rad));
        self.line2D(c0, c1, color);
        self.line2D(c1, c2, color);
        self.line2D(c2, c3, color);
        self.line2D(c3, c0, color);
    }

    pub fn circle2D(self: *DebugDraw, center: math.Vec2, radius: f32, segments: u32, color: math.Color) void {
        const segs = @max(segments, 3);
        const step = std.math.tau / @as(f32, @floatFromInt(segs));
        var prev = math.Vec2.init(center.x + radius, center.y);
        for (1..segs + 1) |i| {
            const ang = @as(f32, @floatFromInt(i)) * step;
            const next = math.Vec2.init(center.x + @cos(ang) * radius, center.y + @sin(ang) * radius);
            self.line2D(prev, next, color);
            prev = next;
        }
    }

    pub fn arc2D(
        self: *DebugDraw,
        center: math.Vec2,
        radius: f32,
        start_angle: f32,
        end_angle: f32,
        segments: u32,
        color: math.Color,
    ) void {
        const segs = @max(segments, 2);
        const span = end_angle - start_angle;
        const step = span / @as(f32, @floatFromInt(segs));
        var prev = math.Vec2.init(
            center.x + @cos(start_angle) * radius,
            center.y + @sin(start_angle) * radius,
        );
        for (1..segs + 1) |i| {
            const ang = start_angle + @as(f32, @floatFromInt(i)) * step;
            const next = math.Vec2.init(center.x + @cos(ang) * radius, center.y + @sin(ang) * radius);
            self.line2D(prev, next, color);
            prev = next;
        }
    }

    pub fn polygon2D(self: *DebugDraw, pts: []const math.Vec2, closed: bool, color: math.Color) void {
        if (pts.len < 2) return;
        for (0..pts.len - 1) |i| {
            self.line2D(pts[i], pts[i + 1], color);
        }
        if (closed and pts.len > 2) {
            self.line2D(pts[pts.len - 1], pts[0], color);
        }
    }

    pub fn cross2D(self: *DebugDraw, center: math.Vec2, half_size: f32, color: math.Color) void {
        self.line2D(math.Vec2.init(center.x - half_size, center.y), math.Vec2.init(center.x + half_size, center.y), color);
        self.line2D(math.Vec2.init(center.x, center.y - half_size), math.Vec2.init(center.x, center.y + half_size), color);
    }

    pub fn arrow2D(self: *DebugDraw, from: math.Vec2, to: math.Vec2, head_size: f32, color: math.Color) void {
        self.line2D(from, to, color);
        const dir = to.sub(from).normalize();
        if (dir.lengthSq() <= 1e-6) return;
        const left = dir.rotate(std.math.pi * 0.8).scale(head_size);
        const right = dir.rotate(-std.math.pi * 0.8).scale(head_size);
        self.line2D(to, to.add(left), color);
        self.line2D(to, to.add(right), color);
    }

    pub fn grid2D(self: *DebugDraw, rect: math.Rect, cell_size: f32, color: math.Color) void {
        if (!std.math.isFinite(cell_size) or cell_size <= 1e-3) return;
        if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
            !std.math.isFinite(rect.w) or !std.math.isFinite(rect.h)) return;
        if (rect.w < 0.0 or rect.h < 0.0) return;
        const end_x = rect.x + rect.w;
        const end_y = rect.y + rect.h;
        if (!std.math.isFinite(end_x) or !std.math.isFinite(end_y)) return;

        const cell_f64: f64 = @floatCast(cell_size);
        const nx_f = @floor((@as(f64, @floatCast(rect.w)) + 1e-4) / cell_f64) + 1.0;
        const ny_f = @floor((@as(f64, @floatCast(rect.h)) + 1e-4) / cell_f64) + 1.0;
        const max_f64: f64 = @floatFromInt(max_grid_lines_per_axis);
        const nx: usize = if (nx_f >= max_f64) max_grid_lines_per_axis else @intFromFloat(@max(nx_f, 0.0));
        const ny: usize = if (ny_f >= max_f64) max_grid_lines_per_axis else @intFromFloat(@max(ny_f, 0.0));

        const base_x: f64 = @floatCast(rect.x);
        const base_y: f64 = @floatCast(rect.y);
        for (0..nx) |i| {
            const x: f32 = @floatCast(base_x + @as(f64, @floatFromInt(i)) * cell_f64);
            self.line2D(math.Vec2.init(x, rect.y), math.Vec2.init(x, end_y), color);
        }
        for (0..ny) |i| {
            const y: f32 = @floatCast(base_y + @as(f64, @floatFromInt(i)) * cell_f64);
            self.line2D(math.Vec2.init(rect.x, y), math.Vec2.init(end_x, y), color);
        }
    }

    // -----------------------------------------------------------------------
    // 3D Immediate-Mode Primitives
    // -----------------------------------------------------------------------

    pub fn line3D(self: *DebugDraw, a: math.Vec3, b: math.Vec3, color: math.Color) void {
        self.verts_3d.appendSlice(self.gpa, &.{
            .{ .pos = a.toArray(), .color = color },
            .{ .pos = b.toArray(), .color = color },
        }) catch return;
    }

    pub fn box3D(self: *DebugDraw, box: math.Aabb, color: math.Color) void {
        const min = box.min;
        const max = box.max;
        const corners = [8]math.Vec3{
            math.Vec3.init(min.x, min.y, min.z),
            math.Vec3.init(max.x, min.y, min.z),
            math.Vec3.init(max.x, max.y, min.z),
            math.Vec3.init(min.x, max.y, min.z),
            math.Vec3.init(min.x, min.y, max.z),
            math.Vec3.init(max.x, min.y, max.z),
            math.Vec3.init(max.x, max.y, max.z),
            math.Vec3.init(min.x, max.y, max.z),
        };
        self.emitBoxCorners(corners, color);
    }

    pub fn orientedBox3D(self: *DebugDraw, transform: math.Mat4, half_extents: math.Vec3, color: math.Color) void {
        const he = half_extents;
        const local = [8]math.Vec3{
            math.Vec3.init(-he.x, -he.y, -he.z),
            math.Vec3.init(he.x, -he.y, -he.z),
            math.Vec3.init(he.x, he.y, -he.z),
            math.Vec3.init(-he.x, he.y, -he.z),
            math.Vec3.init(-he.x, -he.y, he.z),
            math.Vec3.init(he.x, -he.y, he.z),
            math.Vec3.init(he.x, he.y, he.z),
            math.Vec3.init(-he.x, he.y, he.z),
        };
        var world: [8]math.Vec3 = undefined;
        for (local, 0..) |pt, i| {
            world[i] = transform.mulVec4(pt.extend(1.0)).xyz();
        }
        self.emitBoxCorners(world, color);
    }

    fn emitBoxCorners(self: *DebugDraw, c: [8]math.Vec3, color: math.Color) void {
        // Near / back face
        self.line3D(c[0], c[1], color);
        self.line3D(c[1], c[2], color);
        self.line3D(c[2], c[3], color);
        self.line3D(c[3], c[0], color);
        // Far / front face
        self.line3D(c[4], c[5], color);
        self.line3D(c[5], c[6], color);
        self.line3D(c[6], c[7], color);
        self.line3D(c[7], c[4], color);
        // Connecting struts
        self.line3D(c[0], c[4], color);
        self.line3D(c[1], c[5], color);
        self.line3D(c[2], c[6], color);
        self.line3D(c[3], c[7], color);
    }

    pub fn circle3D(
        self: *DebugDraw,
        center: math.Vec3,
        normal: math.Vec3,
        radius: f32,
        segments: u32,
        color: math.Color,
    ) void {
        const n = normal.normalize();
        const ref_vec = if (@abs(n.y) < 0.99) math.Vec3.unit_y else math.Vec3.unit_x;
        const tangent = n.cross(ref_vec).normalize();
        const bitangent = n.cross(tangent).normalize();

        const segs = @max(segments, 4);
        const step = std.math.tau / @as(f32, @floatFromInt(segs));
        var prev = center.add(tangent.scale(radius));
        for (1..segs + 1) |i| {
            const ang = @as(f32, @floatFromInt(i)) * step;
            const next = center
                .add(tangent.scale(@cos(ang) * radius))
                .add(bitangent.scale(@sin(ang) * radius));
            self.line3D(prev, next, color);
            prev = next;
        }
    }

    pub fn sphere3D(self: *DebugDraw, center: math.Vec3, radius: f32, segments: u32, color: math.Color) void {
        self.circle3D(center, math.Vec3.unit_x, radius, segments, color);
        self.circle3D(center, math.Vec3.unit_y, radius, segments, color);
        self.circle3D(center, math.Vec3.unit_z, radius, segments, color);
    }

    /// Draws a wireframe frustum by unprojecting the 8 `[0, 1]` NDC corners via `view_proj.inverse()`.
    pub fn frustum3D(self: *DebugDraw, view_proj: math.Mat4, color: math.Color) void {
        const inv = view_proj.inverse() orelse return;
        const ndc = [8]math.Vec4{
            math.Vec4.init(-1, -1, 0, 1),
            math.Vec4.init(1, -1, 0, 1),
            math.Vec4.init(1, 1, 0, 1),
            math.Vec4.init(-1, 1, 0, 1),
            math.Vec4.init(-1, -1, 1, 1),
            math.Vec4.init(1, -1, 1, 1),
            math.Vec4.init(1, 1, 1, 1),
            math.Vec4.init(-1, 1, 1, 1),
        };
        var corners: [8]math.Vec3 = undefined;
        for (ndc, 0..) |p, i| {
            const w = inv.mulVec4(p);
            const inv_w = if (@abs(w.w) > 1e-6) 1.0 / w.w else 1.0;
            corners[i] = w.xyz().scale(inv_w);
        }
        self.emitBoxCorners(corners, color);
    }

    pub fn axes3D(self: *DebugDraw, origin: math.Vec3, length: f32) void {
        self.line3D(origin, origin.add(math.Vec3.init(length, 0, 0)), math.Color.red);
        self.line3D(origin, origin.add(math.Vec3.init(0, length, 0)), math.Color.green);
        self.line3D(origin, origin.add(math.Vec3.init(0, 0, length)), math.Color.blue);
    }

    pub const max_grid3d_half_count: u32 = 2048;

    pub fn grid3D(self: *DebugDraw, center: math.Vec3, half_count: u32, step: f32, color: math.Color) void {
        if (!std.math.isFinite(center.x) or !std.math.isFinite(center.y) or !std.math.isFinite(center.z)) return;
        if (!std.math.isFinite(step) or step <= 0.0) return;

        const hc: u32 = @min(half_count, max_grid3d_half_count);
        const extent = @as(f32, @floatFromInt(hc)) * step;
        if (!std.math.isFinite(extent)) return;

        const total: usize = @as(usize, hc) * 2 + 1;
        const hc_i: isize = @intCast(hc);
        for (0..total) |idx| {
            const off = @as(f32, @floatFromInt(@as(isize, @intCast(idx)) - hc_i)) * step;
            self.line3D(
                math.Vec3.init(center.x - extent, center.y, center.z + off),
                math.Vec3.init(center.x + extent, center.y, center.z + off),
                color,
            );
            self.line3D(
                math.Vec3.init(center.x + off, center.y, center.z - extent),
                math.Vec3.init(center.x + off, center.y, center.z + extent),
                color,
            );
        }
    }

    // -----------------------------------------------------------------------
    // GPU Upload & Render
    // -----------------------------------------------------------------------

    pub fn upload(self: *DebugDraw, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        if (self.verts_2d.items.len > 0) {
            try self.ensureBuffer2D(device, @intCast(self.verts_2d.items.len));
            try copy_pass.uploadBufferWithCycle(self.vb_2d, 0, std.mem.sliceAsBytes(self.verts_2d.items), true);
        }
        if (self.verts_3d.items.len > 0) {
            try self.ensureBuffer3D(device, @intCast(self.verts_3d.items.len));
            try copy_pass.uploadBufferWithCycle(self.vb_3d, 0, std.mem.sliceAsBytes(self.verts_3d.items), true);
        }
    }

    pub fn render3D(
        self: *const DebugDraw,
        pass: *rhi.RenderPass,
        view_proj: math.Mat4,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        if (!self.pipeline_3d.isValid() or self.verts_3d.items.len == 0) return;

        pass.bindPipeline(self.pipeline_3d);
        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });
        const u: DebugUniform = .{ .view_proj = view_proj };
        pass.pushVertexUniform(0, std.mem.asBytes(&u));
        pass.bindVertexBuffers(0, &.{.{ .buffer = self.vb_3d, .offset = 0 }});
        pass.draw(@intCast(self.verts_3d.items.len), 1, 0, 0);
    }

    pub fn render2D(
        self: *const DebugDraw,
        pass: *rhi.RenderPass,
        view_proj: math.Mat4,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        if (!self.pipeline_2d.isValid() or self.verts_2d.items.len == 0) return;

        pass.bindPipeline(self.pipeline_2d);
        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });
        const u: DebugUniform = .{ .view_proj = view_proj };
        pass.pushVertexUniform(0, std.mem.asBytes(&u));
        pass.bindVertexBuffers(0, &.{.{ .buffer = self.vb_2d, .offset = 0 }});
        pass.draw(@intCast(self.verts_2d.items.len), 1, 0, 0);
    }
};

test "DebugDraw emits exact line counts for 2D/3D primitives and frustum3D" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var dd = try DebugDraw.init(std.testing.allocator, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    });
    defer dd.deinit(&dev);

    dd.beginFrame();
    dd.line2D(math.Vec2.zero, math.Vec2.init(10, 10), math.Color.white);
    try std.testing.expectEqual(@as(usize, 2), dd.vertexCount2D());

    dd.rect2D(math.Rect.init(0, 0, 20, 20), math.Color.green);
    try std.testing.expectEqual(@as(usize, 10), dd.vertexCount2D());

    dd.circle2D(math.Vec2.zero, 10.0, 16, math.Color.amber);
    try std.testing.expectEqual(@as(usize, 42), dd.vertexCount2D());

    dd.box3D(math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.one), math.Color.blue);
    try std.testing.expectEqual(@as(usize, 24), dd.vertexCount3D());

    const view = math.Mat4.lookAtRH(math.Vec3.init(0, 2, 6), math.Vec3.zero, math.Vec3.up);
    const proj = math.Mat4.perspectiveRH_ZO(math.radians(60.0), 4.0 / 3.0, 0.5, 50.0);
    dd.frustum3D(proj.mul(view), math.Color.red);
    try std.testing.expectEqual(@as(usize, 48), dd.vertexCount3D());

    for (dd.verts_3d.items) |v| {
        try std.testing.expect(std.math.isFinite(v.pos[0]));
        try std.testing.expect(std.math.isFinite(v.pos[1]));
        try std.testing.expect(std.math.isFinite(v.pos[2]));
    }

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var cp = try dev.beginCopyPass(&cmd);
    try dd.upload(&dev, &cp);
    cp.end();

    const atts = [_]rhi.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &atts });
    dd.render3D(&rp, proj.mul(view), 640, 480);
    dd.render2D(&rp, math.Mat4.orthographicRH_ZO(0, 640, 480, 0, -1, 1), 640, 480);
    rp.end();
    try dev.submit(&cmd);

    try std.testing.expectEqual(@as(u32, 2), dev.frameCounters().draw_calls);
}

test "DebugDraw preserves valid GPU handles on buffer growth and shader reload failures" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: ShaderBundle = .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    };

    var dd = try DebugDraw.init(std.testing.allocator, &dev, good_bundle);
    defer dd.deinit(&dev);

    const orig_vb2d = dd.vb_2d;
    const orig_cap2d = dd.cap_2d;
    const orig_vb3d = dd.vb_3d;
    const orig_cap3d = dd.cap_3d;
    const orig_vs = dd.vs;
    const orig_fs = dd.fs;
    const orig_p2d = dd.pipeline_2d;
    const orig_p3d = dd.pipeline_3d;

    // 2D & 3D buffer growth failures preserve prior valid handles and capacities.
    dev.fail_next_buffer_create = true;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dd.ensureBuffer2D(&dev, orig_cap2d + 512));
    try std.testing.expect(dd.vb_2d.eql(orig_vb2d) and dev.buffers.isValid(dd.vb_2d));
    try std.testing.expectEqual(orig_cap2d, dd.cap_2d);

    dev.fail_next_buffer_create = true;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dd.ensureBuffer3D(&dev, orig_cap3d + 512));
    try std.testing.expect(dd.vb_3d.eql(orig_vb3d) and dev.buffers.isValid(dd.vb_3d));
    try std.testing.expectEqual(orig_cap3d, dd.cap_3d);

    // Partial setShaders failure (fragment shader fails, or 2nd pipeline fails) keeps everything intact.
    try std.testing.expectError(rhi.Error.UnsupportedShaderFormat, dd.setShaders(&dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs2" },
        .fragment = .{ .stage = .fragment },
    }));
    try std.testing.expect(dd.vs.eql(orig_vs) and dev.shaders.isValid(dd.vs));
    try std.testing.expect(dd.fs.eql(orig_fs) and dev.shaders.isValid(dd.fs));
    try std.testing.expectEqual(@as(u32, 2), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 2), dev.pipelines.live_count);

    dev.fail_pipeline_create_countdown = 2;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dd.setShaders(&dev, good_bundle));
    try std.testing.expect(dd.pipeline_2d.eql(orig_p2d) and dev.pipelines.isValid(dd.pipeline_2d));
    try std.testing.expect(dd.pipeline_3d.eql(orig_p3d) and dev.pipelines.isValid(dd.pipeline_3d));
    try std.testing.expectEqual(@as(u32, 2), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 2), dev.pipelines.live_count);
}

test "DebugDraw configure2DTarget rebuilds pipeline safely and line2D/line3D keep even vertex counts on OOM" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: ShaderBundle = .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    };

    var dd = try DebugDraw.init(std.testing.allocator, &dev, good_bundle);
    defer dd.deinit(&dev);

    // 1. configure2DTarget preserves valid state on failure and succeeds on valid rebuild.
    const orig_p2d = dd.pipeline_2d;
    const orig_fmt = dd.target_2d_color_format;
    dev.fail_pipeline_create_countdown = 1;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dd.configure2DTarget(&dev, .rgba16_float, .d32_float, .x4));
    try std.testing.expectEqual(orig_fmt, dd.target_2d_color_format);
    try std.testing.expect(dd.pipeline_2d.eql(orig_p2d) and dev.pipelines.isValid(dd.pipeline_2d));

    try dd.configure2DTarget(&dev, .rgba16_float, .d32_float, .x4);
    try std.testing.expectEqual(rhi.TextureFormat.rgba16_float, dd.target_2d_color_format);
    try std.testing.expectEqual(@as(?rhi.TextureFormat, .d32_float), dd.target_2d_depth_format);
    try std.testing.expectEqual(rhi.SampleCount.x4, dd.target_2d_sample_count);
    try std.testing.expect(dev.pipelines.isValid(dd.pipeline_2d));

    // 2. Even under OOM at any allocation boundary, line2D & line3D never leave an odd vertex count.
    for (0..8) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_idx,
        });
        var oom_dd: DebugDraw = .{ .gpa = failing.allocator() };
        defer {
            oom_dd.verts_2d.deinit(oom_dd.gpa);
            oom_dd.verts_3d.deinit(oom_dd.gpa);
        }

        // Force exact odd-boundary capacity (1 vertex) where two separate appends would leave len == 1.
        oom_dd.verts_2d.ensureTotalCapacityPrecise(oom_dd.gpa, 1) catch {};
        oom_dd.verts_3d.ensureTotalCapacityPrecise(oom_dd.gpa, 1) catch {};

        for (0..16) |i| {
            const f: f32 = @floatFromInt(i);
            oom_dd.line2D(math.Vec2.init(f, 0.0), math.Vec2.init(f, 10.0), math.Color.white);
            oom_dd.line3D(math.Vec3.init(f, 0.0, 0.0), math.Vec3.init(f, 10.0, 0.0), math.Color.red);
            try std.testing.expectEqual(@as(usize, 0), oom_dd.vertexCount2D() % 2);
            try std.testing.expectEqual(@as(usize, 0), oom_dd.vertexCount3D() % 2);
        }
    }
}

test "DebugDraw.grid2D guards non-finite, negative, overflowing, sub-ULP, and huge rects" {
    var dd: DebugDraw = .{ .gpa = std.testing.allocator };
    defer {
        dd.verts_2d.deinit(dd.gpa);
        dd.verts_3d.deinit(dd.gpa);
    }

    // Normal grid: 3 vertical + 2 horizontal lines = 10 vertices.
    dd.grid2D(math.Rect.init(0, 0, 100, 50), 50.0, math.Color.white);
    try std.testing.expectEqual(@as(usize, 10), dd.vertexCount2D());

    // Non-finite, negative, and overflowing inputs emit 0 vertices.
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const bad_cases = [_]struct { r: math.Rect, cell: f32 }{
        .{ .r = math.Rect.init(0, 0, 10, 10), .cell = nan },
        .{ .r = math.Rect.init(0, 0, 10, 10), .cell = inf },
        .{ .r = math.Rect.init(0, 0, 10, 10), .cell = 0.0 },
        .{ .r = math.Rect.init(nan, 0, 10, 10), .cell = 1.0 },
        .{ .r = math.Rect.init(0, inf, 10, 10), .cell = 1.0 },
        .{ .r = math.Rect.init(0, 0, -inf, 10), .cell = 1.0 },
        .{ .r = math.Rect.init(0, 0, 10, nan), .cell = 1.0 },
        .{ .r = math.Rect.init(0, 0, -1, 10), .cell = 1.0 },
        .{ .r = math.Rect.init(0, 0, 10, -1), .cell = 1.0 },
        .{ .r = math.Rect.init(3.0e38, 0, 3.0e38, 10), .cell = 1.0 },
    };
    for (bad_cases) |c| {
        dd.beginFrame();
        dd.grid2D(c.r, c.cell, math.Color.white);
        try std.testing.expectEqual(@as(usize, 0), dd.vertexCount2D());
    }

    // Sub-ULP large origin terminates cleanly with (11 + 11) * 2 = 44 vertices.
    dd.beginFrame();
    dd.grid2D(math.Rect.init(1.0e10, 1.0e10, 10.0, 10.0), 1.0, math.Color.white);
    try std.testing.expectEqual(@as(usize, 44), dd.vertexCount2D());

    // Huge finite rect caps at max_grid_lines_per_axis per axis.
    dd.beginFrame();
    dd.grid2D(math.Rect.init(0, 0, 1.0e30, 1.0e30), 1.0, math.Color.white);
    try std.testing.expectEqual(2 * DebugDraw.max_grid_lines_per_axis * 2, dd.vertexCount2D());
}

test "DebugDraw.grid3D guards non-finite, non-positive step, and maxInt half_count" {
    var dd: DebugDraw = .{ .gpa = std.testing.allocator };
    defer {
        dd.verts_2d.deinit(dd.gpa);
        dd.verts_3d.deinit(dd.gpa);
    }

    // Normal grid: half_count=2 -> 5 lines per axis * 2 axes * 2 verts = 20 verts.
    dd.grid3D(math.Vec3.zero, 2, 1.0, math.Color.white);
    try std.testing.expectEqual(@as(usize, 20), dd.vertexCount3D());

    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const bad_centers = [_]math.Vec3{
        math.Vec3.init(nan, 0, 0),
        math.Vec3.init(0, inf, 0),
        math.Vec3.init(0, 0, -inf),
    };
    for (bad_centers) |c| {
        dd.beginFrame();
        dd.grid3D(c, 4, 1.0, math.Color.white);
        try std.testing.expectEqual(@as(usize, 0), dd.vertexCount3D());
    }
    const bad_steps = [_]f32{ 0.0, -1.0, nan, inf };
    for (bad_steps) |s| {
        dd.beginFrame();
        dd.grid3D(math.Vec3.zero, 4, s, math.Color.white);
        try std.testing.expectEqual(@as(usize, 0), dd.vertexCount3D());
    }

    // maxInt(u32) caps safely at max_grid3d_half_count without overflow or panic.
    dd.beginFrame();
    dd.grid3D(math.Vec3.zero, std.math.maxInt(u32), 1.0, math.Color.white);
    const expected = (@as(usize, DebugDraw.max_grid3d_half_count) * 2 + 1) * 4;
    try std.testing.expectEqual(expected, dd.vertexCount3D());
}
