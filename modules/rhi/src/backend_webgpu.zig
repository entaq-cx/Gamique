//! Exploratory WebGPU RHI Backend (`-Drhi=webgpu`) targeting Web/WASM
//! (`emdawnwebgpu` / `wgpu-native`) with full `gamique_rhi` API parity.
//!
//! Translates Gamique RHI descriptors to WebGPU C-ABI (`webgpu_c_api.zig`)
//! and validates WGSL shader inputs (`ShaderDesc.wgsl`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const platform = @import("gamique_platform");
const types = @import("types.zig");
pub const wgpu = @import("webgpu_c_api.zig");

const BufferEntry = struct {
    handle: ?wgpu.WGPUBuffer = null,
    size: u32,
    usage: types.BufferUsage,
};

const TextureEntry = struct {
    handle: ?wgpu.WGPUTexture = null,
    view: ?wgpu.WGPUTextureView = null,
    width: u32,
    height: u32,
    layer_count: u32,
    mip_levels: u32,
    texture_type: types.TextureType,
    format: types.TextureFormat,
};

const SamplerEntry = struct {
    handle: ?wgpu.WGPUSampler = null,
};

const ShaderEntry = struct {
    handle: ?wgpu.WGPUShaderModule = null,
    stage: types.ShaderStage,
};

const PipelineEntry = struct {
    handle: ?wgpu.WGPURenderPipeline = null,
    topology: types.PrimitiveTopology,
};

const ComputePipelineEntry = struct {
    handle: ?wgpu.WGPUComputePipeline = null,
};

pub fn mapTextureFormat(fmt: types.TextureFormat) wgpu.WGPUTextureFormat {
    return switch (fmt) {
        .r8_unorm => .r8_unorm,
        .rgba8_unorm => .rgba8_unorm,
        .rgba8_srgb => .rgba8_unorm_srgb,
        .bgra8_unorm => .bgra8_unorm,
        .bgra8_srgb => .bgra8_unorm_srgb,
        .r16g16_float => .rg16_float,
        .r32_float => .r32_float,
        .r32_uint => .r32_uint,
        .rgba16_float => .rgba16_float,
        .rgba32_float => .rgba32_float,
        .bc5_rg_unorm => .bc5_rg_unorm,
        .bc7_rgba_unorm => .bc7_rgba_unorm,
        .bc7_rgba_srgb => .bc7_rgba_unorm_srgb,
        .astc_4x4_unorm => .astc_4x4_unorm,
        .astc_4x4_srgb => .astc_4x4_unorm_srgb,
        .astc_6x6_unorm => .astc_6x6_unorm,
        .astc_8x8_unorm => .astc_8x8_unorm,
        .d16_unorm => .depth16_unorm,
        .d24_unorm => .depth24_plus,
        .d32_float => .depth32_float,
        .d24_unorm_s8_uint => .depth24_plus_stencil8,
        .d32_float_s8_uint => .depth32_float_stencil8,
    };
}

pub fn mapBufferUsage(u: types.BufferUsage) wgpu.WGPUFlags {
    var flags: wgpu.WGPUFlags = wgpu.WGPUBufferUsage_CopyDst;
    if (u.vertex) flags |= wgpu.WGPUBufferUsage_Vertex;
    if (u.index) flags |= wgpu.WGPUBufferUsage_Index;
    if (u.indirect) flags |= wgpu.WGPUBufferUsage_Indirect;
    if (u.graphics_storage_read or u.compute_storage_read or u.compute_storage_write) {
        flags |= wgpu.WGPUBufferUsage_Storage;
    }
    return flags;
}

pub fn mapTextureUsage(u: types.TextureUsage) wgpu.WGPUFlags {
    var flags: wgpu.WGPUFlags = wgpu.WGPUTextureUsage_CopyDst;
    if (u.sampler) flags |= wgpu.WGPUTextureUsage_TextureBinding;
    if (u.color_target or u.depth_stencil_target) flags |= wgpu.WGPUTextureUsage_RenderAttachment;
    if (u.graphics_storage_read or u.compute_storage_read or u.compute_storage_write) {
        flags |= wgpu.WGPUTextureUsage_StorageBinding;
    }
    return flags;
}

pub fn mapVertexFormat(fmt: types.VertexFormat) wgpu.WGPUVertexFormat {
    return switch (fmt) {
        .float => .float32,
        .float2 => .float32x2,
        .float3 => .float32x3,
        .float4 => .float32x4,
        .uint => .uint32,
        .uint4 => .uint32x4,
        .ushort4 => .uint16x4,
        .ubyte4_norm => .unorm8x4,
    };
}

pub fn mapTopology(top: types.PrimitiveTopology) wgpu.WGPUPrimitiveTopology {
    return switch (top) {
        .triangle_list => .triangle_list,
        .triangle_strip => .triangle_strip,
        .line_list => .line_list,
        .line_strip => .line_strip,
    };
}

pub fn mapCullMode(cm: types.CullMode) wgpu.WGPUCullMode {
    return switch (cm) {
        .none => .none,
        .front => .front,
        .back => .back,
    };
}

pub fn mapFrontFace(ff: types.FrontFace) wgpu.WGPUFrontFace {
    return switch (ff) {
        .ccw => .ccw,
        .cw => .cw,
    };
}

pub fn mapCompareOp(op: types.CompareOp) wgpu.WGPUCompareFunction {
    return switch (op) {
        .never => .never,
        .less => .less,
        .equal => .equal,
        .less_or_equal => .less_equal,
        .greater => .greater,
        .not_equal => .not_equal,
        .greater_or_equal => .greater_equal,
        .always => .always,
    };
}

pub fn mapLoadOp(op: types.LoadOp) wgpu.WGPULoadOp {
    return switch (op) {
        .load => .load,
        .clear, .dont_care => .clear,
    };
}

pub fn mapStoreOp(op: types.StoreOp) wgpu.WGPUStoreOp {
    return switch (op) {
        .store, .resolve, .resolve_and_store => .store,
        .dont_care => .discard,
    };
}

pub fn mapAddressMode(am: types.AddressMode) wgpu.WGPUAddressMode {
    return switch (am) {
        .repeat => .repeat,
        .mirrored_repeat => .mirror_repeat,
        .clamp_to_edge => .clamp_to_edge,
    };
}

pub fn mapFilter(f: types.Filter) wgpu.WGPUFilterMode {
    return switch (f) {
        .nearest => .nearest,
        .linear => .linear,
    };
}

pub fn mapIndexType(it: types.IndexType) wgpu.WGPUIndexFormat {
    return switch (it) {
        .u16 => .uint16,
        .u32 => .uint32,
    };
}

pub fn mapPresentMode(pm: types.PresentMode) wgpu.WGPUPresentMode {
    return switch (pm) {
        .vsync => .fifo,
        .mailbox => .mailbox,
        .immediate => .immediate,
    };
}

pub fn buildSamplerDescriptor(desc: types.SamplerDesc) wgpu.WGPUSamplerDescriptor {
    const min_lod: f32 = if (std.math.isFinite(desc.min_lod) and desc.min_lod >= 0.0) desc.min_lod else 0.0;
    const max_lod: f32 = if (std.math.isFinite(desc.max_lod) and desc.max_lod >= min_lod) desc.max_lod else @max(min_lod, 32.0);
    const max_aniso: u16 = if (desc.enable_anisotropy and std.math.isFinite(desc.max_anisotropy))
        @intFromFloat(std.math.clamp(desc.max_anisotropy, 1.0, 16.0))
    else
        1;
    return .{
        .address_mode_u = mapAddressMode(desc.address_mode_u),
        .address_mode_v = mapAddressMode(desc.address_mode_v),
        .address_mode_w = mapAddressMode(desc.address_mode_w),
        .mag_filter = mapFilter(desc.mag_filter),
        .min_filter = mapFilter(desc.min_filter),
        .mipmap_filter = switch (desc.mipmap_mode) {
            .nearest => .nearest,
            .linear => .linear,
        },
        .lod_min_clamp = min_lod,
        .lod_max_clamp = max_lod,
        .compare = if (desc.compare_op) |op| mapCompareOp(op) else .undefined,
        .max_anisotropy = max_aniso,
    };
}

pub const SwapchainFrame = struct {
    width: u32,
    height: u32,
    texture: ?wgpu.WGPUTexture = null,
    view: ?wgpu.WGPUTextureView = null,
};

pub const CommandBuffer = struct {
    device: *WebGpuDevice,
    encoder: ?wgpu.WGPUCommandEncoder = null,
    swapchain_texture: ?wgpu.WGPUTexture = null,
    swapchain_view: ?wgpu.WGPUTextureView = null,
    swapchain_width: u32 = 0,
    swapchain_height: u32 = 0,
    swapchain_window_id: u32 = 0,
    acquired_swapchain: bool = false,
};

pub const CopyPass = struct {
    device: *WebGpuDevice,

    pub fn uploadBuffer(self: *CopyPass, handle: types.BufferHandle, offset: u32, data: []const u8) types.Error!void {
        return self.uploadBufferWithCycle(handle, offset, data, false);
    }

    pub fn uploadBufferWithCycle(
        self: *CopyPass,
        handle: types.BufferHandle,
        offset: u32,
        data: []const u8,
        _: bool,
    ) types.Error!void {
        const entry = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (data.len == 0) return;
        const size = try types.validateBufferUpload(entry.size, offset, data.len);
        if (self.device.queue) |q| {
            if (entry.handle) |buf| {
                wgpu.wgpuQueueWriteBuffer(q, buf, offset, data.ptr, data.len);
            }
        }
        self.device.counters.upload_bytes += size;
    }

    pub fn uploadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureUploadRegion,
        pixels: []const u8,
    ) types.Error!void {
        const entry = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        if (region.width == 0 or region.height == 0) return;
        const expected_bytes = try types.validateTextureUploadLayered(
            entry.width,
            entry.height,
            entry.layer_count,
            entry.mip_levels,
            entry.format,
            region,
            pixels.len,
        );
        if (self.device.queue) |q| {
            if (entry.handle) |tex| {
                const bytes_per_row = entry.format.rowByteSize(region.width) orelse return types.Error.UploadFailed;
                const bh = entry.format.blockHeight();
                const rows_per_image = (region.height + bh - 1) / bh;
                const dst: wgpu.WGPUTexelCopyTextureInfo = .{
                    .texture = tex,
                    .mip_level = region.mip_level,
                    .origin = .{ .x = region.x, .y = region.y, .z = region.layer },
                };
                const layout: wgpu.WGPUTexelCopyBufferLayout = .{
                    .offset = 0,
                    .bytes_per_row = bytes_per_row,
                    .rows_per_image = rows_per_image,
                };
                const extent: wgpu.WGPUExtent3D = .{
                    .width = region.width,
                    .height = region.height,
                    .depth_or_array_layers = 1,
                };
                wgpu.wgpuQueueWriteTexture(q, &dst, pixels.ptr, expected_bytes, &layout, &extent);
            }
        }
        self.device.counters.upload_bytes += expected_bytes;
    }

    pub fn downloadTexture(_: *CopyPass, _: types.TextureHandle, _: types.TextureDownloadRegion) types.Error!types.ReadbackHandle {
        return types.Error.ReadbackFailed;
    }

    pub fn downloadBuffer(_: *CopyPass, _: types.BufferHandle, _: types.BufferDownloadRegion) types.Error!types.ReadbackHandle {
        return types.Error.ReadbackFailed;
    }

    pub fn end(_: *CopyPass) void {}
};

pub const RenderPass = struct {
    device: *WebGpuDevice,
    encoder: ?wgpu.WGPURenderPassEncoder = null,
    bound_topology: types.PrimitiveTopology = .triangle_list,

    pub fn bindPipeline(self: *RenderPass, handle: types.PipelineHandle) void {
        if (self.device.pipelines.getConst(handle)) |entry| {
            self.bound_topology = entry.topology;
            if (self.encoder) |enc| {
                if (entry.handle) |p| wgpu.wgpuRenderPassEncoderSetPipeline(enc, p);
            }
        }
    }

    pub fn setViewport(self: *RenderPass, vp: types.Viewport) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderSetViewport(enc, vp.x, vp.y, vp.width, vp.height, vp.min_depth, vp.max_depth);
        }
    }

    pub fn setScissor(self: *RenderPass, sc: types.Scissor) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderSetScissorRect(
                enc,
                @intCast(@max(sc.x, 0)),
                @intCast(@max(sc.y, 0)),
                @intCast(@max(sc.width, 0)),
                @intCast(@max(sc.height, 0)),
            );
        }
    }

    pub fn setStencilReference(self: *RenderPass, reference: u8) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderSetStencilReference(enc, reference);
        }
    }

    pub fn bindVertexSamplers(_: *RenderPass, _: u32, _: []const types.TextureSamplerBinding) void {}
    pub fn bindVertexStorageTextures(_: *RenderPass, _: u32, _: []const types.TextureHandle) void {}
    pub fn bindVertexStorageBuffers(_: *RenderPass, _: u32, _: []const types.BufferHandle) void {}
    pub fn bindFragmentSamplers(_: *RenderPass, _: u32, _: []const types.TextureSamplerBinding) void {}
    pub fn bindFragmentStorageTextures(_: *RenderPass, _: u32, _: []const types.TextureHandle) void {}
    pub fn bindFragmentStorageBuffers(_: *RenderPass, _: u32, _: []const types.BufferHandle) void {}

    pub fn bindVertexBuffers(self: *RenderPass, first_slot: u32, bindings: []const types.BufferBinding) void {
        const enc = self.encoder orelse return;
        for (bindings, 0..) |b, i| {
            if (self.device.buffers.getConst(b.buffer)) |entry| {
                if (entry.handle) |buf| {
                    wgpu.wgpuRenderPassEncoderSetVertexBuffer(
                        enc,
                        first_slot + @as(u32, @intCast(i)),
                        buf,
                        b.offset,
                        wgpu.WGPU_WHOLE_SIZE,
                    );
                }
            }
        }
    }

    pub fn bindIndexBuffer(self: *RenderPass, binding: types.BufferBinding, index_type: types.IndexType) void {
        const enc = self.encoder orelse return;
        if (self.device.buffers.getConst(binding.buffer)) |entry| {
            if (entry.handle) |buf| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(enc, buf, mapIndexType(index_type), binding.offset, wgpu.WGPU_WHOLE_SIZE);
            }
        }
    }

    pub fn pushVertexUniform(_: *RenderPass, _: u32, _: []const u8) void {}
    pub fn pushFragmentUniform(_: *RenderPass, _: u32, _: []const u8) void {}

    pub fn draw(self: *RenderPass, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderDraw(enc, vertex_count, instance_count, first_vertex, first_instance);
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += types.triangleCount(self.bound_topology, vertex_count, instance_count);
    }

    pub fn drawIndexed(self: *RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderDrawIndexed(enc, index_count, instance_count, first_index, vertex_offset, first_instance);
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += types.triangleCount(self.bound_topology, index_count, instance_count);
    }

    pub fn drawIndirect(self: *RenderPass, buffer: types.BufferHandle, offset: u32, draw_count: u32) void {
        if (self.encoder) |enc| {
            if (self.device.buffers.getConst(buffer)) |entry| {
                if (entry.handle) |buf| {
                    var i: u32 = 0;
                    while (i < draw_count) : (i += 1) {
                        wgpu.wgpuRenderPassEncoderDrawIndirect(enc, buf, @as(u64, offset) + @as(u64, i) * 16);
                    }
                }
            }
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn drawIndexedIndirect(self: *RenderPass, buffer: types.BufferHandle, offset: u32, draw_count: u32) void {
        if (self.encoder) |enc| {
            if (self.device.buffers.getConst(buffer)) |entry| {
                if (entry.handle) |buf| {
                    var i: u32 = 0;
                    while (i < draw_count) : (i += 1) {
                        wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(enc, buf, @as(u64, offset) + @as(u64, i) * 20);
                    }
                }
            }
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn end(self: *RenderPass) void {
        if (self.encoder) |enc| {
            wgpu.wgpuRenderPassEncoderEnd(enc);
            wgpu.wgpuRenderPassEncoderRelease(enc);
            self.encoder = null;
        }
    }
};

pub const ComputePass = struct {
    device: *WebGpuDevice,
    encoder: ?wgpu.WGPUComputePassEncoder = null,

    pub fn bindPipeline(self: *ComputePass, handle: types.ComputePipelineHandle) void {
        const enc = self.encoder orelse return;
        if (self.device.compute_pipelines.getConst(handle)) |entry| {
            if (entry.handle) |p| wgpu.wgpuComputePassEncoderSetPipeline(enc, p);
        }
    }

    pub fn bindSamplers(_: *ComputePass, _: u32, _: []const types.TextureSamplerBinding) void {}
    pub fn bindStorageTextures(_: *ComputePass, _: u32, _: []const types.TextureHandle) void {}
    pub fn bindStorageBuffers(_: *ComputePass, _: u32, _: []const types.BufferHandle) void {}
    pub fn pushUniform(_: *ComputePass, _: u32, _: []const u8) void {}

    pub fn dispatch(self: *ComputePass, group_x: u32, group_y: u32, group_z: u32) void {
        if (self.encoder) |enc| {
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(enc, group_x, group_y, group_z);
        }
        self.device.counters.compute_dispatches += 1;
    }

    pub fn dispatchIndirect(self: *ComputePass, buffer: types.BufferHandle, offset: u32) void {
        if (self.encoder) |enc| {
            if (self.device.buffers.getConst(buffer)) |entry| {
                if (entry.handle) |buf| {
                    wgpu.wgpuComputePassEncoderDispatchWorkgroupsIndirect(enc, buf, offset);
                }
            }
        }
        self.device.counters.compute_dispatches += 1;
    }

    pub fn end(self: *ComputePass) void {
        if (self.encoder) |enc| {
            wgpu.wgpuComputePassEncoderEnd(enc);
            wgpu.wgpuComputePassEncoderRelease(enc);
            self.encoder = null;
        }
    }
};

pub const max_claimed_windows: usize = 8;

const ClaimedWindowSlot = struct {
    window_id: u32 = 0,
    depth_tex: ?wgpu.WGPUTexture = null,
    depth_view: ?wgpu.WGPUTextureView = null,
    depth_width: u32 = 0,
    depth_height: u32 = 0,
};

/// Exploratory WebGPU RHI backend stub providing descriptor mapping, handle pools,
/// and state validation parity. Native/WASM `wgpu` adapter/device/queue acquisition
/// and pipeline object creation are not yet wired up, so `handle` fields remain `null`
/// and bind/push operations are no-ops until full runtime binding lands.
pub const WebGpuDevice = struct {
    gpa: Allocator,
    instance: ?wgpu.WGPUInstance = null,
    surface: ?wgpu.WGPUSurface = null,
    raw: ?wgpu.WGPUDevice = null,
    queue: ?wgpu.WGPUQueue = null,
    present_mode: types.PresentMode = .vsync,
    claimed_windows: [max_claimed_windows]ClaimedWindowSlot = @splat(.{}),

    buffers: core.HandlePool(types.BufferHandle.tag_type, BufferEntry) = .{},
    textures: core.HandlePool(types.TextureHandle.tag_type, TextureEntry) = .{},
    samplers: core.HandlePool(types.SamplerHandle.tag_type, SamplerEntry) = .{},
    shaders: core.HandlePool(types.ShaderHandle.tag_type, ShaderEntry) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, PipelineEntry) = .{},
    compute_pipelines: core.HandlePool(types.ComputePipelineHandle.tag_type, ComputePipelineEntry) = .{},

    counters: types.DrawCounters = .{},

    pub fn init(gpa: Allocator, win: *platform.web.WebWindow, config: types.DeviceConfig) types.Error!WebGpuDevice {
        if (win.window_id == 0) return types.Error.SwapchainClaimFailed;
        const inst = wgpu.wgpuCreateInstance(null) orelse return types.Error.DeviceInitFailed;
        errdefer wgpu.wgpuInstanceRelease(inst);

        var canvas_chain: wgpu.WGPUSurfaceSourceCanvasHTMLSelector = .{
            .selector = wgpu.WGPUStringView.fromSlice(win.canvas_selector),
        };
        const surf_desc: wgpu.WGPUSurfaceDescriptor = .{
            .next_in_chain = &canvas_chain.chain,
            .label = wgpu.WGPUStringView.fromSlice(win.title),
        };
        const surface = wgpu.wgpuInstanceCreateSurface(inst, &surf_desc);

        var dev: WebGpuDevice = .{
            .gpa = gpa,
            .instance = inst,
            .surface = surface,
            .present_mode = config.present_mode,
        };
        dev.claimed_windows[0] = .{ .window_id = win.window_id };
        return dev;
    }

    pub fn deinit(self: *WebGpuDevice) void {
        for (&self.claimed_windows) |*slot| {
            if (slot.depth_view) |v| wgpu.wgpuTextureViewRelease(v);
            if (slot.depth_tex) |t| wgpu.wgpuTextureRelease(t);
            slot.* = .{};
        }
        for (self.compute_pipelines.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.handle) |h| wgpu.wgpuComputePipelineRelease(h);
            }
        }
        for (self.pipelines.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.handle) |h| wgpu.wgpuRenderPipelineRelease(h);
            }
        }
        for (self.shaders.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.handle) |h| wgpu.wgpuShaderModuleRelease(h);
            }
        }
        for (self.samplers.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.handle) |h| wgpu.wgpuSamplerRelease(h);
            }
        }
        for (self.textures.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.view) |v| wgpu.wgpuTextureViewRelease(v);
                if (slot.value.handle) |t| wgpu.wgpuTextureRelease(t);
            }
        }
        for (self.buffers.slots.items) |slot| {
            if (slot.occupied) {
                if (slot.value.handle) |b| wgpu.wgpuBufferRelease(b);
            }
        }
        self.compute_pipelines.deinit(self.gpa);
        self.pipelines.deinit(self.gpa);
        self.shaders.deinit(self.gpa);
        self.samplers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
        self.buffers.deinit(self.gpa);

        if (self.queue) |q| wgpu.wgpuQueueRelease(q);
        if (self.raw) |d| wgpu.wgpuDeviceRelease(d);
        if (self.surface) |s| wgpu.wgpuSurfaceRelease(s);
        if (self.instance) |i| wgpu.wgpuInstanceRelease(i);
    }

    pub fn driverName(_: *const WebGpuDevice) []const u8 {
        return "webgpu";
    }

    pub fn swapchainFormat(_: *const WebGpuDevice) types.TextureFormat {
        return .bgra8_unorm;
    }

    pub fn depthFormat(_: *const WebGpuDevice) types.TextureFormat {
        return .d32_float;
    }

    pub fn depthStencilFormat(_: *const WebGpuDevice) types.TextureFormat {
        return .d24_unorm_s8_uint;
    }

    pub fn supportedShaderFormats(_: *const WebGpuDevice) types.ShaderFormatMask {
        return .{ .wgsl = true };
    }

    pub fn supportsTextureFormat(_: *const WebGpuDevice, _: types.TextureFormat, _: types.TextureUsage) bool {
        return true;
    }

    pub fn supportsTextureFormatTyped(
        _: *const WebGpuDevice,
        _: types.TextureFormat,
        _: types.TextureType,
        _: types.TextureUsage,
    ) bool {
        return true;
    }

    pub fn supportsSampleCount(_: *const WebGpuDevice, _: types.TextureFormat, sample_count: types.SampleCount) bool {
        return sample_count == .x1 or sample_count == .x4;
    }

    pub fn resetFrameCounters(self: *WebGpuDevice) void {
        self.counters = .{};
    }

    pub fn frameCounters(self: *const WebGpuDevice) types.DrawCounters {
        return self.counters;
    }

    pub fn gpuTimingStats(_: *const WebGpuDevice) types.GpuTimingStats {
        return .{};
    }

    pub fn createBuffer(self: *WebGpuDevice, desc: types.BufferDesc) types.Error!types.BufferHandle {
        if (desc.size == 0) return types.Error.ResourceCreationFailed;
        var buf: ?wgpu.WGPUBuffer = null;
        errdefer if (buf) |b| wgpu.wgpuBufferRelease(b);
        if (self.raw) |dev| {
            const wdesc: wgpu.WGPUBufferDescriptor = .{
                .label = wgpu.WGPUStringView.fromSlice(desc.label),
                .usage = mapBufferUsage(desc.usage),
                .size = desc.size,
            };
            buf = wgpu.wgpuDeviceCreateBuffer(dev, &wdesc) orelse return types.Error.ResourceCreationFailed;
        }
        return self.buffers.insert(self.gpa, .{
            .handle = buf,
            .size = desc.size,
            .usage = desc.usage,
        }) catch return types.Error.OutOfMemory;
    }

    pub fn destroyBuffer(self: *WebGpuDevice, handle: types.BufferHandle) void {
        if (self.buffers.remove(self.gpa, handle)) |entry| {
            if (entry.handle) |b| wgpu.wgpuBufferRelease(b);
        }
    }

    fn findClaimedSlot(self: *WebGpuDevice, window_id: u32) ?*ClaimedWindowSlot {
        if (window_id == 0) return null;
        for (&self.claimed_windows) |*slot| {
            if (slot.window_id == window_id) return slot;
        }
        return null;
    }

    pub fn isWindowClaimed(self: *const WebGpuDevice, win: *const platform.web.WebWindow) bool {
        if (win.window_id == 0) return false;
        for (self.claimed_windows) |slot| {
            if (slot.window_id == win.window_id) return true;
        }
        return false;
    }

    fn ensureDepthTextureForSlot(self: *WebGpuDevice, slot: *ClaimedWindowSlot, width: u32, height: u32) types.Error!void {
        if (width == 0 or height == 0) return;
        if (slot.depth_tex != null and slot.depth_view != null and slot.depth_width == width and slot.depth_height == height) {
            return;
        }
        if (slot.depth_view) |v| {
            wgpu.wgpuTextureViewRelease(v);
            slot.depth_view = null;
        }
        if (slot.depth_tex) |t| {
            wgpu.wgpuTextureRelease(t);
            slot.depth_tex = null;
        }
        slot.depth_width = 0;
        slot.depth_height = 0;

        if (self.raw) |dev| {
            const wdesc: wgpu.WGPUTextureDescriptor = .{
                .label = wgpu.WGPUStringView.fromSlice("default_depth"),
                .usage = wgpu.WGPUTextureUsage_RenderAttachment,
                .dimension = .@"2d",
                .size = .{
                    .width = width,
                    .height = height,
                    .depth_or_array_layers = 1,
                },
                .format = mapTextureFormat(self.depthFormat()),
                .mip_level_count = 1,
                .sample_count = 1,
            };
            const tex = wgpu.wgpuDeviceCreateTexture(dev, &wdesc) orelse return types.Error.ResourceCreationFailed;
            errdefer wgpu.wgpuTextureRelease(tex);
            const view = wgpu.wgpuTextureCreateView(tex, null) orelse return types.Error.ResourceCreationFailed;
            slot.depth_tex = tex;
            slot.depth_view = view;
            slot.depth_width = width;
            slot.depth_height = height;
        }
    }

    pub fn createTexture(self: *WebGpuDevice, desc: types.TextureDesc) types.Error!types.TextureHandle {
        if (desc.width == 0 or desc.height == 0 or desc.mip_levels == 0 or desc.layer_count == 0) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube and desc.layer_count != 6) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube_array and (desc.layer_count < 6 or (desc.layer_count % 6) != 0)) {
            return types.Error.ResourceCreationFailed;
        }
        var tex: ?wgpu.WGPUTexture = null;
        var view: ?wgpu.WGPUTextureView = null;
        errdefer {
            if (view) |v| wgpu.wgpuTextureViewRelease(v);
            if (tex) |t| wgpu.wgpuTextureRelease(t);
        }
        if (self.raw) |dev| {
            const wdesc: wgpu.WGPUTextureDescriptor = .{
                .label = wgpu.WGPUStringView.fromSlice(desc.label),
                .usage = mapTextureUsage(desc.usage),
                .dimension = if (desc.texture_type == .@"3d") .@"3d" else .@"2d",
                .size = .{
                    .width = desc.width,
                    .height = desc.height,
                    .depth_or_array_layers = desc.layer_count,
                },
                .format = mapTextureFormat(desc.format),
                .mip_level_count = desc.mip_levels,
                .sample_count = @intFromEnum(desc.sample_count),
            };
            tex = wgpu.wgpuDeviceCreateTexture(dev, &wdesc) orelse return types.Error.ResourceCreationFailed;
            view = wgpu.wgpuTextureCreateView(tex.?, null) orelse return types.Error.ResourceCreationFailed;
        }
        return self.textures.insert(self.gpa, .{
            .handle = tex,
            .view = view,
            .width = desc.width,
            .height = desc.height,
            .layer_count = desc.layer_count,
            .mip_levels = desc.mip_levels,
            .texture_type = desc.texture_type,
            .format = desc.format,
        }) catch return types.Error.OutOfMemory;
    }

    pub fn destroyTexture(self: *WebGpuDevice, handle: types.TextureHandle) void {
        if (self.textures.remove(self.gpa, handle)) |entry| {
            if (entry.view) |v| wgpu.wgpuTextureViewRelease(v);
            if (entry.handle) |t| wgpu.wgpuTextureRelease(t);
        }
    }

    pub fn createSampler(self: *WebGpuDevice, desc: types.SamplerDesc) types.Error!types.SamplerHandle {
        var samp: ?wgpu.WGPUSampler = null;
        errdefer if (samp) |s| wgpu.wgpuSamplerRelease(s);
        if (self.raw) |dev| {
            const wdesc = buildSamplerDescriptor(desc);
            samp = wgpu.wgpuDeviceCreateSampler(dev, &wdesc) orelse return types.Error.ResourceCreationFailed;
        }
        return self.samplers.insert(self.gpa, .{ .handle = samp }) catch return types.Error.OutOfMemory;
    }

    pub fn destroySampler(self: *WebGpuDevice, handle: types.SamplerHandle) void {
        if (self.samplers.remove(self.gpa, handle)) |entry| {
            if (entry.handle) |s| wgpu.wgpuSamplerRelease(s);
        }
    }

    pub fn createShader(self: *WebGpuDevice, desc: types.ShaderDesc) types.Error!types.ShaderHandle {
        const wgsl_src = desc.wgsl orelse return types.Error.UnsupportedShaderFormat;
        var mod: ?wgpu.WGPUShaderModule = null;
        errdefer if (mod) |m| wgpu.wgpuShaderModuleRelease(m);
        if (self.raw) |dev| {
            var src_chain: wgpu.WGPUShaderSourceWGSL = .{
                .code = wgpu.WGPUStringView.fromSlice(wgsl_src),
            };
            const wdesc: wgpu.WGPUShaderModuleDescriptor = .{
                .next_in_chain = &src_chain.chain,
            };
            mod = wgpu.wgpuDeviceCreateShaderModule(dev, &wdesc) orelse return types.Error.ResourceCreationFailed;
        }
        return self.shaders.insert(self.gpa, .{
            .handle = mod,
            .stage = desc.stage,
        }) catch return types.Error.OutOfMemory;
    }

    pub fn destroyShader(self: *WebGpuDevice, handle: types.ShaderHandle) void {
        if (self.shaders.remove(self.gpa, handle)) |entry| {
            if (entry.handle) |m| wgpu.wgpuShaderModuleRelease(m);
        }
    }

    pub fn createGraphicsPipeline(self: *WebGpuDevice, desc: types.GraphicsPipelineDesc) types.Error!types.PipelineHandle {
        if (!self.shaders.isValid(desc.vertex_shader) or !self.shaders.isValid(desc.fragment_shader)) {
            return types.Error.InvalidHandle;
        }
        if (desc.vertex_buffers.len > types.max_vertex_buffers or desc.vertex_attributes.len > types.max_vertex_attributes) {
            return types.Error.ResourceCreationFailed;
        }
        var color_targets_buf: [types.max_color_targets]types.ColorTargetDesc = undefined;
        _ = try types.resolvePipelineColorTargets(desc, &color_targets_buf);
        return self.pipelines.insert(self.gpa, .{
            .handle = null,
            .topology = desc.topology,
        }) catch return types.Error.OutOfMemory;
    }

    pub fn destroyGraphicsPipeline(self: *WebGpuDevice, handle: types.PipelineHandle) void {
        if (self.pipelines.remove(self.gpa, handle)) |entry| {
            if (entry.handle) |p| wgpu.wgpuRenderPipelineRelease(p);
        }
    }

    pub fn createComputePipeline(self: *WebGpuDevice, desc: types.ComputePipelineDesc) types.Error!types.ComputePipelineHandle {
        _ = desc.wgsl orelse return types.Error.UnsupportedShaderFormat;
        return self.compute_pipelines.insert(self.gpa, .{
            .handle = null,
        }) catch return types.Error.OutOfMemory;
    }

    pub fn destroyComputePipeline(self: *WebGpuDevice, handle: types.ComputePipelineHandle) void {
        if (self.compute_pipelines.remove(self.gpa, handle)) |entry| {
            if (entry.handle) |p| wgpu.wgpuComputePipelineRelease(p);
        }
    }

    pub fn beginCommandBuffer(self: *WebGpuDevice) types.Error!CommandBuffer {
        const enc: ?wgpu.WGPUCommandEncoder = if (self.raw) |dev|
            wgpu.wgpuDeviceCreateCommandEncoder(dev, null)
        else
            null;
        return .{
            .device = self,
            .encoder = enc,
        };
    }

    pub fn acquireSwapchain(self: *WebGpuDevice, cmd: *CommandBuffer, win: *platform.web.WebWindow) types.Error!?SwapchainFrame {
        return self.acquireSwapchainFor(cmd, win);
    }

    pub fn beginCopyPass(self: *WebGpuDevice, _: *CommandBuffer) types.Error!CopyPass {
        return .{ .device = self };
    }

    pub fn beginRenderPass(self: *WebGpuDevice, cmd: *CommandBuffer, desc: types.RenderPassDesc) types.Error!RenderPass {
        if (desc.color_attachments.len > types.max_color_targets) {
            return types.Error.PassFailed;
        }
        var color_buf: [types.max_color_targets]wgpu.WGPURenderPassColorAttachment = undefined;
        const count = desc.color_attachments.len;
        for (0..count) |i| {
            const ca = desc.color_attachments[i];
            const view: ?wgpu.WGPUTextureView = switch (ca.target) {
                .swapchain => cmd.swapchain_view,
                .texture => |th| (self.textures.getConst(th) orelse return types.Error.InvalidHandle).view,
            };
            const resolve_view: ?wgpu.WGPUTextureView = if (ca.resolve_target) |rt| switch (rt) {
                .swapchain => cmd.swapchain_view,
                .texture => |th| (self.textures.getConst(th) orelse return types.Error.InvalidHandle).view,
            } else null;
            color_buf[i] = .{
                .view = view,
                .resolve_target = resolve_view,
                .load_op = mapLoadOp(ca.load_op),
                .store_op = mapStoreOp(ca.store_op),
                .clear_value = .{
                    .r = ca.clear_color.r,
                    .g = ca.clear_color.g,
                    .b = ca.clear_color.b,
                    .a = ca.clear_color.a,
                },
            };
        }

        var depth_att: wgpu.WGPURenderPassDepthStencilAttachment = .{};
        var has_depth_att = false;
        if (desc.depth_attachment) |da| {
            if (da.use_default_depth) {
                const slot: *ClaimedWindowSlot = if (cmd.swapchain_window_id != 0)
                    self.findClaimedSlot(cmd.swapchain_window_id) orelse return types.Error.PassFailed
                else if (self.claimed_windows[0].window_id != 0)
                    &self.claimed_windows[0]
                else
                    return types.Error.PassFailed;
                const dw = if (cmd.swapchain_width > 0) cmd.swapchain_width else slot.depth_width;
                const dh = if (cmd.swapchain_height > 0) cmd.swapchain_height else slot.depth_height;
                if (self.raw != null) {
                    if (dw == 0 or dh == 0) return types.Error.PassFailed;
                    try self.ensureDepthTextureForSlot(slot, dw, dh);
                    const dv = slot.depth_view orelse return types.Error.PassFailed;
                    const has_stencil = self.depthFormat().hasStencil();
                    depth_att = .{
                        .view = dv,
                        .depth_load_op = mapLoadOp(da.load_op),
                        .depth_store_op = mapStoreOp(da.store_op),
                        .depth_clear_value = da.clear_depth,
                        .depth_read_only = 0,
                        .stencil_load_op = if (has_stencil) mapLoadOp(da.stencil_load_op) else .undefined,
                        .stencil_store_op = if (has_stencil) mapStoreOp(da.stencil_store_op) else .undefined,
                        .stencil_clear_value = da.clear_stencil,
                        .stencil_read_only = 0,
                    };
                    has_depth_att = true;
                }
            } else {
                const dtex = self.textures.getConst(da.texture) orelse return types.Error.InvalidHandle;
                if (dtex.view) |dv| {
                    const has_stencil = dtex.format.hasStencil();
                    depth_att = .{
                        .view = dv,
                        .depth_load_op = mapLoadOp(da.load_op),
                        .depth_store_op = mapStoreOp(da.store_op),
                        .depth_clear_value = da.clear_depth,
                        .depth_read_only = 0,
                        .stencil_load_op = if (has_stencil) mapLoadOp(da.stencil_load_op) else .undefined,
                        .stencil_store_op = if (has_stencil) mapStoreOp(da.stencil_store_op) else .undefined,
                        .stencil_clear_value = da.clear_stencil,
                        .stencil_read_only = 0,
                    };
                    has_depth_att = true;
                }
            }
        }

        self.counters.render_passes += 1;

        const enc: ?wgpu.WGPURenderPassEncoder = if (cmd.encoder) |ce| blk: {
            const rp_desc: wgpu.WGPURenderPassDescriptor = .{
                .label = wgpu.WGPUStringView.fromSlice(desc.label),
                .color_attachment_count = count,
                .color_attachments = if (count > 0) &color_buf else null,
                .depth_stencil_attachment = if (has_depth_att) &depth_att else null,
            };
            break :blk wgpu.wgpuCommandEncoderBeginRenderPass(ce, &rp_desc);
        } else null;

        return .{
            .device = self,
            .encoder = enc,
        };
    }

    pub fn beginComputePass(self: *WebGpuDevice, cmd: *CommandBuffer, desc: types.ComputePassDesc) types.Error!ComputePass {
        if (desc.storage_textures.len > 8 or desc.storage_buffers.len > 8) {
            return types.Error.PassFailed;
        }
        for (desc.storage_textures) |st| {
            if (!self.textures.isValid(st.texture)) return types.Error.InvalidHandle;
        }
        for (desc.storage_buffers) |sb| {
            if (!self.buffers.isValid(sb.buffer)) return types.Error.InvalidHandle;
        }
        self.counters.compute_passes += 1;
        const enc: ?wgpu.WGPUComputePassEncoder = if (cmd.encoder) |ce| blk: {
            const cp_desc: wgpu.WGPUComputePassDescriptor = .{
                .label = wgpu.WGPUStringView.fromSlice(desc.label),
            };
            break :blk wgpu.wgpuCommandEncoderBeginComputePass(ce, &cp_desc);
        } else null;
        return .{
            .device = self,
            .encoder = enc,
        };
    }

    pub fn generateMipmaps(self: *WebGpuDevice, _: *CommandBuffer, handle: types.TextureHandle) types.Error!void {
        _ = self.textures.getConst(handle) orelse return types.Error.InvalidHandle;
    }

    pub fn pushDebugGroup(_: *WebGpuDevice, cmd: *CommandBuffer, name: [:0]const u8) void {
        if (cmd.encoder) |ce| {
            wgpu.wgpuCommandEncoderPushDebugGroup(ce, wgpu.WGPUStringView.fromSlice(name));
        }
    }

    pub fn popDebugGroup(_: *WebGpuDevice, cmd: *CommandBuffer) void {
        if (cmd.encoder) |ce| {
            wgpu.wgpuCommandEncoderPopDebugGroup(ce);
        }
    }

    pub fn pollGpuTimings(_: *WebGpuDevice, _: core.Io) void {}

    pub fn swapchainFormatFor(self: *const WebGpuDevice, _: *const platform.WebWindow) types.TextureFormat {
        return self.swapchainFormat();
    }

    pub fn claimWindow(self: *WebGpuDevice, win: *platform.WebWindow) types.Error!void {
        if (win.window_id == 0) return types.Error.SwapchainClaimFailed;
        if (self.isWindowClaimed(win)) return;
        for (&self.claimed_windows) |*slot| {
            if (slot.window_id == 0) {
                slot.* = .{ .window_id = win.window_id };
                return;
            }
        }
        return types.Error.SwapchainClaimFailed;
    }

    pub fn releaseWindow(self: *WebGpuDevice, win: *platform.WebWindow) void {
        if (self.findClaimedSlot(win.window_id)) |slot| {
            if (slot.depth_view) |v| wgpu.wgpuTextureViewRelease(v);
            if (slot.depth_tex) |t| wgpu.wgpuTextureRelease(t);
            slot.* = .{};
        }
    }

    pub fn claimedWindowCount(self: *const WebGpuDevice) usize {
        var n: usize = 0;
        for (self.claimed_windows) |slot| {
            if (slot.window_id != 0) n += 1;
        }
        return n;
    }

    pub fn acquireSwapchainFor(self: *WebGpuDevice, cmd: *CommandBuffer, win: *platform.WebWindow) types.Error!?SwapchainFrame {
        if (!self.isWindowClaimed(win)) return types.Error.SwapchainAcquireFailed;
        if (win.minimized or win.pixel_width == 0 or win.pixel_height == 0) return null;

        if (self.surface) |surf| {
            var st: wgpu.WGPUSurfaceTexture = .{};
            wgpu.wgpuSurfaceGetCurrentTexture(surf, &st);
            const status_ok = st.status == .success_optimal or st.status == .success_suboptimal;
            if (!status_ok) {
                if (st.texture) |tex| wgpu.wgpuTextureRelease(tex);
                return null;
            }
            const tex = st.texture orelse return null;
            const view = wgpu.wgpuTextureCreateView(tex, null) orelse {
                wgpu.wgpuTextureRelease(tex);
                return types.Error.SwapchainAcquireFailed;
            };
            cmd.swapchain_texture = tex;
            cmd.swapchain_view = view;
            cmd.swapchain_width = win.pixel_width;
            cmd.swapchain_height = win.pixel_height;
            cmd.swapchain_window_id = win.window_id;
            cmd.acquired_swapchain = true;
            return .{
                .width = win.pixel_width,
                .height = win.pixel_height,
                .texture = tex,
                .view = view,
            };
        }
        cmd.swapchain_width = win.pixel_width;
        cmd.swapchain_height = win.pixel_height;
        cmd.swapchain_window_id = win.window_id;
        cmd.acquired_swapchain = true;
        return .{
            .width = win.pixel_width,
            .height = win.pixel_height,
        };
    }

    pub fn pollReadback(_: *WebGpuDevice, _: types.ReadbackHandle) types.ReadbackStatus {
        return .failed;
    }

    pub fn waitReadback(_: *WebGpuDevice, _: types.ReadbackHandle) types.Error!void {
        return types.Error.ReadbackFailed;
    }

    pub fn readbackByteSize(_: *const WebGpuDevice, _: types.ReadbackHandle) ?usize {
        return null;
    }

    pub fn readbackData(_: *WebGpuDevice, _: types.ReadbackHandle, _: []u8) types.Error![]u8 {
        return types.Error.ReadbackFailed;
    }

    pub fn destroyReadback(_: *WebGpuDevice, _: types.ReadbackHandle) void {}

    pub fn submit(self: *WebGpuDevice, cmd: *CommandBuffer) types.Error!void {
        if (cmd.encoder) |ce| {
            if (wgpu.wgpuCommandEncoderFinish(ce, null)) |cb| {
                if (self.queue) |q| {
                    const cbs = [_]wgpu.WGPUCommandBuffer{cb};
                    wgpu.wgpuQueueSubmit(q, 1, &cbs);
                }
                wgpu.wgpuCommandBufferRelease(cb);
            }
            wgpu.wgpuCommandEncoderRelease(ce);
            cmd.encoder = null;
        }
        if (cmd.acquired_swapchain) {
            if (self.surface) |surf| {
                _ = wgpu.wgpuSurfacePresent(surf);
            }
        }
        if (cmd.swapchain_view) |v| {
            wgpu.wgpuTextureViewRelease(v);
            cmd.swapchain_view = null;
        }
        if (cmd.swapchain_texture) |t| {
            wgpu.wgpuTextureRelease(t);
            cmd.swapchain_texture = null;
        }
        cmd.swapchain_window_id = 0;
        cmd.acquired_swapchain = false;
    }

    pub fn submitTimed(self: *WebGpuDevice, cmd: *CommandBuffer, _: core.Io) types.Error!void {
        try self.submit(cmd);
    }

    pub fn cancel(_: *WebGpuDevice, cmd: *CommandBuffer) void {
        if (cmd.encoder) |ce| {
            wgpu.wgpuCommandEncoderRelease(ce);
            cmd.encoder = null;
        }
        if (cmd.swapchain_view) |v| {
            wgpu.wgpuTextureViewRelease(v);
            cmd.swapchain_view = null;
        }
        if (cmd.swapchain_texture) |t| {
            wgpu.wgpuTextureRelease(t);
            cmd.swapchain_texture = null;
        }
        cmd.swapchain_window_id = 0;
        cmd.acquired_swapchain = false;
    }

    pub fn waitIdle(_: *WebGpuDevice) void {}
};

test "WebGPU RHI descriptor mapping covers all Gamique formats, usages, and pipeline states" {
    try std.testing.expectEqual(wgpu.WGPUTextureFormat.rgba16_float, mapTextureFormat(.rgba16_float));
    try std.testing.expectEqual(wgpu.WGPUTextureFormat.bgra8_unorm_srgb, mapTextureFormat(.bgra8_srgb));
    try std.testing.expectEqual(wgpu.WGPUTextureFormat.depth24_plus_stencil8, mapTextureFormat(.d24_unorm_s8_uint));
    try std.testing.expectEqual(wgpu.WGPUTextureFormat.depth32_float_stencil8, mapTextureFormat(.d32_float_s8_uint));

    const b_flags = mapBufferUsage(.{ .vertex = true, .indirect = true, .compute_storage_write = true });
    try std.testing.expect((b_flags & wgpu.WGPUBufferUsage_Vertex) != 0);
    try std.testing.expect((b_flags & wgpu.WGPUBufferUsage_Indirect) != 0);
    try std.testing.expect((b_flags & wgpu.WGPUBufferUsage_Storage) != 0);
    try std.testing.expect((b_flags & wgpu.WGPUBufferUsage_CopyDst) != 0);

    const t_flags = mapTextureUsage(.{ .color_target = true, .sampler = true });
    try std.testing.expect((t_flags & wgpu.WGPUTextureUsage_RenderAttachment) != 0);
    try std.testing.expect((t_flags & wgpu.WGPUTextureUsage_TextureBinding) != 0);

    try std.testing.expectEqual(wgpu.WGPUVertexFormat.float32x3, mapVertexFormat(.float3));
    try std.testing.expectEqual(wgpu.WGPUVertexFormat.unorm8x4, mapVertexFormat(.ubyte4_norm));
    try std.testing.expectEqual(wgpu.WGPUPrimitiveTopology.triangle_list, mapTopology(.triangle_list));
    try std.testing.expectEqual(wgpu.WGPUCullMode.back, mapCullMode(.back));
    try std.testing.expectEqual(wgpu.WGPUCompareFunction.less_equal, mapCompareOp(.less_or_equal));
    try std.testing.expectEqual(wgpu.WGPULoadOp.clear, mapLoadOp(.clear));
    try std.testing.expectEqual(wgpu.WGPUStoreOp.discard, mapStoreOp(.dont_care));
    try std.testing.expectEqual(wgpu.WGPUAddressMode.repeat, mapAddressMode(.repeat));
    try std.testing.expectEqual(wgpu.WGPUFilterMode.linear, mapFilter(.linear));
    try std.testing.expectEqual(wgpu.WGPUIndexFormat.uint16, mapIndexType(.u16));
    try std.testing.expectEqual(wgpu.WGPUPresentMode.fifo, mapPresentMode(.vsync));

    // Regular sampler must use compare == .undefined (not .never) for WebGPU validation!
    const reg_samp = buildSamplerDescriptor(.{});
    try std.testing.expectEqual(wgpu.WGPUCompareFunction.undefined, reg_samp.compare);
    try std.testing.expectEqual(@as(u16, 1), reg_samp.max_anisotropy);

    // Comparison sampler maps compare_op accurately.
    const cmp_samp = buildSamplerDescriptor(.{ .compare_op = .less_or_equal });
    try std.testing.expectEqual(wgpu.WGPUCompareFunction.less_equal, cmp_samp.compare);

    // Anisotropy and LOD clamps must never panic on NaN, inf, or huge values.
    const nan_samp = buildSamplerDescriptor(.{
        .enable_anisotropy = true,
        .max_anisotropy = std.math.nan(f32),
        .min_lod = std.math.nan(f32),
        .max_lod = std.math.nan(f32),
    });
    try std.testing.expectEqual(@as(u16, 1), nan_samp.max_anisotropy);
    try std.testing.expectEqual(@as(f32, 0.0), nan_samp.lod_min_clamp);
    try std.testing.expectEqual(@as(f32, 32.0), nan_samp.lod_max_clamp);

    const high_aniso = buildSamplerDescriptor(.{
        .enable_anisotropy = true,
        .max_anisotropy = 999999.0,
    });
    try std.testing.expectEqual(@as(u16, 16), high_aniso.max_anisotropy);

    const inf_aniso = buildSamplerDescriptor(.{
        .enable_anisotropy = true,
        .max_anisotropy = std.math.inf(f32),
    });
    try std.testing.expectEqual(@as(u16, 1), inf_aniso.max_anisotropy);
}
