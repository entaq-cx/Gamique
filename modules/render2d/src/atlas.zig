//! Texture atlas packing (MaxRects BSSF) & UV sub-rect management for `gamique_render2d`.
//!
//! Packs arbitrary sprite regions with configurable padding and 1px border extrusion
//! (preventing bilinear edge bleeding) into a single GPU RGBA8 texture.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

pub const PixelRect = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,

    pub inline fn intersects(a: PixelRect, b: PixelRect) bool {
        const ax0: u64 = a.x;
        const ay0: u64 = a.y;
        const ax1: u64 = ax0 + a.w;
        const ay1: u64 = ay0 + a.h;
        const bx0: u64 = b.x;
        const by0: u64 = b.y;
        const bx1: u64 = bx0 + b.w;
        const by1: u64 = by0 + b.h;
        return ax0 < bx1 and ax1 > bx0 and ay0 < by1 and ay1 > by0;
    }

    pub inline fn contains(outer: PixelRect, inner: PixelRect) bool {
        const ix0: u64 = inner.x;
        const iy0: u64 = inner.y;
        const ix1: u64 = ix0 + inner.w;
        const iy1: u64 = iy0 + inner.h;
        const ox0: u64 = outer.x;
        const oy0: u64 = outer.y;
        const ox1: u64 = ox0 + outer.w;
        const oy1: u64 = oy0 + outer.h;
        return ix0 >= ox0 and iy0 >= oy0 and ix1 <= ox1 and iy1 <= oy1;
    }
};

pub const UvRect = extern struct {
    u0: f32 = 0.0,
    v0: f32 = 0.0,
    u1: f32 = 1.0,
    v1: f32 = 1.0,

    pub const full: UvRect = .{ .u0 = 0.0, .v0 = 0.0, .u1 = 1.0, .v1 = 1.0 };

    pub fn fromPixelRect(rect: PixelRect, atlas_w: u32, atlas_h: u32, half_texel_inset: bool) UvRect {
        const fw: f32 = @floatFromInt(@max(atlas_w, 1));
        const fh: f32 = @floatFromInt(@max(atlas_h, 1));
        const inset: f32 = if (half_texel_inset) 0.5 else 0.0;

        const x0: f32 = @as(f32, @floatFromInt(rect.x)) + inset;
        const y0: f32 = @as(f32, @floatFromInt(rect.y)) + inset;
        const x1: f32 = @as(f32, @floatFromInt(rect.x + rect.w)) - inset;
        const y1: f32 = @as(f32, @floatFromInt(rect.y + rect.h)) - inset;

        return .{
            .u0 = x0 / fw,
            .v0 = y0 / fh,
            .u1 = @max(x0, x1) / fw,
            .v1 = @max(y0, y1) / fh,
        };
    }

    pub inline fn flipX(self: UvRect) UvRect {
        return .{ .u0 = self.u1, .v0 = self.v0, .u1 = self.u0, .v1 = self.v1 };
    }

    pub inline fn flipY(self: UvRect) UvRect {
        return .{ .u0 = self.u0, .v0 = self.v1, .u1 = self.u1, .v1 = self.v0 };
    }

    pub inline fn subRect(self: UvRect, local: UvRect) UvRect {
        const du = self.u1 - self.u0;
        const dv = self.v1 - self.v0;
        return .{
            .u0 = self.u0 + du * local.u0,
            .v0 = self.v0 + dv * local.v0,
            .u1 = self.u0 + du * local.u1,
            .v1 = self.v0 + dv * local.v1,
        };
    }

    pub inline fn toArray(self: UvRect) [4]f32 {
        return .{ self.u0, self.v0, self.u1, self.v1 };
    }
};

pub const RegionId = u32;

pub const AtlasRegion = struct {
    id: RegionId,
    pixel_rect: PixelRect,
    uv: UvRect,
    pivot: math.Vec2 = math.Vec2.splat(0.5),
};

/// MaxRects Best-Short-Side-Fit (BSSF) 2D bin packer.
pub const AtlasPacker = struct {
    gpa: Allocator,
    width: u32,
    height: u32,
    padding: u32,
    used_area: u64 = 0,
    free_rects: std.ArrayList(PixelRect) = .empty,

    pub fn init(gpa: Allocator, width: u32, height: u32, padding: u32) !AtlasPacker {
        var self: AtlasPacker = .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .padding = padding,
        };
        try self.free_rects.append(gpa, .{ .x = 0, .y = 0, .w = width, .h = height });
        return self;
    }

    pub fn deinit(self: *AtlasPacker) void {
        self.free_rects.deinit(self.gpa);
    }

    pub fn reset(self: *AtlasPacker) !void {
        self.used_area = 0;
        self.free_rects.clearRetainingCapacity();
        try self.free_rects.append(self.gpa, .{ .x = 0, .y = 0, .w = self.width, .h = self.height });
    }

    pub fn usedArea(self: *const AtlasPacker) u64 {
        return self.used_area;
    }

    pub fn occupancy(self: *const AtlasPacker) f32 {
        const total = @as(f32, @floatFromInt(self.width)) * @as(f32, @floatFromInt(self.height));
        if (total <= 0.0) return 0.0;
        return @as(f32, @floatFromInt(self.used_area)) / total;
    }

    /// Packs a rectangle of size `(w, h)` and returns its unpadded pixel placement,
    /// or `null` if no free space can fit it.
    pub fn pack(self: *AtlasPacker, w: u32, h: u32) !?PixelRect {
        if (w == 0 or h == 0) return null;

        const pad_total = std.math.mul(u32, self.padding, 2) catch return null;
        const req_w = std.math.add(u32, w, pad_total) catch return null;
        const req_h = std.math.add(u32, h, pad_total) catch return null;
        if (req_w > self.width or req_h > self.height) return null;

        var best_rect: PixelRect = undefined;
        var best_short_side: u32 = std.math.maxInt(u32);
        var best_long_side: u32 = std.math.maxInt(u32);
        var found = false;

        for (self.free_rects.items) |fr| {
            if (fr.w >= req_w and fr.h >= req_h) {
                const rem_x = fr.w - req_w;
                const rem_y = fr.h - req_h;
                const short_side = @min(rem_x, rem_y);
                const long_side = @max(rem_x, rem_y);
                if (short_side < best_short_side or (short_side == best_short_side and long_side < best_long_side)) {
                    best_short_side = short_side;
                    best_long_side = long_side;
                    best_rect = .{ .x = fr.x, .y = fr.y, .w = req_w, .h = req_h };
                    found = true;
                }
            }
        }

        if (!found) return null;

        // Split every free rectangle that overlaps `best_rect`
        var i: usize = 0;
        var num_to_process = self.free_rects.items.len;
        while (i < num_to_process) {
            const fr = self.free_rects.items[i];
            if (!fr.intersects(best_rect)) {
                i += 1;
                continue;
            }

            if (best_rect.x > fr.x and best_rect.x < fr.x + fr.w) {
                try self.free_rects.append(self.gpa, .{
                    .x = fr.x,
                    .y = fr.y,
                    .w = best_rect.x - fr.x,
                    .h = fr.h,
                });
            }
            if (best_rect.x + best_rect.w < fr.x + fr.w) {
                try self.free_rects.append(self.gpa, .{
                    .x = best_rect.x + best_rect.w,
                    .y = fr.y,
                    .w = (fr.x + fr.w) - (best_rect.x + best_rect.w),
                    .h = fr.h,
                });
            }
            if (best_rect.y > fr.y and best_rect.y < fr.y + fr.h) {
                try self.free_rects.append(self.gpa, .{
                    .x = fr.x,
                    .y = fr.y,
                    .w = fr.w,
                    .h = best_rect.y - fr.y,
                });
            }
            if (best_rect.y + best_rect.h < fr.y + fr.h) {
                try self.free_rects.append(self.gpa, .{
                    .x = fr.x,
                    .y = best_rect.y + best_rect.h,
                    .w = fr.w,
                    .h = (fr.y + fr.h) - (best_rect.y + best_rect.h),
                });
            }

            _ = self.free_rects.swapRemove(i);
            if (num_to_process > 0) num_to_process -= 1;
            if (i < num_to_process and num_to_process < self.free_rects.items.len) {
                // Newly swapped element from the end of the original slice needs processing,
                // while newly appended sub-rectangles sit at >= num_to_process.
                // Actually swapRemove swapped from the very end (including newly appended)!
                // That's safe: splitting an already-disjoint sub-rect is a no-op, and we only advance
                // when not intersecting, or keep processing cleanly. To avoid missing any original item,
                // adjust num_to_process to items.len so newly appended rects don't hide behind it:
                num_to_process = self.free_rects.items.len;
            }
        }

        self.pruneFreeList();
        self.used_area += @as(u64, req_w) * @as(u64, req_h);

        return .{
            .x = best_rect.x + self.padding,
            .y = best_rect.y + self.padding,
            .w = w,
            .h = h,
        };
    }

    fn pruneFreeList(self: *AtlasPacker) void {
        var i: usize = 0;
        while (i < self.free_rects.items.len) {
            var j: usize = i + 1;
            var removed_i = false;
            while (j < self.free_rects.items.len) {
                if (self.free_rects.items[j].contains(self.free_rects.items[i])) {
                    _ = self.free_rects.swapRemove(i);
                    removed_i = true;
                    break;
                }
                if (self.free_rects.items[i].contains(self.free_rects.items[j])) {
                    _ = self.free_rects.swapRemove(j);
                    continue;
                }
                j += 1;
            }
            if (!removed_i) i += 1;
        }
    }
};

pub const AtlasConfig = struct {
    width: u32 = 1024,
    height: u32 = 1024,
    padding: u32 = 1,
    extrude_border: bool = true,
    half_texel_inset: bool = false,
    label: []const u8 = "render2d.atlas",
};

pub const TextureAtlas = struct {
    gpa: Allocator,
    config: AtlasConfig,
    packer: AtlasPacker,
    pixels: []u8,
    regions: std.ArrayList(AtlasRegion) = .empty,
    names: std.StringHashMapUnmanaged(RegionId) = .{},
    texture: rhi.TextureHandle = .invalid,
    dirty: bool = false,

    pub fn init(gpa: Allocator, device: *rhi.Device, config: AtlasConfig) !TextureAtlas {
        const pixel_count = std.math.mul(usize, config.width, config.height) catch return error.InvalidAtlasDimensions;
        const byte_len = std.math.mul(usize, pixel_count, 4) catch return error.InvalidAtlasDimensions;
        const pixels = try gpa.alloc(u8, byte_len);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);

        var packer = try AtlasPacker.init(gpa, config.width, config.height, config.padding);
        errdefer packer.deinit();

        const tex = try device.createTexture(.{
            .width = config.width,
            .height = config.height,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = config.label,
        });

        return .{
            .gpa = gpa,
            .config = config,
            .packer = packer,
            .pixels = pixels,
            .texture = tex,
        };
    }

    pub fn deinit(self: *TextureAtlas, device: *rhi.Device) void {
        if (self.texture.isValid()) {
            device.destroyTexture(self.texture);
            self.texture = .invalid;
        }
        var it = self.names.keyIterator();
        while (it.next()) |key| {
            self.gpa.free(key.*);
        }
        self.names.deinit(self.gpa);
        self.regions.deinit(self.gpa);
        self.packer.deinit();
        self.gpa.free(self.pixels);
    }

    pub fn addRegion(
        self: *TextureAtlas,
        name: ?[]const u8,
        width: u32,
        height: u32,
        rgba_pixels: []const u8,
    ) !?RegionId {
        const pixel_count = std.math.mul(usize, width, height) catch return error.InvalidPixelBuffer;
        const expected = std.math.mul(usize, pixel_count, 4) catch return error.InvalidPixelBuffer;
        if (rgba_pixels.len < expected) return error.InvalidPixelBuffer;
        if (width == 0 or height == 0) return null;

        // Pre-allocate metadata capacity before mutating the packer/pixels/regions
        // so OOM cannot leave an unnamed region behind and duplicate names reuse
        // their existing owned key without leaking.
        try self.regions.ensureUnusedCapacity(self.gpa, 1);

        var owned_name: ?[]u8 = null;
        errdefer if (owned_name) |owned| self.gpa.free(owned);

        const existing_name_entry: ?*RegionId = if (name) |n| blk: {
            if (self.names.getPtr(n)) |ptr| {
                break :blk ptr;
            }
            try self.names.ensureUnusedCapacity(self.gpa, 1);
            owned_name = try self.gpa.dupe(u8, n);
            break :blk null;
        } else null;

        const rect = (try self.packer.pack(width, height)) orelse {
            if (owned_name) |owned| self.gpa.free(owned);
            return null;
        };

        try self.blitRegionAt(rect, rgba_pixels[0..expected], self.config.extrude_border);

        const id: RegionId = @intCast(self.regions.items.len);
        const uv = UvRect.fromPixelRect(rect, self.config.width, self.config.height, self.config.half_texel_inset);
        self.regions.appendAssumeCapacity(.{
            .id = id,
            .pixel_rect = rect,
            .uv = uv,
        });

        if (existing_name_entry) |ptr| {
            ptr.* = id;
        } else if (owned_name) |owned| {
            self.names.putAssumeCapacityNoClobber(owned, id);
            owned_name = null;
        }

        self.dirty = true;
        return id;
    }

    pub fn addSolidRegion(
        self: *TextureAtlas,
        name: ?[]const u8,
        width: u32,
        height: u32,
        color: math.Color,
    ) !?RegionId {
        if (width == 0 or height == 0) return null;
        const pixel_count = std.math.mul(usize, width, height) catch return error.InvalidPixelBuffer;
        const byte_len = std.math.mul(usize, pixel_count, 4) catch return error.InvalidPixelBuffer;
        const buf = try self.gpa.alloc(u8, byte_len);
        defer self.gpa.free(buf);

        const rgba = color.toRgba8();
        var idx: usize = 0;
        while (idx < byte_len) : (idx += 4) {
            @memcpy(buf[idx .. idx + 4], &rgba);
        }
        return self.addRegion(name, width, height, buf);
    }

    /// Writes `rgba_pixels` into an explicit pixel rectangle (and optionally extrudes 1px border).
    /// Useful for populating a paired normal-map atlas at identical coordinates to an albedo atlas.
    /// Validates `rect` against atlas dimensions and `rgba_pixels.len` before mutating pixel memory.
    pub fn blitRegionAt(
        self: *TextureAtlas,
        rect: PixelRect,
        rgba_pixels: []const u8,
        extrude_border: bool,
    ) error{ RegionOutOfBounds, InvalidPixelBuffer }!void {
        const end_x = std.math.add(u32, rect.x, rect.w) catch return error.RegionOutOfBounds;
        const end_y = std.math.add(u32, rect.y, rect.h) catch return error.RegionOutOfBounds;
        if (end_x > self.config.width or end_y > self.config.height) {
            return error.RegionOutOfBounds;
        }
        if (rect.w == 0 or rect.h == 0) return;

        const pixel_count = std.math.mul(usize, rect.w, rect.h) catch return error.InvalidPixelBuffer;
        const expected_bytes = std.math.mul(usize, pixel_count, 4) catch return error.InvalidPixelBuffer;
        if (rgba_pixels.len < expected_bytes) {
            return error.InvalidPixelBuffer;
        }

        const atlas_stride: usize = @as(usize, self.config.width) * 4;
        const src_stride: usize = @as(usize, rect.w) * 4;
        const rect_x_bytes: usize = @as(usize, rect.x) * 4;

        for (0..rect.h) |row| {
            const dst_y: usize = @as(usize, rect.y) + row;
            const dst_off = dst_y * atlas_stride + rect_x_bytes;
            const src_off = row * src_stride;
            @memcpy(self.pixels[dst_off .. dst_off + src_stride], rgba_pixels[src_off .. src_off + src_stride]);
        }

        if (extrude_border and self.config.padding > 0) {
            // Top & bottom border extrusion
            if (rect.y > 0) {
                const src_y: usize = rect.y;
                const dst_y: usize = rect.y - 1;
                const src_off = src_y * atlas_stride + rect_x_bytes;
                const dst_off = dst_y * atlas_stride + rect_x_bytes;
                @memcpy(self.pixels[dst_off .. dst_off + src_stride], self.pixels[src_off .. src_off + src_stride]);
            }
            if (end_y < self.config.height) {
                const src_y: usize = end_y - 1;
                const dst_y: usize = end_y;
                const src_off = src_y * atlas_stride + rect_x_bytes;
                const dst_off = dst_y * atlas_stride + rect_x_bytes;
                @memcpy(self.pixels[dst_off .. dst_off + src_stride], self.pixels[src_off .. src_off + src_stride]);
            }

            // Left & right border extrusion (including corner texels if top/bottom extruded)
            const y_start: usize = if (rect.y > 0) rect.y - 1 else rect.y;
            const y_end: usize = if (end_y < self.config.height) @as(usize, end_y) + 1 else end_y;
            var y = y_start;
            while (y < y_end) : (y += 1) {
                if (rect.x > 0) {
                    const src_off = y * atlas_stride + rect_x_bytes;
                    const dst_off = y * atlas_stride + @as(usize, rect.x - 1) * 4;
                    @memcpy(self.pixels[dst_off .. dst_off + 4], self.pixels[src_off .. src_off + 4]);
                }
                if (end_x < self.config.width) {
                    const src_off = y * atlas_stride + @as(usize, end_x - 1) * 4;
                    const dst_off = y * atlas_stride + @as(usize, end_x) * 4;
                    @memcpy(self.pixels[dst_off .. dst_off + 4], self.pixels[src_off .. src_off + 4]);
                }
            }
        }

        self.dirty = true;
    }

    pub inline fn getRegion(self: *const TextureAtlas, id: RegionId) ?AtlasRegion {
        if (id >= self.regions.items.len) return null;
        return self.regions.items[id];
    }

    pub inline fn findRegion(self: *const TextureAtlas, name: []const u8) ?AtlasRegion {
        const id = self.names.get(name) orelse return null;
        return self.getRegion(id);
    }

    pub inline fn textureHandle(self: *const TextureAtlas) rhi.TextureHandle {
        return self.texture;
    }

    pub fn uploadIfDirty(self: *TextureAtlas, copy_pass: *rhi.CopyPass) !void {
        if (!self.dirty) return;
        try copy_pass.uploadTexture(
            self.texture,
            .{ .width = self.config.width, .height = self.config.height, .cycle = true },
            self.pixels,
        );
        self.dirty = false;
    }
};

test "AtlasPacker packs 64 varied rects with zero overlaps and high occupancy" {
    var packer = try AtlasPacker.init(std.testing.allocator, 256, 256, 1);
    defer packer.deinit();

    var placed: std.ArrayList(PixelRect) = .empty;
    defer placed.deinit(std.testing.allocator);

    var prng = std.Random.DefaultPrng.init(0x5EED_03);
    const rand = prng.random();

    for (0..64) |_| {
        const w: u32 = rand.intRangeAtMost(u32, 12, 34);
        const h: u32 = rand.intRangeAtMost(u32, 12, 34);
        const rect = (try packer.pack(w, h)).?;
        try std.testing.expect(rect.x + rect.w <= 256);
        try std.testing.expect(rect.y + rect.h <= 256);

        for (placed.items) |other| {
            try std.testing.expect(!rect.intersects(other));
        }
        try placed.append(std.testing.allocator, rect);
    }

    try std.testing.expect(packer.occupancy() > 0.50);
    // Oversized allocation must cleanly return null
    try std.testing.expect((try packer.pack(300, 32)) == null);
}

test "TextureAtlas extrudes borders, computes UvRects, and uploads headlessly" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var atlas = try TextureAtlas.init(std.testing.allocator, &dev, .{
        .width = 64,
        .height = 64,
        .padding = 1,
        .extrude_border = true,
    });
    defer atlas.deinit(&dev);

    const id = (try atlas.addSolidRegion("red_tile", 16, 16, math.Color.red)).?;
    const region = atlas.findRegion("red_tile").?;
    try std.testing.expectEqual(id, region.id);
    try std.testing.expectEqual(@as(u32, 1), region.pixel_rect.x);
    try std.testing.expectEqual(@as(u32, 1), region.pixel_rect.y);

    // Extruded border at (0, 0) should match Color.red.toRgba8()
    const expected_rgba = math.Color.red.toRgba8();
    try std.testing.expectEqual(expected_rgba[0], atlas.pixels[0]);
    try std.testing.expectEqual(expected_rgba[1], atlas.pixels[1]);
    try std.testing.expectEqual(expected_rgba[3], atlas.pixels[3]);

    // UvRect transformations
    const uv = region.uv;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 64.0), uv.u0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 17.0 / 64.0), uv.u1, 1e-5);
    const fx = uv.flipX();
    try std.testing.expectApproxEqAbs(uv.u1, fx.u0, 1e-5);
    const sub = uv.subRect(.{ .u0 = 0.25, .v0 = 0.5, .u1 = 0.75, .v1 = 1.0 });
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 64.0), sub.u0, 1e-5);

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try atlas.uploadIfDirty(&cp);
    cp.end();
    try dev.submit(&cmd);

    try std.testing.expectEqual(@as(usize, 64 * 64 * 4), dev.frameCounters().upload_bytes);
    try std.testing.expectEqual(@as(u64, 1), dev.cycled_texture_uploads);
    try std.testing.expect(!atlas.dirty);
}

test "TextureAtlas addRegion handles duplicate names without leaking and stays consistent on OOM" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var atlas = try TextureAtlas.init(std.testing.allocator, &dev, .{
        .width = 64,
        .height = 64,
        .padding = 1,
        .extrude_border = true,
    });
    defer atlas.deinit(&dev);

    // Adding the same name multiple times must update the name mapping without leaking old keys.
    const id0 = (try atlas.addSolidRegion("hero", 12, 12, math.Color.red)).?;
    const id1 = (try atlas.addSolidRegion("hero", 12, 12, math.Color.blue)).?;
    const id2 = (try atlas.addSolidRegion("hero", 8, 8, math.Color.green)).?;

    try std.testing.expect(id0 != id1 and id1 != id2);
    try std.testing.expectEqual(@as(usize, 1), atlas.names.count());
    try std.testing.expectEqual(@as(usize, 3), atlas.regions.items.len);
    try std.testing.expectEqual(id2, atlas.findRegion("hero").?.id);
    try std.testing.expect(atlas.getRegion(id0) != null);
    try std.testing.expect(atlas.getRegion(id1) != null);

    // Oversized duplicate or new name returns null without leaking or clobbering existing entry.
    const big_pixels = try std.testing.allocator.alloc(u8, 128 * 128 * 4);
    defer std.testing.allocator.free(big_pixels);
    @memset(big_pixels, 255);

    try std.testing.expect((try atlas.addRegion("hero", 128, 128, big_pixels)) == null);
    try std.testing.expectEqual(id2, atlas.findRegion("hero").?.id);
    try std.testing.expectEqual(@as(usize, 3), atlas.regions.items.len);

    try std.testing.expect((try atlas.addRegion("too_big", 128, 128, big_pixels)) == null);
    try std.testing.expect(atlas.findRegion("too_big") == null);
    try std.testing.expectEqual(@as(usize, 1), atlas.names.count());

    // Unnamed region does not touch the names map.
    const unnamed_id = (try atlas.addSolidRegion(null, 8, 8, math.Color.white)).?;
    try std.testing.expectEqual(@as(RegionId, 3), unnamed_id);
    try std.testing.expectEqual(@as(usize, 1), atlas.names.count());

    // Verify OOM at every allocation point in addRegion leaves regions and names consistent with zero leaks.
    const small_pixels: [8 * 8 * 4]u8 = @splat(200);
    var fail_idx: usize = 0;
    while (true) : (fail_idx += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_idx,
        });
        const fail_alloc = failing.allocator();

        var oom_atlas = TextureAtlas.init(fail_alloc, &dev, .{
            .width = 64,
            .height = 64,
            .padding = 1,
            .extrude_border = true,
        }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer oom_atlas.deinit(&dev);

        const res = oom_atlas.addRegion("oom_sprite", 8, 8, &small_pixels);
        if (res) |opt_id| {
            const added_id = opt_id.?;
            try std.testing.expectEqual(@as(usize, 1), oom_atlas.regions.items.len);
            try std.testing.expectEqual(@as(usize, 1), oom_atlas.names.count());
            try std.testing.expectEqual(added_id, oom_atlas.findRegion("oom_sprite").?.id);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // Must never append an unnamed region or insert an orphaned name on OOM.
            try std.testing.expectEqual(@as(usize, 0), oom_atlas.regions.items.len);
            try std.testing.expectEqual(@as(usize, 0), oom_atlas.names.count());
            try std.testing.expect(oom_atlas.findRegion("oom_sprite") == null);
            try std.testing.expect(!oom_atlas.dirty);
        }
    }
}

test "TextureAtlas blitRegionAt validates atlas bounds, overflow, and pixel buffer length" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var atlas = try TextureAtlas.init(std.testing.allocator, &dev, .{
        .width = 32,
        .height = 32,
        .padding = 1,
    });
    defer atlas.deinit(&dev);

    const valid_px: [8 * 8 * 4]u8 = @splat(0xAB);

    // Out-of-bounds rect X / Y and u32 overflow must return RegionOutOfBounds without modifying atlas.
    try std.testing.expectError(error.RegionOutOfBounds, atlas.blitRegionAt(.{ .x = 28, .y = 0, .w = 8, .h = 8 }, &valid_px, true));
    try std.testing.expectError(error.RegionOutOfBounds, atlas.blitRegionAt(.{ .x = 0, .y = 28, .w = 8, .h = 8 }, &valid_px, true));
    try std.testing.expectError(error.RegionOutOfBounds, atlas.blitRegionAt(.{ .x = std.math.maxInt(u32), .y = 0, .w = 2, .h = 2 }, &valid_px, false));
    try std.testing.expect(!atlas.dirty);

    // Undersized pixel buffer must return InvalidPixelBuffer without modifying atlas.
    try std.testing.expectError(error.InvalidPixelBuffer, atlas.blitRegionAt(.{ .x = 4, .y = 4, .w = 8, .h = 8 }, valid_px[0 .. 8 * 8 * 4 - 1], true));
    try std.testing.expect(!atlas.dirty);

    // Valid blit succeeds cleanly and marks dirty.
    try atlas.blitRegionAt(.{ .x = 4, .y = 4, .w = 8, .h = 8 }, &valid_px, true);
    try std.testing.expect(atlas.dirty);
    const sample_off = (4 * 32 + 4) * 4;
    try std.testing.expectEqual(@as(u8, 0xAB), atlas.pixels[sample_off]);

    // Overflowing padding in AtlasPacker.pack must return null without panicking.
    var packer = try AtlasPacker.init(std.testing.allocator, 64, 64, std.math.maxInt(u32));
    defer packer.deinit();
    try std.testing.expectEqual(@as(?PixelRect, null), try packer.pack(8, 8));
}
