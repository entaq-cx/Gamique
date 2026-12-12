//! Unified GPU-instanced 2D mega-batcher (100k+ sprites/frame).
//!
//! Sprites submitted via `drawQuad()` / `drawSprite()` are optionally frustum-culled,
//! interned into compact state IDs, sorted in O(N) via a zero-allocation 8-bit LSD radix
//! sort (skipping uniform byte lanes and pre-sorted runs), and merged into minimal
//! instanced GPU draw calls uploaded once per frame via `RenderGraph`'s CopyPass.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const Camera2D = @import("camera2d.zig").Camera2D;
const atlas_mod = @import("atlas.zig");
const lighting_mod = @import("lighting2d.zig");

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
    params: [4]f32, // rotation_rad, z_depth, mode_flags (has_tex + 2*upright), lit_factor
};

comptime {
    std.debug.assert(@sizeOf(SpriteInstance) == 64);
}

pub const Uniform2D = extern struct {
    view_proj: math.Mat4,
    /// `x = 1.0` when the active camera is Y-up (`world_ortho`, `pixel_perfect`, `hd2d`),
    /// `0.0` when Y-down (`screen_pixels`); `y/z/w` reserved.
    camera_params: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },

    pub fn fromCamera(camera: Camera2D, viewport_w: f32, viewport_h: f32) Uniform2D {
        return .{
            .view_proj = camera.viewProj(viewport_w, viewport_h),
            .camera_params = .{
                if (camera.isYUp()) 1.0 else 0.0,
                0.0,
                0.0,
                0.0,
            },
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Uniform2D) == 80);
}

pub const SamplerMode = enum(u1) {
    linear = 0,
    nearest = 1,
};

pub const BlendMode2D = enum(u1) {
    alpha = 0,
    additive = 1,
};

pub const QuadDesc = struct {
    pos: math.Vec2,
    size: math.Vec2,
    color: math.Color = math.Color.white,
    rotation: f32 = 0.0,
    layer: i16 = 0,
    sort_order: u16 = 0,
    z_depth: f32 = 0.0,
    texture: rhi.TextureHandle = .invalid,
    normal_texture: rhi.TextureHandle = .invalid,
    uv_rect: [4]f32 = .{ 0.0, 0.0, 1.0, 1.0 },
    sampler_mode: SamplerMode = .linear,
    blend_mode: BlendMode2D = .alpha,
    lit: bool = true,
    stand_upright: bool = false,
};

pub const SpriteDesc = struct {
    pos: math.Vec2,
    size: ?math.Vec2 = null,
    color: math.Color = math.Color.white,
    rotation: f32 = 0.0,
    layer: i16 = 0,
    sort_order: u16 = 0,
    z_depth: f32 = 0.0,
    normal_texture: rhi.TextureHandle = .invalid,
    sampler_mode: SamplerMode = .linear,
    blend_mode: BlendMode2D = .alpha,
    lit: bool = true,
    stand_upright: bool = false,
    flip_x: bool = false,
    flip_y: bool = false,
};

pub const BatchState = struct {
    texture: rhi.TextureHandle,
    normal_texture: rhi.TextureHandle,
    sampler_mode: SamplerMode,
    blend_mode: BlendMode2D,

    pub inline fn eql(a: BatchState, b: BatchState) bool {
        return a.texture.eql(b.texture) and
            a.normal_texture.eql(b.normal_texture) and
            a.sampler_mode == b.sampler_mode and
            a.blend_mode == b.blend_mode;
    }
};

const SortEntry = struct {
    key: u64,
    index: u32,
};

pub const DrawBatch = struct {
    texture: rhi.TextureHandle,
    normal_texture: rhi.TextureHandle,
    sampler_mode: SamplerMode,
    blend_mode: BlendMode2D,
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
    lighting: lighting_mod.Lighting2D = .{},
    cull_to_camera: bool = false,
    culled_count: u32 = 0,

    // Static unit quad geometry
    quad_vb: rhi.BufferHandle = .invalid,
    quad_ib: rhi.BufferHandle = .invalid,
    quad_uploaded: bool = false,

    // Default 1x1 fallback textures & samplers
    white_tex: rhi.TextureHandle = .invalid,
    flat_normal_tex: rhi.TextureHandle = .invalid,
    defaults_uploaded: bool = false,
    linear_sampler: rhi.SamplerHandle = .invalid,
    nearest_sampler: rhi.SamplerHandle = .invalid,

    // Dynamic per-frame instance buffer
    instance_vb: rhi.BufferHandle = .invalid,
    instance_capacity: u32 = 0,

    // Pipelines & shaders
    vs: rhi.ShaderHandle = .invalid,
    fs: rhi.ShaderHandle = .invalid,
    pipeline_alpha: rhi.PipelineHandle = .invalid,
    pipeline_additive: rhi.PipelineHandle = .invalid,
    target_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_depth_format: ?rhi.TextureFormat = null,
    target_sample_count: rhi.SampleCount = .x1,

    // Per-frame queues (retained capacity -> 0 steady-state allocations!)
    raw_instances: std.ArrayList(SpriteInstance) = .empty,
    sort_entries: std.ArrayList(SortEntry) = .empty,
    sort_scratch: std.ArrayList(SortEntry) = .empty,
    batch_states: std.ArrayList(BatchState) = .empty,
    state_map: std.AutoHashMapUnmanaged(u64, u16) = .{},
    sorted_instances: std.ArrayList(SpriteInstance) = .empty,
    batches: std.ArrayList(DrawBatch) = .empty,
    last_sort_key: u64 = 0,
    already_sorted: bool = true,
    active_cull_bounds: ?math.Rect = null,

    const unit_quad_verts = [_]QuadVertex{
        .{ .pos = .{ 0.0, 0.0 }, .uv = .{ 0.0, 0.0 } },
        .{ .pos = .{ 1.0, 0.0 }, .uv = .{ 1.0, 0.0 } },
        .{ .pos = .{ 1.0, 1.0 }, .uv = .{ 1.0, 1.0 } },
        .{ .pos = .{ 0.0, 1.0 }, .uv = .{ 0.0, 1.0 } },
    };

    const unit_quad_indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    pub const vertex_attributes = [_]rhi.VertexAttribute{
        // Per-vertex unit quad
        .{ .location = 0, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(QuadVertex, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(QuadVertex, "uv") },
        // Per-instance sprite payload
        .{ .location = 2, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "pos_size") },
        .{ .location = 3, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "uv_rect") },
        .{ .location = 4, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "color") },
        .{ .location = 5, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(SpriteInstance, "params") },
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?ShaderBundle) !Render2D {
        var self: Render2D = .{
            .gpa = gpa,
            .target_color_format = device.swapchainFormat(),
        };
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

        self.white_tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "render2d.default_white",
        });
        self.flat_normal_tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "render2d.default_flat_normal",
        });

        self.linear_sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "render2d.linear_clamp",
        });
        self.nearest_sampler = try device.createSampler(.{
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .mipmap_mode = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "render2d.nearest_clamp",
        });

        try self.ensureInstanceCapacity(device, 1024);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }

        return self;
    }

    pub fn configureTarget(
        self: *Render2D,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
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
            try self.rebuildPipelines(device);
        }
    }

    pub fn setShaders(self: *Render2D, device: *rhi.Device, bundle: ShaderBundle) !void {
        if (self.pipeline_alpha.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_alpha);
            self.pipeline_alpha = .invalid;
        }
        if (self.pipeline_additive.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_additive);
            self.pipeline_additive = .invalid;
        }
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = try device.createShader(bundle.vertex);
        self.fs = try device.createShader(bundle.fragment);
        try self.rebuildPipelines(device);
    }

    fn rebuildPipelines(self: *Render2D, device: *rhi.Device) !void {
        if (self.pipeline_alpha.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_alpha);
            self.pipeline_alpha = .invalid;
        }
        if (self.pipeline_additive.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_additive);
            self.pipeline_additive = .invalid;
        }

        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(QuadVertex), .input_rate = .vertex },
            .{ .slot = 1, .stride = @sizeOf(SpriteInstance), .input_rate = .instance },
        };

        self.pipeline_alpha = try device.createGraphicsPipeline(.{
            .vertex_shader = self.vs,
            .fragment_shader = self.fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .none,
            .sample_count = self.target_sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = self.target_color_format,
            .depth_format = self.target_depth_format,
            .blend_mode = .alpha_blend,
            .label = "render2d.sprite_alpha",
        });

        self.pipeline_additive = try device.createGraphicsPipeline(.{
            .vertex_shader = self.vs,
            .fragment_shader = self.fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .none,
            .sample_count = self.target_sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = self.target_color_format,
            .depth_format = self.target_depth_format,
            .blend_mode = .additive,
            .label = "render2d.sprite_additive",
        });
    }

    pub fn deinit(self: *Render2D, device: *rhi.Device) void {
        if (self.pipeline_alpha.isValid()) device.destroyGraphicsPipeline(self.pipeline_alpha);
        if (self.pipeline_additive.isValid()) device.destroyGraphicsPipeline(self.pipeline_additive);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);
        if (self.linear_sampler.isValid()) device.destroySampler(self.linear_sampler);
        if (self.nearest_sampler.isValid()) device.destroySampler(self.nearest_sampler);
        if (self.flat_normal_tex.isValid()) device.destroyTexture(self.flat_normal_tex);
        if (self.white_tex.isValid()) device.destroyTexture(self.white_tex);
        if (self.instance_vb.isValid()) device.destroyBuffer(self.instance_vb);
        if (self.quad_ib.isValid()) device.destroyBuffer(self.quad_ib);
        if (self.quad_vb.isValid()) device.destroyBuffer(self.quad_vb);

        self.lighting.deinit(self.gpa);
        self.raw_instances.deinit(self.gpa);
        self.sort_entries.deinit(self.gpa);
        self.sort_scratch.deinit(self.gpa);
        self.batch_states.deinit(self.gpa);
        self.state_map.deinit(self.gpa);
        self.sorted_instances.deinit(self.gpa);
        self.batches.deinit(self.gpa);
    }

    /// Pre-allocates CPU and GPU capacity for high-throughput sprite counts (e.g. 100k+).
    pub fn reserveSprites(self: *Render2D, device: *rhi.Device, capacity: u32) !void {
        try self.ensureInstanceCapacity(device, capacity);
        try self.raw_instances.ensureTotalCapacity(self.gpa, capacity);
        try self.sort_entries.ensureTotalCapacity(self.gpa, capacity);
        try self.sort_scratch.ensureTotalCapacity(self.gpa, capacity);
        try self.sorted_instances.ensureTotalCapacity(self.gpa, capacity);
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
        self.lighting.beginFrame();
        self.raw_instances.clearRetainingCapacity();
        self.sort_entries.clearRetainingCapacity();
        self.sort_scratch.clearRetainingCapacity();
        self.batch_states.clearRetainingCapacity();
        self.state_map.clearRetainingCapacity();
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.last_sort_key = 0;
        self.already_sorted = true;
        self.culled_count = 0;
        self.active_cull_bounds = null;
    }

    /// Sets camera-derived world cull bounds for `cull_to_camera = true` submissions.
    pub fn setCullViewport(self: *Render2D, viewport_w: u32, viewport_h: u32) void {
        self.active_cull_bounds = self.camera.visibleBounds(
            @floatFromInt(@max(viewport_w, 1)),
            @floatFromInt(@max(viewport_h, 1)),
        );
    }

    fn internBatchState(self: *Render2D, state: BatchState) u16 {
        const items = self.batch_states.items;
        if (items.len <= 16) {
            for (items, 0..) |s, idx| {
                if (s.eql(state)) return @intCast(idx);
            }
        } else {
            const hash_key = hashBatchState(state);
            if (self.state_map.get(hash_key)) |idx| {
                if (items[idx].eql(state)) return idx;
            }
            for (items, 0..) |s, idx| {
                if (s.eql(state)) return @intCast(idx);
            }
        }

        const new_idx: u16 = @intCast(@min(items.len, std.math.maxInt(u16)));
        self.batch_states.append(self.gpa, state) catch return 0;
        if (self.batch_states.items.len > 16) {
            self.state_map.put(self.gpa, hashBatchState(state), new_idx) catch {};
        }
        return new_idx;
    }

    fn hashBatchState(s: BatchState) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&s.texture.index));
        h.update(std.mem.asBytes(&s.normal_texture.index));
        const mode_byte: u8 = (@as(u8, @intFromEnum(s.sampler_mode)) << 1) | @intFromEnum(s.blend_mode);
        h.update(&.{mode_byte});
        return h.final();
    }

    pub fn drawQuad(self: *Render2D, desc: QuadDesc) void {
        if (self.cull_to_camera) {
            if (self.active_cull_bounds) |cb| {
                const max_dim = @max(@abs(desc.size.x), @abs(desc.size.y));
                const pad = if (desc.rotation != 0.0) max_dim * 0.42 else 0.0;
                const quad_rect: math.Rect = .{
                    .x = desc.pos.x - pad,
                    .y = desc.pos.y - pad,
                    .w = desc.size.x + pad * 2.0,
                    .h = desc.size.y + pad * 2.0,
                };
                if (!cb.intersects(quad_rect)) {
                    self.culled_count += 1;
                    return;
                }
            }
        }

        const tex = if (desc.texture.isValid()) desc.texture else self.white_tex;
        const norm_tex = if (desc.normal_texture.isValid()) desc.normal_texture else self.flat_normal_tex;
        const state_id = self.internBatchState(.{
            .texture = tex,
            .normal_texture = norm_tex,
            .sampler_mode = desc.sampler_mode,
            .blend_mode = desc.blend_mode,
        });

        // Sort key layout: [blend_mode:1][layer:15_or_16? Wait: keep layer:16 | sort_order:16 | state_id:16 | blend:1 | pad:15]
        // Actually pack: [layer_biased:16][sort_order:16][blend_mode:1][state_id:15][pad:16]
        const layer_u16: u16 = @bitCast(desc.layer +% std.math.minInt(i16));
        const blend_u64: u64 = @intFromEnum(desc.blend_mode);
        const sort_key: u64 =
            (@as(u64, layer_u16) << 48) |
            (@as(u64, desc.sort_order) << 32) |
            (blend_u64 << 31) |
            (@as(u64, state_id & 0x7FFF) << 16);

        const idx: u32 = @intCast(self.raw_instances.items.len);
        if (idx > 0 and sort_key < self.last_sort_key) {
            self.already_sorted = false;
        }
        self.last_sort_key = sort_key;

        const has_tex_f: f32 = if (desc.texture.isValid()) 1.0 else 0.0;
        const upright_f: f32 = if (desc.stand_upright) 2.0 else 0.0;

        self.raw_instances.append(self.gpa, .{
            .pos_size = .{ desc.pos.x, desc.pos.y, desc.size.x, desc.size.y },
            .uv_rect = desc.uv_rect,
            .color = desc.color,
            .params = .{
                desc.rotation,
                desc.z_depth,
                has_tex_f + upright_f,
                if (desc.lit) 1.0 else 0.0,
            },
        }) catch return;

        self.sort_entries.append(self.gpa, .{
            .key = sort_key,
            .index = idx,
        }) catch {
            _ = self.raw_instances.pop();
        };
    }

    pub fn drawSprite(
        self: *Render2D,
        atlas: *const atlas_mod.TextureAtlas,
        region_id: atlas_mod.RegionId,
        desc: SpriteDesc,
    ) void {
        const reg = atlas.getRegion(region_id) orelse return;
        var uv = reg.uv;
        if (desc.flip_x) uv = uv.flipX();
        if (desc.flip_y) uv = uv.flipY();

        const sz = desc.size orelse math.Vec2.init(
            @floatFromInt(reg.pixel_rect.w),
            @floatFromInt(reg.pixel_rect.h),
        );

        self.drawQuad(.{
            .pos = desc.pos,
            .size = sz,
            .color = desc.color,
            .rotation = desc.rotation,
            .layer = desc.layer,
            .sort_order = desc.sort_order,
            .z_depth = desc.z_depth,
            .texture = atlas.textureHandle(),
            .normal_texture = desc.normal_texture,
            .uv_rect = uv.toArray(),
            .sampler_mode = desc.sampler_mode,
            .blend_mode = desc.blend_mode,
            .lit = desc.lit,
            .stand_upright = desc.stand_upright,
        });
    }

    fn radixSortEntries(self: *Render2D) !void {
        const n = self.sort_entries.items.len;
        if (n <= 1 or self.already_sorted) return;

        try self.sort_scratch.resize(self.gpa, n);

        // Single pass histogram over all 8 byte lanes
        var counts: [8][256]u32 = @splat(@splat(0));
        for (self.sort_entries.items) |e| {
            inline for (0..8) |lane| {
                const b: u8 = @truncate(e.key >> @intCast(lane * 8));
                counts[lane][b] += 1;
            }
        }

        var src = self.sort_entries.items;
        var dst = self.sort_scratch.items;
        var swapped = false;

        inline for (0..8) |lane| {
            // Skip lanes where all entries share the exact same byte (count == n)
            var active_buckets: u32 = 0;
            for (counts[lane]) |c| {
                if (c != 0) {
                    active_buckets += 1;
                    if (active_buckets > 1) break;
                }
            }

            if (active_buckets > 1) {
                var offsets: [256]u32 = undefined;
                var sum: u32 = 0;
                for (0..256) |b| {
                    offsets[b] = sum;
                    sum += counts[lane][b];
                }

                for (src) |e| {
                    const b: u8 = @truncate(e.key >> @intCast(lane * 8));
                    const pos = offsets[b];
                    offsets[b] = pos + 1;
                    dst[pos] = e;
                }

                const tmp = src;
                src = dst;
                dst = tmp;
                swapped = !swapped;
            }
        }

        if (swapped) {
            @memcpy(self.sort_entries.items, src);
        }
    }

    /// Sorts queued quads by `(layer, sort_order, blend_mode, state)` in O(N) and
    /// collapses adjacent compatible sprites into minimal GPU instanced draw batches.
    pub fn prepareBatches(self: *Render2D) !void {
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();

        const n = self.raw_instances.items.len;
        if (n == 0) return;

        try self.radixSortEntries();
        try self.sorted_instances.ensureTotalCapacity(self.gpa, n);

        const first_state_id: usize = @intCast((self.sort_entries.items[0].key >> 16) & 0x7FFF);
        var cur_state = self.batch_states.items[first_state_id];
        var batch_start: u32 = 0;
        var batch_count: u32 = 0;

        for (self.sort_entries.items) |entry| {
            const sid: usize = @intCast((entry.key >> 16) & 0x7FFF);
            const st = self.batch_states.items[sid];
            if (!st.eql(cur_state)) {
                try self.batches.append(self.gpa, .{
                    .texture = cur_state.texture,
                    .normal_texture = cur_state.normal_texture,
                    .sampler_mode = cur_state.sampler_mode,
                    .blend_mode = cur_state.blend_mode,
                    .first_instance = batch_start,
                    .instance_count = batch_count,
                });
                cur_state = st;
                batch_start += batch_count;
                batch_count = 0;
            }
            self.sorted_instances.appendAssumeCapacity(self.raw_instances.items[entry.index]);
            batch_count += 1;
        }

        if (batch_count > 0) {
            try self.batches.append(self.gpa, .{
                .texture = cur_state.texture,
                .normal_texture = cur_state.normal_texture,
                .sampler_mode = cur_state.sampler_mode,
                .blend_mode = cur_state.blend_mode,
                .first_instance = batch_start,
                .instance_count = batch_count,
            });
        }
    }

    pub fn batchCount(self: *const Render2D) usize {
        return self.batches.items.len;
    }

    pub fn queuedCount(self: *const Render2D) usize {
        return self.raw_instances.items.len;
    }

    pub fn upload(self: *Render2D, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        if (!self.quad_uploaded) {
            try copy_pass.uploadBuffer(self.quad_vb, 0, std.mem.sliceAsBytes(&unit_quad_verts));
            try copy_pass.uploadBuffer(self.quad_ib, 0, std.mem.sliceAsBytes(&unit_quad_indices));
            self.quad_uploaded = true;
        }
        if (!self.defaults_uploaded) {
            const white_px = [_]u8{ 255, 255, 255, 255 };
            const flat_norm_px = [_]u8{ 128, 128, 255, 255 };
            try copy_pass.uploadTexture(self.white_tex, .{ .width = 1, .height = 1 }, &white_px);
            try copy_pass.uploadTexture(self.flat_normal_tex, .{ .width = 1, .height = 1 }, &flat_norm_px);
            self.defaults_uploaded = true;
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
        if (!self.pipeline_alpha.isValid() or self.batches.items.len == 0) return;

        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });

        const fw: f32 = @floatFromInt(viewport_w);
        const fh: f32 = @floatFromInt(viewport_h);

        const uniforms = Uniform2D.fromCamera(self.camera, fw, fh);
        pass.pushVertexUniform(0, std.mem.asBytes(&uniforms));

        const view_bounds = if (self.lighting.enabled) self.camera.visibleBounds(fw, fh) else null;
        const light_uniform = self.lighting.buildUniform(view_bounds);
        pass.pushFragmentUniform(0, std.mem.asBytes(&light_uniform));

        const bindings = [_]rhi.BufferBinding{
            .{ .buffer = self.quad_vb, .offset = 0 },
            .{ .buffer = self.instance_vb, .offset = 0 },
        };
        pass.bindVertexBuffers(0, &bindings);
        pass.bindIndexBuffer(.{ .buffer = self.quad_ib, .offset = 0 }, .u16);

        var active_blend: ?BlendMode2D = null;
        for (self.batches.items) |batch| {
            if (active_blend == null or active_blend.? != batch.blend_mode) {
                const pipe = switch (batch.blend_mode) {
                    .alpha => self.pipeline_alpha,
                    .additive => self.pipeline_additive,
                };
                pass.bindPipeline(pipe);
                active_blend = batch.blend_mode;
            }

            const smp = switch (batch.sampler_mode) {
                .linear => self.linear_sampler,
                .nearest => self.nearest_sampler,
            };
            const sampler_bindings = [_]rhi.TextureSamplerBinding{
                .{ .texture = batch.texture, .sampler = smp },
                .{ .texture = batch.normal_texture, .sampler = smp },
            };
            pass.bindFragmentSamplers(0, &sampler_bindings);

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

test "Render2D mega-batches 100,000 interleaved sprites across layers and textures in O(N)" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r2d = try Render2D.init(std.testing.allocator, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    });
    defer r2d.deinit(&dev);

    const tex_a = try dev.createTexture(.{ .width = 32, .height = 32, .format = .rgba8_unorm, .usage = .{ .sampler = true } });
    defer dev.destroyTexture(tex_a);
    const tex_b = try dev.createTexture(.{ .width = 32, .height = 32, .format = .rgba8_unorm, .usage = .{ .sampler = true } });
    defer dev.destroyTexture(tex_b);

    try r2d.reserveSprites(&dev, 100_000);
    r2d.beginFrame();

    const textures = [_]rhi.TextureHandle{ tex_a, tex_b };
    for (0..100_000) |i| {
        const layer: i16 = @intCast((i * 7) % 4);
        const tex = textures[(i / 4) % 2];
        r2d.drawQuad(.{
            .pos = math.Vec2.init(@floatFromInt(i % 500), @floatFromInt(i / 500)),
            .size = math.Vec2.init(8, 8),
            .layer = layer,
            .texture = tex,
        });
    }

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var cp = try dev.beginCopyPass(&cmd);
    try r2d.upload(&dev, &cp);
    cp.end();

    // 4 layers * 2 textures = 8 merged instanced draw calls for 100,000 interleaved sprites
    try std.testing.expectEqual(@as(usize, 8), r2d.batchCount());

    const atts = [_]rhi.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &atts });
    r2d.render(&rp, 1280, 720);
    rp.end();
    try dev.submit(&cmd);

    const stats = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 8), stats.draw_calls);
    try std.testing.expectEqual(@as(u32, 100_000), stats.instances);
    try std.testing.expectEqual(@as(u32, 200_000), stats.triangles);
}

test "Uniform2D and sprite2d vertex mapping place uv v0 at visual top across all camera modes" {
    const platform = @import("gamique_platform");
    const tilemap_mod = @import("tilemap.zig");

    const evalSpriteVertex = struct {
        fn eval(inst: SpriteInstance, vtx: QuadVertex, u: Uniform2D) struct { world_pos: math.Vec3, ndc_y: f32, uv: math.Vec2 } {
            const mode_flags = inst.params[2];
            const is_upright = mode_flags >= 1.5;
            const s = @sin(inst.params[0]);
            const c = @cos(inst.params[0]);

            const world_pos: math.Vec3 = if (is_upright) blk: {
                const local_x = (vtx.pos[0] - 0.5) * inst.pos_size[2];
                const wx = inst.pos_size[0] + inst.pos_size[2] * 0.5 + local_x * c;
                const wy = inst.pos_size[1] + local_x * s;
                const wz = inst.params[1] + (1.0 - vtx.pos[1]) * inst.pos_size[3];
                break :blk math.Vec3.init(wx, wy, wz);
            } else blk: {
                const cx = (vtx.pos[0] - 0.5) * inst.pos_size[2];
                const cy = (vtx.pos[1] - 0.5) * inst.pos_size[3];
                const rx = cx * c - cy * s;
                const ry = cx * s + cy * c;
                const wx = inst.pos_size[0] + inst.pos_size[2] * 0.5 + rx;
                const wy = inst.pos_size[1] + inst.pos_size[3] * 0.5 + ry;
                break :blk math.Vec3.init(wx, wy, inst.params[1]);
            };

            const y_up = u.camera_params[0] > 0.5;
            const corner_u = vtx.uv[0];
            const corner_v = if (y_up and !is_upright) 1.0 - vtx.uv[1] else vtx.uv[1];

            const clip = u.view_proj.mulVec4(math.Vec4.init(world_pos.x, world_pos.y, world_pos.z, 1.0));
            return .{
                .world_pos = world_pos,
                .ndc_y = clip.y / clip.w,
                .uv = .{
                    .x = inst.uv_rect[0] + (inst.uv_rect[2] - inst.uv_rect[0]) * corner_u,
                    .y = inst.uv_rect[1] + (inst.uv_rect[3] - inst.uv_rect[1]) * corner_v,
                },
            };
        }
    }.eval;

    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var atlas = try atlas_mod.TextureAtlas.init(std.testing.allocator, &dev, .{ .width = 64, .height = 64, .padding = 1 });
    defer atlas.deinit(&dev);
    const sprite_id = (try atlas.addSolidRegion("hero", 16, 16, math.Color.white)).?;
    const reg = atlas.getRegion(sprite_id).?;
    try std.testing.expect(reg.uv.v0 < reg.uv.v1);

    var r2d = try Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    // 1. Flat sprites across all 4 camera modes must map visual top -> v0 and visual bottom -> v1
    const cameras = [_]Camera2D{
        .{ .mode = .screen_pixels },
        .{ .mode = .world_ortho, .zoom = 1.4 },
        .{ .mode = .pixel_perfect, .virtual_width = 480.0, .virtual_height = 270.0 },
        .{ .mode = .hd2d, .hd2d_pitch_degrees = 32.0, .hd2d_distance = 420.0 },
    };

    r2d.beginFrame();
    r2d.drawSprite(&atlas, sprite_id, .{
        .pos = math.Vec2.init(20.0, 20.0),
        .size = math.Vec2.init(32.0, 32.0),
    });
    r2d.drawSprite(&atlas, sprite_id, .{
        .pos = math.Vec2.init(20.0, 20.0),
        .size = math.Vec2.init(32.0, 32.0),
        .flip_y = true,
    });
    const flat_inst = r2d.raw_instances.items[0];
    const flipped_inst = r2d.raw_instances.items[1];

    for (cameras) |cam| {
        const u = Uniform2D.fromCamera(cam, 1280.0, 720.0);
        try std.testing.expectEqual(@as(f32, if (cam.isYUp()) 1.0 else 0.0), u.camera_params[0]);

        const a = evalSpriteVertex(flat_inst, Render2D.unit_quad_verts[0], u);
        const b = evalSpriteVertex(flat_inst, Render2D.unit_quad_verts[3], u);
        const top = if (a.ndc_y > b.ndc_y) a else b;
        const bot = if (a.ndc_y > b.ndc_y) b else a;
        try std.testing.expect(top.ndc_y > bot.ndc_y);
        try std.testing.expectApproxEqAbs(reg.uv.v0, top.uv.y, 1e-6);
        try std.testing.expectApproxEqAbs(reg.uv.v1, bot.uv.y, 1e-6);

        // flip_y must invert visual top and visual bottom consistently in every camera mode
        const fa = evalSpriteVertex(flipped_inst, Render2D.unit_quad_verts[0], u);
        const fb = evalSpriteVertex(flipped_inst, Render2D.unit_quad_verts[3], u);
        const ftop = if (fa.ndc_y > fb.ndc_y) fa else fb;
        const fbot = if (fa.ndc_y > fb.ndc_y) fb else fa;
        try std.testing.expectApproxEqAbs(reg.uv.v1, ftop.uv.y, 1e-6);
        try std.testing.expectApproxEqAbs(reg.uv.v0, fbot.uv.y, 1e-6);
    }

    // 2. Upright HD-2D sprites must stay right-side-up (top at z_depth + h -> v0, feet at z_depth -> v1)
    r2d.beginFrame();
    r2d.drawSprite(&atlas, sprite_id, .{
        .pos = math.Vec2.init(0.0, 0.0),
        .size = math.Vec2.init(36.0, 36.0),
        .stand_upright = true,
    });
    const upright_inst = r2d.raw_instances.items[0];
    const hd2d_u = Uniform2D.fromCamera(.{ .mode = .hd2d, .hd2d_pitch_degrees = 32.0, .hd2d_distance = 420.0 }, 1280.0, 720.0);
    const u_top = evalSpriteVertex(upright_inst, Render2D.unit_quad_verts[0], hd2d_u);
    const u_bot = evalSpriteVertex(upright_inst, Render2D.unit_quad_verts[3], hd2d_u);
    try std.testing.expect(u_top.ndc_y > u_bot.ndc_y);
    try std.testing.expectApproxEqAbs(@as(f32, 36.0), u_top.world_pos.z, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), u_bot.world_pos.z, 1e-5);
    try std.testing.expectApproxEqAbs(reg.uv.v0, u_top.uv.y, 1e-6);
    try std.testing.expectApproxEqAbs(reg.uv.v1, u_bot.uv.y, 1e-6);

    // 3. Tilemap tiles submitted in Y-up modes must render right-side-up and honor TileFlags.flip_y
    var map = try tilemap_mod.Tilemap.init(std.testing.allocator, .{
        .width_tiles = 4,
        .height_tiles = 4,
        .tile_size = 32.0,
    });
    defer map.deinit();
    map.setTile(0, 0, .{ .region_id = sprite_id });
    map.setTile(1, 0, .{ .region_id = sprite_id, .flags = .{ .flip_y = true } });

    r2d.beginFrame();
    _ = map.submitVisible(&r2d, &atlas, math.Rect.init(-10.0, -10.0, 128.0, 128.0));
    try std.testing.expectEqual(@as(usize, 2), r2d.raw_instances.items.len);

    const ortho_u = Uniform2D.fromCamera(.{ .mode = .world_ortho, .position = math.Vec2.init(32.0, 16.0) }, 1280.0, 720.0);
    const tile0_top = evalSpriteVertex(r2d.raw_instances.items[0], Render2D.unit_quad_verts[3], ortho_u);
    const tile0_bot = evalSpriteVertex(r2d.raw_instances.items[0], Render2D.unit_quad_verts[0], ortho_u);
    try std.testing.expect(tile0_top.ndc_y > tile0_bot.ndc_y);
    try std.testing.expectApproxEqAbs(reg.uv.v0, tile0_top.uv.y, 1e-6);
    try std.testing.expectApproxEqAbs(reg.uv.v1, tile0_bot.uv.y, 1e-6);

    const tile1_top = evalSpriteVertex(r2d.raw_instances.items[1], Render2D.unit_quad_verts[3], ortho_u);
    const tile1_bot = evalSpriteVertex(r2d.raw_instances.items[1], Render2D.unit_quad_verts[0], ortho_u);
    try std.testing.expectApproxEqAbs(reg.uv.v1, tile1_top.uv.y, 1e-6);
    try std.testing.expectApproxEqAbs(reg.uv.v0, tile1_bot.uv.y, 1e-6);

    // 4. +90 deg CCW rotation in Y-up space moves image top-left (u0, v0) to bottom-left (-h/2, -w/2)
    r2d.beginFrame();
    r2d.drawSprite(&atlas, sprite_id, .{
        .pos = math.Vec2.init(-10.0, -20.0),
        .size = math.Vec2.init(20.0, 40.0),
        .rotation = std.math.pi * 0.5,
    });
    const rot_inst = r2d.raw_instances.items[0];
    const world_u = Uniform2D.fromCamera(.{ .mode = .world_ortho }, 1280.0, 720.0);
    const rot_tl = evalSpriteVertex(rot_inst, Render2D.unit_quad_verts[3], world_u); // originally top-left -> uv (u0, v0)
    try std.testing.expectApproxEqAbs(reg.uv.u0, rot_tl.uv.x, 1e-6);
    try std.testing.expectApproxEqAbs(reg.uv.v0, rot_tl.uv.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -20.0), rot_tl.world_pos.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -10.0), rot_tl.world_pos.y, 1e-4);
}
