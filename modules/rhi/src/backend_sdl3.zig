//! Production `SDL_GPU` RHI backend (Vulkan, Direct3D 12, Metal).
//!
//! Uses generational handle pools, automatic depth buffer resize management,
//! automatic driver-matched shader bytecode selection (SPIR-V / DXIL / MSL),
//! and reusable transfer staging buffers with `cycle = true` to avoid GPU stalls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const sdl3 = @import("gamique_sdl3");
const platform = @import("gamique_platform");
const types = @import("types.zig");

const c = sdl3.c;

const BufferEntry = struct {
    handle: *c.GPUBuffer,
    size: u32,
};

const TextureEntry = struct {
    handle: *c.GPUTexture,
    width: u32,
    height: u32,
    format: types.TextureFormat,
};

pub const SwapchainFrame = struct {
    width: u32,
    height: u32,
    texture: *c.GPUTexture,
};

pub const CommandBuffer = struct {
    device: *Sdl3Device,
    raw: *c.GPUCommandBuffer,
    swapchain_texture: ?*c.GPUTexture = null,
    swapchain_width: u32 = 0,
    swapchain_height: u32 = 0,
};

pub const CopyPass = struct {
    device: *Sdl3Device,
    raw: *c.GPUCopyPass,

    pub fn uploadBuffer(self: *CopyPass, handle: types.BufferHandle, offset: u32, data: []const u8) types.Error!void {
        if (data.len == 0) return;
        const entry = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        const size: u32 = @intCast(data.len);
        if (offset + size > entry.size) return types.Error.UploadFailed;

        const transfer = try self.device.acquireStagingBuffer(size);
        const mapped = c.SDL_MapGPUTransferBuffer(self.device.raw, transfer, true) orelse {
            sdl3.gpu.logLastError("SDL_MapGPUTransferBuffer");
            return types.Error.UploadFailed;
        };
        const dst: [*]u8 = @ptrCast(mapped);
        @memcpy(dst[0..data.len], data);
        c.SDL_UnmapGPUTransferBuffer(self.device.raw, transfer);

        const src_loc: c.GPUTransferBufferLocation = .{
            .transfer_buffer = transfer,
            .offset = 0,
        };
        const dst_region: c.GPUBufferRegion = .{
            .buffer = entry.handle,
            .offset = offset,
            .size = size,
        };
        c.SDL_UploadToGPUBuffer(self.raw, &src_loc, &dst_region, false);
        self.device.counters.upload_bytes += data.len;
    }

    pub fn uploadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureUploadRegion,
        pixels: []const u8,
    ) types.Error!void {
        if (region.width == 0 or region.height == 0) return;
        const entry = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        const bpp = entry.format.bytesPerPixel() orelse return types.Error.UploadFailed;
        if (region.x + region.width > entry.width or region.y + region.height > entry.height) {
            return types.Error.UploadFailed;
        }
        const expected_bytes: u32 = region.width * region.height * bpp;
        if (pixels.len < expected_bytes) return types.Error.UploadFailed;

        const transfer = try self.device.acquireStagingBuffer(expected_bytes);
        const mapped = c.SDL_MapGPUTransferBuffer(self.device.raw, transfer, true) orelse {
            sdl3.gpu.logLastError("SDL_MapGPUTransferBuffer");
            return types.Error.UploadFailed;
        };
        const dst: [*]u8 = @ptrCast(mapped);
        @memcpy(dst[0..expected_bytes], pixels[0..expected_bytes]);
        c.SDL_UnmapGPUTransferBuffer(self.device.raw, transfer);

        const src_info: c.GPUTextureTransferInfo = .{
            .transfer_buffer = transfer,
            .offset = 0,
            .pixels_per_row = region.width,
            .rows_per_layer = region.height,
        };
        const dst_region: c.GPUTextureRegion = .{
            .texture = entry.handle,
            .mip_level = region.mip_level,
            .layer = region.layer,
            .x = region.x,
            .y = region.y,
            .z = 0,
            .w = region.width,
            .h = region.height,
            .d = 1,
        };
        c.SDL_UploadToGPUTexture(self.raw, &src_info, &dst_region, false);
        self.device.counters.upload_bytes += expected_bytes;
    }

    pub fn end(self: *CopyPass) void {
        c.SDL_EndGPUCopyPass(self.raw);
    }
};

pub const RenderPass = struct {
    device: *Sdl3Device,
    cmd: *c.GPUCommandBuffer,
    raw: *c.GPURenderPass,

    pub fn bindPipeline(self: *RenderPass, handle: types.PipelineHandle) void {
        if (self.device.pipelines.getConst(handle)) |pipe| {
            c.SDL_BindGPUGraphicsPipeline(self.raw, pipe.*);
        }
    }

    pub fn setViewport(self: *RenderPass, vp: types.Viewport) void {
        const sdl_vp: c.GPUViewport = .{
            .x = vp.x,
            .y = vp.y,
            .w = vp.width,
            .h = vp.height,
            .min_depth = vp.min_depth,
            .max_depth = vp.max_depth,
        };
        c.SDL_SetGPUViewport(self.raw, &sdl_vp);
    }

    pub fn setScissor(self: *RenderPass, sc: types.Scissor) void {
        const rect: c.Rect = .{
            .x = sc.x,
            .y = sc.y,
            .w = sc.width,
            .h = sc.height,
        };
        c.SDL_SetGPUScissor(self.raw, &rect);
    }

    pub fn setStencilReference(self: *RenderPass, reference: u8) void {
        c.SDL_SetGPUStencilReference(self.raw, reference);
    }

    pub fn bindFragmentSamplers(self: *RenderPass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        var sdl_bindings: [8]c.GPUTextureSamplerBinding = undefined;
        const count = @min(bindings.len, sdl_bindings.len);
        for (0..count) |i| {
            const tex = self.device.textures.getConst(bindings[i].texture) orelse return;
            const smp = self.device.samplers.getConst(bindings[i].sampler) orelse return;
            sdl_bindings[i] = .{
                .texture = tex.handle,
                .sampler = smp.*,
            };
        }
        c.SDL_BindGPUFragmentSamplers(self.raw, first_slot, &sdl_bindings, @intCast(count));
    }

    pub fn bindVertexBuffers(self: *RenderPass, first_slot: u32, bindings: []const types.BufferBinding) void {
        if (bindings.len == 0) return;
        var sdl_bindings: [8]c.GPUBufferBinding = undefined;
        const count = @min(bindings.len, sdl_bindings.len);
        for (0..count) |i| {
            const buf = self.device.buffers.getConst(bindings[i].buffer) orelse return;
            sdl_bindings[i] = .{
                .buffer = buf.handle,
                .offset = bindings[i].offset,
            };
        }
        c.SDL_BindGPUVertexBuffers(self.raw, first_slot, &sdl_bindings, @intCast(count));
    }

    pub fn bindIndexBuffer(self: *RenderPass, binding: types.BufferBinding, index_type: types.IndexType) void {
        const buf = self.device.buffers.getConst(binding.buffer) orelse return;
        const sdl_binding: c.GPUBufferBinding = .{
            .buffer = buf.handle,
            .offset = binding.offset,
        };
        const elem_size: c.GPUIndexElementSize = switch (index_type) {
            .u16 => .@"16bit",
            .u32 => .@"32bit",
        };
        c.SDL_BindGPUIndexBuffer(self.raw, &sdl_binding, elem_size);
    }

    pub fn pushVertexUniform(self: *RenderPass, slot: u32, data: []const u8) void {
        if (data.len == 0) return;
        c.SDL_PushGPUVertexUniformData(self.cmd, slot, data.ptr, @intCast(data.len));
    }

    pub fn pushFragmentUniform(self: *RenderPass, slot: u32, data: []const u8) void {
        if (data.len == 0) return;
        c.SDL_PushGPUFragmentUniformData(self.cmd, slot, data.ptr, @intCast(data.len));
    }

    pub fn draw(self: *RenderPass, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void {
        c.SDL_DrawGPUPrimitives(self.raw, vertex_count, instance_count, first_vertex, first_instance);
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += (vertex_count / 3) * instance_count;
    }

    pub fn drawIndexed(self: *RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
        c.SDL_DrawGPUIndexedPrimitives(self.raw, index_count, instance_count, first_index, vertex_offset, first_instance);
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += (index_count / 3) * instance_count;
    }

    pub fn end(self: *RenderPass) void {
        c.SDL_EndGPURenderPass(self.raw);
    }
};

const InFlightFence = struct {
    fence: *c.GPUFence,
    submit_ts: core.Timestamp,
};

pub const Sdl3Device = struct {
    gpa: Allocator,
    raw: *c.GPUDevice,
    window: *c.Window,
    supported_formats: c.GPUShaderFormat,
    swapchain_fmt: types.TextureFormat,
    depth_fmt: types.TextureFormat,
    depth_stencil_fmt: types.TextureFormat,
    debug_markers: bool = false,
    depth_tex: ?*c.GPUTexture = null,
    depth_width: u32 = 0,
    depth_height: u32 = 0,

    staging_buffer: ?*c.GPUTransferBuffer = null,
    staging_capacity: u32 = 0,

    buffers: core.HandlePool(types.BufferHandle.tag_type, BufferEntry) = .{},
    textures: core.HandlePool(types.TextureHandle.tag_type, TextureEntry) = .{},
    samplers: core.HandlePool(types.SamplerHandle.tag_type, *c.GPUSampler) = .{},
    shaders: core.HandlePool(types.ShaderHandle.tag_type, *c.GPUShader) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, *c.GPUGraphicsPipeline) = .{},
    counters: types.DrawCounters = .{},

    in_flight_fences: [8]?InFlightFence = @splat(null),
    timing_stats: types.GpuTimingStats = .{},

    pub fn init(gpa: Allocator, win: *platform.SdlWindow, config: types.DeviceConfig) types.Error!Sdl3Device {
        const wanted_formats: c.GPUShaderFormat =
            c.GPU_SHADERFORMAT_SPIRV | c.GPU_SHADERFORMAT_DXIL | c.GPU_SHADERFORMAT_MSL;

        const driver_ptr: ?[*:0]const u8 = if (config.preferred_driver) |d| d.ptr else null;
        const dev = c.SDL_CreateGPUDevice(wanted_formats, config.debug_validation, driver_ptr) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUDevice");
            return types.Error.DeviceInitFailed;
        };
        errdefer c.SDL_DestroyGPUDevice(dev);

        if (!c.SDL_ClaimWindowForGPUDevice(dev, win.handle)) {
            sdl3.gpu.logLastError("SDL_ClaimWindowForGPUDevice");
            return types.Error.SwapchainClaimFailed;
        }
        errdefer c.SDL_ReleaseWindowFromGPUDevice(dev, win.handle);

        const desired_present: c.GPUPresentMode = switch (config.present_mode) {
            .vsync => .vsync,
            .mailbox => .mailbox,
            .immediate => .immediate,
        };
        if (desired_present != .vsync and c.SDL_WindowSupportsGPUPresentMode(dev, win.handle, desired_present)) {
            _ = c.SDL_SetGPUSwapchainParameters(dev, win.handle, .sdr, desired_present);
        }

        const sc_sdl_fmt = c.SDL_GetGPUSwapchainTextureFormat(dev, win.handle);
        const sc_fmt = fromSdlTextureFormat(sc_sdl_fmt);
        const depth_fmt = chooseDepthFormat(dev);
        const depth_stencil_fmt = chooseDepthStencilFormat(dev, depth_fmt);

        const driver_name: []const u8 = if (c.SDL_GetGPUDeviceDriver(dev)) |p| std.mem.span(p) else "unknown";
        core.log.rhi.info("SDL_GPU initialized (driver={s}, swapchain={t}, depth={t}, depth_stencil={t})", .{
            driver_name,
            sc_fmt,
            depth_fmt,
            depth_stencil_fmt,
        });

        var self: Sdl3Device = .{
            .gpa = gpa,
            .raw = dev,
            .window = win.handle,
            .supported_formats = c.SDL_GetGPUShaderFormats(dev),
            .swapchain_fmt = sc_fmt,
            .depth_fmt = depth_fmt,
            .depth_stencil_fmt = depth_stencil_fmt,
            .debug_markers = config.debug_validation,
        };
        try self.ensureDepthTexture(win.pixel_width, win.pixel_height);
        return self;
    }

    pub fn deinit(self: *Sdl3Device) void {
        _ = c.SDL_WaitForGPUIdle(self.raw);

        for (&self.in_flight_fences) |*slot| {
            if (slot.*) |entry| {
                c.SDL_ReleaseGPUFence(self.raw, entry.fence);
                slot.* = null;
            }
        }

        for (self.pipelines.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUGraphicsPipeline(self.raw, slot.value);
        }
        for (self.shaders.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUShader(self.raw, slot.value);
        }
        for (self.samplers.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUSampler(self.raw, slot.value);
        }
        for (self.textures.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUTexture(self.raw, slot.value.handle);
        }
        for (self.buffers.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUBuffer(self.raw, slot.value.handle);
        }

        if (self.depth_tex) |dt| c.SDL_ReleaseGPUTexture(self.raw, dt);
        if (self.staging_buffer) |sb| c.SDL_ReleaseGPUTransferBuffer(self.raw, sb);

        self.pipelines.deinit(self.gpa);
        self.shaders.deinit(self.gpa);
        self.samplers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
        self.buffers.deinit(self.gpa);

        c.SDL_ReleaseWindowFromGPUDevice(self.raw, self.window);
        c.SDL_DestroyGPUDevice(self.raw);
    }

    pub fn driverName(self: *const Sdl3Device) []const u8 {
        return if (c.SDL_GetGPUDeviceDriver(self.raw)) |p| std.mem.span(p) else "unknown";
    }

    pub fn swapchainFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.swapchain_fmt;
    }

    pub fn depthFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.depth_fmt;
    }

    pub fn depthStencilFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.depth_stencil_fmt;
    }

    pub fn supportsTextureFormat(self: *const Sdl3Device, format: types.TextureFormat, usage: types.TextureUsage) bool {
        return c.SDL_GPUTextureSupportsFormat(
            self.raw,
            toSdlTextureFormat(format),
            .@"2d",
            toSdlTextureUsage(usage),
        );
    }

    pub fn supportsSampleCount(self: *const Sdl3Device, format: types.TextureFormat, sample_count: types.SampleCount) bool {
        if (sample_count == .x1) return true;
        return c.SDL_GPUTextureSupportsSampleCount(
            self.raw,
            toSdlTextureFormat(format),
            toSdlSampleCount(sample_count),
        );
    }

    pub fn resetFrameCounters(self: *Sdl3Device) void {
        self.counters = .{};
    }

    pub fn frameCounters(self: *const Sdl3Device) types.DrawCounters {
        return self.counters;
    }

    pub fn gpuTimingStats(self: *const Sdl3Device) types.GpuTimingStats {
        return self.timing_stats;
    }

    fn acquireStagingBuffer(self: *Sdl3Device, needed_bytes: u32) types.Error!*c.GPUTransferBuffer {
        if (self.staging_buffer) |existing| {
            if (self.staging_capacity >= needed_bytes) return existing;
            c.SDL_ReleaseGPUTransferBuffer(self.raw, existing);
            self.staging_buffer = null;
            self.staging_capacity = 0;
        }

        const alloc_size = @max(needed_bytes, @max(self.staging_capacity * 2, 256 * 1024));
        const info: c.GPUTransferBufferCreateInfo = .{
            .usage = .upload,
            .size = alloc_size,
        };
        const tb = c.SDL_CreateGPUTransferBuffer(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTransferBuffer");
            return types.Error.ResourceCreationFailed;
        };
        self.staging_buffer = tb;
        self.staging_capacity = alloc_size;
        return tb;
    }

    fn ensureDepthTexture(self: *Sdl3Device, width: u32, height: u32) types.Error!void {
        if (width == 0 or height == 0) return;
        if (self.depth_tex != null and self.depth_width == width and self.depth_height == height) return;

        if (self.depth_tex) |old| {
            c.SDL_ReleaseGPUTexture(self.raw, old);
            self.depth_tex = null;
        }

        const info: c.GPUTextureCreateInfo = .{
            .type = .@"2d",
            .format = toSdlTextureFormat(self.depth_fmt),
            .usage = c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET,
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .@"1",
        };
        const tex = c.SDL_CreateGPUTexture(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTexture(depth)");
            return types.Error.ResourceCreationFailed;
        };
        self.depth_tex = tex;
        self.depth_width = width;
        self.depth_height = height;
    }

    pub fn createBuffer(self: *Sdl3Device, desc: types.BufferDesc) types.Error!types.BufferHandle {
        var usage: c.GPUBufferUsageFlags = 0;
        if (desc.usage.vertex) usage |= c.GPU_BUFFERUSAGE_VERTEX;
        if (desc.usage.index) usage |= c.GPU_BUFFERUSAGE_INDEX;
        if (desc.usage.indirect) usage |= c.GPU_BUFFERUSAGE_INDIRECT;
        if (desc.usage.graphics_storage_read) usage |= c.GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ;
        if (desc.usage.compute_storage_read) usage |= c.GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ;
        if (desc.usage.compute_storage_write) usage |= c.GPU_BUFFERUSAGE_COMPUTE_STORAGE_WRITE;

        const info: c.GPUBufferCreateInfo = .{
            .usage = usage,
            .size = desc.size,
        };
        const buf = c.SDL_CreateGPUBuffer(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUBuffer");
            return types.Error.ResourceCreationFailed;
        };
        return self.buffers.insert(self.gpa, .{ .handle = buf, .size = desc.size }) catch {
            c.SDL_ReleaseGPUBuffer(self.raw, buf);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyBuffer(self: *Sdl3Device, handle: types.BufferHandle) void {
        if (self.buffers.remove(self.gpa, handle)) |entry| {
            c.SDL_ReleaseGPUBuffer(self.raw, entry.handle);
        }
    }

    pub fn createTexture(self: *Sdl3Device, desc: types.TextureDesc) types.Error!types.TextureHandle {
        const info: c.GPUTextureCreateInfo = .{
            .type = .@"2d",
            .format = toSdlTextureFormat(desc.format),
            .usage = toSdlTextureUsage(desc.usage),
            .width = desc.width,
            .height = desc.height,
            .layer_count_or_depth = 1,
            .num_levels = desc.mip_levels,
            .sample_count = toSdlSampleCount(desc.sample_count),
        };
        const tex = c.SDL_CreateGPUTexture(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTexture");
            return types.Error.ResourceCreationFailed;
        };
        if (self.debug_markers and desc.label.len > 0) {
            var name_buf: [128]u8 = undefined;
            const n = @min(desc.label.len, name_buf.len - 1);
            @memcpy(name_buf[0..n], desc.label[0..n]);
            name_buf[n] = 0;
            c.SDL_SetGPUTextureName(self.raw, tex, @ptrCast(&name_buf));
        }
        return self.textures.insert(self.gpa, .{
            .handle = tex,
            .width = desc.width,
            .height = desc.height,
            .format = desc.format,
        }) catch {
            c.SDL_ReleaseGPUTexture(self.raw, tex);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyTexture(self: *Sdl3Device, handle: types.TextureHandle) void {
        if (self.textures.remove(self.gpa, handle)) |entry| {
            c.SDL_ReleaseGPUTexture(self.raw, entry.handle);
        }
    }

    pub fn createSampler(self: *Sdl3Device, desc: types.SamplerDesc) types.Error!types.SamplerHandle {
        const info: c.GPUSamplerCreateInfo = .{
            .min_filter = toSdlFilter(desc.min_filter),
            .mag_filter = toSdlFilter(desc.mag_filter),
            .mipmap_mode = toSdlMipmapMode(desc.mipmap_mode),
            .address_mode_u = toSdlAddressMode(desc.address_mode_u),
            .address_mode_v = toSdlAddressMode(desc.address_mode_v),
            .address_mode_w = toSdlAddressMode(desc.address_mode_w),
            .min_lod = desc.min_lod,
            .max_lod = desc.max_lod,
            .max_anisotropy = desc.max_anisotropy,
            .enable_anisotropy = desc.enable_anisotropy,
        };
        const smp = c.SDL_CreateGPUSampler(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUSampler");
            return types.Error.ResourceCreationFailed;
        };
        return self.samplers.insert(self.gpa, smp) catch {
            c.SDL_ReleaseGPUSampler(self.raw, smp);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroySampler(self: *Sdl3Device, handle: types.SamplerHandle) void {
        if (self.samplers.remove(self.gpa, handle)) |smp| {
            c.SDL_ReleaseGPUSampler(self.raw, smp);
        }
    }

    pub fn createShader(self: *Sdl3Device, desc: types.ShaderDesc) types.Error!types.ShaderHandle {
        var selected_code: ?[]const u8 = null;
        var selected_fmt: c.GPUShaderFormat = c.GPU_SHADERFORMAT_INVALID;
        var entrypoint: [*:0]const u8 = desc.entrypoint.ptr;

        if ((self.supported_formats & c.GPU_SHADERFORMAT_SPIRV) != 0 and desc.spirv != null) {
            selected_code = desc.spirv.?;
            selected_fmt = c.GPU_SHADERFORMAT_SPIRV;
        } else if ((self.supported_formats & c.GPU_SHADERFORMAT_DXIL) != 0 and desc.dxil != null) {
            selected_code = desc.dxil.?;
            selected_fmt = c.GPU_SHADERFORMAT_DXIL;
        } else if ((self.supported_formats & c.GPU_SHADERFORMAT_MSL) != 0 and desc.msl != null) {
            selected_code = desc.msl.?;
            selected_fmt = c.GPU_SHADERFORMAT_MSL;
            // Metal entrypoints translated by SPIRV-Cross/shadercross use "main0".
            if (std.mem.eql(u8, desc.entrypoint, "main")) entrypoint = "main0";
        }

        const code = selected_code orelse return types.Error.UnsupportedShaderFormat;
        const info: c.GPUShaderCreateInfo = .{
            .code_size = code.len,
            .code = code.ptr,
            .entrypoint = entrypoint,
            .format = selected_fmt,
            .stage = switch (desc.stage) {
                .vertex => .vertex,
                .fragment => .fragment,
            },
            .num_samplers = desc.num_samplers,
            .num_storage_textures = desc.num_storage_textures,
            .num_storage_buffers = desc.num_storage_buffers,
            .num_uniform_buffers = desc.num_uniform_buffers,
        };
        const shader = c.SDL_CreateGPUShader(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUShader");
            return types.Error.ResourceCreationFailed;
        };
        return self.shaders.insert(self.gpa, shader) catch {
            c.SDL_ReleaseGPUShader(self.raw, shader);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyShader(self: *Sdl3Device, handle: types.ShaderHandle) void {
        if (self.shaders.remove(self.gpa, handle)) |shader| {
            c.SDL_ReleaseGPUShader(self.raw, shader);
        }
    }

    pub fn createGraphicsPipeline(self: *Sdl3Device, desc: types.GraphicsPipelineDesc) types.Error!types.PipelineHandle {
        const vs = (self.shaders.getConst(desc.vertex_shader) orelse return types.Error.InvalidHandle).*;
        const fs = (self.shaders.getConst(desc.fragment_shader) orelse return types.Error.InvalidHandle).*;

        var vb_descs: [8]c.GPUVertexBufferDescription = undefined;
        const vb_count = @min(desc.vertex_buffers.len, vb_descs.len);
        for (0..vb_count) |i| {
            vb_descs[i] = .{
                .slot = desc.vertex_buffers[i].slot,
                .pitch = desc.vertex_buffers[i].stride,
                .input_rate = switch (desc.vertex_buffers[i].input_rate) {
                    .vertex => .vertex,
                    .instance => .instance,
                },
                .instance_step_rate = 0,
            };
        }

        var attrs: [16]c.GPUVertexAttribute = undefined;
        const attr_count = @min(desc.vertex_attributes.len, attrs.len);
        for (0..attr_count) |i| {
            attrs[i] = .{
                .location = desc.vertex_attributes[i].location,
                .buffer_slot = desc.vertex_attributes[i].buffer_slot,
                .format = toSdlVertexFormat(desc.vertex_attributes[i].format),
                .offset = desc.vertex_attributes[i].offset,
            };
        }

        const color_targets = [_]c.GPUColorTargetDescription{.{
            .format = toSdlTextureFormat(desc.color_format),
            .blend_state = toSdlBlendState(desc.blend_mode),
        }};

        const info: c.GPUGraphicsPipelineCreateInfo = .{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_input_state = .{
                .vertex_buffer_descriptions = if (vb_count > 0) &vb_descs else null,
                .num_vertex_buffers = @intCast(vb_count),
                .vertex_attributes = if (attr_count > 0) &attrs else null,
                .num_vertex_attributes = @intCast(attr_count),
            },
            .primitive_type = switch (desc.topology) {
                .triangle_list => .trianglelist,
                .triangle_strip => .trianglestrip,
                .line_list => .linelist,
                .line_strip => .linestrip,
            },
            .rasterizer_state = .{
                .fill_mode = .fill,
                .cull_mode = switch (desc.cull_mode) {
                    .none => .none,
                    .front => .front,
                    .back => .back,
                },
                .front_face = switch (desc.front_face) {
                    .ccw => .counter_clockwise,
                    .cw => .clockwise,
                },
                .enable_depth_clip = true,
            },
            .multisample_state = .{
                .sample_count = toSdlSampleCount(desc.sample_count),
            },
            .depth_stencil_state = .{
                .compare_op = toSdlCompareOp(desc.depth_compare),
                .front_stencil_state = toSdlStencilOpState(desc.front_stencil),
                .back_stencil_state = toSdlStencilOpState(desc.back_stencil),
                .compare_mask = desc.stencil_compare_mask,
                .write_mask = desc.stencil_write_mask,
                .enable_depth_test = desc.depth_test,
                .enable_depth_write = desc.depth_write,
                .enable_stencil_test = desc.stencil_test,
            },
            .target_info = .{
                .color_target_descriptions = &color_targets,
                .num_color_targets = 1,
                .depth_stencil_format = if (desc.depth_format) |df| toSdlTextureFormat(df) else .invalid,
                .has_depth_stencil_target = desc.depth_format != null,
            },
        };

        const pipe = c.SDL_CreateGPUGraphicsPipeline(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUGraphicsPipeline");
            return types.Error.ResourceCreationFailed;
        };
        return self.pipelines.insert(self.gpa, pipe) catch {
            c.SDL_ReleaseGPUGraphicsPipeline(self.raw, pipe);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyGraphicsPipeline(self: *Sdl3Device, handle: types.PipelineHandle) void {
        if (self.pipelines.remove(self.gpa, handle)) |pipe| {
            c.SDL_ReleaseGPUGraphicsPipeline(self.raw, pipe);
        }
    }

    pub fn beginCommandBuffer(self: *Sdl3Device) types.Error!CommandBuffer {
        const raw = c.SDL_AcquireGPUCommandBuffer(self.raw) orelse {
            sdl3.gpu.logLastError("SDL_AcquireGPUCommandBuffer");
            return types.Error.CommandBufferFailed;
        };
        return .{ .device = self, .raw = raw };
    }

    pub fn acquireSwapchain(self: *Sdl3Device, cmd: *CommandBuffer, win: *platform.SdlWindow) types.Error!?SwapchainFrame {
        var sc_tex: ?*c.GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd.raw, win.handle, &sc_tex, &w, &h)) {
            sdl3.gpu.logLastError("SDL_WaitAndAcquireGPUSwapchainTexture");
            return types.Error.SwapchainAcquireFailed;
        }
        const tex = sc_tex orelse return null;
        if (w == 0 or h == 0) return null;

        try self.ensureDepthTexture(w, h);
        cmd.swapchain_texture = tex;
        cmd.swapchain_width = w;
        cmd.swapchain_height = h;
        return .{ .width = w, .height = h, .texture = tex };
    }

    pub fn beginCopyPass(self: *Sdl3Device, cmd: *CommandBuffer) types.Error!CopyPass {
        const raw = c.SDL_BeginGPUCopyPass(cmd.raw) orelse {
            sdl3.gpu.logLastError("SDL_BeginGPUCopyPass");
            return types.Error.PassFailed;
        };
        return .{ .device = self, .raw = raw };
    }

    pub fn beginRenderPass(self: *Sdl3Device, cmd: *CommandBuffer, desc: types.RenderPassDesc) types.Error!RenderPass {
        var color_infos: [4]c.GPUColorTargetInfo = undefined;
        const color_count = @min(desc.color_attachments.len, color_infos.len);
        for (0..color_count) |i| {
            const att = desc.color_attachments[i];
            const tex: *c.GPUTexture = switch (att.target) {
                .swapchain => cmd.swapchain_texture orelse return types.Error.PassFailed,
                .texture => |h| (self.textures.getConst(h) orelse return types.Error.InvalidHandle).handle,
            };
            const resolve_tex: ?*c.GPUTexture = if (att.resolve_target) |rt| switch (rt) {
                .swapchain => cmd.swapchain_texture orelse return types.Error.PassFailed,
                .texture => |h| (self.textures.getConst(h) orelse return types.Error.InvalidHandle).handle,
            } else null;

            color_infos[i] = .{
                .texture = tex,
                .mip_level = att.mip_level,
                .clear_color = .{
                    .r = att.clear_color.r,
                    .g = att.clear_color.g,
                    .b = att.clear_color.b,
                    .a = att.clear_color.a,
                },
                .load_op = toSdlLoadOp(att.load_op),
                .store_op = toSdlStoreOp(att.store_op),
                .resolve_texture = resolve_tex,
                .resolve_mip_level = att.resolve_mip_level,
                .cycle = att.cycle,
                .cycle_resolve_texture = att.cycle_resolve_texture,
            };
        }

        var depth_info: c.GPUDepthStencilTargetInfo = undefined;
        var depth_ptr: ?*const c.GPUDepthStencilTargetInfo = null;
        if (desc.depth_attachment) |da| {
            const dtex: ?*c.GPUTexture = if (da.use_default_depth)
                self.depth_tex
            else if (self.textures.getConst(da.texture)) |entry|
                entry.handle
            else
                null;

            if (dtex) |tex| {
                depth_info = .{
                    .texture = tex,
                    .clear_depth = da.clear_depth,
                    .load_op = toSdlLoadOp(da.load_op),
                    .store_op = toSdlStoreOp(da.store_op),
                    .stencil_load_op = toSdlLoadOp(da.stencil_load_op),
                    .stencil_store_op = toSdlStoreOp(da.stencil_store_op),
                    .cycle = (da.load_op == .clear),
                    .clear_stencil = da.clear_stencil,
                };
                depth_ptr = &depth_info;
            }
        }

        const raw = c.SDL_BeginGPURenderPass(
            cmd.raw,
            if (color_count > 0) &color_infos else null,
            @intCast(color_count),
            depth_ptr,
        ) orelse {
            sdl3.gpu.logLastError("SDL_BeginGPURenderPass");
            return types.Error.PassFailed;
        };
        self.counters.render_passes += 1;
        return .{ .device = self, .cmd = cmd.raw, .raw = raw };
    }

    pub fn pushDebugGroup(self: *Sdl3Device, cmd: *CommandBuffer, name: [:0]const u8) void {
        if (self.debug_markers) {
            c.SDL_PushGPUDebugGroup(cmd.raw, name.ptr);
        }
    }

    pub fn popDebugGroup(self: *Sdl3Device, cmd: *CommandBuffer) void {
        if (self.debug_markers) {
            c.SDL_PopGPUDebugGroup(cmd.raw);
        }
    }

    pub fn pollGpuTimings(self: *Sdl3Device, io: core.Io) void {
        const now_ts = core.compat.now(io);
        var active: u32 = 0;
        for (&self.in_flight_fences) |*slot| {
            if (slot.*) |entry| {
                if (c.SDL_QueryGPUFence(self.raw, entry.fence)) {
                    self.timing_stats.last_gpu_frame_ns = core.compat.elapsedNs(entry.submit_ts, now_ts);
                    self.timing_stats.completed_gpu_frames += 1;
                    c.SDL_ReleaseGPUFence(self.raw, entry.fence);
                    slot.* = null;
                } else {
                    active += 1;
                }
            }
        }
        self.timing_stats.in_flight_frames = active;
    }

    pub fn submit(_: *Sdl3Device, cmd: *CommandBuffer) types.Error!void {
        if (!c.SDL_SubmitGPUCommandBuffer(cmd.raw)) {
            sdl3.gpu.logLastError("SDL_SubmitGPUCommandBuffer");
            return types.Error.SubmitFailed;
        }
    }

    pub fn submitTimed(self: *Sdl3Device, cmd: *CommandBuffer, io: core.Io) types.Error!void {
        self.pollGpuTimings(io);

        var free_idx: ?usize = null;
        for (self.in_flight_fences, 0..) |slot, i| {
            if (slot == null) {
                free_idx = i;
                break;
            }
        }

        if (free_idx == null) {
            if (self.in_flight_fences[0]) |oldest| {
                const fences = [_]*c.GPUFence{oldest.fence};
                _ = c.SDL_WaitForGPUFences(self.raw, true, &fences, 1);
                self.timing_stats.last_gpu_frame_ns = core.compat.elapsedNs(oldest.submit_ts, core.compat.now(io));
                self.timing_stats.completed_gpu_frames += 1;
                c.SDL_ReleaseGPUFence(self.raw, oldest.fence);
                self.in_flight_fences[0] = null;
                free_idx = 0;
            }
        }

        const submit_ts = core.compat.now(io);
        const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd.raw) orelse {
            sdl3.gpu.logLastError("SDL_SubmitGPUCommandBufferAndAcquireFence");
            return types.Error.SubmitFailed;
        };
        self.in_flight_fences[free_idx.?] = .{
            .fence = fence,
            .submit_ts = submit_ts,
        };
        self.timing_stats.in_flight_frames += 1;
    }

    pub fn cancel(_: *Sdl3Device, cmd: *CommandBuffer) void {
        _ = c.SDL_CancelGPUCommandBuffer(cmd.raw);
    }

    pub fn waitIdle(self: *Sdl3Device) void {
        _ = c.SDL_WaitForGPUIdle(self.raw);
    }
};

fn chooseDepthFormat(dev: *c.GPUDevice) types.TextureFormat {
    if (c.SDL_GPUTextureSupportsFormat(dev, .d32_float, .@"2d", c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET)) {
        return .d32_float;
    }
    if (c.SDL_GPUTextureSupportsFormat(dev, .d24_unorm, .@"2d", c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET)) {
        return .d24_unorm;
    }
    return .d16_unorm;
}

fn chooseDepthStencilFormat(dev: *c.GPUDevice, fallback_depth: types.TextureFormat) types.TextureFormat {
    if (c.SDL_GPUTextureSupportsFormat(dev, .d24_unorm_s8_uint, .@"2d", c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET)) {
        return .d24_unorm_s8_uint;
    }
    if (c.SDL_GPUTextureSupportsFormat(dev, .d32_float_s8_uint, .@"2d", c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET)) {
        return .d32_float_s8_uint;
    }
    return fallback_depth;
}

fn toSdlTextureUsage(usage: types.TextureUsage) c.GPUTextureUsageFlags {
    var flags: c.GPUTextureUsageFlags = 0;
    if (usage.sampler) flags |= c.GPU_TEXTUREUSAGE_SAMPLER;
    if (usage.color_target) flags |= c.GPU_TEXTUREUSAGE_COLOR_TARGET;
    if (usage.depth_stencil_target) flags |= c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET;
    if (usage.compute_storage_read) flags |= c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_READ;
    if (usage.compute_storage_write) flags |= c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE;
    return flags;
}

fn toSdlSampleCount(sc: types.SampleCount) c.GPUSampleCount {
    return switch (sc) {
        .x1 => .@"1",
        .x2 => .@"2",
        .x4 => .@"4",
        .x8 => .@"8",
    };
}

fn toSdlFilter(f: types.Filter) c.GPUFilter {
    return switch (f) {
        .nearest => .nearest,
        .linear => .linear,
    };
}

fn toSdlMipmapMode(m: types.MipmapMode) c.GPUSamplerMipmapMode {
    return switch (m) {
        .nearest => .nearest,
        .linear => .linear,
    };
}

fn toSdlAddressMode(a: types.AddressMode) c.GPUSamplerAddressMode {
    return switch (a) {
        .repeat => .repeat,
        .mirrored_repeat => .mirrored_repeat,
        .clamp_to_edge => .clamp_to_edge,
    };
}

fn toSdlStencilOp(op: types.StencilOp) c.GPUStencilOp {
    return switch (op) {
        .keep => .keep,
        .zero => .zero,
        .replace => .replace,
        .increment_and_clamp => .increment_and_clamp,
        .decrement_and_clamp => .decrement_and_clamp,
        .invert => .invert,
        .increment_and_wrap => .increment_and_wrap,
        .decrement_and_wrap => .decrement_and_wrap,
    };
}

fn toSdlStencilOpState(st: types.StencilOpState) c.GPUStencilOpState {
    return .{
        .fail_op = toSdlStencilOp(st.fail_op),
        .pass_op = toSdlStencilOp(st.pass_op),
        .depth_fail_op = toSdlStencilOp(st.depth_fail_op),
        .compare_op = toSdlCompareOp(st.compare_op),
    };
}

fn toSdlTextureFormat(fmt: types.TextureFormat) c.GPUTextureFormat {
    return switch (fmt) {
        .r8_unorm => .r8_unorm,
        .rgba8_unorm => .r8g8b8a8_unorm,
        .rgba8_srgb => .r8g8b8a8_unorm_srgb,
        .bgra8_unorm => .b8g8r8a8_unorm,
        .bgra8_srgb => .b8g8r8a8_unorm_srgb,
        .r32_float => .r32_float,
        .rgba16_float => .r16g16b16a16_float,
        .rgba32_float => .r32g32b32a32_float,
        .d16_unorm => .d16_unorm,
        .d24_unorm => .d24_unorm,
        .d32_float => .d32_float,
        .d24_unorm_s8_uint => .d24_unorm_s8_uint,
        .d32_float_s8_uint => .d32_float_s8_uint,
    };
}

fn fromSdlTextureFormat(fmt: c.GPUTextureFormat) types.TextureFormat {
    return switch (fmt) {
        .r8_unorm => .r8_unorm,
        .r8g8b8a8_unorm => .rgba8_unorm,
        .r8g8b8a8_unorm_srgb => .rgba8_srgb,
        .b8g8r8a8_unorm => .bgra8_unorm,
        .b8g8r8a8_unorm_srgb => .bgra8_srgb,
        .r32_float => .r32_float,
        .r16g16b16a16_float => .rgba16_float,
        .r32g32b32a32_float => .rgba32_float,
        .d16_unorm => .d16_unorm,
        .d24_unorm => .d24_unorm,
        .d32_float => .d32_float,
        .d24_unorm_s8_uint => .d24_unorm_s8_uint,
        .d32_float_s8_uint => .d32_float_s8_uint,
        else => .bgra8_unorm,
    };
}

fn toSdlVertexFormat(fmt: types.VertexFormat) c.GPUVertexElementFormat {
    return switch (fmt) {
        .float => .float,
        .float2 => .float2,
        .float3 => .float3,
        .float4 => .float4,
        .uint => .uint,
        .ubyte4_norm => .ubyte4_norm,
    };
}

fn toSdlCompareOp(op: types.CompareOp) c.GPUCompareOp {
    return switch (op) {
        .never => .never,
        .less => .less,
        .equal => .equal,
        .less_or_equal => .less_or_equal,
        .greater => .greater,
        .not_equal => .not_equal,
        .greater_or_equal => .greater_or_equal,
        .always => .always,
    };
}

fn toSdlBlendState(mode: types.BlendMode) c.GPUColorTargetBlendState {
    return switch (mode) {
        .opaque_solid => .{ .enable_blend = false },
        .alpha_blend => .{
            .src_color_blendfactor = .src_alpha,
            .dst_color_blendfactor = .one_minus_src_alpha,
            .color_blend_op = .add,
            .src_alpha_blendfactor = .one,
            .dst_alpha_blendfactor = .one_minus_src_alpha,
            .alpha_blend_op = .add,
            .enable_blend = true,
        },
        .additive => .{
            .src_color_blendfactor = .src_alpha,
            .dst_color_blendfactor = .one,
            .color_blend_op = .add,
            .src_alpha_blendfactor = .one,
            .dst_alpha_blendfactor = .one,
            .alpha_blend_op = .add,
            .enable_blend = true,
        },
        .multiply => .{
            .src_color_blendfactor = .dst_color,
            .dst_color_blendfactor = .zero,
            .color_blend_op = .add,
            .src_alpha_blendfactor = .zero,
            .dst_alpha_blendfactor = .one,
            .alpha_blend_op = .add,
            .enable_blend = true,
        },
    };
}

fn toSdlLoadOp(op: types.LoadOp) c.GPULoadOp {
    return switch (op) {
        .load => .load,
        .clear => .clear,
        .dont_care => .dont_care,
    };
}

fn toSdlStoreOp(op: types.StoreOp) c.GPUStoreOp {
    return switch (op) {
        .store => .store,
        .dont_care => .dont_care,
        .resolve => .resolve,
        .resolve_and_store => .resolve_and_store,
    };
}
