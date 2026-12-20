//! Automated C-header ABI parity test verifying every enum ordinal, bitflag,
//! struct size, alignment, and key field offset in `c_api.zig` against the
//! official SDL3 C headers (`<SDL3/SDL.h>`) without linking `SDL3.dll`.

const std = @import("std");
const c = @import("c_api.zig");

const CAbiEntry = extern struct {
    name: [*:0]const u8,
    value: i64,
};

extern "c" fn gamique_sdl3_abi_entries(out_count: *usize) [*]const CAbiEntry;

const ZigAbiEntry = struct {
    name: []const u8,
    value: i64,
};

fn eVal(comptime name: []const u8, value: anytype) ZigAbiEntry {
    return .{ .name = name, .value = @intCast(value) };
}

fn eEnum(comptime name: []const u8, value: anytype) ZigAbiEntry {
    return .{ .name = name, .value = @intCast(@backingInt(value)) };
}

fn eSize(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "sizeof(" ++ name ++ ")", .value = @intCast(@sizeOf(T)) };
}

fn eAlign(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "alignof(" ++ name ++ ")", .value = @intCast(@alignOf(T)) };
}

fn eOff(comptime name: []const u8, comptime T: type, comptime field: []const u8) ZigAbiEntry {
    return .{ .name = "offsetof(" ++ name ++ "." ++ field ++ ")", .value = @intCast(@offsetOf(T, field)) };
}

test "SDL3 c_api.zig matches <SDL3/SDL.h> enum ordinals, bitflags, and struct layouts" {
    const zig_entries = [_]ZigAbiEntry{
        // InitFlags
        eVal("SDL_INIT_AUDIO", c.INIT_AUDIO),
        eVal("SDL_INIT_VIDEO", c.INIT_VIDEO),
        eVal("SDL_INIT_JOYSTICK", c.INIT_JOYSTICK),
        eVal("SDL_INIT_HAPTIC", c.INIT_HAPTIC),
        eVal("SDL_INIT_GAMEPAD", c.INIT_GAMEPAD),
        eVal("SDL_INIT_EVENTS", c.INIT_EVENTS),

        // WindowFlags
        eVal("SDL_WINDOW_FULLSCREEN", c.WINDOW_FULLSCREEN),
        eVal("SDL_WINDOW_HIDDEN", c.WINDOW_HIDDEN),
        eVal("SDL_WINDOW_BORDERLESS", c.WINDOW_BORDERLESS),
        eVal("SDL_WINDOW_RESIZABLE", c.WINDOW_RESIZABLE),
        eVal("SDL_WINDOW_MINIMIZED", c.WINDOW_MINIMIZED),
        eVal("SDL_WINDOW_MAXIMIZED", c.WINDOW_MAXIMIZED),
        eVal("SDL_WINDOW_HIGH_PIXEL_DENSITY", c.WINDOW_HIGH_PIXEL_DENSITY),

        // EventType
        eEnum("SDL_EVENT_QUIT", c.EventType.quit),
        eEnum("SDL_EVENT_WINDOW_SHOWN", c.EventType.window_shown),
        eEnum("SDL_EVENT_WINDOW_HIDDEN", c.EventType.window_hidden),
        eEnum("SDL_EVENT_WINDOW_RESIZED", c.EventType.window_resized),
        eEnum("SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED", c.EventType.window_pixel_size_changed),
        eEnum("SDL_EVENT_WINDOW_MINIMIZED", c.EventType.window_minimized),
        eEnum("SDL_EVENT_WINDOW_MAXIMIZED", c.EventType.window_maximized),
        eEnum("SDL_EVENT_WINDOW_RESTORED", c.EventType.window_restored),
        eEnum("SDL_EVENT_WINDOW_FOCUS_GAINED", c.EventType.window_focus_gained),
        eEnum("SDL_EVENT_WINDOW_FOCUS_LOST", c.EventType.window_focus_lost),
        eEnum("SDL_EVENT_WINDOW_CLOSE_REQUESTED", c.EventType.window_close_requested),
        eEnum("SDL_EVENT_WINDOW_DISPLAY_CHANGED", c.EventType.window_display_changed),
        eEnum("SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED", c.EventType.window_display_scale_changed),
        eEnum("SDL_EVENT_KEY_DOWN", c.EventType.key_down),
        eEnum("SDL_EVENT_KEY_UP", c.EventType.key_up),
        eEnum("SDL_EVENT_TEXT_EDITING", c.EventType.text_editing),
        eEnum("SDL_EVENT_TEXT_INPUT", c.EventType.text_input),
        eEnum("SDL_EVENT_MOUSE_MOTION", c.EventType.mouse_motion),
        eEnum("SDL_EVENT_MOUSE_BUTTON_DOWN", c.EventType.mouse_button_down),
        eEnum("SDL_EVENT_MOUSE_BUTTON_UP", c.EventType.mouse_button_up),
        eEnum("SDL_EVENT_MOUSE_WHEEL", c.EventType.mouse_wheel),
        eEnum("SDL_EVENT_GAMEPAD_AXIS_MOTION", c.EventType.gamepad_axis_motion),
        eEnum("SDL_EVENT_GAMEPAD_BUTTON_DOWN", c.EventType.gamepad_button_down),
        eEnum("SDL_EVENT_GAMEPAD_BUTTON_UP", c.EventType.gamepad_button_up),
        eEnum("SDL_EVENT_GAMEPAD_ADDED", c.EventType.gamepad_added),
        eEnum("SDL_EVENT_GAMEPAD_REMOVED", c.EventType.gamepad_removed),
        eEnum("SDL_EVENT_GAMEPAD_REMAPPED", c.EventType.gamepad_remapped),
        eEnum("SDL_EVENT_CLIPBOARD_UPDATE", c.EventType.clipboard_update),
        eEnum("SDL_EVENT_DROP_FILE", c.EventType.drop_file),
        eEnum("SDL_EVENT_DROP_TEXT", c.EventType.drop_text),
        eEnum("SDL_EVENT_DROP_BEGIN", c.EventType.drop_begin),
        eEnum("SDL_EVENT_DROP_COMPLETE", c.EventType.drop_complete),
        eEnum("SDL_EVENT_DROP_POSITION", c.EventType.drop_position),

        // SystemCursor
        eEnum("SDL_SYSTEM_CURSOR_DEFAULT", c.SystemCursor.default),
        eEnum("SDL_SYSTEM_CURSOR_TEXT", c.SystemCursor.text),
        eEnum("SDL_SYSTEM_CURSOR_WAIT", c.SystemCursor.wait),
        eEnum("SDL_SYSTEM_CURSOR_CROSSHAIR", c.SystemCursor.crosshair),
        eEnum("SDL_SYSTEM_CURSOR_PROGRESS", c.SystemCursor.progress),
        eEnum("SDL_SYSTEM_CURSOR_NWSE_RESIZE", c.SystemCursor.nwse_resize),
        eEnum("SDL_SYSTEM_CURSOR_NESW_RESIZE", c.SystemCursor.nesw_resize),
        eEnum("SDL_SYSTEM_CURSOR_EW_RESIZE", c.SystemCursor.ew_resize),
        eEnum("SDL_SYSTEM_CURSOR_NS_RESIZE", c.SystemCursor.ns_resize),
        eEnum("SDL_SYSTEM_CURSOR_MOVE", c.SystemCursor.move),
        eEnum("SDL_SYSTEM_CURSOR_NOT_ALLOWED", c.SystemCursor.not_allowed),
        eEnum("SDL_SYSTEM_CURSOR_POINTER", c.SystemCursor.pointer),
        eEnum("SDL_SYSTEM_CURSOR_COUNT", c.SystemCursor.count),

        // HitTestResult
        eEnum("SDL_HITTEST_NORMAL", c.HitTestResult.normal),
        eEnum("SDL_HITTEST_DRAGGABLE", c.HitTestResult.draggable),
        eEnum("SDL_HITTEST_RESIZE_TOPLEFT", c.HitTestResult.resize_topleft),
        eEnum("SDL_HITTEST_RESIZE_BOTTOMRIGHT", c.HitTestResult.resize_bottomright),
        eEnum("SDL_HITTEST_RESIZE_LEFT", c.HitTestResult.resize_left),

        // FileDialogType
        eEnum("SDL_FILEDIALOG_OPENFILE", c.FileDialogType.openfile),
        eEnum("SDL_FILEDIALOG_SAVEFILE", c.FileDialogType.savefile),
        eEnum("SDL_FILEDIALOG_OPENFOLDER", c.FileDialogType.openfolder),

        // Gamepad enums
        eEnum("SDL_GAMEPAD_TYPE_UNKNOWN", c.GamepadType.unknown),
        eEnum("SDL_GAMEPAD_TYPE_XBOXONE", c.GamepadType.xboxone),
        eEnum("SDL_GAMEPAD_TYPE_PS5", c.GamepadType.ps5),
        eEnum("SDL_GAMEPAD_TYPE_COUNT", c.GamepadType.count),
        eEnum("SDL_GAMEPAD_BUTTON_INVALID", c.GamepadButton.invalid),
        eEnum("SDL_GAMEPAD_BUTTON_SOUTH", c.GamepadButton.south),
        eEnum("SDL_GAMEPAD_BUTTON_DPAD_UP", c.GamepadButton.dpad_up),
        eEnum("SDL_GAMEPAD_BUTTON_MISC1", c.GamepadButton.misc1),
        eEnum("SDL_GAMEPAD_BUTTON_COUNT", c.GamepadButton.count),
        eEnum("SDL_GAMEPAD_AXIS_INVALID", c.GamepadAxis.invalid),
        eEnum("SDL_GAMEPAD_AXIS_LEFTX", c.GamepadAxis.leftx),
        eEnum("SDL_GAMEPAD_AXIS_RIGHT_TRIGGER", c.GamepadAxis.right_trigger),
        eEnum("SDL_GAMEPAD_AXIS_COUNT", c.GamepadAxis.count),

        // GPUPrimitiveType
        eEnum("SDL_GPU_PRIMITIVETYPE_TRIANGLELIST", c.GPUPrimitiveType.trianglelist),
        eEnum("SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP", c.GPUPrimitiveType.trianglestrip),
        eEnum("SDL_GPU_PRIMITIVETYPE_LINELIST", c.GPUPrimitiveType.linelist),
        eEnum("SDL_GPU_PRIMITIVETYPE_LINESTRIP", c.GPUPrimitiveType.linestrip),
        eEnum("SDL_GPU_PRIMITIVETYPE_POINTLIST", c.GPUPrimitiveType.pointlist),

        // GPULoadOp
        eEnum("SDL_GPU_LOADOP_LOAD", c.GPULoadOp.load),
        eEnum("SDL_GPU_LOADOP_CLEAR", c.GPULoadOp.clear),
        eEnum("SDL_GPU_LOADOP_DONT_CARE", c.GPULoadOp.dont_care),

        // GPUStoreOp
        eEnum("SDL_GPU_STOREOP_STORE", c.GPUStoreOp.store),
        eEnum("SDL_GPU_STOREOP_DONT_CARE", c.GPUStoreOp.dont_care),
        eEnum("SDL_GPU_STOREOP_RESOLVE", c.GPUStoreOp.resolve),
        eEnum("SDL_GPU_STOREOP_RESOLVE_AND_STORE", c.GPUStoreOp.resolve_and_store),

        // GPUIndexElementSize
        eEnum("SDL_GPU_INDEXELEMENTSIZE_16BIT", c.GPUIndexElementSize.@"16bit"),
        eEnum("SDL_GPU_INDEXELEMENTSIZE_32BIT", c.GPUIndexElementSize.@"32bit"),

        // GPUTextureFormat
        eEnum("SDL_GPU_TEXTUREFORMAT_INVALID", c.GPUTextureFormat.invalid),
        eEnum("SDL_GPU_TEXTUREFORMAT_A8_UNORM", c.GPUTextureFormat.a8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R8_UNORM", c.GPUTextureFormat.r8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R8G8_UNORM", c.GPUTextureFormat.r8g8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM", c.GPUTextureFormat.r8g8b8a8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16_UNORM", c.GPUTextureFormat.r16_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16G16_UNORM", c.GPUTextureFormat.r16g16_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16G16B16A16_UNORM", c.GPUTextureFormat.r16g16b16a16_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R10G10B10A2_UNORM", c.GPUTextureFormat.r10g10b10a2_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_B5G6R5_UNORM", c.GPUTextureFormat.b5g6r5_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_B5G5R5A1_UNORM", c.GPUTextureFormat.b5g5r5a1_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_B4G4R4A4_UNORM", c.GPUTextureFormat.b4g4r4a4_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM", c.GPUTextureFormat.b8g8r8a8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_BC5_RG_UNORM", c.GPUTextureFormat.bc5_rg_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_BC7_RGBA_UNORM", c.GPUTextureFormat.bc7_rgba_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16G16_FLOAT", c.GPUTextureFormat.r16g16_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT", c.GPUTextureFormat.r16g16b16a16_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_R32_FLOAT", c.GPUTextureFormat.r32_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_R32G32_FLOAT", c.GPUTextureFormat.r32g32_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_R32G32B32A32_FLOAT", c.GPUTextureFormat.r32g32b32a32_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_R16_UINT", c.GPUTextureFormat.r16_uint),
        eEnum("SDL_GPU_TEXTUREFORMAT_R32_UINT", c.GPUTextureFormat.r32_uint),
        eEnum("SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB", c.GPUTextureFormat.r8g8b8a8_unorm_srgb),
        eEnum("SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB", c.GPUTextureFormat.b8g8r8a8_unorm_srgb),
        eEnum("SDL_GPU_TEXTUREFORMAT_BC7_RGBA_UNORM_SRGB", c.GPUTextureFormat.bc7_rgba_unorm_srgb),
        eEnum("SDL_GPU_TEXTUREFORMAT_D16_UNORM", c.GPUTextureFormat.d16_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_D24_UNORM", c.GPUTextureFormat.d24_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_D32_FLOAT", c.GPUTextureFormat.d32_float),
        eEnum("SDL_GPU_TEXTUREFORMAT_D24_UNORM_S8_UINT", c.GPUTextureFormat.d24_unorm_s8_uint),
        eEnum("SDL_GPU_TEXTUREFORMAT_D32_FLOAT_S8_UINT", c.GPUTextureFormat.d32_float_s8_uint),
        eEnum("SDL_GPU_TEXTUREFORMAT_ASTC_4x4_UNORM", c.GPUTextureFormat.astc_4x4_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_ASTC_6x6_UNORM", c.GPUTextureFormat.astc_6x6_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_ASTC_8x8_UNORM", c.GPUTextureFormat.astc_8x8_unorm),
        eEnum("SDL_GPU_TEXTUREFORMAT_ASTC_4x4_UNORM_SRGB", c.GPUTextureFormat.astc_4x4_unorm_srgb),

        // GPUTextureUsageFlags
        eVal("SDL_GPU_TEXTUREUSAGE_SAMPLER", c.GPU_TEXTUREUSAGE_SAMPLER),
        eVal("SDL_GPU_TEXTUREUSAGE_COLOR_TARGET", c.GPU_TEXTUREUSAGE_COLOR_TARGET),
        eVal("SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET", c.GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET),
        eVal("SDL_GPU_TEXTUREUSAGE_GRAPHICS_STORAGE_READ", c.GPU_TEXTUREUSAGE_GRAPHICS_STORAGE_READ),
        eVal("SDL_GPU_TEXTUREUSAGE_COMPUTE_STORAGE_READ", c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_READ),
        eVal("SDL_GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE", c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE),
        eVal("SDL_GPU_TEXTUREUSAGE_COMPUTE_STORAGE_SIMULTANEOUS_READ_WRITE", c.GPU_TEXTUREUSAGE_COMPUTE_STORAGE_SIMULTANEOUS_READ_WRITE),

        // GPUTextureType
        eEnum("SDL_GPU_TEXTURETYPE_2D", c.GPUTextureType.@"2d"),
        eEnum("SDL_GPU_TEXTURETYPE_2D_ARRAY", c.GPUTextureType.@"2d_array"),
        eEnum("SDL_GPU_TEXTURETYPE_3D", c.GPUTextureType.@"3d"),
        eEnum("SDL_GPU_TEXTURETYPE_CUBE", c.GPUTextureType.cube),
        eEnum("SDL_GPU_TEXTURETYPE_CUBE_ARRAY", c.GPUTextureType.cube_array),

        // GPUSampleCount
        eEnum("SDL_GPU_SAMPLECOUNT_1", c.GPUSampleCount.@"1"),
        eEnum("SDL_GPU_SAMPLECOUNT_2", c.GPUSampleCount.@"2"),
        eEnum("SDL_GPU_SAMPLECOUNT_4", c.GPUSampleCount.@"4"),
        eEnum("SDL_GPU_SAMPLECOUNT_8", c.GPUSampleCount.@"8"),

        // GPUBufferUsageFlags
        eVal("SDL_GPU_BUFFERUSAGE_VERTEX", c.GPU_BUFFERUSAGE_VERTEX),
        eVal("SDL_GPU_BUFFERUSAGE_INDEX", c.GPU_BUFFERUSAGE_INDEX),
        eVal("SDL_GPU_BUFFERUSAGE_INDIRECT", c.GPU_BUFFERUSAGE_INDIRECT),
        eVal("SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ", c.GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ),
        eVal("SDL_GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ", c.GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ),
        eVal("SDL_GPU_BUFFERUSAGE_COMPUTE_STORAGE_WRITE", c.GPU_BUFFERUSAGE_COMPUTE_STORAGE_WRITE),

        // GPUTransferBufferUsage
        eEnum("SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD", c.GPUTransferBufferUsage.upload),
        eEnum("SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD", c.GPUTransferBufferUsage.download),

        // GPUShaderStage
        eEnum("SDL_GPU_SHADERSTAGE_VERTEX", c.GPUShaderStage.vertex),
        eEnum("SDL_GPU_SHADERSTAGE_FRAGMENT", c.GPUShaderStage.fragment),

        // GPUShaderFormat
        eVal("SDL_GPU_SHADERFORMAT_INVALID", c.GPU_SHADERFORMAT_INVALID),
        eVal("SDL_GPU_SHADERFORMAT_PRIVATE", c.GPU_SHADERFORMAT_PRIVATE),
        eVal("SDL_GPU_SHADERFORMAT_SPIRV", c.GPU_SHADERFORMAT_SPIRV),
        eVal("SDL_GPU_SHADERFORMAT_DXBC", c.GPU_SHADERFORMAT_DXBC),
        eVal("SDL_GPU_SHADERFORMAT_DXIL", c.GPU_SHADERFORMAT_DXIL),
        eVal("SDL_GPU_SHADERFORMAT_MSL", c.GPU_SHADERFORMAT_MSL),
        eVal("SDL_GPU_SHADERFORMAT_METALLIB", c.GPU_SHADERFORMAT_METALLIB),

        // GPUVertexElementFormat
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_INVALID", c.GPUVertexElementFormat.invalid),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_INT", c.GPUVertexElementFormat.int),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_INT2", c.GPUVertexElementFormat.int2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_INT3", c.GPUVertexElementFormat.int3),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_INT4", c.GPUVertexElementFormat.int4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UINT", c.GPUVertexElementFormat.uint),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UINT2", c.GPUVertexElementFormat.uint2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UINT3", c.GPUVertexElementFormat.uint3),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UINT4", c.GPUVertexElementFormat.uint4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_FLOAT", c.GPUVertexElementFormat.float),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2", c.GPUVertexElementFormat.float2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3", c.GPUVertexElementFormat.float3),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4", c.GPUVertexElementFormat.float4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_BYTE2", c.GPUVertexElementFormat.byte2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_BYTE4", c.GPUVertexElementFormat.byte4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UBYTE2", c.GPUVertexElementFormat.ubyte2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4", c.GPUVertexElementFormat.ubyte4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_BYTE2_NORM", c.GPUVertexElementFormat.byte2_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_BYTE4_NORM", c.GPUVertexElementFormat.byte4_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UBYTE2_NORM", c.GPUVertexElementFormat.ubyte2_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM", c.GPUVertexElementFormat.ubyte4_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_SHORT2", c.GPUVertexElementFormat.short2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_SHORT4", c.GPUVertexElementFormat.short4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_USHORT2", c.GPUVertexElementFormat.ushort2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_USHORT4", c.GPUVertexElementFormat.ushort4),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_SHORT2_NORM", c.GPUVertexElementFormat.short2_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_SHORT4_NORM", c.GPUVertexElementFormat.short4_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_USHORT2_NORM", c.GPUVertexElementFormat.ushort2_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_USHORT4_NORM", c.GPUVertexElementFormat.ushort4_norm),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_HALF2", c.GPUVertexElementFormat.half2),
        eEnum("SDL_GPU_VERTEXELEMENTFORMAT_HALF4", c.GPUVertexElementFormat.half4),

        // GPUVertexInputRate
        eEnum("SDL_GPU_VERTEXINPUTRATE_VERTEX", c.GPUVertexInputRate.vertex),
        eEnum("SDL_GPU_VERTEXINPUTRATE_INSTANCE", c.GPUVertexInputRate.instance),

        // GPUFillMode
        eEnum("SDL_GPU_FILLMODE_FILL", c.GPUFillMode.fill),
        eEnum("SDL_GPU_FILLMODE_LINE", c.GPUFillMode.line),

        // GPUCullMode
        eEnum("SDL_GPU_CULLMODE_NONE", c.GPUCullMode.none),
        eEnum("SDL_GPU_CULLMODE_FRONT", c.GPUCullMode.front),
        eEnum("SDL_GPU_CULLMODE_BACK", c.GPUCullMode.back),

        // GPUFrontFace
        eEnum("SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE", c.GPUFrontFace.counter_clockwise),
        eEnum("SDL_GPU_FRONTFACE_CLOCKWISE", c.GPUFrontFace.clockwise),

        // GPUCompareOp
        eEnum("SDL_GPU_COMPAREOP_INVALID", c.GPUCompareOp.invalid),
        eEnum("SDL_GPU_COMPAREOP_NEVER", c.GPUCompareOp.never),
        eEnum("SDL_GPU_COMPAREOP_LESS", c.GPUCompareOp.less),
        eEnum("SDL_GPU_COMPAREOP_EQUAL", c.GPUCompareOp.equal),
        eEnum("SDL_GPU_COMPAREOP_LESS_OR_EQUAL", c.GPUCompareOp.less_or_equal),
        eEnum("SDL_GPU_COMPAREOP_GREATER", c.GPUCompareOp.greater),
        eEnum("SDL_GPU_COMPAREOP_NOT_EQUAL", c.GPUCompareOp.not_equal),
        eEnum("SDL_GPU_COMPAREOP_GREATER_OR_EQUAL", c.GPUCompareOp.greater_or_equal),
        eEnum("SDL_GPU_COMPAREOP_ALWAYS", c.GPUCompareOp.always),

        // GPUStencilOp
        eEnum("SDL_GPU_STENCILOP_INVALID", c.GPUStencilOp.invalid),
        eEnum("SDL_GPU_STENCILOP_KEEP", c.GPUStencilOp.keep),
        eEnum("SDL_GPU_STENCILOP_ZERO", c.GPUStencilOp.zero),
        eEnum("SDL_GPU_STENCILOP_REPLACE", c.GPUStencilOp.replace),
        eEnum("SDL_GPU_STENCILOP_INCREMENT_AND_CLAMP", c.GPUStencilOp.increment_and_clamp),
        eEnum("SDL_GPU_STENCILOP_DECREMENT_AND_CLAMP", c.GPUStencilOp.decrement_and_clamp),
        eEnum("SDL_GPU_STENCILOP_INVERT", c.GPUStencilOp.invert),
        eEnum("SDL_GPU_STENCILOP_INCREMENT_AND_WRAP", c.GPUStencilOp.increment_and_wrap),
        eEnum("SDL_GPU_STENCILOP_DECREMENT_AND_WRAP", c.GPUStencilOp.decrement_and_wrap),

        // GPUBlendOp
        eEnum("SDL_GPU_BLENDOP_INVALID", c.GPUBlendOp.invalid),
        eEnum("SDL_GPU_BLENDOP_ADD", c.GPUBlendOp.add),
        eEnum("SDL_GPU_BLENDOP_SUBTRACT", c.GPUBlendOp.subtract),
        eEnum("SDL_GPU_BLENDOP_REVERSE_SUBTRACT", c.GPUBlendOp.reverse_subtract),
        eEnum("SDL_GPU_BLENDOP_MIN", c.GPUBlendOp.min),
        eEnum("SDL_GPU_BLENDOP_MAX", c.GPUBlendOp.max),

        // GPUBlendFactor
        eEnum("SDL_GPU_BLENDFACTOR_INVALID", c.GPUBlendFactor.invalid),
        eEnum("SDL_GPU_BLENDFACTOR_ZERO", c.GPUBlendFactor.zero),
        eEnum("SDL_GPU_BLENDFACTOR_ONE", c.GPUBlendFactor.one),
        eEnum("SDL_GPU_BLENDFACTOR_SRC_COLOR", c.GPUBlendFactor.src_color),
        eEnum("SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_COLOR", c.GPUBlendFactor.one_minus_src_color),
        eEnum("SDL_GPU_BLENDFACTOR_DST_COLOR", c.GPUBlendFactor.dst_color),
        eEnum("SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_COLOR", c.GPUBlendFactor.one_minus_dst_color),
        eEnum("SDL_GPU_BLENDFACTOR_SRC_ALPHA", c.GPUBlendFactor.src_alpha),
        eEnum("SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA", c.GPUBlendFactor.one_minus_src_alpha),
        eEnum("SDL_GPU_BLENDFACTOR_DST_ALPHA", c.GPUBlendFactor.dst_alpha),
        eEnum("SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_ALPHA", c.GPUBlendFactor.one_minus_dst_alpha),
        eEnum("SDL_GPU_BLENDFACTOR_CONSTANT_COLOR", c.GPUBlendFactor.constant_color),
        eEnum("SDL_GPU_BLENDFACTOR_ONE_MINUS_CONSTANT_COLOR", c.GPUBlendFactor.one_minus_constant_color),
        eEnum("SDL_GPU_BLENDFACTOR_SRC_ALPHA_SATURATE", c.GPUBlendFactor.src_alpha_saturate),

        // GPUColorComponentFlags
        eVal("SDL_GPU_COLORCOMPONENT_R", c.GPU_COLORCOMPONENT_R),
        eVal("SDL_GPU_COLORCOMPONENT_G", c.GPU_COLORCOMPONENT_G),
        eVal("SDL_GPU_COLORCOMPONENT_B", c.GPU_COLORCOMPONENT_B),
        eVal("SDL_GPU_COLORCOMPONENT_A", c.GPU_COLORCOMPONENT_A),

        // GPUFilter
        eEnum("SDL_GPU_FILTER_NEAREST", c.GPUFilter.nearest),
        eEnum("SDL_GPU_FILTER_LINEAR", c.GPUFilter.linear),

        // GPUSamplerMipmapMode
        eEnum("SDL_GPU_SAMPLERMIPMAPMODE_NEAREST", c.GPUSamplerMipmapMode.nearest),
        eEnum("SDL_GPU_SAMPLERMIPMAPMODE_LINEAR", c.GPUSamplerMipmapMode.linear),

        // GPUSamplerAddressMode
        eEnum("SDL_GPU_SAMPLERADDRESSMODE_REPEAT", c.GPUSamplerAddressMode.repeat),
        eEnum("SDL_GPU_SAMPLERADDRESSMODE_MIRRORED_REPEAT", c.GPUSamplerAddressMode.mirrored_repeat),
        eEnum("SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE", c.GPUSamplerAddressMode.clamp_to_edge),

        // GPUPresentMode
        eEnum("SDL_GPU_PRESENTMODE_VSYNC", c.GPUPresentMode.vsync),
        eEnum("SDL_GPU_PRESENTMODE_IMMEDIATE", c.GPUPresentMode.immediate),
        eEnum("SDL_GPU_PRESENTMODE_MAILBOX", c.GPUPresentMode.mailbox),

        // GPUSwapchainComposition
        eEnum("SDL_GPU_SWAPCHAINCOMPOSITION_SDR", c.GPUSwapchainComposition.sdr),
        eEnum("SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR", c.GPUSwapchainComposition.sdr_linear),
        eEnum("SDL_GPU_SWAPCHAINCOMPOSITION_HDR_EXTENDED_LINEAR", c.GPUSwapchainComposition.hdr_extended_linear),
        eEnum("SDL_GPU_SWAPCHAINCOMPOSITION_HDR10_ST2084", c.GPUSwapchainComposition.hdr10_st2084),

        // Audio
        eVal("SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK", c.AUDIO_DEVICE_DEFAULT_PLAYBACK),
        eVal("SDL_AUDIO_DEVICE_DEFAULT_RECORDING", c.AUDIO_DEVICE_DEFAULT_RECORDING),
        eEnum("SDL_AUDIO_UNKNOWN", c.AudioFormat.unknown),
        eEnum("SDL_AUDIO_U8", c.AudioFormat.u8),
        eEnum("SDL_AUDIO_S8", c.AudioFormat.s8),
        eEnum("SDL_AUDIO_S16LE", c.AudioFormat.s16le),
        eEnum("SDL_AUDIO_S16BE", c.AudioFormat.s16be),
        eEnum("SDL_AUDIO_S32LE", c.AudioFormat.s32le),
        eEnum("SDL_AUDIO_S32BE", c.AudioFormat.s32be),
        eEnum("SDL_AUDIO_F32LE", c.AudioFormat.f32le),
        eEnum("SDL_AUDIO_F32BE", c.AudioFormat.f32be),
        eEnum("SDL_AUDIO_S16", c.AudioFormat.s16),
        eEnum("SDL_AUDIO_S32", c.AudioFormat.s32),
        eEnum("SDL_AUDIO_F32", c.AudioFormat.@"f32"),

        // Struct sizes & alignments
        eSize("SDL_FColor", c.FColor),
        eAlign("SDL_FColor", c.FColor),
        eSize("SDL_Rect", c.Rect),
        eAlign("SDL_Rect", c.Rect),
        eSize("SDL_Point", c.Point),
        eAlign("SDL_Point", c.Point),
        eSize("SDL_DialogFileFilter", c.DialogFileFilter),
        eAlign("SDL_DialogFileFilter", c.DialogFileFilter),
        eSize("SDL_WindowEvent", c.WindowEvent),
        eAlign("SDL_WindowEvent", c.WindowEvent),
        eSize("SDL_KeyboardEvent", c.KeyboardEvent),
        eAlign("SDL_KeyboardEvent", c.KeyboardEvent),
        eSize("SDL_TextEditingEvent", c.TextEditingEvent),
        eAlign("SDL_TextEditingEvent", c.TextEditingEvent),
        eSize("SDL_TextInputEvent", c.TextInputEvent),
        eAlign("SDL_TextInputEvent", c.TextInputEvent),
        eSize("SDL_MouseMotionEvent", c.MouseMotionEvent),
        eAlign("SDL_MouseMotionEvent", c.MouseMotionEvent),
        eSize("SDL_MouseButtonEvent", c.MouseButtonEvent),
        eAlign("SDL_MouseButtonEvent", c.MouseButtonEvent),
        eSize("SDL_MouseWheelEvent", c.MouseWheelEvent),
        eAlign("SDL_MouseWheelEvent", c.MouseWheelEvent),
        eSize("SDL_GamepadAxisEvent", c.GamepadAxisEvent),
        eAlign("SDL_GamepadAxisEvent", c.GamepadAxisEvent),
        eSize("SDL_GamepadButtonEvent", c.GamepadButtonEvent),
        eAlign("SDL_GamepadButtonEvent", c.GamepadButtonEvent),
        eSize("SDL_GamepadDeviceEvent", c.GamepadDeviceEvent),
        eAlign("SDL_GamepadDeviceEvent", c.GamepadDeviceEvent),
        eSize("SDL_DropEvent", c.DropEvent),
        eAlign("SDL_DropEvent", c.DropEvent),
        eSize("SDL_Event", c.Event),
        eAlign("SDL_Event", c.Event),
        eSize("SDL_GPUViewport", c.GPUViewport),
        eAlign("SDL_GPUViewport", c.GPUViewport),
        eSize("SDL_GPUTextureTransferInfo", c.GPUTextureTransferInfo),
        eAlign("SDL_GPUTextureTransferInfo", c.GPUTextureTransferInfo),
        eSize("SDL_GPUTransferBufferLocation", c.GPUTransferBufferLocation),
        eAlign("SDL_GPUTransferBufferLocation", c.GPUTransferBufferLocation),
        eSize("SDL_GPUTextureRegion", c.GPUTextureRegion),
        eAlign("SDL_GPUTextureRegion", c.GPUTextureRegion),
        eSize("SDL_GPUBufferRegion", c.GPUBufferRegion),
        eAlign("SDL_GPUBufferRegion", c.GPUBufferRegion),
        eSize("SDL_GPUSamplerCreateInfo", c.GPUSamplerCreateInfo),
        eAlign("SDL_GPUSamplerCreateInfo", c.GPUSamplerCreateInfo),
        eSize("SDL_GPUVertexBufferDescription", c.GPUVertexBufferDescription),
        eAlign("SDL_GPUVertexBufferDescription", c.GPUVertexBufferDescription),
        eSize("SDL_GPUVertexAttribute", c.GPUVertexAttribute),
        eAlign("SDL_GPUVertexAttribute", c.GPUVertexAttribute),
        eSize("SDL_GPUVertexInputState", c.GPUVertexInputState),
        eAlign("SDL_GPUVertexInputState", c.GPUVertexInputState),
        eSize("SDL_GPUStencilOpState", c.GPUStencilOpState),
        eAlign("SDL_GPUStencilOpState", c.GPUStencilOpState),
        eSize("SDL_GPUColorTargetBlendState", c.GPUColorTargetBlendState),
        eAlign("SDL_GPUColorTargetBlendState", c.GPUColorTargetBlendState),
        eSize("SDL_GPUShaderCreateInfo", c.GPUShaderCreateInfo),
        eAlign("SDL_GPUShaderCreateInfo", c.GPUShaderCreateInfo),
        eSize("SDL_GPUTextureCreateInfo", c.GPUTextureCreateInfo),
        eAlign("SDL_GPUTextureCreateInfo", c.GPUTextureCreateInfo),
        eSize("SDL_GPUBufferCreateInfo", c.GPUBufferCreateInfo),
        eAlign("SDL_GPUBufferCreateInfo", c.GPUBufferCreateInfo),
        eSize("SDL_GPUTransferBufferCreateInfo", c.GPUTransferBufferCreateInfo),
        eAlign("SDL_GPUTransferBufferCreateInfo", c.GPUTransferBufferCreateInfo),
        eSize("SDL_GPURasterizerState", c.GPURasterizerState),
        eAlign("SDL_GPURasterizerState", c.GPURasterizerState),
        eSize("SDL_GPUMultisampleState", c.GPUMultisampleState),
        eAlign("SDL_GPUMultisampleState", c.GPUMultisampleState),
        eSize("SDL_GPUDepthStencilState", c.GPUDepthStencilState),
        eAlign("SDL_GPUDepthStencilState", c.GPUDepthStencilState),
        eSize("SDL_GPUColorTargetDescription", c.GPUColorTargetDescription),
        eAlign("SDL_GPUColorTargetDescription", c.GPUColorTargetDescription),
        eSize("SDL_GPUGraphicsPipelineTargetInfo", c.GPUGraphicsPipelineTargetInfo),
        eAlign("SDL_GPUGraphicsPipelineTargetInfo", c.GPUGraphicsPipelineTargetInfo),
        eSize("SDL_GPUGraphicsPipelineCreateInfo", c.GPUGraphicsPipelineCreateInfo),
        eAlign("SDL_GPUGraphicsPipelineCreateInfo", c.GPUGraphicsPipelineCreateInfo),
        eSize("SDL_GPUComputePipelineCreateInfo", c.GPUComputePipelineCreateInfo),
        eAlign("SDL_GPUComputePipelineCreateInfo", c.GPUComputePipelineCreateInfo),
        eSize("SDL_GPUColorTargetInfo", c.GPUColorTargetInfo),
        eAlign("SDL_GPUColorTargetInfo", c.GPUColorTargetInfo),
        eSize("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo),
        eAlign("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo),
        eSize("SDL_GPUBufferBinding", c.GPUBufferBinding),
        eAlign("SDL_GPUBufferBinding", c.GPUBufferBinding),
        eSize("SDL_GPUTextureSamplerBinding", c.GPUTextureSamplerBinding),
        eAlign("SDL_GPUTextureSamplerBinding", c.GPUTextureSamplerBinding),
        eSize("SDL_GPUStorageBufferReadWriteBinding", c.GPUStorageBufferReadWriteBinding),
        eAlign("SDL_GPUStorageBufferReadWriteBinding", c.GPUStorageBufferReadWriteBinding),
        eSize("SDL_GPUStorageTextureReadWriteBinding", c.GPUStorageTextureReadWriteBinding),
        eAlign("SDL_GPUStorageTextureReadWriteBinding", c.GPUStorageTextureReadWriteBinding),
        eSize("SDL_GPUIndirectDrawCommand", c.GPUIndirectDrawCommand),
        eAlign("SDL_GPUIndirectDrawCommand", c.GPUIndirectDrawCommand),
        eSize("SDL_GPUIndexedIndirectDrawCommand", c.GPUIndexedIndirectDrawCommand),
        eAlign("SDL_GPUIndexedIndirectDrawCommand", c.GPUIndexedIndirectDrawCommand),
        eSize("SDL_GPUIndirectDispatchCommand", c.GPUIndirectDispatchCommand),
        eAlign("SDL_GPUIndirectDispatchCommand", c.GPUIndirectDispatchCommand),
        eSize("SDL_AudioSpec", c.AudioSpec),
        eAlign("SDL_AudioSpec", c.AudioSpec),

        // Key field offsets
        eOff("SDL_KeyboardEvent", c.KeyboardEvent, "down"),
        eOff("SDL_KeyboardEvent", c.KeyboardEvent, "repeat"),
        eOff("SDL_MouseButtonEvent", c.MouseButtonEvent, "down"),
        eOff("SDL_MouseButtonEvent", c.MouseButtonEvent, "x"),
        eOff("SDL_MouseWheelEvent", c.MouseWheelEvent, "integer_y"),
        eOff("SDL_TextEditingEvent", c.TextEditingEvent, "text"),
        eOff("SDL_TextEditingEvent", c.TextEditingEvent, "start"),
        eOff("SDL_TextInputEvent", c.TextInputEvent, "text"),
        eOff("SDL_GamepadAxisEvent", c.GamepadAxisEvent, "axis"),
        eOff("SDL_GamepadAxisEvent", c.GamepadAxisEvent, "value"),
        eOff("SDL_GamepadButtonEvent", c.GamepadButtonEvent, "button"),
        eOff("SDL_GamepadButtonEvent", c.GamepadButtonEvent, "down"),
        eOff("SDL_DropEvent", c.DropEvent, "x"),
        eOff("SDL_DropEvent", c.DropEvent, "data"),
        eOff("SDL_GPUSamplerCreateInfo", c.GPUSamplerCreateInfo, "enable_anisotropy"),
        eOff("SDL_GPUSamplerCreateInfo", c.GPUSamplerCreateInfo, "props"),
        eOff("SDL_GPUColorTargetBlendState", c.GPUColorTargetBlendState, "enable_blend"),
        eOff("SDL_GPUColorTargetBlendState", c.GPUColorTargetBlendState, "enable_color_write_mask"),
        eOff("SDL_GPUShaderCreateInfo", c.GPUShaderCreateInfo, "format"),
        eOff("SDL_GPUShaderCreateInfo", c.GPUShaderCreateInfo, "stage"),
        eOff("SDL_GPUShaderCreateInfo", c.GPUShaderCreateInfo, "props"),
        eOff("SDL_GPUTextureCreateInfo", c.GPUTextureCreateInfo, "sample_count"),
        eOff("SDL_GPUTextureCreateInfo", c.GPUTextureCreateInfo, "props"),
        eOff("SDL_GPURasterizerState", c.GPURasterizerState, "enable_depth_bias"),
        eOff("SDL_GPURasterizerState", c.GPURasterizerState, "enable_depth_clip"),
        eOff("SDL_GPUMultisampleState", c.GPUMultisampleState, "enable_alpha_to_coverage"),
        eOff("SDL_GPUDepthStencilState", c.GPUDepthStencilState, "enable_depth_test"),
        eOff("SDL_GPUDepthStencilState", c.GPUDepthStencilState, "enable_stencil_test"),
        eOff("SDL_GPUGraphicsPipelineTargetInfo", c.GPUGraphicsPipelineTargetInfo, "depth_stencil_format"),
        eOff("SDL_GPUGraphicsPipelineTargetInfo", c.GPUGraphicsPipelineTargetInfo, "has_depth_stencil_target"),
        eOff("SDL_GPUGraphicsPipelineCreateInfo", c.GPUGraphicsPipelineCreateInfo, "depth_stencil_state"),
        eOff("SDL_GPUGraphicsPipelineCreateInfo", c.GPUGraphicsPipelineCreateInfo, "target_info"),
        eOff("SDL_GPUGraphicsPipelineCreateInfo", c.GPUGraphicsPipelineCreateInfo, "props"),
        eOff("SDL_GPUComputePipelineCreateInfo", c.GPUComputePipelineCreateInfo, "threadcount_z"),
        eOff("SDL_GPUComputePipelineCreateInfo", c.GPUComputePipelineCreateInfo, "props"),
        eOff("SDL_GPUColorTargetInfo", c.GPUColorTargetInfo, "resolve_texture"),
        eOff("SDL_GPUColorTargetInfo", c.GPUColorTargetInfo, "cycle"),
        eOff("SDL_GPUColorTargetInfo", c.GPUColorTargetInfo, "cycle_resolve_texture"),
        eOff("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo, "stencil_load_op"),
        eOff("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo, "cycle"),
        eOff("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo, "clear_stencil"),
        eOff("SDL_GPUDepthStencilTargetInfo", c.GPUDepthStencilTargetInfo, "layer"),
        eOff("SDL_GPUStorageBufferReadWriteBinding", c.GPUStorageBufferReadWriteBinding, "cycle"),
        eOff("SDL_GPUStorageTextureReadWriteBinding", c.GPUStorageTextureReadWriteBinding, "cycle"),
        eOff("SDL_GPUIndirectDrawCommand", c.GPUIndirectDrawCommand, "first_instance"),
        eOff("SDL_GPUIndexedIndirectDrawCommand", c.GPUIndexedIndirectDrawCommand, "vertex_offset"),
        eOff("SDL_GPUIndexedIndirectDrawCommand", c.GPUIndexedIndirectDrawCommand, "first_instance"),
        eOff("SDL_GPUIndirectDispatchCommand", c.GPUIndirectDispatchCommand, "groupcount_z"),
        eOff("SDL_AudioSpec", c.AudioSpec, "format"),
        eOff("SDL_AudioSpec", c.AudioSpec, "channels"),
        eOff("SDL_AudioSpec", c.AudioSpec, "freq"),
    };

    var c_count: usize = 0;
    const c_ptr = gamique_sdl3_abi_entries(&c_count);
    const c_entries = c_ptr[0..c_count];

    try std.testing.expectEqual(c_entries.len, zig_entries.len);
    for (c_entries, zig_entries) |c_entry, z_entry| {
        const c_name = std.mem.span(c_entry.name);
        try std.testing.expectEqualStrings(c_name, z_entry.name);
        if (c_entry.value != z_entry.value) {
            std.debug.print("SDL3 ABI mismatch for {s}: C={d}, Zig={d}\n", .{
                c_name,
                c_entry.value,
                z_entry.value,
            });
            return error.Sdl3AbiMismatch;
        }
    }
}
