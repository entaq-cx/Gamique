//! Headless `NullDevice` RHI backend for CI tests and offline validation.
//!
//! Tracks resource pools, render passes, buffer uploads, draw calls, instances,
//! and triangles in memory with zero GPU or SDL3 dependencies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const platform = @import("gamique_platform");
const types = @import("types.zig");

const BufferRecord = struct {
    size: u32,
    usage: types.BufferUsage,
};

const TextureRecord = struct {
    width: u32,
    height: u32,
    mip_levels: u32,
    format: types.TextureFormat,
    sample_count: types.SampleCount,
    usage: types.TextureUsage,
};

const SamplerRecord = struct {
    min_filter: types.Filter,
    mag_filter: types.Filter,
};

const ShaderRecord = struct {
    stage: types.ShaderStage,
    code_len: usize,
};

const PipelineRecord = struct {
    topology: types.PrimitiveTopology,
    depth_test: bool,
    color_target_count: u8,
    has_depth_target: bool,
};

pub const SwapchainFrame = struct {
    width: u32,
    height: u32,
};

pub const CommandBuffer = struct {
    device: *NullDevice,
    swapchain_width: u32 = 0,
    swapchain_height: u32 = 0,
    submitted: bool = false,
    cancelled: bool = false,
};

pub const CopyPass = struct {
    device: *NullDevice,

    pub fn uploadBuffer(self: *CopyPass, handle: types.BufferHandle, offset: u32, data: []const u8) types.Error!void {
        return self.uploadBufferWithCycle(handle, offset, data, false);
    }

    pub fn uploadBufferWithCycle(
        self: *CopyPass,
        handle: types.BufferHandle,
        offset: u32,
        data: []const u8,
        cycle: bool,
    ) types.Error!void {
        const rec = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (data.len == 0) return;
        const size = try types.validateBufferUpload(rec.size, offset, data.len);
        self.device.counters.upload_bytes += size;
        if (cycle) self.device.cycled_buffer_uploads += 1;
    }

    pub fn uploadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureUploadRegion,
        pixels: []const u8,
    ) types.Error!void {
        const rec = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        if (region.width == 0 or region.height == 0) return;
        const expected_bytes = try types.validateTextureUpload(
            rec.width,
            rec.height,
            rec.mip_levels,
            rec.format,
            region,
            pixels.len,
        );
        self.device.counters.upload_bytes += expected_bytes;
        if (region.cycle) self.device.cycled_texture_uploads += 1;
    }

    pub fn end(_: *CopyPass) void {}
};

pub const RenderPass = struct {
    device: *NullDevice,
    bound_pipeline: types.PipelineHandle = .invalid,
    last_vertex_buffer_count: usize = 0,
    last_fragment_sampler_count: usize = 0,

    pub fn bindPipeline(self: *RenderPass, pipeline: types.PipelineHandle) void {
        if (self.device.pipelines.isValid(pipeline)) {
            self.bound_pipeline = pipeline;
        } else {
            self.device.invalid_bind_attempts += 1;
            core.log.rhi.warn("bindPipeline: invalid pipeline handle", .{});
        }
    }

    pub fn setViewport(_: *RenderPass, _: types.Viewport) void {}
    pub fn setScissor(_: *RenderPass, _: types.Scissor) void {}
    pub fn setStencilReference(_: *RenderPass, _: u8) void {}

    pub fn bindVertexBuffers(self: *RenderPass, first_slot: u32, bindings: []const types.BufferBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            core.log.rhi.warn("bindVertexBuffers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.buffers.isValid(b.buffer)) {
                self.device.invalid_bind_attempts += 1;
                core.log.rhi.warn("bindVertexBuffers: invalid buffer handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        self.last_vertex_buffer_count = bindings.len;
    }

    pub fn bindIndexBuffer(self: *RenderPass, binding: types.BufferBinding, _: types.IndexType) void {
        if (!self.device.buffers.isValid(binding.buffer)) {
            self.device.invalid_bind_attempts += 1;
            core.log.rhi.warn("bindIndexBuffer: invalid buffer handle", .{});
        }
    }

    pub fn bindFragmentSamplers(self: *RenderPass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            core.log.rhi.warn("bindFragmentSamplers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                self.device.invalid_bind_attempts += 1;
                core.log.rhi.warn("bindFragmentSamplers: invalid texture or sampler handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        self.last_fragment_sampler_count = bindings.len;
    }
    pub fn pushVertexUniform(_: *RenderPass, _: u32, _: []const u8) void {}
    pub fn pushFragmentUniform(_: *RenderPass, _: u32, _: []const u8) void {}

    pub fn draw(self: *RenderPass, vertex_count: u32, instance_count: u32, _: u32, _: u32) void {
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += (vertex_count / 3) * instance_count;
    }

    pub fn drawIndexed(self: *RenderPass, index_count: u32, instance_count: u32, _: u32, _: i32, _: u32) void {
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += (index_count / 3) * instance_count;
    }

    pub fn end(_: *RenderPass) void {}
};

pub const NullDevice = struct {
    gpa: Allocator,
    buffers: core.HandlePool(types.BufferHandle.tag_type, BufferRecord) = .{},
    textures: core.HandlePool(types.TextureHandle.tag_type, TextureRecord) = .{},
    samplers: core.HandlePool(types.SamplerHandle.tag_type, SamplerRecord) = .{},
    shaders: core.HandlePool(types.ShaderHandle.tag_type, ShaderRecord) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, PipelineRecord) = .{},
    counters: types.DrawCounters = .{},
    timing_stats: types.GpuTimingStats = .{},
    debug_group_depth: u32 = 0,
    submitted_frames: u64 = 0,
    cancelled_command_buffers: u64 = 0,
    active_command_buffers: u32 = 0,
    cycled_buffer_uploads: u64 = 0,
    cycled_texture_uploads: u64 = 0,
    invalid_bind_attempts: u64 = 0,
    /// Optional fault-injection hooks for deterministic error-recovery testing.
    fail_next_buffer_create: bool = false,
    fail_pipeline_create_countdown: u32 = 0,

    pub fn init(gpa: Allocator, _: *platform.MockWindow, _: types.DeviceConfig) types.Error!NullDevice {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *NullDevice) void {
        self.buffers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
        self.samplers.deinit(self.gpa);
        self.shaders.deinit(self.gpa);
        self.pipelines.deinit(self.gpa);
    }

    pub fn driverName(_: *const NullDevice) []const u8 {
        return "null_headless";
    }

    pub fn swapchainFormat(_: *const NullDevice) types.TextureFormat {
        return .bgra8_unorm;
    }

    pub fn depthFormat(_: *const NullDevice) types.TextureFormat {
        return .d32_float;
    }

    pub fn depthStencilFormat(_: *const NullDevice) types.TextureFormat {
        return .d24_unorm_s8_uint;
    }

    pub fn supportedShaderFormats(_: *const NullDevice) types.ShaderFormatMask {
        return types.ShaderFormatMask.hostDefault();
    }

    pub fn supportsTextureFormat(_: *const NullDevice, _: types.TextureFormat, _: types.TextureUsage) bool {
        return true;
    }

    pub fn supportsSampleCount(_: *const NullDevice, _: types.TextureFormat, sample_count: types.SampleCount) bool {
        return switch (sample_count) {
            .x1, .x2, .x4 => true,
            .x8 => false,
        };
    }

    pub fn resetFrameCounters(self: *NullDevice) void {
        self.counters = .{};
    }

    pub fn frameCounters(self: *const NullDevice) types.DrawCounters {
        return self.counters;
    }

    pub fn gpuTimingStats(self: *const NullDevice) types.GpuTimingStats {
        return self.timing_stats;
    }

    pub fn createBuffer(self: *NullDevice, desc: types.BufferDesc) types.Error!types.BufferHandle {
        if (self.fail_next_buffer_create) {
            self.fail_next_buffer_create = false;
            return types.Error.ResourceCreationFailed;
        }
        return self.buffers.insert(self.gpa, .{ .size = desc.size, .usage = desc.usage }) catch types.Error.OutOfMemory;
    }

    pub fn destroyBuffer(self: *NullDevice, handle: types.BufferHandle) void {
        _ = self.buffers.remove(self.gpa, handle);
    }

    pub fn createTexture(self: *NullDevice, desc: types.TextureDesc) types.Error!types.TextureHandle {
        if (desc.width == 0 or desc.height == 0 or desc.mip_levels == 0) {
            return types.Error.ResourceCreationFailed;
        }
        return self.textures.insert(self.gpa, .{
            .width = desc.width,
            .height = desc.height,
            .mip_levels = desc.mip_levels,
            .format = desc.format,
            .sample_count = desc.sample_count,
            .usage = desc.usage,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyTexture(self: *NullDevice, handle: types.TextureHandle) void {
        _ = self.textures.remove(self.gpa, handle);
    }

    pub fn createSampler(self: *NullDevice, desc: types.SamplerDesc) types.Error!types.SamplerHandle {
        return self.samplers.insert(self.gpa, .{
            .min_filter = desc.min_filter,
            .mag_filter = desc.mag_filter,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroySampler(self: *NullDevice, handle: types.SamplerHandle) void {
        _ = self.samplers.remove(self.gpa, handle);
    }

    pub fn createShader(self: *NullDevice, desc: types.ShaderDesc) types.Error!types.ShaderHandle {
        const code = desc.spirv orelse desc.dxil orelse desc.msl orelse return types.Error.UnsupportedShaderFormat;
        return self.shaders.insert(self.gpa, .{ .stage = desc.stage, .code_len = code.len }) catch types.Error.OutOfMemory;
    }

    pub fn destroyShader(self: *NullDevice, handle: types.ShaderHandle) void {
        _ = self.shaders.remove(self.gpa, handle);
    }

    pub fn createGraphicsPipeline(self: *NullDevice, desc: types.GraphicsPipelineDesc) types.Error!types.PipelineHandle {
        if (!self.shaders.isValid(desc.vertex_shader) or !self.shaders.isValid(desc.fragment_shader)) {
            return types.Error.InvalidHandle;
        }
        if (desc.vertex_buffers.len > types.max_vertex_buffers or desc.vertex_attributes.len > types.max_vertex_attributes) {
            return types.Error.ResourceCreationFailed;
        }
        var color_targets_buf: [types.max_color_targets]types.ColorTargetDesc = undefined;
        const color_targets = try types.resolvePipelineColorTargets(desc, &color_targets_buf);

        if (self.fail_pipeline_create_countdown > 0) {
            self.fail_pipeline_create_countdown -= 1;
            if (self.fail_pipeline_create_countdown == 0) {
                return types.Error.ResourceCreationFailed;
            }
        }
        return self.pipelines.insert(self.gpa, .{
            .topology = desc.topology,
            .depth_test = desc.depth_test,
            .color_target_count = @intCast(color_targets.len),
            .has_depth_target = desc.depth_format != null,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyGraphicsPipeline(self: *NullDevice, handle: types.PipelineHandle) void {
        _ = self.pipelines.remove(self.gpa, handle);
    }

    pub fn beginCommandBuffer(self: *NullDevice) types.Error!CommandBuffer {
        self.active_command_buffers += 1;
        return .{ .device = self };
    }

    pub fn acquireSwapchain(_: *NullDevice, cmd: *CommandBuffer, win: *platform.MockWindow) types.Error!?SwapchainFrame {
        if (win.minimized or win.pixel_width == 0 or win.pixel_height == 0) return null;
        cmd.swapchain_width = win.pixel_width;
        cmd.swapchain_height = win.pixel_height;
        return .{ .width = win.pixel_width, .height = win.pixel_height };
    }

    pub fn beginCopyPass(self: *NullDevice, _: *CommandBuffer) types.Error!CopyPass {
        return .{ .device = self };
    }

    pub fn beginRenderPass(self: *NullDevice, _: *CommandBuffer, desc: types.RenderPassDesc) types.Error!RenderPass {
        if (desc.color_attachments.len > types.max_color_targets) {
            return types.Error.PassFailed;
        }
        for (desc.color_attachments) |att| {
            if (att.target == .texture and !self.textures.isValid(att.target.texture)) {
                return types.Error.InvalidHandle;
            }
            if (att.resolve_target) |rt| {
                if (rt == .texture and !self.textures.isValid(rt.texture)) {
                    return types.Error.InvalidHandle;
                }
            }
        }
        if (desc.depth_attachment) |da| {
            if (!da.use_default_depth and !self.textures.isValid(da.texture)) {
                return types.Error.InvalidHandle;
            }
        }
        self.counters.render_passes += 1;
        return .{ .device = self };
    }

    pub fn pushDebugGroup(self: *NullDevice, _: *CommandBuffer, _: [:0]const u8) void {
        self.debug_group_depth += 1;
    }

    pub fn popDebugGroup(self: *NullDevice, _: *CommandBuffer) void {
        if (self.debug_group_depth > 0) self.debug_group_depth -= 1;
    }

    pub fn pollGpuTimings(_: *NullDevice, _: core.Io) void {}

    pub fn submit(self: *NullDevice, cmd: *CommandBuffer) types.Error!void {
        if (!cmd.submitted and !cmd.cancelled and self.active_command_buffers > 0) {
            self.active_command_buffers -= 1;
        }
        cmd.submitted = true;
        self.submitted_frames += 1;
    }

    pub fn submitTimed(self: *NullDevice, cmd: *CommandBuffer, _: core.Io) types.Error!void {
        if (!cmd.submitted and !cmd.cancelled and self.active_command_buffers > 0) {
            self.active_command_buffers -= 1;
        }
        cmd.submitted = true;
        self.submitted_frames += 1;
        self.timing_stats.completed_gpu_frames += 1;
        self.timing_stats.last_gpu_frame_ns = 250_000;
    }

    pub fn cancel(self: *NullDevice, cmd: *CommandBuffer) void {
        if (!cmd.submitted and !cmd.cancelled) {
            cmd.cancelled = true;
            self.cancelled_command_buffers += 1;
            if (self.active_command_buffers > 0) self.active_command_buffers -= 1;
        }
    }

    pub fn waitIdle(_: *NullDevice) void {}
};

test "NullDevice tracks resources, uploads, passes, and draws headlessly" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const vb = try dev.createBuffer(.{ .size = 256, .usage = .{ .vertex = true } });
    defer dev.destroyBuffer(vb);
    const vs = try dev.createShader(.{ .stage = .vertex, .spirv = "fake_spv" });
    defer dev.destroyShader(vs);
    const fs = try dev.createShader(.{ .stage = .fragment, .spirv = "fake_spv" });
    defer dev.destroyShader(fs);
    const pipe = try dev.createGraphicsPipeline(.{ .vertex_shader = vs, .fragment_shader = fs });
    defer dev.destroyGraphicsPipeline(pipe);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    const sc = (try dev.acquireSwapchain(&cmd, &win)).?;
    try std.testing.expectEqual(@as(u32, 640), sc.width);

    var cp = try dev.beginCopyPass(&cmd);
    try cp.uploadBuffer(vb, 0, &[_]u8{ 1, 2, 3, 4 });
    cp.end();

    const color_atts = [_]types.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &color_atts });
    rp.bindPipeline(pipe);
    rp.drawIndexed(36, 4, 0, 0, 0);
    rp.end();

    try dev.submit(&cmd);

    const stats = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 1), stats.render_passes);
    try std.testing.expectEqual(@as(u32, 1), stats.draw_calls);
    try std.testing.expectEqual(@as(u32, 4), stats.instances);
    try std.testing.expectEqual(@as(u32, 48), stats.triangles);
    try std.testing.expectEqual(@as(usize, 4), stats.upload_bytes);
}

test "NullDevice supports samplers, MSAA resolve, depth/stencil, and timed submit" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const smp = try dev.createSampler(.{ .min_filter = .linear, .mag_filter = .linear });
    defer dev.destroySampler(smp);

    const msaa_tex = try dev.createTexture(.{
        .width = 640,
        .height = 480,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
        .sample_count = .x4,
    });
    defer dev.destroyTexture(msaa_tex);

    const resolved_tex = try dev.createTexture(.{
        .width = 640,
        .height = 480,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    defer dev.destroyTexture(resolved_tex);

    const ds_tex = try dev.createTexture(.{
        .width = 640,
        .height = 480,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
        .sample_count = .x4,
    });
    defer dev.destroyTexture(ds_tex);

    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    dev.pushDebugGroup(&cmd, "hdr_msaa");

    const color_atts = [_]types.ColorAttachment{.{
        .target = .{ .texture = msaa_tex },
        .resolve_target = .{ .texture = resolved_tex },
        .store_op = .resolve,
    }};
    var rp = try dev.beginRenderPass(&cmd, .{
        .color_attachments = &color_atts,
        .depth_attachment = .{
            .use_default_depth = false,
            .texture = ds_tex,
            .stencil_load_op = .clear,
            .clear_stencil = 1,
        },
    });
    rp.setStencilReference(1);
    rp.bindFragmentSamplers(0, &.{.{ .texture = resolved_tex, .sampler = smp }});
    rp.end();
    dev.popDebugGroup(&cmd);

    try dev.submitTimed(&cmd, std.testing.io);
    try std.testing.expectEqual(@as(u64, 1), dev.gpuTimingStats().completed_gpu_frames);
    try std.testing.expect(dev.gpuTimingStats().last_gpu_frame_ns > 0);
}

test "NullDevice uploadTexture validates bounds, format, and pixel byte size" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const tex = try dev.createTexture(.{
        .width = 4,
        .height = 4,
        .format = .rgba8_unorm,
        .usage = .{ .sampler = true },
    });
    defer dev.destroyTexture(tex);

    const depth_tex = try dev.createTexture(.{
        .width = 4,
        .height = 4,
        .format = .d32_float,
        .usage = .{ .depth_stencil_target = true },
    });
    defer dev.destroyTexture(depth_tex);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);

    const valid_pixels: [16]u8 = @splat(255);
    try cp.uploadTexture(tex, .{ .x = 1, .y = 1, .width = 2, .height = 2 }, &valid_pixels);
    try std.testing.expectEqual(@as(usize, 16), dev.frameCounters().upload_bytes);
    try std.testing.expectEqual(@as(u64, 0), dev.cycled_texture_uploads);

    const full_pixels: [64]u8 = @splat(255);
    try cp.uploadTexture(tex, .{ .width = 4, .height = 4, .cycle = true }, &full_pixels);
    try std.testing.expectEqual(@as(u64, 1), dev.cycled_texture_uploads);

    const vb = try dev.createBuffer(.{ .size = 64, .usage = .{ .vertex = true } });
    defer dev.destroyBuffer(vb);
    try cp.uploadBuffer(vb, 0, valid_pixels[0..8]);
    try std.testing.expectEqual(@as(u64, 0), dev.cycled_buffer_uploads);
    try cp.uploadBufferWithCycle(vb, 0, valid_pixels[0..8], true);
    try std.testing.expectEqual(@as(u64, 1), dev.cycled_buffer_uploads);

    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(tex, .{ .x = 3, .y = 0, .width = 2, .height = 2 }, &valid_pixels));
    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(tex, .{ .width = 2, .height = 2 }, valid_pixels[0..8]));
    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(depth_tex, .{ .width = 2, .height = 2 }, &valid_pixels));

    cp.end();
    try dev.submit(&cmd);
}

test "NullDevice supports MRT and depth-only pipelines, mip-level upload bounds, and >8 bindings without truncation" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    // All-null shader desc must return UnsupportedShaderFormat (matching Sdl3Device)
    try std.testing.expectError(types.Error.UnsupportedShaderFormat, dev.createShader(.{ .stage = .vertex }));

    const vs = try dev.createShader(.{ .stage = .vertex, .spirv = "vs" });
    defer dev.destroyShader(vs);
    const fs = try dev.createShader(.{ .stage = .fragment, .spirv = "fs" });
    defer dev.destroyShader(fs);

    // Depth-only pipeline via color_format = null and via color_targets = &.{}
    const depth_pipe_a = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .color_format = null,
        .depth_format = .d32_float,
    });
    defer dev.destroyGraphicsPipeline(depth_pipe_a);
    try std.testing.expectEqual(@as(u8, 0), dev.pipelines.getConst(depth_pipe_a).?.color_target_count);
    try std.testing.expect(dev.pipelines.getConst(depth_pipe_a).?.has_depth_target);

    const depth_pipe_b = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .color_targets = &.{},
        .depth_format = .d24_unorm_s8_uint,
    });
    defer dev.destroyGraphicsPipeline(depth_pipe_b);
    try std.testing.expectEqual(@as(u8, 0), dev.pipelines.getConst(depth_pipe_b).?.color_target_count);

    // MRT pipeline with 3 color targets
    const mrt_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .color_targets = &.{
            .{ .format = .rgba16_float, .blend_mode = .opaque_solid },
            .{ .format = .rgba8_unorm, .blend_mode = .alpha_blend },
            .{ .format = .r32_float, .blend_mode = .opaque_solid },
        },
        .depth_format = .d32_float,
    });
    defer dev.destroyGraphicsPipeline(mrt_pipe);
    try std.testing.expectEqual(@as(u8, 3), dev.pipelines.getConst(mrt_pipe).?.color_target_count);

    // >4 color targets must fail cleanly instead of silently truncating
    try std.testing.expectError(types.Error.ResourceCreationFailed, dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .color_targets = &.{ .{}, .{}, .{}, .{}, .{} },
    }));

    // >8 vertex buffers must fail cleanly instead of silently truncating
    var too_many_vbs: [9]types.VertexBufferLayout = undefined;
    for (&too_many_vbs, 0..) |*l, i| l.* = .{ .slot = @intCast(i), .stride = 16 };
    try std.testing.expectError(types.Error.ResourceCreationFailed, dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_buffers = &too_many_vbs,
    }));

    // Mipmapped texture upload validates against mip dimensions (16x16 mip 2 => 4x4)
    const mip_tex = try dev.createTexture(.{
        .width = 16,
        .height = 16,
        .mip_levels = 4,
        .format = .rgba8_unorm,
        .usage = .{ .sampler = true },
    });
    defer dev.destroyTexture(mip_tex);

    const smp = try dev.createSampler(.{});
    defer dev.destroySampler(smp);

    const vb = try dev.createBuffer(.{ .size = 64, .usage = .{ .vertex = true } });
    defer dev.destroyBuffer(vb);

    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var cp = try dev.beginCopyPass(&cmd);
    const mip2_pixels: [4 * 4 * 4]u8 = @splat(0xFF);
    try cp.uploadTexture(mip_tex, .{ .mip_level = 2, .width = 4, .height = 4 }, &mip2_pixels);
    // 8x4 exceeds mip 2 (4x4) even though <= base 16x16
    const too_big_mip2: [8 * 4 * 4]u8 = @splat(0xFF);
    try std.testing.expectError(
        types.Error.UploadFailed,
        cp.uploadTexture(mip_tex, .{ .mip_level = 2, .width = 8, .height = 4 }, &too_big_mip2),
    );
    // Overflowing offset + len in buffer upload must fail safely
    try std.testing.expectError(types.Error.UploadFailed, cp.uploadBuffer(vb, std.math.maxInt(u32), &[_]u8{1}));
    cp.end();

    // >4 color attachments in beginRenderPass must fail cleanly
    const five_atts = [_]types.ColorAttachment{ .{}, .{}, .{}, .{}, .{} };
    try std.testing.expectError(types.Error.PassFailed, dev.beginRenderPass(&cmd, .{ .color_attachments = &five_atts }));

    // Depth-only pass with 0 color attachments & valid custom depth texture
    const custom_depth = try dev.createTexture(.{
        .width = 640,
        .height = 480,
        .format = .d32_float,
        .usage = .{ .depth_stencil_target = true },
    });
    defer dev.destroyTexture(custom_depth);
    var rp = try dev.beginRenderPass(&cmd, .{
        .color_attachments = &.{},
        .depth_attachment = .{ .use_default_depth = false, .texture = custom_depth },
    });

    // Binding 10 vertex buffers and 10 samplers succeeds without truncation to 8
    const vb_bindings: [10]types.BufferBinding = @splat(.{ .buffer = vb });
    rp.bindVertexBuffers(0, &vb_bindings);
    try std.testing.expectEqual(@as(usize, 10), rp.last_vertex_buffer_count);

    const smp_bindings: [10]types.TextureSamplerBinding = @splat(.{ .texture = mip_tex, .sampler = smp });
    rp.bindFragmentSamplers(0, &smp_bindings);
    try std.testing.expectEqual(@as(usize, 10), rp.last_fragment_sampler_count);

    // Invalid handle in a binding slice is detected and logged (no silent drop)
    var bad_vb_bindings = vb_bindings;
    bad_vb_bindings[9].buffer = .invalid;
    rp.bindVertexBuffers(0, &bad_vb_bindings);
    try std.testing.expectEqual(@as(u64, 1), dev.invalid_bind_attempts);

    rp.end();
    try dev.submit(&cmd);
}
