//! Hand-curated, zero-`@cImport` C-ABI bindings for SDL 3.4.x (`Core`, `Video`, `Events`, `GPU`).
//!
//! Every enum, struct layout, padding byte, and function signature is verified
//! directly against official SDL 3.4.22 headers so Gamique stays immune to
//! Zig pre-1.0 C-translation churn.

const std = @import("std");

// ---------------------------------------------------------------------------
// Common SDL3 primitives & opaque handles
// ---------------------------------------------------------------------------

pub const InitFlags = u32;
pub const INIT_AUDIO: InitFlags = 0x0000_0010;
pub const INIT_VIDEO: InitFlags = 0x0000_0020;
pub const INIT_JOYSTICK: InitFlags = 0x0000_0200;
pub const INIT_HAPTIC: InitFlags = 0x0000_1000;
pub const INIT_GAMEPAD: InitFlags = 0x0000_2000;
pub const INIT_EVENTS: InitFlags = 0x0000_4000;

pub const WindowFlags = u64;
pub const WINDOW_FULLSCREEN: WindowFlags = 0x0000_0000_0000_0001;
pub const WINDOW_HIDDEN: WindowFlags = 0x0000_0000_0000_0008;
pub const WINDOW_BORDERLESS: WindowFlags = 0x0000_0000_0000_0010;
pub const WINDOW_RESIZABLE: WindowFlags = 0x0000_0000_0000_0020;
pub const WINDOW_MINIMIZED: WindowFlags = 0x0000_0000_0000_0040;
pub const WINDOW_MAXIMIZED: WindowFlags = 0x0000_0000_0000_0080;
pub const WINDOW_HIGH_PIXEL_DENSITY: WindowFlags = 0x0000_0000_0000_2000;

pub const PropertiesID = u32;
pub const WindowID = u32;
pub const KeyboardID = u32;
pub const MouseID = u32;
pub const JoystickID = u32;

pub const Window = opaque {};
pub const Cursor = opaque {};
pub const Gamepad = opaque {};
pub const GPUDevice = opaque {};
pub const GPUBuffer = opaque {};
pub const GPUTransferBuffer = opaque {};
pub const GPUTexture = opaque {};
pub const GPUSampler = opaque {};
pub const GPUShader = opaque {};
pub const GPUComputePipeline = opaque {};
pub const GPUGraphicsPipeline = opaque {};
pub const GPUCommandBuffer = opaque {};
pub const GPURenderPass = opaque {};
pub const GPUComputePass = opaque {};
pub const GPUCopyPass = opaque {};
pub const GPUFence = opaque {};

// ---------------------------------------------------------------------------
// Audio (verified against SDL_audio.h 3.4.22)
// ---------------------------------------------------------------------------

pub const AudioDeviceID = u32;
pub const AUDIO_DEVICE_DEFAULT_PLAYBACK: AudioDeviceID = 0xFFFF_FFFF;
pub const AUDIO_DEVICE_DEFAULT_RECORDING: AudioDeviceID = 0xFFFF_FFFE;

pub const AudioFormat = enum(c_int) {
    unknown = 0x0000,
    u8 = 0x0008,
    s8 = 0x8008,
    s16le = 0x8010,
    s16be = 0x9010,
    s32le = 0x8020,
    s32be = 0x9020,
    f32le = 0x8120,
    f32be = 0x9120,
    _,

    const native_endian = @import("builtin").cpu.arch.endian();
    pub const s16: AudioFormat = if (native_endian == .little) .s16le else .s16be;
    pub const s32: AudioFormat = if (native_endian == .little) .s32le else .s32be;
    pub const @"f32": AudioFormat = if (native_endian == .little) .f32le else .f32be;
};

pub const AudioSpec = extern struct {
    format: AudioFormat = .@"f32",
    channels: c_int = 2,
    freq: c_int = 48000,
};

pub const AudioStream = opaque {};
pub const AudioStreamCallback = *const fn (
    userdata: ?*anyopaque,
    stream: *AudioStream,
    additional_amount: c_int,
    total_amount: c_int,
) callconv(.c) void;

pub const FColor = extern struct {
    r: f32 = 0.0,
    g: f32 = 0.0,
    b: f32 = 0.0,
    a: f32 = 1.0,
};

pub const Rect = extern struct {
    x: c_int = 0,
    y: c_int = 0,
    w: c_int = 0,
    h: c_int = 0,
};

pub const Point = extern struct {
    x: c_int = 0,
    y: c_int = 0,
};

pub const SystemCursor = enum(c_int) {
    default = 0,
    text = 1,
    wait = 2,
    crosshair = 3,
    progress = 4,
    nwse_resize = 5,
    nesw_resize = 6,
    ew_resize = 7,
    ns_resize = 8,
    move = 9,
    not_allowed = 10,
    pointer = 11,
    nw_resize = 12,
    n_resize = 13,
    ne_resize = 14,
    e_resize = 15,
    se_resize = 16,
    s_resize = 17,
    sw_resize = 18,
    w_resize = 19,
    count = 20,
};

pub const HitTestResult = enum(c_int) {
    normal = 0,
    draggable = 1,
    resize_topleft = 2,
    resize_top = 3,
    resize_topright = 4,
    resize_right = 5,
    resize_bottomright = 6,
    resize_bottom = 7,
    resize_bottomleft = 8,
    resize_left = 9,
};

pub const HitTest = *const fn (
    win: *Window,
    area: *const Point,
    data: ?*anyopaque,
) callconv(.c) HitTestResult;

pub const DialogFileFilter = extern struct {
    name: [*:0]const u8,
    pattern: [*:0]const u8,
};

pub const DialogFileCallback = *const fn (
    userdata: ?*anyopaque,
    filelist: ?[*:null]const ?[*:0]const u8,
    filter: c_int,
) callconv(.c) void;

pub const FileDialogType = enum(c_int) {
    openfile = 0,
    savefile = 1,
    openfolder = 2,
};

pub const GamepadType = enum(c_int) {
    unknown = 0,
    standard = 1,
    xbox360 = 2,
    xboxone = 3,
    ps3 = 4,
    ps4 = 5,
    ps5 = 6,
    nintendo_switch_pro = 7,
    nintendo_switch_joycon_left = 8,
    nintendo_switch_joycon_right = 9,
    nintendo_switch_joycon_pair = 10,
    gamecube = 11,
    steam = 12,
    count = 13,
};

pub const GamepadButton = enum(c_int) {
    invalid = -1,
    south = 0,
    east = 1,
    west = 2,
    north = 3,
    back = 4,
    guide = 5,
    start = 6,
    left_stick = 7,
    right_stick = 8,
    left_shoulder = 9,
    right_shoulder = 10,
    dpad_up = 11,
    dpad_down = 12,
    dpad_left = 13,
    dpad_right = 14,
    misc1 = 15,
    right_paddle1 = 16,
    left_paddle1 = 17,
    right_paddle2 = 18,
    left_paddle2 = 19,
    touchpad = 20,
    misc2 = 21,
    misc3 = 22,
    misc4 = 23,
    misc5 = 24,
    misc6 = 25,
    count = 26,
};

pub const GamepadAxis = enum(c_int) {
    invalid = -1,
    leftx = 0,
    lefty = 1,
    rightx = 2,
    righty = 3,
    left_trigger = 4,
    right_trigger = 5,
    count = 6,
};

// ---------------------------------------------------------------------------
// Events (verified against SDL_events.h; sizeof(Event) == 128)
// ---------------------------------------------------------------------------

pub const EventType = enum(u32) {
    quit = 0x100,
    window_shown = 0x202,
    window_hidden = 0x203,
    window_resized = 0x206,
    window_pixel_size_changed = 0x207,
    window_minimized = 0x209,
    window_maximized = 0x20a,
    window_restored = 0x20b,
    window_focus_gained = 0x20e,
    window_focus_lost = 0x20f,
    window_close_requested = 0x210,
    window_display_changed = 0x213,
    window_display_scale_changed = 0x214,
    key_down = 0x300,
    key_up = 0x301,
    text_editing = 0x302,
    text_input = 0x303,
    mouse_motion = 0x400,
    mouse_button_down = 0x401,
    mouse_button_up = 0x402,
    mouse_wheel = 0x403,
    gamepad_axis_motion = 0x650,
    gamepad_button_down = 0x651,
    gamepad_button_up = 0x652,
    gamepad_added = 0x653,
    gamepad_removed = 0x654,
    gamepad_remapped = 0x655,
    clipboard_update = 0x900,
    drop_file = 0x1000,
    drop_text = 0x1001,
    drop_begin = 0x1002,
    drop_complete = 0x1003,
    drop_position = 0x1004,
    _,
};

pub const WindowEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    data1: i32,
    data2: i32,
};

pub const KeyboardEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    which: KeyboardID,
    scancode: u32,
    key: u32,
    mod: u16,
    raw: u16,
    down: bool,
    repeat: bool,
};

pub const MouseMotionEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    which: MouseID,
    state: u32,
    x: f32,
    y: f32,
    xrel: f32,
    yrel: f32,
};

pub const MouseButtonEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    which: MouseID,
    button: u8,
    down: bool,
    clicks: u8,
    padding: u8,
    x: f32,
    y: f32,
};

pub const MouseWheelEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    which: MouseID,
    x: f32,
    y: f32,
    direction: u32,
    mouse_x: f32,
    mouse_y: f32,
    integer_x: i32,
    integer_y: i32,
};

pub const TextEditingEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    text: ?[*:0]const u8,
    start: i32,
    length: i32,
};

pub const TextInputEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    text: ?[*:0]const u8,
};

pub const GamepadAxisEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    which: JoystickID,
    axis: u8,
    padding1: u8,
    padding2: u8,
    padding3: u8,
    value: i16,
    padding4: u16,
};

pub const GamepadButtonEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    which: JoystickID,
    button: u8,
    down: bool,
    padding1: u8,
    padding2: u8,
};

pub const GamepadDeviceEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    which: JoystickID,
};

pub const DropEvent = extern struct {
    type: u32,
    reserved: u32,
    timestamp: u64,
    windowID: WindowID,
    x: f32,
    y: f32,
    source: ?[*:0]const u8,
    data: ?[*:0]const u8,
};

pub const Event = extern union {
    type: u32,
    window: WindowEvent,
    key: KeyboardEvent,
    edit: TextEditingEvent,
    text: TextInputEvent,
    motion: MouseMotionEvent,
    button: MouseButtonEvent,
    wheel: MouseWheelEvent,
    gaxis: GamepadAxisEvent,
    gbutton: GamepadButtonEvent,
    gdevice: GamepadDeviceEvent,
    drop: DropEvent,
    padding: [128]u8,
};

comptime {
    std.debug.assert(@sizeOf(Event) == 128);
}

// ---------------------------------------------------------------------------
// SDL_GPU Enums & Bitflags (verified against SDL_gpu.h 3.4.22)
// ---------------------------------------------------------------------------

pub const GPUPrimitiveType = enum(c_int) {
    trianglelist = 0,
    trianglestrip = 1,
    linelist = 2,
    linestrip = 3,
    pointlist = 4,
};

pub const GPULoadOp = enum(c_int) {
    load = 0,
    clear = 1,
    dont_care = 2,
};

pub const GPUStoreOp = enum(c_int) {
    store = 0,
    dont_care = 1,
    resolve = 2,
    resolve_and_store = 3,
};

pub const GPUIndexElementSize = enum(c_int) {
    @"16bit" = 0,
    @"32bit" = 1,
};

pub const GPUTextureFormat = enum(c_int) {
    invalid = 0,
    a8_unorm = 1,
    r8_unorm = 2,
    r8g8_unorm = 3,
    r8g8b8a8_unorm = 4,
    r16_unorm = 5,
    r16g16_unorm = 6,
    r16g16b16a16_unorm = 7,
    r10g10b10a2_unorm = 8,
    b5g6r5_unorm = 9,
    b5g5r5a1_unorm = 10,
    b4g4r4a4_unorm = 11,
    b8g8r8a8_unorm = 12,
    // Compressed unsigned normalized formats
    bc5_rg_unorm = 17,
    bc7_rgba_unorm = 18,
    // ... snorm & float formats follow SDL_gpu.h exact ordinals:
    r16g16_float = 28,
    r16g16b16a16_float = 29,
    r32_float = 30,
    r32g32_float = 31,
    r32g32b32a32_float = 32,
    r16_uint = 37,
    r32_uint = 40,
    r8g8b8a8_unorm_srgb = 52,
    b8g8r8a8_unorm_srgb = 53,
    bc7_rgba_unorm_srgb = 57,
    d16_unorm = 58,
    d24_unorm = 59,
    d32_float = 60,
    d24_unorm_s8_uint = 61,
    d32_float_s8_uint = 62,
    // Compressed ASTC formats
    astc_4x4_unorm = 63,
    astc_6x6_unorm = 67,
    astc_8x8_unorm = 70,
    astc_4x4_unorm_srgb = 77,
    _,
};

pub const GPUTextureUsageFlags = u32;
pub const GPU_TEXTUREUSAGE_SAMPLER: GPUTextureUsageFlags = 1 << 0;
pub const GPU_TEXTUREUSAGE_COLOR_TARGET: GPUTextureUsageFlags = 1 << 1;
pub const GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET: GPUTextureUsageFlags = 1 << 2;
pub const GPU_TEXTUREUSAGE_GRAPHICS_STORAGE_READ: GPUTextureUsageFlags = 1 << 3;
pub const GPU_TEXTUREUSAGE_COMPUTE_STORAGE_READ: GPUTextureUsageFlags = 1 << 4;
pub const GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE: GPUTextureUsageFlags = 1 << 5;
pub const GPU_TEXTUREUSAGE_COMPUTE_STORAGE_SIMULTANEOUS_READ_WRITE: GPUTextureUsageFlags = 1 << 6;

pub const GPUTextureType = enum(c_int) {
    @"2d" = 0,
    @"2d_array" = 1,
    @"3d" = 2,
    cube = 3,
    cube_array = 4,
};

pub const GPUSampleCount = enum(c_int) {
    @"1" = 0,
    @"2" = 1,
    @"4" = 2,
    @"8" = 3,
};

pub const GPUBufferUsageFlags = u32;
pub const GPU_BUFFERUSAGE_VERTEX: GPUBufferUsageFlags = 1 << 0;
pub const GPU_BUFFERUSAGE_INDEX: GPUBufferUsageFlags = 1 << 1;
pub const GPU_BUFFERUSAGE_INDIRECT: GPUBufferUsageFlags = 1 << 2;
pub const GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ: GPUBufferUsageFlags = 1 << 3;
pub const GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ: GPUBufferUsageFlags = 1 << 4;
pub const GPU_BUFFERUSAGE_COMPUTE_STORAGE_WRITE: GPUBufferUsageFlags = 1 << 5;

pub const GPUTransferBufferUsage = enum(c_int) {
    upload = 0,
    download = 1,
};

pub const GPUShaderStage = enum(c_int) {
    vertex = 0,
    fragment = 1,
};

pub const GPUShaderFormat = u32;
pub const GPU_SHADERFORMAT_INVALID: GPUShaderFormat = 0;
pub const GPU_SHADERFORMAT_PRIVATE: GPUShaderFormat = 1 << 0;
pub const GPU_SHADERFORMAT_SPIRV: GPUShaderFormat = 1 << 1;
pub const GPU_SHADERFORMAT_DXBC: GPUShaderFormat = 1 << 2;
pub const GPU_SHADERFORMAT_DXIL: GPUShaderFormat = 1 << 3;
pub const GPU_SHADERFORMAT_MSL: GPUShaderFormat = 1 << 4;
pub const GPU_SHADERFORMAT_METALLIB: GPUShaderFormat = 1 << 5;

pub const GPUVertexElementFormat = enum(c_int) {
    invalid = 0,
    int = 1,
    int2 = 2,
    int3 = 3,
    int4 = 4,
    uint = 5,
    uint2 = 6,
    uint3 = 7,
    uint4 = 8,
    float = 9,
    float2 = 10,
    float3 = 11,
    float4 = 12,
    byte2 = 13,
    byte4 = 14,
    ubyte2 = 15,
    ubyte4 = 16,
    byte2_norm = 17,
    byte4_norm = 18,
    ubyte2_norm = 19,
    ubyte4_norm = 20,
    short2 = 21,
    short4 = 22,
    ushort2 = 23,
    ushort4 = 24,
    short2_norm = 25,
    short4_norm = 26,
    ushort2_norm = 27,
    ushort4_norm = 28,
    half2 = 29,
    half4 = 30,
};

pub const GPUVertexInputRate = enum(c_int) {
    vertex = 0,
    instance = 1,
};

pub const GPUFillMode = enum(c_int) {
    fill = 0,
    line = 1,
};

pub const GPUCullMode = enum(c_int) {
    none = 0,
    front = 1,
    back = 2,
};

pub const GPUFrontFace = enum(c_int) {
    counter_clockwise = 0,
    clockwise = 1,
};

pub const GPUCompareOp = enum(c_int) {
    invalid = 0,
    never = 1,
    less = 2,
    equal = 3,
    less_or_equal = 4,
    greater = 5,
    not_equal = 6,
    greater_or_equal = 7,
    always = 8,
};

pub const GPUStencilOp = enum(c_int) {
    invalid = 0,
    keep = 1,
    zero = 2,
    replace = 3,
    increment_and_clamp = 4,
    decrement_and_clamp = 5,
    invert = 6,
    increment_and_wrap = 7,
    decrement_and_wrap = 8,
};

pub const GPUBlendOp = enum(c_int) {
    invalid = 0,
    add = 1,
    subtract = 2,
    reverse_subtract = 3,
    min = 4,
    max = 5,
};

pub const GPUBlendFactor = enum(c_int) {
    invalid = 0,
    zero = 1,
    one = 2,
    src_color = 3,
    one_minus_src_color = 4,
    dst_color = 5,
    one_minus_dst_color = 6,
    src_alpha = 7,
    one_minus_src_alpha = 8,
    dst_alpha = 9,
    one_minus_dst_alpha = 10,
    constant_color = 11,
    one_minus_constant_color = 12,
    src_alpha_saturate = 13,
};

pub const GPUColorComponentFlags = u8;
pub const GPU_COLORCOMPONENT_R: GPUColorComponentFlags = 1 << 0;
pub const GPU_COLORCOMPONENT_G: GPUColorComponentFlags = 1 << 1;
pub const GPU_COLORCOMPONENT_B: GPUColorComponentFlags = 1 << 2;
pub const GPU_COLORCOMPONENT_A: GPUColorComponentFlags = 1 << 3;
pub const GPU_COLORCOMPONENT_ALL: GPUColorComponentFlags = 0x0F;

pub const GPUFilter = enum(c_int) {
    nearest = 0,
    linear = 1,
};

pub const GPUSamplerMipmapMode = enum(c_int) {
    nearest = 0,
    linear = 1,
};

pub const GPUSamplerAddressMode = enum(c_int) {
    repeat = 0,
    mirrored_repeat = 1,
    clamp_to_edge = 2,
};

pub const GPUPresentMode = enum(c_int) {
    vsync = 0,
    immediate = 1,
    mailbox = 2,
};

pub const GPUSwapchainComposition = enum(c_int) {
    sdr = 0,
    sdr_linear = 1,
    hdr_extended_linear = 2,
    hdr10_st2084 = 3,
};

// ---------------------------------------------------------------------------
// SDL_GPU Structs (verified field-for-field against SDL_gpu.h 3.4.22)
// ---------------------------------------------------------------------------

pub const GPUViewport = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,
    min_depth: f32 = 0.0,
    max_depth: f32 = 1.0,
};

pub const GPUTextureTransferInfo = extern struct {
    transfer_buffer: *GPUTransferBuffer,
    offset: u32 = 0,
    pixels_per_row: u32 = 0,
    rows_per_layer: u32 = 0,
};

pub const GPUTransferBufferLocation = extern struct {
    transfer_buffer: *GPUTransferBuffer,
    offset: u32 = 0,
};

pub const GPUTextureRegion = extern struct {
    texture: *GPUTexture,
    mip_level: u32 = 0,
    layer: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    z: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    d: u32 = 1,
};

pub const GPUBufferRegion = extern struct {
    buffer: *GPUBuffer,
    offset: u32 = 0,
    size: u32 = 0,
};

pub const GPUSamplerCreateInfo = extern struct {
    min_filter: GPUFilter = .linear,
    mag_filter: GPUFilter = .linear,
    mipmap_mode: GPUSamplerMipmapMode = .linear,
    address_mode_u: GPUSamplerAddressMode = .clamp_to_edge,
    address_mode_v: GPUSamplerAddressMode = .clamp_to_edge,
    address_mode_w: GPUSamplerAddressMode = .clamp_to_edge,
    mip_lod_bias: f32 = 0.0,
    max_anisotropy: f32 = 1.0,
    compare_op: GPUCompareOp = .invalid,
    min_lod: f32 = 0.0,
    max_lod: f32 = 1000.0,
    enable_anisotropy: bool = false,
    enable_compare: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    props: PropertiesID = 0,
};

pub const GPUVertexBufferDescription = extern struct {
    slot: u32 = 0,
    pitch: u32 = 0,
    input_rate: GPUVertexInputRate = .vertex,
    instance_step_rate: u32 = 0,
};

pub const GPUVertexAttribute = extern struct {
    location: u32 = 0,
    buffer_slot: u32 = 0,
    format: GPUVertexElementFormat = .float3,
    offset: u32 = 0,
};

pub const GPUVertexInputState = extern struct {
    vertex_buffer_descriptions: ?[*]const GPUVertexBufferDescription = null,
    num_vertex_buffers: u32 = 0,
    vertex_attributes: ?[*]const GPUVertexAttribute = null,
    num_vertex_attributes: u32 = 0,
};

pub const GPUStencilOpState = extern struct {
    fail_op: GPUStencilOp = .keep,
    pass_op: GPUStencilOp = .keep,
    depth_fail_op: GPUStencilOp = .keep,
    compare_op: GPUCompareOp = .always,
};

pub const GPUColorTargetBlendState = extern struct {
    src_color_blendfactor: GPUBlendFactor = .one,
    dst_color_blendfactor: GPUBlendFactor = .zero,
    color_blend_op: GPUBlendOp = .add,
    src_alpha_blendfactor: GPUBlendFactor = .one,
    dst_alpha_blendfactor: GPUBlendFactor = .zero,
    alpha_blend_op: GPUBlendOp = .add,
    color_write_mask: GPUColorComponentFlags = GPU_COLORCOMPONENT_ALL,
    enable_blend: bool = false,
    enable_color_write_mask: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
};

pub const GPUShaderCreateInfo = extern struct {
    code_size: usize,
    code: [*]const u8,
    entrypoint: [*:0]const u8,
    format: GPUShaderFormat,
    stage: GPUShaderStage,
    num_samplers: u32 = 0,
    num_storage_textures: u32 = 0,
    num_storage_buffers: u32 = 0,
    num_uniform_buffers: u32 = 0,
    props: PropertiesID = 0,
};

pub const GPUTextureCreateInfo = extern struct {
    type: GPUTextureType = .@"2d",
    format: GPUTextureFormat = .r8g8b8a8_unorm,
    usage: GPUTextureUsageFlags = GPU_TEXTUREUSAGE_SAMPLER,
    width: u32 = 1,
    height: u32 = 1,
    layer_count_or_depth: u32 = 1,
    num_levels: u32 = 1,
    sample_count: GPUSampleCount = .@"1",
    props: PropertiesID = 0,
};

pub const GPUBufferCreateInfo = extern struct {
    usage: GPUBufferUsageFlags,
    size: u32,
    props: PropertiesID = 0,
};

pub const GPUTransferBufferCreateInfo = extern struct {
    usage: GPUTransferBufferUsage = .upload,
    size: u32,
    props: PropertiesID = 0,
};

pub const GPURasterizerState = extern struct {
    fill_mode: GPUFillMode = .fill,
    cull_mode: GPUCullMode = .none,
    front_face: GPUFrontFace = .counter_clockwise,
    depth_bias_constant_factor: f32 = 0.0,
    depth_bias_clamp: f32 = 0.0,
    depth_bias_slope_factor: f32 = 0.0,
    enable_depth_bias: bool = false,
    enable_depth_clip: bool = true,
    padding1: u8 = 0,
    padding2: u8 = 0,
};

pub const GPUMultisampleState = extern struct {
    sample_count: GPUSampleCount = .@"1",
    sample_mask: u32 = 0,
    enable_mask: bool = false,
    enable_alpha_to_coverage: bool = false,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const GPUDepthStencilState = extern struct {
    compare_op: GPUCompareOp = .less,
    back_stencil_state: GPUStencilOpState = .{},
    front_stencil_state: GPUStencilOpState = .{},
    compare_mask: u8 = 0,
    write_mask: u8 = 0,
    enable_depth_test: bool = false,
    enable_depth_write: bool = false,
    enable_stencil_test: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const GPUColorTargetDescription = extern struct {
    format: GPUTextureFormat,
    blend_state: GPUColorTargetBlendState = .{},
};

pub const GPUGraphicsPipelineTargetInfo = extern struct {
    color_target_descriptions: ?[*]const GPUColorTargetDescription = null,
    num_color_targets: u32 = 0,
    depth_stencil_format: GPUTextureFormat = .invalid,
    has_depth_stencil_target: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const GPUGraphicsPipelineCreateInfo = extern struct {
    vertex_shader: *GPUShader,
    fragment_shader: *GPUShader,
    vertex_input_state: GPUVertexInputState = .{},
    primitive_type: GPUPrimitiveType = .trianglelist,
    rasterizer_state: GPURasterizerState = .{},
    multisample_state: GPUMultisampleState = .{},
    depth_stencil_state: GPUDepthStencilState = .{},
    target_info: GPUGraphicsPipelineTargetInfo = .{},
    props: PropertiesID = 0,
};

pub const GPUComputePipelineCreateInfo = extern struct {
    code_size: usize,
    code: [*]const u8,
    entrypoint: [*:0]const u8,
    format: GPUShaderFormat,
    num_samplers: u32 = 0,
    num_readonly_storage_textures: u32 = 0,
    num_readonly_storage_buffers: u32 = 0,
    num_readwrite_storage_textures: u32 = 0,
    num_readwrite_storage_buffers: u32 = 0,
    num_uniform_buffers: u32 = 0,
    threadcount_x: u32 = 1,
    threadcount_y: u32 = 1,
    threadcount_z: u32 = 1,
    props: PropertiesID = 0,
};

pub const GPUColorTargetInfo = extern struct {
    texture: *GPUTexture,
    mip_level: u32 = 0,
    layer_or_depth_plane: u32 = 0,
    clear_color: FColor = .{},
    load_op: GPULoadOp = .clear,
    store_op: GPUStoreOp = .store,
    resolve_texture: ?*GPUTexture = null,
    resolve_mip_level: u32 = 0,
    resolve_layer: u32 = 0,
    cycle: bool = false,
    cycle_resolve_texture: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
};

pub const GPUDepthStencilTargetInfo = extern struct {
    texture: *GPUTexture,
    clear_depth: f32 = 1.0,
    load_op: GPULoadOp = .clear,
    store_op: GPUStoreOp = .dont_care,
    stencil_load_op: GPULoadOp = .dont_care,
    stencil_store_op: GPUStoreOp = .dont_care,
    cycle: bool = true,
    clear_stencil: u8 = 0,
    mip_level: u8 = 0,
    layer: u8 = 0,
};

pub const GPUBufferBinding = extern struct {
    buffer: *GPUBuffer,
    offset: u32 = 0,
};

pub const GPUTextureSamplerBinding = extern struct {
    texture: *GPUTexture,
    sampler: *GPUSampler,
};

pub const GPUStorageBufferReadWriteBinding = extern struct {
    buffer: *GPUBuffer,
    cycle: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const GPUStorageTextureReadWriteBinding = extern struct {
    texture: *GPUTexture,
    mip_level: u32 = 0,
    layer: u32 = 0,
    cycle: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const GPUIndirectDrawCommand = extern struct {
    num_vertices: u32 = 0,
    num_instances: u32 = 0,
    first_vertex: u32 = 0,
    first_instance: u32 = 0,
};

pub const GPUIndexedIndirectDrawCommand = extern struct {
    num_indices: u32 = 0,
    num_instances: u32 = 0,
    first_index: u32 = 0,
    vertex_offset: i32 = 0,
    first_instance: u32 = 0,
};

pub const GPUIndirectDispatchCommand = extern struct {
    groupcount_x: u32 = 0,
    groupcount_y: u32 = 0,
    groupcount_z: u32 = 0,
};

// ---------------------------------------------------------------------------
// Extern C Functions (lazily resolved by Zig only when referenced)
// ---------------------------------------------------------------------------

pub extern "c" fn SDL_Init(flags: InitFlags) bool;
pub extern "c" fn SDL_InitSubSystem(flags: InitFlags) bool;
pub extern "c" fn SDL_QuitSubSystem(flags: InitFlags) void;
pub extern "c" fn SDL_WasInit(flags: InitFlags) InitFlags;
pub extern "c" fn SDL_Quit() void;
pub extern "c" fn SDL_free(mem: ?*anyopaque) void;
pub extern "c" fn SDL_GetError() [*:0]const u8;
pub extern "c" fn SDL_SetAppMetadata(appname: ?[*:0]const u8, appversion: ?[*:0]const u8, appidentifier: ?[*:0]const u8) bool;

pub extern "c" fn SDL_CreateWindow(title: [*:0]const u8, w: c_int, h: c_int, flags: WindowFlags) ?*Window;
pub extern "c" fn SDL_DestroyWindow(window: *Window) void;
pub extern "c" fn SDL_GetWindowID(window: *Window) WindowID;
pub extern "c" fn SDL_SetWindowTitle(window: *Window, title: [*:0]const u8) bool;
pub extern "c" fn SDL_GetWindowSize(window: *Window, w: *c_int, h: *c_int) bool;
pub extern "c" fn SDL_GetWindowSizeInPixels(window: *Window, w: *c_int, h: *c_int) bool;
pub extern "c" fn SDL_GetWindowPixelDensity(window: *Window) f32;
pub extern "c" fn SDL_GetWindowDisplayScale(window: *Window) f32;
pub extern "c" fn SDL_SetWindowHitTest(window: *Window, callback: ?HitTest, callback_data: ?*anyopaque) bool;
pub extern "c" fn SDL_PollEvent(event: *Event) bool;

// Text input / IME
pub extern "c" fn SDL_StartTextInput(window: *Window) bool;
pub extern "c" fn SDL_StopTextInput(window: *Window) bool;
pub extern "c" fn SDL_TextInputActive(window: *Window) bool;
pub extern "c" fn SDL_SetTextInputArea(window: *Window, rect: ?*const Rect, cursor: c_int) bool;

// Clipboard
pub extern "c" fn SDL_SetClipboardText(text: [*:0]const u8) bool;
pub extern "c" fn SDL_GetClipboardText() ?[*:0]u8;
pub extern "c" fn SDL_HasClipboardText() bool;

// Cursors & mouse capture / relative mode
pub extern "c" fn SDL_CreateSystemCursor(id: SystemCursor) ?*Cursor;
pub extern "c" fn SDL_SetCursor(cursor: ?*Cursor) bool;
pub extern "c" fn SDL_DestroyCursor(cursor: *Cursor) void;
pub extern "c" fn SDL_SetWindowRelativeMouseMode(window: *Window, enabled: bool) bool;
pub extern "c" fn SDL_GetWindowRelativeMouseMode(window: *Window) bool;
pub extern "c" fn SDL_CaptureMouse(enabled: bool) bool;

// Native file dialogs
pub extern "c" fn SDL_ShowOpenFileDialog(
    callback: DialogFileCallback,
    userdata: ?*anyopaque,
    window: ?*Window,
    filters: ?[*]const DialogFileFilter,
    nfilters: c_int,
    default_location: ?[*:0]const u8,
    allow_many: bool,
) void;
pub extern "c" fn SDL_ShowSaveFileDialog(
    callback: DialogFileCallback,
    userdata: ?*anyopaque,
    window: ?*Window,
    filters: ?[*]const DialogFileFilter,
    nfilters: c_int,
    default_location: ?[*:0]const u8,
) void;
pub extern "c" fn SDL_ShowOpenFolderDialog(
    callback: DialogFileCallback,
    userdata: ?*anyopaque,
    window: ?*Window,
    default_location: ?[*:0]const u8,
    allow_many: bool,
) void;

// Gamepads & haptics
pub extern "c" fn SDL_GetGamepads(count: *c_int) ?[*]JoystickID;
pub extern "c" fn SDL_IsGamepad(instance_id: JoystickID) bool;
pub extern "c" fn SDL_OpenGamepad(instance_id: JoystickID) ?*Gamepad;
pub extern "c" fn SDL_CloseGamepad(gamepad: *Gamepad) void;
pub extern "c" fn SDL_GetGamepadID(gamepad: *Gamepad) JoystickID;
pub extern "c" fn SDL_GetGamepadName(gamepad: *Gamepad) ?[*:0]const u8;
pub extern "c" fn SDL_GetGamepadButton(gamepad: *Gamepad, button: GamepadButton) bool;
pub extern "c" fn SDL_GetGamepadAxis(gamepad: *Gamepad, axis: GamepadAxis) i16;
pub extern "c" fn SDL_RumbleGamepad(gamepad: *Gamepad, low_frequency_rumble: u16, high_frequency_rumble: u16, duration_ms: u32) bool;
pub extern "c" fn SDL_RumbleGamepadTriggers(gamepad: *Gamepad, left_rumble: u16, right_rumble: u16, duration_ms: u32) bool;

// SDL_GPU
pub extern "c" fn SDL_CreateGPUDevice(format_flags: GPUShaderFormat, debug_mode: bool, name: ?[*:0]const u8) ?*GPUDevice;
pub extern "c" fn SDL_DestroyGPUDevice(device: *GPUDevice) void;
pub extern "c" fn SDL_GetGPUDeviceDriver(device: *GPUDevice) ?[*:0]const u8;
pub extern "c" fn SDL_GetGPUShaderFormats(device: *GPUDevice) GPUShaderFormat;
pub extern "c" fn SDL_GPUTextureSupportsFormat(device: *GPUDevice, format: GPUTextureFormat, tex_type: GPUTextureType, usage: GPUTextureUsageFlags) bool;
pub extern "c" fn SDL_GPUTextureSupportsSampleCount(device: *GPUDevice, format: GPUTextureFormat, sample_count: GPUSampleCount) bool;

pub extern "c" fn SDL_SetGPUBufferName(device: *GPUDevice, buffer: *GPUBuffer, text: [*:0]const u8) void;
pub extern "c" fn SDL_SetGPUTextureName(device: *GPUDevice, texture: *GPUTexture, text: [*:0]const u8) void;
pub extern "c" fn SDL_InsertGPUDebugLabel(command_buffer: *GPUCommandBuffer, text: [*:0]const u8) void;
pub extern "c" fn SDL_PushGPUDebugGroup(command_buffer: *GPUCommandBuffer, name: [*:0]const u8) void;
pub extern "c" fn SDL_PopGPUDebugGroup(command_buffer: *GPUCommandBuffer) void;

pub extern "c" fn SDL_ClaimWindowForGPUDevice(device: *GPUDevice, window: *Window) bool;
pub extern "c" fn SDL_ReleaseWindowFromGPUDevice(device: *GPUDevice, window: *Window) void;
pub extern "c" fn SDL_WindowSupportsGPUPresentMode(device: *GPUDevice, window: *Window, present_mode: GPUPresentMode) bool;
pub extern "c" fn SDL_SetGPUSwapchainParameters(device: *GPUDevice, window: *Window, swapchain_composition: GPUSwapchainComposition, present_mode: GPUPresentMode) bool;
pub extern "c" fn SDL_GetGPUSwapchainTextureFormat(device: *GPUDevice, window: *Window) GPUTextureFormat;

pub extern "c" fn SDL_CreateGPUShader(device: *GPUDevice, createinfo: *const GPUShaderCreateInfo) ?*GPUShader;
pub extern "c" fn SDL_ReleaseGPUShader(device: *GPUDevice, shader: *GPUShader) void;
pub extern "c" fn SDL_CreateGPUGraphicsPipeline(device: *GPUDevice, createinfo: *const GPUGraphicsPipelineCreateInfo) ?*GPUGraphicsPipeline;
pub extern "c" fn SDL_ReleaseGPUGraphicsPipeline(device: *GPUDevice, pipeline: *GPUGraphicsPipeline) void;
pub extern "c" fn SDL_CreateGPUComputePipeline(device: *GPUDevice, createinfo: *const GPUComputePipelineCreateInfo) ?*GPUComputePipeline;
pub extern "c" fn SDL_ReleaseGPUComputePipeline(device: *GPUDevice, pipeline: *GPUComputePipeline) void;

pub extern "c" fn SDL_CreateGPUBuffer(device: *GPUDevice, createinfo: *const GPUBufferCreateInfo) ?*GPUBuffer;
pub extern "c" fn SDL_ReleaseGPUBuffer(device: *GPUDevice, buffer: *GPUBuffer) void;
pub extern "c" fn SDL_CreateGPUTransferBuffer(device: *GPUDevice, createinfo: *const GPUTransferBufferCreateInfo) ?*GPUTransferBuffer;
pub extern "c" fn SDL_ReleaseGPUTransferBuffer(device: *GPUDevice, transfer_buffer: *GPUTransferBuffer) void;
pub extern "c" fn SDL_MapGPUTransferBuffer(device: *GPUDevice, transfer_buffer: *GPUTransferBuffer, cycle: bool) ?*anyopaque;
pub extern "c" fn SDL_UnmapGPUTransferBuffer(device: *GPUDevice, transfer_buffer: *GPUTransferBuffer) void;

pub extern "c" fn SDL_CreateGPUTexture(device: *GPUDevice, createinfo: *const GPUTextureCreateInfo) ?*GPUTexture;
pub extern "c" fn SDL_ReleaseGPUTexture(device: *GPUDevice, texture: *GPUTexture) void;
pub extern "c" fn SDL_CreateGPUSampler(device: *GPUDevice, createinfo: *const GPUSamplerCreateInfo) ?*GPUSampler;
pub extern "c" fn SDL_ReleaseGPUSampler(device: *GPUDevice, sampler: *GPUSampler) void;

pub extern "c" fn SDL_AcquireGPUCommandBuffer(device: *GPUDevice) ?*GPUCommandBuffer;
pub extern "c" fn SDL_WaitAndAcquireGPUSwapchainTexture(
    command_buffer: *GPUCommandBuffer,
    window: *Window,
    swapchain_texture: *?*GPUTexture,
    swapchain_texture_width: ?*u32,
    swapchain_texture_height: ?*u32,
) bool;
pub extern "c" fn SDL_SubmitGPUCommandBuffer(command_buffer: *GPUCommandBuffer) bool;
pub extern "c" fn SDL_SubmitGPUCommandBufferAndAcquireFence(command_buffer: *GPUCommandBuffer) ?*GPUFence;
pub extern "c" fn SDL_CancelGPUCommandBuffer(command_buffer: *GPUCommandBuffer) bool;
pub extern "c" fn SDL_WaitForGPUIdle(device: *GPUDevice) bool;
pub extern "c" fn SDL_WaitForGPUFences(device: *GPUDevice, wait_all: bool, fences: [*]const *GPUFence, num_fences: u32) bool;
pub extern "c" fn SDL_QueryGPUFence(device: *GPUDevice, fence: *GPUFence) bool;
pub extern "c" fn SDL_ReleaseGPUFence(device: *GPUDevice, fence: *GPUFence) void;

pub extern "c" fn SDL_BeginGPUCopyPass(command_buffer: *GPUCommandBuffer) ?*GPUCopyPass;
pub extern "c" fn SDL_UploadToGPUBuffer(copy_pass: *GPUCopyPass, source: *const GPUTransferBufferLocation, destination: *const GPUBufferRegion, cycle: bool) void;
pub extern "c" fn SDL_UploadToGPUTexture(copy_pass: *GPUCopyPass, source: *const GPUTextureTransferInfo, destination: *const GPUTextureRegion, cycle: bool) void;
pub extern "c" fn SDL_DownloadFromGPUTexture(copy_pass: *GPUCopyPass, source: *const GPUTextureRegion, destination: *const GPUTextureTransferInfo) void;
pub extern "c" fn SDL_DownloadFromGPUBuffer(copy_pass: *GPUCopyPass, source: *const GPUBufferRegion, destination: *const GPUTransferBufferLocation) void;
pub extern "c" fn SDL_EndGPUCopyPass(copy_pass: *GPUCopyPass) void;

pub extern "c" fn SDL_BeginGPURenderPass(
    command_buffer: *GPUCommandBuffer,
    color_target_infos: ?[*]const GPUColorTargetInfo,
    num_color_targets: u32,
    depth_stencil_target_info: ?*const GPUDepthStencilTargetInfo,
) ?*GPURenderPass;
pub extern "c" fn SDL_BindGPUGraphicsPipeline(render_pass: *GPURenderPass, pipeline: *GPUGraphicsPipeline) void;
pub extern "c" fn SDL_SetGPUViewport(render_pass: *GPURenderPass, viewport: *const GPUViewport) void;
pub extern "c" fn SDL_SetGPUScissor(render_pass: *GPURenderPass, scissor: *const Rect) void;
pub extern "c" fn SDL_SetGPUStencilReference(render_pass: *GPURenderPass, reference: u8) void;
pub extern "c" fn SDL_BindGPUVertexBuffers(render_pass: *GPURenderPass, first_slot: u32, bindings: [*]const GPUBufferBinding, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUIndexBuffer(render_pass: *GPURenderPass, binding: *const GPUBufferBinding, index_element_size: GPUIndexElementSize) void;
pub extern "c" fn SDL_BindGPUVertexSamplers(render_pass: *GPURenderPass, first_slot: u32, bindings: [*]const GPUTextureSamplerBinding, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUVertexStorageTextures(render_pass: *GPURenderPass, first_slot: u32, storage_textures: [*]const *GPUTexture, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUVertexStorageBuffers(render_pass: *GPURenderPass, first_slot: u32, storage_buffers: [*]const *GPUBuffer, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUFragmentSamplers(render_pass: *GPURenderPass, first_slot: u32, bindings: [*]const GPUTextureSamplerBinding, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUFragmentStorageTextures(render_pass: *GPURenderPass, first_slot: u32, storage_textures: [*]const *GPUTexture, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUFragmentStorageBuffers(render_pass: *GPURenderPass, first_slot: u32, storage_buffers: [*]const *GPUBuffer, num_bindings: u32) void;
pub extern "c" fn SDL_PushGPUVertexUniformData(command_buffer: *GPUCommandBuffer, slot_index: u32, data: *const anyopaque, length: u32) void;
pub extern "c" fn SDL_PushGPUFragmentUniformData(command_buffer: *GPUCommandBuffer, slot_index: u32, data: *const anyopaque, length: u32) void;
pub extern "c" fn SDL_PushGPUComputeUniformData(command_buffer: *GPUCommandBuffer, slot_index: u32, data: *const anyopaque, length: u32) void;
pub extern "c" fn SDL_DrawGPUPrimitives(render_pass: *GPURenderPass, num_vertices: u32, num_instances: u32, first_vertex: u32, first_instance: u32) void;
pub extern "c" fn SDL_DrawGPUIndexedPrimitives(render_pass: *GPURenderPass, num_indices: u32, num_instances: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void;
pub extern "c" fn SDL_DrawGPUPrimitivesIndirect(render_pass: *GPURenderPass, buffer: *GPUBuffer, offset: u32, draw_count: u32) void;
pub extern "c" fn SDL_DrawGPUIndexedPrimitivesIndirect(render_pass: *GPURenderPass, buffer: *GPUBuffer, offset: u32, draw_count: u32) void;
pub extern "c" fn SDL_EndGPURenderPass(render_pass: *GPURenderPass) void;

pub extern "c" fn SDL_BeginGPUComputePass(
    command_buffer: *GPUCommandBuffer,
    storage_texture_bindings: ?[*]const GPUStorageTextureReadWriteBinding,
    num_storage_texture_bindings: u32,
    storage_buffer_bindings: ?[*]const GPUStorageBufferReadWriteBinding,
    num_storage_buffer_bindings: u32,
) ?*GPUComputePass;
pub extern "c" fn SDL_BindGPUComputePipeline(compute_pass: *GPUComputePass, pipeline: *GPUComputePipeline) void;
pub extern "c" fn SDL_BindGPUComputeSamplers(compute_pass: *GPUComputePass, first_slot: u32, bindings: [*]const GPUTextureSamplerBinding, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUComputeStorageTextures(compute_pass: *GPUComputePass, first_slot: u32, storage_textures: [*]const *GPUTexture, num_bindings: u32) void;
pub extern "c" fn SDL_BindGPUComputeStorageBuffers(compute_pass: *GPUComputePass, first_slot: u32, storage_buffers: [*]const *GPUBuffer, num_bindings: u32) void;
pub extern "c" fn SDL_DispatchGPUCompute(compute_pass: *GPUComputePass, groupcount_x: u32, groupcount_y: u32, groupcount_z: u32) void;
pub extern "c" fn SDL_DispatchGPUComputeIndirect(compute_pass: *GPUComputePass, buffer: *GPUBuffer, offset: u32) void;
pub extern "c" fn SDL_EndGPUComputePass(compute_pass: *GPUComputePass) void;
pub extern "c" fn SDL_GenerateMipmapsForGPUTexture(command_buffer: *GPUCommandBuffer, texture: *GPUTexture) void;

// SDL_Audio
pub extern "c" fn SDL_OpenAudioDeviceStream(
    devid: AudioDeviceID,
    spec: ?*const AudioSpec,
    callback: ?AudioStreamCallback,
    userdata: ?*anyopaque,
) ?*AudioStream;
pub extern "c" fn SDL_CreateAudioStream(src_spec: ?*const AudioSpec, dst_spec: ?*const AudioSpec) ?*AudioStream;
pub extern "c" fn SDL_DestroyAudioStream(stream: *AudioStream) void;
pub extern "c" fn SDL_GetAudioStreamDevice(stream: *AudioStream) AudioDeviceID;
pub extern "c" fn SDL_PutAudioStreamData(stream: *AudioStream, buf: *const anyopaque, len: c_int) bool;
pub extern "c" fn SDL_GetAudioStreamData(stream: *AudioStream, buf: *anyopaque, len: c_int) c_int;
pub extern "c" fn SDL_GetAudioStreamAvailable(stream: *AudioStream) c_int;
pub extern "c" fn SDL_GetAudioStreamQueued(stream: *AudioStream) c_int;
pub extern "c" fn SDL_FlushAudioStream(stream: *AudioStream) bool;
pub extern "c" fn SDL_ClearAudioStream(stream: *AudioStream) bool;
pub extern "c" fn SDL_PauseAudioStreamDevice(stream: *AudioStream) bool;
pub extern "c" fn SDL_ResumeAudioStreamDevice(stream: *AudioStream) bool;
pub extern "c" fn SDL_LockAudioStream(stream: *AudioStream) bool;
pub extern "c" fn SDL_UnlockAudioStream(stream: *AudioStream) bool;
pub extern "c" fn SDL_SetAudioStreamGain(stream: *AudioStream, gain: f32) bool;
pub extern "c" fn SDL_GetAudioStreamGain(stream: *AudioStream) f32;
pub extern "c" fn SDL_SetAudioStreamFrequencyRatio(stream: *AudioStream, ratio: f32) bool;
pub extern "c" fn SDL_SetAudioStreamGetCallback(stream: *AudioStream, callback: ?AudioStreamCallback, userdata: ?*anyopaque) bool;

test "SDL3 ABI struct sizes and enum ordinals match SDL 3.4.22 layout" {
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(Event));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(FColor));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Rect));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(GPUViewport));
    try std.testing.expectEqual(@as(usize, 52), @sizeOf(GPUSamplerCreateInfo));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(GPUColorTargetBlendState));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(GPUTextureCreateInfo));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(GPURasterizerState));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(GPUMultisampleState));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(GPUDepthStencilState));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(GPUColorTargetDescription));

    // Exact SDL_GPUTextureFormat ordinals from SDL 3.4.22 SDL_gpu.h
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(GPUTextureFormat.invalid));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(GPUTextureFormat.a8_unorm));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(GPUTextureFormat.r8_unorm));
    try std.testing.expectEqual(@as(c_int, 3), @backingInt(GPUTextureFormat.r8g8_unorm));
    try std.testing.expectEqual(@as(c_int, 4), @backingInt(GPUTextureFormat.r8g8b8a8_unorm));
    try std.testing.expectEqual(@as(c_int, 12), @backingInt(GPUTextureFormat.b8g8r8a8_unorm));
    try std.testing.expectEqual(@as(c_int, 28), @backingInt(GPUTextureFormat.r16g16_float));
    try std.testing.expectEqual(@as(c_int, 29), @backingInt(GPUTextureFormat.r16g16b16a16_float));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(GPUIndirectDrawCommand));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(GPUIndexedIndirectDrawCommand));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(GPUIndirectDispatchCommand));
    try std.testing.expectEqual(@as(c_int, 30), @backingInt(GPUTextureFormat.r32_float));
    try std.testing.expectEqual(@as(c_int, 31), @backingInt(GPUTextureFormat.r32g32_float));
    try std.testing.expectEqual(@as(c_int, 32), @backingInt(GPUTextureFormat.r32g32b32a32_float));
    try std.testing.expectEqual(@as(c_int, 52), @backingInt(GPUTextureFormat.r8g8b8a8_unorm_srgb));
    try std.testing.expectEqual(@as(c_int, 53), @backingInt(GPUTextureFormat.b8g8r8a8_unorm_srgb));
    try std.testing.expectEqual(@as(c_int, 58), @backingInt(GPUTextureFormat.d16_unorm));
    try std.testing.expectEqual(@as(c_int, 59), @backingInt(GPUTextureFormat.d24_unorm));
    try std.testing.expectEqual(@as(c_int, 60), @backingInt(GPUTextureFormat.d32_float));
    try std.testing.expectEqual(@as(c_int, 61), @backingInt(GPUTextureFormat.d24_unorm_s8_uint));
    try std.testing.expectEqual(@as(c_int, 62), @backingInt(GPUTextureFormat.d32_float_s8_uint));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(AudioSpec));
    try std.testing.expectEqual(@as(c_int, 0x8120), @backingInt(AudioFormat.f32le));
}
