//! Container & data widgets: ScrollArea, VirtualList, TreeNode, Table,
//! CollapsingHeader, TabBar, Splitter, and Modal.

const std = @import("std");
const math = @import("gamique_math");
const id_mod = @import("../id.zig");
const style_mod = @import("../style.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;

pub fn beginScrollArea(ui: *UiContext, raw_label: []const u8, width: style_mod.SizeSpec, height: style_mod.SizeSpec) !void {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const scroll_box = try ui.openBox(.{
        .id = id,
        .layout = .{
            .direction = .column,
            .width = width,
            .height = height,
            .overflow_y = .scroll,
            .padding = style_mod.Edges{ .top = 2.0, .right = t.scrollbar_width + 4.0, .bottom = 2.0, .left = 2.0 },
            .gap = 2.0,
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{
            .scrollable_y = true,
            .clip_children = true,
            .draw_background = true,
            .draw_border = true,
        },
    });
    _ = scroll_box;

    const max_scroll_y = st.max_scroll.y;
    const last_rect = st.last_rect;

    // Handle drag-to-scroll up front so children (including VirtualList) see updated scroll.y this frame.
    if (max_scroll_y > 1.0 and last_rect.h > 8.0) {
        const view_h = last_rect.h;
        const content_h = view_h + max_scroll_y;
        const thumb_h = @max(20.0, view_h * (view_h / @max(content_h, 1.0)));
        const track_h = @max(1.0, view_h - thumb_h);
        const sb_id = id_mod.UiId.hash(id, "##vscroll");
        const sb_st = try ui.retainedState(sb_id);
        const sb_inter = ui.router.interactionFor(sb_id, sb_st.last_rect, .{ .clickable = true, .draggable = true });
        if (sb_inter.dragging) {
            if (ui.retained.get(id)) |parent_st| {
                parent_st.scroll.y = std.math.clamp(parent_st.scroll.y + sb_inter.drag_delta.y * (max_scroll_y / track_h), 0.0, parent_st.max_scroll.y);
            }
        }
    }
}

pub fn endScrollArea(ui: *UiContext) void {
    const scroll_box = ui.currentParent();
    if (scroll_box != style_mod.null_box and scroll_box < ui.boxes.items.len) {
        const id = ui.boxes.items[scroll_box].id;
        if (id.isValid()) {
            if (ui.retained.get(id)) |st| {
                const max_scroll_y = st.max_scroll.y;
                const last_rect = st.last_rect;
                const cur_scroll_y = st.scroll.y;
                if (max_scroll_y > 1.0 and last_rect.h > 8.0) {
                    const t = &ui.theme;
                    const view_h = last_rect.h;
                    const content_h = view_h + max_scroll_y;
                    const thumb_h = @max(20.0, view_h * (view_h / @max(content_h, 1.0)));
                    const track_h = @max(1.0, view_h - thumb_h);
                    const frac = std.math.clamp(cur_scroll_y / max_scroll_y, 0.0, 1.0);
                    const sb_id = id_mod.UiId.hash(id, "##vscroll");
                    const sb_inter = ui.router.interactionFor(sb_id, if (ui.retained.getConst(sb_id)) |s| s.last_rect else .{}, .{ .clickable = true, .draggable = true });
                    // Emit a real child box so InputRouter registers hit records for hover/drag!
                    _ = ui.leafBox(.{
                        .id = sb_id,
                        .layout = .{
                            .position_mode = .absolute_parent,
                            .anchor = math.Vec2.init(1.0, 0.0),
                            .pivot = math.Vec2.init(1.0, 0.0),
                            .offset = math.Vec2.init(-2.0, frac * track_h),
                            .width = .{ .fixed = t.scrollbar_width },
                            .height = .{ .fixed = thumb_h },
                            .z_layer = ui.boxes.items[scroll_box].layout.z_layer +| 2,
                        },
                        .paint = .{
                            .bg_color = if (sb_inter.hovered or sb_inter.pressed) t.accent else t.border_strong,
                            .corner_radius = style_mod.radiiUniform(t.scrollbar_width * 0.5),
                        },
                        .cursor_shape = .pointer,
                        .flags = .{
                            .clickable = true,
                            .draggable = true,
                            .draw_background = true,
                        },
                    }) catch {};
                }
            }
        }
    }
    ui.closeBox();
}

pub const VirtualWindow = struct {
    first_index: usize,
    end_index: usize,
    row_height: f32,
    total_count: usize,
};

/// Computes the visible row range for a `VirtualList` (enabling 100,000+ rows at O(visible) cost).
/// Call `beginVirtualList`, loop `win.first_index..win.end_index`, then call `endVirtualList(win)`.
pub fn beginVirtualList(
    ui: *UiContext,
    raw_label: []const u8,
    total_count: usize,
    row_height: f32,
    height_spec: style_mod.SizeSpec,
) !VirtualWindow {
    const id = ui.makeId(raw_label);
    try beginScrollArea(ui, raw_label, .{ .grow = .{} }, height_spec);
    const st = ui.retained.getConst(id);

    const rh = @max(row_height, 8.0);
    const default_h: f32 = switch (height_spec) {
        .fixed => |h| h,
        else => 320.0,
    };
    const view_h = if (st != null and st.?.last_rect.h > 0.0) st.?.last_rect.h else default_h;
    const scroll_y = if (st) |s| s.scroll.y else 0.0;
    const first_raw: usize = @intFromFloat(@max(0.0, @floor(scroll_y / rh)));
    const visible_count: usize = @intFromFloat(@ceil(view_h / rh) + 2.0);
    const first_idx = @min(first_raw, total_count);
    const end_idx = @min(first_idx + visible_count, total_count);

    // Top spacer
    if (first_idx > 0) {
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .grow = .{} }, .height = .{ .fixed = @as(f32, @floatFromInt(first_idx)) * rh } },
        });
    }
    return .{
        .first_index = first_idx,
        .end_index = end_idx,
        .row_height = rh,
        .total_count = total_count,
    };
}

pub fn endVirtualList(ui: *UiContext, win: VirtualWindow) !void {
    if (win.end_index < win.total_count) {
        const rem = win.total_count - win.end_index;
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .grow = .{} }, .height = .{ .fixed = @as(f32, @floatFromInt(rem)) * win.row_height } },
        });
    }
    endScrollArea(ui);
}

pub fn collapsingHeader(ui: *UiContext, raw_label: []const u8, default_open: bool) !bool {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const existed = ui.retained.getConst(id) != null;
    const st = try ui.retainedState(id);
    if (!existed) st.expanded = default_open;

    const inter = ui.router.interactionFor(id, st.last_rect, .{ .clickable = true, .focusable = true });
    if (inter.clicked) st.expanded = !st.expanded;

    const owned = try ui.dupeText(parsed.display);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{} },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(8.0, 2.0),
            .gap = 6.0,
        },
        .paint = .{
            .bg_color = if (inter.hovered) t.bg_hover else t.bg_elevated,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = if (st.expanded) .{ t.corner_sm, t.corner_sm, 0.0, 0.0 } else style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = owned,
            .color = t.text_primary,
            .font_size = t.font_size_body,
            .font_slot = .heading,
            .overflow = .ellipsis,
        },
        .icon = if (st.expanded) .chevron_down else .chevron_right,
        .icon_size = 11.0,
        .icon_color = if (st.expanded) t.accent else t.text_secondary,
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_border = true, .draw_text = true, .draw_icon = true },
    });
    return st.expanded;
}

pub fn treeNode(
    ui: *UiContext,
    raw_label: []const u8,
    depth: u32,
    has_children: bool,
    selected: bool,
    default_open: bool,
) !struct { open: bool, clicked: bool } {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const existed = ui.retained.getConst(id) != null;
    const st = try ui.retainedState(id);
    if (!existed) st.expanded = default_open;

    const inter = ui.router.interactionFor(id, st.last_rect, .{ .clickable = true, .focusable = true, .draggable = true, .drop_target = true });
    if (inter.clicked and has_children) st.expanded = !st.expanded;

    const owned = try ui.dupeText(parsed.display);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 22.0 },
            .padding = style_mod.Edges{ .top = 2.0, .right = 6.0, .bottom = 2.0, .left = 6.0 + @as(f32, @floatFromInt(depth)) * 14.0 },
            .gap = 5.0,
        },
        .paint = .{
            .bg_color = if (selected) t.bg_selected else if (inter.hovered) t.bg_hover else math.Color.transparent,
            .corner_radius = style_mod.radiiUniform(3.0),
        },
        .text = .{
            .text = owned,
            .color = if (selected) t.text_on_accent else t.text_primary,
            .font_size = t.font_size_body,
            .overflow = .ellipsis,
        },
        .icon = if (has_children) (if (st.expanded) .chevron_down else .chevron_right) else .file,
        .icon_size = 11.0,
        .icon_color = if (selected) t.text_on_accent else t.text_secondary,
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .focusable = true, .draggable = true, .drop_target = true, .clip_children = true, .draw_background = true, .draw_text = true, .draw_icon = true },
    });
    return .{ .open = st.expanded, .clicked = inter.clicked };
}

pub fn tabBar(ui: *UiContext, raw_label: []const u8, tabs: []const []const u8, active_idx: *usize) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    const t = &ui.theme;
    var changed = false;

    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 28.0 },
            .padding = style_mod.Edges{ .top = 2.0, .right = 4.0, .bottom = 0.0, .left = 4.0 },
            .gap = 2.0,
        },
        .paint = .{
            .bg_color = t.bg_header,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
    });
    defer ui.closeBox();

    for (tabs, 0..) |tab_name, i| {
        const id = ui.makeId(tab_name);
        const is_active = (active_idx.* == i);
        const st = ui.retained.getConst(id);
        const inter = ui.router.interactionFor(id, if (st) |s| s.last_rect else .{}, .{ .clickable = true, .focusable = true });
        if (inter.clicked and !is_active) {
            active_idx.* = i;
            changed = true;
        }
        const owned = try ui.dupeText(tab_name);
        const tab_box = try ui.openBox(.{
            .id = id,
            .layout = .{
                .width = .{ .fit_content = .{ .min = 72.0 } },
                .height = .{ .fixed = 26.0 },
                .padding = style_mod.Edges.xy(12.0, 2.0),
            },
            .paint = .{
                .bg_color = if (is_active) t.bg_panel else if (inter.hovered) t.bg_hover else math.Color.transparent,
                .corner_radius = .{ t.corner_sm, t.corner_sm, 0.0, 0.0 },
            },
            .text = .{
                .text = owned,
                .color = if (is_active) t.text_primary else t.text_secondary,
                .font_size = t.font_size_small,
                .font_slot = if (is_active) .heading else .body,
                .align_mode = .center,
                .overflow = .ellipsis,
            },
            .cursor_shape = .pointer,
            .flags = .{ .clickable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_text = true },
        });
        ui.closeBox();
        if (is_active) {
            try ui.addOverlayRect(.{
                .box_idx = tab_box,
                .z_layer = 1,
                .rect_rel = math.Rect.init(0.0, 0.0, 1.0, 2.0),
                .color = t.accent,
                .normalized_x = true,
            });
        }
    }
    return changed;
}

pub fn splitter(ui: *UiContext, raw_label: []const u8, horizontal: bool, ratio: *f32, total_extent: f32) !bool {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const inter = ui.router.interactionFor(id, st.last_rect, .{ .clickable = true, .draggable = true });
    var changed = false;
    if (inter.dragging and total_extent > 1.0) {
        const delta = if (horizontal) inter.drag_delta.x else inter.drag_delta.y;
        const next = std.math.clamp(ratio.* + delta / total_extent, 0.1, 0.9);
        if (@abs(next - ratio.*) > 1e-5) {
            ratio.* = next;
            st.splitter_ratio = next;
            changed = true;
        }
    }
    _ = try ui.leafBox(.{
        .id = id,
        .layout = if (horizontal) .{
            .width = .{ .fixed = 4.0 },
            .height = .{ .grow = .{} },
        } else .{
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 4.0 },
        },
        .paint = .{
            .bg_color = if (inter.hovered or inter.pressed) t.accent else t.bg_canvas,
        },
        .cursor_shape = if (horizontal) .resize_ew else .resize_ns,
        .flags = .{ .clickable = true, .draggable = true, .draw_background = true },
    });
    return changed;
}

pub const TableState = struct {
    sort_col: usize = 0,
    sort_asc: bool = true,
};

pub fn tableHeader(ui: *UiContext, raw_label: []const u8, columns: []const []const u8, col_widths: []f32, sort_state: *TableState) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    const t = &ui.theme;
    var sort_changed = false;

    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 26.0 },
            .gap = 1.0,
        },
        .paint = .{ .bg_color = t.bg_panel, .border_color = t.border_subtle, .border_width = t.border_width },
        .flags = .{ .draw_background = true, .draw_border = true },
    });
    defer ui.endRow();

    for (columns, 0..) |col_name, ci| {
        const cid = ui.makeId(col_name);
        const cst = ui.retained.getConst(cid);
        const inter = ui.router.interactionFor(cid, if (cst) |s| s.last_rect else .{}, .{ .clickable = true });
        if (inter.clicked) {
            if (sort_state.sort_col == ci) {
                sort_state.sort_asc = !sort_state.sort_asc;
            } else {
                sort_state.sort_col = ci;
                sort_state.sort_asc = true;
            }
            sort_changed = true;
        }
        const cw = if (ci < col_widths.len) col_widths[ci] else 120.0;
        const txt = try ui.dupeText(col_name);
        _ = try ui.leafBox(.{
            .id = cid,
            .layout = .{
                .width = if (ci + 1 == columns.len) .{ .grow = .{ .min = 60.0 } } else .{ .fixed = cw },
                .height = .{ .fixed = 24.0 },
                .padding = style_mod.Edges.xy(8.0, 2.0),
            },
            .paint = .{ .bg_color = if (inter.hovered) t.bg_hover else t.bg_elevated },
            .text = .{ .text = txt, .color = t.text_primary, .font_size = t.font_size_small, .font_slot = .heading, .overflow = .ellipsis },
            .icon = if (sort_state.sort_col == ci) (if (sort_state.sort_asc) .arrow_up else .arrow_down) else .none,
            .icon_size = 10.0,
            .icon_color = t.accent,
            .icon_trailing = true,
            .cursor_shape = .pointer,
            .flags = .{ .clickable = true, .clip_children = true, .draw_background = true, .draw_text = true, .draw_icon = sort_state.sort_col == ci },
        });
        if (ci < col_widths.len and ci + 1 < columns.len) {
            const rid = id_mod.UiId.hashIndex(cid, 999);
            const rst = ui.retained.getConst(rid);
            const r_inter = ui.router.interactionFor(rid, if (rst) |s| s.last_rect else .{}, .{ .clickable = true, .draggable = true });
            if (r_inter.dragging) {
                col_widths[ci] = @max(48.0, col_widths[ci] + r_inter.drag_delta.x);
            }
            _ = try ui.leafBox(.{
                .id = rid,
                .layout = .{ .width = .{ .fixed = 4.0 }, .height = .{ .fixed = 24.0 } },
                .paint = .{ .bg_color = if (r_inter.hovered or r_inter.pressed) t.accent else t.border_subtle },
                .cursor_shape = .resize_ew,
                .flags = .{ .clickable = true, .draggable = true, .draw_background = true },
            });
        }
    }
    return sort_changed;
}

pub fn beginModal(ui: *UiContext, raw_label: []const u8, open: *bool, width: f32, height: f32) !bool {
    if (!open.*) return false;
    const t = &ui.theme;
    const id = ui.makeId(raw_label);

    // Full-screen modal backdrop blocking all input below ZLayer.modal
    _ = try ui.openBox(.{
        .id = id_mod.UiId.hash(id, "##backdrop"),
        .layout = .{
            .position_mode = .overlay_root,
            .width = .{ .percent = 1.0 },
            .height = .{ .percent = 1.0 },
            .main_align = .center,
            .cross_align = .center,
            .z_layer = style_mod.ZLayer.modal,
        },
        .paint = .{ .bg_color = t.modal_backdrop },
        .flags = .{ .clickable = true, .is_modal = true, .draw_background = true },
    });

    _ = try ui.openBox(.{
        .id = id,
        .layout = .{
            .direction = .column,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .padding = style_mod.Edges.all(t.panel_padding + 4.0),
            .gap = 8.0,
            .z_layer = style_mod.ZLayer.modal,
        },
        .paint = .{
            .bg_color = t.bg_elevated,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_lg),
            .shadow_color = t.shadow_color,
            .shadow_blur = 20.0,
            .shadow_offset = math.Vec2.init(0, 8),
        },
        .flags = .{ .clickable = true, .is_modal = true, .draw_background = true, .draw_border = true },
    });

    return true;
}

pub fn endModal(ui: *UiContext) void {
    ui.closeBox(); // dialog box
    ui.closeBox(); // backdrop
}
