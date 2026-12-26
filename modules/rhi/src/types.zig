//! Backend-agnostic Render Hardware Interface (RHI) types, handles, and descriptors.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");

const BufferTag = struct {};
const TextureTag = struct {};
const ShaderTag = struct {};
const PipelineTag = struct {};
const ComputePipelineTag = struct {};
const SamplerTag = struct {};
const ReadbackTag = struct {};

pub const BufferHandle = core.Handle(BufferTag);
pub const TextureHandle = core.Handle(TextureTag);
pub const ShaderHandle = core.Handle(ShaderTag);
pub const PipelineHandle = core.Handle(PipelineTag);
pub const ComputePipelineHandle = core.Handle(ComputePipelineTag);
pub const SamplerHandle = core.Handle(SamplerTag);
pub const ReadbackHandle = core.Handle(ReadbackTag);

pub const ReadbackStatus = enum(u8) {
    pending = 0,
    ready = 1,
    failed = 2,
};

pub const TextureDownloadRegion = struct {
    mip_level: u32 = 0,
    layer: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    width: u32,
    height: u32,
};

pub const BufferDownloadRegion = struct {
    offset: u32 = 0,
    size: u32,
};

pub const PresentMode = enum {
    vsync,
    mailbox,
    immediate,
};

pub const DeviceConfig = struct {
    debug_validation: bool = false,
    present_mode: PresentMode = .vsync,
    preferred_driver: ?[:0]const u8 = null,
};

pub const ShaderStage = enum {
    vertex,
    fragment,
};

pub const ComputePipelineDesc = struct {
    entrypoint: [:0]const u8 = "main",
    spirv: ?[]const u8 = null,
    dxil: ?[]const u8 = null,
    msl: ?[]const u8 = null,
    wgsl: ?[]const u8 = null,
    num_samplers: u32 = 0,
    num_readonly_storage_textures: u32 = 0,
    num_readonly_storage_buffers: u32 = 0,
    num_readwrite_storage_textures: u32 = 0,
    num_readwrite_storage_buffers: u32 = 0,
    num_uniform_buffers: u32 = 0,
    threadcount_x: u32 = 1,
    threadcount_y: u32 = 1,
    threadcount_z: u32 = 1,
    label: []const u8 = "",
};

pub const StorageBufferRWBinding = struct {
    buffer: BufferHandle,
    cycle: bool = false,
};

pub const StorageTextureRWBinding = struct {
    texture: TextureHandle,
    mip_level: u32 = 0,
    layer: u32 = 0,
    cycle: bool = false,
};

pub const ComputePassDesc = struct {
    storage_textures: []const StorageTextureRWBinding = &.{},
    storage_buffers: []const StorageBufferRWBinding = &.{},
    label: []const u8 = "",
};

pub const IndirectDrawCommand = extern struct {
    num_vertices: u32 = 0,
    num_instances: u32 = 0,
    first_vertex: u32 = 0,
    first_instance: u32 = 0,
};

pub const IndexedIndirectDrawCommand = extern struct {
    num_indices: u32 = 0,
    num_instances: u32 = 0,
    first_index: u32 = 0,
    vertex_offset: i32 = 0,
    first_instance: u32 = 0,
};

pub const IndirectDispatchCommand = extern struct {
    groupcount_x: u32 = 0,
    groupcount_y: u32 = 0,
    groupcount_z: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(IndirectDrawCommand) == 16);
    std.debug.assert(@sizeOf(IndexedIndirectDrawCommand) == 20);
    std.debug.assert(@sizeOf(IndirectDispatchCommand) == 12);
}

pub const ShaderFormat = enum {
    spirv,
    dxil,
    msl,
    wgsl,
};

/// Bitmask of shader bytecode formats supported by an active GPU backend or host platform.
pub const ShaderFormatMask = struct {
    spirv: bool = false,
    dxil: bool = false,
    msl: bool = false,
    wgsl: bool = false,

    pub const all: ShaderFormatMask = .{ .spirv = true, .dxil = true, .msl = true, .wgsl = true };

    /// Returns the shader bytecode formats relevant to the current host OS.
    pub fn hostDefault() ShaderFormatMask {
        const b = @import("builtin");
        if (b.cpu.arch.isWasm() or b.os.tag == .emscripten or b.os.tag == .freestanding) {
            return .{ .wgsl = true };
        }
        return switch (b.os.tag) {
            .windows => .{ .spirv = true, .dxil = true, .msl = false },
            .macos, .ios, .tvos, .visionos => .{ .spirv = false, .dxil = false, .msl = true },
            else => .{ .spirv = true, .dxil = false, .msl = false },
        };
    }

    pub inline fn any(self: ShaderFormatMask) bool {
        return self.spirv or self.dxil or self.msl or self.wgsl;
    }

    pub inline fn intersect(a: ShaderFormatMask, b: ShaderFormatMask) ShaderFormatMask {
        return .{
            .spirv = a.spirv and b.spirv,
            .dxil = a.dxil and b.dxil,
            .msl = a.msl and b.msl,
            .wgsl = a.wgsl and b.wgsl,
        };
    }
};

/// Cross-platform shader bytecode bundle (produced AOT by `SDL_shadercross` or WGSL for WebGPU).
/// The RHI automatically selects whichever bytecode matches the active GPU driver.
pub const ShaderDesc = struct {
    stage: ShaderStage,
    entrypoint: [:0]const u8 = "main",
    spirv: ?[]const u8 = null,
    dxil: ?[]const u8 = null,
    msl: ?[]const u8 = null,
    wgsl: ?[]const u8 = null,
    num_samplers: u32 = 0,
    num_storage_textures: u32 = 0,
    num_storage_buffers: u32 = 0,
    num_uniform_buffers: u32 = 0,
};

pub const BufferUsage = struct {
    vertex: bool = false,
    index: bool = false,
    indirect: bool = false,
    graphics_storage_read: bool = false,
    compute_storage_read: bool = false,
    compute_storage_write: bool = false,
};

pub const BufferDesc = struct {
    size: u32,
    usage: BufferUsage,
    label: []const u8 = "",
};

pub const SampleCount = enum(u8) {
    x1 = 1,
    x2 = 2,
    x4 = 4,
    x8 = 8,
};

pub const TextureType = enum {
    @"2d",
    @"2d_array",
    @"3d",
    cube,
    cube_array,
};

pub const TextureFormat = enum {
    r8_unorm,
    rgba8_unorm,
    rgba8_srgb,
    bgra8_unorm,
    bgra8_srgb,
    r16g16_float,
    r32_float,
    r32_uint,
    rgba16_float,
    rgba32_float,
    bc5_rg_unorm,
    bc7_rgba_unorm,
    bc7_rgba_srgb,
    astc_4x4_unorm,
    astc_4x4_srgb,
    astc_6x6_unorm,
    astc_8x8_unorm,
    d16_unorm,
    d24_unorm,
    d32_float,
    d24_unorm_s8_uint,
    d32_float_s8_uint,

    pub fn isDepth(self: TextureFormat) bool {
        return switch (self) {
            .d16_unorm, .d24_unorm, .d32_float, .d24_unorm_s8_uint, .d32_float_s8_uint => true,
            else => false,
        };
    }

    pub fn hasStencil(self: TextureFormat) bool {
        return switch (self) {
            .d24_unorm_s8_uint, .d32_float_s8_uint => true,
            else => false,
        };
    }

    pub fn isSrgb(self: TextureFormat) bool {
        return switch (self) {
            .rgba8_srgb, .bgra8_srgb, .bc7_rgba_srgb, .astc_4x4_srgb => true,
            else => false,
        };
    }

    pub fn isCompressed(self: TextureFormat) bool {
        return switch (self) {
            .bc5_rg_unorm,
            .bc7_rgba_unorm,
            .bc7_rgba_srgb,
            .astc_4x4_unorm,
            .astc_4x4_srgb,
            .astc_6x6_unorm,
            .astc_8x8_unorm,
            => true,
            else => false,
        };
    }

    pub fn blockWidth(self: TextureFormat) u32 {
        return switch (self) {
            .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_srgb, .astc_4x4_unorm, .astc_4x4_srgb => 4,
            .astc_6x6_unorm => 6,
            .astc_8x8_unorm => 8,
            else => 1,
        };
    }

    pub fn blockHeight(self: TextureFormat) u32 {
        return switch (self) {
            .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_srgb, .astc_4x4_unorm, .astc_4x4_srgb => 4,
            .astc_6x6_unorm => 6,
            .astc_8x8_unorm => 8,
            else => 1,
        };
    }

    pub fn bytesPerBlock(self: TextureFormat) ?u32 {
        return switch (self) {
            .bc5_rg_unorm,
            .bc7_rgba_unorm,
            .bc7_rgba_srgb,
            .astc_4x4_unorm,
            .astc_4x4_srgb,
            .astc_6x6_unorm,
            .astc_8x8_unorm,
            => 16,
            else => self.bytesPerPixel(),
        };
    }

    pub fn bytesPerPixel(self: TextureFormat) ?u32 {
        return switch (self) {
            .r8_unorm => 1,
            .rgba8_unorm, .rgba8_srgb, .bgra8_unorm, .bgra8_srgb, .r16g16_float, .r32_float, .r32_uint => 4,
            .rgba16_float => 8,
            .rgba32_float => 16,
            .bc5_rg_unorm,
            .bc7_rgba_unorm,
            .bc7_rgba_srgb,
            .astc_4x4_unorm,
            .astc_4x4_srgb,
            .astc_6x6_unorm,
            .astc_8x8_unorm,
            .d16_unorm,
            .d24_unorm,
            .d32_float,
            .d24_unorm_s8_uint,
            .d32_float_s8_uint,
            => null,
        };
    }

    pub fn rowByteSize(self: TextureFormat, width: u32) ?u32 {
        const bpb = self.bytesPerBlock() orelse return null;
        if (self.isCompressed()) {
            const bw = self.blockWidth();
            const blocks_x = width / bw + @intFromBool(width % bw != 0);
            return std.math.mul(u32, blocks_x, bpb) catch null;
        }
        return std.math.mul(u32, width, bpb) catch null;
    }

    pub fn surfaceByteSize(self: TextureFormat, width: u32, height: u32) ?u32 {
        const bpb = self.bytesPerBlock() orelse return null;
        if (self.isCompressed()) {
            const bw = self.blockWidth();
            const bh = self.blockHeight();
            const blocks_x = width / bw + @intFromBool(width % bw != 0);
            const blocks_y = height / bh + @intFromBool(height % bh != 0);
            const total_blocks = std.math.mul(u32, blocks_x, blocks_y) catch return null;
            return std.math.mul(u32, total_blocks, bpb) catch null;
        }
        const texels = std.math.mul(u32, width, height) catch return null;
        return std.math.mul(u32, texels, bpb) catch null;
    }
};

pub const TextureUploadRegion = struct {
    mip_level: u32 = 0,
    layer: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    width: u32,
    height: u32,
    /// When `true`, rotates the underlying GPU texture if it is still bound by in-flight commands.
    /// Only set `true` when replacing the full texture contents.
    cycle: bool = false,
};

pub const TextureUsage = struct {
    sampler: bool = false,
    color_target: bool = false,
    depth_stencil_target: bool = false,
    graphics_storage_read: bool = false,
    compute_storage_read: bool = false,
    compute_storage_write: bool = false,
    compute_storage_simultaneous_rw: bool = false,
};

pub const TextureDesc = struct {
    width: u32,
    height: u32,
    format: TextureFormat,
    usage: TextureUsage,
    texture_type: TextureType = .@"2d",
    layer_count: u32 = 1,
    sample_count: SampleCount = .x1,
    mip_levels: u32 = 1,
    label: []const u8 = "",
};

pub const Filter = enum {
    nearest,
    linear,
};

pub const MipmapMode = enum {
    nearest,
    linear,
};

pub const AddressMode = enum {
    repeat,
    mirrored_repeat,
    clamp_to_edge,
};

pub const SamplerDesc = struct {
    min_filter: Filter = .linear,
    mag_filter: Filter = .linear,
    mipmap_mode: MipmapMode = .linear,
    address_mode_u: AddressMode = .clamp_to_edge,
    address_mode_v: AddressMode = .clamp_to_edge,
    address_mode_w: AddressMode = .clamp_to_edge,
    min_lod: f32 = 0.0,
    max_lod: f32 = 1000.0,
    max_anisotropy: f32 = 1.0,
    enable_anisotropy: bool = false,
    compare_op: ?CompareOp = null,
    label: []const u8 = "",
};

pub const TextureSamplerBinding = struct {
    texture: TextureHandle,
    sampler: SamplerHandle,
};

pub const IndexType = enum {
    u16,
    u32,
};

pub const PrimitiveTopology = enum {
    triangle_list,
    triangle_strip,
    line_list,
    line_strip,
};

pub const VertexFormat = enum {
    float,
    float2,
    float3,
    float4,
    uint,
    uint4,
    ushort4,
    ubyte4_norm,
};

pub const VertexInputRate = enum {
    vertex,
    instance,
};

pub const VertexBufferLayout = struct {
    slot: u32,
    stride: u32,
    input_rate: VertexInputRate = .vertex,
};

pub const VertexAttribute = struct {
    location: u32,
    buffer_slot: u32,
    format: VertexFormat,
    offset: u32,
};

pub const CullMode = enum {
    none,
    front,
    back,
};

pub const FrontFace = enum {
    ccw,
    cw,
};

pub const CompareOp = enum {
    never,
    less,
    equal,
    less_or_equal,
    greater,
    not_equal,
    greater_or_equal,
    always,
};

pub const StencilOp = enum {
    keep,
    zero,
    replace,
    increment_and_clamp,
    decrement_and_clamp,
    invert,
    increment_and_wrap,
    decrement_and_wrap,
};

pub const StencilOpState = struct {
    fail_op: StencilOp = .keep,
    pass_op: StencilOp = .keep,
    depth_fail_op: StencilOp = .keep,
    compare_op: CompareOp = .always,
};

pub const BlendMode = enum {
    opaque_solid,
    alpha_blend,
    additive,
    multiply,
};

pub const max_color_targets = 4;
pub const max_vertex_buffers = 8;
pub const max_vertex_attributes = 16;

pub const ColorTargetDesc = struct {
    format: TextureFormat = .bgra8_unorm,
    blend_mode: BlendMode = .opaque_solid,
};

pub const GraphicsPipelineDesc = struct {
    vertex_shader: ShaderHandle,
    fragment_shader: ShaderHandle,
    vertex_buffers: []const VertexBufferLayout = &.{},
    vertex_attributes: []const VertexAttribute = &.{},
    topology: PrimitiveTopology = .triangle_list,
    cull_mode: CullMode = .back,
    front_face: FrontFace = .ccw,
    sample_count: SampleCount = .x1,
    depth_test: bool = false,
    depth_write: bool = false,
    depth_compare: CompareOp = .less,
    depth_bias_constant: f32 = 0.0,
    depth_bias_clamp: f32 = 0.0,
    depth_bias_slope: f32 = 0.0,
    enable_depth_bias: bool = false,
    enable_depth_clip: bool = true,
    stencil_test: bool = false,
    stencil_compare_mask: u8 = 0xFF,
    stencil_write_mask: u8 = 0xFF,
    front_stencil: StencilOpState = .{},
    back_stencil: StencilOpState = .{},
    /// Explicit color targets for MRT (up to `max_color_targets`) or depth-only passes (`&.{}`).
    /// When `null`, a single target is derived from `color_format` + `blend_mode`
    /// (or zero color targets when `color_format == null`).
    color_targets: ?[]const ColorTargetDesc = null,
    color_format: ?TextureFormat = .bgra8_unorm,
    depth_format: ?TextureFormat = null,
    blend_mode: BlendMode = .opaque_solid,
    label: []const u8 = "",
};

pub const LoadOp = enum {
    load,
    clear,
    dont_care,
};

pub const StoreOp = enum {
    store,
    dont_care,
    resolve,
    resolve_and_store,
};

pub const ColorAttachmentTarget = union(enum) {
    swapchain,
    texture: TextureHandle,
};

pub const ColorAttachment = struct {
    target: ColorAttachmentTarget = .swapchain,
    resolve_target: ?ColorAttachmentTarget = null,
    load_op: LoadOp = .clear,
    store_op: StoreOp = .store,
    clear_color: math.Color = math.Color.slate_dark,
    layer: u32 = 0,
    mip_level: u32 = 0,
    resolve_mip_level: u32 = 0,
    cycle: bool = false,
    cycle_resolve_texture: bool = false,
};

pub const DepthAttachment = struct {
    use_default_depth: bool = true,
    texture: TextureHandle = .invalid,
    load_op: LoadOp = .clear,
    store_op: StoreOp = .dont_care,
    stencil_load_op: LoadOp = .dont_care,
    stencil_store_op: StoreOp = .dont_care,
    clear_depth: f32 = 1.0,
    clear_stencil: u8 = 0,
    layer: u8 = 0,
    mip_level: u8 = 0,
    cycle: ?bool = null,
};

pub const RenderPassDesc = struct {
    color_attachments: []const ColorAttachment,
    depth_attachment: ?DepthAttachment = null,
    label: []const u8 = "",
};

pub const Viewport = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    width: f32,
    height: f32,
    min_depth: f32 = 0.0,
    max_depth: f32 = 1.0,
};

pub const Scissor = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32,
    height: i32,
};

pub const BufferBinding = struct {
    buffer: BufferHandle,
    offset: u32 = 0,
};

pub const DrawCounters = struct {
    draw_calls: u32 = 0,
    indirect_draw_calls: u32 = 0,
    instances: u32 = 0,
    triangles: u32 = 0,
    upload_bytes: usize = 0,
    render_passes: u32 = 0,
    compute_passes: u32 = 0,
    compute_dispatches: u32 = 0,
};

/// Fence-based GPU submission completion telemetry.
///
/// Note: Because SDL_GPU 3.4 does not expose hardware GPU timestamp queries,
/// `last_gpu_frame_ns` measures CPU-observed wall latency from command buffer
/// submission (`submitTimed`) until the fence is observed signaled in
/// `pollGpuTimings` or a full-queue wait. Under VSync or frame capping this
/// includes presentation/polling cadence rather than isolated GPU execution time.
pub const GpuTimingStats = struct {
    /// CPU-observed submit-to-fence-completion latency (ns) of the most recently completed frame.
    last_gpu_frame_ns: u64 = 0,
    completed_gpu_frames: u64 = 0,
    in_flight_frames: u32 = 0,
};

pub const Error = error{
    UnsupportedShaderFormat,
    InvalidHandle,
    DeviceInitFailed,
    SwapchainClaimFailed,
    SwapchainAcquireFailed,
    CommandBufferFailed,
    ResourceCreationFailed,
    UploadFailed,
    ReadbackFailed,
    PassFailed,
    SubmitFailed,
    OutOfMemory,
};

/// Returns the texel extent of a 2D texture dimension at `mip_level`: `max(1, base >> mip_level)`.
pub inline fn mipExtent(base: u32, mip_level: u32) u32 {
    if (mip_level >= 32) return 1;
    return @max(@as(u32, 1), base >> @intCast(mip_level));
}

/// Validates a buffer upload range against `buffer_size` without `u32` overflow.
pub fn validateBufferUpload(buffer_size: u32, offset: u32, data_len: usize) Error!u32 {
    if (data_len > std.math.maxInt(u32)) return Error.UploadFailed;
    const size: u32 = @intCast(data_len);
    const end = std.math.add(u32, offset, size) catch return Error.UploadFailed;
    if (end > buffer_size) return Error.UploadFailed;
    return size;
}

/// Validates a 2D/layered texture subresource upload against mip-level dimensions, layer,
/// pixel format, and slice byte length without `u32` overflow.
pub fn validateTextureUploadLayered(
    tex_width: u32,
    tex_height: u32,
    tex_layer_count: u32,
    tex_mip_levels: u32,
    tex_format: TextureFormat,
    region: TextureUploadRegion,
    pixels_len: usize,
) Error!u32 {
    if (region.layer >= tex_layer_count) return Error.UploadFailed;
    if (region.mip_level >= tex_mip_levels) return Error.UploadFailed;
    if (tex_format.isCompressed()) {
        const bw = tex_format.blockWidth();
        const bh = tex_format.blockHeight();
        if ((region.x % bw) != 0 or (region.y % bh) != 0) return Error.UploadFailed;
    }
    const mip_w = mipExtent(tex_width, region.mip_level);
    const mip_h = mipExtent(tex_height, region.mip_level);
    const end_x = std.math.add(u32, region.x, region.width) catch return Error.UploadFailed;
    const end_y = std.math.add(u32, region.y, region.height) catch return Error.UploadFailed;
    if (end_x > mip_w or end_y > mip_h) return Error.UploadFailed;
    const expected_bytes = tex_format.surfaceByteSize(region.width, region.height) orelse return Error.UploadFailed;
    if (pixels_len < expected_bytes) return Error.UploadFailed;
    return expected_bytes;
}

/// Validates a single-layer 2D texture subresource upload against mip-level dimensions,
/// pixel format, and slice byte length without `u32` overflow.
pub fn validateTextureUpload(
    tex_width: u32,
    tex_height: u32,
    tex_mip_levels: u32,
    tex_format: TextureFormat,
    region: TextureUploadRegion,
    pixels_len: usize,
) Error!u32 {
    return validateTextureUploadLayered(tex_width, tex_height, 1, tex_mip_levels, tex_format, region, pixels_len);
}

/// Validates a buffer download range against `buffer_size` without `u32` overflow.
pub fn validateBufferDownload(buffer_size: u32, region: BufferDownloadRegion) Error!u32 {
    const end = std.math.add(u32, region.offset, region.size) catch return Error.ReadbackFailed;
    if (end > buffer_size) return Error.ReadbackFailed;
    return region.size;
}

/// Validates a 2D/layered texture download subresource region against mip-level dimensions,
/// layer count, and pixel format without `u32` overflow.
pub fn validateTextureDownloadLayered(
    tex_width: u32,
    tex_height: u32,
    tex_layer_count: u32,
    tex_mip_levels: u32,
    tex_format: TextureFormat,
    region: TextureDownloadRegion,
) Error!u32 {
    if (region.layer >= tex_layer_count) return Error.ReadbackFailed;
    if (region.mip_level >= tex_mip_levels) return Error.ReadbackFailed;
    if (tex_format.isCompressed()) {
        const bw = tex_format.blockWidth();
        const bh = tex_format.blockHeight();
        if ((region.x % bw) != 0 or (region.y % bh) != 0) return Error.ReadbackFailed;
    }
    const mip_w = mipExtent(tex_width, region.mip_level);
    const mip_h = mipExtent(tex_height, region.mip_level);
    const end_x = std.math.add(u32, region.x, region.width) catch return Error.ReadbackFailed;
    const end_y = std.math.add(u32, region.y, region.height) catch return Error.ReadbackFailed;
    if (end_x > mip_w or end_y > mip_h) return Error.ReadbackFailed;
    return tex_format.surfaceByteSize(region.width, region.height) orelse Error.ReadbackFailed;
}

/// Resolves pipeline color target descriptions from either explicit `color_targets`
/// (MRT / depth-only) or legacy `color_format` + `blend_mode`.
pub fn resolvePipelineColorTargets(
    desc: GraphicsPipelineDesc,
    out: *[max_color_targets]ColorTargetDesc,
) Error![]const ColorTargetDesc {
    if (desc.color_targets) |targets| {
        if (targets.len > max_color_targets) return Error.ResourceCreationFailed;
        @memcpy(out[0..targets.len], targets);
        return out[0..targets.len];
    }
    if (desc.color_format) |fmt| {
        out[0] = .{
            .format = fmt,
            .blend_mode = desc.blend_mode,
        };
        return out[0..1];
    }
    return out[0..0];
}

/// Returns `true` iff cycling a depth/stencil attachment is safe without discarding
/// any aspect that uses `.load`.
pub inline fn shouldCycleDepthTarget(load_op: LoadOp, stencil_load_op: LoadOp, has_stencil: bool) bool {
    return load_op != .load and (!has_stencil or stencil_load_op != .load);
}

/// Computes the rendered triangle count for a draw call given its primitive topology,
/// vertex/index count, and instance count (saturating on `u32` multiplication overflow).
pub inline fn triangleCount(topology: PrimitiveTopology, vertex_or_index_count: u32, instance_count: u32) u32 {
    const per_instance: u32 = switch (topology) {
        .triangle_list => vertex_or_index_count / 3,
        .triangle_strip => if (vertex_or_index_count >= 3) vertex_or_index_count - 2 else 0,
        .line_list, .line_strip => 0,
    };
    return per_instance *| instance_count;
}

test "RHI upload validation guards u32 overflow and enforces mip-level bounds" {
    // Buffer upload overflow & bounds
    try std.testing.expectEqual(@as(u32, 16), try validateBufferUpload(64, 48, 16));
    try std.testing.expectError(Error.UploadFailed, validateBufferUpload(64, std.math.maxInt(u32), 1));
    try std.testing.expectError(Error.UploadFailed, validateBufferUpload(64, 65, 0));

    // Mip extents for a 16x8 texture with 5 mip levels: 16x8, 8x4, 4x2, 2x1, 1x1
    try std.testing.expectEqual(@as(u32, 16), mipExtent(16, 0));
    try std.testing.expectEqual(@as(u32, 8), mipExtent(16, 1));
    try std.testing.expectEqual(@as(u32, 2), mipExtent(8, 2));
    try std.testing.expectEqual(@as(u32, 1), mipExtent(8, 4));
    try std.testing.expectEqual(@as(u32, 1), mipExtent(8, 40));

    // Valid mip 2 upload (4x2 RGBA8 = 32 bytes)
    try std.testing.expectEqual(
        @as(u32, 32),
        try validateTextureUpload(16, 8, 5, .rgba8_unorm, .{ .mip_level = 2, .width = 4, .height = 2 }, 32),
    );
    // Out-of-bounds for mip 2 (even though <= base 16x8!) must fail
    try std.testing.expectError(
        Error.UploadFailed,
        validateTextureUpload(16, 8, 5, .rgba8_unorm, .{ .mip_level = 2, .width = 8, .height = 2 }, 64),
    );
    // Out-of-range mip level must fail
    try std.testing.expectError(
        Error.UploadFailed,
        validateTextureUpload(16, 8, 3, .rgba8_unorm, .{ .mip_level = 3, .width = 1, .height = 1 }, 4),
    );
    // Overflowing x + width, y + height, and width * height * bpp must fail safely
    try std.testing.expectError(
        Error.UploadFailed,
        validateTextureUpload(16, 16, 1, .rgba8_unorm, .{ .x = std.math.maxInt(u32), .width = 2, .height = 1 }, 64),
    );
    try std.testing.expectError(
        Error.UploadFailed,
        validateTextureUpload(std.math.maxInt(u32), std.math.maxInt(u32), 1, .rgba32_float, .{ .width = 65536, .height = 65536 }, 64),
    );
}

test "RHI shouldCycleDepthTarget preserves loaded depth or stencil and cycles dont_care" {
    // Neither loads -> cycle is safe (including .dont_care!)
    try std.testing.expect(shouldCycleDepthTarget(.clear, .clear, true));
    try std.testing.expect(shouldCycleDepthTarget(.clear, .dont_care, true));
    try std.testing.expect(shouldCycleDepthTarget(.dont_care, .dont_care, true));
    try std.testing.expect(shouldCycleDepthTarget(.dont_care, .clear, true));

    // Loading stencil while clearing depth on a depth-stencil texture MUST NOT cycle!
    try std.testing.expect(!shouldCycleDepthTarget(.clear, .load, true));
    try std.testing.expect(!shouldCycleDepthTarget(.dont_care, .load, true));

    // Loading depth MUST NOT cycle regardless of stencil
    try std.testing.expect(!shouldCycleDepthTarget(.load, .clear, true));
    try std.testing.expect(!shouldCycleDepthTarget(.load, .dont_care, false));

    // Depth-only format has no stencil aspect, so stencil_load_op does not block cycling
    try std.testing.expect(shouldCycleDepthTarget(.clear, .load, false));
    try std.testing.expect(shouldCycleDepthTarget(.dont_care, .dont_care, false));
}

test "RHI triangleCount computes topology-aware counts safely" {
    // Triangle list
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.triangle_list, 0, 1));
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.triangle_list, 2, 4));
    try std.testing.expectEqual(@as(u32, 1), triangleCount(.triangle_list, 3, 1));
    try std.testing.expectEqual(@as(u32, 8), triangleCount(.triangle_list, 6, 4));

    // Triangle strip
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.triangle_strip, 0, 2));
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.triangle_strip, 2, 2));
    try std.testing.expectEqual(@as(u32, 1), triangleCount(.triangle_strip, 3, 1));
    try std.testing.expectEqual(@as(u32, 2), triangleCount(.triangle_strip, 4, 1));
    try std.testing.expectEqual(@as(u32, 9), triangleCount(.triangle_strip, 5, 3));

    // Line topologies always report 0 triangles
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.line_list, 6, 4));
    try std.testing.expectEqual(@as(u32, 0), triangleCount(.line_strip, 6, 4));

    // Overflow safety
    try std.testing.expectEqual(std.math.maxInt(u32), triangleCount(.triangle_list, 3_000_000, 3_000_000));
    try std.testing.expectEqual(@as(?u32, null), TextureFormat.bc7_rgba_unorm.rowByteSize(std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?u32, null), TextureFormat.bc7_rgba_unorm.surfaceByteSize(std.math.maxInt(u32), 4));
}
