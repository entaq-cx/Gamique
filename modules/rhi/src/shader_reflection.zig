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

pub const ComputeShaderReflection = struct {
    samplers: u32 = 0,
    readonly_storage_textures: u32 = 0,
    readonly_storage_buffers: u32 = 0,
    readwrite_storage_textures: u32 = 0,
    readwrite_storage_buffers: u32 = 0,
    uniform_buffers: u32 = 0,
    threadcount_x: u32 = 1,
    threadcount_y: u32 = 1,
    threadcount_z: u32 = 1,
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
    readonly_storage_textures: u32 = 0,
    readonly_storage_buffers: u32 = 0,
    readwrite_storage_textures: u32 = 0,
    readwrite_storage_buffers: u32 = 0,
    threadcount_x: u32 = 0,
    threadcount_y: u32 = 0,
    threadcount_z: u32 = 0,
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

/// Builds a `types.ComputePipelineDesc` populated directly from comptime compute reflection.
pub fn toComputePipelineDesc(
    comptime meta: ComputeShaderReflection,
    spirv: ?[]const u8,
    dxil: ?[]const u8,
    msl: ?[]const u8,
    label: []const u8,
) types.ComputePipelineDesc {
    return .{
        .entrypoint = "main",
        .spirv = spirv,
        .dxil = dxil,
        .msl = msl,
        .num_samplers = meta.samplers,
        .num_readonly_storage_textures = meta.readonly_storage_textures,
        .num_readonly_storage_buffers = meta.readonly_storage_buffers,
        .num_readwrite_storage_textures = meta.readwrite_storage_textures,
        .num_readwrite_storage_buffers = meta.readwrite_storage_buffers,
        .num_uniform_buffers = meta.uniform_buffers,
        .threadcount_x = meta.threadcount_x,
        .threadcount_y = meta.threadcount_y,
        .threadcount_z = meta.threadcount_z,
        .label = label,
    };
}

/// Maps an HLSL/shadercross JSON type string to its canonical `rhi.VertexFormat` at comptime.
pub fn hlslTypeToVertexFormat(comptime hlsl_type: []const u8) types.VertexFormat {
    return comptime blk: {
        if (std.mem.eql(u8, hlsl_type, "float")) break :blk .float;
        if (std.mem.eql(u8, hlsl_type, "float2")) break :blk .float2;
        if (std.mem.eql(u8, hlsl_type, "float3")) break :blk .float3;
        if (std.mem.eql(u8, hlsl_type, "float4")) break :blk .float4;
        if (std.mem.eql(u8, hlsl_type, "uint")) break :blk .uint;
        if (std.mem.eql(u8, hlsl_type, "uint4")) break :blk .uint4;
        @compileError("Unsupported reflected HLSL vertex input type: " ++ hlsl_type);
    };
}

/// Returns `true` if a pipeline `rhi.VertexFormat` is compatible with the reflected
/// HLSL vertex shader input type (for example, normalized `.ubyte4_norm` unpacks to `"float4"`,
/// and `.ushort4` unpacks to `"uint4"`).
pub fn isVertexFormatCompatible(comptime hlsl_type: []const u8, format: types.VertexFormat) bool {
    const canonical = comptime hlslTypeToVertexFormat(hlsl_type);
    if (format == canonical) return true;
    if (canonical == .float4 and format == .ubyte4_norm) return true;
    if (canonical == .uint4 and format == .ushort4) return true;
    return false;
}

/// Comptime-verifies that every reflected vertex input location is matched by `attrs`
/// with a compatible `VertexFormat`.
pub fn assertVertexLayout(comptime meta: ShaderReflection, comptime attrs: []const types.VertexAttribute) void {
    inline for (meta.inputs) |inp| {
        var found = false;
        inline for (attrs) |attr| {
            if (attr.location == inp.location) {
                found = true;
                if (!isVertexFormatCompatible(inp.hlsl_type, attr.format)) {
                    @compileError(std.fmt.comptimePrint(
                        "Vertex attribute location {d} ({s}) format mismatch: shader expects HLSL '{s}', pipeline provides {s}",
                        .{ inp.location, inp.name, inp.hlsl_type, @tagName(attr.format) },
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

pub const ExpectedBindings = struct {
    uniform_buffers: u32 = 0,
    samplers: u32 = 0,
    storage_textures: u32 = 0,
    storage_buffers: u32 = 0,
};

/// Returns `true` iff all reflected resource binding counts match `expected`.
pub fn bindingsMatch(meta: ShaderReflection, expected: ExpectedBindings) bool {
    return meta.uniform_buffers == expected.uniform_buffers and
        meta.samplers == expected.samplers and
        meta.storage_textures == expected.storage_textures and
        meta.storage_buffers == expected.storage_buffers;
}

/// Comptime-verifies uniform buffers, samplers, storage textures, and storage buffers against reflection.
pub fn assertResourceBindings(
    comptime meta: ShaderReflection,
    comptime expected: ExpectedBindings,
) void {
    if (meta.uniform_buffers != expected.uniform_buffers) {
        @compileError(std.fmt.comptimePrint(
            "Shader uniform_buffers mismatch: expected {d}, reflected {d}",
            .{ expected.uniform_buffers, meta.uniform_buffers },
        ));
    }
    if (meta.samplers != expected.samplers) {
        @compileError(std.fmt.comptimePrint(
            "Shader samplers mismatch: expected {d}, reflected {d}",
            .{ expected.samplers, meta.samplers },
        ));
    }
    if (meta.storage_textures != expected.storage_textures) {
        @compileError(std.fmt.comptimePrint(
            "Shader storage_textures mismatch: expected {d}, reflected {d}",
            .{ expected.storage_textures, meta.storage_textures },
        ));
    }
    if (meta.storage_buffers != expected.storage_buffers) {
        @compileError(std.fmt.comptimePrint(
            "Shader storage_buffers mismatch: expected {d}, reflected {d}",
            .{ expected.storage_buffers, meta.storage_buffers },
        ));
    }
}

pub const ExpectedComputeBindings = struct {
    samplers: u32 = 0,
    readonly_storage_textures: u32 = 0,
    readonly_storage_buffers: u32 = 0,
    readwrite_storage_textures: u32 = 0,
    readwrite_storage_buffers: u32 = 0,
    uniform_buffers: u32 = 0,
    threadcount_x: ?u32 = null,
    threadcount_y: ?u32 = null,
    threadcount_z: ?u32 = null,
};

pub fn assertComputeBindings(
    comptime meta: ComputeShaderReflection,
    comptime expected: ExpectedComputeBindings,
) void {
    if (meta.samplers != expected.samplers) {
        @compileError(std.fmt.comptimePrint("Compute samplers mismatch: expected {d}, reflected {d}", .{ expected.samplers, meta.samplers }));
    }
    if (meta.readonly_storage_textures != expected.readonly_storage_textures) {
        @compileError(std.fmt.comptimePrint("Compute readonly_storage_textures mismatch: expected {d}, reflected {d}", .{ expected.readonly_storage_textures, meta.readonly_storage_textures }));
    }
    if (meta.readonly_storage_buffers != expected.readonly_storage_buffers) {
        @compileError(std.fmt.comptimePrint("Compute readonly_storage_buffers mismatch: expected {d}, reflected {d}", .{ expected.readonly_storage_buffers, meta.readonly_storage_buffers }));
    }
    if (meta.readwrite_storage_textures != expected.readwrite_storage_textures) {
        @compileError(std.fmt.comptimePrint("Compute readwrite_storage_textures mismatch: expected {d}, reflected {d}", .{ expected.readwrite_storage_textures, meta.readwrite_storage_textures }));
    }
    if (meta.readwrite_storage_buffers != expected.readwrite_storage_buffers) {
        @compileError(std.fmt.comptimePrint("Compute readwrite_storage_buffers mismatch: expected {d}, reflected {d}", .{ expected.readwrite_storage_buffers, meta.readwrite_storage_buffers }));
    }
    if (meta.uniform_buffers != expected.uniform_buffers) {
        @compileError(std.fmt.comptimePrint("Compute uniform_buffers mismatch: expected {d}, reflected {d}", .{ expected.uniform_buffers, meta.uniform_buffers }));
    }
    if (expected.threadcount_x) |tx| {
        if (meta.threadcount_x != tx) @compileError("Compute threadcount_x mismatch");
    }
    if (expected.threadcount_y) |ty| {
        if (meta.threadcount_y != ty) @compileError("Compute threadcount_y mismatch");
    }
    if (expected.threadcount_z) |tz| {
        if (meta.threadcount_z != tz) @compileError("Compute threadcount_z mismatch");
    }
}

/// Comptime-verifies uniform buffer and sampler slot counts (and asserts zero storage
/// textures / storage buffers). Use `assertResourceBindings` when storage resources are used.
pub fn assertBindings(
    comptime meta: ShaderReflection,
    comptime expected_uniforms: u32,
    comptime expected_samplers: u32,
) void {
    assertResourceBindings(meta, .{
        .uniform_buffers = expected_uniforms,
        .samplers = expected_samplers,
        .storage_textures = 0,
        .storage_buffers = 0,
    });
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

test "comptime assertVertexLayout and assertBindings validate matching descriptors including ubyte4_norm and storage bindings" {
    const test_meta: ShaderReflection = .{
        .samplers = 1,
        .uniform_buffers = 1,
        .inputs = &.{
            .{ .name = "pos", .hlsl_type = "float3", .location = 0 },
            .{ .name = "uv", .hlsl_type = "float2", .location = 1 },
            .{ .name = "color", .hlsl_type = "float4", .location = 2 },
        },
    };
    const test_attrs = [_]types.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = 0 },
        .{ .location = 1, .buffer_slot = 0, .format = .float2, .offset = 12 },
        .{ .location = 2, .buffer_slot = 0, .format = .ubyte4_norm, .offset = 20 },
    };

    const storage_meta: ShaderReflection = .{
        .samplers = 1,
        .storage_textures = 2,
        .storage_buffers = 3,
        .uniform_buffers = 1,
    };

    comptime {
        assertVertexLayout(test_meta, &test_attrs);
        assertBindings(test_meta, 1, 1);
        assertResourceBindings(storage_meta, .{
            .uniform_buffers = 1,
            .samplers = 1,
            .storage_textures = 2,
            .storage_buffers = 3,
        });
    }

    try std.testing.expect(isVertexFormatCompatible("float4", .float4));
    try std.testing.expect(isVertexFormatCompatible("float4", .ubyte4_norm));
    try std.testing.expect(!isVertexFormatCompatible("float3", .ubyte4_norm));
    try std.testing.expect(!isVertexFormatCompatible("uint", .ubyte4_norm));

    try std.testing.expect(bindingsMatch(storage_meta, .{
        .uniform_buffers = 1,
        .samplers = 1,
        .storage_textures = 2,
        .storage_buffers = 3,
    }));
    try std.testing.expect(!bindingsMatch(storage_meta, .{
        .uniform_buffers = 1,
        .samplers = 1,
        .storage_textures = 0,
        .storage_buffers = 3,
    }));
    try std.testing.expect(!bindingsMatch(storage_meta, .{
        .uniform_buffers = 1,
        .samplers = 1,
        .storage_textures = 2,
        .storage_buffers = 0,
    }));

    const desc = toShaderDesc(test_meta, .vertex, "spv", null, null);
    try std.testing.expectEqual(@as(u32, 1), desc.num_uniform_buffers);
    try std.testing.expectEqual(@as(u32, 1), desc.num_samplers);
    try std.testing.expect(isVertexFormatCompatible("uint4", .uint4));
    try std.testing.expect(isVertexFormatCompatible("uint4", .ushort4));

    const cs_meta: ComputeShaderReflection = .{
        .readonly_storage_buffers = 1,
        .readwrite_storage_buffers = 1,
        .uniform_buffers = 1,
        .threadcount_x = 64,
    };
    comptime {
        assertComputeBindings(cs_meta, .{
            .readonly_storage_buffers = 1,
            .readwrite_storage_buffers = 1,
            .uniform_buffers = 1,
            .threadcount_x = 64,
        });
    }
    const cs_desc = toComputePipelineDesc(cs_meta, "cs_spv", null, null, "test.cs");
    try std.testing.expectEqual(@as(u32, 64), cs_desc.threadcount_x);
    try std.testing.expectEqual(@as(u32, 1), cs_desc.num_readonly_storage_buffers);
}
