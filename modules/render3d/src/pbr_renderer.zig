//! Milestone 0.4 Modern 3D PBR Renderer:
//! Metallic-Roughness BRDF, Split-Sum IBL, Clustered Forward+ Lighting,
//! 4-Cascade CSM + Shadow Atlas, GPU Skeletal Skinning, and GPU-Driven Indirect Drawing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const graph_mod = @import("gamique_graph");
const Camera3D = @import("camera3d.zig").Camera3D;
const mesh_mod = @import("mesh.zig");
const mat_mod = @import("material.zig");
const gltf_mod = @import("gltf.zig");
const ibl_mod = @import("ibl.zig");
const lights_mod = @import("lights.zig");
const shadows_mod = @import("shadows.zig");
const cull_mod = @import("gpu_cull.zig");

pub const PbrShaderBundle = struct {
    frustum_cull: rhi.ComputePipelineDesc,
    cluster_cull: rhi.ComputePipelineDesc,
    shadow_vert: rhi.ShaderDesc,
    shadow_frag: rhi.ShaderDesc,
    shadow_mask_vert: ?rhi.ShaderDesc = null,
    shadow_mask_frag: ?rhi.ShaderDesc = null,
    mesh_vert: rhi.ShaderDesc,
    mesh_frag: rhi.ShaderDesc,
    skybox_vert: rhi.ShaderDesc,
    skybox_frag: rhi.ShaderDesc,
};

pub const PbrCameraUniform = extern struct {
    view_proj: math.Mat4,
    view_mat: math.Mat4,
    camera_pos: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(PbrCameraUniform) == 144);
}

pub const PbrSceneUniform = extern struct {
    camera_pos_ibl: [4]f32,
    sun_dir_intensity: [4]f32,
    sun_color_enabled: [4]f32,
    csm_splits: [4]f32,
    cluster_params: [4]f32,
    cluster_dims: [4]u32,
    shadow_params: [4]f32,
    csm_view_proj: [4]math.Mat4,
};

comptime {
    std.debug.assert(@sizeOf(PbrSceneUniform) == 368);
}

pub const SkyboxVertUniform = extern struct {
    inv_view_proj: math.Mat4,
    sky_params: [4]f32,
};

pub const SkyboxFragUniform = extern struct {
    sky_params: [4]f32,
};

pub const PbrStats = struct {
    submitted_opaque: u32 = 0,
    submitted_transparent: u32 = 0,
    indirect_batches: u32 = 0,
    cpu_culled_opaque: u32 = 0,
    active_lights: u32 = 0,
    shadow_atlas_tiles: u32 = 0,
    skinned_joints: u32 = 0,
};

pub const UploadedGltfMesh = struct {
    slices: []mesh_mod.MeshSlice,
    materials: []mat_mod.MaterialHandle,
};

pub const UploadedGltfScene = struct {
    gpa: Allocator,
    textures: []rhi.TextureHandle,
    samplers: []rhi.SamplerHandle,
    materials: []mat_mod.MaterialHandle,
    meshes: []UploadedGltfMesh,

    pub fn deinit(self: *UploadedGltfScene, device: *rhi.Device, pbr: *PbrRenderer) void {
        for (self.meshes) |m| {
            self.gpa.free(m.slices);
            self.gpa.free(m.materials);
        }
        self.gpa.free(self.meshes);
        for (self.materials) |mh| pbr.destroyMaterial(mh);
        self.gpa.free(self.materials);
        for (self.samplers) |sh| {
            if (sh.isValid()) device.destroySampler(sh);
        }
        self.gpa.free(self.samplers);
        for (self.textures) |th| {
            if (th.isValid()) device.destroyTexture(th);
        }
        self.gpa.free(self.textures);
    }
};

const PendingTextureUpload = struct {
    handle: rhi.TextureHandle,
    width: u32,
    height: u32,
    pixels: []u8,
};

const MaterialEntry = struct {
    mat: mat_mod.PbrMaterial,
    gpu_slot: u32,
};

pub const PbrRenderer = struct {
    pub const shadow_flag_csm: u32 = 1;
    pub const shadow_flag_atlas: u32 = 2;

    gpa: Allocator,
    camera: Camera3D = .{},
    sun: lights_mod.DirectionalLight = .{},
    gpu_cull_enabled: bool = true,
    frustum_culling_enabled: bool = true,
    shadows_enabled: bool = true,
    skybox_enabled: bool = true,
    ibl_intensity: f32 = 1.0,

    geometry: mesh_mod.GeometryPool,
    ibl: ibl_mod.IblEnvironment,
    lights: lights_mod.ClusteredLightGrid,
    shadows: shadows_mod.ShadowSystem,
    culler: cull_mod.GpuCuller,

    materials: core.HandlePool(mat_mod.MaterialHandle.tag_type, MaterialEntry) = .{},
    gpu_materials: std.ArrayList(mat_mod.GpuMaterialParams) = .empty,
    free_material_slots: std.ArrayList(u32) = .empty,
    materials_buf: rhi.BufferHandle = .invalid,
    materials_capacity: usize = 0,
    materials_dirty: bool = true,

    joint_matrices_cpu: std.ArrayList(math.Mat4) = .empty,
    joint_matrices_buf: rhi.BufferHandle = .invalid,
    joint_matrices_capacity: usize = 0,

    pending_tex_uploads: std.ArrayList(PendingTextureUpload) = .empty,
    default_white_tex: rhi.TextureHandle = .invalid,
    default_normal_tex: rhi.TextureHandle = .invalid,
    default_black_tex: rhi.TextureHandle = .invalid,
    default_sampler: rhi.SamplerHandle = .invalid,
    default_material: mat_mod.MaterialHandle = .invalid,

    opaque_queue: std.ArrayList(cull_mod.SubmittedObject) = .empty,
    transparent_queue: std.ArrayList(cull_mod.SubmittedObject) = .empty,
    total_objects_buf_count: usize = 0,
    csm_init_mask: u4 = 0,
    atlas_initialized: bool = false,
    shadows_initialized: bool = false,
    last_stats: PbrStats = .{},

    mesh_vs: rhi.ShaderHandle = .invalid,
    mesh_fs: rhi.ShaderHandle = .invalid,
    skybox_vs: rhi.ShaderHandle = .invalid,
    skybox_fs: rhi.ShaderHandle = .invalid,
    opaque_pipe: rhi.PipelineHandle = .invalid,
    opaque_double_sided_pipe: rhi.PipelineHandle = .invalid,
    blend_pipe: rhi.PipelineHandle = .invalid,
    blend_double_sided_pipe: rhi.PipelineHandle = .invalid,
    skybox_pipe: rhi.PipelineHandle = .invalid,
    target_color_format: rhi.TextureFormat = .rgba16_float,
    target_depth_format: rhi.TextureFormat = .d24_unorm_s8_uint,
    target_sample_count: rhi.SampleCount = .x1,

    pub const vertex_buffers = [_]rhi.VertexBufferLayout{
        .{ .slot = 0, .stride = @sizeOf(mesh_mod.PbrVertex), .input_rate = .vertex },
        .{ .slot = 1, .stride = @sizeOf(u32), .input_rate = .instance },
    };

    pub const vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.PbrVertex, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.PbrVertex, "normal") },
        .{ .location = 2, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "tangent") },
        .{ .location = 3, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(mesh_mod.PbrVertex, "uv") },
        .{ .location = 4, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "color") },
        .{ .location = 5, .buffer_slot = 0, .format = .ushort4, .offset = @offsetOf(mesh_mod.PbrVertex, "joints") },
        .{ .location = 6, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "weights") },
        .{ .location = 7, .buffer_slot = 1, .format = .uint, .offset = 0 },
    };

    pub const shadow_vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.PbrVertex, "pos") },
        .{ .location = 5, .buffer_slot = 0, .format = .ushort4, .offset = @offsetOf(mesh_mod.PbrVertex, "joints") },
        .{ .location = 6, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "weights") },
        .{ .location = 7, .buffer_slot = 1, .format = .uint, .offset = 0 },
    };

    pub const shadow_mask_vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = @offsetOf(mesh_mod.PbrVertex, "pos") },
        .{ .location = 3, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(mesh_mod.PbrVertex, "uv") },
        .{ .location = 4, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "color") },
        .{ .location = 5, .buffer_slot = 0, .format = .ushort4, .offset = @offsetOf(mesh_mod.PbrVertex, "joints") },
        .{ .location = 6, .buffer_slot = 0, .format = .float4, .offset = @offsetOf(mesh_mod.PbrVertex, "weights") },
        .{ .location = 7, .buffer_slot = 1, .format = .uint, .offset = 0 },
    };

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        shaders: ?PbrShaderBundle,
        shadow_cfg: shadows_mod.ShadowConfig,
    ) !PbrRenderer {
        const sun_default: lights_mod.DirectionalLight = .{};
        var owned_by_self = false;
        var geom = mesh_mod.GeometryPool.init(gpa);
        errdefer if (!owned_by_self) geom.deinit(device);

        var ibl = try ibl_mod.IblEnvironment.initProcedural(gpa, device, sun_default.direction);
        errdefer if (!owned_by_self) ibl.deinit(device);

        var light_grid = try lights_mod.ClusteredLightGrid.init(gpa, device, null);
        errdefer if (!owned_by_self) light_grid.deinit(device);

        var shadow_sys = try shadows_mod.ShadowSystem.init(
            gpa,
            device,
            shadow_cfg,
            null,
            null,
            &vertex_buffers,
            &shadow_vertex_attributes,
        );
        errdefer if (!owned_by_self) shadow_sys.deinit(device);

        var culler = try cull_mod.GpuCuller.init(gpa, device, null, 512);
        errdefer if (!owned_by_self) culler.deinit(device);

        var self: PbrRenderer = .{
            .gpa = gpa,
            .sun = sun_default,
            .geometry = geom,
            .ibl = ibl,
            .lights = light_grid,
            .shadows = shadow_sys,
            .culler = culler,
            .target_color_format = .rgba16_float,
            .target_depth_format = device.depthStencilFormat(),
        };
        owned_by_self = true;
        errdefer self.deinit(device);

        self.default_white_tex = try self.createSolidTexture(device, .{ 255, 255, 255, 255 }, .rgba8_srgb, "pbr.default_white");
        self.default_normal_tex = try self.createSolidTexture(device, .{ 128, 128, 255, 255 }, .rgba8_unorm, "pbr.default_normal");
        self.default_black_tex = try self.createSolidTexture(device, .{ 0, 0, 0, 255 }, .rgba8_srgb, "pbr.default_black");
        self.default_sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .repeat,
            .address_mode_v = .repeat,
            .label = "pbr.default_sampler",
        });

        try self.ensureMaterialsBuffer(device, 64);
        try self.ensureJointsBuffer(device, 256);
        self.default_material = try self.createMaterial(.{});

        if (shaders) |s| {
            try self.setShaders(device, s);
        }
        return self;
    }

    pub fn deinit(self: *PbrRenderer, device: *rhi.Device) void {
        for (self.pending_tex_uploads.items) |p| self.gpa.free(p.pixels);
        self.pending_tex_uploads.deinit(self.gpa);

        if (self.opaque_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_pipe);
        if (self.opaque_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_double_sided_pipe);
        if (self.blend_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_pipe);
        if (self.blend_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_double_sided_pipe);
        if (self.skybox_pipe.isValid()) device.destroyGraphicsPipeline(self.skybox_pipe);
        if (self.mesh_vs.isValid()) device.destroyShader(self.mesh_vs);
        if (self.mesh_fs.isValid()) device.destroyShader(self.mesh_fs);
        if (self.skybox_vs.isValid()) device.destroyShader(self.skybox_vs);
        if (self.skybox_fs.isValid()) device.destroyShader(self.skybox_fs);

        if (self.materials_buf.isValid()) device.destroyBuffer(self.materials_buf);
        if (self.joint_matrices_buf.isValid()) device.destroyBuffer(self.joint_matrices_buf);
        if (self.default_white_tex.isValid()) device.destroyTexture(self.default_white_tex);
        if (self.default_normal_tex.isValid()) device.destroyTexture(self.default_normal_tex);
        if (self.default_black_tex.isValid()) device.destroyTexture(self.default_black_tex);
        if (self.default_sampler.isValid()) device.destroySampler(self.default_sampler);

        self.materials.deinit(self.gpa);
        self.gpu_materials.deinit(self.gpa);
        self.free_material_slots.deinit(self.gpa);
        self.joint_matrices_cpu.deinit(self.gpa);
        self.opaque_queue.deinit(self.gpa);
        self.transparent_queue.deinit(self.gpa);

        self.culler.deinit(device);
        self.shadows.deinit(device);
        self.lights.deinit(device);
        self.ibl.deinit(device);
        self.geometry.deinit(device);
    }

    fn createSolidTexture(
        self: *PbrRenderer,
        device: *rhi.Device,
        rgba: [4]u8,
        fmt: rhi.TextureFormat,
        label: []const u8,
    ) !rhi.TextureHandle {
        const tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = fmt,
            .usage = .{ .sampler = true },
            .label = label,
        });
        errdefer device.destroyTexture(tex);

        const pix = try self.gpa.dupe(u8, &rgba);
        errdefer self.gpa.free(pix);
        try self.pending_tex_uploads.append(self.gpa, .{
            .handle = tex,
            .width = 1,
            .height = 1,
            .pixels = pix,
        });
        return tex;
    }

    pub fn setShaders(self: *PbrRenderer, device: *rhi.Device, bundle: PbrShaderBundle) !void {
        const new_mvs = try device.createShader(bundle.mesh_vert);
        errdefer device.destroyShader(new_mvs);
        const new_mfs = try device.createShader(bundle.mesh_frag);
        errdefer device.destroyShader(new_mfs);
        const new_svs = try device.createShader(bundle.skybox_vert);
        errdefer device.destroyShader(new_svs);
        const new_sfs = try device.createShader(bundle.skybox_frag);
        errdefer device.destroyShader(new_sfs);

        const new_opaque = try buildMeshPipeline(device, new_mvs, new_mfs, self.target_color_format, self.target_depth_format, self.target_sample_count, false, false);
        errdefer device.destroyGraphicsPipeline(new_opaque);
        const new_opaque_ds = try buildMeshPipeline(device, new_mvs, new_mfs, self.target_color_format, self.target_depth_format, self.target_sample_count, false, true);
        errdefer device.destroyGraphicsPipeline(new_opaque_ds);
        const new_blend = try buildMeshPipeline(device, new_mvs, new_mfs, self.target_color_format, self.target_depth_format, self.target_sample_count, true, false);
        errdefer device.destroyGraphicsPipeline(new_blend);
        const new_blend_ds = try buildMeshPipeline(device, new_mvs, new_mfs, self.target_color_format, self.target_depth_format, self.target_sample_count, true, true);
        errdefer device.destroyGraphicsPipeline(new_blend_ds);
        const new_sky = try buildSkyboxPipeline(device, new_svs, new_sfs, self.target_color_format, self.target_depth_format, self.target_sample_count);
        errdefer device.destroyGraphicsPipeline(new_sky);

        const new_cull_pipe = try device.createComputePipeline(bundle.frustum_cull);
        errdefer device.destroyComputePipeline(new_cull_pipe);
        const new_cluster_pipe = try device.createComputePipeline(bundle.cluster_cull);
        errdefer device.destroyComputePipeline(new_cluster_pipe);

        try self.shadows.setShaders(
            device,
            bundle.shadow_vert,
            bundle.shadow_frag,
            bundle.shadow_mask_vert,
            bundle.shadow_mask_frag,
            &vertex_buffers,
            &shadow_vertex_attributes,
            &shadow_mask_vertex_attributes,
        );

        if (self.opaque_pipe.isValid() or self.culler.cull_pipeline.isValid() or self.lights.cull_pipeline.isValid()) {
            device.waitIdle();
        }
        if (self.opaque_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_pipe);
        if (self.opaque_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_double_sided_pipe);
        if (self.blend_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_pipe);
        if (self.blend_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_double_sided_pipe);
        if (self.skybox_pipe.isValid()) device.destroyGraphicsPipeline(self.skybox_pipe);
        if (self.mesh_vs.isValid()) device.destroyShader(self.mesh_vs);
        if (self.mesh_fs.isValid()) device.destroyShader(self.mesh_fs);
        if (self.skybox_vs.isValid()) device.destroyShader(self.skybox_vs);
        if (self.skybox_fs.isValid()) device.destroyShader(self.skybox_fs);
        if (self.culler.cull_pipeline.isValid()) device.destroyComputePipeline(self.culler.cull_pipeline);
        if (self.lights.cull_pipeline.isValid()) device.destroyComputePipeline(self.lights.cull_pipeline);

        self.mesh_vs = new_mvs;
        self.mesh_fs = new_mfs;
        self.skybox_vs = new_svs;
        self.skybox_fs = new_sfs;
        self.opaque_pipe = new_opaque;
        self.opaque_double_sided_pipe = new_opaque_ds;
        self.blend_pipe = new_blend;
        self.blend_double_sided_pipe = new_blend_ds;
        self.skybox_pipe = new_sky;
        self.culler.cull_pipeline = new_cull_pipe;
        self.lights.cull_pipeline = new_cluster_pipe;
    }

    pub fn configureTarget(
        self: *PbrRenderer,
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
        if (self.mesh_vs.isValid() and self.mesh_fs.isValid()) {
            const new_opaque = try buildMeshPipeline(device, self.mesh_vs, self.mesh_fs, color_format, depth_format, sample_count, false, false);
            errdefer device.destroyGraphicsPipeline(new_opaque);
            const new_opaque_ds = try buildMeshPipeline(device, self.mesh_vs, self.mesh_fs, color_format, depth_format, sample_count, false, true);
            errdefer device.destroyGraphicsPipeline(new_opaque_ds);
            const new_blend = try buildMeshPipeline(device, self.mesh_vs, self.mesh_fs, color_format, depth_format, sample_count, true, false);
            errdefer device.destroyGraphicsPipeline(new_blend);
            const new_blend_ds = try buildMeshPipeline(device, self.mesh_vs, self.mesh_fs, color_format, depth_format, sample_count, true, true);
            errdefer device.destroyGraphicsPipeline(new_blend_ds);

            var new_sky: rhi.PipelineHandle = .invalid;
            if (self.skybox_vs.isValid() and self.skybox_fs.isValid()) {
                new_sky = try buildSkyboxPipeline(device, self.skybox_vs, self.skybox_fs, color_format, depth_format, sample_count);
            }

            if (self.opaque_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_pipe);
            if (self.opaque_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.opaque_double_sided_pipe);
            if (self.blend_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_pipe);
            if (self.blend_double_sided_pipe.isValid()) device.destroyGraphicsPipeline(self.blend_double_sided_pipe);
            if (self.skybox_pipe.isValid()) device.destroyGraphicsPipeline(self.skybox_pipe);

            self.opaque_pipe = new_opaque;
            self.opaque_double_sided_pipe = new_opaque_ds;
            self.blend_pipe = new_blend;
            self.blend_double_sided_pipe = new_blend_ds;
            self.skybox_pipe = new_sky;
        }
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
    }

    fn buildMeshPipeline(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
        transparent: bool,
        double_sided: bool,
    ) !rhi.PipelineHandle {
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vertex_buffers,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = if (double_sided) .none else .back,
            .front_face = .ccw,
            .sample_count = sample_count,
            .depth_test = true,
            .depth_write = !transparent,
            .depth_compare = .less,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = if (transparent) .alpha_blend else .opaque_solid,
            .label = if (transparent)
                (if (double_sided) "pbr.mesh_transparent_double_sided" else "pbr.mesh_transparent")
            else if (double_sided)
                "pbr.mesh_opaque_double_sided"
            else
                "pbr.mesh_opaque",
        });
    }

    fn buildSkyboxPipeline(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !rhi.PipelineHandle {
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .topology = .triangle_list,
            .cull_mode = .none,
            .front_face = .ccw,
            .sample_count = sample_count,
            .depth_test = true,
            .depth_write = false,
            .depth_compare = .less_or_equal,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .opaque_solid,
            .label = "pbr.skybox",
        });
    }

    fn ensureMaterialsBuffer(self: *PbrRenderer, device: *rhi.Device, needed: usize) !void {
        if (needed <= self.materials_capacity and self.materials_buf.isValid()) return;
        const new_cap = @max(needed, @max(self.materials_capacity * 2, 64));
        const new_buf = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(mat_mod.GpuMaterialParams)),
            .usage = .{ .graphics_storage_read = true },
            .label = "pbr.materials_buf",
        });
        if (self.materials_buf.isValid()) device.destroyBuffer(self.materials_buf);
        self.materials_buf = new_buf;
        self.materials_capacity = new_cap;
        self.materials_dirty = true;
    }

    fn ensureJointsBuffer(self: *PbrRenderer, device: *rhi.Device, needed: usize) !void {
        if (needed <= self.joint_matrices_capacity and self.joint_matrices_buf.isValid()) return;
        const new_cap = @max(needed, @max(self.joint_matrices_capacity * 2, 256));
        const new_buf = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(math.Mat4)),
            .usage = .{ .graphics_storage_read = true },
            .label = "pbr.joint_matrices_buf",
        });
        if (self.joint_matrices_buf.isValid()) device.destroyBuffer(self.joint_matrices_buf);
        self.joint_matrices_buf = new_buf;
        self.joint_matrices_capacity = new_cap;
    }

    pub fn createMaterial(self: *PbrRenderer, desc: mat_mod.PbrMaterial) !mat_mod.MaterialHandle {
        var reused_slot: ?u32 = null;
        const slot: u32 = if (self.free_material_slots.items.len > 0) blk: {
            const s = self.free_material_slots.pop().?;
            reused_slot = s;
            self.gpu_materials.items[s] = desc.toGpuParams();
            break :blk s;
        } else blk: {
            try self.free_material_slots.ensureTotalCapacity(self.gpa, self.gpu_materials.items.len + 1);
            const s: u32 = @intCast(self.gpu_materials.items.len);
            try self.gpu_materials.append(self.gpa, desc.toGpuParams());
            break :blk s;
        };
        errdefer {
            if (reused_slot) |s| {
                self.free_material_slots.appendAssumeCapacity(s);
            } else {
                _ = self.gpu_materials.pop();
            }
        }
        const handle = try self.materials.insert(self.gpa, .{ .mat = desc, .gpu_slot = slot });
        self.materials_dirty = true;
        return handle;
    }

    pub fn destroyMaterial(self: *PbrRenderer, handle: mat_mod.MaterialHandle) void {
        if (self.materials.remove(self.gpa, handle)) |removed| {
            self.free_material_slots.appendAssumeCapacity(removed.gpu_slot);
        }
    }

    pub fn appendMesh(self: *PbrRenderer, data: *const mesh_mod.PbrMeshData) !mesh_mod.MeshSlice {
        return self.geometry.appendMesh(data);
    }

    /// Queues RGBA8 pixel data for upload to a newly created texture on the next frame's CopyPass.
    pub fn queueTextureUpload(self: *PbrRenderer, handle: rhi.TextureHandle, width: u32, height: u32, rgba_pixels: []const u8) !void {
        const copy = try self.gpa.dupe(u8, rgba_pixels);
        errdefer self.gpa.free(copy);
        try self.pending_tex_uploads.append(self.gpa, .{
            .handle = handle,
            .width = width,
            .height = height,
            .pixels = copy,
        });
    }

    /// Uploads all images, samplers, materials, and mesh primitives from a loaded `GltfScene`.
    pub fn uploadGltfScene(self: *PbrRenderer, device: *rhi.Device, scene: *const gltf_mod.GltfScene) !UploadedGltfScene {
        // Track which glTF textures are sRGB (base_color / emissive) vs linear (MR / normal / occlusion)
        const srgb_flags = try self.gpa.alloc(bool, scene.images.len);
        defer self.gpa.free(srgb_flags);
        @memset(srgb_flags, false);
        for (scene.materials) |gm| {
            if (gm.base_color_tex) |ti| {
                if (ti < scene.textures.len) {
                    if (scene.textures[ti].image_index) |ii| {
                        if (ii < srgb_flags.len) srgb_flags[ii] = true;
                    }
                }
            }
            if (gm.emissive_tex) |ti| {
                if (ti < scene.textures.len) {
                    if (scene.textures[ti].image_index) |ii| {
                        if (ii < srgb_flags.len) srgb_flags[ii] = true;
                    }
                }
            }
        }

        const initial_pending_len = self.pending_tex_uploads.items.len;
        errdefer {
            for (self.pending_tex_uploads.items[initial_pending_len..]) |item| {
                self.gpa.free(item.pixels);
            }
            self.pending_tex_uploads.items.len = initial_pending_len;
        }

        const tex_handles = try self.gpa.alloc(rhi.TextureHandle, scene.images.len);
        @memset(tex_handles, .invalid);
        errdefer {
            for (tex_handles) |th| if (th.isValid()) device.destroyTexture(th);
            self.gpa.free(tex_handles);
        }
        for (scene.images, 0..) |img, i| {
            const th = try device.createTexture(.{
                .width = img.width,
                .height = img.height,
                .format = if (srgb_flags[i]) .rgba8_srgb else .rgba8_unorm,
                .usage = .{ .sampler = true },
                .label = "gltf.image",
            });
            tex_handles[i] = th;
            try self.queueTextureUpload(th, img.width, img.height, img.pixels);
        }

        const smp_handles = try self.gpa.alloc(rhi.SamplerHandle, scene.samplers.len);
        @memset(smp_handles, .invalid);
        errdefer {
            for (smp_handles) |sh| if (sh.isValid()) device.destroySampler(sh);
            self.gpa.free(smp_handles);
        }
        for (scene.samplers, 0..) |gs, i| {
            smp_handles[i] = try device.createSampler(.{
                .min_filter = gs.min_filter,
                .mag_filter = gs.mag_filter,
                .mipmap_mode = gs.mipmap_mode,
                .address_mode_u = gs.wrap_s,
                .address_mode_v = gs.wrap_t,
                .label = "gltf.sampler",
            });
        }

        const resolveTexSmp = struct {
            fn f(
                idx_opt: ?usize,
                sc: *const gltf_mod.GltfScene,
                ths: []const rhi.TextureHandle,
                shs: []const rhi.SamplerHandle,
            ) struct { tex: rhi.TextureHandle, smp: rhi.SamplerHandle } {
                const ti = idx_opt orelse return .{ .tex = .invalid, .smp = .invalid };
                if (ti >= sc.textures.len) return .{ .tex = .invalid, .smp = .invalid };
                const gt = sc.textures[ti];
                const th: rhi.TextureHandle = if (gt.image_index) |ii| (if (ii < ths.len) ths[ii] else .invalid) else .invalid;
                const sh: rhi.SamplerHandle = if (gt.sampler_index) |si| (if (si < shs.len) shs[si] else .invalid) else .invalid;
                return .{ .tex = th, .smp = sh };
            }
        }.f;

        const initial_gpu_materials_len = self.gpu_materials.items.len;
        const mat_handles = try self.gpa.alloc(mat_mod.MaterialHandle, scene.materials.len);
        var created_mats: usize = 0;
        errdefer {
            for (mat_handles[0..created_mats]) |mh| self.destroyMaterial(mh);
            self.gpu_materials.items.len = initial_gpu_materials_len;
            var fi: usize = 0;
            while (fi < self.free_material_slots.items.len) {
                if (self.free_material_slots.items[fi] >= initial_gpu_materials_len) {
                    _ = self.free_material_slots.swapRemove(fi);
                } else {
                    fi += 1;
                }
            }
            self.gpa.free(mat_handles);
        }
        for (scene.materials, 0..) |gm, i| {
            const bc = resolveTexSmp(gm.base_color_tex, scene, tex_handles, smp_handles);
            const mr = resolveTexSmp(gm.metallic_roughness_tex, scene, tex_handles, smp_handles);
            const nm = resolveTexSmp(gm.normal_tex, scene, tex_handles, smp_handles);
            const oc = resolveTexSmp(gm.occlusion_tex, scene, tex_handles, smp_handles);
            const em = resolveTexSmp(gm.emissive_tex, scene, tex_handles, smp_handles);

            mat_handles[i] = try self.createMaterial(.{
                .base_color_factor = gm.base_color_factor,
                .metallic_factor = gm.metallic_factor,
                .roughness_factor = gm.roughness_factor,
                .occlusion_strength = gm.occlusion_strength,
                .normal_scale = gm.normal_scale,
                .emissive_factor = gm.emissive_factor,
                .alpha_mode = gm.alpha_mode,
                .alpha_cutoff = gm.alpha_cutoff,
                .double_sided = gm.double_sided,
                .unlit = gm.unlit,
                .base_color_tex = bc.tex,
                .base_color_sampler = bc.smp,
                .metallic_roughness_tex = mr.tex,
                .metallic_roughness_sampler = mr.smp,
                .normal_tex = nm.tex,
                .normal_sampler = nm.smp,
                .occlusion_tex = oc.tex,
                .occlusion_sampler = oc.smp,
                .emissive_tex = em.tex,
                .emissive_sampler = em.smp,
            });
            created_mats += 1;
        }

        const initial_verts_len = self.geometry.cpu_vertices.items.len;
        const initial_indices_len = self.geometry.cpu_indices.items.len;
        errdefer {
            self.geometry.cpu_vertices.shrinkRetainingCapacity(initial_verts_len);
            self.geometry.cpu_indices.shrinkRetainingCapacity(initial_indices_len);
            self.geometry.dirty_vertex_start = @min(self.geometry.dirty_vertex_start, initial_verts_len);
            self.geometry.dirty_index_start = @min(self.geometry.dirty_index_start, initial_indices_len);
        }

        const up_meshes = try self.gpa.alloc(UploadedGltfMesh, scene.meshes.len);
        var built_meshes: usize = 0;
        errdefer {
            for (0..built_meshes) |mi| {
                self.gpa.free(up_meshes[mi].slices);
                self.gpa.free(up_meshes[mi].materials);
            }
            self.gpa.free(up_meshes);
        }

        for (scene.meshes, 0..) |gm, mi| {
            const slices = try self.gpa.alloc(mesh_mod.MeshSlice, gm.primitives.len);
            errdefer self.gpa.free(slices);
            const mats = try self.gpa.alloc(mat_mod.MaterialHandle, gm.primitives.len);
            errdefer self.gpa.free(mats);

            for (gm.primitives, 0..) |prim, pi| {
                slices[pi] = try self.appendMesh(&prim.mesh_data);
                mats[pi] = if (prim.material_index) |mat_i|
                    (if (mat_i < mat_handles.len) mat_handles[mat_i] else self.default_material)
                else
                    self.default_material;
            }
            up_meshes[mi] = .{ .slices = slices, .materials = mats };
            built_meshes += 1;
        }

        return .{
            .gpa = self.gpa,
            .textures = tex_handles,
            .samplers = smp_handles,
            .materials = mat_handles,
            .meshes = up_meshes,
        };
    }

    pub fn beginFrame(self: *PbrRenderer) void {
        self.opaque_queue.clearRetainingCapacity();
        self.transparent_queue.clearRetainingCapacity();
        self.joint_matrices_cpu.clearRetainingCapacity();
        self.lights.clear();
        self.shadows.resetFrame();
    }

    pub fn addPointLight(self: *PbrRenderer, light: lights_mod.PointLight) void {
        if (self.lights.cpu_lights.items.len >= lights_mod.ClusterConfig.max_lights) return;
        const shadow_idx: ?u32 = if (self.shadows_enabled and light.cast_shadows)
            self.shadows.allocatePointShadow(light.position, light.range)
        else
            null;
        self.lights.addPointLight(light, shadow_idx);
    }

    pub fn addSpotLight(self: *PbrRenderer, light: lights_mod.SpotLight) void {
        if (self.lights.cpu_lights.items.len >= lights_mod.ClusterConfig.max_lights) return;
        const shadow_idx: ?u32 = if (self.shadows_enabled and light.cast_shadows)
            self.shadows.allocateSpotShadow(light.position, light.direction, light.outer_cone_radians, light.range)
        else
            null;
        self.lights.addSpotLight(light, shadow_idx);
    }

    pub const DrawDesc = struct {
        transform: math.Transform3D = .identity,
        model_matrix: ?math.Mat4 = null,
        material: ?mat_mod.MaterialHandle = null,
        color_tint: math.Color = math.Color.white,
        joint_matrices: []const math.Mat4 = &.{},
        frustum_cull: bool = true,
        cast_shadow: bool = true,
    };

    pub fn drawMeshSlice(self: *PbrRenderer, slice: mesh_mod.MeshSlice, desc: DrawDesc) void {
        const requested = desc.material orelse self.default_material;
        const resolved_material = if (self.materials.isValid(requested)) requested else self.default_material;
        const mat_entry = self.materials.getConst(resolved_material) orelse return;

        const model = desc.model_matrix orelse desc.transform.toMat4();
        var skin_offset: u32 = 0;
        var skin_count: u32 = 0;
        if (desc.joint_matrices.len > 0) {
            skin_offset = @intCast(self.joint_matrices_cpu.items.len);
            const clamped = @min(desc.joint_matrices.len, gltf_mod.max_joints_per_skin);
            self.joint_matrices_cpu.appendSlice(self.gpa, desc.joint_matrices[0..clamped]) catch return;
            skin_count = @intCast(clamped);
        }

        const is_transparent = (mat_entry.mat.alpha_mode == .blend);
        const world_center = model.mulVec4(slice.bounds.center().extend(1.0)).xyz();
        const dist_sq = world_center.sub(self.camera.position).lengthSq();

        const obj: cull_mod.SubmittedObject = .{
            .slice = slice,
            .material = resolved_material,
            .material_slot = mat_entry.gpu_slot,
            .model = model,
            .color_tint = desc.color_tint,
            .skin_offset = skin_offset,
            .skin_count = skin_count,
            .frustum_cull = desc.frustum_cull,
            .cast_shadow = desc.cast_shadow and !is_transparent,
            .transparent = is_transparent,
            .double_sided = mat_entry.mat.double_sided,
            .alpha_masked = (mat_entry.mat.alpha_mode == .mask),
            .distance_sq = dist_sq,
        };

        if (is_transparent) {
            self.transparent_queue.append(self.gpa, obj) catch {};
        } else {
            self.opaque_queue.append(self.gpa, obj) catch {};
        }
    }

    pub fn drawGltfScene(
        self: *PbrRenderer,
        scene: *const gltf_mod.GltfScene,
        uploaded: *const UploadedGltfScene,
        pose: *gltf_mod.SkeletonPose,
        root_transform: math.Transform3D,
    ) void {
        const root_mat = root_transform.toMat4();
        for (scene.nodes, 0..) |node, node_idx| {
            const mesh_idx = node.mesh orelse continue;
            if (mesh_idx >= uploaded.meshes.len) continue;
            const up_mesh = uploaded.meshes[mesh_idx];
            const world_mat = root_mat.mul(pose.world_matrices[node_idx]);

            const joints: []const math.Mat4 = if (node.skin) |sk_idx|
                pose.computeSkinMatrices(scene, sk_idx, node_idx)
            else
                &.{};

            for (up_mesh.slices, 0..) |slice, pi| {
                self.drawMeshSlice(slice, .{
                    .model_matrix = world_mat,
                    .material = up_mesh.materials[pi],
                    .joint_matrices = joints,
                });
            }
        }
    }

    /// Prepares shadow cascades, sorts opaque & transparent draws, builds GPU indirect batches,
    /// and registers all Milestone 0.4 compute + shadow + PBR passes into `RenderGraph`.
    pub fn addPasses(
        self: *PbrRenderer,
        graph: *graph_mod.RenderGraph,
        device: *rhi.Device,
        viewport_w: u32,
        viewport_h: u32,
        color_target: graph_mod.TargetRef,
        resolve_target: ?graph_mod.TargetRef,
        depth_target: graph_mod.TargetRef,
        color_format: rhi.TextureFormat,
        depth_format: rhi.TextureFormat,
        sample_count: rhi.SampleCount,
        clear_color: math.Color,
    ) !void {
        try self.configureTarget(device, color_format, depth_format, sample_count);

        const aspect = @as(f32, @floatFromInt(@max(viewport_w, 1))) / @as(f32, @floatFromInt(@max(viewport_h, 1)));
        const frustum = self.camera.frustum(aspect);

        self.shadows.cascades = shadows_mod.computeCsmCascades(self.camera, aspect, self.sun.direction, self.shadows.config);

        // Sort opaque objects by (double_sided, material handle, first_index) so batches share pipeline & material.
        std.mem.sort(cull_mod.SubmittedObject, self.opaque_queue.items, {}, struct {
            fn lessThan(_: void, a: cull_mod.SubmittedObject, b: cull_mod.SubmittedObject) bool {
                if (a.double_sided != b.double_sided) return !a.double_sided;
                if (a.material.index != b.material.index) return a.material.index < b.material.index;
                return a.slice.first_index < b.slice.first_index;
            }
        }.lessThan);

        // Recompute transparent distances against current camera before sorting back-to-front.
        for (self.transparent_queue.items) |*item| {
            const world_center = item.model.mulVec4(item.slice.bounds.center().extend(1.0)).xyz();
            item.distance_sq = world_center.sub(self.camera.position).lengthSq();
        }
        std.mem.sort(cull_mod.SubmittedObject, self.transparent_queue.items, {}, struct {
            fn lessThan(_: void, a: cull_mod.SubmittedObject, b: cull_mod.SubmittedObject) bool {
                return a.distance_sq > b.distance_sq;
            }
        }.lessThan);

        try self.culler.prepareOpaqueObjects(
            device,
            self.opaque_queue.items,
            frustum,
            self.frustum_culling_enabled,
        );

        // Append transparent object data right after opaque objects so `pbr_mesh.vert.hlsl`
        // can index `objects[first_instance]` seamlessly for transparent `drawIndexed` calls too!
        const opaque_count = self.opaque_queue.items.len;
        const total_count = opaque_count + self.transparent_queue.items.len;
        if (total_count > 0) {
            try self.culler.ensureCapacity(device, total_count);
            for (self.transparent_queue.items) |item| {
                try self.culler.cpu_objects.append(self.gpa, .{
                    .model = item.model,
                    .normal_matrix = item.model.normalMatrix(),
                    .meta = .{ item.material_slot, item.skin_offset, item.skin_count, 0 },
                    .color_tint = .{ item.color_tint.r, item.color_tint.g, item.color_tint.b, item.color_tint.a },
                });
            }
        }
        self.total_objects_buf_count = total_count;

        try self.ensureMaterialsBuffer(device, self.gpu_materials.items.len);
        try self.ensureJointsBuffer(device, @max(self.joint_matrices_cpu.items.len, 1));

        const visible_opaque = self.culler.visibleCountCpu();
        self.last_stats = .{
            .submitted_opaque = @intCast(opaque_count),
            .submitted_transparent = @intCast(self.transparent_queue.items.len),
            .indirect_batches = @intCast(self.culler.opaque_batches.items.len),
            .cpu_culled_opaque = @intCast(opaque_count - visible_opaque),
            .active_lights = @intCast(self.lights.cpu_lights.items.len),
            .shadow_atlas_tiles = @intCast(self.shadows.atlas_tasks.items.len),
            .skinned_joints = @intCast(self.joint_matrices_cpu.items.len),
        };

        const res_cull = graph.declareResource();
        const res_clusters = graph.declareResource();
        const res_csm = graph.declareResource();
        const res_atlas = graph.declareResource();

        const PassCtx = struct {
            pbr: *PbrRenderer,
            dev: *rhi.Device,
            w: u32,
            h: u32,
            cascade_idx: u8 = 0,
        };
        const ctx = try graph.arena.create(PassCtx);
        ctx.* = .{ .pbr = self, .dev = device, .w = viewport_w, .h = viewport_h };

        // 1. CopyPass upload task
        try graph.addUpload(.{
            .name = "pbr.upload",
            .ctx = ctx,
            .execute = struct {
                fn run(cp: *rhi.CopyPass, raw: ?*anyopaque) !void {
                    const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                    try c.pbr.performUploads(c.dev, cp);
                }
            }.run,
        });

        // 2. Compute: Frustum Cull -> Indirect Commands
        const use_gpu_cull = self.gpu_cull_enabled and self.culler.cull_pipeline.isValid() and opaque_count > 0;
        if (use_gpu_cull) {
            const st_bufs = try graph.arena.dupe(rhi.StorageBufferRWBinding, &.{.{
                .buffer = self.culler.indirect_cmds_buf,
                .cycle = true,
            }});
            _ = try graph.addComputePass(.{
                .name = "compute.frustum_cull",
                .writes = &.{res_cull},
                .storage_buffers = st_bufs,
                .ctx = ctx,
                .execute = struct {
                    fn run(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
                        const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                        const asp = @as(f32, @floatFromInt(@max(c.w, 1))) / @as(f32, @floatFromInt(@max(c.h, 1)));
                        const fr = c.pbr.camera.frustum(asp);
                        c.pbr.culler.dispatchCull(cp, fr, c.pbr.frustum_culling_enabled);
                    }
                }.run,
            });
        }

        // 3. Compute: Clustered Forward+ Light Grid
        if (self.lights.cull_pipeline.isValid()) {
            const st_bufs = try graph.arena.dupe(rhi.StorageBufferRWBinding, &.{
                .{ .buffer = self.lights.cluster_grid_buf, .cycle = true },
                .{ .buffer = self.lights.cluster_indices_buf, .cycle = true },
            });
            _ = try graph.addComputePass(.{
                .name = "compute.cluster_lights",
                .writes = &.{res_clusters},
                .storage_buffers = st_bufs,
                .ctx = ctx,
                .execute = struct {
                    fn run(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
                        const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                        c.pbr.lights.dispatchCull(cp, c.pbr.camera, c.w, c.h);
                    }
                }.run,
            });
        }

        // 4. Graphics: CSM 4 Cascades + Spot/Point Shadow Atlas
        const need_csm_init = (self.csm_init_mask != 0b1111);
        const need_atlas_init = !self.atlas_initialized;
        const shadow_flags = self.shadowEnableFlags();
        const csm_active = (shadow_flags & shadow_flag_csm) != 0;
        const atlas_active = (shadow_flags & shadow_flag_atlas) != 0;
        const run_csm = csm_active or need_csm_init;
        const run_atlas = atlas_active or need_atlas_init;
        if (run_csm) {
            const csm_names = [4][]const u8{ "pass.csm_0", "pass.csm_1", "pass.csm_2", "pass.csm_3" };
            for (0..shadows_mod.csm_cascade_count) |ci| {
                const c_ctx = try graph.arena.create(PassCtx);
                c_ctx.* = .{ .pbr = self, .dev = device, .w = viewport_w, .h = viewport_h, .cascade_idx = @intCast(ci) };
                _ = try graph.addGraphicsPass(.{
                    .name = csm_names[ci],
                    .writes = &.{res_csm},
                    .depth_target = .{
                        .target = .{ .external = self.shadows.csm_texture },
                        .load_op = .clear,
                        .store_op = .store,
                        .clear_depth = 1.0,
                        .layer = @intCast(ci),
                        .cycle = (ci == 0),
                    },
                    .ctx = c_ctx,
                    .execute = struct {
                        fn run(rp: *rhi.RenderPass, raw: ?*anyopaque) !void {
                            const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                            if ((c.pbr.shadowEnableFlags() & shadow_flag_csm) != 0) {
                                c.pbr.renderShadowCascade(rp, c.cascade_idx);
                            }
                            c.pbr.csm_init_mask |= @as(u4, 1) << @intCast(c.cascade_idx);
                            c.pbr.shadows_initialized = (c.pbr.csm_init_mask == 0b1111 and c.pbr.atlas_initialized);
                        }
                    }.run,
                });
            }
        }
        if (run_atlas) {
            _ = try graph.addGraphicsPass(.{
                .name = "pass.shadow_atlas",
                .writes = &.{res_atlas},
                .depth_target = .{
                    .target = .{ .external = self.shadows.atlas_texture },
                    .load_op = .clear,
                    .store_op = .store,
                    .clear_depth = 1.0,
                    .cycle = true,
                },
                .ctx = ctx,
                .execute = struct {
                    fn run(rp: *rhi.RenderPass, raw: ?*anyopaque) !void {
                        const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                        if ((c.pbr.shadowEnableFlags() & shadow_flag_atlas) != 0) {
                            c.pbr.renderShadowAtlas(rp);
                        }
                        c.pbr.atlas_initialized = true;
                        c.pbr.shadows_initialized = (c.pbr.csm_init_mask == 0b1111 and c.pbr.atlas_initialized);
                    }
                }.run,
            });
        }

        // 5. Graphics: Main PBR + Skybox + Transparent Pass
        var reads_buf: [4]graph_mod.ResourceId = undefined;
        var reads_len: usize = 0;
        if (use_gpu_cull) {
            reads_buf[reads_len] = res_cull;
            reads_len += 1;
        }
        if (self.lights.cull_pipeline.isValid()) {
            reads_buf[reads_len] = res_clusters;
            reads_len += 1;
        }
        if (run_csm) {
            reads_buf[reads_len] = res_csm;
            reads_len += 1;
        }
        if (run_atlas) {
            reads_buf[reads_len] = res_atlas;
            reads_len += 1;
        }

        const ct_slice = try graph.arena.dupe(graph_mod.GraphColorAttachment, &.{.{
            .target = color_target,
            .resolve_target = resolve_target,
            .load_op = .clear,
            .store_op = if (resolve_target != null) .resolve else .store,
            .clear_color = clear_color,
        }});
        _ = try graph.addGraphicsPass(.{
            .name = "pass.pbr_main",
            .reads = reads_buf[0..reads_len],
            .color_targets = ct_slice,
            .depth_target = .{
                .target = depth_target,
                .load_op = .clear,
                .store_op = .dont_care,
                .stencil_load_op = if (depth_format.hasStencil()) .clear else .dont_care,
                .stencil_store_op = .dont_care,
                .clear_depth = 1.0,
            },
            .ctx = ctx,
            .execute = struct {
                fn run(rp: *rhi.RenderPass, raw: ?*anyopaque) !void {
                    const c: *PassCtx = @ptrCast(@alignCast(raw.?));
                    c.pbr.renderMainPass(rp, c.w, c.h);
                }
            }.run,
        });
    }

    fn performUploads(self: *PbrRenderer, device: *rhi.Device, cp: *rhi.CopyPass) !void {
        try self.geometry.uploadIfDirty(device, cp);
        try self.ibl.uploadIfDirty(cp);

        var uploaded: usize = 0;
        defer if (uploaded > 0) {
            const remaining = self.pending_tex_uploads.items.len - uploaded;
            if (remaining > 0) {
                std.mem.copyForwards(
                    PendingTextureUpload,
                    self.pending_tex_uploads.items[0..remaining],
                    self.pending_tex_uploads.items[uploaded..],
                );
            }
            self.pending_tex_uploads.items.len = remaining;
        };

        for (self.pending_tex_uploads.items) |item| {
            try cp.uploadTexture(item.handle, .{
                .width = item.width,
                .height = item.height,
                .cycle = true,
            }, item.pixels);
            self.gpa.free(item.pixels);
            uploaded += 1;
        }

        if (self.materials_dirty and self.gpu_materials.items.len > 0) {
            try cp.uploadBufferWithCycle(
                self.materials_buf,
                0,
                std.mem.sliceAsBytes(self.gpu_materials.items),
                true,
            );
            self.materials_dirty = false;
        }

        if (self.joint_matrices_cpu.items.len > 0) {
            try cp.uploadBufferWithCycle(
                self.joint_matrices_buf,
                0,
                std.mem.sliceAsBytes(self.joint_matrices_cpu.items),
                true,
            );
        } else {
            const id_mat = math.Mat4.identity;
            try cp.uploadBufferWithCycle(self.joint_matrices_buf, 0, std.mem.asBytes(&id_mat), true);
        }

        try self.lights.uploadLights(cp);
        try self.shadows.uploadAtlasEntries(cp);
        const gpu_cull_active = self.gpu_cull_enabled and self.culler.cull_pipeline.isValid() and self.opaque_queue.items.len > 0;
        try self.culler.upload(cp, gpu_cull_active);
    }

    fn bindGeometryAndObjectBuffers(self: *const PbrRenderer, rp: *rhi.RenderPass) void {
        const vb_bindings = [_]rhi.BufferBinding{
            .{ .buffer = self.geometry.vertex_buffer, .offset = 0 },
            .{ .buffer = self.culler.instance_id_vb, .offset = 0 },
        };
        rp.bindVertexBuffers(0, &vb_bindings);
        rp.bindIndexBuffer(.{ .buffer = self.geometry.index_buffer, .offset = 0 }, .u32);
        rp.bindVertexStorageBuffers(0, &.{ self.culler.objects_buf, self.joint_matrices_buf });
    }

    fn selectShadowPipeline(self: *const PbrRenderer, item: cull_mod.SubmittedObject) rhi.PipelineHandle {
        if (item.alpha_masked) {
            const mask_pipe = if (item.double_sided and self.shadows.shadow_mask_double_sided_pipeline.isValid())
                self.shadows.shadow_mask_double_sided_pipeline
            else
                self.shadows.shadow_mask_pipeline;
            if (mask_pipe.isValid()) return mask_pipe;
        }
        if (item.double_sided and self.shadows.shadow_double_sided_pipeline.isValid()) {
            return self.shadows.shadow_double_sided_pipeline;
        }
        return self.shadows.shadow_pipeline;
    }

    fn isMaskShadowPipeline(self: *const PbrRenderer, pipe: rhi.PipelineHandle) bool {
        return (self.shadows.shadow_mask_pipeline.isValid() and pipe.eql(self.shadows.shadow_mask_pipeline)) or
            (self.shadows.shadow_mask_double_sided_pipeline.isValid() and pipe.eql(self.shadows.shadow_mask_double_sided_pipeline));
    }

    fn drawShadowItems(
        self: *const PbrRenderer,
        rp: *rhi.RenderPass,
        bound_pipe: *rhi.PipelineHandle,
        bound_mask_buf: *bool,
        last_mask_mat: *?mat_mod.MaterialHandle,
    ) void {
        for (self.opaque_queue.items, 0..) |item, idx| {
            if (!item.cast_shadow) continue;
            const pipe = self.selectShadowPipeline(item);
            if (!pipe.isValid()) continue;
            if (!pipe.eql(bound_pipe.*)) {
                rp.bindPipeline(pipe);
                bound_pipe.* = pipe;
                if (self.isMaskShadowPipeline(pipe) and !bound_mask_buf.*) {
                    rp.bindFragmentStorageBuffers(0, &.{self.materials_buf});
                    bound_mask_buf.* = true;
                }
            }
            if (self.isMaskShadowPipeline(pipe)) {
                if (last_mask_mat.* == null or !last_mask_mat.*.?.eql(item.material)) {
                    const mat = if (self.materials.getConst(item.material)) |m| m.mat else mat_mod.PbrMaterial{};
                    const tex = if (mat.base_color_tex.isValid()) mat.base_color_tex else self.default_white_tex;
                    const smp = if (mat.base_color_sampler.isValid()) mat.base_color_sampler else self.default_sampler;
                    rp.bindFragmentSamplers(0, &.{.{ .texture = tex, .sampler = smp }});
                    last_mask_mat.* = item.material;
                }
            }
            rp.drawIndexed(item.slice.index_count, 1, item.slice.first_index, item.slice.vertex_offset, @intCast(idx));
        }
    }

    fn renderShadowCascade(self: *const PbrRenderer, rp: *rhi.RenderPass, cascade_idx: u8) void {
        if (!self.shadows.shadow_pipeline.isValid() or !self.geometry.vertex_buffer.isValid()) return;
        if (self.opaque_queue.items.len == 0) return;

        const res: f32 = @floatFromInt(self.shadows.config.csm_resolution);
        rp.setViewport(.{ .width = res, .height = res });
        rp.setScissor(.{ .width = @intCast(self.shadows.config.csm_resolution), .height = @intCast(self.shadows.config.csm_resolution) });
        self.bindGeometryAndObjectBuffers(rp);
        rp.pushVertexUniform(0, std.mem.asBytes(&self.shadows.cascades[cascade_idx].view_proj));

        var bound_pipe: rhi.PipelineHandle = .invalid;
        var bound_mask_buf = false;
        var last_mask_mat: ?mat_mod.MaterialHandle = null;
        self.drawShadowItems(rp, &bound_pipe, &bound_mask_buf, &last_mask_mat);
    }

    fn renderShadowAtlas(self: *const PbrRenderer, rp: *rhi.RenderPass) void {
        if (!self.shadows.shadow_pipeline.isValid() or !self.geometry.vertex_buffer.isValid()) return;
        if (self.opaque_queue.items.len == 0) return;

        self.bindGeometryAndObjectBuffers(rp);

        var bound_pipe: rhi.PipelineHandle = .invalid;
        var bound_mask_buf = false;
        var last_mask_mat: ?mat_mod.MaterialHandle = null;

        for (self.shadows.atlas_tasks.items) |task| {
            const ts: f32 = @floatFromInt(task.tile_size);
            rp.setViewport(.{
                .x = @floatFromInt(task.tile_x),
                .y = @floatFromInt(task.tile_y),
                .width = ts,
                .height = ts,
            });
            rp.setScissor(.{
                .x = @intCast(task.tile_x),
                .y = @intCast(task.tile_y),
                .width = @intCast(task.tile_size),
                .height = @intCast(task.tile_size),
            });
            rp.pushVertexUniform(0, std.mem.asBytes(&task.view_proj));
            self.drawShadowItems(rp, &bound_pipe, &bound_mask_buf, &last_mask_mat);
        }
    }

    fn materialTextureBindings(self: *const PbrRenderer, mat_handle: mat_mod.MaterialHandle) [10]rhi.TextureSamplerBinding {
        const mat = if (self.materials.getConst(mat_handle)) |m| m.mat else mat_mod.PbrMaterial{};

        const pickTex = struct {
            fn f(h: rhi.TextureHandle, fallback: rhi.TextureHandle) rhi.TextureHandle {
                return if (h.isValid()) h else fallback;
            }
        }.f;
        const pickSmp = struct {
            fn f(h: rhi.SamplerHandle, fallback: rhi.SamplerHandle) rhi.SamplerHandle {
                return if (h.isValid()) h else fallback;
            }
        }.f;

        return [10]rhi.TextureSamplerBinding{
            .{ .texture = pickTex(mat.base_color_tex, self.default_white_tex), .sampler = pickSmp(mat.base_color_sampler, self.default_sampler) },
            .{ .texture = pickTex(mat.metallic_roughness_tex, self.default_white_tex), .sampler = pickSmp(mat.metallic_roughness_sampler, self.default_sampler) },
            .{ .texture = pickTex(mat.normal_tex, self.default_normal_tex), .sampler = pickSmp(mat.normal_sampler, self.default_sampler) },
            .{ .texture = pickTex(mat.occlusion_tex, self.default_white_tex), .sampler = pickSmp(mat.occlusion_sampler, self.default_sampler) },
            .{ .texture = pickTex(mat.emissive_tex, self.default_white_tex), .sampler = pickSmp(mat.emissive_sampler, self.default_sampler) },
            .{ .texture = self.ibl.irradiance_cube, .sampler = self.ibl.cube_sampler },
            .{ .texture = self.ibl.prefiltered_cube, .sampler = self.ibl.cube_sampler },
            .{ .texture = self.ibl.brdf_lut, .sampler = self.ibl.lut_sampler },
            .{ .texture = self.shadows.csm_texture, .sampler = self.shadows.shadow_sampler },
            .{ .texture = self.shadows.atlas_texture, .sampler = self.shadows.shadow_sampler },
        };
    }

    fn bindMaterialTextures(self: *const PbrRenderer, rp: *rhi.RenderPass, mat_handle: mat_mod.MaterialHandle) void {
        rp.bindFragmentSamplers(0, &self.materialTextureBindings(mat_handle));
    }

    fn hasShadowCasters(self: *const PbrRenderer) bool {
        for (self.opaque_queue.items) |item| {
            if (item.cast_shadow) return true;
        }
        return false;
    }

    fn shadowEnableFlags(self: *const PbrRenderer) u32 {
        if (!self.shadows_enabled or !self.shadows.shadow_pipeline.isValid() or !self.hasShadowCasters()) {
            return 0;
        }
        var flags: u32 = 0;
        if (self.sun.cast_shadows) flags |= shadow_flag_csm;
        if (self.shadows.atlas_tasks.items.len > 0) flags |= shadow_flag_atlas;
        return flags;
    }

    fn buildSceneUniform(self: *const PbrRenderer, viewport_w: u32, viewport_h: u32) PbrSceneUniform {
        const fw: f32 = @floatFromInt(@max(viewport_w, 1));
        const fh: f32 = @floatFromInt(@max(viewport_h, 1));
        const sun_dir = self.sun.direction.normalize();
        return .{
            .camera_pos_ibl = .{ self.camera.position.x, self.camera.position.y, self.camera.position.z, self.ibl_intensity },
            .sun_dir_intensity = .{ sun_dir.x, sun_dir.y, sun_dir.z, self.sun.intensity },
            .sun_color_enabled = .{ self.sun.color.r, self.sun.color.g, self.sun.color.b, @floatFromInt(self.shadowEnableFlags()) },
            .csm_splits = .{
                self.shadows.cascades[0].split_depth,
                self.shadows.cascades[1].split_depth,
                self.shadows.cascades[2].split_depth,
                self.shadows.cascades[3].split_depth,
            },
            .cluster_params = .{ fw, fh, @max(self.camera.near, 1e-3), @max(self.camera.far, self.camera.near + 1.0) },
            .cluster_dims = .{
                lights_mod.ClusterConfig.tiles_x,
                lights_mod.ClusterConfig.tiles_y,
                lights_mod.ClusterConfig.slices_z,
                self.ibl.prefilter_mip_levels -| 1,
            },
            .shadow_params = .{
                1.0 / @as(f32, @floatFromInt(self.shadows.config.csm_resolution)),
                1.0 / @as(f32, @floatFromInt(self.shadows.config.atlas_resolution)),
                0.02,
                0.025,
            },
            .csm_view_proj = .{
                self.shadows.cascades[0].view_proj,
                self.shadows.cascades[1].view_proj,
                self.shadows.cascades[2].view_proj,
                self.shadows.cascades[3].view_proj,
            },
        };
    }

    fn renderMainPass(self: *const PbrRenderer, rp: *rhi.RenderPass, viewport_w: u32, viewport_h: u32) void {
        const fw: f32 = @floatFromInt(@max(viewport_w, 1));
        const fh: f32 = @floatFromInt(@max(viewport_h, 1));
        const aspect = fw / fh;
        const view = self.camera.viewMatrix();
        const proj = self.camera.projMatrix(aspect);
        const vp = proj.mul(view);

        rp.setViewport(.{ .width = fw, .height = fh });
        rp.setScissor(.{ .width = @intCast(@max(viewport_w, 1)), .height = @intCast(@max(viewport_h, 1)) });

        const cam_u: PbrCameraUniform = .{
            .view_proj = vp,
            .view_mat = view,
            .camera_pos = .{ self.camera.position.x, self.camera.position.y, self.camera.position.z, 1.0 },
        };
        const scene_u = self.buildSceneUniform(viewport_w, viewport_h);

        // 1. Opaque GPU-Driven Indirect Batches
        if (self.opaque_pipe.isValid() and self.geometry.vertex_buffer.isValid() and self.culler.opaque_batches.items.len > 0) {
            var bound_opaque_pipe: rhi.PipelineHandle = .invalid;
            for (self.culler.opaque_batches.items) |batch| {
                const is_ds = if (self.materials.getConst(batch.material)) |m| m.mat.double_sided else false;
                const target_pipe = if (is_ds and self.opaque_double_sided_pipe.isValid())
                    self.opaque_double_sided_pipe
                else
                    self.opaque_pipe;
                if (!target_pipe.eql(bound_opaque_pipe)) {
                    rp.bindPipeline(target_pipe);
                    self.bindGeometryAndObjectBuffers(rp);
                    rp.bindFragmentStorageBuffers(0, &.{
                        self.materials_buf,
                        self.lights.lights_buf,
                        self.lights.cluster_grid_buf,
                        self.lights.cluster_indices_buf,
                        self.shadows.atlas_entries_buf,
                    });
                    rp.pushVertexUniform(0, std.mem.asBytes(&cam_u));
                    rp.pushFragmentUniform(0, std.mem.asBytes(&scene_u));
                    bound_opaque_pipe = target_pipe;
                }
                self.bindMaterialTextures(rp, batch.material);
                const byte_offset: u32 = batch.first_command * @sizeOf(rhi.IndexedIndirectDrawCommand);
                rp.drawIndexedIndirect(self.culler.indirect_cmds_buf, byte_offset, batch.command_count);
            }
        }

        // 2. Skybox
        if (self.skybox_enabled and self.skybox_pipe.isValid()) {
            var rot_view = view;
            rot_view.cols[3] = .{ 0, 0, 0, 1 };
            const inv_vp = proj.mul(rot_view).inverse() orelse math.Mat4.identity;
            const sky_v: SkyboxVertUniform = .{
                .inv_view_proj = inv_vp,
                .sky_params = .{ self.ibl_intensity, 0, 0, 0 },
            };
            const sky_f: SkyboxFragUniform = .{
                .sky_params = .{ self.ibl_intensity, 0, 0, 0 },
            };
            rp.bindPipeline(self.skybox_pipe);
            rp.bindFragmentSamplers(0, &.{.{ .texture = self.ibl.env_cube, .sampler = self.ibl.cube_sampler }});
            rp.pushVertexUniform(0, std.mem.asBytes(&sky_v));
            rp.pushFragmentUniform(0, std.mem.asBytes(&sky_f));
            rp.draw(3, 1, 0, 0);
        }

        // 3. Back-to-Front Transparent Objects
        if (self.blend_pipe.isValid() and self.geometry.vertex_buffer.isValid() and self.transparent_queue.items.len > 0) {
            const camera_frustum = self.camera.frustum(aspect);
            var bound_blend_pipe: rhi.PipelineHandle = .invalid;
            const base_idx: u32 = @intCast(self.opaque_queue.items.len);
            for (self.transparent_queue.items, 0..) |item, ti| {
                if (self.frustum_culling_enabled and item.frustum_cull) {
                    const world_bounds = item.slice.bounds.transform(item.model);
                    if (!camera_frustum.intersectsAabb(world_bounds)) continue;
                }
                const target_pipe = if (item.double_sided and self.blend_double_sided_pipe.isValid())
                    self.blend_double_sided_pipe
                else
                    self.blend_pipe;
                if (!target_pipe.eql(bound_blend_pipe)) {
                    rp.bindPipeline(target_pipe);
                    self.bindGeometryAndObjectBuffers(rp);
                    rp.bindFragmentStorageBuffers(0, &.{
                        self.materials_buf,
                        self.lights.lights_buf,
                        self.lights.cluster_grid_buf,
                        self.lights.cluster_indices_buf,
                        self.shadows.atlas_entries_buf,
                    });
                    rp.pushVertexUniform(0, std.mem.asBytes(&cam_u));
                    rp.pushFragmentUniform(0, std.mem.asBytes(&scene_u));
                    bound_blend_pipe = target_pipe;
                }
                self.bindMaterialTextures(rp, item.material);
                rp.drawIndexed(item.slice.index_count, 1, item.slice.first_index, item.slice.vertex_offset, base_idx + @as(u32, @intCast(ti)));
            }
        }
    }
};

test "PbrRenderer executes full Milestone 0.4 RenderGraph (compute cull + cluster + CSM + atlas + PBR) headlessly" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 1, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 2, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    const glb = try gltf_mod.buildTestSkinnedGlb(std.testing.allocator, 8, 8);
    defer std.testing.allocator.free(glb);
    var scene = try gltf_mod.loadGlb(std.testing.allocator, glb, null, null);
    defer scene.deinit();
    var uploaded = try pbr.uploadGltfScene(&dev, &scene);
    defer uploaded.deinit(&dev, &pbr);
    var pose = try gltf_mod.SkeletonPose.init(std.testing.allocator, &scene);
    defer pose.deinit();
    pose.sampleClip(&scene, 0, 0.5, true);
    pose.updateWorldTransforms(&scene);

    var cube_mesh = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube_mesh.deinit(std.testing.allocator);
    const cube_slice = try pbr.appendMesh(&cube_mesh);

    const glass_mat = try pbr.createMaterial(.{
        .base_color_factor = math.Color.rgba(0.4, 0.8, 1.0, 0.45),
        .alpha_mode = .blend,
    });

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    pbr.beginFrame();
    pbr.drawGltfScene(&scene, &uploaded, &pose, .identity);
    pbr.drawMeshSlice(cube_slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(2, 0, 0)) });
    pbr.drawMeshSlice(cube_slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(-2, 0, 0)), .material = glass_mat });
    pbr.addPointLight(.{ .position = math.Vec3.init(0, 3, 0), .range = 10.0, .cast_shadows = true });
    pbr.addSpotLight(.{ .position = math.Vec3.init(3, 4, 2), .direction = math.Vec3.init(-1, -1, -1), .cast_shadows = true });

    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 1280,
        .height = 720,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 1280,
        .height = 720,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 1280, 720, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.slate_dark);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    _ = try rg.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);

    const counters = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 2), counters.compute_passes);
    try std.testing.expectEqual(@as(u32, 2), counters.compute_dispatches);
    try std.testing.expectEqual(@as(u32, 6), counters.render_passes); // 4 CSM + 1 atlas + 1 pbr_main
    try std.testing.expect(counters.indirect_draw_calls > 0);
    try std.testing.expectEqual(@as(u32, 2), pbr.last_stats.submitted_opaque);
    try std.testing.expectEqual(@as(u32, 1), pbr.last_stats.submitted_transparent);
    try std.testing.expectEqual(@as(u32, 7), pbr.last_stats.shadow_atlas_tiles);
}

test "PbrRenderer.performUploads compacts uploaded prefix on partial error without double-free" {
    const platform = @import("gamique_platform");
    const test_bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 1, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 2, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    // Case 1: partial failure compacts uploaded prefix so retry succeeds cleanly.
    {
        var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
        defer dev.deinit();

        var pbr = try PbrRenderer.init(std.testing.allocator, &dev, test_bundle, .{});
        defer pbr.deinit(&dev);

        try std.testing.expectEqual(@as(usize, 3), pbr.pending_tex_uploads.items.len);

        const bad_pixels = try std.testing.allocator.dupe(u8, &.{ 1, 2, 3, 4 });
        errdefer std.testing.allocator.free(bad_pixels);
        try pbr.pending_tex_uploads.append(std.testing.allocator, .{
            .handle = .invalid,
            .width = 1,
            .height = 1,
            .pixels = bad_pixels,
        });

        const valid_tex = try dev.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "test.valid_after_bad",
        });
        defer dev.destroyTexture(valid_tex);

        const valid_pixels = try std.testing.allocator.dupe(u8, &.{ 10, 20, 30, 255 });
        errdefer std.testing.allocator.free(valid_pixels);
        try pbr.pending_tex_uploads.append(std.testing.allocator, .{
            .handle = valid_tex,
            .width = 1,
            .height = 1,
            .pixels = valid_pixels,
        });

        {
            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            try std.testing.expectError(error.InvalidHandle, pbr.performUploads(&dev, &cp));
            cp.end();
            dev.cancel(&cmd);
        }

        // The 3 default solid textures were uploaded & freed and compacted out.
        try std.testing.expectEqual(@as(usize, 2), pbr.pending_tex_uploads.items.len);
        try std.testing.expectEqual(rhi.TextureHandle.invalid, pbr.pending_tex_uploads.items[0].handle);
        try std.testing.expect(pbr.pending_tex_uploads.items[1].handle.eql(valid_tex));

        // Remove the bad entry and retry remaining upload.
        const removed = pbr.pending_tex_uploads.orderedRemove(0);
        std.testing.allocator.free(removed.pixels);

        {
            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            try pbr.performUploads(&dev, &cp);
            cp.end();
            try dev.submit(&cmd);
        }
        try std.testing.expectEqual(@as(usize, 0), pbr.pending_tex_uploads.items.len);
    }

    // Case 2: immediate deinit after partial failure must not double-free or leak.
    {
        var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
        defer dev.deinit();

        var pbr = try PbrRenderer.init(std.testing.allocator, &dev, test_bundle, .{});
        defer pbr.deinit(&dev);

        const bad_pixels = try std.testing.allocator.dupe(u8, &.{ 9, 8, 7, 6 });
        try pbr.pending_tex_uploads.append(std.testing.allocator, .{
            .handle = .invalid,
            .width = 1,
            .height = 1,
            .pixels = bad_pixels,
        });

        var cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&cmd);
        try std.testing.expectError(error.InvalidHandle, pbr.performUploads(&dev, &cp));
        cp.end();
        dev.cancel(&cmd);

        try std.testing.expectEqual(@as(usize, 1), pbr.pending_tex_uploads.items.len);
    }
}

test "PbrRenderer binds default_white_tex for emissive fallback and respects explicit emissive_tex" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, null, .{});
    defer pbr.deinit(&dev);

    const emissive_mat = try pbr.createMaterial(.{
        .emissive_factor = math.Vec3.init(1.2, 3.8, 5.2),
    });
    const fallback_bindings = pbr.materialTextureBindings(emissive_mat);
    try std.testing.expect(fallback_bindings[4].texture.eql(pbr.default_white_tex));

    const explicit_tex = try dev.createTexture(.{
        .width = 2,
        .height = 2,
        .format = .rgba8_srgb,
        .usage = .{ .sampler = true },
        .label = "test.emissive",
    });
    defer dev.destroyTexture(explicit_tex);

    const textured_mat = try pbr.createMaterial(.{
        .emissive_factor = math.Vec3.init(1.0, 1.0, 1.0),
        .emissive_tex = explicit_tex,
    });
    const explicit_bindings = pbr.materialTextureBindings(textured_mat);
    try std.testing.expect(explicit_bindings[4].texture.eql(explicit_tex));

    const def_mat = pbr.materials.getConst(pbr.default_material).?.mat;
    try std.testing.expectEqual(@as(f32, 0.0), def_mat.emissive_factor.x);
    try std.testing.expectEqual(@as(f32, 0.0), def_mat.emissive_factor.y);
    try std.testing.expectEqual(@as(f32, 0.0), def_mat.emissive_factor.z);
}

test "PbrRenderer gates CSM vs shadow atlas independently and clears stale shadow state when no casters exist" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 1, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 2, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    var cube = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    const cube_slice = try pbr.appendMesh(&cube);

    const glass_mat = try pbr.createMaterial(.{
        .base_color_factor = math.Color.rgba(0.4, 0.7, 1.0, 0.5),
        .alpha_mode = .blend,
    });

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    const runGraphFrame = struct {
        fn run(
            r: *PbrRenderer,
            d: *rhi.Device,
            w: *platform.MockWindow,
            p: *graph_mod.TransientTexturePool,
            a: *core.FrameArena,
            frame_idx: u64,
        ) !u32 {
            a.reset();
            var rg = graph_mod.RenderGraph.init(a.allocator());
            const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
                .width = 320,
                .height = 240,
                .format = .rgba16_float,
                .usage = .{ .color_target = true, .sampler = true },
            });
            const depth_rt = try rg.createTransientTexture("depth_rt", .{
                .width = 320,
                .height = 240,
                .format = d.depthStencilFormat(),
                .usage = .{ .depth_stencil_target = true },
            });
            try r.addPasses(&rg, d, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, d.depthStencilFormat(), .x1, math.Color.black);
            d.resetFrameCounters();
            var cmd = try d.beginCommandBuffer();
            _ = try d.acquireSwapchain(&cmd, w);
            _ = try rg.executeWithPool(d, &cmd, p, frame_idx, null, null);
            try d.submit(&cmd);
            return d.frameCounters().render_passes;
        }
    }.run;

    // Frame 1: CSM + atlas active with opaque caster.
    pbr.beginFrame();
    pbr.drawMeshSlice(cube_slice, .{});
    pbr.addPointLight(.{ .position = math.Vec3.init(0, 3, 0), .range = 10.0, .cast_shadows = true });
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(-1, -1, 0), .cast_shadows = true });
    try std.testing.expectEqual(@as(u32, 6), try runGraphFrame(&pbr, &dev, &win, &pool, &arena, 1));
    try std.testing.expectEqual(@as(u32, 3), pbr.shadowEnableFlags());
    try std.testing.expectEqual(@as(f32, 3.0), pbr.buildSceneUniform(320, 240).sun_color_enabled[3]);

    // Frame 2: sun.cast_shadows = false must still run and sample spot/point atlas shadows.
    pbr.sun.cast_shadows = false;
    pbr.beginFrame();
    pbr.drawMeshSlice(cube_slice, .{});
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(-1, -1, 0), .cast_shadows = true });
    try std.testing.expectEqual(@as(u32, 2), try runGraphFrame(&pbr, &dev, &win, &pool, &arena, 2)); // 1 atlas + 1 main
    try std.testing.expectEqual(@as(u32, PbrRenderer.shadow_flag_atlas), pbr.shadowEnableFlags());
    try std.testing.expectEqual(@as(f32, 2.0), pbr.buildSceneUniform(320, 240).sun_color_enabled[3]);

    // Frame 3: zero opaque objects (transparent only) disables both shadow flags to prevent stale shadows.
    pbr.sun.cast_shadows = true;
    pbr.beginFrame();
    pbr.drawMeshSlice(cube_slice, .{ .material = glass_mat });
    pbr.addPointLight(.{ .position = math.Vec3.init(0, 3, 0), .range = 10.0, .cast_shadows = true });
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(-1, -1, 0), .cast_shadows = true });
    try std.testing.expectEqual(@as(u32, 1), try runGraphFrame(&pbr, &dev, &win, &pool, &arena, 3));
    try std.testing.expectEqual(@as(u32, 0), pbr.shadowEnableFlags());
    try std.testing.expectEqual(@as(f32, 0.0), pbr.buildSceneUniform(320, 240).sun_color_enabled[3]);

    // Frame 4: opaque object with cast_shadow = false disables shadow passes and shader sampling.
    pbr.beginFrame();
    pbr.drawMeshSlice(cube_slice, .{ .cast_shadow = false });
    pbr.drawMeshSlice(cube_slice, .{ .material = glass_mat });
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(-1, -1, 0), .cast_shadows = true });
    try std.testing.expectEqual(@as(u32, 1), try runGraphFrame(&pbr, &dev, &win, &pool, &arena, 4));
    try std.testing.expectEqual(@as(u32, 0), pbr.shadowEnableFlags());
    try std.testing.expectEqual(@as(f32, 0.0), pbr.buildSceneUniform(320, 240).sun_color_enabled[3]);

    // Frame 5: shadows_enabled = false disables all shadow sampling even with casters present.
    pbr.shadows_enabled = false;
    pbr.beginFrame();
    pbr.drawMeshSlice(cube_slice, .{});
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(-1, -1, 0), .cast_shadows = true });
    try std.testing.expectEqual(@as(u32, 1), try runGraphFrame(&pbr, &dev, &win, &pool, &arena, 5));
    try std.testing.expectEqual(@as(u32, 0), pbr.shadowEnableFlags());
    try std.testing.expectEqual(@as(f32, 0.0), pbr.buildSceneUniform(320, 240).sun_color_enabled[3]);
}

test "PbrRenderer.uploadGltfScene rolls back pending uploads, materials, and geometry cleanly on error" {
    const platform = @import("gamique_platform");

    // Case A: GPU texture creation error mid-image loop rolls back pending uploads & textures.
    {
        var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
        defer dev.deinit();

        var pbr = try PbrRenderer.init(std.testing.allocator, &dev, null, .{});
        defer pbr.deinit(&dev);

        const init_pending = pbr.pending_tex_uploads.items.len;
        const init_textures = dev.textures.count();

        var pix0: [2 * 2 * 4]u8 = @splat(255);
        var images = [_]gltf_mod.GltfImage{
            .{ .width = 2, .height = 2, .pixels = &pix0 },
            .{ .width = 0, .height = 2, .pixels = &.{} }, // triggers ResourceCreationFailed
        };
        const bad_scene: gltf_mod.GltfScene = .{
            .gpa = std.testing.allocator,
            .images = &images,
        };

        try std.testing.expectError(error.ResourceCreationFailed, pbr.uploadGltfScene(&dev, &bad_scene));
        try std.testing.expectEqual(init_pending, pbr.pending_tex_uploads.items.len);
        try std.testing.expectEqual(init_textures, dev.textures.count());

        var cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&cmd);
        try pbr.performUploads(&dev, &cp);
        cp.end();
        try dev.submit(&cmd);
        try std.testing.expectEqual(@as(usize, 0), pbr.pending_tex_uploads.items.len);
    }

    // Case B: Exhaustive OOM injection across images, samplers, materials, and meshes.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = std.math.maxInt(usize),
        });
        const fail_gpa = failing.allocator();

        var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(fail_gpa, &win, .{});
        defer dev.deinit();

        var pbr = try PbrRenderer.init(fail_gpa, &dev, null, .{});
        defer pbr.deinit(&dev);

        var pix0: [2 * 2 * 4]u8 = @splat(200);
        var pix1: [2 * 2 * 4]u8 = @splat(100);
        var images = [_]gltf_mod.GltfImage{
            .{ .width = 2, .height = 2, .pixels = &pix0 },
            .{ .width = 2, .height = 2, .pixels = &pix1 },
        };
        var samplers = [_]gltf_mod.GltfSampler{ .{}, .{} };
        var textures = [_]gltf_mod.GltfTexture{
            .{ .image_index = 0, .sampler_index = 0 },
            .{ .image_index = 1, .sampler_index = 1 },
        };
        var materials = [_]gltf_mod.GltfMaterial{
            .{ .base_color_tex = 0, .emissive_tex = 1 },
            .{ .normal_tex = 1, .metallic_roughness_tex = 0 },
        };
        var verts0 = [_]mesh_mod.PbrVertex{
            .{ .pos = .{ 0, 0, 0 }, .normal = .{ 0, 1, 0 } },
            .{ .pos = .{ 1, 0, 0 }, .normal = .{ 0, 1, 0 } },
            .{ .pos = .{ 0, 1, 0 }, .normal = .{ 0, 1, 0 } },
        };
        var idx0 = [_]u32{ 0, 1, 2 };
        var verts1 = [_]mesh_mod.PbrVertex{
            .{ .pos = .{ 0, 0, 1 }, .normal = .{ 0, 1, 0 } },
            .{ .pos = .{ 1, 0, 1 }, .normal = .{ 0, 1, 0 } },
            .{ .pos = .{ 0, 1, 1 }, .normal = .{ 0, 1, 0 } },
        };
        var idx1 = [_]u32{ 0, 1, 2 };
        var prims0 = [_]gltf_mod.GltfPrimitive{.{
            .mesh_data = .{ .vertices = &verts0, .indices = &idx0, .bounds = .{} },
            .material_index = 0,
        }};
        var prims1 = [_]gltf_mod.GltfPrimitive{.{
            .mesh_data = .{ .vertices = &verts1, .indices = &idx1, .bounds = .{} },
            .material_index = 1,
        }};
        var meshes = [_]gltf_mod.GltfMesh{
            .{ .primitives = &prims0 },
            .{ .primitives = &prims1 },
        };
        const scene: gltf_mod.GltfScene = .{
            .gpa = std.testing.allocator,
            .images = &images,
            .samplers = &samplers,
            .textures = &textures,
            .materials = &materials,
            .meshes = &meshes,
        };

        const init_pending = pbr.pending_tex_uploads.items.len;
        const init_mats = pbr.materials.count();
        const init_gpu_mats = pbr.gpu_materials.items.len;
        const init_verts = pbr.geometry.cpu_vertices.items.len;
        const init_indices = pbr.geometry.cpu_indices.items.len;
        const init_textures = dev.textures.count();
        const init_samplers = dev.samplers.count();

        var step: usize = 0;
        var saw_oom = false;
        while (true) : (step += 1) {
            failing.fail_index = failing.alloc_index + step;
            if (pbr.uploadGltfScene(&dev, &scene)) |up_const| {
                failing.fail_index = std.math.maxInt(usize);
                var up = up_const;
                var cmd = try dev.beginCommandBuffer();
                var cp = try dev.beginCopyPass(&cmd);
                try pbr.performUploads(&dev, &cp);
                cp.end();
                try dev.submit(&cmd);
                try std.testing.expectEqual(@as(usize, 0), pbr.pending_tex_uploads.items.len);
                up.deinit(&dev, &pbr);
                break;
            } else |err| {
                failing.fail_index = std.math.maxInt(usize);
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
                try std.testing.expectEqual(init_pending, pbr.pending_tex_uploads.items.len);
                try std.testing.expectEqual(init_mats, pbr.materials.count());
                try std.testing.expectEqual(init_gpu_mats, pbr.gpu_materials.items.len);
                try std.testing.expectEqual(init_verts, pbr.geometry.cpu_vertices.items.len);
                try std.testing.expectEqual(init_indices, pbr.geometry.cpu_indices.items.len);
                try std.testing.expectEqual(init_textures, dev.textures.count());
                try std.testing.expectEqual(init_samplers, dev.samplers.count());
            }
        }
        try std.testing.expect(saw_oom);
    }
}

test "PbrRenderer builds double-sided opaque & alpha-masked shadow pipelines and executes masked shadows" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 1, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .num_readonly_storage_buffers = 1, .num_readwrite_storage_buffers = 2, .num_uniform_buffers = 1, .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .shadow_mask_vert = .{ .stage = .vertex, .spirv = "smvs" },
        .shadow_mask_frag = .{ .stage = .fragment, .spirv = "smfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.opaque_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.opaque_double_sided_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.blend_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.blend_double_sided_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.shadows.shadow_pipeline).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.shadows.shadow_double_sided_pipeline).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.shadows.shadow_mask_pipeline).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.shadows.shadow_mask_double_sided_pipeline).?.cull_mode);

    var cube = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    const slice = try pbr.appendMesh(&cube);

    const ds_mat = try pbr.createMaterial(.{ .double_sided = true });
    const mask_ds_mat = try pbr.createMaterial(.{ .alpha_mode = .mask, .alpha_cutoff = 0.5, .double_sided = true });

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    pbr.beginFrame();
    pbr.drawMeshSlice(slice, .{ .material = pbr.default_material });
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(2, 0, 0)), .material = ds_mat });
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(-2, 0, 0)), .material = mask_ds_mat });
    pbr.addSpotLight(.{ .position = math.Vec3.init(0, 4, 2), .direction = math.Vec3.init(0, -1, 0), .cast_shadows = true });

    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 320,
        .height = 240,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.black);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    _ = try rg.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);

    try std.testing.expectEqual(@as(u32, 3), pbr.last_stats.indirect_batches);
    try std.testing.expectEqual(@as(u32, 0), dev.invalid_bind_attempts);
    try std.testing.expect(dev.frameCounters().draw_calls >= 15);
}

test "PbrRenderer.setShaders replaces compute and shadow pipelines and rolls back on failure" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle_a: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_a", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_a", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs_a" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs_a" },
        .shadow_mask_vert = .{ .stage = .vertex, .spirv = "smvs_a" },
        .shadow_mask_frag = .{ .stage = .fragment, .spirv = "smfs_a" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs_a" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs_a" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs_a" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs_a" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle_a, .{});
    defer pbr.deinit(&dev);

    const old_cull = pbr.culler.cull_pipeline;
    const old_cluster = pbr.lights.cull_pipeline;
    const old_shadow = pbr.shadows.shadow_pipeline;
    const old_shadow_ds = pbr.shadows.shadow_double_sided_pipeline;
    const old_shadow_mask = pbr.shadows.shadow_mask_pipeline;
    const old_opaque = pbr.opaque_pipe;
    const old_opaque_ds = pbr.opaque_double_sided_pipe;
    const old_blend = pbr.blend_pipe;
    const old_blend_ds = pbr.blend_double_sided_pipe;
    const pipes_before = dev.pipelines.count();
    const compute_before = dev.compute_pipelines.count();

    const bundle_b: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_b", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_b", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs_b" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs_b" },
        .shadow_mask_vert = .{ .stage = .vertex, .spirv = "smvs_b" },
        .shadow_mask_frag = .{ .stage = .fragment, .spirv = "smfs_b" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs_b" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs_b" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs_b" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs_b" },
    };
    try pbr.setShaders(&dev, bundle_b);

    try std.testing.expect(!pbr.culler.cull_pipeline.eql(old_cull));
    try std.testing.expect(!pbr.lights.cull_pipeline.eql(old_cluster));
    try std.testing.expect(!pbr.shadows.shadow_pipeline.eql(old_shadow));
    try std.testing.expect(!pbr.shadows.shadow_double_sided_pipeline.eql(old_shadow_ds));
    try std.testing.expect(!pbr.shadows.shadow_mask_pipeline.eql(old_shadow_mask));
    try std.testing.expect(!pbr.opaque_pipe.eql(old_opaque));
    try std.testing.expect(!pbr.opaque_double_sided_pipe.eql(old_opaque_ds));
    try std.testing.expect(!pbr.blend_pipe.eql(old_blend));
    try std.testing.expect(!pbr.blend_double_sided_pipe.eql(old_blend_ds));

    try std.testing.expect(!dev.compute_pipelines.isValid(old_cull));
    try std.testing.expect(!dev.compute_pipelines.isValid(old_cluster));
    try std.testing.expect(!dev.pipelines.isValid(old_shadow));
    try std.testing.expect(!dev.pipelines.isValid(old_opaque));
    try std.testing.expect(!dev.pipelines.isValid(old_blend));
    try std.testing.expect(!dev.pipelines.isValid(old_blend_ds));
    try std.testing.expectEqual(pipes_before, dev.pipelines.count());
    try std.testing.expectEqual(compute_before, dev.compute_pipelines.count());

    // Failure during shadow pipeline creation rolls back without destroying existing pipelines.
    const saved_cull = pbr.culler.cull_pipeline;
    const saved_shadow = pbr.shadows.shadow_pipeline;
    dev.fail_pipeline_create_countdown = 6; // 1..5 = opaque, opaque_ds, blend, blend_ds, sky; 6 = shadow
    try std.testing.expectError(error.ResourceCreationFailed, pbr.setShaders(&dev, bundle_a));
    try std.testing.expect(pbr.culler.cull_pipeline.eql(saved_cull));
    try std.testing.expect(pbr.shadows.shadow_pipeline.eql(saved_shadow));
    try std.testing.expect(dev.compute_pipelines.isValid(saved_cull));
    try std.testing.expect(dev.pipelines.isValid(saved_shadow));
    try std.testing.expectEqual(pipes_before, dev.pipelines.count());
    try std.testing.expectEqual(compute_before, dev.compute_pipelines.count());
}

test "PbrRenderer.createMaterial and destroyMaterial recycle gpu_materials slots without unbounded growth" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, null, .{});
    defer pbr.deinit(&dev);

    const initial_len = pbr.gpu_materials.items.len;
    for (0..100) |i| {
        const mh = try pbr.createMaterial(.{
            .base_color_factor = math.Color.rgb(@as(f32, @floatFromInt(i)) / 100.0, 0.5, 0.2),
        });
        try std.testing.expectEqual(initial_len + 1, pbr.gpu_materials.items.len);
        pbr.destroyMaterial(mh);
    }
    try std.testing.expectEqual(initial_len + 1, pbr.gpu_materials.items.len);
    try std.testing.expectEqual(@as(usize, 1), pbr.free_material_slots.items.len);
}

test "PbrRenderer sorts transparent objects against camera state at addPasses time" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, null, .{});
    defer pbr.deinit(&dev);

    var cube = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    const slice = try pbr.appendMesh(&cube);

    const mat_near = try pbr.createMaterial(.{ .alpha_mode = .blend });
    const mat_far = try pbr.createMaterial(.{ .alpha_mode = .blend });

    // Submit with camera at Z = +10 (object at Z = 0 is closer than object at Z = -5)
    pbr.camera.position = math.Vec3.init(0, 0, 10);
    pbr.beginFrame();
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, 0)), .material = mat_near });
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, -5)), .material = mat_far });

    // Move camera AFTER drawMeshSlice to Z = -10 (now Z = -5 is closer and Z = 0 is farther!)
    pbr.camera.position = math.Vec3.init(0, 0, -10);

    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();
    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 320,
        .height = 240,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.black);

    // Back-to-front order from Z = -10 must place Z = 0 (mat_near) first, then Z = -5 (mat_far).
    try std.testing.expectEqual(@as(usize, 2), pbr.transparent_queue.items.len);
    try std.testing.expect(pbr.transparent_queue.items[0].material.eql(mat_near));
    try std.testing.expect(pbr.transparent_queue.items[1].material.eql(mat_far));
}

test "PbrRenderer sets shadows_initialized only when shadow passes actually execute" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    // Build graph without executing -> shadows_initialized must stay false.
    pbr.beginFrame();
    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 320,
        .height = 240,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.black);
    try std.testing.expect(!pbr.shadows_initialized);

    // Executing the graph initializes all 4 CSM layers and atlas.
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    _ = try rg.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);
    try std.testing.expect(pbr.shadows_initialized);
    try std.testing.expectEqual(@as(u4, 0b1111), pbr.csm_init_mask);
    try std.testing.expect(pbr.atlas_initialized);
}

test "PbrRenderer.init cleans up without double-free on OOM or shader init failure" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    // Part A: Sweep FailingAllocator across every allocation in PbrRenderer.init (pre- and post-transfer).
    var step: usize = 0;
    var oom_count: usize = 0;
    while (true) : (step += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = step,
        });
        if (PbrRenderer.init(failing.allocator(), &dev, bundle, .{})) |pbr_const| {
            var pbr = pbr_const;
            pbr.deinit(&dev);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            oom_count += 1;
            try std.testing.expectEqual(@as(usize, 0), dev.buffers.count());
            try std.testing.expectEqual(@as(usize, 0), dev.textures.count());
            try std.testing.expectEqual(@as(usize, 0), dev.samplers.count());
            try std.testing.expectEqual(@as(usize, 0), dev.shaders.count());
            try std.testing.expectEqual(@as(usize, 0), dev.pipelines.count());
            try std.testing.expectEqual(@as(usize, 0), dev.compute_pipelines.count());
        }
    }
    try std.testing.expect(oom_count >= 2);

    // Part B: Force shader/pipeline creation failure inside setShaders after `self` owns the subsystems.
    dev.fail_pipeline_create_countdown = 1;
    try std.testing.expectError(
        error.ResourceCreationFailed,
        PbrRenderer.init(std.testing.allocator, &dev, bundle, .{}),
    );
    try std.testing.expectEqual(@as(usize, 0), dev.buffers.count());
    try std.testing.expectEqual(@as(usize, 0), dev.textures.count());
    try std.testing.expectEqual(@as(usize, 0), dev.samplers.count());
    try std.testing.expectEqual(@as(usize, 0), dev.shaders.count());
    try std.testing.expectEqual(@as(usize, 0), dev.pipelines.count());
    try std.testing.expectEqual(@as(usize, 0), dev.compute_pipelines.count());
}

test "PbrRenderer preserves single-sided transparent culling and skips shadow allocation past max_lights" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.blend_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.blend_double_sided_pipe).?.cull_mode);

    try pbr.configureTarget(&dev, .rgba16_float, dev.depthStencilFormat(), .x4);
    try std.testing.expectEqual(rhi.CullMode.back, dev.pipelines.getConst(pbr.blend_pipe).?.cull_mode);
    try std.testing.expectEqual(rhi.CullMode.none, dev.pipelines.getConst(pbr.blend_double_sided_pipe).?.cull_mode);
    try pbr.configureTarget(&dev, .rgba16_float, dev.depthStencilFormat(), .x1);

    var cube = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    const slice = try pbr.appendMesh(&cube);

    const glass_single = try pbr.createMaterial(.{ .alpha_mode = .blend, .double_sided = false });
    const glass_double = try pbr.createMaterial(.{ .alpha_mode = .blend, .double_sided = true });

    pbr.beginFrame();
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(-1, 0, 0)), .material = glass_single });
    pbr.drawMeshSlice(slice, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(1, 0, 0)), .material = glass_double });

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();
    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 320,
        .height = 240,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.black);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    _ = try rg.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);
    try std.testing.expectEqual(@as(u32, 0), dev.invalid_bind_attempts);

    // Fill ClusteredLightGrid to max_lights with non-shadow point lights, then attempt shadowed lights.
    pbr.beginFrame();
    for (0..lights_mod.ClusterConfig.max_lights) |_| {
        pbr.addPointLight(.{ .position = math.Vec3.zero, .range = 5.0, .cast_shadows = false });
    }
    pbr.addPointLight(.{ .position = math.Vec3.init(0, 3, 0), .range = 10.0, .cast_shadows = true });
    pbr.addSpotLight(.{ .position = math.Vec3.init(2, 4, 1), .direction = math.Vec3.init(0, -1, 0), .range = 10.0, .cast_shadows = true });
    try std.testing.expectEqual(@as(usize, lights_mod.ClusterConfig.max_lights), pbr.lights.cpu_lights.items.len);
    try std.testing.expectEqual(@as(usize, 0), pbr.shadows.atlas_entries.items.len);
}

test "PbrRenderer resolves stale material handles into default_material batch and culls off-screen transparent meshes" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const bundle: PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "cull_cs", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "cluster_cs", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "sfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "skfs" },
    };

    var pbr = try PbrRenderer.init(std.testing.allocator, &dev, bundle, .{});
    defer pbr.deinit(&dev);

    var cube = try mesh_mod.generatePbrCube(std.testing.allocator, 1.0);
    defer cube.deinit(std.testing.allocator);
    const slice = try pbr.appendMesh(&cube);

    // Create and destroy two materials to obtain two distinct stale handles.
    const stale_a = try pbr.createMaterial(.{});
    const stale_b = try pbr.createMaterial(.{});
    pbr.destroyMaterial(stale_a);
    pbr.destroyMaterial(stale_b);

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    // 1. Stale handles + null must coalesce into a single default_material indirect batch.
    pbr.camera.position = math.Vec3.init(0, 0, 5);
    pbr.camera.target = math.Vec3.init(0, 0, 0);
    pbr.beginFrame();
    pbr.drawMeshSlice(slice, .{ .material = stale_a });
    pbr.drawMeshSlice(slice, .{ .material = stale_b });
    pbr.drawMeshSlice(slice, .{ .material = null });

    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr_rt = try rg.createTransientTexture("hdr_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const depth_rt = try rg.createTransientTexture("depth_rt", .{
        .width = 320,
        .height = 240,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
    });
    try pbr.addPasses(&rg, &dev, 320, 240, .{ .transient = hdr_rt }, null, .{ .transient = depth_rt }, .rgba16_float, dev.depthStencilFormat(), .x1, math.Color.black);
    try std.testing.expectEqual(@as(usize, 1), pbr.culler.opaque_batches.items.len);
    try std.testing.expect(pbr.culler.opaque_batches.items[0].material.eql(pbr.default_material));
    try std.testing.expectEqual(@as(u32, 3), pbr.culler.opaque_batches.items[0].command_count);

    // 2. Transparent frustum culling skips off-screen items while honoring frustum_cull = false.
    const glass = try pbr.createMaterial(.{ .alpha_mode = .blend });
    pbr.skybox_enabled = false;
    pbr.shadows_enabled = false;
    pbr.frustum_culling_enabled = true;

    const submitAndCount = struct {
        fn run(
            r: *PbrRenderer,
            d: *rhi.Device,
            w: *platform.MockWindow,
            p: *graph_mod.TransientTexturePool,
            a: *core.FrameArena,
            s: mesh_mod.MeshSlice,
            m: mat_mod.MaterialHandle,
            frame_idx: u64,
        ) !u32 {
            a.reset();
            r.beginFrame();
            r.drawMeshSlice(s, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, 0)), .material = m, .frustum_cull = true }); // visible
            r.drawMeshSlice(s, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, 500)), .material = m, .frustum_cull = true }); // behind camera
            r.drawMeshSlice(s, .{ .transform = math.Transform3D.fromPosition(math.Vec3.init(0, 0, 500)), .material = m, .frustum_cull = false }); // forced draw
            var g = graph_mod.RenderGraph.init(a.allocator());
            const rt = try g.createTransientTexture("hdr_rt", .{
                .width = 320,
                .height = 240,
                .format = .rgba16_float,
                .usage = .{ .color_target = true, .sampler = true },
            });
            const dt = try g.createTransientTexture("depth_rt", .{
                .width = 320,
                .height = 240,
                .format = d.depthStencilFormat(),
                .usage = .{ .depth_stencil_target = true },
            });
            try r.addPasses(&g, d, 320, 240, .{ .transient = rt }, null, .{ .transient = dt }, .rgba16_float, d.depthStencilFormat(), .x1, math.Color.black);
            d.resetFrameCounters();
            var cmd = try d.beginCommandBuffer();
            _ = try d.acquireSwapchain(&cmd, w);
            _ = try g.executeWithPool(d, &cmd, p, frame_idx, null, null);
            try d.submit(&cmd);
            return d.frameCounters().draw_calls;
        }
    }.run;

    const culled_draws = try submitAndCount(&pbr, &dev, &win, &pool, &arena, slice, glass, 1);
    try std.testing.expectEqual(@as(u32, 2), culled_draws);

    pbr.frustum_culling_enabled = false;
    const unculled_draws = try submitAndCount(&pbr, &dev, &win, &pool, &arena, slice, glass, 2);
    try std.testing.expectEqual(@as(u32, 3), unculled_draws);
}
