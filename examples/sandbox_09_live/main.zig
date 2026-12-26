//! Live SDL3 GPU Milestone 0.9 Showcase (`sandbox_09_live`)
//!
//! Renders an interactive 3D scene featuring:
//!   - GPU compute particle fountain (`particle_emit.comp`, `particle_sim.comp`,
//!     `particle_render.vert/frag`) drawing via indirect instanced draw inside `RenderGraph`
//!   - 3D `NavMeshBuilder` floor generation, `DebugDraw` floor grid, and `CrowdManager`
//!     ORCA crowd agents rendered via `DebugDraw`
//!   - TPS spring-arm camera (`TpsSpringArmController`) orbiting smoothly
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

const UploadCtx = struct {
    dd: *gq.debug_draw.DebugDraw,
    dev: *gq.rhi.Device,
};

const ScenePassCtx = struct {
    dd: *gq.debug_draw.DebugDraw,
    view_proj: gq.Mat4,
    w: u32,
    h: u32,
};

pub fn main(init: std.process.Init) !void {
    const cli = parseCli(init);
    const io = init.io;
    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    {
        const gpa = tracker.allocator();
        var frame_arena = gq.core.FrameArena.init(gpa);
        defer frame_arena.deinit();

        var win = try gq.platform.Window.init(.{
            .title = "Gamique " ++ gq.core.engine_version.string ++ " — M0.9 Anim, Particles & Nav",
            .width = 1280,
            .height = 720,
            .resizable = true,
        });
        defer win.deinit();

        var dev = try gq.rhi.Device.init(gpa, &win, .{
            .debug_validation = cli.validate,
            .preferred_driver = cli.driver,
        });
        defer dev.deinit();

        const sw_fmt = dev.swapchainFormat();
        var dd = try gq.debug_draw.DebugDraw.init(gpa, &dev, shaders.debug_line_bundle);
        defer dd.deinit(&dev);
        try dd.configure3DTarget(&dev, sw_fmt, .d32_float, .x1);

        var depth_tex = try dev.createTexture(.{
            .width = 1280,
            .height = 720,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true },
            .label = "sandbox_09_live.depth",
        });
        defer if (depth_tex.isValid()) dev.destroyTexture(depth_tex);
        var depth_w: u32 = 1280;
        var depth_h: u32 = 720;

        var emitter = try gq.particles.GpuParticleEmitter.init(&dev, shaders.particles_bundle, .{
            .position = gq.Vec3.init(0.0, 0.2, 0.0),
            .shape = .cone,
            .cone_angle_rad = 0.45,
            .shape_extents = gq.Vec3.init(0.35, 0.1, 0.35),
            .speed_min = 3.0,
            .speed_max = 6.0,
            .life_min = 1.0,
            .life_max = 2.2,
            .base_size_scale = 0.35,
            .emit_rate = 400.0,
            .max_particles = 4096,
            .blend_mode = .additive,
            .forces = .{
                .gravity = gq.Vec3.init(0.0, -4.5, 0.0),
                .curl_strength = 2.0,
                .curl_frequency = 0.6,
                .vortex_strength = 1.2,
            },
        }, sw_fmt, .d32_float);
        defer emitter.deinit(&dev);

        // NavMesh floor + ORCA crowd
        const floor_verts = [_]gq.Vec3{
            gq.Vec3.init(-8, 0, -8), gq.Vec3.init(8, 0, -8), gq.Vec3.init(8, 0, 8), gq.Vec3.init(-8, 0, 8),
        };
        const floor_idx = [_]u32{ 0, 2, 1, 0, 3, 2 };
        var nm = try gq.nav.NavMeshBuilder.buildFromTriangles(gpa, &floor_verts, &floor_idx, .{ .cell_size = 2.0 });
        defer nm.deinit();

        var crowd = gq.nav.CrowdManager.init(gpa);
        defer crowd.deinit();
        const agent_count = 12;
        var goals: [agent_count]gq.Vec2 = undefined;
        var ids: [agent_count]gq.nav.AgentId = undefined;
        for (0..agent_count) |i| {
            const ang = (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(agent_count))) * std.math.pi * 2.0;
            const p = gq.Vec2.init(@cos(ang) * 5.0, @sin(ang) * 5.0);
            goals[i] = p.scale(-1.0);
            ids[i] = try crowd.addAgent(.{ .position = p, .radius = 0.4, .max_speed = 2.5 });
        }

        var tps: gq.scene.TpsSpringArmController = .{
            .pivot_offset = gq.Vec3.init(0.0, 1.0, 0.0),
            .target_arm_length = 12.0,
            .pitch_rad = -0.45,
        };
        var cam3d: gq.render3d.Camera3D = .{};
        var clock = gq.platform.FrameClock.init(io, 60);
        var input_state: gq.platform.InputState = .{};
        var frame_index: u64 = 0;
        defer dev.waitIdle();

        while (true) {
            frame_arena.reset();
            const ev = win.pollEvents(&input_state);
            if (ev.quit_requested or input_state.isKeyJustPressed(.escape)) break;

            const dt = @min(clock.tick(io), 0.05);

            // Step ORCA crowd (flip goals when arrived)
            for (0..agent_count) |i| {
                const a = crowd.findAgentMut(ids[i]).?;
                const to_g = goals[i].sub(a.position);
                if (to_g.length() < 0.8) goals[i] = goals[i].scale(-1.0);
                const d = @max(to_g.length(), 1e-4);
                a.preferred_velocity = to_g.scale(a.max_speed / d);
            }
            try crowd.step(dt);

            tps.addOrbitDelta(dt * 0.25, 0.0);
            tps.updateWithPhysics(dt, gq.Vec3.zero, null);
            tps.applyToCamera3D(&cam3d);

            const w: u32 = @max(win.pixel_width, 1);
            const h: u32 = @max(win.pixel_height, 1);
            if (w != depth_w or h != depth_h) {
                dev.waitIdle();
                if (depth_tex.isValid()) {
                    dev.destroyTexture(depth_tex);
                    depth_tex = .invalid;
                }
                depth_tex = try dev.createTexture(.{
                    .width = w,
                    .height = h,
                    .format = .d32_float,
                    .usage = .{ .depth_stencil_target = true },
                    .label = "sandbox_09_live.depth",
                });
                depth_w = w;
                depth_h = h;
            }
            const aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));
            const view_proj = cam3d.viewProj(aspect);

            dd.beginFrame();
            dd.grid3D(gq.Vec3.zero, 8, 1.0, gq.Color.rgba(0.25, 0.3, 0.38, 0.8));
            for (crowd.agents.items) |a| {
                if (!a.active) continue;
                const pos = gq.Vec3.init(a.position.x, 0.4, a.position.y);
                dd.sphere3D(pos, a.radius, 10, gq.Color.rgba(0.2, 0.85, 0.55, 1.0));
            }

            var cmd = try dev.beginCommandBuffer();
            var cmd_done = false;
            errdefer if (!cmd_done) dev.cancel(&cmd);
            if (try dev.acquireSwapchain(&cmd, &win)) |_| {
                var rg = gq.graph.RenderGraph.init(frame_arena.allocator());
                var up_ctx: UploadCtx = .{ .dd = &dd, .dev = &dev };
                var sc_ctx: ScenePassCtx = .{ .dd = &dd, .view_proj = view_proj, .w = w, .h = h };

                try rg.addUpload(.{
                    .name = "debug_draw.upload",
                    .ctx = &up_ctx,
                    .execute = struct {
                        fn run(cp: *gq.rhi.CopyPass, raw: ?*anyopaque) !void {
                            const c: *UploadCtx = @ptrCast(@alignCast(raw.?));
                            try c.dd.upload(c.dev, cp);
                        }
                    }.run,
                });

                _ = try rg.addGraphicsPass(.{
                    .name = "scene.debug",
                    .color_targets = &.{.{
                        .target = .swapchain,
                        .load_op = .clear,
                        .store_op = .store,
                        .clear_color = gq.Color.rgba(0.05, 0.07, 0.11, 1.0),
                    }},
                    .depth_target = .{
                        .target = .{ .external = depth_tex },
                        .load_op = .clear,
                        .store_op = .store,
                    },
                    .ctx = &sc_ctx,
                    .execute = struct {
                        fn run(rp: *gq.rhi.RenderPass, raw: ?*anyopaque) !void {
                            const c: *ScenePassCtx = @ptrCast(@alignCast(raw.?));
                            c.dd.render3D(rp, c.view_proj, c.w, c.h);
                        }
                    }.run,
                });

                try emitter.recordPasses(&rg, .swapchain, .{
                    .target = .{ .external = depth_tex },
                    .load_op = .load,
                    .store_op = .dont_care,
                }, .{
                    .dt_s = dt,
                    .view_proj = view_proj,
                    .view_mat = cam3d.viewMatrix(),
                    .cam_right = cam3d.right(),
                    .cam_up = cam3d.upDir(),
                    .screen_w = w,
                    .screen_h = h,
                    .burst_count = if (frame_index == 0) 256 else 0,
                });

                try rg.compile();
                try rg.execute(&dev, &cmd, null, io);
                cmd_done = true;
                try dev.submit(&cmd);
            } else {
                cmd_done = true;
                dev.cancel(&cmd);
            }

            frame_index += 1;
            if (cli.max_frames) |limit| {
                if (frame_index >= limit) break;
            }
        }
    }

    const snap = tracker.snapshot();
    if (snap.live_bytes != 0) {
        gq.core.log.app.err("sandbox_09_live leaked {d} bytes ({d} live allocations)", .{ snap.live_bytes, snap.live_allocations });
        return error.MemoryLeakDetected;
    }
}
