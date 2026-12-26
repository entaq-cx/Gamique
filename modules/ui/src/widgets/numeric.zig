//! Numeric & Color widgets: SliderFloat/Int, DragFloat/Int, Vec2/3/4Input, ColorSwatch, ColorPicker.

const std = @import("std");
const math = @import("gamique_math");
const id_mod = @import("../id.zig");
const style_mod = @import("../style.zig");
const text_edit_mod = @import("../text_edit.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;

pub fn sliderFloat(ui: *UiContext, raw_label: []const u8, value: *f32, min_val: f32, max_val: f32) !bool {
    const t = &ui.theme;
    const lo = @min(min_val, max_val);
    const hi = @max(min_val, max_val);
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{ .clickable = true, .draggable = true, .focusable = true };
    const prev_st = ui.retained.getConst(id);
    const prev_rect = if (prev_st) |s| s.last_rect else math.Rect{};
    const inter = ui.router.interactionFor(id, prev_rect, flags);
    var changed = false;

    if (inter.pressed and prev_rect.w > 1.0) {
        const norm = std.math.clamp((ui.router.mouse_pos.x - prev_rect.x) / prev_rect.w, 0.0, 1.0);
        const nv = lo + norm * (hi - lo);
        if (std.math.isFinite(nv) and @abs(nv - value.*) > 1e-6) {
            value.* = nv;
            changed = true;
        }
    }

    const norm = if (std.math.isFinite(value.*))
        std.math.clamp((value.* - lo) / @max(hi - lo, 1e-5), 0.0, 1.0)
    else
        0.0;
    const track_idx = try ui.openBox(.{
        .id = id,
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{ .min = 56.0 } },
            .height = .{ .fixed = t.row_height - 2.0 },
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = if (inter.hovered or inter.pressed) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .cursor_shape = .resize_ew,
        .flags = .{ .clickable = true, .draggable = true, .focusable = true, .draw_background = true, .draw_border = true, .clip_children = true },
    });
    defer ui.closeBox();

    if (norm > 0.001) {
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .percent = norm }, .height = .{ .fixed = t.row_height - 2.0 } },
            .paint = .{
                .bg_color = t.accent_muted,
                .bg_color_end = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, if (t.bg_canvas.r > 0.5) 0.42 else 0.78),
                .gradient_angle_rad = std.math.pi * 0.5,
            },
            .flags = .{ .draw_background = true, .pass_through = true },
        });
    }

    const txt = try ui.fmtText("{d:.2}", .{value.*});
    _ = try ui.leafBox(.{
        .layout = .{
            .position_mode = .absolute_parent,
            .width = .{ .percent = 1.0 },
            .height = .{ .fixed = t.row_height - 2.0 },
        },
        .text = .{
            .text = txt,
            .color = t.text_primary,
            .font_size = t.font_size_small,
            .font_slot = .mono,
            .align_mode = .center,
        },
        .flags = .{ .draw_text = true, .pass_through = true },
    });
    _ = track_idx;
    return changed;
}

pub fn sliderInt(ui: *UiContext, raw_label: []const u8, value: *i32, min_val: i32, max_val: i32) !bool {
    const t = &ui.theme;
    const lo = @min(min_val, max_val);
    const hi = @max(min_val, max_val);
    const lo_f64: f64 = @floatFromInt(lo);
    const hi_f64: f64 = @floatFromInt(hi);
    const span: f64 = @max(hi_f64 - lo_f64, 1.0);
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{ .clickable = true, .draggable = true, .focusable = true };
    const prev_st = ui.retained.getConst(id);
    const prev_rect = if (prev_st) |s| s.last_rect else math.Rect{};
    const inter = ui.router.interactionFor(id, prev_rect, flags);
    var changed = false;

    if (inter.pressed and prev_rect.w > 1.0) {
        const norm64 = std.math.clamp(
            @as(f64, ui.router.mouse_pos.x - prev_rect.x) / @as(f64, prev_rect.w),
            0.0,
            1.0,
        );
        const nv_f64 = std.math.clamp(@round(lo_f64 + norm64 * (hi_f64 - lo_f64)), lo_f64, hi_f64);
        const nv: i32 = @intFromFloat(nv_f64);
        if (nv != value.*) {
            value.* = nv;
            changed = true;
        }
    }

    const norm: f32 = @floatCast(std.math.clamp((@as(f64, @floatFromInt(value.*)) - lo_f64) / span, 0.0, 1.0));
    _ = try ui.openBox(.{
        .id = id,
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{ .min = 56.0 } },
            .height = .{ .fixed = t.row_height - 2.0 },
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = if (inter.hovered or inter.pressed) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .cursor_shape = .resize_ew,
        .flags = .{ .clickable = true, .draggable = true, .focusable = true, .draw_background = true, .draw_border = true, .clip_children = true },
    });
    defer ui.closeBox();

    if (norm > 0.001) {
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .percent = norm }, .height = .{ .fixed = t.row_height - 2.0 } },
            .paint = .{
                .bg_color = t.accent_muted,
                .bg_color_end = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, if (t.bg_canvas.r > 0.5) 0.42 else 0.78),
                .gradient_angle_rad = std.math.pi * 0.5,
            },
            .flags = .{ .draw_background = true, .pass_through = true },
        });
    }

    const txt = try ui.fmtText("{d}", .{value.*});
    _ = try ui.leafBox(.{
        .layout = .{
            .position_mode = .absolute_parent,
            .width = .{ .percent = 1.0 },
            .height = .{ .fixed = t.row_height - 2.0 },
        },
        .text = .{
            .text = txt,
            .color = t.text_primary,
            .font_size = t.font_size_small,
            .font_slot = .mono,
            .align_mode = .center,
        },
        .flags = .{ .draw_text = true, .pass_through = true },
    });
    return changed;
}

pub fn dragFloat(ui: *UiContext, raw_label: []const u8, value: *f32, speed: f32, min_val: ?f32, max_val: ?f32) !bool {
    return dragFloatStyled(ui, raw_label, value, speed, min_val, max_val, false);
}

fn dragFloatStyled(ui: *UiContext, raw_label: []const u8, value: *f32, speed: f32, min_val: ?f32, max_val: ?f32, axis_flush: bool) !bool {
    const t = &ui.theme;
    const eff_min: ?f32 = if (min_val != null and max_val != null) @min(min_val.?, max_val.?) else min_val;
    const eff_max: ?f32 = if (min_val != null and max_val != null) @max(min_val.?, max_val.?) else max_val;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const flags: style_mod.UiFlags = .{ .clickable = true, .draggable = true, .focusable = true };
    const inter = ui.router.interactionFor(id, st.last_rect, flags);
    var changed = false;
    const radii: [4]f32 = if (axis_flush)
        .{ 0.0, t.corner_sm, t.corner_sm, 0.0 }
    else
        style_mod.radiiUniform(t.corner_sm);
    const min_w: f32 = if (axis_flush) 32.0 else 44.0;

    if (inter.double_clicked and !st.text_edit_active) {
        st.text_edit_active = true;
        if (st.text_edit == null) st.text_edit = .{};
        const init_txt = try ui.fmtText("{d:.3}", .{value.*});
        try st.text_edit.?.setText(ui.gpa, init_txt);
        st.text_edit.?.selectAll();
    }

    if (st.text_edit_active) {
        if (st.text_edit) |*te| {
            _ = try te.processInput(ui.gpa, ui.input, ui.window, false, ui.dt);
            if (te.submitted) {
                if (std.fmt.parseFloat(f32, std.mem.trim(u8, te.slice(), " \t"))) |parsed| {
                    if (std.math.isFinite(parsed)) {
                        var v = parsed;
                        if (eff_min) |lo| v = @max(v, lo);
                        if (eff_max) |hi| v = @min(v, hi);
                        value.* = v;
                        changed = true;
                    }
                } else |_| {}
                st.text_edit_active = false;
            } else if (!inter.focused and !inter.hovered and ui.router.mouse_pressed_left) {
                st.text_edit_active = false;
            }
            const display = try ui.dupeText(te.slice());
            _ = try ui.leafBox(.{
                .id = id,
                .layout = .{
                    .width = .{ .grow = .{ .min = min_w } },
                    .height = .{ .fixed = t.row_height - 2.0 },
                    .padding = style_mod.Edges.xy(5.0, 1.0),
                },
                .paint = .{
                    .bg_color = t.bg_input,
                    .border_color = t.accent,
                    .border_width = t.border_width,
                    .corner_radius = radii,
                },
                .text = .{ .text = display, .color = t.text_primary, .font_size = t.font_size_mono, .font_slot = .mono, .overflow = .clip },
                .cursor_shape = .text,
                .flags = .{ .clickable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_border = true, .draw_text = true },
            });
            ui.router.requestTextInput(.{
                .x = @intFromFloat(st.last_rect.x),
                .y = @intFromFloat(st.last_rect.y),
                .width = @intFromFloat(@max(st.last_rect.w, 16.0)),
                .height = @intFromFloat(@max(st.last_rect.h, 16.0)),
            });
            return changed;
        }
    }

    if (inter.dragging and std.math.isFinite(inter.drag_delta.x) and std.math.isFinite(speed)) {
        const precision: f32 = if (ui.input.isKeyDown(.lshift) or ui.input.isKeyDown(.rshift)) 0.1 else 1.0;
        var nv = value.* + inter.drag_delta.x * speed * precision;
        if (std.math.isFinite(nv)) {
            if (eff_min) |lo| nv = @max(nv, lo);
            if (eff_max) |hi| nv = @min(nv, hi);
            if (nv != value.*) {
                value.* = nv;
                changed = true;
            }
        }
    }

    const txt = try ui.fmtText("{d:.2}", .{value.*});
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{ .min = min_w } },
            .height = .{ .fixed = t.row_height - 2.0 },
            .padding = style_mod.Edges.xy(4.0, 1.0),
        },
        .paint = .{
            .bg_color = if (inter.pressed) t.bg_active else if (inter.hovered) t.bg_hover else t.bg_input,
            .border_color = if (inter.hovered or inter.pressed) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = radii,
        },
        .text = .{
            .text = txt,
            .color = t.text_primary,
            .font_size = t.font_size_mono,
            .font_slot = .mono,
            .align_mode = .center,
            .overflow = .clip,
        },
        .cursor_shape = .resize_ew,
        .flags = .{ .clickable = true, .draggable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_border = true, .draw_text = true },
    });
    return changed;
}

pub fn dragInt(ui: *UiContext, raw_label: []const u8, value: *i32, speed: f32, min_val: ?i32, max_val: ?i32) !bool {
    const t = &ui.theme;
    const eff_min: ?i32 = if (min_val != null and max_val != null) @min(min_val.?, max_val.?) else min_val;
    const eff_max: ?i32 = if (min_val != null and max_val != null) @max(min_val.?, max_val.?) else max_val;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const flags: style_mod.UiFlags = .{ .clickable = true, .draggable = true, .focusable = true };
    const inter = ui.router.interactionFor(id, st.last_rect, flags);
    var changed = false;

    if (inter.double_clicked and !st.text_edit_active) {
        st.text_edit_active = true;
        st.float_state = 0.0;
        if (st.text_edit == null) st.text_edit = .{};
        const init_txt = try ui.fmtText("{d}", .{value.*});
        try st.text_edit.?.setText(ui.gpa, init_txt);
        st.text_edit.?.selectAll();
    }

    if (st.text_edit_active) {
        if (st.text_edit) |*te| {
            _ = try te.processInput(ui.gpa, ui.input, ui.window, false, ui.dt);
            if (te.submitted) {
                const trimmed = std.mem.trim(u8, te.slice(), " \t");
                if (std.fmt.parseFloat(f64, trimmed)) |parsed| {
                    if (std.math.isFinite(parsed)) {
                        var lo: f64 = @floatFromInt(std.math.minInt(i32));
                        var hi: f64 = @floatFromInt(std.math.maxInt(i32));
                        if (eff_min) |m| lo = @floatFromInt(m);
                        if (eff_max) |m| hi = @floatFromInt(m);
                        const nv: i32 = @intFromFloat(std.math.clamp(@round(parsed), lo, hi));
                        if (nv != value.*) {
                            value.* = nv;
                            changed = true;
                        }
                    }
                } else |_| {}
                st.text_edit_active = false;
            } else if (!inter.focused and !inter.hovered and ui.router.mouse_pressed_left) {
                st.text_edit_active = false;
            }
            const display = try ui.dupeText(te.slice());
            _ = try ui.leafBox(.{
                .id = id,
                .layout = .{
                    .width = .{ .grow = .{ .min = 56.0 } },
                    .height = .{ .fixed = t.row_height - 2.0 },
                    .padding = style_mod.Edges.xy(6.0, 2.0),
                },
                .paint = .{
                    .bg_color = t.bg_input,
                    .border_color = t.accent,
                    .border_width = t.border_width,
                    .corner_radius = style_mod.radiiUniform(t.corner_sm),
                },
                .text = .{ .text = display, .color = t.text_primary, .font_size = t.font_size_mono, .font_slot = .mono },
                .cursor_shape = .text,
                .flags = .{ .clickable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_border = true, .draw_text = true },
            });
            ui.router.requestTextInput(.{
                .x = @intFromFloat(st.last_rect.x),
                .y = @intFromFloat(st.last_rect.y),
                .width = @intFromFloat(@max(st.last_rect.w, 16.0)),
                .height = @intFromFloat(@max(st.last_rect.h, 16.0)),
            });
            return changed;
        }
    }

    if (inter.dragging and std.math.isFinite(inter.drag_delta.x) and std.math.isFinite(speed)) {
        const precision: f32 = if (ui.input.isKeyDown(.lshift) or ui.input.isKeyDown(.rshift)) 0.1 else 1.0;
        st.float_state += inter.drag_delta.x * speed * precision;
        if (!std.math.isFinite(st.float_state)) {
            st.float_state = 0.0;
        } else {
            const step_f = @trunc(st.float_state);
            if (@abs(step_f) >= 1.0) {
                st.float_state -= step_f;
                const lo: f64 = if (eff_min) |m| @floatFromInt(m) else @floatFromInt(std.math.minInt(i32));
                const hi: f64 = if (eff_max) |m| @floatFromInt(m) else @floatFromInt(std.math.maxInt(i32));
                const next_f = std.math.clamp(@as(f64, @floatFromInt(value.*)) + @as(f64, step_f), lo, hi);
                const nv: i32 = @intFromFloat(next_f);
                if (nv != value.*) {
                    value.* = nv;
                    changed = true;
                }
            }
        }
    } else if (!inter.pressed) {
        st.float_state = 0.0;
    }

    const txt = try ui.fmtText("{d}", .{value.*});
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .grow = .{ .min = 44.0 } },
            .height = .{ .fixed = t.row_height - 2.0 },
            .padding = style_mod.Edges.xy(4.0, 1.0),
        },
        .paint = .{
            .bg_color = if (inter.pressed) t.bg_active else if (inter.hovered) t.bg_hover else t.bg_input,
            .border_color = if (inter.hovered or inter.pressed) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = txt,
            .color = t.text_primary,
            .font_size = t.font_size_mono,
            .font_slot = .mono,
            .align_mode = .center,
            .overflow = .clip,
        },
        .cursor_shape = .resize_ew,
        .flags = .{ .clickable = true, .draggable = true, .focusable = true, .clip_children = true, .draw_background = true, .draw_border = true, .draw_text = true },
    });
    return changed;
}

fn axisPill(ui: *UiContext, badge_txt: []const u8, color: math.Color) !void {
    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = ui.theme.row_height - 2.0 } },
        .paint = .{
            .bg_color = color,
            .corner_radius = .{ ui.theme.corner_sm, 0.0, 0.0, ui.theme.corner_sm },
        },
        .text = .{
            .text = badge_txt,
            .color = math.Color.white,
            .font_size = ui.theme.font_size_small,
            .font_slot = .heading,
            .align_mode = .center,
        },
        .flags = .{ .draw_background = true, .draw_text = true, .clip_children = true },
    });
}

fn axisField(ui: *UiContext, badge_txt: []const u8, color: math.Color, raw_label: []const u8, val: *f32, speed: f32) !bool {
    _ = try ui.beginRow(0.0);
    defer ui.endRow();
    try axisPill(ui, badge_txt, color);
    return try dragFloatStyled(ui, raw_label, val, speed, null, null, true);
}

pub fn vec2Input(ui: *UiContext, raw_label: []const u8, v: *math.Vec2, speed: f32) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    _ = try ui.beginRow(4.0);
    defer ui.endRow();
    var ch = false;
    if (try axisField(ui, "X", ui.theme.axis_x, "x", &v.x, speed)) ch = true;
    if (try axisField(ui, "Y", ui.theme.axis_y, "y", &v.y, speed)) ch = true;
    return ch;
}

pub fn vec3Input(ui: *UiContext, raw_label: []const u8, v: *math.Vec3, speed: f32) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    _ = try ui.beginRow(4.0);
    defer ui.endRow();
    var ch = false;
    if (try axisField(ui, "X", ui.theme.axis_x, "x", &v.x, speed)) ch = true;
    if (try axisField(ui, "Y", ui.theme.axis_y, "y", &v.y, speed)) ch = true;
    if (try axisField(ui, "Z", ui.theme.axis_z, "z", &v.z, speed)) ch = true;
    return ch;
}

pub fn vec4Input(ui: *UiContext, raw_label: []const u8, v: *math.Vec4, speed: f32) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    _ = try ui.beginRow(3.0);
    defer ui.endRow();
    var ch = false;
    if (try axisField(ui, "X", ui.theme.axis_x, "x", &v.x, speed)) ch = true;
    if (try axisField(ui, "Y", ui.theme.axis_y, "y", &v.y, speed)) ch = true;
    if (try axisField(ui, "Z", ui.theme.axis_z, "z", &v.z, speed)) ch = true;
    if (try axisField(ui, "W", ui.theme.axis_w, "w", &v.w, speed)) ch = true;
    return ch;
}

pub fn colorSwatch(ui: *UiContext, raw_label: []const u8, col: math.Color, size: f32) !style_mod.Interaction {
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true, .draw_background = true, .draw_border = true };
    const prev_st = ui.retained.getConst(id);
    const inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size } },
        .paint = .{
            .bg_color = col,
            .border_color = if (inter.hovered) ui.theme.accent else ui.theme.border_strong,
            .border_width = ui.theme.border_width,
            .corner_radius = style_mod.radiiUniform(ui.theme.corner_sm),
        },
        .cursor_shape = .pointer,
        .flags = flags,
    });
    return inter;
}

pub fn colorPicker(ui: *UiContext, raw_label: []const u8, col: *math.Color) !bool {
    ui.pushId(raw_label);
    defer ui.popId();
    const t = &ui.theme;
    var ch = false;

    const hue_st = try ui.retainedState(ui.makeId("hue_cache"));
    const hsv = rgbToHsv(col.*);
    var h = hsv.h;
    var s = hsv.s;
    var v = hsv.v;
    if (s > 1e-4 and v > 1e-4) {
        hue_st.float_state = h;
        hue_st.bool_state = true;
    } else if (hue_st.bool_state) {
        h = hue_st.float_state;
    }

    _ = try ui.beginColumn(6.0);
    defer ui.endColumn();

    // SV pad
    const pad_id = ui.makeId("sv_pad");
    const pad_st = try ui.retainedState(pad_id);
    const pad_rect = pad_st.last_rect;
    const pad_inter = ui.router.interactionFor(pad_id, pad_rect, .{ .clickable = true, .draggable = true });
    if (pad_inter.pressed and pad_rect.w > 1.0 and pad_rect.h > 1.0) {
        s = std.math.clamp((ui.router.mouse_pos.x - pad_rect.x) / pad_rect.w, 0.0, 1.0);
        v = 1.0 - std.math.clamp((ui.router.mouse_pos.y - pad_rect.y) / pad_rect.h, 0.0, 1.0);
        ch = true;
    }

    const hue_col = hsvToRgb(h, 1.0, 1.0, 1.0);
    const pad_idx = try ui.openBox(.{
        .id = pad_id,
        .layout = .{ .width = .{ .grow = .{ .min = 120.0 } }, .height = .{ .fixed = 96.0 } },
        .paint = .{
            .bg_color = math.Color.white,
            .bg_color_end = hue_col,
            .gradient_angle_rad = std.math.pi * 0.5,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .cursor_shape = .crosshair,
        .flags = .{ .clickable = true, .draggable = true, .draw_background = true, .draw_border = true, .clip_children = true },
    });
    _ = try ui.leafBox(.{
        .layout = .{ .position_mode = .absolute_parent, .width = .{ .percent = 1.0 }, .height = .{ .percent = 1.0 } },
        .paint = .{
            .bg_color = math.Color.transparent,
            .bg_color_end = math.Color.black,
            .gradient_angle_rad = 0.0,
        },
        .flags = .{ .draw_background = true, .pass_through = true },
    });
    ui.closeBox();

    // SV handle indicator
    const pad_w = @max(pad_rect.w, 120.0);
    const hx = std.math.clamp(s * pad_w - 5.0, 1.0, @max(1.0, pad_w - 11.0));
    const hy = std.math.clamp((1.0 - v) * 96.0 - 5.0, 1.0, 96.0 - 11.0);
    try ui.addOverlayRect(.{
        .box_idx = pad_idx,
        .z_layer = style_mod.ZLayer.base + 1,
        .rect_rel = math.Rect.init(hx, hy, 10.0, 10.0),
        .color = math.Color.transparent,
        .border_color = math.Color.white,
        .border_width = 2.0,
        .corner_radius = 5.0,
    });

    _ = try ui.beginRow(6.0);
    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fit_content = .{} } },
        .text = .{ .text = "H", .color = t.text_secondary, .font_size = t.font_size_small, .font_slot = .heading },
        .flags = .{ .draw_text = true },
    });
    if (try sliderFloat(ui, "hue", &h, 0.0, 360.0)) {
        hue_st.float_state = h;
        hue_st.bool_state = true;
        ch = true;
    }
    ui.endRow();
    _ = try ui.beginRow(6.0);
    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fit_content = .{} } },
        .text = .{ .text = "A", .color = t.text_secondary, .font_size = t.font_size_small, .font_slot = .heading },
        .flags = .{ .draw_text = true },
    });
    if (try sliderFloat(ui, "alpha", &col.a, 0.0, 1.0)) ch = true;
    ui.endRow();

    if (ch) {
        const rgb = hsvToRgb(h, s, v, col.a);
        col.r = rgb.r;
        col.g = rgb.g;
        col.b = rgb.b;
    }

    // Swatch + hex readout
    _ = try ui.beginRow(8.0);
    defer ui.endRow();
    _ = try colorSwatch(ui, "preview", col.*, 24.0);
    const rgba8 = col.toRgba8();
    const hex = try ui.fmtText("#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ rgba8[0], rgba8[1], rgba8[2], rgba8[3] });
    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fit_content = .{} }, .height = .{ .fit_content = .{} } },
        .text = .{ .text = hex, .color = t.text_secondary, .font_size = t.font_size_mono, .font_slot = .mono },
        .flags = .{ .draw_text = true },
    });

    return ch;
}

pub fn rgbToHsv(c: math.Color) struct { h: f32, s: f32, v: f32 } {
    const mx = @max(@max(c.r, c.g), c.b);
    const mn = @min(@min(c.r, c.g), c.b);
    const d = mx - mn;
    var h: f32 = 0.0;
    if (d > 1e-5) {
        if (mx == c.r) {
            h = 60.0 * @mod((c.g - c.b) / d, 6.0);
        } else if (mx == c.g) {
            h = 60.0 * ((c.b - c.r) / d + 2.0);
        } else {
            h = 60.0 * ((c.r - c.g) / d + 4.0);
        }
        if (h < 0.0) h += 360.0;
    }
    const s: f32 = if (mx > 1e-5) d / mx else 0.0;
    return .{ .h = h, .s = s, .v = mx };
}

pub fn hsvToRgb(h: f32, s: f32, v: f32, a: f32) math.Color {
    const c = v * s;
    const h6 = @mod(h, 360.0) / 60.0;
    const x = c * (1.0 - @abs(@mod(h6, 2.0) - 1.0));
    const m = v - c;
    var r: f32 = 0.0;
    var g: f32 = 0.0;
    var b: f32 = 0.0;
    if (h6 < 1.0) {
        r = c;
        g = x;
    } else if (h6 < 2.0) {
        r = x;
        g = c;
    } else if (h6 < 3.0) {
        g = c;
        b = x;
    } else if (h6 < 4.0) {
        g = x;
        b = c;
    } else if (h6 < 5.0) {
        r = x;
        b = c;
    } else {
        r = c;
        b = x;
    }
    return math.Color.rgba(r + m, g + m, b + m, a);
}
