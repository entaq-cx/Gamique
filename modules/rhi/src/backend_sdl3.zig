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
    layer_count: u32,
    mip_levels: u32,
    texture_type: types.TextureType,
    format: types.TextureFormat,
};

const PipelineEntry = struct {
    handle: *c.GPUGraphicsPipeline,
    topology: types.PrimitiveTopology,
};

const SharedFence = struct {
    raw: *c.GPUFence,
    ref_count: u32,

    fn retain(self: *SharedFence) void {
        self.ref_count += 1;
    }

    fn release(self: *SharedFence, gpa: Allocator, dev: *c.GPUDevice) void {
        std.debug.assert(self.ref_count > 0);
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            c.SDL_ReleaseGPUFence(dev, self.raw);
            gpa.destroy(self);
        }
    }
};

const ReadbackEntry = struct {
    transfer_buffer: ?*c.GPUTransferBuffer = null,
    byte_size: u32 = 0,
    fence: ?*SharedFence = null,
    status: types.ReadbackStatus = .pending,
    submitted: bool = false,
};

pub const max_claimed_windows: usize = 16;
pub const max_pending_readbacks_per_cmd: usize = 16;

pub const SwapchainFrame = struct {
    width: u32,
    height: u32,
    texture: *c.GPUTexture,
};

pub const CommandBuffer = struct {
    device: *Sdl3Device,
    raw: *c.GPUCommandBuffer,
    swapchain_texture: ?*c.GPUTexture = null,
    swapchain_depth_tex: ?*c.GPUTexture = null,
    swapchain_width: u32 = 0,
    swapchain_height: u32 = 0,
    pending_readbacks: [max_pending_readbacks_per_cmd]types.ReadbackHandle = @splat(.invalid),
    pending_readback_count: usize = 0,
};

pub const CopyPass = struct {
    device: *Sdl3Device,
    cmd: *CommandBuffer,
    raw: *c.GPUCopyPass,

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
        const entry = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (data.len == 0) return;
        const size = try types.validateBufferUpload(entry.size, offset, data.len);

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
        c.SDL_UploadToGPUBuffer(self.raw, &src_loc, &dst_region, cycle);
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
            .pixels_per_row = if (entry.format.isCompressed()) 0 else region.width,
            .rows_per_layer = if (entry.format.isCompressed()) 0 else region.height,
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
        c.SDL_UploadToGPUTexture(self.raw, &src_info, &dst_region, region.cycle);
        self.device.counters.upload_bytes += expected_bytes;
    }

    pub fn downloadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureDownloadRegion,
    ) types.Error!types.ReadbackHandle {
        const entry = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        if (self.cmd.pending_readback_count >= max_pending_readbacks_per_cmd) {
            return types.Error.ReadbackFailed;
        }
        const byte_size = try types.validateTextureDownloadLayered(
            entry.width,
            entry.height,
            entry.layer_count,
            entry.mip_levels,
            entry.format,
            region,
        );
        if (byte_size == 0) return types.Error.ReadbackFailed;

        const info: c.GPUTransferBufferCreateInfo = .{
            .usage = .download,
            .size = byte_size,
        };
        const tb = c.SDL_CreateGPUTransferBuffer(self.device.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTransferBuffer(download)");
            return types.Error.ResourceCreationFailed;
        };
        errdefer c.SDL_ReleaseGPUTransferBuffer(self.device.raw, tb);

        const src_region: c.GPUTextureRegion = .{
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
        const dst_info: c.GPUTextureTransferInfo = .{
            .transfer_buffer = tb,
            .offset = 0,
            .pixels_per_row = if (entry.format.isCompressed()) 0 else region.width,
            .rows_per_layer = if (entry.format.isCompressed()) 0 else region.height,
        };
        c.SDL_DownloadFromGPUTexture(self.raw, &src_region, &dst_info);

        const rh = self.device.readbacks.insert(self.device.gpa, .{
            .transfer_buffer = tb,
            .byte_size = byte_size,
            .status = .pending,
            .submitted = false,
        }) catch return types.Error.OutOfMemory;
        self.cmd.pending_readbacks[self.cmd.pending_readback_count] = rh;
        self.cmd.pending_readback_count += 1;
        return rh;
    }

    pub fn downloadBuffer(
        self: *CopyPass,
        handle: types.BufferHandle,
        region: types.BufferDownloadRegion,
    ) types.Error!types.ReadbackHandle {
        const entry = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (self.cmd.pending_readback_count >= max_pending_readbacks_per_cmd) {
            return types.Error.ReadbackFailed;
        }
        const byte_size = try types.validateBufferDownload(entry.size, region);
        if (byte_size == 0) return types.Error.ReadbackFailed;

        const info: c.GPUTransferBufferCreateInfo = .{
            .usage = .download,
            .size = byte_size,
        };
        const tb = c.SDL_CreateGPUTransferBuffer(self.device.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTransferBuffer(download)");
            return types.Error.ResourceCreationFailed;
        };
        errdefer c.SDL_ReleaseGPUTransferBuffer(self.device.raw, tb);

        const src_region: c.GPUBufferRegion = .{
            .buffer = entry.handle,
            .offset = region.offset,
            .size = byte_size,
        };
        const dst_loc: c.GPUTransferBufferLocation = .{
            .transfer_buffer = tb,
            .offset = 0,
        };
        c.SDL_DownloadFromGPUBuffer(self.raw, &src_region, &dst_loc);

        const rh = self.device.readbacks.insert(self.device.gpa, .{
            .transfer_buffer = tb,
            .byte_size = byte_size,
            .status = .pending,
            .submitted = false,
        }) catch return types.Error.OutOfMemory;
        self.cmd.pending_readbacks[self.cmd.pending_readback_count] = rh;
        self.cmd.pending_readback_count += 1;
        return rh;
    }

    pub fn end(self: *CopyPass) void {
        c.SDL_EndGPUCopyPass(self.raw);
    }
};

pub const RenderPass = struct {
    device: *Sdl3Device,
    cmd: *c.GPUCommandBuffer,
    raw: *c.GPURenderPass,
    bound_topology: types.PrimitiveTopology = .triangle_list,

    pub fn bindPipeline(self: *RenderPass, handle: types.PipelineHandle) void {
        if (self.device.pipelines.getConst(handle)) |pipe| {
            c.SDL_BindGPUGraphicsPipeline(self.raw, pipe.handle);
            self.bound_topology = pipe.topology;
        } else {
            core.log.rhi.warn("bindPipeline: invalid pipeline handle", .{});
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

    pub fn bindVertexSamplers(self: *RenderPass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            core.log.rhi.warn("bindVertexSamplers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                core.log.rhi.warn("bindVertexSamplers: invalid texture or sampler handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < bindings.len) {
            var sdl_bindings: [8]c.GPUTextureSamplerBinding = undefined;
            const chunk = @min(bindings.len - base, sdl_bindings.len);
            for (0..chunk) |i| {
                const tex = self.device.textures.getConst(bindings[base + i].texture).?;
                const smp = self.device.samplers.getConst(bindings[base + i].sampler).?;
                sdl_bindings[i] = .{
                    .texture = tex.handle,
                    .sampler = smp.*,
                };
            }
            c.SDL_BindGPUVertexSamplers(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_bindings,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindVertexStorageTextures(self: *RenderPass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            core.log.rhi.warn("bindVertexStorageTextures: slot range overflow", .{});
            return;
        }
        for (textures, 0..) |th, i| {
            if (!self.device.textures.isValid(th)) {
                core.log.rhi.warn("bindVertexStorageTextures: invalid texture handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < textures.len) {
            var sdl_texs: [8]*c.GPUTexture = undefined;
            const chunk = @min(textures.len - base, sdl_texs.len);
            for (0..chunk) |i| {
                sdl_texs[i] = self.device.textures.getConst(textures[base + i]).?.handle;
            }
            c.SDL_BindGPUVertexStorageTextures(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_texs,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindVertexStorageBuffers(self: *RenderPass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            core.log.rhi.warn("bindVertexStorageBuffers: slot range overflow", .{});
            return;
        }
        for (buffers, 0..) |bh, i| {
            if (!self.device.buffers.isValid(bh)) {
                core.log.rhi.warn("bindVertexStorageBuffers: invalid buffer handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < buffers.len) {
            var sdl_bufs: [8]*c.GPUBuffer = undefined;
            const chunk = @min(buffers.len - base, sdl_bufs.len);
            for (0..chunk) |i| {
                sdl_bufs[i] = self.device.buffers.getConst(buffers[base + i]).?.handle;
            }
            c.SDL_BindGPUVertexStorageBuffers(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_bufs,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindFragmentSamplers(self: *RenderPass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            core.log.rhi.warn("bindFragmentSamplers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                core.log.rhi.warn("bindFragmentSamplers: invalid texture or sampler handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < bindings.len) {
            var sdl_bindings: [16]c.GPUTextureSamplerBinding = undefined;
            const chunk = @min(bindings.len - base, sdl_bindings.len);
            for (0..chunk) |i| {
                const tex = self.device.textures.getConst(bindings[base + i].texture).?;
                const smp = self.device.samplers.getConst(bindings[base + i].sampler).?;
                sdl_bindings[i] = .{
                    .texture = tex.handle,
                    .sampler = smp.*,
                };
            }
            c.SDL_BindGPUFragmentSamplers(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_bindings,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindFragmentStorageTextures(self: *RenderPass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            core.log.rhi.warn("bindFragmentStorageTextures: slot range overflow", .{});
            return;
        }
        for (textures, 0..) |th, i| {
            if (!self.device.textures.isValid(th)) {
                core.log.rhi.warn("bindFragmentStorageTextures: invalid texture handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < textures.len) {
            var sdl_texs: [8]*c.GPUTexture = undefined;
            const chunk = @min(textures.len - base, sdl_texs.len);
            for (0..chunk) |i| {
                sdl_texs[i] = self.device.textures.getConst(textures[base + i]).?.handle;
            }
            c.SDL_BindGPUFragmentStorageTextures(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_texs,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindFragmentStorageBuffers(self: *RenderPass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            core.log.rhi.warn("bindFragmentStorageBuffers: slot range overflow", .{});
            return;
        }
        for (buffers, 0..) |bh, i| {
            if (!self.device.buffers.isValid(bh)) {
                core.log.rhi.warn("bindFragmentStorageBuffers: invalid buffer handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < buffers.len) {
            var sdl_bufs: [8]*c.GPUBuffer = undefined;
            const chunk = @min(buffers.len - base, sdl_bufs.len);
            for (0..chunk) |i| {
                sdl_bufs[i] = self.device.buffers.getConst(buffers[base + i]).?.handle;
            }
            c.SDL_BindGPUFragmentStorageBuffers(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_bufs,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindVertexBuffers(self: *RenderPass, first_slot: u32, bindings: []const types.BufferBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            core.log.rhi.warn("bindVertexBuffers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.buffers.isValid(b.buffer)) {
                core.log.rhi.warn("bindVertexBuffers: invalid buffer handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        var base: usize = 0;
        while (base < bindings.len) {
            var sdl_bindings: [8]c.GPUBufferBinding = undefined;
            const chunk = @min(bindings.len - base, sdl_bindings.len);
            for (0..chunk) |i| {
                const buf = self.device.buffers.getConst(bindings[base + i].buffer).?;
                sdl_bindings[i] = .{
                    .buffer = buf.handle,
                    .offset = bindings[base + i].offset,
                };
            }
            c.SDL_BindGPUVertexBuffers(
                self.raw,
                first_slot + @as(u32, @intCast(base)),
                &sdl_bindings,
                @intCast(chunk),
            );
            base += chunk;
        }
    }

    pub fn bindIndexBuffer(self: *RenderPass, binding: types.BufferBinding, index_type: types.IndexType) void {
        const buf = self.device.buffers.getConst(binding.buffer) orelse {
            core.log.rhi.warn("bindIndexBuffer: invalid buffer handle", .{});
            return;
        };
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
        self.device.counters.triangles += types.triangleCount(self.bound_topology, vertex_count, instance_count);
    }

    pub fn drawIndexed(self: *RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
        c.SDL_DrawGPUIndexedPrimitives(self.raw, index_count, instance_count, first_index, vertex_offset, first_instance);
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += types.triangleCount(self.bound_topology, index_count, instance_count);
    }

    pub fn drawIndirect(self: *RenderPass, buffer: types.BufferHandle, offset: u32, draw_count: u32) void {
        const buf = self.device.buffers.getConst(buffer) orelse {
            core.log.rhi.warn("drawIndirect: invalid buffer handle", .{});
            return;
        };
        c.SDL_DrawGPUPrimitivesIndirect(self.raw, buf.handle, offset, draw_count);
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn drawIndexedIndirect(self: *RenderPass, buffer: types.BufferHandle, offset: u32, draw_count: u32) void {
        const buf = self.device.buffers.getConst(buffer) orelse {
            core.log.rhi.warn("drawIndexedIndirect: invalid buffer handle", .{});
            return;
        };
        c.SDL_DrawGPUIndexedPrimitivesIndirect(self.raw, buf.handle, offset, draw_count);
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn end(self: *RenderPass) void {
        c.SDL_EndGPURenderPass(self.raw);
    }
};

pub const ComputePass = struct {
    device: *Sdl3Device,
    cmd: *c.GPUCommandBuffer,
    raw: *c.GPUComputePass,

    pub fn bindPipeline(self: *ComputePass, handle: types.ComputePipelineHandle) void {
        if (self.device.compute_pipelines.getConst(handle)) |pipe| {
            c.SDL_BindGPUComputePipeline(self.raw, pipe.*);
        } else {
            core.log.rhi.warn("ComputePass.bindPipeline: invalid compute pipeline handle", .{});
        }
    }

    pub fn bindSamplers(self: *ComputePass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            core.log.rhi.warn("ComputePass.bindSamplers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                core.log.rhi.warn("ComputePass.bindSamplers: invalid handle at slot {d}", .{first_slot + @as(u32, @intCast(i))});
                return;
            }
        }
        var base: usize = 0;
        while (base < bindings.len) {
            var sdl_bindings: [8]c.GPUTextureSamplerBinding = undefined;
            const chunk = @min(bindings.len - base, sdl_bindings.len);
            for (0..chunk) |i| {
                const tex = self.device.textures.getConst(bindings[base + i].texture).?;
                const smp = self.device.samplers.getConst(bindings[base + i].sampler).?;
                sdl_bindings[i] = .{ .texture = tex.handle, .sampler = smp.* };
            }
            c.SDL_BindGPUComputeSamplers(self.raw, first_slot + @as(u32, @intCast(base)), &sdl_bindings, @intCast(chunk));
            base += chunk;
        }
    }

    pub fn bindStorageTextures(self: *ComputePass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            core.log.rhi.warn("ComputePass.bindStorageTextures: slot range overflow", .{});
            return;
        }
        for (textures, 0..) |th, i| {
            if (!self.device.textures.isValid(th)) {
                core.log.rhi.warn("ComputePass.bindStorageTextures: invalid texture at slot {d}", .{first_slot + @as(u32, @intCast(i))});
                return;
            }
        }
        var base: usize = 0;
        while (base < textures.len) {
            var sdl_texs: [8]*c.GPUTexture = undefined;
            const chunk = @min(textures.len - base, sdl_texs.len);
            for (0..chunk) |i| {
                sdl_texs[i] = self.device.textures.getConst(textures[base + i]).?.handle;
            }
            c.SDL_BindGPUComputeStorageTextures(self.raw, first_slot + @as(u32, @intCast(base)), &sdl_texs, @intCast(chunk));
            base += chunk;
        }
    }

    pub fn bindStorageBuffers(self: *ComputePass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            core.log.rhi.warn("ComputePass.bindStorageBuffers: slot range overflow", .{});
            return;
        }
        for (buffers, 0..) |bh, i| {
            if (!self.device.buffers.isValid(bh)) {
                core.log.rhi.warn("ComputePass.bindStorageBuffers: invalid buffer at slot {d}", .{first_slot + @as(u32, @intCast(i))});
                return;
            }
        }
        var base: usize = 0;
        while (base < buffers.len) {
            var sdl_bufs: [8]*c.GPUBuffer = undefined;
            const chunk = @min(buffers.len - base, sdl_bufs.len);
            for (0..chunk) |i| {
                sdl_bufs[i] = self.device.buffers.getConst(buffers[base + i]).?.handle;
            }
            c.SDL_BindGPUComputeStorageBuffers(self.raw, first_slot + @as(u32, @intCast(base)), &sdl_bufs, @intCast(chunk));
            base += chunk;
        }
    }

    pub fn pushUniform(self: *ComputePass, slot: u32, data: []const u8) void {
        if (data.len == 0) return;
        c.SDL_PushGPUComputeUniformData(self.cmd, slot, data.ptr, @intCast(data.len));
    }

    pub fn dispatch(self: *ComputePass, group_x: u32, group_y: u32, group_z: u32) void {
        c.SDL_DispatchGPUCompute(self.raw, group_x, group_y, group_z);
        self.device.counters.compute_dispatches += 1;
    }

    pub fn dispatchIndirect(self: *ComputePass, buffer: types.BufferHandle, offset: u32) void {
        const buf = self.device.buffers.getConst(buffer) orelse {
            core.log.rhi.warn("ComputePass.dispatchIndirect: invalid buffer handle", .{});
            return;
        };
        c.SDL_DispatchGPUComputeIndirect(self.raw, buf.handle, offset);
        self.device.counters.compute_dispatches += 1;
    }

    pub fn end(self: *ComputePass) void {
        c.SDL_EndGPUComputePass(self.raw);
    }
};

/// Fixed-capacity FIFO ring buffer tracking in-flight GPU fences in strict
/// submission order (oldest at `head`, newest at `(head + count - 1) % capacity`).
pub fn FenceQueue(comptime FenceT: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            fence: FenceT,
            submit_ts: core.Timestamp,
        };

        entries: [capacity]Entry = undefined,
        head: usize = 0,
        count: usize = 0,

        pub inline fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub inline fn isFull(self: *const Self) bool {
            return self.count == capacity;
        }

        pub inline fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn push(self: *Self, entry: Entry) void {
            std.debug.assert(self.count < capacity);
            const tail = (self.head + self.count) % capacity;
            self.entries[tail] = entry;
            self.count += 1;
        }

        pub fn popOldest(self: *Self) ?Entry {
            if (self.count == 0) return null;
            const entry = self.entries[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            if (self.count == 0) self.head = 0;
            return entry;
        }

        /// Polls all queued fences in strict FIFO submission order (oldest -> newest).
        /// Completed fences are released and removed while preserving FIFO order of
        /// remaining fences so `stats.last_gpu_frame_ns` always reflects the newest
        /// completed submission and `stats.in_flight_frames` stays exact.
        pub fn pollCompleted(
            self: *Self,
            now_ts: core.Timestamp,
            stats: *types.GpuTimingStats,
            ctx: anytype,
            comptime queryFn: fn (@TypeOf(ctx), FenceT) bool,
            comptime releaseFn: fn (@TypeOf(ctx), FenceT) void,
        ) void {
            var remaining: [capacity]Entry = undefined;
            var rem_count: usize = 0;

            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                const entry = self.entries[(self.head + i) % capacity];
                if (queryFn(ctx, entry.fence)) {
                    stats.last_gpu_frame_ns = core.compat.elapsedNs(entry.submit_ts, now_ts);
                    stats.completed_gpu_frames += 1;
                    releaseFn(ctx, entry.fence);
                } else {
                    remaining[rem_count] = entry;
                    rem_count += 1;
                }
            }

            if (rem_count != self.count) {
                for (0..rem_count) |j| {
                    self.entries[j] = remaining[j];
                }
                self.head = 0;
                self.count = rem_count;
            }
            stats.in_flight_frames = @intCast(self.count);
        }
    };
}

fn formatDebugLabel(buf: *[128]u8, label: []const u8) [*:0]const u8 {
    const n = @min(label.len, buf.len - 1);
    @memcpy(buf[0..n], label[0..n]);
    buf[n] = 0;
    return @ptrCast(buf);
}

const ClaimedWindowSlot = struct {
    window: ?*c.Window = null,
    depth_tex: ?*c.GPUTexture = null,
    depth_width: u32 = 0,
    depth_height: u32 = 0,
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

    staging_buffer: ?*c.GPUTransferBuffer = null,
    staging_capacity: u32 = 0,

    buffers: core.HandlePool(types.BufferHandle.tag_type, BufferEntry) = .{},
    textures: core.HandlePool(types.TextureHandle.tag_type, TextureEntry) = .{},
    samplers: core.HandlePool(types.SamplerHandle.tag_type, *c.GPUSampler) = .{},
    shaders: core.HandlePool(types.ShaderHandle.tag_type, *c.GPUShader) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, PipelineEntry) = .{},
    compute_pipelines: core.HandlePool(types.ComputePipelineHandle.tag_type, *c.GPUComputePipeline) = .{},
    readbacks: core.HandlePool(types.ReadbackHandle.tag_type, ReadbackEntry) = .{},
    claimed_windows: [max_claimed_windows]ClaimedWindowSlot = @splat(.{}),
    desired_present_mode: types.PresentMode = .vsync,
    counters: types.DrawCounters = .{},

    in_flight_fences: FenceQueue(*c.GPUFence, 8) = .{},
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
            .desired_present_mode = config.present_mode,
        };
        self.claimed_windows[0].window = win.handle;
        try self.ensureDepthTextureForSlot(&self.claimed_windows[0], win.pixel_width, win.pixel_height);
        return self;
    }

    pub fn deinit(self: *Sdl3Device) void {
        _ = c.SDL_WaitForGPUIdle(self.raw);

        while (self.in_flight_fences.popOldest()) |entry| {
            c.SDL_ReleaseGPUFence(self.raw, entry.fence);
        }
        self.timing_stats.in_flight_frames = 0;

        for (self.readbacks.slots.items) |*slot| {
            if (slot.occupied) {
                if (slot.value.fence) |f| f.release(self.gpa, self.raw);
                if (slot.value.transfer_buffer) |tb| c.SDL_ReleaseGPUTransferBuffer(self.raw, tb);
            }
        }
        for (self.compute_pipelines.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUComputePipeline(self.raw, slot.value);
        }
        for (self.pipelines.slots.items) |slot| {
            if (slot.occupied) c.SDL_ReleaseGPUGraphicsPipeline(self.raw, slot.value.handle);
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

        if (self.staging_buffer) |sb| c.SDL_ReleaseGPUTransferBuffer(self.raw, sb);

        self.readbacks.deinit(self.gpa);
        self.compute_pipelines.deinit(self.gpa);
        self.pipelines.deinit(self.gpa);
        self.shaders.deinit(self.gpa);
        self.samplers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
        self.buffers.deinit(self.gpa);

        for (&self.claimed_windows) |*slot| {
            if (slot.depth_tex) |dt| c.SDL_ReleaseGPUTexture(self.raw, dt);
            if (slot.window) |w| c.SDL_ReleaseWindowFromGPUDevice(self.raw, w);
            slot.* = .{};
        }
        c.SDL_DestroyGPUDevice(self.raw);
    }

    pub fn driverName(self: *const Sdl3Device) []const u8 {
        return if (c.SDL_GetGPUDeviceDriver(self.raw)) |p| std.mem.span(p) else "unknown";
    }

    pub fn swapchainFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.swapchain_fmt;
    }

    pub fn swapchainFormatFor(self: *const Sdl3Device, win: *const platform.SdlWindow) types.TextureFormat {
        const sc_sdl_fmt = c.SDL_GetGPUSwapchainTextureFormat(self.raw, win.handle);
        return fromSdlTextureFormat(sc_sdl_fmt);
    }

    fn findClaimedSlot(self: *Sdl3Device, win: *c.Window) ?*ClaimedWindowSlot {
        for (&self.claimed_windows) |*slot| {
            if (slot.window == win) return slot;
        }
        return null;
    }

    pub fn claimWindow(self: *Sdl3Device, win: *platform.SdlWindow) types.Error!void {
        if (self.findClaimedSlot(win.handle) != null) return;
        for (&self.claimed_windows) |*slot| {
            if (slot.window == null) {
                if (!c.SDL_ClaimWindowForGPUDevice(self.raw, win.handle)) {
                    sdl3.gpu.logLastError("SDL_ClaimWindowForGPUDevice");
                    return types.Error.SwapchainClaimFailed;
                }
                const desired_present: c.GPUPresentMode = switch (self.desired_present_mode) {
                    .vsync => .vsync,
                    .mailbox => .mailbox,
                    .immediate => .immediate,
                };
                if (desired_present != .vsync and c.SDL_WindowSupportsGPUPresentMode(self.raw, win.handle, desired_present)) {
                    _ = c.SDL_SetGPUSwapchainParameters(self.raw, win.handle, .sdr, desired_present);
                }
                slot.* = .{ .window = win.handle };
                return;
            }
        }
        return types.Error.SwapchainClaimFailed;
    }

    pub fn releaseWindow(self: *Sdl3Device, win: *platform.SdlWindow) void {
        if (self.findClaimedSlot(win.handle)) |slot| {
            _ = c.SDL_WaitForGPUIdle(self.raw);
            if (slot.depth_tex) |dt| c.SDL_ReleaseGPUTexture(self.raw, dt);
            c.SDL_ReleaseWindowFromGPUDevice(self.raw, win.handle);
            slot.* = .{};
        }
    }

    pub fn claimedWindowCount(self: *const Sdl3Device) usize {
        var n: usize = 0;
        for (self.claimed_windows) |slot| {
            if (slot.window != null) n += 1;
        }
        return n;
    }

    pub fn depthFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.depth_fmt;
    }

    pub fn depthStencilFormat(self: *const Sdl3Device) types.TextureFormat {
        return self.depth_stencil_fmt;
    }

    pub fn supportedShaderFormats(self: *const Sdl3Device) types.ShaderFormatMask {
        return .{
            .spirv = (self.supported_formats & c.GPU_SHADERFORMAT_SPIRV) != 0,
            .dxil = (self.supported_formats & c.GPU_SHADERFORMAT_DXIL) != 0,
            .msl = (self.supported_formats & c.GPU_SHADERFORMAT_MSL) != 0,
        };
    }

    pub fn supportsTextureFormat(self: *const Sdl3Device, format: types.TextureFormat, usage: types.TextureUsage) bool {
        return self.supportsTextureFormatTyped(format, .@"2d", usage);
    }

    pub fn supportsTextureFormatTyped(
        self: *const Sdl3Device,
        format: types.TextureFormat,
        tex_type: types.TextureType,
        usage: types.TextureUsage,
    ) bool {
        return c.SDL_GPUTextureSupportsFormat(
            self.raw,
            toSdlTextureFormat(format),
            toSdlTextureType(tex_type),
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
        }

        const prev_cap = self.staging_capacity;
        self.staging_capacity = 0;
        const alloc_size = nextStagingCapacity(prev_cap, needed_bytes);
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

    fn ensureDepthTextureForSlot(self: *Sdl3Device, slot: *ClaimedWindowSlot, width: u32, height: u32) types.Error!void {
        if (width == 0 or height == 0) return;
        if (slot.depth_tex != null and slot.depth_width == width and slot.depth_height == height) return;

        if (slot.depth_tex) |old| {
            c.SDL_ReleaseGPUTexture(self.raw, old);
            slot.depth_tex = null;
            slot.depth_width = 0;
            slot.depth_height = 0;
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
        slot.depth_tex = tex;
        slot.depth_width = width;
        slot.depth_height = height;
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
        if (self.debug_markers and desc.label.len > 0) {
            var name_buf: [128]u8 = undefined;
            c.SDL_SetGPUBufferName(self.raw, buf, formatDebugLabel(&name_buf, desc.label));
        }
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
        if (desc.width == 0 or desc.height == 0 or desc.mip_levels == 0 or desc.layer_count == 0) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube and desc.layer_count != 6) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube_array and (desc.layer_count < 6 or (desc.layer_count % 6) != 0)) {
            return types.Error.ResourceCreationFailed;
        }
        const info: c.GPUTextureCreateInfo = .{
            .type = toSdlTextureType(desc.texture_type),
            .format = toSdlTextureFormat(desc.format),
            .usage = toSdlTextureUsage(desc.usage),
            .width = desc.width,
            .height = desc.height,
            .layer_count_or_depth = desc.layer_count,
            .num_levels = desc.mip_levels,
            .sample_count = toSdlSampleCount(desc.sample_count),
        };
        const tex = c.SDL_CreateGPUTexture(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUTexture");
            return types.Error.ResourceCreationFailed;
        };
        if (self.debug_markers and desc.label.len > 0) {
            var name_buf: [128]u8 = undefined;
            c.SDL_SetGPUTextureName(self.raw, tex, formatDebugLabel(&name_buf, desc.label));
        }
        return self.textures.insert(self.gpa, .{
            .handle = tex,
            .width = desc.width,
            .height = desc.height,
            .layer_count = desc.layer_count,
            .mip_levels = desc.mip_levels,
            .texture_type = desc.texture_type,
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
            .compare_op = if (desc.compare_op) |op| toSdlCompareOp(op) else .invalid,
            .min_lod = desc.min_lod,
            .max_lod = desc.max_lod,
            .max_anisotropy = desc.max_anisotropy,
            .enable_anisotropy = desc.enable_anisotropy,
            .enable_compare = desc.compare_op != null,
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

        if (desc.vertex_buffers.len > types.max_vertex_buffers) {
            core.log.rhi.warn("createGraphicsPipeline: vertex_buffers.len ({d}) exceeds max ({d})", .{
                desc.vertex_buffers.len,
                types.max_vertex_buffers,
            });
            return types.Error.ResourceCreationFailed;
        }
        if (desc.vertex_attributes.len > types.max_vertex_attributes) {
            core.log.rhi.warn("createGraphicsPipeline: vertex_attributes.len ({d}) exceeds max ({d})", .{
                desc.vertex_attributes.len,
                types.max_vertex_attributes,
            });
            return types.Error.ResourceCreationFailed;
        }

        var vb_descs: [types.max_vertex_buffers]c.GPUVertexBufferDescription = undefined;
        const vb_count = desc.vertex_buffers.len;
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

        var attrs: [types.max_vertex_attributes]c.GPUVertexAttribute = undefined;
        const attr_count = desc.vertex_attributes.len;
        for (0..attr_count) |i| {
            attrs[i] = .{
                .location = desc.vertex_attributes[i].location,
                .buffer_slot = desc.vertex_attributes[i].buffer_slot,
                .format = toSdlVertexFormat(desc.vertex_attributes[i].format),
                .offset = desc.vertex_attributes[i].offset,
            };
        }

        var resolved_targets_buf: [types.max_color_targets]types.ColorTargetDesc = undefined;
        const resolved_targets = try types.resolvePipelineColorTargets(desc, &resolved_targets_buf);
        var color_targets: [types.max_color_targets]c.GPUColorTargetDescription = undefined;
        for (resolved_targets, 0..) |ct, i| {
            color_targets[i] = .{
                .format = toSdlTextureFormat(ct.format),
                .blend_state = toSdlBlendState(ct.blend_mode),
            };
        }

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
                .depth_bias_constant_factor = desc.depth_bias_constant,
                .depth_bias_clamp = desc.depth_bias_clamp,
                .depth_bias_slope_factor = desc.depth_bias_slope,
                .enable_depth_bias = desc.enable_depth_bias,
                .enable_depth_clip = desc.enable_depth_clip,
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
                .color_target_descriptions = if (resolved_targets.len > 0) &color_targets else null,
                .num_color_targets = @intCast(resolved_targets.len),
                .depth_stencil_format = if (desc.depth_format) |df| toSdlTextureFormat(df) else .invalid,
                .has_depth_stencil_target = desc.depth_format != null,
            },
        };

        const pipe = c.SDL_CreateGPUGraphicsPipeline(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUGraphicsPipeline");
            return types.Error.ResourceCreationFailed;
        };
        return self.pipelines.insert(self.gpa, .{
            .handle = pipe,
            .topology = desc.topology,
        }) catch {
            c.SDL_ReleaseGPUGraphicsPipeline(self.raw, pipe);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyGraphicsPipeline(self: *Sdl3Device, handle: types.PipelineHandle) void {
        if (self.pipelines.remove(self.gpa, handle)) |pipe| {
            c.SDL_ReleaseGPUGraphicsPipeline(self.raw, pipe.handle);
        }
    }

    pub fn createComputePipeline(self: *Sdl3Device, desc: types.ComputePipelineDesc) types.Error!types.ComputePipelineHandle {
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
            if (std.mem.eql(u8, desc.entrypoint, "main")) entrypoint = "main0";
        }

        const code = selected_code orelse return types.Error.UnsupportedShaderFormat;
        const info: c.GPUComputePipelineCreateInfo = .{
            .code_size = code.len,
            .code = code.ptr,
            .entrypoint = entrypoint,
            .format = selected_fmt,
            .num_samplers = desc.num_samplers,
            .num_readonly_storage_textures = desc.num_readonly_storage_textures,
            .num_readonly_storage_buffers = desc.num_readonly_storage_buffers,
            .num_readwrite_storage_textures = desc.num_readwrite_storage_textures,
            .num_readwrite_storage_buffers = desc.num_readwrite_storage_buffers,
            .num_uniform_buffers = desc.num_uniform_buffers,
            .threadcount_x = @max(desc.threadcount_x, 1),
            .threadcount_y = @max(desc.threadcount_y, 1),
            .threadcount_z = @max(desc.threadcount_z, 1),
        };
        const pipe = c.SDL_CreateGPUComputePipeline(self.raw, &info) orelse {
            sdl3.gpu.logLastError("SDL_CreateGPUComputePipeline");
            return types.Error.ResourceCreationFailed;
        };
        return self.compute_pipelines.insert(self.gpa, pipe) catch {
            c.SDL_ReleaseGPUComputePipeline(self.raw, pipe);
            return types.Error.OutOfMemory;
        };
    }

    pub fn destroyComputePipeline(self: *Sdl3Device, handle: types.ComputePipelineHandle) void {
        if (self.compute_pipelines.remove(self.gpa, handle)) |pipe| {
            c.SDL_ReleaseGPUComputePipeline(self.raw, pipe);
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
        return self.acquireSwapchainFor(cmd, win);
    }

    pub fn acquireSwapchainFor(self: *Sdl3Device, cmd: *CommandBuffer, win: *platform.SdlWindow) types.Error!?SwapchainFrame {
        const slot = self.findClaimedSlot(win.handle) orelse return types.Error.SwapchainAcquireFailed;
        var sc_tex: ?*c.GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd.raw, win.handle, &sc_tex, &w, &h)) {
            sdl3.gpu.logLastError("SDL_WaitAndAcquireGPUSwapchainTexture");
            return types.Error.SwapchainAcquireFailed;
        }
        const tex = sc_tex orelse return null;
        cmd.swapchain_texture = tex;
        if (w == 0 or h == 0) return null;

        try self.ensureDepthTextureForSlot(slot, w, h);
        cmd.swapchain_depth_tex = slot.depth_tex;
        cmd.swapchain_width = w;
        cmd.swapchain_height = h;
        return .{ .width = w, .height = h, .texture = tex };
    }

    pub fn beginCopyPass(self: *Sdl3Device, cmd: *CommandBuffer) types.Error!CopyPass {
        const raw = c.SDL_BeginGPUCopyPass(cmd.raw) orelse {
            sdl3.gpu.logLastError("SDL_BeginGPUCopyPass");
            return types.Error.PassFailed;
        };
        return .{ .device = self, .cmd = cmd, .raw = raw };
    }

    pub fn beginRenderPass(self: *Sdl3Device, cmd: *CommandBuffer, desc: types.RenderPassDesc) types.Error!RenderPass {
        if (desc.color_attachments.len > types.max_color_targets) {
            core.log.rhi.warn("beginRenderPass: color_attachments.len ({d}) exceeds max ({d})", .{
                desc.color_attachments.len,
                types.max_color_targets,
            });
            return types.Error.PassFailed;
        }
        var color_infos: [types.max_color_targets]c.GPUColorTargetInfo = undefined;
        const color_count = desc.color_attachments.len;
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
                .layer_or_depth_plane = att.layer,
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
            const depth_target: struct { handle: *c.GPUTexture, format: types.TextureFormat } = if (da.use_default_depth) .{
                .handle = cmd.swapchain_depth_tex orelse self.claimed_windows[0].depth_tex orelse return types.Error.PassFailed,
                .format = self.depth_fmt,
            } else blk: {
                const entry = self.textures.getConst(da.texture) orelse return types.Error.InvalidHandle;
                break :blk .{ .handle = entry.handle, .format = entry.format };
            };

            const has_stencil = depth_target.format.hasStencil();
            const effective_stencil_load: types.LoadOp = if (has_stencil) da.stencil_load_op else .dont_care;
            const effective_stencil_store: types.StoreOp = if (has_stencil) da.stencil_store_op else .dont_care;

            depth_info = .{
                .texture = depth_target.handle,
                .clear_depth = da.clear_depth,
                .load_op = toSdlLoadOp(da.load_op),
                .store_op = toSdlStoreOp(da.store_op),
                .stencil_load_op = toSdlLoadOp(effective_stencil_load),
                .stencil_store_op = toSdlStoreOp(effective_stencil_store),
                .cycle = da.cycle orelse types.shouldCycleDepthTarget(da.load_op, effective_stencil_load, has_stencil),
                .clear_stencil = da.clear_stencil,
                .mip_level = da.mip_level,
                .layer = da.layer,
            };
            depth_ptr = &depth_info;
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

    pub fn beginComputePass(self: *Sdl3Device, cmd: *CommandBuffer, desc: types.ComputePassDesc) types.Error!ComputePass {
        var tex_buf: [8]c.GPUStorageTextureReadWriteBinding = undefined;
        var buf_buf: [8]c.GPUStorageBufferReadWriteBinding = undefined;
        if (desc.storage_textures.len > tex_buf.len or desc.storage_buffers.len > buf_buf.len) {
            return types.Error.PassFailed;
        }
        for (desc.storage_textures, 0..) |st, i| {
            const entry = self.textures.getConst(st.texture) orelse return types.Error.InvalidHandle;
            tex_buf[i] = .{
                .texture = entry.handle,
                .mip_level = st.mip_level,
                .layer = st.layer,
                .cycle = st.cycle,
            };
        }
        for (desc.storage_buffers, 0..) |sb, i| {
            const entry = self.buffers.getConst(sb.buffer) orelse return types.Error.InvalidHandle;
            buf_buf[i] = .{
                .buffer = entry.handle,
                .cycle = sb.cycle,
            };
        }

        const raw = c.SDL_BeginGPUComputePass(
            cmd.raw,
            if (desc.storage_textures.len > 0) &tex_buf else null,
            @intCast(desc.storage_textures.len),
            if (desc.storage_buffers.len > 0) &buf_buf else null,
            @intCast(desc.storage_buffers.len),
        ) orelse {
            sdl3.gpu.logLastError("SDL_BeginGPUComputePass");
            return types.Error.PassFailed;
        };
        self.counters.compute_passes += 1;
        return .{ .device = self, .cmd = cmd.raw, .raw = raw };
    }

    pub fn generateMipmaps(self: *Sdl3Device, cmd: *CommandBuffer, handle: types.TextureHandle) types.Error!void {
        const entry = self.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        if (entry.mip_levels <= 1) return;
        c.SDL_GenerateMipmapsForGPUTexture(cmd.raw, entry.handle);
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

    /// Polls in-flight fences in FIFO submission order and updates `timing_stats`.
    ///
    /// Note: Fence polling measures CPU-observed submit-to-completion wall latency
    /// (which includes presentation/VSync wait and CPU poll cadence) until SDL_GPU
    /// exposes hardware GPU timestamp queries.
    pub fn pollGpuTimings(self: *Sdl3Device, io: core.Io) void {
        const now_ts = core.compat.now(io);
        const Callbacks = struct {
            fn query(raw: *c.GPUDevice, fence: *c.GPUFence) bool {
                return c.SDL_QueryGPUFence(raw, fence);
            }
            fn release(raw: *c.GPUDevice, fence: *c.GPUFence) void {
                c.SDL_ReleaseGPUFence(raw, fence);
            }
        };
        self.in_flight_fences.pollCompleted(
            now_ts,
            &self.timing_stats,
            self.raw,
            Callbacks.query,
            Callbacks.release,
        );
    }

    fn failPendingReadbacks(self: *Sdl3Device, cmd: *CommandBuffer) void {
        for (0..cmd.pending_readback_count) |i| {
            const rh = cmd.pending_readbacks[i];
            if (self.readbacks.get(rh)) |rb| {
                rb.status = .failed;
                if (rb.transfer_buffer) |tb| {
                    c.SDL_ReleaseGPUTransferBuffer(self.raw, tb);
                    rb.transfer_buffer = null;
                }
            }
        }
        cmd.pending_readback_count = 0;
    }

    fn attachReadbackFence(self: *Sdl3Device, cmd: *CommandBuffer, raw_fence: *c.GPUFence) types.Error!void {
        if (cmd.pending_readback_count == 0) return;
        const box = self.gpa.create(SharedFence) catch {
            c.SDL_ReleaseGPUFence(self.raw, raw_fence);
            self.failPendingReadbacks(cmd);
            return types.Error.OutOfMemory;
        };
        box.* = .{ .raw = raw_fence, .ref_count = 0 };
        for (0..cmd.pending_readback_count) |i| {
            const rh = cmd.pending_readbacks[i];
            if (self.readbacks.get(rh)) |rb| {
                box.retain();
                rb.fence = box;
                rb.submitted = true;
            }
        }
        if (box.ref_count == 0) {
            c.SDL_ReleaseGPUFence(self.raw, raw_fence);
            self.gpa.destroy(box);
        }
        cmd.pending_readback_count = 0;
    }

    pub fn pollReadback(self: *Sdl3Device, handle: types.ReadbackHandle) types.ReadbackStatus {
        const rb = self.readbacks.get(handle) orelse return .failed;
        if (rb.status != .pending) return rb.status;
        if (!rb.submitted) return .pending;
        if (rb.fence) |f| {
            if (c.SDL_QueryGPUFence(self.raw, f.raw)) {
                rb.status = .ready;
            }
        }
        return rb.status;
    }

    pub fn waitReadback(self: *Sdl3Device, handle: types.ReadbackHandle) types.Error!void {
        const rb = self.readbacks.get(handle) orelse return types.Error.InvalidHandle;
        if (rb.status == .ready) return;
        if (rb.status == .failed) return types.Error.ReadbackFailed;
        const f = rb.fence orelse return types.Error.ReadbackFailed;
        const fences = [_]*c.GPUFence{f.raw};
        if (!c.SDL_WaitForGPUFences(self.raw, true, &fences, 1)) {
            sdl3.gpu.logLastError("SDL_WaitForGPUFences(readback)");
            rb.status = .failed;
            return types.Error.ReadbackFailed;
        }
        rb.status = .ready;
    }

    pub fn readbackByteSize(self: *const Sdl3Device, handle: types.ReadbackHandle) ?usize {
        const rb = self.readbacks.getConst(handle) orelse return null;
        return rb.byte_size;
    }

    pub fn readbackData(self: *Sdl3Device, handle: types.ReadbackHandle, out_buf: []u8) types.Error![]u8 {
        const status = self.pollReadback(handle);
        if (status != .ready) return types.Error.ReadbackFailed;
        const rb = self.readbacks.getConst(handle) orelse return types.Error.InvalidHandle;
        if (out_buf.len < rb.byte_size) return types.Error.ReadbackFailed;
        const tb = rb.transfer_buffer orelse return types.Error.ReadbackFailed;
        const mapped = c.SDL_MapGPUTransferBuffer(self.raw, tb, false) orelse {
            sdl3.gpu.logLastError("SDL_MapGPUTransferBuffer(readback)");
            return types.Error.ReadbackFailed;
        };
        const src: [*]const u8 = @ptrCast(mapped);
        @memcpy(out_buf[0..rb.byte_size], src[0..rb.byte_size]);
        c.SDL_UnmapGPUTransferBuffer(self.raw, tb);
        return out_buf[0..rb.byte_size];
    }

    pub fn destroyReadback(self: *Sdl3Device, handle: types.ReadbackHandle) void {
        if (self.readbacks.remove(self.gpa, handle)) |rb| {
            if (rb.fence) |f| f.release(self.gpa, self.raw);
            if (rb.transfer_buffer) |tb| c.SDL_ReleaseGPUTransferBuffer(self.raw, tb);
        }
    }

    pub fn submit(self: *Sdl3Device, cmd: *CommandBuffer) types.Error!void {
        if (cmd.pending_readback_count > 0) {
            const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd.raw) orelse {
                sdl3.gpu.logLastError("SDL_SubmitGPUCommandBufferAndAcquireFence");
                self.failPendingReadbacks(cmd);
                return types.Error.SubmitFailed;
            };
            try self.attachReadbackFence(cmd, fence);
            return;
        }
        if (!c.SDL_SubmitGPUCommandBuffer(cmd.raw)) {
            sdl3.gpu.logLastError("SDL_SubmitGPUCommandBuffer");
            return types.Error.SubmitFailed;
        }
    }

    /// Submits `cmd` with an attached fence tracked in a FIFO ring buffer (capacity 8).
    /// When all 8 slots are occupied, blocks on the true oldest submitted fence before
    /// submitting the new command buffer.
    pub fn submitTimed(self: *Sdl3Device, cmd: *CommandBuffer, io: core.Io) types.Error!void {
        self.pollGpuTimings(io);

        if (self.in_flight_fences.isFull()) {
            if (self.in_flight_fences.popOldest()) |oldest| {
                self.timing_stats.in_flight_frames = @intCast(self.in_flight_fences.len());
                const fences = [_]*c.GPUFence{oldest.fence};
                _ = c.SDL_WaitForGPUFences(self.raw, true, &fences, 1);
                self.timing_stats.last_gpu_frame_ns = core.compat.elapsedNs(oldest.submit_ts, core.compat.now(io));
                self.timing_stats.completed_gpu_frames += 1;
                c.SDL_ReleaseGPUFence(self.raw, oldest.fence);
            }
        }

        const submit_ts = core.compat.now(io);
        const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd.raw) orelse {
            sdl3.gpu.logLastError("SDL_SubmitGPUCommandBufferAndAcquireFence");
            self.failPendingReadbacks(cmd);
            return types.Error.SubmitFailed;
        };
        if (cmd.pending_readback_count > 0) {
            try self.attachReadbackFence(cmd, fence);
            // Timing queue waits synchronously only if full; to prevent double-free
            // of `fence` between SharedFence and in_flight_fences, skip pushing shared
            // readback fences into in_flight_fences.
            return;
        }
        self.in_flight_fences.push(.{
            .fence = fence,
            .submit_ts = submit_ts,
        });
        self.timing_stats.in_flight_frames = @intCast(self.in_flight_fences.len());
    }

    pub fn cancel(self: *Sdl3Device, cmd: *CommandBuffer) void {
        self.failPendingReadbacks(cmd);

        if (cmd.swapchain_texture != null) {
            // SDL_GPU forbids SDL_CancelGPUCommandBuffer after a swapchain texture has been
            // acquired; submitting cleanly releases both the command buffer and swapchain image.
            _ = c.SDL_SubmitGPUCommandBuffer(cmd.raw);
            return;
        }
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

fn toSdlTextureType(tt: types.TextureType) c.GPUTextureType {
    return switch (tt) {
        .@"2d" => .@"2d",
        .@"2d_array" => .@"2d_array",
        .@"3d" => .@"3d",
        .cube => .cube,
        .cube_array => .cube_array,
    };
}

fn toSdlTextureUsage(usage: types.TextureUsage) c.GPUTextureUsageFlags {
    var flags: c.GPUTextureUsageFlags = 0;
    if (usage.sampler) flags |= c.GPU_TEXTUREUSAGE_SAMPLER;
    if (usage.color_target) flags |= c.GPU_TEXTUREUSAGE_COLOR_TARGET;
    if (usage.depth_stencil_target) flags |= c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET;
    if (usage.graphics_storage_read) flags |= c.GPU_TEXTUREUSAGE_GRAPHICS_STORAGE_READ;
    if (usage.compute_storage_read) flags |= c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_READ;
    if (usage.compute_storage_write) flags |= c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE;
    if (usage.compute_storage_simultaneous_rw) flags |= c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_SIMULTANEOUS_READ_WRITE;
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
        .r16g16_float => .r16g16_float,
        .r32_float => .r32_float,
        .r32_uint => .r32_uint,
        .rgba16_float => .r16g16b16a16_float,
        .rgba32_float => .r32g32b32a32_float,
        .bc5_rg_unorm => .bc5_rg_unorm,
        .bc7_rgba_unorm => .bc7_rgba_unorm,
        .bc7_rgba_srgb => .bc7_rgba_unorm_srgb,
        .astc_4x4_unorm => .astc_4x4_unorm,
        .astc_4x4_srgb => .astc_4x4_unorm_srgb,
        .astc_6x6_unorm => .astc_6x6_unorm,
        .astc_8x8_unorm => .astc_8x8_unorm,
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
        .r16g16_float => .r16g16_float,
        .r32_float => .r32_float,
        .r32_uint => .r32_uint,
        .r16g16b16a16_float => .rgba16_float,
        .r32g32b32a32_float => .rgba32_float,
        .bc5_rg_unorm => .bc5_rg_unorm,
        .bc7_rgba_unorm => .bc7_rgba_unorm,
        .bc7_rgba_unorm_srgb => .bc7_rgba_srgb,
        .astc_4x4_unorm => .astc_4x4_unorm,
        .astc_4x4_unorm_srgb => .astc_4x4_srgb,
        .astc_6x6_unorm => .astc_6x6_unorm,
        .astc_8x8_unorm => .astc_8x8_unorm,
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
        .uint4 => .uint4,
        .ushort4 => .ushort4,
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

/// Computes the next transfer staging buffer capacity using exponential 2x growth
/// (clamped safely against `u32` overflow and floored at 256 KiB).
pub fn nextStagingCapacity(current_capacity: u32, needed_bytes: u32) u32 {
    const min_staging_bytes: u32 = 256 * 1024;
    if (current_capacity >= needed_bytes and current_capacity > 0) return current_capacity;
    const doubled = std.math.mul(u32, current_capacity, 2) catch needed_bytes;
    return @max(needed_bytes, @max(doubled, min_staging_bytes));
}

test "Sdl3Device nextStagingCapacity doubles geometrically without overflow" {
    // Initial small upload uses 256 KiB floor
    try std.testing.expectEqual(@as(u32, 256 * 1024), nextStagingCapacity(0, 1024));
    // Subsequent upload fitting within capacity reuses it
    try std.testing.expectEqual(@as(u32, 256 * 1024), nextStagingCapacity(256 * 1024, 200 * 1024));
    // Incrementally larger upload doubles previous capacity (256 KiB -> 512 KiB -> 1 MiB)
    try std.testing.expectEqual(@as(u32, 512 * 1024), nextStagingCapacity(256 * 1024, 300 * 1024));
    try std.testing.expectEqual(@as(u32, 1024 * 1024), nextStagingCapacity(512 * 1024, 600 * 1024));
    // Large jump exceeding 2x allocates exact needed size
    try std.testing.expectEqual(@as(u32, 4 * 1024 * 1024), nextStagingCapacity(512 * 1024, 4 * 1024 * 1024));
    // Near-u32-max avoids arithmetic overflow
    const huge: u32 = 0x9000_0000;
    try std.testing.expectEqual(huge, nextStagingCapacity(0x8000_0001, huge));
}

test "Sdl3Device FenceQueue maintains strict FIFO oldest-wait, wrap-around order, and exact in_flight_frames" {
    const MockCtx = struct {
        signaled: [32]bool = @splat(false),
        released_order: [32]u32 = @splat(0),
        released_count: usize = 0,

        fn query(ctx: *@This(), id: u32) bool {
            return ctx.signaled[id];
        }
        fn release(ctx: *@This(), id: u32) void {
            ctx.released_order[ctx.released_count] = id;
            ctx.released_count += 1;
        }
    };

    var q: FenceQueue(u32, 8) = .{};
    var stats: types.GpuTimingStats = .{};
    var ctx: MockCtx = .{};

    // Submit 8 fences (ids 1..8) with distinct timestamps 10ms, 20ms, ..., 80ms
    for (1..9) |id| {
        q.push(.{
            .fence = @intCast(id),
            .submit_ts = .{ .nanoseconds = @as(i96, @intCast(id)) * 10_000_000 },
        });
    }
    stats.in_flight_frames = @intCast(q.len());
    try std.testing.expect(q.isFull());
    try std.testing.expectEqual(@as(u32, 8), stats.in_flight_frames);

    // Full-queue eviction must pop the TRUE oldest (1), then push 9 at wrapped slot 0,
    // keeping in_flight_frames == 8 (never 9!).
    const oldest1 = q.popOldest().?;
    try std.testing.expectEqual(@as(u32, 1), oldest1.fence);
    stats.in_flight_frames = @intCast(q.len());
    try std.testing.expectEqual(@as(u32, 7), stats.in_flight_frames);

    q.push(.{ .fence = 9, .submit_ts = .{ .nanoseconds = 90_000_000 } });
    stats.in_flight_frames = @intCast(q.len());
    try std.testing.expectEqual(@as(u32, 8), stats.in_flight_frames);

    // Next full-queue eviction must pop fence 2 (NOT fence 9 which now resides at index 0!).
    const oldest2 = q.popOldest().?;
    try std.testing.expectEqual(@as(u32, 2), oldest2.fence);
    q.push(.{ .fence = 10, .submit_ts = .{ .nanoseconds = 100_000_000 } });
    stats.in_flight_frames = @intCast(q.len());
    try std.testing.expectEqual(@as(u32, 8), stats.in_flight_frames);

    // Signal both older fence 3 (higher ring index) and newest fence 10 (lower ring index 1).
    // Poll at t = 105ms: FIFO poll must visit 3 BEFORE 10, so last_gpu_frame_ns reflects 10 (5ms), NOT 3 (75ms)!
    ctx.signaled[3] = true;
    ctx.signaled[10] = true;
    q.pollCompleted(.{ .nanoseconds = 105_000_000 }, &stats, &ctx, MockCtx.query, MockCtx.release);

    try std.testing.expectEqual(@as(u64, 5_000_000), stats.last_gpu_frame_ns);
    try std.testing.expectEqual(@as(u64, 2), stats.completed_gpu_frames);
    try std.testing.expectEqual(@as(u32, 6), stats.in_flight_frames);
    try std.testing.expectEqual(@as(usize, 2), ctx.released_count);
    try std.testing.expectEqual(@as(u32, 3), ctx.released_order[0]);
    try std.testing.expectEqual(@as(u32, 10), ctx.released_order[1]);

    // Remaining fences must still drain in exact FIFO order: 4, 5, 6, 7, 8, 9
    const expected_rem = [_]u32{ 4, 5, 6, 7, 8, 9 };
    for (expected_rem) |exp| {
        try std.testing.expectEqual(exp, q.popOldest().?.fence);
    }
    try std.testing.expect(q.isEmpty());
}

test "Sdl3Device texture format mapping round-trips every TextureFormat" {
    inline for (@typeInfo(types.TextureFormat).@"enum".field_values) |val| {
        const fmt: types.TextureFormat = @enumFromInt(val);
        const sdl_fmt = toSdlTextureFormat(fmt);
        try std.testing.expectEqual(fmt, fromSdlTextureFormat(sdl_fmt));
    }
}
