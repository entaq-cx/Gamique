//! Cascaded Shadow Maps (CSM) for directional lights and Shadow Atlas for spot & point lights.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const Camera3D = @import("camera3d.zig").Camera3D;

pub const csm_cascade_count: usize = 4;

pub const ShadowConfig = struct {
    csm_resolution: u32 = 1024,
    csm_lambda: f32 = 0.65,
    csm_max_distance: f32 = 80.0,
    /// Multiplier on cascade bounding radius to pull the directional shadow near plane sunward.
    csm_caster_z_mult: f32 = 4.0,
    /// Minimum sunward pull-back distance in world units for near cascades with small radii.
    csm_min_caster_distance: f32 = 50.0,
    atlas_resolution: u32 = 2048,
    atlas_grid: u32 = 4, // 4x4 = 16 tiles (512x512 each)
};

pub const CascadeData = struct {
    view_proj: math.Mat4,
    split_depth: f32,
};

/// GPU StructuredBuffer payload matching `GpuShadowAtlasEntry` in `pbr_mesh.frag.hlsl` (80 bytes).
pub const GpuShadowAtlasEntry = extern struct {
    view_proj: math.Mat4,
    uv_rect: [4]f32, // x = u_min, y = v_min, z = u_scale, w = v_scale
};

comptime {
    std.debug.assert(@sizeOf(GpuShadowAtlasEntry) == 80);
}

pub const AtlasTileTask = struct {
    entry_index: u32,
    tile_x: u32,
    tile_y: u32,
    tile_size: u32,
    view_proj: math.Mat4,
};

/// Computes Practical Split Scheme (PSSM) 4-cascade orthographic view-projection matrices
/// with bounding-sphere sizing and texel-grid snapping to prevent shadow swimming.
pub fn computeCsmCascades(
    cam: Camera3D,
    aspect: f32,
    sun_dir_in: math.Vec3,
    cfg: ShadowConfig,
) [csm_cascade_count]CascadeData {
    const sun_dir = sun_dir_in.normalize();
    const near = @max(cam.near, 0.05);
    const far = @max(near + 1.0, @min(cam.far, cfg.csm_max_distance));
    const lambda = std.math.clamp(cfg.csm_lambda, 0.0, 1.0);
    const ratio = far / near;
    const range = far - near;

    var splits: [csm_cascade_count]f32 = undefined;
    for (0..csm_cascade_count) |i| {
        const p = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(csm_cascade_count));
        const log_s = near * std.math.pow(f32, ratio, p);
        const lin_s = near + range * p;
        splits[i] = lambda * log_s + (1.0 - lambda) * lin_s;
    }

    var cascades: [csm_cascade_count]CascadeData = undefined;
    const f_res: f32 = @floatFromInt(@max(cfg.csm_resolution, 1));
    const safe_aspect = if (aspect <= 0.001) 1.0 else aspect;
    const tan_half_fov = @tan(math.radians(cam.fov_y_degrees) * 0.5);
    const z_mult = @max(cfg.csm_caster_z_mult, 2.0);
    const min_caster_dist = @max(cfg.csm_min_caster_distance, 0.0);
    const up_hint = if (@abs(sun_dir.y) > 0.98) math.Vec3.unit_z else math.Vec3.unit_y;

    var prev_split = near;
    for (0..csm_cascade_count) |ci| {
        const cur_split = splits[ci];
        const corners = cam.frustumCornersWorld(aspect, prev_split, cur_split);

        var center = math.Vec3.zero;
        for (corners) |c| center = center.add(c);
        center = center.scale(1.0 / 8.0);

        const h_far = if (cam.projection == .orthographic)
            @max(cam.ortho_half_height, 0.001)
        else
            cur_split * tan_half_fov;
        const w_far = h_far * safe_aspect;
        const half_len = (cur_split - prev_split) * 0.5;
        const raw_radius = @sqrt(w_far * w_far + h_far * h_far + half_len * half_len);
        const radius = @max(@ceil(raw_radius * (1.0 + 2.0 / f_res) * 16.0) / 16.0, 0.25);

        // Pull shadow camera sunward so tall off-frustum casters are not clipped by the near plane.
        const pullback = @max(radius * z_mult, min_caster_dist);
        const eye_tmp = center.add(sun_dir.scale(pullback));
        const light_view = math.Mat4.lookAtRH(eye_tmp, center, up_hint);

        // Snap world origin (0,0,0) in light space to texel grid to eliminate shadow swimming.
        const texel_world = (radius * 2.0) / f_res;
        const origin_ls = light_view.mulVec4(math.Vec4.init(0.0, 0.0, 0.0, 1.0));
        const snapped_x = @round(origin_ls.x / texel_world) * texel_world;
        const snapped_y = @round(origin_ls.y / texel_world) * texel_world;
        const delta_x = snapped_x - origin_ls.x;
        const delta_y = snapped_y - origin_ls.y;

        // Apply texel snap offset in light view space
        var snapped_view = light_view;
        snapped_view.cols[3][0] += delta_x;
        snapped_view.cols[3][1] += delta_y;

        const light_proj = math.Mat4.orthographicRH_ZO(-radius, radius, -radius, radius, 0.1, pullback + radius * 1.5);
        cascades[ci] = .{
            .view_proj = light_proj.mul(snapped_view),
            .split_depth = cur_split,
        };
        prev_split = cur_split;
    }
    return cascades;
}

pub const ShadowSystem = struct {
    gpa: Allocator,
    config: ShadowConfig,
    csm_texture: rhi.TextureHandle = .invalid,
    atlas_texture: rhi.TextureHandle = .invalid,
    shadow_sampler: rhi.SamplerHandle = .invalid,
    atlas_entries_buf: rhi.BufferHandle = .invalid,
    shadow_pipeline: rhi.PipelineHandle = .invalid,
    shadow_double_sided_pipeline: rhi.PipelineHandle = .invalid,
    shadow_mask_pipeline: rhi.PipelineHandle = .invalid,
    shadow_mask_double_sided_pipeline: rhi.PipelineHandle = .invalid,

    cascades: [csm_cascade_count]CascadeData = undefined,
    atlas_entries: std.ArrayList(GpuShadowAtlasEntry) = .empty,
    atlas_tasks: std.ArrayList(AtlasTileTask) = .empty,
    next_tile: u32 = 0,

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        cfg: ShadowConfig,
        shadow_vs_opt: ?rhi.ShaderDesc,
        shadow_fs_opt: ?rhi.ShaderDesc,
        vertex_buffers: []const rhi.VertexBufferLayout,
        vertex_attributes: []const rhi.VertexAttribute,
    ) !ShadowSystem {
        const depth_fmt = device.depthFormat();

        const csm_tex = try device.createTexture(.{
            .width = cfg.csm_resolution,
            .height = cfg.csm_resolution,
            .texture_type = .@"2d_array",
            .layer_count = csm_cascade_count,
            .format = depth_fmt,
            .usage = .{ .depth_stencil_target = true, .sampler = true },
            .label = "shadows.csm_array",
        });
        errdefer device.destroyTexture(csm_tex);

        const atlas_tex = try device.createTexture(.{
            .width = cfg.atlas_resolution,
            .height = cfg.atlas_resolution,
            .format = depth_fmt,
            .usage = .{ .depth_stencil_target = true, .sampler = true },
            .label = "shadows.atlas",
        });
        errdefer device.destroyTexture(atlas_tex);

        const smp = try device.createSampler(.{
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .mipmap_mode = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .label = "shadows.sampler",
        });
        errdefer device.destroySampler(smp);

        const max_tiles = cfg.atlas_grid * cfg.atlas_grid;
        const entries_buf = try device.createBuffer(.{
            .size = max_tiles * @sizeOf(GpuShadowAtlasEntry),
            .usage = .{ .graphics_storage_read = true },
            .label = "shadows.atlas_entries",
        });
        errdefer device.destroyBuffer(entries_buf);

        var pipe: rhi.PipelineHandle = .invalid;
        var ds_pipe: rhi.PipelineHandle = .invalid;
        if (shadow_vs_opt != null and shadow_fs_opt != null) {
            const vs = try device.createShader(shadow_vs_opt.?);
            defer device.destroyShader(vs);
            const fs = try device.createShader(shadow_fs_opt.?);
            defer device.destroyShader(fs);

            pipe = try createShadowPipeline(device, vs, fs, vertex_buffers, vertex_attributes, depth_fmt, false, "shadows.depth_pipeline");
            errdefer device.destroyGraphicsPipeline(pipe);
            ds_pipe = try createShadowPipeline(device, vs, fs, vertex_buffers, vertex_attributes, depth_fmt, true, "shadows.depth_double_sided_pipeline");
        }

        return .{
            .gpa = gpa,
            .config = cfg,
            .csm_texture = csm_tex,
            .atlas_texture = atlas_tex,
            .shadow_sampler = smp,
            .atlas_entries_buf = entries_buf,
            .shadow_pipeline = pipe,
            .shadow_double_sided_pipeline = ds_pipe,
        };
    }

    fn createShadowPipeline(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        vertex_buffers: []const rhi.VertexBufferLayout,
        vertex_attributes: []const rhi.VertexAttribute,
        depth_fmt: rhi.TextureFormat,
        double_sided: bool,
        label: []const u8,
    ) !rhi.PipelineHandle {
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = vertex_buffers,
            .vertex_attributes = vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = if (double_sided) .none else .back,
            .front_face = .ccw,
            .depth_test = true,
            .depth_write = true,
            .depth_compare = .less,
            .enable_depth_bias = true,
            .depth_bias_constant = 1.5,
            .depth_bias_slope = 2.0,
            .enable_depth_clip = false,
            .color_targets = &.{},
            .color_format = null,
            .depth_format = depth_fmt,
            .label = label,
        });
    }

    pub fn setShaders(
        self: *ShadowSystem,
        device: *rhi.Device,
        shadow_vs: rhi.ShaderDesc,
        shadow_fs: rhi.ShaderDesc,
        shadow_mask_vs_opt: ?rhi.ShaderDesc,
        shadow_mask_fs_opt: ?rhi.ShaderDesc,
        vertex_buffers: []const rhi.VertexBufferLayout,
        shadow_attrs: []const rhi.VertexAttribute,
        shadow_mask_attrs: []const rhi.VertexAttribute,
    ) !void {
        const depth_fmt = device.depthFormat();

        const vs = try device.createShader(shadow_vs);
        defer device.destroyShader(vs);
        const fs = try device.createShader(shadow_fs);
        defer device.destroyShader(fs);

        const new_pipe = try createShadowPipeline(device, vs, fs, vertex_buffers, shadow_attrs, depth_fmt, false, "shadows.depth_pipeline");
        errdefer device.destroyGraphicsPipeline(new_pipe);
        const new_ds_pipe = try createShadowPipeline(device, vs, fs, vertex_buffers, shadow_attrs, depth_fmt, true, "shadows.depth_double_sided_pipeline");
        errdefer device.destroyGraphicsPipeline(new_ds_pipe);

        var new_mask_pipe: rhi.PipelineHandle = .invalid;
        errdefer if (new_mask_pipe.isValid()) device.destroyGraphicsPipeline(new_mask_pipe);
        var new_mask_ds_pipe: rhi.PipelineHandle = .invalid;
        errdefer if (new_mask_ds_pipe.isValid()) device.destroyGraphicsPipeline(new_mask_ds_pipe);

        if (shadow_mask_vs_opt != null and shadow_mask_fs_opt != null) {
            const mvs = try device.createShader(shadow_mask_vs_opt.?);
            defer device.destroyShader(mvs);
            const mfs = try device.createShader(shadow_mask_fs_opt.?);
            defer device.destroyShader(mfs);

            new_mask_pipe = try createShadowPipeline(device, mvs, mfs, vertex_buffers, shadow_mask_attrs, depth_fmt, false, "shadows.mask_depth_pipeline");
            new_mask_ds_pipe = try createShadowPipeline(device, mvs, mfs, vertex_buffers, shadow_mask_attrs, depth_fmt, true, "shadows.mask_depth_double_sided_pipeline");
        }

        if (self.shadow_pipeline.isValid() or self.shadow_double_sided_pipeline.isValid() or
            self.shadow_mask_pipeline.isValid() or self.shadow_mask_double_sided_pipeline.isValid())
        {
            device.waitIdle();
        }
        if (self.shadow_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_pipeline);
        if (self.shadow_double_sided_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_double_sided_pipeline);
        if (self.shadow_mask_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_mask_pipeline);
        if (self.shadow_mask_double_sided_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_mask_double_sided_pipeline);

        self.shadow_pipeline = new_pipe;
        self.shadow_double_sided_pipeline = new_ds_pipe;
        self.shadow_mask_pipeline = new_mask_pipe;
        self.shadow_mask_double_sided_pipeline = new_mask_ds_pipe;
    }

    pub fn deinit(self: *ShadowSystem, device: *rhi.Device) void {
        if (self.shadow_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_pipeline);
        if (self.shadow_double_sided_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_double_sided_pipeline);
        if (self.shadow_mask_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_mask_pipeline);
        if (self.shadow_mask_double_sided_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_mask_double_sided_pipeline);
        if (self.atlas_entries_buf.isValid()) device.destroyBuffer(self.atlas_entries_buf);
        if (self.shadow_sampler.isValid()) device.destroySampler(self.shadow_sampler);
        if (self.atlas_texture.isValid()) device.destroyTexture(self.atlas_texture);
        if (self.csm_texture.isValid()) device.destroyTexture(self.csm_texture);
        self.atlas_entries.deinit(self.gpa);
        self.atlas_tasks.deinit(self.gpa);
    }

    pub fn resetFrame(self: *ShadowSystem) void {
        self.atlas_entries.clearRetainingCapacity();
        self.atlas_tasks.clearRetainingCapacity();
        self.next_tile = 0;
    }

    pub fn beginFrame(self: *ShadowSystem, cam: Camera3D, aspect: f32, sun_dir: math.Vec3) void {
        self.cascades = computeCsmCascades(cam, aspect, sun_dir, self.config);
        self.resetFrame();
    }

    fn allocTile(self: *ShadowSystem, vp: math.Mat4) ?u32 {
        const max_tiles = self.config.atlas_grid * self.config.atlas_grid;
        if (self.next_tile >= max_tiles) return null;

        self.atlas_entries.ensureUnusedCapacity(self.gpa, 1) catch return null;
        self.atlas_tasks.ensureUnusedCapacity(self.gpa, 1) catch return null;

        const tile_idx = self.next_tile;
        self.next_tile += 1;

        const tx = tile_idx % self.config.atlas_grid;
        const ty = tile_idx / self.config.atlas_grid;
        const tile_size = self.config.atlas_resolution / self.config.atlas_grid;
        const inv_grid = 1.0 / @as(f32, @floatFromInt(self.config.atlas_grid));

        const entry_idx: u32 = @intCast(self.atlas_entries.items.len);
        self.atlas_entries.appendAssumeCapacity(.{
            .view_proj = vp,
            .uv_rect = .{
                @as(f32, @floatFromInt(tx)) * inv_grid,
                @as(f32, @floatFromInt(ty)) * inv_grid,
                inv_grid,
                inv_grid,
            },
        });

        self.atlas_tasks.appendAssumeCapacity(.{
            .entry_index = entry_idx,
            .tile_x = tx * tile_size,
            .tile_y = ty * tile_size,
            .tile_size = tile_size,
            .view_proj = vp,
        });

        return entry_idx;
    }

    pub fn allocateSpotShadow(self: *ShadowSystem, pos: math.Vec3, dir: math.Vec3, outer_radians: f32, range: f32) ?u32 {
        const fdir = dir.normalize();
        const up = if (@abs(fdir.y) > 0.98) math.Vec3.unit_z else math.Vec3.unit_y;
        const view = math.Mat4.lookAtRH(pos, pos.add(fdir), up);
        const fov = std.math.clamp(outer_radians * 2.0, 0.1, std.math.degreesToRadians(150.0));
        const proj = math.Mat4.perspectiveRH_ZO(fov, 1.0, 0.1, @max(range, 0.5));
        return self.allocTile(proj.mul(view));
    }

    /// Allocates 6 contiguous shadow atlas tiles (+X, -X, +Y, -Y, +Z, -Z) for an omnidirectional point light.
    pub fn allocatePointShadow(self: *ShadowSystem, pos: math.Vec3, range: f32) ?u32 {
        const max_tiles = self.config.atlas_grid * self.config.atlas_grid;
        if (self.next_tile + 6 > max_tiles) return null;

        self.atlas_entries.ensureUnusedCapacity(self.gpa, 6) catch return null;
        self.atlas_tasks.ensureUnusedCapacity(self.gpa, 6) catch return null;

        const saved_next_tile = self.next_tile;
        const saved_entries_len = self.atlas_entries.items.len;
        const saved_tasks_len = self.atlas_tasks.items.len;

        const proj = math.Mat4.perspectiveRH_ZO(std.math.degreesToRadians(90.0), 1.0, 0.1, @max(range, 0.5));
        const dirs = [6]math.Vec3{
            math.Vec3.init(1, 0, 0),
            math.Vec3.init(-1, 0, 0),
            math.Vec3.init(0, 1, 0),
            math.Vec3.init(0, -1, 0),
            math.Vec3.init(0, 0, 1),
            math.Vec3.init(0, 0, -1),
        };
        const ups = [6]math.Vec3{
            math.Vec3.init(0, -1, 0),
            math.Vec3.init(0, -1, 0),
            math.Vec3.init(0, 0, 1),
            math.Vec3.init(0, 0, -1),
            math.Vec3.init(0, -1, 0),
            math.Vec3.init(0, -1, 0),
        };

        var base_idx: ?u32 = null;
        for (0..6) |face| {
            const view = math.Mat4.lookAtRH(pos, pos.add(dirs[face]), ups[face]);
            const idx = self.allocTile(proj.mul(view)) orelse {
                self.next_tile = saved_next_tile;
                self.atlas_entries.items.len = saved_entries_len;
                self.atlas_tasks.items.len = saved_tasks_len;
                return null;
            };
            if (face == 0) base_idx = idx;
        }
        return base_idx;
    }

    pub fn uploadAtlasEntries(self: *const ShadowSystem, copy_pass: *rhi.CopyPass) !void {
        if (self.atlas_entries.items.len == 0) {
            const dummy: GpuShadowAtlasEntry = .{
                .view_proj = math.Mat4.identity,
                .uv_rect = .{ 0, 0, 1, 1 },
            };
            try copy_pass.uploadBufferWithCycle(self.atlas_entries_buf, 0, std.mem.asBytes(&dummy), true);
            return;
        }
        try copy_pass.uploadBufferWithCycle(
            self.atlas_entries_buf,
            0,
            std.mem.sliceAsBytes(self.atlas_entries.items),
            true,
        );
    }
};

test "ShadowSystem computes monotonic PSSM cascades and allocates spot + 6-face point atlas tiles" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var ss = try ShadowSystem.init(std.testing.allocator, &dev, .{
        .csm_resolution = 512,
        .atlas_resolution = 1024,
        .atlas_grid = 4,
    }, null, null, &.{}, &.{});
    defer ss.deinit(&dev);

    const cam: Camera3D = .{ .position = math.Vec3.init(0, 2, 6), .target = math.Vec3.zero };
    ss.beginFrame(cam, 16.0 / 9.0, math.Vec3.init(0.5, 0.8, 0.3));

    for (1..csm_cascade_count) |i| {
        try std.testing.expect(ss.cascades[i].split_depth > ss.cascades[i - 1].split_depth);
    }

    const spot_idx = ss.allocateSpotShadow(math.Vec3.init(0, 5, 0), math.Vec3.init(0, -1, 0), 0.5, 15.0).?;
    try std.testing.expectEqual(@as(u32, 0), spot_idx);

    const point_idx = ss.allocatePointShadow(math.Vec3.init(2, 3, 0), 12.0).?;
    try std.testing.expectEqual(@as(u32, 1), point_idx);
    try std.testing.expectEqual(@as(usize, 7), ss.atlas_entries.items.len);
    try std.testing.expectEqual(@as(usize, 7), ss.atlas_tasks.items.len);
}

test "computeCsmCascades snaps texel grid, prevents near-plane caster clipping, and guards invalid splits" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    // 1. Verify ShadowSystem disables depth clipping on the shadow pipeline to protect tall casters.
    var ss = try ShadowSystem.init(
        std.testing.allocator,
        &dev,
        .{},
        .{ .stage = .vertex, .spirv = "svs" },
        .{ .stage = .fragment, .spirv = "sfs" },
        &.{},
        &.{},
    );
    defer ss.deinit(&dev);
    try std.testing.expect(!dev.pipelines.getConst(ss.shadow_pipeline).?.enable_depth_clip);

    // 2. Texel-grid snapping: world origin maps to integer texels and camera translation shifts by integer texels.
    const cfg: ShadowConfig = .{ .csm_resolution = 512 };
    const aspect: f32 = 16.0 / 9.0;
    const sun_dir = math.Vec3.init(0.45, 0.85, 0.35);
    const cam1: Camera3D = .{ .position = math.Vec3.init(0.0, 2.0, 6.0), .target = math.Vec3.zero };
    const shift = math.Vec3.init(0.137, -0.083, -0.291);
    const cam2: Camera3D = .{ .position = cam1.position.add(shift), .target = cam1.target.add(shift) };

    const c1 = computeCsmCascades(cam1, aspect, sun_dir, cfg);
    const c2 = computeCsmCascades(cam2, aspect, sun_dir, cfg);
    const f_res: f32 = @floatFromInt(cfg.csm_resolution);
    const world_pt = math.Vec3.init(1.2, 0.5, -0.7);

    var prev_split = @max(cam1.near, 0.05);
    for (0..csm_cascade_count) |ci| {
        // World origin projects to exact integer texel coordinates.
        const o_clip = c1[ci].view_proj.mulVec4(math.Vec4.init(0.0, 0.0, 0.0, 1.0));
        const o_ndc = o_clip.xyz().scale(1.0 / o_clip.w);
        const o_tx = (o_ndc.x * 0.5 + 0.5) * f_res;
        const o_ty = (0.5 - o_ndc.y * 0.5) * f_res;
        try std.testing.expectApproxEqAbs(@round(o_tx), o_tx, 1e-3);
        try std.testing.expectApproxEqAbs(@round(o_ty), o_ty, 1e-3);

        // Fixed world point shifts by an integer number of texels when translating the camera.
        const p1_clip = c1[ci].view_proj.mulVec4(world_pt.extend(1.0));
        const p2_clip = c2[ci].view_proj.mulVec4(world_pt.extend(1.0));
        const p1_ndc = p1_clip.xyz().scale(1.0 / p1_clip.w);
        const p2_ndc = p2_clip.xyz().scale(1.0 / p2_clip.w);
        const d_tx = ((p2_ndc.x - p1_ndc.x) * 0.5) * f_res;
        const d_ty = ((p1_ndc.y - p2_ndc.y) * 0.5) * f_res;
        try std.testing.expectApproxEqAbs(@round(d_tx), d_tx, 1e-3);
        try std.testing.expectApproxEqAbs(@round(d_ty), d_ty, 1e-3);

        // All 8 frustum corners fit inside the cascade NDC bounds [ -1, 1 ] x [ -1, 1 ] x (0, 1).
        const corners = cam1.frustumCornersWorld(aspect, prev_split, c1[ci].split_depth);
        for (corners) |corner| {
            const clip = c1[ci].view_proj.mulVec4(corner.extend(1.0));
            const ndc = clip.xyz().scale(1.0 / clip.w);
            try std.testing.expect(@abs(ndc.x) <= 1.001);
            try std.testing.expect(@abs(ndc.y) <= 1.001);
            try std.testing.expect(ndc.z > 0.0 and ndc.z < 1.0);
        }
        prev_split = c1[ci].split_depth;
    }

    // 3. Tall sunward caster 35 m sunward of cascade 0 stays strictly inside [0, 1] NDC Z.
    const tall_caster = math.Vec3.zero.add(sun_dir.normalize().scale(35.0));
    const tall_clip = c1[0].view_proj.mulVec4(tall_caster.extend(1.0));
    const tall_ndc = tall_clip.xyz().scale(1.0 / tall_clip.w);
    try std.testing.expect(tall_ndc.z > 0.0 and tall_ndc.z < 1.0);

    // 4. Invalid/small csm_max_distance and inverted cam.far still yield strictly increasing finite splits.
    const bad_configs = [_]ShadowConfig{
        .{ .csm_max_distance = 0.01 },
        .{ .csm_max_distance = -5.0 },
    };
    for (bad_configs) |bad_cfg| {
        const res = computeCsmCascades(cam1, aspect, sun_dir, bad_cfg);
        for (0..csm_cascade_count) |ci| {
            try std.testing.expect(std.math.isFinite(res[ci].split_depth));
            if (ci == 0) {
                try std.testing.expect(res[ci].split_depth > @max(cam1.near, 0.05));
            } else {
                try std.testing.expect(res[ci].split_depth > res[ci - 1].split_depth);
            }
            for (res[ci].view_proj.cols) |col| {
                for (col) |v| try std.testing.expect(std.math.isFinite(v));
            }
        }
    }

    const short_cam: Camera3D = .{ .position = math.Vec3.init(0, 2, 6), .target = math.Vec3.zero, .near = 0.2, .far = 0.05 };
    const short_res = computeCsmCascades(short_cam, aspect, sun_dir, .{ .csm_max_distance = 0.01 });
    for (1..csm_cascade_count) |ci| {
        try std.testing.expect(std.math.isFinite(short_res[ci].split_depth));
        try std.testing.expect(short_res[ci].split_depth > short_res[ci - 1].split_depth);
    }
}

test "ShadowSystem.allocTile and allocatePointShadow keep atlas state atomic on OOM" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var ss = try ShadowSystem.init(failing.allocator(), &dev, .{
        .csm_resolution = 256,
        .atlas_resolution = 512,
        .atlas_grid = 4,
    }, null, null, &.{}, &.{});
    defer ss.deinit(&dev);

    // OOM on spot shadow leaves next_tile, atlas_entries, and atlas_tasks completely unchanged.
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(ss.allocateSpotShadow(math.Vec3.init(0, 5, 0), math.Vec3.init(0, -1, 0), 0.5, 10.0) == null);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(u32, 0), ss.next_tile);
    try std.testing.expectEqual(@as(usize, 0), ss.atlas_entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), ss.atlas_tasks.items.len);

    // Succeed one spot shadow first, then inject OOM on point shadow allocation (6 tiles).
    const s0 = ss.allocateSpotShadow(math.Vec3.init(0, 5, 0), math.Vec3.init(0, -1, 0), 0.5, 10.0);
    try std.testing.expectEqual(@as(?u32, 0), s0);
    try std.testing.expectEqual(@as(u32, 1), ss.next_tile);

    // Fail on the 2nd allocation inside allocatePointShadow (atlas_entries grows first, atlas_tasks grows second).
    failing.fail_index = failing.alloc_index + 1;
    try std.testing.expect(ss.allocatePointShadow(math.Vec3.init(1, 2, 3), 10.0) == null);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(u32, 1), ss.next_tile);
    try std.testing.expectEqual(@as(usize, 1), ss.atlas_entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), ss.atlas_tasks.items.len);

    // Subsequent point allocation succeeds cleanly at tile 1.
    const p0 = ss.allocatePointShadow(math.Vec3.init(1, 2, 3), 10.0);
    try std.testing.expectEqual(@as(?u32, 1), p0);
    try std.testing.expectEqual(@as(u32, 7), ss.next_tile);
    try std.testing.expectEqual(@as(usize, 7), ss.atlas_entries.items.len);
    try std.testing.expectEqual(@as(usize, 7), ss.atlas_tasks.items.len);
}

test "computeCsmCascades covers full orthographic frustum corners" {
    const cam: Camera3D = .{
        .position = math.Vec3.init(0.0, 10.0, 20.0),
        .target = math.Vec3.init(0.0, 0.0, 0.0),
        .projection = .orthographic,
        .ortho_half_height = 20.0,
        .fov_y_degrees = 10.0,
        .near = 0.1,
        .far = 200.0,
    };
    const aspect: f32 = 16.0 / 9.0;
    const sun_dir = math.Vec3.init(0.4, 0.85, 0.35).normalize();
    const cascades = computeCsmCascades(cam, aspect, sun_dir, .{ .csm_resolution = 1024, .csm_max_distance = 200.0 });

    var prev_split: f32 = @max(cam.near, 0.05);
    for (cascades) |c| {
        const corners = cam.frustumCornersWorld(aspect, prev_split, c.split_depth);
        for (corners) |p| {
            const clip = c.view_proj.mulVec4(p.extend(1.0));
            const ndc = clip.xyz().scale(1.0 / clip.w);
            try std.testing.expect(ndc.x >= -1.001 and ndc.x <= 1.001);
            try std.testing.expect(ndc.y >= -1.001 and ndc.y <= 1.001);
            try std.testing.expect(ndc.z >= -0.001 and ndc.z <= 1.001);
        }
        prev_split = c.split_depth;
    }
}
