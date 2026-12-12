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

const BatchStateContext = struct {
    pub fn hash(_: BatchStateContext, s: BatchState) u64 {
        var h = std.hash.Wyhash.init(0);
        const key_words = [_]u64{ s.texture.toU64(), s.normal_texture.toU64() };
        h.update(std.mem.sliceAsBytes(&key_words));
        const mode_byte: u8 = (@as(u8, @backingInt(s.sampler_mode)) << 1) | @backingInt(s.blend_mode);
        h.update(&.{mode_byte});
        return h.final();
    }

    pub fn eql(_: BatchStateContext, a: BatchState, b: BatchState) bool {
        return a.eql(b);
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
    state_map: std.HashMapUnmanaged(BatchState, u32, BatchStateContext, std.hash_map.default_max_load_percentage) = .{},
    state_map_complete: bool = false,
    sorted_instances: std.ArrayList(SpriteInstance) = .empty,
    batches: std.ArrayList(DrawBatch) = .empty,
    last_sort_key: u64 = 0,
    already_sorted: bool = true,
    cull_viewport_w: u32 = 0,
    cull_viewport_h: u32 = 0,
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
        if (self.vs.isValid() and self.fs.isValid()) {
            const new_pipes = try buildPipelines(device, self.vs, self.fs, color_format, depth_format, sample_count);
            if (self.pipeline_alpha.isValid()) device.destroyGraphicsPipeline(self.pipeline_alpha);
            if (self.pipeline_additive.isValid()) device.destroyGraphicsPipeline(self.pipeline_additive);
            self.pipeline_alpha = new_pipes.alpha;
            self.pipeline_additive = new_pipes.additive;
        }
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
    }

    pub fn setShaders(self: *Render2D, device: *rhi.Device, bundle: ShaderBundle) !void {
        const new_vs = try device.createShader(bundle.vertex);
        errdefer device.destroyShader(new_vs);

        const new_fs = try device.createShader(bundle.fragment);
        errdefer device.destroyShader(new_fs);

        const new_pipes = try buildPipelines(
            device,
            new_vs,
            new_fs,
            self.target_color_format,
            self.target_depth_format,
            self.target_sample_count,
        );

        if (self.pipeline_alpha.isValid()) device.destroyGraphicsPipeline(self.pipeline_alpha);
        if (self.pipeline_additive.isValid()) device.destroyGraphicsPipeline(self.pipeline_additive);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = new_vs;
        self.fs = new_fs;
        self.pipeline_alpha = new_pipes.alpha;
        self.pipeline_additive = new_pipes.additive;
    }

    const PipelinePair = struct {
        alpha: rhi.PipelineHandle,
        additive: rhi.PipelineHandle,
    };

    fn buildPipelines(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !PipelinePair {
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(QuadVertex), .input_rate = .vertex },
            .{ .slot = 1, .stride = @sizeOf(SpriteInstance), .input_rate = .instance },
        };

        const alpha = try device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .none,
            .sample_count = sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .alpha_blend,
            .label = "render2d.sprite_alpha",
        });
        errdefer device.destroyGraphicsPipeline(alpha);

        const additive = try device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .none,
            .sample_count = sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .additive,
            .label = "render2d.sprite_additive",
        });

        return .{ .alpha = alpha, .additive = additive };
    }

    pub fn deinit(self: *Render2D, device: *rhi.Device) void {
        if (self.pipeline_alpha.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_alpha);
            self.pipeline_alpha = .invalid;
        }
        if (self.pipeline_additive.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline_additive);
            self.pipeline_additive = .invalid;
        }
        if (self.vs.isValid()) {
            device.destroyShader(self.vs);
            self.vs = .invalid;
        }
        if (self.fs.isValid()) {
            device.destroyShader(self.fs);
            self.fs = .invalid;
        }
        if (self.linear_sampler.isValid()) {
            device.destroySampler(self.linear_sampler);
            self.linear_sampler = .invalid;
        }
        if (self.nearest_sampler.isValid()) {
            device.destroySampler(self.nearest_sampler);
            self.nearest_sampler = .invalid;
        }
        if (self.flat_normal_tex.isValid()) {
            device.destroyTexture(self.flat_normal_tex);
            self.flat_normal_tex = .invalid;
        }
        if (self.white_tex.isValid()) {
            device.destroyTexture(self.white_tex);
            self.white_tex = .invalid;
        }
        if (self.instance_vb.isValid()) {
            device.destroyBuffer(self.instance_vb);
            self.instance_vb = .invalid;
            self.instance_capacity = 0;
        }
        if (self.quad_ib.isValid()) {
            device.destroyBuffer(self.quad_ib);
            self.quad_ib = .invalid;
        }
        if (self.quad_vb.isValid()) {
            device.destroyBuffer(self.quad_vb);
            self.quad_vb = .invalid;
        }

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
        const doubled = std.math.mul(u32, self.instance_capacity, 2) catch needed;
        const new_cap = @max(needed, @max(doubled, 1024));
        const byte_size = std.math.mul(u32, new_cap, @sizeOf(SpriteInstance)) catch return rhi.Error.ResourceCreationFailed;
        const new_vb = try device.createBuffer(.{
            .size = byte_size,
            .usage = .{ .vertex = true },
            .label = "render2d.instance_vb",
        });
        if (self.instance_vb.isValid()) device.destroyBuffer(self.instance_vb);
        self.instance_vb = new_vb;
        self.instance_capacity = new_cap;
    }

    pub fn beginFrame(self: *Render2D) void {
        self.lighting.beginFrame();
        self.raw_instances.clearRetainingCapacity();
        self.sort_entries.clearRetainingCapacity();
        self.sort_scratch.clearRetainingCapacity();
        self.batch_states.clearRetainingCapacity();
        self.state_map.clearRetainingCapacity();
        self.state_map_complete = false;
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.last_sort_key = 0;
        self.already_sorted = true;
        self.culled_count = 0;
        self.cull_viewport_w = 0;
        self.cull_viewport_h = 0;
        self.active_cull_bounds = null;
    }

    /// Sets the viewport dimensions used to compute camera-derived world cull bounds
    /// during `prepareBatches()` / `upload()` when `cull_to_camera = true`.
    pub fn setCullViewport(self: *Render2D, viewport_w: u32, viewport_h: u32) void {
        const w = @max(viewport_w, 1);
        const h = @max(viewport_h, 1);
        self.cull_viewport_w = w;
        self.cull_viewport_h = h;
        self.active_cull_bounds = self.camera.visibleBounds(
            @floatFromInt(w),
            @floatFromInt(h),
        );
    }

    const max_state_id: usize = 0x7FFF_FFFF;

    fn internBatchState(self: *Render2D, state: BatchState) ?u32 {
        const items = self.batch_states.items;
        if (items.len <= 16) {
            for (items, 0..) |s, idx| {
                if (s.eql(state)) return @intCast(idx);
            }
        } else if (self.state_map_complete) {
            if (self.state_map.get(state)) |idx| {
                return idx;
            }
        } else {
            if (self.state_map.get(state)) |idx| {
                return idx;
            }
            for (items, 0..) |s, idx| {
                if (s.eql(state)) return @intCast(idx);
            }
        }

        if (items.len > max_state_id) return null;
        const new_idx: u32 = @intCast(items.len);
        self.batch_states.append(self.gpa, state) catch return null;

        if (self.batch_states.items.len > 16) {
            if (!self.state_map_complete) {
                self.backfillStateMap();
            } else {
                self.state_map.put(self.gpa, state, new_idx) catch {
                    self.state_map_complete = false;
                };
            }
        }
        return new_idx;
    }

    fn backfillStateMap(self: *Render2D) void {
        const all = self.batch_states.items;
        self.state_map.clearRetainingCapacity();
        self.state_map.ensureTotalCapacity(self.gpa, @intCast(all.len)) catch {
            self.state_map_complete = false;
            return;
        };
        for (all, 0..) |st, idx| {
            self.state_map.putAssumeCapacity(st, @intCast(idx));
        }
        self.state_map_complete = true;
    }

    /// Computes the exact world-space 3D AABB of a sprite instance matching `sprite2d.vert.hlsl`
    /// for flat quads (with arbitrary rotation and signed size) and upright HD-2D sprites (+Z height).
    fn instanceWorldAabb(inst: SpriteInstance) math.Aabb {
        const x = inst.pos_size[0];
        const y = inst.pos_size[1];
        const w = inst.pos_size[2];
        const h = inst.pos_size[3];
        const rotation = inst.params[0];
        const z_depth = inst.params[1];
        const is_upright = inst.params[2] >= 1.5;

        if (is_upright) {
            const half_w = @abs(w) * 0.5;
            const cx = x + w * 0.5;
            const ex = if (rotation != 0.0) half_w * @abs(@cos(rotation)) else half_w;
            const ey = if (rotation != 0.0) half_w * @abs(@sin(rotation)) else 0.0;
            const min_z = @min(z_depth, z_depth + h);
            const max_z = @max(z_depth, z_depth + h);
            return .{
                .min = math.Vec3.init(cx - ex, y - ey, min_z),
                .max = math.Vec3.init(cx + ex, y + ey, max_z),
            };
        }

        const half_w = @abs(w) * 0.5;
        const half_h = @abs(h) * 0.5;
        const cx = x + w * 0.5;
        const cy = y + h * 0.5;
        if (rotation != 0.0) {
            const c = @abs(@cos(rotation));
            const s = @abs(@sin(rotation));
            const ex = half_w * c + half_h * s;
            const ey = half_w * s + half_h * c;
            return .{
                .min = math.Vec3.init(cx - ex, cy - ey, z_depth),
                .max = math.Vec3.init(cx + ex, cy + ey, z_depth),
            };
        }
        return .{
            .min = math.Vec3.init(cx - half_w, cy - half_h, z_depth),
            .max = math.Vec3.init(cx + half_w, cy + half_h, z_depth),
        };
    }

    fn aabbIntersectsRectXY(box: math.Aabb, cb: math.Rect) bool {
        const cb_min_x = @min(cb.x, cb.x + cb.w);
        const cb_max_x = @max(cb.x, cb.x + cb.w);
        const cb_min_y = @min(cb.y, cb.y + cb.h);
        const cb_max_y = @max(cb.y, cb.y + cb.h);
        return box.min.x <= cb_max_x and box.max.x >= cb_min_x and
            box.min.y <= cb_max_y and box.max.y >= cb_min_y;
    }

    pub fn drawQuad(self: *Render2D, desc: QuadDesc) void {
        const tex = if (desc.texture.isValid()) desc.texture else self.white_tex;
        const norm_tex = if (desc.normal_texture.isValid()) desc.normal_texture else self.flat_normal_tex;
        const state_id = self.internBatchState(.{
            .texture = tex,
            .normal_texture = norm_tex,
            .sampler_mode = desc.sampler_mode,
            .blend_mode = desc.blend_mode,
        }) orelse return;

        // Sort key layout: [layer_biased:16][sort_order:16][blend_mode:1][state_id:31]
        const layer_u16: u16 = @bitCast(desc.layer +% std.math.minInt(i16));
        const blend_u64: u64 = @backingInt(desc.blend_mode);
        const sort_key: u64 =
            (@as(u64, layer_u16) << 48) |
            (@as(u64, desc.sort_order) << 32) |
            (blend_u64 << 31) |
            @as(u64, state_id);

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

    /// Sorts queued quads by `(layer, sort_order, blend_mode, state)` in O(N), applies
    /// optional camera frustum culling against the current camera, and collapses adjacent
    /// compatible visible sprites into minimal GPU instanced draw batches.
    pub fn prepareBatches(self: *Render2D) !void {
        self.sorted_instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.culled_count = 0;

        const n = self.raw_instances.items.len;
        if (n == 0) return;

        var cull_frustum: ?math.Frustum = null;
        if (self.cull_viewport_w > 0 and self.cull_viewport_h > 0) {
            const fw: f32 = @floatFromInt(self.cull_viewport_w);
            const fh: f32 = @floatFromInt(self.cull_viewport_h);
            self.active_cull_bounds = self.camera.visibleBounds(fw, fh);
            if (self.cull_to_camera) {
                cull_frustum = math.Frustum.fromViewProjZO(self.camera.viewProj(fw, fh));
            }
        }
        const cull_bounds: ?math.Rect = if (self.cull_to_camera and cull_frustum == null) self.active_cull_bounds else null;

        try self.radixSortEntries();
        self.already_sorted = true;
        try self.sorted_instances.ensureTotalCapacity(self.gpa, n);

        var has_batch = false;
        var cur_state: BatchState = undefined;
        var batch_start: u32 = 0;
        var batch_count: u32 = 0;

        for (self.sort_entries.items) |entry| {
            const inst = self.raw_instances.items[entry.index];
            if (cull_frustum) |frustum| {
                if (!frustum.intersectsAabb(instanceWorldAabb(inst))) {
                    self.culled_count += 1;
                    continue;
                }
            } else if (cull_bounds) |cb| {
                if (!aabbIntersectsRectXY(instanceWorldAabb(inst), cb)) {
                    self.culled_count += 1;
                    continue;
                }
            }

            const sid: usize = @intCast(entry.key & 0x7FFF_FFFF);
            const st = self.batch_states.items[sid];
            if (!has_batch) {
                cur_state = st;
                has_batch = true;
            } else if (!st.eql(cur_state)) {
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
            self.sorted_instances.appendAssumeCapacity(inst);
            batch_count += 1;
        }

        if (has_batch and batch_count > 0) {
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
        try copy_pass.uploadBufferWithCycle(
            self.instance_vb,
            0,
            std.mem.sliceAsBytes(self.sorted_instances.items),
            true,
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

test "Render2D culls against final frame camera in prepareBatches without stale bounds" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 400, .height = 300 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r2d = try Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    r2d.cull_to_camera = true;
    r2d.camera.mode = .world_ortho;
    r2d.camera.position = math.Vec2.init(0.0, 0.0);

    r2d.beginFrame();
    r2d.setCullViewport(400, 300);

    // Submit one quad near origin and one quad near x = 2000.
    r2d.drawQuad(.{ .pos = math.Vec2.init(-16.0, -16.0), .size = math.Vec2.init(32.0, 32.0) });
    r2d.drawQuad(.{ .pos = math.Vec2.init(1984.0, -16.0), .size = math.Vec2.init(32.0, 32.0) });

    // Teleport camera AFTER setCullViewport & drawQuad: culling must use the FINAL camera!
    r2d.camera.position = math.Vec2.init(2000.0, 0.0);
    try r2d.prepareBatches();

    try std.testing.expectEqual(@as(usize, 1), r2d.sorted_instances.items.len);
    try std.testing.expectEqual(@as(u32, 1), r2d.culled_count);
    try std.testing.expectApproxEqAbs(@as(f32, 1984.0), r2d.sorted_instances.items[0].pos_size[0], 1e-5);

    // Calling prepareBatches() again after moving camera back must remain idempotent and exact.
    r2d.camera.position = math.Vec2.init(0.0, 0.0);
    try r2d.prepareBatches();

    try std.testing.expectEqual(@as(usize, 1), r2d.sorted_instances.items.len);
    try std.testing.expectEqual(@as(u32, 1), r2d.culled_count);
    try std.testing.expectApproxEqAbs(@as(f32, -16.0), r2d.sorted_instances.items[0].pos_size[0], 1e-5);
}

test "Render2D leaves zero stale handles or leaked GPU objects on growth, shader, and pipeline failures" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 400, .height = 300 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: ShaderBundle = .{
        .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
        .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
    };

    var r2d = try Render2D.init(std.testing.allocator, &dev, good_bundle);
    defer r2d.deinit(&dev);

    const orig_vb = r2d.instance_vb;
    const orig_cap = r2d.instance_capacity;
    const orig_vs = r2d.vs;
    const orig_fs = r2d.fs;
    const orig_alpha = r2d.pipeline_alpha;
    const orig_add = r2d.pipeline_additive;
    const live_bufs = dev.buffers.live_count;
    const live_shaders = dev.shaders.live_count;
    const live_pipes = dev.pipelines.live_count;

    // 1. Instance buffer growth failure keeps original valid buffer & capacity intact.
    dev.fail_next_buffer_create = true;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, r2d.ensureInstanceCapacity(&dev, orig_cap + 512));
    try std.testing.expect(r2d.instance_vb.eql(orig_vb));
    try std.testing.expect(dev.buffers.isValid(r2d.instance_vb));
    try std.testing.expectEqual(orig_cap, r2d.instance_capacity);
    try std.testing.expectEqual(live_bufs, dev.buffers.live_count);

    // 2. setShaders failure on fragment stage keeps prior shaders & pipelines valid and leaks nothing.
    try std.testing.expectError(rhi.Error.UnsupportedShaderFormat, r2d.setShaders(&dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "new_vs" },
        .fragment = .{ .stage = .fragment },
    }));
    try std.testing.expect(r2d.vs.eql(orig_vs) and dev.shaders.isValid(r2d.vs));
    try std.testing.expect(r2d.fs.eql(orig_fs) and dev.shaders.isValid(r2d.fs));
    try std.testing.expect(r2d.pipeline_alpha.eql(orig_alpha) and dev.pipelines.isValid(r2d.pipeline_alpha));
    try std.testing.expect(r2d.pipeline_additive.eql(orig_add) and dev.pipelines.isValid(r2d.pipeline_additive));
    try std.testing.expectEqual(live_shaders, dev.shaders.live_count);
    try std.testing.expectEqual(live_pipes, dev.pipelines.live_count);

    // 3. setShaders failure on 2nd pipeline (additive) rolls back new shaders + alpha pipeline cleanly.
    dev.fail_pipeline_create_countdown = 2;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, r2d.setShaders(&dev, good_bundle));
    try std.testing.expect(r2d.vs.eql(orig_vs) and dev.shaders.isValid(r2d.vs));
    try std.testing.expect(r2d.pipeline_alpha.eql(orig_alpha) and dev.pipelines.isValid(r2d.pipeline_alpha));
    try std.testing.expect(r2d.pipeline_additive.eql(orig_add) and dev.pipelines.isValid(r2d.pipeline_additive));
    try std.testing.expectEqual(live_shaders, dev.shaders.live_count);
    try std.testing.expectEqual(live_pipes, dev.pipelines.live_count);

    // 4. configureTarget failure preserves previous target format and valid pipelines.
    const prev_fmt = r2d.target_color_format;
    dev.fail_pipeline_create_countdown = 2;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, r2d.configureTarget(&dev, .rgba16_float, .d32_float, .x4));
    try std.testing.expectEqual(prev_fmt, r2d.target_color_format);
    try std.testing.expect(r2d.pipeline_alpha.eql(orig_alpha) and dev.pipelines.isValid(r2d.pipeline_alpha));
    try std.testing.expectEqual(live_pipes, dev.pipelines.live_count);

    // 5. Subsequent valid growth & configureTarget succeed cleanly.
    try r2d.ensureInstanceCapacity(&dev, orig_cap + 512);
    try std.testing.expect(r2d.instance_capacity >= orig_cap + 512);
    try std.testing.expect(dev.buffers.isValid(r2d.instance_vb));
    try r2d.configureTarget(&dev, .rgba16_float, .d32_float, .x4);
    try std.testing.expectEqual(rhi.TextureFormat.rgba16_float, r2d.target_color_format);
    try std.testing.expectEqual(live_pipes, dev.pipelines.live_count);
}

test "Render2D culls rotated elongated, negative-size, and upright HD-2D sprites accurately" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 400, .height = 300 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r2d = try Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    // 1. Elongated 100x2 sprite rotated 90 deg near top edge of world_ortho (y in [-150, +150]).
    //    Center at (0, 195) -> rotated Y extent is [145, 245], entering viewport by 5 units!
    //    Old max_dim * 0.42 = 42 padding reached only 195 - 42 = 153 and falsely culled it.
    r2d.cull_to_camera = true;
    r2d.camera = .{ .mode = .world_ortho, .position = math.Vec2.zero, .zoom = 1.0 };
    r2d.beginFrame();
    r2d.setCullViewport(400, 300);

    // Visible elongated rotated sprite (pos = (-50, 194), size = (100, 2) -> center (0, 195), rotated Y in [145, 245])
    r2d.drawQuad(.{
        .pos = math.Vec2.init(-50.0, 194.0),
        .size = math.Vec2.init(100.0, 2.0),
        .rotation = std.math.pi * 0.5,
    });
    // Barely outside rotated sprite (center (0, 205), rotated Y in [155, 255] > 150 -> culled)
    r2d.drawQuad(.{
        .pos = math.Vec2.init(-50.0, 204.0),
        .size = math.Vec2.init(100.0, 2.0),
        .rotation = std.math.pi * 0.5,
    });
    // Negative-size visible sprite (pos = (210, 0), size = (-30, -20) -> X in [180, 210] overlaps x <= 200)
    r2d.drawQuad(.{
        .pos = math.Vec2.init(210.0, 0.0),
        .size = math.Vec2.init(-30.0, -20.0),
    });
    // Negative-size off-screen sprite (pos = (-210, 0), size = (-30, -20) -> X in [-240, -210] < -200 -> culled)
    r2d.drawQuad(.{
        .pos = math.Vec2.init(-210.0, 0.0),
        .size = math.Vec2.init(-30.0, -20.0),
    });

    try r2d.prepareBatches();
    try std.testing.expectEqual(@as(usize, 2), r2d.sorted_instances.items.len);
    try std.testing.expectEqual(@as(u32, 2), r2d.culled_count);

    // 2. Upright HD-2D sprite standing just below z=0 bottom visible edge, whose +Z top rises into view.
    r2d.camera = .{
        .mode = .hd2d,
        .position = math.Vec2.zero,
        .hd2d_pitch_degrees = 45.0,
        .hd2d_fov_y_degrees = 40.0,
        .hd2d_distance = 400.0,
    };
    const bounds_z0 = r2d.camera.visibleBounds(800.0, 600.0);
    const vp = r2d.camera.viewProj(800.0, 600.0);

    // Place base slightly below the z=0 visible bottom edge so feet are offscreen,
    // while a tall upright sprite (h = 180 along +Z) projects its top right inside the frustum.
    const base_y = bounds_z0.y - 25.0;
    const top_clip = vp.mulVec4(math.Vec4.init(0.0, base_y, 180.0, 1.0));
    const top_ndc_y = top_clip.y / top_clip.w;
    try std.testing.expect(top_ndc_y > -1.0 and top_ndc_y < 1.0);

    r2d.beginFrame();
    r2d.setCullViewport(800, 600);
    // Tall upright sprite whose +Z top enters the frustum -> MUST survive culling!
    r2d.drawQuad(.{
        .pos = math.Vec2.init(-16.0, base_y),
        .size = math.Vec2.init(32.0, 180.0),
        .stand_upright = true,
    });
    // Far-off upright sprite -> MUST be culled!
    r2d.drawQuad(.{
        .pos = math.Vec2.init(5000.0, 5000.0),
        .size = math.Vec2.init(32.0, 180.0),
        .stand_upright = true,
    });
    try r2d.prepareBatches();
    try std.testing.expectEqual(@as(usize, 1), r2d.sorted_instances.items.len);
    try std.testing.expectEqual(@as(u32, 1), r2d.culled_count);
}

test "Render2D internBatchState backfills states 0..15 into hash map and handles >32768 states without wrapping" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var r2d = try Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    // 1. Cross the 16-state threshold and verify states 0..15 were backfilled into state_map.
    r2d.beginFrame();
    for (0..24) |i| {
        const fake_tex: rhi.TextureHandle = .{ .index = @intCast(i + 1), .generation = 1 };
        r2d.drawQuad(.{
            .pos = math.Vec2.zero,
            .size = math.Vec2.splat(8.0),
            .texture = fake_tex,
        });
    }
    try std.testing.expect(r2d.state_map_complete);
    try std.testing.expectEqual(@as(usize, 24), r2d.batch_states.items.len);
    try std.testing.expectEqual(@as(usize, 24), r2d.state_map.count());

    // Re-interning states 0..15 must hit state_map directly and return the original IDs.
    for (0..16) |i| {
        const st: BatchState = .{
            .texture = .{ .index = @intCast(i + 1), .generation = 1 },
            .normal_texture = r2d.flat_normal_tex,
            .sampler_mode = .linear,
            .blend_mode = .alpha,
        };
        try std.testing.expectEqual(@as(?u32, @intCast(i)), r2d.state_map.get(st));
        try std.testing.expectEqual(@as(?u32, @intCast(i)), r2d.internBatchState(st));
    }
    try std.testing.expectEqual(@as(usize, 24), r2d.batch_states.items.len);

    // 2. Exceed 15-bit limit (>32,768 unique states) and verify sort_key + prepareBatches preserve exact state IDs.
    const total_states: usize = 33_000;
    r2d.beginFrame();
    for (0..total_states) |i| {
        const fake_tex: rhi.TextureHandle = .{ .index = @intCast(i + 1), .generation = 1 };
        r2d.drawQuad(.{
            .pos = math.Vec2.zero,
            .size = math.Vec2.splat(4.0),
            .texture = fake_tex,
        });
    }
    // Re-submit state 32,999 and state 0 to verify merging without 15-bit wraparound collision!
    r2d.drawQuad(.{
        .pos = math.Vec2.zero,
        .size = math.Vec2.splat(4.0),
        .texture = .{ .index = @intCast(total_states), .generation = 1 },
    });
    r2d.drawQuad(.{
        .pos = math.Vec2.zero,
        .size = math.Vec2.splat(4.0),
        .texture = .{ .index = 1, .generation = 1 },
    });

    try r2d.prepareBatches();
    try std.testing.expectEqual(total_states, r2d.batchCount());
    // State 0 merged to 2 instances, state 32,999 merged to 2 instances, no collision with state (32999 & 0x7FFF) = 231.
    try std.testing.expectEqual(@as(u32, 2), r2d.batches.items[0].instance_count);
    try std.testing.expectEqual(@as(u32, 1), r2d.batches.items[0].texture.index);
    try std.testing.expectEqual(@as(u32, 1), r2d.batches.items[231].instance_count);
    try std.testing.expectEqual(@as(u32, 2), r2d.batches.items[total_states - 1].instance_count);
    try std.testing.expectEqual(@as(u32, @intCast(total_states)), r2d.batches.items[total_states - 1].texture.index);
}
