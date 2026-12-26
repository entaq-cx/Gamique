//! Milestone 0.8 Showcase: `sandbox_08_ui`
//!
//! Demonstrates Gamique's ground-up unified UI framework (`gamique_ui`):
//!   - Theme hot-swapping (`Obsidian` / `Slate Light` / `High-Contrast`)
//!   - Live DPI scale toggle (`1.0x` / `1.25x` / `1.5x` / `2.0x`)
//!   - Full Tier-1 widget gallery (buttons, toggles, sliders, drags, Vec3, ColorPicker,
//!     TextInput, SearchBox, Dropdown, ProgressBar, Spinner, Modal, MenuBar)
//!   - 100,000-row VirtualList + TreeView + sortable/resizable Table
//!   - Anti-aliased CurveEditor, GradientEditor, PlotLines, Histogram
//!   - Live spinning 3D mesh rendered offscreen and embedded inside a rounded UI viewport!
//!
//! CLI options:
//!   --frames=N       : Exit cleanly after N frames
//!   --driver=NAME    : Preferred SDL_GPU driver (vulkan, direct3d12, metal)
//!   --validate       : Enable GPU debug validation layers

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
    screenshot: ?[]const u8 = null,
    theme: ?usize = null,
    tab: ?usize = null,
};

fn parseCli(init: std.process.Init) CliOptions {
    var out: CliOptions = .{};
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch return out;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--frames=")) {
            out.max_frames = std.fmt.parseInt(u64, arg["--frames=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, arg, "--driver=")) {
            out.driver = arg["--driver=".len..];
        } else if (std.mem.startsWith(u8, arg, "--screenshot=")) {
            out.screenshot = arg["--screenshot=".len..];
        } else if (std.mem.startsWith(u8, arg, "--theme=")) {
            out.theme = std.fmt.parseInt(usize, arg["--theme=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, arg, "--tab=")) {
            out.tab = std.fmt.parseInt(usize, arg["--tab=".len..], 10) catch null;
        } else if (std.mem.eql(u8, arg, "--validate")) {
            out.validate = true;
        }
    }
    return out;
}

fn writeBmp24(io: gq.core.Io, gpa: std.mem.Allocator, path: []const u8, w: u32, h: u32, pixels: []const u8, is_bgra: bool) !void {
    const row_bytes = @as(usize, w) * 3;
    const row_pad = (4 - (row_bytes % 4)) % 4;
    const stride = row_bytes + row_pad;
    const img_size = stride * @as(usize, h);
    const total = 54 + img_size;
    const buf = try gpa.alloc(u8, total);
    defer gpa.free(buf);
    @memset(buf, 0);
    buf[0] = 'B';
    buf[1] = 'M';
    std.mem.writeInt(u32, buf[2..6], @intCast(total), .little);
    std.mem.writeInt(u32, buf[10..14], 54, .little);
    std.mem.writeInt(u32, buf[14..18], 40, .little);
    std.mem.writeInt(i32, buf[18..22], @intCast(w), .little);
    std.mem.writeInt(i32, buf[22..26], -@as(i32, @intCast(h)), .little);
    std.mem.writeInt(u16, buf[26..28], 1, .little);
    std.mem.writeInt(u16, buf[28..30], 24, .little);
    std.mem.writeInt(u32, buf[34..38], @intCast(img_size), .little);

    var y: usize = 0;
    while (y < h) : (y += 1) {
        const dst_row = buf[54 + y * stride ..];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const si = (y * @as(usize, w) + x) * 4;
            if (si + 3 >= pixels.len) break;
            if (is_bgra) {
                dst_row[x * 3 + 0] = pixels[si + 0];
                dst_row[x * 3 + 1] = pixels[si + 1];
                dst_row[x * 3 + 2] = pixels[si + 2];
            } else {
                dst_row[x * 3 + 0] = pixels[si + 2];
                dst_row[x * 3 + 1] = pixels[si + 1];
                dst_row[x * 3 + 2] = pixels[si + 0];
            }
        }
    }
    if (std.fs.path.dirname(path)) |dir| {
        try gq.core.compat.makePath(io, dir);
    }
    try gq.core.compat.writeFileAll(io, path, buf);
}

const PreviewCtx = struct {
    r3d: *gq.render3d.Render3D,
    vp_w: u32,
    vp_h: u32,
};

const UploadCtx = struct {
    ui: *gq.ui.UiContext,
    r3d: *gq.render3d.Render3D,
    dev: *gq.rhi.Device,
};

const UiPassCtx = struct {
    ui: *gq.ui.UiContext,
    vp_w: u32,
    vp_h: u32,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const cli = parseCli(init);

    var tracker = gq.core.TrackingAllocator.init(gpa);
    {
        const tracked_gpa = tracker.allocator();

        var frame_arena = gq.core.FrameArena.init(tracked_gpa);
        defer frame_arena.deinit();

        var win = try gq.platform.Window.init(.{
            .title = "Gamique " ++ gq.core.engine_version.string ++ " — M0.8 Unified UI Showcase",
            .width = 1280,
            .height = 760,
            .resizable = true,
        });
        defer win.deinit();

        var device = try gq.rhi.Device.init(tracked_gpa, &win, .{
            .debug_validation = cli.validate,
            .present_mode = .vsync,
            .preferred_driver = cli.driver,
        });
        defer device.deinit();

        var transient_pool = gq.graph.TransientTexturePool.init(tracked_gpa);
        defer transient_pool.deinit(&device);

        var r3d = try gq.render3d.Render3D.init(tracked_gpa, &device, shaders.mesh3d_basic_bundle);
        defer r3d.deinit(&device);
        try r3d.configureTarget(&device, device.swapchainFormat(), .d32_float, .x1);

        const cube_mesh = try r3d.createCubeMesh(&device, 1.4);

    const preview_w: u32 = 420;
    const preview_h: u32 = 300;
    const preview_color = try device.createTexture(.{
        .width = preview_w,
        .height = preview_h,
        .format = device.swapchainFormat(),
        .usage = .{ .color_target = true, .sampler = true },
        .label = "sandbox08.preview_color",
    });
    defer device.destroyTexture(preview_color);

    const preview_depth = try device.createTexture(.{
        .width = preview_w,
        .height = preview_h,
        .format = .d32_float,
        .usage = .{ .depth_stencil_target = true },
        .label = "sandbox08.preview_depth",
    });
    defer device.destroyTexture(preview_depth);

    var msdf_font = try gq.render2d.MsdfFont.initBuiltinAscii(tracked_gpa, &device);
    defer msdf_font.deinit(&device);

    var ui = try gq.ui.UiContext.init(tracked_gpa, &device, .{
        .shaders = shaders.ui_bundle,
        .font_atlas_width = 1024,
        .font_atlas_height = 1024,
    });
    defer ui.deinit(&device);
    ui.fonts.loadSystemDefaults(io);
    ui.fonts.setMsdfFont(&msdf_font);

    var input: gq.platform.InputState = .{};
    var clock = gq.platform.FrameClock.init(io, 60);

    // Interactive widget state
    var theme_idx: usize = @min(cli.theme orelse 0, 2);
    if (theme_idx != 0) {
        ui.setThemePreset(switch (theme_idx) {
            1 => .slate_light,
            2 => .high_contrast,
            else => .obsidian,
        });
    }
    var dpi_idx: usize = 0;
    const dpi_values = [_]f32{ 1.0, 1.25, 1.5, 2.0 };
    var active_tab: usize = @min(cli.tab orelse 0, 2);
    var modal_open = false;
    var check_a = true;
    var check_b = false;
    var toggle_glow = true;
    var radio_idx: usize = 1;
    var seg_idx: usize = 0;
    var slider_val: f32 = 0.62;
    var drag_int_val: i32 = 42;
    var pos_vec = gq.Vec3.init(1.2, 0.5, -3.4);
    var picked_color = gq.Color.fromRgba8(84, 168, 255, 255);
    var drop_idx: usize = 0;
    var search_buf: std.ArrayList(u8) = .empty;
    defer search_buf.deinit(tracked_gpa);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(tracked_gpa);
    try text_buf.appendSlice(tracked_gpa, "Hello Gamique UI!");
    var selected_tree: usize = 0;
    var table_state: gq.ui.widgets.TableState = .{};
    var col_widths = [_]f32{ 180.0, 110.0, 110.0 };
    var curve_state: gq.ui.widgets.BezierCurveState = .{};
    var grad_stops = [_]gq.ui.widgets.GradientStop{
        .{ .t = 0.0, .color = gq.Color.fromRgba8(64, 140, 255, 255) },
        .{ .t = 0.5, .color = gq.Color.fromRgba8(168, 92, 245, 255) },
        .{ .t = 1.0, .color = gq.Color.fromRgba8(64, 214, 138, 255) },
    };
    var grad_sel: usize = 0;
    var plot_samples: [48]f32 = @splat(0.0);
    var hist_samples: [20]f32 = @splat(0.0);
    var preview_angle: f32 = 0.0;
    var split_ratio: f32 = 0.5;
    var frame_count: u64 = 0;
    const target_frames: u64 = cli.max_frames orelse if (cli.screenshot != null) 4 else 0;
    var shot_tex: gq.rhi.TextureHandle = .invalid;
    var shot_w: u32 = 0;
    var shot_h: u32 = 0;
    defer if (shot_tex.isValid()) device.destroyTexture(shot_tex);
    defer device.waitIdle();

    while (true) {
        const poll = win.pollEvents(&input);
        if (poll.quit_requested or input.isKeyJustPressed(.escape)) break;
        if (cli.max_frames != null or cli.screenshot != null) {
            if (frame_count >= target_frames) break;
        }
        if (poll.minimized) continue;
        const is_shot_frame = (cli.screenshot != null) and (frame_count + 1 == target_frames);

        const dt = clock.tick(io);
        preview_angle += dt * 0.9;
        frame_count += 1;

        for (&plot_samples, 0..) |*s, i| {
            const x = @as(f32, @floatFromInt(i)) * 0.25 + preview_angle * 2.0;
            s.* = 0.5 + 0.35 * @sin(x) + 0.12 * @cos(x * 2.3);
        }
        for (&hist_samples, 0..) |*h, i| {
            const x = @as(f32, @floatFromInt(i)) * 0.4 + preview_angle;
            h.* = 0.2 + 0.75 * @abs(@sin(x));
        }

        frame_arena.reset();
        const arena = frame_arena.allocator();

        // Build declarative UI frame
        try ui.beginFrame(arena, &win, &input, dt);

        // Top MenuBar
        try gq.ui.widgets.beginMenuBar(&ui);
        if (try gq.ui.widgets.beginPopupMenu(&ui, "File")) {
            if (try gq.ui.widgets.menuItem(&ui, "Open Modal")) modal_open = true;
            if (try gq.ui.widgets.menuItem(&ui, "Exit")) win.quit_requested = true;
            gq.ui.widgets.endPopupMenu(&ui);
        }
        try gq.ui.widgets.label(&ui, "Gamique UI v" ++ gq.core.engine_version.string, .{ .variant = .small });
        try ui.spacer();
        if (try gq.ui.widgets.segmentedControl(&ui, "theme_seg", &.{ "Obsidian", "Light", "Hi-C" }, &theme_idx)) {
            ui.setThemePreset(switch (theme_idx) {
                1 => .slate_light,
                2 => .high_contrast,
                else => .obsidian,
            });
        }
        if (try gq.ui.widgets.segmentedControl(&ui, "dpi_seg", &.{ "1.0x", "1.25x", "1.5x", "2.0x" }, &dpi_idx)) {
            ui.setDpiScaleOverride(dpi_values[dpi_idx]);
        }
        gq.ui.widgets.endMenuBar(&ui);

        // Tab Bar
        _ = try gq.ui.widgets.tabBar(&ui, "main_tabs", &.{ "Widget Gallery", "100k VirtualList & Data", "Curves & 3D Viewport" }, &active_tab);

        // Content Panel
        _ = try ui.beginPanel("content_panel", .{
            .direction = .column,
            .width = .{ .grow = .{} },
            .height = .{ .grow = .{} },
            .padding = gq.ui.Edges.all(14.0),
            .gap = 10.0,
        });

        switch (active_tab) {
            0 => {
                _ = try ui.beginRow(14.0);
                // Left column
                _ = try ui.beginColumn(8.0);
                try gq.ui.widgets.label(&ui, "Controls & Actions", .{ .variant = .heading });
                _ = try ui.beginRow(8.0);
                if ((try gq.ui.widgets.button(&ui, "Primary", .{ .primary = true, .icon = .play })).clicked) modal_open = true;
                _ = try gq.ui.widgets.button(&ui, "Secondary", .{ .icon = .settings });
                _ = try gq.ui.widgets.button(&ui, "Danger", .{ .danger = true, .icon = .trash });
                _ = try gq.ui.widgets.toggleButton(&ui, "Glow", &toggle_glow);
                try gq.ui.widgets.spinner(&ui, 22.0, clock.elapsed_seconds);
                ui.endRow();

                _ = try ui.beginRow(14.0);
                _ = try gq.ui.widgets.checkbox(&ui, "VSync Enabled", &check_a);
                _ = try gq.ui.widgets.checkbox(&ui, "Wireframe Overlay", &check_b);
                ui.endRow();

                _ = try gq.ui.widgets.radioGroup(&ui, "aa_radio", &.{ "None", "FXAA", "MSAA 4x" }, &radio_idx);
                _ = try gq.ui.widgets.segmentedControl(&ui, "mode_seg", &.{ "2D", "3D", "HD-2D" }, &seg_idx);
                _ = try gq.ui.widgets.sliderFloat(&ui, "Bloom", &slider_val, 0.0, 1.0);
                _ = try gq.ui.widgets.dragInt(&ui, "Seed", &drag_int_val, 0.5, 0, 1000);
                _ = try gq.ui.widgets.vec3Input(&ui, "TransformPos", &pos_vec, 0.05);
                try gq.ui.widgets.progressBar(&ui, slider_val, "Streaming Assets", 22.0);
                _ = try gq.ui.widgets.searchBox(&ui, "search_demo", &search_buf, "Search widgets...");
                _ = try gq.ui.widgets.textInput(&ui, "text_demo", &text_buf, .{ .placeholder = "Type UTF-8 text..." });
                _ = try gq.ui.widgets.dropdown(&ui, "preset_dd", &.{ "Default", "2D Studio", "Wide Viewport", "Profiler" }, &drop_idx);
                ui.endColumn();

                // Right column
                _ = try ui.beginColumn(8.0);
                try gq.ui.widgets.label(&ui, "Color Picker (HSV)", .{ .variant = .heading });
                _ = try gq.ui.widgets.colorPicker(&ui, "tint_picker", &picked_color);
                try gq.ui.widgets.separator(&ui, true);
                if (try gq.ui.widgets.collapsingHeader(&ui, "Scalable MSDF Title Preview", true)) {
                    try gq.ui.widgets.label(&ui, "MSDF Crisp Vector Text", .{ .variant = .heading, .use_msdf = true });
                }
                const st = ui.stats();
                const stats_line = try ui.fmtText("Boxes: {d} | Rects: {d} | Curves: {d} | Batches: {d}", .{ st.box_count, st.rect_instances, st.curve_instances, st.draw_batches });
                try gq.ui.widgets.badge(&ui, stats_line, null, null);
                ui.endColumn();
                ui.endRow();
            },
            1 => {
                try gq.ui.widgets.label(&ui, "100,000-Row VirtualList Benchmark (O(visible) layout cost)", .{ .variant = .heading });
                const vw = try gq.ui.widgets.beginVirtualList(&ui, "huge_list", 100_000, 24.0, .{ .fixed = 240.0 });
                for (vw.first_index..vw.end_index) |row| {
                    const txt = try ui.fmtText("Entity #{d:0>6} — Active Transform3D", .{row});
                    const tn = try gq.ui.widgets.treeNode(&ui, txt, 0, (row % 5 == 0), selected_tree == row, false);
                    if (tn.clicked) selected_tree = row;
                }
                try gq.ui.widgets.endVirtualList(&ui, vw);

                try gq.ui.widgets.label(&ui, "Sortable & Resizable Table", .{ .variant = .heading });
                _ = try gq.ui.widgets.tableHeader(&ui, "demo_tbl", &.{ "Subsystem", "Live (KB)", "Budget (KB)" }, &col_widths, &table_state);
                const rows = [_][3][]const u8{
                    .{ "gamique_rhi", "1,420", "32,768" },
                    .{ "gamique_ui", "384", "8,192" },
                    .{ "gamique_render3d", "4,112", "32,768" },
                };
                for (rows) |r| {
                    _ = try ui.beginRow(1.0);
                    for (r, 0..) |cell, ci| {
                        _ = try ui.leafBox(.{
                            .layout = .{
                                .width = if (ci + 1 == r.len) .{ .grow = .{ .min = 60.0 } } else .{ .fixed = col_widths[ci] },
                                .height = .{ .fixed = 22.0 },
                                .padding = gq.ui.Edges.xy(8.0, 2.0),
                            },
                            .paint = .{ .bg_color = ui.theme.bg_input },
                            .text = .{ .text = cell, .color = ui.theme.text_secondary, .font_size = ui.theme.font_size_small, .font_slot = .mono },
                            .flags = .{ .draw_background = true, .draw_text = true },
                        });
                    }
                    ui.endRow();
                }
            },
            else => {
                _ = try ui.beginRow(14.0);
                // Left: Curve & Gradient editors + Plot/Histogram
                _ = try ui.beginColumn(8.0);
                try gq.ui.widgets.label(&ui, "Cubic Bezier Curve Editor", .{ .variant = .heading });
                _ = try gq.ui.widgets.curveEditor(&ui, "anim_curve", &curve_state, 180.0);
                try gq.ui.widgets.label(&ui, "Gradient Stops", .{ .variant = .heading });
                _ = try gq.ui.widgets.gradientEditor(&ui, "grad_ed", &grad_stops, &grad_sel, 32.0);
                try gq.ui.widgets.plotLines(&ui, "sine_plot", &plot_samples, 0.0, 1.0, 90.0, ui.theme.info);
                try gq.ui.widgets.histogram(&ui, "hist_plot", &hist_samples, 0.0, 1.0, 90.0, ui.theme.success);
                ui.endColumn();

                _ = try gq.ui.widgets.splitter(&ui, "vp_split", true, &split_ratio, 1200.0);

                // Right: Live embedded 3D Render3D offscreen viewport
                _ = try ui.beginColumn(8.0);
                try gq.ui.widgets.label(&ui, "Embedded Live 3D Offscreen Viewport", .{ .variant = .heading });
                _ = try gq.ui.widgets.viewportImage(&ui, "vp_3d", preview_color, .{ .fixed = @floatFromInt(preview_w) }, .{ .fixed = @floatFromInt(preview_h) }, ui.theme.corner_lg);
                try gq.ui.widgets.label(&ui, "Rendered into an offscreen rhi.TextureHandle in the same RenderGraph frame.", .{ .variant = .secondary, .wrap = .word });
                ui.endColumn();
                ui.endRow();
            },
        }

        ui.endPanel();

        // Modal dialog
        if (try gq.ui.widgets.beginModal(&ui, "info_modal", &modal_open, 380.0, 180.0)) {
            try gq.ui.widgets.label(&ui, "Gamique UI Modal Dialog", .{ .variant = .heading });
            try gq.ui.widgets.label(&ui, "Modals sit on ZLayer.modal and block pointer and focus input to panels underneath.", .{ .variant = .secondary, .wrap = .word });
            try ui.spacer();
            _ = try ui.beginRow(8.0);
            try ui.spacer();
            if ((try gq.ui.widgets.button(&ui, "Close", .{ .primary = true })).clicked) modal_open = false;
            ui.endRow();
            gq.ui.widgets.endModal(&ui);
        }

        try ui.endFrame(&win);

        // Prepare spinning 3D preview mesh
        r3d.beginFrame();
        r3d.camera = .{
            .position = gq.Vec3.init(@cos(preview_angle) * 3.5, 2.0, @sin(preview_angle) * 3.5),
            .target = gq.Vec3.zero,
        };
        r3d.drawMesh(cube_mesh, .{
            .transform = .{ .rotation = gq.Quat.fromAxisAngle(gq.Vec3.up, preview_angle * 0.6) },
            .color = picked_color,
        });

        // Execute single RenderGraph frame: CopyPass -> Offscreen 3D Pass -> Swapchain UI Pass
        var rg = gq.graph.RenderGraph.init(arena);
        var up_ctx: UploadCtx = .{ .ui = &ui, .r3d = &r3d, .dev = &device };
        var p_ctx: PreviewCtx = .{ .r3d = &r3d, .vp_w = preview_w, .vp_h = preview_h };
        var u_ctx: UiPassCtx = .{ .ui = &ui, .vp_w = win.pixel_width, .vp_h = win.pixel_height };

        try rg.addUpload(.{
            .name = "ui_and_3d_uploads",
            .ctx = &up_ctx,
            .execute = struct {
                fn exec(cp: *gq.rhi.CopyPass, raw: ?*anyopaque) anyerror!void {
                    const c: *const UploadCtx = @ptrCast(@alignCast(raw.?));
                    try c.r3d.uploadPending(cp);
                    try c.ui.upload(c.dev, cp);
                }
            }.exec,
        });

        _ = try rg.addGraphicsPass(.{
            .name = "offscreen_3d_preview",
            .color_targets = &.{.{
                .target = .{ .external = preview_color },
                .load_op = .clear,
                .store_op = .store,
                .clear_color = gq.Color.fromRgba8(20, 24, 34, 255),
            }},
            .depth_target = .{
                .target = .{ .external = preview_depth },
                .load_op = .clear,
                .store_op = .dont_care,
            },
            .ctx = &p_ctx,
            .execute = struct {
                fn exec(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) anyerror!void {
                    const c: *const PreviewCtx = @ptrCast(@alignCast(raw.?));
                    c.r3d.render(rp, c.vp_w, c.vp_h);
                }
            }.exec,
        });

        var ui_target: gq.graph.TargetRef = .swapchain;
        if (is_shot_frame) {
            const sw = @max(win.pixel_width, 1);
            const sh = @max(win.pixel_height, 1);
            if (!shot_tex.isValid() or shot_w != sw or shot_h != sh) {
                if (shot_tex.isValid()) device.destroyTexture(shot_tex);
                shot_tex = try device.createTexture(.{
                    .width = sw,
                    .height = sh,
                    .format = device.swapchainFormat(),
                    .usage = .{ .color_target = true, .sampler = true },
                    .label = "sandbox08.screenshot",
                });
                shot_w = sw;
                shot_h = sh;
            }
            ui_target = .{ .external = shot_tex };
        }
        _ = try rg.addGraphicsPass(.{
            .name = "pass.ui",
            .color_targets = &.{.{
                .target = ui_target,
                .load_op = .clear,
                .store_op = .store,
                .clear_color = ui.theme.bg_canvas,
            }},
            .ctx = &u_ctx,
            .execute = struct {
                fn exec(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) anyerror!void {
                    const c: *const UiPassCtx = @ptrCast(@alignCast(raw.?));
                    c.ui.render(rp, c.vp_w, c.vp_h);
                }
            }.exec,
        });

        try rg.compile();
        var cmd = try device.beginCommandBuffer();
        if (try device.acquireSwapchain(&cmd, &win)) |sc| {
            u_ctx.vp_w = sc.width;
            u_ctx.vp_h = sc.height;
            _ = try rg.executeWithPool(&device, &cmd, &transient_pool, frame_count, null, null);
            var shot_rh: ?gq.rhi.ReadbackHandle = null;
            if (is_shot_frame and shot_tex.isValid()) {
                var cp_shot = try device.beginCopyPass(&cmd);
                shot_rh = try cp_shot.downloadTexture(shot_tex, .{ .x = 0, .y = 0, .width = shot_w, .height = shot_h });
                cp_shot.end();
            }
            try device.submit(&cmd);
            if (shot_rh) |rh| {
                defer device.destroyReadback(rh);
                try device.waitReadback(rh);
                const rb_buf = try tracked_gpa.alloc(u8, @as(usize, shot_w) * @as(usize, shot_h) * 4);
                defer tracked_gpa.free(rb_buf);
                const rb_bytes = try device.readbackData(rh, rb_buf);
                const fmt = device.swapchainFormat();
                const is_bgra = (fmt == .bgra8_unorm);
                try writeBmp24(io, tracked_gpa, cli.screenshot.?, shot_w, shot_h, rb_bytes, is_bgra);
            }
        } else {
            device.cancel(&cmd);
        }
    }
    }
    const final_mem = tracker.snapshot();
    if (final_mem.live_bytes != 0) {
        gq.core.log.app.warn("sandbox_08_ui shutdown detected {d} leaked bytes ({d} live allocations)", .{
            final_mem.live_bytes,
            final_mem.live_allocations,
        });
        return error.MemoryLeakDetected;
    }
}
