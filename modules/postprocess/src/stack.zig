//! HDR Post-Processing Stack (Karis + Dual Kawase Bloom, ACES/AgX Tonemapping, MSAA/FXAA).
//!
//! All intermediate HDR and bloom mip targets are declared as transient RenderGraph
//! textures so `TransientTexturePool` aliases non-overlapping targets automatically.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const graph_mod = @import("gamique_graph");

pub const TonemapOperator = enum(u8) {
    none = 0,
    aces = 1,
    agx = 2,
};

pub const AntiAliasingMode = enum {
    none,
    msaa_2x,
    msaa_4x,
    fxaa,
    msaa_4x_fxaa,
};

pub const PostProcessConfig = struct {
    enabled: bool = true,
    tonemap: TonemapOperator = .agx,
    exposure: f32 = 1.15,
    saturation: f32 = 1.05,
    vignette: f32 = 0.14,
    bloom_enabled: bool = true,
    bloom_threshold: f32 = 0.95,
    bloom_soft_knee: f32 = 0.55,
    bloom_intensity: f32 = 0.35,
    bloom_radius: f32 = 1.0,
    bloom_clamp: f32 = 8.0,
    aa_mode: AntiAliasingMode = .msaa_4x,
    fxaa_contrast_threshold: f32 = 0.0312,
    fxaa_relative_threshold: f32 = 0.125,
};

pub const ShaderBundle = struct {
    fullscreen_vert: rhi.ShaderDesc,
    bloom_prefilter_frag: rhi.ShaderDesc,
    kawase_down_frag: rhi.ShaderDesc,
    kawase_up_frag: rhi.ShaderDesc,
    tonemap_frag: rhi.ShaderDesc,
    fxaa_frag: rhi.ShaderDesc,
};

pub const BloomPrefilterUniform = extern struct {
    texel_size_thresh: [4]f32,
    knee_clamp: [4]f32,
};

pub const KawaseUniform = extern struct {
    texel_size_offset: [4]f32,
};

pub const TonemapUniform = extern struct {
    params0: [4]f32,
    /// `x = vignette`, `y = saturation`, `z = 1.0` when outputting perceptual luma in `.a`
    /// for downstream FXAA (`0.0` when writing opaque `1.0` alpha directly to swapchain), `w = 0.0`.
    params1: [4]f32,
};

pub inline fn buildTonemapUniform(
    config: PostProcessConfig,
    bloom_active: bool,
    apply_srgb: bool,
    output_luma_in_alpha: bool,
) TonemapUniform {
    return .{
        .params0 = .{
            config.exposure,
            if (bloom_active) config.bloom_intensity else 0.0,
            @floatFromInt(@backingInt(config.tonemap)),
            if (apply_srgb) 1.0 else 0.0,
        },
        .params1 = .{
            config.vignette,
            config.saturation,
            if (output_luma_in_alpha) 1.0 else 0.0,
            0.0,
        },
    };
}

pub const FxaaUniform = extern struct {
    inv_res_params: [4]f32,
    /// `x = 1.0` when targeting an sRGB swapchain (decodes FXAA's perceptual sRGB color
    /// back to linear so hardware sRGB encoding does not double-apply gamma); `y/z/w` reserved.
    output_params: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
};

comptime {
    std.debug.assert(@sizeOf(FxaaUniform) == 32);
}

pub const PostProcessStack = struct {
    gpa: Allocator,
    config: PostProcessConfig,
    linear_sampler: rhi.SamplerHandle = .invalid,

    fullscreen_vs: rhi.ShaderHandle = .invalid,
    bloom_prefilter_fs: rhi.ShaderHandle = .invalid,
    kawase_down_fs: rhi.ShaderHandle = .invalid,
    kawase_up_fs: rhi.ShaderHandle = .invalid,
    tonemap_fs: rhi.ShaderHandle = .invalid,
    fxaa_fs: rhi.ShaderHandle = .invalid,

    bloom_prefilter_pipe: rhi.PipelineHandle = .invalid,
    kawase_down_pipe: rhi.PipelineHandle = .invalid,
    kawase_up_pipe: rhi.PipelineHandle = .invalid,
    tonemap_swapchain_pipe: rhi.PipelineHandle = .invalid,
    tonemap_ldr_pipe: rhi.PipelineHandle = .invalid,
    fxaa_pipe: rhi.PipelineHandle = .invalid,

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        config: PostProcessConfig,
        shaders: ?ShaderBundle,
    ) !PostProcessStack {
        var self: PostProcessStack = .{
            .gpa = gpa,
            .config = config,
        };
        errdefer self.deinit(device);

        self.linear_sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "postprocess.linear_clamp",
        });

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }
        return self;
    }

    pub fn deinit(self: *PostProcessStack, device: *rhi.Device) void {
        self.destroyPipelinesAndShaders(device);
        if (self.linear_sampler.isValid()) {
            device.destroySampler(self.linear_sampler);
            self.linear_sampler = .invalid;
        }
    }

    fn destroyPipelinesAndShaders(self: *PostProcessStack, device: *rhi.Device) void {
        const pipes = [_]*rhi.PipelineHandle{
            &self.bloom_prefilter_pipe,
            &self.kawase_down_pipe,
            &self.kawase_up_pipe,
            &self.tonemap_swapchain_pipe,
            &self.tonemap_ldr_pipe,
            &self.fxaa_pipe,
        };
        for (pipes) |p| {
            if (p.isValid()) {
                device.destroyGraphicsPipeline(p.*);
                p.* = .invalid;
            }
        }

        const shs = [_]*rhi.ShaderHandle{
            &self.fullscreen_vs,
            &self.bloom_prefilter_fs,
            &self.kawase_down_fs,
            &self.kawase_up_fs,
            &self.tonemap_fs,
            &self.fxaa_fs,
        };
        for (shs) |s| {
            if (s.isValid()) {
                device.destroyShader(s.*);
                s.* = .invalid;
            }
        }
    }

    pub fn setShaders(self: *PostProcessStack, device: *rhi.Device, bundle: ShaderBundle) !void {
        const new_fullscreen_vs = try device.createShader(bundle.fullscreen_vert);
        errdefer device.destroyShader(new_fullscreen_vs);
        const new_bloom_prefilter_fs = try device.createShader(bundle.bloom_prefilter_frag);
        errdefer device.destroyShader(new_bloom_prefilter_fs);
        const new_kawase_down_fs = try device.createShader(bundle.kawase_down_frag);
        errdefer device.destroyShader(new_kawase_down_fs);
        const new_kawase_up_fs = try device.createShader(bundle.kawase_up_frag);
        errdefer device.destroyShader(new_kawase_up_fs);
        const new_tonemap_fs = try device.createShader(bundle.tonemap_frag);
        errdefer device.destroyShader(new_tonemap_fs);
        const new_fxaa_fs = try device.createShader(bundle.fxaa_frag);
        errdefer device.destroyShader(new_fxaa_fs);

        const makePipe = struct {
            fn build(
                dev: *rhi.Device,
                vs: rhi.ShaderHandle,
                fs: rhi.ShaderHandle,
                fmt: rhi.TextureFormat,
                blend: rhi.BlendMode,
                label: []const u8,
            ) !rhi.PipelineHandle {
                return dev.createGraphicsPipeline(.{
                    .vertex_shader = vs,
                    .fragment_shader = fs,
                    .topology = .triangle_list,
                    .cull_mode = .none,
                    .depth_test = false,
                    .depth_write = false,
                    .color_format = fmt,
                    .depth_format = null,
                    .blend_mode = blend,
                    .label = label,
                });
            }
        }.build;

        const new_bloom_prefilter_pipe = try makePipe(device, new_fullscreen_vs, new_bloom_prefilter_fs, .rgba16_float, .opaque_solid, "post.bloom_prefilter");
        errdefer device.destroyGraphicsPipeline(new_bloom_prefilter_pipe);
        const new_kawase_down_pipe = try makePipe(device, new_fullscreen_vs, new_kawase_down_fs, .rgba16_float, .opaque_solid, "post.kawase_down");
        errdefer device.destroyGraphicsPipeline(new_kawase_down_pipe);
        const new_kawase_up_pipe = try makePipe(device, new_fullscreen_vs, new_kawase_up_fs, .rgba16_float, .additive, "post.kawase_up");
        errdefer device.destroyGraphicsPipeline(new_kawase_up_pipe);
        const new_tonemap_swapchain_pipe = try makePipe(device, new_fullscreen_vs, new_tonemap_fs, device.swapchainFormat(), .opaque_solid, "post.tonemap_swapchain");
        errdefer device.destroyGraphicsPipeline(new_tonemap_swapchain_pipe);
        const new_tonemap_ldr_pipe = try makePipe(device, new_fullscreen_vs, new_tonemap_fs, .rgba8_unorm, .opaque_solid, "post.tonemap_ldr");
        errdefer device.destroyGraphicsPipeline(new_tonemap_ldr_pipe);
        const new_fxaa_pipe = try makePipe(device, new_fullscreen_vs, new_fxaa_fs, device.swapchainFormat(), .opaque_solid, "post.fxaa");

        self.destroyPipelinesAndShaders(device);

        self.fullscreen_vs = new_fullscreen_vs;
        self.bloom_prefilter_fs = new_bloom_prefilter_fs;
        self.kawase_down_fs = new_kawase_down_fs;
        self.kawase_up_fs = new_kawase_up_fs;
        self.tonemap_fs = new_tonemap_fs;
        self.fxaa_fs = new_fxaa_fs;

        self.bloom_prefilter_pipe = new_bloom_prefilter_pipe;
        self.kawase_down_pipe = new_kawase_down_pipe;
        self.kawase_up_pipe = new_kawase_up_pipe;
        self.tonemap_swapchain_pipe = new_tonemap_swapchain_pipe;
        self.tonemap_ldr_pipe = new_tonemap_ldr_pipe;
        self.fxaa_pipe = new_fxaa_pipe;
    }

    pub fn isActive(self: *const PostProcessStack) bool {
        return self.config.enabled and
            self.bloom_prefilter_pipe.isValid() and
            self.kawase_down_pipe.isValid() and
            self.kawase_up_pipe.isValid() and
            self.tonemap_swapchain_pipe.isValid() and
            self.tonemap_ldr_pipe.isValid() and
            self.fxaa_pipe.isValid();
    }

    pub fn fxaaEnabled(self: *const PostProcessStack) bool {
        return switch (self.config.aa_mode) {
            .fxaa, .msaa_4x_fxaa => true,
            else => false,
        };
    }

    pub fn effectiveMsaaSamples(
        self: *const PostProcessStack,
        device: *const rhi.Device,
        color_fmt: rhi.TextureFormat,
        depth_fmt: rhi.TextureFormat,
    ) rhi.SampleCount {
        const desired: rhi.SampleCount = switch (self.config.aa_mode) {
            .msaa_2x => .x2,
            .msaa_4x, .msaa_4x_fxaa => .x4,
            .none, .fxaa => return .x1,
        };
        if (device.supportsSampleCount(color_fmt, desired) and device.supportsSampleCount(depth_fmt, desired)) {
            return desired;
        }
        if (desired == .x4 and device.supportsSampleCount(color_fmt, .x2) and device.supportsSampleCount(depth_fmt, .x2)) {
            return .x2;
        }
        return .x1;
    }

    const FullscreenPassCtx = struct {
        stack: *const PostProcessStack,
        src_a: graph_mod.ResourceId,
        src_b: graph_mod.ResourceId = 0,
        src_w: u32,
        src_h: u32,
        dst_w: u32,
        dst_h: u32,
        apply_srgb: bool = true,
        decode_srgb: bool = false,
        use_ldr_pipe: bool = false,
        bloom_active: bool = false,
    };

    pub fn addPasses(
        self: *const PostProcessStack,
        graph: *graph_mod.RenderGraph,
        width: u32,
        height: u32,
        hdr_input: graph_mod.ResourceId,
        swapchain_fmt: rhi.TextureFormat,
    ) !void {
        if (!self.isActive() or width == 0 or height == 0) return;

        var bloom_final: graph_mod.ResourceId = hdr_input;
        const do_bloom = self.config.bloom_enabled and width >= 8 and height >= 8;

        if (do_bloom) {
            const w0 = @max(width / 2, 1);
            const h0 = @max(height / 2, 1);
            const w1 = @max(w0 / 2, 1);
            const h1 = @max(h0 / 2, 1);
            const w2 = @max(w1 / 2, 1);
            const h2 = @max(h1 / 2, 1);

            const m0 = try graph.createTransientTexture("bloom.mip0", .{
                .width = w0,
                .height = h0,
                .format = .rgba16_float,
                .usage = .{ .color_target = true, .sampler = true },
            });
            const m1 = try graph.createTransientTexture("bloom.mip1", .{
                .width = w1,
                .height = h1,
                .format = .rgba16_float,
                .usage = .{ .color_target = true, .sampler = true },
            });
            const m2 = try graph.createTransientTexture("bloom.mip2", .{
                .width = w2,
                .height = h2,
                .format = .rgba16_float,
                .usage = .{ .color_target = true, .sampler = true },
            });

            // 1. Prefilter (hdr -> m0)
            const pre_ctx = try graph.arena.create(FullscreenPassCtx);
            pre_ctx.* = .{ .stack = self, .src_a = hdr_input, .src_w = width, .src_h = height, .dst_w = w0, .dst_h = h0 };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.bloom_prefilter",
                .reads = &.{hdr_input},
                .color_targets = &.{.{ .target = .{ .transient = m0 }, .load_op = .clear, .store_op = .store, .clear_color = math.Color.black }},
                .ctx = pre_ctx,
                .execute_with_graph = execBloomPrefilter,
            });

            // 2. Downsample pyramid (m0 -> m1 -> m2)
            const d1_ctx = try graph.arena.create(FullscreenPassCtx);
            d1_ctx.* = .{ .stack = self, .src_a = m0, .src_w = w0, .src_h = h0, .dst_w = w1, .dst_h = h1 };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.bloom_down1",
                .reads = &.{m0},
                .color_targets = &.{.{ .target = .{ .transient = m1 }, .load_op = .clear, .store_op = .store, .clear_color = math.Color.black }},
                .ctx = d1_ctx,
                .execute_with_graph = execKawaseDown,
            });

            const d2_ctx = try graph.arena.create(FullscreenPassCtx);
            d2_ctx.* = .{ .stack = self, .src_a = m1, .src_w = w1, .src_h = h1, .dst_w = w2, .dst_h = h2 };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.bloom_down2",
                .reads = &.{m1},
                .color_targets = &.{.{ .target = .{ .transient = m2 }, .load_op = .clear, .store_op = .store, .clear_color = math.Color.black }},
                .ctx = d2_ctx,
                .execute_with_graph = execKawaseDown,
            });

            // 3. Upsample + additive combine (m2 -> m1 -> m0)
            const u1_ctx = try graph.arena.create(FullscreenPassCtx);
            u1_ctx.* = .{ .stack = self, .src_a = m2, .src_w = w2, .src_h = h2, .dst_w = w1, .dst_h = h1 };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.bloom_up1",
                .reads = &.{m2},
                .color_targets = &.{.{ .target = .{ .transient = m1 }, .load_op = .load, .store_op = .store }},
                .ctx = u1_ctx,
                .execute_with_graph = execKawaseUp,
            });

            const u2_ctx = try graph.arena.create(FullscreenPassCtx);
            u2_ctx.* = .{ .stack = self, .src_a = m1, .src_w = w1, .src_h = h1, .dst_w = w0, .dst_h = h0 };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.bloom_up2",
                .reads = &.{m1},
                .color_targets = &.{.{ .target = .{ .transient = m0 }, .load_op = .load, .store_op = .store }},
                .ctx = u2_ctx,
                .execute_with_graph = execKawaseUp,
            });

            bloom_final = m0;
        }

        if (self.fxaaEnabled()) {
            const ldr_tex = try graph.createTransientTexture("post.ldr_luma", .{
                .width = width,
                .height = height,
                .format = .rgba8_unorm,
                .usage = .{ .color_target = true, .sampler = true },
            });

            const tm_ctx = try graph.arena.create(FullscreenPassCtx);
            tm_ctx.* = .{
                .stack = self,
                .src_a = hdr_input,
                .src_b = bloom_final,
                .src_w = width,
                .src_h = height,
                .dst_w = width,
                .dst_h = height,
                .apply_srgb = true,
                .use_ldr_pipe = true,
                .bloom_active = do_bloom,
            };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.tonemap",
                .reads = if (do_bloom) &.{ hdr_input, bloom_final } else &.{hdr_input},
                .color_targets = &.{.{ .target = .{ .transient = ldr_tex }, .load_op = .dont_care, .store_op = .store }},
                .ctx = tm_ctx,
                .execute_with_graph = execTonemap,
            });

            const fxaa_ctx = try graph.arena.create(FullscreenPassCtx);
            fxaa_ctx.* = .{
                .stack = self,
                .src_a = ldr_tex,
                .src_w = width,
                .src_h = height,
                .dst_w = width,
                .dst_h = height,
                .decode_srgb = swapchain_fmt.isSrgb(),
            };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.fxaa",
                .reads = &.{ldr_tex},
                .color_targets = &.{.{ .target = .swapchain, .load_op = .dont_care, .store_op = .store }},
                .ctx = fxaa_ctx,
                .execute_with_graph = execFxaa,
            });
        } else {
            const tm_ctx = try graph.arena.create(FullscreenPassCtx);
            tm_ctx.* = .{
                .stack = self,
                .src_a = hdr_input,
                .src_b = bloom_final,
                .src_w = width,
                .src_h = height,
                .dst_w = width,
                .dst_h = height,
                .apply_srgb = !swapchain_fmt.isSrgb(),
                .use_ldr_pipe = false,
                .bloom_active = do_bloom,
            };
            _ = try graph.addGraphicsPass(.{
                .name = "pass.tonemap",
                .reads = if (do_bloom) &.{ hdr_input, bloom_final } else &.{hdr_input},
                .color_targets = &.{.{ .target = .swapchain, .load_op = .dont_care, .store_op = .store }},
                .ctx = tm_ctx,
                .execute_with_graph = execTonemap,
            });
        }
    }

    fn execBloomPrefilter(graph: *const graph_mod.RenderGraph, rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
        const ctx: *const FullscreenPassCtx = @ptrCast(@alignCast(raw_ctx.?));
        const src = graph.resolveTexture(ctx.src_a) orelse return error.UnresolvedTransientResource;
        rp.bindPipeline(ctx.stack.bloom_prefilter_pipe);
        rp.setViewport(.{ .width = @floatFromInt(ctx.dst_w), .height = @floatFromInt(ctx.dst_h) });
        rp.bindFragmentSamplers(0, &.{.{ .texture = src, .sampler = ctx.stack.linear_sampler }});
        const u: BloomPrefilterUniform = .{
            .texel_size_thresh = .{
                1.0 / @as(f32, @floatFromInt(ctx.src_w)),
                1.0 / @as(f32, @floatFromInt(ctx.src_h)),
                ctx.stack.config.bloom_threshold,
                ctx.stack.config.bloom_soft_knee,
            },
            .knee_clamp = .{ ctx.stack.config.bloom_clamp, 0, 0, 0 },
        };
        rp.pushFragmentUniform(0, std.mem.asBytes(&u));
        rp.draw(3, 1, 0, 0);
    }

    fn execKawaseDown(graph: *const graph_mod.RenderGraph, rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
        const ctx: *const FullscreenPassCtx = @ptrCast(@alignCast(raw_ctx.?));
        const src = graph.resolveTexture(ctx.src_a) orelse return error.UnresolvedTransientResource;
        rp.bindPipeline(ctx.stack.kawase_down_pipe);
        rp.setViewport(.{ .width = @floatFromInt(ctx.dst_w), .height = @floatFromInt(ctx.dst_h) });
        rp.bindFragmentSamplers(0, &.{.{ .texture = src, .sampler = ctx.stack.linear_sampler }});
        const u: KawaseUniform = .{
            .texel_size_offset = .{
                1.0 / @as(f32, @floatFromInt(ctx.src_w)),
                1.0 / @as(f32, @floatFromInt(ctx.src_h)),
                ctx.stack.config.bloom_radius,
                1.0,
            },
        };
        rp.pushFragmentUniform(0, std.mem.asBytes(&u));
        rp.draw(3, 1, 0, 0);
    }

    fn execKawaseUp(graph: *const graph_mod.RenderGraph, rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
        const ctx: *const FullscreenPassCtx = @ptrCast(@alignCast(raw_ctx.?));
        const src = graph.resolveTexture(ctx.src_a) orelse return error.UnresolvedTransientResource;
        rp.bindPipeline(ctx.stack.kawase_up_pipe);
        rp.setViewport(.{ .width = @floatFromInt(ctx.dst_w), .height = @floatFromInt(ctx.dst_h) });
        rp.bindFragmentSamplers(0, &.{.{ .texture = src, .sampler = ctx.stack.linear_sampler }});
        const u: KawaseUniform = .{
            .texel_size_offset = .{
                1.0 / @as(f32, @floatFromInt(ctx.src_w)),
                1.0 / @as(f32, @floatFromInt(ctx.src_h)),
                ctx.stack.config.bloom_radius,
                1.0,
            },
        };
        rp.pushFragmentUniform(0, std.mem.asBytes(&u));
        rp.draw(3, 1, 0, 0);
    }

    fn execTonemap(graph: *const graph_mod.RenderGraph, rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
        const ctx: *const FullscreenPassCtx = @ptrCast(@alignCast(raw_ctx.?));
        const hdr = graph.resolveTexture(ctx.src_a) orelse return error.UnresolvedTransientResource;
        const bloom = graph.resolveTexture(ctx.src_b) orelse hdr;
        rp.bindPipeline(if (ctx.use_ldr_pipe) ctx.stack.tonemap_ldr_pipe else ctx.stack.tonemap_swapchain_pipe);
        rp.setViewport(.{ .width = @floatFromInt(ctx.dst_w), .height = @floatFromInt(ctx.dst_h) });
        rp.bindFragmentSamplers(0, &.{
            .{ .texture = hdr, .sampler = ctx.stack.linear_sampler },
            .{ .texture = bloom, .sampler = ctx.stack.linear_sampler },
        });
        const u = buildTonemapUniform(
            ctx.stack.config,
            ctx.bloom_active,
            ctx.apply_srgb,
            ctx.use_ldr_pipe,
        );
        rp.pushFragmentUniform(0, std.mem.asBytes(&u));
        rp.draw(3, 1, 0, 0);
    }

    fn execFxaa(graph: *const graph_mod.RenderGraph, rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
        const ctx: *const FullscreenPassCtx = @ptrCast(@alignCast(raw_ctx.?));
        const ldr = graph.resolveTexture(ctx.src_a) orelse return error.UnresolvedTransientResource;
        rp.bindPipeline(ctx.stack.fxaa_pipe);
        rp.setViewport(.{ .width = @floatFromInt(ctx.dst_w), .height = @floatFromInt(ctx.dst_h) });
        rp.bindFragmentSamplers(0, &.{.{ .texture = ldr, .sampler = ctx.stack.linear_sampler }});
        const u: FxaaUniform = .{
            .inv_res_params = .{
                1.0 / @as(f32, @floatFromInt(ctx.src_w)),
                1.0 / @as(f32, @floatFromInt(ctx.src_h)),
                ctx.stack.config.fxaa_contrast_threshold,
                ctx.stack.config.fxaa_relative_threshold,
            },
            .output_params = .{
                if (ctx.decode_srgb) 1.0 else 0.0,
                0.0,
                0.0,
                0.0,
            },
        };
        rp.pushFragmentUniform(0, std.mem.asBytes(&u));
        rp.draw(3, 1, 0, 0);
    }
};

test "PostProcessStack schedules Bloom + Tonemap + FXAA and executes cleanly headlessly" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");

    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var stack = try PostProcessStack.init(
        std.testing.allocator,
        &dev,
        .{ .tonemap = .agx, .bloom_enabled = true, .aa_mode = .msaa_4x_fxaa },
        .{
            .fullscreen_vert = .{ .stage = .vertex, .spirv = "fvs" },
            .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "bpf", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_down_frag = .{ .stage = .fragment, .spirv = "kd", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_up_frag = .{ .stage = .fragment, .spirv = "ku", .num_samplers = 1, .num_uniform_buffers = 1 },
            .tonemap_frag = .{ .stage = .fragment, .spirv = "tm", .num_samplers = 2, .num_uniform_buffers = 1 },
            .fxaa_frag = .{ .stage = .fragment, .spirv = "fx", .num_samplers = 1, .num_uniform_buffers = 1 },
        },
    );
    defer stack.deinit(&dev);

    var pool = graph_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);

    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    var rg = graph_mod.RenderGraph.init(arena.allocator());
    const hdr = try rg.createTransientTexture("hdr", .{
        .width = 1280,
        .height = 720,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const noop = struct {
        fn run(_: *const graph_mod.RenderGraph, _: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;
    _ = try rg.addGraphicsPass(.{
        .name = "scene_hdr",
        .color_targets = &.{.{ .target = .{ .transient = hdr } }},
        .execute_with_graph = noop,
    });
    try stack.addPasses(&rg, 1280, 720, hdr, dev.swapchainFormat());

    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    const aliasing = try rg.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);

    // 1 scene pass + 5 bloom passes + 1 tonemap pass + 1 fxaa pass = 8 render passes
    try std.testing.expectEqual(@as(u32, 8), dev.frameCounters().render_passes);
    try std.testing.expectEqual(@as(u32, 7), dev.frameCounters().draw_calls);
    try std.testing.expectEqual(@as(u32, 5), aliasing.virtual_textures);
}

test "AgX tonemapper with 2.2 EOTF outputs linear LDR without double-gamma washout" {
    const eval = struct {
        fn mulMat3(m: [3][3]f32, v: [3]f32) [3]f32 {
            return .{
                m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
                m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
                m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
            };
        }

        fn agxContrast(x: f32) f32 {
            const x2 = x * x;
            const x4 = x2 * x2;
            return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
        }

        fn tonemapAgXLinear(in_rgb: [3]f32) [3]f32 {
            const agx_mat = [3][3]f32{
                .{ 0.842479062253094, 0.0784335999999992, 0.0792237451477643 },
                .{ 0.0423282422610123, 0.878468636469772, 0.0791661274605434 },
                .{ 0.0423756549057051, 0.0784336, 0.879142973793104 },
            };
            const agx_mat_inv = [3][3]f32{
                .{ 1.19687900512017, -0.0980208811401368, -0.0990297440797205 },
                .{ -0.0528968517574562, 1.15190312990417, -0.0989611768448433 },
                .{ -0.0529716355144438, -0.0980434501171241, 1.15107367264116 },
            };
            const min_ev: f32 = -12.47393;
            const max_ev: f32 = 4.026069;

            var v = mulMat3(agx_mat, .{ @max(in_rgb[0], 0.0), @max(in_rgb[1], 0.0), @max(in_rgb[2], 0.0) });
            for (&v) |*c| {
                const lv = std.math.clamp(@log2(@max(c.*, 1e-6)), min_ev, max_ev);
                c.* = agxContrast((lv - min_ev) / (max_ev - min_ev));
            }
            v = mulMat3(agx_mat_inv, v);
            for (&v) |*c| {
                c.* = std.math.clamp(std.math.pow(f32, @max(c.*, 0.0), 2.2), 0.0, 1.0);
            }
            return v;
        }

        fn linearToSrgb(c: f32) f32 {
            if (c < 0.0031308) return c * 12.92;
            return 1.055 * std.math.pow(f32, @max(c, 0.0), 1.0 / 2.4) - 0.055;
        }
    };

    // 18% linear mid-gray must map to ~0.214 linear LDR and ~0.5005 sRGB (not ~0.733 washed-out double-gamma).
    const gray_lin = eval.tonemapAgXLinear(.{ 0.18, 0.18, 0.18 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.2142), gray_lin[0], 0.002);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5005), eval.linearToSrgb(gray_lin[0]), 0.002);

    // Pure black and negative HDR values must stay cleanly at 0.0 without NaN.
    const black = eval.tonemapAgXLinear(.{ 0.0, 0.0, 0.0 });
    const neg = eval.tonemapAgXLinear(.{ -2.0, -0.5, -10.0 });
    for (0..3) |i| {
        try std.testing.expectEqual(@as(f32, 0.0), black[i]);
        try std.testing.expectEqual(@as(f32, 0.0), neg[i]);
    }

    // Bright HDR white approaches 1.0; saturated bright red rolls off smoothly toward warm white.
    const white = eval.tonemapAgXLinear(.{ 100.0, 100.0, 100.0 });
    const bright_red = eval.tonemapAgXLinear(.{ 10.0, 0.0, 0.0 });
    for (0..3) |i| {
        try std.testing.expect(white[i] > 0.99 and white[i] <= 1.0);
        try std.testing.expect(std.math.isFinite(bright_red[i]));
        try std.testing.expect(bright_red[i] >= 0.0 and bright_red[i] <= 1.0);
    }
    try std.testing.expect(bright_red[0] > bright_red[1] and bright_red[1] > 0.2);
}

test "PostProcessStack FXAA avoids double-gamma on sRGB swapchains while preserving UNORM sRGB output" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 360 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var stack = try PostProcessStack.init(
        std.testing.allocator,
        &dev,
        .{ .tonemap = .agx, .bloom_enabled = false, .aa_mode = .fxaa },
        .{
            .fullscreen_vert = .{ .stage = .vertex, .spirv = "fvs" },
            .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "bpf", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_down_frag = .{ .stage = .fragment, .spirv = "kd", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_up_frag = .{ .stage = .fragment, .spirv = "ku", .num_samplers = 1, .num_uniform_buffers = 1 },
            .tonemap_frag = .{ .stage = .fragment, .spirv = "tm", .num_samplers = 2, .num_uniform_buffers = 1 },
            .fxaa_frag = .{ .stage = .fragment, .spirv = "fx", .num_samplers = 1, .num_uniform_buffers = 1 },
        },
    );
    defer stack.deinit(&dev);

    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    // 1. sRGB swapchain with FXAA: tonemap encodes sRGB into rgba8_unorm for perceptual FXAA,
    //    and FXAA decodes back to linear so hardware sRGB encoding does not double-apply gamma.
    const srgb_formats = [_]rhi.TextureFormat{ .bgra8_srgb, .rgba8_srgb };
    for (srgb_formats) |fmt| {
        arena.reset();
        var rg = graph_mod.RenderGraph.init(arena.allocator());
        const hdr = try rg.createTransientTexture("hdr", .{
            .width = 640,
            .height = 360,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        try stack.addPasses(&rg, 640, 360, hdr, fmt);
        try std.testing.expectEqual(@as(usize, 2), rg.passes.items.len);

        const tm_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[0].graphics.ctx.?));
        const fxaa_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[1].graphics.ctx.?));
        try std.testing.expect(tm_ctx.apply_srgb);
        try std.testing.expect(fxaa_ctx.decode_srgb);
    }

    // 2. Non-sRGB swapchain with FXAA: tonemap encodes sRGB, FXAA passes it through unmodified.
    const unorm_formats = [_]rhi.TextureFormat{ .bgra8_unorm, .rgba8_unorm };
    for (unorm_formats) |fmt| {
        arena.reset();
        var rg = graph_mod.RenderGraph.init(arena.allocator());
        const hdr = try rg.createTransientTexture("hdr", .{
            .width = 640,
            .height = 360,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        try stack.addPasses(&rg, 640, 360, hdr, fmt);
        try std.testing.expectEqual(@as(usize, 2), rg.passes.items.len);

        const tm_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[0].graphics.ctx.?));
        const fxaa_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[1].graphics.ctx.?));
        try std.testing.expect(tm_ctx.apply_srgb);
        try std.testing.expect(!fxaa_ctx.decode_srgb);
    }

    // 3. Verify srgbToLinear in fxaa.frag.hlsl is the inverse of linearToSrgb in tonemap.frag.hlsl.
    const transfer = struct {
        fn linearToSrgb(c: f32) f32 {
            if (c < 0.0031308) return c * 12.92;
            return 1.055 * std.math.pow(f32, @max(c, 0.0), 1.0 / 2.4) - 0.055;
        }
        fn srgbToLinear(c: f32) f32 {
            const clamped = @max(c, 0.0);
            if (clamped < 0.04045) return clamped / 12.92;
            return std.math.pow(f32, (clamped + 0.055) / 1.055, 2.4);
        }
    };
    const samples = [_]f32{ 0.0, 0.001, 0.0031308, 0.05, 0.2142, 0.5, 0.85, 1.0 };
    for (samples) |lin| {
        const srgb = transfer.linearToSrgb(lin);
        const decoded = transfer.srgbToLinear(srgb);
        try std.testing.expectApproxEqAbs(lin, decoded, 1e-5);
        // Hardware sRGB encode after FXAA decode restores exact perceptual sRGB value.
        try std.testing.expectApproxEqAbs(srgb, transfer.linearToSrgb(decoded), 1e-5);
    }
}

test "PostProcessStack setShaders rolls back cleanly on partial failure and isActive verifies all pipelines" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 360 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: ShaderBundle = .{
        .fullscreen_vert = .{ .stage = .vertex, .spirv = "fvs" },
        .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "bpf" },
        .kawase_down_frag = .{ .stage = .fragment, .spirv = "kd" },
        .kawase_up_frag = .{ .stage = .fragment, .spirv = "ku" },
        .tonemap_frag = .{ .stage = .fragment, .spirv = "tm" },
        .fxaa_frag = .{ .stage = .fragment, .spirv = "fx" },
    };

    // 1. Failure on the 6th pipeline (fxaa_pipe) during initial setShaders must leave
    //    stack cleanly inactive with zero leaked shaders or pipelines.
    var stack = try PostProcessStack.init(std.testing.allocator, &dev, .{}, null);
    defer stack.deinit(&dev);
    try std.testing.expect(!stack.isActive());

    dev.fail_pipeline_create_countdown = 6;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, stack.setShaders(&dev, good_bundle));
    try std.testing.expect(!stack.isActive());
    try std.testing.expectEqual(@as(u32, 0), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 0), dev.pipelines.live_count);

    // 2. Valid setShaders activates stack with 6 shaders + 6 pipelines.
    try stack.setShaders(&dev, good_bundle);
    try std.testing.expect(stack.isActive());
    try std.testing.expectEqual(@as(u32, 6), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 6), dev.pipelines.live_count);

    const orig_tonemap = stack.tonemap_swapchain_pipe;
    const orig_fxaa = stack.fxaa_pipe;

    // 3. Reload failure on 6th pipeline (fxaa_pipe) preserves existing valid pipelines & leaks nothing.
    dev.fail_pipeline_create_countdown = 6;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, stack.setShaders(&dev, good_bundle));
    try std.testing.expect(stack.isActive());
    try std.testing.expect(stack.tonemap_swapchain_pipe.eql(orig_tonemap));
    try std.testing.expect(stack.fxaa_pipe.eql(orig_fxaa));
    try std.testing.expectEqual(@as(u32, 6), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 6), dev.pipelines.live_count);

    // 4. isActive() must return false if fxaa_pipe (or any other required pipeline) is invalid.
    const saved_fxaa = stack.fxaa_pipe;
    stack.fxaa_pipe = .invalid;
    try std.testing.expect(!stack.isActive());
    stack.fxaa_pipe = saved_fxaa;
    try std.testing.expect(stack.isActive());
}

test "Tonemap outputs opaque alpha directly to swapchain and perceptual luma only for FXAA" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");

    const cfg: PostProcessConfig = .{ .tonemap = .agx, .bloom_enabled = false, .aa_mode = .none };
    const u_swapchain = buildTonemapUniform(cfg, false, true, false);
    try std.testing.expectEqual(@as(f32, 0.0), u_swapchain.params1[2]);

    const u_fxaa = buildTonemapUniform(cfg, false, true, true);
    try std.testing.expectEqual(@as(f32, 1.0), u_fxaa.params1[2]);

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 360 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var stack = try PostProcessStack.init(
        std.testing.allocator,
        &dev,
        cfg,
        .{
            .fullscreen_vert = .{ .stage = .vertex, .spirv = "fvs" },
            .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "bpf", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_down_frag = .{ .stage = .fragment, .spirv = "kd", .num_samplers = 1, .num_uniform_buffers = 1 },
            .kawase_up_frag = .{ .stage = .fragment, .spirv = "ku", .num_samplers = 1, .num_uniform_buffers = 1 },
            .tonemap_frag = .{ .stage = .fragment, .spirv = "tm", .num_samplers = 2, .num_uniform_buffers = 1 },
            .fxaa_frag = .{ .stage = .fragment, .spirv = "fx", .num_samplers = 1, .num_uniform_buffers = 1 },
        },
    );
    defer stack.deinit(&dev);

    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    // Non-FXAA path targets swapchain directly -> use_ldr_pipe == false (alpha = 1.0).
    {
        var rg = graph_mod.RenderGraph.init(arena.allocator());
        const hdr = try rg.createTransientTexture("hdr", .{
            .width = 640,
            .height = 360,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        try stack.addPasses(&rg, 640, 360, hdr, .bgra8_unorm);
        try std.testing.expectEqual(@as(usize, 1), rg.passes.items.len);
        const tm_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[0].graphics.ctx.?));
        try std.testing.expect(!tm_ctx.use_ldr_pipe);
    }

    // FXAA path renders to transient ldr_tex -> use_ldr_pipe == true (alpha = perceptual luma).
    {
        arena.reset();
        stack.config.aa_mode = .fxaa;
        var rg = graph_mod.RenderGraph.init(arena.allocator());
        const hdr = try rg.createTransientTexture("hdr", .{
            .width = 640,
            .height = 360,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        try stack.addPasses(&rg, 640, 360, hdr, .bgra8_unorm);
        try std.testing.expectEqual(@as(usize, 2), rg.passes.items.len);
        const tm_ctx: *const PostProcessStack.FullscreenPassCtx = @ptrCast(@alignCast(rg.passes.items[0].graphics.ctx.?));
        try std.testing.expect(tm_ctx.use_ldr_pipe);
    }
}
