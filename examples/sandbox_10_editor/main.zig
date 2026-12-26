//! Live SDL3 GPU Gamique Engine Editor (`gamique_editor`, Milestone 0.10).
//!
//! CLI options:
//!   --frames=N       : Exit cleanly after N frames
//!   --driver=NAME    : Preferred SDL_GPU driver (vulkan, direct3d12, metal)
//!   --validate       : Enable GPU debug validation layers

const std = @import("std");
const gq = @import("gamique");
const ed_mod = @import("gamique_editor");
const shaders = @import("gamique_shaders");

pub const std_options: std.Options = .{
    .logFn = editorLogFn,
};

fn editorLogFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    gq.core.log.forwardStdLog(message_level, scope, format, args);
    std.log.defaultLog(message_level, scope, format, args);
}

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
    screenshot: ?[]const u8 = null,
    preset: ?u8 = null,
    theme: ?u8 = null,
    open_dropdown: bool = false,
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
        } else if (std.mem.startsWith(u8, arg, "--preset=")) {
            out.preset = std.fmt.parseInt(u8, arg["--preset=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, arg, "--theme=")) {
            out.theme = std.fmt.parseInt(u8, arg["--theme=".len..], 10) catch null;
        } else if (std.mem.eql(u8, arg, "--open-dropdown")) {
            out.open_dropdown = true;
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

const UploadCtx = struct {
    ed: *ed_mod.EditorContext,
    ui_ctx: *gq.ui.UiContext,
    r3d: *gq.render3d.Render3D,
    dd: *gq.debug_draw.DebugDraw,
    dev: *gq.rhi.Device,
};

const PickPassCtx = struct {
    ed: *ed_mod.EditorContext,
    vp_mat: gq.Mat4,
    items: []const ed_mod.picking.PickDrawItem,
};

const ViewportPassCtx = struct {
    ed: *ed_mod.EditorContext,
    r3d: *gq.render3d.Render3D,
    dd: *gq.debug_draw.DebugDraw,
    draw_outline: bool,
};

const GamePassCtx = struct {
    ed: *ed_mod.EditorContext,
    r3d: *gq.render3d.Render3D,
    game_cam: gq.render3d.Camera3D,
};

const UiPassCtx = struct {
    ui_ctx: *gq.ui.UiContext,
    w: u32,
    h: u32,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);

    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    {
        const gpa = tracker.allocator();
        var frame_arena = gq.core.FrameArena.init(gpa);
        defer frame_arena.deinit();

        var win = try gq.platform.Window.init(.{
            .title = "Gamique Engine Editor v" ++ gq.core.engine_version.string,
            .width = 1440,
            .height = 860,
            .resizable = true,
        });
        defer win.deinit();

        var device = try gq.rhi.Device.init(gpa, &win, .{
            .debug_validation = cli.validate,
            .present_mode = .vsync,
            .preferred_driver = cli.driver,
        });
        defer device.deinit();

        var r3d = try gq.render3d.Render3D.init(gpa, &device, shaders.mesh3d_basic_bundle);
        defer r3d.deinit(&device);
        try r3d.configureTarget(&device, device.swapchainFormat(), .d32_float, .x1);
        const cube_mesh = try r3d.createCubeMesh(&device, 1.2);
        const sphere_mesh = try r3d.createSphereMesh(&device, 0.75, 16, 24);

        var dd = try gq.debug_draw.DebugDraw.init(gpa, &device, shaders.debug_line_bundle);
        defer dd.deinit(&device);
        try dd.configure3DTarget(&device, device.swapchainFormat(), .d32_float, .x1);

        var ui_ctx = try gq.ui.UiContext.init(gpa, &device, .{
            .shaders = shaders.ui_bundle,
            .font_atlas_width = 1024,
            .font_atlas_height = 1024,
        });
        defer ui_ctx.deinit(&device);
        ui_ctx.fonts.loadSystemDefaults(io);
        if (cli.theme) |th| {
            ui_ctx.setThemePreset(switch (th) {
                1 => .slate_light,
                2 => .high_contrast,
                else => .obsidian,
            });
        }

        const init_preset: ed_mod.WorkspacePreset = if (cli.preset) |pv|
            @fromBackingInt(@as(u8, @intCast(@min(pv, 3))))
        else
            .default_unified;

        var ed = try ed_mod.EditorContext.init(gpa, &device, .{
            .project_name = "DemoProject",
            .scene_name = "MainLevel.gscene",
            .preset = init_preset,
            .editor_shaders = shaders.editor_bundle,
        });
        defer ed.deinit(&device);

        gq.core.log.attachGlobalSink(&ed.log_sink);
        defer gq.core.log.detachGlobalSink(&ed.log_sink);

        // Register sample assets & scene hierarchy
        _ = try ed.asset_db.registerOrUpdate("assets/scenes/main.gscene", .{ .uuid = gq.assets.AssetUuid.fromSeed(1), .importer = .scene });
        _ = try ed.asset_db.registerOrUpdate("assets/prefabs/hero.gprefab", .{ .uuid = gq.assets.AssetUuid.fromSeed(2), .importer = .prefab });
        _ = try ed.asset_db.registerOrUpdate("assets/materials/metal.gmat", .{ .uuid = gq.assets.AssetUuid.fromSeed(3), .importer = .generic });
        _ = try ed.asset_db.registerOrUpdate("assets/tilemaps/level1.gtilemap", .{ .uuid = gq.assets.AssetUuid.fromSeed(4), .importer = .generic });
        _ = try ed.asset_db.registerOrUpdate("assets/anim/hero.ganim", .{ .uuid = gq.assets.AssetUuid.fromSeed(5), .importer = .generic });
        _ = try ed.asset_db.registerOrUpdate("assets/ui/hud.gui", .{ .uuid = gq.assets.AssetUuid.fromSeed(6), .importer = .generic });

        const root = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "WorldRoot", .empty);
        const cube_ent = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "HeroCube", .mesh3d);
        const sphere_ent = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "Orb", .mesh3d);
        ed.world.get(gq.Transform3D, sphere_ent).?.position = gq.Vec3.init(2.4, 0.75, 0.0);
        const light_ent = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "KeyLight", .point_light);
        const cam_ent = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "MainCamera", .camera);
        try gq.scene.setParent(&ed.world, cube_ent, root);
        try gq.scene.setParent(&ed.world, sphere_ent, root);
        try gq.scene.setParent(&ed.world, light_ent, root);
        try gq.scene.setParent(&ed.world, cam_ent, root);
        try ed.selection_mgr.selectSingle(cube_ent);

        try ed.viewport_state.ensureTargets(&device, 800, 480);
        try ed.viewport_state.ensureGameTargets(&device, 800, 480);
        try ed.picking_pipe.ensureTargets(&device, 800, 480);
        ed.viewport_state.use_gpu_picking = ed.picking_pipe.supports_gpu_pick;

        var transient_pool = gq.graph.TransientTexturePool.init(gpa);
        defer transient_pool.deinit(&device);

        var shot_tex: gq.rhi.TextureHandle = .invalid;
        var shot_w: u32 = 0;
        var shot_h: u32 = 0;
        defer if (shot_tex.isValid()) device.destroyTexture(shot_tex);

        var input: gq.platform.InputState = .{};
        var clock = gq.platform.FrameClock.init(io, 60);
        var frame_count: u64 = 0;
        const target_frames: u64 = cli.max_frames orelse if (cli.screenshot != null) 4 else 0;
        defer device.waitIdle();

        while (true) {
            const poll = win.pollEvents(&input);
            if (poll.quit_requested or ed.quit_requested) break;
            if (cli.max_frames != null or cli.screenshot != null) {
                if (frame_count >= target_frames) break;
            }
            if (poll.minimized) continue;

            const is_shot_frame = (cli.screenshot != null) and (frame_count + 1 == target_frames);
            if (cli.open_dropdown and frame_count == 1) {
                const pid = ui_ctx.makeId("Preset");
                if (ui_ctx.retained.get(pid)) |ps| ps.popup_open = true;
            }

            const dt = clock.tick(io);
            const t_start = gq.core.compat.now(io);
            ed.profiler.beginFrame();
            frame_arena.reset();
            const arena = frame_arena.allocator();

            // Poll any in-flight GPU pick readback before building this frame's UI.
            _ = ed.picking_pipe.pollReadback(&device, ed.activeWorld(), &ed.selection_mgr, false) catch {};

            // Resize offscreen Scene/Game/Picking targets using HiDPI physical pixel scale.
            const sx = ui_ctx.effectiveScaleX();
            const sy = ui_ctx.effectiveScaleY();
            if (ed.viewport_state.last_rect.w >= 64.0 and ed.viewport_state.last_rect.h >= 64.0) {
                const nw: u32 = @intFromFloat(@max(64.0, ed.viewport_state.last_rect.w * sx));
                const nh: u32 = @intFromFloat(@max(64.0, ed.viewport_state.last_rect.h * sy));
                try ed.viewport_state.ensureTargets(&device, nw, nh);
                try ed.picking_pipe.ensureTargets(&device, nw, nh);
            }
            if (ed.viewport_state.game_last_rect.w >= 64.0 and ed.viewport_state.game_last_rect.h >= 64.0) {
                const gw: u32 = @intFromFloat(@max(64.0, ed.viewport_state.game_last_rect.w * sx));
                const gh: u32 = @intFromFloat(@max(64.0, ed.viewport_state.game_last_rect.h * sy));
                try ed.viewport_state.ensureGameTargets(&device, gw, gh);
            }

            try ed.updateSimulation(dt, null);

            // Build UI frame
            try ui_ctx.beginFrame(arena, &win, &input, dt);
            try ed.drawFrame(&ui_ctx, &device, io);
            try ui_ctx.endFrame(&win);

            // Populate 3D viewport draw list & picking items from GlobalTransform3D.
            const active_w = ed.activeWorld();
            r3d.beginFrame();
            r3d.camera = ed.viewport_state.camera;
            r3d.ambient_strength = switch (ed.viewport_state.shading_mode) {
                .unlit => 1.0,
                else => 0.22,
            };

            var pick_items: std.ArrayList(ed_mod.picking.PickDrawItem) = .empty;
            if (active_w.storeConst(gq.scene.MeshComponent)) |ms| {
                for (ms.entities(), 0..) |e, i| {
                    const tx = ed_mod.panels.viewport.entityWorldTransform(active_w, e) orelse gq.Transform3D.identity;
                    const is_sel = ed.selection_mgr.isSelected(e);
                    const mesh_h = if (i % 2 == 0) cube_mesh else sphere_mesh;
                    const col = switch (ed.viewport_state.shading_mode) {
                        .normals => gq.Color.rgba(0.55, 0.85, 0.95, 1.0),
                        .metallic_roughness => gq.Color.rgba(0.75, 0.75, 0.75, 1.0),
                        .shadow_cascades => gq.Color.rgba(0.35, 0.90, 0.45, 1.0),
                        .cluster_heatmap => gq.Color.rgba(0.95, 0.35, 0.20, 1.0),
                        else => if (is_sel)
                            gq.Color.rgba(0.95, 0.62, 0.25, 1.0)
                        else
                            gq.Color.rgba(0.45, 0.68, 0.92, 1.0),
                    };
                    r3d.drawMesh(mesh_h, .{ .transform = tx, .color = col });
                    if (r3d.getMeshBuffers(mesh_h)) |bufs| {
                        if (bufs.uploaded) {
                            try pick_items.append(arena, .{
                                .entity = e,
                                .model = tx.toMat4(),
                                .vertex_buffer = bufs.vertex_buffer,
                                .index_buffer = bufs.index_buffer,
                                .index_count = bufs.index_count,
                            });
                        }
                    }
                }
            }

            dd.beginFrame();
            ed.viewport_state.emitOverlays(&dd, active_w, &ed.selection_mgr, &ed.gizmo);

            const vp_w = ed.viewport_state.target_w;
            const vp_h = ed.viewport_state.target_h;
            const vp_aspect = @as(f32, @floatFromInt(vp_w)) / @as(f32, @floatFromInt(@max(vp_h, 1)));
            const scene_vp_mat = ed.viewport_state.camera.viewProj(vp_aspect);
            const game_cam = ed_mod.panels.viewport.findGameCamera(active_w, ed.viewport_state.camera);
            const pick_req = ed.viewport_state.pending_pick;
            ed.viewport_state.pending_pick = .{};

            // Execute RenderGraph (Upload -> Mask -> Optional Pick -> Scene VP + Outline -> Game VP -> Main UI)
            var cmd = try device.beginCommandBuffer();
            var cmd_done = false;
            errdefer if (!cmd_done) device.cancel(&cmd);
            if (try device.acquireSwapchain(&cmd, &win)) |_| {
                var rg = gq.graph.RenderGraph.init(arena);
                var up_ctx: UploadCtx = .{ .ed = ed, .ui_ctx = &ui_ctx, .r3d = &r3d, .dd = &dd, .dev = &device };
                try rg.addUpload(.{
                    .name = "editor.upload",
                    .ctx = &up_ctx,
                    .execute = struct {
                        fn run(cp: *gq.rhi.CopyPass, raw: ?*anyopaque) !void {
                            const c: *UploadCtx = @ptrCast(@alignCast(raw.?));
                            try c.r3d.uploadPending(cp);
                            try c.dd.upload(c.dev, cp);
                            _ = c.ed.asset_browser_state.bakePending(c.dev, cp, &c.ed.asset_db) catch 0;
                            try c.ui_ctx.upload(c.dev, cp);
                        }
                    }.run,
                });

                const mask_res = rg.declareResource();
                var mask_ctx: PickPassCtx = .{ .ed = ed, .vp_mat = scene_vp_mat, .items = pick_items.items };
                if (ed.viewport_state.show_outline and ed.picking_pipe.mask_tex.isValid()) {
                    _ = try rg.addGraphicsPass(.{
                        .name = "editor.selection_mask",
                        .writes = &.{mask_res},
                        .color_targets = &.{.{
                            .target = .{ .external = ed.picking_pipe.mask_tex },
                            .load_op = .clear,
                            .store_op = .store,
                            .clear_color = gq.Color.rgba(0.0, 0.0, 0.0, 0.0),
                        }},
                        .depth_target = .{
                            .target = .{ .external = ed.picking_pipe.pick_depth },
                            .load_op = .clear,
                            .store_op = .dont_care,
                        },
                        .ctx = &mask_ctx,
                        .execute = struct {
                            fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                                const c: *PickPassCtx = @ptrCast(@alignCast(raw.?));
                                c.ed.picking_pipe.drawSelectionMaskPass(rp, c.vp_mat, c.items, &c.ed.selection_mgr);
                            }
                        }.run,
                    });
                }

                const pick_res = rg.declareResource();
                const run_pick = pick_req.active and ed.picking_pipe.supports_gpu_pick and ed.picking_pipe.pick_tex.isValid();
                if (run_pick) {
                    _ = try rg.addGraphicsPass(.{
                        .name = "editor.pick_id",
                        .writes = &.{pick_res},
                        .color_targets = &.{.{
                            .target = .{ .external = ed.picking_pipe.pick_tex },
                            .load_op = .clear,
                            .store_op = .store,
                            .clear_color = gq.Color.rgba(0.0, 0.0, 0.0, 0.0),
                        }},
                        .depth_target = .{
                            .target = .{ .external = ed.picking_pipe.pick_depth },
                            .load_op = .clear,
                            .store_op = .dont_care,
                        },
                        .ctx = &mask_ctx,
                        .execute = struct {
                            fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                                const c: *PickPassCtx = @ptrCast(@alignCast(raw.?));
                                c.ed.picking_pipe.drawPickPass(rp, c.vp_mat, c.items);
                            }
                        }.run,
                    });
                }

                const vp_res = rg.declareResource();
                var vp_ctx: ViewportPassCtx = .{
                    .ed = ed,
                    .r3d = &r3d,
                    .dd = &dd,
                    .draw_outline = ed.viewport_state.show_outline and ed.picking_pipe.mask_tex.isValid(),
                };
                _ = try rg.addGraphicsPass(.{
                    .name = "editor.viewport_3d",
                    .reads = if (vp_ctx.draw_outline) &.{mask_res} else &.{},
                    .writes = &.{vp_res},
                    .color_targets = &.{.{
                        .target = .{ .external = ed.viewport_state.color_tex },
                        .load_op = .clear,
                        .store_op = .store,
                        .clear_color = gq.Color.rgba(0.11, 0.13, 0.17, 1.0),
                    }},
                    .depth_target = .{
                        .target = .{ .external = ed.viewport_state.depth_tex },
                        .load_op = .clear,
                        .store_op = .dont_care,
                    },
                    .ctx = &vp_ctx,
                    .execute = struct {
                        fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                            const c: *ViewportPassCtx = @ptrCast(@alignCast(raw.?));
                            const w = c.ed.viewport_state.target_w;
                            const h = c.ed.viewport_state.target_h;
                            c.r3d.render(rp, w, h);
                            const aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(@max(h, 1)));
                            c.dd.render3D(rp, c.r3d.camera.viewProj(aspect), w, h);
                            if (c.draw_outline) c.ed.picking_pipe.drawOutlineComposite(rp);
                        }
                    }.run,
                });

                const game_res = rg.declareResource();
                var game_ctx: GamePassCtx = .{ .ed = ed, .r3d = &r3d, .game_cam = game_cam };
                _ = try rg.addGraphicsPass(.{
                    .name = "editor.viewport_game",
                    .writes = &.{game_res},
                    .color_targets = &.{.{
                        .target = .{ .external = ed.viewport_state.game_color_tex },
                        .load_op = .clear,
                        .store_op = .store,
                        .clear_color = gq.Color.rgba(0.08, 0.10, 0.14, 1.0),
                    }},
                    .depth_target = .{
                        .target = .{ .external = ed.viewport_state.game_depth_tex },
                        .load_op = .clear,
                        .store_op = .dont_care,
                    },
                    .ctx = &game_ctx,
                    .execute = struct {
                        fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                            const c: *GamePassCtx = @ptrCast(@alignCast(raw.?));
                            const prev_cam = c.r3d.camera;
                            c.r3d.camera = c.game_cam;
                            c.r3d.render(rp, c.ed.viewport_state.game_target_w, c.ed.viewport_state.game_target_h);
                            c.r3d.camera = prev_cam;
                        }
                    }.run,
                });

                var ui_pass_ctx: UiPassCtx = .{ .ui_ctx = &ui_ctx, .w = win.pixel_width, .h = win.pixel_height };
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
                            .label = "editor.screenshot",
                        });
                        shot_w = sw;
                        shot_h = sh;
                    }
                    ui_target = .{ .external = shot_tex };
                }
                _ = try rg.addGraphicsPass(.{
                    .name = "editor.ui_shell",
                    .reads = &.{ vp_res, game_res },
                    .color_targets = &.{.{
                        .target = ui_target,
                        .load_op = .clear,
                        .store_op = .store,
                        .clear_color = gq.Color.rgba(0.06, 0.07, 0.08, 1.0),
                    }},
                    .ctx = &ui_pass_ctx,
                    .execute = struct {
                        fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                            const c: *UiPassCtx = @ptrCast(@alignCast(raw.?));
                            c.ui_ctx.render(rp, c.w, c.h);
                        }
                    }.run,
                });

                const aliasing = try rg.executeWithPool(&device, &cmd, &transient_pool, frame_count, &ed.profiler, io);
                var shot_rh: ?gq.rhi.ReadbackHandle = null;
                if (is_shot_frame and shot_tex.isValid()) {
                    var cp_shot = try device.beginCopyPass(&cmd);
                    shot_rh = try cp_shot.downloadTexture(shot_tex, .{ .x = 0, .y = 0, .width = shot_w, .height = shot_h });
                    cp_shot.end();
                } else if (run_pick) {
                    var cp_pick = try device.beginCopyPass(&cmd);
                    ed.picking_pipe.requestReadback(&device, &cp_pick, pick_req, active_w) catch {};
                    cp_pick.end();
                }
                if (frame_count % 15 == 0) {
                    try ed.captureRenderGraphSnapshot(&rg, aliasing);
                }
                cmd_done = true;
                try device.submitTimed(&cmd, io);
                if (shot_rh) |rh| {
                    defer device.destroyReadback(rh);
                    try device.waitReadback(rh);
                    const rb_buf = try gpa.alloc(u8, @as(usize, shot_w) * @as(usize, shot_h) * 4);
                    defer gpa.free(rb_buf);
                    const rb_bytes = try device.readbackData(rh, rb_buf);
                    const fmt = device.swapchainFormat();
                    const is_bgra = (fmt == .bgra8_unorm);
                    try writeBmp24(io, gpa, cli.screenshot.?, shot_w, shot_h, rb_bytes, is_bgra);
                }
                device.pollGpuTimings(io);
                ed.last_gpu_ms = @as(f64, @floatFromInt(device.gpuTimingStats().last_gpu_frame_ns)) / 1_000_000.0;
            } else {
                cmd_done = true;
                device.cancel(&cmd);
            }

            ed.profiler.endFrame();
            const frame_ns = gq.core.compat.elapsedNs(t_start, gq.core.compat.now(io));
            const frame_ms = @as(f64, @floatFromInt(frame_ns)) / 1_000_000.0;
            ed.last_frame_ms = frame_ms;
            ed.frame_history.push(.{ .frame_index = frame_count, .frame_ms = frame_ms });
            frame_count += 1;
        }
    }

    const leaks = tracker.snapshot().live_bytes;
    if (leaks != 0) {
        std.debug.print("ERROR: gamique_editor leaked {d} bytes!\n", .{leaks});
        return error.MemoryLeakDetected;
    }
}
