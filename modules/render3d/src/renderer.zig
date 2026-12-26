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

/// Vertex stage uniform payload (192 bytes, std140 aligned).
pub const VertexUniform3D = extern struct {
    mvp: math.Mat4,
    model: math.Mat4,
    normal_matrix: math.Mat4,
};

comptime {
    std.debug.assert(@sizeOf(VertexUniform3D) == 192);
}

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
        if (self.vs.isValid() and self.fs.isValid()) {
            const new_pipe = try buildPipeline(device, self.vs, self.fs, color_format, depth_format, sample_count);
            if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = new_pipe;
        }
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
    }

    pub fn setShaders(self: *Render3D, device: *rhi.Device, bundle: ShaderBundle) !void {
        const new_vs = try device.createShader(bundle.vertex);
        errdefer device.destroyShader(new_vs);

        const new_fs = try device.createShader(bundle.fragment);
        errdefer device.destroyShader(new_fs);

        const new_pipe = try buildPipeline(
            device,
            new_vs,
            new_fs,
            self.target_color_format,
            self.target_depth_format,
            self.target_sample_count,
        );

        if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = new_vs;
        self.fs = new_fs;
        self.pipeline = new_pipe;
    }

    fn buildPipeline(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !rhi.PipelineHandle {
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(mesh_mod.VertexPBR), .input_rate = .vertex },
        };

        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .back,
            .front_face = .ccw,
            .sample_count = sample_count,
            .depth_test = true,
            .depth_write = true,
            .depth_compare = .less,
            .color_format = color_format,
            .depth_format = depth_format,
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

        if (self.pipeline.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = .invalid;
        }
        if (self.vs.isValid()) {
            device.destroyShader(self.vs);
            self.vs = .invalid;
        }
        if (self.fs.isValid()) {
            device.destroyShader(self.fs);
            self.fs = .invalid;
        }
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

    pub const MeshGpuBuffers = struct {
        vertex_buffer: rhi.BufferHandle,
        index_buffer: rhi.BufferHandle,
        index_count: u32,
        uploaded: bool,
    };

    pub fn getMeshBuffers(self: *const Render3D, handle: MeshHandle) ?MeshGpuBuffers {
        const m = self.meshes.getConst(handle) orelse return null;
        return .{
            .vertex_buffer = m.vertex_buffer,
            .index_buffer = m.index_buffer,
            .index_count = m.index_count,
            .uploaded = m.uploaded,
        };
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

        var processed: usize = 0;
        defer if (processed > 0) {
            const remaining = self.pending_uploads.items.len - processed;
            if (remaining == 0) {
                self.pending_uploads.clearRetainingCapacity();
            } else {
                std.mem.copyForwards(
                    PendingUpload,
                    self.pending_uploads.items[0..remaining],
                    self.pending_uploads.items[processed..],
                );
                self.pending_uploads.items.len = remaining;
            }
        };

        for (self.pending_uploads.items) |*item| {
            if (self.meshes.get(item.mesh)) |m| {
                try copy_pass.uploadBuffer(m.vertex_buffer, 0, std.mem.sliceAsBytes(item.data.vertices));
                try copy_pass.uploadBuffer(m.index_buffer, 0, std.mem.sliceAsBytes(item.data.indices));
                m.uploaded = true;
            }
            item.data.deinit(self.gpa);
            processed += 1;
        }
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
                .normal_matrix = item.model.normalMatrix(),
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

test "Render3D uploadPending preserves pending data and avoids corruption after partial upload error" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    // Case 1: item 0 succeeds, item 1 fails on index buffer upload after vertex buffer succeeds,
    // item 2 is unattempted. Next frame must retry items 1 and 2 with full data without re-uploading item 0.
    {
        var r3d = try Render3D.init(std.testing.allocator, &dev, null);
        defer r3d.deinit(&dev);

        const cube = try r3d.createCubeMesh(&dev, 1.0);
        const plane = try r3d.createPlaneMesh(&dev, 4.0, 4.0);
        const sphere = try r3d.createSphereMesh(&dev, 1.0, 4, 6);

        const plane_mesh = r3d.meshes.get(plane).?;
        const plane_ib_rec = dev.buffers.get(plane_mesh.index_buffer).?;
        const orig_plane_ib_size = plane_ib_rec.size;

        const cube_bytes = 24 * @sizeOf(mesh_mod.VertexPBR) + 36 * @sizeOf(u32);
        const plane_vb_bytes = 4 * @sizeOf(mesh_mod.VertexPBR);
        const plane_ib_bytes = 6 * @sizeOf(u32);
        const sphere_bytes = (4 + 1) * (6 + 1) * @sizeOf(mesh_mod.VertexPBR) + 4 * 6 * 6 * @sizeOf(u32);

        // Induce UploadFailed on plane's index buffer upload.
        plane_ib_rec.size = 4;

        dev.resetFrameCounters();
        var cmd1 = try dev.beginCommandBuffer();
        var cp1 = try dev.beginCopyPass(&cmd1);
        try std.testing.expectError(rhi.Error.UploadFailed, r3d.uploadPending(&cp1));
        cp1.end();
        try dev.submit(&cmd1);

        // Cube completed and was removed; plane & sphere remain intact and un-uploaded.
        try std.testing.expectEqual(cube_bytes + plane_vb_bytes, dev.frameCounters().upload_bytes);
        try std.testing.expect(r3d.meshes.getConst(cube).?.uploaded);
        try std.testing.expect(!r3d.meshes.getConst(plane).?.uploaded);
        try std.testing.expect(!r3d.meshes.getConst(sphere).?.uploaded);
        try std.testing.expectEqual(@as(usize, 2), r3d.pending_uploads.items.len);
        try std.testing.expect(r3d.pending_uploads.items[0].mesh.eql(plane));
        try std.testing.expectEqual(@as(usize, 4), r3d.pending_uploads.items[0].data.vertices.len);
        try std.testing.expectEqual(@as(usize, 6), r3d.pending_uploads.items[0].data.indices.len);
        try std.testing.expect(r3d.pending_uploads.items[1].mesh.eql(sphere));
        try std.testing.expect(r3d.pending_uploads.items[1].data.vertices.len > 0);
        try std.testing.expect(r3d.pending_uploads.items[1].data.indices.len > 0);

        // Resolve transient error and retry on the next frame.
        plane_ib_rec.size = orig_plane_ib_size;

        dev.resetFrameCounters();
        var cmd2 = try dev.beginCommandBuffer();
        var cp2 = try dev.beginCopyPass(&cmd2);
        try r3d.uploadPending(&cp2);
        cp2.end();
        try dev.submit(&cmd2);

        try std.testing.expectEqual(@as(usize, 0), r3d.pending_uploads.items.len);
        try std.testing.expect(r3d.meshes.getConst(plane).?.uploaded);
        try std.testing.expect(r3d.meshes.getConst(sphere).?.uploaded);
        try std.testing.expectEqual(plane_vb_bytes + plane_ib_bytes + sphere_bytes, dev.frameCounters().upload_bytes);
    }

    // Case 2: first item fails (processed == 0), then is destroyed before retry; remaining item uploads cleanly.
    {
        var r3d = try Render3D.init(std.testing.allocator, &dev, null);
        defer r3d.deinit(&dev);

        const m0 = try r3d.createCubeMesh(&dev, 1.0);
        const m1 = try r3d.createPlaneMesh(&dev, 2.0, 2.0);
        const m0_vb_rec = dev.buffers.get(r3d.meshes.get(m0).?.vertex_buffer).?;
        m0_vb_rec.size = 4;

        var cmd1 = try dev.beginCommandBuffer();
        var cp1 = try dev.beginCopyPass(&cmd1);
        try std.testing.expectError(rhi.Error.UploadFailed, r3d.uploadPending(&cp1));
        cp1.end();
        dev.cancel(&cmd1);

        try std.testing.expectEqual(@as(usize, 2), r3d.pending_uploads.items.len);
        try std.testing.expect(!r3d.meshes.getConst(m0).?.uploaded);
        try std.testing.expect(!r3d.meshes.getConst(m1).?.uploaded);

        r3d.destroyMesh(&dev, m0);

        dev.resetFrameCounters();
        var cmd2 = try dev.beginCommandBuffer();
        var cp2 = try dev.beginCopyPass(&cmd2);
        try r3d.uploadPending(&cp2);
        cp2.end();
        try dev.submit(&cmd2);

        try std.testing.expectEqual(@as(usize, 0), r3d.pending_uploads.items.len);
        try std.testing.expect(r3d.meshes.getConst(m1).?.uploaded);
        try std.testing.expectEqual(4 * @sizeOf(mesh_mod.VertexPBR) + 6 * @sizeOf(u32), dev.frameCounters().upload_bytes);
    }

    // Case 3: partial upload error immediately followed by deinit (no double-free or leak).
    {
        var r3d = try Render3D.init(std.testing.allocator, &dev, null);
        defer r3d.deinit(&dev);

        _ = try r3d.createCubeMesh(&dev, 1.0);
        const m1 = try r3d.createPlaneMesh(&dev, 2.0, 2.0);
        dev.buffers.get(r3d.meshes.get(m1).?.vertex_buffer).?.size = 4;

        var cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&cmd);
        try std.testing.expectError(rhi.Error.UploadFailed, r3d.uploadPending(&cp));
        cp.end();
        dev.cancel(&cmd);

        try std.testing.expectEqual(@as(usize, 1), r3d.pending_uploads.items.len);
    }
}

test "Render3D preserves valid GPU handles on shader reload and configureTarget failures" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: ShaderBundle = .{
        .vertex = .{ .stage = .vertex, .spirv = "vs3d" },
        .fragment = .{ .stage = .fragment, .spirv = "fs3d" },
    };

    var r3d = try Render3D.init(std.testing.allocator, &dev, good_bundle);
    defer r3d.deinit(&dev);

    const orig_vs = r3d.vs;
    const orig_fs = r3d.fs;
    const orig_pipe = r3d.pipeline;
    const orig_fmt = r3d.target_color_format;

    // setShaders failure on fragment stage keeps prior valid shaders & pipeline intact.
    try std.testing.expectError(rhi.Error.UnsupportedShaderFormat, r3d.setShaders(&dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs3d_v2" },
        .fragment = .{ .stage = .fragment },
    }));
    try std.testing.expect(r3d.vs.eql(orig_vs) and dev.shaders.isValid(r3d.vs));
    try std.testing.expect(r3d.fs.eql(orig_fs) and dev.shaders.isValid(r3d.fs));
    try std.testing.expect(r3d.pipeline.eql(orig_pipe) and dev.pipelines.isValid(r3d.pipeline));
    try std.testing.expectEqual(@as(u32, 2), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 1), dev.pipelines.live_count);

    // configureTarget pipeline failure preserves previous target format and valid pipeline.
    dev.fail_pipeline_create_countdown = 1;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, r3d.configureTarget(&dev, .rgba16_float, .d24_unorm_s8_uint, .x4));
    try std.testing.expectEqual(orig_fmt, r3d.target_color_format);
    try std.testing.expect(r3d.pipeline.eql(orig_pipe) and dev.pipelines.isValid(r3d.pipeline));
    try std.testing.expectEqual(@as(u32, 1), dev.pipelines.live_count);
}
