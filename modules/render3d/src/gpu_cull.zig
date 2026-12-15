//! GPU-driven frustum culling and indirect draw batching (`SDL_DrawGPUIndexedPrimitivesIndirect`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const mesh_mod = @import("mesh.zig");
const mat_mod = @import("material.zig");

/// GPU StructuredBuffer payload matching `GpuObject` in `pbr_mesh.vert.hlsl` & `pbr_shadow.vert.hlsl` (160 bytes).
pub const GpuObjectData = extern struct {
    model: math.Mat4,
    normal_matrix: math.Mat4,
    meta: [4]u32, // x = material_id, y = skin_offset, z = skin_count, w = flags
    color_tint: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(GpuObjectData) == 160);
}

/// GPU StructuredBuffer payload matching `CullObject` in `frustum_cull.comp.hlsl` (48 bytes).
pub const GpuCullObject = extern struct {
    aabb_min: [3]f32,
    index_count: u32,
    aabb_max: [3]f32,
    first_index: u32,
    vertex_offset: i32,
    flags: u32, // bit 0 = frustum_cull
    pad0: u32 = 0,
    pad1: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(GpuCullObject) == 48);
}

pub const CullUniform = extern struct {
    planes: [6][4]f32,
    counts: [4]u32, // x = object_count, y = cull_enabled (1 or 0)
};

comptime {
    std.debug.assert(@sizeOf(CullUniform) == 112);
}

pub const SubmittedObject = struct {
    slice: mesh_mod.MeshSlice,
    material: mat_mod.MaterialHandle,
    material_slot: u32,
    model: math.Mat4,
    color_tint: math.Color = math.Color.white,
    skin_offset: u32 = 0,
    skin_count: u32 = 0,
    frustum_cull: bool = true,
    cast_shadow: bool = true,
    transparent: bool = false,
    double_sided: bool = false,
    alpha_masked: bool = false,
    distance_sq: f32 = 0.0,
};

pub const IndirectBatch = struct {
    material: mat_mod.MaterialHandle,
    first_command: u32,
    command_count: u32,
};

pub const GpuCuller = struct {
    gpa: Allocator,
    capacity: usize = 0,
    cull_pipeline: rhi.ComputePipelineHandle = .invalid,
    cull_objects_buf: rhi.BufferHandle = .invalid,
    objects_buf: rhi.BufferHandle = .invalid,
    indirect_cmds_buf: rhi.BufferHandle = .invalid,
    instance_id_vb: rhi.BufferHandle = .invalid,
    instance_id_dirty: bool = true,

    cpu_cull_objects: std.ArrayList(GpuCullObject) = .empty,
    cpu_objects: std.ArrayList(GpuObjectData) = .empty,
    cpu_indirect_cmds: std.ArrayList(rhi.IndexedIndirectDrawCommand) = .empty,
    opaque_batches: std.ArrayList(IndirectBatch) = .empty,

    pub fn init(gpa: Allocator, device: *rhi.Device, cull_cs: ?rhi.ComputePipelineDesc, initial_capacity: usize) !GpuCuller {
        var self: GpuCuller = .{ .gpa = gpa };
        errdefer self.deinit(device);

        if (cull_cs) |desc| {
            self.cull_pipeline = try device.createComputePipeline(desc);
        }
        try self.ensureCapacity(device, @max(initial_capacity, 256));
        return self;
    }

    pub fn setPipeline(self: *GpuCuller, device: *rhi.Device, desc: rhi.ComputePipelineDesc) !void {
        const new_pipe = try device.createComputePipeline(desc);
        if (self.cull_pipeline.isValid()) {
            device.waitIdle();
            device.destroyComputePipeline(self.cull_pipeline);
        }
        self.cull_pipeline = new_pipe;
    }

    pub fn deinit(self: *GpuCuller, device: *rhi.Device) void {
        if (self.cull_pipeline.isValid()) device.destroyComputePipeline(self.cull_pipeline);
        if (self.cull_objects_buf.isValid()) device.destroyBuffer(self.cull_objects_buf);
        if (self.objects_buf.isValid()) device.destroyBuffer(self.objects_buf);
        if (self.indirect_cmds_buf.isValid()) device.destroyBuffer(self.indirect_cmds_buf);
        if (self.instance_id_vb.isValid()) device.destroyBuffer(self.instance_id_vb);
        self.cpu_cull_objects.deinit(self.gpa);
        self.cpu_objects.deinit(self.gpa);
        self.cpu_indirect_cmds.deinit(self.gpa);
        self.opaque_batches.deinit(self.gpa);
    }

    pub fn ensureCapacity(self: *GpuCuller, device: *rhi.Device, needed: usize) !void {
        if (needed <= self.capacity) return;
        const new_cap = @max(needed, @max(self.capacity * 2, 256));

        const new_cull = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(GpuCullObject)),
            .usage = .{ .compute_storage_read = true },
            .label = "gpu_cull.cull_objects",
        });
        errdefer device.destroyBuffer(new_cull);

        const new_obj = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(GpuObjectData)),
            .usage = .{ .graphics_storage_read = true },
            .label = "gpu_cull.objects",
        });
        errdefer device.destroyBuffer(new_obj);

        const new_ind = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(rhi.IndexedIndirectDrawCommand)),
            .usage = .{ .indirect = true, .compute_storage_write = true },
            .label = "gpu_cull.indirect_cmds",
        });
        errdefer device.destroyBuffer(new_ind);

        const new_id_vb = try device.createBuffer(.{
            .size = @intCast(new_cap * @sizeOf(u32)),
            .usage = .{ .vertex = true },
            .label = "gpu_cull.instance_id_vb",
        });

        if (self.cull_objects_buf.isValid()) device.destroyBuffer(self.cull_objects_buf);
        if (self.objects_buf.isValid()) device.destroyBuffer(self.objects_buf);
        if (self.indirect_cmds_buf.isValid()) device.destroyBuffer(self.indirect_cmds_buf);
        if (self.instance_id_vb.isValid()) device.destroyBuffer(self.instance_id_vb);

        self.cull_objects_buf = new_cull;
        self.objects_buf = new_obj;
        self.indirect_cmds_buf = new_ind;
        self.instance_id_vb = new_id_vb;
        self.instance_id_dirty = true;
        self.capacity = new_cap;
    }

    pub fn prepareOpaqueObjects(
        self: *GpuCuller,
        device: *rhi.Device,
        sorted_opaque: []const SubmittedObject,
        frustum: math.Frustum,
        cull_enabled: bool,
    ) !void {
        self.cpu_cull_objects.clearRetainingCapacity();
        self.cpu_objects.clearRetainingCapacity();
        self.cpu_indirect_cmds.clearRetainingCapacity();
        self.opaque_batches.clearRetainingCapacity();

        if (sorted_opaque.len == 0) return;
        try self.ensureCapacity(device, sorted_opaque.len);

        var cur_mat: ?mat_mod.MaterialHandle = null;
        var batch_start: u32 = 0;

        for (sorted_opaque, 0..) |item, idx| {
            const world_aabb = item.slice.bounds.transform(item.model);
            try self.cpu_cull_objects.append(self.gpa, .{
                .aabb_min = world_aabb.min.toArray(),
                .index_count = item.slice.index_count,
                .aabb_max = world_aabb.max.toArray(),
                .first_index = item.slice.first_index,
                .vertex_offset = item.slice.vertex_offset,
                .flags = if (item.frustum_cull) 1 else 0,
            });
            try self.cpu_objects.append(self.gpa, .{
                .model = item.model,
                .normal_matrix = item.model.normalMatrix(),
                .meta = .{ item.material_slot, item.skin_offset, item.skin_count, if (item.cast_shadow) 1 else 0 },
                .color_tint = .{ item.color_tint.r, item.color_tint.g, item.color_tint.b, item.color_tint.a },
            });

            const visible = !cull_enabled or !item.frustum_cull or frustum.intersectsAabb(world_aabb);
            try self.cpu_indirect_cmds.append(self.gpa, .{
                .num_indices = item.slice.index_count,
                .num_instances = if (visible) 1 else 0,
                .first_index = item.slice.first_index,
                .vertex_offset = item.slice.vertex_offset,
                .first_instance = @intCast(idx),
            });

            if (cur_mat == null or !cur_mat.?.eql(item.material)) {
                if (cur_mat) |cm| {
                    try self.opaque_batches.append(self.gpa, .{
                        .material = cm,
                        .first_command = batch_start,
                        .command_count = @as(u32, @intCast(idx)) - batch_start,
                    });
                }
                cur_mat = item.material;
                batch_start = @intCast(idx);
            }
        }
        if (cur_mat) |cm| {
            try self.opaque_batches.append(self.gpa, .{
                .material = cm,
                .first_command = batch_start,
                .command_count = @as(u32, @intCast(sorted_opaque.len)) - batch_start,
            });
        }
    }

    pub fn upload(self: *GpuCuller, copy_pass: *rhi.CopyPass, gpu_cull_active: bool) !void {
        if (self.cpu_objects.items.len == 0) return;

        if (self.instance_id_dirty) {
            const id_slice = try self.gpa.alloc(u32, self.capacity);
            defer self.gpa.free(id_slice);
            for (id_slice, 0..) |*slot, i| slot.* = @intCast(i);
            try copy_pass.uploadBufferWithCycle(self.instance_id_vb, 0, std.mem.sliceAsBytes(id_slice), true);
            self.instance_id_dirty = false;
        }

        try copy_pass.uploadBufferWithCycle(self.objects_buf, 0, std.mem.sliceAsBytes(self.cpu_objects.items), true);
        try copy_pass.uploadBufferWithCycle(self.cull_objects_buf, 0, std.mem.sliceAsBytes(self.cpu_cull_objects.items), true);
        if (!gpu_cull_active) {
            try copy_pass.uploadBufferWithCycle(self.indirect_cmds_buf, 0, std.mem.sliceAsBytes(self.cpu_indirect_cmds.items), true);
        }
    }

    pub fn dispatchCull(self: *const GpuCuller, cp: *rhi.ComputePass, frustum: math.Frustum, cull_enabled: bool) void {
        if (!self.cull_pipeline.isValid() or self.cpu_cull_objects.items.len == 0) return;

        var u: CullUniform = .{
            .planes = undefined,
            .counts = .{ @intCast(self.cpu_cull_objects.items.len), if (cull_enabled) 1 else 0, 0, 0 },
        };
        for (frustum.planes, 0..) |pl, i| {
            u.planes[i] = .{ pl.normal.x, pl.normal.y, pl.normal.z, pl.d };
        }

        cp.bindPipeline(self.cull_pipeline);
        cp.bindStorageBuffers(0, &.{self.cull_objects_buf});
        cp.pushUniform(0, std.mem.asBytes(&u));
        const groups: u32 = @intCast((self.cpu_cull_objects.items.len + 63) / 64);
        cp.dispatch(groups, 1, 1);
    }

    pub fn visibleCountCpu(self: *const GpuCuller) u32 {
        var count: u32 = 0;
        for (self.cpu_indirect_cmds.items) |cmd| {
            count += cmd.num_instances;
        }
        return count;
    }
};

test "GpuCuller prepares opaque indirect batches and culls off-screen objects" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var culler = try GpuCuller.init(std.testing.allocator, &dev, .{ .spirv = "cull_cs" }, 16);
    defer culler.deinit(&dev);

    const view = math.Mat4.lookAtRH(math.Vec3.init(0, 0, 5), math.Vec3.zero, math.Vec3.up);
    const proj = math.Mat4.perspectiveRH_ZO(math.radians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const frustum = math.Frustum.fromViewProjZO(proj.mul(view));

    const bounds = math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.splat(0.5));
    const slice: mesh_mod.MeshSlice = .{ .vertex_offset = 0, .first_index = 0, .index_count = 36, .bounds = bounds };
    const mat_a = mat_mod.MaterialHandle{ .index = 0, .generation = 1 };
    const mat_b = mat_mod.MaterialHandle{ .index = 1, .generation = 1 };

    const objs = [_]SubmittedObject{
        .{ .slice = slice, .material = mat_a, .material_slot = 0, .model = math.Mat4.identity },
        .{ .slice = slice, .material = mat_a, .material_slot = 0, .model = math.Mat4.translation(math.Vec3.init(0, 0, 25)) }, // behind camera
        .{ .slice = slice, .material = mat_b, .material_slot = 1, .model = math.Mat4.translation(math.Vec3.init(1, 0, 0)) },
    };

    try culler.prepareOpaqueObjects(&dev, &objs, frustum, true);
    try std.testing.expectEqual(@as(usize, 2), culler.opaque_batches.items.len);
    try std.testing.expectEqual(@as(u32, 2), culler.visibleCountCpu());
    try std.testing.expectEqual(@as(u32, 1), culler.cpu_indirect_cmds.items[0].num_instances);
    try std.testing.expectEqual(@as(u32, 0), culler.cpu_indirect_cmds.items[1].num_instances);
    try std.testing.expectEqual(@as(u32, 1), culler.cpu_indirect_cmds.items[2].num_instances);
}
