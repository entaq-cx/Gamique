//! Basic display widgets: Label, Badge, Separator, Image, ViewportImage, ProgressBar, Spinner, Tooltip.

const std = @import("std");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const style_mod = @import("../style.zig");
const font_mod = @import("../font.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;

pub const LabelVariant = enum {
    body,
    heading,
    secondary,
    mono,
    small,
};

pub const LabelOptions = struct {
    variant: LabelVariant = .body,
    color: ?math.Color = null,
    wrap: style_mod.TextWrap = .none,
    overflow: style_mod.TextOverflow = .visible,
    align_mode: style_mod.TextAlign = .left,
    width: ?style_mod.SizeSpec = null,
    use_msdf: bool = false,
};

pub fn label(ui: *UiContext, text: []const u8, opts: LabelOptions) !void {
    const t = &ui.theme;
    const size: f32 = switch (opts.variant) {
        .body => t.font_size_body,
        .heading => t.font_size_heading,
        .secondary => t.font_size_body,
        .mono => t.font_size_mono,
        .small => t.font_size_small,
    };
    const slot: style_mod.FontSlot = switch (opts.variant) {
        .mono => .mono,
        .heading => .heading,
        else => .body,
    };
    const col = opts.color orelse switch (opts.variant) {
        .secondary, .small => t.text_secondary,
        else => t.text_primary,
    };
    const owned = try ui.dupeText(text);
    const width_spec: style_mod.SizeSpec = opts.width orelse if (opts.wrap == .word or opts.overflow == .ellipsis)
        .{ .grow = .{} }
    else
        .{ .fit_content = .{} };
    _ = try ui.leafBox(.{
        .layout = .{
            .width = width_spec,
            .height = .{ .fit_content = .{} },
        },
        .text = .{
            .text = owned,
            .color = col,
            .font_size = size,
            .font_slot = slot,
            .align_mode = opts.align_mode,
            .wrap = opts.wrap,
            .overflow = opts.overflow,
            .use_msdf = opts.use_msdf,
        },
        .flags = .{
            .draw_text = true,
            .clip_children = (opts.overflow != .visible),
        },
    });
}

pub fn badge(ui: *UiContext, text: []const u8, bg_color: ?math.Color, text_color: ?math.Color) !void {
    const t = &ui.theme;
    const owned = try ui.dupeText(text);
    _ = try ui.leafBox(.{
        .layout = .{
            .width = .{ .fit_content = .{} },
            .height = .{ .fixed = 19.0 },
            .padding = style_mod.Edges.xy(7.0, 1.0),
        },
        .paint = .{
            .bg_color = bg_color orelse t.accent_muted,
            .corner_radius = style_mod.radiiUniform(9.5),
        },
        .text = .{
            .text = owned,
            .color = text_color orelse t.text_primary,
            .font_size = t.font_size_small,
            .align_mode = .center,
            .overflow = .ellipsis,
        },
        .flags = .{ .draw_background = true, .draw_text = true, .clip_children = true },
    });
}

pub fn separator(ui: *UiContext, horizontal: bool) !void {
    _ = try ui.leafBox(.{
        .layout = if (horizontal) .{
            .width = .{ .grow = .{} },
            .height = .{ .fixed = 1.0 },
            .margin = style_mod.Edges.xy(0.0, 4.0),
        } else .{
            .width = .{ .fixed = 1.0 },
            .height = .{ .grow = .{} },
            .margin = style_mod.Edges.xy(4.0, 0.0),
        },
        .paint = .{ .bg_color = ui.theme.border_subtle },
        .flags = .{ .draw_background = true },
    });
}

pub fn image(ui: *UiContext, tex: rhi.TextureHandle, width: f32, height: f32, uv_rect: [4]f32) !void {
    _ = try ui.leafBox(.{
        .layout = .{
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
        },
        .paint = .{
            .texture = tex,
            .uv_rect = uv_rect,
        },
        .flags = .{ .draw_texture = true },
    });
}

/// Embeds a live offscreen `RenderGraph` / `rhi.TextureHandle` inside a rounded UI frame.
pub fn viewportImage(
    ui: *UiContext,
    raw_label: []const u8,
    tex: rhi.TextureHandle,
    width_spec: style_mod.SizeSpec,
    height_spec: style_mod.SizeSpec,
    corner_radius: f32,
) !style_mod.Interaction {
    const id = ui.makeId(raw_label);
    const inter = ui.interactionFor(id);
    _ = try ui.leafBox(.{
        .id = id,
        .layout = .{
            .width = width_spec,
            .height = height_spec,
        },
        .paint = .{
            .texture = tex,
            .border_color = if (inter.hovered) ui.theme.accent else ui.theme.border_strong,
            .border_width = ui.theme.border_width,
            .corner_radius = style_mod.radiiUniform(corner_radius),
        },
        .flags = .{
            .clickable = true,
            .draggable = true,
            .draw_texture = tex.isValid(),
            .draw_border = true,
        },
    });
    return inter;
}

pub fn progressBar(ui: *UiContext, fraction: f32, overlay_text: ?[]const u8, height: f32) !void {
    const t = &ui.theme;
    const clamped = std.math.clamp(fraction, 0.0, 1.0);
    const bar_idx = try ui.openBox(.{
        .layout = .{
            .direction = .row,
            .width = .{ .grow = .{} },
            .height = .{ .fixed = height },
            .padding = style_mod.Edges.all(0.0),
        },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(height * 0.5),
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
    });
    defer ui.closeBox();

    if (clamped > 0.001) {
        _ = try ui.leafBox(.{
            .layout = .{
                .width = .{ .percent = clamped },
                .height = .{ .fixed = height },
            },
            .paint = .{
                .bg_color = t.accent,
                .bg_color_end = t.accent_hover,
                .gradient_angle_rad = std.math.pi * 0.5,
                .corner_radius = style_mod.radiiUniform(height * 0.5),
            },
            .flags = .{ .draw_background = true },
        });
    }

    if (overlay_text) |txt| {
        if (height >= 8.0) {
            const owned = try ui.dupeText(txt);
            _ = try ui.leafBox(.{
                .layout = .{
                    .position_mode = .absolute_parent,
                    .width = .{ .percent = 1.0 },
                    .height = .{ .fixed = height },
                    .padding = style_mod.Edges.xy(6.0, 0.0),
                },
                .text = .{
                    .text = owned,
                    .color = if (clamped >= 0.55) t.text_on_accent else t.text_primary,
                    .font_size = @max(6.0, @min(t.font_size_small, height - 4.0)),
                    .align_mode = .center,
                    .overflow = .ellipsis,
                },
                .flags = .{ .draw_text = true, .pass_through = true, .clip_children = true },
            });
        }
    }
    _ = bar_idx;
}

pub fn spinner(ui: *UiContext, size: f32, time_seconds: f64) !void {
    const idx = try ui.leafBox(.{
        .layout = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size } },
    });
    const r = size * 0.38;
    const cx = size * 0.5;
    const cy = size * 0.5;
    const start_a: f32 = @floatCast(time_seconds * 4.5);
    const segs: usize = 10;
    var prev = math.Vec2.init(cx + @cos(start_a) * r, cy + @sin(start_a) * r);
    for (1..segs + 1) |i| {
        const frac = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs));
        const a = start_a + frac * std.math.pi * 1.4;
        const cur = math.Vec2.init(cx + @cos(a) * r, cy + @sin(a) * r);
        var col = ui.theme.accent;
        col.a = 0.25 + 0.75 * frac;
        try ui.addCurveRequest(.{
            .box_idx = idx,
            .z_layer = style_mod.ZLayer.base,
            .p0 = prev,
            .p1 = cur,
            .color_start = col,
            .color_end = col,
            .thickness = 2.5,
        });
        prev = cur;
    }
}

pub fn tooltip(ui: *UiContext, text: []const u8) !void {
    const t = &ui.theme;
    const owned = try ui.dupeText(text);
    _ = try ui.leafBox(.{
        .layout = .{
            .position_mode = .overlay_root,
            .offset = math.Vec2.init(ui.router.mouse_pos.x + 14.0, ui.router.mouse_pos.y + 18.0),
            .width = .{ .fit_content = .{ .max = 320.0 } },
            .height = .{ .fit_content = .{} },
            .padding = style_mod.Edges.xy(8.0, 5.0),
            .z_layer = style_mod.ZLayer.tooltip,
        },
        .paint = .{
            .bg_color = t.bg_elevated,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
            .shadow_color = t.shadow_color,
            .shadow_blur = 8.0,
            .shadow_offset = math.Vec2.init(0, 3),
        },
        .text = .{
            .text = owned,
            .color = t.text_primary,
            .font_size = t.font_size_small,
            .wrap = .word,
        },
        .flags = .{ .draw_background = true, .draw_border = true, .draw_text = true, .pass_through = true },
    });
}
