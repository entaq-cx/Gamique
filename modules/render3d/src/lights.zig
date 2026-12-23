//! Clustered Forward+ 3D lighting (Directional, Point, and Spot lights).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const Camera3D = @import("camera3d.zig").Camera3D;

pub const ClusterConfig = struct {
    pub const tiles_x: u32 = 16;
    pub const tiles_y: u32 = 9;
    pub const slices_z: u32 = 24;
    pub const total_clusters: u32 = tiles_x * tiles_y * slices_z; // 3456
    pub const max_lights: u32 = 512;
    pub const max_lights_per_cluster: u32 = 64;
};

pub const DirectionalLight = struct {
    direction: math.Vec3 = math.Vec3.init(0.45, 0.85, 0.35), // direction toward sun
    color: math.Color = math.Color.rgb(1.0, 0.96, 0.90),
    intensity: f32 = 3.2,
    cast_shadows: bool = true,
};

pub const PointLight = struct {
    position: math.Vec3 = math.Vec3.zero,
    color: math.Color = math.Color.white,
    intensity: f32 = 10.0,
    range: f32 = 12.0,
    cast_shadows: bool = false,
};

pub const SpotLight = struct {
    position: math.Vec3 = math.Vec3.zero,
    direction: math.Vec3 = math.Vec3.init(0, -1, 0),
    color: math.Color = math.Color.white,
    intensity: f32 = 18.0,
    range: f32 = 18.0,
    inner_cone_radians: f32 = std.math.degreesToRadians(18.0),
    outer_cone_radians: f32 = std.math.degreesToRadians(32.0),
    cast_shadows: bool = false,
};

/// GPU StructuredBuffer payload matching `GpuLight` in `cluster_cull.comp.hlsl` & `pbr_mesh.frag.hlsl` (64 bytes).
pub const GpuLight = extern struct {
    pos_range: [4]f32,
    color_intensity: [4]f32,
    dir_inner_cos: [4]f32,
    type_outer_shadow: [4]u32, // x = 0(point)|1(spot), y = bitcast(cos(outer)), z = shadow_idx(0xFFFFFFFF=none), w = shadow_faces(1|6)
};

comptime {
    std.debug.assert(@sizeOf(GpuLight) == 64);
}

pub const ClusterUniform = extern struct {
    inv_proj: math.Mat4,
    view_mat: math.Mat4,
    screen_near_far: [4]f32,
    cluster_dims_light_count: [4]u32,
    cluster_capacity: [4]u32,
};

comptime {
    std.debug.assert(@sizeOf(ClusterUniform) == 176);
}

pub const ClusteredLightGrid = struct {
    gpa: Allocator,
    cpu_lights: std.ArrayList(GpuLight) = .empty,
    lights_buf: rhi.BufferHandle = .invalid,
    cluster_grid_buf: rhi.BufferHandle = .invalid,
    cluster_indices_buf: rhi.BufferHandle = .invalid,
    cull_pipeline: rhi.ComputePipelineHandle = .invalid,

    pub fn init(gpa: Allocator, device: *rhi.Device, cluster_cs: ?rhi.ComputePipelineDesc) !ClusteredLightGrid {
        const lights_buf = try device.createBuffer(.{
            .size = ClusterConfig.max_lights * @sizeOf(GpuLight),
            .usage = .{ .compute_storage_read = true, .graphics_storage_read = true },
            .label = "lights.gpu_lights",
        });
        errdefer device.destroyBuffer(lights_buf);

        const grid_buf = try device.createBuffer(.{
            .size = ClusterConfig.total_clusters * 8, // uint2
            .usage = .{ .compute_storage_write = true, .graphics_storage_read = true },
            .label = "lights.cluster_grid",
        });
        errdefer device.destroyBuffer(grid_buf);

        const indices_buf = try device.createBuffer(.{
            .size = ClusterConfig.total_clusters * ClusterConfig.max_lights_per_cluster * @sizeOf(u32),
            .usage = .{ .compute_storage_write = true, .graphics_storage_read = true },
            .label = "lights.cluster_indices",
        });
        errdefer device.destroyBuffer(indices_buf);

        var cp: rhi.ComputePipelineHandle = .invalid;
        if (cluster_cs) |desc| {
            cp = try device.createComputePipeline(desc);
        }

        return .{
            .gpa = gpa,
            .lights_buf = lights_buf,
            .cluster_grid_buf = grid_buf,
            .cluster_indices_buf = indices_buf,
            .cull_pipeline = cp,
        };
    }

    pub fn setPipeline(self: *ClusteredLightGrid, device: *rhi.Device, desc: rhi.ComputePipelineDesc) !void {
        const new_pipe = try device.createComputePipeline(desc);
        if (self.cull_pipeline.isValid()) {
            device.waitIdle();
            device.destroyComputePipeline(self.cull_pipeline);
        }
        self.cull_pipeline = new_pipe;
    }

    pub fn deinit(self: *ClusteredLightGrid, device: *rhi.Device) void {
        if (self.cull_pipeline.isValid()) device.destroyComputePipeline(self.cull_pipeline);
        if (self.lights_buf.isValid()) device.destroyBuffer(self.lights_buf);
        if (self.cluster_grid_buf.isValid()) device.destroyBuffer(self.cluster_grid_buf);
        if (self.cluster_indices_buf.isValid()) device.destroyBuffer(self.cluster_indices_buf);
        self.cpu_lights.deinit(self.gpa);
    }

    pub fn clear(self: *ClusteredLightGrid) void {
        self.cpu_lights.clearRetainingCapacity();
    }

    pub fn addPointLight(self: *ClusteredLightGrid, l: PointLight, shadow_entry_start: ?u32) void {
        if (self.cpu_lights.items.len >= ClusterConfig.max_lights) return;
        self.cpu_lights.append(self.gpa, .{
            .pos_range = .{ l.position.x, l.position.y, l.position.z, @max(l.range, 0.01) },
            .color_intensity = .{ l.color.r, l.color.g, l.color.b, l.intensity },
            .dir_inner_cos = .{ 0, -1, 0, 1.0 },
            .type_outer_shadow = .{
                0,
                @bitCast(@as(f32, -1.0)),
                shadow_entry_start orelse 0xFFFF_FFFF,
                if (shadow_entry_start != null) 6 else 0,
            },
        }) catch {};
    }

    pub fn addSpotLight(self: *ClusteredLightGrid, l: SpotLight, shadow_entry_idx: ?u32) void {
        if (self.cpu_lights.items.len >= ClusterConfig.max_lights) return;
        const dir = l.direction.normalize();
        const outer = @max(l.outer_cone_radians, l.inner_cone_radians + 0.01);
        const cos_in = @cos(l.inner_cone_radians);
        const cos_out = @cos(outer);
        self.cpu_lights.append(self.gpa, .{
            .pos_range = .{ l.position.x, l.position.y, l.position.z, @max(l.range, 0.01) },
            .color_intensity = .{ l.color.r, l.color.g, l.color.b, l.intensity },
            .dir_inner_cos = .{ dir.x, dir.y, dir.z, cos_in },
            .type_outer_shadow = .{
                1,
                @bitCast(cos_out),
                shadow_entry_idx orelse 0xFFFF_FFFF,
                if (shadow_entry_idx != null) 1 else 0,
            },
        }) catch {};
    }

    pub fn uploadLights(self: *const ClusteredLightGrid, copy_pass: *rhi.CopyPass) !void {
        if (self.cpu_lights.items.len == 0) {
            const dummy: GpuLight = .{
                .pos_range = .{ 0, 0, 0, 0.01 },
                .color_intensity = .{ 0, 0, 0, 0 },
                .dir_inner_cos = .{ 0, -1, 0, 1 },
                .type_outer_shadow = .{ 0, 0, 0xFFFF_FFFF, 0 },
            };
            try copy_pass.uploadBufferWithCycle(self.lights_buf, 0, std.mem.asBytes(&dummy), true);
            return;
        }
        try copy_pass.uploadBufferWithCycle(
            self.lights_buf,
            0,
            std.mem.sliceAsBytes(self.cpu_lights.items),
            true,
        );
    }

    pub fn dispatchCull(
        self: *const ClusteredLightGrid,
        cp: *rhi.ComputePass,
        cam: Camera3D,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        if (!self.cull_pipeline.isValid()) return;
        const aspect = @as(f32, @floatFromInt(@max(viewport_w, 1))) / @as(f32, @floatFromInt(@max(viewport_h, 1)));
        const proj = cam.projMatrix(aspect);
        const inv_proj = proj.inverse() orelse math.Mat4.identity;
        const view = cam.viewMatrix();

        const u: ClusterUniform = .{
            .inv_proj = inv_proj,
            .view_mat = view,
            .screen_near_far = .{
                @floatFromInt(@max(viewport_w, 1)),
                @floatFromInt(@max(viewport_h, 1)),
                @max(cam.near, 1e-3),
                @max(cam.far, cam.near + 1.0),
            },
            .cluster_dims_light_count = .{
                ClusterConfig.tiles_x,
                ClusterConfig.tiles_y,
                ClusterConfig.slices_z,
                @intCast(self.cpu_lights.items.len),
            },
            .cluster_capacity = .{ ClusterConfig.max_lights_per_cluster, 0, 0, 0 },
        };

        cp.bindPipeline(self.cull_pipeline);
        cp.bindStorageBuffers(0, &.{self.lights_buf});
        cp.pushUniform(0, std.mem.asBytes(&u));
        const groups = (ClusterConfig.total_clusters + 63) / 64;
        cp.dispatch(groups, 1, 1);
    }

    /// Pure-Zig CPU cluster assignment mirror for headless unit testing of light culling.
    pub fn assignLightsCpu(
        self: *const ClusteredLightGrid,
        cam: Camera3D,
        aspect: f32,
        out_counts: *[ClusterConfig.total_clusters]u32,
    ) void {
        @memset(out_counts, 0);
        const proj = cam.projMatrix(aspect);
        const inv_proj = proj.inverse() orelse math.Mat4.identity;
        const view = cam.viewMatrix();
        const near_z = @max(cam.near, 1e-3);
        const far_z = @max(cam.far, near_z + 1.0);
        const ratio = far_z / near_z;

        const nx = ClusterConfig.tiles_x;
        const ny = ClusterConfig.tiles_y;
        const nz = ClusterConfig.slices_z;

        const unprojectNdc = struct {
            fn f(ip: math.Mat4, ndc_x: f32, ndc_y: f32, ndc_z: f32) math.Vec3 {
                const v = ip.mulVec4(math.Vec4.init(ndc_x, ndc_y, ndc_z, 1.0));
                const inv_w = if (@abs(v.w) > 1e-6) 1.0 / v.w else 1.0;
                return v.xyz().scale(inv_w);
            }
        }.f;

        const intersectZ = struct {
            fn f(p_near: math.Vec3, p_far: math.Vec3, target_neg_z: f32) math.Vec3 {
                const dz = p_far.z - p_near.z;
                const t = if (@abs(dz) > 1e-5) (target_neg_z - p_near.z) / dz else 0.0;
                return p_near.lerp(p_far, t);
            }
        }.f;

        for (0..ClusterConfig.total_clusters) |cid| {
            const tx: u32 = @intCast(cid % nx);
            const ty: u32 = @intCast((cid / nx) % ny);
            const tz: u32 = @intCast(cid / (nx * ny));

            const z0 = near_z * std.math.pow(f32, ratio, @as(f32, @floatFromInt(tz)) / @as(f32, @floatFromInt(nz)));
            const z1 = near_z * std.math.pow(f32, ratio, @as(f32, @floatFromInt(tz + 1)) / @as(f32, @floatFromInt(nz)));

            const tu0 = @as(f32, @floatFromInt(tx)) / @as(f32, @floatFromInt(nx));
            const tu1 = @as(f32, @floatFromInt(tx + 1)) / @as(f32, @floatFromInt(nx));
            const v0 = @as(f32, @floatFromInt(ty)) / @as(f32, @floatFromInt(ny));
            const v1 = @as(f32, @floatFromInt(ty + 1)) / @as(f32, @floatFromInt(ny));

            const x0 = tu0 * 2.0 - 1.0;
            const x1 = tu1 * 2.0 - 1.0;
            const y0 = 1.0 - v1 * 2.0;
            const y1 = 1.0 - v0 * 2.0;

            const corner_rays = [4][2]math.Vec3{
                .{ unprojectNdc(inv_proj, x0, y0, 0.0), unprojectNdc(inv_proj, x0, y0, 1.0) },
                .{ unprojectNdc(inv_proj, x1, y0, 0.0), unprojectNdc(inv_proj, x1, y0, 1.0) },
                .{ unprojectNdc(inv_proj, x0, y1, 0.0), unprojectNdc(inv_proj, x0, y1, 1.0) },
                .{ unprojectNdc(inv_proj, x1, y1, 0.0), unprojectNdc(inv_proj, x1, y1, 1.0) },
            };

            var bmin = intersectZ(corner_rays[0][0], corner_rays[0][1], -z0);
            var bmax = bmin;
            for (corner_rays) |r| {
                const pn = intersectZ(r[0], r[1], -z0);
                const pf = intersectZ(r[0], r[1], -z1);
                bmin = bmin.min(pn).min(pf);
                bmax = bmax.max(pn).max(pf);
            }

            var count: u32 = 0;
            for (self.cpu_lights.items) |l| {
                const pv = view.mulVec4(math.Vec4.init(l.pos_range[0], l.pos_range[1], l.pos_range[2], 1.0)).xyz();
                const rad = l.pos_range[3];
                const closest = pv.max(bmin).min(bmax);
                if (pv.sub(closest).lengthSq() <= rad * rad) {
                    if (count < ClusterConfig.max_lights_per_cluster) count += 1;
                }
            }
            out_counts[cid] = count;
        }
    }
};

test "ClusteredLightGrid assigns hundreds of dynamic lights cleanly to intersecting frustum clusters" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var grid = try ClusteredLightGrid.init(std.testing.allocator, &dev, .{ .spirv = "cluster_cs" });
    defer grid.deinit(&dev);

    // Add 256 point/spot lights: 128 in front of camera, 128 behind camera
    for (0..128) |i| {
        const fi: f32 = @floatFromInt(i);
        grid.addPointLight(.{
            .position = math.Vec3.init(@sin(fi) * 4.0, 1.0, -4.0 - @mod(fi, 8.0)),
            .range = 2.5,
        }, null);
        grid.addSpotLight(.{
            .position = math.Vec3.init(0.0, 2.0, 50.0 + fi), // behind camera (+Z)
            .range = 3.0,
        }, null);
    }
    try std.testing.expectEqual(@as(usize, 256), grid.cpu_lights.items.len);

    const cam: Camera3D = .{ .position = math.Vec3.init(0, 1, 4), .target = math.Vec3.zero };
    var counts: [ClusterConfig.total_clusters]u32 = undefined;
    grid.assignLightsCpu(cam, 16.0 / 9.0, &counts);

    var non_empty_clusters: usize = 0;
    for (counts) |c| {
        try std.testing.expect(c <= ClusterConfig.max_lights_per_cluster);
        if (c > 0) non_empty_clusters += 1;
    }
    try std.testing.expect(non_empty_clusters > 0);
    // Ensure lights behind camera did not pollute all clusters (most clusters remain 0)
    try std.testing.expect(non_empty_clusters < ClusterConfig.total_clusters);
}

test "ClusteredLightGrid assigns near-plane edge light accurately for orthographic camera" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var grid = try ClusteredLightGrid.init(std.testing.allocator, &dev, .{ .spirv = "cluster_cs" });
    defer grid.deinit(&dev);

    const cam: Camera3D = .{
        .position = math.Vec3.init(0, 0, 10),
        .target = math.Vec3.init(0, 0, 0),
        .projection = .orthographic,
        .ortho_half_height = 10.0,
        .near = 0.1,
        .far = 100.0,
    };
    grid.addPointLight(.{
        .position = math.Vec3.init(12.0, 0.0, cam.position.z - 1.5),
        .range = 1.0,
    }, null);

    var counts: [ClusterConfig.total_clusters]u32 = undefined;
    grid.assignLightsCpu(cam, 16.0 / 9.0, &counts);

    var right_edge_hits: u32 = 0;
    var left_edge_hits: u32 = 0;
    for (0..ClusterConfig.total_clusters) |cid| {
        const tx = cid % ClusterConfig.tiles_x;
        if (tx >= ClusterConfig.tiles_x / 2) {
            right_edge_hits += counts[cid];
        } else {
            left_edge_hits += counts[cid];
        }
    }
    try std.testing.expect(right_edge_hits > 0);
    try std.testing.expectEqual(@as(u32, 0), left_edge_hits);
}
