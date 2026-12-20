//! Text & Selection widgets: TextInput, SearchBox, Dropdown/Combo, PopupMenu, MenuBar, ContextMenu.

const std = @import("std");
const math = @import("gamique_math");
const id_mod = @import("../id.zig");
const style_mod = @import("../style.zig");
const text_edit_mod = @import("../text_edit.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;

pub const TextInputOptions = struct {
    placeholder: []const u8 = "",
    multiline: bool = false,
    width: style_mod.SizeSpec = .{ .grow = .{ .min = 120.0 } },
    height: ?f32 = null,
};

pub fn textInput(ui: *UiContext, raw_label: []const u8, external_buf: ?*std.ArrayList(u8), opts: TextInputOptions) !bool {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    if (st.text_edit == null) st.text_edit = .{};
    const te = &st.text_edit.?;

    if (external_buf) |eb| {
        if (!ui.router.text_focus_active or ui.router.focused_id != id) {
            try te.setText(ui.gpa, eb.items);
        }
    }

    const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true };
    const inter = ui.router.interactionFor(id, st.last_rect, flags);
    var changed = false;

    if (inter.focused) {
        if (inter.double_clicked) {
            te.selectWordAt(te.cursor);
        } else if (inter.triple_clicked) {
            te.selectLineAt(te.cursor);
        }
        changed = try te.processInput(ui.gpa, ui.input, ui.window, opts.multiline, ui.dt);
        if (changed) {
            if (external_buf) |eb| {
                eb.clearRetainingCapacity();
                try eb.appendSlice(ui.gpa, te.slice());
            }
        }
        ui.router.requestTextInput(.{
            .x = @intFromFloat(st.last_rect.x),
            .y = @intFromFloat(st.last_rect.y),
            .width = @intFromFloat(@max(st.last_rect.w, 16.0)),
            .height = @intFromFloat(@max(st.last_rect.h, 16.0)),
        });
    }

    const h = opts.height orelse if (opts.multiline) 84.0 else t.row_height;
    const is_empty = te.slice().len == 0 and te.ime_preedit.items.len == 0;
    const display_src = if (is_empty) opts.placeholder else te.slice();
    const display = try ui.dupeText(display_src);

    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = opts.width,
            .height = .{ .fixed = h },
            .padding = style_mod.Edges.xy(8.0, 4.0),
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = if (inter.focused) t.accent else if (inter.hovered) t.border_strong else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = display,
            .color = if (is_empty) t.text_disabled else t.text_primary,
            .font_size = t.font_size_body,
            .font_slot = .body,
            .wrap = if (opts.multiline) .word else .none,
        },
        .cursor_shape = .text,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .clip_children = true,
            .draw_background = true,
            .draw_border = true,
            .draw_text = display.len > 0,
        },
    });

    // Draw selection highlight and blinking caret
    if (inter.focused) {
        if (te.hasSelection()) {
            const sr = te.selectionRange();
            const x0 = ui.fonts.measureSingleLine(te.slice()[0..sr.start], 0, t.font_size_body, false);
            const x1 = ui.fonts.measureSingleLine(te.slice()[0..sr.end], 0, t.font_size_body, false);
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = style_mod.ZLayer.base,
                .rect_rel = math.Rect.init(8.0 + x0, 5.0, @max(2.0, x1 - x0), t.font_size_body + 3.0),
                .color = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, 0.35),
            });
        }
        if (te.caretVisible()) {
            const cx = ui.fonts.measureSingleLine(te.slice()[0..te.cursor], 0, t.font_size_body, false);
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = style_mod.ZLayer.base + 1,
                .rect_rel = math.Rect.init(8.0 + cx, 5.0, 1.5, t.font_size_body + 3.0),
                .color = t.text_primary,
            });
        }
    }

    return changed;
}

pub fn searchBox(ui: *UiContext, raw_label: []const u8, buf: *std.ArrayList(u8), placeholder: []const u8) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    const t = &ui.theme;
    var changed = false;

    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{ .min = 140.0 } },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(6.0, 0.0),
            .gap = 4.0,
            .cross_align = .center,
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .draw_background = true, .draw_border = true },
    });
    defer ui.endRow();

    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 16.0 }, .height = .{ .fixed = 16.0 } },
        .icon = .search,
        .icon_size = 14.0,
        .icon_color = t.text_secondary,
        .flags = .{ .draw_icon = true, .pass_through = true },
    });

    if (try textInput(ui, "input", buf, .{ .placeholder = placeholder, .height = t.row_height - 2.0 })) {
        changed = true;
    }

    if (buf.items.len > 0) {
        const clear_id = ui.makeId("clear");
        const cst = ui.retained.getConst(clear_id);
        const inter = ui.router.interactionFor(clear_id, if (cst) |s| s.last_rect else .{}, .{ .clickable = true });
        if (inter.clicked) {
            buf.clearRetainingCapacity();
            changed = true;
        }
        _ = try ui.leafBox(.{
            .id = clear_id,
            .layout = .{ .width = .{ .fixed = 18.0 }, .height = .{ .fixed = 18.0 } },
            .icon = .close,
            .icon_size = 12.0,
            .icon_color = if (inter.hovered) t.text_primary else t.text_secondary,
            .cursor_shape = .pointer,
            .flags = .{ .clickable = true, .draw_icon = true },
        });
    }
    return changed;
}

pub fn dropdown(ui: *UiContext, raw_label: []const u8, options: []const []const u8, selected: *usize) !bool {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true, .is_popup = st.popup_open };
    const inter = ui.router.interactionFor(id, st.last_rect, flags);
    var changed = false;

    if (inter.clicked) {
        st.popup_open = !st.popup_open;
    } else if (st.popup_open and ui.router.dismiss_popups_requested) {
        st.popup_open = false;
    }

    const cur_txt = if (selected.* < options.len) options[selected.*] else "";
    const owned = try ui.dupeText(cur_txt);

    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{ .min = 120.0 } },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(10.0, 4.0),
        },
        .paint = .{
            .bg_color = if (inter.hovered or st.popup_open) t.bg_hover else t.bg_elevated,
            .border_color = if (st.popup_open or inter.hovered) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{ .text = owned, .color = t.text_primary, .font_size = t.font_size_body },
        .icon = if (st.popup_open) .chevron_down else .chevron_right,
        .icon_size = 12.0,
        .icon_color = t.text_secondary,
        .cursor_shape = .pointer,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .draw_background = true,
            .draw_border = true,
            .draw_text = true,
            .draw_icon = true,
            .is_popup = st.popup_open,
        },
    });

    if (st.popup_open) {
        const pop_id = id_mod.UiId.hash(id, "##popup");
        _ = try ui.beginOverlay(pop_id, .{
            .direction = .column,
            .offset = math.Vec2.init(st.last_rect.x, st.last_rect.y + st.last_rect.h + 2.0),
            .width = .{ .fixed = @max(st.last_rect.w, 140.0) },
            .height = .{ .fit_content = .{} },
            .padding = style_mod.Edges.all(4.0),
            .gap = 2.0,
            .z_layer = style_mod.ZLayer.popup,
        }, .{
            .bg_color = t.bg_elevated,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
            .shadow_color = t.shadow_color,
            .shadow_blur = 10.0,
            .shadow_offset = math.Vec2.init(0, 4),
        }, .{ .draw_background = true, .draw_border = true, .is_popup = true });
        defer ui.endOverlay();

        for (options, 0..) |opt, i| {
            const item_id = id_mod.UiId.hashIndex(pop_id, i);
            const ist = ui.retained.getConst(item_id);
            const i_inter = ui.router.interactionFor(item_id, if (ist) |s| s.last_rect else .{}, .{ .clickable = true, .is_popup = true });
            if (i_inter.clicked) {
                if (selected.* != i) {
                    selected.* = i;
                    changed = true;
                }
                st.popup_open = false;
            }
            const o_txt = try ui.dupeText(opt);
            _ = try ui.leafBox(.{
                .id = item_id,
                .layout = .{
                    .width = .{ .grow = .{} },
                    .height = .{ .fixed = t.row_height - 2.0 },
                    .padding = style_mod.Edges.xy(8.0, 2.0),
                },
                .paint = .{
                    .bg_color = if (i_inter.hovered) t.accent else if (selected.* == i) t.accent_muted else math.Color.transparent,
                    .corner_radius = style_mod.radiiUniform(t.corner_sm - 1.0),
                },
                .text = .{
                    .text = o_txt,
                    .color = if (i_inter.hovered) t.text_on_accent else t.text_primary,
                    .font_size = t.font_size_body,
                },
                .cursor_shape = .pointer,
                .flags = .{ .clickable = true, .draw_background = true, .draw_text = true, .is_popup = true },
            });
        }
    }
    return changed;
}

pub fn beginMenuBar(ui: *UiContext) !void {
    const t = &ui.theme;
    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 30.0 },
            .padding = style_mod.Edges.xy(8.0, 0.0),
            .gap = 4.0,
            .cross_align = .center,
        },
        .paint = .{
            .bg_color = t.bg_panel,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
        },
        .flags = .{ .draw_background = true, .draw_border = true },
    });
}

pub fn endMenuBar(ui: *UiContext) void {
    ui.closeBox();
}

pub fn beginPopupMenu(ui: *UiContext, raw_label: []const u8) !bool {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const inter = ui.router.interactionFor(id, st.last_rect, .{ .clickable = true, .is_popup = st.popup_open });
    if (inter.clicked) {
        st.popup_open = !st.popup_open;
    } else if (st.popup_open and ui.router.dismiss_popups_requested) {
        st.popup_open = false;
    }

    const owned = try ui.dupeText(parsed.display);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .fit_content = .{} },
            .height = .{ .fixed = 24.0 },
            .padding = style_mod.Edges.xy(8.0, 2.0),
        },
        .paint = .{
            .bg_color = if (st.popup_open or inter.hovered) t.bg_hover else math.Color.transparent,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{ .text = owned, .color = t.text_primary, .font_size = t.font_size_body },
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .draw_background = true, .draw_text = true, .is_popup = st.popup_open },
    });

    if (st.popup_open) {
        const pop_id = id_mod.UiId.hash(id, "##menu");
        _ = try ui.beginOverlay(pop_id, .{
            .direction = .column,
            .offset = math.Vec2.init(st.last_rect.x, st.last_rect.y + st.last_rect.h + 2.0),
            .width = .{ .fit_content = .{ .min = 160.0 } },
            .height = .{ .fit_content = .{} },
            .padding = style_mod.Edges.all(4.0),
            .gap = 2.0,
            .z_layer = style_mod.ZLayer.popup,
        }, .{
            .bg_color = t.bg_elevated,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
            .shadow_color = t.shadow_color,
            .shadow_blur = 10.0,
        }, .{ .draw_background = true, .draw_border = true, .is_popup = true });
        return true;
    }
    return false;
}

pub fn endPopupMenu(ui: *UiContext) void {
    ui.endOverlay();
}

pub fn menuItem(ui: *UiContext, raw_label: []const u8) !bool {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const st = ui.retained.getConst(id);
    const inter = ui.router.interactionFor(id, if (st) |s| s.last_rect else .{}, .{ .clickable = true, .is_popup = true });
    const owned = try ui.dupeText(parsed.display);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 24.0 },
            .padding = style_mod.Edges.xy(10.0, 2.0),
        },
        .paint = .{
            .bg_color = if (inter.hovered) t.accent else math.Color.transparent,
            .corner_radius = style_mod.radiiUniform(t.corner_sm - 1.0),
        },
        .text = .{
            .text = owned,
            .color = if (inter.hovered) t.text_on_accent else t.text_primary,
            .font_size = t.font_size_body,
        },
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .draw_background = true, .draw_text = true, .is_popup = true },
    });
    return inter.clicked;
}

pub fn beginContextMenu(ui: *UiContext, raw_label: []const u8, trigger_inter: style_mod.Interaction) !bool {
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    if (trigger_inter.right_clicked) {
        st.popup_open = true;
        st.last_rect = math.Rect.init(ui.router.mouse_pos.x, ui.router.mouse_pos.y, 1.0, 1.0);
    } else if (st.popup_open and ui.router.dismiss_popups_requested) {
        st.popup_open = false;
    }
    if (!st.popup_open) return false;
    const t = &ui.theme;
    _ = try ui.beginOverlay(id, .{
        .direction = .column,
        .offset = math.Vec2.init(st.last_rect.x, st.last_rect.y),
        .width = .{ .fit_content = .{ .min = 150.0 } },
        .height = .{ .fit_content = .{} },
        .padding = style_mod.Edges.all(4.0),
        .gap = 2.0,
        .z_layer = style_mod.ZLayer.popup,
    }, .{
        .bg_color = t.bg_elevated,
        .border_color = t.border_strong,
        .border_width = t.border_width,
        .corner_radius = style_mod.radiiUniform(t.corner_sm),
        .shadow_color = t.shadow_color,
        .shadow_blur = 10.0,
    }, .{ .draw_background = true, .draw_border = true, .is_popup = true });
    return true;
}

pub fn endContextMenu(ui: *UiContext) void {
    ui.endOverlay();
}
