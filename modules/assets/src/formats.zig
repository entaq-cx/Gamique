//! Production texture & font asset formats for `gamique_assets` (zero external C deps):
//! - Radiance HDR (`.hdr`) decoder & encoder (uncompressed + adaptive RLE)
//! - KTX2 (`.ktx2`) container decoder & encoder (raw + ZLIB supercompressed, BC5/BC7/ASTC/RGBA)
//! - Baseline JPEG (`.jpg`/`.jpeg`) decoder (grayscale + YCbCr 4:4:4/4:2:2/4:2:0) + test encoder
//! - PNG (`.png`) decoder (via `std.compress.flate`)
//! - Unified `TextureAsset` & `FontAsset` (`.ttf`/`.otf` sfnt validator)

const std = @import("std");
const Allocator = std.mem.Allocator;
const loader_mod = @import("loader.zig");

pub const PixelFormat = enum(u8) {
    rgba8_unorm = 0,
    rgba8_srgb = 1,
    rgba16_float = 2,
    rgba32_float = 3,
    bc5_rg_unorm = 4,
    bc7_rgba_unorm = 5,
    bc7_rgba_srgb = 6,
    astc_4x4_unorm = 7,
    astc_4x4_srgb = 8,
    astc_6x6_unorm = 9,
    astc_8x8_unorm = 10,

    pub fn isCompressed(self: PixelFormat) bool {
        return switch (self) {
            .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_srgb, .astc_4x4_unorm, .astc_4x4_srgb, .astc_6x6_unorm, .astc_8x8_unorm => true,
            else => false,
        };
    }

    pub fn blockWidth(self: PixelFormat) u32 {
        return switch (self) {
            .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_srgb, .astc_4x4_unorm, .astc_4x4_srgb => 4,
            .astc_6x6_unorm => 6,
            .astc_8x8_unorm => 8,
            else => 1,
        };
    }

    pub fn blockHeight(self: PixelFormat) u32 {
        return self.blockWidth();
    }

    pub fn bytesPerBlockOrPixel(self: PixelFormat) u32 {
        return switch (self) {
            .rgba8_unorm, .rgba8_srgb => 4,
            .rgba16_float => 8,
            .rgba32_float => 16,
            .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_srgb, .astc_4x4_unorm, .astc_4x4_srgb, .astc_6x6_unorm, .astc_8x8_unorm => 16,
        };
    }
};

pub const MipLevelData = struct {
    width: u32,
    height: u32,
    data: []u8,
};

pub const TextureAsset = struct {
    width: u32,
    height: u32,
    format: PixelFormat,
    layer_count: u32 = 1,
    face_count: u32 = 1,
    mips: []MipLevelData, // [mip_level * layer_count * face_count + ...]

    pub fn mipCount(self: *const TextureAsset) usize {
        const div = @max(@as(usize, self.layer_count) * @as(usize, self.face_count), 1);
        return self.mips.len / div;
    }

    pub fn deinit(gpa: Allocator, self: *TextureAsset) void {
        for (self.mips) |m| gpa.free(m.data);
        gpa.free(self.mips);
        self.mips = &.{};
    }

    pub fn loader() loader_mod.LoaderVTable {
        return loader_mod.TypedLoader(TextureAsset).make(&.{ ".png", ".jpg", ".jpeg", ".hdr", ".ktx2" }, null, loadFn, deinit);
    }

    fn loadFn(_: ?*anyopaque, ctx: *loader_mod.LoadContext) !TextureAsset {
        return decodeTexture(ctx.gpa, ctx.raw_bytes);
    }
};

pub const FontAsset = struct {
    data: []u8,
    is_cff: bool,
    units_per_em: u16,
    num_glyphs: u16,

    pub fn deinit(gpa: Allocator, self: *FontAsset) void {
        gpa.free(self.data);
        self.data = &.{};
    }

    pub fn loader() loader_mod.LoaderVTable {
        return loader_mod.TypedLoader(FontAsset).make(&.{ ".ttf", ".otf" }, null, loadFn, deinit);
    }

    fn loadFn(_: ?*anyopaque, ctx: *loader_mod.LoadContext) !FontAsset {
        return parseFontAsset(ctx.gpa, ctx.raw_bytes);
    }
};

pub fn parseFontAsset(gpa: Allocator, bytes: []const u8) !FontAsset {
    if (bytes.len < 12) return error.InvalidFontData;
    const sfnt_ver = std.mem.readInt(u32, bytes[0..4], .big);
    const is_cff = sfnt_ver == 0x4F54544F; // 'OTTO'
    const is_ttf = sfnt_ver == 0x00010000 or sfnt_ver == 0x74727565; // 1.0 or 'true'
    if (!is_ttf and !is_cff) return error.UnsupportedFontFormat;

    const num_tables = std.mem.readInt(u16, bytes[4..6], .big);
    if (bytes.len < 12 + @as(usize, num_tables) * 16) return error.InvalidFontData;

    var upem: u16 = 1000;
    var num_glyphs: u16 = 0;
    var found_head = false;
    var found_maxp = false;

    for (0..num_tables) |i| {
        const rec = 12 + i * 16;
        const tag = bytes[rec .. rec + 4];
        const off = std.mem.readInt(u32, bytes[rec + 8 ..][0..4], .big);
        const len = std.mem.readInt(u32, bytes[rec + 12 ..][0..4], .big);
        if (@as(u64, off) + @as(u64, len) > bytes.len) return error.InvalidFontData;
        if (std.mem.eql(u8, tag, "head") and len >= 20) {
            upem = std.mem.readInt(u16, bytes[off + 18 ..][0..2], .big);
            found_head = true;
        } else if (std.mem.eql(u8, tag, "maxp") and len >= 6) {
            num_glyphs = std.mem.readInt(u16, bytes[off + 4 ..][0..2], .big);
            found_maxp = true;
        }
    }
    if (!found_head or !found_maxp) return error.InvalidFontData;

    return .{
        .data = try gpa.dupe(u8, bytes),
        .is_cff = is_cff,
        .units_per_em = upem,
        .num_glyphs = num_glyphs,
    };
}

// ---------------------------------------------------------------------------
// Radiance HDR (`.hdr`) Decoder & Encoder
// ---------------------------------------------------------------------------

pub fn encodeHdr(gpa: Allocator, width: u32, height: u32, rgba_f32: []const f32) ![]u8 {
    if (width == 0 or height == 0 or rgba_f32.len < @as(usize, width) * @as(usize, height) * 4) {
        return error.InvalidHdrData;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const hdr = try std.fmt.allocPrint(gpa, "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y {d} +X {d}\n", .{ height, width });
    defer gpa.free(hdr);
    try out.appendSlice(gpa, hdr);

    const px_count = @as(usize, width) * @as(usize, height);
    for (0..px_count) |i| {
        const r = @max(rgba_f32[i * 4 + 0], 0.0);
        const g = @max(rgba_f32[i * 4 + 1], 0.0);
        const b = @max(rgba_f32[i * 4 + 2], 0.0);
        const v = @max(r, @max(g, b));
        if (v < 1e-32) {
            try out.appendSlice(gpa, &.{ 0, 0, 0, 0 });
        } else {
            const fe = std.math.frexp(v);
            const scale = fe.significand * 256.0 / v;
            try out.appendSlice(gpa, &.{
                @intFromFloat(std.math.clamp(r * scale, 0.0, 255.0)),
                @intFromFloat(std.math.clamp(g * scale, 0.0, 255.0)),
                @intFromFloat(std.math.clamp(b * scale, 0.0, 255.0)),
                @intCast(std.math.clamp(fe.exponent + 128, 0, 255)),
            });
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn decodeHdr(gpa: Allocator, bytes: []const u8) !TextureAsset {
    if (!std.mem.startsWith(u8, bytes, "#?RADIANCE") and !std.mem.startsWith(u8, bytes, "#?RGBE")) {
        return error.InvalidHdrHeader;
    }

    // Skip header lines until blank line
    var pos: usize = 0;
    while (pos < bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse return error.InvalidHdrHeader;
        const line = std.mem.trimEnd(u8, bytes[pos..nl], "\r");
        pos = nl + 1;
        if (line.len == 0) break;
    }

    // Parse resolution line: "-Y <H> +X <W>"
    const res_nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse return error.InvalidHdrHeader;
    const res_line = std.mem.trim(u8, bytes[pos..res_nl], " \t\r");
    pos = res_nl + 1;

    var tok = std.mem.tokenizeScalar(u8, res_line, ' ');
    const y_axis = tok.next() orelse return error.InvalidHdrHeader;
    const h_str = tok.next() orelse return error.InvalidHdrHeader;
    const x_axis = tok.next() orelse return error.InvalidHdrHeader;
    const w_str = tok.next() orelse return error.InvalidHdrHeader;
    if (!std.mem.eql(u8, y_axis, "-Y") or !std.mem.eql(u8, x_axis, "+X")) return error.UnsupportedHdrOrientation;
    const height = try std.fmt.parseInt(u32, h_str, 10);
    const width = try std.fmt.parseInt(u32, w_str, 10);
    if (width == 0 or height == 0 or width > 16384 or height > 16384) return error.InvalidHdrDimensions;

    const rgba_len = std.math.mul(usize, @as(usize, width) * @as(usize, height), 16) catch return error.InvalidHdrDimensions;
    const out_bytes = try gpa.alloc(u8, rgba_len);
    errdefer gpa.free(out_bytes);
    const out_f32: [*]f32 = @ptrCast(@alignCast(out_bytes.ptr));

    const scanline = try gpa.alloc(u8, @as(usize, width) * 4);
    defer gpa.free(scanline);

    for (0..height) |y| {
        if (pos + 4 > bytes.len) return error.TruncatedHdrData;
        const b0 = bytes[pos];
        const b1 = bytes[pos + 1];
        const b2 = bytes[pos + 2];
        const b3 = bytes[pos + 3];

        const is_new_rle = (width >= 8 and width <= 0x7FFF and b0 == 2 and b1 == 2 and (b2 & 0x80) == 0);
        if (is_new_rle) {
            const scan_w = (@as(u32, b2) << 8) | b3;
            if (scan_w != width) return error.InvalidHdrData;
            pos += 4;
            for (0..4) |ch| {
                var x: usize = 0;
                while (x < width) {
                    if (pos >= bytes.len) return error.TruncatedHdrData;
                    const code = bytes[pos];
                    pos += 1;
                    if (code > 128) {
                        const run = @as(usize, code - 128);
                        if (pos >= bytes.len or x + run > width) return error.InvalidHdrData;
                        const val = bytes[pos];
                        pos += 1;
                        for (0..run) |ri| scanline[(x + ri) * 4 + ch] = val;
                        x += run;
                    } else {
                        const count = @as(usize, code);
                        if (count == 0 or pos + count > bytes.len or x + count > width) return error.InvalidHdrData;
                        for (0..count) |ri| scanline[(x + ri) * 4 + ch] = bytes[pos + ri];
                        pos += count;
                        x += count;
                    }
                }
            }
        } else {
            const raw_len = @as(usize, width) * 4;
            if (pos + raw_len > bytes.len) return error.TruncatedHdrData;
            @memcpy(scanline, bytes[pos .. pos + raw_len]);
            pos += raw_len;
        }

        const row_base = y * @as(usize, width) * 4;
        for (0..width) |x| {
            const r = scanline[x * 4 + 0];
            const g = scanline[x * 4 + 1];
            const b = scanline[x * 4 + 2];
            const e = scanline[x * 4 + 3];
            const di = row_base + x * 4;
            if (e == 0) {
                out_f32[di + 0] = 0.0;
                out_f32[di + 1] = 0.0;
                out_f32[di + 2] = 0.0;
                out_f32[di + 3] = 1.0;
            } else {
                const scale = std.math.ldexp(@as(f32, 1.0), @as(i32, e) - (128 + 8));
                out_f32[di + 0] = @as(f32, @floatFromInt(r)) * scale;
                out_f32[di + 1] = @as(f32, @floatFromInt(g)) * scale;
                out_f32[di + 2] = @as(f32, @floatFromInt(b)) * scale;
                out_f32[di + 3] = 1.0;
            }
        }
    }

    const mips = try gpa.alloc(MipLevelData, 1);
    mips[0] = .{ .width = width, .height = height, .data = out_bytes };
    return .{
        .width = width,
        .height = height,
        .format = .rgba32_float,
        .mips = mips,
    };
}

// ---------------------------------------------------------------------------
// KTX2 Container Decoder & Encoder
// ---------------------------------------------------------------------------

pub const ktx2_identifier = [12]u8{ 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, 0x0D, 0x0A, 0x1A, 0x0A };

pub fn pixelFormatToVkFormat(fmt: PixelFormat) u32 {
    return switch (fmt) {
        .rgba8_unorm => 37, // VK_FORMAT_R8G8B8A8_UNORM
        .rgba8_srgb => 43, // VK_FORMAT_R8G8B8A8_SRGB
        .rgba16_float => 97, // VK_FORMAT_R16G16B16A16_SFLOAT
        .rgba32_float => 109, // VK_FORMAT_R32G32B32A32_SFLOAT
        .bc5_rg_unorm => 141, // VK_FORMAT_BC5_UNORM_BLOCK
        .bc7_rgba_unorm => 145, // VK_FORMAT_BC7_UNORM_BLOCK
        .bc7_rgba_srgb => 146, // VK_FORMAT_BC7_SRGB_BLOCK
        .astc_4x4_unorm => 157, // VK_FORMAT_ASTC_4x4_UNORM_BLOCK
        .astc_4x4_srgb => 158, // VK_FORMAT_ASTC_4x4_SRGB_BLOCK
        .astc_6x6_unorm => 165, // VK_FORMAT_ASTC_6x6_UNORM_BLOCK
        .astc_8x8_unorm => 171, // VK_FORMAT_ASTC_8x8_UNORM_BLOCK
    };
}

pub fn vkFormatToPixelFormat(vk: u32) ?PixelFormat {
    return switch (vk) {
        37 => .rgba8_unorm,
        43 => .rgba8_srgb,
        97 => .rgba16_float,
        109 => .rgba32_float,
        141 => .bc5_rg_unorm,
        145 => .bc7_rgba_unorm,
        146 => .bc7_rgba_srgb,
        157 => .astc_4x4_unorm,
        158 => .astc_4x4_srgb,
        165 => .astc_6x6_unorm,
        171 => .astc_8x8_unorm,
        else => null,
    };
}

pub fn encodeKtx2(
    gpa: Allocator,
    width: u32,
    height: u32,
    format: PixelFormat,
    mip_payloads: []const []const u8,
) ![]u8 {
    if (width == 0 or height == 0 or mip_payloads.len == 0) return error.InvalidKtx2;
    const header_size: usize = 80;
    const index_size = mip_payloads.len * 24;
    var total_data: usize = 0;
    for (mip_payloads) |m| total_data += m.len;

    const out = try gpa.alloc(u8, header_size + index_size + total_data);
    @memset(out, 0);

    @memcpy(out[0..12], &ktx2_identifier);
    std.mem.writeInt(u32, out[12..16], pixelFormatToVkFormat(format), .little);
    std.mem.writeInt(u32, out[16..20], 1, .little); // typeSize
    std.mem.writeInt(u32, out[20..24], width, .little);
    std.mem.writeInt(u32, out[24..28], height, .little);
    std.mem.writeInt(u32, out[28..32], 0, .little); // pixelDepth
    std.mem.writeInt(u32, out[32..36], 0, .little); // layerCount (0 = non-array)
    std.mem.writeInt(u32, out[36..40], 1, .little); // faceCount
    std.mem.writeInt(u32, out[40..44], @intCast(mip_payloads.len), .little);
    std.mem.writeInt(u32, out[44..48], 0, .little); // supercompressionScheme = none

    var data_off: u64 = header_size + index_size;
    for (mip_payloads, 0..) |m, i| {
        const idx_off = header_size + i * 24;
        std.mem.writeInt(u64, out[idx_off + 0 ..][0..8], data_off, .little);
        std.mem.writeInt(u64, out[idx_off + 8 ..][0..8], m.len, .little);
        std.mem.writeInt(u64, out[idx_off + 16 ..][0..8], m.len, .little);
        @memcpy(out[@intCast(data_off) .. @intCast(data_off + m.len)], m);
        data_off += m.len;
    }
    return out;
}

pub fn decodeKtx2(gpa: Allocator, bytes: []const u8) !TextureAsset {
    if (bytes.len < 80 or !std.mem.eql(u8, bytes[0..12], &ktx2_identifier)) return error.InvalidKtx2;
    const vk_fmt = std.mem.readInt(u32, bytes[12..16], .little);
    const format = vkFormatToPixelFormat(vk_fmt) orelse return error.UnsupportedKtx2Format;
    const width = std.mem.readInt(u32, bytes[20..24], .little);
    const height = std.mem.readInt(u32, bytes[24..28], .little);
    const raw_layers = std.mem.readInt(u32, bytes[32..36], .little);
    const layer_count = @max(raw_layers, 1);
    const face_count = @max(std.mem.readInt(u32, bytes[36..40], .little), 1);
    const level_count = @max(std.mem.readInt(u32, bytes[40..44], .little), 1);
    const scheme = std.mem.readInt(u32, bytes[44..48], .little); // 0=none, 3=zlib

    if (width == 0 or height == 0) return error.InvalidKtx2;
    if (80 + @as(usize, level_count) * 24 > bytes.len) return error.InvalidKtx2;

    const mips = try gpa.alloc(MipLevelData, level_count);
    var filled: usize = 0;
    errdefer {
        for (mips[0..filled]) |m| gpa.free(m.data);
        gpa.free(mips);
    }

    for (0..level_count) |li| {
        const idx_off = 80 + li * 24;
        const byte_offset = std.math.cast(usize, std.mem.readInt(u64, bytes[idx_off + 0 ..][0..8], .little)) orelse return error.InvalidKtx2;
        const byte_length = std.math.cast(usize, std.mem.readInt(u64, bytes[idx_off + 8 ..][0..8], .little)) orelse return error.InvalidKtx2;
        const uncomp_len = std.math.cast(usize, std.mem.readInt(u64, bytes[idx_off + 16 ..][0..8], .little)) orelse return error.InvalidKtx2;
        if (byte_offset + byte_length > bytes.len) return error.InvalidKtx2;

        const src = bytes[byte_offset .. byte_offset + byte_length];
        const decoded: []u8 = switch (scheme) {
            0 => try gpa.dupe(u8, src),
            3 => blk: {
                const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
                defer gpa.free(win);
                var reader = std.Io.Reader.fixed(src);
                var decomp = std.compress.flate.Decompress.init(&reader, .zlib, win);
                const dst = try gpa.alloc(u8, uncomp_len);
                errdefer gpa.free(dst);
                decomp.reader.readSliceAll(dst) catch return error.CorruptKtx2Zlib;
                break :blk dst;
            },
            else => return error.UnsupportedKtx2Supercompression,
        };

        const shift: u5 = @intCast(@min(li, 31));
        mips[li] = .{
            .width = @max(1, width >> shift),
            .height = @max(1, height >> shift),
            .data = decoded,
        };
        filled += 1;
    }

    return .{
        .width = width,
        .height = height,
        .format = format,
        .layer_count = layer_count,
        .face_count = face_count,
        .mips = mips,
    };
}

// ---------------------------------------------------------------------------
// Baseline JPEG Decoder (SOF0) + Minimal Encoder Helper
// ---------------------------------------------------------------------------

const jpeg_zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const HuffTable = struct {
    valid: bool = false,
    counts: [16]u8 = @splat(0),
    symbols: [256]u8 = @splat(0),
    max_code: [17]i32 = @splat(-1),
    val_offset: [17]i32 = @splat(0),

    fn build(self: *HuffTable) void {
        var code: i32 = 0;
        var sym_idx: i32 = 0;
        for (1..17) |bits| {
            const cnt = self.counts[bits - 1];
            self.val_offset[bits] = sym_idx - code;
            code += cnt;
            self.max_code[bits] = if (cnt > 0) code - 1 else -1;
            sym_idx += cnt;
            code <<= 1;
        }
        self.valid = true;
    }
};

const JpegBitReader = struct {
    data: []const u8,
    pos: usize = 0,
    buf: u32 = 0,
    bits: u5 = 0,

    fn nextByte(self: *JpegBitReader) !u8 {
        if (self.pos >= self.data.len) return error.TruncatedJpeg;
        const b = self.data[self.pos];
        self.pos += 1;
        if (b == 0xFF) {
            if (self.pos < self.data.len and self.data[self.pos] == 0x00) {
                self.pos += 1; // byte stuffing
            }
        }
        return b;
    }

    fn readBit(self: *JpegBitReader) !u1 {
        if (self.bits == 0) {
            self.buf = try self.nextByte();
            self.bits = 8;
        }
        self.bits -= 1;
        return @intCast((self.buf >> self.bits) & 1);
    }

    fn readBits(self: *JpegBitReader, n: u5) !i32 {
        if (n == 0) return 0;
        var v: i32 = 0;
        for (0..n) |_| {
            v = (v << 1) | try self.readBit();
        }
        return v;
    }

    fn decodeHuff(self: *JpegBitReader, ht: *const HuffTable) !u8 {
        var code: i32 = 0;
        for (1..17) |len| {
            code = (code << 1) | try self.readBit();
            if (code <= ht.max_code[len]) {
                const idx = ht.val_offset[len] + code;
                if (idx < 0 or idx >= 256) return error.InvalidJpegHuffman;
                return ht.symbols[@intCast(idx)];
            }
        }
        return error.InvalidJpegHuffman;
    }

    fn receiveExtend(self: *JpegBitReader, s: u5) !i32 {
        if (s == 0) return 0;
        var v = try self.readBits(s);
        const half: i32 = @as(i32, 1) << (s - 1);
        if (v < half) {
            v -= (@as(i32, 1) << s) - 1;
        }
        return v;
    }

    fn alignRestart(self: *JpegBitReader) void {
        self.bits = 0;
        self.buf = 0;
        while (self.pos + 1 < self.data.len) {
            if (self.data[self.pos] == 0xFF and self.data[self.pos + 1] >= 0xD0 and self.data[self.pos + 1] <= 0xD7) {
                self.pos += 2;
                return;
            }
            self.pos += 1;
        }
    }
};

fn idct8x8(block: *[64]f32) void {
    var tmp: [64]f32 = undefined;
    const c = @as(f32, 1.0 / @sqrt(2.0));
    const pi_16 = std.math.pi / 16.0;

    // Rows
    for (0..8) |y| {
        for (0..8) |x| {
            var sum: f32 = 0.0;
            for (0..8) |u| {
                const cu: f32 = if (u == 0) c else 1.0;
                sum += cu * block[y * 8 + u] * @cos(@as(f32, @floatFromInt((2 * x + 1) * u)) * pi_16);
            }
            tmp[y * 8 + x] = sum * 0.5;
        }
    }
    // Columns
    for (0..8) |x| {
        for (0..8) |y| {
            var sum: f32 = 0.0;
            for (0..8) |v| {
                const cv: f32 = if (v == 0) c else 1.0;
                sum += cv * tmp[v * 8 + x] * @cos(@as(f32, @floatFromInt((2 * y + 1) * v)) * pi_16);
            }
            block[y * 8 + x] = sum * 0.5 + 128.0;
        }
    }
}

pub fn decodeJpeg(gpa: Allocator, bytes: []const u8) !TextureAsset {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;

    var dqt: [4][64]f32 = @splat(@splat(1.0));
    var dc_ht: [4]HuffTable = @splat(.{});
    var ac_ht: [4]HuffTable = @splat(.{});
    var restart_interval: u32 = 0;

    const Comp = struct {
        id: u8 = 0,
        h: u8 = 1,
        v: u8 = 1,
        tq: u8 = 0,
        td: u8 = 0,
        ta: u8 = 0,
        dc_pred: i32 = 0,
    };
    var comps: [3]Comp = @splat(.{});
    var comp_count: u8 = 0;
    var width: u32 = 0;
    var height: u32 = 0;
    var pos: usize = 2;
    var sos_data_start: ?usize = null;

    while (pos + 1 < bytes.len) {
        if (bytes[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        while (pos < bytes.len and bytes[pos] == 0xFF) pos += 1;
        if (pos >= bytes.len) break;
        const marker = bytes[pos];
        pos += 1;

        if (marker == 0xD9) break; // EOI
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos + 2 > bytes.len) return error.TruncatedJpeg;
        const seg_len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.InvalidJpeg;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;

        switch (marker) {
            0xDB => { // DQT
                var si: usize = 0;
                while (si < seg.len) {
                    const pq_tq = seg[si];
                    si += 1;
                    const pq = pq_tq >> 4;
                    const tq = pq_tq & 0x0F;
                    if (tq >= 4) return error.InvalidJpeg;
                    for (0..64) |k| {
                        const qv: f32 = if (pq == 0) blk: {
                            if (si >= seg.len) return error.InvalidJpeg;
                            const b = seg[si];
                            si += 1;
                            break :blk @floatFromInt(b);
                        } else blk: {
                            if (si + 2 > seg.len) return error.InvalidJpeg;
                            const w = std.mem.readInt(u16, seg[si..][0..2], .big);
                            si += 2;
                            break :blk @floatFromInt(w);
                        };
                        dqt[tq][jpeg_zigzag[k]] = qv;
                    }
                }
            },
            0xC0 => { // SOF0 Baseline DCT
                if (seg.len < 6 or seg[0] != 8) return error.UnsupportedJpeg;
                height = std.mem.readInt(u16, seg[1..3], .big);
                width = std.mem.readInt(u16, seg[3..5], .big);
                comp_count = seg[5];
                if (width == 0 or height == 0 or (comp_count != 1 and comp_count != 3)) return error.UnsupportedJpeg;
                if (seg.len < 6 + @as(usize, comp_count) * 3) return error.InvalidJpeg;
                for (0..comp_count) |ci| {
                    const o = 6 + ci * 3;
                    comps[ci].id = seg[o];
                    comps[ci].h = @max(seg[o + 1] >> 4, 1);
                    comps[ci].v = @max(seg[o + 1] & 0x0F, 1);
                    comps[ci].tq = seg[o + 2] & 3;
                }
            },
            0xC4 => { // DHT
                var si: usize = 0;
                while (si + 17 <= seg.len) {
                    const tc_th = seg[si];
                    si += 1;
                    const tc = tc_th >> 4;
                    const th = tc_th & 0x0F;
                    if (th >= 4) return error.InvalidJpeg;
                    var ht: *HuffTable = if (tc == 0) &dc_ht[th] else &ac_ht[th];
                    ht.* = .{};
                    var total_sym: usize = 0;
                    for (0..16) |bi| {
                        ht.counts[bi] = seg[si + bi];
                        total_sym += seg[si + bi];
                    }
                    si += 16;
                    if (si + total_sym > seg.len or total_sym > 256) return error.InvalidJpeg;
                    @memcpy(ht.symbols[0..total_sym], seg[si .. si + total_sym]);
                    si += total_sym;
                    ht.build();
                }
            },
            0xDD => { // DRI
                if (seg.len >= 2) restart_interval = std.mem.readInt(u16, seg[0..2], .big);
            },
            0xDA => { // SOS
                if (seg.len < 1) return error.InvalidJpeg;
                const ns = seg[0];
                if (seg.len < 1 + @as(usize, ns) * 2) return error.InvalidJpeg;
                for (0..ns) |si| {
                    const cid = seg[1 + si * 2];
                    const tbls = seg[2 + si * 2];
                    for (0..comp_count) |ci| {
                        if (comps[ci].id == cid) {
                            comps[ci].td = (tbls >> 4) & 3;
                            comps[ci].ta = tbls & 3;
                        }
                    }
                }
                sos_data_start = pos;
                break;
            },
            else => {},
        }
    }

    const scan_start = sos_data_start orelse return error.InvalidJpeg;
    if (width == 0 or height == 0) return error.InvalidJpeg;

    var max_h: u32 = 1;
    var max_v: u32 = 1;
    for (0..comp_count) |ci| {
        max_h = @max(max_h, comps[ci].h);
        max_v = @max(max_v, comps[ci].v);
    }

    const mcu_w = max_h * 8;
    const mcu_h = max_v * 8;
    const mcus_x = (width + mcu_w - 1) / mcu_w;
    const mcus_y = (height + mcu_h - 1) / mcu_h;

    const rgba = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    errdefer gpa.free(rgba);
    @memset(rgba, 255);

    var br: JpegBitReader = .{ .data = bytes[scan_start..] };
    var y_blocks: [4][64]f32 = undefined;
    var cb_block: [64]f32 = @splat(128.0);
    var cr_block: [64]f32 = @splat(128.0);
    var mcu_idx: u32 = 0;

    for (0..mcus_y) |my| {
        for (0..mcus_x) |mx| {
            if (restart_interval > 0 and mcu_idx > 0 and (mcu_idx % restart_interval) == 0) {
                br.alignRestart();
                for (0..comp_count) |ci| comps[ci].dc_pred = 0;
            }
            mcu_idx += 1;

            for (0..comp_count) |ci| {
                const comp = &comps[ci];
                const d_ht = &dc_ht[comp.td];
                const a_ht = &ac_ht[comp.ta];
                const q = &dqt[comp.tq];
                if (!d_ht.valid or !a_ht.valid) return error.InvalidJpegHuffman;

                for (0..comp.v) |bv| {
                    for (0..comp.h) |bh| {
                        var coeffs: [64]f32 = @splat(0.0);
                        const dc_cat = try br.decodeHuff(d_ht);
                        const dc_diff = try br.receiveExtend(@intCast(dc_cat & 0x0F));
                        comp.dc_pred += dc_diff;
                        coeffs[0] = @as(f32, @floatFromInt(comp.dc_pred)) * q[0];

                        var k: usize = 1;
                        while (k < 64) {
                            const sym = try br.decodeHuff(a_ht);
                            if (sym == 0x00) break; // EOB
                            const run = sym >> 4;
                            const cat = sym & 0x0F;
                            if (sym == 0xF0) {
                                k += 16;
                                continue;
                            }
                            k += run;
                            if (k >= 64) break;
                            const val = try br.receiveExtend(@intCast(cat));
                            const zz = jpeg_zigzag[k];
                            coeffs[zz] = @as(f32, @floatFromInt(val)) * q[zz];
                            k += 1;
                        }

                        idct8x8(&coeffs);
                        if (ci == 0) {
                            const bi = @min(bv * comp.h + bh, 3);
                            y_blocks[bi] = coeffs;
                        } else if (ci == 1) {
                            cb_block = coeffs;
                        } else {
                            cr_block = coeffs;
                        }
                    }
                }
            }

            // Write MCU pixels to RGBA8
            for (0..mcu_h) |py| {
                const wy = my * mcu_h + py;
                if (wy >= height) continue;
                for (0..mcu_w) |px| {
                    const wx = mx * mcu_w + px;
                    if (wx >= width) continue;

                    const y_bh = @min(px / 8, comps[0].h - 1);
                    const y_bv = @min(py / 8, comps[0].v - 1);
                    const y_bi = @min(y_bv * comps[0].h + y_bh, 3);
                    const y_val = y_blocks[y_bi][(py % 8) * 8 + (px % 8)];

                    const out_off = (wy * width + wx) * 4;
                    if (comp_count == 1) {
                        const gv: u8 = @intFromFloat(std.math.clamp(y_val, 0.0, 255.0));
                        rgba[out_off + 0] = gv;
                        rgba[out_off + 1] = gv;
                        rgba[out_off + 2] = gv;
                        rgba[out_off + 3] = 255;
                    } else {
                        const cx: usize = @min((px * comps[1].h) / max_h, 7);
                        const cy: usize = @min((py * comps[1].v) / max_v, 7);
                        const cb = cb_block[cy * 8 + cx] - 128.0;
                        const cr = cr_block[cy * 8 + cx] - 128.0;
                        rgba[out_off + 0] = @intFromFloat(std.math.clamp(y_val + 1.402 * cr, 0.0, 255.0));
                        rgba[out_off + 1] = @intFromFloat(std.math.clamp(y_val - 0.344136 * cb - 0.714136 * cr, 0.0, 255.0));
                        rgba[out_off + 2] = @intFromFloat(std.math.clamp(y_val + 1.772 * cb, 0.0, 255.0));
                        rgba[out_off + 3] = 255;
                    }
                }
            }
        }
    }

    const mips = try gpa.alloc(MipLevelData, 1);
    mips[0] = .{ .width = width, .height = height, .data = rgba };
    return .{
        .width = width,
        .height = height,
        .format = .rgba8_srgb,
        .mips = mips,
    };
}

/// Generates a valid minimal 8x8 grayscale solid-color Baseline JPEG for round-trip testing.
pub fn encodeSolidGrayscaleJpeg8x8(gpa: Allocator, luma: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // SOI
    try out.appendSlice(gpa, &.{ 0xFF, 0xD8 });
    // DQT (table 0, all 1s)
    try out.appendSlice(gpa, &.{ 0xFF, 0xDB, 0x00, 67, 0x00 });
    var q: [64]u8 = @splat(1);
    _ = &q;
    try out.appendSlice(gpa, &q);
    // SOF0 (8x8, 1 component)
    try out.appendSlice(gpa, &.{ 0xFF, 0xC0, 0x00, 11, 8, 0, 8, 0, 8, 1, 1, 0x11, 0 });
    // DHT DC table 0: categories 0..10 using fixed codes (1 symbol per len 1..11? Use simple 0x00..0x0B)
    // Use 12 symbols of length 4 bits (Wait: max 16 symbols; 12 symbols fit in 4 bits: codes 0..11)
    try out.appendSlice(gpa, &.{
        0xFF, 0xC4, 0x00, 31, 0x00,
        0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
    });
    // DHT AC table 0: single symbol EOB (0x00) of length 1
    try out.appendSlice(gpa, &.{
        0xFF, 0xC4, 0x00, 20, 0x10,
        1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0x00,
    });
    // SOS
    try out.appendSlice(gpa, &.{ 0xFF, 0xDA, 0x00, 8, 1, 1, 0x00, 0, 63, 0 });

    // Encode DC = (luma - 128) * 8 (inverse of 8x8 IDCT scaling where coeff[0] contributes coeff[0] / 8)
    const dc_val: i32 = (@as(i32, luma) - 128) * 8;
    var cat: u5 = 0;
    var mag: i32 = if (dc_val < 0) -dc_val else dc_val;
    while (mag > 0) : (mag >>= 1) cat += 1;

    var bit_buf: u32 = 0;
    var bit_cnt: u5 = 0;
    const emitBit = struct {
        fn push(list: *std.ArrayList(u8), alloc: Allocator, bbuf: *u32, bcnt: *u5, bit: u1) !void {
            bbuf.* = (bbuf.* << 1) | bit;
            bcnt.* += 1;
            if (bcnt.* == 8) {
                const byte: u8 = @intCast(bbuf.* & 0xFF);
                try list.append(alloc, byte);
                if (byte == 0xFF) try list.append(alloc, 0x00);
                bcnt.* = 0;
                bbuf.* = 0;
            }
        }
    }.push;

    // 4-bit Huffman code for category `cat` (code == cat)
    var i: i32 = 3;
    while (i >= 0) : (i -= 1) {
        try emitBit(&out, gpa, &bit_buf, &bit_cnt, @intCast((@as(u32, cat) >> @intCast(i)) & 1));
    }
    if (cat > 0) {
        const enc: u32 = if (dc_val >= 0)
            @intCast(dc_val)
        else
            @intCast(dc_val + (@as(i32, 1) << cat) - 1);
        var bi: i32 = @as(i32, cat) - 1;
        while (bi >= 0) : (bi -= 1) {
            try emitBit(&out, gpa, &bit_buf, &bit_cnt, @intCast((enc >> @intCast(bi)) & 1));
        }
    }
    // AC EOB (1-bit code 0)
    try emitBit(&out, gpa, &bit_buf, &bit_cnt, 0);
    while (bit_cnt != 0) try emitBit(&out, gpa, &bit_buf, &bit_cnt, 1);

    // EOI
    try out.appendSlice(gpa, &.{ 0xFF, 0xD9 });
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Minimal Pure-Zig PNG Decoder (8-bit RGB/RGBA/Grayscale/GrayA)
// ---------------------------------------------------------------------------

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

pub fn decodePngAsset(gpa: Allocator, bytes: []const u8) !TextureAsset {
    const sig = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], &sig)) return error.InvalidPng;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (pos + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const ctype = bytes[pos + 4 .. pos + 8];
        if (pos + 12 + len > bytes.len) return error.InvalidPng;
        const cdata = bytes[pos + 8 .. pos + 8 + len];
        pos += 12 + len;

        if (std.mem.eql(u8, ctype, "IHDR") and len >= 13) {
            width = std.mem.readInt(u32, cdata[0..4], .big);
            height = std.mem.readInt(u32, cdata[4..8], .big);
            bit_depth = cdata[8];
            color_type = cdata[9];
            if (width == 0 or height == 0 or bit_depth != 8) return error.UnsupportedPng;
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(gpa, cdata);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
    }

    const bpp: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.UnsupportedPng,
    };
    const stride = @as(usize, width) * bpp;
    const raw_len = @as(usize, height) * (1 + stride);
    const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(win);
    var reader = std.Io.Reader.fixed(idat.items);
    var decomp = std.compress.flate.Decompress.init(&reader, .zlib, win);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    decomp.reader.readSliceAll(raw) catch return error.InvalidPng;

    const recon = try gpa.alloc(u8, @as(usize, height) * stride);
    defer gpa.free(recon);

    for (0..height) |y| {
        const ftype = raw[y * (1 + stride)];
        const src_row = raw[y * (1 + stride) + 1 ..][0..stride];
        const dst_row = recon[y * stride ..][0..stride];
        for (0..stride) |x| {
            const a: u8 = if (x >= bpp) dst_row[x - bpp] else 0;
            const b: u8 = if (y > 0) recon[(y - 1) * stride + x] else 0;
            const c: u8 = if (y > 0 and x >= bpp) recon[(y - 1) * stride + x - bpp] else 0;
            dst_row[x] = switch (ftype) {
                0 => src_row[x],
                1 => src_row[x] +% a,
                2 => src_row[x] +% b,
                3 => src_row[x] +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => src_row[x] +% paeth(a, b, c),
                else => return error.InvalidPng,
            };
        }
    }

    const rgba = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    errdefer gpa.free(rgba);
    for (0..@as(usize, width) * @as(usize, height)) |i| {
        switch (color_type) {
            0 => {
                const v = recon[i];
                rgba[i * 4 ..][0..4].* = .{ v, v, v, 255 };
            },
            2 => rgba[i * 4 ..][0..4].* = .{ recon[i * 3], recon[i * 3 + 1], recon[i * 3 + 2], 255 },
            4 => {
                const v = recon[i * 2];
                rgba[i * 4 ..][0..4].* = .{ v, v, v, recon[i * 2 + 1] };
            },
            6 => rgba[i * 4 ..][0..4].* = .{ recon[i * 4], recon[i * 4 + 1], recon[i * 4 + 2], recon[i * 4 + 3] },
            else => unreachable,
        }
    }

    const mips = try gpa.alloc(MipLevelData, 1);
    mips[0] = .{ .width = width, .height = height, .data = rgba };
    return .{
        .width = width,
        .height = height,
        .format = .rgba8_srgb,
        .mips = mips,
    };
}

/// Auto-detects PNG, JPEG, Radiance HDR, or KTX2 by magic header and decodes into a `TextureAsset`.
pub fn decodeTexture(gpa: Allocator, bytes: []const u8) !TextureAsset {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..12], &ktx2_identifier)) {
        return decodeKtx2(gpa, bytes);
    }
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], &.{ 137, 80, 78, 71, 13, 10, 26, 10 })) {
        return decodePngAsset(gpa, bytes);
    }
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xD8) {
        return decodeJpeg(gpa, bytes);
    }
    if (std.mem.startsWith(u8, bytes, "#?RADIANCE") or std.mem.startsWith(u8, bytes, "#?RGBE")) {
        return decodeHdr(gpa, bytes);
    }
    return error.UnsupportedTextureFormat;
}
