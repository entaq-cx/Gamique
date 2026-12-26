//! Gamique Milestone 0.4 PBR & GPU-Driven Rendering Sandbox (SDL3 GPU: Vulkan / D3D12 / Metal).
//!
//! Exercises all 5 Milestone 0.4 deliverables end-to-end:
//! 1. glTF 2.0 / GLB scene, PBR metallic-roughness material, PNG texture, and skeletal animation (`SkeletonPose`)
//! 2. Cook-Torrance metallic-roughness PBR + Split-Sum Image-Based Lighting (CPU + GPU compute baker + Skybox)
//! 3. Clustered Forward+ lighting (`16x9x24 = 3456` clusters) with 128+ dynamic point/spot lights
//! 4. 4-cascade PSSM Cascaded Shadow Maps (CSM) + 2048x2048 4x4 tile Shadow Atlas (spot & point lights)
//! 5. Compute-shader frustum culling + GPU-driven indirect drawing (`SDL_DrawGPUIndexedPrimitivesIndirect`)
//!    composed inside `RenderGraph` with HDR MSAA 4x, Bloom, AgX tonemapping, and MSDF HUD telemetry.
//!
//! Controls:
//!   WASD / Arrows : Orbit & zoom camera
//!   Space         : Toggle camera auto-orbit
//!   C             : Toggle GPU compute frustum culling (ON = GPU compute pass, OFF = CPU fallback)
//!   F             : Toggle CSM + Shadow Atlas shadows
//!   K             : Toggle IBL skybox
//!   L             : Toggle 128 vs 16 dynamic lights
//!   1 / 2 / 3     : Tonemapper (None / ACES / AgX)
//!   B             : Toggle HDR Bloom
//!   M             : Cycle AA mode (None -> MSAA 4x -> FXAA -> MSAA 4x + FXAA)
//!   G             : Toggle 2D HUD wireframe overlay
//!   Escape        : Quit
//!
//! CLI options:
//!   --frames=N           : Automatically exit after N frames (useful for automated GPU smoke tests)
//!   --driver=NAME        : Preferred SDL_GPU driver (e.g. direct3d12, vulkan, metal)
//!   --validate           : Enable GPU backend debug validation layers
//!   --no-gpu-ibl         : Skip startup GPU compute IBL re-bake (use CPU-baked IBL directly)

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
    gpu_ibl: bool = true,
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
        } else if (std.mem.eql(u8, arg, "--validate")) {
            out.validate = true;
        } else if (std.mem.eql(u8, arg, "--no-gpu-ibl")) {
            out.gpu_ibl = false;
        }
    }
    return out;
}

const SphereItem = struct {
    position: gq.Vec3,
    material: gq.render3d.MaterialHandle,
};

fn hsvToRgb(h_deg: f32, s: f32, v: f32) gq.Color {
    const h = @mod(h_deg, 360.0) / 60.0;
    const c = v * s;
    const x = c * (1.0 - @abs(@mod(h, 2.0) - 1.0));
    const m = v - c;
    var r: f32 = 0.0;
    var g: f32 = 0.0;
    var b: f32 = 0.0;
    if (h < 1.0) {
        r = c;
        g = x;
    } else if (h < 2.0) {
        r = x;
        g = c;
    } else if (h < 3.0) {
        g = c;
        b = x;
    } else if (h < 4.0) {
        g = x;
        b = c;
    } else if (h < 5.0) {
        r = x;
        b = c;
    } else {
        r = c;
        b = x;
    }
    return gq.Color.rgb(r + m, g + m, b + m);
}

fn runSandbox(gpa: std.mem.Allocator, io: gq.core.Io, cli: CliOptions, tracker: *gq.core.TrackingAllocator) !void {
    var frame_arena = gq.core.FrameArena.initWithLimit(gpa, 16 * 1024 * 1024);
    defer frame_arena.deinit();

    var win = try gq.platform.Window.init(.{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — PBR + IBL + Clustered+ + CSM Shadows + GPU Indirect",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });
    defer win.deinit();

    var dev = try gq.rhi.Device.init(gpa, &win, .{
        .debug_validation = cli.validate,
        .present_mode = .vsync,
        .preferred_driver = cli.driver,
    });
    defer dev.deinit();

    var pool = gq.graph.TransientTexturePool.init(gpa);
    defer pool.deinit(&dev);

    var pp = try gq.postprocess.PostProcessStack.init(gpa, &dev, .{
        .tonemap = .agx,
        .bloom_enabled = true,
        .aa_mode = .msaa_4x,
    }, shaders.postprocess_bundle);
    defer pp.deinit(&dev);

    var pbr = try gq.render3d.PbrRenderer.init(gpa, &dev, shaders.pbr_bundle, .{});
    defer pbr.deinit(&dev);

    var r2d = try gq.render2d.Render2D.init(gpa, &dev, shaders.sprite2d_bundle);
    defer r2d.deinit(&dev);

    var text = try gq.render2d.MsdfTextRenderer.init(gpa, &dev, shaders.msdf_text_bundle);
    defer text.deinit(&dev);

    var hud_font = try gq.render2d.MsdfFont.initBuiltinAscii(gpa, &dev);
    defer hud_font.deinit(&dev);

    var debug_draw = try gq.debug_draw.DebugDraw.init(gpa, &dev, shaders.debug_line_bundle);
    defer debug_draw.deinit(&dev);

    // Optional GPU compute IBL bake (uploads env_cube first, then runs all 3 compute shaders)
    if (cli.gpu_ibl) {
        var up_cmd = try dev.beginCommandBuffer();
        var up_finalized = false;
        errdefer if (!up_finalized) dev.cancel(&up_cmd);
        {
            var cp = try dev.beginCopyPass(&up_cmd);
            defer cp.end();
            try pbr.ibl.uploadIfDirty(&cp);
        }
        up_finalized = true;
        try dev.submit(&up_cmd);

        var ibl_cmd = try dev.beginCommandBuffer();
        var ibl_finalized = false;
        errdefer if (!ibl_finalized) dev.cancel(&ibl_cmd);
        try pbr.ibl.bakeOnGpu(&dev, &ibl_cmd, shaders.ibl_compute_bundle);
        ibl_finalized = true;
        try dev.submit(&ibl_cmd);
        dev.waitIdle();
    }

    // Build and load procedural skinned GLB asset (textures + joints + animation clip)
    const glb_bytes = try gq.render3d.gltf.buildTestSkinnedGlb(gpa, 32, 32);
    defer gpa.free(glb_bytes);

    var gltf_scene = try gq.render3d.gltf.loadGlb(gpa, glb_bytes, io, null);
    defer gltf_scene.deinit();

    var uploaded_gltf = try pbr.uploadGltfScene(&dev, &gltf_scene);
    defer uploaded_gltf.deinit(&dev, &pbr);

    var pose = try gq.render3d.gltf.SkeletonPose.init(gpa, &gltf_scene);
    defer pose.deinit();

    // Procedural PBR showcase geometry
    var ground_data = try gq.render3d.mesh.generatePbrPlane(gpa, 36.0, 36.0);
    defer ground_data.deinit(gpa);
    const ground_slice = try pbr.appendMesh(&ground_data);

    var sphere_data = try gq.render3d.mesh.generatePbrUvSphere(gpa, 0.55, 24, 36);
    defer sphere_data.deinit(gpa);
    const sphere_slice = try pbr.appendMesh(&sphere_data);

    var cube_data = try gq.render3d.mesh.generatePbrCube(gpa, 1.0);
    defer cube_data.deinit(gpa);
    const cube_slice = try pbr.appendMesh(&cube_data);

    const ground_mat = try pbr.createMaterial(.{
        .base_color_factor = gq.Color.rgb(0.16, 0.19, 0.24),
        .metallic_factor = 0.08,
        .roughness_factor = 0.72,
    });
    const pillar_mat = try pbr.createMaterial(.{
        .base_color_factor = gq.Color.rgb(0.84, 0.68, 0.36),
        .metallic_factor = 0.92,
        .roughness_factor = 0.24,
    });
    const emissive_mat = try pbr.createMaterial(.{
        .base_color_factor = gq.Color.rgb(0.2, 0.85, 1.0),
        .emissive_factor = gq.Vec3.init(1.2, 3.8, 5.2),
        .metallic_factor = 0.0,
        .roughness_factor = 0.35,
    });
    const glass_mat = try pbr.createMaterial(.{
        .base_color_factor = gq.Color.rgba(0.55, 0.85, 1.0, 0.42),
        .metallic_factor = 0.1,
        .roughness_factor = 0.08,
        .alpha_mode = .blend,
        .double_sided = true,
    });

    // 5x5 Metallic-Roughness Calibration Grid (25 PBR spheres)
    var sphere_grid: [25]SphereItem = undefined;
    for (0..5) |row| {
        const metallic = @as(f32, @floatFromInt(row)) / 4.0;
        for (0..5) |col| {
            const roughness = 0.08 + (@as(f32, @floatFromInt(col)) / 4.0) * 0.88;
            const x = (@as(f32, @floatFromInt(col)) - 2.0) * 1.45;
            const z = (@as(f32, @floatFromInt(row)) - 2.0) * 1.45;
            const mh = try pbr.createMaterial(.{
                .base_color_factor = gq.Color.rgb(0.86, 0.34, 0.22),
                .metallic_factor = metallic,
                .roughness_factor = roughness,
            });
            sphere_grid[row * 5 + col] = .{
                .position = gq.Vec3.init(x, 0.6, z),
                .material = mh,
            };
        }
    }

    try gq.core.compat.printStdout(
        io,
        "Gamique {s} PBR Sandbox started on GPU driver: {s} (swapchain={t}, ds={t}, gpu_ibl={})\n",
        .{
            gq.core.engine_version.string,
            dev.driverName(),
            dev.swapchainFormat(),
            dev.depthStencilFormat(),
            cli.gpu_ibl,
        },
    );

    var input: gq.platform.InputState = .{};
    var clock = gq.platform.FrameClock.init(io, 60);
    var profiler = gq.core.Profiler.init();

    var auto_orbit = true;
    var show_debug = false;
    var many_lights = true;
    var cam_angle: f32 = 0.65;
    var cam_dist: f32 = 12.5;
    const cam_height: f32 = 5.4;
    var stats_timer: f32 = 0.0;
    var last_aliasing: gq.graph.AliasingStats = .{};
    var hud_buf: [224]u8 = undefined;

    while (true) {
        const poll = win.pollEvents(&input);
        if (poll.quit_requested) break;

        if (input.isKeyJustPressed(.escape)) break;
        if (input.isKeyJustPressed(.space)) auto_orbit = !auto_orbit;
        if (input.isKeyJustPressed(.g)) show_debug = !show_debug;
        if (input.isKeyJustPressed(.c)) pbr.gpu_cull_enabled = !pbr.gpu_cull_enabled;
        if (input.isKeyJustPressed(.f)) pbr.shadows_enabled = !pbr.shadows_enabled;
        if (input.isKeyJustPressed(.k)) pbr.skybox_enabled = !pbr.skybox_enabled;
        if (input.isKeyJustPressed(.l)) many_lights = !many_lights;
        if (input.isKeyJustPressed(.num_1)) pp.config.tonemap = .none;
        if (input.isKeyJustPressed(.num_2)) pp.config.tonemap = .aces;
        if (input.isKeyJustPressed(.num_3)) pp.config.tonemap = .agx;
        if (input.isKeyJustPressed(.b)) pp.config.bloom_enabled = !pp.config.bloom_enabled;
        if (input.isKeyJustPressed(.m)) {
            pp.config.aa_mode = switch (pp.config.aa_mode) {
                .none => .msaa_4x,
                .msaa_2x, .msaa_4x => .fxaa,
                .fxaa => .msaa_4x_fxaa,
                .msaa_4x_fxaa => .none,
            };
        }

        const dt = clock.tick(io);
        const t: f32 = @floatCast(clock.elapsed_seconds);

        const move_speed: f32 = 1.8 * dt;
        if (input.isKeyDown(.a) or input.isKeyDown(.left)) cam_angle -= move_speed;
        if (input.isKeyDown(.d) or input.isKeyDown(.right)) cam_angle += move_speed;
        if (input.isKeyDown(.w) or input.isKeyDown(.up)) cam_dist = @max(4.5, cam_dist - 6.0 * dt);
        if (input.isKeyDown(.s) or input.isKeyDown(.down)) cam_dist = @min(26.0, cam_dist + 6.0 * dt);
        if (auto_orbit) cam_angle += 0.25 * dt;

        profiler.beginFrame();
        defer profiler.endFrame();
        dev.pollGpuTimings(io);
        dev.resetFrameCounters();

        r2d.beginFrame();
        text.beginFrame();
        debug_draw.beginFrame();
        pbr.beginFrame();

        // Animate camera & directional sun light
        pbr.camera.position = gq.Vec3.init(
            @cos(cam_angle) * cam_dist,
            cam_height,
            @sin(cam_angle) * cam_dist,
        );
        pbr.camera.target = gq.Vec3.init(0.0, 1.0, 0.0);
        pbr.camera.near = 0.25;
        pbr.camera.far = 90.0;

        pbr.sun = .{
            .direction = gq.Vec3.init(@cos(t * 0.18) * 0.55, 0.82, @sin(t * 0.18) * 0.45).normalize(),
            .color = gq.Color.rgb(1.0, 0.96, 0.90),
            .intensity = 2.8,
            .cast_shadows = true,
        };

        // Ground & framing pillars
        pbr.drawMeshSlice(ground_slice, .{
            .transform = gq.Transform3D.fromPosition(gq.Vec3.init(0.0, 0.0, 0.0)),
            .material = ground_mat,
            .cast_shadow = false,
        });

        for (0..6) |pi| {
            const ang = @as(f32, @floatFromInt(pi)) * (std.math.tau / 6.0);
            const px = @cos(ang) * 7.8;
            const pz = @sin(ang) * 7.8;
            pbr.drawMeshSlice(cube_slice, .{
                .transform = .{
                    .position = gq.Vec3.init(px, 1.5, pz),
                    .rotation = gq.Quat.fromAxisAngle(gq.Vec3.unit_y, -ang),
                    .scale = gq.Vec3.init(0.8, 3.0, 0.8),
                },
                .material = pillar_mat,
            });
            pbr.drawMeshSlice(cube_slice, .{
                .transform = .{
                    .position = gq.Vec3.init(px, 3.25, pz),
                    .rotation = gq.Quat.fromAxisAngle(gq.Vec3.unit_y, t * 0.7 + ang),
                    .scale = gq.Vec3.splat(0.45),
                },
                .material = emissive_mat,
            });
        }

        // 5x5 PBR Sphere calibration grid
        for (sphere_grid) |item| {
            pbr.drawMeshSlice(sphere_slice, .{
                .transform = gq.Transform3D.fromPosition(item.position),
                .material = item.material,
            });
        }

        // Transparent glass spheres orbiting above the grid
        for (0..4) |gi| {
            const ga = t * 0.65 + @as(f32, @floatFromInt(gi)) * (std.math.pi * 0.5);
            pbr.drawMeshSlice(sphere_slice, .{
                .transform = .{
                    .position = gq.Vec3.init(@cos(ga) * 4.8, 1.9 + 0.35 * @sin(t * 2.0 + ga), @sin(ga) * 4.8),
                    .rotation = gq.Quat.identity,
                    .scale = gq.Vec3.splat(1.25),
                },
                .material = glass_mat,
                .cast_shadow = false,
            });
        }

        // Ring of skeletal-animated glTF 2.0 characters loaded from `.glb`
        pose.sampleClip(&gltf_scene, 0, t, true);
        pose.updateWorldTransforms(&gltf_scene);
        for (0..4) |si| {
            const sa = @as(f32, @floatFromInt(si)) * (std.math.pi * 0.5) + std.math.pi * 0.25;
            pbr.drawGltfScene(&gltf_scene, &uploaded_gltf, &pose, .{
                .position = gq.Vec3.init(@cos(sa) * 5.8, 0.0, @sin(sa) * 5.8),
                .rotation = gq.Quat.fromAxisAngle(gq.Vec3.unit_y, -sa),
                .scale = gq.Vec3.splat(1.25),
            });
        }

        // Clustered Forward+ lights: 16 or 128 dynamic point lights + 2 shadow-casting spot lights
        pbr.addSpotLight(.{
            .position = gq.Vec3.init(-6.0, 6.2, -4.5),
            .direction = gq.Vec3.init(0.55, -0.75, 0.4).normalize(),
            .color = gq.Color.rgb(1.0, 0.88, 0.70),
            .intensity = 32.0,
            .range = 18.0,
            .cast_shadows = true,
        });
        pbr.addSpotLight(.{
            .position = gq.Vec3.init(6.0, 6.2, 4.5),
            .direction = gq.Vec3.init(-0.55, -0.75, -0.4).normalize(),
            .color = gq.Color.rgb(0.65, 0.85, 1.0),
            .intensity = 30.0,
            .range = 18.0,
            .cast_shadows = true,
        });

        const light_count: usize = if (many_lights) 128 else 16;
        for (0..light_count) |li| {
            const fl: f32 = @floatFromInt(li);
            const ring = 2.6 + @as(f32, @floatFromInt(li % 4)) * 2.4;
            const orbit = t * (0.35 + 0.07 * @as(f32, @floatFromInt(li % 5))) + fl * (std.math.tau / @as(f32, @floatFromInt(light_count)));
            const hue = @mod(fl * 21.0 + t * 25.0, 360.0);
            pbr.addPointLight(.{
                .position = gq.Vec3.init(
                    @cos(orbit) * ring,
                    0.9 + 0.6 * @sin(t * 2.2 + fl * 0.4),
                    @sin(orbit) * ring,
                ),
                .color = hsvToRgb(hue, 0.85, 1.0),
                .intensity = if (many_lights) 4.5 else 11.0,
                .range = 5.5,
                .cast_shadows = (li == 0), // 1 omnidirectional shadow-casting point light (6 atlas tiles)
            });
        }

        // Acquire swapchain and build declarative RenderGraph
        var cmd = try dev.beginCommandBuffer();
        var finalized = false;
        errdefer if (!finalized) dev.cancel(&cmd);

        const sc_opt = try dev.acquireSwapchain(&cmd, &win);
        if (sc_opt) |sc| {
            r2d.setCullViewport(sc.width, sc.height);

            // 2D MSDF telemetry HUD
            r2d.drawQuad(.{
                .pos = gq.Vec2.init(20, 20),
                .size = gq.Vec2.init(670, 74),
                .color = gq.Color.rgba(0.05, 0.08, 0.13, 0.84),
                .layer = 0,
            });
            const gpu_stats = pbr.last_stats;
            const gp_timing = dev.gpuTimingStats();
            const gpu_ms = @as(f64, @floatFromInt(gp_timing.last_gpu_frame_ns)) / 1_000_000.0;
            const hud_text = std.fmt.bufPrint(
                &hud_buf,
                "Gamique {s} PBR | obj={d} cpu_cull={d} batch={d} | lights={d} | atlas={d} | gpu={d:.2}ms | [C]GpuCull:{s} [F]Shad:{s} [L]128L:{s}",
                .{
                    gq.core.engine_version.string,
                    gpu_stats.submitted_opaque,
                    gpu_stats.cpu_culled_opaque,
                    gpu_stats.indirect_batches,
                    gpu_stats.active_lights,
                    gpu_stats.shadow_atlas_tiles,
                    gpu_ms,
                    if (pbr.gpu_cull_enabled) "ON" else "OFF",
                    if (pbr.shadows_enabled) "ON" else "OFF",
                    if (many_lights) "ON" else "OFF",
                },
            ) catch "Gamique " ++ gq.core.engine_version.string ++ " PBR";
            text.drawText(&hud_font, hud_text, gq.Vec2.init(32, 34), .{
                .font_size = 15.0,
                .color = gq.Color.white,
                .shadow_offset = gq.Vec2.init(1.5, 1.5),
                .shadow_color = gq.Color.rgba(0, 0, 0, 0.75),
            });
            if (show_debug) {
                debug_draw.rect2D(gq.math.Rect.init(20, 20, 670, 74), gq.Color.rgba(0.35, 0.85, 1.0, 0.75));
            }

            var rg = gq.graph.RenderGraph.init(frame_arena.allocator());

            const HudUploadCtx = struct {
                dev: *gq.rhi.Device,
                font: *gq.render2d.MsdfFont,
                r2d: *gq.render2d.Render2D,
                text: *gq.render2d.MsdfTextRenderer,
                dd: *gq.debug_draw.DebugDraw,
            };
            const up_ctx = try frame_arena.allocator().create(HudUploadCtx);
            up_ctx.* = .{ .dev = &dev, .font = &hud_font, .r2d = &r2d, .text = &text, .dd = &debug_draw };
            try rg.addUpload(.{
                .name = "upload.hud_2d",
                .ctx = up_ctx,
                .execute = struct {
                    fn run(cp: *gq.rhi.CopyPass, raw: ?*anyopaque) !void {
                        const c: *HudUploadCtx = @ptrCast(@alignCast(raw.?));
                        try c.font.uploadIfDirty(cp);
                        try c.r2d.upload(c.dev, cp);
                        try c.text.upload(c.dev, cp);
                        try c.dd.upload(c.dev, cp);
                    }
                }.run,
            });

            const clear_col = gq.Color.rgba(0.03, 0.05, 0.09, 1.0);
            if (pp.isActive()) {
                const hdr_fmt: gq.rhi.TextureFormat = .rgba16_float;
                const depth_fmt = dev.depthStencilFormat();
                const msaa = pp.effectiveMsaaSamples(&dev, hdr_fmt, depth_fmt);

                const hdr_resolved = try rg.createTransientTexture("pbr.hdr_resolved", .{
                    .width = sc.width,
                    .height = sc.height,
                    .format = hdr_fmt,
                    .usage = .{ .color_target = true, .sampler = true },
                    .sample_count = .x1,
                });
                const scene_depth = try rg.createTransientTexture("pbr.scene_depth", .{
                    .width = sc.width,
                    .height = sc.height,
                    .format = depth_fmt,
                    .usage = .{ .depth_stencil_target = true },
                    .sample_count = msaa,
                });

                if (msaa != .x1) {
                    const hdr_msaa = try rg.createTransientTexture("pbr.hdr_msaa", .{
                        .width = sc.width,
                        .height = sc.height,
                        .format = hdr_fmt,
                        .usage = .{ .color_target = true },
                        .sample_count = msaa,
                    });
                    try pbr.addPasses(
                        &rg,
                        &dev,
                        sc.width,
                        sc.height,
                        .{ .transient = hdr_msaa },
                        .{ .transient = hdr_resolved },
                        .{ .transient = scene_depth },
                        hdr_fmt,
                        depth_fmt,
                        msaa,
                        clear_col,
                    );
                } else {
                    try pbr.addPasses(
                        &rg,
                        &dev,
                        sc.width,
                        sc.height,
                        .{ .transient = hdr_resolved },
                        null,
                        .{ .transient = scene_depth },
                        hdr_fmt,
                        depth_fmt,
                        .x1,
                        clear_col,
                    );
                }
                try pp.addPasses(&rg, sc.width, sc.height, hdr_resolved, dev.swapchainFormat());
            } else {
                const depth_fmt = dev.depthFormat();
                const scene_depth = try rg.createTransientTexture("pbr.scene_depth", .{
                    .width = sc.width,
                    .height = sc.height,
                    .format = depth_fmt,
                    .usage = .{ .depth_stencil_target = true },
                    .sample_count = .x1,
                });
                try pbr.addPasses(
                    &rg,
                    &dev,
                    sc.width,
                    sc.height,
                    .swapchain,
                    null,
                    .{ .transient = scene_depth },
                    dev.swapchainFormat(),
                    depth_fmt,
                    .x1,
                    clear_col,
                );
            }

            // 2D HUD pass on top of swapchain
            const HudPassCtx = struct {
                r2d: *gq.render2d.Render2D,
                text: *gq.render2d.MsdfTextRenderer,
                dd: *gq.debug_draw.DebugDraw,
                w: u32,
                h: u32,
            };
            const h_ctx = try frame_arena.allocator().create(HudPassCtx);
            h_ctx.* = .{ .r2d = &r2d, .text = &text, .dd = &debug_draw, .w = sc.width, .h = sc.height };
            const hud_ct = try frame_arena.allocator().dupe(gq.graph.GraphColorAttachment, &.{.{
                .target = .swapchain,
                .load_op = .load,
                .store_op = .store,
            }});
            _ = try rg.addGraphicsPass(.{
                .name = "pass.hud_2d",
                .color_targets = hud_ct,
                .ctx = h_ctx,
                .execute = struct {
                    fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                        const c: *HudPassCtx = @ptrCast(@alignCast(raw.?));
                        const fw: f32 = @floatFromInt(@max(c.w, 1));
                        const fh: f32 = @floatFromInt(@max(c.h, 1));
                        const screen_vp = gq.Mat4.orthographicRH_ZO(0.0, fw, fh, 0.0, -1.0, 1.0);
                        c.r2d.render(rp, c.w, c.h);
                        c.text.render(rp, screen_vp, c.w, c.h);
                        c.dd.render2D(rp, screen_vp, c.w, c.h);
                    }
                }.run,
            });

            last_aliasing = try rg.executeWithPool(&dev, &cmd, &pool, clock.frame_count, &profiler, io);
            finalized = true;
            try dev.submitTimed(&cmd, io);
        } else {
            finalized = true;
            try dev.submit(&cmd);
        }

        frame_arena.reset();

        stats_timer += dt;
        if (stats_timer >= 1.0) {
            stats_timer = 0.0;
            const fc = dev.frameCounters();
            const gp = dev.gpuTimingStats();
            const mem = tracker.snapshot();
            try gq.core.compat.printStdout(
                io,
                "[Frame {d}] gpu={d:.2}ms | passes={d} compute={d} draws={d} indirect={d} tris={d} | lights={d} | heap={d} B\n",
                .{
                    clock.frame_count,
                    @as(f64, @floatFromInt(gp.last_gpu_frame_ns)) / 1_000_000.0,
                    fc.render_passes,
                    fc.compute_dispatches,
                    fc.draw_calls,
                    fc.indirect_draw_calls,
                    fc.triangles,
                    pbr.last_stats.active_lights,
                    mem.live_bytes,
                },
            );
        }

        if (cli.max_frames) |limit| {
            if (clock.frame_count >= limit) break;
        }
    }

    dev.waitIdle();
    const fc = dev.frameCounters();
    const gp = dev.gpuTimingStats();
    try gq.core.compat.printStdout(
        io,
        "PBR Sandbox exited cleanly after {d} frames (gpu={d:.2}ms, passes={d}, compute={d}, draws={d}, indirect={d}, pool={d}v/{d}p aliased={d})\n",
        .{
            clock.frame_count,
            @as(f64, @floatFromInt(gp.last_gpu_frame_ns)) / 1_000_000.0,
            fc.render_passes,
            fc.compute_dispatches,
            fc.draw_calls,
            fc.indirect_draw_calls,
            last_aliasing.virtual_textures,
            last_aliasing.physical_textures_used,
            last_aliasing.aliased_count,
        },
    );
}

pub fn main(init: std.process.Init) !void {
    const cli = parseCli(init);
    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    const gpa = tracker.allocator();

    try runSandbox(gpa, init.io, cli, &tracker);

    const leak_snap = tracker.snapshot();
    if (leak_snap.live_bytes != 0) {
        std.debug.print("MEMORY LEAK DETECTED: {d} live bytes ({d} allocs)\n", .{
            leak_snap.live_bytes,
            leak_snap.live_allocations,
        });
        return error.MemoryLeak;
    }
    try gq.core.compat.printStdout(init.io, "TrackingAllocator check passed: 0 leaked bytes.\n", .{});
}
