//! UUID-backed Asset Browser panel with type filtering, OS drag-drop import,
//! UUID-preserving rename/move, responsive wrapping grid, async thumbnail baking,
//! and document editor launch.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const assets = @import("gamique_assets");
const ui = @import("gamique_ui");
const selection_mod = @import("../selection.zig");

pub const AssetFilterKind = enum(u8) {
    all = 0,
    scene = 1,
    prefab = 2,
    mesh = 3,
    material = 4,
    texture = 5,
    audio = 6,
    tilemap = 7,
    font = 8,
    anim = 9,
    ui_canvas = 10,
};

pub const CachedThumbnail = struct {
    uuid: assets.AssetUuid,
    texture: rhi.TextureHandle = .invalid,
    ready: bool = false,
};

pub const ThumbnailBaker = struct {
    gpa: Allocator,
    entries: std.AutoHashMapUnmanaged(assets.AssetUuid, CachedThumbnail) = .empty,
    max_bakes_per_frame: usize = 2,

    pub fn init(gpa: Allocator) ThumbnailBaker {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ThumbnailBaker, device: *rhi.Device) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| {
            if (e.texture.isValid()) device.destroyTexture(e.texture);
        }
        self.entries.deinit(self.gpa);
    }

    pub fn get(self: *const ThumbnailBaker, uuid: assets.AssetUuid) ?rhi.TextureHandle {
        const entry = self.entries.get(uuid) orelse return null;
        return if (entry.ready and entry.texture.isValid()) entry.texture else null;
    }

    /// Ensures a lightweight procedural color-coded 16x16 preview texture is baked for `uuid`.
    pub fn ensureThumbnail(
        self: *ThumbnailBaker,
        device: *rhi.Device,
        cp: *rhi.CopyPass,
        uuid: assets.AssetUuid,
        tint: [4]u8,
    ) !rhi.TextureHandle {
        if (self.entries.get(uuid)) |existing| return existing.texture;
        const tex = try device.createTexture(.{
            .width = 16,
            .height = 16,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "editor.asset_thumb",
        });
        errdefer device.destroyTexture(tex);
        var px: [16 * 16 * 4]u8 = undefined;
        for (0..16) |y| {
            for (0..16) |x| {
                const i = (y * 16 + x) * 4;
                const border = x == 0 or y == 0 or x == 15 or y == 15;
                px[i + 0] = if (border) tint[0] / 2 else tint[0];
                px[i + 1] = if (border) tint[1] / 2 else tint[1];
                px[i + 2] = if (border) tint[2] / 2 else tint[2];
                px[i + 3] = 255;
            }
        }
        try cp.uploadTexture(tex, .{ .width = 16, .height = 16 }, &px);
        try self.entries.put(self.gpa, uuid, .{ .uuid = uuid, .texture = tex, .ready = true });
        return tex;
    }
};

pub const AssetOpenCallback = *const fn (user_ctx: *anyopaque, path: []const u8, uuid: assets.AssetUuid) void;

pub const AssetBrowserState = struct {
    gpa: Allocator,
    search_buf: std.ArrayList(u8) = .empty,
    filter_kind: AssetFilterKind = .all,
    card_size: f32 = 88.0,
    thumbnails: ThumbnailBaker,
    on_open_asset: ?AssetOpenCallback = null,

    pub fn init(gpa: Allocator) AssetBrowserState {
        return .{
            .gpa = gpa,
            .thumbnails = ThumbnailBaker.init(gpa),
        };
    }

    pub fn deinit(self: *AssetBrowserState, device: *rhi.Device) void {
        self.thumbnails.deinit(device);
        self.search_buf.deinit(self.gpa);
    }

    pub fn matchesFilter(path: []const u8, filter: AssetFilterKind) bool {
        if (filter == .all) return true;
        const ext = std.fs.path.extension(path);
        return switch (filter) {
            .all => true,
            .scene => std.ascii.eqlIgnoreCase(ext, ".gscene"),
            .prefab => std.ascii.eqlIgnoreCase(ext, ".gprefab"),
            .mesh => std.ascii.eqlIgnoreCase(ext, ".glb") or std.ascii.eqlIgnoreCase(ext, ".gltf"),
            .material => std.ascii.eqlIgnoreCase(ext, ".gmat"),
            .texture => std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".hdr") or std.ascii.eqlIgnoreCase(ext, ".ktx2"),
            .audio => std.ascii.eqlIgnoreCase(ext, ".wav") or std.ascii.eqlIgnoreCase(ext, ".flac") or std.ascii.eqlIgnoreCase(ext, ".ogg"),
            .tilemap => std.ascii.eqlIgnoreCase(ext, ".gtilemap"),
            .font => std.ascii.eqlIgnoreCase(ext, ".ttf") or std.ascii.eqlIgnoreCase(ext, ".otf"),
            .anim => std.ascii.eqlIgnoreCase(ext, ".ganim"),
            .ui_canvas => std.ascii.eqlIgnoreCase(ext, ".gui"),
        };
    }

    pub fn assetBadgeColor(path: []const u8) math.Color {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".gscene")) return math.Color.rgba(0.25, 0.58, 0.95, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".gprefab")) return math.Color.rgba(0.22, 0.72, 0.52, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".gmat")) return math.Color.rgba(0.86, 0.45, 0.25, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".gtilemap")) return math.Color.rgba(0.55, 0.42, 0.92, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".ganim")) return math.Color.rgba(0.88, 0.30, 0.62, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".gui")) return math.Color.rgba(0.28, 0.75, 0.85, 1.0);
        if (std.ascii.eqlIgnoreCase(ext, ".glb") or std.ascii.eqlIgnoreCase(ext, ".gltf")) return math.Color.rgba(0.85, 0.65, 0.22, 1.0);
        return math.Color.rgba(0.45, 0.48, 0.55, 1.0);
    }

    /// Incrementally bakes up to `thumbnails.max_bakes_per_frame` missing thumbnails during an upload CopyPass.
    pub fn bakePending(
        self: *AssetBrowserState,
        device: *rhi.Device,
        cp: *rhi.CopyPass,
        asset_db: *const assets.AssetDatabase,
    ) !usize {
        var baked: usize = 0;
        const limit = @max(self.thumbnails.max_bakes_per_frame, 1);
        for (asset_db.records.items) |rec| {
            if (baked >= limit) break;
            if (self.thumbnails.entries.contains(rec.uuid)) continue;
            const c = assetBadgeColor(rec.path);
            const tint = [4]u8{
                @intFromFloat(std.math.clamp(c.r, 0.0, 1.0) * 255.0),
                @intFromFloat(std.math.clamp(c.g, 0.0, 1.0) * 255.0),
                @intFromFloat(std.math.clamp(c.b, 0.0, 1.0) * 255.0),
                255,
            };
            _ = try self.thumbnails.ensureThumbnail(device, cp, rec.uuid, tint);
            baked += 1;
        }
        return baked;
    }

    /// Renames or moves an asset inside `AssetDatabase` while preserving its `AssetUuid`.
    pub fn moveAssetUuidSafe(db: *assets.AssetDatabase, old_path: []const u8, new_path: []const u8) !bool {
        return db.moveAsset(old_path, new_path);
    }

    pub fn draw(
        self: *AssetBrowserState,
        ui_ctx: *ui.UiContext,
        asset_db: *assets.AssetDatabase,
        selection: *selection_mod.SelectionManager,
        user_ctx: *anyopaque,
    ) !void {
        // Top search & filter bar
        const t = &ui_ctx.theme;
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .gap = 6.0,
                .cross_align = .center,
            },
            .flags = .{ .clip_children = true },
        });
        _ = try ui.widgets.searchBoxWithAllocator(ui_ctx, "ab_search", &self.search_buf, self.gpa, "Search assets...");
        var f_idx: usize = @intFromEnum(self.filter_kind);
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "ab_filter", &.{
            "All", "Scene", "Prefab", "Mesh", "Material", "Texture", "Audio", "Tilemap", "Font", "Anim", "UI",
        }, &f_idx, .{ .fixed = 96.0 })) {
            self.filter_kind = @fromBackingInt(@as(u8, @intCast(@min(f_idx, 10))));
        }
        _ = try ui_ctx.openBox(.{
            .layout = .{ .width = .{ .fixed = 92.0 }, .cross_align = .center },
            .flags = .{ .clip_children = true },
        });
        _ = try ui.widgets.sliderFloat(ui_ctx, "ab_zoom", &self.card_size, 68.0, 140.0);
        ui_ctx.closeBox();
        const cnt_lbl = try ui_ctx.fmtText("{d} items", .{asset_db.records.items.len});
        try ui.widgets.label(ui_ctx, cnt_lbl, .{ .variant = .small, .color = t.text_secondary });
        ui_ctx.closeBox();

        // Register a real enclosing OS file drop target box around the asset grid.
        const root_id = ui_ctx.makeId("ab_drop_area");
        const area_rect = if (ui_ctx.retained.getConst(root_id)) |rs| rs.last_rect else math.Rect{};
        _ = try ui_ctx.openBox(.{
            .id = root_id,
            .layout = .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .height = .{ .grow = .{} },
            },
            .flags = .{ .drop_target = true, .clip_children = true },
        });
        defer ui_ctx.closeBox();

        // Accept external OS file drops directly onto the browser (even if hovering over a child card).
        const os_drop_hit = ui_ctx.router.acceptDragDrop("os.file_path", root_id) orelse blk: {
            if (ui_ctx.router.drag_drop.active and
                ui_ctx.router.drag_drop.is_os_drop and
                std.mem.eql(u8, ui_ctx.router.drag_drop.tag(), "os.file_path") and
                ui.style.rectContainsStrict(area_rect, ui_ctx.router.mouse_pos))
            {
                const copy = ui_ctx.router.drag_drop;
                ui_ctx.router.drag_drop.clear();
                ui_ctx.router.drag_drop_delivered = true;
                break :blk copy;
            }
            break :blk null;
        };
        if (os_drop_hit) |payload| {
            const p = payload.data();
            if (p.len > 0) {
                const uid = assets.AssetUuid.fromPathHash(p);
                _ = asset_db.registerOrUpdate(p, .{
                    .uuid = uid,
                    .importer = assets.ImporterKind.inferFromPath(p),
                }) catch {};
            }
        }

        // Collect matching records into frame arena for responsive virtualized multi-column grid.
        const q = std.mem.trim(u8, self.search_buf.items, " \t");
        var matched: std.ArrayList(usize) = .empty;
        for (asset_db.records.items, 0..) |rec, idx| {
            if (!matchesFilter(rec.path, self.filter_kind)) continue;
            if (q.len > 0 and !containsInsensitive(rec.path, q)) continue;
            try matched.append(ui_ctx.frame_arena, idx);
        }

        if (matched.items.len == 0) {
            try ui.widgets.label(ui_ctx, "No matching assets in project database.", .{ .variant = .secondary });
            return;
        }

        const gap: f32 = 8.0;
        const avail_w: f32 = @max(if (area_rect.w > 16.0) area_rect.w - 16.0 else ui_ctx.logical_w - 40.0, self.card_size);
        const col_stride = self.card_size + gap;
        const cols: usize = @max(1, @as(usize, @intFromFloat(@floor((avail_w + gap) / @max(col_stride, 1.0)))));
        const row_h = self.card_size + 18.0 + gap;
        const total_rows = (matched.items.len + cols - 1) / cols;

        const vw = try ui.widgets.beginVirtualList(ui_ctx, "ab_vgrid", total_rows, row_h, .{ .grow = .{} });
        for (vw.first_index..vw.end_index) |row_idx| {
            _ = try ui_ctx.beginRow(gap);
            const row_start = row_idx * cols;
            const row_end = @min(row_start + cols, matched.items.len);
            for (matched.items[row_start..row_end]) |rec_idx| {
                const rec = asset_db.records.items[rec_idx];
                const base = std.fs.path.basename(rec.path);
                const is_sel = selection.selected_asset_uuid.eql(rec.uuid);
                const card_id = ui_ctx.makeId(try ui_ctx.fmtText("asset_card_{s}", .{rec.path}));
                const inter = ui_ctx.interactionFor(card_id);
                if (inter.clicked) {
                    selection.clearEntities();
                    selection.selectAsset(rec.uuid, rec.path);
                }
                if (inter.double_clicked) {
                    if (self.on_open_asset) |cb| cb(user_ctx, rec.path, rec.uuid);
                }
                if (inter.dragging) {
                    ui_ctx.router.beginDragDrop("editor.asset", rec.path, base, card_id);
                }

                const type_col = assetBadgeColor(rec.path);
                const ext_txt = std.fs.path.extension(rec.path);
                const card_h = self.card_size + 22.0;

                _ = try ui_ctx.openBox(.{
                    .id = card_id,
                    .layout = .{
                        .direction = .column,
                        .width = .{ .fixed = self.card_size },
                        .height = .{ .fixed = card_h },
                        .padding = ui.Edges.all(0.0),
                        .gap = 0.0,
                        .cross_align = .stretch,
                    },
                    .paint = .{
                        .bg_color = if (is_sel) t.accent_muted else if (inter.hovered) t.bg_hover else t.bg_elevated,
                        .border_color = if (is_sel) t.accent else if (inter.hovered) t.border_strong else t.border_subtle,
                        .border_width = 1.0,
                        .corner_radius = ui.style.radiiUniform(t.corner_sm),
                    },
                    .cursor_shape = .pointer,
                    .flags = .{ .clickable = true, .draggable = true, .clip_children = true, .draw_background = true, .draw_border = true },
                });

                // Thumbnail area with overlaid extension pill
                const thumb_h = @max(36.0, self.card_size - 6.0);
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .column,
                        .width = .{ .grow = .{} },
                        .height = .{ .fixed = thumb_h },
                        .main_align = .center,
                        .cross_align = .center,
                    },
                    .paint = .{
                        .bg_color = t.bg_input,
                        .corner_radius = .{ t.corner_sm, t.corner_sm, 0.0, 0.0 },
                    },
                    .flags = .{ .draw_background = true, .clip_children = true, .pass_through = true },
                });
                const thumb = self.thumbnails.get(rec.uuid) orelse rhi.TextureHandle.invalid;
                if (thumb.isValid()) {
                    try ui.widgets.image(ui_ctx, thumb, self.card_size - 2.0, thumb_h, .{ 0, 0, 1, 1 });
                }
                _ = try ui_ctx.leafBox(.{
                    .layout = .{
                        .position_mode = .absolute_parent,
                        .anchor = math.Vec2.init(0.5, 0.5),
                        .pivot = math.Vec2.init(0.5, 0.5),
                        .width = .{ .fit_content = .{ .max = self.card_size - 10.0 } },
                        .height = .{ .fixed = 20.0 },
                        .padding = ui.Edges.xy(7.0, 1.0),
                    },
                    .paint = .{
                        .bg_color = math.Color.rgba(t.bg_canvas.r, t.bg_canvas.g, t.bg_canvas.b, 0.72),
                        .corner_radius = ui.style.radiiUniform(4.0),
                    },
                    .text = .{
                        .text = if (ext_txt.len > 0) ext_txt else "FILE",
                        .color = math.Color.white,
                        .font_size = t.font_size_small,
                        .font_slot = .mono,
                        .align_mode = .center,
                        .overflow = .ellipsis,
                    },
                    .flags = .{ .draw_background = true, .draw_text = true, .pass_through = true, .clip_children = true },
                });
                ui_ctx.closeBox();

                // UE5-style color-coded asset type stripe
                _ = try ui_ctx.leafBox(.{
                    .layout = .{ .width = .{ .grow = .{} }, .height = .{ .fixed = 2.0 } },
                    .paint = .{ .bg_color = type_col },
                    .flags = .{ .draw_background = true, .pass_through = true },
                });

                // Ellipsis-truncated filename footer
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .row,
                        .width = .{ .grow = .{} },
                        .height = .{ .fixed = 24.0 },
                        .padding = ui.Edges.xy(5.0, 2.0),
                        .cross_align = .center,
                    },
                    .flags = .{ .clip_children = true, .pass_through = true },
                });
                try ui.widgets.label(ui_ctx, base, .{
                    .variant = .small,
                    .color = if (is_sel) t.text_primary else t.text_secondary,
                    .align_mode = .center,
                    .overflow = .ellipsis,
                });
                ui_ctx.closeBox();
                ui_ctx.closeBox();

                if (inter.hovered) {
                    try ui.widgets.tooltip(ui_ctx, rec.path);
                }
            }
            ui_ctx.endRow();
        }
        try ui.widgets.endVirtualList(ui_ctx, vw);
    }
};

fn containsInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}
