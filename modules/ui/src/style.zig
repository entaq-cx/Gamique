//! Core layout, paint, text, flag, interaction, and `UiBox` descriptors.

const std = @import("std");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const id_mod = @import("id.zig");
const font_mod = @import("font.zig");

pub const UiId = id_mod.UiId;
pub const BoxIdx = u32;
pub const null_box: BoxIdx = std.math.maxInt(u32);

pub const ZLayer = struct {
    pub const base: i16 = 0;
    pub const floating: i16 = 100;
    pub const popup: i16 = 200;
    pub const modal: i16 = 300;
    pub const tooltip: i16 = 400;
};

pub const Edges = struct {
    top: f32 = 0.0,
    right: f32 = 0.0,
    bottom: f32 = 0.0,
    left: f32 = 0.0,

    pub inline fn all(v: f32) Edges {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }

    pub inline fn xy(x: f32, y: f32) Edges {
        return .{ .top = y, .right = x, .bottom = y, .left = x };
    }

    pub inline fn horizontal(self: Edges) f32 {
        return self.left + self.right;
    }

    pub inline fn vertical(self: Edges) f32 {
        return self.top + self.bottom;
    }
};

pub const SizeSpec = union(enum) {
    fixed: f32,
    percent: f32,
    fit_content: struct { min: f32 = 0.0, max: f32 = std.math.inf(f32) },
    grow: struct { weight: f32 = 1.0, min: f32 = 0.0, max: f32 = std.math.inf(f32) },

    pub inline fn minSize(self: SizeSpec) f32 {
        return switch (self) {
            .fixed => |v| @max(v, 0.0),
            .percent => 0.0,
            .fit_content => |fc| @max(fc.min, 0.0),
            .grow => |g| @max(g.min, 0.0),
        };
    }

    pub inline fn maxSize(self: SizeSpec) f32 {
        return switch (self) {
            .fixed => |v| @max(v, 0.0),
            .percent => std.math.inf(f32),
            .fit_content => |fc| fc.max,
            .grow => |g| g.max,
        };
    }
};

pub const Direction = enum(u2) { row, column };
pub const AlignMain = enum(u2) { start, center, end, space_between };
pub const AlignCross = enum(u2) { start, center, end, stretch };
pub const Overflow = enum(u2) { visible, clip, scroll };
pub const PositionMode = enum(u2) { flow, absolute_parent, overlay_root };

pub const LayoutStyle = struct {
    direction: Direction = .column,
    width: SizeSpec = .{ .fit_content = .{} },
    height: SizeSpec = .{ .fit_content = .{} },
    padding: Edges = .{},
    margin: Edges = .{},
    gap: f32 = 0.0,
    main_align: AlignMain = .start,
    cross_align: AlignCross = .stretch,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    position_mode: PositionMode = .flow,
    offset: math.Vec2 = math.Vec2.zero,
    anchor: math.Vec2 = math.Vec2.zero,
    pivot: math.Vec2 = math.Vec2.zero,
    z_layer: i16 = ZLayer.base,
};

pub const PaintStyle = struct {
    bg_color: math.Color = math.Color.transparent,
    bg_color_end: ?math.Color = null,
    gradient_angle_rad: f32 = 0.0,
    border_color: math.Color = math.Color.transparent,
    border_width: f32 = 0.0,
    corner_radius: [4]f32 = .{ 0, 0, 0, 0 }, // TL, TR, BR, BL
    shadow_color: math.Color = math.Color.transparent,
    shadow_blur: f32 = 0.0,
    shadow_spread: f32 = 0.0,
    shadow_offset: math.Vec2 = math.Vec2.zero,
    texture: rhi.TextureHandle = .invalid,
    texture_size: math.Vec2 = math.Vec2.zero,
    uv_rect: [4]f32 = .{ 0, 0, 1, 1 },
    nine_slice: ?Edges = null,
    nearest_sampler: bool = false,
    opacity: f32 = 1.0,
};

pub const TextAlign = enum(u2) {
    left,
    center,
    right,
};

pub const TextWrap = enum(u2) {
    none,
    word,
};

pub const TextOverflow = enum(u2) {
    visible,
    clip,
    ellipsis,
};

pub const TextVerticalAlign = enum(u1) {
    center,
    top,
};

pub const FontSlot = enum(u2) {
    body = 0,
    mono = 1,
    icon = 2,
    heading = 3,
};

pub const TextBoxStyle = struct {
    text: []const u8 = "",
    color: math.Color = math.Color.white,
    font_size: f32 = 14.0,
    font_slot: FontSlot = .body,
    align_mode: TextAlign = .left,
    valign: TextVerticalAlign = .center,
    wrap: TextWrap = .none,
    overflow: TextOverflow = .visible,
    line_height_scale: f32 = 1.25,
    use_msdf: bool = false,
    outline_color: math.Color = math.Color.transparent,
    outline_width: f32 = 0.0,
};

pub const UiFlags = packed struct(u32) {
    clickable: bool = false,
    draggable: bool = false,
    focusable: bool = false,
    scrollable_x: bool = false,
    scrollable_y: bool = false,
    clip_children: bool = false,
    drop_target: bool = false,
    disabled: bool = false,
    draw_background: bool = false,
    draw_border: bool = false,
    draw_text: bool = false,
    draw_texture: bool = false,
    draw_icon: bool = false,
    cache_draw_commands: bool = false,
    pass_through: bool = false,
    is_popup: bool = false,
    is_modal: bool = false,
    _pad: u15 = 0,
};

pub const Interaction = struct {
    id: UiId = .none,
    hovered: bool = false,
    pressed: bool = false,
    clicked: bool = false,
    double_clicked: bool = false,
    triple_clicked: bool = false,
    right_clicked: bool = false,
    dragging: bool = false,
    drag_delta: math.Vec2 = math.Vec2.zero,
    focused: bool = false,
    focus_activated: bool = false,
    changed: bool = false,
    rect: math.Rect = .{},
};

pub const WrappedLineSpan = struct {
    start: u32 = 0,
    end: u32 = 0,
    width: f32 = 0.0,
};

/// Flat arena-allocated UI node forming the per-frame declarative box tree.
pub const UiBox = struct {
    id: UiId = .none,
    flags: UiFlags = .{},
    layout: LayoutStyle = .{},
    paint: PaintStyle = .{},
    text: TextBoxStyle = .{},
    icon: font_mod.IconId = .none,
    icon_size: f32 = 16.0,
    icon_color: math.Color = math.Color.white,
    icon_trailing: bool = false,
    cursor_shape: platform.CursorShape = .default,
    natural_size: math.Vec2 = math.Vec2.zero,
    cache_hash: u64 = 0,

    // Flat intrusive tree indices (null_box = none)
    parent: BoxIdx = null_box,
    first_child: BoxIdx = null_box,
    last_child: BoxIdx = null_box,
    next_sibling: BoxIdx = null_box,
    prev_sibling: BoxIdx = null_box,
    child_count: u32 = 0,

    // Layout solver outputs (logical UI coordinates)
    computed_size: math.Vec2 = math.Vec2.zero,
    content_size: math.Vec2 = math.Vec2.zero,
    scroll_offset: math.Vec2 = math.Vec2.zero,
    rect: math.Rect = .{},
    clip_rect: math.Rect = .{},
    effective_z: i16 = ZLayer.base,
    wrapped_line_start: u32 = 0,
    wrapped_line_count: u32 = 0,
};

pub inline fn intersectRect(a: math.Rect, b: math.Rect) math.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{
        .x = x0,
        .y = y0,
        .w = @max(0.0, x1 - x0),
        .h = @max(0.0, y1 - y0),
    };
}

pub inline fn rectIsEmpty(r: math.Rect) bool {
    return r.w <= 0.0 or r.h <= 0.0;
}

pub inline fn rectContainsStrict(r: math.Rect, p: math.Vec2) bool {
    return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
}

pub inline fn snapToPixel(val: f32, pixel_scale: f32) f32 {
    if (pixel_scale <= 0.0) return val;
    return @round(val * pixel_scale) / pixel_scale;
}

pub inline fn radiiUniform(r: f32) [4]f32 {
    return .{ r, r, r, r };
}

test "Rect helpers and SizeSpec bounds behave cleanly" {
    const a = math.Rect.init(10, 10, 100, 100);
    const b = math.Rect.init(50, 50, 100, 100);
    const inter = intersectRect(a, b);
    try std.testing.expectApproxEqAbs(@as(f32, 50), inter.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50), inter.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60), inter.w, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60), inter.h, 1e-4);

    const disjoint = intersectRect(a, math.Rect.init(200, 200, 10, 10));
    try std.testing.expect(rectIsEmpty(disjoint));

    try std.testing.expectApproxEqAbs(@as(f32, 12.5), snapToPixel(12.4, 2.0), 1e-4);
}
