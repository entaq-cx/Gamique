//! glTF 2.0 / GLB scene, PBR material, PNG texture, skeletal skin, and animation loader.
//!
//! Zero external C dependencies: includes a pure-Zig PNG decoder (via `std.compress.flate`),
//! base64 data-URI decoder, GLB binary chunk parser, sparse/interleaved accessor reader,
//! and hierarchical `SkeletonPose` / `AnimationPlayer` evaluator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const mesh_mod = @import("mesh.zig");
const mat_mod = @import("material.zig");

pub const max_joints_per_skin: usize = 128;
pub const max_png_dimension: u32 = 16_384;
pub const max_png_rgba_bytes: usize = 256 * 1024 * 1024;

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    pixels: []u8, // RGBA8, length = width * height * 4

    pub fn deinit(self: *DecodedImage, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.pixels = &.{};
    }
};

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = a;
    const ib: i32 = b;
    const ic: i32 = c;
    const p = ia + ib - ic;
    const pa = @abs(p - ia);
    const pb = @abs(p - ib);
    const pc = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Decodes a standard 8-bit non-interlaced PNG image (Grayscale, RGB, Palette, Gray+Alpha, RGBA) into RGBA8.
pub fn decodePng(gpa: Allocator, png_bytes: []const u8) !DecodedImage {
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };
    if (png_bytes.len < 8 or !std.mem.eql(u8, png_bytes[0..8], &sig)) {
        return error.InvalidPngSignature;
    }

    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var saw_ihdr = false;
    var saw_iend = false;

    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var palette_len: usize = 0;
    var trns_gray: ?u16 = null;
    var trns_rgb: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var pos: usize = 8;
    while (pos + 12 <= png_bytes.len) {
        const chunk_len = std.mem.readInt(u32, png_bytes[pos..][0..4], .big);
        const chunk_type = png_bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = std.math.add(usize, data_start, @as(usize, chunk_len)) catch return error.TruncatedPng;
        const next_pos = std.math.add(usize, data_end, 4) catch return error.TruncatedPng;
        if (next_pos > png_bytes.len) return error.TruncatedPng;
        const chunk_data = png_bytes[data_start..data_end];
        pos = next_pos;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_len < 13) return error.InvalidPngHeader;
            width = std.mem.readInt(u32, chunk_data[0..4], .big);
            height = std.mem.readInt(u32, chunk_data[4..8], .big);
            bit_depth = chunk_data[8];
            color_type = chunk_data[9];
            const compression = chunk_data[10];
            const filter = chunk_data[11];
            interlace = chunk_data[12];
            if (width == 0 or height == 0 or width > max_png_dimension or height > max_png_dimension or compression != 0 or filter != 0) return error.UnsupportedPng;
            if (bit_depth != 8 or interlace != 0) return error.UnsupportedPng;
            saw_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            const count = @min(chunk_data.len / 3, 256);
            for (0..count) |i| {
                palette[i][0] = chunk_data[i * 3 + 0];
                palette[i][1] = chunk_data[i * 3 + 1];
                palette[i][2] = chunk_data[i * 3 + 2];
                palette[i][3] = 255;
            }
            palette_len = count;
        } else if (std.mem.eql(u8, chunk_type, "tRNS")) {
            if (color_type == 0 and chunk_data.len >= 2) {
                trns_gray = std.mem.readInt(u16, chunk_data[0..2], .big);
            } else if (color_type == 2 and chunk_data.len >= 6) {
                trns_rgb = .{
                    std.mem.readInt(u16, chunk_data[0..2], .big),
                    std.mem.readInt(u16, chunk_data[2..4], .big),
                    std.mem.readInt(u16, chunk_data[4..6], .big),
                };
            } else if (color_type == 3) {
                const count = @min(chunk_data.len, palette_len);
                for (0..count) |i| {
                    palette[i][3] = chunk_data[i];
                }
            }
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat.appendSlice(gpa, chunk_data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            saw_iend = true;
            break;
        }
    }

    if (!saw_ihdr or !saw_iend or idat.items.len == 0) return error.InvalidPng;

    const channels: usize = switch (color_type) {
        0 => 1, // Grayscale
        2 => 3, // RGB
        3 => 1, // Palette
        4 => 2, // Gray + Alpha
        6 => 4, // RGBA
        else => return error.UnsupportedPng,
    };

    const width_usize: usize = @intCast(width);
    const height_usize: usize = @intCast(height);
    const row_bytes = std.math.mul(usize, width_usize, channels) catch return error.UnsupportedPng;
    const stride_bytes = std.math.add(usize, row_bytes, 1) catch return error.UnsupportedPng;
    const raw_len = std.math.mul(usize, height_usize, stride_bytes) catch return error.UnsupportedPng;
    const pixel_count = std.math.mul(usize, width_usize, height_usize) catch return error.UnsupportedPng;
    const out_len = std.math.mul(usize, pixel_count, 4) catch return error.UnsupportedPng;
    if (out_len > max_png_rgba_bytes) return error.UnsupportedPng;

    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    const window_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window_buf);

    var in_reader = std.Io.Reader.fixed(idat.items);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, window_buf);
    decomp.reader.readSliceAll(raw) catch return error.InvalidPngCompression;

    const out_pixels = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out_pixels);

    const prev_row = try gpa.alloc(u8, row_bytes);
    defer gpa.free(prev_row);
    @memset(prev_row, 0);

    const cur_row = try gpa.alloc(u8, row_bytes);
    defer gpa.free(cur_row);

    const bpp = channels;
    for (0..height_usize) |y| {
        const src_row = raw[y * stride_bytes ..];
        const filter_type = src_row[0];
        const filtered = src_row[1 .. 1 + row_bytes];

        for (0..row_bytes) |x| {
            const left: u8 = if (x >= bpp) cur_row[x - bpp] else 0;
            const up: u8 = prev_row[x];
            const up_left: u8 = if (x >= bpp) prev_row[x - bpp] else 0;

            cur_row[x] = switch (filter_type) {
                0 => filtered[x],
                1 => filtered[x] +% left,
                2 => filtered[x] +% up,
                3 => filtered[x] +% @as(u8, @intCast((@as(u16, left) + @as(u16, up)) / 2)),
                4 => filtered[x] +% paethPredictor(left, up, up_left),
                else => return error.UnsupportedPngFilter,
            };
        }

        const dst_base = y * width_usize * 4;
        switch (color_type) {
            0 => for (0..width_usize) |x| {
                const g = cur_row[x];
                const alpha: u8 = if (trns_gray) |tg| (if (tg == @as(u16, g)) 0 else 255) else 255;
                out_pixels[dst_base + x * 4 + 0] = g;
                out_pixels[dst_base + x * 4 + 1] = g;
                out_pixels[dst_base + x * 4 + 2] = g;
                out_pixels[dst_base + x * 4 + 3] = alpha;
            },
            2 => for (0..width_usize) |x| {
                const r = cur_row[x * 3 + 0];
                const g = cur_row[x * 3 + 1];
                const b = cur_row[x * 3 + 2];
                const alpha: u8 = if (trns_rgb) |tc|
                    (if (tc[0] == @as(u16, r) and tc[1] == @as(u16, g) and tc[2] == @as(u16, b)) 0 else 255)
                else
                    255;
                out_pixels[dst_base + x * 4 + 0] = r;
                out_pixels[dst_base + x * 4 + 1] = g;
                out_pixels[dst_base + x * 4 + 2] = b;
                out_pixels[dst_base + x * 4 + 3] = alpha;
            },
            3 => for (0..width_usize) |x| {
                const idx = cur_row[x];
                const col = if (idx < palette_len) palette[idx] else [4]u8{ 255, 0, 255, 255 };
                @memcpy(out_pixels[dst_base + x * 4 ..][0..4], &col);
            },
            4 => for (0..width_usize) |x| {
                const g = cur_row[x * 2 + 0];
                const a = cur_row[x * 2 + 1];
                out_pixels[dst_base + x * 4 + 0] = g;
                out_pixels[dst_base + x * 4 + 1] = g;
                out_pixels[dst_base + x * 4 + 2] = g;
                out_pixels[dst_base + x * 4 + 3] = a;
            },
            6 => @memcpy(out_pixels[dst_base .. dst_base + row_bytes], cur_row),
            else => unreachable,
        }
        @memcpy(prev_row, cur_row);
    }

    return .{
        .width = width,
        .height = height,
        .pixels = out_pixels,
    };
}

fn appendPngChunk(out: *std.ArrayList(u8), gpa: Allocator, chunk_type: [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_be);
    try out.appendSlice(gpa, &chunk_type);
    try out.appendSlice(gpa, data);

    var crc = std.hash.Crc32.init();
    crc.update(&chunk_type);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(gpa, &crc_be);
}

/// Encodes RGBA8 pixels into a valid uncompressed (zlib stored-block) PNG byte buffer.
pub fn encodePngUncompressed(gpa: Allocator, width: u32, height: u32, rgba: []const u8) ![]u8 {
    if (width == 0 or height == 0) return error.InvalidImageSize;
    const pixel_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.InvalidImageSize;
    const expected_bytes = std.math.mul(usize, pixel_count, 4) catch return error.InvalidImageSize;
    if (rgba.len < expected_bytes) return error.InvalidImageSize;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&out, gpa, "IHDR".*, &ihdr);

    const row_bytes = @as(usize, width) * 4;
    const raw_len = @as(usize, height) * (1 + row_bytes);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    for (0..height) |y| {
        const dst = raw[y * (1 + row_bytes) ..];
        dst[0] = 0; // filter None
        @memcpy(dst[1 .. 1 + row_bytes], rgba[y * row_bytes ..][0..row_bytes]);
    }

    var adler: std.hash.Adler32 = .{};
    adler.update(raw);

    var zlib_buf: std.ArrayList(u8) = .empty;
    defer zlib_buf.deinit(gpa);
    try zlib_buf.appendSlice(gpa, &[_]u8{ 0x78, 0x01 });

    var offset: usize = 0;
    while (offset < raw.len) {
        const remain = raw.len - offset;
        const block_len: u16 = @intCast(@min(remain, 65535));
        const is_final: u8 = if (offset + block_len >= raw.len) 1 else 0;
        try zlib_buf.append(gpa, is_final);
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], block_len, .little);
        std.mem.writeInt(u16, hdr[2..4], ~block_len, .little);
        try zlib_buf.appendSlice(gpa, &hdr);
        try zlib_buf.appendSlice(gpa, raw[offset .. offset + block_len]);
        offset += block_len;
    }

    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler.adler, .big);
    try zlib_buf.appendSlice(gpa, &adler_be);

    try appendPngChunk(&out, gpa, "IDAT".*, zlib_buf.items);
    try appendPngChunk(&out, gpa, "IEND".*, &.{});
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// glTF 2.0 Scene Types
// ---------------------------------------------------------------------------

pub const GltfImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: *GltfImage, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.pixels = &.{};
    }
};

pub const GltfSampler = struct {
    min_filter: rhi.Filter = .linear,
    mag_filter: rhi.Filter = .linear,
    mipmap_mode: rhi.MipmapMode = .linear,
    wrap_s: rhi.AddressMode = .repeat,
    wrap_t: rhi.AddressMode = .repeat,
};

pub const GltfTexture = struct {
    image_index: ?usize = null,
    sampler_index: ?usize = null,
};

pub const GltfMaterial = struct {
    base_color_factor: math.Color = math.Color.white,
    metallic_factor: f32 = 1.0,
    roughness_factor: f32 = 1.0,
    occlusion_strength: f32 = 1.0,
    normal_scale: f32 = 1.0,
    emissive_factor: math.Vec3 = math.Vec3.zero,
    alpha_mode: mat_mod.AlphaMode = .opaque_mode,
    alpha_cutoff: f32 = 0.5,
    double_sided: bool = false,
    unlit: bool = false,
    base_color_tex: ?usize = null,
    metallic_roughness_tex: ?usize = null,
    normal_tex: ?usize = null,
    occlusion_tex: ?usize = null,
    emissive_tex: ?usize = null,
};

pub const GltfPrimitive = struct {
    mesh_data: mesh_mod.PbrMeshData,
    material_index: ?usize = null,
};

pub const GltfMesh = struct {
    primitives: []GltfPrimitive,

    pub fn deinit(self: *GltfMesh, gpa: Allocator) void {
        for (self.primitives) |*p| p.mesh_data.deinit(gpa);
        gpa.free(self.primitives);
        self.primitives = &.{};
    }
};

pub const GltfNode = struct {
    name: []u8,
    parent: ?usize = null,
    children: []usize,
    mesh: ?usize = null,
    skin: ?usize = null,
    translation: math.Vec3 = math.Vec3.zero,
    rotation: math.Quat = math.Quat.identity,
    scale: math.Vec3 = math.Vec3.one,
    has_matrix: bool = false,
    matrix: math.Mat4 = math.Mat4.identity,
};

pub const GltfSkin = struct {
    joints: []usize,
    inverse_bind_matrices: []math.Mat4,
    skeleton_root: ?usize = null,
};

pub const Interpolation = enum {
    linear,
    step,
    cubicspline,
};

pub const TargetPath = enum {
    translation,
    rotation,
    scale,
};

pub const AnimationSampler = struct {
    input_times: []f32,
    output_values: []f32, // 3 floats per key (or 9 for cubicspline) for T/S; 4 (or 12) for R
    interpolation: Interpolation = .linear,
};

pub const AnimationChannel = struct {
    sampler_index: usize,
    target_node: usize,
    path: TargetPath,
};

pub const GltfAnimationClip = struct {
    name: []u8,
    duration: f32,
    samplers: []AnimationSampler,
    channels: []AnimationChannel,

    pub fn deinit(self: *GltfAnimationClip, gpa: Allocator) void {
        gpa.free(self.name);
        for (self.samplers) |s| {
            gpa.free(s.input_times);
            gpa.free(s.output_values);
        }
        gpa.free(self.samplers);
        gpa.free(self.channels);
    }
};

pub const GltfScene = struct {
    gpa: Allocator,
    images: []GltfImage = &.{},
    samplers: []GltfSampler = &.{},
    textures: []GltfTexture = &.{},
    materials: []GltfMaterial = &.{},
    meshes: []GltfMesh = &.{},
    nodes: []GltfNode = &.{},
    root_nodes: []usize = &.{},
    skins: []GltfSkin = &.{},
    animations: []GltfAnimationClip = &.{},

    pub fn deinit(self: *GltfScene) void {
        for (self.images) |*img| img.deinit(self.gpa);
        self.gpa.free(self.images);
        self.gpa.free(self.samplers);
        self.gpa.free(self.textures);
        self.gpa.free(self.materials);
        for (self.meshes) |*m| m.deinit(self.gpa);
        self.gpa.free(self.meshes);
        for (self.nodes) |n| {
            self.gpa.free(n.name);
            self.gpa.free(n.children);
        }
        self.gpa.free(self.nodes);
        self.gpa.free(self.root_nodes);
        for (self.skins) |sk| {
            self.gpa.free(sk.joints);
            self.gpa.free(sk.inverse_bind_matrices);
        }
        self.gpa.free(self.skins);
        for (self.animations) |*anim| anim.deinit(self.gpa);
        self.gpa.free(self.animations);
    }
};

// ---------------------------------------------------------------------------
// Skeletal Pose & Animation Evaluator
// ---------------------------------------------------------------------------

fn decomposeMatrixTRS(m: math.Mat4) struct { t: math.Vec3, r: math.Quat, s: math.Vec3 } {
    const t = math.Vec3.init(m.cols[3][0], m.cols[3][1], m.cols[3][2]);
    const c0 = math.Vec3.init(m.cols[0][0], m.cols[0][1], m.cols[0][2]);
    const c1 = math.Vec3.init(m.cols[1][0], m.cols[1][1], m.cols[1][2]);
    const c2 = math.Vec3.init(m.cols[2][0], m.cols[2][1], m.cols[2][2]);

    var sx = c0.length();
    const sy = c1.length();
    const sz = c2.length();
    if (c0.cross(c1).dot(c2) < 0.0) {
        sx = -sx;
    }

    const r0 = if (@abs(sx) > 1e-8) c0.scale(1.0 / sx) else math.Vec3.unit_x;
    const r1 = if (@abs(sy) > 1e-8) c1.scale(1.0 / sy) else math.Vec3.unit_y;
    const r2 = if (@abs(sz) > 1e-8) c2.scale(1.0 / sz) else math.Vec3.unit_z;

    const m00 = r0.x;
    const m10 = r0.y;
    const m20 = r0.z;
    const m01 = r1.x;
    const m11 = r1.y;
    const m21 = r1.z;
    const m02 = r2.x;
    const m12 = r2.y;
    const m22 = r2.z;

    const trace = m00 + m11 + m22;
    var q: math.Quat = math.Quat.identity;
    if (trace > 0.0) {
        const s = 2.0 * @sqrt(trace + 1.0);
        q = math.Quat.init((m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25 * s);
    } else if (m00 > m11 and m00 > m22) {
        const s = 2.0 * @sqrt(@max(1.0 + m00 - m11 - m22, 1e-12));
        q = math.Quat.init(0.25 * s, (m10 + m01) / s, (m02 + m20) / s, (m21 - m12) / s);
    } else if (m11 > m22) {
        const s = 2.0 * @sqrt(@max(1.0 + m11 - m00 - m22, 1e-12));
        q = math.Quat.init((m10 + m01) / s, 0.25 * s, (m21 + m12) / s, (m02 - m20) / s);
    } else {
        const s = 2.0 * @sqrt(@max(1.0 + m22 - m00 - m11, 1e-12));
        q = math.Quat.init((m02 + m20) / s, (m21 + m12) / s, 0.25 * s, (m10 - m01) / s);
    }
    return .{
        .t = t,
        .r = q.normalize(),
        .s = math.Vec3.init(sx, sy, sz),
    };
}

fn vec3ApproxEql(a: math.Vec3, b: math.Vec3) bool {
    return @abs(a.x - b.x) <= 1e-6 and @abs(a.y - b.y) <= 1e-6 and @abs(a.z - b.z) <= 1e-6;
}

fn quatApproxEql(a: math.Quat, b: math.Quat) bool {
    const same = @abs(a.x - b.x) <= 1e-6 and @abs(a.y - b.y) <= 1e-6 and @abs(a.z - b.z) <= 1e-6 and @abs(a.w - b.w) <= 1e-6;
    const neg = @abs(a.x + b.x) <= 1e-6 and @abs(a.y + b.y) <= 1e-6 and @abs(a.z + b.z) <= 1e-6 and @abs(a.w + b.w) <= 1e-6;
    return same or neg;
}

pub const SkeletonPose = struct {
    gpa: Allocator,
    translations: []math.Vec3,
    rotations: []math.Quat,
    scales: []math.Vec3,
    trs_overridden: []bool,
    world_matrices: []math.Mat4,
    joint_matrices: []math.Mat4,
    visiting: []bool,

    pub fn init(gpa: Allocator, scene: *const GltfScene) !SkeletonPose {
        const n = scene.nodes.len;
        const tr = try gpa.alloc(math.Vec3, n);
        errdefer gpa.free(tr);
        const ro = try gpa.alloc(math.Quat, n);
        errdefer gpa.free(ro);
        const sc = try gpa.alloc(math.Vec3, n);
        errdefer gpa.free(sc);
        const ov = try gpa.alloc(bool, n);
        errdefer gpa.free(ov);
        const wm = try gpa.alloc(math.Mat4, n);
        errdefer gpa.free(wm);
        const vis = try gpa.alloc(bool, n);
        errdefer gpa.free(vis);
        @memset(vis, false);

        var max_j: usize = 0;
        for (scene.skins) |sk| max_j = @max(max_j, sk.joints.len);
        const jm = try gpa.alloc(math.Mat4, max_j);
        errdefer gpa.free(jm);
        @memset(jm, math.Mat4.identity);

        var pose: SkeletonPose = .{
            .gpa = gpa,
            .translations = tr,
            .rotations = ro,
            .scales = sc,
            .trs_overridden = ov,
            .world_matrices = wm,
            .joint_matrices = jm,
            .visiting = vis,
        };
        pose.resetToBindPose(scene);
        return pose;
    }

    pub fn deinit(self: *SkeletonPose) void {
        self.gpa.free(self.translations);
        self.gpa.free(self.rotations);
        self.gpa.free(self.scales);
        self.gpa.free(self.trs_overridden);
        self.gpa.free(self.world_matrices);
        self.gpa.free(self.joint_matrices);
        self.gpa.free(self.visiting);
    }

    pub fn resetToBindPose(self: *SkeletonPose, scene: *const GltfScene) void {
        for (scene.nodes, 0..) |node, i| {
            self.translations[i] = node.translation;
            self.rotations[i] = node.rotation;
            self.scales[i] = node.scale;
            self.trs_overridden[i] = false;
        }
    }

    pub fn sampleClip(self: *SkeletonPose, scene: *const GltfScene, clip_index: usize, time_s: f32, looping: bool) void {
        if (clip_index >= scene.animations.len) return;
        const clip = scene.animations[clip_index];
        const t = if (clip.duration <= 1e-6) 0.0 else if (looping) @mod(time_s, clip.duration) else std.math.clamp(time_s, 0.0, clip.duration);

        for (clip.channels) |ch| {
            if (ch.target_node >= self.translations.len or ch.sampler_index >= clip.samplers.len) continue;
            const smp = clip.samplers[ch.sampler_index];
            if (smp.input_times.len == 0) continue;

            const stride: usize = switch (ch.path) {
                .translation, .scale => 3,
                .rotation => 4,
            };
            const mul_k: usize = if (smp.interpolation == .cubicspline) 3 else 1;
            const required_vals = std.math.mul(usize, smp.input_times.len, stride * mul_k) catch continue;
            if (smp.output_values.len < required_vals) continue;

            const val = evaluateSampler(smp, t, stride);
            switch (ch.path) {
                .translation => self.translations[ch.target_node] = math.Vec3.init(val[0], val[1], val[2]),
                .scale => self.scales[ch.target_node] = math.Vec3.init(val[0], val[1], val[2]),
                .rotation => self.rotations[ch.target_node] = math.Quat.init(val[0], val[1], val[2], val[3]).normalize(),
            }
            self.trs_overridden[ch.target_node] = true;
        }
    }

    pub fn blendWith(self: *SkeletonPose, other: *const SkeletonPose, alpha: f32) void {
        const w = std.math.clamp(alpha, 0.0, 1.0);
        const n = @min(self.translations.len, other.translations.len);
        for (0..n) |i| {
            self.translations[i] = self.translations[i].lerp(other.translations[i], w);
            self.rotations[i] = self.rotations[i].slerp(other.rotations[i], w);
            self.scales[i] = self.scales[i].lerp(other.scales[i], w);
            if (other.trs_overridden[i]) self.trs_overridden[i] = true;
        }
    }

    pub fn updateWorldTransforms(self: *SkeletonPose, scene: *const GltfScene) void {
        @memset(self.visiting, false);
        for (scene.root_nodes) |root_idx| {
            self.updateNodeRecursive(scene, root_idx, math.Mat4.identity, 0);
        }
    }

    fn updateNodeRecursive(self: *SkeletonPose, scene: *const GltfScene, node_idx: usize, parent_world: math.Mat4, depth: usize) void {
        if (node_idx >= scene.nodes.len or node_idx >= self.world_matrices.len) return;
        if (depth >= scene.nodes.len or self.visiting[node_idx]) return;
        self.visiting[node_idx] = true;
        defer self.visiting[node_idx] = false;

        const node = scene.nodes[node_idx];
        const use_raw_matrix = node.has_matrix and !self.trs_overridden[node_idx] and
            vec3ApproxEql(self.translations[node_idx], node.translation) and
            quatApproxEql(self.rotations[node_idx], node.rotation) and
            vec3ApproxEql(self.scales[node_idx], node.scale);
        const local = if (use_raw_matrix)
            node.matrix
        else
            math.Mat4.fromTRS(self.translations[node_idx], self.rotations[node_idx], self.scales[node_idx]);
        const world = parent_world.mul(local);
        self.world_matrices[node_idx] = world;
        for (node.children) |child_idx| {
            self.updateNodeRecursive(scene, child_idx, world, depth + 1);
        }
    }

    /// Computes final GPU skinning matrices for `skin_index` relative to `mesh_node_idx`.
    pub fn computeSkinMatrices(self: *SkeletonPose, scene: *const GltfScene, skin_index: usize, mesh_node_idx: usize) []const math.Mat4 {
        if (skin_index >= scene.skins.len) return &.{};
        const sk = scene.skins[skin_index];
        const inv_mesh = if (mesh_node_idx < self.world_matrices.len)
            (self.world_matrices[mesh_node_idx].inverse() orelse math.Mat4.identity)
        else
            math.Mat4.identity;

        const count = @min(sk.joints.len, @min(self.joint_matrices.len, max_joints_per_skin));
        for (0..count) |i| {
            const j_node = sk.joints[i];
            const j_world = if (j_node < self.world_matrices.len) self.world_matrices[j_node] else math.Mat4.identity;
            const ibm = if (i < sk.inverse_bind_matrices.len) sk.inverse_bind_matrices[i] else math.Mat4.identity;
            self.joint_matrices[i] = inv_mesh.mul(j_world).mul(ibm);
        }
        return self.joint_matrices[0..count];
    }
};

fn evaluateSampler(smp: AnimationSampler, t: f32, stride: usize) [4]f32 {
    var out = [4]f32{ 0, 0, 0, if (stride == 4) 1 else 0 };
    const times = smp.input_times;
    if (times.len == 0 or stride == 0 or stride > 4) return out;

    const mul_k: usize = if (smp.interpolation == .cubicspline) 3 else 1;
    const val_offset: usize = if (smp.interpolation == .cubicspline) stride else 0;
    const required_vals = std.math.mul(usize, times.len, stride * mul_k) catch return out;
    if (smp.output_values.len < required_vals) return out;

    if (t <= times[0] or times.len == 1) {
        for (0..stride) |c| out[c] = smp.output_values[val_offset + c];
        return out;
    }
    const last = times.len - 1;
    if (t >= times[last]) {
        const base = last * stride * mul_k + val_offset;
        for (0..stride) |c| out[c] = smp.output_values[base + c];
        return out;
    }

    // Binary search interval [lo, lo + 1]
    var lo: usize = 0;
    var hi: usize = last;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (times[mid] <= t) lo = mid else hi = mid;
    }

    const t0 = times[lo];
    const t1 = times[lo + 1];
    const dt = @max(t1 - t0, 1e-6);
    const u = std.math.clamp((t - t0) / dt, 0.0, 1.0);

    if (smp.interpolation == .step) {
        const base = lo * stride;
        for (0..stride) |c| out[c] = smp.output_values[base + c];
        return out;
    }

    if (smp.interpolation == .linear) {
        const b0 = lo * stride;
        const b1 = (lo + 1) * stride;
        if (stride == 4) {
            const q0 = math.Quat.init(smp.output_values[b0], smp.output_values[b0 + 1], smp.output_values[b0 + 2], smp.output_values[b0 + 3]).normalize();
            const q1 = math.Quat.init(smp.output_values[b1], smp.output_values[b1 + 1], smp.output_values[b1 + 2], smp.output_values[b1 + 3]).normalize();
            const q = q0.slerp(q1, u);
            return .{ q.x, q.y, q.z, q.w };
        }
        for (0..stride) |c| {
            out[c] = smp.output_values[b0 + c] * (1.0 - u) + smp.output_values[b1 + c] * u;
        }
        return out;
    }

    // Hermite cubic spline (glTF 2.0 Appendix C: [inTangent, value, outTangent])
    const uu2 = u * u;
    const uu3 = uu2 * u;
    const h00 = 2.0 * uu3 - 3.0 * uu2 + 1.0;
    const h10 = uu3 - 2.0 * uu2 + u;
    const h01 = -2.0 * uu3 + 3.0 * uu2;
    const h11 = uu3 - uu2;

    const k0_base = lo * stride * 3;
    const k1_base = (lo + 1) * stride * 3;
    for (0..stride) |c| {
        const p0 = smp.output_values[k0_base + stride + c];
        const m0 = smp.output_values[k0_base + stride * 2 + c] * dt;
        const p1 = smp.output_values[k1_base + stride + c];
        const m1 = smp.output_values[k1_base + c] * dt;
        out[c] = h00 * p0 + h10 * m0 + h01 * p1 + h11 * m1;
    }
    return out;
}

// ---------------------------------------------------------------------------
// JSON Schema & Buffer / Accessor Readers
// ---------------------------------------------------------------------------

const JsonBuffer = struct {
    uri: ?[]const u8 = null,
    byteLength: usize = 0,
};

const JsonBufferView = struct {
    buffer: usize = 0,
    byteOffset: usize = 0,
    byteLength: usize = 0,
    byteStride: ?usize = null,
};

const JsonAccessorSparseIndices = struct {
    bufferView: usize = 0,
    byteOffset: usize = 0,
    componentType: u32 = 5123,
};

const JsonAccessorSparseValues = struct {
    bufferView: usize = 0,
    byteOffset: usize = 0,
};

const JsonAccessorSparse = struct {
    count: usize = 0,
    indices: JsonAccessorSparseIndices,
    values: JsonAccessorSparseValues,
};

const JsonAccessor = struct {
    bufferView: ?usize = null,
    byteOffset: usize = 0,
    componentType: u32 = 5126,
    normalized: bool = false,
    count: usize = 0,
    type: []const u8 = "SCALAR",
    sparse: ?JsonAccessorSparse = null,
};

const JsonTextureInfo = struct {
    index: usize,
};

const JsonPbrMetallicRoughness = struct {
    baseColorFactor: [4]f32 = .{ 1, 1, 1, 1 },
    baseColorTexture: ?JsonTextureInfo = null,
    metallicFactor: f32 = 1.0,
    roughnessFactor: f32 = 1.0,
    metallicRoughnessTexture: ?JsonTextureInfo = null,
};

const JsonNormalTextureInfo = struct {
    index: usize,
    scale: f32 = 1.0,
};

const JsonOcclusionTextureInfo = struct {
    index: usize,
    strength: f32 = 1.0,
};

const JsonMaterialExtensions = struct {
    KHR_materials_unlit: ?std.json.Value = null,
};

const JsonMaterial = struct {
    name: ?[]const u8 = null,
    pbrMetallicRoughness: ?JsonPbrMetallicRoughness = null,
    normalTexture: ?JsonNormalTextureInfo = null,
    occlusionTexture: ?JsonOcclusionTextureInfo = null,
    emissiveTexture: ?JsonTextureInfo = null,
    emissiveFactor: [3]f32 = .{ 0, 0, 0 },
    alphaMode: ?[]const u8 = null,
    alphaCutoff: f32 = 0.5,
    doubleSided: bool = false,
    extensions: ?JsonMaterialExtensions = null,
};

const JsonImage = struct {
    uri: ?[]const u8 = null,
    bufferView: ?usize = null,
    mimeType: ?[]const u8 = null,
};

const JsonSampler = struct {
    magFilter: ?u32 = null,
    minFilter: ?u32 = null,
    wrapS: u32 = 10497,
    wrapT: u32 = 10497,
};

const JsonTexture = struct {
    sampler: ?usize = null,
    source: ?usize = null,
};

const JsonPrimitive = struct {
    attributes: std.json.Value,
    indices: ?usize = null,
    material: ?usize = null,
    mode: u32 = 4,
};

const JsonMesh = struct {
    primitives: []const JsonPrimitive = &.{},
};

const JsonNode = struct {
    name: ?[]const u8 = null,
    children: []const usize = &.{},
    mesh: ?usize = null,
    skin: ?usize = null,
    matrix: ?[16]f32 = null,
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
};

const JsonSkin = struct {
    inverseBindMatrices: ?usize = null,
    skeleton: ?usize = null,
    joints: []const usize = &.{},
};

const JsonAnimationSampler = struct {
    input: usize,
    interpolation: []const u8 = "LINEAR",
    output: usize,
};

const JsonAnimationChannelTarget = struct {
    node: ?usize = null,
    path: []const u8,
};

const JsonAnimationChannel = struct {
    sampler: usize,
    target: JsonAnimationChannelTarget,
};

const JsonAnimation = struct {
    name: ?[]const u8 = null,
    samplers: []const JsonAnimationSampler = &.{},
    channels: []const JsonAnimationChannel = &.{},
};

const JsonSceneEntry = struct {
    nodes: []const usize = &.{},
};

const JsonGltf = struct {
    scene: usize = 0,
    scenes: []const JsonSceneEntry = &.{},
    buffers: []const JsonBuffer = &.{},
    bufferViews: []const JsonBufferView = &.{},
    accessors: []const JsonAccessor = &.{},
    images: []const JsonImage = &.{},
    samplers: []const JsonSampler = &.{},
    textures: []const JsonTexture = &.{},
    materials: []const JsonMaterial = &.{},
    meshes: []const JsonMesh = &.{},
    nodes: []const JsonNode = &.{},
    skins: []const JsonSkin = &.{},
    animations: []const JsonAnimation = &.{},
};

fn componentSize(component_type: u32) !usize {
    return switch (component_type) {
        5120, 5121 => 1, // BYTE, UNSIGNED_BYTE
        5122, 5123 => 2, // SHORT, UNSIGNED_SHORT
        5125, 5126 => 4, // UNSIGNED_INT, FLOAT
        else => error.InvalidComponentType,
    };
}

fn typeComponents(type_str: []const u8) !usize {
    if (std.mem.eql(u8, type_str, "SCALAR")) return 1;
    if (std.mem.eql(u8, type_str, "VEC2")) return 2;
    if (std.mem.eql(u8, type_str, "VEC3")) return 3;
    if (std.mem.eql(u8, type_str, "VEC4")) return 4;
    if (std.mem.eql(u8, type_str, "MAT4")) return 16;
    return error.UnsupportedAccessorType;
}

fn readComponentF32(bytes: []const u8, component_type: u32, normalized: bool) f32 {
    return switch (component_type) {
        5126 => @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        5121 => blk: {
            const v = @as(f32, @floatFromInt(bytes[0]));
            break :blk if (normalized) v / 255.0 else v;
        },
        5120 => blk: {
            const iv: i8 = @bitCast(bytes[0]);
            const v = @as(f32, @floatFromInt(iv));
            break :blk if (normalized) @max(v / 127.0, -1.0) else v;
        },
        5123 => blk: {
            const v = @as(f32, @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)));
            break :blk if (normalized) v / 65535.0 else v;
        },
        5122 => blk: {
            const iv = std.mem.readInt(i16, bytes[0..2], .little);
            const v = @as(f32, @floatFromInt(iv));
            break :blk if (normalized) @max(v / 32767.0, -1.0) else v;
        },
        5125 => @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)),
        else => 0.0,
    };
}

fn readComponentU32(bytes: []const u8, component_type: u32) u32 {
    return switch (component_type) {
        5121 => bytes[0],
        5123 => std.mem.readInt(u16, bytes[0..2], .little),
        5125 => std.mem.readInt(u32, bytes[0..4], .little),
        else => 0,
    };
}

fn readAccessorFloats(
    gpa: Allocator,
    root: JsonGltf,
    buffers: []const []const u8,
    acc_idx: usize,
) ![]f32 {
    if (acc_idx >= root.accessors.len) return error.InvalidAccessorIndex;
    const acc = root.accessors[acc_idx];
    const num_comp = try typeComponents(acc.type);
    const comp_sz = try componentSize(acc.componentType);
    const elem_sz = num_comp * comp_sz;

    const total_floats = std.math.mul(usize, acc.count, num_comp) catch return error.AccessorOutOfBounds;
    const out = try gpa.alloc(f32, total_floats);
    errdefer gpa.free(out);
    @memset(out, 0.0);

    if (acc.bufferView) |bv_idx| {
        if (bv_idx >= root.bufferViews.len) return error.InvalidBufferViewIndex;
        const bv = root.bufferViews[bv_idx];
        if (bv.buffer >= buffers.len) return error.InvalidBufferIndex;
        const buf = buffers[bv.buffer];
        const bv_end = std.math.add(usize, bv.byteOffset, bv.byteLength) catch return error.AccessorOutOfBounds;
        if (bv_end > buf.len) return error.AccessorOutOfBounds;

        const stride = bv.byteStride orelse elem_sz;
        const base_off = std.math.add(usize, bv.byteOffset, acc.byteOffset) catch return error.AccessorOutOfBounds;

        for (0..acc.count) |i| {
            const step = std.math.mul(usize, i, stride) catch return error.AccessorOutOfBounds;
            const elem_off = std.math.add(usize, base_off, step) catch return error.AccessorOutOfBounds;
            const elem_end = std.math.add(usize, elem_off, elem_sz) catch return error.AccessorOutOfBounds;
            if (elem_end > bv_end) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[i * num_comp + c] = readComponentF32(buf[elem_off + c * comp_sz ..], acc.componentType, acc.normalized);
            }
        }
    }

    if (acc.sparse) |sp| {
        if (sp.indices.bufferView >= root.bufferViews.len or sp.values.bufferView >= root.bufferViews.len) {
            return error.InvalidBufferViewIndex;
        }
        if (sp.indices.componentType != 5121 and sp.indices.componentType != 5123 and sp.indices.componentType != 5125) {
            return error.InvalidComponentType;
        }
        const idx_bv = root.bufferViews[sp.indices.bufferView];
        const val_bv = root.bufferViews[sp.values.bufferView];
        if (idx_bv.buffer >= buffers.len or val_bv.buffer >= buffers.len) return error.InvalidBufferIndex;

        const idx_buf = buffers[idx_bv.buffer];
        const val_buf = buffers[val_bv.buffer];
        const idx_bv_end = std.math.add(usize, idx_bv.byteOffset, idx_bv.byteLength) catch return error.AccessorOutOfBounds;
        const val_bv_end = std.math.add(usize, val_bv.byteOffset, val_bv.byteLength) catch return error.AccessorOutOfBounds;
        if (idx_bv_end > idx_buf.len or val_bv_end > val_buf.len) return error.AccessorOutOfBounds;

        const idx_comp_sz = try componentSize(sp.indices.componentType);
        const idx_base = std.math.add(usize, idx_bv.byteOffset, sp.indices.byteOffset) catch return error.AccessorOutOfBounds;
        const val_base = std.math.add(usize, val_bv.byteOffset, sp.values.byteOffset) catch return error.AccessorOutOfBounds;

        for (0..sp.count) |si| {
            const idx_step = std.math.mul(usize, si, idx_comp_sz) catch return error.AccessorOutOfBounds;
            const idx_off = std.math.add(usize, idx_base, idx_step) catch return error.AccessorOutOfBounds;
            const idx_end = std.math.add(usize, idx_off, idx_comp_sz) catch return error.AccessorOutOfBounds;
            if (idx_end > idx_bv_end) return error.AccessorOutOfBounds;

            const v_step = std.math.mul(usize, si, elem_sz) catch return error.AccessorOutOfBounds;
            const v_off = std.math.add(usize, val_base, v_step) catch return error.AccessorOutOfBounds;
            const v_end = std.math.add(usize, v_off, elem_sz) catch return error.AccessorOutOfBounds;
            if (v_end > val_bv_end) return error.AccessorOutOfBounds;

            const target_idx = readComponentU32(idx_buf[idx_off..], sp.indices.componentType);
            if (target_idx >= acc.count) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[@as(usize, target_idx) * num_comp + c] = readComponentF32(val_buf[v_off + c * comp_sz ..], acc.componentType, acc.normalized);
            }
        }
    }
    return out;
}

fn validateAccessor(
    root: JsonGltf,
    acc_idx: usize,
    allowed_types: []const []const u8,
    allowed_components: []const u32,
) !JsonAccessor {
    if (acc_idx >= root.accessors.len) return error.InvalidAccessorIndex;
    const acc = root.accessors[acc_idx];
    var type_ok = false;
    for (allowed_types) |t| {
        if (std.mem.eql(u8, acc.type, t)) {
            type_ok = true;
            break;
        }
    }
    if (!type_ok) return error.UnsupportedAccessorType;

    var comp_ok = false;
    for (allowed_components) |ct| {
        if (acc.componentType == ct) {
            comp_ok = true;
            break;
        }
    }
    if (!comp_ok) return error.InvalidComponentType;
    return acc;
}

fn validateNodeHierarchy(gpa: Allocator, nodes: []const GltfNode) !void {
    if (nodes.len == 0) return;
    const colors = try gpa.alloc(u8, nodes.len);
    defer gpa.free(colors);
    @memset(colors, 0); // 0 = unvisited, 1 = visiting, 2 = visited

    const Frame = struct {
        node: usize,
        child_cursor: usize,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);

    for (0..nodes.len) |start| {
        if (colors[start] != 0) continue;
        colors[start] = 1;
        try stack.append(gpa, .{ .node = start, .child_cursor = 0 });

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const children = nodes[top.node].children;
            if (top.child_cursor >= children.len) {
                colors[top.node] = 2;
                _ = stack.pop();
                continue;
            }
            const child = children[top.child_cursor];
            top.child_cursor += 1;
            if (child >= nodes.len) continue;
            if (colors[child] == 1) return error.CyclicNodeHierarchy;
            if (colors[child] == 0) {
                colors[child] = 1;
                try stack.append(gpa, .{ .node = child, .child_cursor = 0 });
            }
        }
    }
}

fn readAccessorU32(
    gpa: Allocator,
    root: JsonGltf,
    buffers: []const []const u8,
    acc_idx: usize,
) ![]u32 {
    if (acc_idx >= root.accessors.len) return error.InvalidAccessorIndex;
    const acc = root.accessors[acc_idx];
    if (acc.componentType != 5121 and acc.componentType != 5123 and acc.componentType != 5125) {
        return error.InvalidComponentType;
    }
    const num_comp = try typeComponents(acc.type);
    const comp_sz = try componentSize(acc.componentType);
    const elem_sz = num_comp * comp_sz;

    const total_u32s = std.math.mul(usize, acc.count, num_comp) catch return error.AccessorOutOfBounds;
    const out = try gpa.alloc(u32, total_u32s);
    errdefer gpa.free(out);
    @memset(out, 0);

    if (acc.bufferView) |bv_idx| {
        if (bv_idx >= root.bufferViews.len) return error.InvalidBufferViewIndex;
        const bv = root.bufferViews[bv_idx];
        if (bv.buffer >= buffers.len) return error.InvalidBufferIndex;
        const buf = buffers[bv.buffer];
        const bv_end = std.math.add(usize, bv.byteOffset, bv.byteLength) catch return error.AccessorOutOfBounds;
        if (bv_end > buf.len) return error.AccessorOutOfBounds;

        const stride = bv.byteStride orelse elem_sz;
        const base_off = std.math.add(usize, bv.byteOffset, acc.byteOffset) catch return error.AccessorOutOfBounds;

        for (0..acc.count) |i| {
            const step = std.math.mul(usize, i, stride) catch return error.AccessorOutOfBounds;
            const elem_off = std.math.add(usize, base_off, step) catch return error.AccessorOutOfBounds;
            const elem_end = std.math.add(usize, elem_off, elem_sz) catch return error.AccessorOutOfBounds;
            if (elem_end > bv_end) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[i * num_comp + c] = readComponentU32(buf[elem_off + c * comp_sz ..], acc.componentType);
            }
        }
    }

    if (acc.sparse) |sp| {
        if (sp.indices.bufferView >= root.bufferViews.len or sp.values.bufferView >= root.bufferViews.len) {
            return error.InvalidBufferViewIndex;
        }
        if (sp.indices.componentType != 5121 and sp.indices.componentType != 5123 and sp.indices.componentType != 5125) {
            return error.InvalidComponentType;
        }
        const idx_bv = root.bufferViews[sp.indices.bufferView];
        const val_bv = root.bufferViews[sp.values.bufferView];
        if (idx_bv.buffer >= buffers.len or val_bv.buffer >= buffers.len) return error.InvalidBufferIndex;

        const idx_buf = buffers[idx_bv.buffer];
        const val_buf = buffers[val_bv.buffer];
        const idx_bv_end = std.math.add(usize, idx_bv.byteOffset, idx_bv.byteLength) catch return error.AccessorOutOfBounds;
        const val_bv_end = std.math.add(usize, val_bv.byteOffset, val_bv.byteLength) catch return error.AccessorOutOfBounds;
        if (idx_bv_end > idx_buf.len or val_bv_end > val_buf.len) return error.AccessorOutOfBounds;

        const idx_comp_sz = try componentSize(sp.indices.componentType);
        const idx_base = std.math.add(usize, idx_bv.byteOffset, sp.indices.byteOffset) catch return error.AccessorOutOfBounds;
        const val_base = std.math.add(usize, val_bv.byteOffset, sp.values.byteOffset) catch return error.AccessorOutOfBounds;

        for (0..sp.count) |si| {
            const idx_step = std.math.mul(usize, si, idx_comp_sz) catch return error.AccessorOutOfBounds;
            const idx_off = std.math.add(usize, idx_base, idx_step) catch return error.AccessorOutOfBounds;
            const idx_end = std.math.add(usize, idx_off, idx_comp_sz) catch return error.AccessorOutOfBounds;
            if (idx_end > idx_bv_end) return error.AccessorOutOfBounds;

            const v_step = std.math.mul(usize, si, elem_sz) catch return error.AccessorOutOfBounds;
            const v_off = std.math.add(usize, val_base, v_step) catch return error.AccessorOutOfBounds;
            const v_end = std.math.add(usize, v_off, elem_sz) catch return error.AccessorOutOfBounds;
            if (v_end > val_bv_end) return error.AccessorOutOfBounds;

            const target_idx = readComponentU32(idx_buf[idx_off..], sp.indices.componentType);
            if (target_idx >= acc.count) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[@as(usize, target_idx) * num_comp + c] = readComponentU32(val_buf[v_off + c * comp_sz ..], acc.componentType);
            }
        }
    }
    return out;
}

fn decodeDataUri(gpa: Allocator, uri: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, uri, "data:")) return null;
    const comma_idx = std.mem.indexOfScalar(u8, uri, ',') orelse return error.InvalidDataUri;
    const meta = uri[0..comma_idx];
    const payload = uri[comma_idx + 1 ..];
    if (std.mem.indexOf(u8, meta, ";base64") == null) return error.UnsupportedDataUri;

    const dec = std.base64.standard.Decoder;
    const max_len = try dec.calcSizeForSlice(payload);
    const out = try gpa.alloc(u8, max_len);
    errdefer gpa.free(out);
    try dec.decode(out, payload);
    return out;
}

fn readExternalFile(gpa: Allocator, io: core.Io, base_dir: ?[]const u8, rel_path: []const u8) ![]u8 {
    const full_path = if (base_dir) |bd|
        if (bd.len > 0) try std.fs.path.join(gpa, &.{ bd, rel_path }) else try gpa.dupe(u8, rel_path)
    else
        try gpa.dupe(u8, rel_path);
    defer gpa.free(full_path);

    if (std.fs.path.isAbsolute(full_path)) {
        var file = try std.Io.Dir.openFileAbsolute(io, full_path, .{});
        defer file.close(io);
        const st = try file.stat(io);
        const len: usize = @intCast(st.size);
        const out = try gpa.alloc(u8, len);
        errdefer gpa.free(out);
        var reader = file.reader(io, &.{});
        reader.interface.readSliceAll(out) catch return error.UnexpectedEndOfStream;
        return out;
    }
    return core.compat.readFileAlloc(io, gpa, full_path, 256 * 1024 * 1024);
}

pub fn loadGlb(gpa: Allocator, glb_bytes: []const u8, io_opt: ?core.Io, base_dir: ?[]const u8) !GltfScene {
    if (glb_bytes.len < 12) return error.InvalidGlb;
    const magic = std.mem.readInt(u32, glb_bytes[0..4], .little);
    const version = std.mem.readInt(u32, glb_bytes[4..8], .little);
    const total_len = std.mem.readInt(u32, glb_bytes[8..12], .little);
    if (magic != 0x46546C67 or version != 2 or total_len > glb_bytes.len) {
        return error.InvalidGlb;
    }

    var json_chunk: ?[]const u8 = null;
    var bin_chunk: ?[]const u8 = null;

    var offset: usize = 12;
    while (offset + 8 <= total_len) {
        const chunk_len = std.mem.readInt(u32, glb_bytes[offset..][0..4], .little);
        const chunk_type = std.mem.readInt(u32, glb_bytes[offset + 4 ..][0..4], .little);
        const data_start = offset + 8;
        const data_end = std.math.add(usize, data_start, @as(usize, chunk_len)) catch return error.TruncatedGlb;
        if (data_end > total_len) return error.TruncatedGlb;

        if (chunk_type == 0x4E4F534A) { // "JSON"
            json_chunk = glb_bytes[data_start..data_end];
        } else if (chunk_type == 0x004E4942) { // "BIN\0"
            bin_chunk = glb_bytes[data_start..data_end];
        }
        offset = data_end;
    }

    const json_bytes = json_chunk orelse return error.MissingGlbJsonChunk;
    return parseGltfInternal(gpa, json_bytes, bin_chunk, io_opt, base_dir);
}

pub fn loadGltf(gpa: Allocator, json_bytes: []const u8, io_opt: ?core.Io, base_dir: ?[]const u8) !GltfScene {
    return parseGltfInternal(gpa, json_bytes, null, io_opt, base_dir);
}

pub fn loadFromFile(gpa: Allocator, io: core.Io, path: []const u8) !GltfScene {
    const file_bytes = try readExternalFile(gpa, io, null, path);
    defer gpa.free(file_bytes);
    const dir = std.fs.path.dirname(path);

    if (file_bytes.len >= 4 and std.mem.readInt(u32, file_bytes[0..4], .little) == 0x46546C67) {
        return loadGlb(gpa, file_bytes, io, dir);
    }
    return loadGltf(gpa, file_bytes, io, dir);
}

fn parseGltfInternal(
    gpa: Allocator,
    json_bytes: []const u8,
    bin_chunk: ?[]const u8,
    io_opt: ?core.Io,
    base_dir: ?[]const u8,
) !GltfScene {
    var parsed = try std.json.parseFromSlice(JsonGltf, gpa, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const root = parsed.value;

    // 1. Resolve buffers
    var owned_buffers = try gpa.alloc(?[]u8, root.buffers.len);
    @memset(owned_buffers, null);
    defer {
        for (owned_buffers) |b_opt| {
            if (b_opt) |b| gpa.free(b);
        }
        gpa.free(owned_buffers);
    }
    var buf_slices = try gpa.alloc([]const u8, root.buffers.len);
    defer gpa.free(buf_slices);

    for (root.buffers, 0..) |jb, i| {
        if (jb.uri) |uri| {
            if (try decodeDataUri(gpa, uri)) |dec| {
                owned_buffers[i] = dec;
                buf_slices[i] = dec;
            } else if (io_opt) |io| {
                const ext = try readExternalFile(gpa, io, base_dir, uri);
                owned_buffers[i] = ext;
                buf_slices[i] = ext;
            } else {
                return error.ExternalUriWithoutIo;
            }
        } else if (i == 0 and bin_chunk != null) {
            buf_slices[i] = bin_chunk.?;
        } else {
            return error.MissingGltfBuffer;
        }
    }

    var scene: GltfScene = .{ .gpa = gpa };
    errdefer scene.deinit();

    // 2. Images
    scene.images = try gpa.alloc(GltfImage, root.images.len);
    for (scene.images) |*img| img.* = .{ .width = 1, .height = 1, .pixels = &.{} };
    for (root.images, 0..) |jimg, i| {
        var owned_img_bytes: ?[]u8 = null;
        defer if (owned_img_bytes) |b| gpa.free(b);

        const img_bytes: []const u8 = if (jimg.bufferView) |bv_idx| blk: {
            if (bv_idx >= root.bufferViews.len) return error.InvalidBufferViewIndex;
            const bv = root.bufferViews[bv_idx];
            if (bv.buffer >= buf_slices.len) return error.InvalidBufferIndex;
            const buf = buf_slices[bv.buffer];
            const bv_end = std.math.add(usize, bv.byteOffset, bv.byteLength) catch return error.AccessorOutOfBounds;
            if (bv_end > buf.len) return error.AccessorOutOfBounds;
            break :blk buf[bv.byteOffset..bv_end];
        } else if (jimg.uri) |uri| blk: {
            if (try decodeDataUri(gpa, uri)) |dec| {
                owned_img_bytes = dec;
                break :blk dec;
            } else if (io_opt) |io| {
                const ext = try readExternalFile(gpa, io, base_dir, uri);
                owned_img_bytes = ext;
                break :blk ext;
            } else {
                return error.ExternalUriWithoutIo;
            }
        } else return error.MissingGltfImage;

        const decoded = try decodePng(gpa, img_bytes);
        scene.images[i] = .{
            .width = decoded.width,
            .height = decoded.height,
            .pixels = decoded.pixels,
        };
    }

    // 3. Samplers
    scene.samplers = try gpa.alloc(GltfSampler, root.samplers.len);
    for (root.samplers, 0..) |js, i| {
        const min_info = mapMinFilter(js.minFilter);
        scene.samplers[i] = .{
            .mag_filter = if (js.magFilter == 9728) .nearest else .linear,
            .min_filter = min_info.filter,
            .mipmap_mode = min_info.mip,
            .wrap_s = mapAddressMode(js.wrapS),
            .wrap_t = mapAddressMode(js.wrapT),
        };
    }

    // 4. Textures
    scene.textures = try gpa.alloc(GltfTexture, root.textures.len);
    for (root.textures, 0..) |jt, i| {
        scene.textures[i] = .{
            .image_index = jt.source,
            .sampler_index = jt.sampler,
        };
    }

    // 5. Materials
    scene.materials = try gpa.alloc(GltfMaterial, root.materials.len);
    for (root.materials, 0..) |jm, i| {
        const pbr = jm.pbrMetallicRoughness orelse JsonPbrMetallicRoughness{};
        const alpha_mode: mat_mod.AlphaMode = if (jm.alphaMode) |am| blk: {
            if (std.mem.eql(u8, am, "MASK")) break :blk .mask;
            if (std.mem.eql(u8, am, "BLEND")) break :blk .blend;
            break :blk .opaque_mode;
        } else .opaque_mode;

        scene.materials[i] = .{
            .base_color_factor = math.Color.rgba(pbr.baseColorFactor[0], pbr.baseColorFactor[1], pbr.baseColorFactor[2], pbr.baseColorFactor[3]),
            .metallic_factor = pbr.metallicFactor,
            .roughness_factor = pbr.roughnessFactor,
            .occlusion_strength = if (jm.occlusionTexture) |ot| ot.strength else 1.0,
            .normal_scale = if (jm.normalTexture) |nt| nt.scale else 1.0,
            .emissive_factor = math.Vec3.init(jm.emissiveFactor[0], jm.emissiveFactor[1], jm.emissiveFactor[2]),
            .alpha_mode = alpha_mode,
            .alpha_cutoff = jm.alphaCutoff,
            .double_sided = jm.doubleSided,
            .unlit = if (jm.extensions) |ext| ext.KHR_materials_unlit != null else false,
            .base_color_tex = if (pbr.baseColorTexture) |t| t.index else null,
            .metallic_roughness_tex = if (pbr.metallicRoughnessTexture) |t| t.index else null,
            .normal_tex = if (jm.normalTexture) |t| t.index else null,
            .occlusion_tex = if (jm.occlusionTexture) |t| t.index else null,
            .emissive_tex = if (jm.emissiveTexture) |t| t.index else null,
        };
    }

    // 6. Meshes & Primitives
    scene.meshes = try gpa.alloc(GltfMesh, root.meshes.len);
    for (scene.meshes) |*m| m.* = .{ .primitives = &.{} };
    for (root.meshes, 0..) |jm, mi| {
        const prims = try gpa.alloc(GltfPrimitive, jm.primitives.len);
        for (prims) |*p| p.* = .{ .mesh_data = .{ .vertices = &.{}, .indices = &.{}, .bounds = .{} } };
        scene.meshes[mi] = .{ .primitives = prims };

        for (jm.primitives, 0..) |jp, pi| {
            prims[pi] = try loadPrimitive(gpa, root, buf_slices, jp);
        }
    }

    // 7. Nodes & Hierarchy
    scene.nodes = try gpa.alloc(GltfNode, root.nodes.len);
    for (scene.nodes) |*n| n.* = .{ .name = &.{}, .children = &.{} };
    for (root.nodes, 0..) |jn, ni| {
        const name_copy = try gpa.dupe(u8, jn.name orelse "");
        errdefer gpa.free(name_copy);
        const children_copy = try gpa.dupe(usize, jn.children);
        errdefer gpa.free(children_copy);

        var mat4 = math.Mat4.identity;
        var has_matrix = false;
        var node_t = math.Vec3.init(jn.translation[0], jn.translation[1], jn.translation[2]);
        var node_r = math.Quat.init(jn.rotation[0], jn.rotation[1], jn.rotation[2], jn.rotation[3]).normalize();
        var node_s = math.Vec3.init(jn.scale[0], jn.scale[1], jn.scale[2]);
        if (jn.matrix) |m16| {
            has_matrix = true;
            for (0..4) |col| {
                for (0..4) |row| {
                    mat4.cols[col][row] = m16[col * 4 + row];
                }
            }
            const dec = decomposeMatrixTRS(mat4);
            node_t = dec.t;
            node_r = dec.r;
            node_s = dec.s;
        }
        scene.nodes[ni] = .{
            .name = name_copy,
            .children = children_copy,
            .mesh = jn.mesh,
            .skin = jn.skin,
            .translation = node_t,
            .rotation = node_r,
            .scale = node_s,
            .has_matrix = has_matrix,
            .matrix = mat4,
        };
    }
    for (scene.nodes, 0..) |node, pi| {
        for (node.children) |ci| {
            if (ci < scene.nodes.len) scene.nodes[ci].parent = pi;
        }
    }

    if (root.scenes.len > 0 and root.scene < root.scenes.len) {
        scene.root_nodes = try gpa.dupe(usize, root.scenes[root.scene].nodes);
    } else {
        var roots: std.ArrayList(usize) = .empty;
        errdefer roots.deinit(gpa);
        for (scene.nodes, 0..) |n, i| {
            if (n.parent == null) try roots.append(gpa, i);
        }
        scene.root_nodes = try roots.toOwnedSlice(gpa);
    }
    try validateNodeHierarchy(gpa, scene.nodes);

    // 8. Skins
    scene.skins = try gpa.alloc(GltfSkin, root.skins.len);
    for (scene.skins) |*sk| sk.* = .{ .joints = &.{}, .inverse_bind_matrices = &.{} };
    for (root.skins, 0..) |jsk, si| {
        const joints = try gpa.dupe(usize, jsk.joints);
        errdefer gpa.free(joints);
        const ibms = try gpa.alloc(math.Mat4, joints.len);
        errdefer gpa.free(ibms);
        @memset(ibms, math.Mat4.identity);

        if (jsk.inverseBindMatrices) |ibm_acc| {
            _ = try validateAccessor(root, ibm_acc, &.{"MAT4"}, &.{5126});
            const raw_f = try readAccessorFloats(gpa, root, buf_slices, ibm_acc);
            defer gpa.free(raw_f);
            const count = @min(joints.len, raw_f.len / 16);
            for (0..count) |ji| {
                for (0..4) |col| {
                    for (0..4) |row| {
                        ibms[ji].cols[col][row] = raw_f[ji * 16 + col * 4 + row];
                    }
                }
            }
        }
        scene.skins[si] = .{
            .joints = joints,
            .inverse_bind_matrices = ibms,
            .skeleton_root = jsk.skeleton,
        };
    }

    // 9. Animations
    scene.animations = try gpa.alloc(GltfAnimationClip, root.animations.len);
    for (scene.animations) |*a| a.* = .{ .name = &.{}, .duration = 0.0, .samplers = &.{}, .channels = &.{} };
    for (root.animations, 0..) |ja, ai| {
        const clip_name = try gpa.dupe(u8, ja.name orelse "");
        errdefer gpa.free(clip_name);
        const samplers = try gpa.alloc(AnimationSampler, ja.samplers.len);
        for (samplers) |*s| s.* = .{ .input_times = &.{}, .output_values = &.{} };
        errdefer {
            for (samplers) |s| {
                gpa.free(s.input_times);
                gpa.free(s.output_values);
            }
            gpa.free(samplers);
        }

        var max_time: f32 = 0.0;
        for (ja.samplers, 0..) |js, si| {
            _ = try validateAccessor(root, js.input, &.{"SCALAR"}, &.{5126});
            const times = try readAccessorFloats(gpa, root, buf_slices, js.input);
            errdefer gpa.free(times);
            _ = try validateAccessor(root, js.output, &.{ "SCALAR", "VEC3", "VEC4" }, &.{ 5126, 5120, 5121, 5122, 5123 });
            const vals = try readAccessorFloats(gpa, root, buf_slices, js.output);
            errdefer gpa.free(vals);
            if (times.len > 0) max_time = @max(max_time, times[times.len - 1]);

            const interp: Interpolation = if (std.mem.eql(u8, js.interpolation, "STEP"))
                .step
            else if (std.mem.eql(u8, js.interpolation, "CUBICSPLINE"))
                .cubicspline
            else
                .linear;

            samplers[si] = .{
                .input_times = times,
                .output_values = vals,
                .interpolation = interp,
            };
        }

        var ch_list: std.ArrayList(AnimationChannel) = .empty;
        errdefer ch_list.deinit(gpa);
        for (ja.channels) |jc| {
            const node_idx = jc.target.node orelse continue;
            const path: TargetPath = if (std.mem.eql(u8, jc.target.path, "translation"))
                .translation
            else if (std.mem.eql(u8, jc.target.path, "rotation"))
                .rotation
            else if (std.mem.eql(u8, jc.target.path, "scale"))
                .scale
            else
                continue;
            if (jc.sampler >= samplers.len) return error.InvalidAnimationSampler;
            const out_acc = root.accessors[ja.samplers[jc.sampler].output];
            switch (path) {
                .translation, .scale => {
                    if (!std.mem.eql(u8, out_acc.type, "VEC3") or out_acc.componentType != 5126) {
                        return error.InvalidAnimationSampler;
                    }
                },
                .rotation => {
                    if (!std.mem.eql(u8, out_acc.type, "VEC4")) {
                        return error.InvalidAnimationSampler;
                    }
                },
            }
            const smp = samplers[jc.sampler];
            const stride: usize = switch (path) {
                .translation, .scale => 3,
                .rotation => 4,
            };
            const mul_k: usize = if (smp.interpolation == .cubicspline) 3 else 1;
            const required_vals = std.math.mul(usize, smp.input_times.len, stride * mul_k) catch return error.InvalidAnimationSampler;
            if (smp.output_values.len < required_vals) return error.InvalidAnimationSampler;
            try ch_list.append(gpa, .{
                .sampler_index = jc.sampler,
                .target_node = node_idx,
                .path = path,
            });
        }

        const channels = try ch_list.toOwnedSlice(gpa);
        scene.animations[ai] = .{
            .name = clip_name,
            .duration = max_time,
            .samplers = samplers,
            .channels = channels,
        };
    }

    return scene;
}

fn attrIndex(attrs: std.json.Value, key: []const u8) ?usize {
    if (attrs != .object) return null;
    const val = attrs.object.get(key) orelse return null;
    return switch (val) {
        .integer => |iv| if (iv >= 0) @intCast(iv) else null,
        else => null,
    };
}

fn loadPrimitive(
    gpa: Allocator,
    root: JsonGltf,
    buffers: []const []const u8,
    jp: JsonPrimitive,
) !GltfPrimitive {
    switch (jp.mode) {
        4, 5, 6 => {},
        else => return error.UnsupportedPrimitiveMode,
    }
    const pos_acc = attrIndex(jp.attributes, "POSITION") orelse return error.MissingPositionAttribute;
    _ = try validateAccessor(root, pos_acc, &.{"VEC3"}, &.{5126});
    const pos_f = try readAccessorFloats(gpa, root, buffers, pos_acc);
    defer gpa.free(pos_f);
    const vert_count = pos_f.len / 3;

    const verts = try gpa.alloc(mesh_mod.PbrVertex, vert_count);
    errdefer gpa.free(verts);

    for (0..vert_count) |i| {
        verts[i] = .{
            .pos = .{ pos_f[i * 3 + 0], pos_f[i * 3 + 1], pos_f[i * 3 + 2] },
            .normal = .{ 0, 1, 0 },
            .tangent = .{ 1, 0, 0, 1 },
            .uv = .{ 0, 0 },
            .color = .{ 1, 1, 1, 1 },
            .joints = .{ 0, 0, 0, 0 },
            .weights = .{ 1, 0, 0, 0 },
        };
    }

    var has_normals = false;
    if (attrIndex(jp.attributes, "NORMAL")) |n_acc| {
        _ = try validateAccessor(root, n_acc, &.{"VEC3"}, &.{5126});
        const nf = try readAccessorFloats(gpa, root, buffers, n_acc);
        defer gpa.free(nf);
        const n_cnt = @min(vert_count, nf.len / 3);
        for (0..n_cnt) |i| {
            verts[i].normal = .{ nf[i * 3 + 0], nf[i * 3 + 1], nf[i * 3 + 2] };
        }
        has_normals = true;
    }

    var has_tangents = false;
    if (attrIndex(jp.attributes, "TANGENT")) |t_acc| {
        _ = try validateAccessor(root, t_acc, &.{"VEC4"}, &.{5126});
        const tf = try readAccessorFloats(gpa, root, buffers, t_acc);
        defer gpa.free(tf);
        const t_cnt = @min(vert_count, tf.len / 4);
        for (0..t_cnt) |i| {
            verts[i].tangent = .{ tf[i * 4 + 0], tf[i * 4 + 1], tf[i * 4 + 2], tf[i * 4 + 3] };
        }
        has_tangents = true;
    }

    if (attrIndex(jp.attributes, "TEXCOORD_0")) |uv_acc| {
        _ = try validateAccessor(root, uv_acc, &.{"VEC2"}, &.{ 5126, 5121, 5123 });
        const uvf = try readAccessorFloats(gpa, root, buffers, uv_acc);
        defer gpa.free(uvf);
        const uv_cnt = @min(vert_count, uvf.len / 2);
        for (0..uv_cnt) |i| {
            verts[i].uv = .{ uvf[i * 2 + 0], uvf[i * 2 + 1] };
        }
    }

    if (attrIndex(jp.attributes, "COLOR_0")) |col_acc| {
        const acc = try validateAccessor(root, col_acc, &.{ "VEC3", "VEC4" }, &.{ 5126, 5121, 5123 });
        const comp = try typeComponents(acc.type);
        const cf = try readAccessorFloats(gpa, root, buffers, col_acc);
        defer gpa.free(cf);
        const c_cnt = @min(vert_count, cf.len / comp);
        for (0..c_cnt) |i| {
            verts[i].color = .{
                cf[i * comp + 0],
                cf[i * comp + 1],
                cf[i * comp + 2],
                if (comp >= 4) cf[i * comp + 3] else 1.0,
            };
        }
    }

    if (attrIndex(jp.attributes, "JOINTS_0")) |j_acc| {
        _ = try validateAccessor(root, j_acc, &.{"VEC4"}, &.{ 5121, 5123 });
        const ju = try readAccessorU32(gpa, root, buffers, j_acc);
        defer gpa.free(ju);
        const j_cnt = @min(vert_count, ju.len / 4);
        for (0..j_cnt) |i| {
            verts[i].joints = .{
                @truncate(ju[i * 4 + 0]),
                @truncate(ju[i * 4 + 1]),
                @truncate(ju[i * 4 + 2]),
                @truncate(ju[i * 4 + 3]),
            };
        }
    }

    if (attrIndex(jp.attributes, "WEIGHTS_0")) |w_acc| {
        _ = try validateAccessor(root, w_acc, &.{"VEC4"}, &.{ 5126, 5121, 5123 });
        const wf = try readAccessorFloats(gpa, root, buffers, w_acc);
        defer gpa.free(wf);
        const w_cnt = @min(vert_count, wf.len / 4);
        for (0..w_cnt) |i| {
            verts[i].weights = .{ wf[i * 4 + 0], wf[i * 4 + 1], wf[i * 4 + 2], wf[i * 4 + 3] };
        }
    }

    const raw_indices: []u32 = if (jp.indices) |idx_acc| blk: {
        _ = try validateAccessor(root, idx_acc, &.{"SCALAR"}, &.{ 5121, 5123, 5125 });
        break :blk try readAccessorU32(gpa, root, buffers, idx_acc);
    } else blk: {
        const seq = try gpa.alloc(u32, vert_count);
        for (0..vert_count) |i| seq[i] = @intCast(i);
        break :blk seq;
    };

    const indices: []u32 = switch (jp.mode) {
        4 => raw_indices,
        5 => blk: { // TRIANGLE_STRIP -> TRIANGLES
            defer gpa.free(raw_indices);
            if (raw_indices.len < 3) break :blk try gpa.alloc(u32, 0);
            const tri_count = raw_indices.len - 2;
            const tri_len = std.math.mul(usize, tri_count, 3) catch return error.OutOfMemory;
            const out_idx = try gpa.alloc(u32, tri_len);
            for (0..tri_count) |i| {
                if ((i & 1) == 0) {
                    out_idx[i * 3 + 0] = raw_indices[i];
                    out_idx[i * 3 + 1] = raw_indices[i + 1];
                    out_idx[i * 3 + 2] = raw_indices[i + 2];
                } else {
                    out_idx[i * 3 + 0] = raw_indices[i + 1];
                    out_idx[i * 3 + 1] = raw_indices[i];
                    out_idx[i * 3 + 2] = raw_indices[i + 2];
                }
            }
            break :blk out_idx;
        },
        6 => blk: { // TRIANGLE_FAN -> TRIANGLES
            defer gpa.free(raw_indices);
            if (raw_indices.len < 3) break :blk try gpa.alloc(u32, 0);
            const tri_count = raw_indices.len - 2;
            const tri_len = std.math.mul(usize, tri_count, 3) catch return error.OutOfMemory;
            const out_idx = try gpa.alloc(u32, tri_len);
            for (0..tri_count) |i| {
                out_idx[i * 3 + 0] = raw_indices[0];
                out_idx[i * 3 + 1] = raw_indices[i + 1];
                out_idx[i * 3 + 2] = raw_indices[i + 2];
            }
            break :blk out_idx;
        },
        else => unreachable,
    };
    errdefer gpa.free(indices);

    if (!has_normals) {
        generateFlatOrSmoothNormals(verts, indices);
    }
    if (!has_tangents) {
        mesh_mod.computeTangents(verts, indices);
    }

    return .{
        .mesh_data = .{
            .vertices = verts,
            .indices = indices,
            .bounds = mesh_mod.PbrMeshData.computeBounds(verts),
        },
        .material_index = jp.material,
    };
}

fn generateFlatOrSmoothNormals(verts: []mesh_mod.PbrVertex, indices: []const u32) void {
    for (verts) |*v| v.normal = .{ 0, 0, 0 };
    var i: usize = 0;
    while (i + 2 < indices.len) : (i += 3) {
        const idx0 = indices[i + 0];
        const idx1 = indices[i + 1];
        const idx2 = indices[i + 2];
        if (idx0 >= verts.len or idx1 >= verts.len or idx2 >= verts.len) continue;
        const p0 = math.Vec3.fromArray(verts[idx0].pos);
        const p1 = math.Vec3.fromArray(verts[idx1].pos);
        const p2 = math.Vec3.fromArray(verts[idx2].pos);
        const fn_vec = p1.sub(p0).cross(p2.sub(p0));
        for ([_]u32{ idx0, idx1, idx2 }) |vi| {
            verts[vi].normal[0] += fn_vec.x;
            verts[vi].normal[1] += fn_vec.y;
            verts[vi].normal[2] += fn_vec.z;
        }
    }
    for (verts) |*v| {
        const n = math.Vec3.fromArray(v.normal);
        const nn = if (n.lengthSq() > 1e-10) n.normalize() else math.Vec3.unit_y;
        v.normal = nn.toArray();
    }
}

fn mapMinFilter(gl_filter: ?u32) struct { filter: rhi.Filter, mip: rhi.MipmapMode } {
    return switch (gl_filter orelse 9987) {
        9728 => .{ .filter = .nearest, .mip = .nearest },
        9729 => .{ .filter = .linear, .mip = .nearest },
        9984 => .{ .filter = .nearest, .mip = .nearest },
        9985 => .{ .filter = .linear, .mip = .nearest },
        9986 => .{ .filter = .nearest, .mip = .linear },
        else => .{ .filter = .linear, .mip = .linear },
    };
}

fn mapAddressMode(gl_wrap: u32) rhi.AddressMode {
    return switch (gl_wrap) {
        33071 => .clamp_to_edge,
        33648 => .mirrored_repeat,
        else => .repeat,
    };
}

// ---------------------------------------------------------------------------
// Self-Contained GLB Builder (for Tests & Procedural Showcase Assets)
// ---------------------------------------------------------------------------

/// Builds an in-memory `.glb` containing an embedded PNG texture, a PBR material,
/// an articulated 3-bone skinned column mesh, a skin, and a looping rotation animation clip.
pub fn buildTestSkinnedGlb(gpa: Allocator, tex_width: u32, tex_height: u32) ![]u8 {
    // 1. Procedural checkerboard + brick-like normal-friendly RGBA PNG texture
    const rgba = try gpa.alloc(u8, @as(usize, tex_width) * @as(usize, tex_height) * 4);
    defer gpa.free(rgba);
    for (0..tex_height) |y| {
        for (0..tex_width) |x| {
            const idx = (y * tex_width + x) * 4;
            const checker = ((x / 4) + (y / 4)) % 2 == 0;
            rgba[idx + 0] = if (checker) 235 else 65;
            rgba[idx + 1] = if (checker) 185 else 135;
            rgba[idx + 2] = if (checker) 115 else 215;
            rgba[idx + 3] = 255;
        }
    }
    const png_bytes = try encodePngUncompressed(gpa, tex_width, tex_height, rgba);
    defer gpa.free(png_bytes);

    // 2. Skinned column mesh
    var col = try mesh_mod.generatePbrSkinnedColumn(gpa, 0.38, 2.4, 12, 16);
    defer col.deinit(gpa);

    // 3. Inverse bind matrices (3 identity-aligned joint matrices matching local bone heights 0, 1.2, 2.4)
    const bone_y = [_]f32{ 0.0, -1.2, -2.4 };
    var ibms: [3][16]f32 = undefined;
    for (0..3) |bi| {
        const m = math.Mat4.translation(math.Vec3.init(0, bone_y[bi], 0));
        for (0..4) |c| {
            for (0..4) |r| {
                ibms[bi][c * 4 + r] = m.cols[c][r];
            }
        }
    }

    // 4. Animation keyframes (4 keyframes over 2.0s for bone 1 & bone 2 sway)
    const times = [_]f32{ 0.0, 0.66, 1.33, 2.0 };
    const q0 = math.Quat.identity;
    const q1 = math.Quat.fromAxisAngle(math.Vec3.unit_z, 0.45);
    const q2 = math.Quat.fromAxisAngle(math.Vec3.unit_z, -0.45);
    const rots = [_][4]f32{
        .{ q0.x, q0.y, q0.z, q0.w },
        .{ q1.x, q1.y, q1.z, q1.w },
        .{ q2.x, q2.y, q2.z, q2.w },
        .{ q0.x, q0.y, q0.z, q0.w },
    };

    // Pack BIN buffer
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(gpa);
    const align4 = struct {
        fn pad(list: *std.ArrayList(u8), alloc: Allocator) !void {
            while (list.items.len % 4 != 0) try list.append(alloc, 0);
        }
    }.pad;

    // bv0: POS (float3)
    const pos_off = bin.items.len;
    for (col.vertices) |v| try bin.appendSlice(gpa, std.mem.asBytes(&v.pos));
    const pos_len = bin.items.len - pos_off;

    // bv1: NORM (float3)
    const norm_off = bin.items.len;
    for (col.vertices) |v| try bin.appendSlice(gpa, std.mem.asBytes(&v.normal));
    const norm_len = bin.items.len - norm_off;

    // bv2: UV (float2)
    const uv_off = bin.items.len;
    for (col.vertices) |v| try bin.appendSlice(gpa, std.mem.asBytes(&v.uv));
    const uv_len = bin.items.len - uv_off;

    // bv3: JOINTS_0 (ushort4)
    const joints_off = bin.items.len;
    for (col.vertices) |v| try bin.appendSlice(gpa, std.mem.asBytes(&v.joints));
    const joints_len = bin.items.len - joints_off;

    // bv4: WEIGHTS_0 (float4)
    const weights_off = bin.items.len;
    for (col.vertices) |v| try bin.appendSlice(gpa, std.mem.asBytes(&v.weights));
    const weights_len = bin.items.len - weights_off;

    // bv5: INDICES (u32)
    const idx_off = bin.items.len;
    try bin.appendSlice(gpa, std.mem.sliceAsBytes(col.indices));
    const idx_len = bin.items.len - idx_off;

    // bv6: PNG image
    const png_off = bin.items.len;
    try bin.appendSlice(gpa, png_bytes);
    const png_len = bin.items.len - png_off;
    try align4(&bin, gpa);

    // bv7: IBMs (3 * mat4)
    const ibm_off = bin.items.len;
    try bin.appendSlice(gpa, std.mem.sliceAsBytes(&ibms));
    const ibm_len = bin.items.len - ibm_off;

    // bv8: Anim times
    const time_off = bin.items.len;
    try bin.appendSlice(gpa, std.mem.sliceAsBytes(&times));
    const time_len = bin.items.len - time_off;

    // bv9: Anim rots
    const rot_off = bin.items.len;
    try bin.appendSlice(gpa, std.mem.sliceAsBytes(&rots));
    const rot_len = bin.items.len - rot_off;
    try align4(&bin, gpa);

    // Build JSON chunk
    var json_list: std.ArrayList(u8) = .empty;
    defer json_list.deinit(gpa);
    var jbuf: [4096]u8 = undefined;
    const json_str = try std.fmt.bufPrint(&jbuf,
        \\{{"asset":{{"version":"2.0"}},
        \\"scene":0,"scenes":[{{"nodes":[0,1]}}],
        \\"nodes":[
        \\  {{"name":"SkinnedColumn","mesh":0,"skin":0}},
        \\  {{"name":"Bone0","children":[2],"translation":[0,0,0]}},
        \\  {{"name":"Bone1","children":[3],"translation":[0,1.2,0]}},
        \\  {{"name":"Bone2","translation":[0,1.2,0]}}
        \\],
        \\"skins":[{{"joints":[1,2,3],"inverseBindMatrices":6}}],
        \\"animations":[{{"name":"Sway","samplers":[{{"input":7,"interpolation":"LINEAR","output":8}}],"channels":[{{"sampler":0,"target":{{"node":2,"path":"rotation"}}}},{{"sampler":0,"target":{{"node":3,"path":"rotation"}}}}]}}],
        \\"samplers":[{{"magFilter":9729,"minFilter":9987,"wrapS":10497,"wrapT":10497}}],
        \\"images":[{{"bufferView":6,"mimeType":"image/png"}}],
        \\"textures":[{{"sampler":0,"source":0}}],
        \\"materials":[{{"name":"CheckerPbr","pbrMetallicRoughness":{{"baseColorFactor":[1,1,1,1],"baseColorTexture":{{"index":0}},"metallicFactor":0.25,"roughnessFactor":0.35}}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2,"JOINTS_0":3,"WEIGHTS_0":4}},"indices":5,"material":0}}]}}],
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}}
        \\],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":{d},"type":"VEC3"}},
        \\  {{"bufferView":1,"componentType":5126,"count":{d},"type":"VEC3"}},
        \\  {{"bufferView":2,"componentType":5126,"count":{d},"type":"VEC2"}},
        \\  {{"bufferView":3,"componentType":5123,"count":{d},"type":"VEC4"}},
        \\  {{"bufferView":4,"componentType":5126,"count":{d},"type":"VEC4"}},
        \\  {{"bufferView":5,"componentType":5125,"count":{d},"type":"SCALAR"}},
        \\  {{"bufferView":7,"componentType":5126,"count":3,"type":"MAT4"}},
        \\  {{"bufferView":8,"componentType":5126,"count":4,"type":"SCALAR"}},
        \\  {{"bufferView":9,"componentType":5126,"count":4,"type":"VEC4"}}
        \\]}}
    , .{
        bin.items.len,
        pos_off,
        pos_len,
        norm_off,
        norm_len,
        uv_off,
        uv_len,
        joints_off,
        joints_len,
        weights_off,
        weights_len,
        idx_off,
        idx_len,
        png_off,
        png_len,
        ibm_off,
        ibm_len,
        time_off,
        time_len,
        rot_off,
        rot_len,
        col.vertices.len,
        col.vertices.len,
        col.vertices.len,
        col.vertices.len,
        col.vertices.len,
        col.indices.len,
    });
    try json_list.appendSlice(gpa, json_str);
    while (json_list.items.len % 4 != 0) try json_list.append(gpa, ' ');

    const total_len: u32 = @intCast(12 + 8 + json_list.items.len + 8 + bin.items.len);
    var glb = try gpa.alloc(u8, total_len);
    errdefer gpa.free(glb);

    std.mem.writeInt(u32, glb[0..4], 0x46546C67, .little);
    std.mem.writeInt(u32, glb[4..8], 2, .little);
    std.mem.writeInt(u32, glb[8..12], total_len, .little);

    var p: usize = 12;
    std.mem.writeInt(u32, glb[p..][0..4], @intCast(json_list.items.len), .little);
    std.mem.writeInt(u32, glb[p + 4 ..][0..4], 0x4E4F534A, .little);
    p += 8;
    @memcpy(glb[p .. p + json_list.items.len], json_list.items);
    p += json_list.items.len;

    std.mem.writeInt(u32, glb[p..][0..4], @intCast(bin.items.len), .little);
    std.mem.writeInt(u32, glb[p + 4 ..][0..4], 0x004E4942, .little);
    p += 8;
    @memcpy(glb[p .. p + bin.items.len], bin.items);

    return glb;
}

test "PNG encode/decode round-trip and GLB skinned scene + animation evaluation" {
    const glb = try buildTestSkinnedGlb(std.testing.allocator, 16, 16);
    defer std.testing.allocator.free(glb);

    var scene = try loadGlb(std.testing.allocator, glb, null, null);
    defer scene.deinit();

    try std.testing.expectEqual(@as(usize, 1), scene.images.len);
    try std.testing.expectEqual(@as(u32, 16), scene.images[0].width);
    try std.testing.expectEqual(@as(u32, 16), scene.images[0].height);
    try std.testing.expectEqual(@as(u8, 235), scene.images[0].pixels[0]);
    try std.testing.expectEqual(@as(usize, 1), scene.materials.len);
    try std.testing.expectEqual(@as(usize, 1), scene.meshes.len);
    try std.testing.expect(scene.meshes[0].primitives[0].mesh_data.vertices.len > 0);
    try std.testing.expectEqual(@as(usize, 1), scene.skins.len);
    try std.testing.expectEqual(@as(usize, 3), scene.skins[0].joints.len);
    try std.testing.expectEqual(@as(usize, 1), scene.animations.len);

    var pose = try SkeletonPose.init(std.testing.allocator, &scene);
    defer pose.deinit();

    // At t = 0.0 -> identity joint matrices
    pose.sampleClip(&scene, 0, 0.0, true);
    pose.updateWorldTransforms(&scene);
    const jm0 = pose.computeSkinMatrices(&scene, 0, 0);
    try std.testing.expectEqual(@as(usize, 3), jm0.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), jm0[1].cols[0][0], 1e-4);

    // At t = 0.66 -> joint 1 & 2 rotated by +0.45 rad around Z
    pose.sampleClip(&scene, 0, 0.66, true);
    pose.updateWorldTransforms(&scene);
    const jm1 = pose.computeSkinMatrices(&scene, 0, 0);
    try std.testing.expect(jm1[2].cols[0][0] < 0.99);
}

fn buildTestPngCustom(
    gpa: Allocator,
    width: u32,
    height: u32,
    color_type: u8,
    raw_scanlines: []const u8,
    trns_payload: ?[]const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&out, gpa, "IHDR".*, &ihdr);
    if (trns_payload) |trns| {
        try appendPngChunk(&out, gpa, "tRNS".*, trns);
    }

    var adler: std.hash.Adler32 = .{};
    adler.update(raw_scanlines);
    var zlib_buf: std.ArrayList(u8) = .empty;
    defer zlib_buf.deinit(gpa);
    try zlib_buf.appendSlice(gpa, &[_]u8{ 0x78, 0x01, 0x01 });
    var hdr: [4]u8 = undefined;
    const len_u16: u16 = @intCast(raw_scanlines.len);
    std.mem.writeInt(u16, hdr[0..2], len_u16, .little);
    std.mem.writeInt(u16, hdr[2..4], ~len_u16, .little);
    try zlib_buf.appendSlice(gpa, &hdr);
    try zlib_buf.appendSlice(gpa, raw_scanlines);
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler.adler, .big);
    try zlib_buf.appendSlice(gpa, &adler_be);

    try appendPngChunk(&out, gpa, "IDAT".*, zlib_buf.items);
    try appendPngChunk(&out, gpa, "IEND".*, &.{});
    return out.toOwnedSlice(gpa);
}

test "decodePng guards integer overflow and applies tRNS transparency for grayscale and RGB" {
    // 1. Overflowing IHDR dimensions rejected cleanly.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try out.appendSlice(std.testing.allocator, &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' });
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], 0xFFFF_FFFF, .big);
        std.mem.writeInt(u32, ihdr[4..8], 0xFFFF_FFFF, .big);
        ihdr[8] = 8;
        ihdr[9] = 6;
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        try appendPngChunk(&out, std.testing.allocator, "IHDR".*, &ihdr);
        try appendPngChunk(&out, std.testing.allocator, "IDAT".*, &.{ 0x78, 0x01 });
        try appendPngChunk(&out, std.testing.allocator, "IEND".*, &.{});
        try std.testing.expectError(error.UnsupportedPng, decodePng(std.testing.allocator, out.items));
    }

    // 2. Overflowing chunk length rejected cleanly.
    {
        var bad_chunk = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n', 0xFF, 0xFF, 0xFF, 0xFF, 'I', 'H', 'D', 'R', 0, 0, 0, 0 };
        try std.testing.expectError(error.TruncatedPng, decodePng(std.testing.allocator, &bad_chunk));
    }

    // 3. Grayscale (color_type = 0) tRNS transparency.
    {
        const raw = [_]u8{ 0, 42, 200 };
        const trns = [_]u8{ 0, 42 };
        const png = try buildTestPngCustom(std.testing.allocator, 2, 1, 0, &raw, &trns);
        defer std.testing.allocator.free(png);
        var img = try decodePng(std.testing.allocator, png);
        defer img.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, &.{ 42, 42, 42, 0, 200, 200, 200, 255 }, img.pixels);
    }

    // 4. RGB (color_type = 2) tRNS transparency.
    {
        const raw = [_]u8{ 0, 10, 20, 30, 40, 50, 60 };
        const trns = [_]u8{ 0, 10, 0, 20, 0, 30 };
        const png = try buildTestPngCustom(std.testing.allocator, 2, 1, 2, &raw, &trns);
        defer std.testing.allocator.free(png);
        var img = try decodePng(std.testing.allocator, png);
        defer img.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 0, 40, 50, 60, 255 }, img.pixels);
    }
}

test "loadGltf validates bounds, sparse accessors, COLOR_0, animation leaks, and animates matrix nodes" {
    // 1. Out-of-bounds image bufferView rejected.
    {
        const b64_buf = "AAAA"; // 3 zero bytes
        const json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":3}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":128}}],\"images\":[{{\"bufferView\":0}}]}}",
            .{b64_buf},
        );
        defer std.testing.allocator.free(json);
        try std.testing.expectError(error.AccessorOutOfBounds, loadGltf(std.testing.allocator, json, null, null));
    }

    // 2. COLOR_0 with VEC2 rejected cleanly.
    {
        // 3 vec3 positions (36 bytes) + 3 vec2 colors (24 bytes) = 60 bytes
        const raw_bytes: [60]u8 = @splat(0);
        const b64_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
        const b64 = try std.testing.allocator.alloc(u8, b64_len);
        defer std.testing.allocator.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, &raw_bytes);

        const json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":60}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":36}},{{\"buffer\":0,\"byteOffset\":36,\"byteLength\":24}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":1,\"componentType\":5126,\"count\":3,\"type\":\"VEC2\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0,\"COLOR_0\":1}}}}]}}]}}",
            .{b64},
        );
        defer std.testing.allocator.free(json);
        try std.testing.expectError(error.UnsupportedAccessorType, loadGltf(std.testing.allocator, json, null, null));
    }

    // 3. Valid sparse u32 index accessor + truncated sparse float accessor rejected.
    {
        var bin: std.ArrayList(u8) = .empty;
        defer bin.deinit(std.testing.allocator);
        const pos = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&pos)); // off 0, len 36
        const base_idx = [_]u32{ 0, 1, 0 };
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&base_idx)); // off 36, len 12
        const sp_idx = [_]u16{2};
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&sp_idx)); // off 48, len 2
        const sp_val = [_]u32{2};
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&sp_val)); // off 50, len 4

        const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.items.len));
        defer std.testing.allocator.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, bin.items);

        const json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":{d}}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":36}},{{\"buffer\":0,\"byteOffset\":36,\"byteLength\":12}},{{\"buffer\":0,\"byteOffset\":48,\"byteLength\":2}},{{\"buffer\":0,\"byteOffset\":50,\"byteLength\":4}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":1,\"componentType\":5125,\"count\":3,\"type\":\"SCALAR\",\"sparse\":{{\"count\":1,\"indices\":{{\"bufferView\":2,\"componentType\":5123}},\"values\":{{\"bufferView\":3}}}}}}] ,\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"indices\":1}}]}}]}}",
            .{ b64, bin.items.len },
        );
        defer std.testing.allocator.free(json);
        var sc = try loadGltf(std.testing.allocator, json, null, null);
        defer sc.deinit();
        try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, sc.meshes[0].primitives[0].mesh_data.indices);

        // Now test OOB sparse target index in readAccessorFloats.
        const bad_sp_json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":{d}}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":36}},{{\"buffer\":0,\"byteOffset\":48,\"byteLength\":2}},{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":12}}],\"accessors\":[{{\"componentType\":5126,\"count\":1,\"type\":\"VEC3\",\"sparse\":{{\"count\":1,\"indices\":{{\"bufferView\":1,\"componentType\":5123}},\"values\":{{\"bufferView\":2}}}}}}] ,\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}}}}]}}]}}",
            .{ b64, bin.items.len },
        );
        defer std.testing.allocator.free(bad_sp_json);
        try std.testing.expectError(error.AccessorOutOfBounds, loadGltf(std.testing.allocator, bad_sp_json, null, null));
    }

    // 4. Multi-sampler animation partial failure does not leak earlier samplers; truncated sampler rejected.
    {
        const t_vals = [_]f32{ 0.0, 1.0 };
        const v_vals = [_]f32{ 0, 0, 0, 1, 1, 1 }; // 2 vec3s (24 bytes)
        var bin: std.ArrayList(u8) = .empty;
        defer bin.deinit(std.testing.allocator);
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&t_vals)); // off 0, len 8
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&v_vals)); // off 8, len 24

        const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.items.len));
        defer std.testing.allocator.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, bin.items);

        // Sampler 0 succeeds; sampler 1 references invalid accessor 99 -> must free sampler 0 cleanly.
        const leak_json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":32}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":8}},{{\"buffer\":0,\"byteOffset\":8,\"byteLength\":24}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":2,\"type\":\"SCALAR\"}},{{\"bufferView\":1,\"componentType\":5126,\"count\":2,\"type\":\"VEC3\"}}],\"nodes\":[{{\"name\":\"N\"}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}},{{\"input\":0,\"output\":99}}]}}]}}",
            .{b64},
        );
        defer std.testing.allocator.free(leak_json);
        try std.testing.expectError(error.InvalidAccessorIndex, loadGltf(std.testing.allocator, leak_json, null, null));

        // Channel expecting rotation (stride 4) on a VEC3 output (6 floats < 8 needed) -> InvalidAnimationSampler.
        const trunc_json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":32}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":8}},{{\"buffer\":0,\"byteOffset\":8,\"byteLength\":24}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":2,\"type\":\"SCALAR\"}},{{\"bufferView\":1,\"componentType\":5126,\"count\":2,\"type\":\"VEC3\"}}],\"nodes\":[{{\"name\":\"N\"}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}}],\"channels\":[{{\"sampler\":0,\"target\":{{\"node\":0,\"path\":\"rotation\"}}}}]}}]}}",
            .{b64},
        );
        defer std.testing.allocator.free(trunc_json);
        try std.testing.expectError(error.InvalidAnimationSampler, loadGltf(std.testing.allocator, trunc_json, null, null));

        // Direct evaluateSampler on truncated output_values does not panic.
        var times = [_]f32{ 0.0, 1.0 };
        var short_out = [_]f32{1.0};
        const eval = evaluateSampler(.{ .input_times = &times, .output_values = &short_out, .interpolation = .linear }, 0.5, 4);
        try std.testing.expectEqual(@as(f32, 1.0), eval[3]);
    }

    // 5. Animated matrix-initialized node preserves decomposed R/S and reflects animated translation.
    {
        const rot_y = math.Quat.fromAxisAngle(math.Vec3.unit_y, std.math.pi * 0.5);
        const bind_mat = math.Mat4.fromTRS(
            math.Vec3.init(5.0, 6.0, 7.0),
            rot_y,
            math.Vec3.init(2.0, 3.0, 4.0),
        );
        var m16: [16]f32 = undefined;
        for (0..4) |c| {
            for (0..4) |r| m16[c * 4 + r] = bind_mat.cols[c][r];
        }

        const t_vals = [_]f32{ 0.0, 1.0 };
        const tr_vals = [_]f32{ 10.0, 20.0, 30.0, 10.0, 20.0, 30.0 };
        var bin: std.ArrayList(u8) = .empty;
        defer bin.deinit(std.testing.allocator);
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&t_vals));
        try bin.appendSlice(std.testing.allocator, std.mem.sliceAsBytes(&tr_vals));
        const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.items.len));
        defer std.testing.allocator.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, bin.items);

        const json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":32}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":8}},{{\"buffer\":0,\"byteOffset\":8,\"byteLength\":24}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":2,\"type\":\"SCALAR\"}},{{\"bufferView\":1,\"componentType\":5126,\"count\":2,\"type\":\"VEC3\"}}],\"nodes\":[{{\"name\":\"MatNode\",\"matrix\":[{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}]}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}}],\"channels\":[{{\"sampler\":0,\"target\":{{\"node\":0,\"path\":\"translation\"}}}}]}}]}}",
            .{
                b64,
                m16[0], m16[1], m16[2],  m16[3],
                m16[4], m16[5], m16[6],  m16[7],
                m16[8], m16[9], m16[10], m16[11],
                m16[12], m16[13], m16[14], m16[15],
            },
        );
        defer std.testing.allocator.free(json);

        var scene = try loadGltf(std.testing.allocator, json, null, null);
        defer scene.deinit();

        var pose = try SkeletonPose.init(std.testing.allocator, &scene);
        defer pose.deinit();

        // Bind pose uses node.matrix directly.
        pose.updateWorldTransforms(&scene);
        try std.testing.expectApproxEqAbs(@as(f32, 5.0), pose.world_matrices[0].cols[3][0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 6.0), pose.world_matrices[0].cols[3][1], 1e-5);

        // Sampled clip updates translation while preserving decomposed rotation & scale.
        pose.sampleClip(&scene, 0, 0.5, false);
        pose.updateWorldTransforms(&scene);
        try std.testing.expectApproxEqAbs(@as(f32, 10.0), pose.world_matrices[0].cols[3][0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 20.0), pose.world_matrices[0].cols[3][1], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 30.0), pose.world_matrices[0].cols[3][2], 1e-4);
        try std.testing.expectApproxEqAbs(bind_mat.cols[0][2], pose.world_matrices[0].cols[0][2], 1e-4);
        try std.testing.expectApproxEqAbs(bind_mat.cols[1][1], pose.world_matrices[0].cols[1][1], 1e-4);

        // Reset restores bind matrix, and direct mutation of pose.translations overrides it.
        pose.resetToBindPose(&scene);
        pose.updateWorldTransforms(&scene);
        try std.testing.expectApproxEqAbs(@as(f32, 5.0), pose.world_matrices[0].cols[3][0], 1e-5);

        pose.translations[0] = math.Vec3.init(-3.0, 2.0, 1.0);
        pose.updateWorldTransforms(&scene);
        try std.testing.expectApproxEqAbs(@as(f32, -3.0), pose.world_matrices[0].cols[3][0], 1e-5);
    }
}

test "glTF/PNG spec compliance: zero-dim PNG, KHR_materials_unlit, normalTexture.scale, and primitive modes" {
    // 1. encodePngUncompressed rejects zero width or height.
    const dummy_px = [_]u8{ 255, 255, 255, 255 };
    try std.testing.expectError(error.InvalidImageSize, encodePngUncompressed(std.testing.allocator, 0, 1, &dummy_px));
    try std.testing.expectError(error.InvalidImageSize, encodePngUncompressed(std.testing.allocator, 1, 0, &dummy_px));

    // 2. KHR_materials_unlit and normalTexture.scale are parsed accurately.
    {
        const json =
            \\{
            \\  "asset": { "version": "2.0" },
            \\  "materials": [
            \\    {
            \\      "normalTexture": { "index": 0, "scale": 0.35 },
            \\      "extensions": { "KHR_materials_unlit": {} }
            \\    }
            \\  ]
            \\}
        ;
        var scene = try loadGltf(std.testing.allocator, json, null, null);
        defer scene.deinit();
        try std.testing.expectEqual(@as(usize, 1), scene.materials.len);
        try std.testing.expect(scene.materials[0].unlit);
        try std.testing.expectApproxEqAbs(@as(f32, 0.35), scene.materials[0].normal_scale, 1e-6);
    }

    // 3. TRIANGLE_STRIP (mode=5) and TRIANGLE_FAN (mode=6) triangulate properly; POINTS (mode=0) errors.
    const positions = [_]f32{
        0, 0, 0,
        1, 0, 0,
        0, 1, 0,
        1, 1, 0,
    };
    const b64_pos = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(std.mem.sliceAsBytes(&positions).len));
    defer std.testing.allocator.free(b64_pos);
    _ = std.base64.standard.Encoder.encode(b64_pos, std.mem.sliceAsBytes(&positions));

    {
        const strip_json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":48}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"mode\":5}},{{\"attributes\":{{\"POSITION\":0}},\"mode\":6}}]}}]}}",
            .{b64_pos},
        );
        defer std.testing.allocator.free(strip_json);

        var scene = try loadGltf(std.testing.allocator, strip_json, null, null);
        defer scene.deinit();

        const strip_idx = scene.meshes[0].primitives[0].mesh_data.indices;
        try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 2, 1, 3 }, strip_idx);

        const fan_idx = scene.meshes[0].primitives[1].mesh_data.indices;
        try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 0, 2, 3 }, fan_idx);
    }

    {
        const pts_json = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":48}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"mode\":0}}]}}]}}",
            .{b64_pos},
        );
        defer std.testing.allocator.free(pts_json);
        try std.testing.expectError(error.UnsupportedPrimitiveMode, loadGltf(std.testing.allocator, pts_json, null, null));
    }
}

test "glTF rejects cyclic node hierarchies, guards SkeletonPose against cycles, and validates accessors" {
    // 1. Cyclic node graphs (2-node cycle and self-loop) rejected at load time.
    {
        const cycle_json =
            \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"name":"A","children":[1]},{"name":"B","children":[0]}]}
        ;
        try std.testing.expectError(error.CyclicNodeHierarchy, loadGltf(std.testing.allocator, cycle_json, null, null));

        const self_loop_json =
            \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"name":"Self","children":[0]}]}
        ;
        try std.testing.expectError(error.CyclicNodeHierarchy, loadGltf(std.testing.allocator, self_loop_json, null, null));
    }

    // 2. Runtime cycle guard in SkeletonPose.updateWorldTransforms terminates safely.
    {
        var c0 = [_]usize{1};
        var c1 = [_]usize{0};
        var nodes = [_]GltfNode{
            .{ .name = &.{}, .children = &c0 },
            .{ .name = &.{}, .children = &c1 },
        };
        var roots = [_]usize{0};
        const fake_scene: GltfScene = .{
            .gpa = std.testing.allocator,
            .nodes = &nodes,
            .root_nodes = &roots,
        };
        var pose = try SkeletonPose.init(std.testing.allocator, &fake_scene);
        defer pose.deinit();
        pose.updateWorldTransforms(&fake_scene);
    }

    // 3. Invalid accessor types and component types rejected.
    const raw_bytes: [96]u8 = @splat(0);
    const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(raw_bytes.len));
    defer std.testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, &raw_bytes);

    const bad_cases = [_]struct { json_fmt: []const u8, err: anyerror }{
        // POSITION with SCALAR
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"SCALAR\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}}}}]}}]}}",
            .err = error.UnsupportedAccessorType,
        },
        // indices with FLOAT (5126)
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"SCALAR\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"indices\":1}}]}}]}}",
            .err = error.InvalidComponentType,
        },
        // indices with BYTE (5120)
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5120,\"count\":3,\"type\":\"SCALAR\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"indices\":1}}]}}]}}",
            .err = error.InvalidComponentType,
        },
        // indices with VEC3
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5123,\"count\":3,\"type\":\"VEC3\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0}},\"indices\":1}}]}}]}}",
            .err = error.UnsupportedAccessorType,
        },
        // JOINTS_0 with UNSIGNED_INT (5125)
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5125,\"count\":3,\"type\":\"VEC4\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0,\"JOINTS_0\":1}}}}]}}]}}",
            .err = error.InvalidComponentType,
        },
        // NORMAL with VEC2
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC2\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0,\"NORMAL\":1}}}}]}}]}}",
            .err = error.UnsupportedAccessorType,
        },
        // COLOR_0 with MAT4
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}},{{\"bufferView\":0,\"componentType\":5126,\"count\":1,\"type\":\"MAT4\"}}],\"meshes\":[{{\"primitives\":[{{\"attributes\":{{\"POSITION\":0,\"COLOR_0\":1}}}}]}}]}}",
            .err = error.UnsupportedAccessorType,
        },
        // Animation sampler output with MAT4
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":1,\"type\":\"SCALAR\"}},{{\"bufferView\":0,\"componentType\":5126,\"count\":1,\"type\":\"MAT4\"}}],\"nodes\":[{{\"name\":\"N\"}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}}]}}]}}",
            .err = error.UnsupportedAccessorType,
        },
        // Animation sampler output with UNSIGNED_INT (5125)
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":1,\"type\":\"SCALAR\"}},{{\"bufferView\":0,\"componentType\":5125,\"count\":1,\"type\":\"VEC3\"}}],\"nodes\":[{{\"name\":\"N\"}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}}]}}]}}",
            .err = error.InvalidComponentType,
        },
        // Animation channel targeting translation with VEC4 output (length satisfies stride 3, type mismatches)
        .{
            .json_fmt = "{{\"asset\":{{\"version\":\"2.0\"}},\"buffers\":[{{\"uri\":\"data:application/octet-stream;base64,{s}\",\"byteLength\":96}}],\"bufferViews\":[{{\"buffer\":0,\"byteOffset\":0,\"byteLength\":96}}],\"accessors\":[{{\"bufferView\":0,\"componentType\":5126,\"count\":2,\"type\":\"SCALAR\"}},{{\"bufferView\":0,\"componentType\":5126,\"count\":2,\"type\":\"VEC4\"}}],\"nodes\":[{{\"name\":\"N\"}}],\"animations\":[{{\"samplers\":[{{\"input\":0,\"output\":1}}],\"channels\":[{{\"sampler\":0,\"target\":{{\"node\":0,\"path\":\"translation\"}}}}]}}]}}",
            .err = error.InvalidAnimationSampler,
        },
    };
    inline for (bad_cases) |case| {
        const j = try std.fmt.allocPrint(std.testing.allocator, case.json_fmt, .{b64});
        defer std.testing.allocator.free(j);
        try std.testing.expectError(case.err, loadGltf(std.testing.allocator, j, null, null));
    }
}
