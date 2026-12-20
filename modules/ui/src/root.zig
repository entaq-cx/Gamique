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
