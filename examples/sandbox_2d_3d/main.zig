//! Gamique Unified 2D + 3D Sandbox Sample (SDL3 GPU: Vulkan / D3D12 / Metal).
//!
//! Demonstrates Gamique's progressive layered API:
//! - Layer 3 (`gq.App` + `gq.ecs.World`): effortless setup with user-owned main loop
//! - Layer 2 (`app.r3d` + `app.r2d`): lit 3D cubes/spheres/ground + 2D instanced HUD overlay
//! - Built-in zero-overhead telemetry (`app.stats()` & `TrackingAllocator` leak verification)
//!
//! Controls:
//!   WASD / Arrows : Move camera
//!   Space         : Toggle camera auto-orbit
//!   1 / 2 / 3     : Tonemapper (None / ACES / AgX)
//!   B             : Toggle HDR Bloom
//!   M             : Cycle AA mode (None -> MSAA 4x -> FXAA -> MSAA 4x + FXAA)
//!   G             : Toggle 2D & 3D Debug Draw overlay
//!   F5            : Trigger debug shader hot-reload
//!   Escape        : Quit
//!
//! CLI options:
//!   --frames=N           : Automatically exit after N frames (useful for automated GPU smoke tests)
//!   --driver=NAME        : Preferred SDL_GPU driver (e.g. direct3d12, vulkan, metal)
//!   --validate           : Enable GPU backend debug validation layers

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

const OrbitBody = struct {
    mesh: gq.render3d.MeshHandle,
    radius: f32,
    speed: f32,
    phase: f32,
    height: f32,
    scale: f32,
    color: gq.Color,
};

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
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
        }
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);
    const max_frames = cli.max_frames;

    var app = try gq.App.init(init.gpa, io, .{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — HDR + Post-Process + MSDF + 2D/3D Sandbox (SDL3 GPU)",
        .width = 1280,
        .height = 720,
        .present_mode = .vsync,
        .gpu_validation = cli.validate,
        .preferred_driver = cli.driver,
        .fixed_hz = 60,
        .clear_color = gq.Color.rgba(0.04, 0.06, 0.10, 1.0),
        .shaders_2d = shaders.sprite2d_bundle,
        .shaders_msdf = shaders.msdf_text_bundle,
        .shaders_debug = shaders.debug_line_bundle,
        .shaders_3d = shaders.mesh3d_basic_bundle,
        .shaders_postprocess = shaders.postprocess_bundle,
        .postprocess = .{
            .tonemap = .agx,
            .bloom_enabled = true,
            .aa_mode = .msaa_4x,
        },
        .enable_shader_hot_reload = true,
    });
    defer app.deinit();

    var hud_font = try gq.render2d.MsdfFont.initBuiltinAscii(app.allocator(), &app.device);
    defer hud_font.deinit(&app.device);
    app.copy_hook = .{
        .ctx = &hud_font,
        .run = struct {
            fn upload(cp: *gq.rhi.CopyPass, ctx: ?*anyopaque) !void {
                const f: *gq.render2d.MsdfFont = @ptrCast(@alignCast(ctx.?));
                try f.uploadIfDirty(cp);
            }
        }.upload,
    };

    try gq.core.compat.printStdout(io, "Gamique {s} started on GPU driver: {s} (swapchain={t}, depth={t}, ds={t})\n", .{
        gq.core.engine_version.string,
        app.device.driverName(),
        app.device.swapchainFormat(),
        app.device.depthFormat(),
        app.device.depthStencilFormat(),
    });

    // Procedural 3D meshes (uploaded automatically in the first frame's CopyPass)
    const cube_mesh = try app.r3d.createCubeMesh(&app.device, 1.4);
    const sphere_mesh = try app.r3d.createSphereMesh(&app.device, 0.45, 16, 24);
    const ground_mesh = try app.r3d.createPlaneMesh(&app.device, 18.0, 18.0);

    // Populate optional ECS World with orbiting 3D bodies (including bright HDR accents for Bloom)
    const palette = [_]gq.Color{
        gq.Color.cornflower_blue,
        gq.Color.rgba(0.35, 1.85, 0.95, 1.0),
        gq.Color.rgba(2.20, 1.35, 0.30, 1.0),
        gq.Color.red,
        gq.Color.rgba(1.45, 0.65, 2.10, 1.0),
        gq.Color.rgb(0.18, 0.84, 0.88),
    };
    for (0..12) |i| {
        const e = try app.world.spawn();
        const fi: f32 = @floatFromInt(i);
        try app.world.set(e, OrbitBody{
            .mesh = if (i % 2 == 0) sphere_mesh else cube_mesh,
            .radius = 2.6 + @as(f32, @floatFromInt(i % 3)) * 1.15,
            .speed = 0.55 + @as(f32, @floatFromInt(i % 4)) * 0.22,
            .phase = fi * (std.math.tau / 12.0),
            .height = 0.75 + @sin(fi * 1.3) * 0.65,
            .scale = if (i % 2 == 0) 0.9 else 0.45,
            .color = palette[i % palette.len],
        });
    }

    var auto_orbit = true;
    var show_debug = true;
    var cam_angle: f32 = 0.5;
    var cam_dist: f32 = 7.5;
    const cam_height: f32 = 3.2;
    var stats_timer: f32 = 0.0;
    var hud_buf: [192]u8 = undefined;

    while (app.beginFrame()) |frame| {
        defer app.endFrame(frame);

        if (app.input.isKeyJustPressed(.escape)) app.requestQuit();
        if (app.input.isKeyJustPressed(.space)) auto_orbit = !auto_orbit;
        if (app.input.isKeyJustPressed(.g)) show_debug = !show_debug;
        if (app.input.isKeyJustPressed(.num_1)) app.postprocess.config.tonemap = .none;
        if (app.input.isKeyJustPressed(.num_2)) app.postprocess.config.tonemap = .aces;
        if (app.input.isKeyJustPressed(.num_3)) app.postprocess.config.tonemap = .agx;
        if (app.input.isKeyJustPressed(.b)) app.postprocess.config.bloom_enabled = !app.postprocess.config.bloom_enabled;
        if (app.input.isKeyJustPressed(.m)) {
            app.postprocess.config.aa_mode = switch (app.postprocess.config.aa_mode) {
                .none => .msaa_4x,
                .msaa_2x, .msaa_4x => .fxaa,
                .fxaa => .msaa_4x_fxaa,
                .msaa_4x_fxaa => .none,
            };
        }
        if (app.input.isKeyJustPressed(.f5)) app.reloadShadersNow();

        const move_speed: f32 = 2.2 * frame.dt;
        if (app.input.isKeyDown(.a) or app.input.isKeyDown(.left)) cam_angle -= move_speed;
        if (app.input.isKeyDown(.d) or app.input.isKeyDown(.right)) cam_angle += move_speed;
        if (app.input.isKeyDown(.w) or app.input.isKeyDown(.up)) cam_dist = @max(2.5, cam_dist - 4.0 * frame.dt);
        if (app.input.isKeyDown(.s) or app.input.isKeyDown(.down)) cam_dist = @min(18.0, cam_dist + 4.0 * frame.dt);

        if (auto_orbit) cam_angle += 0.35 * frame.dt;

        app.r3d.camera.position = gq.Vec3.init(
            @cos(cam_angle) * cam_dist,
            cam_height,
            @sin(cam_angle) * cam_dist,
        );
        app.r3d.camera.target = gq.Vec3.init(0.0, 0.75, 0.0);

        const t: f32 = @floatCast(frame.elapsed_seconds);

        // 3D Ground Plane + Hero Rotating Cube
        app.r3d.drawMesh(ground_mesh, .{
            .transform = gq.Transform3D.fromPosition(gq.Vec3.init(0.0, -0.8, 0.0)),
            .color = gq.Color.rgb(0.16, 0.20, 0.27),
        });
        app.r3d.drawMesh(cube_mesh, .{
            .transform = .{
                .position = gq.Vec3.init(0.0, 0.85 + @sin(t * 1.8) * 0.2, 0.0),
                .rotation = gq.Quat.fromEulerXYZ(t * 0.55, t * 0.9, t * 0.25),
                .scale = gq.Vec3.one,
            },
            .color = gq.Color.cornflower_blue,
        });

        // ECS-driven orbiting 3D meshes (direct dense slice iteration!)
        if (app.world.store(OrbitBody)) |bodies| {
            for (bodies.valuesConst()) |b| {
                const a = b.phase + t * b.speed;
                const pos = gq.Vec3.init(
                    @cos(a) * b.radius,
                    b.height + @sin(t * 2.0 + b.phase) * 0.25,
                    @sin(a) * b.radius,
                );
                app.r3d.drawMesh(b.mesh, .{
                    .transform = .{
                        .position = pos,
                        .rotation = gq.Quat.fromEulerXYZ(a * 0.7, a * 1.3, 0.0),
                        .scale = gq.Vec3.splat(b.scale),
                    },
                    .color = b.color,
                });
                if (show_debug) {
                    app.debug_draw.box3D(
                        gq.math.Aabb.fromCenterExtents(pos, gq.Vec3.splat(b.scale * 0.65)),
                        gq.Color.rgba(0.35, 0.85, 1.0, 0.55),
                    );
                }
            }
        }

        if (show_debug) {
            app.debug_draw.grid3D(gq.Vec3.init(0, -0.79, 0), 8, 1.0, gq.Color.rgba(0.3, 0.4, 0.55, 0.35));
            app.debug_draw.axes3D(gq.Vec3.init(0, -0.78, 0), 1.8);
            const probe_cam: gq.render3d.Camera3D = .{
                .position = gq.Vec3.init(-4.5, 2.2, 4.5),
                .target = gq.Vec3.init(0, 0.75, 0),
                .near = 0.5,
                .far = 7.5,
            };
            app.debug_draw.frustum3D(probe_cam.viewProj(16.0 / 9.0), gq.Color.amber);
        }

        // Unified 2D GPU-instanced HUD overlay + MSDF crisp telemetry text
        app.r2d.drawQuad(.{
            .pos = gq.Vec2.init(20, 20),
            .size = gq.Vec2.init(360, 96),
            .color = gq.Color.rgba(0.08, 0.11, 0.16, 0.82),
            .layer = 0,
        });
        // Animated frame-activity bars inside the 2D HUD card
        for (0..16) |bar| {
            const fb: f32 = @floatFromInt(bar);
            const bar_h = 8.0 + 22.0 * (0.5 + 0.5 * @sin(t * 4.0 + fb * 0.45));
            app.r2d.drawQuad(.{
                .pos = gq.Vec2.init(32.0 + fb * 13.5, 104.0 - bar_h),
                .size = gq.Vec2.init(9.5, bar_h),
                .color = gq.Color.rgba(0.22 + fb * 0.04, 0.85 - fb * 0.02, 0.65, 0.92),
                .layer = 1,
            });
        }

        const st_now = app.stats();
        const hud_line = std.fmt.bufPrint(
            &hud_buf,
            "Gamique {s} | {d:.0} FPS | {d} draws | [G] Debug: {s}",
            .{
                gq.core.engine_version.string,
                st_now.fps(),
                st_now.draw_calls,
                if (show_debug) "ON" else "OFF",
            },
        ) catch "Gamique " ++ gq.core.engine_version.string;
        app.text.drawText(&hud_font, hud_line, gq.Vec2.init(32, 30), .{
            .font_size = 16.0,
            .color = gq.Color.white,
            .shadow_offset = gq.Vec2.init(1.5, 1.5),
            .shadow_color = gq.Color.rgba(0.0, 0.0, 0.0, 0.75),
        });
        if (show_debug) {
            app.debug_draw.rect2D(gq.math.Rect.init(20, 20, 360, 96), gq.Color.rgba(0.4, 0.85, 1.0, 0.6));
        }

        stats_timer += frame.dt;
        if (stats_timer >= 1.0) {
            stats_timer = 0.0;
            const st = app.stats();
            try gq.core.compat.printStdout(
                io,
                "[Frame {d}] cpu={d:.2} ms gpu={d:.2} ms ({d:.1} FPS) | passes={d} draws={d} tris={d} pool={d}v/{d}p (aliased={d}) | heap={d} B\n",
                .{
                    st.frame_index,
                    st.frameTimeMs(),
                    st.gpuFrameTimeMs(),
                    st.fps(),
                    st.render_passes,
                    st.draw_calls,
                    st.triangles,
                    st.transient_virtual_textures,
                    st.transient_physical_textures,
                    st.transient_aliased_textures,
                    st.live_heap_bytes,
                },
            );
        }

        if (max_frames) |limit| {
            if (frame.frame_index >= limit) app.requestQuit();
        }
    }

    const final = app.stats();
    try gq.core.compat.printStdout(
        io,
        "Sandbox exited cleanly after {d} frames (last frame: gpu={d:.2} ms, passes={d}, draws={d}, tris={d}, pool={d}v/{d}p aliased={d}, peak heap={d} B)\n",
        .{
            final.frame_index,
            final.gpuFrameTimeMs(),
            final.render_passes,
            final.draw_calls,
            final.triangles,
            final.transient_virtual_textures,
            final.transient_physical_textures,
            final.transient_aliased_textures,
            final.peak_heap_bytes,
        },
    );
}
