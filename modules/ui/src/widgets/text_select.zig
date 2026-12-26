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
    width: style_mod.SizeSpec = .{ .grow = .{ .min = 60.0 } },
    height: ?f32 = null,
    borderless: bool = false,
    /// Allocator that owns `external_buf` (defaults to `ui.gpa` when null).
    buf_gpa: ?std.mem.Allocator = null,
    /// Enables drag-drop hit-testing on the text input box (e.g. `.asset_ref` fields).
    drop_target: bool = false,
};

pub const TextInputResult = struct {
    changed: bool = false,
    submitted: bool = false,
};

const font_mod = @import("../font.zig");

fn hitTestTextCaret(
    ui: *const UiContext,
    text: []const u8,
    font_size: f32,
    rel_x: f32,
    rel_y: f32,
    multiline: bool,
    wrapped_lines: []const font_mod.FontSystem.WrappedLine,
) usize {
    const line_h = @max(font_size * 1.25, 1.0);
    var line_start: usize = 0;
    var line_end: usize = text.len;
    if (multiline and wrapped_lines.len > 0) {
        const clamped_y = if (std.math.isFinite(rel_y) and rel_y > 0.0) rel_y else 0.0;
        const max_li_f: f32 = @floatFromInt(wrapped_lines.len - 1);
        const target_line: usize = @intFromFloat(@min(@floor(clamped_y / line_h), max_li_f));
        line_start = wrapped_lines[target_line].start;
        line_end = wrapped_lines[target_line].end;
    } else if (multiline) {
        var target_line: usize = 0;
        if (std.math.isFinite(rel_y) and rel_y > 0.0) {
            const max_lines_f: f32 = @floatFromInt(text.len + 1);
            target_line = @intFromFloat(@min(@floor(rel_y / line_h), max_lines_f));
        }
        var cur_line: usize = 0;
        while (cur_line < target_line and line_start < text.len) {
            if (std.mem.indexOfScalarPos(u8, text, line_start, '\n')) |nl| {
                line_start = nl + 1;
                cur_line += 1;
            } else {
                break;
            }
        }
        line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
    }
    if (!std.math.isFinite(rel_x) or rel_x <= 0.0) return line_start;
    var best_pos = line_start;
    var best_dist = rel_x;
    var pos = line_start;
    while (pos < line_end) {
        const next = text_edit_mod.nextCharBoundary(text, pos);
        const w = ui.fonts.measureSingleLine(text[line_start..next], 0, font_size, false);
        const d = @abs(w - rel_x);
        if (d <= best_dist) {
            best_dist = d;
            best_pos = next;
        } else {
            break;
        }
        pos = next;
    }
    return best_pos;
}

pub fn textInput(ui: *UiContext, raw_label: []const u8, external_buf: ?*std.ArrayList(u8), opts: TextInputOptions) !bool {
    return (try textInputEx(ui, raw_label, external_buf, opts)).changed;
}

pub fn textInputEx(ui: *UiContext, raw_label: []const u8, external_buf: ?*std.ArrayList(u8), opts: TextInputOptions) !TextInputResult {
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

    const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true, .drop_target = opts.drop_target };
    const inter = ui.router.interactionFor(id, st.last_rect, flags);
    var changed = false;
    var submitted = false;

    var wrapped_lines: std.ArrayList(font_mod.FontSystem.WrappedLine) = .empty;
    if (opts.multiline and inter.focused) {
        const wrap_w = @max(0.0, st.last_rect.w - 16.0);
        _ = try ui.fonts.wrapText(ui.frame_arena, te.slice(), @intFromEnum(style_mod.FontSlot.body), t.font_size_body, wrap_w, false, &wrapped_lines);
    }

    if (inter.focused) {
        if (ui.router.mouse_pressed_left and inter.hovered and !inter.double_clicked and !inter.triple_clicked) {
            const rel_x = ui.router.mouse_pos.x - (st.last_rect.x + 8.0);
            const rel_y = ui.router.mouse_pos.y - (st.last_rect.y + 4.0);
            const new_pos = hitTestTextCaret(ui, te.slice(), t.font_size_body, rel_x, rel_y, opts.multiline, wrapped_lines.items);
            te.cursor = new_pos;
            if (!ui.input.isKeyDown(.lshift) and !ui.input.isKeyDown(.rshift)) {
                te.anchor = new_pos;
            }
        } else if (inter.double_clicked) {
            te.selectWordAt(te.cursor);
        } else if (inter.triple_clicked) {
            te.selectLineAt(te.cursor);
        }
        changed = try te.processInput(ui.gpa, ui.input, ui.window, opts.multiline, ui.dt);
        submitted = te.submitted;
        if (changed) {
            if (external_buf) |eb| {
                const eb_gpa = opts.buf_gpa orelse ui.gpa;
                eb.clearRetainingCapacity();
                try eb.appendSlice(eb_gpa, te.slice());
            }
            if (opts.multiline) {
                wrapped_lines.clearRetainingCapacity();
                const wrap_w = @max(0.0, st.last_rect.w - 16.0);
                _ = try ui.fonts.wrapText(ui.frame_arena, te.slice(), @intFromEnum(style_mod.FontSlot.body), t.font_size_body, wrap_w, false, &wrapped_lines);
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
    const preedit = if (inter.focused) te.ime_preedit.items else &.{};
    const is_empty = te.slice().len == 0 and preedit.len == 0;
    const display_src = if (is_empty)
        opts.placeholder
    else if (preedit.len > 0) blk: {
        const cur = @min(te.cursor, te.slice().len);
        const spliced = try std.mem.concat(ui.frame_arena, u8, &.{ te.slice()[0..cur], preedit, te.slice()[cur..] });
        break :blk spliced;
    } else te.slice();
    const display = if (preedit.len > 0) display_src else try ui.dupeText(display_src);

    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = opts.width,
            .height = .{ .fixed = h },
            .padding = style_mod.Edges.xy(8.0, 4.0),
        },
        .paint = .{
            .bg_color = if (opts.borderless) math.Color.transparent else t.bg_input,
            .border_color = if (opts.borderless) math.Color.transparent else if (inter.focused) t.accent else if (inter.hovered) t.border_strong else t.border_subtle,
            .border_width = if (opts.borderless) 0.0 else t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = display,
            .color = if (is_empty) t.text_disabled else t.text_primary,
            .font_size = t.font_size_body,
            .font_slot = .body,
            .valign = if (opts.multiline) .top else .center,
            .wrap = if (opts.multiline) .word else .none,
            .overflow = if (opts.multiline) .clip else .clip,
        },
        .cursor_shape = .text,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .drop_target = opts.drop_target,
            .clip_children = true,
            .draw_background = !opts.borderless,
            .draw_border = !opts.borderless,
            .draw_text = display.len > 0,
        },
    });

    // Draw selection highlight, IME preedit underline, and blinking caret (relative Z offsets)
    if (inter.focused) {
        const line_h = t.font_size_body * 1.25;
        const single_y = (h - (t.font_size_body + 2.0)) * 0.5;
        const txt = te.slice();
        if (te.hasSelection()) {
            const sr = te.selectionRange();
            if (!opts.multiline) {
                const x0 = ui.fonts.measureSingleLine(txt[0..sr.start], 0, t.font_size_body, false);
                const x1 = ui.fonts.measureSingleLine(txt[0..sr.end], 0, t.font_size_body, false);
                try ui.addOverlayRect(.{
                    .box_idx = box_idx,
                    .z_layer = 0,
                    .rect_rel = math.Rect.init(8.0 + x0, single_y, @max(2.0, x1 - x0), t.font_size_body + 2.0),
                    .color = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, 0.35),
                });
            } else {
                for (wrapped_lines.items, 0..) |wl, line_i| {
                    const ls: usize = wl.start;
                    const le: usize = wl.end;
                    const ov_s = @max(ls, sr.start);
                    const ov_e = @min(le, sr.end);
                    if (ov_e > ov_s) {
                        const x0 = ui.fonts.measureSingleLine(txt[ls..ov_s], 0, t.font_size_body, false);
                        const x1 = ui.fonts.measureSingleLine(txt[ls..ov_e], 0, t.font_size_body, false);
                        try ui.addOverlayRect(.{
                            .box_idx = box_idx,
                            .z_layer = 0,
                            .rect_rel = math.Rect.init(8.0 + x0, 4.0 + @as(f32, @floatFromInt(line_i)) * line_h, @max(2.0, x1 - x0), line_h),
                            .color = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, 0.35),
                        });
                    }
                }
            }
        }
        var cur_ls: usize = 0;
        var cur_line_idx: usize = 0;
        const clamped_cursor = @min(te.cursor, txt.len);
        if (opts.multiline and wrapped_lines.items.len > 0) {
            for (wrapped_lines.items, 0..) |wl, li| {
                if (clamped_cursor >= wl.start and clamped_cursor <= wl.end) {
                    cur_ls = wl.start;
                    cur_line_idx = li;
                    break;
                }
                if (clamped_cursor > wl.end) {
                    cur_ls = wl.start;
                    cur_line_idx = li;
                }
            }
        } else if (opts.multiline) {
            cur_ls = text_edit_mod.lineStart(txt, clamped_cursor);
            for (txt[0..clamped_cursor]) |ch| {
                if (ch == '\n') cur_line_idx += 1;
            }
        }
        const cx = ui.fonts.measureSingleLine(txt[@min(cur_ls, clamped_cursor)..clamped_cursor], 0, t.font_size_body, false);
        const cy = if (opts.multiline) 4.0 + @as(f32, @floatFromInt(cur_line_idx)) * line_h else single_y;
        var preedit_w: f32 = 0.0;
        if (preedit.len > 0) {
            preedit_w = ui.fonts.measureSingleLine(preedit, 0, t.font_size_body, false);
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = 1,
                .rect_rel = math.Rect.init(8.0 + cx, cy + t.font_size_body + 1.0, @max(preedit_w, 4.0), 1.5),
                .color = t.accent,
            });
        }
        if (te.caretVisible()) {
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = 1,
                .rect_rel = math.Rect.init(8.0 + cx + preedit_w, cy, 1.5, t.font_size_body + 2.0),
                .color = t.text_primary,
            });
        }
    }

    return .{ .changed = changed, .submitted = submitted };
}

pub fn searchBox(ui: *UiContext, raw_label: []const u8, buf: *std.ArrayList(u8), placeholder: []const u8) !bool {
    return searchBoxWithAllocator(ui, raw_label, buf, ui.gpa, placeholder);
}

pub fn searchBoxWithAllocator(
    ui: *UiContext,
    raw_label: []const u8,
    buf: *std.ArrayList(u8),
    buf_gpa: std.mem.Allocator,
    placeholder: []const u8,
) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    const t = &ui.theme;
    var changed = false;

    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{ .min = 84.0 } },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(7.0, 0.0),
            .gap = 3.0,
            .cross_align = .center,
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
    });
    defer ui.endRow();

    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = 14.0 } },
        .icon = .search,
        .icon_size = 13.0,
        .icon_color = t.text_secondary,
        .flags = .{ .draw_icon = true, .pass_through = true },
    });

    if (try textInput(ui, "input", buf, .{
        .placeholder = placeholder,
        .width = .{ .grow = .{ .min = 36.0 } },
        .height = t.row_height - 2.0,
        .borderless = true,
        .buf_gpa = buf_gpa,
    })) {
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
    return dropdownWithWidth(ui, raw_label, options, selected, .{ .grow = .{ .min = 72.0 } });
}

pub fn dropdownWithWidth(
    ui: *UiContext,
    raw_label: []const u8,
    options: []const []const u8,
    selected: *usize,
    width_spec: style_mod.SizeSpec,
) !bool {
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
            .width = width_spec,
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(8.0, 2.0),
            .gap = 6.0,
        },
        .paint = .{
            .bg_color = if (inter.hovered or st.popup_open) t.bg_hover else t.bg_elevated,
            .border_color = if (st.popup_open or inter.hovered) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = owned,
            .color = t.text_primary,
            .font_size = t.font_size_small,
            .align_mode = .left,
            .overflow = .ellipsis,
        },
        .icon = .chevron_down,
        .icon_size = 11.0,
        .icon_color = t.text_secondary,
        .icon_trailing = true,
        .cursor_shape = .pointer,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .clip_children = true,
            .draw_background = true,
            .draw_border = true,
            .draw_text = true,
            .draw_icon = true,
            .is_popup = st.popup_open,
        },
    });

    if (st.popup_open) {
        var max_opt_w: f32 = 0.0;
        for (options) |opt| {
            const ow = ui.fonts.measureSingleLine(opt, @intFromEnum(style_mod.FontSlot.body), t.font_size_body, false);
            if (ow > max_opt_w) max_opt_w = ow;
        }
        const pop_w = @max(st.last_rect.w, @max(116.0, max_opt_w + 30.0));
        const pop_id = id_mod.UiId.hash(id, "##popup");
        _ = try ui.beginOverlay(pop_id, .{
            .direction = .column,
            .offset = math.Vec2.init(st.last_rect.x, st.last_rect.y + st.last_rect.h + 2.0),
            .width = .{ .fixed = pop_w },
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
            .shadow_blur = 12.0,
            .shadow_offset = math.Vec2.init(0, 4),
        }, .{ .draw_background = true, .draw_border = true, .is_popup = true, .clip_children = true });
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
                    .gap = 6.0,
                },
                .paint = .{
                    .bg_color = if (i_inter.hovered) t.accent else if (selected.* == i) t.accent_muted else math.Color.transparent,
                    .corner_radius = style_mod.radiiUniform(@max(1.0, t.corner_sm - 1.0)),
                },
                .text = .{
                    .text = o_txt,
                    .color = if (i_inter.hovered) t.text_on_accent else t.text_primary,
                    .font_size = t.font_size_body,
                    .overflow = .ellipsis,
                },
                .icon = if (selected.* == i) .check else .none,
                .icon_size = 11.0,
                .icon_color = if (i_inter.hovered) t.text_on_accent else t.text_primary,
                .icon_trailing = true,
                .cursor_shape = .pointer,
                .flags = .{ .clickable = true, .clip_children = true, .draw_background = true, .draw_text = true, .draw_icon = (selected.* == i), .is_popup = true },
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
            .height = .{ .fixed = 28.0 },
            .padding = style_mod.Edges.xy(8.0, 0.0),
            .gap = 3.0,
            .cross_align = .center,
        },
        .paint = .{
            .bg_color = t.bg_header,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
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
            .height = .{ .fixed = 22.0 },
            .padding = style_mod.Edges.xy(8.0, 1.0),
        },
        .paint = .{
            .bg_color = if (st.popup_open or inter.hovered) t.bg_hover else math.Color.transparent,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{ .text = owned, .color = t.text_primary, .font_size = t.font_size_small },
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .clip_children = true, .draw_background = true, .draw_text = true, .is_popup = st.popup_open },
    });

    if (st.popup_open) {
        ui.pushPopupMenu(id);
        const pop_id = id_mod.UiId.hash(id, "##menu");
        _ = try ui.beginOverlay(pop_id, .{
            .direction = .column,
            .offset = math.Vec2.init(st.last_rect.x, st.last_rect.y + st.last_rect.h + 2.0),
            .width = .{ .fit_content = .{ .min = 176.0 } },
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
            .shadow_blur = 12.0,
            .shadow_offset = math.Vec2.init(0, 4),
        }, .{ .draw_background = true, .draw_border = true, .is_popup = true, .clip_children = true });
        return true;
    }
    return false;
}

pub fn endPopupMenu(ui: *UiContext) void {
    ui.popPopupMenu();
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
            .overflow = .ellipsis,
        },
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .clip_children = true, .draw_background = true, .draw_text = true, .is_popup = true },
    });
    if (inter.clicked) {
        ui.closeAllPopupMenus();
    }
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
    ui.pushPopupMenu(id);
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
    ui.popPopupMenu();
    ui.endOverlay();
}
