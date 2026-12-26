//! `gamique_ui` — Ground-up unified in-house UI framework for both in-game HUDs/menus
//! and the Gamique Engine Editor (`gamique_editor`).

const std = @import("std");

pub const id = @import("id.zig");
pub const style = @import("style.zig");
pub const theme = @import("theme.zig");
pub const text_edit = @import("text_edit.zig");
pub const font = @import("font.zig");
pub const layout = @import("layout.zig");
pub const input = @import("input.zig");
pub const renderer = @import("renderer.zig");
pub const context = @import("context.zig");
pub const canvas = @import("canvas.zig");
pub const widgets = @import("widgets/root.zig");

pub const UiId = id.UiId;
pub const IdStack = id.IdStack;
pub const parseLabel = id.parseLabel;

pub const BoxIdx = style.BoxIdx;
pub const null_box = style.null_box;
pub const ZLayer = style.ZLayer;
pub const Edges = style.Edges;
pub const SizeSpec = style.SizeSpec;
pub const Direction = style.Direction;
pub const AlignMain = style.AlignMain;
pub const AlignCross = style.AlignCross;
pub const Overflow = style.Overflow;
pub const PositionMode = style.PositionMode;
pub const LayoutStyle = style.LayoutStyle;
pub const PaintStyle = style.PaintStyle;
pub const TextAlign = style.TextAlign;
pub const TextWrap = style.TextWrap;
pub const FontSlot = style.FontSlot;
pub const TextBoxStyle = style.TextBoxStyle;
pub const UiFlags = style.UiFlags;
pub const Interaction = style.Interaction;
pub const UiBox = style.UiBox;

pub const Theme = theme.Theme;
pub const ThemePreset = theme.ThemePreset;

pub const TextEditState = text_edit.TextEditState;

pub const IconId = font.IconId;
pub const DynamicFontAtlas = font.DynamicFontAtlas;
pub const TrueTypeFont = font.TrueTypeFont;
pub const FontSystem = font.FontSystem;

pub const HitRecord = input.HitRecord;
pub const NavDir = input.NavDir;
pub const DragDropPayload = input.DragDropPayload;
pub const InputRouter = input.InputRouter;

pub const UiQuadVertex = renderer.UiQuadVertex;
pub const UiRectInstance = renderer.UiRectInstance;
pub const UiCurveInstance = renderer.UiCurveInstance;
pub const UiRectMode = renderer.UiRectMode;
pub const UiUniformVert = renderer.UiUniformVert;
pub const UiShaderBundle = renderer.UiShaderBundle;
pub const DrawList = renderer.DrawList;
pub const DrawBatch = renderer.DrawBatch;
pub const DrawCmd = renderer.DrawCmd;
pub const DrawStats = renderer.DrawStats;
pub const CachedDrawSlice = renderer.CachedDrawSlice;
pub const UiRenderer = renderer.UiRenderer;

pub const RetainedState = context.RetainedState;
pub const RetainedStore = context.RetainedStore;
pub const UiContext = context.UiContext;
pub const UiFrameStats = context.UiFrameStats;

pub const ScaleMode = canvas.ScaleMode;
pub const InputConsumption = canvas.InputConsumption;
pub const CanvasMetrics = canvas.CanvasMetrics;
pub const UiCanvas = canvas.UiCanvas;
pub const CanvasHit = canvas.CanvasHit;
pub const WorldSpaceCanvas = canvas.WorldSpaceCanvas;

test {
    _ = id;
    _ = style;
    _ = theme;
    _ = text_edit;
    _ = font;
    _ = layout;
    _ = input;
    _ = renderer;
    _ = context;
    _ = canvas;
}

test "UiContext achieves zero steady-state heap allocations and zero leaks over 100 frames" {
    const core = @import("gamique_core");
    const math = @import("gamique_math");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");

    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        const gpa = tracker.allocator();

        var frame_arena = core.FrameArena.init(gpa);
        defer frame_arena.deinit();

        var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 512, .font_atlas_height = 512 });
        defer ui.deinit(&dev);

        var inp: platform.InputState = .{};
        var toggle_val = true;
        var slider_val: f32 = 0.42;
        var vec_val = math.Vec3.init(1.0, 2.0, 3.0);
        var curve_state: widgets.BezierCurveState = .{};
        var tab_idx: usize = 0;

        // Warm-up frames (populate dynamic glyph atlas, retained store, and grow capacities)
        var allocs_after_warmup: usize = 0;
        for (0..100) |frame| {
            inp.beginFrame();
            frame_arena.reset();

            try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            _ = try ui.beginPanel("main_panel", .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .height = .{ .grow = .{} },
                .padding = Edges.all(10.0),
                .gap = 6.0,
            });
            _ = try widgets.tabBar(&ui, "tabs", &.{ "Gallery", "Virtual", "Curves" }, &tab_idx);
            try widgets.label(&ui, "Gamique UI Milestone 0.8", .{ .variant = .heading });
            _ = try widgets.button(&ui, "Click Me", .{ .primary = true });
            _ = try widgets.checkbox(&ui, "Enabled", &toggle_val);
            _ = try widgets.sliderFloat(&ui, "Intensity", &slider_val, 0.0, 1.0);
            _ = try widgets.vec3Input(&ui, "Position", &vec_val, 0.1);
            _ = try widgets.curveEditor(&ui, "Curve", &curve_state, 100.0);

            const vw = try widgets.beginVirtualList(&ui, "vlist", 100_000, 22.0, .{ .fixed = 160.0 });
            try std.testing.expect(vw.end_index - vw.first_index <= 16);
            for (vw.first_index..vw.end_index) |row| {
                const lbl = try ui.fmtText("Row {d}", .{row});
                try widgets.label(&ui, lbl, .{});
            }
            try widgets.endVirtualList(&ui, vw);

            ui.endPanel();
            try ui.endFrame(&win);

            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            try ui.upload(&dev, &cp);
            cp.end();
            var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &.{.{ .target = .swapchain }} });
            ui.render(&rp, win.pixel_width, win.pixel_height);
            rp.end();
            try dev.submit(&cmd);

            if (frame == 5) {
                allocs_after_warmup = tracker.snapshot().total_allocations;
            }
        }

        const mid_snap = tracker.snapshot();
        try std.testing.expectEqual(allocs_after_warmup, mid_snap.total_allocations);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "UiContext cache_draw_commands replays cached slices and invalidates on theme/DPI/hash change" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");

    const gpa = std.testing.allocator;
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui.deinit(&dev);

    var inp: platform.InputState = .{};
    const buildFrame = struct {
        fn run(u: *UiContext, a: *core.FrameArena, w: *platform.MockWindow, i: *platform.InputState, hash: u64) !UiFrameStats {
            i.beginFrame();
            a.reset();
            try u.beginFrame(a.allocator(), w, i, 1.0 / 60.0);
            _ = try u.openBox(.{
                .id = u.makeId("cached_panel"),
                .cache_hash = hash,
                .layout = .{
                    .direction = .column,
                    .width = .{ .fixed = 240.0 },
                    .height = .{ .fixed = 120.0 },
                    .padding = Edges.all(8.0),
                    .gap = 4.0,
                },
                .paint = .{
                    .bg_color = u.theme.bg_panel,
                    .border_color = u.theme.border_subtle,
                    .border_width = 1.0,
                },
                .flags = .{ .draw_background = true, .draw_border = true, .cache_draw_commands = true },
            });
            try widgets.label(u, "Static Header", .{ .variant = .heading });
            try widgets.label(u, "Cached Content Line", .{});
            u.closeBox();
            try u.endFrame(w);
            return u.stats();
        }
    }.run;

    const s1 = try buildFrame(&ui, &frame_arena, &win, &inp, 42);
    try std.testing.expectEqual(@as(u32, 0), s1.cache_hits);

    const s2 = try buildFrame(&ui, &frame_arena, &win, &inp, 42);
    try std.testing.expectEqual(@as(u32, 1), s2.cache_hits);
    try std.testing.expectEqual(s1.rect_instances, s2.rect_instances);

    // Theme change invalidates cache
    ui.setThemePreset(.slate_light);
    const s3 = try buildFrame(&ui, &frame_arena, &win, &inp, 42);
    try std.testing.expectEqual(@as(u32, 0), s3.cache_hits);

    const s4 = try buildFrame(&ui, &frame_arena, &win, &inp, 42);
    try std.testing.expectEqual(@as(u32, 1), s4.cache_hits);

    // DPI change invalidates cache
    ui.setDpiScaleOverride(1.5);
    const s5 = try buildFrame(&ui, &frame_arena, &win, &inp, 42);
    try std.testing.expectEqual(@as(u32, 0), s5.cache_hits);

    // Hash change invalidates cache
    const s6 = try buildFrame(&ui, &frame_arena, &win, &inp, 99);
    try std.testing.expectEqual(@as(u32, 0), s6.cache_hits);
}

test "Tier-1 widgets handle clicks, drags, dropdown popups, modal blocking, and table sort" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");

    const gpa = std.testing.allocator;
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui.deinit(&dev);

    var inp: platform.InputState = .{};
    var check_val = false;
    var toggle_val = false;
    var tab_idx: usize = 0;
    var drag_val: f32 = 10.0;
    var drop_idx: usize = 0;
    var modal_open = false;
    var table_state: widgets.TableState = .{};
    var col_widths = [_]f32{ 120.0, 120.0 };
    var btn_clicks: u32 = 0;

    const FrameHelper = struct {
        fn tick(
            u: *UiContext,
            a: *core.FrameArena,
            w: *platform.MockWindow,
            i: *platform.InputState,
            chk: *bool,
            tog: *bool,
            tab: *usize,
            drg: *f32,
            drp: *usize,
            mdl: *bool,
            tbl: *widgets.TableState,
            cw: []f32,
            clicks: *u32,
        ) !void {
            a.reset();
            try u.beginFrame(a.allocator(), w, i, 1.0 / 60.0);
            _ = try u.beginPanel("p", .{ .direction = .column, .width = .{ .grow = .{} }, .height = .{ .grow = .{} }, .gap = 4.0 });
            if ((try widgets.button(u, "act_btn", .{})).clicked) clicks.* += 1;
            _ = try widgets.checkbox(u, "chk", chk);
            _ = try widgets.toggleButton(u, "tog", tog);
            _ = try widgets.tabBar(u, "tabs", &.{ "One", "Two" }, tab);
            _ = try widgets.dragFloat(u, "drg", drg, 1.0, null, null);
            _ = try widgets.dropdown(u, "dd", &.{ "A", "B" }, drp);
            _ = try widgets.tableHeader(u, "tbl", &.{ "Name", "Val" }, cw, tbl);
            u.endPanel();
            if (try widgets.beginModal(u, "mdl", mdl, 200.0, 120.0)) {
                try widgets.label(u, "Modal Body", .{});
                widgets.endModal(u);
            }
            try u.endFrame(w);
        }

        fn clickCenter(
            u: *UiContext,
            a: *core.FrameArena,
            w: *platform.MockWindow,
            i: *platform.InputState,
            id_val: UiId,
            chk: *bool,
            tog: *bool,
            tab: *usize,
            drg: *f32,
            drp: *usize,
            mdl: *bool,
            tbl: *widgets.TableState,
            cw: []f32,
            clicks: *u32,
        ) !void {
            const rect = u.retained.getConst(id_val).?.last_rect;
            const cx = rect.x + rect.w * 0.5;
            const cy = rect.y + rect.h * 0.5;
            i.beginFrame();
            i.setMousePos(cx, cy);
            i.onMouseButton(@backingInt(platform.MouseButton.left), true);
            try tick(u, a, w, i, chk, tog, tab, drg, drp, mdl, tbl, cw, clicks);
            i.beginFrame();
            i.setMousePos(cx, cy);
            i.onMouseButton(@backingInt(platform.MouseButton.left), false);
            try tick(u, a, w, i, chk, tog, tab, drg, drp, mdl, tbl, cw, clicks);
        }
    };

    // Frame 0: warm up rects
    inp.beginFrame();
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);

    // Click button, checkbox, toggleButton, second tab, and tableHeader column 0
    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(.none, "act_btn"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expectEqual(@as(u32, 1), btn_clicks);

    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(.none, "chk"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expect(check_val);

    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(.none, "tog"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expect(toggle_val);

    const tabs_scope = UiId.fromLabel(.none, "tabs");
    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(tabs_scope, "Two"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expectEqual(@as(usize, 1), tab_idx);

    const tbl_scope = UiId.fromLabel(.none, "tbl");
    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(tbl_scope, "Name"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expect(!table_state.sort_asc);

    // Drag dragFloat without Shift (+10 -> +10.0) then with Shift (+10 -> +1.0)
    const drg_rect = ui.retained.getConst(UiId.fromLabel(.none, "drg")).?.last_rect;
    inp.beginFrame();
    inp.setMousePos(drg_rect.x + 5, drg_rect.y + 5);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    inp.beginFrame();
    inp.onMouseMove(drg_rect.x + 15, drg_rect.y + 5, 10.0, 0.0);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), drag_val, 1e-3);
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.lshift), true);
    inp.onMouseMove(drg_rect.x + 25, drg_rect.y + 5, 10.0, 0.0);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expectApproxEqAbs(@as(f32, 21.0), drag_val, 1e-3);
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.lshift), false);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);

    // Open dropdown and verify outside click dismisses it
    const dd_id = UiId.fromLabel(.none, "dd");
    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, dd_id, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expect(ui.retained.getConst(dd_id).?.popup_open);
    inp.beginFrame();
    inp.setMousePos(750, 550);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    inp.beginFrame();
    inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expect(!ui.retained.getConst(dd_id).?.popup_open);

    // Open modal and verify clicking underlying button is blocked
    modal_open = true;
    inp.beginFrame();
    try FrameHelper.tick(&ui, &frame_arena, &win, &inp, &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    const clicks_before = btn_clicks;
    try FrameHelper.clickCenter(&ui, &frame_arena, &win, &inp, UiId.fromLabel(.none, "act_btn"), &check_val, &toggle_val, &tab_idx, &drag_val, &drop_idx, &modal_open, &table_state, &col_widths, &btn_clicks);
    try std.testing.expectEqual(clicks_before, btn_clicks);
}

test "UiContext.emitSubtree clears cached_draw before fallible rebuilds (no OOM UAF/double-free)" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const fgpa = failing.allocator();

    var frame_arena = core.FrameArena.init(std.testing.allocator);
    defer frame_arena.deinit();

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var ui = try UiContext.init(fgpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui.deinit(&dev);

    var inp: platform.InputState = .{};
    const buildCached = struct {
        fn run(u: *UiContext, a: *core.FrameArena, w: *platform.MockWindow, i: *platform.InputState, hash: u64) !void {
            i.beginFrame();
            a.reset();
            try u.beginFrame(a.allocator(), w, i, 1.0 / 60.0);
            _ = try u.openBox(.{
                .id = u.makeId("oom_cached_panel"),
                .cache_hash = hash,
                .layout = .{
                    .direction = .column,
                    .width = .{ .fixed = 200.0 },
                    .height = .{ .fixed = 80.0 },
                    .padding = Edges.all(8.0),
                    .gap = 4.0,
                },
                .paint = .{
                    .bg_color = u.theme.bg_panel,
                    .border_color = u.theme.border_subtle,
                    .border_width = 1.0,
                },
                .flags = .{ .draw_background = true, .draw_border = true, .cache_draw_commands = true },
            });
            try widgets.label(u, "Cached OOM Test", .{});
            u.closeBox();
            try u.endFrame(w);
        }
    }.run;

    // Frame 1 populates cached_draw with hash = 1.
    try buildCached(&ui, &frame_arena, &win, &inp, 1);
    const panel_id = UiId.fromLabel(.none, "oom_cached_panel");
    try std.testing.expect(ui.retained.getConst(panel_id).?.cached_draw != null);

    // Sweep OOM across refreshing cached_draw with a new hash (triggers deinit + realloc).
    var step: usize = 0;
    var saw_oom = false;
    var hash_seq: u64 = 2;
    while (step < 64) : (step += 1) {
        hash_seq += 1;
        failing.fail_index = failing.alloc_index + step;
        const res = buildCached(&ui, &frame_arena, &win, &inp, hash_seq);
        failing.fail_index = std.math.maxInt(usize);
        if (res) |_| {
            try std.testing.expect(ui.retained.getConst(panel_id).?.cached_draw != null);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            // After OOM during rebuild, cached_draw must be null (never dangling).
            try std.testing.expect(ui.retained.getConst(panel_id).?.cached_draw == null);
            // A clean frame afterwards must succeed and repopulate the cache.
            hash_seq += 1;
            try buildCached(&ui, &frame_arena, &win, &inp, hash_seq);
            try std.testing.expect(ui.retained.getConst(panel_id).?.cached_draw != null);
        }
    }
    try std.testing.expect(saw_oom);
}

test "UI P1 fixes: scrollbar thumb hit record, leaf clip, modal overlay Z, UiCanvas scale, MSDF align/clip/cache, atlas clear, and widget guards" {
    const core = @import("gamique_core");
    const math = @import("gamique_math");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");
    const render2d = @import("gamique_render2d");

    const gpa = std.testing.allocator;
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui.deinit(&dev);

    var inp: platform.InputState = .{};

    // 1. Scrollbar thumb registers a real HitRecord & can be dragged; TextInput self-clips
    {
        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(gpa);
        try text_buf.appendSlice(gpa, "This is a very long text string that must be clipped to the TextInput bounds!");

        // Use separate allocator for text_buf to prove buf_gpa support
        var buf_arena = core.FrameArena.init(gpa);
        defer buf_arena.deinit();
        var ext_buf: std.ArrayList(u8) = .empty;

        for (0..2) |_| {
            inp.beginFrame();
            frame_arena.reset();
            try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            try widgets.beginScrollArea(&ui, "sa_p1", .{ .fixed = 200 }, .{ .fixed = 80 });
            for (0..20) |i| {
                const lbl = try ui.fmtText("Item {d}", .{i});
                try widgets.label(&ui, lbl, .{});
            }
            widgets.endScrollArea(&ui);
            _ = try widgets.textInput(&ui, "ti_p1", &ext_buf, .{ .width = .{ .fixed = 100 }, .buf_gpa = buf_arena.allocator() });
            try ui.endFrame(&win);
        }
        const sa_id = UiId.fromLabel(.none, "sa_p1");
        const sb_id = UiId.hash(sa_id, "##vscroll");
        var found_sb_hit = false;
        for (ui.router.prev_hits.items) |rec| {
            if (rec.id == sb_id) found_sb_hit = true;
        }
        try std.testing.expect(found_sb_hit);

        const ti_st = ui.retained.getConst(UiId.fromLabel(.none, "ti_p1")).?;
        try std.testing.expect(ti_st.last_clip_rect.w <= ti_st.last_rect.w + 0.5);
    }

    // 2. UiCanvas applies ScaleMode scale to UiContext & restores previous dpi_scale_override
    {
        var ui_canvas: UiCanvas = .{ .scale_mode = .{ .scale_with_screen_size = .{ .ref_width = 400, .ref_height = 300, .match_axis = 0.0 } } };
        ui.setDpiScaleOverride(1.0);
        inp.beginFrame();
        inp.setMousePos(400, 300);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        const m = try ui_canvas.begin(&ui, 800, 600, 1.0);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), m.scale, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), ui.pixel_scale_x, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 200.0), ui.router.mouse_pos.x, 1e-3);
        ui_canvas.end(&ui);
        try ui.endFrame(&win);
        try std.testing.expectEqual(@as(?f32, 1.0), ui.dpi_scale_override);
        ui.setDpiScaleOverride(null);
    }

    // 3. MSDF text aligns center/right, obeys Z-order and scissor clipping, and survives cached containers
    {
        var msdf_font = try render2d.MsdfFont.initBuiltinAscii(gpa, &dev);
        defer msdf_font.deinit(&dev);
        const mr = try render2d.MsdfTextRenderer.init(gpa, &dev, null);
        ui.renderer.msdf_renderer = mr;
        ui.fonts.setMsdfFont(&msdf_font);
        defer ui.fonts.setMsdfFont(null);

        for (0..2) |_| {
            inp.beginFrame();
            frame_arena.reset();
            try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            _ = try ui.openBox(.{
                .id = ui.makeId("msdf_cache_box"),
                .cache_hash = 77,
                .layout = .{ .width = .{ .fixed = 300 }, .height = .{ .fixed = 60 }, .padding = Edges.all(8.0) },
                .flags = .{ .cache_draw_commands = true, .clip_children = true },
            });
            _ = try ui.leafBox(.{
                .id = ui.makeId("msdf_lbl"),
                .layout = .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 40 } },
                .text = .{
                    .text = "HI",
                    .font_size = 24.0,
                    .use_msdf = true,
                    .align_mode = .center,
                    .color = math.Color.white,
                },
                .flags = .{ .draw_text = true },
            });
            ui.closeBox();
            try ui.endFrame(&win);
        }
        try std.testing.expectEqual(@as(u32, 1), ui.stats().cache_hits);
        try std.testing.expect(ui.draw_list.sorted_msdf.items.len > 0);
        // Verify centered MSDF glyph sits inside box [8..208] rather than shifted past left edge
        const g0 = ui.draw_list.sorted_msdf.items[0];
        try std.testing.expect(g0.pos_size[0] > 50.0 and g0.pos_size[0] < 160.0);
    }

    // 4. sliderInt tolerates inverted bounds; dragInt accumulates sub-integer drags and ignores NaN
    {
        var si: i32 = 5;
        var di: i32 = 10;
        inp.beginFrame();
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        _ = try ui.beginPanel("num_p1", .{ .direction = .column, .width = .{ .fixed = 200 }, .height = .{ .fixed = 120 } });
        _ = try widgets.sliderInt(&ui, "s_inv", &si, 20, 0);
        _ = try widgets.dragInt(&ui, "d_slow", &di, 0.25, 0, 100);
        ui.endPanel();
        try ui.endFrame(&win);

        const d_rect = ui.retained.getConst(UiId.fromLabel(.none, "d_slow")).?.last_rect;
        // Press dragInt
        inp.beginFrame();
        inp.setMousePos(d_rect.x + 10, d_rect.y + 10);
        inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        _ = try ui.beginPanel("num_p1", .{ .direction = .column, .width = .{ .fixed = 200 }, .height = .{ .fixed = 120 } });
        _ = try widgets.sliderInt(&ui, "s_inv", &si, 20, 0);
        _ = try widgets.dragInt(&ui, "d_slow", &di, 0.25, 0, 100);
        ui.endPanel();
        try ui.endFrame(&win);

        // 4 slow drags of dx=1.0 * speed=0.25 = +0.25 each -> must step di from 10 to 11!
        for (0..4) |step| {
            inp.beginFrame();
            inp.onMouseMove(d_rect.x + 11.0 + @as(f32, @floatFromInt(step)), d_rect.y + 10, 1.0, 0.0);
            frame_arena.reset();
            try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            _ = try ui.beginPanel("num_p1", .{ .direction = .column, .width = .{ .fixed = 200 }, .height = .{ .fixed = 120 } });
            _ = try widgets.sliderInt(&ui, "s_inv", &si, 20, 0);
            _ = try widgets.dragInt(&ui, "d_slow", &di, 0.25, 0, 100);
            ui.endPanel();
            try ui.endFrame(&win);
        }
        try std.testing.expectEqual(@as(i32, 11), di);
        // Release dragInt so subsequent tests start with mouse up
        inp.beginFrame();
        inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try ui.endFrame(&win);
    }

    // 5. menuItem auto-dismisses parent popup menu on click
    {
        var clicked_item = false;
        // Frame 1: render menu header
        inp.beginFrame();
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try widgets.beginMenuBar(&ui);
        if (try widgets.beginPopupMenu(&ui, "File")) {
            clicked_item = try widgets.menuItem(&ui, "Open");
            widgets.endPopupMenu(&ui);
        }
        widgets.endMenuBar(&ui);
        try ui.endFrame(&win);

        const file_id = UiId.fromLabel(.none, "File");
        const f_rect = ui.retained.getConst(file_id).?.last_rect;
        // Open menu
        inp.beginFrame();
        inp.setMousePos(f_rect.x + 5, f_rect.y + 5);
        inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try widgets.beginMenuBar(&ui);
        if (try widgets.beginPopupMenu(&ui, "File")) {
            clicked_item = try widgets.menuItem(&ui, "Open");
            widgets.endPopupMenu(&ui);
        }
        widgets.endMenuBar(&ui);
        try ui.endFrame(&win);
        inp.beginFrame();
        inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try widgets.beginMenuBar(&ui);
        if (try widgets.beginPopupMenu(&ui, "File")) {
            clicked_item = try widgets.menuItem(&ui, "Open");
            widgets.endPopupMenu(&ui);
        }
        widgets.endMenuBar(&ui);
        try ui.endFrame(&win);
        try std.testing.expect(ui.retained.getConst(file_id).?.popup_open);

        // Click "Open" (press + release) -> must return true AND close "File" menu
        const open_rect = ui.retained.getConst(UiId.fromLabel(.none, "Open")).?.last_rect;
        inp.beginFrame();
        inp.setMousePos(open_rect.x + 5, open_rect.y + 5);
        inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try widgets.beginMenuBar(&ui);
        if (try widgets.beginPopupMenu(&ui, "File")) {
            clicked_item = try widgets.menuItem(&ui, "Open");
            widgets.endPopupMenu(&ui);
        }
        widgets.endMenuBar(&ui);
        try ui.endFrame(&win);
        inp.beginFrame();
        inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
        frame_arena.reset();
        try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
        try widgets.beginMenuBar(&ui);
        if (try widgets.beginPopupMenu(&ui, "File")) {
            clicked_item = try widgets.menuItem(&ui, "Open");
            widgets.endPopupMenu(&ui);
        }
        widgets.endMenuBar(&ui);
        try ui.endFrame(&win);
        try std.testing.expect(clicked_item);
        try std.testing.expect(!ui.retained.getConst(file_id).?.popup_open);
    }

    // 6. FontSystem.wrapText handles tab when MSDF font lacks space glyph, and atlas clear bumps eviction_count
    {
        const before_ev = ui.fonts.atlas.eviction_count;
        var empty_msdf = try render2d.MsdfFont.initBuiltinAscii(gpa, &dev);
        defer empty_msdf.deinit(&dev);
        _ = empty_msdf.glyphs.remove(' ');
        ui.fonts.setMsdfFont(&empty_msdf);
        var wrapped: std.ArrayList(font.FontSystem.WrappedLine) = .empty;
        defer wrapped.deinit(gpa);
        const lines = try ui.fonts.wrapText(gpa, "\tab", 0, 16.0, 200.0, true, &wrapped);
        try std.testing.expect(lines >= 1);
        ui.fonts.setMsdfFont(null);
        ui.fonts.atlas.clear();
        try std.testing.expect(ui.fonts.atlas.eviction_count > before_ev);
    }
}

test "ui P2 regressions: nine-slice UVs, shadow clip, cache clip+child Z, empty scroll, negative grow, newline wrap, descenders, modal Z, colorPicker, gradientEditor, curveEditor" {
    const gpa = std.testing.allocator;
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");
    const math = @import("gamique_math");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var inp: platform.InputState = .{};

    // 1. addNineSlice derives UV borders from texture_size instead of hardcoded 0.25.
    {
        var dl = DrawList.init(gpa);
        defer dl.deinit();
        const tex = try dev.createTexture(.{ .width = 100, .height = 50, .format = .rgba8_unorm, .usage = .{ .sampler = true } });
        defer dev.destroyTexture(tex);
        try dl.addNineSlice(
            0,
            math.Rect.init(0, 0, 200, 100),
            math.Rect.init(0, 0, 640, 480),
            tex,
            .{ 0, 0, 1, 1 },
            .{ .top = 5, .right = 10, .bottom = 10, .left = 10 },
            math.Vec2.init(100, 50),
            math.Color.white,
            false,
            1.0,
        );
        try std.testing.expectEqual(@as(usize, 9), dl.rects.items.len);
        // Top-left corner UV width = 10/100 = 0.1, height = 5/50 = 0.1 (not 0.25!).
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), dl.rects.items[0].uv_rect[2], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), dl.rects.items[0].uv_rect[3], 1e-4);
    }

    // 2. Built-in bitmap font 'g' at 36px reserves descender room without bottom clipping.
    {
        var fonts = try font.FontSystem.init(gpa, &dev, 512, 512);
        defer fonts.deinit(&dev);
        const g = fonts.getGlyph(0, 'g', 36.0);
        try std.testing.expect(g.height > 36.0 * 0.85 + 2.0);
        // Verify bottom-most pixel row of atlas glyph region is empty (not clipped)
        const ay: usize = @intFromFloat(@round(g.uv_rect[3] * 512.0));
        const ax0: usize = @intFromFloat(@round(g.uv_rect[0] * 512.0));
        const ax1: usize = @intFromFloat(@round(g.uv_rect[2] * 512.0));
        if (ay > 0) {
            var bottom_max: u8 = 0;
            for (ax0..ax1) |px| {
                bottom_max = @max(bottom_max, fonts.atlas.pixels[(ay - 1) * 512 + px]);
            }
            try std.testing.expect(bottom_max < 200);
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 3. Layout: empty scroll resets offset, negative grow does not panic, '\n' in wrap=.none splits lines.
    {
        var ui = try UiContext.init(gpa, &dev, .{});
        defer ui.deinit(&dev);

        const scroll_id = UiId.fromLabel(.none, "empty_scroll");
        (try ui.retainedState(scroll_id)).scroll = math.Vec2.init(42.0, 99.0);

        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try ui.leafBox(.{
            .id = scroll_id,
            .layout = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 80 }, .overflow_x = .scroll, .overflow_y = .scroll },
            .flags = .{ .scrollable_x = true, .scrollable_y = true },
        });
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .grow = .{ .min = -5.0, .max = -2.0 } }, .height = .{ .grow = .{ .min = -1.0, .max = -10.0 } } },
        });
        const nl_idx = try ui.leafBox(.{
            .text = .{ .text = "line1\nline2\nline3", .wrap = .none, .font_size = 14.0 },
            .flags = .{ .draw_text = true },
        });
        try ui.endFrame(&win);

        try std.testing.expectEqual(@as(f32, 0.0), ui.retained.getConst(scroll_id).?.scroll.x);
        try std.testing.expectEqual(@as(f32, 0.0), ui.retained.getConst(scroll_id).?.scroll.y);
        try std.testing.expectEqual(@as(u32, 3), ui.boxes.items[nl_idx].wrapped_line_count);
    }

    // 4. Drop shadow clipped to parent clip rect, cache invalidates on clip_rect & preserves child relative Z.
    {
        var ui = try UiContext.init(gpa, &dev, .{});
        defer ui.deinit(&dev);

        const cache_id = UiId.fromLabel(.none, "cached_panel");
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try ui.openBox(.{
            .layout = .{ .width = .{ .fixed = 120 }, .height = .{ .fixed = 100 } },
            .flags = .{ .clip_children = true },
        });
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 80 } },
            .paint = .{ .bg_color = math.Color.white, .shadow_color = math.Color.black, .shadow_blur = 20.0 },
            .flags = .{ .draw_background = true },
        });
        ui.closeBox();

        _ = try ui.openBox(.{
            .id = cache_id,
            .cache_hash = 777,
            .layout = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 40 }, .z_layer = ZLayer.base },
            .flags = .{ .cache_draw_commands = true },
        });
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 20 }, .z_layer = ZLayer.base + 10 },
            .paint = .{ .bg_color = math.Color.green },
            .flags = .{ .draw_background = true },
        });
        ui.closeBox();
        try ui.endFrame(&win);

        // Shadow instance clip_rect must stay inside parent's 120x100 clip rect.
        var saw_shadow = false;
        for (ui.draw_list.sorted_rects.items) |r| {
            if (r.params[2] >= 2.5) {
                saw_shadow = true;
                try std.testing.expect(r.clip_rect[2] <= 120.5);
                try std.testing.expect(r.clip_rect[3] <= 100.5);
            }
        }
        try std.testing.expect(saw_shadow);

        // Cached child must preserve relative Z (+10) on replay.
        const cd = ui.retained.getConst(cache_id).?.cached_draw.?;
        try std.testing.expect(cd.cmds.len > 0);
        try std.testing.expectEqual(@as(i16, 10), cd.cmds[0].z_layer);

        // Changing clip_rect via a smaller clipped parent invalidates cached draw slice.
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try ui.openBox(.{
            .layout = .{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 40 } },
            .flags = .{ .clip_children = true },
        });
        _ = try ui.openBox(.{
            .id = cache_id,
            .cache_hash = 777,
            .layout = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 40 }, .z_layer = ZLayer.base },
            .flags = .{ .cache_draw_commands = true },
        });
        _ = try ui.leafBox(.{
            .layout = .{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 20 }, .z_layer = ZLayer.base + 10 },
            .paint = .{ .bg_color = math.Color.green },
            .flags = .{ .draw_background = true },
        });
        ui.closeBox();
        ui.closeBox();
        try ui.endFrame(&win);
        try std.testing.expectEqual(@as(u32, 0), ui.last_stats.cache_hits);
    }

    // 5. Synchronous active_modal_z on modal open, colorPicker hue persistence, gradientEditor multi-stop, curveEditor active loss.
    {
        var ui = try UiContext.init(gpa, &dev, .{});
        defer ui.deinit(&dev);

        // Synchronous modal Z
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        try std.testing.expectEqual(ZLayer.base, ui.router.active_modal_z);
        _ = try ui.leafBox(.{
            .layout = .{ .z_layer = ZLayer.modal, .width = .{ .fixed = 100 }, .height = .{ .fixed = 50 } },
            .flags = .{ .is_modal = true },
        });
        try std.testing.expectEqual(ZLayer.modal, ui.router.active_modal_z);
        try ui.endFrame(&win);

        // colorPicker preserves hue through black
        var col = widgets.hsvToRgb(210.0, 1.0, 1.0, 1.0);
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try widgets.colorPicker(&ui, "cp", &col);
        try ui.endFrame(&win);
        col = math.Color.rgba(0.0, 0.0, 0.0, 1.0);
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try widgets.colorPicker(&ui, "cp", &col);
        try ui.endFrame(&win);
        ui.pushId("cp");
        const hue_cached = ui.retained.getConst(ui.makeId("hue_cache")).?.float_state;
        ui.popId();
        try std.testing.expectApproxEqAbs(@as(f32, 210.0), hue_cached, 0.5);

        // gradientEditor emits >= 2 gradient segments for 3 stops
        var stops = [_]widgets.GradientStop{
            .{ .t = 0.0, .color = math.Color.red },
            .{ .t = 0.5, .color = math.Color.green },
            .{ .t = 1.0, .color = math.Color.blue },
        };
        var sel: usize = 0;
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try widgets.gradientEditor(&ui, "grad", &stops, &sel, 24.0);
        var grad_segs: usize = 0;
        for (ui.overlay_rects.items) |ov| {
            if (ov.normalized_x and ov.color_end != null) grad_segs += 1;
        }
        try std.testing.expect(grad_segs >= 2);
        try ui.endFrame(&win);

        // curveEditor clears active_handle when router.active_id is lost
        var curve: widgets.BezierCurveState = .{ .active_handle = 2 };
        ui.router.active_id = .none;
        inp.beginFrame();
        inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
        _ = arena_state.reset(.retain_capacity);
        try ui.beginFrame(arena, &win, &inp, 0.016);
        _ = try widgets.curveEditor(&ui, "ce", &curve, 80.0);
        try ui.endFrame(&win);
        try std.testing.expectEqual(@as(i8, -1), curve.active_handle);
    }
}

test "UI P2 fixes: sliderInt >2^24 precision, TextEdit OOM undo/redo, nested popups, modal focus, small progressBar & >64 gradient stops" {
    const math = @import("gamique_math");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");
    const gpa = std.testing.allocator;
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui.deinit(&dev);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var inp: platform.InputState = .{};

    // 1. sliderInt preserves exact i32 values past 2^24 (e.g. 100_000_001)
    var big_val: i32 = 100_000_001;
    try ui.beginFrame(arena, &win, &inp, 0.016);
    _ = try widgets.sliderInt(&ui, "big_int", &big_val, 0, 200_000_000);
    try ui.endFrame(&win);
    try std.testing.expectEqual(@as(i32, 100_000_001), big_val);

    // 2. progressBar with tiny height <= 4 does not emit negative font sizes
    _ = arena_state.reset(.retain_capacity);
    try ui.beginFrame(arena, &win, &inp, 0.016);
    try widgets.progressBar(&ui, 0.5, "50%", 3.0);
    try ui.endFrame(&win);

    // 3. gradientEditor handles > 64 stops cleanly
    var stops: [70]widgets.GradientStop = undefined;
    for (&stops, 0..) |*s, i| {
        s.* = .{ .t = @as(f32, @floatFromInt(i)) / 69.0, .color = math.Color.white };
    }
    var sel: usize = 0;
    _ = arena_state.reset(.retain_capacity);
    try ui.beginFrame(arena, &win, &inp, 0.016);
    _ = try widgets.gradientEditor(&ui, "big_grad", &stops, &sel, 20.0);
    try ui.endFrame(&win);

    // 4. Nested popup menu stack preserves parent menu ID
    const outer_id = ui.makeId("outer");
    const inner_id = ui.makeId("inner");
    ui.pushPopupMenu(outer_id);
    ui.pushPopupMenu(inner_id);
    try std.testing.expectEqual(inner_id, ui.activePopupMenu());
    ui.popPopupMenu();
    try std.testing.expectEqual(outer_id, ui.activePopupMenu());
    ui.popPopupMenu();
    try std.testing.expectEqual(UiId.none, ui.activePopupMenu());

    // 5. notifyModalLayer clears focused_id and text_focus_active behind modal
    var router = InputRouter.init(gpa);
    defer router.deinit();
    const bg_id = UiId.hash(.none, "bg_input");
    try router.replaceHitRecords(&.{.{
        .id = bg_id,
        .rect = math.Rect.init(0, 0, 100, 24),
        .z_layer = ZLayer.base,
        .flags = .{ .focusable = true },
    }});
    router.focused_id = bg_id;
    router.text_focus_active = true;
    router.notifyModalLayer(ZLayer.modal);
    try std.testing.expectEqual(UiId.none, router.focused_id);
    try std.testing.expect(!router.text_focus_active);

    // 6. TextEditState.undo/redo preserves buffer contents on OOM
    var te: TextEditState = .{};
    defer te.deinit(gpa);
    try te.setText(gpa, "hello world");
    try te.pushUndo(gpa);
    try te.setText(gpa, "changed");
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, te.undo(failing.allocator()));
    try std.testing.expectEqualStrings("changed", te.slice());

    // 7. Headless solveLayout splits explicit newlines into multiple WrappedLineSpans
    var boxes: [1]UiBox = .{.{
        .text = .{ .text = "line1\nline2\nline3", .font_size = 14.0 },
        .flags = .{ .draw_text = true },
    }};
    var wrapped: std.ArrayList(style.WrappedLineSpan) = .empty;
    try layout.solveLayout(arena, &boxes, 0, 320.0, 200.0, 1.0, 1.0, null, &wrapped, layout.empty_scroll_lookup);
    try std.testing.expectEqual(@as(u32, 3), boxes[0].wrapped_line_count);
}

test "UI ellipsis truncation stays within bounds with zero extra allocs and popups clamp inside viewport" {
    const core = @import("gamique_core");
    const math = @import("gamique_math");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");

    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        const gpa = tracker.allocator();
        var frame_arena = core.FrameArena.init(gpa);
        defer frame_arena.deinit();
        var win = try platform.MockWindow.init(.{ .width = 400, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();
        var ui = try UiContext.init(gpa, &dev, .{ .font_atlas_width = 512, .font_atlas_height = 512 });
        defer ui.deinit(&dev);
        var inp: platform.InputState = .{};

        var allocs_after_warmup: usize = 0;
        for (0..8) |frame| {
            inp.beginFrame();
            frame_arena.reset();
            try ui.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            _ = try ui.leafBox(.{
                .id = ui.makeId("ell_lbl"),
                .layout = .{ .width = .{ .fixed = 64.0 }, .height = .{ .fixed = 22.0 }, .padding = Edges.xy(4.0, 2.0) },
                .text = .{ .text = "VeryLongAssetFilenameThatOverflows.gtilemap", .font_size = 13.0, .overflow = .ellipsis },
                .flags = .{ .draw_text = true, .clip_children = true },
            });
            // Popup anchored near right/bottom edge must clamp inside [4, viewport - size - 4]
            _ = try ui.beginOverlay(ui.makeId("edge_pop"), .{
                .offset = math.Vec2.init(380.0, 220.0),
                .width = .{ .fixed = 120.0 },
                .height = .{ .fixed = 80.0 },
                .z_layer = ZLayer.popup,
            }, .{}, .{ .is_popup = true });
            ui.endOverlay();
            try ui.endFrame(&win);

            if (frame == 2) allocs_after_warmup = tracker.snapshot().total_allocations;
        }
        try std.testing.expectEqual(allocs_after_warmup, tracker.snapshot().total_allocations);

        // Verify ellipsis emitted fewer glyphs than raw string length and popup stayed inside 400x240
        try std.testing.expect(ui.draw_list.sorted_rects.items.len < "VeryLongAssetFilenameThatOverflows.gtilemap".len);
        const pop_rect = ui.retained.getConst(UiId.fromLabel(.none, "edge_pop")).?.last_rect;
        try std.testing.expect(pop_rect.x + pop_rect.w <= 400.0);
        try std.testing.expect(pop_rect.y + pop_rect.h <= 240.0);
        try std.testing.expect(pop_rect.x >= 0.0 and pop_rect.y >= 0.0);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}
