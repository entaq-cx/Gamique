//! `gamique_app` — Optional Layer-3 application runner with a user-owned main loop.
//!
//! Wires `TrackingAllocator`, `FrameArena`, `Profiler`, `Platform`, `RHI`,
//! `RenderGraph`, `Render2D`, `Render3D`, and `ECS` together while exposing
//! every underlying module directly for zero-friction optimization.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const graph_mod = @import("gamique_graph");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");

pub const AppConfig = struct {
    title: [:0]const u8 = "Gamique Application",
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
    present_mode: rhi.PresentMode = .vsync,
    gpu_validation: bool = false,
    preferred_driver: ?[:0]const u8 = null,
    fixed_hz: u32 = 60,
    clear_color: math.Color = math.Color.slate_dark,
    shaders_2d: ?render2d.ShaderBundle = null,
    shaders_3d: ?render3d.ShaderBundle = null,
};

pub const FrameContext = struct {
    dt: f32,
    fixed_dt: f32,
    elapsed_seconds: f64,
    frame_index: u64,
    viewport_width: u32,
    viewport_height: u32,
    arena: Allocator,
    clock: *platform.FrameClock,
    frame_start_ts: core.Timestamp,
    update_end_ts: core.Timestamp,

    pub inline fn consumeFixedStep(self: *FrameContext) bool {
        return self.clock.consumeFixedStep();
    }

    pub inline fn interpolationAlpha(self: *const FrameContext) f32 {
        return self.clock.interpolationAlpha();
    }
};

pub const App = struct {
    parent_gpa: Allocator,
    io: core.Io,
    tracker: *core.TrackingAllocator,
    frame_arena: *core.FrameArena,

    window: platform.Window,
    input: platform.InputState,
    clock: platform.FrameClock,
    device: rhi.Device,
    r2d: render2d.Render2D,
    r3d: render3d.Render3D,
    world: ecs.World,
    schedule: ecs.Schedule,
    profiler: core.Profiler,

    clear_color: math.Color,
    last_stats: core.FrameStats = .{},
    running: bool = true,

    pub fn init(parent_gpa: Allocator, io: core.Io, config: AppConfig) !App {
        const tracker = try parent_gpa.create(core.TrackingAllocator);
        errdefer parent_gpa.destroy(tracker);
        tracker.* = core.TrackingAllocator.init(parent_gpa);

        const gpa = tracker.allocator();

        const frame_arena = try parent_gpa.create(core.FrameArena);
        errdefer parent_gpa.destroy(frame_arena);
        frame_arena.* = core.FrameArena.initWithLimit(gpa, 16 * 1024 * 1024);
        errdefer frame_arena.deinit();

        var win = try platform.Window.init(.{
            .title = config.title,
            .width = config.width,
            .height = config.height,
            .resizable = config.resizable,
        });
        errdefer win.deinit();

        var dev = try rhi.Device.init(gpa, &win, .{
            .debug_validation = config.gpu_validation,
            .present_mode = config.present_mode,
            .preferred_driver = config.preferred_driver,
        });
        errdefer dev.deinit();

        var r2d = try render2d.Render2D.init(gpa, &dev, config.shaders_2d);
        errdefer r2d.deinit(&dev);

        var r3d = try render3d.Render3D.init(gpa, &dev, config.shaders_3d);
        errdefer r3d.deinit(&dev);

        return .{
            .parent_gpa = parent_gpa,
            .io = io,
            .tracker = tracker,
            .frame_arena = frame_arena,
            .window = win,
            .input = .{},
            .clock = platform.FrameClock.init(io, config.fixed_hz),
            .device = dev,
            .r2d = r2d,
            .r3d = r3d,
            .world = ecs.World.init(gpa),
            .schedule = .{},
            .profiler = core.Profiler.init(),
            .clear_color = config.clear_color,
        };
    }

    pub fn deinit(self: *App) void {
        self.device.waitIdle();
        self.schedule.deinit(self.tracker.allocator());
        self.world.deinit();
        self.r3d.deinit(&self.device);
        self.r2d.deinit(&self.device);
        self.device.deinit();
        self.window.deinit();
        self.frame_arena.deinit();

        const final_mem = self.tracker.snapshot();
        if (final_mem.live_bytes != 0) {
            core.log.app.warn("shutdown detected {d} leaked bytes ({d} live allocations)", .{
                final_mem.live_bytes,
                final_mem.live_allocations,
            });
        }

        self.parent_gpa.destroy(self.frame_arena);
        self.parent_gpa.destroy(self.tracker);
    }

    pub inline fn allocator(self: *App) Allocator {
        return self.tracker.allocator();
    }

    pub inline fn requestQuit(self: *App) void {
        self.running = false;
    }

    pub inline fn stats(self: *const App) core.FrameStats {
        return self.last_stats;
    }

    pub inline fn memoryStats(self: *const App) core.AllocStats {
        return self.tracker.snapshot();
    }

    /// Starts the next frame; returns `null` when the user or OS requests exit.
    pub fn beginFrame(self: *App) ?FrameContext {
        if (!self.running) return null;

        const frame_start = core.compat.now(self.io);
        self.profiler.beginFrame();

        const poll = self.window.pollEvents(&self.input);
        if (poll.quit_requested) {
            self.running = false;
            return null;
        }

        const dt = self.clock.tick(self.io);
        self.r2d.beginFrame();
        self.r3d.beginFrame();

        return .{
            .dt = dt,
            .fixed_dt = self.clock.fixedDtF32(),
            .elapsed_seconds = self.clock.elapsed_seconds,
            .frame_index = self.clock.frame_count,
            .viewport_width = self.window.pixel_width,
            .viewport_height = self.window.pixel_height,
            .arena = self.frame_arena.allocator(),
            .clock = &self.clock,
            .frame_start_ts = frame_start,
            .update_end_ts = frame_start,
        };
    }

    /// Compiles and executes the unified 3D + 2D RenderGraph, presents, updates telemetry, and resets FrameArena.
    pub fn endFrame(self: *App, frame: FrameContext) void {
        const render_start = core.compat.now(self.io);
        const cpu_update_ns = core.compat.elapsedNs(frame.frame_start_ts, render_start);

        self.renderFrame(frame) catch |err| {
            core.log.app.err("frame {d} render error: {t}", .{ frame.frame_index, err });
        };

        const frame_end = core.compat.now(self.io);
        const gpu_counters = self.device.frameCounters();
        const mem = self.tracker.snapshot();

        self.last_stats = .{
            .frame_index = frame.frame_index,
            .frame_time_ns = core.compat.elapsedNs(frame.frame_start_ts, frame_end),
            .cpu_update_ns = cpu_update_ns,
            .cpu_render_ns = core.compat.elapsedNs(render_start, frame_end),
            .draw_calls = gpu_counters.draw_calls,
            .instances = gpu_counters.instances,
            .triangles = gpu_counters.triangles,
            .upload_bytes = gpu_counters.upload_bytes,
            .frame_arena_bytes = self.frame_arena.queryCapacity(),
            .live_heap_bytes = mem.live_bytes,
            .peak_heap_bytes = mem.peak_bytes,
        };

        self.frame_arena.reset();
    }

    fn renderFrame(self: *App, frame: FrameContext) !void {
        self.device.resetFrameCounters();
        var cmd = try self.device.beginCommandBuffer();

        const sc_opt = try self.device.acquireSwapchain(&cmd, &self.window);
        const sc = sc_opt orelse {
            // Window minimized or occluded — submit empty command buffer safely.
            try self.device.submit(&cmd);
            return;
        };

        var graph = graph_mod.RenderGraph.init(frame.arena);

        const UploadCtx = struct { app: *App };
        var upload_ctx: UploadCtx = .{ .app = self };
        try graph.addUpload(.{
            .name = "upload.renderers",
            .ctx = &upload_ctx,
            .execute = struct {
                fn run(copy_pass: *rhi.CopyPass, raw_ctx: ?*anyopaque) !void {
                    const ctx: *UploadCtx = @ptrCast(@alignCast(raw_ctx.?));
                    try ctx.app.r3d.uploadPending(copy_pass);
                    try ctx.app.r2d.upload(&ctx.app.device, copy_pass);
                }
            }.run,
        });

        const PassCtx = struct { app: *App, w: u32, h: u32 };
        var pass_ctx: PassCtx = .{ .app = self, .w = sc.width, .h = sc.height };

        // Pass 1: 3D Geometry Pass (clears swapchain + depth buffer)
        const color_clear = [_]rhi.ColorAttachment{.{
            .target = .swapchain,
            .load_op = .clear,
            .store_op = .store,
            .clear_color = self.clear_color,
        }};
        const color_load = [_]rhi.ColorAttachment{.{
            .target = .swapchain,
            .load_op = .load,
            .store_op = .store,
        }};
        _ = try graph.addGraphicsPass(.{
            .name = "pass.render3d",
            .pass_desc = .{
                .color_attachments = &color_clear,
                .depth_attachment = .{
                    .use_default_depth = true,
                    .load_op = .clear,
                    .store_op = .dont_care,
                    .clear_depth = 1.0,
                },
                .label = "gamique.render3d",
            },
            .writes = &.{ graph_mod.builtin_resources.swapchain, graph_mod.builtin_resources.default_depth },
            .ctx = &pass_ctx,
            .execute = struct {
                fn run(rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
                    const ctx: *PassCtx = @ptrCast(@alignCast(raw_ctx.?));
                    ctx.app.r3d.render(rp, ctx.w, ctx.h);
                }
            }.run,
        });

        // Pass 2: 2D Unified Overlay / Sprite Pass (loads swapchain color, alpha-blends 2D on top)
        if (self.r2d.queuedCount() > 0) {
            _ = try graph.addGraphicsPass(.{
                .name = "pass.render2d",
                .pass_desc = .{
                    .color_attachments = &color_load,
                    .depth_attachment = null,
                    .label = "gamique.render2d",
                },
                .writes = &.{graph_mod.builtin_resources.swapchain},
                .ctx = &pass_ctx,
                .execute = struct {
                    fn run(rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
                        const ctx: *PassCtx = @ptrCast(@alignCast(raw_ctx.?));
                        ctx.app.r2d.render(rp, ctx.w, ctx.h);
                    }
                }.run,
            });
        }

        try graph.execute(&self.device, &cmd, &self.profiler, self.io);
        try self.device.submit(&cmd);
    }
};

test "App full headless frame lifecycle runs with zero memory leaks" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Headless Test",
        .width = 640,
        .height = 360,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
        },
        .shaders_3d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs3d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs3d" },
        },
    });
    defer app.deinit();

    const cube = try app.r3d.createCubeMesh(&app.device, 1.0);
    defer app.r3d.destroyMesh(&app.device, cube);

    for (0..3) |_| {
        const frame = app.beginFrame().?;
        app.r3d.drawMesh(cube, .{ .transform = .identity, .color = math.Color.cornflower_blue });
        app.r2d.drawQuad(.{ .pos = math.Vec2.init(10, 10), .size = math.Vec2.init(50, 20), .color = math.Color.amber });
        app.endFrame(frame);
    }

    const st = app.stats();
    try std.testing.expectEqual(@as(u64, 3), st.frame_index);
    try std.testing.expectEqual(@as(u32, 2), st.draw_calls);
    try std.testing.expectEqual(@as(u32, 14), st.triangles); // 12 cube + 2 quad
}
