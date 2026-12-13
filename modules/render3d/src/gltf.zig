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
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var pos: usize = 8;
    while (pos + 12 <= png_bytes.len) {
        const chunk_len = std.mem.readInt(u32, png_bytes[pos..][0..4], .big);
        const chunk_type = png_bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + @as(usize, chunk_len);
        if (data_end + 4 > png_bytes.len) return error.TruncatedPng;
        const chunk_data = png_bytes[data_start..data_end];
        pos = data_end + 4;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_len < 13) return error.InvalidPngHeader;
            width = std.mem.readInt(u32, chunk_data[0..4], .big);
            height = std.mem.readInt(u32, chunk_data[4..8], .big);
            bit_depth = chunk_data[8];
            color_type = chunk_data[9];
            const compression = chunk_data[10];
            const filter = chunk_data[11];
            interlace = chunk_data[12];
            if (width == 0 or height == 0 or compression != 0 or filter != 0) return error.UnsupportedPng;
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
            if (color_type == 3) {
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

    const row_bytes = @as(usize, width) * channels;
    const raw_len = @as(usize, height) * (row_bytes + 1);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    const window_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window_buf);

    var in_reader = std.Io.Reader.fixed(idat.items);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, window_buf);
    decomp.reader.readSliceAll(raw) catch return error.InvalidPngCompression;

    const out_pixels = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    errdefer gpa.free(out_pixels);

    const prev_row = try gpa.alloc(u8, row_bytes);
    defer gpa.free(prev_row);
    @memset(prev_row, 0);

    const cur_row = try gpa.alloc(u8, row_bytes);
    defer gpa.free(cur_row);

    const bpp = channels;
    for (0..height) |y| {
        const src_row = raw[y * (row_bytes + 1) ..];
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

        const dst_base = y * @as(usize, width) * 4;
        switch (color_type) {
            0 => for (0..width) |x| {
                const g = cur_row[x];
                out_pixels[dst_base + x * 4 + 0] = g;
                out_pixels[dst_base + x * 4 + 1] = g;
                out_pixels[dst_base + x * 4 + 2] = g;
                out_pixels[dst_base + x * 4 + 3] = 255;
            },
            2 => for (0..width) |x| {
                out_pixels[dst_base + x * 4 + 0] = cur_row[x * 3 + 0];
                out_pixels[dst_base + x * 4 + 1] = cur_row[x * 3 + 1];
                out_pixels[dst_base + x * 4 + 2] = cur_row[x * 3 + 2];
                out_pixels[dst_base + x * 4 + 3] = 255;
            },
            3 => for (0..width) |x| {
                const idx = cur_row[x];
                const col = if (idx < palette_len) palette[idx] else [4]u8{ 255, 0, 255, 255 };
                @memcpy(out_pixels[dst_base + x * 4 ..][0..4], &col);
            },
            4 => for (0..width) |x| {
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
    if (rgba.len < @as(usize, width) * @as(usize, height) * 4) return error.InvalidImageSize;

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

pub const SkeletonPose = struct {
    gpa: Allocator,
    translations: []math.Vec3,
    rotations: []math.Quat,
    scales: []math.Vec3,
    world_matrices: []math.Mat4,
    joint_matrices: []math.Mat4,

    pub fn init(gpa: Allocator, scene: *const GltfScene) !SkeletonPose {
        const n = scene.nodes.len;
        const tr = try gpa.alloc(math.Vec3, n);
        errdefer gpa.free(tr);
        const ro = try gpa.alloc(math.Quat, n);
        errdefer gpa.free(ro);
        const sc = try gpa.alloc(math.Vec3, n);
        errdefer gpa.free(sc);
        const wm = try gpa.alloc(math.Mat4, n);
        errdefer gpa.free(wm);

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
            .world_matrices = wm,
            .joint_matrices = jm,
        };
        pose.resetToBindPose(scene);
        return pose;
    }

    pub fn deinit(self: *SkeletonPose) void {
        self.gpa.free(self.translations);
        self.gpa.free(self.rotations);
        self.gpa.free(self.scales);
        self.gpa.free(self.world_matrices);
        self.gpa.free(self.joint_matrices);
    }

    pub fn resetToBindPose(self: *SkeletonPose, scene: *const GltfScene) void {
        for (scene.nodes, 0..) |node, i| {
            self.translations[i] = node.translation;
            self.rotations[i] = node.rotation;
            self.scales[i] = node.scale;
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
            const val = evaluateSampler(smp, t, stride);
            switch (ch.path) {
                .translation => self.translations[ch.target_node] = math.Vec3.init(val[0], val[1], val[2]),
                .scale => self.scales[ch.target_node] = math.Vec3.init(val[0], val[1], val[2]),
                .rotation => self.rotations[ch.target_node] = math.Quat.init(val[0], val[1], val[2], val[3]).normalize(),
            }
        }
    }

    pub fn blendWith(self: *SkeletonPose, other: *const SkeletonPose, alpha: f32) void {
        const w = std.math.clamp(alpha, 0.0, 1.0);
        const n = @min(self.translations.len, other.translations.len);
        for (0..n) |i| {
            self.translations[i] = self.translations[i].lerp(other.translations[i], w);
            self.rotations[i] = self.rotations[i].slerp(other.rotations[i], w);
            self.scales[i] = self.scales[i].lerp(other.scales[i], w);
        }
    }

    pub fn updateWorldTransforms(self: *SkeletonPose, scene: *const GltfScene) void {
        for (scene.root_nodes) |root_idx| {
            self.updateNodeRecursive(scene, root_idx, math.Mat4.identity);
        }
    }

    fn updateNodeRecursive(self: *SkeletonPose, scene: *const GltfScene, node_idx: usize, parent_world: math.Mat4) void {
        if (node_idx >= scene.nodes.len) return;
        const node = scene.nodes[node_idx];
        const local = if (node.has_matrix)
            node.matrix
        else
            math.Mat4.fromTRS(self.translations[node_idx], self.rotations[node_idx], self.scales[node_idx]);
        const world = parent_world.mul(local);
        self.world_matrices[node_idx] = world;
        for (node.children) |child_idx| {
            self.updateNodeRecursive(scene, child_idx, world);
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
    if (times.len == 0) return out;

    const mul_k: usize = if (smp.interpolation == .cubicspline) 3 else 1;
    const val_offset: usize = if (smp.interpolation == .cubicspline) stride else 0;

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

    const out = try gpa.alloc(f32, acc.count * num_comp);
    errdefer gpa.free(out);
    @memset(out, 0.0);

    if (acc.bufferView) |bv_idx| {
        if (bv_idx >= root.bufferViews.len) return error.InvalidBufferViewIndex;
        const bv = root.bufferViews[bv_idx];
        if (bv.buffer >= buffers.len) return error.InvalidBufferIndex;
        const buf = buffers[bv.buffer];
        const stride = bv.byteStride orelse elem_sz;
        const base_off = bv.byteOffset + acc.byteOffset;

        for (0..acc.count) |i| {
            const elem_off = base_off + i * stride;
            if (elem_off + elem_sz > buf.len) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[i * num_comp + c] = readComponentF32(buf[elem_off + c * comp_sz ..], acc.componentType, acc.normalized);
            }
        }
    }

    if (acc.sparse) |sp| {
        if (sp.indices.bufferView >= root.bufferViews.len or sp.values.bufferView >= root.bufferViews.len) {
            return error.InvalidBufferViewIndex;
        }
        const idx_bv = root.bufferViews[sp.indices.bufferView];
        const val_bv = root.bufferViews[sp.values.bufferView];
        const idx_buf = buffers[idx_bv.buffer];
        const val_buf = buffers[val_bv.buffer];
        const idx_comp_sz = try componentSize(sp.indices.componentType);
        const idx_base = idx_bv.byteOffset + sp.indices.byteOffset;
        const val_base = val_bv.byteOffset + sp.values.byteOffset;

        for (0..sp.count) |si| {
            const target_idx = readComponentU32(idx_buf[idx_base + si * idx_comp_sz ..], sp.indices.componentType);
            if (target_idx < acc.count) {
                const v_off = val_base + si * elem_sz;
                for (0..num_comp) |c| {
                    out[@as(usize, target_idx) * num_comp + c] = readComponentF32(val_buf[v_off + c * comp_sz ..], acc.componentType, acc.normalized);
                }
            }
        }
    }
    return out;
}

fn readAccessorU32(
    gpa: Allocator,
    root: JsonGltf,
    buffers: []const []const u8,
    acc_idx: usize,
) ![]u32 {
    if (acc_idx >= root.accessors.len) return error.InvalidAccessorIndex;
    const acc = root.accessors[acc_idx];
    const num_comp = try typeComponents(acc.type);
    const comp_sz = try componentSize(acc.componentType);
    const elem_sz = num_comp * comp_sz;

    const out = try gpa.alloc(u32, acc.count * num_comp);
    errdefer gpa.free(out);
    @memset(out, 0);

    if (acc.bufferView) |bv_idx| {
        if (bv_idx >= root.bufferViews.len) return error.InvalidBufferViewIndex;
        const bv = root.bufferViews[bv_idx];
        const buf = buffers[bv.buffer];
        const stride = bv.byteStride orelse elem_sz;
        const base_off = bv.byteOffset + acc.byteOffset;

        for (0..acc.count) |i| {
            const elem_off = base_off + i * stride;
            if (elem_off + elem_sz > buf.len) return error.AccessorOutOfBounds;
            for (0..num_comp) |c| {
                out[i * num_comp + c] = readComponentU32(buf[elem_off + c * comp_sz ..], acc.componentType);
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
        const data_end = data_start + @as(usize, chunk_len);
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
            break :blk buf_slices[bv.buffer][bv.byteOffset .. bv.byteOffset + bv.byteLength];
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
            .emissive_factor = math.Vec3.init(jm.emissiveFactor[0], jm.emissiveFactor[1], jm.emissiveFactor[2]),
            .alpha_mode = alpha_mode,
            .alpha_cutoff = jm.alphaCutoff,
            .double_sided = jm.doubleSided,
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
        if (jn.matrix) |m16| {
            has_matrix = true;
            for (0..4) |col| {
                for (0..4) |row| {
                    mat4.cols[col][row] = m16[col * 4 + row];
                }
            }
        }
        scene.nodes[ni] = .{
            .name = name_copy,
            .children = children_copy,
            .mesh = jn.mesh,
            .skin = jn.skin,
            .translation = math.Vec3.init(jn.translation[0], jn.translation[1], jn.translation[2]),
            .rotation = math.Quat.init(jn.rotation[0], jn.rotation[1], jn.rotation[2], jn.rotation[3]).normalize(),
            .scale = math.Vec3.init(jn.scale[0], jn.scale[1], jn.scale[2]),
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
        errdefer gpa.free(samplers);

        var max_time: f32 = 0.0;
        for (ja.samplers, 0..) |js, si| {
            const times = try readAccessorFloats(gpa, root, buf_slices, js.input);
            errdefer gpa.free(times);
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
            try ch_list.append(gpa, .{
                .sampler_index = jc.sampler,
                .target_node = node_idx,
                .path = path,
            });
        }

        scene.animations[ai] = .{
            .name = clip_name,
            .duration = max_time,
            .samplers = samplers,
            .channels = try ch_list.toOwnedSlice(gpa),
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
    const pos_acc = attrIndex(jp.attributes, "POSITION") orelse return error.MissingPositionAttribute;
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
        const tf = try readAccessorFloats(gpa, root, buffers, t_acc);
        defer gpa.free(tf);
        const t_cnt = @min(vert_count, tf.len / 4);
        for (0..t_cnt) |i| {
            verts[i].tangent = .{ tf[i * 4 + 0], tf[i * 4 + 1], tf[i * 4 + 2], tf[i * 4 + 3] };
        }
        has_tangents = true;
    }

    if (attrIndex(jp.attributes, "TEXCOORD_0")) |uv_acc| {
        const uvf = try readAccessorFloats(gpa, root, buffers, uv_acc);
        defer gpa.free(uvf);
        const uv_cnt = @min(vert_count, uvf.len / 2);
        for (0..uv_cnt) |i| {
            verts[i].uv = .{ uvf[i * 2 + 0], uvf[i * 2 + 1] };
        }
    }

    if (attrIndex(jp.attributes, "COLOR_0")) |col_acc| {
        const acc = root.accessors[col_acc];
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
        const wf = try readAccessorFloats(gpa, root, buffers, w_acc);
        defer gpa.free(wf);
        const w_cnt = @min(vert_count, wf.len / 4);
        for (0..w_cnt) |i| {
            verts[i].weights = .{ wf[i * 4 + 0], wf[i * 4 + 1], wf[i * 4 + 2], wf[i * 4 + 3] };
        }
    }

    const indices: []u32 = if (jp.indices) |idx_acc|
        try readAccessorU32(gpa, root, buffers, idx_acc)
    else blk: {
        const seq = try gpa.alloc(u32, vert_count);
        for (0..vert_count) |i| seq[i] = @intCast(i);
        break :blk seq;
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
