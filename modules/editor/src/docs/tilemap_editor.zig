//! 2D Tilemap & Tileset Painter Document Editor (`.gtilemap`) wrapping
//! `render2d.Tilemap` with brush/rect/flood-fill/eraser/collision/shadow-occluder tools,
//! checked dimensions, O(N) visited flood-fill, visibility/occluder toggles, and undo/redo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const render2d = @import("gamique_render2d");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");

pub const TilePaintTool = enum(u8) {
    brush = 0,
    rect = 1,
    flood_fill = 2,
    eraser = 3,
    collision_paint = 4,
    shadow_occluder_paint = 5,
};

pub const TilemapEditorState = struct {
    gpa: Allocator,
    doc_path: scene.PathStr = scene.PathStr.empty,
    map: render2d.Tilemap,
    active_tool: TilePaintTool = .brush,
    selected_region: u16 = 1,
    rect_w: u32 = 3,
    rect_h: u32 = 3,
    rect_anchor: ?struct { x: u32, y: u32 } = null,
    layer_visible: bool = true,
    show_occluders: bool = true,
    tool_idx: usize = 0,
    dirty: bool = false,

    pub fn init(gpa: Allocator, width_tiles: u32, height_tiles: u32, tile_size: f32) !TilemapEditorState {
        return .{
            .gpa = gpa,
            .map = try render2d.Tilemap.init(gpa, .{
                .width_tiles = width_tiles,
                .height_tiles = height_tiles,
                .tile_size = tile_size,
            }),
        };
    }

    pub fn deinit(self: *TilemapEditorState) void {
        self.map.deinit();
    }

    pub fn applyRectBetween(self: *TilemapEditorState, x0: u32, y0: u32, x1: u32, y1: u32) void {
        const min_x = @min(x0, x1);
        const min_y = @min(y0, y1);
        const max_x = @min(@max(x0, x1), self.map.config.width_tiles -| 1);
        const max_y = @min(@max(y0, y1), self.map.config.height_tiles -| 1);
        const w = (max_x - min_x) + 1;
        const h = (max_y - min_y) + 1;
        self.map.fillRect(min_x, min_y, w, h, .{ .region_id = self.selected_region });
        self.dirty = true;
    }

    pub fn applyToolAt(self: *TilemapEditorState, tx: u32, ty: u32) !void {
        if (tx >= self.map.config.width_tiles or ty >= self.map.config.height_tiles) return;
        switch (self.active_tool) {
            .brush => {
                self.map.setTile(tx, ty, .{ .region_id = self.selected_region });
            },
            .eraser => {
                self.map.setTile(tx, ty, .{ .region_id = render2d.tilemap.empty_tile });
            },
            .collision_paint => {
                var t = self.map.getTile(tx, ty) orelse return;
                if (t.isEmpty()) t.region_id = self.selected_region;
                t.flags.solid = true;
                self.map.setTile(tx, ty, t);
            },
            .shadow_occluder_paint => {
                var t = self.map.getTile(tx, ty) orelse return;
                if (t.isEmpty()) t.region_id = self.selected_region;
                t.flags.blocks_light = true;
                self.map.setTile(tx, ty, t);
            },
            .rect => {
                const rw = @max(self.rect_w, 1);
                const rh = @max(self.rect_h, 1);
                self.map.fillRect(tx, ty, rw, rh, .{ .region_id = self.selected_region });
            },
            .flood_fill => {
                try self.floodFill(tx, ty, .{ .region_id = self.selected_region });
            },
        }
        self.dirty = true;
    }

    pub fn floodFill(self: *TilemapEditorState, start_x: u32, start_y: u32, replacement: render2d.Tile) !void {
        const w = self.map.config.width_tiles;
        const h = self.map.config.height_tiles;
        const origin = self.map.getTile(start_x, start_y) orelse return;
        if (origin.region_id == replacement.region_id) return;
        const target_region = origin.region_id;

        const max_fill = std.math.mul(usize, @as(usize, w), @as(usize, h)) catch return error.TilemapTooLarge;
        const visited = try self.gpa.alloc(bool, max_fill);
        defer self.gpa.free(visited);
        @memset(visited, false);

        const Cell = struct { x: u32, y: u32 };
        var stack: std.ArrayList(Cell) = .empty;
        defer stack.deinit(self.gpa);

        const start_idx: usize = @as(usize, start_y) * @as(usize, w) + @as(usize, start_x);
        visited[start_idx] = true;
        try stack.append(self.gpa, .{ .x = start_x, .y = start_y });

        while (stack.pop()) |c| {
            const cur = self.map.getTile(c.x, c.y) orelse continue;
            if (cur.region_id != target_region) continue;
            var next = cur;
            next.region_id = replacement.region_id;
            if (replacement.flags.solid) next.flags.solid = true;
            if (replacement.flags.blocks_light) next.flags.blocks_light = true;
            self.map.setTile(c.x, c.y, next);

            const neighbors = [_]?Cell{
                if (c.x > 0) .{ .x = c.x - 1, .y = c.y } else null,
                if (c.x + 1 < w) .{ .x = c.x + 1, .y = c.y } else null,
                if (c.y > 0) .{ .x = c.x, .y = c.y - 1 } else null,
                if (c.y + 1 < h) .{ .x = c.x, .y = c.y + 1 } else null,
            };
            for (neighbors) |maybe_n| {
                const n = maybe_n orelse continue;
                const n_idx: usize = @as(usize, n.y) * @as(usize, w) + @as(usize, n.x);
                if (visited[n_idx]) continue;
                const nt = self.map.getTile(n.x, n.y) orelse continue;
                if (nt.region_id != target_region) continue;
                visited[n_idx] = true;
                try stack.append(self.gpa, n);
            }
        }
    }

    pub fn serializeSnapshot(self: *const TilemapEditorState, gpa: Allocator) ![]u8 {
        const w = self.map.config.width_tiles;
        const h = self.map.config.height_tiles;
        const cell_count = std.math.mul(usize, @as(usize, w), @as(usize, h)) catch return error.TilemapTooLarge;
        const total = std.math.mul(usize, cell_count, @sizeOf(render2d.Tile)) catch return error.TilemapTooLarge;
        const buf = try gpa.alloc(u8, total);
        var pos: usize = 0;
        for (0..h) |y| {
            for (0..w) |x| {
                const tile = self.map.getTile(@intCast(x), @intCast(y)) orelse render2d.Tile{};
                @memcpy(buf[pos .. pos + @sizeOf(render2d.Tile)], std.mem.asBytes(&tile));
                pos += @sizeOf(render2d.Tile);
            }
        }
        return buf;
    }

    fn applySnapshot(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *TilemapEditorState = @ptrCast(@alignCast(raw));
        const w = self.map.config.width_tiles;
        const h = self.map.config.height_tiles;
        const cell_count = std.math.mul(usize, @as(usize, w), @as(usize, h)) catch return error.TilemapTooLarge;
        const total = std.math.mul(usize, cell_count, @sizeOf(render2d.Tile)) catch return error.TilemapTooLarge;
        if (bytes.len != total) return error.InvalidSnapshot;
        var pos: usize = 0;
        for (0..h) |y| {
            for (0..w) |x| {
                var tile: render2d.Tile = undefined;
                @memcpy(std.mem.asBytes(&tile), bytes[pos .. pos + @sizeOf(render2d.Tile)]);
                self.map.setTile(@intCast(x), @intCast(y), tile);
                pos += @sizeOf(render2d.Tile);
            }
        }
        self.dirty = true;
    }

    pub fn draw(self: *TilemapEditorState, ui_ctx: *ui.UiContext) !void {
        try self.drawWithHistory(ui_ctx, null, 0);
    }

    pub fn drawWithHistory(
        self: *TilemapEditorState,
        ui_ctx: *ui.UiContext,
        history: ?*commands.CommandHistory,
        timestamp_ns: u64,
    ) !void {
        _ = try ui_ctx.openBox(.{
            .layout = .{ .direction = .row, .width = .{ .grow = .{} }, .gap = 4.0, .cross_align = .center },
            .flags = .{ .clip_children = true },
        });
        if (try ui.widgets.segmentedControl(ui_ctx, "tm_tool", &.{ "Brush", "Rect", "Fill", "Erase", "Solid", "Light" }, &self.tool_idx)) {
            self.active_tool = @fromBackingInt(@as(u8, @intCast(@min(self.tool_idx, 5))));
            self.rect_anchor = null;
        }
        ui_ctx.closeBox();

        _ = try ui_ctx.openBox(.{
            .layout = .{ .direction = .row, .width = .{ .grow = .{} }, .gap = 6.0, .cross_align = .center },
            .flags = .{ .clip_children = true },
        });
        _ = try ui.widgets.toggleButton(ui_ctx, "Layer Vis", &self.layer_visible);
        _ = try ui.widgets.toggleButton(ui_ctx, "Occluders", &self.show_occluders);
        ui_ctx.closeBox();

        var reg_i32: i32 = @intCast(self.selected_region);
        if (try ui.widgets.sliderInt(ui_ctx, "Palette Tile ID", &reg_i32, 0, 15)) {
            self.selected_region = @intCast(@max(0, reg_i32));
        }

        // Compact interactive tile grid preview (first 16x10 cells) inside a scroll area
        try ui.widgets.beginScrollArea(ui_ctx, "tm_grid_scroll", .{ .grow = .{} }, .{ .grow = .{} });
        defer ui.widgets.endScrollArea(ui_ctx);

        const gw = @min(self.map.config.width_tiles, 16);
        const gh = @min(self.map.config.height_tiles, 10);
        for (0..gh) |y| {
            _ = try ui_ctx.beginRow(2.0);
            for (0..gw) |x| {
                const ux: u32 = @intCast(x);
                const uy: u32 = @intCast(y);
                const tile = self.map.getTile(ux, uy).?;
                const col: math.Color = if (!self.layer_visible or tile.isEmpty())
                    ui_ctx.theme.bg_input
                else if (self.show_occluders and tile.flags.blocks_light)
                    math.Color.rgba(0.95, 0.45, 0.25, 1.0)
                else if (tile.flags.solid)
                    math.Color.rgba(0.28, 0.80, 0.45, 1.0)
                else
                    math.Color.rgba(0.32, 0.56, 0.92, 1.0);
                const is_anchor = if (self.rect_anchor) |a| (a.x == ux and a.y == uy) else false;
                const cid = ui_ctx.makeId(try ui_ctx.fmtText("tm_{d}_{d}", .{ x, y }));
                const inter = ui_ctx.interactionFor(cid);
                _ = try ui_ctx.leafBox(.{
                    .id = cid,
                    .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = 14.0 } },
                    .paint = .{
                        .bg_color = col,
                        .border_color = if (is_anchor or inter.hovered) ui_ctx.theme.accent else ui_ctx.theme.border_subtle,
                        .border_width = if (is_anchor) 2.0 else 1.0,
                    },
                    .flags = .{ .clickable = true, .draw_background = true, .draw_border = true },
                });
                if (inter.clicked) {
                    if (self.active_tool == .rect) {
                        if (self.rect_anchor) |a| {
                            const before = if (history != null) self.serializeSnapshot(ui_ctx.frame_arena) catch null else null;
                            self.applyRectBetween(a.x, a.y, ux, uy);
                            self.rect_anchor = null;
                            if (history) |h| {
                                if (before) |ob| {
                                    if (self.serializeSnapshot(ui_ctx.frame_arena)) |nb| {
                                        if (commands.DocSnapshotCommand.create(h.gpa, self, applySnapshot, ob, nb, "Paint Tile Rect", 0, timestamp_ns)) |cmd| {
                                            h.pushCommitted(cmd) catch {};
                                        } else |_| {}
                                    } else |_| {}
                                }
                            }
                        } else {
                            self.rect_anchor = .{ .x = ux, .y = uy };
                        }
                    } else {
                        const before = if (history != null) self.serializeSnapshot(ui_ctx.frame_arena) catch null else null;
                        self.applyToolAt(ux, uy) catch {};
                        if (history) |h| {
                            if (before) |ob| {
                                if (self.serializeSnapshot(ui_ctx.frame_arena)) |nb| {
                                    if (commands.DocSnapshotCommand.create(h.gpa, self, applySnapshot, ob, nb, "Paint Tile", 0, timestamp_ns)) |cmd| {
                                        h.pushCommitted(cmd) catch {};
                                    } else |_| {}
                                } else |_| {}
                            }
                        }
                    }
                }
            }
            ui_ctx.endRow();
        }
    }
};
