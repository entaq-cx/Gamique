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

pub const BufferHandle = core.Handle(BufferTag);
pub const TextureHandle = core.Handle(TextureTag);
pub const ShaderHandle = core.Handle(ShaderTag);
pub const PipelineHandle = core.Handle(PipelineTag);
pub const ComputePipelineHandle = core.Handle(ComputePipelineTag);
pub const SamplerHandle = core.Handle(SamplerTag);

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

pub const ShaderFormat = enum {
    spirv,
    dxil,
    msl,
};

/// Cross-platform shader bytecode bundle (produced AOT by `SDL_shadercross`).
/// The RHI automatically selects whichever bytecode matches the active GPU driver.
pub const ShaderDesc = struct {
    stage: ShaderStage,
    entrypoint: [:0]const u8 = "main",
    spirv: ?[]const u8 = null,
    dxil: ?[]const u8 = null,
    msl: ?[]const u8 = null,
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

pub const TextureFormat = enum {
    r8_unorm,
    rgba8_unorm,
    rgba8_srgb,
    bgra8_unorm,
    bgra8_srgb,
    r32_float,
    rgba16_float,
    rgba32_float,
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
            .rgba8_srgb, .bgra8_srgb => true,
            else => false,
        };
    }

    pub fn bytesPerPixel(self: TextureFormat) ?u32 {
        return switch (self) {
            .r8_unorm => 1,
            .rgba8_unorm, .rgba8_srgb, .bgra8_unorm, .bgra8_srgb, .r32_float => 4,
            .rgba16_float => 8,
            .rgba32_float => 16,
            .d16_unorm, .d24_unorm, .d32_float, .d24_unorm_s8_uint, .d32_float_s8_uint => null,
        };
    }
};

pub const TextureUploadRegion = struct {
    mip_level: u32 = 0,
    layer: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    width: u32,
    height: u32,
};

pub const TextureUsage = struct {
    sampler: bool = false,
    color_target: bool = false,
    depth_stencil_target: bool = false,
    compute_storage_read: bool = false,
    compute_storage_write: bool = false,
};

pub const TextureDesc = struct {
    width: u32,
    height: u32,
    format: TextureFormat,
    usage: TextureUsage,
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
    stencil_test: bool = false,
    stencil_compare_mask: u8 = 0xFF,
    stencil_write_mask: u8 = 0xFF,
    front_stencil: StencilOpState = .{},
    back_stencil: StencilOpState = .{},
    color_format: TextureFormat = .bgra8_unorm,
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
    instances: u32 = 0,
    triangles: u32 = 0,
    upload_bytes: usize = 0,
    render_passes: u32 = 0,
};

pub const GpuTimingStats = struct {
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
    PassFailed,
    SubmitFailed,
    OutOfMemory,
};
