//! Milestone 0.6 Live Showcase (Work-Stealing JobSystem + Parallel ECS + Shared AssetServer + PerfHud).
//!
//! Controls:
//!   F3     : Toggle live frame-time graph & allocator budget HUD
//!   F4     : Toggle compact / full HUD mode
//!   P      : Toggle parallel (`JobSystem`) vs serial ECS update
//!   J      : Submit burst of stealable jobs
//!   Escape : Quit
//!
//! CLI options:
//!   --frames=N    : Exit cleanly after N frames (for automated smoke testing)
//!   --driver=NAME : Preferred SDL_GPU driver (e.g. vulkan, direct3d12, metal)
//!   --validate    : Enable GPU backend debug validation layers

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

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

const ParticlePos = struct { v: gq.Vec2, phase: f32 };
const ParticleVel = struct { v: gq.Vec2, color: gq.Color };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);

    var app = try gq.App.init(init.gpa, io, .{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — JobSystem + Deep Profiling + PerfHud Showcase",
        .width = 1280,
        .height = 720,
        .present_mode = .vsync,
        .gpu_validation = cli.validate,
        .preferred_driver = cli.driver,
        .fixed_hz = 60,
        .clear_color = gq.Color.rgba(0.04, 0.06, 0.11, 1.0),
        .shaders_2d = shaders.sprite2d_bundle,
        .shaders_msdf = shaders.msdf_text_bundle,
        .shaders_debug = shaders.debug_line_bundle,
        .shaders_3d = shaders.mesh3d_basic_bundle,
        .shaders_postprocess = shaders.postprocess_bundle,
        .postprocess = .{ .tonemap = .agx, .bloom_enabled = true, .aa_mode = .msaa_4x },
        .job_worker_count = gq.core.JobSystem.recommendedWorkerCount(),
        .enable_perf_hud = true,
    });
    defer app.deinit();

    const assets_trk = try app.registerSubsystemAllocator("assets", 4 * 1024 * 1024);
    const gameplay_trk = try app.registerSubsystemAllocator("gameplay", 4 * 1024 * 1024);

    var asset_srv = try gq.assets.AssetServer.init(assets_trk.allocator(), io, .{
        .job_system = &app.jobs,
    });
    defer asset_srv.deinit();

    const banner_text: gq.assets.loader.TextAsset = .{
        .text = try assets_trk.allocator().dupe(u8, "Gamique " ++ gq.core.engine_version.string ++ " | F3: HUD | F4: Compact | P: Parallel ECS | J: Burst Jobs"),
    };
    const banner_h = try asset_srv.loadFromMemory(gq.assets.loader.TextAsset, "mem://banner", banner_text);
    defer asset_srv.release(banner_h.raw());

    var hud_font = try gq.render2d.MsdfFont.initBuiltinAscii(gameplay_trk.allocator(), &app.device);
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

    const entity_count: usize = 16_384;
    const entities = try gameplay_trk.allocator().alloc(gq.ecs.Entity, entity_count);
    defer gameplay_trk.allocator().free(entities);

    for (0..entity_count) |i| {
        const e = try app.world.spawn();
        entities[i] = e;
        const fi: f32 = @floatFromInt(i);
        const angle = fi * 0.6180339887 * std.math.tau;
        const rad = 120.0 + @as(f32, @floatFromInt(i % 240));
        const px = 780.0 + @cos(angle) * rad;
        const py = 360.0 + @sin(angle) * rad * 0.72;
        const vx = -@sin(angle) * 55.0;
        const vy = @cos(angle) * 55.0;
        const tint = gq.Color.rgba(
            0.25 + 0.70 * (@as(f32, @floatFromInt(i % 97)) / 97.0),
            0.40 + 0.55 * (@as(f32, @floatFromInt((i * 7) % 89)) / 89.0),
            0.95,
            0.85,
        );
        try app.world.set(e, ParticlePos{ .v = gq.Vec2.init(px, py), .phase = fi * 0.01 });
        try app.world.set(e, ParticleVel{ .v = gq.Vec2.init(vx, vy), .color = tint });
    }

    const cube_mesh = try app.r3d.createCubeMesh(&app.device, 1.3);
    const ground_mesh = try app.r3d.createPlaneMesh(&app.device, 16.0, 16.0);
    app.r3d.camera.position = gq.Vec3.init(0.0, 3.8, 7.5);
    app.r3d.camera.target = gq.Vec3.init(1.2, 0.4, 0.0);
    app.r3d.camera.fov_y_degrees = 50.0;

    var parallel_ecs = true;
    var burst_counter = gq.core.JobCounter.init(0);

    while (app.beginFrame()) |frame| {
        defer app.endFrame(frame);

        if (app.input.isKeyJustPressed(.escape)) app.requestQuit();
        if (app.input.isKeyJustPressed(.p)) parallel_ecs = !parallel_ecs;
        if (app.input.isKeyJustPressed(.j)) {
            var acc = std.atomic.Value(u32).init(0);
            const Burst = struct {
                jobs: *gq.core.JobSystem,
                counter: *gq.core.JobCounter,
                acc: *std.atomic.Value(u32),

                fn leaf(raw: ?*anyopaque) void {
                    const a: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw.?));
                    _ = a.fetchAdd(1, .monotonic);
                }

                fn root(raw: ?*anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(raw.?));
                    for (0..64) |_| {
                        self.jobs.submit(.{
                            .func = leaf,
                            .ctx = self.acc,
                            .counter = self.counter,
                        }) catch {};
                    }
                }
            };
            var bctx: Burst = .{ .jobs = &app.jobs, .counter = &burst_counter, .acc = &acc };
            var root_c = gq.core.JobCounter.init(0);
            try app.jobs.submit(.{ .func = Burst.root, .ctx = &bctx, .counter = &root_c });
            app.jobs.wait(&root_c);
            app.jobs.wait(&burst_counter);
        }

        // ECS simulation (parallel or serial)
        {
            const sim_zone = app.profiler.beginZoneSrc(io, "sim.ecs", @src());
            defer sim_zone.end(io);

            const SimCtx = struct { dt: f32, w: f32, h: f32 };
            const sctx: SimCtx = .{
                .dt = frame.dt,
                .w = @floatFromInt(frame.viewport_width),
                .h = @floatFromInt(frame.viewport_height),
            };
            if (parallel_ecs) {
                try app.world.parallelForEach2(ParticlePos, ParticleVel, &app.jobs, 512, sctx, struct {
                    fn step(c: SimCtx, _: gq.ecs.Entity, p: *ParticlePos, v: *ParticleVel) void {
                        const max_x = @max(c.w - 20.0, 430.0);
                        const max_y = @max(c.h - 40.0, 30.0);
                        p.v = p.v.add(v.v.scale(c.dt));
                        if (p.v.x < 430.0 or p.v.x > max_x) {
                            v.v.x = -v.v.x;
                            p.v.x = std.math.clamp(p.v.x, 430.0, max_x);
                        }
                        if (p.v.y < 30.0 or p.v.y > max_y) {
                            v.v.y = -v.v.y;
                            p.v.y = std.math.clamp(p.v.y, 30.0, max_y);
                        }
                    }
                }.step);
            } else {
                const max_x = @max(sctx.w - 20.0, 430.0);
                const max_y = @max(sctx.h - 40.0, 30.0);
                var view = app.world.view2(ParticlePos, ParticleVel);
                while (view.next()) |item| {
                    item.a.v = item.a.v.add(item.b.v.scale(sctx.dt));
                    if (item.a.v.x < 430.0 or item.a.v.x > max_x) {
                        item.b.v.x = -item.b.v.x;
                        item.a.v.x = std.math.clamp(item.a.v.x, 430.0, max_x);
                    }
                    if (item.a.v.y < 30.0 or item.a.v.y > max_y) {
                        item.b.v.y = -item.b.v.y;
                        item.a.v.y = std.math.clamp(item.a.v.y, 30.0, max_y);
                    }
                }
            }
        }

        try asset_srv.update(frame.dt);

        // Render submission
        {
            const sub_zone = app.profiler.beginZoneSrc(io, "render.submit", @src());
            defer sub_zone.end(io);

            const t: f32 = @floatCast(frame.elapsed_seconds);
            app.r3d.drawMesh(ground_mesh, .{
                .transform = gq.Transform3D.identity,
                .color = gq.Color.rgb(0.14, 0.17, 0.23),
            });
            app.r3d.drawMesh(cube_mesh, .{
                .transform = .{
                    .position = gq.Vec3.init(1.2, 1.0, 0.0),
                    .rotation = gq.Quat.fromAxisAngle(gq.Vec3.init(0.3, 1.0, 0.2).normalize(), t * 1.1),
                },
                .color = gq.Color.rgba(0.3, 1.4, 2.2, 1.0),
            });

            // Draw a 2,048-sprite slice from the 16k simulated ECS entities
            const pos_store = app.world.store(ParticlePos).?;
            const vel_store = app.world.store(ParticleVel).?;
            const ents = pos_store.entities();
            const poses = pos_store.valuesConst();
            const draw_n = @min(ents.len, 2048);
            for (0..draw_n) |i| {
                const vc = vel_store.getConst(ents[i]).?.color;
                app.r2d.drawQuad(.{
                    .pos = poses[i].v,
                    .size = gq.Vec2.init(4.0, 4.0),
                    .color = vc,
                    .lit = false,
                });
            }

            if (asset_srv.get(gq.assets.loader.TextAsset, banner_h)) |banner| {
                var footer_buf: [192]u8 = undefined;
                const mode_str: []const u8 = if (parallel_ecs) "PARALLEL" else "SERIAL";
                const footer = std.fmt.bufPrint(&footer_buf, "{s} | ECS ({d}): {s}", .{
                    banner.text,
                    entity_count,
                    mode_str,
                }) catch banner.text;
                app.text.drawText(&hud_font, footer, gq.Vec2.init(16.0, @floatFromInt(frame.viewport_height -| 26)), .{
                    .font_size = 14.0,
                    .color = gq.Color.rgba(0.90, 0.94, 1.0, 1.0),
                    .y_down = true,
                });
            }
        }

        if (cli.max_frames) |limit| {
            if (frame.frame_index >= limit) {
                app.requestQuit();
            }
        }
    }
}
