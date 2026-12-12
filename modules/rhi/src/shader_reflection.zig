//! Shader reflection metadata, JSON parser (`shadercross -d JSON`), and comptime validation.
//!
//! Works seamlessly with both build-time generated `gamique_shader_reflection`
//! constants and runtime JSON parsing during debug shader hot-reload.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const InputAttribute = struct {
    name: []const u8,
    hlsl_type: []const u8,
    location: u32,
};

pub const OutputAttribute = struct {
    name: []const u8,
    hlsl_type: []const u8,
    location: u32,
};

pub const ShaderReflection = struct {
    samplers: u32 = 0,
    storage_textures: u32 = 0,
    storage_buffers: u32 = 0,
    uniform_buffers: u32 = 0,
    inputs: []const InputAttribute = &.{},
    outputs: []const OutputAttribute = &.{},
};

pub const JsonAttribute = struct {
    name: []const u8 = "",
    @"type": []const u8 = "",
    location: u32 = 0,
};

pub const JsonReflection = struct {
    samplers: u32 = 0,
    storage_textures: u32 = 0,
    storage_buffers: u32 = 0,
    uniform_buffers: u32 = 0,
    inputs: []const JsonAttribute = &.{},
    outputs: []const JsonAttribute = &.{},
};

pub const ParsedReflection = struct {
    parsed: std.json.Parsed(JsonReflection),

    pub fn value(self: *const ParsedReflection) JsonReflection {
        return self.parsed.value;
    }

    pub fn deinit(self: *ParsedReflection) void {
        self.parsed.deinit();
    }
};

/// Parses a `shadercross -d JSON` reflection file into an owned `ParsedReflection`.
pub fn parseJson(gpa: Allocator, json_bytes: []const u8) !ParsedReflection {
    const parsed = try std.json.parseFromSlice(JsonReflection, gpa, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    return .{ .parsed = parsed };
}

/// Builds a `types.ShaderDesc` populated directly from comptime reflection resource counts.
pub fn toShaderDesc(
    comptime meta: ShaderReflection,
    stage: types.ShaderStage,
    spirv: ?[]const u8,
    dxil: ?[]const u8,
    msl: ?[]const u8,
) types.ShaderDesc {
    return .{
        .stage = stage,
        .entrypoint = "main",
        .spirv = spirv,
        .dxil = dxil,
        .msl = msl,
        .num_samplers = meta.samplers,
        .num_storage_textures = meta.storage_textures,
        .num_storage_buffers = meta.storage_buffers,
        .num_uniform_buffers = meta.uniform_buffers,
    };
}

/// Maps an HLSL/shadercross JSON type string to `rhi.VertexFormat` at comptime.
pub fn hlslTypeToVertexFormat(comptime hlsl_type: []const u8) types.VertexFormat {
    if (std.mem.eql(u8, hlsl_type, "float")) return .float;
    if (std.mem.eql(u8, hlsl_type, "float2")) return .float2;
    if (std.mem.eql(u8, hlsl_type, "float3")) return .float3;
    if (std.mem.eql(u8, hlsl_type, "float4")) return .float4;
    if (std.mem.eql(u8, hlsl_type, "uint")) return .uint;
    @compileError("Unsupported reflected HLSL vertex input type: " ++ hlsl_type);
}

/// Comptime-verifies that every reflected vertex input location is matched by `attrs`
/// with the exact expected `VertexFormat`.
pub fn assertVertexLayout(comptime meta: ShaderReflection, comptime attrs: []const types.VertexAttribute) void {
    inline for (meta.inputs) |inp| {
        const expected_fmt = hlslTypeToVertexFormat(inp.hlsl_type);
        var found = false;
        inline for (attrs) |attr| {
            if (attr.location == inp.location) {
                found = true;
                if (attr.format != expected_fmt) {
                    @compileError(std.fmt.comptimePrint(
                        "Vertex attribute location {d} ({s}) format mismatch: shader expects {s}, pipeline provides {s}",
                        .{ inp.location, inp.name, @tagName(expected_fmt), @tagName(attr.format) },
                    ));
                }
            }
        }
        if (!found) {
            @compileError(std.fmt.comptimePrint(
                "Vertex shader input '{s}' at location {d} is missing from pipeline vertex_attributes",
                .{ inp.name, inp.location },
            ));
        }
    }
}

/// Comptime-verifies expected uniform buffer and sampler slot counts against reflection.
pub fn assertBindings(
    comptime meta: ShaderReflection,
    comptime expected_uniforms: u32,
    comptime expected_samplers: u32,
) void {
    if (meta.uniform_buffers != expected_uniforms) {
        @compileError(std.fmt.comptimePrint(
            "Shader uniform_buffers mismatch: expected {d}, reflected {d}",
            .{ expected_uniforms, meta.uniform_buffers },
        ));
    }
    if (meta.samplers != expected_samplers) {
        @compileError(std.fmt.comptimePrint(
            "Shader samplers mismatch: expected {d}, reflected {d}",
            .{ expected_samplers, meta.samplers },
        ));
    }
}

test "parseJson extracts resource counts and vertex attributes cleanly" {
    const sample_json =
        \\{
        \\  "samplers": 2,
        \\  "storage_textures": 0,
        \\  "storage_buffers": 0,
        \\  "uniform_buffers": 1,
        \\  "inputs": [
        \\    { "name": "in.var.TEXCOORD0", "type": "float3", "location": 0 },
        \\    { "name": "in.var.TEXCOORD1", "type": "float2", "location": 1 }
        \\  ],
        \\  "outputs": [
        \\    { "name": "out.var.SV_Target0", "type": "float4", "location": 0 }
        \\  ]
        \\}
    ;

    var parsed = try parseJson(std.testing.allocator, sample_json);
    defer parsed.deinit();

    const v = parsed.value();
    try std.testing.expectEqual(@as(u32, 2), v.samplers);
    try std.testing.expectEqual(@as(u32, 1), v.uniform_buffers);
    try std.testing.expectEqual(@as(usize, 2), v.inputs.len);
    try std.testing.expectEqualStrings("float3", v.inputs[0].@"type");
    try std.testing.expectEqual(@as(u32, 1), v.inputs[1].location);
}

test "comptime assertVertexLayout and assertBindings validate matching descriptors" {
    const test_meta: ShaderReflection = .{
        .samplers = 1,
        .uniform_buffers = 1,
        .inputs = &.{
            .{ .name = "pos", .hlsl_type = "float3", .location = 0 },
            .{ .name = "uv", .hlsl_type = "float2", .location = 1 },
        },
    };
    const test_attrs = [_]types.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = 0 },
        .{ .location = 1, .buffer_slot = 0, .format = .float2, .offset = 12 },
    };

    comptime {
        assertVertexLayout(test_meta, &test_attrs);
        assertBindings(test_meta, 1, 1);
    }

    const desc = toShaderDesc(test_meta, .vertex, "spv", null, null);
    try std.testing.expectEqual(@as(u32, 1), desc.num_uniform_buffers);
    try std.testing.expectEqual(@as(u32, 1), desc.num_samplers);
}
