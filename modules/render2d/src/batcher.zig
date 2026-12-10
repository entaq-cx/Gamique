//! Unified GPU-instanced 2D quad/sprite batcher.
//!
//! Sprites submitted via `drawQuad()` are sorted by `(layer, texture_id)` and
//! merged into minimal instanced GPU draw calls, uploaded once per frame via
//! `RenderGraph`'s early CopyPass.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const Camera2D = @import("camera2d.zig").Camera2D;

/// Per-vertex quad corner template (uploaded once at init).
pub const QuadVertex = extern struct {
    pos: [2]f32,
    uv: [2]f32,
};

/// Per-instance GPU payload (64 bytes, 16-byte aligned for vertex instance stream / storage).
pub const SpriteInstance = extern struct {
    pos_size: [4]f32, // x, y, w, h
    uv_rect: [4]f32, // u0, v0, u1, v1
    color: math.Color, // r, g, b, a
    params: [4]f32, // rotation_rad, z_depth, texture_flags, pad
};

comptime {
    std.debug.assert(@sizeOf(SpriteInstance) == 64);
}

pub const Uniform2D = extern struct {
    view_proj: math.Mat4,
};

pub const QuadDesc = struct {
    pos: math.Vec2,
    size: math.Vec2,
    color: math.Color = math.Color.white,
    rotation: f32 = 0.0,
    layer: i16 = 0,
    texture: rhi.TextureHandle = .invalid,
    uv_rect: [4]f32 = .{ 0.0, 0.0, 1.0, 1.0 },
};

pub const QueuedSprite = struct {
    sort_key: u64,
    texture: rhi.TextureHandle,
    instance: SpriteInstance,
};

pub const DrawBatch = struct {
    texture: rhi.TextureHandle,
    first_instance: u32,
    instance_count: u32,
};

pub const ShaderBundle = struct {
    vertex: rhi.ShaderDesc,
    fragment: rhi.ShaderDesc,
};

pub const Render2D = struct {
    gpa: Allocator,
    camera: Camera2D = .{},

    // Static unit quad geometry
    quad_vb: rhi.BufferHandle = .invalid,
    quad_ib: rhi.BufferHandle = .invalid,
    quad_uploaded: bool = false,

    // Dynamic per-frame instance buffer
    instance_vb: rhi.BufferHandle = .invalid,
    instance_capacity: u32 = 0,

    // Pipeline & shaders (optional until shader bytecode is supplied)
    vs: rhi.ShaderHandle = .invalid,
    fs: rhi.ShaderHandle = .invalid,
    pipeline: rhi.PipelineHandle = .invalid,

    // Per-frame queues (retained capacity -> 0 steady-state allocations!)
    queued: std.ArrayList(QueuedSprite) = .empty,
    sorted_instances: std.ArrayList(SpriteInstance) = .empty,
    batches: std.ArrayList(DrawBatch) = .empty,

    const unit_quad_verts = [_]QuadVertex{
        .{ .pos = .{ 0.0, 0.0 }, .uv = .{ 0.0, 0.0 } },
        .{ .pos = .{ 1.0, 0.0 }, .uv = .{ 1.0, 0.0 } },
        .{ .pos = .{ 1.0, 1.0 }, .uv = .{ 1.0, 1.0 } },
        .{ .pos = .{ 0.0, 1.0 }, .uv = .{ 0.0, 1.0 } },
    };

    const unit_quad_indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?ShaderBundle) !Render2D {
        var self: Render2D = .{ .gpa = gpa };
        errdefer self.deinit(device);

        self.quad_vb = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_verts)),
            .usage = .{ .vertex = true },
            .label = "render2d.quad_vb",
        });
        self.quad_ib = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_indices)),
            .usage = .{ .index = true },
            .label = "render2d.quad_ib",
        });

        try self.ensureInstanceCapacity(device, 1024);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }

        return self;
    }

    pub fn setShaders(self: *Render2D, device: *rhi.Device, bundle: ShaderBundle) !void {
        if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = try device.createShader(bundle.vertex);
        self.fs = try device.createShader(bundle.fragment);

        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(QuadVertex), .input_rate = .vertex },
            .{ .slot = 1, .stride = @sizeOf(SpriteInstance), .input_rate = .instance },
        };
        const attrs = [_]rhi.VertexAttribute{
            // Per-vertex unit quad
            .{ .location = 0, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(QuadVertex, "pos") },
            .{ .location = 1, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(QuadVertex, "uv") },
            // Per-instance sprite payload
            .{ .location = 2, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "pos_size") },
            .{ .location = 3, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "uv_rect") },
            .{ .location = 4, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "color") },
            .{ .location = 5, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "params") },
        };

        self.pipeline = try device.createGraphicsPipeline(.{
            .vertex_shader = self.vs,
            .fragment_shader = self.fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &attrs,
            .topology = .triangle_list,
            .cull_mode = .none,
            .depth_test = false,
            .depth_write = false,
            .color_format = device.swapchainFormat(),
            .depth_format = null,
            .blend_mode = .alpha_blend,
            .label = "render2d.sprite_pipeline",
        });
    }

    pub fn deinit(self: *Render2D, device: *rhi.Device) void {
        if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);
        if (self.instance_vb.isValid()) device.destroyBuffer(self.instance_vb);
        if (self.quad_ib.isValid()) device.destroyBuffer(self.quad_ib);
        if (self.quad_vb.isValid()) device.destroyBuffer(self.quad_vb);

        self.queued.deinit(self.gpa);
        self.sorted_instances.deinit(self.gpa);
        self.batches.deinit(self.gpa);
    }

    fn ensureInstanceCapacity(self: *Render2D, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.instance_capacity) return;
        const new_cap = @max(needed, @max(self.instance_capacity * 2, 1024));
        if (self.instance_vb.isValid()) device.destroyBuffer(self.instance_vb);
        self.instance_vb = try device.createBuffer(.{
            .size = new_cap * @sizeOf(SpriteInstance),
            .usage = .{ .vertex = true },
            .label = "render2d.instance_vb",
        });
        self.instance_capacity = new_cap;
    }

    pub fn beginFrame(self: *Render2D) void {
        self.queued.clearRetainingCapacity();
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
    }

    pub fn drawQuad(self: *Render2D, desc: QuadDesc) void {
        // Pack layer (signed -> biased unsigned) in top 16 bits, texture handle index in lower bits.
        const layer_u16: u16 = @bitCast(desc.layer +% std.math.minInt(i16));
        const sort_key: u64 = (@as(u64, layer_u16) << 48) | (@as(u64, desc.texture.index) & 0xFFFF_FFFF);

        self.queued.append(self.gpa, .{
            .sort_key = sort_key,
            .texture = desc.texture,
            .instance = .{
                .pos_size = .{ desc.pos.x, desc.pos.y, desc.size.x, desc.size.y },
                .uv_rect = desc.uv_rect,
                .color = desc.color,
                .params = .{ desc.rotation, 0.0, if (desc.texture.isValid()) 1.0 else 0.0, 0.0 },
            },
        }) catch {};
    }

    /// Sorts queued quads by `(layer, texture)` and collapses adjacent compatible sprites into batches.
    pub fn prepareBatches(self: *Render2D) !void {
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        if (self.queued.items.len == 0) return;

        std.mem.sort(QueuedSprite, self.queued.items, {}, struct {
            fn lessThan(_: void, a: QueuedSprite, b: QueuedSprite) bool {
                return a.sort_key < b.sort_key;
            }
        }.lessThan);

        try self.sorted_instances.ensureTotalCapacity(self.gpa, self.queued.items.len);

        var cur_tex = self.queued.items[0].texture;
        var batch_start: u32 = 0;
        var batch_count: u32 = 0;

        for (self.queued.items) |item| {
            if (!item.texture.eql(cur_tex)) {
                try self.batches.append(self.gpa, .{
                    .texture = cur_tex,
                    .first_instance = batch_start,
                    .instance_count = batch_count,
                });
                cur_tex = item.texture;
                batch_start += batch_count;
                batch_count = 0;
            }
            self.sorted_instances.appendAssumeCapacity(item.instance);
            batch_count += 1;
        }

        if (batch_count > 0) {
            try self.batches.append(self.gpa, .{
                .texture = cur_tex,
                .first_instance = batch_start,
                .instance_count = batch_count,
            });
        }
    }

    pub fn batchCount(self: *const Render2D) usize {
        return self.batches.items.len;
    }

    pub fn queuedCount(self: *const Render2D) usize {
        return self.queued.items.len;
    }

    pub fn upload(self: *Render2D, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        if (!self.quad_uploaded) {
            try copy_pass.uploadBuffer(self.quad_vb, 0, std.mem.sliceAsBytes(&unit_quad_verts));
            try copy_pass.uploadBuffer(self.quad_ib, 0, std.mem.sliceAsBytes(&unit_quad_indices));
            self.quad_uploaded = true;
        }

        try self.prepareBatches();
        if (self.sorted_instances.items.len == 0) return;

        try self.ensureInstanceCapacity(device, @intCast(self.sorted_instances.items.len));
        try copy_pass.uploadBuffer(
            self.instance_vb,
            0,
            std.mem.sliceAsBytes(self.sorted_instances.items),
        );
    }

    pub fn render(self: *const Render2D, pass: *rhi.RenderPass, viewport_w: u32, viewport_h: u32) void {
        if (!self.pipeline.isValid() or self.batches.items.len == 0) return;

        pass.bindPipeline(self.pipeline);
        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });

        const uniforms: Uniform2D = .{
            .view_proj = self.camera.viewProj(@floatFromInt(viewport_w), @floatFromInt(viewport_h)),
        };
        pass.pushVertexUniform(0, std.mem.asBytes(&uniforms));

        const bindings = [_]rhi.BufferBinding{
            .{ .buffer = self.quad_vb, .offset = 0 },
            .{ .buffer = self.instance_vb, .offset = 0 },
        };
        pass.bindVertexBuffers(0, &bindings);
        pass.bindIndexBuffer(.{ .buffer = self.quad_ib, .offset = 0 }, .u16);

        for (self.batches.items) |batch| {
            pass.drawIndexed(6, batch.instance_count, 0, 0, batch.first_instance);
        }
    }
};

test "Render2D collapses 1,000 same-texture sprites into 1 instanced draw call" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r2d = try Render2D.init(std.testing.allocator, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    });
    defer r2d.deinit(&dev);

    r2d.beginFrame();
    for (0..1000) |i| {
        r2d.drawQuad(.{
            .pos = math.Vec2.init(@floatFromInt(i % 100), @floatFromInt(i / 100)),
            .size = math.Vec2.init(16, 16),
            .color = math.Color.green,
            .layer = 0,
        });
    }

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var cp = try dev.beginCopyPass(&cmd);
    try r2d.upload(&dev, &cp);
    cp.end();

    try std.testing.expectEqual(@as(usize, 1), r2d.batchCount());

    const atts = [_]rhi.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &atts });
    r2d.render(&rp, 800, 600);
    rp.end();
    try dev.submit(&cmd);

    const stats = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 1), stats.draw_calls);
    try std.testing.expectEqual(@as(u32, 1000), stats.instances);
    try std.testing.expectEqual(@as(u32, 2000), stats.triangles);
}
