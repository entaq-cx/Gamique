//! Chunked 2D Tilemap with O(1) Viewport Chunk Culling & Shadow Occluder Extraction.
//!
//! Organizes tiles into `16x16` chunks with precomputed world-space AABBs and
//! non-empty counts so large maps (`256x256`+) cull invisible chunks in O(1) and
//! submit only visible tiles to `Render2D`. Also extracts merged exterior shadow
//! boundary segments for `blocks_light` tiles.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const atlas_mod = @import("atlas.zig");
const batcher_mod = @import("batcher.zig");
const lighting_mod = @import("lighting2d.zig");

pub const chunk_dim: u32 = 16;
pub const empty_tile: atlas_mod.RegionId = std.math.maxInt(atlas_mod.RegionId);

pub const TileFlags = packed struct(u8) {
    flip_x: bool = false,
    flip_y: bool = false,
    blocks_light: bool = false,
    solid: bool = false,
    _pad: u4 = 0,
};

pub const Tile = struct {
    region_id: atlas_mod.RegionId = empty_tile,
    flags: TileFlags = .{},
    color: math.Color = math.Color.white,

    pub inline fn isEmpty(self: Tile) bool {
        return self.region_id == empty_tile;
    }
};

pub const TileChunk = struct {
    tiles: [chunk_dim * chunk_dim]Tile = @splat(.{}),
    non_empty_count: u16 = 0,
    bounds: math.Rect = .{},
    dirty: bool = false,
};

pub const TilemapConfig = struct {
    width_tiles: u32,
    height_tiles: u32,
    tile_size: f32 = 32.0,
    origin: math.Vec2 = math.Vec2.zero,
    layer: i16 = -10,
    normal_texture: rhi.TextureHandle = .invalid,
    sampler_mode: batcher_mod.SamplerMode = .nearest,
    lit: bool = true,
};

pub const TilemapCullStats = struct {
    total_chunks: u32 = 0,
    visible_chunks: u32 = 0,
    culled_chunks: u32 = 0,
    submitted_tiles: u32 = 0,
};

pub const Tilemap = struct {
    gpa: Allocator,
    config: TilemapConfig,
    chunks_x: u32,
    chunks_y: u32,
    chunks: []TileChunk,

    pub fn init(gpa: Allocator, config: TilemapConfig) !Tilemap {
        const cx: u32 = if (config.width_tiles == 0) 1 else (config.width_tiles - 1) / chunk_dim + 1;
        const cy: u32 = if (config.height_tiles == 0) 1 else (config.height_tiles - 1) / chunk_dim + 1;
        _ = std.math.mul(u32, cx, cy) catch return error.TilemapTooLarge;
        const total = std.math.mul(usize, @as(usize, cx), @as(usize, cy)) catch return error.TilemapTooLarge;
        const chunks = try gpa.alloc(TileChunk, total);

        const chunk_px = @as(f32, @floatFromInt(chunk_dim)) * config.tile_size;
        for (0..cy) |y| {
            for (0..cx) |x| {
                const idx = y * cx + x;
                chunks[idx] = .{
                    .bounds = .{
                        .x = config.origin.x + @as(f32, @floatFromInt(x)) * chunk_px,
                        .y = config.origin.y + @as(f32, @floatFromInt(y)) * chunk_px,
                        .w = chunk_px,
                        .h = chunk_px,
                    },
                };
            }
        }

        return .{
            .gpa = gpa,
            .config = config,
            .chunks_x = cx,
            .chunks_y = cy,
            .chunks = chunks,
        };
    }

    pub fn deinit(self: *Tilemap) void {
        self.gpa.free(self.chunks);
    }

    pub fn setTile(self: *Tilemap, tx: u32, ty: u32, tile: Tile) void {
        if (tx >= self.config.width_tiles or ty >= self.config.height_tiles) return;
        const cx = tx / chunk_dim;
        const cy = ty / chunk_dim;
        const lx = tx % chunk_dim;
        const ly = ty % chunk_dim;

        const chunk = &self.chunks[@as(usize, cy) * self.chunks_x + cx];
        const lidx = @as(usize, ly) * chunk_dim + lx;
        const was_empty = chunk.tiles[lidx].isEmpty();
        const now_empty = tile.isEmpty();

        if (was_empty and !now_empty) {
            chunk.non_empty_count += 1;
        } else if (!was_empty and now_empty and chunk.non_empty_count > 0) {
            chunk.non_empty_count -= 1;
        }
        chunk.tiles[lidx] = tile;
        chunk.dirty = true;
    }

    pub fn getTile(self: *const Tilemap, tx: u32, ty: u32) ?Tile {
        if (tx >= self.config.width_tiles or ty >= self.config.height_tiles) return null;
        const cx = tx / chunk_dim;
        const cy = ty / chunk_dim;
        const lx = tx % chunk_dim;
        const ly = ty % chunk_dim;
        return self.chunks[@as(usize, cy) * self.chunks_x + cx].tiles[@as(usize, ly) * chunk_dim + lx];
    }

    pub fn fillRect(self: *Tilemap, tx: u32, ty: u32, w: u32, h: u32, tile: Tile) void {
        const x_end = @min(tx +| w, self.config.width_tiles);
        const y_end = @min(ty +| h, self.config.height_tiles);
        var y = ty;
        while (y < y_end) : (y += 1) {
            var x = tx;
            while (x < x_end) : (x += 1) {
                self.setTile(x, y, tile);
            }
        }
    }

    /// Computes O(1) visible chunk index range and submits non-empty tiles inside `view_rect`.
    pub fn submitVisible(
        self: *const Tilemap,
        r2d: *batcher_mod.Render2D,
        atlas: *const atlas_mod.TextureAtlas,
        view_rect: math.Rect,
    ) TilemapCullStats {
        const total_chunks: u32 = self.chunks_x * self.chunks_y;
        var stats: TilemapCullStats = .{ .total_chunks = total_chunks };

        const ts = self.config.tile_size;
        if (total_chunks == 0 or
            !std.math.isFinite(ts) or ts <= 0.0 or
            !std.math.isFinite(view_rect.x) or !std.math.isFinite(view_rect.y) or
            !std.math.isFinite(view_rect.w) or !std.math.isFinite(view_rect.h))
        {
            stats.culled_chunks = total_chunks;
            return stats;
        }
        const chunk_px = @as(f32, @floatFromInt(chunk_dim)) * ts;
        if (!std.math.isFinite(chunk_px) or chunk_px <= 0.0) {
            stats.culled_chunks = total_chunks;
            return stats;
        }

        const vr_min_x = @min(view_rect.x, view_rect.x + view_rect.w);
        const vr_max_x = @max(view_rect.x, view_rect.x + view_rect.w);
        const vr_min_y = @min(view_rect.y, view_rect.y + view_rect.h);
        const vr_max_y = @max(view_rect.y, view_rect.y + view_rect.h);
        if (!std.math.isFinite(vr_min_x) or !std.math.isFinite(vr_max_x) or
            !std.math.isFinite(vr_min_y) or !std.math.isFinite(vr_max_y))
        {
            stats.culled_chunks = total_chunks;
            return stats;
        }
        const norm_rect = math.Rect.init(vr_min_x, vr_min_y, vr_max_x - vr_min_x, vr_max_y - vr_min_y);

        const min_cx_f = @floor((vr_min_x - self.config.origin.x) / chunk_px);
        const max_cx_f = @floor((vr_max_x - self.config.origin.x) / chunk_px);
        const min_cy_f = @floor((vr_min_y - self.config.origin.y) / chunk_px);
        const max_cy_f = @floor((vr_max_y - self.config.origin.y) / chunk_px);
        if (!std.math.isFinite(min_cx_f) or !std.math.isFinite(max_cx_f) or
            !std.math.isFinite(min_cy_f) or !std.math.isFinite(max_cy_f))
        {
            stats.culled_chunks = total_chunks;
            return stats;
        }

        if (max_cx_f < 0.0 or max_cy_f < 0.0 or
            min_cx_f >= @as(f32, @floatFromInt(self.chunks_x)) or
            min_cy_f >= @as(f32, @floatFromInt(self.chunks_y)))
        {
            stats.culled_chunks = total_chunks;
            return stats;
        }

        const cx0: u32 = @intFromFloat(@max(0.0, min_cx_f));
        const cx1: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.chunks_x - 1)), max_cx_f));
        const cy0: u32 = @intFromFloat(@max(0.0, min_cy_f));
        const cy1: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.chunks_y - 1)), max_cy_f));

        const tex = atlas.textureHandle();
        var cy = cy0;
        while (cy <= cy1) : (cy += 1) {
            var cx = cx0;
            while (cx <= cx1) : (cx += 1) {
                const chunk = &self.chunks[@as(usize, cy) * self.chunks_x + cx];
                if (!chunk.bounds.intersects(norm_rect)) continue;
                stats.visible_chunks += 1;
                if (chunk.non_empty_count == 0) continue;

                const base_tx = cx * chunk_dim;
                const base_ty = cy * chunk_dim;
                for (0..chunk_dim) |ly| {
                    const ty = base_ty + @as(u32, @intCast(ly));
                    if (ty >= self.config.height_tiles) break;
                    const world_y = self.config.origin.y + @as(f32, @floatFromInt(ty)) * ts;
                    if (world_y + ts < vr_min_y or world_y > vr_max_y) continue;

                    for (0..chunk_dim) |lx| {
                        const tx = base_tx + @as(u32, @intCast(lx));
                        if (tx >= self.config.width_tiles) break;
                        const tile = chunk.tiles[ly * chunk_dim + lx];
                        if (tile.isEmpty()) continue;

                        const world_x = self.config.origin.x + @as(f32, @floatFromInt(tx)) * ts;
                        if (world_x + ts < vr_min_x or world_x > vr_max_x) continue;

                        const reg = atlas.getRegion(tile.region_id) orelse continue;
                        var uv = reg.uv;
                        if (tile.flags.flip_x) uv = uv.flipX();
                        if (tile.flags.flip_y) uv = uv.flipY();

                        r2d.drawQuad(.{
                            .pos = .{ .x = world_x, .y = world_y },
                            .size = .{ .x = ts, .y = ts },
                            .color = tile.color,
                            .layer = self.config.layer,
                            .texture = tex,
                            .normal_texture = self.config.normal_texture,
                            .uv_rect = uv.toArray(),
                            .sampler_mode = self.config.sampler_mode,
                            .lit = self.config.lit,
                        });
                        stats.submitted_tiles += 1;
                    }
                }
            }
        }

        stats.culled_chunks = total_chunks - stats.visible_chunks;
        return stats;
    }

    inline fn blocksLightAt(self: *const Tilemap, tx: i64, ty: i64) bool {
        if (tx < 0 or ty < 0 or tx >= @as(i64, self.config.width_tiles) or ty >= @as(i64, self.config.height_tiles)) return false;
        const ux: u32 = @intCast(tx);
        const uy: u32 = @intCast(ty);
        const t = self.getTile(ux, uy) orelse return false;
        return !t.isEmpty() and t.flags.blocks_light;
    }

    /// Extracts merged exterior boundary segments for all `blocks_light` tiles inside `view_rect`
    /// (or the entire map when `view_rect == null`). Interior shared edges are omitted, and
    /// contiguous collinear horizontal/vertical edges are merged into single segments.
    pub fn extractShadowOccluders(
        self: *const Tilemap,
        gpa: Allocator,
        view_rect: ?math.Rect,
        out: *std.ArrayList(lighting_mod.ShadowSegment),
    ) !void {
        out.clearRetainingCapacity();
        const ts = self.config.tile_size;
        if (self.config.width_tiles == 0 or self.config.height_tiles == 0 or
            !std.math.isFinite(ts) or ts <= 0.0)
        {
            return;
        }

        var x0: u32 = 0;
        var y0: u32 = 0;
        var x1: u32 = self.config.width_tiles - 1;
        var y1: u32 = self.config.height_tiles - 1;

        if (view_rect) |vr| {
            if (!std.math.isFinite(vr.x) or !std.math.isFinite(vr.y) or
                !std.math.isFinite(vr.w) or !std.math.isFinite(vr.h))
            {
                return;
            }
            const vr_min_x = @min(vr.x, vr.x + vr.w);
            const vr_max_x = @max(vr.x, vr.x + vr.w);
            const vr_min_y = @min(vr.y, vr.y + vr.h);
            const vr_max_y = @max(vr.y, vr.y + vr.h);
            const min_xf = @floor((vr_min_x - self.config.origin.x) / ts);
            const max_xf = @floor((vr_max_x - self.config.origin.x) / ts);
            const min_yf = @floor((vr_min_y - self.config.origin.y) / ts);
            const max_yf = @floor((vr_max_y - self.config.origin.y) / ts);
            if (!std.math.isFinite(min_xf) or !std.math.isFinite(max_xf) or
                !std.math.isFinite(min_yf) or !std.math.isFinite(max_yf))
            {
                return;
            }
            if (max_xf < 0 or max_yf < 0 or
                min_xf >= @as(f32, @floatFromInt(self.config.width_tiles)) or
                min_yf >= @as(f32, @floatFromInt(self.config.height_tiles)))
            {
                return;
            }
            x0 = @intFromFloat(@max(0.0, min_xf));
            x1 = @intFromFloat(@min(@as(f32, @floatFromInt(self.config.width_tiles - 1)), max_xf));
            y0 = @intFromFloat(@max(0.0, min_yf));
            y1 = @intFromFloat(@min(@as(f32, @floatFromInt(self.config.height_tiles - 1)), max_yf));
        }

        // 1. Merge horizontal top/bottom exposed edges row by row
        var y = y0;
        while (y <= y1) : (y += 1) {
            const iy: i64 = @intCast(y);
            const wy_bot = self.config.origin.y + @as(f32, @floatFromInt(y)) * ts;
            const wy_top = wy_bot + ts;

            // Bottom edges (neighbor y - 1 is empty)
            var run_start: ?u32 = null;
            var x = x0;
            while (x <= x1) : (x += 1) {
                const ix: i64 = @intCast(x);
                const exposed = self.blocksLightAt(ix, iy) and !self.blocksLightAt(ix, iy - 1);
                if (exposed) {
                    if (run_start == null) run_start = x;
                } else if (run_start) |sx| {
                    try out.append(gpa, .{
                        .a = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(sx)) * ts, .y = wy_bot },
                        .b = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(x)) * ts, .y = wy_bot },
                    });
                    run_start = null;
                }
            }
            if (run_start) |sx| {
                try out.append(gpa, .{
                    .a = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(sx)) * ts, .y = wy_bot },
                    .b = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(@as(u64, x1) + 1)) * ts, .y = wy_bot },
                });
            }

            // Top edges (neighbor y + 1 is empty; CCW winding: right -> left so outward normal points +Y)
            run_start = null;
            x = x0;
            while (x <= x1) : (x += 1) {
                const ix: i64 = @intCast(x);
                const exposed = self.blocksLightAt(ix, iy) and !self.blocksLightAt(ix, iy + 1);
                if (exposed) {
                    if (run_start == null) run_start = x;
                } else if (run_start) |sx| {
                    try out.append(gpa, .{
                        .a = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(x)) * ts, .y = wy_top },
                        .b = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(sx)) * ts, .y = wy_top },
                    });
                    run_start = null;
                }
            }
            if (run_start) |sx| {
                try out.append(gpa, .{
                    .a = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(@as(u64, x1) + 1)) * ts, .y = wy_top },
                    .b = .{ .x = self.config.origin.x + @as(f32, @floatFromInt(sx)) * ts, .y = wy_top },
                });
            }
        }

        // 2. Merge vertical left/right exposed edges column by column
        var x = x0;
        while (x <= x1) : (x += 1) {
            const ix: i64 = @intCast(x);
            const wx_left = self.config.origin.x + @as(f32, @floatFromInt(x)) * ts;
            const wx_right = wx_left + ts;

            // Left edges (neighbor x - 1 is empty; CCW winding: top -> bottom so outward normal points -X)
            var run_start: ?u32 = null;
            var cy = y0;
            while (cy <= y1) : (cy += 1) {
                const iy: i64 = @intCast(cy);
                const exposed = self.blocksLightAt(ix, iy) and !self.blocksLightAt(ix - 1, iy);
                if (exposed) {
                    if (run_start == null) run_start = cy;
                } else if (run_start) |sy| {
                    try out.append(gpa, .{
                        .a = .{ .x = wx_left, .y = self.config.origin.y + @as(f32, @floatFromInt(cy)) * ts },
                        .b = .{ .x = wx_left, .y = self.config.origin.y + @as(f32, @floatFromInt(sy)) * ts },
                    });
                    run_start = null;
                }
            }
            if (run_start) |sy| {
                try out.append(gpa, .{
                    .a = .{ .x = wx_left, .y = self.config.origin.y + @as(f32, @floatFromInt(@as(u64, y1) + 1)) * ts },
                    .b = .{ .x = wx_left, .y = self.config.origin.y + @as(f32, @floatFromInt(sy)) * ts },
                });
            }

            // Right edges (neighbor x + 1 is empty)
            run_start = null;
            cy = y0;
            while (cy <= y1) : (cy += 1) {
                const iy: i64 = @intCast(cy);
                const exposed = self.blocksLightAt(ix, iy) and !self.blocksLightAt(ix + 1, iy);
                if (exposed) {
                    if (run_start == null) run_start = cy;
                } else if (run_start) |sy| {
                    try out.append(gpa, .{
                        .a = .{ .x = wx_right, .y = self.config.origin.y + @as(f32, @floatFromInt(sy)) * ts },
                        .b = .{ .x = wx_right, .y = self.config.origin.y + @as(f32, @floatFromInt(cy)) * ts },
                    });
                    run_start = null;
                }
            }
            if (run_start) |sy| {
                try out.append(gpa, .{
                    .a = .{ .x = wx_right, .y = self.config.origin.y + @as(f32, @floatFromInt(sy)) * ts },
                    .b = .{ .x = wx_right, .y = self.config.origin.y + @as(f32, @floatFromInt(@as(u64, y1) + 1)) * ts },
                });
            }
        }
    }
};

test "Tilemap 256x256 culls over 90 percent of chunks for a small viewport" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var atlas = try atlas_mod.TextureAtlas.init(std.testing.allocator, &dev, .{ .width = 64, .height = 64 });
    defer atlas.deinit(&dev);
    const tile_id = (try atlas.addSolidRegion("grass", 16, 16, math.Color.green)).?;

    var r2d = try batcher_mod.Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    var map = try Tilemap.init(std.testing.allocator, .{
        .width_tiles = 256,
        .height_tiles = 256,
        .tile_size = 32.0,
    });
    defer map.deinit();

    map.fillRect(0, 0, 256, 256, .{ .region_id = tile_id });

    r2d.beginFrame();
    const stats = map.submitVisible(&r2d, &atlas, math.Rect.init(0.0, 0.0, 512.0, 512.0));
    try std.testing.expectEqual(@as(u32, 256), stats.total_chunks);
    try std.testing.expect(stats.culled_chunks >= 250);
    try std.testing.expect(stats.visible_chunks <= 4);
    try std.testing.expectEqual(@as(u32, 16 * 16), stats.submitted_tiles);
}

test "Tilemap extractShadowOccluders merges contiguous wall edges cleanly" {
    var map = try Tilemap.init(std.testing.allocator, .{
        .width_tiles = 16,
        .height_tiles = 16,
        .tile_size = 32.0,
    });
    defer map.deinit();

    map.fillRect(4, 4, 3, 2, .{
        .region_id = 0,
        .flags = .{ .blocks_light = true, .solid = true },
    });

    var segs: std.ArrayList(lighting_mod.ShadowSegment) = .empty;
    defer segs.deinit(std.testing.allocator);

    try map.extractShadowOccluders(std.testing.allocator, null, &segs);
    // A solid 3x2 rectangle has 4 merged exterior edges (top, bottom, left, right)
    try std.testing.expectEqual(@as(usize, 4), segs.items.len);

    // Every extracted edge must have outward-facing CCW winding (pointing away from rectangle center).
    const center = math.Vec2.init(5.5 * 32.0, 5.0 * 32.0);
    for (segs.items) |seg| {
        const edge = seg.b.sub(seg.a);
        const out_n = math.Vec2.init(edge.y, -edge.x);
        const mid = seg.a.add(seg.b).scale(0.5);
        try std.testing.expect(out_n.dot(mid.sub(center)) > 0.0);
    }

    // Pairing with computeShadowVolumes from a light to the left must extrude 3 back-facing edges.
    var quads: std.ArrayList([4]math.Vec2) = .empty;
    defer quads.deinit(std.testing.allocator);
    try lighting_mod.computeShadowVolumes(std.testing.allocator, math.Vec2.init(0.0, 5.0 * 32.0), 400.0, segs.items, &quads);
    try std.testing.expectEqual(@as(usize, 3), quads.items.len);
}

test "Tilemap guards fillRect u32 overflow and non-positive tile_size in extractShadowOccluders" {
    var map = try Tilemap.init(std.testing.allocator, .{
        .width_tiles = 8,
        .height_tiles = 8,
        .tile_size = 0.0,
    });
    defer map.deinit();

    // Overflowing tx + w and ty + h must clamp safely without wrapping or panicking.
    map.fillRect(6, 6, std.math.maxInt(u32), std.math.maxInt(u32), .{
        .region_id = 0,
        .flags = .{ .blocks_light = true },
    });
    try std.testing.expect(!map.getTile(7, 7).?.isEmpty());
    try std.testing.expect(map.getTile(5, 5).?.isEmpty());

    // Out-of-bounds start + huge extent must safely do nothing.
    map.fillRect(100, 100, std.math.maxInt(u32), std.math.maxInt(u32), .{ .region_id = 0 });

    // Non-positive tile_size must return cleanly (no division by zero or @intFromFloat panic).
    var segs: std.ArrayList(lighting_mod.ShadowSegment) = .empty;
    defer segs.deinit(std.testing.allocator);

    try map.extractShadowOccluders(std.testing.allocator, math.Rect.init(0, 0, 256, 256), &segs);
    try std.testing.expectEqual(@as(usize, 0), segs.items.len);

    map.config.tile_size = -16.0;
    try map.extractShadowOccluders(std.testing.allocator, math.Rect.init(0, 0, 256, 256), &segs);
    try std.testing.expectEqual(@as(usize, 0), segs.items.len);
}

test "Tilemap.submitVisible normalizes negative view_rect and guards non-finite quotients" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();
    var atlas = try atlas_mod.TextureAtlas.init(std.testing.allocator, &dev, .{ .width = 64, .height = 64 });
    defer atlas.deinit(&dev);
    const tile_id = (try atlas.addSolidRegion("tile", 16, 16, math.Color.white)).?;
    var r2d = try batcher_mod.Render2D.init(std.testing.allocator, &dev, null);
    defer r2d.deinit(&dev);

    var map = try Tilemap.init(std.testing.allocator, .{
        .width_tiles = 32,
        .height_tiles = 32,
        .tile_size = 16.0,
    });
    defer map.deinit();
    map.fillRect(0, 0, 32, 32, .{ .region_id = tile_id });

    r2d.beginFrame();
    const pos_stats = map.submitVisible(&r2d, &atlas, math.Rect.init(64.0, 64.0, 128.0, 96.0));
    r2d.beginFrame();
    const neg_stats = map.submitVisible(&r2d, &atlas, math.Rect.init(192.0, 160.0, -128.0, -96.0));
    try std.testing.expect(pos_stats.submitted_tiles > 0);
    try std.testing.expectEqual(pos_stats.visible_chunks, neg_stats.visible_chunks);
    try std.testing.expectEqual(pos_stats.submitted_tiles, neg_stats.submitted_tiles);

    // Tiny tile_size + extreme view_rect producing +/-inf quotient must return safely without panicking.
    map.config.tile_size = 1.0e-30;
    r2d.beginFrame();
    const inf_stats = map.submitVisible(&r2d, &atlas, math.Rect.init(1.0e20, 1.0e20, 1.0e20, 1.0e20));
    try std.testing.expectEqual(@as(u32, 0), inf_stats.submitted_tiles);
    try std.testing.expectEqual(inf_stats.total_chunks, inf_stats.culled_chunks);

    // Overflowing tile counts must return error.TilemapTooLarge cleanly.
    try std.testing.expectError(error.TilemapTooLarge, Tilemap.init(std.testing.allocator, .{
        .width_tiles = std.math.maxInt(u32),
        .height_tiles = std.math.maxInt(u32),
    }));
}
