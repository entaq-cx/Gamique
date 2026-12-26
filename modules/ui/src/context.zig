//! `UiContext` & `RetainedStore`: Hybrid immediate-declarative + retained-state UI core.
//!
//! Per-frame `UiBox` nodes live in `core.FrameArena`, while persistent interaction state
//! (scroll, animation smoothing, text editing buffers, splitters, popups, optional dirty
//! paint caches) lives in a `UiId`-keyed `RetainedStore` with automatic stale eviction.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const render2d = @import("gamique_render2d");
const id_mod = @import("id.zig");
const style_mod = @import("style.zig");
const theme_mod = @import("theme.zig");
const text_edit_mod = @import("text_edit.zig");
const font_mod = @import("font.zig");
const layout_mod = @import("layout.zig");
const input_mod = @import("input.zig");
const renderer_mod = @import("renderer.zig");

pub const UiId = id_mod.UiId;
pub const BoxIdx = style_mod.BoxIdx;
pub const null_box = style_mod.null_box;
pub const UiBox = style_mod.UiBox;
pub const LayoutStyle = style_mod.LayoutStyle;
pub const PaintStyle = style_mod.PaintStyle;
pub const TextBoxStyle = style_mod.TextBoxStyle;
pub const UiFlags = style_mod.UiFlags;
pub const Interaction = style_mod.Interaction;

pub const RetainedState = struct {
    scroll: math.Vec2 = math.Vec2.zero,
    max_scroll: math.Vec2 = math.Vec2.zero,
    scroll_vel: math.Vec2 = math.Vec2.zero,
    hover_t: f32 = 0.0,
    active_t: f32 = 0.0,
    expanded: bool = true,
    bool_state: bool = false,
    int_state: i32 = 0,
    float_state: f32 = 0.0,
    splitter_ratio: f32 = 0.5,
    popup_open: bool = false,
    text_edit_active: bool = false,
    last_rect: math.Rect = .{},
    last_clip_rect: math.Rect = .{},
    last_parent_clip_rect: math.Rect = .{},
    last_effective_z: i16 = style_mod.ZLayer.base,
    text_edit: ?text_edit_mod.TextEditState = null,
    cached_draw: ?renderer_mod.CachedDrawSlice = null,
    last_touched_frame: u64 = 0,

    pub fn deinit(self: *RetainedState, gpa: Allocator) void {
        if (self.text_edit) |*te| {
            te.deinit(gpa);
            self.text_edit = null;
        }
        if (self.cached_draw) |*cd| {
            cd.deinit(gpa);
            self.cached_draw = null;
        }
    }
};

pub const RetainedStore = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(UiId, RetainedState) = .{},
    evict_after_frames: u64 = 4,

    pub fn init(gpa: Allocator) RetainedStore {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *RetainedStore) void {
        var it = self.map.valueIterator();
        while (it.next()) |st| st.deinit(self.gpa);
        self.map.deinit(self.gpa);
    }

    pub fn get(self: *RetainedStore, id: UiId) ?*RetainedState {
        return self.map.getPtr(id);
    }

    pub fn getConst(self: *const RetainedStore, id: UiId) ?*const RetainedState {
        return self.map.getPtr(id);
    }

    pub fn getOrCreate(self: *RetainedStore, id: UiId, current_frame: u64) !*RetainedState {
        const gop = try self.map.getOrPut(self.gpa, id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .last_touched_frame = current_frame };
        } else {
            gop.value_ptr.last_touched_frame = current_frame;
        }
        return gop.value_ptr;
    }

    pub fn evictStale(self: *RetainedStore, current_frame: u64) u32 {
        if (self.evict_after_frames == 0) return 0;
        var evicted: u32 = 0;
        var stale_keys: [64]UiId = undefined;
        while (true) {
            var n: usize = 0;
            var it = self.map.iterator();
            while (it.next()) |entry| {
                if (current_frame > entry.value_ptr.last_touched_frame + self.evict_after_frames) {
                    stale_keys[n] = entry.key_ptr.*;
                    n += 1;
                    if (n == stale_keys.len) break;
                }
            }
            if (n == 0) break;
            for (stale_keys[0..n]) |k| {
                if (self.map.fetchRemove(k)) |removed| {
                    var val = removed.value;
                    val.deinit(self.gpa);
                    evicted += 1;
                }
            }
            if (n < stale_keys.len) break;
        }
        return evicted;
    }
};

pub const UiCurveRequest = struct {
    box_idx: BoxIdx,
    z_layer: i16,
    p0: math.Vec2, // normalized [0..1] inside box if normalized=true, else logical px offset from box.rect.xy
    p1: math.Vec2,
    p2: math.Vec2 = math.Vec2.zero,
    p3: math.Vec2 = math.Vec2.zero,
    color_start: math.Color,
    color_end: math.Color,
    thickness: f32 = 2.0,
    dash_period: f32 = 0.0,
    segments: u32 = 16,
    is_bezier: bool = false,
    normalized: bool = false,
};

pub const UiOverlayRect = struct {
    box_idx: BoxIdx,
    z_layer: i16,
    rect_rel: math.Rect, // relative to box.rect.xy (or x/w in [0..1] when normalized_x is true)
    color: math.Color,
    color_end: ?math.Color = null,
    gradient_angle_rad: f32 = 0.0,
    border_color: math.Color = math.Color.transparent,
    border_width: f32 = 0.0,
    corner_radius: f32 = 0.0,
    normalized_x: bool = false,
};

pub const UiFrameStats = struct {
    box_count: u32 = 0,
    rect_instances: u32 = 0,
    curve_instances: u32 = 0,
    draw_batches: u32 = 0,
    cache_hits: u32 = 0,
    retained_entries: u32 = 0,
    evicted_entries: u32 = 0,
};

pub const UiContext = struct {
    gpa: Allocator,
    theme: theme_mod.Theme = theme_mod.Theme.obsidian(),
    retained: RetainedStore,
    id_stack: id_mod.IdStack = .{},
    router: input_mod.InputRouter,
    fonts: font_mod.FontSystem,
    renderer: renderer_mod.UiRenderer,
    draw_list: renderer_mod.DrawList,

    // Per-frame state (backed by FrameArena passed to beginFrame)
    frame_arena: Allocator = undefined,
    boxes: std.ArrayList(UiBox) = .empty,
    parent_stack: std.ArrayList(BoxIdx) = .empty,
    wrapped_lines: std.ArrayList(style_mod.WrappedLineSpan) = .empty,
    curve_requests: std.ArrayList(UiCurveRequest) = .empty,
    overlay_rects: std.ArrayList(UiOverlayRect) = .empty,
    hit_records_scratch: std.ArrayList(input_mod.HitRecord) = .empty,

    // Active frame references
    input: *const platform.InputState = undefined,
    window: *platform.Window = undefined,
    dt: f32 = 1.0 / 60.0,
    frame_index: u64 = 0,
    viewport_px_w: u32 = 1280,
    viewport_px_h: u32 = 720,
    pixel_scale_x: f32 = 1.0,
    pixel_scale_y: f32 = 1.0,
    dpi_scale_override: ?f32 = null,
    logical_w: f32 = 1280.0,
    logical_h: f32 = 720.0,
    active_scroll_stack: [32]UiId = @splat(.none),
    active_scroll_depth: usize = 0,
    popup_menu_stack: [8]UiId = @splat(.none),
    popup_menu_depth: usize = 0,
    root_idx: BoxIdx = null_box,
    last_stats: UiFrameStats = .{},

    pub const InitConfig = struct {
        font_atlas_width: u32 = 1024,
        font_atlas_height: u32 = 1024,
        shaders: ?renderer_mod.UiShaderBundle = null,
        theme: ?theme_mod.Theme = null,
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, config: InitConfig) !UiContext {
        var fonts = try font_mod.FontSystem.init(gpa, device, config.font_atlas_width, config.font_atlas_height);
        errdefer fonts.deinit(device);

        var renderer = try renderer_mod.UiRenderer.init(gpa, device, config.shaders);
        errdefer renderer.deinit(device);

        return .{
            .gpa = gpa,
            .theme = config.theme orelse theme_mod.Theme.obsidian(),
            .retained = RetainedStore.init(gpa),
            .router = input_mod.InputRouter.init(gpa),
            .fonts = fonts,
            .renderer = renderer,
            .draw_list = renderer_mod.DrawList.init(gpa),
        };
    }

    pub fn deinit(self: *UiContext, device: *rhi.Device) void {
        self.hit_records_scratch.deinit(self.gpa);
        self.draw_list.deinit();
        self.renderer.deinit(device);
        self.fonts.deinit(device);
        self.router.deinit();
        self.retained.deinit();
    }

    pub fn setTheme(self: *UiContext, new_theme: theme_mod.Theme) void {
        var t = new_theme;
        t.version = self.theme.version +% 1;
        if (t.version == 0) t.version = 1;
        self.theme = t;
    }

    pub fn setThemePreset(self: *UiContext, preset: theme_mod.ThemePreset) void {
        self.setTheme(theme_mod.Theme.fromPreset(preset));
    }

    pub fn setDpiScaleOverride(self: *UiContext, scale: ?f32) void {
        if (scale) |s| {
            self.dpi_scale_override = std.math.clamp(s, 0.1, 16.0);
        } else {
            self.dpi_scale_override = null;
        }
    }

    /// Updates the active frame's logical scale and re-projects pointer coordinates.
    pub fn applyFrameScale(self: *UiContext, scale: f32) void {
        self.applyFrameScaleXY(scale, scale);
    }

    pub fn applyFrameScaleXY(self: *UiContext, scale_x: f32, scale_y: f32) void {
        const sx = std.math.clamp(if (std.math.isFinite(scale_x) and scale_x > 0.0) scale_x else 1.0, 0.1, 16.0);
        const sy = std.math.clamp(if (std.math.isFinite(scale_y) and scale_y > 0.0) scale_y else 1.0, 0.1, 16.0);
        self.pixel_scale_x = sx;
        self.pixel_scale_y = sy;
        self.logical_w = @as(f32, @floatFromInt(self.viewport_px_w)) / sx;
        self.logical_h = @as(f32, @floatFromInt(self.viewport_px_h)) / sy;
        if (self.root_idx != null_box and self.root_idx < self.boxes.items.len) {
            self.boxes.items[self.root_idx].layout.width = .{ .fixed = self.logical_w };
            self.boxes.items[self.root_idx].layout.height = .{ .fixed = self.logical_h };
        }
        self.router.rescalePointer(self.input, sx, sy);
    }

    pub fn restoreFrameScaleXY(self: *UiContext, scale_x: f32, scale_y: f32) void {
        const sx = std.math.clamp(if (std.math.isFinite(scale_x) and scale_x > 0.0) scale_x else 1.0, 0.1, 16.0);
        const sy = std.math.clamp(if (std.math.isFinite(scale_y) and scale_y > 0.0) scale_y else 1.0, 0.1, 16.0);
        self.pixel_scale_x = sx;
        self.pixel_scale_y = sy;
        self.logical_w = @as(f32, @floatFromInt(self.viewport_px_w)) / sx;
        self.logical_h = @as(f32, @floatFromInt(self.viewport_px_h)) / sy;
        if (self.root_idx != null_box and self.root_idx < self.boxes.items.len) {
            self.boxes.items[self.root_idx].layout.width = .{ .fixed = self.logical_w };
            self.boxes.items[self.root_idx].layout.height = .{ .fixed = self.logical_h };
        }
        const inv_sx = if (sx > 0.001) 1.0 / sx else 1.0;
        const inv_sy = if (sy > 0.001) 1.0 / sy else 1.0;
        self.router.mouse_pos = math.Vec2.init(self.input.mouse_x * inv_sx, self.input.mouse_y * inv_sy);
        self.router.mouse_delta = math.Vec2.init(self.input.mouse_dx * inv_sx, self.input.mouse_dy * inv_sy);
    }

    pub fn beginFrameWithScale(
        self: *UiContext,
        arena: Allocator,
        window: *platform.Window,
        input: *const platform.InputState,
        dt: f32,
        scale_x: f32,
        scale_y: f32,
    ) !void {
        const prev = self.dpi_scale_override;
        defer self.dpi_scale_override = prev;
        self.dpi_scale_override = null;
        try self.beginFrame(arena, window, input, dt);
        self.applyFrameScaleXY(scale_x, scale_y);
    }

    pub inline fn effectiveScaleX(self: *const UiContext) f32 {
        return self.pixel_scale_x;
    }

    pub inline fn effectiveScaleY(self: *const UiContext) f32 {
        return self.pixel_scale_y;
    }

    pub fn stats(self: *const UiContext) UiFrameStats {
        return self.last_stats;
    }

    pub fn beginFrame(
        self: *UiContext,
        arena: Allocator,
        window: *platform.Window,
        input: *const platform.InputState,
        dt: f32,
    ) !void {
        self.frame_index += 1;
        self.frame_arena = arena;
        self.window = window;
        self.input = input;
        self.dt = std.math.clamp(dt, 0.0, 0.1);

        self.viewport_px_w = @max(window.pixel_width, 1);
        self.viewport_px_h = @max(window.pixel_height, 1);
        const win_sx = window.pixelScaleX();
        const win_sy = window.pixelScaleY();
        if (self.dpi_scale_override) |ovr| {
            self.pixel_scale_x = ovr;
            self.pixel_scale_y = ovr;
        } else {
            self.pixel_scale_x = if (win_sx > 0.001) win_sx else 1.0;
            self.pixel_scale_y = if (win_sy > 0.001) win_sy else 1.0;
        }
        self.logical_w = @as(f32, @floatFromInt(self.viewport_px_w)) / self.pixel_scale_x;
        self.logical_h = @as(f32, @floatFromInt(self.viewport_px_h)) / self.pixel_scale_y;

        self.boxes = .empty;
        self.parent_stack = .empty;
        self.wrapped_lines = .empty;
        self.curve_requests = .empty;
        self.overlay_rects = .empty;
        self.id_stack.reset();
        self.active_scroll_depth = 0;
        self.popup_menu_depth = 0;

        self.fonts.beginFrame(self.frame_index);
        self.draw_list.clear();
        if (self.renderer.msdf_renderer) |*mr| mr.beginFrame();

        // Feed input coordinates using window pixel scale -> UI logical coords
        self.router.beginFrame(input, self.pixel_scale_x, self.pixel_scale_y, self.dt);

        // Apply mouse wheel scrolling to active scroll container under cursor
        if (self.router.hot_scroll_id.isValid() and (self.router.scroll_delta.x != 0.0 or self.router.scroll_delta.y != 0.0)) {
            if (self.retained.get(self.router.hot_scroll_id)) |st| {
                st.scroll.x = std.math.clamp(st.scroll.x - self.router.scroll_delta.x * 36.0, 0.0, st.max_scroll.x);
                st.scroll.y = std.math.clamp(st.scroll.y - self.router.scroll_delta.y * 42.0, 0.0, st.max_scroll.y);
            }
        }

        // Open root canvas box covering full logical viewport
        self.root_idx = try self.openBox(.{
            .id = UiId.fromLabel(.none, "__gamique_ui_root"),
            .layout = .{
                .direction = .column,
                .width = .{ .fixed = self.logical_w },
                .height = .{ .fixed = self.logical_h },
                .z_layer = style_mod.ZLayer.base,
            },
            .flags = .{ .pass_through = true },
        });
    }

    pub fn pushPopupMenu(self: *UiContext, id: UiId) void {
        if (self.popup_menu_depth < self.popup_menu_stack.len) {
            self.popup_menu_stack[self.popup_menu_depth] = id;
            self.popup_menu_depth += 1;
        }
    }

    pub fn popPopupMenu(self: *UiContext) void {
        if (self.popup_menu_depth > 0) {
            self.popup_menu_depth -= 1;
            self.popup_menu_stack[self.popup_menu_depth] = .none;
        }
    }

    pub fn activePopupMenu(self: *const UiContext) UiId {
        if (self.popup_menu_depth == 0) return .none;
        return self.popup_menu_stack[self.popup_menu_depth - 1];
    }

    pub fn closeAllPopupMenus(self: *UiContext) void {
        for (self.popup_menu_stack[0..self.popup_menu_depth]) |pid| {
            if (pid.isValid()) {
                if (self.retained.get(pid)) |menu_st| menu_st.popup_open = false;
            }
        }
    }

    pub fn pushId(self: *UiContext, label: []const u8) void {
        self.id_stack.push(label);
    }

    pub fn pushIdIndex(self: *UiContext, index: u64) void {
        self.id_stack.pushIndex(index);
    }

    pub fn popId(self: *UiContext) void {
        self.id_stack.pop();
    }

    pub fn makeId(self: *const UiContext, label: []const u8) UiId {
        return self.id_stack.makeId(label);
    }

    pub fn dupeText(self: *UiContext, text: []const u8) ![]const u8 {
        return self.frame_arena.dupe(u8, text);
    }

    pub fn fmtText(self: *UiContext, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.frame_arena, fmt, args);
    }

    pub fn currentParent(self: *const UiContext) BoxIdx {
        if (self.parent_stack.items.len == 0) return null_box;
        return self.parent_stack.items[self.parent_stack.items.len - 1];
    }

    pub fn openBox(self: *UiContext, desc: UiBox) !BoxIdx {
        try self.boxes.ensureUnusedCapacity(self.frame_arena, 1);
        try self.parent_stack.ensureUnusedCapacity(self.frame_arena, 1);

        const idx: BoxIdx = @intCast(self.boxes.items.len);
        var box = desc;
        box.parent = self.currentParent();
        box.first_child = null_box;
        box.last_child = null_box;
        box.next_sibling = null_box;
        box.prev_sibling = null_box;
        box.child_count = 0;

        if (box.parent != null_box) {
            const p = &self.boxes.items[box.parent];
            box.prev_sibling = p.last_child;
            if (p.last_child != null_box) {
                self.boxes.items[p.last_child].next_sibling = idx;
            } else {
                p.first_child = idx;
            }
            p.last_child = idx;
            p.child_count += 1;
        }

        self.boxes.appendAssumeCapacity(box);
        self.parent_stack.appendAssumeCapacity(idx);
        if (box.flags.is_modal) {
            const parent_z: i16 = if (box.parent != null_box) self.boxes.items[box.parent].layout.z_layer else style_mod.ZLayer.base;
            self.router.notifyModalLayer(@max(parent_z, box.layout.z_layer));
        }
        if ((box.flags.scrollable_x or box.flags.scrollable_y) and box.id.isValid() and self.active_scroll_depth < self.active_scroll_stack.len) {
            self.active_scroll_stack[self.active_scroll_depth] = box.id;
            self.active_scroll_depth += 1;
        }
        return idx;
    }

    pub fn closeBox(self: *UiContext) void {
        if (self.parent_stack.items.len <= 1) return; // keep root open until endFrame
        const closed = self.parent_stack.pop().?;
        const b = &self.boxes.items[closed];
        if ((b.flags.scrollable_x or b.flags.scrollable_y) and b.id.isValid() and self.active_scroll_depth > 0) {
            self.active_scroll_depth -= 1;
        }
    }

    pub fn leafBox(self: *UiContext, desc: UiBox) !BoxIdx {
        const idx = try self.openBox(desc);
        self.closeBox();
        return idx;
    }

    pub fn beginPanel(self: *UiContext, label: []const u8, layout: LayoutStyle) !BoxIdx {
        const id = self.makeId(label);
        return self.openBox(.{
            .id = id,
            .layout = layout,
            .paint = .{
                .bg_color = self.theme.bg_panel,
                .border_color = self.theme.border_subtle,
                .border_width = self.theme.border_width,
                .corner_radius = style_mod.radiiUniform(self.theme.corner_md),
            },
            .flags = .{
                .draw_background = true,
                .draw_border = true,
            },
        });
    }

    pub fn endPanel(self: *UiContext) void {
        self.closeBox();
    }

    pub fn beginRow(self: *UiContext, gap: f32) !BoxIdx {
        return self.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .gap = gap,
                .cross_align = .center,
            },
        });
    }

    pub fn endRow(self: *UiContext) void {
        self.closeBox();
    }

    pub fn beginColumn(self: *UiContext, gap: f32) !BoxIdx {
        return self.openBox(.{
            .layout = .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .gap = gap,
            },
        });
    }

    pub fn endColumn(self: *UiContext) void {
        self.closeBox();
    }

    pub fn beginOverlay(self: *UiContext, id: UiId, layout: LayoutStyle, paint: PaintStyle, flags: UiFlags) !BoxIdx {
        var l = layout;
        l.position_mode = .overlay_root;
        if (l.z_layer == style_mod.ZLayer.base) l.z_layer = style_mod.ZLayer.popup;
        return self.openBox(.{
            .id = id,
            .layout = l,
            .paint = paint,
            .flags = flags,
        });
    }

    pub fn endOverlay(self: *UiContext) void {
        self.closeBox();
    }

    pub fn spacer(self: *UiContext) !void {
        _ = try self.leafBox(.{
            .layout = .{ .width = .{ .grow = .{} }, .height = .{ .grow = .{} } },
        });
    }

    pub fn interactionFor(self: *const UiContext, id: UiId) Interaction {
        if (self.retained.getConst(id)) |st| {
            return self.router.interactionFor(id, st.last_rect, .{
                .clickable = true,
                .focusable = true,
            });
        }
        return self.router.interactionFor(id, .{}, .{ .clickable = true, .focusable = true });
    }

    pub fn retainedState(self: *UiContext, id: UiId) !*RetainedState {
        return self.retained.getOrCreate(id, self.frame_index);
    }

    pub fn smoothHoverActive(self: *UiContext, id: UiId, inter: Interaction) !struct { hover_t: f32, active_t: f32 } {
        const st = try self.retained.getOrCreate(id, self.frame_index);
        const speed = @min(1.0, self.dt * 16.0);
        const target_h: f32 = if (inter.hovered or inter.focused) 1.0 else 0.0;
        const target_a: f32 = if (inter.pressed) 1.0 else 0.0;
        st.hover_t += (target_h - st.hover_t) * speed;
        st.active_t += (target_a - st.active_t) * speed;
        return .{ .hover_t = st.hover_t, .active_t = st.active_t };
    }

    pub fn addCurveRequest(self: *UiContext, req: UiCurveRequest) !void {
        try self.curve_requests.append(self.frame_arena, req);
    }

    pub fn addOverlayRect(self: *UiContext, req: UiOverlayRect) !void {
        try self.overlay_rects.append(self.frame_arena, req);
    }

    pub fn endFrame(self: *UiContext, window: *platform.Window) !void {
        // 1. Run 4-stage linear Flexbox & constraint solver
        const scroll_ctx: layout_mod.ScrollLookup = .{
            .ctx = self,
            .get_fn = struct {
                fn get(ctx: ?*anyopaque, id: UiId) math.Vec2 {
                    const self_ctx: *UiContext = @ptrCast(@alignCast(ctx.?));
                    if (!id.isValid()) return math.Vec2.zero;
                    if (self_ctx.retained.get(id)) |st| return st.scroll;
                    return math.Vec2.zero;
                }
            }.get,
            .clamp_fn = struct {
                fn clamp(ctx: ?*anyopaque, id: UiId, clamped: math.Vec2, max_scroll: math.Vec2) void {
                    const self_ctx: *UiContext = @ptrCast(@alignCast(ctx.?));
                    if (!id.isValid()) return;
                    if (self_ctx.retained.get(id)) |st| {
                        st.scroll = clamped;
                        st.max_scroll = max_scroll;
                    }
                }
            }.clamp,
        };

        try layout_mod.solveLayout(
            self.frame_arena,
            self.boxes.items,
            self.root_idx,
            self.logical_w,
            self.logical_h,
            self.pixel_scale_x,
            self.pixel_scale_y,
            &self.fonts,
            &self.wrapped_lines,
            scroll_ctx,
        );

        // 2. Build next-frame hit/focus table and persist widget rects into RetainedStore
        self.hit_records_scratch.clearRetainingCapacity();
        for (self.boxes.items, 0..) |*box, bi| {
            const scroll_parent: UiId = if (box.parent != null_box) blk: {
                var p = box.parent;
                var found: UiId = .none;
                while (p != null_box) : (p = self.boxes.items[p].parent) {
                    const pb = &self.boxes.items[p];
                    if ((pb.flags.scrollable_x or pb.flags.scrollable_y) and pb.id.isValid()) {
                        found = pb.id;
                        break;
                    }
                }
                break :blk found;
            } else .none;

            if (box.id.isValid()) {
                const st = try self.retained.getOrCreate(box.id, self.frame_index);
                st.last_rect = box.rect;
                st.last_clip_rect = box.clip_rect;
                st.last_parent_clip_rect = if (box.parent != null_box)
                    self.boxes.items[box.parent].clip_rect
                else
                    math.Rect.init(0, 0, self.logical_w, self.logical_h);
                st.last_effective_z = box.effective_z;
                if (box.flags.clickable or box.flags.draggable or box.flags.focusable or
                    box.flags.scrollable_x or box.flags.scrollable_y or box.flags.drop_target or
                    box.flags.is_popup or box.flags.is_modal)
                {
                    try self.hit_records_scratch.append(self.gpa, .{
                        .id = box.id,
                        .rect = box.rect,
                        .clip_rect = box.clip_rect,
                        .z_layer = box.effective_z,
                        .order = @intCast(bi),
                        .flags = box.flags,
                        .cursor_shape = box.cursor_shape,
                        .scroll_parent_id = scroll_parent,
                    });
                }
            }
        }
        try self.router.replaceHitRecords(self.hit_records_scratch.items);

        // 3. Emit DrawList (converting logical coords to physical pixels).
        // If DynamicFontAtlas evicted/cleared mid-frame, re-emit once so every UV in
        // this frame references the fresh atlas layout.
        var emit_pass: u8 = 0;
        while (emit_pass < 2) : (emit_pass += 1) {
            const atlas_gen_before = self.fonts.atlas.eviction_count;
            if (emit_pass > 0) {
                self.draw_list.clear();
            }
            if (self.root_idx != null_box) {
                try self.emitSubtree(self.root_idx);
            }

            // Emit custom curves attached to boxes (PlotLines, CurveEditor, connectors)
            const sx = self.pixel_scale_x;
            const sy = self.pixel_scale_y;
            const sc_avg = (sx + sy) * 0.5;
            for (self.curve_requests.items) |req| {
                if (req.box_idx >= self.boxes.items.len) continue;
                const b = &self.boxes.items[req.box_idx];
                const clip_px = scaleRect(b.clip_rect, sx, sy);
                const origin_x = b.rect.x;
                const origin_y = b.rect.y;
                const z_eff = b.effective_z +| req.z_layer;
                const toPx = struct {
                    fn f(p: math.Vec2, rect: math.Rect, ox: f32, oy: f32, psx: f32, psy: f32, norm: bool) math.Vec2 {
                        if (norm) {
                            return math.Vec2.init((rect.x + p.x * rect.w) * psx, (rect.y + p.y * rect.h) * psy);
                        }
                        return math.Vec2.init((ox + p.x) * psx, (oy + p.y) * psy);
                    }
                }.f;
                const p0 = toPx(req.p0, b.rect, origin_x, origin_y, sx, sy, req.normalized);
                const p1 = toPx(req.p1, b.rect, origin_x, origin_y, sx, sy, req.normalized);
                if (req.is_bezier) {
                    const p2 = toPx(req.p2, b.rect, origin_x, origin_y, sx, sy, req.normalized);
                    const p3 = toPx(req.p3, b.rect, origin_x, origin_y, sx, sy, req.normalized);
                    try self.draw_list.addCubicBezier(z_eff, clip_px, p0, p1, p2, p3, req.color_start, req.color_end, req.thickness * sc_avg, req.segments);
                } else {
                    try self.draw_list.addCurveSegment(z_eff, clip_px, p0, p1, req.color_start, req.color_end, req.thickness * sc_avg, req.dash_period * sc_avg, 0.0);
                }
            }

            // Emit custom widget overlay rects (selection highlight, caret, swatches, gradient stops)
            for (self.overlay_rects.items) |ov| {
                if (ov.box_idx >= self.boxes.items.len) continue;
                const b = &self.boxes.items[ov.box_idx];
                const rel_x = if (ov.normalized_x) ov.rect_rel.x * b.rect.w else ov.rect_rel.x;
                const rel_w = if (ov.normalized_x) ov.rect_rel.w * b.rect.w else ov.rect_rel.w;
                const r_log = math.Rect.init(b.rect.x + rel_x, b.rect.y + ov.rect_rel.y, rel_w, ov.rect_rel.h);
                const r_px = scaleRect(r_log, sx, sy);
                const c_px = scaleRect(b.clip_rect, sx, sy);
                const z_eff = b.effective_z +| ov.z_layer;
                try self.draw_list.addRect(
                    z_eff,
                    r_px,
                    c_px,
                    ov.color,
                    ov.color_end orelse ov.color,
                    ov.gradient_angle_rad,
                    ov.border_color,
                    ov.border_width * sc_avg,
                    style_mod.radiiUniform(ov.corner_radius * sc_avg),
                    1.0,
                );
            }

            // Render keyboard/gamepad focus ring at widget's effective Z and parent clip rect
            if (self.router.focus_nav_active and self.router.focused_id.isValid()) {
                if (self.retained.get(self.router.focused_id)) |st| {
                    const fr = math.Rect.init(st.last_rect.x - 2.0, st.last_rect.y - 2.0, st.last_rect.w + 4.0, st.last_rect.h + 4.0);
                    try self.draw_list.addRect(
                        st.last_effective_z +| 1,
                        scaleRect(fr, sx, sy),
                        scaleRect(st.last_parent_clip_rect, sx, sy),
                        math.Color.transparent,
                        math.Color.transparent,
                        0.0,
                        self.theme.focus_ring,
                        2.0 * sc_avg,
                        style_mod.radiiUniform((self.theme.corner_sm + 2.0) * sc_avg),
                        1.0,
                    );
                }
            }

            // Render drag-and-drop preview pill on Tooltip Z-layer
            if (self.router.drag_drop.active and self.router.drag_drop.previewLabel().len > 0) {
                const lbl = self.router.drag_drop.previewLabel();
                const tw = self.fonts.measureSingleLine(lbl, 0, self.theme.font_size_small, false);
                const pill = math.Rect.init(self.router.mouse_pos.x + 14.0, self.router.mouse_pos.y + 12.0, tw + 18.0, 24.0);
                const full_clip = math.Rect.init(0, 0, @floatFromInt(self.viewport_px_w), @floatFromInt(self.viewport_px_h));
                try self.draw_list.addRect(
                    style_mod.ZLayer.tooltip,
                    scaleRect(pill, sx, sy),
                    full_clip,
                    self.theme.bg_elevated,
                    self.theme.bg_elevated,
                    0.0,
                    self.theme.accent,
                    1.0 * sc_avg,
                    style_mod.radiiUniform(self.theme.corner_sm * sc_avg),
                    0.95,
                );
                try self.emitTextRaw(lbl, pill.x + 9.0, pill.y + 16.0, 0, self.theme.font_size_small, self.theme.text_primary, full_clip, style_mod.ZLayer.tooltip, 1.0);
            }

            if (self.fonts.atlas.eviction_count == atlas_gen_before) break;
        }

        try self.draw_list.finalize();

        // 4. Reconcile OS cursor & IME text area, evict stale retained entries
        self.router.endFrame(window);
        const evicted = self.retained.evictStale(self.frame_index);

        const ds = self.draw_list.stats();
        self.last_stats = .{
            .box_count = @intCast(self.boxes.items.len),
            .rect_instances = ds.rect_instances,
            .curve_instances = ds.curve_instances,
            .draw_batches = ds.draw_batches,
            .cache_hits = ds.cache_hits,
            .retained_entries = @intCast(self.retained.map.count()),
            .evicted_entries = evicted,
        };
    }

    fn emitSubtree(self: *UiContext, idx: BoxIdx) !void {
        const box = &self.boxes.items[idx];
        const use_cache = box.flags.cache_draw_commands and box.id.isValid();
        var cache_rect_start: usize = 0;
        var cache_curve_start: usize = 0;
        var cache_msdf_start: usize = 0;
        var cache_cmd_start: usize = 0;

        if (use_cache) {
            if (self.retained.get(box.id)) |st| {
                if (st.cached_draw) |*cd| {
                    if (cd.hash == box.cache_hash and
                        cd.theme_version == self.theme.version and
                        cd.atlas_eviction_count == self.fonts.atlas.eviction_count and
                        @abs(cd.scale_x - self.pixel_scale_x) < 1e-4 and
                        @abs(cd.scale_y - self.pixel_scale_y) < 1e-4 and
                        @abs(cd.rect_bounds.x - box.rect.x) < 0.5 and
                        @abs(cd.rect_bounds.y - box.rect.y) < 0.5 and
                        @abs(cd.rect_bounds.w - box.rect.w) < 0.5 and
                        @abs(cd.rect_bounds.h - box.rect.h) < 0.5 and
                        @abs(cd.clip_bounds.x - box.clip_rect.x) < 0.5 and
                        @abs(cd.clip_bounds.y - box.clip_rect.y) < 0.5 and
                        @abs(cd.clip_bounds.w - box.clip_rect.w) < 0.5 and
                        @abs(cd.clip_bounds.h - box.clip_rect.h) < 0.5)
                    {
                        try self.draw_list.replayCached(cd, box.effective_z);
                        return;
                    }
                }
            }
            self.draw_list.breakBatch();
            cache_rect_start = self.draw_list.rects.items.len;
            cache_curve_start = self.draw_list.curves.items.len;
            cache_msdf_start = self.draw_list.msdf_instances.items.len;
            cache_cmd_start = self.draw_list.cmds.items.len;
        }

        try self.emitBox(box);

        var child = box.first_child;
        while (child != null_box) : (child = self.boxes.items[child].next_sibling) {
            try self.emitSubtree(child);
        }

        if (use_cache) {
            const st = try self.retained.getOrCreate(box.id, self.frame_index);
            if (st.cached_draw) |*old| {
                old.deinit(self.gpa);
                st.cached_draw = null;
            }
            const rects_slice = self.draw_list.rects.items[cache_rect_start..];
            const curves_slice = self.draw_list.curves.items[cache_curve_start..];
            const msdf_slice = self.draw_list.msdf_instances.items[cache_msdf_start..];
            const cmds_slice = self.draw_list.cmds.items[cache_cmd_start..];
            var rel_cmds = try self.gpa.alloc(renderer_mod.DrawCmd, cmds_slice.len);
            defer self.gpa.free(rel_cmds);
            for (cmds_slice, 0..) |c, ci| {
                var rc = c;
                rc.z_layer = c.z_layer -| box.effective_z;
                rc.first_instance -= @intCast(switch (c.kind) {
                    .rect => cache_rect_start,
                    .curve => cache_curve_start,
                    .msdf => cache_msdf_start,
                });
                rel_cmds[ci] = rc;
            }
            st.cached_draw = try renderer_mod.CachedDrawSlice.cloneFrom(
                self.gpa,
                box.cache_hash,
                self.theme.version,
                self.fonts.atlas.eviction_count,
                self.pixel_scale_x,
                self.pixel_scale_y,
                box.rect,
                box.clip_rect,
                rects_slice,
                curves_slice,
                msdf_slice,
                rel_cmds,
            );
            self.draw_list.breakBatch();
        }
    }

    fn emitBox(self: *UiContext, box: *const UiBox) !void {
        const sx = self.pixel_scale_x;
        const sy = self.pixel_scale_y;
        const sc_avg = (sx + sy) * 0.5;
        const rect_px = scaleRect(box.rect, sx, sy);
        const clip_px = scaleRect(box.clip_rect, sx, sy);
        const radii_px = [4]f32{
            box.paint.corner_radius[0] * sc_avg,
            box.paint.corner_radius[1] * sc_avg,
            box.paint.corner_radius[2] * sc_avg,
            box.paint.corner_radius[3] * sc_avg,
        };
        const z = box.effective_z;
        const op = box.paint.opacity;

        // Shadow behind box (clipped strictly to parent clip rect so it stays inside scroll areas)
        if (box.paint.shadow_blur > 0.01 and box.paint.shadow_color.a > 0.001) {
            const sr = math.Rect.init(
                box.rect.x + box.paint.shadow_offset.x,
                box.rect.y + box.paint.shadow_offset.y,
                box.rect.w,
                box.rect.h,
            );
            const pad = box.paint.shadow_blur * 2.5 + @max(box.paint.shadow_spread, 0.0) + 4.0;
            const parent_clip = if (box.parent != null_box and box.parent < self.boxes.items.len)
                self.boxes.items[box.parent].clip_rect
            else
                math.Rect.init(0, 0, self.logical_w, self.logical_h);
            const shadow_bounds = math.Rect.init(sr.x - pad, sr.y - pad, sr.w + pad * 2.0, sr.h + pad * 2.0);
            const shadow_clip = scaleRect(style_mod.intersectRect(parent_clip, shadow_bounds), sx, sy);
            try self.draw_list.addShadow(
                z,
                scaleRect(sr, sx, sy),
                shadow_clip,
                box.paint.shadow_color,
                box.paint.shadow_blur * sc_avg,
                box.paint.shadow_spread * sc_avg,
                radii_px,
                op,
            );
        }

        // Background & Border
        if (box.flags.draw_background or box.flags.draw_border) {
            const top = if (box.flags.draw_background) box.paint.bg_color else math.Color.transparent;
            const bot = if (box.flags.draw_background) (box.paint.bg_color_end orelse box.paint.bg_color) else math.Color.transparent;
            const bc = if (box.flags.draw_border) box.paint.border_color else math.Color.transparent;
            const bw = if (box.flags.draw_border) box.paint.border_width * sc_avg else 0.0;
            try self.draw_list.addRect(z, rect_px, clip_px, top, bot, box.paint.gradient_angle_rad, bc, bw, radii_px, op);
        }

        // Texture / 9-slice / Embedded offscreen viewport
        if (box.flags.draw_texture and box.paint.texture.isValid()) {
            if (box.paint.nine_slice) |ns| {
                const scaled_ns: style_mod.Edges = .{
                    .top = ns.top * sy,
                    .right = ns.right * sx,
                    .bottom = ns.bottom * sy,
                    .left = ns.left * sx,
                };
                const scaled_tex_size = math.Vec2.init(box.paint.texture_size.x * sx, box.paint.texture_size.y * sy);
                try self.draw_list.addNineSlice(z, rect_px, clip_px, box.paint.texture, box.paint.uv_rect, scaled_ns, scaled_tex_size, math.Color.white, box.paint.nearest_sampler, op);
            } else {
                const bc = if (box.flags.draw_border) box.paint.border_color else math.Color.transparent;
                const bw = if (box.flags.draw_border) box.paint.border_width * sc_avg else 0.0;
                try self.draw_list.addTexturedRect(z, rect_px, clip_px, box.paint.texture, box.paint.uv_rect, math.Color.white, radii_px, bc, bw, box.paint.nearest_sampler, op);
            }
        }

        // Built-in vector icon (leading or trailing)
        var text_x_offset: f32 = 0.0;
        var text_x_trail_reserve: f32 = 0.0;
        if (box.flags.draw_icon and box.icon != .none) {
            const ic_px = box.icon_size * sc_avg;
            const g = self.fonts.getIcon(box.icon, ic_px);
            if (g.width > 0.0 and g.height > 0.0) {
                const iy = box.rect.y + (box.rect.h - box.icon_size) * 0.5;
                const ix = if (box.icon_trailing)
                    box.rect.x + box.rect.w - box.layout.padding.right - box.icon_size
                else if (box.flags.draw_text and box.text.text.len > 0)
                    box.rect.x + box.layout.padding.left
                else
                    box.rect.x + (box.rect.w - box.icon_size) * 0.5;
                const icon_rect_px = math.Rect.init(@round(ix * sx), @round(iy * sy), box.icon_size * sx, box.icon_size * sy);
                try self.draw_list.addGlyphRect(z, icon_rect_px, clip_px, self.fonts.atlas.texture, g.uv_rect, box.icon_color, op);
            }
            if (box.icon_trailing) {
                text_x_trail_reserve = box.icon_size + box.layout.gap;
            } else {
                text_x_offset = box.icon_size + box.layout.gap;
            }
        }

        // Text (Dynamic HiDPI atlas or interleaved Z-ordered & clipped MSDF bridge)
        if (box.flags.draw_text and box.text.text.len > 0) {
            const inner_w = @max(0.0, box.rect.w - box.layout.padding.horizontal() - text_x_offset - text_x_trail_reserve);
            if (box.text.use_msdf and self.fonts.msdf_font != null and self.renderer.msdf_renderer != null) {
                const mf = self.fonts.msdf_font.?;
                const mr = &self.renderer.msdf_renderer.?;
                const tx_log = switch (box.text.align_mode) {
                    .left => box.rect.x + box.layout.padding.left + text_x_offset,
                    .center => box.rect.x + box.layout.padding.left + text_x_offset + inner_w * 0.5,
                    .right => box.rect.x + box.layout.padding.left + text_x_offset + inner_w,
                };
                const inner_h_msdf = @max(0.0, box.rect.h - box.layout.padding.vertical());
                const ty_log = if (box.text.valign == .top)
                    box.rect.y + box.layout.padding.top
                else
                    box.rect.y + box.layout.padding.top + @max(0.0, (inner_h_msdf - box.text.font_size) * 0.5);
                const first_inst: u32 = @intCast(self.draw_list.msdf_instances.items.len);
                const count = try mr.layoutTextInstances(
                    self.draw_list.gpa,
                    mf,
                    box.text.text,
                    math.Vec2.init(tx_log * sx, ty_log * sy),
                    .{
                        .font_size = box.text.font_size * sc_avg,
                        .color = box.text.color,
                        .outline_color = box.text.outline_color,
                        .outline_width = box.text.outline_width,
                        .align_mode = switch (box.text.align_mode) {
                            .left => .left,
                            .center => .center,
                            .right => .right,
                        },
                        .max_width = if (box.text.wrap != .none) inner_w * sx else null,
                        .y_down = true,
                    },
                    &self.draw_list.msdf_instances,
                );
                if (count > 0) {
                    try self.draw_list.addMsdfCmd(
                        z,
                        mf.texture,
                        clip_px,
                        .{
                            @floatFromInt(mf.metrics.atlas_width),
                            @floatFromInt(mf.metrics.atlas_height),
                            mf.metrics.px_range,
                            box.text.outline_width,
                        },
                        first_inst,
                        count,
                    );
                }
                return;
            }

            const slot: font_mod.FontSlotIdx = @intFromEnum(box.text.font_slot);
            const inner_h = @max(0.0, box.rect.h - box.layout.padding.vertical());
            const line_h = box.text.font_size * box.text.line_height_scale;
            const asc = self.fonts.ascenderNormalized(slot) * box.text.font_size;
            const cap_h = self.fonts.capHeightNormalized(slot) * box.text.font_size;

            if (box.wrapped_line_count > 0) {
                const total_h = @as(f32, @floatFromInt(box.wrapped_line_count)) * line_h;
                var y = if (box.text.valign == .top)
                    box.rect.y + box.layout.padding.top + asc
                else
                    box.rect.y + box.layout.padding.top + @max(0.0, (inner_h - total_h) * 0.5) + asc;
                for (0..box.wrapped_line_count) |li| {
                    const span = self.wrapped_lines.items[box.wrapped_line_start + li];
                    const line = box.text.text[span.start..span.end];
                    const x = switch (box.text.align_mode) {
                        .left => box.rect.x + box.layout.padding.left + text_x_offset,
                        .center => box.rect.x + box.layout.padding.left + text_x_offset + (inner_w - span.width) * 0.5,
                        .right => box.rect.x + box.layout.padding.left + text_x_offset + (inner_w - span.width),
                    };
                    try self.emitTextRaw(line, x, y, slot, box.text.font_size, box.text.color, clip_px, z, op);
                    y += line_h;
                }
            } else {
                const y = if (box.text.valign == .top)
                    box.rect.y + box.layout.padding.top + asc
                else
                    box.rect.y + box.layout.padding.top + (inner_h + cap_h) * 0.5;
                const full_w = self.fonts.measureSingleLine(box.text.text, slot, box.text.font_size, false);
                if (box.text.overflow == .ellipsis and full_w > inner_w + 0.5) {
                    const ellipsis = "...";
                    const ell_w = self.fonts.measureSingleLine(ellipsis, slot, box.text.font_size, false);
                    const start_x = box.rect.x + box.layout.padding.left + text_x_offset;
                    if (inner_w <= ell_w) {
                        try self.emitTextRaw(box.text.text, start_x, y, slot, box.text.font_size, box.text.color, clip_px, z, op);
                    } else {
                        const avail = inner_w - ell_w;
                        var cur_w: f32 = 0.0;
                        var cut: usize = 0;
                        var prev_cp: ?u21 = null;
                        var idx: usize = 0;
                        while (idx < box.text.text.len) {
                            const dec = font_mod.decodeUtf8(box.text.text, idx);
                            if (dec.cp == '\r' or dec.cp == '\n') {
                                idx = dec.next;
                                continue;
                            }
                            const kw = if (prev_cp) |p| self.fonts.getKerningPx(slot, p, dec.cp, box.text.font_size) else 0.0;
                            const adv = if (dec.cp == '\t')
                                self.fonts.glyphAdvanceLogical(slot, ' ', box.text.font_size) * 4.0
                            else
                                self.fonts.glyphAdvanceLogical(slot, dec.cp, box.text.font_size);
                            if (cur_w + kw + adv > avail) break;
                            cur_w += kw + adv;
                            cut = dec.next;
                            prev_cp = if (dec.cp == '\t') null else dec.cp;
                            idx = dec.next;
                        }
                        if (cut > 0) {
                            try self.emitTextRaw(box.text.text[0..cut], start_x, y, slot, box.text.font_size, box.text.color, clip_px, z, op);
                        }
                        try self.emitTextRaw(ellipsis, start_x + cur_w, y, slot, box.text.font_size, box.text.color, clip_px, z, op);
                    }
                } else {
                    const x = switch (box.text.align_mode) {
                        .left => box.rect.x + box.layout.padding.left + text_x_offset,
                        .center => box.rect.x + box.layout.padding.left + text_x_offset + (inner_w - full_w) * 0.5,
                        .right => box.rect.x + box.layout.padding.left + text_x_offset + (inner_w - full_w),
                    };
                    try self.emitTextRaw(box.text.text, x, y, slot, box.text.font_size, box.text.color, clip_px, z, op);
                }
            }
        }
    }

    fn emitTextRaw(
        self: *UiContext,
        text: []const u8,
        x_logical: f32,
        baseline_y_logical: f32,
        slot: font_mod.FontSlotIdx,
        font_size_logical: f32,
        color: math.Color,
        clip_px: math.Rect,
        z_layer: i16,
        opacity: f32,
    ) !void {
        const sx = self.pixel_scale_x;
        const sy = self.pixel_scale_y;
        const px_size = font_size_logical * sy;
        var pen_x = x_logical * sx;
        const base_y = @round(baseline_y_logical * sy);
        var prev_cp: ?u21 = null;

        var idx: usize = 0;
        while (idx < text.len) {
            const dec = font_mod.decodeUtf8(text, idx);
            idx = dec.next;
            if (dec.cp == '\r' or dec.cp == '\n') continue;
            if (dec.cp == '\t') {
                pen_x += self.fonts.glyphAdvanceLogical(slot, ' ', px_size) * 4.0;
                prev_cp = null;
                continue;
            }
            if (prev_cp) |p| pen_x += self.fonts.getKerningPx(slot, p, dec.cp, px_size);
            const pen_floor = @floor(pen_x);
            const frac = pen_x - pen_floor;
            const sub_x: u2 = @intFromFloat(@min(3.0, @floor(frac * 4.0)));
            const g = self.fonts.getGlyphSubpixel(slot, dec.cp, px_size, sub_x);
            if (g.width > 0.0 and g.height > 0.0) {
                const gr = math.Rect.init(
                    pen_floor + g.offset_x,
                    base_y + g.offset_y,
                    g.width,
                    g.height,
                );
                try self.draw_list.addGlyphRect(z_layer, gr, clip_px, self.fonts.atlas.texture, g.uv_rect, color, opacity);
            }
            pen_x += g.advance_px;
            prev_cp = dec.cp;
        }
    }

    pub fn upload(self: *UiContext, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        try self.renderer.upload(device, copy_pass, &self.draw_list, &self.fonts);
    }

    pub fn render(self: *const UiContext, pass: *rhi.RenderPass, viewport_w: u32, viewport_h: u32) void {
        self.renderer.render(pass, &self.draw_list, viewport_w, viewport_h);
    }

    pub inline fn wantsPointer(self: *const UiContext) bool {
        return self.router.wantsPointer();
    }

    pub inline fn wantsKeyboard(self: *const UiContext) bool {
        return self.router.wantsKeyboard();
    }

    pub inline fn wantsGamepad(self: *const UiContext) bool {
        return self.router.wantsGamepad();
    }
};

fn scaleRect(r: math.Rect, sx: f32, sy: f32) math.Rect {
    return .{
        .x = r.x * sx,
        .y = r.y * sy,
        .w = r.w * sx,
        .h = r.h * sy,
    };
}
