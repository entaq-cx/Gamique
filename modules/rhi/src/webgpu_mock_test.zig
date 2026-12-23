//! Mock C-ABI runtime tests for `WebGpuDevice` verifying:
//! - OOM `errdefer` rollback releases WebGPU handles with zero leaks
//! - Regular vs comparison sampler descriptors & NaN/inf anisotropy clamping
//! - Swapchain texture acquisition status checking, release on submit/cancel, and conditional present
//! - MSAA `resolve_target` and `depth_stencil_attachment` forwarding in `beginRenderPass`

const std = @import("std");
const rhi = @import("gamique_rhi");
const platform = @import("gamique_platform");
const wgpu = rhi.backend_webgpu.wgpu;

const MockState = struct {
    instances: i32 = 0,
    surfaces: i32 = 0,
    devices: i32 = 0,
    queues: i32 = 0,
    buffers: i32 = 0,
    textures: i32 = 0,
    views: i32 = 0,
    samplers: i32 = 0,
    shaders: i32 = 0,
    encoders: i32 = 0,
    cmd_buffers: i32 = 0,
    render_passes: i32 = 0,
    present_calls: u32 = 0,
    last_sampler_compare: wgpu.WGPUCompareFunction = .never,
    last_sampler_aniso: u16 = 0,
    last_has_resolve_target: bool = false,
    last_has_depth_attachment: bool = false,
    last_stencil_load_op: wgpu.WGPULoadOp = .load,
    mock_surface_status: wgpu.WGPUSurfaceGetCurrentTextureStatus = .success_optimal,
};

var g_mock: MockState = .{};

var dummy_instance: u8 = 1;
var dummy_surface: u8 = 2;
var dummy_device: u8 = 3;
var dummy_queue: u8 = 4;
var dummy_buffer: u8 = 5;
var dummy_texture: u8 = 6;
var dummy_view: u8 = 7;
var dummy_sampler: u8 = 8;
var dummy_shader: u8 = 9;
var dummy_encoder: u8 = 10;
var dummy_cmd_buffer: u8 = 11;
var dummy_render_pass: u8 = 12;
var dummy_compute_pass: u8 = 13;

export fn wgpuCreateInstance(_: ?*const wgpu.WGPUInstanceDescriptor) callconv(.c) ?wgpu.WGPUInstance {
    g_mock.instances += 1;
    return @ptrCast(&dummy_instance);
}
export fn wgpuInstanceRelease(_: wgpu.WGPUInstance) callconv(.c) void {
    g_mock.instances -= 1;
}
export fn wgpuInstanceCreateSurface(_: wgpu.WGPUInstance, _: *const wgpu.WGPUSurfaceDescriptor) callconv(.c) ?wgpu.WGPUSurface {
    g_mock.surfaces += 1;
    return @ptrCast(&dummy_surface);
}
export fn wgpuSurfaceConfigure(_: wgpu.WGPUSurface, _: *const wgpu.WGPUSurfaceConfiguration) callconv(.c) void {}
export fn wgpuSurfaceGetCurrentTexture(_: wgpu.WGPUSurface, st: *wgpu.WGPUSurfaceTexture) callconv(.c) void {
    g_mock.textures += 1;
    st.texture = @ptrCast(&dummy_texture);
    st.status = g_mock.mock_surface_status;
}
export fn wgpuSurfacePresent(_: wgpu.WGPUSurface) callconv(.c) wgpu.WGPUStatus {
    g_mock.present_calls += 1;
    return .success;
}
export fn wgpuSurfaceRelease(_: wgpu.WGPUSurface) callconv(.c) void {
    g_mock.surfaces -= 1;
}
export fn wgpuDeviceGetQueue(_: wgpu.WGPUDevice) callconv(.c) ?wgpu.WGPUQueue {
    g_mock.queues += 1;
    return @ptrCast(&dummy_queue);
}
export fn wgpuDeviceCreateBuffer(_: wgpu.WGPUDevice, _: *const wgpu.WGPUBufferDescriptor) callconv(.c) ?wgpu.WGPUBuffer {
    g_mock.buffers += 1;
    return @ptrCast(&dummy_buffer);
}
export fn wgpuDeviceCreateTexture(_: wgpu.WGPUDevice, _: *const wgpu.WGPUTextureDescriptor) callconv(.c) ?wgpu.WGPUTexture {
    g_mock.textures += 1;
    return @ptrCast(&dummy_texture);
}
export fn wgpuDeviceCreateSampler(_: wgpu.WGPUDevice, desc: *const wgpu.WGPUSamplerDescriptor) callconv(.c) ?wgpu.WGPUSampler {
    g_mock.samplers += 1;
    g_mock.last_sampler_compare = desc.compare;
    g_mock.last_sampler_aniso = desc.max_anisotropy;
    return @ptrCast(&dummy_sampler);
}
export fn wgpuDeviceCreateShaderModule(_: wgpu.WGPUDevice, _: *const wgpu.WGPUShaderModuleDescriptor) callconv(.c) ?wgpu.WGPUShaderModule {
    g_mock.shaders += 1;
    return @ptrCast(&dummy_shader);
}
export fn wgpuDeviceCreateCommandEncoder(_: wgpu.WGPUDevice, _: ?*const wgpu.WGPUCommandEncoderDescriptor) callconv(.c) ?wgpu.WGPUCommandEncoder {
    g_mock.encoders += 1;
    return @ptrCast(&dummy_encoder);
}
export fn wgpuDeviceRelease(_: wgpu.WGPUDevice) callconv(.c) void {
    g_mock.devices -= 1;
}
export fn wgpuQueueWriteBuffer(_: wgpu.WGPUQueue, _: wgpu.WGPUBuffer, _: u64, _: *const anyopaque, _: usize) callconv(.c) void {}
export fn wgpuQueueWriteTexture(_: wgpu.WGPUQueue, _: *const wgpu.WGPUTexelCopyTextureInfo, _: *const anyopaque, _: usize, _: *const wgpu.WGPUTexelCopyBufferLayout, _: *const wgpu.WGPUExtent3D) callconv(.c) void {}
export fn wgpuQueueSubmit(_: wgpu.WGPUQueue, _: usize, _: [*]const wgpu.WGPUCommandBuffer) callconv(.c) void {}
export fn wgpuQueueRelease(_: wgpu.WGPUQueue) callconv(.c) void {
    g_mock.queues -= 1;
}
export fn wgpuBufferRelease(_: wgpu.WGPUBuffer) callconv(.c) void {
    g_mock.buffers -= 1;
}
export fn wgpuTextureCreateView(_: wgpu.WGPUTexture, _: ?*const anyopaque) callconv(.c) ?wgpu.WGPUTextureView {
    g_mock.views += 1;
    return @ptrCast(&dummy_view);
}
export fn wgpuTextureViewRelease(_: wgpu.WGPUTextureView) callconv(.c) void {
    g_mock.views -= 1;
}
export fn wgpuTextureRelease(_: wgpu.WGPUTexture) callconv(.c) void {
    g_mock.textures -= 1;
}
export fn wgpuSamplerRelease(_: wgpu.WGPUSampler) callconv(.c) void {
    g_mock.samplers -= 1;
}
export fn wgpuShaderModuleRelease(_: wgpu.WGPUShaderModule) callconv(.c) void {
    g_mock.shaders -= 1;
}
export fn wgpuRenderPipelineRelease(_: wgpu.WGPURenderPipeline) callconv(.c) void {}
export fn wgpuComputePipelineRelease(_: wgpu.WGPUComputePipeline) callconv(.c) void {}
export fn wgpuCommandEncoderBeginRenderPass(_: wgpu.WGPUCommandEncoder, desc: *const wgpu.WGPURenderPassDescriptor) callconv(.c) ?wgpu.WGPURenderPassEncoder {
    g_mock.render_passes += 1;
    if (desc.color_attachment_count > 0) {
        if (desc.color_attachments) |atts| {
            g_mock.last_has_resolve_target = atts[0].resolve_target != null;
        }
    } else {
        g_mock.last_has_resolve_target = false;
    }
    if (desc.depth_stencil_attachment) |da| {
        g_mock.last_has_depth_attachment = da.view != null;
        g_mock.last_stencil_load_op = da.stencil_load_op;
    } else {
        g_mock.last_has_depth_attachment = false;
        g_mock.last_stencil_load_op = .undefined;
    }
    return @ptrCast(&dummy_render_pass);
}
export fn wgpuCommandEncoderBeginComputePass(_: wgpu.WGPUCommandEncoder, _: ?*const wgpu.WGPUComputePassDescriptor) callconv(.c) ?wgpu.WGPUComputePassEncoder {
    return @ptrCast(&dummy_compute_pass);
}
export fn wgpuCommandEncoderPushDebugGroup(_: wgpu.WGPUCommandEncoder, _: wgpu.WGPUStringView) callconv(.c) void {}
export fn wgpuCommandEncoderPopDebugGroup(_: wgpu.WGPUCommandEncoder) callconv(.c) void {}
export fn wgpuCommandEncoderFinish(_: wgpu.WGPUCommandEncoder, _: ?*const anyopaque) callconv(.c) ?wgpu.WGPUCommandBuffer {
    g_mock.cmd_buffers += 1;
    return @ptrCast(&dummy_cmd_buffer);
}
export fn wgpuCommandEncoderRelease(_: wgpu.WGPUCommandEncoder) callconv(.c) void {
    g_mock.encoders -= 1;
}
export fn wgpuCommandBufferRelease(_: wgpu.WGPUCommandBuffer) callconv(.c) void {
    g_mock.cmd_buffers -= 1;
}
export fn wgpuRenderPassEncoderSetPipeline(_: wgpu.WGPURenderPassEncoder, _: wgpu.WGPURenderPipeline) callconv(.c) void {}
export fn wgpuRenderPassEncoderSetViewport(_: wgpu.WGPURenderPassEncoder, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) callconv(.c) void {}
export fn wgpuRenderPassEncoderSetScissorRect(_: wgpu.WGPURenderPassEncoder, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn wgpuRenderPassEncoderSetStencilReference(_: wgpu.WGPURenderPassEncoder, _: u32) callconv(.c) void {}
export fn wgpuRenderPassEncoderSetVertexBuffer(_: wgpu.WGPURenderPassEncoder, _: u32, _: wgpu.WGPUBuffer, _: u64, _: u64) callconv(.c) void {}
export fn wgpuRenderPassEncoderSetIndexBuffer(_: wgpu.WGPURenderPassEncoder, _: wgpu.WGPUBuffer, _: wgpu.WGPUIndexFormat, _: u64, _: u64) callconv(.c) void {}
export fn wgpuRenderPassEncoderDraw(_: wgpu.WGPURenderPassEncoder, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn wgpuRenderPassEncoderDrawIndexed(_: wgpu.WGPURenderPassEncoder, _: u32, _: u32, _: u32, _: i32, _: u32) callconv(.c) void {}
export fn wgpuRenderPassEncoderDrawIndirect(_: wgpu.WGPURenderPassEncoder, _: wgpu.WGPUBuffer, _: u64) callconv(.c) void {}
export fn wgpuRenderPassEncoderDrawIndexedIndirect(_: wgpu.WGPURenderPassEncoder, _: wgpu.WGPUBuffer, _: u64) callconv(.c) void {}
export fn wgpuRenderPassEncoderEnd(_: wgpu.WGPURenderPassEncoder) callconv(.c) void {}
export fn wgpuRenderPassEncoderRelease(_: wgpu.WGPURenderPassEncoder) callconv(.c) void {
    g_mock.render_passes -= 1;
}
export fn wgpuComputePassEncoderSetPipeline(_: wgpu.WGPUComputePassEncoder, _: wgpu.WGPUComputePipeline) callconv(.c) void {}
export fn wgpuComputePassEncoderDispatchWorkgroups(_: wgpu.WGPUComputePassEncoder, _: u32, _: u32, _: u32) callconv(.c) void {}
export fn wgpuComputePassEncoderDispatchWorkgroupsIndirect(_: wgpu.WGPUComputePassEncoder, _: wgpu.WGPUBuffer, _: u64) callconv(.c) void {}
export fn wgpuComputePassEncoderEnd(_: wgpu.WGPUComputePassEncoder) callconv(.c) void {}
export fn wgpuComputePassEncoderRelease(_: wgpu.WGPUComputePassEncoder) callconv(.c) void {}

export fn emscripten_set_main_loop_arg(_: *const fn (?*anyopaque) callconv(.c) void, _: ?*anyopaque, _: c_int, _: c_int) callconv(.c) void {}
export fn emscripten_cancel_main_loop() callconv(.c) void {}

test "WebGpuDevice sampler validation, OOM rollback, swapchain lifecycle, and render pass attachments" {
    g_mock = .{};

    var win = try platform.web.WebWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    // 1. OOM rollback releases native WebGPU handles for all create* paths.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        var dev = try rhi.backend_webgpu.WebGpuDevice.init(failing.allocator(), &win, .{});
        dev.raw = @ptrCast(&dummy_device);
        g_mock.devices += 1;
        dev.queue = @ptrCast(&dummy_queue);
        g_mock.queues += 1;

        try std.testing.expectError(rhi.Error.OutOfMemory, dev.createBuffer(.{ .size = 64, .usage = .{ .vertex = true } }));
        try std.testing.expectEqual(@as(i32, 0), g_mock.buffers);

        try std.testing.expectError(rhi.Error.OutOfMemory, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));
        try std.testing.expectEqual(@as(i32, 0), g_mock.textures);
        try std.testing.expectEqual(@as(i32, 0), g_mock.views);

        try std.testing.expectError(rhi.Error.OutOfMemory, dev.createSampler(.{}));
        try std.testing.expectEqual(@as(i32, 0), g_mock.samplers);

        try std.testing.expectError(rhi.Error.OutOfMemory, dev.createShader(.{ .stage = .vertex, .wgsl = "@vertex fn main() {}" }));
        try std.testing.expectEqual(@as(i32, 0), g_mock.shaders);

        dev.deinit();
        try std.testing.expectEqual(@as(i32, 0), g_mock.instances);
        try std.testing.expectEqual(@as(i32, 0), g_mock.surfaces);
        try std.testing.expectEqual(@as(i32, 0), g_mock.devices);
        try std.testing.expectEqual(@as(i32, 0), g_mock.queues);
    }

    // 2. Normal lifecycle: samplers, swapchain status, present gating, resolve_target, depth/stencil.
    {
        var dev = try rhi.backend_webgpu.WebGpuDevice.init(std.testing.allocator, &win, .{});
        dev.raw = @ptrCast(&dummy_device);
        g_mock.devices += 1;
        dev.queue = @ptrCast(&dummy_queue);
        g_mock.queues += 1;
        defer dev.deinit();

        const s_reg = try dev.createSampler(.{
            .enable_anisotropy = true,
            .max_anisotropy = std.math.nan(f32),
        });
        try std.testing.expectEqual(wgpu.WGPUCompareFunction.undefined, g_mock.last_sampler_compare);
        try std.testing.expectEqual(@as(u16, 1), g_mock.last_sampler_aniso);
        dev.destroySampler(s_reg);

        const s_cmp = try dev.createSampler(.{ .compare_op = .less_or_equal });
        try std.testing.expectEqual(wgpu.WGPUCompareFunction.less_equal, g_mock.last_sampler_compare);
        dev.destroySampler(s_cmp);

        // Upload-only command buffer must NOT present!
        var upload_cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&upload_cmd);
        cp.end();
        try dev.submit(&upload_cmd);
        try std.testing.expectEqual(@as(u32, 0), g_mock.present_calls);

        // Outdated surface texture is released and returns null.
        g_mock.mock_surface_status = .outdated;
        var outdated_cmd = try dev.beginCommandBuffer();
        const sc_outdated = try dev.acquireSwapchain(&outdated_cmd, &win);
        try std.testing.expect(sc_outdated == null);
        try std.testing.expect(!outdated_cmd.acquired_swapchain);
        try std.testing.expectEqual(@as(i32, 0), g_mock.textures);
        try dev.submit(&outdated_cmd);
        try std.testing.expectEqual(@as(u32, 0), g_mock.present_calls);

        // Valid swapchain acquire + MSAA resolve + depth-only texture (stencil_load_op == .undefined).
        g_mock.mock_surface_status = .success_optimal;
        const depth_only = try dev.createTexture(.{
            .width = 640,
            .height = 480,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true },
        });
        const depth_stencil = try dev.createTexture(.{
            .width = 640,
            .height = 480,
            .format = .d24_unorm_s8_uint,
            .usage = .{ .depth_stencil_target = true },
        });
        const msaa_color = try dev.createTexture(.{
            .width = 640,
            .height = 480,
            .format = .bgra8_unorm,
            .usage = .{ .color_target = true },
            .sample_count = .x4,
        });

        var cmd = try dev.beginCommandBuffer();
        const sc = (try dev.acquireSwapchain(&cmd, &win)).?;
        try std.testing.expect(sc.texture != null);
        try std.testing.expect(cmd.acquired_swapchain);
        try std.testing.expectEqual(@as(i32, 4), g_mock.textures);

        var rp1 = try dev.beginRenderPass(&cmd, .{
            .color_attachments = &.{.{
                .target = .{ .texture = msaa_color },
                .resolve_target = .swapchain,
                .load_op = .clear,
                .store_op = .resolve,
            }},
            .depth_attachment = .{
                .use_default_depth = false,
                .texture = depth_only,
                .load_op = .clear,
                .stencil_load_op = .clear,
            },
        });
        rp1.end();
        try std.testing.expect(g_mock.last_has_resolve_target);
        try std.testing.expect(g_mock.last_has_depth_attachment);
        try std.testing.expectEqual(wgpu.WGPULoadOp.undefined, g_mock.last_stencil_load_op);

        var rp2 = try dev.beginRenderPass(&cmd, .{
            .color_attachments = &.{.{
                .target = .swapchain,
                .load_op = .load,
                .store_op = .store,
            }},
            .depth_attachment = .{
                .use_default_depth = false,
                .texture = depth_stencil,
                .load_op = .clear,
                .stencil_load_op = .clear,
            },
        });
        rp2.end();
        try std.testing.expect(!g_mock.last_has_resolve_target);
        try std.testing.expect(g_mock.last_has_depth_attachment);
        try std.testing.expectEqual(wgpu.WGPULoadOp.clear, g_mock.last_stencil_load_op);

        try dev.submit(&cmd);
        try std.testing.expectEqual(@as(u32, 1), g_mock.present_calls);
        try std.testing.expectEqual(@as(i32, 3), g_mock.textures); // swapchain texture released!
        try std.testing.expectEqual(@as(i32, 3), g_mock.views); // swapchain view released!
        try std.testing.expectEqual(@as(i32, 0), g_mock.encoders);
        try std.testing.expectEqual(@as(i32, 0), g_mock.cmd_buffers);

        // cancel() also releases swapchain texture & view with 0 extra presents.
        var cancel_cmd = try dev.beginCommandBuffer();
        _ = (try dev.acquireSwapchain(&cancel_cmd, &win)).?;
        dev.cancel(&cancel_cmd);
        try std.testing.expectEqual(@as(u32, 1), g_mock.present_calls);
        try std.testing.expectEqual(@as(i32, 3), g_mock.textures);
        try std.testing.expectEqual(@as(i32, 3), g_mock.views);
        try std.testing.expectEqual(@as(i32, 0), g_mock.encoders);

        // Texture descriptor validation matches NullDevice.
        try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .mip_levels = 0,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));
        try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .layer_count = 0,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));
        try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .texture_type = .cube,
            .layer_count = 4,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));
        try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .texture_type = .cube_array,
            .layer_count = 3,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));
        try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createTexture(.{
            .width = 4,
            .height = 4,
            .texture_type = .cube_array,
            .layer_count = 7,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
        }));

        // Exceeding max_color_targets returns PassFailed instead of truncating.
        var too_many_colors: [rhi.max_color_targets + 1]rhi.ColorAttachment = undefined;
        for (&too_many_colors) |*c| c.* = .{ .target = .swapchain };
        var err_cmd = try dev.beginCommandBuffer();
        try std.testing.expectError(rhi.Error.PassFailed, dev.beginRenderPass(&err_cmd, .{
            .color_attachments = &too_many_colors,
        }));
        dev.cancel(&err_cmd);

        // use_default_depth = true lazily creates, binds, resizes, and releases default depth texture.
        var def_cmd = try dev.beginCommandBuffer();
        _ = (try dev.acquireSwapchain(&def_cmd, &win)).?;
        var def_rp = try dev.beginRenderPass(&def_cmd, .{
            .color_attachments = &.{.{ .target = .swapchain }},
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear },
        });
        def_rp.end();
        try std.testing.expect(g_mock.last_has_depth_attachment);
        try std.testing.expectEqual(@as(i32, 5), g_mock.textures); // 3 user + swapchain + default_depth
        try std.testing.expectEqual(@as(i32, 5), g_mock.views);
        try dev.submit(&def_cmd);
        try std.testing.expectEqual(@as(i32, 4), g_mock.textures); // 3 user + default_depth

        // Resize replaces default depth without leaking.
        win.notifyResize(800, 600, 1.0);
        var res_cmd = try dev.beginCommandBuffer();
        _ = (try dev.acquireSwapchain(&res_cmd, &win)).?;
        var res_rp = try dev.beginRenderPass(&res_cmd, .{
            .color_attachments = &.{.{ .target = .swapchain }},
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear },
        });
        res_rp.end();
        try std.testing.expect(g_mock.last_has_depth_attachment);
        try std.testing.expectEqual(@as(i32, 5), g_mock.textures);
        try std.testing.expectEqual(@as(i32, 5), g_mock.views);
        try dev.submit(&res_cmd);
        try std.testing.expectEqual(@as(i32, 4), g_mock.textures);

        // Multi-window claiming tracks windows accurately and rejects unclaimed windows.
        var win2 = try platform.web.WebWindow.init(.{ .width = 320, .height = 240 });
        defer win2.deinit();
        try std.testing.expectEqual(@as(usize, 1), dev.claimedWindowCount());
        var unclaim_cmd = try dev.beginCommandBuffer();
        try std.testing.expectError(rhi.Error.SwapchainAcquireFailed, dev.acquireSwapchainFor(&unclaim_cmd, &win2));
        dev.cancel(&unclaim_cmd);

        try dev.claimWindow(&win2);
        try std.testing.expectEqual(@as(usize, 2), dev.claimedWindowCount());
        var w2_cmd = try dev.beginCommandBuffer();
        _ = (try dev.acquireSwapchainFor(&w2_cmd, &win2)).?;
        var w2_rp = try dev.beginRenderPass(&w2_cmd, .{
            .color_attachments = &.{.{ .target = .swapchain }},
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear },
        });
        w2_rp.end();
        try std.testing.expect(g_mock.last_has_depth_attachment);
        try std.testing.expectEqual(@as(i32, 6), g_mock.textures); // 3 user + w1 depth + w2 depth + swapchain
        try dev.submit(&w2_cmd);
        dev.releaseWindow(&win2);
        try std.testing.expectEqual(@as(usize, 1), dev.claimedWindowCount());
        try std.testing.expectEqual(@as(i32, 4), g_mock.textures); // w2 depth released

        // Releasing a secondary window between acquire and beginRenderPass fails cleanly without touching slot 0.
        try dev.claimWindow(&win2);
        var released_cmd = try dev.beginCommandBuffer();
        _ = (try dev.acquireSwapchainFor(&released_cmd, &win2)).?;
        dev.releaseWindow(&win2);
        const w1_depth_tex_before = dev.claimed_windows[0].depth_tex;
        const w1_depth_w_before = dev.claimed_windows[0].depth_width;
        try std.testing.expectError(rhi.Error.PassFailed, dev.beginRenderPass(&released_cmd, .{
            .color_attachments = &.{.{ .target = .swapchain }},
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear },
        }));
        try std.testing.expectEqual(w1_depth_tex_before, dev.claimed_windows[0].depth_tex);
        try std.testing.expectEqual(w1_depth_w_before, dev.claimed_windows[0].depth_width);
        dev.cancel(&released_cmd);
        try std.testing.expectEqual(@as(i32, 4), g_mock.textures);
        try std.testing.expectEqual(@as(i32, 4), g_mock.views);

        // use_default_depth = true with no acquired swapchain and unclaimed slot 0 fails cleanly with no leaks.
        dev.releaseWindow(&win);
        try std.testing.expectEqual(@as(usize, 0), dev.claimedWindowCount());
        try std.testing.expectEqual(@as(i32, 3), g_mock.textures); // w1 depth released
        var no_sc_cmd = try dev.beginCommandBuffer();
        try std.testing.expectError(rhi.Error.PassFailed, dev.beginRenderPass(&no_sc_cmd, .{
            .color_attachments = &.{},
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear },
        }));
        dev.cancel(&no_sc_cmd);
        try std.testing.expectEqual(@as(i32, 3), g_mock.textures);
        try std.testing.expectEqual(@as(i32, 3), g_mock.views);

        dev.destroyTexture(msaa_color);
        dev.destroyTexture(depth_stencil);
        dev.destroyTexture(depth_only);
    }

    try std.testing.expectEqual(@as(i32, 0), g_mock.instances);
    try std.testing.expectEqual(@as(i32, 0), g_mock.surfaces);
    try std.testing.expectEqual(@as(i32, 0), g_mock.devices);
    try std.testing.expectEqual(@as(i32, 0), g_mock.queues);
    try std.testing.expectEqual(@as(i32, 0), g_mock.buffers);
    try std.testing.expectEqual(@as(i32, 0), g_mock.textures);
    try std.testing.expectEqual(@as(i32, 0), g_mock.views);
    try std.testing.expectEqual(@as(i32, 0), g_mock.samplers);
    try std.testing.expectEqual(@as(i32, 0), g_mock.shaders);
    try std.testing.expectEqual(@as(i32, 0), g_mock.encoders);
    try std.testing.expectEqual(@as(i32, 0), g_mock.cmd_buffers);
    try std.testing.expectEqual(@as(i32, 0), g_mock.render_passes);
}

test "WebGpuDevice validates pipeline limits, compute pass storage handles, and generateMipmaps" {
    var win = try platform.web.WebWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.backend_webgpu.WebGpuDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const vs = try dev.createShader(.{ .stage = .vertex, .wgsl = "@vertex fn main() -> @builtin(position) vec4f { return vec4f(0); }" });
    defer dev.destroyShader(vs);
    const fs = try dev.createShader(.{ .stage = .fragment, .wgsl = "@fragment fn main() -> @location(0) vec4f { return vec4f(1); }" });
    defer dev.destroyShader(fs);

    const too_many_vbs: [rhi.max_vertex_buffers + 1]rhi.VertexBufferLayout = @splat(.{ .slot = 0, .stride = 16 });
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_buffers = &too_many_vbs,
    }));

    const too_many_attrs: [rhi.max_vertex_attributes + 1]rhi.VertexAttribute = @splat(.{ .location = 0, .buffer_slot = 0, .format = .float4, .offset = 0 });
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_attributes = &too_many_attrs,
    }));

    const too_many_targets: [rhi.max_color_targets + 1]rhi.ColorTargetDesc = @splat(.{});
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .color_targets = &too_many_targets,
    }));

    var cmd = try dev.beginCommandBuffer();
    defer dev.cancel(&cmd);

    try std.testing.expectError(rhi.Error.InvalidHandle, dev.generateMipmaps(&cmd, .invalid));

    const bad_st = [_]rhi.StorageTextureRWBinding{.{ .texture = .invalid }};
    try std.testing.expectError(rhi.Error.InvalidHandle, dev.beginComputePass(&cmd, .{ .storage_textures = &bad_st }));

    const bad_sb = [_]rhi.StorageBufferRWBinding{.{ .buffer = .invalid }};
    try std.testing.expectError(rhi.Error.InvalidHandle, dev.beginComputePass(&cmd, .{ .storage_buffers = &bad_sb }));

    const too_many_st: [9]rhi.StorageTextureRWBinding = @splat(.{ .texture = .invalid });
    try std.testing.expectError(rhi.Error.PassFailed, dev.beginComputePass(&cmd, .{ .storage_textures = &too_many_st }));

    const tex = try dev.createTexture(.{ .width = 16, .height = 16, .format = .rgba8_unorm, .usage = .{ .sampler = true } });
    defer dev.destroyTexture(tex);
    try dev.generateMipmaps(&cmd, tex);
}
