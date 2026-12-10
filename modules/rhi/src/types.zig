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

pub const TextureFormat = enum {
    rgba8_unorm,
    rgba8_srgb,
    bgra8_unorm,
    bgra8_srgb,
    rgba16_float,
    d16_unorm,
    d24_unorm,
    d32_float,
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
    mip_levels: u32 = 1,
    label: []const u8 = "",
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

pub const BlendMode = enum {
    opaque_solid,
    alpha_blend,
    additive,
};

pub const GraphicsPipelineDesc = struct {
    vertex_shader: ShaderHandle,
    fragment_shader: ShaderHandle,
    vertex_buffers: []const VertexBufferLayout = &.{},
    vertex_attributes: []const VertexAttribute = &.{},
    topology: PrimitiveTopology = .triangle_list,
    cull_mode: CullMode = .back,
    front_face: FrontFace = .ccw,
    depth_test: bool = false,
    depth_write: bool = false,
    depth_compare: CompareOp = .less,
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
};

pub const ColorAttachmentTarget = union(enum) {
    swapchain,
    texture: TextureHandle,
};

pub const ColorAttachment = struct {
    target: ColorAttachmentTarget = .swapchain,
    load_op: LoadOp = .clear,
    store_op: StoreOp = .store,
    clear_color: math.Color = math.Color.slate_dark,
};

pub const DepthAttachment = struct {
    use_default_depth: bool = true,
    texture: TextureHandle = .invalid,
    load_op: LoadOp = .clear,
    store_op: StoreOp = .dont_care,
    clear_depth: f32 = 1.0,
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
