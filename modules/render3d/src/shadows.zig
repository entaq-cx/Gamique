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
    const far = @min(@max(cam.far, near + 1.0), cfg.csm_max_distance);
    const ratio = far / near;
    const range = far - near;

    var splits: [csm_cascade_count]f32 = undefined;
    for (0..csm_cascade_count) |i| {
        const p = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(csm_cascade_count));
        const log_s = near * std.math.pow(f32, ratio, p);
        const lin_s = near + range * p;
        splits[i] = cfg.csm_lambda * log_s + (1.0 - cfg.csm_lambda) * lin_s;
    }

    var cascades: [csm_cascade_count]CascadeData = undefined;
    const f_res: f32 = @floatFromInt(cfg.csm_resolution);
    const up_hint = if (@abs(sun_dir.y) > 0.98) math.Vec3.unit_z else math.Vec3.unit_y;

    var prev_split = near;
    for (0..csm_cascade_count) |ci| {
        const cur_split = splits[ci];
        const corners = cam.frustumCornersWorld(aspect, prev_split, cur_split);

        var center = math.Vec3.zero;
        for (corners) |c| center = center.add(c);
        center = center.scale(1.0 / 8.0);

        var radius: f32 = 0.0;
        for (corners) |c| {
            radius = @max(radius, c.sub(center).length());
        }
        radius = @ceil(radius * 16.0) / 16.0;

        // Texel-grid snap in light space
        const eye_tmp = center.add(sun_dir.scale(radius * 2.0));
        const light_view = math.Mat4.lookAtRH(eye_tmp, center, up_hint);
        const texel_world = (radius * 2.0) / f_res;
        const center_ls = light_view.mulVec4(center.extend(1.0)).xyz();
        const snapped_x = @round(center_ls.x / texel_world) * texel_world;
        const snapped_y = @round(center_ls.y / texel_world) * texel_world;
        const delta_x = snapped_x - center_ls.x;
        const delta_y = snapped_y - center_ls.y;

        // Apply texel snap offset in light view space
        var snapped_view = light_view;
        snapped_view.cols[3][0] += delta_x;
        snapped_view.cols[3][1] += delta_y;

        const z_ext = radius * 3.0;
        const light_proj = math.Mat4.orthographicRH_ZO(-radius, radius, -radius, radius, 0.1, z_ext * 2.0);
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
        if (shadow_vs_opt != null and shadow_fs_opt != null) {
            const vs = try device.createShader(shadow_vs_opt.?);
            defer device.destroyShader(vs);
            const fs = try device.createShader(shadow_fs_opt.?);
            defer device.destroyShader(fs);

            pipe = try device.createGraphicsPipeline(.{
                .vertex_shader = vs,
                .fragment_shader = fs,
                .vertex_buffers = vertex_buffers,
                .vertex_attributes = vertex_attributes,
                .topology = .triangle_list,
                .cull_mode = .back,
                .front_face = .ccw,
                .depth_test = true,
                .depth_write = true,
                .depth_compare = .less,
                .enable_depth_bias = true,
                .depth_bias_constant = 1.5,
                .depth_bias_slope = 2.0,
                .color_targets = &.{},
                .color_format = null,
                .depth_format = depth_fmt,
                .label = "shadows.depth_pipeline",
            });
        }

        return .{
            .gpa = gpa,
            .config = cfg,
            .csm_texture = csm_tex,
            .atlas_texture = atlas_tex,
            .shadow_sampler = smp,
            .atlas_entries_buf = entries_buf,
            .shadow_pipeline = pipe,
        };
    }

    pub fn deinit(self: *ShadowSystem, device: *rhi.Device) void {
        if (self.shadow_pipeline.isValid()) device.destroyGraphicsPipeline(self.shadow_pipeline);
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

        const tile_idx = self.next_tile;
        self.next_tile += 1;

        const tx = tile_idx % self.config.atlas_grid;
        const ty = tile_idx / self.config.atlas_grid;
        const tile_size = self.config.atlas_resolution / self.config.atlas_grid;
        const inv_grid = 1.0 / @as(f32, @floatFromInt(self.config.atlas_grid));

        const entry_idx: u32 = @intCast(self.atlas_entries.items.len);
        self.atlas_entries.append(self.gpa, .{
            .view_proj = vp,
            .uv_rect = .{
                @as(f32, @floatFromInt(tx)) * inv_grid,
                @as(f32, @floatFromInt(ty)) * inv_grid,
                inv_grid,
                inv_grid,
            },
        }) catch return null;

        self.atlas_tasks.append(self.gpa, .{
            .entry_index = entry_idx,
            .tile_x = tx * tile_size,
            .tile_y = ty * tile_size,
            .tile_size = tile_size,
            .view_proj = vp,
        }) catch return null;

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
            const idx = self.allocTile(proj.mul(view)) orelse return null;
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
