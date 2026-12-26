//! WYSIWYG `UiCanvas` Visual Document Editor (`.gui`) with editable widget tree,
//! 9-point anchor presets, live themed preview canvas, Gamepad directional focus order
//! metadata, checked node count, and `CommandHistory` undo/redo wiring.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");

pub const UiNodeKind = enum(u8) {
    panel = 0,
    label = 1,
    button = 2,
    image = 3,
    slider = 4,
    progress_bar = 5,
};

pub const AnchorPreset = enum(u8) {
    top_left = 0,
    top_center = 1,
    top_right = 2,
    center_left = 3,
    center = 4,
    center_right = 5,
    bottom_left = 6,
    bottom_center = 7,
    bottom_right = 8,
    stretch = 9,

    pub fn normalizedAnchor(self: AnchorPreset) math.Vec2 {
        return switch (self) {
            .top_left => math.Vec2.init(0.0, 0.0),
            .top_center => math.Vec2.init(0.5, 0.0),
            .top_right => math.Vec2.init(1.0, 0.0),
            .center_left => math.Vec2.init(0.0, 0.5),
            .center => math.Vec2.init(0.5, 0.5),
            .center_right => math.Vec2.init(1.0, 0.5),
            .bottom_left => math.Vec2.init(0.0, 1.0),
            .bottom_center => math.Vec2.init(0.5, 1.0),
            .bottom_right => math.Vec2.init(1.0, 1.0),
            .stretch => math.Vec2.init(0.5, 0.5),
        };
    }
};

pub const CanvasNode = struct {
    name: scene.NameStr = scene.NameStr.fromSlice("Widget"),
    kind: UiNodeKind = .button,
    anchor: AnchorPreset = .center,
    focus_order: u16 = 0,
    size: math.Vec2 = math.Vec2.init(160.0, 36.0),
};

pub const UiCanvasEditorState = struct {
    gpa: Allocator,
    doc_path: scene.PathStr = scene.PathStr.empty,
    nodes: std.ArrayList(CanvasNode) = .empty,
    selected_idx: usize = 0,
    preview_theme: ui.ThemePreset = .obsidian,
    theme_idx: usize = 0,
    anchor_idx: usize = 1,
    show_focus_order: bool = true,
    dirty: bool = false,

    pub fn init(gpa: Allocator) !UiCanvasEditorState {
        var self: UiCanvasEditorState = .{ .gpa = gpa };
        errdefer self.nodes.deinit(gpa);
        try self.nodes.append(gpa, .{ .name = scene.NameStr.fromSlice("Title"), .kind = .label, .anchor = .top_center, .focus_order = 0 });
        try self.nodes.append(gpa, .{ .name = scene.NameStr.fromSlice("PlayButton"), .kind = .button, .anchor = .center, .focus_order = 1 });
        try self.nodes.append(gpa, .{ .name = scene.NameStr.fromSlice("HealthBar"), .kind = .progress_bar, .anchor = .bottom_left, .focus_order = 2 });
        self.anchor_idx = @intFromEnum(self.nodes.items[0].anchor);
        return self;
    }

    pub fn deinit(self: *UiCanvasEditorState) void {
        self.nodes.deinit(self.gpa);
    }

    pub fn addNode(self: *UiCanvasEditorState, name: []const u8, kind: UiNodeKind, anchor: AnchorPreset) !void {
        if (self.nodes.items.len >= std.math.maxInt(u16)) return error.TooManyCanvasNodes;
        const order: u16 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.gpa, .{
            .name = scene.NameStr.fromSlice(name),
            .kind = kind,
            .anchor = anchor,
            .focus_order = order,
        });
        self.selected_idx = self.nodes.items.len - 1;
        self.anchor_idx = @intFromEnum(anchor);
        self.dirty = true;
    }

    fn applyNodesSnapshot(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *UiCanvasEditorState = @ptrCast(@alignCast(raw));
        if (bytes.len % @sizeOf(CanvasNode) != 0) return error.InvalidSnapshot;
        const count = bytes.len / @sizeOf(CanvasNode);
        self.nodes.clearRetainingCapacity();
        if (count > 0) {
            try self.nodes.resize(self.gpa, count);
            @memcpy(std.mem.sliceAsBytes(self.nodes.items), bytes);
        }
        if (self.selected_idx >= self.nodes.items.len and self.nodes.items.len > 0) {
            self.selected_idx = self.nodes.items.len - 1;
        }
        if (self.selected_idx < self.nodes.items.len) {
            self.anchor_idx = @intFromEnum(self.nodes.items[self.selected_idx].anchor);
        }
        self.dirty = true;
    }

    pub fn draw(self: *UiCanvasEditorState, ui_ctx: *ui.UiContext) !void {
        try self.drawWithHistory(ui_ctx, null, 0);
    }

    pub fn drawWithHistory(
        self: *UiCanvasEditorState,
        ui_ctx: *ui.UiContext,
        history: ?*commands.CommandHistory,
        timestamp_ns: u64,
    ) !void {
        _ = try ui_ctx.beginRow(6.0);
        if (try ui.widgets.segmentedControl(ui_ctx, "gui_theme", &.{ "Obsidian", "Light", "Hi-C" }, &self.theme_idx)) {
            self.preview_theme = switch (self.theme_idx) {
                1 => .slate_light,
                2 => .high_contrast,
                else => .obsidian,
            };
        }
        _ = try ui.widgets.toggleButton(ui_ctx, "Focus Order", &self.show_focus_order);
        if ((try ui.widgets.button(ui_ctx, "+ Button", .{})).clicked) {
            const before = if (history != null) ui_ctx.frame_arena.dupe(u8, std.mem.sliceAsBytes(self.nodes.items)) catch null else null;
            self.addNode("Button", .button, .center) catch {};
            if (history) |h| {
                if (before) |ob| {
                    if (commands.DocSnapshotCommand.create(h.gpa, self, applyNodesSnapshot, ob, std.mem.sliceAsBytes(self.nodes.items), "Add UI Node", 0, timestamp_ns)) |cmd| {
                        h.pushCommitted(cmd) catch {};
                    } else |_| {}
                }
            }
        }
        ui_ctx.endRow();

        // Live WYSIWYG preview canvas styled using `self.preview_theme`
        const pt = ui.Theme.fromPreset(self.preview_theme);
        const canvas_w: f32 = 320.0;
        const canvas_h: f32 = 160.0;
        _ = try ui_ctx.openBox(.{
            .id = ui_ctx.makeId("gui_wysiwyg_canvas"),
            .layout = .{ .width = .{ .fixed = canvas_w }, .height = .{ .fixed = canvas_h } },
            .paint = .{
                .bg_color = pt.bg_canvas,
                .border_color = pt.border_strong,
                .border_width = 1.0,
                .corner_radius = ui.style.radiiUniform(pt.corner_sm),
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        for (self.nodes.items, 0..) |*node, i| {
            const anc = node.anchor.normalizedAnchor();
            const nw: f32 = if (node.anchor == .stretch) canvas_w - 16.0 else @min(node.size.x * 0.55, canvas_w - 16.0);
            const nh: f32 = @min(node.size.y * 0.7, 28.0);
            const ox = (canvas_w - nw) * anc.x;
            const oy = (canvas_h - nh) * anc.y;
            const is_sel = i == self.selected_idx;
            const lbl = if (self.show_focus_order)
                try ui_ctx.fmtText("#{d} {s}", .{ node.focus_order, node.name.slice() })
            else
                try ui_ctx.dupeText(node.name.slice());
            _ = try ui_ctx.leafBox(.{
                .id = ui_ctx.makeId(try ui_ctx.fmtText("gui_prev_{d}", .{i})),
                .layout = .{
                    .position_mode = .absolute_parent,
                    .offset = math.Vec2.init(ox, oy),
                    .width = .{ .fixed = nw },
                    .height = .{ .fixed = nh },
                    .padding = ui.Edges.xy(4.0, 2.0),
                },
                .paint = .{
                    .bg_color = switch (node.kind) {
                        .button => pt.accent,
                        .panel => pt.bg_panel,
                        .progress_bar => pt.success,
                        else => pt.bg_elevated,
                    },
                    .border_color = if (is_sel) pt.warning else pt.border_subtle,
                    .border_width = if (is_sel) 2.0 else 1.0,
                    .corner_radius = ui.style.radiiUniform(pt.corner_sm),
                },
                .text = .{
                    .text = lbl,
                    .color = if (node.kind == .button) pt.text_on_accent else pt.text_primary,
                    .font_size = pt.font_size_small,
                    .align_mode = .center,
                },
                .flags = .{ .draw_background = true, .draw_border = true, .draw_text = true },
            });
        }
        ui_ctx.closeBox();

        // Editable widget list + anchor selector
        for (self.nodes.items, 0..) |*node, i| {
            const lbl = if (self.show_focus_order)
                try ui_ctx.fmtText("[#{d}] {s} ({s}) - {s}", .{ node.focus_order, node.name.slice(), @tagName(node.kind), @tagName(node.anchor) })
            else
                try ui_ctx.fmtText("{s} ({s})", .{ node.name.slice(), @tagName(node.kind) });
            if ((try ui.widgets.button(ui_ctx, lbl, .{ .primary = i == self.selected_idx })).clicked) {
                self.selected_idx = i;
                self.anchor_idx = @intFromEnum(node.anchor);
            }
        }

        if (self.selected_idx < self.nodes.items.len) {
            self.anchor_idx = @intFromEnum(self.nodes.items[self.selected_idx].anchor);
            try ui.widgets.separator(ui_ctx, true);
            if (try ui.widgets.dropdown(ui_ctx, "Anchor Preset", &.{
                "TopLeft", "TopCenter", "TopRight", "CenterLeft", "Center",
                "CenterRight", "BottomLeft", "BottomCenter", "BottomRight", "Stretch",
            }, &self.anchor_idx)) {
                const before = if (history != null) ui_ctx.frame_arena.dupe(u8, std.mem.sliceAsBytes(self.nodes.items)) catch null else null;
                self.nodes.items[self.selected_idx].anchor = @fromBackingInt(@as(u8, @intCast(@min(self.anchor_idx, 9))));
                self.dirty = true;
                if (history) |h| {
                    if (before) |ob| {
                        if (commands.DocSnapshotCommand.create(h.gpa, self, applyNodesSnapshot, ob, std.mem.sliceAsBytes(self.nodes.items), "Set UI Anchor", 0, timestamp_ns)) |cmd| {
                            h.pushCommitted(cmd) catch {};
                        } else |_| {}
                    }
                }
            }
        }
    }
};
