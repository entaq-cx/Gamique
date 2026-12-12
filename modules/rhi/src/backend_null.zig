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
};

pub const CopyPass = struct {
    device: *NullDevice,

    pub fn uploadBuffer(self: *CopyPass, handle: types.BufferHandle, offset: u32, data: []const u8) types.Error!void {
        const rec = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (offset + data.len > rec.size) return types.Error.UploadFailed;
        self.device.counters.upload_bytes += data.len;
    }

    pub fn uploadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureUploadRegion,
        pixels: []const u8,
    ) types.Error!void {
        if (region.width == 0 or region.height == 0) return;
        const rec = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        const bpp = rec.format.bytesPerPixel() orelse return types.Error.UploadFailed;
        if (region.x + region.width > rec.width or region.y + region.height > rec.height) {
            return types.Error.UploadFailed;
        }
        const expected_bytes: usize = @as(usize, region.width) * @as(usize, region.height) * @as(usize, bpp);
        if (pixels.len < expected_bytes) return types.Error.UploadFailed;
        self.device.counters.upload_bytes += expected_bytes;
    }

    pub fn end(_: *CopyPass) void {}
};

pub const RenderPass = struct {
    device: *NullDevice,
    bound_pipeline: types.PipelineHandle = .invalid,

    pub fn bindPipeline(self: *RenderPass, pipeline: types.PipelineHandle) void {
        if (self.device.pipelines.isValid(pipeline)) {
            self.bound_pipeline = pipeline;
        }
    }

    pub fn setViewport(_: *RenderPass, _: types.Viewport) void {}
    pub fn setScissor(_: *RenderPass, _: types.Scissor) void {}
    pub fn setStencilReference(_: *RenderPass, _: u8) void {}
    pub fn bindVertexBuffers(_: *RenderPass, _: u32, _: []const types.BufferBinding) void {}
    pub fn bindIndexBuffer(_: *RenderPass, _: types.BufferBinding, _: types.IndexType) void {}
    pub fn bindFragmentSamplers(self: *RenderPass, _: u32, bindings: []const types.TextureSamplerBinding) void {
        for (bindings) |b| {
            _ = self.device.textures.isValid(b.texture);
            _ = self.device.samplers.isValid(b.sampler);
        }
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
        return self.buffers.insert(self.gpa, .{ .size = desc.size, .usage = desc.usage }) catch types.Error.OutOfMemory;
    }

    pub fn destroyBuffer(self: *NullDevice, handle: types.BufferHandle) void {
        _ = self.buffers.remove(self.gpa, handle);
    }

    pub fn createTexture(self: *NullDevice, desc: types.TextureDesc) types.Error!types.TextureHandle {
        return self.textures.insert(self.gpa, .{
            .width = desc.width,
            .height = desc.height,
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
        const len = if (desc.spirv) |s| s.len else if (desc.dxil) |d| d.len else if (desc.msl) |m| m.len else 0;
        return self.shaders.insert(self.gpa, .{ .stage = desc.stage, .code_len = len }) catch types.Error.OutOfMemory;
    }

    pub fn destroyShader(self: *NullDevice, handle: types.ShaderHandle) void {
        _ = self.shaders.remove(self.gpa, handle);
    }

    pub fn createGraphicsPipeline(self: *NullDevice, desc: types.GraphicsPipelineDesc) types.Error!types.PipelineHandle {
        if (!self.shaders.isValid(desc.vertex_shader) or !self.shaders.isValid(desc.fragment_shader)) {
            return types.Error.InvalidHandle;
        }
        return self.pipelines.insert(self.gpa, .{
            .topology = desc.topology,
            .depth_test = desc.depth_test,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyGraphicsPipeline(self: *NullDevice, handle: types.PipelineHandle) void {
        _ = self.pipelines.remove(self.gpa, handle);
    }

    pub fn beginCommandBuffer(self: *NullDevice) types.Error!CommandBuffer {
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
        cmd.submitted = true;
        self.submitted_frames += 1;
    }

    pub fn submitTimed(self: *NullDevice, cmd: *CommandBuffer, _: core.Io) types.Error!void {
        cmd.submitted = true;
        self.submitted_frames += 1;
        self.timing_stats.completed_gpu_frames += 1;
        self.timing_stats.last_gpu_frame_ns = 250_000;
    }

    pub fn cancel(_: *NullDevice, _: *CommandBuffer) void {}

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

    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(tex, .{ .x = 3, .y = 0, .width = 2, .height = 2 }, &valid_pixels));
    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(tex, .{ .width = 2, .height = 2 }, valid_pixels[0..8]));
    try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(depth_tex, .{ .width = 2, .height = 2 }, &valid_pixels));

    cp.end();
    try dev.submit(&cmd);
}
