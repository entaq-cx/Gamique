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
    shadow: ?[]u8 = null,
};

const TextureRecord = struct {
    width: u32,
    height: u32,
    layer_count: u32,
    mip_levels: u32,
    texture_type: types.TextureType,
    format: types.TextureFormat,
    sample_count: types.SampleCount,
    usage: types.TextureUsage,
    shadow: ?[]u8 = null,
};

const ReadbackRecord = struct {
    data: ?[]u8 = null,
    status: types.ReadbackStatus = .pending,
};

pub const max_claimed_windows: usize = 16;
pub const max_pending_readbacks_per_cmd: usize = 16;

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
    cull_mode: types.CullMode,
    depth_test: bool,
    enable_depth_clip: bool,
    color_target_count: u8,
    has_depth_target: bool,
};

const ComputePipelineRecord = struct {
    threadcount_x: u32,
    threadcount_y: u32,
    threadcount_z: u32,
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
    pending_readbacks: [max_pending_readbacks_per_cmd]types.ReadbackHandle = @splat(.invalid),
    pending_readback_count: usize = 0,
};

pub const CopyPass = struct {
    device: *NullDevice,
    cmd: *CommandBuffer,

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
        const rec = self.device.buffers.get(handle) orelse return types.Error.InvalidHandle;
        if (data.len == 0) return;
        const size = try types.validateBufferUpload(rec.size, offset, data.len);
        if (rec.shadow) |sh| {
            @memcpy(sh[offset .. offset + size], data[0..size]);
        }
        self.device.counters.upload_bytes += size;
        if (cycle) self.device.cycled_buffer_uploads += 1;
    }

    pub fn uploadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureUploadRegion,
        pixels: []const u8,
    ) types.Error!void {
        const rec = self.device.textures.get(handle) orelse return types.Error.InvalidHandle;
        if (region.width == 0 or region.height == 0) return;
        const expected_bytes = try types.validateTextureUploadLayered(
            rec.width,
            rec.height,
            rec.layer_count,
            rec.mip_levels,
            rec.format,
            region,
            pixels.len,
        );
        if (region.mip_level == 0 and region.layer == 0) {
            if (rec.shadow) |sh| {
                if (rec.format.isCompressed()) {
                    const bh = rec.format.blockHeight();
                    const row_bytes = rec.format.rowByteSize(region.width).?;
                    const tex_stride = rec.format.rowByteSize(rec.width).?;
                    const block_y0 = region.y / bh;
                    const block_x0 = region.x / rec.format.blockWidth();
                    const bpb = rec.format.bytesPerBlock().?;
                    const block_rows = (region.height + bh - 1) / bh;
                    for (0..block_rows) |by| {
                        const dst_off = (@as(usize, block_y0) + by) * tex_stride + @as(usize, block_x0) * bpb;
                        const src_off = by * row_bytes;
                        @memcpy(sh[dst_off .. dst_off + row_bytes], pixels[src_off .. src_off + row_bytes]);
                    }
                } else if (rec.format.bytesPerPixel()) |bpp| {
                    const row_bytes = region.width * bpp;
                    const tex_stride = rec.width * bpp;
                    for (0..region.height) |ry| {
                        const dst_off = (@as(usize, region.y) + ry) * tex_stride + @as(usize, region.x) * bpp;
                        const src_off = ry * row_bytes;
                        @memcpy(sh[dst_off .. dst_off + row_bytes], pixels[src_off .. src_off + row_bytes]);
                    }
                }
            }
        }
        self.device.counters.upload_bytes += expected_bytes;
        if (region.cycle) self.device.cycled_texture_uploads += 1;
    }

    pub fn downloadBuffer(
        self: *CopyPass,
        handle: types.BufferHandle,
        region: types.BufferDownloadRegion,
    ) types.Error!types.ReadbackHandle {
        const rec = self.device.buffers.getConst(handle) orelse return types.Error.InvalidHandle;
        if (self.cmd.pending_readback_count >= max_pending_readbacks_per_cmd) return types.Error.ReadbackFailed;
        const size = try types.validateBufferDownload(rec.size, region);
        if (size == 0) return types.Error.ReadbackFailed;

        const copy = self.device.gpa.alloc(u8, size) catch return types.Error.OutOfMemory;
        errdefer self.device.gpa.free(copy);
        if (rec.shadow) |sh| {
            @memcpy(copy, sh[region.offset .. region.offset + size]);
        } else {
            @memset(copy, 0);
        }

        const rh = self.device.readbacks.insert(self.device.gpa, .{
            .data = copy,
            .status = .pending,
        }) catch return types.Error.OutOfMemory;
        self.cmd.pending_readbacks[self.cmd.pending_readback_count] = rh;
        self.cmd.pending_readback_count += 1;
        return rh;
    }

    pub fn downloadTexture(
        self: *CopyPass,
        handle: types.TextureHandle,
        region: types.TextureDownloadRegion,
    ) types.Error!types.ReadbackHandle {
        const rec = self.device.textures.getConst(handle) orelse return types.Error.InvalidHandle;
        if (self.cmd.pending_readback_count >= max_pending_readbacks_per_cmd) return types.Error.ReadbackFailed;
        const byte_size = try types.validateTextureDownloadLayered(
            rec.width,
            rec.height,
            rec.layer_count,
            rec.mip_levels,
            rec.format,
            region,
        );
        if (byte_size == 0) return types.Error.ReadbackFailed;

        const copy = self.device.gpa.alloc(u8, byte_size) catch return types.Error.OutOfMemory;
        errdefer self.device.gpa.free(copy);
        @memset(copy, 0);
        if (region.mip_level == 0 and region.layer == 0) {
            if (rec.shadow) |sh| {
                if (rec.format.isCompressed()) {
                    const bh = rec.format.blockHeight();
                    const row_bytes = rec.format.rowByteSize(region.width).?;
                    const tex_stride = rec.format.rowByteSize(rec.width).?;
                    const block_y0 = region.y / bh;
                    const block_x0 = region.x / rec.format.blockWidth();
                    const bpb = rec.format.bytesPerBlock().?;
                    const block_rows = (region.height + bh - 1) / bh;
                    for (0..block_rows) |by| {
                        const src_off = (@as(usize, block_y0) + by) * tex_stride + @as(usize, block_x0) * bpb;
                        const dst_off = by * row_bytes;
                        @memcpy(copy[dst_off .. dst_off + row_bytes], sh[src_off .. src_off + row_bytes]);
                    }
                } else if (rec.format.bytesPerPixel()) |bpp| {
                    const row_bytes = region.width * bpp;
                    const tex_stride = rec.width * bpp;
                    for (0..region.height) |ry| {
                        const src_off = (@as(usize, region.y) + ry) * tex_stride + @as(usize, region.x) * bpp;
                        const dst_off = ry * row_bytes;
                        @memcpy(copy[dst_off .. dst_off + row_bytes], sh[src_off .. src_off + row_bytes]);
                    }
                }
            }
        }

        const rh = self.device.readbacks.insert(self.device.gpa, .{
            .data = copy,
            .status = .pending,
        }) catch return types.Error.OutOfMemory;
        self.cmd.pending_readbacks[self.cmd.pending_readback_count] = rh;
        self.cmd.pending_readback_count += 1;
        return rh;
    }

    pub fn end(_: *CopyPass) void {}
};

pub const RenderPass = struct {
    device: *NullDevice,
    bound_pipeline: types.PipelineHandle = .invalid,
    bound_topology: types.PrimitiveTopology = .triangle_list,
    last_vertex_buffer_count: usize = 0,
    last_vertex_sampler_count: usize = 0,
    last_vertex_storage_texture_count: usize = 0,
    last_vertex_storage_buffer_count: usize = 0,
    last_fragment_sampler_count: usize = 0,
    last_fragment_storage_texture_count: usize = 0,
    last_fragment_storage_buffer_count: usize = 0,

    pub fn bindPipeline(self: *RenderPass, pipeline: types.PipelineHandle) void {
        if (self.device.pipelines.getConst(pipeline)) |rec| {
            self.bound_pipeline = pipeline;
            self.bound_topology = rec.topology;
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

    pub fn bindVertexSamplers(self: *RenderPass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            core.log.rhi.warn("bindVertexSamplers: slot range overflow", .{});
            return;
        }
        for (bindings, 0..) |b, i| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                self.device.invalid_bind_attempts += 1;
                core.log.rhi.warn("bindVertexSamplers: invalid texture or sampler handle at slot {d}", .{
                    first_slot + @as(u32, @intCast(i)),
                });
                return;
            }
        }
        self.last_vertex_sampler_count = bindings.len;
    }

    pub fn bindVertexStorageTextures(self: *RenderPass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (textures) |th| {
            if (!self.device.textures.isValid(th)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_vertex_storage_texture_count = textures.len;
    }

    pub fn bindVertexStorageBuffers(self: *RenderPass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (buffers) |bh| {
            if (!self.device.buffers.isValid(bh)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_vertex_storage_buffer_count = buffers.len;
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

    pub fn bindFragmentStorageTextures(self: *RenderPass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (textures) |th| {
            if (!self.device.textures.isValid(th)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_fragment_storage_texture_count = textures.len;
    }

    pub fn bindFragmentStorageBuffers(self: *RenderPass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (buffers) |bh| {
            if (!self.device.buffers.isValid(bh)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_fragment_storage_buffer_count = buffers.len;
    }
    pub fn pushVertexUniform(_: *RenderPass, _: u32, _: []const u8) void {}
    pub fn pushFragmentUniform(_: *RenderPass, _: u32, _: []const u8) void {}

    pub fn draw(self: *RenderPass, vertex_count: u32, instance_count: u32, _: u32, _: u32) void {
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += types.triangleCount(self.bound_topology, vertex_count, instance_count);
    }

    pub fn drawIndexed(self: *RenderPass, index_count: u32, instance_count: u32, _: u32, _: i32, _: u32) void {
        self.device.counters.draw_calls += 1;
        self.device.counters.instances += instance_count;
        self.device.counters.triangles += types.triangleCount(self.bound_topology, index_count, instance_count);
    }

    pub fn drawIndirect(self: *RenderPass, buffer: types.BufferHandle, _: u32, draw_count: u32) void {
        if (!self.device.buffers.isValid(buffer)) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn drawIndexedIndirect(self: *RenderPass, buffer: types.BufferHandle, _: u32, draw_count: u32) void {
        if (!self.device.buffers.isValid(buffer)) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        self.device.counters.draw_calls += 1;
        self.device.counters.indirect_draw_calls += draw_count;
    }

    pub fn end(_: *RenderPass) void {}
};

pub const ComputePass = struct {
    device: *NullDevice,
    bound_pipeline: types.ComputePipelineHandle = .invalid,
    last_sampler_count: usize = 0,
    last_storage_texture_count: usize = 0,
    last_storage_buffer_count: usize = 0,

    pub fn bindPipeline(self: *ComputePass, pipeline: types.ComputePipelineHandle) void {
        if (self.device.compute_pipelines.isValid(pipeline)) {
            self.bound_pipeline = pipeline;
        } else {
            self.device.invalid_bind_attempts += 1;
        }
    }

    pub fn bindSamplers(self: *ComputePass, first_slot: u32, bindings: []const types.TextureSamplerBinding) void {
        if (bindings.len == 0) return;
        if (bindings.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(bindings.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (bindings) |b| {
            if (!self.device.textures.isValid(b.texture) or !self.device.samplers.isValid(b.sampler)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_sampler_count = bindings.len;
    }

    pub fn bindStorageTextures(self: *ComputePass, first_slot: u32, textures: []const types.TextureHandle) void {
        if (textures.len == 0) return;
        if (textures.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(textures.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (textures) |th| {
            if (!self.device.textures.isValid(th)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_storage_texture_count = textures.len;
    }

    pub fn bindStorageBuffers(self: *ComputePass, first_slot: u32, buffers: []const types.BufferHandle) void {
        if (buffers.len == 0) return;
        if (buffers.len > std.math.maxInt(u32) or std.math.add(u32, first_slot, @intCast(buffers.len)) == error.Overflow) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        for (buffers) |bh| {
            if (!self.device.buffers.isValid(bh)) {
                self.device.invalid_bind_attempts += 1;
                return;
            }
        }
        self.last_storage_buffer_count = buffers.len;
    }

    pub fn pushUniform(_: *ComputePass, _: u32, _: []const u8) void {}

    pub fn dispatch(self: *ComputePass, _: u32, _: u32, _: u32) void {
        self.device.counters.compute_dispatches += 1;
    }

    pub fn dispatchIndirect(self: *ComputePass, buffer: types.BufferHandle, _: u32) void {
        if (!self.device.buffers.isValid(buffer)) {
            self.device.invalid_bind_attempts += 1;
            return;
        }
        self.device.counters.compute_dispatches += 1;
    }

    pub fn end(_: *ComputePass) void {}
};

pub const NullDevice = struct {
    gpa: Allocator,
    buffers: core.HandlePool(types.BufferHandle.tag_type, BufferRecord) = .{},
    textures: core.HandlePool(types.TextureHandle.tag_type, TextureRecord) = .{},
    samplers: core.HandlePool(types.SamplerHandle.tag_type, SamplerRecord) = .{},
    shaders: core.HandlePool(types.ShaderHandle.tag_type, ShaderRecord) = .{},
    pipelines: core.HandlePool(types.PipelineHandle.tag_type, PipelineRecord) = .{},
    compute_pipelines: core.HandlePool(types.ComputePipelineHandle.tag_type, ComputePipelineRecord) = .{},
    readbacks: core.HandlePool(types.ReadbackHandle.tag_type, ReadbackRecord) = .{},
    claimed_windows: [max_claimed_windows]u32 = @splat(0),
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

    pub fn init(gpa: Allocator, win: *platform.MockWindow, _: types.DeviceConfig) types.Error!NullDevice {
        var dev: NullDevice = .{ .gpa = gpa };
        dev.claimed_windows[0] = win.window_id;
        return dev;
    }

    pub fn deinit(self: *NullDevice) void {
        for (self.buffers.slots.items) |*slot| {
            if (slot.occupied) {
                if (slot.value.shadow) |sh| self.gpa.free(sh);
            }
        }
        for (self.textures.slots.items) |*slot| {
            if (slot.occupied) {
                if (slot.value.shadow) |sh| self.gpa.free(sh);
            }
        }
        for (self.readbacks.slots.items) |*slot| {
            if (slot.occupied) {
                if (slot.value.data) |d| self.gpa.free(d);
            }
        }
        self.readbacks.deinit(self.gpa);
        self.buffers.deinit(self.gpa);
        self.textures.deinit(self.gpa);
        self.samplers.deinit(self.gpa);
        self.shaders.deinit(self.gpa);
        self.pipelines.deinit(self.gpa);
        self.compute_pipelines.deinit(self.gpa);
    }

    pub fn driverName(_: *const NullDevice) []const u8 {
        return "null_headless";
    }

    pub fn swapchainFormat(_: *const NullDevice) types.TextureFormat {
        return .bgra8_unorm;
    }

    pub fn swapchainFormatFor(_: *const NullDevice, _: *const platform.MockWindow) types.TextureFormat {
        return .bgra8_unorm;
    }

    pub fn isWindowClaimed(self: *const NullDevice, win: *const platform.MockWindow) bool {
        if (win.window_id == 0) return false;
        for (self.claimed_windows) |id| {
            if (id == win.window_id) return true;
        }
        return false;
    }

    pub fn claimWindow(self: *NullDevice, win: *platform.MockWindow) types.Error!void {
        if (win.window_id == 0) return types.Error.SwapchainClaimFailed;
        if (self.isWindowClaimed(win)) return;
        for (&self.claimed_windows) |*slot| {
            if (slot.* == 0) {
                slot.* = win.window_id;
                return;
            }
        }
        return types.Error.SwapchainClaimFailed;
    }

    pub fn releaseWindow(self: *NullDevice, win: *platform.MockWindow) void {
        if (win.window_id == 0) return;
        for (&self.claimed_windows) |*slot| {
            if (slot.* == win.window_id) {
                slot.* = 0;
                return;
            }
        }
    }

    pub fn claimedWindowCount(self: *const NullDevice) usize {
        var n: usize = 0;
        for (self.claimed_windows) |slot| {
            if (slot != 0) n += 1;
        }
        return n;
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

    pub fn supportsTextureFormatTyped(_: *const NullDevice, _: types.TextureFormat, _: types.TextureType, _: types.TextureUsage) bool {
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
        const shadow: ?[]u8 = if (desc.size > 0 and desc.size <= 1024 * 1024) blk: {
            const s = self.gpa.alloc(u8, desc.size) catch return types.Error.OutOfMemory;
            @memset(s, 0);
            break :blk s;
        } else null;
        errdefer if (shadow) |s| self.gpa.free(s);
        return self.buffers.insert(self.gpa, .{ .size = desc.size, .usage = desc.usage, .shadow = shadow }) catch types.Error.OutOfMemory;
    }

    pub fn destroyBuffer(self: *NullDevice, handle: types.BufferHandle) void {
        if (self.buffers.remove(self.gpa, handle)) |rec| {
            if (rec.shadow) |s| self.gpa.free(s);
        }
    }

    pub fn createTexture(self: *NullDevice, desc: types.TextureDesc) types.Error!types.TextureHandle {
        if (desc.width == 0 or desc.height == 0 or desc.mip_levels == 0 or desc.layer_count == 0) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube and desc.layer_count != 6) {
            return types.Error.ResourceCreationFailed;
        }
        if (desc.texture_type == .cube_array and (desc.layer_count < 6 or (desc.layer_count % 6) != 0)) {
            return types.Error.ResourceCreationFailed;
        }
        const shadow: ?[]u8 = blk: {
            if (desc.layer_count != 1 or desc.sample_count != .x1) break :blk null;
            const total = desc.format.surfaceByteSize(desc.width, desc.height) orelse break :blk null;
            if (total == 0 or total > 1024 * 1024) break :blk null;
            const s = self.gpa.alloc(u8, total) catch return types.Error.OutOfMemory;
            @memset(s, 0);
            break :blk s;
        };
        errdefer if (shadow) |s| self.gpa.free(s);
        return self.textures.insert(self.gpa, .{
            .width = desc.width,
            .height = desc.height,
            .layer_count = desc.layer_count,
            .mip_levels = desc.mip_levels,
            .texture_type = desc.texture_type,
            .format = desc.format,
            .sample_count = desc.sample_count,
            .usage = desc.usage,
            .shadow = shadow,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyTexture(self: *NullDevice, handle: types.TextureHandle) void {
        if (self.textures.remove(self.gpa, handle)) |rec| {
            if (rec.shadow) |s| self.gpa.free(s);
        }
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
        const code = desc.spirv orelse desc.dxil orelse desc.msl orelse desc.wgsl orelse return types.Error.UnsupportedShaderFormat;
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
            .cull_mode = desc.cull_mode,
            .depth_test = desc.depth_test,
            .enable_depth_clip = desc.enable_depth_clip,
            .color_target_count = @intCast(color_targets.len),
            .has_depth_target = desc.depth_format != null,
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyGraphicsPipeline(self: *NullDevice, handle: types.PipelineHandle) void {
        _ = self.pipelines.remove(self.gpa, handle);
    }

    pub fn createComputePipeline(self: *NullDevice, desc: types.ComputePipelineDesc) types.Error!types.ComputePipelineHandle {
        _ = desc.spirv orelse desc.dxil orelse desc.msl orelse desc.wgsl orelse return types.Error.UnsupportedShaderFormat;
        return self.compute_pipelines.insert(self.gpa, .{
            .threadcount_x = @max(desc.threadcount_x, 1),
            .threadcount_y = @max(desc.threadcount_y, 1),
            .threadcount_z = @max(desc.threadcount_z, 1),
        }) catch types.Error.OutOfMemory;
    }

    pub fn destroyComputePipeline(self: *NullDevice, handle: types.ComputePipelineHandle) void {
        _ = self.compute_pipelines.remove(self.gpa, handle);
    }

    pub fn beginCommandBuffer(self: *NullDevice) types.Error!CommandBuffer {
        self.active_command_buffers += 1;
        return .{ .device = self };
    }

    pub fn acquireSwapchain(self: *NullDevice, cmd: *CommandBuffer, win: *platform.MockWindow) types.Error!?SwapchainFrame {
        return self.acquireSwapchainFor(cmd, win);
    }

    pub fn acquireSwapchainFor(self: *NullDevice, cmd: *CommandBuffer, win: *platform.MockWindow) types.Error!?SwapchainFrame {
        if (!self.isWindowClaimed(win)) return types.Error.SwapchainAcquireFailed;
        if (win.minimized or win.pixel_width == 0 or win.pixel_height == 0) return null;
        cmd.swapchain_width = win.pixel_width;
        cmd.swapchain_height = win.pixel_height;
        return .{ .width = win.pixel_width, .height = win.pixel_height };
    }

    pub fn beginCopyPass(self: *NullDevice, cmd: *CommandBuffer) types.Error!CopyPass {
        return .{ .device = self, .cmd = cmd };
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

    pub fn beginComputePass(self: *NullDevice, _: *CommandBuffer, desc: types.ComputePassDesc) types.Error!ComputePass {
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
        return .{ .device = self };
    }

    pub fn generateMipmaps(self: *NullDevice, _: *CommandBuffer, handle: types.TextureHandle) types.Error!void {
        if (!self.textures.isValid(handle)) return types.Error.InvalidHandle;
    }

    pub fn pushDebugGroup(self: *NullDevice, _: *CommandBuffer, _: [:0]const u8) void {
        self.debug_group_depth += 1;
    }

    pub fn popDebugGroup(self: *NullDevice, _: *CommandBuffer) void {
        if (self.debug_group_depth > 0) self.debug_group_depth -= 1;
    }

    pub fn pollGpuTimings(_: *NullDevice, _: core.Io) void {}

    pub fn pollReadback(self: *NullDevice, handle: types.ReadbackHandle) types.ReadbackStatus {
        const rb = self.readbacks.getConst(handle) orelse return .failed;
        return rb.status;
    }

    pub fn waitReadback(self: *NullDevice, handle: types.ReadbackHandle) types.Error!void {
        const rb = self.readbacks.getConst(handle) orelse return types.Error.InvalidHandle;
        if (rb.status != .ready) return types.Error.ReadbackFailed;
    }

    pub fn readbackByteSize(self: *const NullDevice, handle: types.ReadbackHandle) ?usize {
        const rb = self.readbacks.getConst(handle) orelse return null;
        const d = rb.data orelse return null;
        return d.len;
    }

    pub fn readbackData(self: *NullDevice, handle: types.ReadbackHandle, out_buf: []u8) types.Error![]u8 {
        const rb = self.readbacks.getConst(handle) orelse return types.Error.InvalidHandle;
        if (rb.status != .ready) return types.Error.ReadbackFailed;
        const d = rb.data orelse return types.Error.ReadbackFailed;
        if (out_buf.len < d.len) return types.Error.ReadbackFailed;
        @memcpy(out_buf[0..d.len], d);
        return out_buf[0..d.len];
    }

    pub fn destroyReadback(self: *NullDevice, handle: types.ReadbackHandle) void {
        if (self.readbacks.remove(self.gpa, handle)) |rb| {
            if (rb.data) |d| self.gpa.free(d);
        }
    }

    fn completeCmdReadbacks(self: *NullDevice, cmd: *CommandBuffer, status: types.ReadbackStatus) void {
        for (0..cmd.pending_readback_count) |i| {
            if (self.readbacks.get(cmd.pending_readbacks[i])) |rb| {
                rb.status = status;
            }
        }
        cmd.pending_readback_count = 0;
    }

    pub fn submit(self: *NullDevice, cmd: *CommandBuffer) types.Error!void {
        if (!cmd.submitted and !cmd.cancelled and self.active_command_buffers > 0) {
            self.active_command_buffers -= 1;
        }
        self.completeCmdReadbacks(cmd, .ready);
        cmd.submitted = true;
        self.submitted_frames += 1;
    }

    pub fn submitTimed(self: *NullDevice, cmd: *CommandBuffer, _: core.Io) types.Error!void {
        if (!cmd.submitted and !cmd.cancelled and self.active_command_buffers > 0) {
            self.active_command_buffers -= 1;
        }
        self.completeCmdReadbacks(cmd, .ready);
        cmd.submitted = true;
        self.submitted_frames += 1;
        self.timing_stats.completed_gpu_frames += 1;
        self.timing_stats.last_gpu_frame_ns = 250_000;
    }

    pub fn cancel(self: *NullDevice, cmd: *CommandBuffer) void {
        if (!cmd.submitted and !cmd.cancelled) {
            self.completeCmdReadbacks(cmd, .failed);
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

test "NullDevice draw and drawIndexed count triangles accurately per bound primitive topology" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const vs = try dev.createShader(.{ .stage = .vertex, .spirv = "vs" });
    defer dev.destroyShader(vs);
    const fs = try dev.createShader(.{ .stage = .fragment, .spirv = "fs" });
    defer dev.destroyShader(fs);

    const tri_list_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .topology = .triangle_list,
    });
    defer dev.destroyGraphicsPipeline(tri_list_pipe);

    const tri_strip_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .topology = .triangle_strip,
    });
    defer dev.destroyGraphicsPipeline(tri_strip_pipe);

    const line_list_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .topology = .line_list,
    });
    defer dev.destroyGraphicsPipeline(line_list_pipe);

    const line_strip_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .topology = .line_strip,
    });
    defer dev.destroyGraphicsPipeline(line_strip_pipe);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &.{.{}} });

    // 1. Line list / strip contribute 0 triangles even when vertex_count >= 3
    rp.bindPipeline(line_list_pipe);
    rp.draw(12, 2, 0, 0);
    rp.drawIndexed(9, 1, 0, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), dev.frameCounters().triangles);

    rp.bindPipeline(line_strip_pipe);
    rp.draw(8, 3, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), dev.frameCounters().triangles);

    // 2. Triangle strip: (5 - 2) * 3 = 9 triangles; (4 - 2) * 2 = 4 triangles
    rp.bindPipeline(tri_strip_pipe);
    rp.draw(5, 3, 0, 0);
    rp.drawIndexed(4, 2, 0, 0, 0);
    try std.testing.expectEqual(@as(u32, 13), dev.frameCounters().triangles);

    // 3. Triangle list: (6 / 3) * 2 = 4 triangles
    rp.bindPipeline(tri_list_pipe);
    rp.drawIndexed(6, 2, 0, 0, 0);
    try std.testing.expectEqual(@as(u32, 17), dev.frameCounters().triangles);
    try std.testing.expectEqual(@as(u32, 6), dev.frameCounters().draw_calls);

    rp.end();
    try dev.submit(&cmd);
}

test "NullDevice supports compute pipelines, compute passes, layered cubemaps, and indirect draws" {
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try NullDevice.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const cp_pipe = try dev.createComputePipeline(.{
        .spirv = "fake_cs",
        .num_readonly_storage_buffers = 1,
        .num_readwrite_storage_buffers = 1,
        .num_uniform_buffers = 1,
        .threadcount_x = 64,
    });
    defer dev.destroyComputePipeline(cp_pipe);

    const obj_buf = try dev.createBuffer(.{
        .size = 256,
        .usage = .{ .compute_storage_read = true, .graphics_storage_read = true },
    });
    defer dev.destroyBuffer(obj_buf);

    const ind_buf = try dev.createBuffer(.{
        .size = 128,
        .usage = .{ .indirect = true, .compute_storage_write = true },
    });
    defer dev.destroyBuffer(ind_buf);

    const cube_tex = try dev.createTexture(.{
        .width = 4,
        .height = 4,
        .texture_type = .cube,
        .layer_count = 6,
        .mip_levels = 2,
        .format = .rgba8_unorm,
        .usage = .{ .sampler = true, .compute_storage_write = true },
    });
    defer dev.destroyTexture(cube_tex);

    const vs = try dev.createShader(.{ .stage = .vertex, .spirv = "vs" });
    defer dev.destroyShader(vs);
    const fs = try dev.createShader(.{ .stage = .fragment, .spirv = "fs" });
    defer dev.destroyShader(fs);
    const gfx_pipe = try dev.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .enable_depth_bias = true,
        .depth_bias_constant = 1.0,
        .depth_bias_slope = 2.0,
    });
    defer dev.destroyGraphicsPipeline(gfx_pipe);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);

    var copy_pass = try dev.beginCopyPass(&cmd);
    const face_pixels: [4 * 4 * 4]u8 = @splat(0xAA);
    try copy_pass.uploadTexture(cube_tex, .{ .layer = 5, .width = 4, .height = 4 }, &face_pixels);
    try std.testing.expectError(
        types.Error.UploadFailed,
        copy_pass.uploadTexture(cube_tex, .{ .layer = 6, .width = 4, .height = 4 }, &face_pixels),
    );
    copy_pass.end();

    try dev.generateMipmaps(&cmd, cube_tex);

    var cpass = try dev.beginComputePass(&cmd, .{
        .storage_buffers = &.{.{ .buffer = ind_buf, .cycle = true }},
    });
    cpass.bindPipeline(cp_pipe);
    cpass.bindStorageBuffers(0, &.{obj_buf});
    cpass.dispatch(4, 1, 1);
    cpass.dispatchIndirect(ind_buf, 0);
    cpass.end();

    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &.{.{}} });
    rp.bindPipeline(gfx_pipe);
    rp.bindVertexStorageBuffers(0, &.{obj_buf});
    rp.bindFragmentStorageBuffers(0, &.{obj_buf});
    rp.drawIndexedIndirect(ind_buf, 0, 3);
    rp.drawIndirect(ind_buf, 0, 2);
    rp.end();

    try dev.submit(&cmd);

    const stats = dev.frameCounters();
    try std.testing.expectEqual(@as(u32, 1), stats.compute_passes);
    try std.testing.expectEqual(@as(u32, 2), stats.compute_dispatches);
    try std.testing.expectEqual(@as(u32, 2), stats.draw_calls);
    try std.testing.expectEqual(@as(u32, 5), stats.indirect_draw_calls);
}

test "NullDevice supports multi-window swapchains and async GPU texture/buffer readback" {
    var win1 = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win1.deinit();
    var win2 = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win2.deinit();

    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        var dev = try NullDevice.init(tracker.allocator(), &win1, .{});
        defer dev.deinit();

        // Multi-window claim / idempotency / acquireSwapchainFor / release
        try std.testing.expectEqual(@as(usize, 1), dev.claimedWindowCount());
        try dev.claimWindow(&win2);
        try dev.claimWindow(&win2); // idempotent
        try std.testing.expectEqual(@as(usize, 2), dev.claimedWindowCount());

        var cmd_win = try dev.beginCommandBuffer();
        const f2 = (try dev.acquireSwapchainFor(&cmd_win, &win2)).?;
        try std.testing.expectEqual(@as(u32, 800), f2.width);
        try std.testing.expectEqual(@as(u32, 600), f2.height);
        try dev.submit(&cmd_win);
        dev.releaseWindow(&win2);
        try std.testing.expectEqual(@as(usize, 1), dev.claimedWindowCount());

        // Unclaimed / released windows must be rejected by acquireSwapchainFor.
        var cmd_unclaimed = try dev.beginCommandBuffer();
        try std.testing.expectError(types.Error.SwapchainAcquireFailed, dev.acquireSwapchainFor(&cmd_unclaimed, &win2));
        dev.cancel(&cmd_unclaimed);

        // Upload & readback r32_uint ID texture + storage buffer
        const buf = try dev.createBuffer(.{ .size = 16, .usage = .{ .vertex = true } });
        defer dev.destroyBuffer(buf);
        const id_tex = try dev.createTexture(.{
            .width = 2,
            .height = 2,
            .format = .r32_uint,
            .usage = .{ .color_target = true, .sampler = true },
        });
        defer dev.destroyTexture(id_tex);

        const src_buf = [_]u32{ 11, 22, 33, 44 };
        const src_tex = [_]u32{ 101, 202, 303, 404 };

        var cmd_up = try dev.beginCommandBuffer();
        var cp_up = try dev.beginCopyPass(&cmd_up);
        try cp_up.uploadBuffer(buf, 0, std.mem.sliceAsBytes(&src_buf));
        try cp_up.uploadTexture(id_tex, .{ .width = 2, .height = 2 }, std.mem.sliceAsBytes(&src_tex));
        const rb_buf = try cp_up.downloadBuffer(buf, .{ .offset = 4, .size = 8 });
        const rb_tex = try cp_up.downloadTexture(id_tex, .{ .x = 1, .y = 0, .width = 1, .height = 2 });
        cp_up.end();

        // Pending before submit
        try std.testing.expectEqual(types.ReadbackStatus.pending, dev.pollReadback(rb_buf));
        try std.testing.expectEqual(types.ReadbackStatus.pending, dev.pollReadback(rb_tex));

        try dev.submit(&cmd_up);

        // Ready after submit with exact slices
        try std.testing.expectEqual(types.ReadbackStatus.ready, dev.pollReadback(rb_buf));
        try dev.waitReadback(rb_buf);
        var out_buf: [8]u8 = undefined;
        const got_buf = try dev.readbackData(rb_buf, &out_buf);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(src_buf[1..3]), got_buf);
        dev.destroyReadback(rb_buf);

        var out_tex: [8]u8 = undefined;
        const got_tex = try dev.readbackData(rb_tex, &out_tex);
        const expected_col = [_]u32{ 202, 404 };
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected_col), got_tex);
        dev.destroyReadback(rb_tex);

        // Cancelled command buffer marks pending readbacks failed
        var cmd_cancel = try dev.beginCommandBuffer();
        var cp_cancel = try dev.beginCopyPass(&cmd_cancel);
        const rb_fail = try cp_cancel.downloadBuffer(buf, .{ .offset = 0, .size = 4 });
        cp_cancel.end();
        dev.cancel(&cmd_cancel);
        try std.testing.expectEqual(types.ReadbackStatus.failed, dev.pollReadback(rb_fail));
        dev.destroyReadback(rb_fail);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "NullDevice supports compressed BC5, BC7, and ASTC textures and mip uploads" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        var win = try platform.MockWindow.init(.{ .width = 64, .height = 64 });
        defer win.deinit();
        var dev = try NullDevice.init(tracker.allocator(), &win, .{});
        defer dev.deinit();

        const formats = [_]types.TextureFormat{
            .bc5_rg_unorm,
            .bc7_rgba_unorm,
            .bc7_rgba_srgb,
            .astc_4x4_unorm,
            .astc_4x4_srgb,
            .astc_6x6_unorm,
            .astc_8x8_unorm,
        };
        for (formats) |fmt| {
            try std.testing.expect(fmt.isCompressed());
            const tex = try dev.createTexture(.{
                .width = 16,
                .height = 16,
                .mip_levels = 3,
                .format = fmt,
                .usage = .{ .sampler = true },
            });
            defer dev.destroyTexture(tex);

            const mip0_bytes = fmt.surfaceByteSize(16, 16).?;
            const mip1_bytes = fmt.surfaceByteSize(8, 8).?;
            const mip2_bytes = fmt.surfaceByteSize(4, 4).?;
            const buf = try tracker.allocator().alloc(u8, mip0_bytes);
            defer tracker.allocator().free(buf);
            @memset(buf, 0xA5);

            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            try cp.uploadTexture(tex, .{ .mip_level = 0, .width = 16, .height = 16 }, buf[0..mip0_bytes]);
            try cp.uploadTexture(tex, .{ .mip_level = 1, .width = 8, .height = 8 }, buf[0..mip1_bytes]);
            try cp.uploadTexture(tex, .{ .mip_level = 2, .width = 4, .height = 4 }, buf[0..mip2_bytes]);
            // Misaligned origin on compressed format must fail
            try std.testing.expectError(types.Error.UploadFailed, cp.uploadTexture(tex, .{ .x = 1, .y = 0, .width = 4, .height = 4 }, buf[0..mip2_bytes]));
            cp.end();
            try dev.submit(&cmd);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}
