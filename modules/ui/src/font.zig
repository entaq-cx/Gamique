//! Dual-mode UI Font Engine:
//! - Pure-Zig TrueType (`sfnt`) parser (`head`, `maxp`, `hhea`, `hmtx`, `cmap` fmt 4/12,
//!   `loca`, `glyf` simple + composite quadratic Beziers, `kern` fmt 0) with anti-aliased
//!   supersampled scanline winding rasterizer.
//! - Zero-asset built-in geometric sans/mono ASCII (`32..126`) SDF fallback rasterizer
//!   and analytical vector `IconId` rasterizer.
//! - Dynamic shelf-packed `r8_unorm` GPU glyph atlas (`DynamicFontAtlas`) with LRU eviction
//!   and dirty-region incremental GPU uploads.
//! - Optional `render2d.MsdfFont` bridge for scalable game UI titles/outlines/shadows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const render2d = @import("gamique_render2d");

pub const IconId = enum(u16) {
    none = 0,
    check,
    chevron_right,
    chevron_down,
    close,
    plus,
    minus,
    search,
    undo,
    redo,
    play,
    pause,
    stop,
    folder,
    file,
    settings,
    eye,
    lock,
    trash,
    arrow_up,
    arrow_down,
    arrow_left,
    arrow_right,
    color_wheel,
    link,
};

pub const GlyphCacheKey = struct {
    font_id: u8,
    is_icon: u8,
    codepoint: u32,
    px_size_q: u16, // quantized to 0.5 px units (px_size * 2)
};

pub const CachedGlyph = struct {
    uv_rect: [4]f32 = .{ 0, 0, 0, 0 },
    offset_x: f32 = 0.0, // physical px from pen X
    offset_y: f32 = 0.0, // physical px from baseline (positive downward for top edge)
    width: f32 = 0.0, // physical px
    height: f32 = 0.0, // physical px
    advance_px: f32 = 0.0, // physical px
    last_used_frame: u64 = 0,
};

const Shelf = struct {
    y: u32,
    height: u32,
    cursor_x: u32,
};

/// Dynamic shelf-packed `r8_unorm` glyph atlas with incremental dirty-row GPU uploads.
pub const DynamicFontAtlas = struct {
    gpa: Allocator,
    width: u32,
    height: u32,
    pixels: []u8,
    texture: rhi.TextureHandle = .invalid,
    shelves: std.ArrayList(Shelf) = .empty,
    cache: std.AutoHashMapUnmanaged(GlyphCacheKey, CachedGlyph) = .{},
    dirty_min_y: u32 = std.math.maxInt(u32),
    dirty_max_y: u32 = 0,
    full_dirty: bool = false,
    current_frame: u64 = 0,
    eviction_count: u64 = 0,

    pub fn init(gpa: Allocator, device: *rhi.Device, width: u32, height: u32) !DynamicFontAtlas {
        const w = @max(width, 64);
        const h = @max(height, 64);
        const pixels = try gpa.alloc(u8, @as(usize, w) * @as(usize, h));
        errdefer gpa.free(pixels);
        @memset(pixels, 0);

        const tex = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = .r8_unorm,
            .usage = .{ .sampler = true },
            .label = "ui.dynamic_font_atlas",
        });
        errdefer device.destroyTexture(tex);

        return .{
            .gpa = gpa,
            .width = w,
            .height = h,
            .pixels = pixels,
            .texture = tex,
            .dirty_min_y = 0,
            .dirty_max_y = h,
            .full_dirty = true,
        };
    }

    pub fn deinit(self: *DynamicFontAtlas, device: *rhi.Device) void {
        if (self.texture.isValid()) {
            device.destroyTexture(self.texture);
            self.texture = .invalid;
        }
        self.shelves.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.gpa.free(self.pixels);
    }

    pub fn beginFrame(self: *DynamicFontAtlas, frame_index: u64) void {
        self.current_frame = frame_index;
    }

    pub fn clear(self: *DynamicFontAtlas) void {
        @memset(self.pixels, 0);
        self.shelves.clearRetainingCapacity();
        self.cache.clearRetainingCapacity();
        self.dirty_min_y = 0;
        self.dirty_max_y = self.height;
        self.full_dirty = true;
        self.eviction_count += 1;
    }

    fn markDirtyRows(self: *DynamicFontAtlas, y0: u32, y1: u32) void {
        self.dirty_min_y = @min(self.dirty_min_y, y0);
        self.dirty_max_y = @max(self.dirty_max_y, @min(y1, self.height));
    }

    pub fn isDirty(self: *const DynamicFontAtlas) bool {
        return self.full_dirty or self.dirty_min_y < self.dirty_max_y;
    }

    pub fn uploadIfDirty(self: *DynamicFontAtlas, copy_pass: *rhi.CopyPass) !void {
        if (!self.texture.isValid() or !self.isDirty()) return;
        if (self.full_dirty) {
            try copy_pass.uploadTexture(
                self.texture,
                .{ .x = 0, .y = 0, .width = self.width, .height = self.height, .cycle = true },
                self.pixels,
            );
            self.full_dirty = false;
            self.dirty_min_y = std.math.maxInt(u32);
            self.dirty_max_y = 0;
            return;
        }
        const y0 = self.dirty_min_y;
        const y1 = @min(self.dirty_max_y, self.height);
        if (y1 <= y0) return;
        const h = y1 - y0;
        const start = @as(usize, y0) * self.width;
        const len = @as(usize, h) * self.width;
        try copy_pass.uploadTexture(
            self.texture,
            .{ .x = 0, .y = y0, .width = self.width, .height = h, .cycle = false },
            self.pixels[start .. start + len],
        );
        self.dirty_min_y = std.math.maxInt(u32);
        self.dirty_max_y = 0;
    }

    /// Reserves a padded bitmap region `(x, y)` inside the atlas.
    /// If full, resets the atlas (evicting cached glyphs from prior frames).
    pub fn allocateRect(self: *DynamicFontAtlas, bw: u32, bh: u32) ?struct { x: u32, y: u32 } {
        if (bw == 0 or bh == 0) return .{ .x = 0, .y = 0 };
        const pad: u32 = 1;
        const pw = bw + pad * 2;
        const ph = bh + pad * 2;
        if (pw > self.width or ph > self.height) return null;

        if (self.tryPlaceOnShelf(pw, ph)) |pos| {
            return .{ .x = pos.x + pad, .y = pos.y + pad };
        }
        // Try compacting / evicting stale entries when atlas fills up
        self.clear();
        if (self.tryPlaceOnShelf(pw, ph)) |pos| {
            return .{ .x = pos.x + pad, .y = pos.y + pad };
        }
        return null;
    }

    fn tryPlaceOnShelf(self: *DynamicFontAtlas, pw: u32, ph: u32) ?struct { x: u32, y: u32 } {
        // Best-fit existing shelf
        var best_idx: ?usize = null;
        var best_waste: u32 = std.math.maxInt(u32);
        for (self.shelves.items, 0..) |shelf, i| {
            if (shelf.height >= ph and shelf.cursor_x + pw <= self.width) {
                const waste = shelf.height - ph;
                if (waste < best_waste) {
                    best_waste = waste;
                    best_idx = i;
                }
            }
        }
        if (best_idx) |idx| {
            const shelf = &self.shelves.items[idx];
            const x = shelf.cursor_x;
            shelf.cursor_x += pw;
            return .{ .x = x, .y = shelf.y };
        }

        const next_y: u32 = if (self.shelves.items.len == 0) 0 else blk: {
            const last = self.shelves.items[self.shelves.items.len - 1];
            break :blk last.y + last.height;
        };
        if (next_y + ph > self.height) return null;

        // Round shelf height up slightly for better reuse
        const shelf_h = @min(self.height - next_y, @max(ph, (ph + 3) & ~@as(u32, 3)));
        self.shelves.append(self.gpa, .{
            .y = next_y,
            .height = shelf_h,
            .cursor_x = pw,
        }) catch return null;
        return .{ .x = 0, .y = next_y };
    }

    pub fn blitBitmap(self: *DynamicFontAtlas, dst_x: u32, dst_y: u32, bw: u32, bh: u32, src: []const u8) void {
        if (bw == 0 or bh == 0) return;
        for (0..bh) |row| {
            const dy = dst_y + @as(u32, @intCast(row));
            if (dy >= self.height) break;
            const src_off = row * bw;
            const dst_off = @as(usize, dy) * self.width + dst_x;
            const copy_w = @min(bw, self.width - dst_x);
            @memcpy(self.pixels[dst_off .. dst_off + copy_w], src[src_off .. src_off + copy_w]);
        }
        self.markDirtyRows(dst_y, dst_y + bh + 1);
    }

    pub inline fn uvForRect(self: *const DynamicFontAtlas, x: u32, y: u32, w: u32, h: u32) [4]f32 {
        const inv_w = 1.0 / @as(f32, @floatFromInt(self.width));
        const inv_h = 1.0 / @as(f32, @floatFromInt(self.height));
        return .{
            @as(f32, @floatFromInt(x)) * inv_w,
            @as(f32, @floatFromInt(y)) * inv_h,
            @as(f32, @floatFromInt(x + w)) * inv_w,
            @as(f32, @floatFromInt(y + h)) * inv_h,
        };
    }
};

// ---------------------------------------------------------------------------
// Pure-Zig TrueType (`sfnt`) Parser & Supersampled Scanline Rasterizer
// ---------------------------------------------------------------------------

fn readU16Be(data: []const u8, off: usize) ?u16 {
    if (off + 2 > data.len) return null;
    return std.mem.readInt(u16, data[off..][0..2], .big);
}

fn readI16Be(data: []const u8, off: usize) ?i16 {
    if (off + 2 > data.len) return null;
    return std.mem.readInt(i16, data[off..][0..2], .big);
}

fn readU32Be(data: []const u8, off: usize) ?u32 {
    if (off + 4 > data.len) return null;
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

const TableSlice = struct {
    offset: usize,
    length: usize,
};

const EdgeSeg = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    dir: f32, // +1 going down, -1 going up
};

pub const TrueTypeFont = struct {
    data: []const u8,
    units_per_em: u16,
    ascender: i16,
    descender: i16,
    line_gap: i16,
    num_glyphs: u16,
    num_hmetrics: u16,
    index_to_loc_format: i16,
    cmap_offset: usize = 0,
    cmap_format: u16 = 0,
    loca_offset: usize = 0,
    glyf_offset: usize = 0,
    hmtx_offset: usize = 0,
    kern_subtable_offset: ?usize = null,
    is_cff: bool = false,
    cff_offset: usize = 0,
    cff_length: usize = 0,
    cff_charstrings_offset: usize = 0,

    pub const ParseError = error{
        InvalidFontData,
        MissingRequiredTable,
        UnsupportedCmap,
    };

    pub fn parse(data: []const u8) ParseError!TrueTypeFont {
        if (data.len < 12) return error.InvalidFontData;
        const sfnt_ver = readU32Be(data, 0) orelse return error.InvalidFontData;
        const is_cff = sfnt_ver == 0x4F54544F; // 'OTTO'
        if (!is_cff and sfnt_ver != 0x00010000 and sfnt_ver != 0x74727565) { // 1.0 or 'true'
            return error.InvalidFontData;
        }
        const num_tables = readU16Be(data, 4) orelse return error.InvalidFontData;
        if (12 + @as(usize, num_tables) * 16 > data.len) return error.InvalidFontData;

        var head_tbl: ?TableSlice = null;
        var hhea_tbl: ?TableSlice = null;
        var maxp_tbl: ?TableSlice = null;
        var hmtx_tbl: ?TableSlice = null;
        var cmap_tbl: ?TableSlice = null;
        var loca_tbl: ?TableSlice = null;
        var glyf_tbl: ?TableSlice = null;
        var cff_tbl: ?TableSlice = null;
        var kern_tbl: ?TableSlice = null;

        for (0..num_tables) |i| {
            const rec = 12 + i * 16;
            const tag = data[rec..][0..4];
            const off = readU32Be(data, rec + 8) orelse return error.InvalidFontData;
            const len = readU32Be(data, rec + 12) orelse return error.InvalidFontData;
            const off_u = std.math.cast(usize, off) orelse continue;
            const len_u = std.math.cast(usize, len) orelse continue;
            const end_u = std.math.add(usize, off_u, len_u) catch continue;
            if (end_u > data.len) continue;
            const slice: TableSlice = .{ .offset = off_u, .length = len_u };

            if (std.mem.eql(u8, tag, "head")) head_tbl = slice
            else if (std.mem.eql(u8, tag, "hhea")) hhea_tbl = slice
            else if (std.mem.eql(u8, tag, "maxp")) maxp_tbl = slice
            else if (std.mem.eql(u8, tag, "hmtx")) hmtx_tbl = slice
            else if (std.mem.eql(u8, tag, "cmap")) cmap_tbl = slice
            else if (std.mem.eql(u8, tag, "loca")) loca_tbl = slice
            else if (std.mem.eql(u8, tag, "glyf")) glyf_tbl = slice
            else if (std.mem.eql(u8, tag, "CFF ")) cff_tbl = slice
            else if (std.mem.eql(u8, tag, "kern")) kern_tbl = slice;
        }

        const head = head_tbl orelse return error.MissingRequiredTable;
        const hhea = hhea_tbl orelse return error.MissingRequiredTable;
        const maxp = maxp_tbl orelse return error.MissingRequiredTable;
        const hmtx = hmtx_tbl orelse return error.MissingRequiredTable;
        const cmap = cmap_tbl orelse return error.MissingRequiredTable;

        var loca_off: usize = 0;
        var glyf_off: usize = 0;
        var cff_off: usize = 0;
        var cff_len: usize = 0;
        var cff_cs_off: usize = 0;

        if (is_cff) {
            const cff = cff_tbl orelse return error.MissingRequiredTable;
            cff_off = cff.offset;
            cff_len = cff.length;
            cff_cs_off = parseCffCharStringsOffset(data, cff.offset, cff.length) orelse return error.InvalidFontData;
        } else {
            const loca = loca_tbl orelse return error.MissingRequiredTable;
            const glyf = glyf_tbl orelse return error.MissingRequiredTable;
            loca_off = loca.offset;
            glyf_off = glyf.offset;
        }

        const units_per_em = readU16Be(data, head.offset + 18) orelse return error.InvalidFontData;
        if (units_per_em == 0) return error.InvalidFontData;
        const index_to_loc_format = readI16Be(data, head.offset + 50) orelse return error.InvalidFontData;

        const ascender = readI16Be(data, hhea.offset + 4) orelse return error.InvalidFontData;
        const descender = readI16Be(data, hhea.offset + 6) orelse return error.InvalidFontData;
        const line_gap = readI16Be(data, hhea.offset + 8) orelse return error.InvalidFontData;
        const num_hmetrics = readU16Be(data, hhea.offset + 34) orelse return error.InvalidFontData;
        const num_glyphs = readU16Be(data, maxp.offset + 4) orelse return error.InvalidFontData;

        // Pick best cmap subtable (prefer format 12 Unicode full, else format 4 BMP)
        const cmap_count = readU16Be(data, cmap.offset + 2) orelse return error.InvalidFontData;
        var best_off: usize = 0;
        var best_fmt: u16 = 0;
        for (0..cmap_count) |i| {
            const rec = cmap.offset + 4 + i * 8;
            const platform_id = readU16Be(data, rec) orelse continue;
            const encoding_id = readU16Be(data, rec + 2) orelse continue;
            const sub_off = readU32Be(data, rec + 4) orelse continue;
            const abs_off = cmap.offset + sub_off;
            const fmt = readU16Be(data, abs_off) orelse continue;

            const is_unicode = (platform_id == 0) or (platform_id == 3 and (encoding_id == 1 or encoding_id == 10));
            if (!is_unicode) continue;
            if (fmt == 12) {
                best_off = abs_off;
                best_fmt = 12;
                break;
            } else if (fmt == 4 and best_fmt != 12) {
                best_off = abs_off;
                best_fmt = 4;
            }
        }
        if (best_fmt == 0) return error.UnsupportedCmap;

        // Optional format-0 kerning table
        var kern_sub: ?usize = null;
        if (kern_tbl) |kt| {
            const n_tables = readU16Be(data, kt.offset + 2) orelse 0;
            var koff = kt.offset + 4;
            for (0..n_tables) |_| {
                const sub_len = readU16Be(data, koff + 2) orelse break;
                const coverage = readU16Be(data, koff + 4) orelse break;
                if ((coverage & 0xFF00) == 0 and (coverage & 0x0001) != 0) {
                    kern_sub = koff + 6;
                    break;
                }
                if (sub_len == 0) break;
                koff += sub_len;
            }
        }

        return .{
            .data = data,
            .units_per_em = units_per_em,
            .ascender = ascender,
            .descender = descender,
            .line_gap = line_gap,
            .num_glyphs = num_glyphs,
            .num_hmetrics = num_hmetrics,
            .index_to_loc_format = index_to_loc_format,
            .cmap_offset = best_off,
            .cmap_format = best_fmt,
            .loca_offset = loca_off,
            .glyf_offset = glyf_off,
            .hmtx_offset = hmtx.offset,
            .kern_subtable_offset = kern_sub,
            .is_cff = is_cff,
            .cff_offset = cff_off,
            .cff_length = cff_len,
            .cff_charstrings_offset = cff_cs_off,
        };
    }

    const CffIndex = struct {
        count: u16,
        off_size: u8,
        offsets_start: usize,
        data_start: usize,
        next_pos: usize,
    };

    fn readCffOffset(data: []const u8, pos: usize, off_size: u8) ?usize {
        if (pos + off_size > data.len or off_size == 0 or off_size > 4) return null;
        var v: usize = 0;
        for (0..off_size) |i| v = (v << 8) | data[pos + i];
        return v;
    }

    fn parseCffIndex(data: []const u8, start: usize, limit: usize) ?CffIndex {
        const hdr_end = std.math.add(usize, start, 2) catch return null;
        if (hdr_end > limit) return null;
        const count = readU16Be(data, start) orelse return null;
        if (count == 0) {
            return .{ .count = 0, .off_size = 0, .offsets_start = hdr_end, .data_start = hdr_end, .next_pos = hdr_end };
        }
        const offsets_start = std.math.add(usize, start, 3) catch return null;
        if (offsets_start > limit) return null;
        const off_size = data[start + 2];
        if (off_size == 0 or off_size > 4) return null;
        const off_bytes = std.math.mul(usize, @as(usize, count) + 1, off_size) catch return null;
        const data_base = std.math.add(usize, offsets_start, off_bytes) catch return null;
        if (data_base > limit) return null;
        const last_off_rel = std.math.mul(usize, count, off_size) catch return null;
        const last_off_pos = std.math.add(usize, offsets_start, last_off_rel) catch return null;
        const last_off = readCffOffset(data, last_off_pos, off_size) orelse return null;
        if (last_off == 0) return null;
        const next_pos = std.math.add(usize, data_base - 1, last_off) catch return null;
        if (next_pos > limit) return null;
        return .{
            .count = count,
            .off_size = off_size,
            .offsets_start = offsets_start,
            .data_start = data_base - 1,
            .next_pos = next_pos,
        };
    }

    fn getCffIndexItem(data: []const u8, idx: CffIndex, item: usize) ?[]const u8 {
        if (item >= idx.count) return null;
        const r0 = std.math.mul(usize, item, idx.off_size) catch return null;
        const r1 = std.math.mul(usize, item + 1, idx.off_size) catch return null;
        const p0 = std.math.add(usize, idx.offsets_start, r0) catch return null;
        const p1 = std.math.add(usize, idx.offsets_start, r1) catch return null;
        const o0 = readCffOffset(data, p0, idx.off_size) orelse return null;
        const o1 = readCffOffset(data, p1, idx.off_size) orelse return null;
        if (o0 == 0 or o1 < o0) return null;
        const s = std.math.add(usize, idx.data_start, o0) catch return null;
        const e = std.math.add(usize, idx.data_start, o1) catch return null;
        if (e > data.len) return null;
        return data[s..e];
    }

    fn parseCffCharStringsOffset(data: []const u8, cff_off: usize, cff_len: usize) ?usize {
        const cff_end = std.math.add(usize, cff_off, cff_len) catch return null;
        const limit = @min(data.len, cff_end);
        const hdr_end = std.math.add(usize, cff_off, 4) catch return null;
        if (hdr_end > limit) return null;
        const hdr_size = data[cff_off + 2];
        const name_start = std.math.add(usize, cff_off, hdr_size) catch return null;
        const name_idx = parseCffIndex(data, name_start, limit) orelse return null;
        const top_dict_idx = parseCffIndex(data, name_idx.next_pos, limit) orelse return null;
        const top_dict = getCffIndexItem(data, top_dict_idx, 0) orelse return null;

        var stack: [48]i32 = @splat(0);
        var sp: usize = 0;
        var pos: usize = 0;
        while (pos < top_dict.len) {
            const b0 = top_dict[pos];
            pos += 1;
            if (b0 <= 21) {
                var op: u16 = b0;
                if (b0 == 12) {
                    if (pos >= top_dict.len) break;
                    op = (@as(u16, 12) << 8) | top_dict[pos];
                    pos += 1;
                }
                if (op == 17 and sp > 0) {
                    const cs_rel = stack[sp - 1];
                    if (cs_rel <= 0) return null;
                    const abs = std.math.add(usize, cff_off, @as(usize, @intCast(cs_rel))) catch return null;
                    if (abs >= limit) return null;
                    return abs;
                }
                sp = 0;
            } else if (b0 >= 32 and b0 <= 246) {
                if (sp >= stack.len) return null;
                stack[sp] = @as(i32, b0) - 139;
                sp += 1;
            } else if (b0 >= 247 and b0 <= 250) {
                if (pos >= top_dict.len) break;
                const b1 = top_dict[pos];
                pos += 1;
                if (sp >= stack.len) return null;
                stack[sp] = (@as(i32, b0) - 247) * 256 + @as(i32, b1) + 108;
                sp += 1;
            } else if (b0 >= 251 and b0 <= 254) {
                if (pos >= top_dict.len) break;
                const b1 = top_dict[pos];
                pos += 1;
                if (sp >= stack.len) return null;
                stack[sp] = -(@as(i32, b0) - 251) * 256 - @as(i32, b1) - 108;
                sp += 1;
            } else if (b0 == 28) {
                if (pos + 2 > top_dict.len) break;
                const v = readI16Be(top_dict, pos) orelse break;
                pos += 2;
                if (sp >= stack.len) return null;
                stack[sp] = v;
                sp += 1;
            } else if (b0 == 29) {
                if (pos + 4 > top_dict.len) break;
                const v: i32 = @bitCast(readU32Be(top_dict, pos) orelse break);
                pos += 4;
                if (sp >= stack.len) return null;
                stack[sp] = v;
                sp += 1;
            } else if (b0 == 30) {
                // Real/BCD operand: nibbles until 0xF
                while (pos < top_dict.len) {
                    const nb = top_dict[pos];
                    pos += 1;
                    if ((nb >> 4) == 0x0F or (nb & 0x0F) == 0x0F) break;
                }
                if (sp >= stack.len) return null;
                stack[sp] = 0;
                sp += 1;
            }
        }
        return null;
    }

    fn pushEdgeLine(gpa: Allocator, edges: *std.ArrayList(EdgeSeg), x0: f32, y0: f32, x1: f32, y1: f32) !void {
        if (@abs(y1 - y0) < 1e-5) return;
        if (y0 < y1) {
            try edges.append(gpa, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .dir = 1.0 });
        } else {
            try edges.append(gpa, .{ .x0 = x1, .y0 = y1, .x1 = x0, .y1 = y0, .dir = -1.0 });
        }
    }

    fn flattenCubicBezier(
        gpa: Allocator,
        edges: *std.ArrayList(EdgeSeg),
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        x3: f32,
        y3: f32,
    ) !void {
        const steps: usize = 8;
        var px = x0;
        var py = y0;
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const omt = 1.0 - t;
            const nx = omt * omt * omt * x0 + 3.0 * omt * omt * t * x1 + 3.0 * omt * t * t * x2 + t * t * t * x3;
            const ny = omt * omt * omt * y0 + 3.0 * omt * omt * t * y1 + 3.0 * omt * t * t * y2 + t * t * t * y3;
            try pushEdgeLine(gpa, edges, px, py, nx, ny);
            px = nx;
            py = ny;
        }
    }

    fn collectCffGlyphEdges(
        self: *const TrueTypeFont,
        gpa: Allocator,
        glyph_id: u16,
        scale_x: f32,
        scale_y: f32,
        edges: *std.ArrayList(EdgeSeg),
    ) !void {
        const limit = @min(self.data.len, self.cff_offset + self.cff_length);
        const cs_idx = parseCffIndex(self.data, self.cff_charstrings_offset, limit) orelse return;
        const prog = getCffIndexItem(self.data, cs_idx, glyph_id) orelse return;

        var stack: [48]f32 = @splat(0);
        var sp: usize = 0;
        var pos: usize = 0;
        var cx: f32 = 0.0;
        var cy: f32 = 0.0;
        var sx: f32 = 0.0;
        var sy: f32 = 0.0;
        var path_open = false;
        var stem_count: usize = 0;

        while (pos < prog.len) {
            const b0 = prog[pos];
            pos += 1;
            if (b0 >= 32 and b0 <= 246) {
                if (sp >= stack.len) return;
                stack[sp] = @floatFromInt(@as(i32, b0) - 139);
                sp += 1;
            } else if (b0 >= 247 and b0 <= 250) {
                if (pos >= prog.len) break;
                const b1 = prog[pos];
                pos += 1;
                if (sp >= stack.len) return;
                stack[sp] = @floatFromInt((@as(i32, b0) - 247) * 256 + @as(i32, b1) + 108);
                sp += 1;
            } else if (b0 >= 251 and b0 <= 254) {
                if (pos >= prog.len) break;
                const b1 = prog[pos];
                pos += 1;
                if (sp >= stack.len) return;
                stack[sp] = @floatFromInt(-(@as(i32, b0) - 251) * 256 - @as(i32, b1) - 108);
                sp += 1;
            } else if (b0 == 28) {
                if (pos + 2 > prog.len) break;
                const v = readI16Be(prog, pos) orelse break;
                pos += 2;
                if (sp >= stack.len) return;
                stack[sp] = @floatFromInt(v);
                sp += 1;
            } else if (b0 == 255) {
                if (pos + 4 > prog.len) break;
                const fixed: i32 = @bitCast(readU32Be(prog, pos) orelse break);
                pos += 4;
                if (sp >= stack.len) return;
                stack[sp] = @as(f32, @floatFromInt(fixed)) / 65536.0;
                sp += 1;
            } else {
                switch (b0) {
                    1, 3, 18, 23 => {
                        stem_count += sp / 2;
                        sp = 0;
                    },
                    19, 20 => {
                        stem_count += sp / 2;
                        sp = 0;
                        const mask_bytes = (stem_count + 7) / 8;
                        pos = @min(prog.len, pos + mask_bytes);
                    },
                    14 => {
                        if (path_open) {
                            try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, sx * scale_x, sy * scale_y);
                        }
                        break;
                    },
                    21 => {
                        if (path_open) try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, sx * scale_x, sy * scale_y);
                        const base: usize = if (sp > 2) 1 else 0;
                        if (sp >= base + 2) {
                            cx += stack[base];
                            cy += stack[base + 1];
                            sx = cx;
                            sy = cy;
                            path_open = true;
                        }
                        sp = 0;
                    },
                    22 => {
                        if (path_open) try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, sx * scale_x, sy * scale_y);
                        const base: usize = if (sp > 1) 1 else 0;
                        if (sp >= base + 1) {
                            cx += stack[base];
                            sx = cx;
                            sy = cy;
                            path_open = true;
                        }
                        sp = 0;
                    },
                    4 => {
                        if (path_open) try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, sx * scale_x, sy * scale_y);
                        const base: usize = if (sp > 1) 1 else 0;
                        if (sp >= base + 1) {
                            cy += stack[base];
                            sx = cx;
                            sy = cy;
                            path_open = true;
                        }
                        sp = 0;
                    },
                    5 => {
                        var i: usize = 0;
                        while (i + 1 < sp) : (i += 2) {
                            const nx = cx + stack[i];
                            const ny = cy + stack[i + 1];
                            try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, nx * scale_x, ny * scale_y);
                            cx = nx;
                            cy = ny;
                        }
                        sp = 0;
                    },
                    6, 7 => {
                        var horiz = (b0 == 6);
                        for (0..sp) |i| {
                            const nx = if (horiz) cx + stack[i] else cx;
                            const ny = if (horiz) cy else cy + stack[i];
                            try pushEdgeLine(gpa, edges, cx * scale_x, cy * scale_y, nx * scale_x, ny * scale_y);
                            cx = nx;
                            cy = ny;
                            horiz = !horiz;
                        }
                        sp = 0;
                    },
                    8 => {
                        var i: usize = 0;
                        while (i + 5 < sp) : (i += 6) {
                            const x1 = cx + stack[i + 0];
                            const y1 = cy + stack[i + 1];
                            const x2 = x1 + stack[i + 2];
                            const y2 = y1 + stack[i + 3];
                            const x3 = x2 + stack[i + 4];
                            const y3 = y2 + stack[i + 5];
                            try flattenCubicBezier(gpa, edges, cx * scale_x, cy * scale_y, x1 * scale_x, y1 * scale_y, x2 * scale_x, y2 * scale_y, x3 * scale_x, y3 * scale_y);
                            cx = x3;
                            cy = y3;
                        }
                        sp = 0;
                    },
                    else => {
                        if (b0 == 12 and pos < prog.len) pos += 1;
                        sp = 0;
                    },
                }
            }
        }
    }

    pub inline fn scaleForPixelHeight(self: *const TrueTypeFont, px_size: f32) f32 {
        return px_size / @as(f32, @floatFromInt(self.units_per_em));
    }

    pub inline fn lineHeightNormalized(self: *const TrueTypeFont) f32 {
        const upm: f32 = @floatFromInt(self.units_per_em);
        return @as(f32, @floatFromInt(@as(i32, self.ascender) - @as(i32, self.descender) + @as(i32, self.line_gap))) / upm;
    }

    pub inline fn ascenderNormalized(self: *const TrueTypeFont) f32 {
        return @as(f32, @floatFromInt(self.ascender)) / @as(f32, @floatFromInt(self.units_per_em));
    }

    pub fn lookupGlyph(self: *const TrueTypeFont, codepoint: u21) u16 {
        if (self.cmap_format == 12) {
            const num_groups = readU32Be(self.data, self.cmap_offset + 12) orelse return 0;
            const cp: u32 = codepoint;
            var off = self.cmap_offset + 16;
            for (0..num_groups) |_| {
                const start_cc = readU32Be(self.data, off) orelse break;
                const end_cc = readU32Be(self.data, off + 4) orelse break;
                const start_gid = readU32Be(self.data, off + 8) orelse break;
                if (cp >= start_cc and cp <= end_cc) {
                    return @intCast(@min(start_gid + (cp - start_cc), std.math.maxInt(u16)));
                }
                off += 12;
            }
            return 0;
        }
        // Format 4 (BMP)
        if (codepoint > 0xFFFF) return 0;
        const cp: u16 = @intCast(codepoint);
        const seg_count_x2 = readU16Be(self.data, self.cmap_offset + 6) orelse return 0;
        const seg_count = seg_count_x2 / 2;
        const end_codes = self.cmap_offset + 14;
        const start_codes = end_codes + seg_count_x2 + 2;
        const id_deltas = start_codes + seg_count_x2;
        const id_range_offsets = id_deltas + seg_count_x2;

        for (0..seg_count) |i| {
            const end_c = readU16Be(self.data, end_codes + i * 2) orelse return 0;
            if (cp > end_c) continue;
            const start_c = readU16Be(self.data, start_codes + i * 2) orelse return 0;
            if (cp < start_c) return 0;
            const delta = readI16Be(self.data, id_deltas + i * 2) orelse return 0;
            const range_off_pos = id_range_offsets + i * 2;
            const range_off = readU16Be(self.data, range_off_pos) orelse return 0;
            if (range_off == 0) {
                return @intCast((@as(i32, cp) + @as(i32, delta)) & 0xFFFF);
            }
            const glyph_pos = range_off_pos + range_off + @as(usize, cp - start_c) * 2;
            const gid = readU16Be(self.data, glyph_pos) orelse return 0;
            if (gid == 0) return 0;
            return @intCast((@as(i32, gid) + @as(i32, delta)) & 0xFFFF);
        }
        return 0;
    }

    pub fn glyphAdvance(self: *const TrueTypeFont, glyph_id: u16) u16 {
        if (self.num_hmetrics == 0) return 0;
        const idx: usize = if (glyph_id < self.num_hmetrics) glyph_id else self.num_hmetrics - 1;
        return readU16Be(self.data, self.hmtx_offset + idx * 4) orelse 0;
    }

    pub fn kerning(self: *const TrueTypeFont, left_gid: u16, right_gid: u16) i16 {
        const sub = self.kern_subtable_offset orelse return 0;
        const n_pairs = readU16Be(self.data, sub) orelse return 0;
        const key: u32 = (@as(u32, left_gid) << 16) | @as(u32, right_gid);
        var lo: usize = 0;
        var hi: usize = n_pairs;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const off = sub + 8 + mid * 6;
            const pair_key = readU32Be(self.data, off) orelse return 0;
            if (pair_key == key) return readI16Be(self.data, off + 4) orelse 0;
            if (pair_key < key) lo = mid + 1 else hi = mid;
        }
        return 0;
    }

    fn glyphDataRange(self: *const TrueTypeFont, glyph_id: u16) ?struct { start: usize, end: usize } {
        if (glyph_id >= self.num_glyphs) return null;
        var o0: usize = 0;
        var o1: usize = 0;
        if (self.index_to_loc_format == 0) {
            o0 = @as(usize, readU16Be(self.data, self.loca_offset + @as(usize, glyph_id) * 2) orelse return null) * 2;
            o1 = @as(usize, readU16Be(self.data, self.loca_offset + @as(usize, glyph_id + 1) * 2) orelse return null) * 2;
        } else {
            o0 = readU32Be(self.data, self.loca_offset + @as(usize, glyph_id) * 4) orelse return null;
            o1 = readU32Be(self.data, self.loca_offset + @as(usize, glyph_id + 1) * 4) orelse return null;
        }
        if (o1 <= o0) return null;
        const start = self.glyf_offset + o0;
        const end = self.glyf_offset + o1;
        if (end > self.data.len) return null;
        return .{ .start = start, .end = end };
    }

    const Vertex = struct {
        x: f32,
        y: f32,
        on_curve: bool,
    };

    fn collectGlyphEdges(
        self: *const TrueTypeFont,
        gpa: Allocator,
        glyph_id: u16,
        scale_x: f32,
        scale_y: f32,
        tx: f32,
        ty: f32,
        depth: u8,
        edges: *std.ArrayList(EdgeSeg),
    ) !void {
        if (depth > 4) return;
        const range = self.glyphDataRange(glyph_id) orelse return;
        const glyph_slice = self.data[0..range.end];
        const num_contours = readI16Be(glyph_slice, range.start) orelse return;

        if (num_contours > 0) {
            const nc: usize = @intCast(num_contours);
            var pos = std.math.add(usize, range.start, 10) catch return;
            const end_pts_bytes = std.math.mul(usize, nc, 2) catch return;
            const end_pts_limit = std.math.add(usize, pos, end_pts_bytes) catch return;
            const inst_len_end = std.math.add(usize, end_pts_limit, 2) catch return;
            if (inst_len_end > range.end) return;

            var end_pts = try gpa.alloc(u16, nc);
            defer gpa.free(end_pts);
            for (0..nc) |i| {
                end_pts[i] = readU16Be(glyph_slice, pos + i * 2) orelse return;
            }
            pos = end_pts_limit;
            const inst_len = readU16Be(glyph_slice, pos) orelse return;
            const next_pos = std.math.add(usize, pos, 2 + @as(usize, inst_len)) catch return;
            if (next_pos > range.end) return;
            pos = next_pos;
            const n_pts: usize = @as(usize, end_pts[nc - 1]) + 1;
            if (n_pts == 0) return;

            var flags = try gpa.alloc(u8, n_pts);
            defer gpa.free(flags);
            var fi: usize = 0;
            while (fi < n_pts) {
                if (pos >= range.end) return;
                const fl = glyph_slice[pos];
                pos += 1;
                flags[fi] = fl;
                fi += 1;
                if ((fl & 0x08) != 0) {
                    if (pos >= range.end) return;
                    const rep = glyph_slice[pos];
                    pos += 1;
                    for (0..rep) |_| {
                        if (fi >= n_pts) break;
                        flags[fi] = fl;
                        fi += 1;
                    }
                }
            }
            if (fi < n_pts) return;

            var xs = try gpa.alloc(i64, n_pts);
            defer gpa.free(xs);
            var cur_x: i64 = 0;
            for (0..n_pts) |i| {
                const fl = flags[i];
                if ((fl & 0x02) != 0) {
                    if (pos >= range.end) return;
                    const dx: i64 = glyph_slice[pos];
                    pos += 1;
                    cur_x += if ((fl & 0x10) != 0) dx else -dx;
                } else if ((fl & 0x10) == 0) {
                    const dx = readI16Be(glyph_slice, pos) orelse return;
                    pos += 2;
                    cur_x += dx;
                }
                xs[i] = cur_x;
            }

            var ys = try gpa.alloc(i64, n_pts);
            defer gpa.free(ys);
            var cur_y: i64 = 0;
            for (0..n_pts) |i| {
                const fl = flags[i];
                if ((fl & 0x04) != 0) {
                    if (pos >= range.end) return;
                    const dy: i64 = glyph_slice[pos];
                    pos += 1;
                    cur_y += if ((fl & 0x20) != 0) dy else -dy;
                } else if ((fl & 0x20) == 0) {
                    const dy = readI16Be(glyph_slice, pos) orelse return;
                    pos += 2;
                    cur_y += dy;
                }
                ys[i] = cur_y;
            }

            // Convert each contour into flattened edges (handling quadratic Beziers)
            var contour_start: usize = 0;
            for (end_pts) |end_pt| {
                const c_end: usize = @as(usize, end_pt) + 1;
                if (c_end <= contour_start or c_end > n_pts) break;
                const count = c_end - contour_start;
                if (count >= 2) {
                    var verts = try std.ArrayList(Vertex).initCapacity(gpa, count + 2);
                    defer verts.deinit(gpa);
                    for (contour_start..c_end) |pi| {
                        verts.appendAssumeCapacity(.{
                            .x = @as(f32, @floatFromInt(xs[pi])) * scale_x + tx,
                            .y = @as(f32, @floatFromInt(ys[pi])) * scale_y + ty,
                            .on_curve = (flags[pi] & 0x01) != 0,
                        });
                    }
                    try flattenContour(gpa, verts.items, edges);
                }
                contour_start = c_end;
            }
        } else if (num_contours == -1) {
            // Composite glyph
            var pos = std.math.add(usize, range.start, 10) catch return;
            while (pos + 4 <= range.end) {
                const comp_flags = readU16Be(glyph_slice, pos) orelse break;
                const sub_gid = readU16Be(glyph_slice, pos + 2) orelse break;
                pos += 4;
                var arg1: i32 = 0;
                var arg2: i32 = 0;
                if ((comp_flags & 0x0001) != 0) {
                    arg1 = readI16Be(glyph_slice, pos) orelse break;
                    arg2 = readI16Be(glyph_slice, pos + 2) orelse break;
                    pos += 4;
                } else {
                    if (pos + 2 > range.end) break;
                    arg1 = @as(i8, @bitCast(glyph_slice[pos]));
                    arg2 = @as(i8, @bitCast(glyph_slice[pos + 1]));
                    pos += 2;
                }
                var m_sx: f32 = 1.0;
                var m_sy: f32 = 1.0;
                if ((comp_flags & 0x0008) != 0) {
                    const s = @as(f32, @floatFromInt(readI16Be(glyph_slice, pos) orelse break)) / 16384.0;
                    m_sx = s;
                    m_sy = s;
                    pos += 2;
                } else if ((comp_flags & 0x0040) != 0) {
                    m_sx = @as(f32, @floatFromInt(readI16Be(glyph_slice, pos) orelse break)) / 16384.0;
                    m_sy = @as(f32, @floatFromInt(readI16Be(glyph_slice, pos + 2) orelse break)) / 16384.0;
                    pos += 4;
                } else if ((comp_flags & 0x0080) != 0) {
                    m_sx = @as(f32, @floatFromInt(readI16Be(glyph_slice, pos) orelse break)) / 16384.0;
                    m_sy = @as(f32, @floatFromInt(readI16Be(glyph_slice, pos + 6) orelse break)) / 16384.0;
                    pos += 8;
                }
                const sub_tx = if ((comp_flags & 0x0002) != 0) tx + @as(f32, @floatFromInt(arg1)) * scale_x else tx;
                const sub_ty = if ((comp_flags & 0x0002) != 0) ty + @as(f32, @floatFromInt(arg2)) * scale_y else ty;
                try self.collectGlyphEdges(gpa, sub_gid, scale_x * m_sx, scale_y * m_sy, sub_tx, sub_ty, depth + 1, edges);
                if ((comp_flags & 0x0020) == 0) break;
            }
        }
    }

    pub const RasterBitmap = struct {
        pixels: []u8,
        width: u32,
        height: u32,
        offset_x: f32,
        offset_y: f32,
        advance_px: f32,

        pub fn deinit(self: *RasterBitmap, gpa: Allocator) void {
            gpa.free(self.pixels);
        }
    };

    /// Rasterizes `codepoint` at `px_size` physical pixels into a tight grayscale alpha bitmap.
    pub fn rasterizeGlyph(self: *const TrueTypeFont, gpa: Allocator, codepoint: u21, px_size: f32) !RasterBitmap {
        if (!std.math.isFinite(px_size) or px_size <= 0.0) {
            return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = 0 };
        }
        const gid = self.lookupGlyph(codepoint);
        const scale = self.scaleForPixelHeight(px_size);
        const advance_px = @as(f32, @floatFromInt(self.glyphAdvance(gid))) * scale;

        var edges: std.ArrayList(EdgeSeg) = .empty;
        defer edges.deinit(gpa);
        // Invert Y so Y goes down in bitmap space
        if (self.is_cff) {
            try self.collectCffGlyphEdges(gpa, gid, scale, -scale, &edges);
        } else {
            try self.collectGlyphEdges(gpa, gid, scale, -scale, 0.0, 0.0, 0, &edges);
        }

        if (edges.items.len == 0) {
            return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = advance_px };
        }

        var min_x: f32 = std.math.inf(f32);
        var min_y: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        for (edges.items) |e| {
            if (!std.math.isFinite(e.x0) or !std.math.isFinite(e.y0) or !std.math.isFinite(e.x1) or !std.math.isFinite(e.y1)) {
                return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = advance_px };
            }
            min_x = @min(min_x, @min(e.x0, e.x1));
            min_y = @min(min_y, @min(e.y0, e.y1));
            max_x = @max(max_x, @max(e.x0, e.x1));
            max_y = @max(max_y, @max(e.y0, e.y1));
        }

        const span_w = max_x - min_x;
        const span_h = max_y - min_y;
        if (!std.math.isFinite(span_w) or !std.math.isFinite(span_h) or
            span_w > 511.0 or span_h > 511.0 or @abs(min_x) > 1e6 or @abs(min_y) > 1e6)
        {
            return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = advance_px };
        }

        const ix0: i32 = @intFromFloat(@floor(min_x));
        const iy0: i32 = @intFromFloat(@floor(min_y));
        const ix1: i32 = @intFromFloat(@ceil(max_x));
        const iy1: i32 = @intFromFloat(@ceil(max_y));
        const bw: u32 = @intCast(@max(0, ix1 - ix0 + 1));
        const bh: u32 = @intCast(@max(0, iy1 - iy0 + 1));
        if (bw == 0 or bh == 0 or bw > 512 or bh > 512) {
            return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = advance_px };
        }

        const pixels = try gpa.alloc(u8, @as(usize, bw) * @as(usize, bh));
        errdefer gpa.free(pixels);
        @memset(pixels, 0);

        const fx0: f32 = @floatFromInt(ix0);
        const fy0: f32 = @floatFromInt(iy0);

        // 4x vertical supersampled nonzero winding scanline rasterizer
        const sub_samples: usize = 4;
        var row_winding = try gpa.alloc(f32, bw);
        defer gpa.free(row_winding);
        var intersections = try std.ArrayList(struct { x: f32, dir: f32 }).initCapacity(gpa, 16);
        defer intersections.deinit(gpa);

        for (0..bh) |py| {
            @memset(row_winding, 0.0);
            for (0..sub_samples) |sy| {
                const scan_y = fy0 + @as(f32, @floatFromInt(py)) + (@as(f32, @floatFromInt(sy)) + 0.5) / @as(f32, @floatFromInt(sub_samples));
                intersections.clearRetainingCapacity();
                for (edges.items) |e| {
                    if ((e.y0 <= scan_y and e.y1 > scan_y) or (e.y1 <= scan_y and e.y0 > scan_y)) {
                        const t = (scan_y - e.y0) / (e.y1 - e.y0);
                        const x = e.x0 + t * (e.x1 - e.x0) - fx0;
                        try intersections.append(gpa, .{ .x = x, .dir = e.dir });
                    }
                }
                if (intersections.items.len < 2) continue;
                std.mem.sort(@TypeOf(intersections.items[0]), intersections.items, {}, struct {
                    fn lt(_: void, a: @TypeOf(intersections.items[0]), b: @TypeOf(intersections.items[0])) bool {
                        return a.x < b.x;
                    }
                }.lt);

                var winding: f32 = 0.0;
                for (0..intersections.items.len - 1) |k| {
                    winding += intersections.items[k].dir;
                    if (@abs(winding) < 0.5) continue;
                    const x_start = @max(0.0, intersections.items[k].x);
                    const x_end = @min(@as(f32, @floatFromInt(bw)), intersections.items[k + 1].x);
                    if (x_end <= x_start) continue;
                    const s_px: usize = @intFromFloat(@floor(x_start));
                    const e_px: usize = @min(@as(usize, bw), @as(usize, @intFromFloat(@ceil(x_end))));
                    for (s_px..e_px) |px| {
                        const cov_l = @max(x_start, @as(f32, @floatFromInt(px)));
                        const cov_r = @min(x_end, @as(f32, @floatFromInt(px + 1)));
                        row_winding[px] += @max(0.0, cov_r - cov_l);
                    }
                }
            }
            const inv_sub = 255.0 / @as(f32, @floatFromInt(sub_samples));
            for (0..bw) |px| {
                const v = std.math.clamp(row_winding[px] * inv_sub, 0.0, 255.0);
                pixels[py * bw + px] = @intFromFloat(v + 0.5);
            }
        }

        return .{
            .pixels = pixels,
            .width = bw,
            .height = bh,
            .offset_x = fx0,
            .offset_y = fy0,
            .advance_px = advance_px,
        };
    }
};

fn addEdge(gpa: Allocator, edges: *std.ArrayList(EdgeSeg), x0: f32, y0: f32, x1: f32, y1: f32) !void {
    if (@abs(y1 - y0) < 1e-5) return;
    try edges.append(gpa, .{
        .x0 = x0,
        .y0 = y0,
        .x1 = x1,
        .y1 = y1,
        .dir = if (y1 > y0) 1.0 else -1.0,
    });
}

fn flattenQuad(
    gpa: Allocator,
    edges: *std.ArrayList(EdgeSeg),
    x0: f32,
    y0: f32,
    cx: f32,
    cy: f32,
    x1: f32,
    y1: f32,
) !void {
    const steps: usize = 6;
    var px = x0;
    var py = y0;
    for (1..steps + 1) |s| {
        const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
        const it = 1.0 - t;
        const nx = it * it * x0 + 2.0 * it * t * cx + t * t * x1;
        const ny = it * it * y0 + 2.0 * it * t * cy + t * t * y1;
        try addEdge(gpa, edges, px, py, nx, ny);
        px = nx;
        py = ny;
    }
}

fn flattenContour(gpa: Allocator, pts: []const TrueTypeFont.Vertex, edges: *std.ArrayList(EdgeSeg)) !void {
    const n = pts.len;
    if (n < 2) return;

    // Determine starting on-curve point
    var start_x: f32 = 0;
    var start_y: f32 = 0;
    var first_idx: usize = 0;
    if (pts[0].on_curve) {
        start_x = pts[0].x;
        start_y = pts[0].y;
        first_idx = 1;
    } else if (pts[n - 1].on_curve) {
        start_x = pts[n - 1].x;
        start_y = pts[n - 1].y;
        first_idx = 0;
    } else {
        start_x = (pts[n - 1].x + pts[0].x) * 0.5;
        start_y = (pts[n - 1].y + pts[0].y) * 0.5;
        first_idx = 0;
    }

    var cx = start_x;
    var cy = start_y;
    var i: usize = 0;
    while (i < n) {
        const idx = (first_idx + i) % n;
        const p = pts[idx];
        if (p.on_curve) {
            try addEdge(gpa, edges, cx, cy, p.x, p.y);
            cx = p.x;
            cy = p.y;
            i += 1;
        } else {
            const next_p = pts[(idx + 1) % n];
            if (next_p.on_curve) {
                try flattenQuad(gpa, edges, cx, cy, p.x, p.y, next_p.x, next_p.y);
                cx = next_p.x;
                cy = next_p.y;
                i += 2;
            } else {
                const mid_x = (p.x + next_p.x) * 0.5;
                const mid_y = (p.y + next_p.y) * 0.5;
                try flattenQuad(gpa, edges, cx, cy, p.x, p.y, mid_x, mid_y);
                cx = mid_x;
                cy = mid_y;
                i += 1;
            }
        }
    }
    if (@abs(cx - start_x) > 1e-4 or @abs(cy - start_y) > 1e-4) {
        try addEdge(gpa, edges, cx, cy, start_x, start_y);
    }
}

// ---------------------------------------------------------------------------
// Analytical Built-In Geometric Glyph & Vector Icon Rasterizer (Zero-Asset)
// ---------------------------------------------------------------------------

const Stroke = struct {
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
};

fn distToSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const dx = bx - ax;
    const dy = by - ay;
    const len_sq = dx * dx + dy * dy;
    if (len_sq <= 1e-7) return @sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));
    const t = std.math.clamp(((px - ax) * dx + (py - ay) * dy) / len_sq, 0.0, 1.0);
    const cx = ax + t * dx;
    const cy = ay + t * dy;
    return @sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
}

fn rasterizeBuiltinGlyph(gpa: Allocator, cp: u21, px_size: f32, mono: bool) !TrueTypeFont.RasterBitmap {
    const adv_norm: f32 = if (mono) 0.60 else builtinAdvance(cp);
    const adv_px = adv_norm * px_size;

    const strokes = builtinStrokes(cp);
    if (strokes.len == 0) {
        return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = adv_px };
    }

    const stroke_r = @max(0.052 * px_size, 0.65);
    const pad: f32 = @ceil(stroke_r + 1.5);
    const gw: f32 = @max(px_size * 0.54, 1.0);
    const gh: f32 = @max(px_size * 0.85, 1.0);
    const desc_pad: f32 = @ceil(gh * 0.22);
    const bw: u32 = @intFromFloat(@ceil(gw + pad * 2.0));
    const bh: u32 = @intFromFloat(@ceil(gh + pad * 2.0 + desc_pad));
    if (bw == 0 or bh == 0 or bw > 256 or bh > 256) {
        return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = adv_px };
    }

    const pixels = try gpa.alloc(u8, @as(usize, bw) * @as(usize, bh));
    const scale_x = gw;
    const scale_y = gh;
    const x_origin = pad + if (mono) (adv_px - gw) * 0.5 - pad else 0.0;
    const y_top = -0.82 * px_size - pad;

    for (0..bh) |py| {
        const ly = @as(f32, @floatFromInt(py)) + 0.5 - pad;
        const uy = 1.0 - ly / scale_y;
        for (0..bw) |px| {
            const lx = @as(f32, @floatFromInt(px)) + 0.5 - pad;
            const ux = lx / scale_x;

            var min_d: f32 = 1e9;
            for (strokes) |s| {
                const d = distToSegment(ux * scale_x, uy * scale_y, s.ax * scale_x, s.ay * scale_y, s.bx * scale_x, s.by * scale_y);
                if (d < min_d) min_d = d;
            }
            const cov = std.math.clamp(0.5 - (min_d - stroke_r), 0.0, 1.0);
            pixels[py * bw + px] = @intFromFloat(cov * 255.0 + 0.5);
        }
    }

    return .{
        .pixels = pixels,
        .width = bw,
        .height = bh,
        .offset_x = if (mono) @max(0.0, x_origin) else -0.5,
        .offset_y = y_top,
        .advance_px = adv_px,
    };
}

fn rasterizeIcon(gpa: Allocator, icon: IconId, px_size: f32) !TrueTypeFont.RasterBitmap {
    const dim: u32 = @intFromFloat(@ceil(@max(px_size, 4.0)));
    if (icon == .none or dim == 0 or dim > 256) {
        return .{ .pixels = &.{}, .width = 0, .height = 0, .offset_x = 0, .offset_y = 0, .advance_px = px_size };
    }
    const pixels = try gpa.alloc(u8, @as(usize, dim) * @as(usize, dim));
    const fdim: f32 = @floatFromInt(dim);
    const stroke_r = @max(fdim * 0.075, 0.75);

    const segs = iconStrokes(icon);
    for (0..dim) |py| {
        const v = (@as(f32, @floatFromInt(py)) + 0.5) / fdim;
        for (0..dim) |px| {
            const u = (@as(f32, @floatFromInt(px)) + 0.5) / fdim;
            var d: f32 = 1e9;
            if (icon == .play) {
                d = sdTriangle(u, v, 0.28, 0.18, 0.80, 0.50, 0.28, 0.82);
                const cov = std.math.clamp(0.5 - d * fdim, 0.0, 1.0);
                pixels[py * dim + px] = @intFromFloat(cov * 255.0 + 0.5);
                continue;
            } else if (icon == .stop) {
                const qx = @abs(u - 0.5) - 0.26;
                const qy = @abs(v - 0.5) - 0.26;
                d = @min(@max(qx, qy), 0.0) + @sqrt(@max(qx, 0.0) * @max(qx, 0.0) + @max(qy, 0.0) * @max(qy, 0.0));
                const cov = std.math.clamp(0.5 - d * fdim, 0.0, 1.0);
                pixels[py * dim + px] = @intFromFloat(cov * 255.0 + 0.5);
                continue;
            } else if (icon == .search) {
                const cd = @abs(@sqrt((u - 0.43) * (u - 0.43) + (v - 0.43) * (v - 0.43)) - 0.24) * fdim;
                const hd = distToSegment(u * fdim, v * fdim, 0.61 * fdim, 0.61 * fdim, 0.84 * fdim, 0.84 * fdim);
                d = @min(cd, hd);
            } else if (icon == .eye) {
                const ed = @abs(@sqrt((u - 0.5) * (u - 0.5) * 0.72 + (v - 0.5) * (v - 0.5) * 2.2) - 0.30) * fdim;
                const pupil = @sqrt((u - 0.5) * (u - 0.5) + (v - 0.5) * (v - 0.5)) * fdim - fdim * 0.09;
                const cov = std.math.clamp(@max(0.5 - (ed - stroke_r), 0.5 - pupil), 0.0, 1.0);
                pixels[py * dim + px] = @intFromFloat(cov * 255.0 + 0.5);
                continue;
            } else if (icon == .color_wheel) {
                const ring = @abs(@sqrt((u - 0.5) * (u - 0.5) + (v - 0.5) * (v - 0.5)) - 0.28) * fdim;
                d = ring;
            } else {
                for (segs) |s| {
                    const sd = distToSegment(u * fdim, v * fdim, s.ax * fdim, s.ay * fdim, s.bx * fdim, s.by * fdim);
                    if (sd < d) d = sd;
                }
            }
            const cov = std.math.clamp(0.5 - (d - stroke_r), 0.0, 1.0);
            pixels[py * dim + px] = @intFromFloat(cov * 255.0 + 0.5);
        }
    }

    return .{
        .pixels = pixels,
        .width = dim,
        .height = dim,
        .offset_x = 0.0,
        .offset_y = -fdim * 0.82,
        .advance_px = fdim,
    };
}

fn sdTriangle(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32) f32 {
    const e0x = x1 - x0;
    const e0y = y1 - y0;
    const e1x = x2 - x1;
    const e1y = y2 - y1;
    const e2x = x0 - x2;
    const e2y = y0 - y2;
    const v0x = px - x0;
    const v0y = py - y0;
    const v1x = px - x1;
    const v1y = py - y1;
    const v2x = px - x2;
    const v2y = py - y2;
    const c0 = std.math.clamp((v0x * e0x + v0y * e0y) / (e0x * e0x + e0y * e0y), 0.0, 1.0);
    const c1 = std.math.clamp((v1x * e1x + v1y * e1y) / (e1x * e1x + e1y * e1y), 0.0, 1.0);
    const c2 = std.math.clamp((v2x * e2x + v2y * e2y) / (e2x * e2x + e2y * e2y), 0.0, 1.0);
    const p0x = v0x - e0x * c0;
    const p0y = v0y - e0y * c0;
    const p1x = v1x - e1x * c1;
    const p1y = v1y - e1y * c1;
    const p2x = v2x - e2x * c2;
    const p2y = v2y - e2y * c2;
    const s = if (e0x * e2y - e0y * e2x >= 0.0) @as(f32, 1.0) else -1.0;
    const d0 = p0x * p0x + p0y * p0y;
    const d1 = p1x * p1x + p1y * p1y;
    const d2 = p2x * p2x + p2y * p2y;
    const s0 = s * (v0x * e0y - v0y * e0x);
    const s1 = s * (v1x * e1y - v1y * e1x);
    const s2 = s * (v2x * e2y - v2y * e2x);
    const inside = @min(@min(s0, s1), s2);
    const d = @sqrt(@min(@min(d0, d1), d2));
    return if (inside > 0.0) -d else d;
}

fn iconStrokes(icon: IconId) []const Stroke {
    return switch (icon) {
        .check => &.{ .{ .ax = 0.18, .ay = 0.54, .bx = 0.42, .by = 0.78 }, .{ .ax = 0.42, .ay = 0.78, .bx = 0.84, .by = 0.26 } },
        .chevron_right => &.{ .{ .ax = 0.34, .ay = 0.22, .bx = 0.68, .by = 0.50 }, .{ .ax = 0.68, .ay = 0.50, .bx = 0.34, .by = 0.78 } },
        .chevron_down => &.{ .{ .ax = 0.22, .ay = 0.36, .bx = 0.50, .by = 0.68 }, .{ .ax = 0.50, .ay = 0.68, .bx = 0.78, .by = 0.36 } },
        .close => &.{ .{ .ax = 0.24, .ay = 0.24, .bx = 0.76, .by = 0.76 }, .{ .ax = 0.76, .ay = 0.24, .bx = 0.24, .by = 0.76 } },
        .plus => &.{ .{ .ax = 0.50, .ay = 0.20, .bx = 0.50, .by = 0.80 }, .{ .ax = 0.20, .ay = 0.50, .bx = 0.80, .by = 0.50 } },
        .minus => &.{.{ .ax = 0.20, .ay = 0.50, .bx = 0.80, .by = 0.50 }},
        .undo => &.{
            .{ .ax = 0.24, .ay = 0.38, .bx = 0.62, .by = 0.38 },
            .{ .ax = 0.62, .ay = 0.38, .bx = 0.78, .by = 0.54 },
            .{ .ax = 0.78, .ay = 0.54, .bx = 0.62, .by = 0.72 },
            .{ .ax = 0.24, .ay = 0.38, .bx = 0.40, .by = 0.22 },
            .{ .ax = 0.24, .ay = 0.38, .bx = 0.40, .by = 0.54 },
        },
        .redo => &.{
            .{ .ax = 0.76, .ay = 0.38, .bx = 0.38, .by = 0.38 },
            .{ .ax = 0.38, .ay = 0.38, .bx = 0.22, .by = 0.54 },
            .{ .ax = 0.22, .ay = 0.54, .bx = 0.38, .by = 0.72 },
            .{ .ax = 0.76, .ay = 0.38, .bx = 0.60, .by = 0.22 },
            .{ .ax = 0.76, .ay = 0.38, .bx = 0.60, .by = 0.54 },
        },
        .pause => &.{ .{ .ax = 0.34, .ay = 0.22, .bx = 0.34, .by = 0.78 }, .{ .ax = 0.66, .ay = 0.22, .bx = 0.66, .by = 0.78 } },
        .folder => &.{
            .{ .ax = 0.14, .ay = 0.26, .bx = 0.42, .by = 0.26 },
            .{ .ax = 0.42, .ay = 0.26, .bx = 0.50, .by = 0.36 },
            .{ .ax = 0.50, .ay = 0.36, .bx = 0.86, .by = 0.36 },
            .{ .ax = 0.86, .ay = 0.36, .bx = 0.86, .by = 0.78 },
            .{ .ax = 0.86, .ay = 0.78, .bx = 0.14, .by = 0.78 },
            .{ .ax = 0.14, .ay = 0.78, .bx = 0.14, .by = 0.26 },
        },
        .file => &.{
            .{ .ax = 0.24, .ay = 0.16, .bx = 0.62, .by = 0.16 },
            .{ .ax = 0.62, .ay = 0.16, .bx = 0.76, .by = 0.30 },
            .{ .ax = 0.76, .ay = 0.30, .bx = 0.76, .by = 0.84 },
            .{ .ax = 0.76, .ay = 0.84, .bx = 0.24, .by = 0.84 },
            .{ .ax = 0.24, .ay = 0.84, .bx = 0.24, .by = 0.16 },
            .{ .ax = 0.36, .ay = 0.50, .bx = 0.64, .by = 0.50 },
            .{ .ax = 0.36, .ay = 0.66, .bx = 0.64, .by = 0.66 },
        },
        .settings => &.{
            .{ .ax = 0.50, .ay = 0.16, .bx = 0.50, .by = 0.84 },
            .{ .ax = 0.16, .ay = 0.50, .bx = 0.84, .by = 0.50 },
            .{ .ax = 0.26, .ay = 0.26, .bx = 0.74, .by = 0.74 },
            .{ .ax = 0.74, .ay = 0.26, .bx = 0.26, .by = 0.74 },
        },
        .lock => &.{
            .{ .ax = 0.24, .ay = 0.46, .bx = 0.76, .by = 0.46 },
            .{ .ax = 0.76, .ay = 0.46, .bx = 0.76, .by = 0.84 },
            .{ .ax = 0.76, .ay = 0.84, .bx = 0.24, .by = 0.84 },
            .{ .ax = 0.24, .ay = 0.84, .bx = 0.24, .by = 0.46 },
            .{ .ax = 0.34, .ay = 0.46, .bx = 0.34, .by = 0.24 },
            .{ .ax = 0.34, .ay = 0.24, .bx = 0.66, .by = 0.24 },
            .{ .ax = 0.66, .ay = 0.24, .bx = 0.66, .by = 0.46 },
        },
        .trash => &.{
            .{ .ax = 0.20, .ay = 0.28, .bx = 0.80, .by = 0.28 },
            .{ .ax = 0.38, .ay = 0.18, .bx = 0.62, .by = 0.18 },
            .{ .ax = 0.28, .ay = 0.28, .bx = 0.32, .by = 0.82 },
            .{ .ax = 0.32, .ay = 0.82, .bx = 0.68, .by = 0.82 },
            .{ .ax = 0.68, .ay = 0.82, .bx = 0.72, .by = 0.28 },
            .{ .ax = 0.44, .ay = 0.42, .bx = 0.44, .by = 0.68 },
            .{ .ax = 0.56, .ay = 0.42, .bx = 0.56, .by = 0.68 },
        },
        .arrow_up => &.{ .{ .ax = 0.50, .ay = 0.20, .bx = 0.50, .by = 0.80 }, .{ .ax = 0.28, .ay = 0.44, .bx = 0.50, .by = 0.20 }, .{ .ax = 0.50, .ay = 0.20, .bx = 0.72, .by = 0.44 } },
        .arrow_down => &.{ .{ .ax = 0.50, .ay = 0.20, .bx = 0.50, .by = 0.80 }, .{ .ax = 0.28, .ay = 0.56, .bx = 0.50, .by = 0.80 }, .{ .ax = 0.50, .ay = 0.80, .bx = 0.72, .by = 0.56 } },
        .arrow_left => &.{ .{ .ax = 0.20, .ay = 0.50, .bx = 0.80, .by = 0.50 }, .{ .ax = 0.44, .ay = 0.28, .bx = 0.20, .by = 0.50 }, .{ .ax = 0.20, .ay = 0.50, .bx = 0.44, .by = 0.72 } },
        .arrow_right => &.{ .{ .ax = 0.20, .ay = 0.50, .bx = 0.80, .by = 0.50 }, .{ .ax = 0.56, .ay = 0.28, .bx = 0.80, .by = 0.50 }, .{ .ax = 0.80, .ay = 0.50, .bx = 0.56, .by = 0.72 } },
        .link => &.{
            .{ .ax = 0.20, .ay = 0.50, .bx = 0.44, .by = 0.50 },
            .{ .ax = 0.56, .ay = 0.50, .bx = 0.80, .by = 0.50 },
            .{ .ax = 0.20, .ay = 0.36, .bx = 0.20, .by = 0.64 },
            .{ .ax = 0.80, .ay = 0.36, .bx = 0.80, .by = 0.64 },
        },
        else => &.{},
    };
}

fn builtinAdvance(cp: u21) f32 {
    return switch (cp) {
        ' ' => 0.30,
        'i', 'l', '!', '.', ',', ':', ';', '|', '\'', '`' => 0.28,
        'I', 'j', 'f', 't', 'r', '(', ')', '[', ']', '{', '}' => 0.38,
        'm', 'w', 'M', 'W' => 0.72,
        else => 0.56,
    };
}

fn builtinStrokes(cp: u21) []const Stroke {
    const ch: u8 = if (cp >= 32 and cp <= 126) @intCast(cp) else '?';
    return switch (ch) {
        ' ' => &.{},
        'A' => &.{ .{ .ax = 0.1, .ay = 0.05, .bx = 0.5, .by = 0.95 }, .{ .ax = 0.5, .ay = 0.95, .bx = 0.9, .by = 0.05 }, .{ .ax = 0.25, .ay = 0.42, .bx = 0.75, .by = 0.42 } },
        'B' => &.{ .{ .ax = 0.15, .ay = 0.05, .bx = 0.15, .by = 0.95 }, .{ .ax = 0.15, .ay = 0.95, .bx = 0.72, .by = 0.95 }, .{ .ax = 0.72, .ay = 0.95, .bx = 0.85, .by = 0.75 }, .{ .ax = 0.85, .ay = 0.75, .bx = 0.70, .by = 0.52 }, .{ .ax = 0.15, .ay = 0.52, .bx = 0.72, .by = 0.52 }, .{ .ax = 0.72, .ay = 0.52, .bx = 0.88, .by = 0.28 }, .{ .ax = 0.88, .ay = 0.28, .bx = 0.72, .by = 0.05 }, .{ .ax = 0.15, .ay = 0.05, .bx = 0.72, .by = 0.05 } },
        'C' => &.{ .{ .ax = 0.85, .ay = 0.82, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.15, .by = 0.70 }, .{ .ax = 0.15, .ay = 0.70, .bx = 0.15, .by = 0.30 }, .{ .ax = 0.15, .ay = 0.30, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.85, .by = 0.18 } },
        'D' => &.{ .{ .ax = 0.15, .ay = 0.05, .bx = 0.15, .by = 0.95 }, .{ .ax = 0.15, .ay = 0.95, .bx = 0.62, .by = 0.95 }, .{ .ax = 0.62, .ay = 0.95, .bx = 0.88, .by = 0.65 }, .{ .ax = 0.88, .ay = 0.65, .bx = 0.88, .by = 0.35 }, .{ .ax = 0.88, .ay = 0.35, .bx = 0.62, .by = 0.05 }, .{ .ax = 0.15, .ay = 0.05, .bx = 0.62, .by = 0.05 } },
        'E' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.95, .bx = 0.85, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.72, .by = 0.52 }, .{ .ax = 0.18, .ay = 0.05, .bx = 0.85, .by = 0.05 } },
        'F' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.95, .bx = 0.85, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.72, .by = 0.52 } },
        'G' => &.{ .{ .ax = 0.85, .ay = 0.82, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.15, .by = 0.70 }, .{ .ax = 0.15, .ay = 0.70, .bx = 0.15, .by = 0.30 }, .{ .ax = 0.15, .ay = 0.30, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.85, .by = 0.22 }, .{ .ax = 0.85, .ay = 0.22, .bx = 0.85, .by = 0.48 }, .{ .ax = 0.52, .ay = 0.48, .bx = 0.85, .by = 0.48 } },
        'H' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.82, .ay = 0.05, .bx = 0.82, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.82, .by = 0.52 } },
        'I' => &.{ .{ .ax = 0.50, .ay = 0.05, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.25, .ay = 0.95, .bx = 0.75, .by = 0.95 }, .{ .ax = 0.25, .ay = 0.05, .bx = 0.75, .by = 0.05 } },
        'J' => &.{ .{ .ax = 0.75, .ay = 0.95, .bx = 0.75, .by = 0.28 }, .{ .ax = 0.75, .ay = 0.28, .bx = 0.48, .by = 0.05 }, .{ .ax = 0.48, .ay = 0.05, .bx = 0.18, .by = 0.24 } },
        'K' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.85, .ay = 0.95, .bx = 0.22, .by = 0.48 }, .{ .ax = 0.36, .ay = 0.56, .bx = 0.86, .by = 0.05 } },
        'L' => &.{ .{ .ax = 0.20, .ay = 0.95, .bx = 0.20, .by = 0.05 }, .{ .ax = 0.20, .ay = 0.05, .bx = 0.85, .by = 0.05 } },
        'M' => &.{ .{ .ax = 0.10, .ay = 0.05, .bx = 0.14, .by = 0.95 }, .{ .ax = 0.14, .ay = 0.95, .bx = 0.50, .by = 0.38 }, .{ .ax = 0.50, .ay = 0.38, .bx = 0.86, .by = 0.95 }, .{ .ax = 0.86, .ay = 0.95, .bx = 0.90, .by = 0.05 } },
        'N' => &.{ .{ .ax = 0.16, .ay = 0.05, .bx = 0.16, .by = 0.95 }, .{ .ax = 0.16, .ay = 0.95, .bx = 0.84, .by = 0.05 }, .{ .ax = 0.84, .ay = 0.05, .bx = 0.84, .by = 0.95 } },
        'O' => &.{ .{ .ax = 0.50, .ay = 0.95, .bx = 0.16, .by = 0.72 }, .{ .ax = 0.16, .ay = 0.72, .bx = 0.16, .by = 0.28 }, .{ .ax = 0.16, .ay = 0.28, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.84, .by = 0.28 }, .{ .ax = 0.84, .ay = 0.28, .bx = 0.84, .by = 0.72 }, .{ .ax = 0.84, .ay = 0.72, .bx = 0.50, .by = 0.95 } },
        'P' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.95, .bx = 0.74, .by = 0.95 }, .{ .ax = 0.74, .ay = 0.95, .bx = 0.86, .by = 0.74 }, .{ .ax = 0.86, .ay = 0.74, .bx = 0.72, .by = 0.52 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.72, .by = 0.52 } },
        'Q' => &.{ .{ .ax = 0.50, .ay = 0.95, .bx = 0.16, .by = 0.72 }, .{ .ax = 0.16, .ay = 0.72, .bx = 0.16, .by = 0.28 }, .{ .ax = 0.16, .ay = 0.28, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.84, .by = 0.28 }, .{ .ax = 0.84, .ay = 0.28, .bx = 0.84, .by = 0.72 }, .{ .ax = 0.84, .ay = 0.72, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.55, .ay = 0.30, .bx = 0.90, .by = 0.02 } },
        'R' => &.{ .{ .ax = 0.18, .ay = 0.05, .bx = 0.18, .by = 0.95 }, .{ .ax = 0.18, .ay = 0.95, .bx = 0.74, .by = 0.95 }, .{ .ax = 0.74, .ay = 0.95, .bx = 0.86, .by = 0.74 }, .{ .ax = 0.86, .ay = 0.74, .bx = 0.72, .by = 0.52 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.72, .by = 0.52 }, .{ .ax = 0.54, .ay = 0.52, .bx = 0.86, .by = 0.05 } },
        'S' => &.{ .{ .ax = 0.82, .ay = 0.84, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.18, .by = 0.78 }, .{ .ax = 0.18, .ay = 0.78, .bx = 0.22, .by = 0.58 }, .{ .ax = 0.22, .ay = 0.58, .bx = 0.78, .by = 0.42 }, .{ .ax = 0.78, .ay = 0.42, .bx = 0.82, .by = 0.20 }, .{ .ax = 0.82, .ay = 0.20, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.16, .by = 0.18 } },
        'T' => &.{ .{ .ax = 0.10, .ay = 0.95, .bx = 0.90, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.50, .by = 0.05 } },
        'U' => &.{ .{ .ax = 0.18, .ay = 0.95, .bx = 0.18, .by = 0.28 }, .{ .ax = 0.18, .ay = 0.28, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.82, .by = 0.28 }, .{ .ax = 0.82, .ay = 0.28, .bx = 0.82, .by = 0.95 } },
        'V' => &.{ .{ .ax = 0.12, .ay = 0.95, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.88, .by = 0.95 } },
        'W' => &.{ .{ .ax = 0.08, .ay = 0.95, .bx = 0.26, .by = 0.05 }, .{ .ax = 0.26, .ay = 0.05, .bx = 0.50, .by = 0.58 }, .{ .ax = 0.50, .ay = 0.58, .bx = 0.74, .by = 0.05 }, .{ .ax = 0.74, .ay = 0.05, .bx = 0.92, .by = 0.95 } },
        'X' => &.{ .{ .ax = 0.14, .ay = 0.95, .bx = 0.86, .by = 0.05 }, .{ .ax = 0.86, .ay = 0.95, .bx = 0.14, .by = 0.05 } },
        'Y' => &.{ .{ .ax = 0.14, .ay = 0.95, .bx = 0.50, .by = 0.48 }, .{ .ax = 0.86, .ay = 0.95, .bx = 0.50, .by = 0.48 }, .{ .ax = 0.50, .ay = 0.48, .bx = 0.50, .by = 0.05 } },
        'Z' => &.{ .{ .ax = 0.14, .ay = 0.95, .bx = 0.86, .by = 0.95 }, .{ .ax = 0.86, .ay = 0.95, .bx = 0.14, .by = 0.05 }, .{ .ax = 0.14, .ay = 0.05, .bx = 0.86, .by = 0.05 } },
        '0' => &.{ .{ .ax = 0.50, .ay = 0.95, .bx = 0.18, .by = 0.72 }, .{ .ax = 0.18, .ay = 0.72, .bx = 0.18, .by = 0.28 }, .{ .ax = 0.18, .ay = 0.28, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.82, .by = 0.28 }, .{ .ax = 0.82, .ay = 0.28, .bx = 0.82, .by = 0.72 }, .{ .ax = 0.82, .ay = 0.72, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.24, .ay = 0.22, .bx = 0.76, .by = 0.78 } },
        '1' => &.{ .{ .ax = 0.30, .ay = 0.74, .bx = 0.54, .by = 0.95 }, .{ .ax = 0.54, .ay = 0.95, .bx = 0.54, .by = 0.05 }, .{ .ax = 0.26, .ay = 0.05, .bx = 0.80, .by = 0.05 } },
        '2' => &.{ .{ .ax = 0.18, .ay = 0.76, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.82, .by = 0.75 }, .{ .ax = 0.82, .ay = 0.75, .bx = 0.18, .by = 0.05 }, .{ .ax = 0.18, .ay = 0.05, .bx = 0.84, .by = 0.05 } },
        '3' => &.{ .{ .ax = 0.18, .ay = 0.86, .bx = 0.54, .by = 0.95 }, .{ .ax = 0.54, .ay = 0.95, .bx = 0.84, .by = 0.76 }, .{ .ax = 0.84, .ay = 0.76, .bx = 0.52, .by = 0.52 }, .{ .ax = 0.34, .ay = 0.52, .bx = 0.52, .by = 0.52 }, .{ .ax = 0.52, .ay = 0.52, .bx = 0.84, .by = 0.28 }, .{ .ax = 0.84, .ay = 0.28, .bx = 0.54, .by = 0.05 }, .{ .ax = 0.54, .ay = 0.05, .bx = 0.18, .by = 0.16 } },
        '4' => &.{ .{ .ax = 0.70, .ay = 0.05, .bx = 0.70, .by = 0.95 }, .{ .ax = 0.70, .ay = 0.95, .bx = 0.14, .by = 0.36 }, .{ .ax = 0.14, .ay = 0.36, .bx = 0.88, .by = 0.36 } },
        '5' => &.{ .{ .ax = 0.80, .ay = 0.95, .bx = 0.22, .by = 0.95 }, .{ .ax = 0.22, .ay = 0.95, .bx = 0.18, .by = 0.52 }, .{ .ax = 0.18, .ay = 0.52, .bx = 0.68, .by = 0.56 }, .{ .ax = 0.68, .ay = 0.56, .bx = 0.86, .by = 0.30 }, .{ .ax = 0.86, .ay = 0.30, .bx = 0.56, .by = 0.05 }, .{ .ax = 0.56, .ay = 0.05, .bx = 0.16, .by = 0.16 } },
        '6' => &.{ .{ .ax = 0.76, .ay = 0.90, .bx = 0.44, .by = 0.95 }, .{ .ax = 0.44, .ay = 0.95, .bx = 0.16, .by = 0.60 }, .{ .ax = 0.16, .ay = 0.60, .bx = 0.16, .by = 0.26 }, .{ .ax = 0.16, .ay = 0.26, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.84, .by = 0.26 }, .{ .ax = 0.84, .ay = 0.26, .bx = 0.84, .by = 0.42 }, .{ .ax = 0.84, .ay = 0.42, .bx = 0.50, .by = 0.54 }, .{ .ax = 0.50, .ay = 0.54, .bx = 0.16, .by = 0.42 } },
        '7' => &.{ .{ .ax = 0.14, .ay = 0.95, .bx = 0.86, .by = 0.95 }, .{ .ax = 0.86, .ay = 0.95, .bx = 0.38, .by = 0.05 } },
        '8' => &.{ .{ .ax = 0.50, .ay = 0.95, .bx = 0.20, .by = 0.76 }, .{ .ax = 0.20, .ay = 0.76, .bx = 0.50, .by = 0.52 }, .{ .ax = 0.50, .ay = 0.52, .bx = 0.80, .by = 0.76 }, .{ .ax = 0.80, .ay = 0.76, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.52, .bx = 0.16, .by = 0.26 }, .{ .ax = 0.16, .ay = 0.26, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.84, .by = 0.26 }, .{ .ax = 0.84, .ay = 0.26, .bx = 0.50, .by = 0.52 } },
        '9' => &.{ .{ .ax = 0.84, .ay = 0.62, .bx = 0.50, .by = 0.48 }, .{ .ax = 0.50, .ay = 0.48, .bx = 0.16, .by = 0.64 }, .{ .ax = 0.16, .ay = 0.64, .bx = 0.16, .by = 0.80 }, .{ .ax = 0.16, .ay = 0.80, .bx = 0.50, .by = 0.95 }, .{ .ax = 0.50, .ay = 0.95, .bx = 0.84, .by = 0.72 }, .{ .ax = 0.84, .ay = 0.72, .bx = 0.84, .by = 0.34 }, .{ .ax = 0.84, .ay = 0.34, .bx = 0.48, .by = 0.05 }, .{ .ax = 0.48, .ay = 0.05, .bx = 0.22, .by = 0.10 } },
        'a' => &.{ .{ .ax = 0.20, .ay = 0.58, .bx = 0.58, .by = 0.64 }, .{ .ax = 0.58, .ay = 0.64, .bx = 0.78, .by = 0.48 }, .{ .ax = 0.78, .ay = 0.48, .bx = 0.78, .by = 0.05 }, .{ .ax = 0.78, .ay = 0.34, .bx = 0.28, .by = 0.34 }, .{ .ax = 0.28, .ay = 0.34, .bx = 0.16, .by = 0.18 }, .{ .ax = 0.16, .ay = 0.18, .bx = 0.34, .by = 0.05 }, .{ .ax = 0.34, .ay = 0.05, .bx = 0.78, .by = 0.12 } },
        'b' => &.{ .{ .ax = 0.20, .ay = 0.95, .bx = 0.20, .by = 0.05 }, .{ .ax = 0.20, .ay = 0.50, .bx = 0.62, .by = 0.62 }, .{ .ax = 0.62, .ay = 0.62, .bx = 0.84, .by = 0.34 }, .{ .ax = 0.84, .ay = 0.34, .bx = 0.62, .by = 0.05 }, .{ .ax = 0.62, .ay = 0.05, .bx = 0.20, .by = 0.14 } },
        'c' => &.{ .{ .ax = 0.80, .ay = 0.54, .bx = 0.50, .by = 0.64 }, .{ .ax = 0.50, .ay = 0.64, .bx = 0.18, .by = 0.42 }, .{ .ax = 0.18, .ay = 0.42, .bx = 0.18, .by = 0.22 }, .{ .ax = 0.18, .ay = 0.22, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.80, .by = 0.14 } },
        'd' => &.{ .{ .ax = 0.80, .ay = 0.95, .bx = 0.80, .by = 0.05 }, .{ .ax = 0.80, .ay = 0.50, .bx = 0.38, .by = 0.62 }, .{ .ax = 0.38, .ay = 0.62, .bx = 0.16, .by = 0.34 }, .{ .ax = 0.16, .ay = 0.34, .bx = 0.38, .by = 0.05 }, .{ .ax = 0.38, .ay = 0.05, .bx = 0.80, .by = 0.14 } },
        'e' => &.{ .{ .ax = 0.18, .ay = 0.34, .bx = 0.82, .by = 0.34 }, .{ .ax = 0.82, .ay = 0.34, .bx = 0.72, .by = 0.58 }, .{ .ax = 0.72, .ay = 0.58, .bx = 0.46, .by = 0.64 }, .{ .ax = 0.46, .ay = 0.64, .bx = 0.18, .by = 0.44 }, .{ .ax = 0.18, .ay = 0.44, .bx = 0.18, .by = 0.20 }, .{ .ax = 0.18, .ay = 0.20, .bx = 0.52, .by = 0.05 }, .{ .ax = 0.52, .ay = 0.05, .bx = 0.80, .by = 0.14 } },
        'f' => &.{ .{ .ax = 0.72, .ay = 0.92, .bx = 0.44, .by = 0.92 }, .{ .ax = 0.44, .ay = 0.92, .bx = 0.38, .by = 0.05 }, .{ .ax = 0.18, .ay = 0.60, .bx = 0.68, .by = 0.60 } },
        'g' => &.{ .{ .ax = 0.80, .ay = 0.60, .bx = 0.80, .by = -0.02 }, .{ .ax = 0.80, .ay = -0.02, .bx = 0.46, .by = -0.14 }, .{ .ax = 0.46, .ay = -0.14, .bx = 0.20, .by = -0.04 }, .{ .ax = 0.80, .ay = 0.50, .bx = 0.40, .by = 0.62 }, .{ .ax = 0.40, .ay = 0.62, .bx = 0.18, .by = 0.36 }, .{ .ax = 0.18, .ay = 0.36, .bx = 0.40, .by = 0.10 }, .{ .ax = 0.40, .ay = 0.10, .bx = 0.80, .by = 0.20 } },
        'h' => &.{ .{ .ax = 0.20, .ay = 0.95, .bx = 0.20, .by = 0.05 }, .{ .ax = 0.20, .ay = 0.48, .bx = 0.56, .by = 0.62 }, .{ .ax = 0.56, .ay = 0.62, .bx = 0.80, .by = 0.44 }, .{ .ax = 0.80, .ay = 0.44, .bx = 0.80, .by = 0.05 } },
        'i' => &.{ .{ .ax = 0.48, .ay = 0.62, .bx = 0.48, .by = 0.05 }, .{ .ax = 0.48, .ay = 0.84, .bx = 0.48, .by = 0.92 } },
        'j' => &.{ .{ .ax = 0.58, .ay = 0.62, .bx = 0.58, .by = 0.02 }, .{ .ax = 0.58, .ay = 0.02, .bx = 0.34, .by = -0.12 }, .{ .ax = 0.58, .ay = 0.84, .bx = 0.58, .by = 0.92 } },
        'k' => &.{ .{ .ax = 0.22, .ay = 0.95, .bx = 0.22, .by = 0.05 }, .{ .ax = 0.78, .ay = 0.62, .bx = 0.24, .by = 0.30 }, .{ .ax = 0.40, .ay = 0.38, .bx = 0.80, .by = 0.05 } },
        'l' => &.{ .{ .ax = 0.46, .ay = 0.95, .bx = 0.46, .by = 0.12 }, .{ .ax = 0.46, .ay = 0.12, .bx = 0.60, .by = 0.05 } },
        'm' => &.{ .{ .ax = 0.10, .ay = 0.62, .bx = 0.10, .by = 0.05 }, .{ .ax = 0.10, .ay = 0.50, .bx = 0.36, .by = 0.62 }, .{ .ax = 0.36, .ay = 0.62, .bx = 0.50, .by = 0.46 }, .{ .ax = 0.50, .ay = 0.46, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.50, .bx = 0.74, .by = 0.62 }, .{ .ax = 0.74, .ay = 0.62, .bx = 0.90, .by = 0.46 }, .{ .ax = 0.90, .ay = 0.46, .bx = 0.90, .by = 0.05 } },
        'n' => &.{ .{ .ax = 0.20, .ay = 0.62, .bx = 0.20, .by = 0.05 }, .{ .ax = 0.20, .ay = 0.48, .bx = 0.56, .by = 0.62 }, .{ .ax = 0.56, .ay = 0.62, .bx = 0.80, .by = 0.44 }, .{ .ax = 0.80, .ay = 0.44, .bx = 0.80, .by = 0.05 } },
        'o' => &.{ .{ .ax = 0.50, .ay = 0.62, .bx = 0.18, .by = 0.44 }, .{ .ax = 0.18, .ay = 0.44, .bx = 0.18, .by = 0.22 }, .{ .ax = 0.18, .ay = 0.22, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.82, .by = 0.22 }, .{ .ax = 0.82, .ay = 0.22, .bx = 0.82, .by = 0.44 }, .{ .ax = 0.82, .ay = 0.44, .bx = 0.50, .by = 0.62 } },
        'p' => &.{ .{ .ax = 0.20, .ay = 0.62, .bx = 0.20, .by = -0.14 }, .{ .ax = 0.20, .ay = 0.50, .bx = 0.62, .by = 0.62 }, .{ .ax = 0.62, .ay = 0.62, .bx = 0.84, .by = 0.36 }, .{ .ax = 0.84, .ay = 0.36, .bx = 0.60, .by = 0.08 }, .{ .ax = 0.60, .ay = 0.08, .bx = 0.20, .by = 0.16 } },
        'q' => &.{ .{ .ax = 0.80, .ay = 0.62, .bx = 0.80, .by = -0.14 }, .{ .ax = 0.80, .ay = 0.50, .bx = 0.38, .by = 0.62 }, .{ .ax = 0.38, .ay = 0.62, .bx = 0.16, .by = 0.36 }, .{ .ax = 0.16, .ay = 0.36, .bx = 0.40, .by = 0.08 }, .{ .ax = 0.40, .ay = 0.08, .bx = 0.80, .by = 0.16 } },
        'r' => &.{ .{ .ax = 0.26, .ay = 0.62, .bx = 0.26, .by = 0.05 }, .{ .ax = 0.26, .ay = 0.46, .bx = 0.62, .by = 0.62 }, .{ .ax = 0.62, .ay = 0.62, .bx = 0.78, .by = 0.56 } },
        's' => &.{ .{ .ax = 0.78, .ay = 0.56, .bx = 0.48, .by = 0.64 }, .{ .ax = 0.48, .ay = 0.64, .bx = 0.20, .by = 0.50 }, .{ .ax = 0.20, .ay = 0.50, .bx = 0.78, .by = 0.26 }, .{ .ax = 0.78, .ay = 0.26, .bx = 0.48, .by = 0.05 }, .{ .ax = 0.48, .ay = 0.05, .bx = 0.18, .by = 0.14 } },
        't' => &.{ .{ .ax = 0.44, .ay = 0.88, .bx = 0.44, .by = 0.14 }, .{ .ax = 0.44, .ay = 0.14, .bx = 0.70, .by = 0.05 }, .{ .ax = 0.20, .ay = 0.60, .bx = 0.72, .by = 0.60 } },
        'u' => &.{ .{ .ax = 0.20, .ay = 0.62, .bx = 0.20, .by = 0.22 }, .{ .ax = 0.20, .ay = 0.22, .bx = 0.46, .by = 0.05 }, .{ .ax = 0.46, .ay = 0.05, .bx = 0.80, .by = 0.20 }, .{ .ax = 0.80, .ay = 0.62, .bx = 0.80, .by = 0.05 } },
        'v' => &.{ .{ .ax = 0.16, .ay = 0.62, .bx = 0.50, .by = 0.05 }, .{ .ax = 0.50, .ay = 0.05, .bx = 0.84, .by = 0.62 } },
        'w' => &.{ .{ .ax = 0.08, .ay = 0.62, .bx = 0.28, .by = 0.05 }, .{ .ax = 0.28, .ay = 0.05, .bx = 0.50, .by = 0.44 }, .{ .ax = 0.50, .ay = 0.44, .bx = 0.72, .by = 0.05 }, .{ .ax = 0.72, .ay = 0.05, .bx = 0.92, .by = 0.62 } },
        'x' => &.{ .{ .ax = 0.18, .ay = 0.62, .bx = 0.82, .by = 0.05 }, .{ .ax = 0.82, .ay = 0.62, .bx = 0.18, .by = 0.05 } },
        'y' => &.{ .{ .ax = 0.18, .ay = 0.62, .bx = 0.50, .by = 0.10 }, .{ .ax = 0.82, .ay = 0.62, .bx = 0.34, .by = -0.14 } },
        'z' => &.{ .{ .ax = 0.18, .ay = 0.62, .bx = 0.82, .by = 0.62 }, .{ .ax = 0.82, .ay = 0.62, .bx = 0.18, .by = 0.05 }, .{ .ax = 0.18, .ay = 0.05, .bx = 0.82, .by = 0.05 } },
        '.' => &.{.{ .ax = 0.46, .ay = 0.06, .bx = 0.46, .by = 0.12 }},
        ',' => &.{.{ .ax = 0.48, .ay = 0.14, .bx = 0.34, .by = -0.06 }},
        ':' => &.{ .{ .ax = 0.46, .ay = 0.50, .bx = 0.46, .by = 0.56 }, .{ .ax = 0.46, .ay = 0.10, .bx = 0.46, .by = 0.16 } },
        ';' => &.{ .{ .ax = 0.48, .ay = 0.50, .bx = 0.48, .by = 0.56 }, .{ .ax = 0.48, .ay = 0.14, .bx = 0.34, .by = -0.06 } },
        '!' => &.{ .{ .ax = 0.48, .ay = 0.94, .bx = 0.48, .by = 0.28 }, .{ .ax = 0.48, .ay = 0.08, .bx = 0.48, .by = 0.12 } },
        '?' => &.{ .{ .ax = 0.22, .ay = 0.78, .bx = 0.52, .by = 0.95 }, .{ .ax = 0.52, .ay = 0.95, .bx = 0.80, .by = 0.76 }, .{ .ax = 0.80, .ay = 0.76, .bx = 0.50, .by = 0.46 }, .{ .ax = 0.50, .ay = 0.46, .bx = 0.50, .by = 0.30 }, .{ .ax = 0.50, .ay = 0.08, .bx = 0.50, .by = 0.12 } },
        '-' => &.{.{ .ax = 0.20, .ay = 0.42, .bx = 0.80, .by = 0.42 }},
        '_' => &.{.{ .ax = 0.08, .ay = 0.02, .bx = 0.92, .by = 0.02 }},
        '+' => &.{ .{ .ax = 0.50, .ay = 0.70, .bx = 0.50, .by = 0.14 }, .{ .ax = 0.20, .ay = 0.42, .bx = 0.80, .by = 0.42 } },
        '=' => &.{ .{ .ax = 0.18, .ay = 0.56, .bx = 0.82, .by = 0.56 }, .{ .ax = 0.18, .ay = 0.30, .bx = 0.82, .by = 0.30 } },
        '/' => &.{.{ .ax = 0.22, .ay = 0.04, .bx = 0.78, .by = 0.94 }},
        '\\' => &.{.{ .ax = 0.22, .ay = 0.94, .bx = 0.78, .by = 0.04 }},
        '|' => &.{.{ .ax = 0.48, .ay = 0.96, .bx = 0.48, .by = 0.00 }},
        '(' => &.{ .{ .ax = 0.64, .ay = 0.95, .bx = 0.36, .by = 0.62 }, .{ .ax = 0.36, .ay = 0.62, .bx = 0.36, .by = 0.34 }, .{ .ax = 0.36, .ay = 0.34, .bx = 0.64, .by = 0.02 } },
        ')' => &.{ .{ .ax = 0.36, .ay = 0.95, .bx = 0.64, .by = 0.62 }, .{ .ax = 0.64, .ay = 0.62, .bx = 0.64, .by = 0.34 }, .{ .ax = 0.64, .ay = 0.34, .bx = 0.36, .by = 0.02 } },
        '[' => &.{ .{ .ax = 0.68, .ay = 0.95, .bx = 0.38, .by = 0.95 }, .{ .ax = 0.38, .ay = 0.95, .bx = 0.38, .by = 0.02 }, .{ .ax = 0.38, .ay = 0.02, .bx = 0.68, .by = 0.02 } },
        ']' => &.{ .{ .ax = 0.32, .ay = 0.95, .bx = 0.62, .by = 0.95 }, .{ .ax = 0.62, .ay = 0.95, .bx = 0.62, .by = 0.02 }, .{ .ax = 0.62, .ay = 0.02, .bx = 0.32, .by = 0.02 } },
        '{' => &.{ .{ .ax = 0.66, .ay = 0.95, .bx = 0.44, .by = 0.80 }, .{ .ax = 0.44, .ay = 0.80, .bx = 0.44, .by = 0.56 }, .{ .ax = 0.44, .ay = 0.56, .bx = 0.28, .by = 0.48 }, .{ .ax = 0.28, .ay = 0.48, .bx = 0.44, .by = 0.40 }, .{ .ax = 0.44, .ay = 0.40, .bx = 0.44, .by = 0.16 }, .{ .ax = 0.44, .ay = 0.16, .bx = 0.66, .by = 0.02 } },
        '}' => &.{ .{ .ax = 0.34, .ay = 0.95, .bx = 0.56, .by = 0.80 }, .{ .ax = 0.56, .ay = 0.80, .bx = 0.56, .by = 0.56 }, .{ .ax = 0.56, .ay = 0.56, .bx = 0.72, .by = 0.48 }, .{ .ax = 0.72, .ay = 0.48, .bx = 0.56, .by = 0.40 }, .{ .ax = 0.56, .ay = 0.40, .bx = 0.56, .by = 0.16 }, .{ .ax = 0.56, .ay = 0.16, .bx = 0.34, .by = 0.02 } },
        '<' => &.{ .{ .ax = 0.78, .ay = 0.74, .bx = 0.22, .by = 0.42 }, .{ .ax = 0.22, .ay = 0.42, .bx = 0.78, .by = 0.10 } },
        '>' => &.{ .{ .ax = 0.22, .ay = 0.74, .bx = 0.78, .by = 0.42 }, .{ .ax = 0.78, .ay = 0.42, .bx = 0.22, .by = 0.10 } },
        '*' => &.{ .{ .ax = 0.50, .ay = 0.78, .bx = 0.50, .by = 0.22 }, .{ .ax = 0.22, .ay = 0.64, .bx = 0.78, .by = 0.36 }, .{ .ax = 0.78, .ay = 0.64, .bx = 0.22, .by = 0.36 } },
        '#' => &.{ .{ .ax = 0.36, .ay = 0.90, .bx = 0.26, .by = 0.06 }, .{ .ax = 0.74, .ay = 0.90, .bx = 0.64, .by = 0.06 }, .{ .ax = 0.12, .ay = 0.62, .bx = 0.88, .by = 0.62 }, .{ .ax = 0.12, .ay = 0.34, .bx = 0.88, .by = 0.34 } },
        '%' => &.{ .{ .ax = 0.20, .ay = 0.08, .bx = 0.80, .by = 0.90 }, .{ .ax = 0.26, .ay = 0.80, .bx = 0.26, .by = 0.84 }, .{ .ax = 0.74, .ay = 0.16, .bx = 0.74, .by = 0.20 } },
        '@' => &.{ .{ .ax = 0.80, .ay = 0.24, .bx = 0.50, .by = 0.06 }, .{ .ax = 0.50, .ay = 0.06, .bx = 0.16, .by = 0.32 }, .{ .ax = 0.16, .ay = 0.32, .bx = 0.16, .by = 0.68 }, .{ .ax = 0.16, .ay = 0.68, .bx = 0.50, .by = 0.94 }, .{ .ax = 0.50, .ay = 0.94, .bx = 0.84, .by = 0.68 }, .{ .ax = 0.84, .ay = 0.68, .bx = 0.78, .by = 0.28 }, .{ .ax = 0.66, .ay = 0.60, .bx = 0.38, .by = 0.56 }, .{ .ax = 0.38, .ay = 0.56, .bx = 0.42, .by = 0.30 }, .{ .ax = 0.42, .ay = 0.30, .bx = 0.76, .by = 0.36 } },
        '&' => &.{ .{ .ax = 0.84, .ay = 0.08, .bx = 0.28, .by = 0.66 }, .{ .ax = 0.28, .ay = 0.66, .bx = 0.50, .by = 0.94 }, .{ .ax = 0.50, .ay = 0.94, .bx = 0.70, .by = 0.72 }, .{ .ax = 0.70, .ay = 0.72, .bx = 0.18, .by = 0.28 }, .{ .ax = 0.18, .ay = 0.28, .bx = 0.46, .by = 0.06 }, .{ .ax = 0.46, .ay = 0.06, .bx = 0.84, .by = 0.36 } },
        '$' => &.{ .{ .ax = 0.50, .ay = 0.98, .bx = 0.50, .by = 0.02 }, .{ .ax = 0.78, .ay = 0.80, .bx = 0.24, .by = 0.72 }, .{ .ax = 0.24, .ay = 0.72, .bx = 0.76, .by = 0.30 }, .{ .ax = 0.76, .ay = 0.30, .bx = 0.20, .by = 0.18 } },
        '\'' => &.{.{ .ax = 0.48, .ay = 0.94, .bx = 0.48, .by = 0.68 }},
        '"' => &.{ .{ .ax = 0.34, .ay = 0.94, .bx = 0.34, .by = 0.68 }, .{ .ax = 0.66, .ay = 0.94, .bx = 0.66, .by = 0.68 } },
        '`' => &.{.{ .ax = 0.38, .ay = 0.94, .bx = 0.56, .by = 0.76 }},
        '^' => &.{ .{ .ax = 0.24, .ay = 0.68, .bx = 0.50, .by = 0.94 }, .{ .ax = 0.50, .ay = 0.94, .bx = 0.76, .by = 0.68 } },
        '~' => &.{ .{ .ax = 0.16, .ay = 0.54, .bx = 0.36, .by = 0.64 }, .{ .ax = 0.36, .ay = 0.64, .bx = 0.64, .by = 0.44 }, .{ .ax = 0.64, .ay = 0.44, .bx = 0.84, .by = 0.54 } },
        else => &.{ .{ .ax = 0.2, .ay = 0.05, .bx = 0.8, .by = 0.05 }, .{ .ax = 0.8, .ay = 0.05, .bx = 0.8, .by = 0.95 }, .{ .ax = 0.8, .ay = 0.95, .bx = 0.2, .by = 0.95 }, .{ .ax = 0.2, .ay = 0.95, .bx = 0.2, .by = 0.05 } },
    };
}

// ---------------------------------------------------------------------------
// Unified Dual-Mode `FontSystem` (Dynamic HiDPI TTF/Fallback + MSDF Bridge)
// ---------------------------------------------------------------------------

pub const FontSlotIdx = u8;

pub const FontSystem = struct {
    pub const max_fonts: usize = 4;

    gpa: Allocator,
    atlas: DynamicFontAtlas,
    ttf_fonts: [max_fonts]?TrueTypeFont = @splat(null),
    owned_ttf_bytes: [max_fonts]?[]u8 = @splat(null),
    msdf_font: ?*render2d.MsdfFont = null,

    pub fn init(gpa: Allocator, device: *rhi.Device, atlas_w: u32, atlas_h: u32) !FontSystem {
        const atlas = try DynamicFontAtlas.init(gpa, device, atlas_w, atlas_h);
        return .{
            .gpa = gpa,
            .atlas = atlas,
        };
    }

    pub fn deinit(self: *FontSystem, device: *rhi.Device) void {
        self.atlas.deinit(device);
        for (&self.owned_ttf_bytes) |*b| {
            if (b.*) |bytes| {
                self.gpa.free(bytes);
                b.* = null;
            }
        }
    }

    pub fn loadTrueType(self: *FontSystem, slot: FontSlotIdx, ttf_bytes: []const u8) !void {
        if (slot >= max_fonts) return error.InvalidFontSlot;
        _ = try TrueTypeFont.parse(ttf_bytes);
        const duped = try self.gpa.dupe(u8, ttf_bytes);
        errdefer self.gpa.free(duped);
        const parsed = try TrueTypeFont.parse(duped);
        if (self.owned_ttf_bytes[slot]) |old| self.gpa.free(old);
        self.owned_ttf_bytes[slot] = duped;
        self.ttf_fonts[slot] = parsed;
        // Evict cached glyphs from the replaced font slot and bump eviction_count
        self.atlas.clear();
    }

    pub fn loadOpenType(self: *FontSystem, slot: FontSlotIdx, otf_bytes: []const u8) !void {
        return self.loadTrueType(slot, otf_bytes);
    }

    pub fn setMsdfFont(self: *FontSystem, font: ?*render2d.MsdfFont) void {
        self.msdf_font = font;
    }

    pub fn beginFrame(self: *FontSystem, frame_index: u64) void {
        self.atlas.beginFrame(frame_index);
    }

    pub fn uploadIfDirty(self: *FontSystem, copy_pass: *rhi.CopyPass) !void {
        try self.atlas.uploadIfDirty(copy_pass);
        if (self.msdf_font) |mf| {
            try mf.uploadIfDirty(copy_pass);
        }
    }

    pub fn ascenderNormalized(self: *const FontSystem, slot: FontSlotIdx) f32 {
        if (slot < max_fonts) {
            if (self.ttf_fonts[slot]) |*tf| return tf.ascenderNormalized();
        }
        return 0.82;
    }

    pub fn lineHeightNormalized(self: *const FontSystem, slot: FontSlotIdx) f32 {
        if (slot < max_fonts) {
            if (self.ttf_fonts[slot]) |*tf| return tf.lineHeightNormalized();
        }
        return 1.25;
    }

    pub fn getKerningPx(self: *const FontSystem, slot: FontSlotIdx, left: u21, right: u21, px_size: f32) f32 {
        if (slot < max_fonts) {
            if (self.ttf_fonts[slot]) |*tf| {
                const lg = tf.lookupGlyph(left);
                const rg = tf.lookupGlyph(right);
                return @as(f32, @floatFromInt(tf.kerning(lg, rg))) * tf.scaleForPixelHeight(px_size);
            }
        }
        return 0.0;
    }

    pub fn getGlyph(self: *FontSystem, slot: FontSlotIdx, cp: u21, px_size: f32) CachedGlyph {
        const clamped_px = std.math.clamp(px_size, 6.0, 128.0);
        const q: u16 = @intFromFloat(@round(clamped_px * 2.0));
        const eff_px = @as(f32, @floatFromInt(q)) * 0.5;
        const key: GlyphCacheKey = .{
            .font_id = slot,
            .is_icon = 0,
            .codepoint = cp,
            .px_size_q = q,
        };
        if (self.atlas.cache.getPtr(key)) |cached| {
            cached.last_used_frame = self.atlas.current_frame;
            return cached.*;
        }

        const is_mono = (slot == 1);
        var bmp: TrueTypeFont.RasterBitmap = blk: {
            if (slot < max_fonts) {
                if (self.ttf_fonts[slot]) |*tf| {
                    const gid = tf.lookupGlyph(cp);
                    if (gid != 0) {
                        if (tf.rasterizeGlyph(self.gpa, cp, eff_px)) |rb| {
                            break :blk rb;
                        } else |_| {}
                    }
                }
            }
            break :blk rasterizeBuiltinGlyph(self.gpa, cp, eff_px, is_mono) catch {
                return .{ .advance_px = (if (is_mono) @as(f32, 0.60) else builtinAdvance(cp)) * eff_px };
            };
        };
        defer if (bmp.pixels.len > 0) bmp.deinit(self.gpa);

        var entry: CachedGlyph = .{
            .offset_x = bmp.offset_x,
            .offset_y = bmp.offset_y,
            .width = @floatFromInt(bmp.width),
            .height = @floatFromInt(bmp.height),
            .advance_px = bmp.advance_px,
            .last_used_frame = self.atlas.current_frame,
        };
        if (bmp.width > 0 and bmp.height > 0) {
            if (self.atlas.allocateRect(bmp.width, bmp.height)) |pos| {
                self.atlas.blitBitmap(pos.x, pos.y, bmp.width, bmp.height, bmp.pixels);
                entry.uv_rect = self.atlas.uvForRect(pos.x, pos.y, bmp.width, bmp.height);
            } else {
                // Oversized glyph: never emit a non-zero quad with zero UV.
                entry.width = 0.0;
                entry.height = 0.0;
            }
        }
        self.atlas.cache.put(self.gpa, key, entry) catch {};
        return entry;
    }

    pub fn getIcon(self: *FontSystem, icon: IconId, px_size: f32) CachedGlyph {
        if (icon == .none) return .{};
        const clamped_px = std.math.clamp(px_size, 6.0, 128.0);
        const q: u16 = @intFromFloat(@round(clamped_px * 2.0));
        const eff_px = @as(f32, @floatFromInt(q)) * 0.5;
        const key: GlyphCacheKey = .{
            .font_id = 0,
            .is_icon = 1,
            .codepoint = @intFromEnum(icon),
            .px_size_q = q,
        };
        if (self.atlas.cache.getPtr(key)) |cached| {
            cached.last_used_frame = self.atlas.current_frame;
            return cached.*;
        }

        var bmp = rasterizeIcon(self.gpa, icon, eff_px) catch return .{ .advance_px = eff_px };
        defer if (bmp.pixels.len > 0) bmp.deinit(self.gpa);

        var entry: CachedGlyph = .{
            .offset_x = bmp.offset_x,
            .offset_y = bmp.offset_y,
            .width = @floatFromInt(bmp.width),
            .height = @floatFromInt(bmp.height),
            .advance_px = bmp.advance_px,
            .last_used_frame = self.atlas.current_frame,
        };
        if (bmp.width > 0 and bmp.height > 0) {
            if (self.atlas.allocateRect(bmp.width, bmp.height)) |pos| {
                self.atlas.blitBitmap(pos.x, pos.y, bmp.width, bmp.height, bmp.pixels);
                entry.uv_rect = self.atlas.uvForRect(pos.x, pos.y, bmp.width, bmp.height);
            } else {
                entry.width = 0.0;
                entry.height = 0.0;
            }
        }
        self.atlas.cache.put(self.gpa, key, entry) catch {};
        return entry;
    }

    pub fn glyphAdvanceLogical(self: *const FontSystem, slot: FontSlotIdx, cp: u21, font_size: f32) f32 {
        if (slot < max_fonts) {
            if (self.ttf_fonts[slot]) |*tf| {
                const gid = tf.lookupGlyph(cp);
                if (gid != 0) {
                    return @as(f32, @floatFromInt(tf.glyphAdvance(gid))) * tf.scaleForPixelHeight(font_size);
                }
            }
        }
        return (if (slot == 1) @as(f32, 0.60) else builtinAdvance(cp)) * font_size;
    }

    pub fn measureSingleLine(self: *const FontSystem, text: []const u8, slot: FontSlotIdx, font_size: f32, use_msdf: bool) f32 {
        if (use_msdf) {
            if (self.msdf_font) |mf| {
                var w: f32 = 0.0;
                var prev_cp: ?u21 = null;
                var idx: usize = 0;
                while (idx < text.len) {
                    const dec = decodeUtf8(text, idx);
                    idx = dec.next;
                    if (dec.cp == '\r') continue;
                    if (dec.cp == '\t') {
                        const sp = if (mf.getGlyph(' ')) |g| g.advance * font_size else font_size * 0.5;
                        w += sp * 4.0;
                        prev_cp = null;
                        continue;
                    }
                    if (prev_cp) |p| w += mf.getKerning(p, dec.cp) * font_size;
                    if (mf.getGlyph(dec.cp)) |g| w += g.advance * font_size;
                    prev_cp = dec.cp;
                }
                return w;
            }
        }
        var w: f32 = 0.0;
        var prev_cp: ?u21 = null;
        var idx: usize = 0;
        while (idx < text.len) {
            const dec = decodeUtf8(text, idx);
            idx = dec.next;
            if (dec.cp == '\r') continue;
            if (dec.cp == '\t') {
                w += self.glyphAdvanceLogical(slot, ' ', font_size) * 4.0;
                prev_cp = null;
                continue;
            }
            if (prev_cp) |p| w += self.getKerningPx(slot, p, dec.cp, font_size);
            w += self.glyphAdvanceLogical(slot, dec.cp, font_size);
            prev_cp = dec.cp;
        }
        return w;
    }

    pub const WrappedLine = struct {
        start: u32,
        end: u32,
        width: f32,
    };

    pub fn wrapText(
        self: *const FontSystem,
        arena: Allocator,
        text: []const u8,
        slot: FontSlotIdx,
        font_size: f32,
        max_width: f32,
        use_msdf: bool,
        out: *std.ArrayList(WrappedLine),
    ) !u32 {
        const start_idx: u32 = @intCast(out.items.len);
        if (text.len == 0) {
            try out.append(arena, .{ .start = 0, .end = 0, .width = 0.0 });
            return 1;
        }

        const effective_max = if (max_width > 0.0) max_width else std.math.inf(f32);
        var line_start: usize = 0;
        var cur_w: f32 = 0.0;
        var last_space_end: ?usize = null;
        var last_space_next: usize = 0;
        var last_space_w: f32 = 0.0;
        var prev_cp: ?u21 = null;

        var idx: usize = 0;
        while (idx < text.len) {
            const dec = decodeUtf8(text, idx);
            if (dec.cp == '\n') {
                try out.append(arena, .{
                    .start = @intCast(line_start),
                    .end = @intCast(idx),
                    .width = cur_w,
                });
                line_start = dec.next;
                cur_w = 0.0;
                last_space_end = null;
                prev_cp = null;
                idx = dec.next;
                continue;
            }
            if (dec.cp == '\r') {
                idx = dec.next;
                continue;
            }

            const adv: f32 = if (use_msdf and self.msdf_font != null) blk: {
                if (dec.cp == '\t') {
                    const sp_adv = if (self.msdf_font.?.getGlyph(' ')) |sp| sp.advance else 0.5;
                    break :blk sp_adv * font_size * 4.0;
                }
                const g = self.msdf_font.?.getGlyph(dec.cp) orelse break :blk font_size * 0.5;
                break :blk g.advance * font_size;
            } else blk: {
                if (dec.cp == '\t') break :blk self.glyphAdvanceLogical(slot, ' ', font_size) * 4.0;
                const k = if (prev_cp) |p| self.getKerningPx(slot, p, dec.cp, font_size) else 0.0;
                break :blk k + self.glyphAdvanceLogical(slot, dec.cp, font_size);
            };

            if (cur_w + adv > effective_max and idx > line_start) {
                if (last_space_end) |sp_end| {
                    try out.append(arena, .{
                        .start = @intCast(line_start),
                        .end = @intCast(sp_end),
                        .width = last_space_w,
                    });
                    line_start = last_space_next;
                    idx = last_space_next;
                    cur_w = 0.0;
                    last_space_end = null;
                    prev_cp = null;
                    continue;
                } else {
                    try out.append(arena, .{
                        .start = @intCast(line_start),
                        .end = @intCast(idx),
                        .width = cur_w,
                    });
                    line_start = idx;
                    cur_w = adv;
                    prev_cp = dec.cp;
                    idx = dec.next;
                    continue;
                }
            }

            if (dec.cp == ' ') {
                last_space_end = idx;
                last_space_next = dec.next;
                last_space_w = cur_w;
            }
            cur_w += adv;
            prev_cp = dec.cp;
            idx = dec.next;
        }

        try out.append(arena, .{
            .start = @intCast(line_start),
            .end = @intCast(text.len),
            .width = cur_w,
        });
        return @intCast(out.items.len - start_idx);
    }
};

pub const DecodedUtf8 = struct {
    cp: u21,
    next: usize,
};

pub fn decodeUtf8(bytes: []const u8, idx: usize) DecodedUtf8 {
    if (idx >= bytes.len) return .{ .cp = '?', .next = bytes.len };
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[idx]) catch {
        return .{ .cp = '?', .next = idx + 1 };
    };
    if (seq_len > bytes.len - idx) {
        return .{ .cp = '?', .next = idx + 1 };
    }
    const cp = std.unicode.utf8Decode(bytes[idx .. idx + seq_len]) catch {
        return .{ .cp = '?', .next = idx + 1 };
    };
    return .{ .cp = cp, .next = idx + seq_len };
}

// ---------------------------------------------------------------------------
// Unit Tests (including synthetic in-memory TrueType sfnt verification)
// ---------------------------------------------------------------------------

fn buildSyntheticTestTtf(gpa: Allocator) ![]u8 {
    // Minimal valid sfnt TrueType font containing a single square glyph for 'A' (0x41).
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const writeU16 = struct {
        fn w(b: *std.ArrayList(u8), a: Allocator, v: u16) !void {
            var tmp: [2]u8 = undefined;
            std.mem.writeInt(u16, &tmp, v, .big);
            try b.appendSlice(a, &tmp);
        }
    }.w;
    const writeI16 = struct {
        fn w(b: *std.ArrayList(u8), a: Allocator, v: i16) !void {
            var tmp: [2]u8 = undefined;
            std.mem.writeInt(i16, &tmp, v, .big);
            try b.appendSlice(a, &tmp);
        }
    }.w;
    const writeU32 = struct {
        fn w(b: *std.ArrayList(u8), a: Allocator, v: u32) !void {
            var tmp: [4]u8 = undefined;
            std.mem.writeInt(u32, &tmp, v, .big);
            try b.appendSlice(a, &tmp);
        }
    }.w;

    var head: [54]u8 = @splat(0);
    std.mem.writeInt(u16, head[18..20], 1000, .big); // unitsPerEm = 1000
    std.mem.writeInt(i16, head[50..52], 0, .big); // indexToLocFormat = short

    var hhea: [36]u8 = @splat(0);
    std.mem.writeInt(i16, hhea[4..6], 800, .big); // ascender
    std.mem.writeInt(i16, hhea[6..8], -200, .big); // descender
    std.mem.writeInt(u16, hhea[34..36], 2, .big); // numberOfHMetrics

    var maxp: [6]u8 = @splat(0);
    std.mem.writeInt(u16, maxp[4..6], 2, .big); // numGlyphs = 2 (.notdef, 'A')

    var hmtx: [8]u8 = @splat(0);
    std.mem.writeInt(u16, hmtx[0..2], 500, .big); // .notdef advance
    std.mem.writeInt(u16, hmtx[4..6], 650, .big); // 'A' advance

    // cmap format 4 mapping 0x41 -> gid 1 (delta = -0x40)
    var cmap: std.ArrayList(u8) = .empty;
    defer cmap.deinit(gpa);
    try writeU16(&cmap, gpa, 0); // version
    try writeU16(&cmap, gpa, 1); // numTables
    try writeU16(&cmap, gpa, 3); // platformID = Windows
    try writeU16(&cmap, gpa, 1); // encodingID = Unicode BMP
    try writeU32(&cmap, gpa, 12); // offset
    try writeU16(&cmap, gpa, 4); // format = 4
    try writeU16(&cmap, gpa, 32); // length
    try writeU16(&cmap, gpa, 0); // language
    try writeU16(&cmap, gpa, 4); // segCountX2 (2 segments)
    try writeU16(&cmap, gpa, 4); // searchRange
    try writeU16(&cmap, gpa, 1); // entrySelector
    try writeU16(&cmap, gpa, 0); // rangeShift
    try writeU16(&cmap, gpa, 0x41); // endCode[0]
    try writeU16(&cmap, gpa, 0xFFFF); // endCode[1]
    try writeU16(&cmap, gpa, 0); // reservedPad
    try writeU16(&cmap, gpa, 0x41); // startCode[0]
    try writeU16(&cmap, gpa, 0xFFFF); // startCode[1]
    try writeI16(&cmap, gpa, -64); // idDelta[0] (65 - 64 = 1)
    try writeI16(&cmap, gpa, 1); // idDelta[1]
    try writeU16(&cmap, gpa, 0); // idRangeOffset[0]
    try writeU16(&cmap, gpa, 0); // idRangeOffset[1]

    // glyf: gid 0 empty, gid 1 simple square (100,0)-(500,0)-(500,700)-(100,700)
    var glyf: std.ArrayList(u8) = .empty;
    defer glyf.deinit(gpa);
    try writeI16(&glyf, gpa, 1); // numContours
    try writeI16(&glyf, gpa, 100); // xMin
    try writeI16(&glyf, gpa, 0); // yMin
    try writeI16(&glyf, gpa, 500); // xMax
    try writeI16(&glyf, gpa, 700); // yMax
    try writeU16(&glyf, gpa, 3); // endPtsOfContours[0]
    try writeU16(&glyf, gpa, 0); // instructionLength
    // 4 on-curve flags (0x01)
    try glyf.appendSlice(gpa, &.{ 0x01, 0x01, 0x01, 0x01 });
    // x deltas (i16): +100, +400, 0, -400
    try writeI16(&glyf, gpa, 100);
    try writeI16(&glyf, gpa, 400);
    try writeI16(&glyf, gpa, 0);
    try writeI16(&glyf, gpa, -400);
    // y deltas (i16): 0, 0, +700, 0
    try writeI16(&glyf, gpa, 0);
    try writeI16(&glyf, gpa, 0);
    try writeI16(&glyf, gpa, 700);
    try writeI16(&glyf, gpa, 0);
    if (glyf.items.len % 2 != 0) try glyf.append(gpa, 0);

    var loca: [6]u8 = @splat(0);
    std.mem.writeInt(u16, loca[0..2], 0, .big);
    std.mem.writeInt(u16, loca[2..4], 0, .big);
    std.mem.writeInt(u16, loca[4..6], @intCast(glyf.items.len / 2), .big);

    const tables = [_]struct { tag: *const [4]u8, bytes: []const u8 }{
        .{ .tag = "cmap", .bytes = cmap.items },
        .{ .tag = "glyf", .bytes = glyf.items },
        .{ .tag = "head", .bytes = &head },
        .{ .tag = "hhea", .bytes = &hhea },
        .{ .tag = "hmtx", .bytes = &hmtx },
        .{ .tag = "loca", .bytes = &loca },
        .{ .tag = "maxp", .bytes = &maxp },
    };

    try writeU32(&buf, gpa, 0x00010000);
    try writeU16(&buf, gpa, tables.len);
    try writeU16(&buf, gpa, 0);
    try writeU16(&buf, gpa, 0);
    try writeU16(&buf, gpa, 0);

    var cur_off: u32 = 12 + tables.len * 16;
    for (tables) |t| {
        try buf.appendSlice(gpa, t.tag);
        try writeU32(&buf, gpa, 0); // checksum
        try writeU32(&buf, gpa, cur_off);
        try writeU32(&buf, gpa, @intCast(t.bytes.len));
        cur_off += @intCast((t.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |t| {
        try buf.appendSlice(gpa, t.bytes);
        while (buf.items.len % 4 != 0) try buf.append(gpa, 0);
    }

    return buf.toOwnedSlice(gpa);
}

test "TrueTypeFont parses synthetic sfnt and rasterizes non-zero anti-aliased glyph coverage" {
    const gpa = std.testing.allocator;
    const ttf_bytes = try buildSyntheticTestTtf(gpa);
    defer gpa.free(ttf_bytes);

    const ttf = try TrueTypeFont.parse(ttf_bytes);
    try std.testing.expectEqual(@as(u16, 1000), ttf.units_per_em);
    const gid_a = ttf.lookupGlyph('A');
    try std.testing.expectEqual(@as(u16, 1), gid_a);
    try std.testing.expectEqual(@as(u16, 650), ttf.glyphAdvance(gid_a));

    var bmp = try ttf.rasterizeGlyph(gpa, 'A', 20.0);
    defer bmp.deinit(gpa);
    try std.testing.expect(bmp.width >= 6);
    try std.testing.expect(bmp.height >= 10);
    var lit_pixels: usize = 0;
    for (bmp.pixels) |p| {
        if (p > 128) lit_pixels += 1;
    }
    try std.testing.expect(lit_pixels > 40);
}

test "DynamicFontAtlas packs, tracks dirty rows, evicts on overflow, and bridges MsdfFont" {
    const gpa = std.testing.allocator;
    var win = try @import("gamique_platform").MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var fonts = try FontSystem.init(gpa, &dev, 64, 64);
    defer fonts.deinit(&dev);

    fonts.beginFrame(1);
    const g = fonts.getGlyph(0, 'A', 16.0);
    try std.testing.expect(g.width > 0 and g.height > 0);
    const ic = fonts.getIcon(.check, 16.0);
    try std.testing.expect(ic.width > 0 and ic.height > 0);
    try std.testing.expect(fonts.atlas.isDirty());

    // Force atlas shelf overflow eviction
    for (0..40) |i| {
        _ = fonts.getGlyph(0, @intCast(33 + (i % 60)), 22.0);
    }
    try std.testing.expect(fonts.atlas.eviction_count >= 1);

    // MsdfFont bridge
    var msdf = try render2d.MsdfFont.initBuiltinAscii(gpa, &dev);
    defer msdf.deinit(&dev);
    fonts.setMsdfFont(&msdf);
    const w_msdf = fonts.measureSingleLine("Gamique", 0, 24.0, true);
    try std.testing.expect(w_msdf > 20.0);

    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try fonts.uploadIfDirty(&cp);
    cp.end();
    try dev.submit(&cmd);
    try std.testing.expect(!fonts.atlas.isDirty());
}

test "TrueTypeFont parses OpenType CFF (OTTO) and rasterizes Type 2 charstring glyph" {
    const gpa = std.testing.allocator;
    var cff: std.ArrayList(u8) = .empty;
    defer cff.deinit(gpa);

    const writeIndex = struct {
        fn push(list: *std.ArrayList(u8), alloc: Allocator, items: []const []const u8) !void {
            const cnt: u16 = @intCast(items.len);
            try list.appendSlice(alloc, &.{ @intCast(cnt >> 8), @intCast(cnt & 0xFF) });
            if (cnt == 0) return;
            try list.append(alloc, 1);
            var off: u8 = 1;
            try list.append(alloc, off);
            for (items) |it| {
                off += @intCast(it.len);
                try list.append(alloc, off);
            }
            for (items) |it| try list.appendSlice(alloc, it);
        }
    }.push;

    const cs0 = [_]u8{14};
    const cs1 = [_]u8{
        239, 139, 21, // rmoveto(100, 0)
        248, 36,  249, 80, 252, 36, 6, // hlineto(400, 700, -400)
        14, // endchar
    };

    try cff.appendSlice(gpa, &.{ 1, 0, 4, 1 });
    try writeIndex(&cff, gpa, &.{"Test"});
    const top_dict_exact = [_]u8{ 20 + 139, 17 };
    try writeIndex(&cff, gpa, &.{&top_dict_exact});
    try std.testing.expectEqual(@as(usize, 20), cff.items.len);
    try writeIndex(&cff, gpa, &.{ &cs0, &cs1 });

    var head: [54]u8 = @splat(0);
    std.mem.writeInt(u16, head[18..20], 1000, .big);
    var hhea: [36]u8 = @splat(0);
    std.mem.writeInt(i16, hhea[4..6], 800, .big);
    std.mem.writeInt(i16, hhea[6..8], -200, .big);
    std.mem.writeInt(u16, hhea[34..36], 2, .big);
    var maxp: [6]u8 = @splat(0);
    std.mem.writeInt(u16, maxp[4..6], 2, .big);
    var hmtx: [8]u8 = @splat(0);
    std.mem.writeInt(u16, hmtx[0..2], 500, .big);
    std.mem.writeInt(u16, hmtx[4..6], 650, .big);

    var cmap: [44]u8 = @splat(0);
    std.mem.writeInt(u16, cmap[2..4], 1, .big);
    std.mem.writeInt(u16, cmap[4..6], 3, .big);
    std.mem.writeInt(u16, cmap[6..8], 1, .big);
    std.mem.writeInt(u32, cmap[8..12], 12, .big);
    const s = cmap[12..];
    std.mem.writeInt(u16, s[0..2], 4, .big);
    std.mem.writeInt(u16, s[2..4], 32, .big);
    std.mem.writeInt(u16, s[6..8], 4, .big);
    std.mem.writeInt(u16, s[14..16], 'A', .big);
    std.mem.writeInt(u16, s[16..18], 0xFFFF, .big);
    std.mem.writeInt(u16, s[20..22], 'A', .big);
    std.mem.writeInt(u16, s[22..24], 0xFFFF, .big);
    std.mem.writeInt(i16, s[24..26], 1 - @as(i16, 'A'), .big);
    std.mem.writeInt(i16, s[26..28], 1, .big);

    const tables = [_]struct { tag: *const [4]u8, data: []const u8 }{
        .{ .tag = "CFF ", .data = cff.items },
        .{ .tag = "cmap", .data = &cmap },
        .{ .tag = "head", .data = &head },
        .{ .tag = "hhea", .data = &hhea },
        .{ .tag = "hmtx", .data = &hmtx },
        .{ .tag = "maxp", .data = &maxp },
    };

    var otf: std.ArrayList(u8) = .empty;
    defer otf.deinit(gpa);
    try otf.appendSlice(gpa, "OTTO");
    try otf.appendSlice(gpa, &.{ 0, tables.len, 0, 0, 0, 0, 0, 0 });
    var cur_off: u32 = @intCast(12 + tables.len * 16);
    for (tables) |t| {
        try otf.appendSlice(gpa, t.tag);
        try otf.appendSlice(gpa, &.{ 0, 0, 0, 0 });
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, cur_off, .big);
        try otf.appendSlice(gpa, &b);
        std.mem.writeInt(u32, &b, @intCast(t.data.len), .big);
        try otf.appendSlice(gpa, &b);
        cur_off += @intCast(t.data.len);
    }
    for (tables) |t| try otf.appendSlice(gpa, t.data);

    const parsed = try TrueTypeFont.parse(otf.items);
    try std.testing.expect(parsed.is_cff);
    try std.testing.expectEqual(@as(u16, 1), parsed.lookupGlyph('A'));
    var bmp = try parsed.rasterizeGlyph(gpa, 'A', 20.0);
    defer bmp.deinit(gpa);
    var lit: usize = 0;
    for (bmp.pixels) |p| {
        if (p > 128) lit += 1;
    }
    try std.testing.expect(lit > 30);
}

test "TrueTypeFont rejects CFF operand stack overflow and truncated TrueType glyf streams safely" {
    const gpa = std.testing.allocator;

    const writeIndex = struct {
        fn push(list: *std.ArrayList(u8), alloc: Allocator, items: []const []const u8) !void {
            const cnt: u16 = @intCast(items.len);
            try list.appendSlice(alloc, &.{ @intCast(cnt >> 8), @intCast(cnt & 0xFF) });
            if (cnt == 0) return;
            try list.append(alloc, 1);
            var off: u8 = 1;
            try list.append(alloc, off);
            for (items) |it| {
                off += @intCast(it.len);
                try list.append(alloc, off);
            }
            for (items) |it| try list.appendSlice(alloc, it);
        }
    }.push;

    // 1. CFF Top DICT with > 48 operands before operator 17 must fail cleanly without OOB.
    {
        var cff: std.ArrayList(u8) = .empty;
        defer cff.deinit(gpa);
        try cff.appendSlice(gpa, &.{ 1, 0, 4, 1 });
        try writeIndex(&cff, gpa, &.{"T"});
        var bad_dict: [61]u8 = undefined;
        @memset(bad_dict[0..60], 139); // 60 zero operands (> 48 stack)
        bad_dict[60] = 17;
        try writeIndex(&cff, gpa, &.{&bad_dict});
        try std.testing.expect(TrueTypeFont.parseCffCharStringsOffset(cff.items, 0, cff.items.len) == null);
    }

    // 2. CFF CharString with > 48 operands before rmoveto must return cleanly without OOB.
    {
        var cff: std.ArrayList(u8) = .empty;
        defer cff.deinit(gpa);
        var bad_cs: [62]u8 = undefined;
        @memset(bad_cs[0..60], 140); // 60 operands of value 1
        bad_cs[60] = 21; // rmoveto
        bad_cs[61] = 14; // endchar
        const cs0 = [_]u8{14};
        try cff.appendSlice(gpa, &.{ 1, 0, 4, 1 });
        try writeIndex(&cff, gpa, &.{"T"});
        const top_dict = [_]u8{ 17 + 139, 17 };
        try writeIndex(&cff, gpa, &.{&top_dict});
        try std.testing.expectEqual(@as(usize, 17), cff.items.len);
        try writeIndex(&cff, gpa, &.{ &cs0, &bad_cs });

        var font: TrueTypeFont = .{
            .data = cff.items,
            .is_cff = true,
            .cff_offset = 0,
            .cff_length = cff.items.len,
            .cff_charstrings_offset = 17,
            .cmap_offset = 0,
            .cmap_format = 4,
            .hmtx_offset = 0,
            .num_hmetrics = 1,
            .num_glyphs = 2,
            .units_per_em = 1000,
            .ascender = 800,
            .descender = -200,
            .line_gap = 0,
            .index_to_loc_format = 0,
            .loca_offset = 0,
            .glyf_offset = 0,
        };
        var edges: std.ArrayList(EdgeSeg) = .empty;
        defer edges.deinit(gpa);
        try font.collectCffGlyphEdges(gpa, 1, 1.0, 1.0, &edges);
        try std.testing.expectEqual(@as(usize, 0), edges.items.len);
    }

    // 3. Truncated TrueType glyf (truncated inside flags and inside xs/ys before next glyph bytes).
    {
        var glyf: std.ArrayList(u8) = .empty;
        defer glyf.deinit(gpa);
        // Glyph 0 (range 0..16): 1 contour, end_pt=3 (4 pts), inst_len=0, only 1 flag byte (truncated!)
        try glyf.appendSlice(gpa, &.{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0x01, 0xAA });
        // Glyph 1 (range 16..34): 1 contour, end_pt=1 (2 pts), inst_len=0, 2 flags needing i16 dx, only 1 byte left!
        try glyf.appendSlice(gpa, &.{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0x01, 0x01, 0x7F, 0x80 });
        // Trailing glyph 2 sentinel bytes that glyph 1 must never read
        try glyf.appendSlice(gpa, &.{ 0xDE, 0xAD, 0xBE, 0xEF });

        var loca: [8]u8 = undefined;
        std.mem.writeInt(u16, loca[0..2], 0, .big); // 0
        std.mem.writeInt(u16, loca[2..4], 8, .big); // 16
        std.mem.writeInt(u16, loca[4..6], 17, .big); // 34
        std.mem.writeInt(u16, loca[6..8], 19, .big); // 38

        var blob: std.ArrayList(u8) = .empty;
        defer blob.deinit(gpa);
        const loca_off = blob.items.len;
        try blob.appendSlice(gpa, &loca);
        const glyf_off = blob.items.len;
        try blob.appendSlice(gpa, glyf.items);

        var font: TrueTypeFont = .{
            .data = blob.items,
            .cmap_offset = 0,
            .cmap_format = 4,
            .hmtx_offset = 0,
            .num_hmetrics = 1,
            .num_glyphs = 3,
            .units_per_em = 1000,
            .ascender = 800,
            .descender = -200,
            .line_gap = 0,
            .index_to_loc_format = 0,
            .loca_offset = loca_off,
            .glyf_offset = glyf_off,
        };
        var edges: std.ArrayList(EdgeSeg) = .empty;
        defer edges.deinit(gpa);
        try font.collectGlyphEdges(gpa, 0, 1.0, 1.0, 0.0, 0.0, 0, &edges);
        try std.testing.expectEqual(@as(usize, 0), edges.items.len);
        try font.collectGlyphEdges(gpa, 1, 1.0, 1.0, 0.0, 0.0, 0, &edges);
        try std.testing.expectEqual(@as(usize, 0), edges.items.len);
    }
}
