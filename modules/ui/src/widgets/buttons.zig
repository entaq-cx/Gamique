//! Button & toggle widgets: Button, IconButton, ToggleButton, Checkbox, RadioGroup, SegmentedControl.

const std = @import("std");
const math = @import("gamique_math");
const id_mod = @import("../id.zig");
const style_mod = @import("../style.zig");
const font_mod = @import("../font.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;
const Interaction = style_mod.Interaction;

fn lerpColor(a: math.Color, b: math.Color, t: f32) math.Color {
    return .{
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
        .a = a.a + (b.a - a.a) * t,
    };
}

pub const ButtonOptions = struct {
    width: style_mod.SizeSpec = .{ .fit_content = .{ .min = 60.0 } },
    height: ?f32 = null,
    primary: bool = false,
    danger: bool = false,
    disabled: bool = false,
    icon: font_mod.IconId = .none,
};

pub fn button(ui: *UiContext, raw_label: []const u8, opts: ButtonOptions) !Interaction {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{
        .clickable = !opts.disabled,
        .focusable = !opts.disabled,
        .disabled = opts.disabled,
        .draw_background = true,
        .draw_border = true,
        .draw_text = parsed.display.len > 0,
        .draw_icon = opts.icon != .none,
    };
    const prev_st = ui.retained.getConst(id);
    const inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
    const anim = try ui.smoothHoverActive(id, inter);

    const base_bg = if (opts.primary) t.accent else if (opts.danger) t.danger else t.bg_elevated;
    const hover_bg = if (opts.primary) t.accent_hover else if (opts.danger) lerpColor(t.danger, math.Color.white, 0.15) else t.bg_hover;
    var bg = lerpColor(base_bg, hover_bg, anim.hover_t);
    bg = lerpColor(bg, t.bg_active, anim.active_t * 0.65);

    const fg = if (opts.disabled) t.text_disabled else if (opts.primary or opts.danger) t.text_on_accent else t.text_primary;
    const owned = try ui.dupeText(parsed.display);

    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = opts.width,
            .height = .{ .fixed = opts.height orelse t.row_height },
            .padding = style_mod.Edges.xy(12.0, 4.0),
            .gap = 6.0,
        },
        .paint = .{
            .bg_color = bg,
            .border_color = if (inter.hovered or inter.focused) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
            .opacity = if (opts.disabled) 0.55 else 1.0,
        },
        .text = .{
            .text = owned,
            .color = fg,
            .font_size = t.font_size_body,
            .align_mode = .center,
        },
        .icon = opts.icon,
        .icon_size = 14.0,
        .icon_color = fg,
        .cursor_shape = if (opts.disabled) .not_allowed else .pointer,
        .flags = flags,
    });
    return inter;
}

pub fn iconButton(ui: *UiContext, raw_label: []const u8, icon: font_mod.IconId, size: f32) !Interaction {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{
        .clickable = true,
        .focusable = true,
        .draw_background = true,
        .draw_border = true,
        .draw_icon = true,
    };
    const prev_st = ui.retained.getConst(id);
    const inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
    const anim = try ui.smoothHoverActive(id, inter);
    const bg = lerpColor(lerpColor(t.bg_elevated, t.bg_hover, anim.hover_t), t.bg_active, anim.active_t);

    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size } },
        .paint = .{
            .bg_color = bg,
            .border_color = if (inter.hovered) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .icon = icon,
        .icon_size = size * 0.58,
        .icon_color = t.text_primary,
        .cursor_shape = .pointer,
        .flags = flags,
    });
    return inter;
}

pub fn toggleButton(ui: *UiContext, raw_label: []const u8, active: *bool) !Interaction {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{
        .clickable = true,
        .focusable = true,
        .draw_background = true,
        .draw_border = true,
        .draw_text = true,
    };
    const prev_st = ui.retained.getConst(id);
    var inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
    if (inter.clicked) {
        active.* = !active.*;
        inter.changed = true;
    }
    const anim = try ui.smoothHoverActive(id, inter);
    const base_bg = if (active.*) t.accent_muted else t.bg_elevated;
    const bg = lerpColor(base_bg, if (active.*) t.accent else t.bg_hover, anim.hover_t * 0.6);
    const owned = try ui.dupeText(parsed.display);

    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = .{ .fit_content = .{ .min = 56.0 } },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.xy(10.0, 4.0),
        },
        .paint = .{
            .bg_color = bg,
            .border_color = if (active.*) t.accent else t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .text = .{
            .text = owned,
            .color = if (active.*) t.text_primary else t.text_secondary,
            .font_size = t.font_size_body,
            .align_mode = .center,
        },
        .cursor_shape = .pointer,
        .flags = flags,
    });
    return inter;
}

pub fn checkbox(ui: *UiContext, raw_label: []const u8, value: *bool) !Interaction {
    const t = &ui.theme;
    const parsed = id_mod.parseLabel(raw_label);
    const id = ui.makeId(raw_label);
    const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true };
    const prev_st = ui.retained.getConst(id);
    var inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
    if (inter.clicked) {
        value.* = !value.*;
        inter.changed = true;
    }

    _ = try ui.openBox(.{
        .id = id,
        .layout = .{
            .direction = .row,
            .width = .{ .fit_content = .{} },
            .height = .{ .fixed = t.row_height },
            .gap = 8.0,
            .cross_align = .center,
        },
        .cursor_shape = .pointer,
        .flags = flags,
    });
    defer ui.closeBox();

    _ = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = 16.0 }, .height = .{ .fixed = 16.0 } },
        .paint = .{
            .bg_color = if (value.*) t.accent else t.bg_input,
            .border_color = if (inter.hovered or value.*) t.accent else t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(3.0),
        },
        .icon = if (value.*) .check else .none,
        .icon_size = 12.0,
        .icon_color = t.text_on_accent,
        .flags = .{ .draw_background = true, .draw_border = true, .draw_icon = value.*, .pass_through = true },
    });

    if (parsed.display.len > 0) {
        const owned = try ui.dupeText(parsed.display);
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fit_content = .{} }, .height = .{ .fit_content = .{} } },
            .text = .{ .text = owned, .color = t.text_primary, .font_size = t.font_size_body },
            .flags = .{ .draw_text = true, .pass_through = true },
        });
    }
    return inter;
}

pub fn radioGroup(ui: *UiContext, group_label: []const u8, options: []const []const u8, selected: *usize) !bool {
    ui.pushId(group_label);
    defer ui.popId();
    const t = &ui.theme;
    var changed = false;

    _ = try ui.beginRow(12.0);
    defer ui.endRow();

    for (options, 0..) |opt, i| {
        const id = ui.makeId(opt);
        const is_sel = (selected.* == i);
        const flags: style_mod.UiFlags = .{ .clickable = true, .focusable = true };
        const prev_st = ui.retained.getConst(id);
        const inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
        if (inter.clicked and !is_sel) {
            selected.* = i;
            changed = true;
        }

        _ = try ui.openBox(.{
            .id = id,
            .layout = .{
                .direction = .row,
                .width = .{ .fit_content = .{} },
                .height = .{ .fixed = t.row_height },
                .gap = 6.0,
                .cross_align = .center,
            },
            .cursor_shape = .pointer,
            .flags = flags,
        });
        defer ui.closeBox();

        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fixed = 16.0 }, .height = .{ .fixed = 16.0 } },
            .paint = .{
                .bg_color = if (is_sel) t.accent else t.bg_input,
                .border_color = if (is_sel or inter.hovered) t.accent else t.border_strong,
                .border_width = if (is_sel) 4.0 else t.border_width,
                .corner_radius = style_mod.radiiUniform(8.0),
            },
            .flags = .{ .draw_background = true, .draw_border = true, .pass_through = true },
        });
        const owned = try ui.dupeText(opt);
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fit_content = .{} }, .height = .{ .fit_content = .{} } },
            .text = .{ .text = owned, .color = t.text_primary, .font_size = t.font_size_body },
            .flags = .{ .draw_text = true, .pass_through = true },
        });
    }
    return changed;
}

pub fn segmentedControl(ui: *UiContext, group_label: []const u8, options: []const []const u8, selected: *usize) !bool {
    ui.pushId(group_label);
    defer ui.popId();
    const t = &ui.theme;
    var changed = false;

    _ = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .fit_content = .{} },
            .height = .{ .fixed = t.row_height },
            .padding = style_mod.Edges.all(2.0),
            .gap = 2.0,
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .draw_background = true, .draw_border = true },
    });
    defer ui.closeBox();

    for (options, 0..) |opt, i| {
        const id = ui.makeId(opt);
        const is_sel = (selected.* == i);
        const flags: style_mod.UiFlags = .{
            .clickable = true,
            .focusable = true,
            .draw_background = true,
            .draw_text = true,
        };
        const prev_st = ui.retained.getConst(id);
        const inter = ui.router.interactionFor(id, if (prev_st) |s| s.last_rect else .{}, flags);
        if (inter.clicked and !is_sel) {
            selected.* = i;
            changed = true;
        }
        const owned = try ui.dupeText(opt);
        _ = try ui.leafBox(.{
            .id = id,
            .layout = .{
                .width = .{ .fit_content = .{ .min = 44.0 } },
                .height = .{ .fixed = t.row_height - 4.0 },
                .padding = style_mod.Edges.xy(10.0, 2.0),
            },
            .paint = .{
                .bg_color = if (is_sel) t.accent else if (inter.hovered) t.bg_hover else math.Color.transparent,
                .corner_radius = style_mod.radiiUniform(t.corner_sm - 1.0),
            },
            .text = .{
                .text = owned,
                .color = if (is_sel) t.text_on_accent else t.text_secondary,
                .font_size = t.font_size_small,
                .align_mode = .center,
            },
            .cursor_shape = .pointer,
            .flags = flags,
        });
    }
    return changed;
}
