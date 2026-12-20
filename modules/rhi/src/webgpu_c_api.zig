//! Hand-curated zero-`@cImport` WebGPU (`webgpu.h` / Emscripten `emdawnwebgpu` / `wgpu-native`)
//! and Emscripten HTML5 loop C-ABI bindings.
//!
//! Used by `backend_webgpu.zig` (`-Drhi=webgpu`) and `gamique_platform` (`WebWindow`).

const std = @import("std");

pub const WGPUInstance = *opaque {};
pub const WGPUAdapter = *opaque {};
pub const WGPUDevice = *opaque {};
pub const WGPUQueue = *opaque {};
pub const WGPUSurface = *opaque {};
pub const WGPUBuffer = *opaque {};
pub const WGPUTexture = *opaque {};
pub const WGPUTextureView = *opaque {};
pub const WGPUSampler = *opaque {};
pub const WGPUShaderModule = *opaque {};
pub const WGPURenderPipeline = *opaque {};
pub const WGPUComputePipeline = *opaque {};
pub const WGPUCommandEncoder = *opaque {};
pub const WGPUCommandBuffer = *opaque {};
pub const WGPURenderPassEncoder = *opaque {};
pub const WGPUComputePassEncoder = *opaque {};
pub const WGPUBindGroup = *opaque {};
pub const WGPUBindGroupLayout = *opaque {};
pub const WGPUPipelineLayout = *opaque {};

pub const WGPUFlags = u64;
pub const WGPUBool = u32;

pub const WGPU_WHOLE_SIZE: u64 = 0xFFFF_FFFF_FFFF_FFFF;
pub const WGPU_STRLEN: usize = std.math.maxInt(usize);

pub const WGPUStringView = extern struct {
    data: ?[*]const u8 = null,
    length: usize = WGPU_STRLEN,

    pub fn fromSlice(s: []const u8) WGPUStringView {
        if (s.len == 0) return .{ .data = null, .length = 0 };
        return .{ .data = s.ptr, .length = s.len };
    }
};

pub const WGPUSType = enum(u32) {
    shader_source_wgsl = 0x00000002,
    surface_source_canvas_html_selector = 0x00040000,
    _,
};

pub const WGPUChainedStruct = extern struct {
    next: ?*const WGPUChainedStruct = null,
    sType: WGPUSType,
};

pub const WGPUTextureFormat = enum(u32) {
    undefined = 0x00000000,
    r8_unorm = 0x00000001,
    rg16_float = 0x00000015,
    rgba8_unorm = 0x00000016,
    rgba8_unorm_srgb = 0x00000017,
    bgra8_unorm = 0x0000001B,
    bgra8_unorm_srgb = 0x0000001C,
    r32_float = 0x0000001E,
    r32_uint = 0x0000001F,
    rgba16_float = 0x00000025,
    rgba32_float = 0x00000028,
    depth16_unorm = 0x0000002A,
    depth24_plus = 0x0000002B,
    depth24_plus_stencil8 = 0x0000002C,
    depth32_float = 0x0000002D,
    depth32_float_stencil8 = 0x0000002E,
    bc5_rg_unorm = 0x00000037,
    bc7_rgba_unorm = 0x0000003A,
    bc7_rgba_unorm_srgb = 0x0000003B,
    astc_4x4_unorm = 0x00000044,
    astc_4x4_unorm_srgb = 0x00000045,
    astc_6x6_unorm = 0x0000004C,
    astc_8x8_unorm = 0x00000052,
    _,
};

pub const WGPUVertexFormat = enum(u32) {
    uint16x4 = 0x00000011,
    uint32 = 0x00000017,
    uint32x4 = 0x00000019,
    float32 = 0x0000001C,
    float32x2 = 0x0000001D,
    float32x3 = 0x0000001E,
    float32x4 = 0x0000001F,
    uint8x4 = 0x00000003,
    unorm8x4 = 0x00000007,
    _,
};

pub const WGPUVertexStepMode = enum(u32) {
    vertex = 0x00000001,
    instance = 0x00000002,
    _,
};

pub const WGPUPrimitiveTopology = enum(u32) {
    point_list = 0x00000001,
    line_list = 0x00000002,
    line_strip = 0x00000003,
    triangle_list = 0x00000004,
    triangle_strip = 0x00000005,
    _,
};

pub const WGPUIndexFormat = enum(u32) {
    undefined = 0x00000000,
    uint16 = 0x00000001,
    uint32 = 0x00000002,
    _,
};

pub const WGPUCullMode = enum(u32) {
    none = 0x00000001,
    front = 0x00000002,
    back = 0x00000003,
    _,
};

pub const WGPUFrontFace = enum(u32) {
    ccw = 0x00000001,
    cw = 0x00000002,
    _,
};

pub const WGPUCompareFunction = enum(u32) {
    undefined = 0x00000000,
    never = 0x00000001,
    less = 0x00000002,
    equal = 0x00000003,
    less_equal = 0x00000004,
    greater = 0x00000005,
    not_equal = 0x00000006,
    greater_equal = 0x00000007,
    always = 0x00000008,
    _,
};

pub const WGPULoadOp = enum(u32) {
    undefined = 0x00000000,
    load = 0x00000001,
    clear = 0x00000002,
    _,
};

pub const WGPUStoreOp = enum(u32) {
    undefined = 0x00000000,
    store = 0x00000001,
    discard = 0x00000002,
    _,
};

pub const WGPUStatus = enum(u32) {
    success = 0x00000001,
    @"error" = 0x00000002,
    _,
};

pub const WGPUSurfaceGetCurrentTextureStatus = enum(u32) {
    success_optimal = 0x00000001,
    success_suboptimal = 0x00000002,
    timeout = 0x00000003,
    outdated = 0x00000004,
    lost = 0x00000005,
    @"error" = 0x00000006,
    _,
};

pub const WGPUAddressMode = enum(u32) {
    clamp_to_edge = 0x00000001,
    repeat = 0x00000002,
    mirror_repeat = 0x00000003,
    _,
};

pub const WGPUFilterMode = enum(u32) {
    nearest = 0x00000001,
    linear = 0x00000002,
    _,
};

pub const WGPUMipmapFilterMode = enum(u32) {
    nearest = 0x00000001,
    linear = 0x00000002,
    _,
};

pub const WGPUPresentMode = enum(u32) {
    fifo = 0x00000001,
    fifo_relaxed = 0x00000002,
    immediate = 0x00000003,
    mailbox = 0x00000004,
    _,
};

pub const WGPUTextureDimension = enum(u32) {
    @"1d" = 0x00000001,
    @"2d" = 0x00000002,
    @"3d" = 0x00000003,
    _,
};

pub const WGPUTextureViewDimension = enum(u32) {
    undefined = 0x00000000,
    @"2d" = 0x00000002,
    @"2d_array" = 0x00000003,
    cube = 0x00000004,
    cube_array = 0x00000005,
    @"3d" = 0x00000006,
    _,
};

pub const WGPUBufferUsage_None: WGPUFlags = 0;
pub const WGPUBufferUsage_CopySrc: WGPUFlags = 1 << 2;
pub const WGPUBufferUsage_CopyDst: WGPUFlags = 1 << 3;
pub const WGPUBufferUsage_Index: WGPUFlags = 1 << 4;
pub const WGPUBufferUsage_Vertex: WGPUFlags = 1 << 5;
pub const WGPUBufferUsage_Uniform: WGPUFlags = 1 << 6;
pub const WGPUBufferUsage_Storage: WGPUFlags = 1 << 7;
pub const WGPUBufferUsage_Indirect: WGPUFlags = 1 << 8;

pub const WGPUTextureUsage_None: WGPUFlags = 0;
pub const WGPUTextureUsage_CopySrc: WGPUFlags = 1 << 0;
pub const WGPUTextureUsage_CopyDst: WGPUFlags = 1 << 1;
pub const WGPUTextureUsage_TextureBinding: WGPUFlags = 1 << 2;
pub const WGPUTextureUsage_StorageBinding: WGPUFlags = 1 << 3;
pub const WGPUTextureUsage_RenderAttachment: WGPUFlags = 1 << 4;

pub const WGPUColor = extern struct {
    r: f64,
    g: f64,
    b: f64,
    a: f64,
};

pub const WGPUExtent3D = extern struct {
    width: u32,
    height: u32 = 1,
    depth_or_array_layers: u32 = 1,
};

pub const WGPUOrigin3D = extern struct {
    x: u32 = 0,
    y: u32 = 0,
    z: u32 = 0,
};

pub const WGPUInstanceDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
};

pub const WGPUSurfaceSourceCanvasHTMLSelector = extern struct {
    chain: WGPUChainedStruct = .{ .sType = .surface_source_canvas_html_selector },
    selector: WGPUStringView,
};

pub const WGPUSurfaceDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
};

pub const WGPUSurfaceConfiguration = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    device: WGPUDevice,
    format: WGPUTextureFormat,
    usage: WGPUFlags,
    width: u32,
    height: u32,
    view_format_count: usize = 0,
    view_formats: ?[*]const WGPUTextureFormat = null,
    alpha_mode: u32 = 1,
    present_mode: WGPUPresentMode = .fifo,
};

pub const WGPUSurfaceTexture = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    texture: ?WGPUTexture = null,
    status: WGPUSurfaceGetCurrentTextureStatus = .@"error",
};

pub const WGPUBufferDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
    usage: WGPUFlags,
    size: u64,
    mapped_at_creation: WGPUBool = 0,
};

pub const WGPUTextureDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
    usage: WGPUFlags,
    dimension: WGPUTextureDimension = .@"2d",
    size: WGPUExtent3D,
    format: WGPUTextureFormat,
    mip_level_count: u32 = 1,
    sample_count: u32 = 1,
    view_format_count: usize = 0,
    view_formats: ?[*]const WGPUTextureFormat = null,
};

pub const WGPUSamplerDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
    address_mode_u: WGPUAddressMode = .clamp_to_edge,
    address_mode_v: WGPUAddressMode = .clamp_to_edge,
    address_mode_w: WGPUAddressMode = .clamp_to_edge,
    mag_filter: WGPUFilterMode = .linear,
    min_filter: WGPUFilterMode = .linear,
    mipmap_filter: WGPUMipmapFilterMode = .linear,
    lod_min_clamp: f32 = 0.0,
    lod_max_clamp: f32 = 32.0,
    compare: WGPUCompareFunction = .undefined,
    max_anisotropy: u16 = 1,
};

pub const WGPUShaderSourceWGSL = extern struct {
    chain: WGPUChainedStruct = .{ .sType = .shader_source_wgsl },
    code: WGPUStringView,
};

pub const WGPUShaderModuleDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
};

pub const WGPUCommandEncoderDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
};

pub const WGPURenderPassColorAttachment = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    view: ?WGPUTextureView = null,
    depth_slice: u32 = 0xFFFF_FFFF,
    resolve_target: ?WGPUTextureView = null,
    load_op: WGPULoadOp = .clear,
    store_op: WGPUStoreOp = .store,
    clear_value: WGPUColor = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
};

pub const WGPURenderPassDepthStencilAttachment = extern struct {
    view: ?WGPUTextureView = null,
    depth_load_op: WGPULoadOp = .clear,
    depth_store_op: WGPUStoreOp = .discard,
    depth_clear_value: f32 = 1.0,
    depth_read_only: WGPUBool = 0,
    stencil_load_op: WGPULoadOp = .clear,
    stencil_store_op: WGPUStoreOp = .discard,
    stencil_clear_value: u32 = 0,
    stencil_read_only: WGPUBool = 0,
};

pub const WGPURenderPassDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
    color_attachment_count: usize = 0,
    color_attachments: ?[*]const WGPURenderPassColorAttachment = null,
    depth_stencil_attachment: ?*const WGPURenderPassDepthStencilAttachment = null,
    occlusion_query_set: ?*opaque {} = null,
    timestamp_writes: ?*opaque {} = null,
};

pub const WGPUComputePassDescriptor = extern struct {
    next_in_chain: ?*const WGPUChainedStruct = null,
    label: WGPUStringView = .{},
    timestamp_writes: ?*opaque {} = null,
};

pub const WGPUTexelCopyTextureInfo = extern struct {
    texture: WGPUTexture,
    mip_level: u32 = 0,
    origin: WGPUOrigin3D = .{},
    aspect: u32 = 1,
};

pub const WGPUTexelCopyBufferLayout = extern struct {
    offset: u64 = 0,
    bytes_per_row: u32,
    rows_per_image: u32,
};

// C-ABI entrypoints (resolved when linking Emscripten emdawnwebgpu or wgpu-native)
pub extern "c" fn wgpuCreateInstance(descriptor: ?*const WGPUInstanceDescriptor) ?WGPUInstance;
pub extern "c" fn wgpuInstanceRelease(instance: WGPUInstance) void;
pub extern "c" fn wgpuInstanceCreateSurface(instance: WGPUInstance, descriptor: *const WGPUSurfaceDescriptor) ?WGPUSurface;
pub extern "c" fn wgpuSurfaceConfigure(surface: WGPUSurface, config: *const WGPUSurfaceConfiguration) void;
pub extern "c" fn wgpuSurfaceGetCurrentTexture(surface: WGPUSurface, surface_texture: *WGPUSurfaceTexture) void;
pub extern "c" fn wgpuSurfacePresent(surface: WGPUSurface) WGPUStatus;
pub extern "c" fn wgpuSurfaceRelease(surface: WGPUSurface) void;
pub extern "c" fn wgpuDeviceGetQueue(device: WGPUDevice) ?WGPUQueue;
pub extern "c" fn wgpuDeviceCreateBuffer(device: WGPUDevice, descriptor: *const WGPUBufferDescriptor) ?WGPUBuffer;
pub extern "c" fn wgpuDeviceCreateTexture(device: WGPUDevice, descriptor: *const WGPUTextureDescriptor) ?WGPUTexture;
pub extern "c" fn wgpuDeviceCreateSampler(device: WGPUDevice, descriptor: *const WGPUSamplerDescriptor) ?WGPUSampler;
pub extern "c" fn wgpuDeviceCreateShaderModule(device: WGPUDevice, descriptor: *const WGPUShaderModuleDescriptor) ?WGPUShaderModule;
pub extern "c" fn wgpuDeviceCreateCommandEncoder(device: WGPUDevice, descriptor: ?*const WGPUCommandEncoderDescriptor) ?WGPUCommandEncoder;
pub extern "c" fn wgpuDeviceRelease(device: WGPUDevice) void;
pub extern "c" fn wgpuQueueWriteBuffer(queue: WGPUQueue, buffer: WGPUBuffer, buffer_offset: u64, data: *const anyopaque, size: usize) void;
pub extern "c" fn wgpuQueueWriteTexture(queue: WGPUQueue, destination: *const WGPUTexelCopyTextureInfo, data: *const anyopaque, data_size: usize, data_layout: *const WGPUTexelCopyBufferLayout, write_size: *const WGPUExtent3D) void;
pub extern "c" fn wgpuQueueSubmit(queue: WGPUQueue, command_count: usize, commands: [*]const WGPUCommandBuffer) void;
pub extern "c" fn wgpuQueueRelease(queue: WGPUQueue) void;
pub extern "c" fn wgpuBufferRelease(buffer: WGPUBuffer) void;
pub extern "c" fn wgpuTextureCreateView(texture: WGPUTexture, descriptor: ?*const anyopaque) ?WGPUTextureView;
pub extern "c" fn wgpuTextureViewRelease(view: WGPUTextureView) void;
pub extern "c" fn wgpuTextureRelease(texture: WGPUTexture) void;
pub extern "c" fn wgpuSamplerRelease(sampler: WGPUSampler) void;
pub extern "c" fn wgpuShaderModuleRelease(shader_module: WGPUShaderModule) void;
pub extern "c" fn wgpuRenderPipelineRelease(pipeline: WGPURenderPipeline) void;
pub extern "c" fn wgpuComputePipelineRelease(pipeline: WGPUComputePipeline) void;
pub extern "c" fn wgpuCommandEncoderBeginRenderPass(encoder: WGPUCommandEncoder, descriptor: *const WGPURenderPassDescriptor) ?WGPURenderPassEncoder;
pub extern "c" fn wgpuCommandEncoderBeginComputePass(encoder: WGPUCommandEncoder, descriptor: ?*const WGPUComputePassDescriptor) ?WGPUComputePassEncoder;
pub extern "c" fn wgpuCommandEncoderPushDebugGroup(encoder: WGPUCommandEncoder, group_label: WGPUStringView) void;
pub extern "c" fn wgpuCommandEncoderPopDebugGroup(encoder: WGPUCommandEncoder) void;
pub extern "c" fn wgpuCommandEncoderFinish(encoder: WGPUCommandEncoder, descriptor: ?*const anyopaque) ?WGPUCommandBuffer;
pub extern "c" fn wgpuCommandEncoderRelease(encoder: WGPUCommandEncoder) void;
pub extern "c" fn wgpuCommandBufferRelease(command_buffer: WGPUCommandBuffer) void;
pub extern "c" fn wgpuRenderPassEncoderSetPipeline(encoder: WGPURenderPassEncoder, pipeline: WGPURenderPipeline) void;
pub extern "c" fn wgpuRenderPassEncoderSetViewport(encoder: WGPURenderPassEncoder, x: f32, y: f32, width: f32, height: f32, min_depth: f32, max_depth: f32) void;
pub extern "c" fn wgpuRenderPassEncoderSetScissorRect(encoder: WGPURenderPassEncoder, x: u32, y: u32, width: u32, height: u32) void;
pub extern "c" fn wgpuRenderPassEncoderSetStencilReference(encoder: WGPURenderPassEncoder, reference: u32) void;
pub extern "c" fn wgpuRenderPassEncoderSetVertexBuffer(encoder: WGPURenderPassEncoder, slot: u32, buffer: WGPUBuffer, offset: u64, size: u64) void;
pub extern "c" fn wgpuRenderPassEncoderSetIndexBuffer(encoder: WGPURenderPassEncoder, buffer: WGPUBuffer, format: WGPUIndexFormat, offset: u64, size: u64) void;
pub extern "c" fn wgpuRenderPassEncoderDraw(encoder: WGPURenderPassEncoder, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void;
pub extern "c" fn wgpuRenderPassEncoderDrawIndexed(encoder: WGPURenderPassEncoder, index_count: u32, instance_count: u32, first_index: u32, base_vertex: i32, first_instance: u32) void;
pub extern "c" fn wgpuRenderPassEncoderDrawIndirect(encoder: WGPURenderPassEncoder, indirect_buffer: WGPUBuffer, indirect_offset: u64) void;
pub extern "c" fn wgpuRenderPassEncoderDrawIndexedIndirect(encoder: WGPURenderPassEncoder, indirect_buffer: WGPUBuffer, indirect_offset: u64) void;
pub extern "c" fn wgpuRenderPassEncoderEnd(encoder: WGPURenderPassEncoder) void;
pub extern "c" fn wgpuRenderPassEncoderRelease(encoder: WGPURenderPassEncoder) void;
pub extern "c" fn wgpuComputePassEncoderSetPipeline(encoder: WGPUComputePassEncoder, pipeline: WGPUComputePipeline) void;
pub extern "c" fn wgpuComputePassEncoderDispatchWorkgroups(encoder: WGPUComputePassEncoder, workgroup_count_x: u32, workgroup_count_y: u32, workgroup_count_z: u32) void;
pub extern "c" fn wgpuComputePassEncoderDispatchWorkgroupsIndirect(encoder: WGPUComputePassEncoder, indirect_buffer: WGPUBuffer, indirect_offset: u64) void;
pub extern "c" fn wgpuComputePassEncoderEnd(encoder: WGPUComputePassEncoder) void;
pub extern "c" fn wgpuComputePassEncoderRelease(encoder: WGPUComputePassEncoder) void;

// Emscripten browser main loop C-ABI
pub const EmArgCallbackFunc = *const fn (arg: ?*anyopaque) callconv(.c) void;
pub extern "c" fn emscripten_set_main_loop_arg(func: EmArgCallbackFunc, arg: ?*anyopaque, fps: c_int, simulate_infinite_loop: c_int) void;
pub extern "c" fn emscripten_cancel_main_loop() void;
