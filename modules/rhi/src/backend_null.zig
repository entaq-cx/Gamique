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
    pub fn bindVertexBuffers(_: *RenderPass, _: u32, _: []const types.BufferBinding) void {}
    pub fn bindIndexBuffer(_: *RenderPass, _: types.BufferBinding, _: types.IndexType) void {}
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
    shaders: core.HandlePool(types.ShaderHandle.tag_type, ShaderRecord) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, PipelineRecord) = .{},
    counters: types.DrawCounters = .{},
    submitted_frames: u64 = 0,

    pub fn init(gpa: Allocator, _: *platform.MockWindow, _: types.DeviceConfig) types.Error!NullDevice {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *NullDevice) void {
        self.buffers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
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

    pub fn resetFrameCounters(self: *NullDevice) void {
        self.counters = .{};
    }

    pub fn frameCounters(self: *const NullDevice) types.DrawCounters {
        return self.counters;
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
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyTexture(self: *NullDevice, handle: types.TextureHandle) void {
        _ = self.textures.remove(self.gpa, handle);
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

    pub fn beginRenderPass(self: *NullDevice, _: *CommandBuffer, _: types.RenderPassDesc) types.Error!RenderPass {
        self.counters.render_passes += 1;
        return .{ .device = self };
    }

    pub fn submit(self: *NullDevice, cmd: *CommandBuffer) types.Error!void {
        cmd.submitted = true;
        self.submitted_frames += 1;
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
