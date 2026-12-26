//! Unified GPU UI Renderer:
//! - Instanced analytical SDF rounded-rect pipeline (`ui_rect.vert/frag.hlsl`).
//! - Instanced anti-aliased polyline / cubic Bezier pipeline (`ui_curve.vert/frag.hlsl`).
//! - Optional `render2d.MsdfTextRenderer` bridge for scalable game UI text.
//! - Scissor-aware Z-sorted batch merging & optional dirty-region draw caching.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const render2d = @import("gamique_render2d");
const style_mod = @import("style.zig");
const font_mod = @import("font.zig");

pub const UiQuadVertex = extern struct {
    pos: [2]f32,
};

pub const UiRectMode = struct {
    pub const solid: f32 = 0.0;
    pub const rgba_texture: f32 = 1.0;
    pub const r8_glyph: f32 = 2.0;
    pub const drop_shadow: f32 = 3.0;
};

/// Per-instance GPU payload for `ui_rect` (144 bytes, 16-byte aligned).
pub const UiRectInstance = extern struct {
    pos_size: [4]f32, // physical x, y, w, h
    uv_rect: [4]f32, // u0, v0, u1, v1
    clip_rect: [4]f32, // physical x0, y0, x1, y1
    color_top: math.Color, // linear RGBA
    color_bot: math.Color, // gradient end color
    border_color: math.Color, // border or shadow color
    corner_radii: [4]f32, // TL, TR, BR, BL in physical px
    params: [4]f32, // border_width, shadow_blur, mode_flags, opacity
    grad_params: [4]f32, // cos_angle, sin_angle, shadow_spread, reserved
};

/// Per-instance GPU payload for `ui_curve` (80 bytes, 16-byte aligned).
pub const UiCurveInstance = extern struct {
    p0_p1: [4]f32, // physical p0.x, p0.y, p1.x, p1.y
    clip_rect: [4]f32, // physical x0, y0, x1, y1
    color_start: math.Color,
    color_end: math.Color,
    params: [4]f32, // thickness_px, aa_px, dash_period_px, dash_phase_px
};

comptime {
    std.debug.assert(@sizeOf(UiRectInstance) == 144);
    std.debug.assert(@sizeOf(UiCurveInstance) == 80);
}

pub const UiUniformVert = extern struct {
    view_proj: math.Mat4,
};

pub const UiShaderBundle = struct {
    rect_vert: rhi.ShaderDesc,
    rect_frag: rhi.ShaderDesc,
    curve_vert: rhi.ShaderDesc,
    curve_frag: rhi.ShaderDesc,
    msdf_vert: ?rhi.ShaderDesc = null,
    msdf_frag: ?rhi.ShaderDesc = null,
};

pub const DrawCmdKind = enum(u8) {
    rect = 0,
    curve = 1,
    msdf = 2,
};

pub const DrawCmd = struct {
    kind: DrawCmdKind,
    z_layer: i16,
    order: u32,
    texture: rhi.TextureHandle = .invalid,
    nearest_sampler: bool = false,
    scissor: math.Rect = .{},
    first_instance: u32,
    instance_count: u32,
    msdf_params: [4]f32 = .{ 0, 0, 0, 0 }, // atlas_w, atlas_h, px_range, outline_width
};

/// Cached GPU instance slices for static containers marked `flags.cache_draw_commands`.
pub const CachedDrawSlice = struct {
    hash: u64 = 0,
    theme_version: u32 = 0,
    atlas_eviction_count: u64 = 0,
    scale_x: f32 = 1.0,
    scale_y: f32 = 1.0,
    rect_bounds: math.Rect = .{},
    clip_bounds: math.Rect = .{},
    rects: []UiRectInstance = &.{},
    curves: []UiCurveInstance = &.{},
    msdf_instances: []render2d.GlyphInstance = &.{},
    cmds: []DrawCmd = &.{},

    pub fn deinit(self: *CachedDrawSlice, gpa: Allocator) void {
        if (self.rects.len > 0) gpa.free(self.rects);
        if (self.curves.len > 0) gpa.free(self.curves);
        if (self.msdf_instances.len > 0) gpa.free(self.msdf_instances);
        if (self.cmds.len > 0) gpa.free(self.cmds);
        self.* = .{};
    }

    pub fn cloneFrom(
        gpa: Allocator,
        hash: u64,
        theme_version: u32,
        atlas_eviction_count: u64,
        scale_x: f32,
        scale_y: f32,
        rect_bounds: math.Rect,
        clip_bounds: math.Rect,
        rects: []const UiRectInstance,
        curves: []const UiCurveInstance,
        msdf_instances: []const render2d.GlyphInstance,
        cmds: []const DrawCmd,
    ) !CachedDrawSlice {
        const owned_rects: []UiRectInstance = if (rects.len > 0) try gpa.dupe(UiRectInstance, rects) else &.{};
        errdefer if (owned_rects.len > 0) gpa.free(owned_rects);
        const owned_curves: []UiCurveInstance = if (curves.len > 0) try gpa.dupe(UiCurveInstance, curves) else &.{};
        errdefer if (owned_curves.len > 0) gpa.free(owned_curves);
        const owned_msdf: []render2d.GlyphInstance = if (msdf_instances.len > 0) try gpa.dupe(render2d.GlyphInstance, msdf_instances) else &.{};
        errdefer if (owned_msdf.len > 0) gpa.free(owned_msdf);
        const owned_cmds: []DrawCmd = if (cmds.len > 0) try gpa.dupe(DrawCmd, cmds) else &.{};
        return .{
            .hash = hash,
            .theme_version = theme_version,
            .atlas_eviction_count = atlas_eviction_count,
            .scale_x = scale_x,
            .scale_y = scale_y,
            .rect_bounds = rect_bounds,
            .clip_bounds = clip_bounds,
            .rects = owned_rects,
            .curves = owned_curves,
            .msdf_instances = owned_msdf,
            .cmds = owned_cmds,
        };
    }
};

pub const DrawBatch = struct {
    kind: DrawCmdKind,
    texture: rhi.TextureHandle,
    nearest_sampler: bool,
    scissor: math.Rect,
    first_instance: u32,
    instance_count: u32,
    msdf_params: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const DrawStats = struct {
    rect_instances: u32 = 0,
    curve_instances: u32 = 0,
    draw_batches: u32 = 0,
    cache_hits: u32 = 0,
};

/// Frame-scoped command list holding CPU-side instances before GPU upload.
/// Retains heap capacity across frames for zero steady-state allocations.
pub const DrawList = struct {
    gpa: Allocator,
    rects: std.ArrayList(UiRectInstance) = .empty,
    curves: std.ArrayList(UiCurveInstance) = .empty,
    msdf_instances: std.ArrayList(render2d.GlyphInstance) = .empty,
    cmds: std.ArrayList(DrawCmd) = .empty,
    batches: std.ArrayList(DrawBatch) = .empty,
    sorted_rects: std.ArrayList(UiRectInstance) = .empty,
    sorted_curves: std.ArrayList(UiCurveInstance) = .empty,
    sorted_msdf: std.ArrayList(render2d.GlyphInstance) = .empty,
    next_order: u32 = 0,
    cache_hits: u32 = 0,
    merge_barrier: bool = true,

    pub fn init(gpa: Allocator) DrawList {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *DrawList) void {
        self.rects.deinit(self.gpa);
        self.curves.deinit(self.gpa);
        self.msdf_instances.deinit(self.gpa);
        self.cmds.deinit(self.gpa);
        self.batches.deinit(self.gpa);
        self.sorted_rects.deinit(self.gpa);
        self.sorted_curves.deinit(self.gpa);
        self.sorted_msdf.deinit(self.gpa);
    }

    pub fn breakBatch(self: *DrawList) void {
        self.merge_barrier = true;
    }

    pub fn clear(self: *DrawList) void {
        self.rects.clearRetainingCapacity();
        self.curves.clearRetainingCapacity();
        self.msdf_instances.clearRetainingCapacity();
        self.cmds.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.sorted_rects.clearRetainingCapacity();
        self.sorted_curves.clearRetainingCapacity();
        self.sorted_msdf.clearRetainingCapacity();
        self.next_order = 0;
        self.cache_hits = 0;
        self.merge_barrier = true;
    }

    pub fn stats(self: *const DrawList) DrawStats {
        return .{
            .rect_instances = @intCast(self.sorted_rects.items.len),
            .curve_instances = @intCast(self.sorted_curves.items.len),
            .draw_batches = @intCast(self.batches.items.len),
            .cache_hits = self.cache_hits,
        };
    }

    fn appendRectCmd(self: *DrawList, z_layer: i16, tex: rhi.TextureHandle, nearest: bool, scissor: math.Rect, inst: UiRectInstance) !void {
        const first: u32 = @intCast(self.rects.items.len);
        try self.rects.append(self.gpa, inst);
        if (!self.merge_barrier and self.cmds.items.len > 0) {
            const last = &self.cmds.items[self.cmds.items.len - 1];
            if (last.kind == .rect and last.z_layer == z_layer and last.texture.eql(tex) and
                last.nearest_sampler == nearest and rectNearlyEql(last.scissor, scissor))
            {
                last.instance_count += 1;
                return;
            }
        }
        try self.cmds.append(self.gpa, .{
            .kind = .rect,
            .z_layer = z_layer,
            .order = self.next_order,
            .texture = tex,
            .nearest_sampler = nearest,
            .scissor = scissor,
            .first_instance = first,
            .instance_count = 1,
        });
        self.next_order += 1;
        self.merge_barrier = false;
    }

    fn appendCurveCmd(self: *DrawList, z_layer: i16, scissor: math.Rect, inst: UiCurveInstance) !void {
        const first: u32 = @intCast(self.curves.items.len);
        try self.curves.append(self.gpa, inst);
        if (!self.merge_barrier and self.cmds.items.len > 0) {
            const last = &self.cmds.items[self.cmds.items.len - 1];
            if (last.kind == .curve and last.z_layer == z_layer and rectNearlyEql(last.scissor, scissor)) {
                last.instance_count += 1;
                return;
            }
        }
        try self.cmds.append(self.gpa, .{
            .kind = .curve,
            .z_layer = z_layer,
            .order = self.next_order,
            .scissor = scissor,
            .first_instance = first,
            .instance_count = 1,
        });
        self.next_order += 1;
        self.merge_barrier = false;
    }

    pub fn addMsdfCmd(
        self: *DrawList,
        z_layer: i16,
        tex: rhi.TextureHandle,
        scissor: math.Rect,
        msdf_params: [4]f32,
        first_instance: u32,
        instance_count: u32,
    ) !void {
        if (instance_count == 0) return;
        if (!self.merge_barrier and self.cmds.items.len > 0) {
            const last = &self.cmds.items[self.cmds.items.len - 1];
            if (last.kind == .msdf and last.z_layer == z_layer and last.texture.eql(tex) and
                rectNearlyEql(last.scissor, scissor) and paramsNearlyEql(last.msdf_params, msdf_params) and
                last.first_instance + last.instance_count == first_instance)
            {
                last.instance_count += instance_count;
                return;
            }
        }
        try self.cmds.append(self.gpa, .{
            .kind = .msdf,
            .z_layer = z_layer,
            .order = self.next_order,
            .texture = tex,
            .scissor = scissor,
            .first_instance = first_instance,
            .instance_count = instance_count,
            .msdf_params = msdf_params,
        });
        self.next_order += 1;
        self.merge_barrier = false;
    }

    pub fn replayCached(self: *DrawList, cached: *const CachedDrawSlice, z_layer: i16) !void {
        const rect_base: u32 = @intCast(self.rects.items.len);
        const curve_base: u32 = @intCast(self.curves.items.len);
        const msdf_base: u32 = @intCast(self.msdf_instances.items.len);
        try self.rects.appendSlice(self.gpa, cached.rects);
        try self.curves.appendSlice(self.gpa, cached.curves);
        try self.msdf_instances.appendSlice(self.gpa, cached.msdf_instances);
        for (cached.cmds) |cmd| {
            var copy = cmd;
            copy.z_layer = z_layer +| cmd.z_layer;
            copy.order = self.next_order;
            copy.first_instance += switch (cmd.kind) {
                .rect => rect_base,
                .curve => curve_base,
                .msdf => msdf_base,
            };
            try self.cmds.append(self.gpa, copy);
            self.next_order += 1;
        }
        self.cache_hits += 1;
        self.merge_barrier = true;
    }

    pub fn addShadow(
        self: *DrawList,
        z_layer: i16,
        rect: math.Rect,
        clip_rect: math.Rect,
        color: math.Color,
        blur: f32,
        spread: f32,
        corner_radii: [4]f32,
        opacity: f32,
    ) !void {
        if (color.a <= 0.001 or blur <= 0.01 or opacity <= 0.001) return;
        try self.appendRectCmd(z_layer, .invalid, false, clip_rect, .{
            .pos_size = .{ rect.x, rect.y, rect.w, rect.h },
            .uv_rect = .{ 0, 0, 1, 1 },
            .clip_rect = .{ clip_rect.x, clip_rect.y, clip_rect.x + clip_rect.w, clip_rect.y + clip_rect.h },
            .color_top = color,
            .color_bot = color,
            .border_color = color,
            .corner_radii = corner_radii,
            .params = .{ 0.0, blur, UiRectMode.drop_shadow, opacity },
            .grad_params = .{ 0.0, 1.0, spread, 0.0 },
        });
    }

    pub fn addRect(
        self: *DrawList,
        z_layer: i16,
        rect: math.Rect,
        clip_rect: math.Rect,
        color_top: math.Color,
        color_bot: math.Color,
        grad_angle_rad: f32,
        border_color: math.Color,
        border_width: f32,
        corner_radii: [4]f32,
        opacity: f32,
    ) !void {
        if (style_mod.rectIsEmpty(rect) or opacity <= 0.001) return;
        try self.appendRectCmd(z_layer, .invalid, false, clip_rect, .{
            .pos_size = .{ rect.x, rect.y, rect.w, rect.h },
            .uv_rect = .{ 0, 0, 1, 1 },
            .clip_rect = .{ clip_rect.x, clip_rect.y, clip_rect.x + clip_rect.w, clip_rect.y + clip_rect.h },
            .color_top = color_top,
            .color_bot = color_bot,
            .border_color = border_color,
            .corner_radii = corner_radii,
            .params = .{ border_width, 0.0, UiRectMode.solid, opacity },
            .grad_params = .{ @sin(grad_angle_rad), @cos(grad_angle_rad), 0.0, 0.0 },
        });
    }

    pub fn addTexturedRect(
        self: *DrawList,
        z_layer: i16,
        rect: math.Rect,
        clip_rect: math.Rect,
        texture: rhi.TextureHandle,
        uv_rect: [4]f32,
        tint: math.Color,
        corner_radii: [4]f32,
        border_color: math.Color,
        border_width: f32,
        nearest: bool,
        opacity: f32,
    ) !void {
        if (style_mod.rectIsEmpty(rect) or !texture.isValid() or opacity <= 0.001) return;
        try self.appendRectCmd(z_layer, texture, nearest, clip_rect, .{
            .pos_size = .{ rect.x, rect.y, rect.w, rect.h },
            .uv_rect = uv_rect,
            .clip_rect = .{ clip_rect.x, clip_rect.y, clip_rect.x + clip_rect.w, clip_rect.y + clip_rect.h },
            .color_top = tint,
            .color_bot = tint,
            .border_color = border_color,
            .corner_radii = corner_radii,
            .params = .{ border_width, 0.0, UiRectMode.rgba_texture, opacity },
            .grad_params = .{ 0.0, 1.0, 0.0, 0.0 },
        });
    }

    /// Emits a 9-slice scaled texture quad. When `tex_size_px` has positive dimensions,
    /// UV corner insets are derived from `edges_px / tex_size_px`; otherwise falls back to
    /// quarter-UV slices of `uv_rect`.
    pub fn addNineSlice(
        self: *DrawList,
        z_layer: i16,
        rect: math.Rect,
        clip_rect: math.Rect,
        texture: rhi.TextureHandle,
        uv_rect: [4]f32,
        edges_px: style_mod.Edges,
        tex_size_px: math.Vec2,
        tint: math.Color,
        nearest: bool,
        opacity: f32,
    ) !void {
        if (style_mod.rectIsEmpty(rect) or !texture.isValid() or opacity <= 0.001) return;
        const l = @min(edges_px.left, rect.w * 0.5);
        const r = @min(edges_px.right, rect.w * 0.5);
        const t = @min(edges_px.top, rect.h * 0.5);
        const b = @min(edges_px.bottom, rect.h * 0.5);

        const uv_w = uv_rect[2] - uv_rect[0];
        const uv_h = uv_rect[3] - uv_rect[1];
        const du_l = if (tex_size_px.x > 0.0) std.math.clamp(edges_px.left / tex_size_px.x, 0.0, 0.5) * uv_w else uv_w * 0.25;
        const du_r = if (tex_size_px.x > 0.0) std.math.clamp(edges_px.right / tex_size_px.x, 0.0, 0.5) * uv_w else uv_w * 0.25;
        const dv_t = if (tex_size_px.y > 0.0) std.math.clamp(edges_px.top / tex_size_px.y, 0.0, 0.5) * uv_h else uv_h * 0.25;
        const dv_b = if (tex_size_px.y > 0.0) std.math.clamp(edges_px.bottom / tex_size_px.y, 0.0, 0.5) * uv_h else uv_h * 0.25;

        const xs = [4]f32{ rect.x, rect.x + l, rect.x + rect.w - r, rect.x + rect.w };
        const ys = [4]f32{ rect.y, rect.y + t, rect.y + rect.h - b, rect.y + rect.h };
        const us = [4]f32{ uv_rect[0], uv_rect[0] + du_l, uv_rect[2] - du_r, uv_rect[2] };
        const vs = [4]f32{ uv_rect[1], uv_rect[1] + dv_t, uv_rect[3] - dv_b, uv_rect[3] };

        for (0..3) |ry| {
            for (0..3) |rx| {
                const sub = math.Rect.init(xs[rx], ys[ry], xs[rx + 1] - xs[rx], ys[ry + 1] - ys[ry]);
                if (style_mod.rectIsEmpty(sub)) continue;
                try self.addTexturedRect(
                    z_layer,
                    sub,
                    clip_rect,
                    texture,
                    .{ us[rx], vs[ry], us[rx + 1], vs[ry + 1] },
                    tint,
                    .{ 0, 0, 0, 0 },
                    math.Color.transparent,
                    0.0,
                    nearest,
                    opacity,
                );
            }
        }
    }

    pub fn addGlyphRect(
        self: *DrawList,
        z_layer: i16,
        rect: math.Rect,
        clip_rect: math.Rect,
        atlas_tex: rhi.TextureHandle,
        uv_rect: [4]f32,
        color: math.Color,
        opacity: f32,
    ) !void {
        if (style_mod.rectIsEmpty(rect) or !atlas_tex.isValid() or opacity <= 0.001) return;
        try self.appendRectCmd(z_layer, atlas_tex, false, clip_rect, .{
            .pos_size = .{ rect.x, rect.y, rect.w, rect.h },
            .uv_rect = uv_rect,
            .clip_rect = .{ clip_rect.x, clip_rect.y, clip_rect.x + clip_rect.w, clip_rect.y + clip_rect.h },
            .color_top = color,
            .color_bot = color,
            .border_color = math.Color.transparent,
            .corner_radii = .{ 0, 0, 0, 0 },
            .params = .{ 0.0, 0.0, UiRectMode.r8_glyph, opacity },
            .grad_params = .{ 0.0, 1.0, 0.0, 0.0 },
        });
    }

    pub fn addCurveSegment(
        self: *DrawList,
        z_layer: i16,
        clip_rect: math.Rect,
        p0: math.Vec2,
        p1: math.Vec2,
        color_start: math.Color,
        color_end: math.Color,
        thickness_px: f32,
        dash_period_px: f32,
        dash_phase_px: f32,
    ) !void {
        try self.appendCurveCmd(z_layer, clip_rect, .{
            .p0_p1 = .{ p0.x, p0.y, p1.x, p1.y },
            .clip_rect = .{ clip_rect.x, clip_rect.y, clip_rect.x + clip_rect.w, clip_rect.y + clip_rect.h },
            .color_start = color_start,
            .color_end = color_end,
            .params = .{ thickness_px, 1.0, dash_period_px, dash_phase_px },
        });
    }

    pub fn addPolyline(
        self: *DrawList,
        z_layer: i16,
        clip_rect: math.Rect,
        points: []const math.Vec2,
        color: math.Color,
        thickness_px: f32,
        dash_period_px: f32,
    ) !void {
        if (points.len < 2) return;
        var phase: f32 = 0.0;
        for (0..points.len - 1) |i| {
            const p0 = points[i];
            const p1 = points[i + 1];
            try self.addCurveSegment(z_layer, clip_rect, p0, p1, color, color, thickness_px, dash_period_px, phase);
            phase += p1.sub(p0).length();
        }
    }

    pub fn addCubicBezier(
        self: *DrawList,
        z_layer: i16,
        clip_rect: math.Rect,
        p0: math.Vec2,
        p1: math.Vec2,
        p2: math.Vec2,
        p3: math.Vec2,
        color_start: math.Color,
        color_end: math.Color,
        thickness_px: f32,
        segments: u32,
    ) !void {
        const n = @max(segments, 4);
        var prev = p0;
        var prev_col = color_start;
        for (1..n + 1) |s| {
            const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(n));
            const it = 1.0 - t;
            const b0 = it * it * it;
            const b1 = 3.0 * it * it * t;
            const b2 = 3.0 * it * t * t;
            const b3 = t * t * t;
            const cur = math.Vec2.init(
                b0 * p0.x + b1 * p1.x + b2 * p2.x + b3 * p3.x,
                b0 * p0.y + b1 * p1.y + b2 * p2.y + b3 * p3.y,
            );
            const cur_col = lerpColor(color_start, color_end, t);
            try self.addCurveSegment(z_layer, clip_rect, prev, cur, prev_col, cur_col, thickness_px, 0.0, 0.0);
            prev = cur;
            prev_col = cur_col;
        }
    }

    /// Stably sorts draw commands by `(z_layer, order)` and merges consecutive compatible batches.
    pub fn finalize(self: *DrawList) !void {
        self.batches.clearRetainingCapacity();
        self.sorted_rects.clearRetainingCapacity();
        self.sorted_curves.clearRetainingCapacity();
        self.sorted_msdf.clearRetainingCapacity();
        if (self.cmds.items.len == 0) return;

        std.mem.sort(DrawCmd, self.cmds.items, {}, struct {
            fn lt(_: void, a: DrawCmd, b: DrawCmd) bool {
                if (a.z_layer != b.z_layer) return a.z_layer < b.z_layer;
                return a.order < b.order;
            }
        }.lt);

        for (self.cmds.items) |cmd| {
            const dst_first: u32 = switch (cmd.kind) {
                .rect => blk: {
                    const f: u32 = @intCast(self.sorted_rects.items.len);
                    try self.sorted_rects.appendSlice(self.gpa, self.rects.items[cmd.first_instance .. cmd.first_instance + cmd.instance_count]);
                    break :blk f;
                },
                .curve => blk: {
                    const f: u32 = @intCast(self.sorted_curves.items.len);
                    try self.sorted_curves.appendSlice(self.gpa, self.curves.items[cmd.first_instance .. cmd.first_instance + cmd.instance_count]);
                    break :blk f;
                },
                .msdf => blk: {
                    const f: u32 = @intCast(self.sorted_msdf.items.len);
                    try self.sorted_msdf.appendSlice(self.gpa, self.msdf_instances.items[cmd.first_instance .. cmd.first_instance + cmd.instance_count]);
                    break :blk f;
                },
            };

            if (self.batches.items.len > 0) {
                const last = &self.batches.items[self.batches.items.len - 1];
                if (last.kind == cmd.kind and
                    last.texture.eql(cmd.texture) and
                    last.nearest_sampler == cmd.nearest_sampler and
                    rectNearlyEql(last.scissor, cmd.scissor) and
                    (cmd.kind != .msdf or paramsNearlyEql(last.msdf_params, cmd.msdf_params)))
                {
                    last.instance_count += cmd.instance_count;
                    continue;
                }
            }
            try self.batches.append(self.gpa, .{
                .kind = cmd.kind,
                .texture = cmd.texture,
                .nearest_sampler = cmd.nearest_sampler,
                .scissor = cmd.scissor,
                .first_instance = dst_first,
                .instance_count = cmd.instance_count,
                .msdf_params = cmd.msdf_params,
            });
        }
    }
};

fn paramsNearlyEql(a: [4]f32, b: [4]f32) bool {
    return @abs(a[0] - b[0]) < 1e-3 and @abs(a[1] - b[1]) < 1e-3 and @abs(a[2] - b[2]) < 1e-3 and @abs(a[3] - b[3]) < 1e-3;
}

fn rectNearlyEql(a: math.Rect, b: math.Rect) bool {
    return @abs(a.x - b.x) < 0.5 and @abs(a.y - b.y) < 0.5 and @abs(a.w - b.w) < 0.5 and @abs(a.h - b.h) < 0.5;
}

fn lerpColor(a: math.Color, b: math.Color, t: f32) math.Color {
    return .{
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
        .a = a.a + (b.a - a.a) * t,
    };
}

pub const UiRenderer = struct {
    gpa: Allocator,

    quad_vb: rhi.BufferHandle = .invalid,
    quad_ib: rhi.BufferHandle = .invalid,
    quad_uploaded: bool = false,

    white_tex: rhi.TextureHandle = .invalid,
    defaults_uploaded: bool = false,
    linear_sampler: rhi.SamplerHandle = .invalid,
    nearest_sampler: rhi.SamplerHandle = .invalid,

    rect_instance_vb: rhi.BufferHandle = .invalid,
    rect_capacity: u32 = 0,
    curve_instance_vb: rhi.BufferHandle = .invalid,
    curve_capacity: u32 = 0,

    rect_vs: rhi.ShaderHandle = .invalid,
    rect_fs: rhi.ShaderHandle = .invalid,
    curve_vs: rhi.ShaderHandle = .invalid,
    curve_fs: rhi.ShaderHandle = .invalid,
    pipeline_rect: rhi.PipelineHandle = .invalid,
    pipeline_curve: rhi.PipelineHandle = .invalid,

    msdf_renderer: ?render2d.MsdfTextRenderer = null,

    target_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_depth_format: ?rhi.TextureFormat = null,
    target_sample_count: rhi.SampleCount = .x1,

    const unit_quad_verts = [_]UiQuadVertex{
        .{ .pos = .{ 0.0, 0.0 } },
        .{ .pos = .{ 1.0, 0.0 } },
        .{ .pos = .{ 1.0, 1.0 } },
        .{ .pos = .{ 0.0, 1.0 } },
    };
    const unit_quad_indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    pub const rect_vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(UiQuadVertex, "pos") },
        .{ .location = 2, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "pos_size") },
        .{ .location = 3, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "uv_rect") },
        .{ .location = 4, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "clip_rect") },
        .{ .location = 5, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "color_top") },
        .{ .location = 6, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "color_bot") },
        .{ .location = 7, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "border_color") },
        .{ .location = 8, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "corner_radii") },
        .{ .location = 9, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "params") },
        .{ .location = 10, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiRectInstance, "grad_params") },
    };

    pub const curve_vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(UiQuadVertex, "pos") },
        .{ .location = 2, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiCurveInstance, "p0_p1") },
        .{ .location = 3, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiCurveInstance, "clip_rect") },
        .{ .location = 4, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiCurveInstance, "color_start") },
        .{ .location = 5, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiCurveInstance, "color_end") },
        .{ .location = 6, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(UiCurveInstance, "params") },
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?UiShaderBundle) !UiRenderer {
        var self: UiRenderer = .{
            .gpa = gpa,
            .target_color_format = device.swapchainFormat(),
        };
        errdefer self.deinit(device);

        self.quad_vb = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_verts)),
            .usage = .{ .vertex = true },
            .label = "ui.quad_vb",
        });
        self.quad_ib = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_indices)),
            .usage = .{ .index = true },
            .label = "ui.quad_ib",
        });
        self.white_tex = try device.createTexture(.{
            .width = 1,
            .height = 1,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "ui.white_fallback",
        });
        self.linear_sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "ui.linear_clamp",
        });
        self.nearest_sampler = try device.createSampler(.{
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .mipmap_mode = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "ui.nearest_clamp",
        });

        try self.ensureRectCapacity(device, 512);
        try self.ensureCurveCapacity(device, 256);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }

        return self;
    }

    pub fn deinit(self: *UiRenderer, device: *rhi.Device) void {
        if (self.msdf_renderer) |*mr| {
            mr.deinit(device);
            self.msdf_renderer = null;
        }
        if (self.pipeline_rect.isValid()) device.destroyGraphicsPipeline(self.pipeline_rect);
        if (self.pipeline_curve.isValid()) device.destroyGraphicsPipeline(self.pipeline_curve);
        if (self.rect_vs.isValid()) device.destroyShader(self.rect_vs);
        if (self.rect_fs.isValid()) device.destroyShader(self.rect_fs);
        if (self.curve_vs.isValid()) device.destroyShader(self.curve_vs);
        if (self.curve_fs.isValid()) device.destroyShader(self.curve_fs);
        if (self.rect_instance_vb.isValid()) device.destroyBuffer(self.rect_instance_vb);
        if (self.curve_instance_vb.isValid()) device.destroyBuffer(self.curve_instance_vb);
        if (self.quad_vb.isValid()) device.destroyBuffer(self.quad_vb);
        if (self.quad_ib.isValid()) device.destroyBuffer(self.quad_ib);
        if (self.white_tex.isValid()) device.destroyTexture(self.white_tex);
        if (self.linear_sampler.isValid()) device.destroySampler(self.linear_sampler);
        if (self.nearest_sampler.isValid()) device.destroySampler(self.nearest_sampler);
    }

    pub fn setShaders(self: *UiRenderer, device: *rhi.Device, bundle: UiShaderBundle) !void {
        const rvs = try device.createShader(bundle.rect_vert);
        errdefer device.destroyShader(rvs);
        const rfs = try device.createShader(bundle.rect_frag);
        errdefer device.destroyShader(rfs);
        const cvs = try device.createShader(bundle.curve_vert);
        errdefer device.destroyShader(cvs);
        const cfs = try device.createShader(bundle.curve_frag);
        errdefer device.destroyShader(cfs);

        const p_rect = try buildRectPipeline(device, rvs, rfs, self.target_color_format, self.target_depth_format, self.target_sample_count);
        errdefer device.destroyGraphicsPipeline(p_rect);
        const p_curve = try buildCurvePipeline(device, cvs, cfs, self.target_color_format, self.target_depth_format, self.target_sample_count);
        errdefer device.destroyGraphicsPipeline(p_curve);

        var new_msdf: ?render2d.MsdfTextRenderer = null;
        errdefer if (new_msdf) |*nm| nm.deinit(device);
        var pending_msdf_update: ?render2d.MsdfShaderBundle = null;
        if (bundle.msdf_vert != null and bundle.msdf_frag != null) {
            const msdf_bundle: render2d.MsdfShaderBundle = .{
                .vertex = bundle.msdf_vert.?,
                .fragment = bundle.msdf_frag.?,
            };
            if (self.msdf_renderer != null) {
                pending_msdf_update = msdf_bundle;
            } else {
                var mr = try render2d.MsdfTextRenderer.init(self.gpa, device, msdf_bundle);
                errdefer mr.deinit(device);
                try mr.configureTarget(device, self.target_color_format, self.target_depth_format, self.target_sample_count);
                new_msdf = mr;
            }
        }

        device.waitIdle();
        if (pending_msdf_update) |msdf_bundle| {
            if (self.msdf_renderer) |*mr| {
                try mr.setShaders(device, msdf_bundle);
            }
        }
        if (self.pipeline_rect.isValid()) device.destroyGraphicsPipeline(self.pipeline_rect);
        if (self.pipeline_curve.isValid()) device.destroyGraphicsPipeline(self.pipeline_curve);
        if (self.rect_vs.isValid()) device.destroyShader(self.rect_vs);
        if (self.rect_fs.isValid()) device.destroyShader(self.rect_fs);
        if (self.curve_vs.isValid()) device.destroyShader(self.curve_vs);
        if (self.curve_fs.isValid()) device.destroyShader(self.curve_fs);

        self.rect_vs = rvs;
        self.rect_fs = rfs;
        self.curve_vs = cvs;
        self.curve_fs = cfs;
        self.pipeline_rect = p_rect;
        self.pipeline_curve = p_curve;
        if (new_msdf) |nm| {
            self.msdf_renderer = nm;
            new_msdf = null;
        }
    }

    pub fn configureTarget(
        self: *UiRenderer,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !void {
        if (color_format == self.target_color_format and
            depth_format == self.target_depth_format and
            sample_count == self.target_sample_count)
        {
            return;
        }
        var new_p_rect: rhi.PipelineHandle = .invalid;
        errdefer if (new_p_rect.isValid()) device.destroyGraphicsPipeline(new_p_rect);
        if (self.rect_vs.isValid() and self.rect_fs.isValid()) {
            new_p_rect = try buildRectPipeline(device, self.rect_vs, self.rect_fs, color_format, depth_format, sample_count);
        }
        var new_p_curve: rhi.PipelineHandle = .invalid;
        errdefer if (new_p_curve.isValid()) device.destroyGraphicsPipeline(new_p_curve);
        if (self.curve_vs.isValid() and self.curve_fs.isValid()) {
            new_p_curve = try buildCurvePipeline(device, self.curve_vs, self.curve_fs, color_format, depth_format, sample_count);
        }
        if (self.msdf_renderer) |*mr| {
            try mr.configureTarget(device, color_format, depth_format, sample_count);
        }
        device.waitIdle();
        if (new_p_rect.isValid()) {
            if (self.pipeline_rect.isValid()) device.destroyGraphicsPipeline(self.pipeline_rect);
            self.pipeline_rect = new_p_rect;
        }
        if (new_p_curve.isValid()) {
            if (self.pipeline_curve.isValid()) device.destroyGraphicsPipeline(self.pipeline_curve);
            self.pipeline_curve = new_p_curve;
        }
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
    }

    fn ensureRectCapacity(self: *UiRenderer, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.rect_capacity and self.rect_instance_vb.isValid()) return;
        const new_cap = @max(needed, @max(self.rect_capacity * 2, 512));
        const new_buf = try device.createBuffer(.{
            .size = new_cap * @sizeOf(UiRectInstance),
            .usage = .{ .vertex = true },
            .label = "ui.rect_instances",
        });
        if (self.rect_instance_vb.isValid()) device.destroyBuffer(self.rect_instance_vb);
        self.rect_instance_vb = new_buf;
        self.rect_capacity = new_cap;
    }

    fn ensureCurveCapacity(self: *UiRenderer, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.curve_capacity and self.curve_instance_vb.isValid()) return;
        const new_cap = @max(needed, @max(self.curve_capacity * 2, 256));
        const new_buf = try device.createBuffer(.{
            .size = new_cap * @sizeOf(UiCurveInstance),
            .usage = .{ .vertex = true },
            .label = "ui.curve_instances",
        });
        if (self.curve_instance_vb.isValid()) device.destroyBuffer(self.curve_instance_vb);
        self.curve_instance_vb = new_buf;
        self.curve_capacity = new_cap;
    }

    pub fn upload(
        self: *UiRenderer,
        device: *rhi.Device,
        copy_pass: *rhi.CopyPass,
        draw_list: *const DrawList,
        fonts: *font_mod.FontSystem,
    ) !void {
        if (!self.quad_uploaded) {
            try copy_pass.uploadBuffer(self.quad_vb, 0, std.mem.sliceAsBytes(&unit_quad_verts));
            try copy_pass.uploadBuffer(self.quad_ib, 0, std.mem.sliceAsBytes(&unit_quad_indices));
            self.quad_uploaded = true;
        }
        if (!self.defaults_uploaded) {
            const white_px = [_]u8{ 255, 255, 255, 255 };
            try copy_pass.uploadTexture(self.white_tex, .{ .width = 1, .height = 1, .cycle = true }, &white_px);
            self.defaults_uploaded = true;
        }
        try fonts.uploadIfDirty(copy_pass);

        if (draw_list.sorted_rects.items.len > 0) {
            try self.ensureRectCapacity(device, @intCast(draw_list.sorted_rects.items.len));
            try copy_pass.uploadBufferWithCycle(
                self.rect_instance_vb,
                0,
                std.mem.sliceAsBytes(draw_list.sorted_rects.items),
                true,
            );
        }
        if (draw_list.sorted_curves.items.len > 0) {
            try self.ensureCurveCapacity(device, @intCast(draw_list.sorted_curves.items.len));
            try copy_pass.uploadBufferWithCycle(
                self.curve_instance_vb,
                0,
                std.mem.sliceAsBytes(draw_list.sorted_curves.items),
                true,
            );
        }
        if (self.msdf_renderer) |*mr| {
            if (draw_list.sorted_msdf.items.len > 0) {
                try mr.uploadExternalInstances(device, copy_pass, draw_list.sorted_msdf.items);
            } else {
                try mr.upload(device, copy_pass);
            }
        }
    }

    pub fn render(
        self: *const UiRenderer,
        pass: *rhi.RenderPass,
        draw_list: *const DrawList,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        if (viewport_w == 0 or viewport_h == 0) return;

        const fw: f32 = @floatFromInt(viewport_w);
        const fh: f32 = @floatFromInt(viewport_h);
        const vu: UiUniformVert = .{
            .view_proj = math.Mat4.orthographicRH_ZO(0.0, fw, fh, 0.0, -1.0, 1.0),
        };

        pass.setViewport(.{ .width = fw, .height = fh });

        var active_kind: ?DrawCmdKind = null;
        for (draw_list.batches.items) |batch| {
            if (batch.instance_count == 0) continue;

            // Clamp scissor rectangle safely to [0, viewport] on both sides and skip non-finite/empty batches
            if (!std.math.isFinite(batch.scissor.x) or !std.math.isFinite(batch.scissor.y) or
                !std.math.isFinite(batch.scissor.w) or !std.math.isFinite(batch.scissor.h)) continue;
            const fx0 = std.math.clamp(@floor(batch.scissor.x), 0.0, fw);
            const fy0 = std.math.clamp(@floor(batch.scissor.y), 0.0, fh);
            const fx1 = std.math.clamp(@ceil(batch.scissor.x + batch.scissor.w), 0.0, fw);
            const fy1 = std.math.clamp(@ceil(batch.scissor.y + batch.scissor.h), 0.0, fh);
            const sx0: i32 = @intFromFloat(fx0);
            const sy0: i32 = @intFromFloat(fy0);
            const sx1: i32 = @intFromFloat(fx1);
            const sy1: i32 = @intFromFloat(fy1);
            if (sx1 <= sx0 or sy1 <= sy0) continue;
            pass.setScissor(.{ .x = sx0, .y = sy0, .width = sx1 - sx0, .height = sy1 - sy0 });

            if (batch.kind == .msdf) {
                if (self.msdf_renderer) |*mr| {
                    const bind_msdf = (active_kind == null or active_kind.? != .msdf);
                    mr.renderExternalBatch(
                        pass,
                        vu.view_proj,
                        batch.texture,
                        batch.msdf_params[0],
                        batch.msdf_params[1],
                        batch.msdf_params[2],
                        batch.msdf_params[3],
                        batch.first_instance,
                        batch.instance_count,
                        bind_msdf,
                    );
                    active_kind = .msdf;
                }
                continue;
            }

            if (active_kind == null or active_kind.? != batch.kind) {
                switch (batch.kind) {
                    .rect => {
                        if (!self.pipeline_rect.isValid()) continue;
                        pass.bindPipeline(self.pipeline_rect);
                        const bindings = [_]rhi.BufferBinding{
                            .{ .buffer = self.quad_vb, .offset = 0 },
                            .{ .buffer = self.rect_instance_vb, .offset = 0 },
                        };
                        pass.bindVertexBuffers(0, &bindings);
                    },
                    .curve => {
                        if (!self.pipeline_curve.isValid()) continue;
                        pass.bindPipeline(self.pipeline_curve);
                        const bindings = [_]rhi.BufferBinding{
                            .{ .buffer = self.quad_vb, .offset = 0 },
                            .{ .buffer = self.curve_instance_vb, .offset = 0 },
                        };
                        pass.bindVertexBuffers(0, &bindings);
                    },
                    .msdf => unreachable,
                }
                pass.bindIndexBuffer(.{ .buffer = self.quad_ib, .offset = 0 }, .u16);
                pass.pushVertexUniform(0, std.mem.asBytes(&vu));
                active_kind = batch.kind;
            }

            if (batch.kind == .rect) {
                const tex = if (batch.texture.isValid()) batch.texture else self.white_tex;
                const smp = if (batch.nearest_sampler) self.nearest_sampler else self.linear_sampler;
                pass.bindFragmentSamplers(0, &.{.{ .texture = tex, .sampler = smp }});
            }
            pass.drawIndexed(6, batch.instance_count, 0, 0, batch.first_instance);
        }
    }
};

fn buildRectPipeline(
    device: *rhi.Device,
    vs: rhi.ShaderHandle,
    fs: rhi.ShaderHandle,
    color_format: rhi.TextureFormat,
    depth_format: ?rhi.TextureFormat,
    sample_count: rhi.SampleCount,
) !rhi.PipelineHandle {
    const vbs = [_]rhi.VertexBufferLayout{
        .{ .slot = 0, .stride = @sizeOf(UiQuadVertex), .input_rate = .vertex },
        .{ .slot = 1, .stride = @sizeOf(UiRectInstance), .input_rate = .instance },
    };
    return device.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_buffers = &vbs,
        .vertex_attributes = &UiRenderer.rect_vertex_attributes,
        .cull_mode = .none,
        .depth_test = false,
        .depth_write = false,
        .color_format = color_format,
        .depth_format = depth_format,
        .sample_count = sample_count,
        .blend_mode = .alpha_blend,
        .label = "ui.rect_pipeline",
    });
}

fn buildCurvePipeline(
    device: *rhi.Device,
    vs: rhi.ShaderHandle,
    fs: rhi.ShaderHandle,
    color_format: rhi.TextureFormat,
    depth_format: ?rhi.TextureFormat,
    sample_count: rhi.SampleCount,
) !rhi.PipelineHandle {
    const vbs = [_]rhi.VertexBufferLayout{
        .{ .slot = 0, .stride = @sizeOf(UiQuadVertex), .input_rate = .vertex },
        .{ .slot = 1, .stride = @sizeOf(UiCurveInstance), .input_rate = .instance },
    };
    return device.createGraphicsPipeline(.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_buffers = &vbs,
        .vertex_attributes = &UiRenderer.curve_vertex_attributes,
        .cull_mode = .none,
        .depth_test = false,
        .depth_write = false,
        .color_format = color_format,
        .depth_format = depth_format,
        .sample_count = sample_count,
        .blend_mode = .alpha_blend,
        .label = "ui.curve_pipeline",
    });
}

test "DrawList sorts by Z-layer, merges compatible batches, emits 9-slice & Bezier, and replays cached slices" {
    const gpa = std.testing.allocator;
    var dl = DrawList.init(gpa);
    defer dl.deinit();

    const clip = math.Rect.init(0, 0, 800, 600);
    // Submit modal rect first, then two base rects -> must sort base before modal and merge the two base rects
    try dl.addRect(style_mod.ZLayer.modal, math.Rect.init(10, 10, 50, 50), clip, math.Color.red, math.Color.red, 0, math.Color.transparent, 0, .{ 4, 4, 4, 4 }, 1.0);
    try dl.addRect(style_mod.ZLayer.base, math.Rect.init(0, 0, 100, 40), clip, math.Color.white, math.Color.white, 0, math.Color.transparent, 0, .{ 0, 0, 0, 0 }, 1.0);
    try dl.addRect(style_mod.ZLayer.base, math.Rect.init(0, 50, 100, 40), clip, math.Color.blue, math.Color.blue, 0, math.Color.transparent, 0, .{ 0, 0, 0, 0 }, 1.0);
    try dl.addCubicBezier(style_mod.ZLayer.base, clip, math.Vec2.init(0, 0), math.Vec2.init(30, 50), math.Vec2.init(70, 50), math.Vec2.init(100, 0), math.Color.green, math.Color.amber, 2.0, 8);
    try dl.finalize();

    const st = dl.stats();
    try std.testing.expectEqual(@as(u32, 3), st.rect_instances);
    try std.testing.expectEqual(@as(u32, 8), st.curve_instances);
    // Expect 3 batches: base rects (merged=2), base curves (merged=8), modal rect (1)
    try std.testing.expectEqual(@as(u32, 3), st.draw_batches);
    try std.testing.expectEqual(@as(u32, 2), dl.batches.items[0].instance_count);
    try std.testing.expectEqual(DrawCmdKind.curve, dl.batches.items[1].kind);
    try std.testing.expectEqual(@as(u32, 1), dl.batches.items[2].instance_count);

    // Dirty paint cache replay
    var cached = try CachedDrawSlice.cloneFrom(gpa, 123, 1, 0, 1.0, 1.0, clip, clip, dl.rects.items, dl.curves.items, dl.msdf_instances.items, dl.cmds.items);
    defer cached.deinit(gpa);
    dl.clear();
    try dl.replayCached(&cached, style_mod.ZLayer.base);
    try dl.finalize();
    try std.testing.expectEqual(@as(u32, 1), dl.stats().cache_hits);
    try std.testing.expectEqual(@as(u32, 3), dl.stats().rect_instances);
}

test "UiRenderer uploads and renders safely on NullDevice with empty/out-of-bounds scissor clamping" {
    const gpa = std.testing.allocator;
    var win = try @import("gamique_platform").MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var fonts = try font_mod.FontSystem.init(gpa, &dev, 256, 256);
    defer fonts.deinit(&dev);
    var renderer = try UiRenderer.init(gpa, &dev, null);
    defer renderer.deinit(&dev);

    var dl = DrawList.init(gpa);
    defer dl.deinit();
    // Out-of-bounds scissor must be skipped gracefully without crash
    try dl.addRect(0, math.Rect.init(-200, -200, 50, 50), math.Rect.init(-200, -200, 50, 50), math.Color.white, math.Color.white, 0, math.Color.transparent, 0, .{ 0, 0, 0, 0 }, 1.0);
    try dl.addRect(0, math.Rect.init(10, 10, 100, 40), math.Rect.init(0, 0, 640, 480), math.Color.blue, math.Color.blue, 0, math.Color.white, 1.0, .{ 4, 4, 4, 4 }, 1.0);
    try dl.finalize();

    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try renderer.upload(&dev, &cp, &dl, &fonts);
    cp.end();
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &.{.{ .target = .swapchain }} });
    renderer.render(&rp, &dl, 640, 480);
    rp.end();
    try dev.submit(&cmd);
}
