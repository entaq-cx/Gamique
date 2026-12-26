//! GPU Compute Particle Emitter integrated directly into `gamique_graph.RenderGraph`
//! with indirect instanced billboard/stretched/2D quad drawing.

const std = @import("std");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const graph = @import("gamique_graph");
const types = @import("types.zig");

pub const FrameParams = struct {
    dt_s: f32,
    view_proj: math.Mat4,
    view_mat: math.Mat4,
    cam_right: math.Vec3,
    cam_up: math.Vec3,
    near_z: f32 = 0.1,
    far_z: f32 = 500.0,
    screen_w: u32 = 1280,
    screen_h: u32 = 720,
    burst_count: u32 = 0,
    sprite_texture: rhi.TextureHandle = .invalid,
    depth_texture: rhi.TextureHandle = .invalid,
};

const zero_init_chunk: [16384]u8 = @splat(0);

pub const GpuParticleEmitter = struct {
    config: types.EmitterConfig,
    max_particles: u32,
    emit_pipeline: rhi.ComputePipelineHandle = .invalid,
    sim_pipeline: rhi.ComputePipelineHandle = .invalid,
    render_pipeline: rhi.PipelineHandle = .invalid,
    sampler: rhi.SamplerHandle = .invalid,
    fallback_white_tex: rhi.TextureHandle = .invalid,
    fallback_depth_tex: rhi.TextureHandle = .invalid,

    particles_buf: rhi.BufferHandle = .invalid,
    emit_cursor_buf: rhi.BufferHandle = .invalid,
    alive_indices_buf: rhi.BufferHandle = .invalid,
    indirect_draw_buf: rhi.BufferHandle = .invalid,
    lut_buf: rhi.BufferHandle = .invalid,

    lut_cpu: [types.lut_vec4_count][4]f32 = undefined,
    lut_dirty: bool = true,
    buffers_initialized: bool = false,
    emit_accum: f32 = 0.0,
    time_s: f32 = 0.0,
    rng_frame: u32 = 1,

    // Per-frame cached uniform payloads referenced during RenderGraph execute
    last_emit_count: u32 = 0,
    emit_uniform: types.EmitUniform = undefined,
    sim_uniform: types.SimUniform = undefined,
    vert_uniform: types.RenderVertUniform = undefined,
    frag_uniform: types.RenderFragUniform = undefined,
    bound_sprite_tex: rhi.TextureHandle = .invalid,
    bound_depth_tex: rhi.TextureHandle = .invalid,

    pub fn init(
        device: *rhi.Device,
        bundle: types.ParticleShaderBundle,
        config: types.EmitterConfig,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
    ) !GpuParticleEmitter {
        const cap = @max(config.max_particles, 64);
        var self: GpuParticleEmitter = .{
            .config = config,
            .max_particles = cap,
        };
        errdefer self.deinit(device);

        self.emit_pipeline = try device.createComputePipeline(bundle.emit_comp);
        self.sim_pipeline = try device.createComputePipeline(bundle.sim_comp);

        const vs = try device.createShader(bundle.render_vert);
        defer device.destroyShader(vs);
        const fs = try device.createShader(bundle.render_frag);
        defer device.destroyShader(fs);

        const blend: rhi.BlendMode = switch (config.blend_mode) {
            .alpha => .alpha_blend,
            .additive => .additive,
        };
        self.render_pipeline = try device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .color_format = color_format,
            .depth_format = depth_format,
            .depth_test = (depth_format != null and !config.is_2d),
            .depth_write = false,
            .depth_compare = .less_or_equal,
            .cull_mode = .none,
            .blend_mode = blend,
            .label = "particles.render",
        });

        self.sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
        });

        self.fallback_white_tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "particles.fallback_white",
        });
        self.fallback_depth_tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .r32_float,
            .usage = .{ .sampler = true },
            .label = "particles.fallback_depth",
        });

        const particles_bytes = std.math.mul(u32, cap, @sizeOf(types.GpuParticle)) catch return error.InvalidParticleCapacity;
        self.particles_buf = try device.createBuffer(.{
            .size = particles_bytes,
            .usage = .{
                .graphics_storage_read = true,
                .compute_storage_read = true,
                .compute_storage_write = true,
            },
            .label = "particles.storage",
        });
        self.emit_cursor_buf = try device.createBuffer(.{
            .size = @sizeOf(u32) * 4,
            .usage = .{ .compute_storage_write = true },
            .label = "particles.emit_cursor",
        });
        self.alive_indices_buf = try device.createBuffer(.{
            .size = cap * @sizeOf(u32),
            .usage = .{ .graphics_storage_read = true, .compute_storage_write = true },
            .label = "particles.alive_indices",
        });
        self.indirect_draw_buf = try device.createBuffer(.{
            .size = @sizeOf(rhi.IndirectDrawCommand),
            .usage = .{ .indirect = true, .compute_storage_write = true },
            .label = "particles.indirect_cmd",
        });
        self.lut_buf = try device.createBuffer(.{
            .size = @sizeOf([types.lut_vec4_count][4]f32),
            .usage = .{ .compute_storage_read = true },
            .label = "particles.lut",
        });

        self.markLutDirty();
        return self;
    }

    pub fn deinit(self: *GpuParticleEmitter, device: *rhi.Device) void {
        if (self.emit_pipeline.isValid()) device.destroyComputePipeline(self.emit_pipeline);
        if (self.sim_pipeline.isValid()) device.destroyComputePipeline(self.sim_pipeline);
        if (self.render_pipeline.isValid()) device.destroyGraphicsPipeline(self.render_pipeline);
        if (self.sampler.isValid()) device.destroySampler(self.sampler);
        if (self.fallback_white_tex.isValid()) device.destroyTexture(self.fallback_white_tex);
        if (self.fallback_depth_tex.isValid()) device.destroyTexture(self.fallback_depth_tex);
        if (self.particles_buf.isValid()) device.destroyBuffer(self.particles_buf);
        if (self.emit_cursor_buf.isValid()) device.destroyBuffer(self.emit_cursor_buf);
        if (self.alive_indices_buf.isValid()) device.destroyBuffer(self.alive_indices_buf);
        if (self.indirect_draw_buf.isValid()) device.destroyBuffer(self.indirect_draw_buf);
        if (self.lut_buf.isValid()) device.destroyBuffer(self.lut_buf);
    }

    pub fn markLutDirty(self: *GpuParticleEmitter) void {
        types.packCombinedLut(&self.config.color_over_life, &self.config.size_over_life, &self.lut_cpu);
        self.lut_dirty = true;
    }

    /// Schedules upload + emit compute + sim compute + indirect draw inside `RenderGraph`.
    pub fn recordPasses(
        self: *GpuParticleEmitter,
        rg: *graph.RenderGraph,
        color_target: graph.TargetRef,
        depth_target: ?graph.GraphDepthAttachment,
        params: FrameParams,
    ) !void {
        const dt = if (std.math.isFinite(params.dt_s) and params.dt_s > 0.0) params.dt_s else 0.0;
        self.time_s += dt;
        self.rng_frame +%= 1;

        var emit_n: u32 = params.burst_count;
        if (std.math.isFinite(self.config.emit_rate) and self.config.emit_rate > 0.0 and dt > 0.0) {
            const cap_f: f32 = @floatFromInt(@max(self.max_particles, 1));
            const added = self.config.emit_rate * dt;
            if (!std.math.isFinite(self.emit_accum) or self.emit_accum < 0.0) self.emit_accum = 0.0;
            if (!std.math.isFinite(added) or added >= cap_f) {
                self.emit_accum = cap_f;
            } else {
                self.emit_accum = std.math.clamp(self.emit_accum + added, 0.0, cap_f);
            }
            const rate_n: u32 = @intFromFloat(@floor(std.math.clamp(self.emit_accum, 0.0, cap_f)));
            if (rate_n > 0) {
                self.emit_accum = @max(0.0, self.emit_accum - @as(f32, @floatFromInt(rate_n)));
                emit_n +|= rate_n;
            }
        }
        self.last_emit_count = @min(emit_n, self.max_particles);

        const cfg = self.config;
        const f = cfg.forces;
        const init_col = cfg.color_over_life.sample(0.0);
        self.emit_uniform = .{
            .emitter_pos_shape = .{ cfg.position.x, cfg.position.y, cfg.position.z, @bitCast(@intFromEnum(cfg.shape)) },
            .shape_extents_angle = .{ cfg.shape_extents.x, cfg.shape_extents.y, cfg.shape_extents.z, cfg.cone_angle_rad },
            .base_vel_speed = .{ cfg.base_direction.x, cfg.base_direction.y, cfg.base_direction.z, cfg.speed_min },
            .life_size_range = .{ cfg.life_min, cfg.life_max, cfg.size_min, cfg.size_max },
            .rot_speed_extra = .{ cfg.rotation_min, cfg.rotation_max, cfg.angular_vel_max, cfg.speed_max },
            .spawn_color = .{ init_col.r, init_col.g, init_col.b, init_col.a },
            .counts_seed = .{ self.last_emit_count, self.max_particles, self.rng_frame *% 747796405 +% 1, @intFromBool(cfg.is_2d) },
        };
        self.sim_uniform = .{
            .gravity_drag = .{ f.gravity.x, f.gravity.y, f.gravity.z, f.drag },
            .curl_params = .{ f.curl_strength, f.curl_frequency, f.curl_speed, self.time_s },
            .attractor_pos_str = .{ f.attractor_pos.x, f.attractor_pos.y, f.attractor_pos.z, f.attractor_strength },
            .vortex_axis_str = .{ f.vortex_axis.x, f.vortex_axis.y, f.vortex_axis.z, f.vortex_strength },
            .sim_dt_size = .{ dt, cfg.base_size_scale, @floatFromInt(@max(cfg.flipbook.total_frames, 1)), cfg.flipbook.speed },
            .sim_counts = .{ self.max_particles, @intFromBool(cfg.is_2d), 0, 0 },
        };
        self.vert_uniform = .{
            .view_proj = params.view_proj,
            .view_mat = params.view_mat,
            .cam_right_mode = .{ params.cam_right.x, params.cam_right.y, params.cam_right.z, @bitCast(@intFromEnum(cfg.render_mode)) },
            .cam_up_stretch = .{ params.cam_up.x, params.cam_up.y, params.cam_up.z, cfg.stretch_factor },
            .flipbook_dims = .{ @max(cfg.flipbook.cols, 1), @max(cfg.flipbook.rows, 1), @max(cfg.flipbook.total_frames, 1), @bitCast(cfg.flipbook.speed) },
        };
        const sw: f32 = @floatFromInt(@max(params.screen_w, 1));
        const sh: f32 = @floatFromInt(@max(params.screen_h, 1));
        const fade_dist = if (params.depth_texture.isValid()) cfg.soft_depth_fade else 0.0;
        self.frag_uniform = .{
            .depth_fade_params = .{ params.near_z, params.far_z, fade_dist, if (cfg.use_soft_disc) 1.0 else 0.0 },
            .screen_params = .{ 1.0 / sw, 1.0 / sh, cfg.alpha_clip, 0.0 },
        };
        self.bound_sprite_tex = if (params.sprite_texture.isValid()) params.sprite_texture else self.fallback_white_tex;
        self.bound_depth_tex = if (params.depth_texture.isValid()) params.depth_texture else self.fallback_depth_tex;

        const sim_res = rg.declareResource();
        try rg.addUpload(.{
            .name = "particles.upload",
            .ctx = self,
            .execute = executeUpload,
        });

        if (self.last_emit_count > 0) {
            const emit_res = rg.declareResource();
            _ = try rg.addComputePass(.{
                .name = "particles.emit",
                .writes = &.{emit_res},
                .storage_buffers = &.{
                    .{ .buffer = self.particles_buf },
                    .{ .buffer = self.emit_cursor_buf },
                },
                .ctx = self,
                .execute = executeEmit,
            });
            _ = try rg.addComputePass(.{
                .name = "particles.sim",
                .reads = &.{emit_res},
                .writes = &.{sim_res},
                .storage_buffers = &.{
                    .{ .buffer = self.particles_buf },
                    .{ .buffer = self.alive_indices_buf },
                    .{ .buffer = self.indirect_draw_buf },
                },
                .ctx = self,
                .execute = executeSim,
            });
        } else {
            _ = try rg.addComputePass(.{
                .name = "particles.sim",
                .writes = &.{sim_res},
                .storage_buffers = &.{
                    .{ .buffer = self.particles_buf },
                    .{ .buffer = self.alive_indices_buf },
                    .{ .buffer = self.indirect_draw_buf },
                },
                .ctx = self,
                .execute = executeSim,
            });
        }

        _ = try rg.addGraphicsPass(.{
            .name = "particles.draw",
            .color_targets = &.{.{
                .target = color_target,
                .load_op = .load,
                .store_op = .store,
            }},
            .depth_target = depth_target,
            .reads = &.{sim_res},
            .ctx = self,
            .execute = executeDraw,
        });
    }

    fn executeUpload(copy_pass: *rhi.CopyPass, raw: ?*anyopaque) !void {
        const self: *GpuParticleEmitter = @ptrCast(@alignCast(raw.?));
        if (!self.buffers_initialized) {
            const white = [_]u8{ 255, 255, 255, 255 };
            try copy_pass.uploadTexture(self.fallback_white_tex, .{ .width = 1, .height = 1 }, &white);
            const far_d = [_]f32{1.0};
            try copy_pass.uploadTexture(self.fallback_depth_tex, .{ .width = 1, .height = 1 }, std.mem.sliceAsBytes(&far_d));
            const zero_cursor = [_]u32{ 0, 0, 0, 0 };
            try copy_pass.uploadBuffer(self.emit_cursor_buf, 0, std.mem.sliceAsBytes(&zero_cursor));
            const total_particle_bytes: u32 = self.max_particles * @sizeOf(types.GpuParticle);
            var off: u32 = 0;
            while (off < total_particle_bytes) {
                const n: u32 = @min(@as(u32, @intCast(zero_init_chunk.len)), total_particle_bytes - off);
                try copy_pass.uploadBuffer(self.particles_buf, off, zero_init_chunk[0..n]);
                off += n;
            }
            self.buffers_initialized = true;
        }
        if (self.lut_dirty) {
            try copy_pass.uploadBuffer(self.lut_buf, 0, std.mem.asBytes(&self.lut_cpu));
            self.lut_dirty = false;
        }
        // Reset indirect draw command instance count to 0 before sim compaction
        const reset_cmd: rhi.IndirectDrawCommand = .{
            .num_vertices = 6,
            .num_instances = 0,
            .first_vertex = 0,
            .first_instance = 0,
        };
        try copy_pass.uploadBuffer(self.indirect_draw_buf, 0, std.mem.asBytes(&reset_cmd));
    }

    fn executeEmit(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
        const self: *GpuParticleEmitter = @ptrCast(@alignCast(raw.?));
        cp.bindPipeline(self.emit_pipeline);
        cp.pushUniform(0, std.mem.asBytes(&self.emit_uniform));
        const groups = (self.last_emit_count + 63) / 64;
        if (groups > 0) cp.dispatch(groups, 1, 1);
    }

    fn executeSim(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
        const self: *GpuParticleEmitter = @ptrCast(@alignCast(raw.?));
        cp.bindPipeline(self.sim_pipeline);
        cp.bindStorageBuffers(0, &.{self.lut_buf});
        cp.pushUniform(0, std.mem.asBytes(&self.sim_uniform));
        const groups = (self.max_particles + 63) / 64;
        cp.dispatch(groups, 1, 1);
    }

    fn executeDraw(rp: *rhi.RenderPass, raw: ?*anyopaque) !void {
        const self: *GpuParticleEmitter = @ptrCast(@alignCast(raw.?));
        rp.bindPipeline(self.render_pipeline);
        rp.bindVertexStorageBuffers(0, &.{ self.particles_buf, self.alive_indices_buf });
        rp.pushVertexUniform(0, std.mem.asBytes(&self.vert_uniform));
        rp.bindFragmentSamplers(0, &.{
            .{ .texture = self.bound_sprite_tex, .sampler = self.sampler },
            .{ .texture = self.bound_depth_tex, .sampler = self.sampler },
        });
        rp.pushFragmentUniform(0, std.mem.asBytes(&self.frag_uniform));
        rp.drawIndirect(self.indirect_draw_buf, 0, 1);
    }
};

test "GpuParticleEmitter.recordPasses guards non-finite and huge emit_rate without panicking" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");
    const gpa = std.testing.allocator;

    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    const dummy_cs: rhi.ComputePipelineDesc = .{ .spirv = &.{0}, .threadcount_x = 64 };
    const dummy_vs: rhi.ShaderDesc = .{ .stage = .vertex, .spirv = &.{0} };
    const dummy_fs: rhi.ShaderDesc = .{ .stage = .fragment, .spirv = &.{0} };
    const bundle: types.ParticleShaderBundle = .{
        .emit_comp = dummy_cs,
        .sim_comp = dummy_cs,
        .render_vert = dummy_vs,
        .render_frag = dummy_fs,
    };
    var emitter = try GpuParticleEmitter.init(&dev, bundle, .{ .max_particles = 64, .emit_rate = 0.0 }, .rgba8_unorm, null);
    defer emitter.deinit(&dev);

    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    const bad_rates = [_]f32{ std.math.inf(f32), std.math.nan(f32), -5.0, 1.0e30 };
    for (bad_rates) |r| {
        frame_arena.reset();
        var rg = graph.RenderGraph.init(frame_arena.allocator());
        emitter.config.emit_rate = r;
        try emitter.recordPasses(&rg, .swapchain, null, .{
            .dt_s = 1.0 / 60.0,
            .view_proj = math.Mat4.identity,
            .view_mat = math.Mat4.identity,
            .cam_right = math.Vec3.unit_x,
            .cam_up = math.Vec3.unit_y,
        });
        try std.testing.expect(std.math.isFinite(emitter.emit_accum));
        try std.testing.expect(emitter.last_emit_count <= 64);
    }
}
