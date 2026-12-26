//! Visualization widgets: PlotLines, Histogram, CurveEditor (cubic Bezier), GradientEditor.

const std = @import("std");
const math = @import("gamique_math");
const id_mod = @import("../id.zig");
const style_mod = @import("../style.zig");
const context_mod = @import("../context.zig");

const UiContext = context_mod.UiContext;

pub fn plotLines(
    ui: *UiContext,
    raw_label: []const u8,
    values: []const f32,
    min_val: f32,
    max_val: f32,
    height: f32,
    line_color: ?math.Color,
) !void {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .grow = .{ .min = 120.0 } }, .height = .{ .fixed = height } },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
    });
    _ = st;

    // Subtle horizontal grid lines
    var grid_col = t.border_subtle;
    grid_col.a = 0.45;
    inline for ([_]f32{ 0.25, 0.5, 0.75 }) |gy| {
        try ui.addCurveRequest(.{
            .box_idx = box_idx,
            .z_layer = style_mod.ZLayer.base,
            .p0 = math.Vec2.init(0.0, gy),
            .p1 = math.Vec2.init(1.0, gy),
            .color_start = grid_col,
            .color_end = grid_col,
            .thickness = 1.0,
            .normalized = true,
        });
    }

    if (values.len < 2) return;
    const span = @max(max_val - min_val, 1e-5);
    const col = line_color orelse t.accent;
    for (0..values.len - 1) |i| {
        const x0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(values.len - 1));
        const x1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(values.len - 1));
        const y0 = 1.0 - std.math.clamp((values[i] - min_val) / span, 0.0, 1.0);
        const y1 = 1.0 - std.math.clamp((values[i + 1] - min_val) / span, 0.0, 1.0);
        try ui.addCurveRequest(.{
            .box_idx = box_idx,
            .z_layer = style_mod.ZLayer.base + 1,
            .p0 = math.Vec2.init(x0, y0),
            .p1 = math.Vec2.init(x1, y1),
            .color_start = col,
            .color_end = col,
            .thickness = 2.0,
            .normalized = true,
        });
    }
}

pub fn histogram(
    ui: *UiContext,
    raw_label: []const u8,
    values: []const f32,
    min_val: f32,
    max_val: f32,
    height: f32,
    bar_color: ?math.Color,
) !void {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .grow = .{ .min = 120.0 } }, .height = .{ .fixed = height } },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_subtle,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
    });

    if (values.len == 0) return;
    const bw_total = if (st.last_rect.w > 1.0) st.last_rect.w - 8.0 else 200.0;
    const bh_total = @max(height - 8.0, 4.0);
    const step = bw_total / @as(f32, @floatFromInt(values.len));
    const bar_w = @max(1.5, step - 2.0);
    const span = @max(max_val - min_val, 1e-5);
    const col = bar_color orelse t.success;

    for (values, 0..) |v, i| {
        const norm = std.math.clamp((v - min_val) / span, 0.0, 1.0);
        const bh = @max(2.0, norm * bh_total);
        const x = 4.0 + @as(f32, @floatFromInt(i)) * step;
        const y = 4.0 + (bh_total - bh);
        try ui.addOverlayRect(.{
            .box_idx = box_idx,
            .z_layer = style_mod.ZLayer.base + 1,
            .rect_rel = math.Rect.init(x, y, bar_w, bh),
            .color = col,
            .corner_radius = 1.5,
        });
    }
}

pub const BezierCurveState = struct {
    p0: math.Vec2 = math.Vec2.init(0.0, 0.85),
    c1: math.Vec2 = math.Vec2.init(0.32, 0.85),
    c2: math.Vec2 = math.Vec2.init(0.68, 0.15),
    p3: math.Vec2 = math.Vec2.init(1.0, 0.15),
    active_handle: i8 = -1,
};

pub fn curveEditor(ui: *UiContext, raw_label: []const u8, state: *BezierCurveState, height: f32) !bool {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .grow = .{ .min = 160.0 } }, .height = .{ .fixed = height } },
        .paint = .{
            .bg_color = t.bg_input,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .cursor_shape = .crosshair,
        .flags = .{ .clickable = true, .draggable = true, .draw_background = true, .draw_border = true, .clip_children = true },
    });

    const rect = st.last_rect;
    const pad: f32 = 8.0;
    const rw = if (rect.w > 1.0) rect.w else 200.0;
    const inner_w = @max(rw - pad * 2.0, 8.0);
    const inner_h = @max(height - pad * 2.0, 8.0);
    var changed = false;
    const inter = ui.router.interactionFor(id, rect, .{ .clickable = true, .draggable = true });

    if (!ui.router.mouse_down_left or ui.router.active_id != id) {
        state.active_handle = -1;
    }

    if (rect.w > 8.0 and rect.h > 8.0) {
        const pts = [4]*math.Vec2{ &state.p0, &state.c1, &state.c2, &state.p3 };
        if (ui.router.mouse_pressed_left and inter.hovered) {
            var best_idx: i8 = -1;
            var best_d2: f32 = 16.0 * 16.0;
            for (pts, 0..) |pt, pi| {
                const px = rect.x + pad + pt.x * inner_w;
                const py = rect.y + pad + pt.y * inner_h;
                const dx = ui.router.mouse_pos.x - px;
                const dy = ui.router.mouse_pos.y - py;
                const d2 = dx * dx + dy * dy;
                if (d2 < best_d2) {
                    best_d2 = d2;
                    best_idx = @intCast(pi);
                }
            }
            state.active_handle = best_idx;
        }
        if (state.active_handle >= 0 and ui.router.mouse_down_left) {
            const idx: usize = @intCast(state.active_handle);
            pts[idx].x = std.math.clamp((ui.router.mouse_pos.x - (rect.x + pad)) / inner_w, 0.0, 1.0);
            pts[idx].y = std.math.clamp((ui.router.mouse_pos.y - (rect.y + pad)) / inner_h, 0.0, 1.0);
            changed = true;
        }
    }

    // Background grid
    var grid_col = t.border_subtle;
    grid_col.a = 0.4;
    inline for ([_]f32{ 0.25, 0.5, 0.75 }) |g| {
        try ui.addCurveRequest(.{ .box_idx = box_idx, .z_layer = style_mod.ZLayer.base, .p0 = math.Vec2.init(0, g), .p1 = math.Vec2.init(1, g), .color_start = grid_col, .color_end = grid_col, .thickness = 1.0, .normalized = true });
        try ui.addCurveRequest(.{ .box_idx = box_idx, .z_layer = style_mod.ZLayer.base, .p0 = math.Vec2.init(g, 0), .p1 = math.Vec2.init(g, 1), .color_start = grid_col, .color_end = grid_col, .thickness = 1.0, .normalized = true });
    }

    const nx = pad / rw;
    const ny = pad / @max(height, 16.0);
    const mapNorm = struct {
        fn f(p: math.Vec2, mx: f32, my: f32) math.Vec2 {
            return math.Vec2.init(mx + p.x * (1.0 - 2.0 * mx), my + p.y * (1.0 - 2.0 * my));
        }
    }.f;
    const mp0 = mapNorm(state.p0, nx, ny);
    const mc1 = mapNorm(state.c1, nx, ny);
    const mc2 = mapNorm(state.c2, nx, ny);
    const mp3 = mapNorm(state.p3, nx, ny);

    // Tangent lines
    var tan_col = t.text_secondary;
    tan_col.a = 0.65;
    try ui.addCurveRequest(.{ .box_idx = box_idx, .z_layer = style_mod.ZLayer.base + 1, .p0 = mp0, .p1 = mc1, .color_start = tan_col, .color_end = tan_col, .thickness = 1.25, .dash_period = 6.0, .normalized = true });
    try ui.addCurveRequest(.{ .box_idx = box_idx, .z_layer = style_mod.ZLayer.base + 1, .p0 = mp3, .p1 = mc2, .color_start = tan_col, .color_end = tan_col, .thickness = 1.25, .dash_period = 6.0, .normalized = true });

    // Cubic Bezier curve
    try ui.addCurveRequest(.{
        .box_idx = box_idx,
        .z_layer = style_mod.ZLayer.base + 2,
        .p0 = mp0,
        .p1 = mc1,
        .p2 = mc2,
        .p3 = mp3,
        .color_start = t.accent,
        .color_end = t.success,
        .thickness = 2.75,
        .segments = 24,
        .is_bezier = true,
        .normalized = true,
    });

    // Control handle dots
    const handles = [4]struct { p: math.Vec2, col: math.Color }{
        .{ .p = state.p0, .col = t.accent },
        .{ .p = state.c1, .col = t.warning },
        .{ .p = state.c2, .col = t.warning },
        .{ .p = state.p3, .col = t.success },
    };
    for (handles) |h| {
        try ui.addOverlayRect(.{
            .box_idx = box_idx,
            .z_layer = style_mod.ZLayer.base + 3,
            .rect_rel = math.Rect.init(pad + h.p.x * inner_w - 5.0, pad + h.p.y * inner_h - 5.0, 10.0, 10.0),
            .color = h.col,
            .border_color = math.Color.white,
            .border_width = 1.5,
            .corner_radius = 5.0,
        });
    }

    return changed;
}

pub const GradientStop = struct {
    t: f32,
    color: math.Color,
};

pub fn gradientEditor(ui: *UiContext, raw_label: []const u8, stops: []GradientStop, selected_stop: *usize, height: f32) !bool {
    const t = &ui.theme;
    const id = ui.makeId(raw_label);
    const st = try ui.retainedState(id);
    const box_idx = try ui.leafBox(.{
        .id = id,
        .layout = .{ .width = .{ .grow = .{ .min = 160.0 } }, .height = .{ .fixed = height } },
        .paint = .{
            .bg_color = if (stops.len > 0) stops[0].color else math.Color.black,
            .bg_color_end = if (stops.len == 1) stops[0].color else math.Color.white,
            .gradient_angle_rad = std.math.pi * 0.5,
            .border_color = t.border_strong,
            .border_width = t.border_width,
            .corner_radius = style_mod.radiiUniform(t.corner_sm),
        },
        .flags = .{ .clickable = true, .draggable = true, .draw_background = stops.len < 2, .draw_border = true, .clip_children = true },
    });

    // Multi-stop gradient segments sorted by stop position `t`
    if (stops.len >= 2) {
        const order_buf = try ui.frame_arena.alloc(usize, stops.len);
        const n = stops.len;
        for (0..n) |i| order_buf[i] = i;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const key = order_buf[i];
            var j = i;
            while (j > 0 and stops[order_buf[j - 1]].t > stops[key].t) : (j -= 1) {
                order_buf[j] = order_buf[j - 1];
            }
            order_buf[j] = key;
        }
        const first = stops[order_buf[0]];
        const ft = std.math.clamp(first.t, 0.0, 1.0);
        if (ft > 1e-4) {
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = style_mod.ZLayer.base,
                .rect_rel = math.Rect.init(0.0, 0.0, ft, height),
                .color = first.color,
                .normalized_x = true,
            });
        }
        for (0..n - 1) |si| {
            const a = stops[order_buf[si]];
            const b = stops[order_buf[si + 1]];
            const ta = std.math.clamp(a.t, 0.0, 1.0);
            const tb = std.math.clamp(b.t, ta, 1.0);
            if (tb - ta <= 1e-4) continue;
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = style_mod.ZLayer.base,
                .rect_rel = math.Rect.init(ta, 0.0, tb - ta, height),
                .color = a.color,
                .color_end = b.color,
                .gradient_angle_rad = std.math.pi * 0.5,
                .normalized_x = true,
            });
        }
        const last = stops[order_buf[n - 1]];
        const lt = std.math.clamp(last.t, 0.0, 1.0);
        if (1.0 - lt > 1e-4) {
            try ui.addOverlayRect(.{
                .box_idx = box_idx,
                .z_layer = style_mod.ZLayer.base,
                .rect_rel = math.Rect.init(lt, 0.0, 1.0 - lt, height),
                .color = last.color,
                .normalized_x = true,
            });
        }
    }

    var changed = false;
    const rect = st.last_rect;
    const rw = if (rect.w > 1.0) rect.w else 200.0;
    const inter = ui.router.interactionFor(id, rect, .{ .clickable = true, .draggable = true });

    if (ui.router.mouse_pressed_left and inter.hovered and stops.len > 0) {
        const mx = std.math.clamp((ui.router.mouse_pos.x - rect.x) / rw, 0.0, 1.0);
        var best: usize = 0;
        var best_d: f32 = std.math.inf(f32);
        for (stops, 0..) |s, i| {
            const d = @abs(s.t - mx);
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        selected_stop.* = best;
    } else if (inter.dragging and selected_stop.* < stops.len and rw > 1.0) {
        const mx = std.math.clamp((ui.router.mouse_pos.x - rect.x) / rw, 0.0, 1.0);
        if (@abs(mx - stops[selected_stop.*].t) > 1e-4) {
            stops[selected_stop.*].t = mx;
            changed = true;
        }
    }

    for (stops, 0..) |s, i| {
        const is_sel = (selected_stop.* == i);
        const sx = std.math.clamp(s.t * rw - 5.0, 1.0, @max(1.0, rw - 11.0));
        const sy = @max(1.0, height - 11.0);
        try ui.addOverlayRect(.{
            .box_idx = box_idx,
            .z_layer = style_mod.ZLayer.base + 2,
            .rect_rel = math.Rect.init(sx, sy, 10.0, 10.0),
            .color = s.color,
            .border_color = if (is_sel) t.accent else math.Color.white,
            .border_width = if (is_sel) 2.0 else 1.0,
            .corner_radius = 2.0,
        });
    }
    return changed;
}
