//! Build-time HLSL reflection codegen tool.
//!
//! Reads `shadercross -d JSON` reflection files and emits a Zig source file
//! containing comptime `rhi.ShaderReflection` descriptors and layout checks.
//!
//! Usage:
//!   shader_reflect <output.zig> <ident1>=<path1.json> [<ident2>=<path2.json> ...]

const std = @import("std");

const JsonAttr = struct {
    name: []const u8 = "",
    @"type": []const u8 = "",
    location: u32 = 0,
};

const JsonReflect = struct {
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
    inputs: []const JsonAttr = &.{},
    outputs: []const JsonAttr = &.{},
};

fn openFileAny(io: std.Io, path: []const u8) !std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openFileAbsolute(io, path, .{});
    }
    return std.Io.Dir.cwd().openFile(io, path, .{});
}

fn createFileAny(io: std.Io, path: []const u8) !std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(io, path, .{});
    }
    return std.Io.Dir.cwd().createFile(io, path, .{});
}

fn readAll(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try openFileAny(io, path);
    defer file.close(io);

    const st = try file.stat(io);
    const len: usize = @intCast(st.size);
    const buf = try gpa.alloc(u8, len);
    errdefer gpa.free(buf);

    var reader = file.reader(io, &.{});
    reader.interface.readSliceAll(buf) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.Unexpected,
        error.EndOfStream => return error.UnexpectedEndOfStream,
    };
    return buf;
}

fn writeZigString(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
}

const reflect_header =
    \\//! Auto-generated at build time from `shadercross -d JSON` reflection outputs.
    \\//! Do not edit manually.
    \\
    \\const rhi = @import("gamique_rhi");
    \\
    \\pub const ShaderReflection = rhi.ShaderReflection;
    \\pub const ComputeShaderReflection = rhi.ComputeShaderReflection;
    \\pub const ExpectedBindings = rhi.shader_reflection.ExpectedBindings;
    \\pub const ExpectedComputeBindings = rhi.shader_reflection.ExpectedComputeBindings;
    \\pub const toShaderDesc = rhi.shader_reflection.toShaderDesc;
    \\pub const toComputePipelineDesc = rhi.shader_reflection.toComputePipelineDesc;
    \\pub const isVertexFormatCompatible = rhi.shader_reflection.isVertexFormatCompatible;
    \\pub const assertVertexLayout = rhi.shader_reflection.assertVertexLayout;
    \\pub const assertBindings = rhi.shader_reflection.assertBindings;
    \\pub const assertResourceBindings = rhi.shader_reflection.assertResourceBindings;
    \\pub const assertComputeBindings = rhi.shader_reflection.assertComputeBindings;
    \\
    \\
;

fn appendReflectionEntry(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    ident: []const u8,
    json_bytes: []const u8,
) !void {
    var parsed = try std.json.parseFromSlice(JsonReflect, gpa, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const r = parsed.value;

    var buf: [512]u8 = undefined;
    if (r.threadcount_x > 0 or r.threadcount_y > 0 or r.threadcount_z > 0) {
        const cs_text = try std.fmt.bufPrint(&buf,
            "pub const {s}: ComputeShaderReflection = .{{\n" ++
                "    .samplers = {d},\n" ++
                "    .readonly_storage_textures = {d},\n" ++
                "    .readonly_storage_buffers = {d},\n" ++
                "    .readwrite_storage_textures = {d},\n" ++
                "    .readwrite_storage_buffers = {d},\n" ++
                "    .uniform_buffers = {d},\n" ++
                "    .threadcount_x = {d},\n" ++
                "    .threadcount_y = {d},\n" ++
                "    .threadcount_z = {d},\n" ++
                "}};\n\n",
            .{
                ident,
                r.samplers,
                r.readonly_storage_textures,
                r.readonly_storage_buffers,
                r.readwrite_storage_textures,
                r.readwrite_storage_buffers,
                r.uniform_buffers,
                @max(r.threadcount_x, 1),
                @max(r.threadcount_y, 1),
                @max(r.threadcount_z, 1),
            },
        );
        try out.appendSlice(gpa, cs_text);
        return;
    }

    const header = try std.fmt.bufPrint(&buf,
        "pub const {s}: ShaderReflection = .{{\n" ++
            "    .samplers = {d},\n" ++
            "    .storage_textures = {d},\n" ++
            "    .storage_buffers = {d},\n" ++
            "    .uniform_buffers = {d},\n" ++
            "    .inputs = &.{{\n",
        .{ ident, r.samplers, r.storage_textures, r.storage_buffers, r.uniform_buffers },
    );
    try out.appendSlice(gpa, header);

    for (r.inputs) |inp| {
        try out.appendSlice(gpa, "        .{ .name = ");
        try writeZigString(out, gpa, inp.name);
        try out.appendSlice(gpa, ", .hlsl_type = ");
        try writeZigString(out, gpa, inp.@"type");
        const loc_str = try std.fmt.bufPrint(&buf, ", .location = {d} }},\n", .{inp.location});
        try out.appendSlice(gpa, loc_str);
    }

    try out.appendSlice(gpa, "    },\n    .outputs = &.{\n");
    for (r.outputs) |outp| {
        try out.appendSlice(gpa, "        .{ .name = ");
        try writeZigString(out, gpa, outp.name);
        try out.appendSlice(gpa, ", .hlsl_type = ");
        try writeZigString(out, gpa, outp.@"type");
        const loc_str = try std.fmt.bufPrint(&buf, ", .location = {d} }},\n", .{outp.location});
        try out.appendSlice(gpa, loc_str);
    }

    try out.appendSlice(gpa, "    },\n};\n\n");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("Usage: shader_reflect <output.zig> <ident>=<json_path>...\n", .{});
        return error.InvalidArguments;
    }

    const out_path = args[1];

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try out.appendSlice(gpa, reflect_header);

    for (args[2..]) |spec| {
        const eq_idx = std.mem.indexOfScalar(u8, spec, '=') orelse {
            std.debug.print("Invalid shader reflection arg '{s}', expected <ident>=<json_path>\n", .{spec});
            return error.InvalidArguments;
        };
        const ident = spec[0..eq_idx];
        const json_path = spec[eq_idx + 1 ..];

        const json_bytes = try readAll(io, gpa, json_path);
        defer gpa.free(json_bytes);

        try appendReflectionEntry(&out, gpa, ident, json_bytes);
    }

    var out_file = try createFileAny(io, out_path);
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, out.items);
}

test "shader_reflect writeZigString escapes special characters" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    try writeZigString(&out, std.testing.allocator, "a\"b\\c\nd\re\tf");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\re\\tf\"", out.items);
}

test "shader_reflect appendReflectionEntry emits valid Zig reflection struct and rejects malformed JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    const sample_json =
        \\{
        \\  "samplers": 2,
        \\  "storage_textures": 1,
        \\  "storage_buffers": 3,
        \\  "uniform_buffers": 1,
        \\  "inputs": [
        \\    { "name": "in_pos", "type": "float3", "location": 0 },
        \\    { "name": "in_col", "type": "float4", "location": 1 }
        \\  ],
        \\  "outputs": [
        \\    { "name": "SV_Target0", "type": "float4", "location": 0 }
        \\  ]
        \\}
    ;

    try appendReflectionEntry(&out, std.testing.allocator, "test_shader", sample_json);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "pub const test_shader: ShaderReflection = .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".samplers = 2,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".storage_textures = 1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".storage_buffers = 3,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".uniform_buffers = 1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".{ .name = \"in_pos\", .hlsl_type = \"float3\", .location = 0 },") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".{ .name = \"SV_Target0\", .hlsl_type = \"float4\", .location = 0 },") != null);

    try std.testing.expectError(error.SyntaxError, appendReflectionEntry(&out, std.testing.allocator, "bad", "{ invalid json"));
}

test "shader_reflect appendReflectionEntry emits ComputeShaderReflection for compute JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    const compute_json =
        \\{
        \\  "samplers": 1,
        \\  "readonly_storage_textures": 0,
        \\  "readonly_storage_buffers": 2,
        \\  "readwrite_storage_textures": 1,
        \\  "readwrite_storage_buffers": 3,
        \\  "uniform_buffers": 1,
        \\  "threadcount_x": 64,
        \\  "threadcount_y": 1,
        \\  "threadcount_z": 1
        \\}
    ;

    try appendReflectionEntry(&out, std.testing.allocator, "test_cs", compute_json);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "pub const test_cs: ComputeShaderReflection = .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".readonly_storage_buffers = 2,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".readwrite_storage_textures = 1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".readwrite_storage_buffers = 3,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ".threadcount_x = 64,") != null);
}
