//! 3D mesh registry, deferred GPU upload queue, frustum-culled draw list, and pipeline submission.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const mesh_mod = @import("mesh.zig");
const Camera3D = @import("camera3d.zig").Camera3D;

const MeshTag = struct {};
pub const MeshHandle = core.Handle(MeshTag);

/// Vertex stage uniform payload (128 bytes, std140 aligned).
pub const VertexUniform3D = extern struct {
    mvp: math.Mat4,
    model: math.Mat4,
};

/// Fragment stage uniform payload (48 bytes, std140 aligned).
pub const FragmentUniform3D = extern struct {
    base_color: math.Color,
    light_dir_ambient: [4]f32, // xyz = normalized dir toward sun, w = ambient factor
    camera_pos: [4]f32, // xyz = camera world pos, w = roughness hint
};

pub const DrawMeshDesc = struct {
    transform: math.Transform3D = .identity,
    color: math.Color = math.Color.white,
    frustum_cull: bool = true,
};

pub const ShaderBundle = struct {
    vertex: rhi.ShaderDesc,
    fragment: rhi.ShaderDesc,
};

const GpuMesh = struct {
    vertex_buffer: rhi.BufferHandle,
    index_buffer: rhi.BufferHandle,
    index_count: u32,
    bounds: math.Aabb,
    uploaded: bool = false,
};

const PendingUpload = struct {
    mesh: MeshHandle,
    data: mesh_mod.MeshData,
};

const QueuedDraw = struct {
    sort_key: u64,
    mesh: MeshHandle,
    model: math.Mat4,
    color: math.Color,
};

pub const Render3D = struct {
    gpa: Allocator,
    camera: Camera3D = .{},
    sun_direction: math.Vec3 = math.Vec3.init(0.5, 0.85, 0.45),
    ambient_strength: f32 = 0.22,

    meshes: core.HandlePool(MeshTag, GpuMesh) = .{},
    pending_uploads: std.ArrayList(PendingUpload) = .empty,
    draws: std.ArrayList(QueuedDraw) = .empty,
    culled_count: u32 = 0,

    vs: rhi.ShaderHandle = .invalid,
    fs: rhi.ShaderHandle = .invalid,
    pipeline: rhi.PipelineHandle = .invalid,
    target_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_depth_format: rhi.TextureFormat = .d32_float,
    target_sample_count: rhi.SampleCount = .x1,

    pub const vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.VertexPBR, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.VertexPBR, "normal") },
        .{ .location = 2, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(mesh_mod.VertexPBR, "uv") },
        .{ .location = 3, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.VertexPBR, "color") },
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?ShaderBundle) !Render3D {
        var self: Render3D = .{
            .gpa = gpa,
            .target_color_format = device.swapchainFormat(),
            .target_depth_format = device.depthFormat(),
        };
        errdefer self.deinit(device);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }
        return self;
    }

    /// Rebuilds the 3D pipeline when rendering to an offscreen HDR or MSAA target.
    pub fn configureTarget(
        self: *Render3D,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !void {
        if (color_format == self.target_color_format and
            depth_format == self.target_depth_format and
            sample_count == self.target_sample_count)
        {
            return;
        }
        device.waitIdle();
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
        if (self.vs.isValid() and self.fs.isValid()) {
            try self.rebuildPipeline(device);
        }
    }

    pub fn setShaders(self: *Render3D, device: *rhi.Device, bundle: ShaderBundle) !void {
        if (self.pipeline.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = .invalid;
        }
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = try device.createShader(bundle.vertex);
        self.fs = try device.createShader(bundle.fragment);
        try self.rebuildPipeline(device);
    }

    fn rebuildPipeline(self: *Render3D, device: *rhi.Device) !void {
        if (self.pipeline.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = .invalid;
        }
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(mesh_mod.VertexPBR), .input_rate = .vertex },
        };

        self.pipeline = try device.createGraphicsPipeline(.{
            .vertex_shader = self.vs,
            .fragment_shader = self.fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .back,
            .front_face = .ccw,
            .sample_count = self.target_sample_count,
            .depth_test = true,
            .depth_write = true,
            .depth_compare = .less,
            .color_format = self.target_color_format,
            .depth_format = self.target_depth_format,
            .blend_mode = .opaque_solid,
            .label = "render3d.basic_lit_pipeline",
        });
    }

    pub fn deinit(self: *Render3D, device: *rhi.Device) void {
        for (self.pending_uploads.items) |*p| {
            p.data.deinit(self.gpa);
        }
        self.pending_uploads.deinit(self.gpa);

        for (self.meshes.slots.items) |slot| {
            if (slot.occupied) {
                device.destroyBuffer(slot.value.vertex_buffer);
                device.destroyBuffer(slot.value.index_buffer);
            }
        }
        self.meshes.deinit(self.gpa);
        self.draws.deinit(self.gpa);

        if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);
    }

    /// Creates a GPU mesh from owned `MeshData` (taking ownership until uploaded in the next CopyPass).
    pub fn createMeshFromOwned(self: *Render3D, device: *rhi.Device, data: mesh_mod.MeshData) !MeshHandle {
        var owned = data;
        errdefer owned.deinit(self.gpa);

        const vb_bytes: u32 = @intCast(owned.vertices.len * @sizeOf(mesh_mod.VertexPBR));
        const ib_bytes: u32 = @intCast(owned.indices.len * @sizeOf(u32));

        const vb = try device.createBuffer(.{
            .size = @max(vb_bytes, 4),
            .usage = .{ .vertex = true },
            .label = "render3d.mesh_vb",
        });
        errdefer device.destroyBuffer(vb);

        const ib = try device.createBuffer(.{
            .size = @max(ib_bytes, 4),
            .usage = .{ .index = true },
            .label = "render3d.mesh_ib",
        });
        errdefer device.destroyBuffer(ib);

        const handle = try self.meshes.insert(self.gpa, .{
            .vertex_buffer = vb,
            .index_buffer = ib,
            .index_count = @intCast(owned.indices.len),
            .bounds = owned.bounds,
            .uploaded = false,
        });
        errdefer _ = self.meshes.remove(self.gpa, handle);

        try self.pending_uploads.append(self.gpa, .{
            .mesh = handle,
            .data = owned,
        });
        return handle;
    }

    pub fn createCubeMesh(self: *Render3D, device: *rhi.Device, size: f32) !MeshHandle {
        const data = try mesh_mod.generateCube(self.gpa, size);
        return self.createMeshFromOwned(device, data);
    }

    pub fn createPlaneMesh(self: *Render3D, device: *rhi.Device, width: f32, depth: f32) !MeshHandle {
        const data = try mesh_mod.generatePlane(self.gpa, width, depth);
        return self.createMeshFromOwned(device, data);
    }

    pub fn createSphereMesh(self: *Render3D, device: *rhi.Device, radius: f32, rings: u32, sectors: u32) !MeshHandle {
        const data = try mesh_mod.generateUvSphere(self.gpa, radius, rings, sectors);
        return self.createMeshFromOwned(device, data);
    }

    pub fn destroyMesh(self: *Render3D, device: *rhi.Device, handle: MeshHandle) void {
        if (self.meshes.remove(self.gpa, handle)) |m| {
            device.destroyBuffer(m.vertex_buffer);
            device.destroyBuffer(m.index_buffer);
        }
    }

    pub fn beginFrame(self: *Render3D) void {
        self.draws.clearRetainingCapacity();
        self.culled_count = 0;
    }

    pub fn drawMesh(self: *Render3D, mesh: MeshHandle, desc: DrawMeshDesc) void {
        const gpu_mesh = self.meshes.getConst(mesh) orelse return;
        const model = desc.transform.toMat4();

        // Store full draw entry; frustum culling happens against exact viewport aspect in `prepareDraws`.
        _ = gpu_mesh;
        self.draws.append(self.gpa, .{
            .sort_key = if (desc.frustum_cull) (@as(u64, 1) << 63) | mesh.index else mesh.index,
            .mesh = mesh,
            .model = model,
            .color = desc.color,
        }) catch {};
    }

    /// Uploads any newly created meshes inside the RenderGraph's early CopyPass.
    pub fn uploadPending(self: *Render3D, copy_pass: *rhi.CopyPass) !void {
        if (self.pending_uploads.items.len == 0) return;

        for (self.pending_uploads.items) |*item| {
            defer item.data.deinit(self.gpa);
            if (self.meshes.get(item.mesh)) |m| {
                try copy_pass.uploadBuffer(m.vertex_buffer, 0, std.mem.sliceAsBytes(item.data.vertices));
                try copy_pass.uploadBuffer(m.index_buffer, 0, std.mem.sliceAsBytes(item.data.indices));
                m.uploaded = true;
            }
        }
        self.pending_uploads.clearRetainingCapacity();
    }

    /// Frustum-culls queued draws and sorts survivors by mesh handle to minimize buffer rebinds.
    pub fn render(self: *Render3D, pass: *rhi.RenderPass, viewport_w: u32, viewport_h: u32) void {
        if (!self.pipeline.isValid() or self.draws.items.len == 0) return;

        const aspect = @as(f32, @floatFromInt(@max(viewport_w, 1))) /
            @as(f32, @floatFromInt(@max(viewport_h, 1)));
        const vp = self.camera.viewProj(aspect);
        const frustum = math.Frustum.fromViewProjZO(vp);

        // Sort by mesh index to reuse VB/IB bindings across consecutive draws.
        std.mem.sort(QueuedDraw, self.draws.items, {}, struct {
            fn lessThan(_: void, a: QueuedDraw, b: QueuedDraw) bool {
                return a.mesh.index < b.mesh.index;
            }
        }.lessThan);

        pass.bindPipeline(self.pipeline);
        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });

        const light_dir = self.sun_direction.normalize();
        var last_bound_mesh: MeshHandle = .invalid;

        for (self.draws.items) |item| {
            const gpu_mesh = self.meshes.getConst(item.mesh) orelse continue;
            if (!gpu_mesh.uploaded) continue;

            const should_cull = (item.sort_key >> 63) != 0;
            if (should_cull) {
                const world_aabb = gpu_mesh.bounds.transform(item.model);
                if (!frustum.intersectsAabb(world_aabb)) {
                    self.culled_count += 1;
                    continue;
                }
            }

            if (!item.mesh.eql(last_bound_mesh)) {
                const vb_binding = [_]rhi.BufferBinding{.{ .buffer = gpu_mesh.vertex_buffer, .offset = 0 }};
                pass.bindVertexBuffers(0, &vb_binding);
                pass.bindIndexBuffer(.{ .buffer = gpu_mesh.index_buffer, .offset = 0 }, .u32);
                last_bound_mesh = item.mesh;
            }

            const v_uniform: VertexUniform3D = .{
                .mvp = vp.mul(item.model),
                .model = item.model,
            };
            const f_uniform: FragmentUniform3D = .{
                .base_color = item.color,
                .light_dir_ambient = .{ light_dir.x, light_dir.y, light_dir.z, self.ambient_strength },
                .camera_pos = .{ self.camera.position.x, self.camera.position.y, self.camera.position.z, 0.35 },
            };

            pass.pushVertexUniform(0, std.mem.asBytes(&v_uniform));
            pass.pushFragmentUniform(0, std.mem.asBytes(&f_uniform));
            pass.drawIndexed(gpu_mesh.index_count, 1, 0, 0, 0);
        }
    }
};

test "Render3D uploads meshes, culls off-screen draws, and submits visible geometry" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r3d = try Render3D.init(std.testing.allocator, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs3d" },
        .fragment = .{ .stage = .fragment, .spirv = "fs3d" },
    });
    defer r3d.deinit(&dev);

    const cube = try r3d.createCubeMesh(&dev, 1.0);

    r3d.beginFrame();
    // 1 visible mesh at origin, 1 off-screen mesh behind camera
    r3d.drawMesh(cube, .{ .transform = .identity, .color = math.Color.cornflower_blue });
    r3d.drawMesh(cube, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, 40)), .color = math.Color.red });

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var cp = try dev.beginCopyPass(&cmd);
    try r3d.uploadPending(&cp);
    cp.end();

    const atts = [_]rhi.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &atts });
    r3d.render(&rp, 1280, 720);
    rp.end();
    try dev.submit(&cmd);

    try std.testing.expectEqual(@as(u32, 1), r3d.culled_count);
    const stats = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 1), stats.draw_calls);
    try std.testing.expectEqual(@as(u32, 12), stats.triangles);
}
