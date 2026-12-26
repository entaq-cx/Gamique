//! `gamique_app` — Optional Layer-3 application runner with a user-owned main loop.
//!
//! Wires `TrackingAllocator`, `FrameArena`, `Profiler`, `Platform`, `RHI`,
//! `RenderGraph` (with transient pooling), `PostProcessStack`, `Render2D`,
//! `Render3D`, `ShaderHotReloader`, and `ECS` together while exposing every
//! underlying module directly for zero-friction optimization.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const graph_mod = @import("gamique_graph");
const postprocess_mod = @import("gamique_postprocess");
const debug_draw_mod = @import("gamique_debug_draw");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");

pub const perf_hud = @import("perf_hud.zig");
pub const PerfHud = perf_hud.PerfHud;
pub const PerfHudConfig = perf_hud.PerfHudConfig;

pub const CopyHook = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (copy_pass: *rhi.CopyPass, ctx: ?*anyopaque) anyerror!void,
};

pub const ShaderReloadHook = struct {
    ctx: ?*anyopaque = null,
    on_reload: *const fn (app: *App, reloaded: *rhi.ReloadedShader, ctx: ?*anyopaque) anyerror!void,

    pub fn eql(a: ShaderReloadHook, b: ShaderReloadHook) bool {
        return a.ctx == b.ctx and a.on_reload == b.on_reload;
    }
};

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
    shaders_msdf: ?render2d.MsdfShaderBundle = null,
    shaders_debug: ?debug_draw_mod.ShaderBundle = null,
    shaders_3d: ?render3d.ShaderBundle = null,
    shaders_postprocess: ?postprocess_mod.ShaderBundle = null,
    postprocess: postprocess_mod.PostProcessConfig = .{},
    enable_shader_hot_reload: bool = false,
    shader_compiled_dir: []const u8 = "shaders/compiled",
    shader_src_dir: ?[]const u8 = null,
    shadercross_exe: ?[]const u8 = null,
    /// Worker count for `App.jobs` (`null` -> `recommendedWorkerCount()` on GPU backends, `0` on `NullDevice`).
    job_worker_count: ?u32 = null,
    enable_perf_hud: bool = false,
    perf_hud: PerfHudConfig = .{},
    perf_hud_toggle_key: ?platform.Key = .f3,
    perf_hud_compact_key: ?platform.Key = .f4,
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

    pub inline fn consumeFixedStep(self: *FrameContext) bool {
        return self.clock.consumeFixedStep();
    }

    pub inline fn interpolationAlpha(self: *const FrameContext) f32 {
        return self.clock.interpolationAlpha();
    }
};

const HotReloadStage = enum(usize) {
    sprite2d_vert = 0,
    sprite2d_frag = 1,
    msdf_text_vert = 2,
    msdf_text_frag = 3,
    debug_line_vert = 4,
    debug_line_frag = 5,
    mesh3d_basic_vert = 6,
    mesh3d_basic_frag = 7,
    fullscreen_vert = 8,
    bloom_prefilter_frag = 9,
    kawase_down_frag = 10,
    kawase_up_frag = 11,
    tonemap_frag = 12,
    fxaa_frag = 13,
    frustum_cull_comp = 14,
    cluster_cull_comp = 15,
    pbr_shadow_vert = 16,
    pbr_shadow_frag = 17,
    pbr_shadow_mask_vert = 18,
    pbr_shadow_mask_frag = 19,
    pbr_mesh_vert = 20,
    pbr_mesh_frag = 21,
    skybox_vert = 22,
    skybox_frag = 23,
    particle_emit_comp = 24,
    particle_sim_comp = 25,
    particle_render_vert = 26,
    particle_render_frag = 27,
    ibl_irradiance_comp = 28,
    ibl_prefilter_comp = 29,
    ibl_brdf_lut_comp = 30,
    ui_rect_vert = 31,
    ui_rect_frag = 32,
    ui_curve_vert = 33,
    ui_curve_frag = 34,
    editor_pick_vert = 35,
    editor_pick_frag = 36,
    editor_mask_frag = 37,
    editor_outline_frag = 38,

    fn fromName(name: []const u8) ?HotReloadStage {
        if (std.mem.eql(u8, name, "sprite2d.vert")) return .sprite2d_vert;
        if (std.mem.eql(u8, name, "sprite2d.frag")) return .sprite2d_frag;
        if (std.mem.eql(u8, name, "msdf_text.vert")) return .msdf_text_vert;
        if (std.mem.eql(u8, name, "msdf_text.frag")) return .msdf_text_frag;
        if (std.mem.eql(u8, name, "debug_line.vert")) return .debug_line_vert;
        if (std.mem.eql(u8, name, "debug_line.frag")) return .debug_line_frag;
        if (std.mem.eql(u8, name, "mesh3d_basic.vert")) return .mesh3d_basic_vert;
        if (std.mem.eql(u8, name, "mesh3d_basic.frag")) return .mesh3d_basic_frag;
        if (std.mem.eql(u8, name, "fullscreen.vert")) return .fullscreen_vert;
        if (std.mem.eql(u8, name, "bloom_prefilter.frag")) return .bloom_prefilter_frag;
        if (std.mem.eql(u8, name, "kawase_down.frag")) return .kawase_down_frag;
        if (std.mem.eql(u8, name, "kawase_up.frag")) return .kawase_up_frag;
        if (std.mem.eql(u8, name, "tonemap.frag")) return .tonemap_frag;
        if (std.mem.eql(u8, name, "fxaa.frag")) return .fxaa_frag;
        if (std.mem.eql(u8, name, "frustum_cull.comp")) return .frustum_cull_comp;
        if (std.mem.eql(u8, name, "cluster_cull.comp")) return .cluster_cull_comp;
        if (std.mem.eql(u8, name, "pbr_shadow.vert")) return .pbr_shadow_vert;
        if (std.mem.eql(u8, name, "pbr_shadow.frag")) return .pbr_shadow_frag;
        if (std.mem.eql(u8, name, "pbr_shadow_mask.vert")) return .pbr_shadow_mask_vert;
        if (std.mem.eql(u8, name, "pbr_shadow_mask.frag")) return .pbr_shadow_mask_frag;
        if (std.mem.eql(u8, name, "pbr_mesh.vert")) return .pbr_mesh_vert;
        if (std.mem.eql(u8, name, "pbr_mesh.frag")) return .pbr_mesh_frag;
        if (std.mem.eql(u8, name, "skybox.vert")) return .skybox_vert;
        if (std.mem.eql(u8, name, "skybox.frag")) return .skybox_frag;
        if (std.mem.eql(u8, name, "particle_emit.comp")) return .particle_emit_comp;
        if (std.mem.eql(u8, name, "particle_sim.comp")) return .particle_sim_comp;
        if (std.mem.eql(u8, name, "particle_render.vert")) return .particle_render_vert;
        if (std.mem.eql(u8, name, "particle_render.frag")) return .particle_render_frag;
        if (std.mem.eql(u8, name, "ibl_irradiance.comp")) return .ibl_irradiance_comp;
        if (std.mem.eql(u8, name, "ibl_prefilter.comp")) return .ibl_prefilter_comp;
        if (std.mem.eql(u8, name, "ibl_brdf_lut.comp")) return .ibl_brdf_lut_comp;
        if (std.mem.eql(u8, name, "ui_rect.vert")) return .ui_rect_vert;
        if (std.mem.eql(u8, name, "ui_rect.frag")) return .ui_rect_frag;
        if (std.mem.eql(u8, name, "ui_curve.vert")) return .ui_curve_vert;
        if (std.mem.eql(u8, name, "ui_curve.frag")) return .ui_curve_frag;
        if (std.mem.eql(u8, name, "editor_pick.vert")) return .editor_pick_vert;
        if (std.mem.eql(u8, name, "editor_pick.frag")) return .editor_pick_frag;
        if (std.mem.eql(u8, name, "editor_mask.frag")) return .editor_mask_frag;
        if (std.mem.eql(u8, name, "editor_outline.frag")) return .editor_outline_frag;
        return null;
    }
};

const hot_reload_stage_count = @typeInfo(HotReloadStage).@"enum".field_names.len;

const OwnedStageBytecode = struct {
    spirv: ?[]u8 = null,
    dxil: ?[]u8 = null,
    msl: ?[]u8 = null,
    wgsl: ?[]u8 = null,

    fn takeFrom(reloaded: *rhi.ReloadedShader) OwnedStageBytecode {
        const owned: OwnedStageBytecode = .{
            .spirv = reloaded.owned_spirv,
            .dxil = reloaded.owned_dxil,
            .msl = reloaded.owned_msl,
            .wgsl = reloaded.owned_wgsl,
        };
        reloaded.owned_spirv = null;
        reloaded.owned_dxil = null;
        reloaded.owned_msl = null;
        reloaded.owned_wgsl = null;
        return owned;
    }

    fn deinit(self: *OwnedStageBytecode, gpa: Allocator) void {
        if (self.spirv) |b| gpa.free(b);
        if (self.dxil) |b| gpa.free(b);
        if (self.msl) |b| gpa.free(b);
        if (self.wgsl) |b| gpa.free(b);
        self.* = .{};
    }
};

pub const App = struct {
    parent_gpa: Allocator,
    io: core.Io,
    tracker: *core.TrackingAllocator,
    alloc_registry: *core.AllocatorRegistry,
    ecs_allocator: Allocator,
    hud_allocator: Allocator,
    frame_arena: *core.FrameArena,
    hot_reload_arena: std.heap.ArenaAllocator,
    hot_reload_bytecodes: [hot_reload_stage_count]OwnedStageBytecode = @splat(.{}),

    window: platform.Window,
    input: platform.InputState,
    clock: platform.FrameClock,
    device: rhi.Device,
    transient_pool: graph_mod.TransientTexturePool,
    postprocess: postprocess_mod.PostProcessStack,
    r2d: render2d.Render2D,
    text: render2d.MsdfTextRenderer,
    debug_draw: debug_draw_mod.DebugDraw,
    r3d: render3d.Render3D,
    shader_reloader: rhi.ShaderHotReloader,
    world: ecs.World,
    schedule: ecs.Schedule,
    jobs: core.JobSystem,
    profiler: core.Profiler,
    frame_history: core.FrameHistory = .{},
    hud: ?PerfHud = null,
    perf_hud_config: PerfHudConfig = .{},
    perf_hud_toggle_key: ?platform.Key = .f3,
    perf_hud_compact_key: ?platform.Key = .f4,

    clear_color: math.Color,
    bundle_2d: ?render2d.ShaderBundle,
    bundle_msdf: ?render2d.MsdfShaderBundle,
    bundle_debug: ?debug_draw_mod.ShaderBundle,
    bundle_3d: ?render3d.ShaderBundle,
    bundle_pp: ?postprocess_mod.ShaderBundle,
    pbr_target: ?*render3d.PbrRenderer = null,
    bundle_pbr: ?render3d.PbrShaderBundle = null,
    shader_reload_hooks: std.ArrayList(ShaderReloadHook) = .empty,
    multi_poll_wins: std.ArrayList(*platform.Window) = .empty,
    multi_poll_inps: std.ArrayList(*platform.InputState) = .empty,
    multi_poll_res: std.ArrayList(platform.PollResult) = .empty,
    copy_hook: ?CopyHook = null,
    enable_shader_hot_reload: bool,
    last_aliasing: graph_mod.AliasingStats = .{},
    last_swapchain_wait_ns: u64 = 0,
    last_stats: core.FrameStats = .{},
    running: bool = true,

    pub fn init(parent_gpa: Allocator, io: core.Io, config: AppConfig) !App {
        const tracker = try parent_gpa.create(core.TrackingAllocator);
        errdefer parent_gpa.destroy(tracker);
        tracker.* = core.TrackingAllocator.init(parent_gpa);

        const gpa = tracker.allocator();

        const alloc_registry = try parent_gpa.create(core.AllocatorRegistry);
        errdefer parent_gpa.destroy(alloc_registry);
        alloc_registry.* = core.AllocatorRegistry.init();

        const rhi_trk = try alloc_registry.register("rhi", gpa, 32 * 1024 * 1024);
        const graph_trk = try alloc_registry.register("graph", gpa, 8 * 1024 * 1024);
        const pp_trk = try alloc_registry.register("postprocess", gpa, 4 * 1024 * 1024);
        const r2d_trk = try alloc_registry.register("render2d", gpa, 16 * 1024 * 1024);
        const r3d_trk = try alloc_registry.register("render3d", gpa, 32 * 1024 * 1024);
        const dbg_trk = try alloc_registry.register("debug_draw", gpa, 2 * 1024 * 1024);
        const ecs_trk = try alloc_registry.register("ecs", gpa, 16 * 1024 * 1024);
        const jobs_trk = try alloc_registry.register("jobs", gpa, 4 * 1024 * 1024);
        const arena_trk = try alloc_registry.register("frame_arena", gpa, 16 * 1024 * 1024);
        const hud_trk = try alloc_registry.register("hud", gpa, 4 * 1024 * 1024);

        const frame_arena = try parent_gpa.create(core.FrameArena);
        errdefer parent_gpa.destroy(frame_arena);
        frame_arena.* = core.FrameArena.initWithLimit(arena_trk.allocator(), 16 * 1024 * 1024);
        errdefer frame_arena.deinit();

        var win = try platform.Window.init(.{
            .title = config.title,
            .width = config.width,
            .height = config.height,
            .resizable = config.resizable,
        });
        errdefer win.deinit();

        var dev = try rhi.Device.init(rhi_trk.allocator(), &win, .{
            .debug_validation = config.gpu_validation,
            .present_mode = config.present_mode,
            .preferred_driver = config.preferred_driver,
        });
        errdefer dev.deinit();

        var transient_pool = graph_mod.TransientTexturePool.init(graph_trk.allocator());
        errdefer transient_pool.deinit(&dev);

        var pp_stack = try postprocess_mod.PostProcessStack.init(pp_trk.allocator(), &dev, config.postprocess, config.shaders_postprocess);
        errdefer pp_stack.deinit(&dev);

        var r2d = try render2d.Render2D.init(r2d_trk.allocator(), &dev, config.shaders_2d);
        errdefer r2d.deinit(&dev);

        var text = try render2d.MsdfTextRenderer.init(r2d_trk.allocator(), &dev, config.shaders_msdf);
        errdefer text.deinit(&dev);

        var debug_draw = try debug_draw_mod.DebugDraw.init(dbg_trk.allocator(), &dev, config.shaders_debug);
        errdefer debug_draw.deinit(&dev);

        var r3d = try render3d.Render3D.init(r3d_trk.allocator(), &dev, config.shaders_3d);
        errdefer r3d.deinit(&dev);

        var reloader = rhi.ShaderHotReloader.init(gpa, config.shadercross_exe);
        reloader.target_formats = dev.supportedShaderFormats();
        errdefer reloader.deinit();

        var hot_reload_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer hot_reload_arena.deinit();

        const effective_job_workers: u32 = config.job_worker_count orelse
            if (rhi.Device == rhi.backend_null.NullDevice) 0 else core.JobSystem.recommendedWorkerCount();
        var jobs = try core.JobSystem.init(jobs_trk.allocator(), io, .{
            .worker_count = effective_job_workers,
        });
        errdefer jobs.deinit();

        var hud_opt: ?PerfHud = null;
        if (config.enable_perf_hud) {
            hud_opt = try PerfHud.init(
                hud_trk.allocator(),
                &dev,
                config.shaders_2d,
                config.shaders_msdf,
                config.perf_hud,
            );
        }
        errdefer if (hud_opt) |*h| h.deinit(&dev);

        if (config.enable_shader_hot_reload) {
            try registerDefaultWatchedShaders(
                &reloader,
                hot_reload_arena.allocator(),
                io,
                config.shader_compiled_dir,
                config.shader_src_dir,
            );
        }

        return .{
            .parent_gpa = parent_gpa,
            .io = io,
            .tracker = tracker,
            .alloc_registry = alloc_registry,
            .ecs_allocator = ecs_trk.allocator(),
            .hud_allocator = hud_trk.allocator(),
            .frame_arena = frame_arena,
            .hot_reload_arena = hot_reload_arena,
            .window = win,
            .input = .{},
            .clock = platform.FrameClock.init(io, config.fixed_hz),
            .device = dev,
            .transient_pool = transient_pool,
            .postprocess = pp_stack,
            .r2d = r2d,
            .text = text,
            .debug_draw = debug_draw,
            .r3d = r3d,
            .shader_reloader = reloader,
            .world = ecs.World.init(ecs_trk.allocator()),
            .schedule = .{},
            .jobs = jobs,
            .profiler = core.Profiler.init(),
            .hud = hud_opt,
            .perf_hud_config = config.perf_hud,
            .perf_hud_toggle_key = config.perf_hud_toggle_key,
            .perf_hud_compact_key = config.perf_hud_compact_key,
            .clear_color = config.clear_color,
            .bundle_2d = config.shaders_2d,
            .bundle_msdf = config.shaders_msdf,
            .bundle_debug = config.shaders_debug,
            .bundle_3d = config.shaders_3d,
            .bundle_pp = config.shaders_postprocess,
            .enable_shader_hot_reload = config.enable_shader_hot_reload,
        };
    }

    pub fn deinit(self: *App) void {
        self.device.waitIdle();
        if (self.hud) |*h| {
            h.deinit(&self.device);
        }
        self.jobs.deinit();
        self.schedule.deinit(self.ecs_allocator);
        self.world.deinit();
        self.shader_reload_hooks.deinit(self.tracker.allocator());
        self.multi_poll_wins.deinit(self.parent_gpa);
        self.multi_poll_inps.deinit(self.parent_gpa);
        self.multi_poll_res.deinit(self.parent_gpa);
        self.shader_reloader.deinit();
        self.hot_reload_arena.deinit();
        self.r3d.deinit(&self.device);
        self.debug_draw.deinit(&self.device);
        self.text.deinit(&self.device);
        self.r2d.deinit(&self.device);
        self.postprocess.deinit(&self.device);
        for (&self.hot_reload_bytecodes) |*bytecode| {
            bytecode.deinit(self.tracker.allocator());
        }
        self.transient_pool.deinit(&self.device);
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
        self.parent_gpa.destroy(self.alloc_registry);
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

    pub fn bindPbrHotReload(self: *App, pbr: *render3d.PbrRenderer, initial_bundle: render3d.PbrShaderBundle) void {
        self.pbr_target = pbr;
        self.bundle_pbr = initial_bundle;
    }

    pub fn addShaderReloadHook(self: *App, hook: ShaderReloadHook) !void {
        for (self.shader_reload_hooks.items) |h| {
            if (h.eql(hook)) return;
        }
        try self.shader_reload_hooks.append(self.tracker.allocator(), hook);
    }

    pub fn removeShaderReloadHook(self: *App, hook: ShaderReloadHook) void {
        for (self.shader_reload_hooks.items, 0..) |h, i| {
            if (h.eql(hook)) {
                _ = self.shader_reload_hooks.orderedRemove(i);
                return;
            }
        }
    }

    pub fn watchShader(
        self: *App,
        stem: []const u8,
        stage: rhi.HotReloadShaderStage,
        compiled_dir: []const u8,
        src_dir: ?[]const u8,
    ) !void {
        for (self.shader_reloader.watched.items) |w| {
            if (std.mem.eql(u8, w.name, stem)) return;
        }
        const arena = self.hot_reload_arena.allocator();
        const owned_name = try arena.dupe(u8, stem);
        const hlsl_path: ?[]const u8 = if (src_dir) |sd|
            try std.fmt.allocPrint(arena, "{s}/{s}.hlsl", .{ sd, stem })
        else
            null;
        try self.shader_reloader.watch(self.io, .{
            .name = owned_name,
            .stage = stage,
            .hlsl_path = hlsl_path,
            .spirv_path = try std.fmt.allocPrint(arena, "{s}/{s}.spv", .{ compiled_dir, stem }),
            .dxil_path = try std.fmt.allocPrint(arena, "{s}/{s}.dxil", .{ compiled_dir, stem }),
            .msl_path = try std.fmt.allocPrint(arena, "{s}/{s}.msl", .{ compiled_dir, stem }),
            .wgsl_path = try std.fmt.allocPrint(arena, "{s}/{s}.wgsl", .{ compiled_dir, stem }),
            .json_path = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ compiled_dir, stem }),
        });
    }

    pub fn watchPbrShaders(self: *App, compiled_dir: []const u8, src_dir: ?[]const u8) !void {
        const specs = [_]struct { stem: []const u8, stage: rhi.HotReloadShaderStage }{
            .{ .stem = "frustum_cull.comp", .stage = .compute },
            .{ .stem = "cluster_cull.comp", .stage = .compute },
            .{ .stem = "pbr_shadow.vert", .stage = .vertex },
            .{ .stem = "pbr_shadow.frag", .stage = .fragment },
            .{ .stem = "pbr_shadow_mask.vert", .stage = .vertex },
            .{ .stem = "pbr_shadow_mask.frag", .stage = .fragment },
            .{ .stem = "pbr_mesh.vert", .stage = .vertex },
            .{ .stem = "pbr_mesh.frag", .stage = .fragment },
            .{ .stem = "skybox.vert", .stage = .vertex },
            .{ .stem = "skybox.frag", .stage = .fragment },
        };
        for (specs) |s| {
            try self.watchShader(s.stem, s.stage, compiled_dir, src_dir);
        }
    }

    pub inline fn memoryStats(self: *const App) core.AllocStats {
        return self.tracker.snapshot();
    }

    pub inline fn allocatorRegistry(self: *App) *core.AllocatorRegistry {
        return self.alloc_registry;
    }

    pub fn registerSubsystemAllocator(
        self: *App,
        name: [:0]const u8,
        budget_bytes: usize,
    ) !*core.TrackingAllocator {
        return self.alloc_registry.register(name, self.tracker.allocator(), budget_bytes);
    }

    pub inline fn frameHistory(self: *const App) *const core.FrameHistory {
        return &self.frame_history;
    }

    pub fn setPerfHudVisible(self: *App, visible: bool) !void {
        self.perf_hud_config.visible = visible;
        if (visible and self.hud == null) {
            self.hud = try PerfHud.init(
                self.hud_allocator,
                &self.device,
                self.bundle_2d,
                self.bundle_msdf,
                self.perf_hud_config,
            );
        } else if (self.hud) |*h| {
            h.config.visible = visible;
        }
    }

    pub fn togglePerfHud(self: *App) void {
        const next = !self.isPerfHudVisible();
        self.setPerfHudVisible(next) catch |err| {
            core.log.app.err("failed to toggle PerfHud: {t}", .{err});
        };
    }

    pub inline fn isPerfHudVisible(self: *const App) bool {
        if (self.hud) |h| return h.config.visible;
        return false;
    }

    pub inline fn isPerfHudActive(self: *const App) bool {
        return self.isPerfHudVisible();
    }

    /// Manually triggers a shader hot-reload check across all watched shaders.
    pub fn reloadShadersNow(self: *App) void {
        self.runHotReloadCheck(true);
    }

    /// Starts the next frame; returns `null` when the user or OS requests exit.
    pub fn beginFrame(self: *App) ?FrameContext {
        return self.beginFrameMulti(&.{}, &.{}, &.{});
    }

    /// Starts the next frame while polling the primary window alongside any secondary OS windows
    /// in a single global event drain so no secondary-window events are discarded.
    pub fn beginFrameMulti(
        self: *App,
        extra_windows: []*platform.Window,
        extra_inputs: []*platform.InputState,
        extra_results: []platform.PollResult,
    ) ?FrameContext {
        std.debug.assert(extra_windows.len == extra_inputs.len and extra_windows.len == extra_results.len);
        if (!self.running) return null;

        const frame_start = core.compat.now(self.io);
        self.profiler.beginFrame();

        const poll: platform.PollResult = if (extra_windows.len == 0)
            self.window.pollEvents(&self.input)
        else blk: {
            for (extra_results) |*r| r.* = .{};
            const total = 1 + extra_windows.len;
            var stack_wins: [16]*platform.Window = undefined;
            var stack_inps: [16]*platform.InputState = undefined;
            var stack_res: [16]platform.PollResult = undefined;

            var all_wins: []*platform.Window = &.{};
            var all_inps: []*platform.InputState = &.{};
            var all_res: []platform.PollResult = &.{};

            if (total <= stack_wins.len) {
                all_wins = stack_wins[0..total];
                all_inps = stack_inps[0..total];
                all_res = stack_res[0..total];
            } else {
                const ok = blk_grow: {
                    self.multi_poll_wins.resize(self.parent_gpa, total) catch break :blk_grow false;
                    self.multi_poll_inps.resize(self.parent_gpa, total) catch break :blk_grow false;
                    self.multi_poll_res.resize(self.parent_gpa, total) catch break :blk_grow false;
                    break :blk_grow true;
                };
                if (!ok) {
                    core.log.app.err(
                        "beginFrameMulti: OOM allocating persistent poll buffers for {d} windows; aborting frame",
                        .{total},
                    );
                    return null;
                }
                all_wins = self.multi_poll_wins.items[0..total];
                all_inps = self.multi_poll_inps.items[0..total];
                all_res = self.multi_poll_res.items[0..total];
            }

            all_wins[0] = &self.window;
            all_inps[0] = &self.input;
            all_res[0] = .{};
            for (extra_windows, extra_inputs, 1..) |w, inp, i| {
                all_wins[i] = w;
                all_inps[i] = inp;
                all_res[i] = .{};
            }
            platform.pollEventsMulti(all_wins, all_inps, all_res);
            @memcpy(extra_results, all_res[1..total]);
            break :blk all_res[0];
        };
        if (poll.quit_requested) {
            self.running = false;
            return null;
        }

        const dt = self.clock.tick(self.io);
        if (self.enable_shader_hot_reload and self.shader_reloader.tick(dt)) {
            self.runHotReloadCheck(false);
        }

        if (self.perf_hud_toggle_key) |tk| {
            if (self.input.isKeyJustPressed(tk)) {
                self.togglePerfHud();
            }
        }
        if (self.perf_hud_compact_key) |ck| {
            if (self.input.isKeyJustPressed(ck)) {
                self.perf_hud_config.compact = !self.perf_hud_config.compact;
                if (self.hud) |*h| {
                    h.config.compact = self.perf_hud_config.compact;
                }
            }
        }

        self.r2d.beginFrame();
        self.text.beginFrame();
        self.debug_draw.beginFrame();
        self.r3d.beginFrame();
        if (self.hud) |*h| {
            h.beginFrame();
        }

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
        };
    }

    /// Compiles and executes the unified 3D + PostProcess + 2D RenderGraph,
    /// presents, updates telemetry, and resets FrameArena.
    pub fn endFrame(self: *App, frame: FrameContext) void {
        const render_start = core.compat.now(self.io);
        const cpu_update_ns = core.compat.elapsedNs(frame.frame_start_ts, render_start);
        self.last_swapchain_wait_ns = 0;

        self.renderFrame(frame) catch |err| {
            core.log.app.err("frame {d} render error: {t}", .{ frame.frame_index, err });
        };

        const frame_end = core.compat.now(self.io);
        const total_render_ns = core.compat.elapsedNs(render_start, frame_end);
        const swapchain_wait_ns = @min(self.last_swapchain_wait_ns, total_render_ns);
        const cpu_render_ns = total_render_ns - swapchain_wait_ns;
        const gpu_counters = self.device.frameCounters();
        const gpu_timing = self.device.gpuTimingStats();
        const mem = self.tracker.snapshot();

        self.last_stats = .{
            .frame_index = frame.frame_index,
            .frame_time_ns = core.compat.elapsedNs(frame.frame_start_ts, frame_end),
            .cpu_update_ns = cpu_update_ns,
            .cpu_render_ns = cpu_render_ns,
            .swapchain_wait_ns = swapchain_wait_ns,
            .gpu_frame_time_ns = gpu_timing.last_gpu_frame_ns,
            .draw_calls = gpu_counters.draw_calls,
            .instances = gpu_counters.instances,
            .triangles = gpu_counters.triangles,
            .upload_bytes = gpu_counters.upload_bytes,
            .render_passes = gpu_counters.render_passes,
            .transient_virtual_textures = self.last_aliasing.virtual_textures,
            .transient_physical_textures = self.last_aliasing.physical_textures_used,
            .transient_aliased_textures = self.last_aliasing.aliased_count,
            .frame_arena_bytes = self.frame_arena.queryCapacity(),
            .live_heap_bytes = mem.live_bytes,
            .peak_heap_bytes = mem.peak_bytes,
        };
        self.frame_history.pushStats(self.last_stats);
        self.profiler.endFrame();
        core.Profiler.plot("frame_ms", self.last_stats.frameTimeMs());

        self.frame_arena.reset();
    }

    fn renderFrame(self: *App, frame: FrameContext) !void {
        self.last_swapchain_wait_ns = 0;
        self.device.pollGpuTimings(self.io);
        self.device.resetFrameCounters();
        var cmd = try self.device.beginCommandBuffer();
        var finalized = false;
        errdefer if (!finalized) self.device.cancel(&cmd);

        const acquire_start = core.compat.now(self.io);
        const sc_opt = try self.device.acquireSwapchain(&cmd, &self.window);
        self.last_swapchain_wait_ns = core.compat.elapsedNs(acquire_start, core.compat.now(self.io));
        const sc = sc_opt orelse {
            finalized = true;
            try self.device.submit(&cmd);
            return;
        };
        // Update 2D cull viewport after the user's frame loop finishes so camera pans,
        // zooms, teleports, and mode changes are never culled against previous-frame bounds.
        self.r2d.setCullViewport(sc.width, sc.height);

        const hud_active = self.isPerfHudActive();
        if (hud_active) {
            self.hud.?.build(
                sc.width,
                sc.height,
                self.last_stats,
                &self.frame_history,
                &self.profiler,
                self.alloc_registry,
                self.jobs.stats(),
            );
        }

        var graph = graph_mod.RenderGraph.init(frame.arena);

        const UploadCtx = struct { app: *App };
        var upload_ctx: UploadCtx = .{ .app = self };
        try graph.addUpload(.{
            .name = "upload.renderers",
            .ctx = &upload_ctx,
            .execute = struct {
                fn run(copy_pass: *rhi.CopyPass, raw_ctx: ?*anyopaque) !void {
                    const ctx: *UploadCtx = @ptrCast(@alignCast(raw_ctx.?));
                    if (ctx.app.copy_hook) |hook| {
                        try hook.run(copy_pass, hook.ctx);
                    }
                    try ctx.app.r3d.uploadPending(copy_pass);
                    try ctx.app.r2d.upload(&ctx.app.device, copy_pass);
                    try ctx.app.text.upload(&ctx.app.device, copy_pass);
                    try ctx.app.debug_draw.upload(&ctx.app.device, copy_pass);
                    if (ctx.app.isPerfHudActive()) {
                        try ctx.app.hud.?.upload(&ctx.app.device, copy_pass);
                    }
                }
            }.run,
        });

        const PassCtx = struct { app: *App, w: u32, h: u32 };
        var pass_ctx: PassCtx = .{ .app = self, .w = sc.width, .h = sc.height };

        if (self.postprocess.isActive()) {
            const hdr_fmt: rhi.TextureFormat = .rgba16_float;
            const depth_fmt = self.device.depthStencilFormat();
            const msaa = self.postprocess.effectiveMsaaSamples(&self.device, hdr_fmt, depth_fmt);
            try self.r3d.configureTarget(&self.device, hdr_fmt, depth_fmt, msaa);
            if (self.debug_draw.vertexCount3D() > 0) {
                try self.debug_draw.configure3DTarget(&self.device, hdr_fmt, depth_fmt, msaa);
            }

            const hdr_resolved = try graph.createTransientTexture("scene.hdr_resolved", .{
                .width = sc.width,
                .height = sc.height,
                .format = hdr_fmt,
                .usage = .{ .color_target = true, .sampler = true },
                .sample_count = .x1,
            });
            const scene_depth = try graph.createTransientTexture("scene.depth_stencil", .{
                .width = sc.width,
                .height = sc.height,
                .format = depth_fmt,
                .usage = .{ .depth_stencil_target = true },
                .sample_count = msaa,
            });

            const color_target = if (msaa != .x1) blk: {
                const hdr_msaa = try graph.createTransientTexture("scene.hdr_msaa", .{
                    .width = sc.width,
                    .height = sc.height,
                    .format = hdr_fmt,
                    .usage = .{ .color_target = true },
                    .sample_count = msaa,
                });
                break :blk graph_mod.GraphColorAttachment{
                    .target = .{ .transient = hdr_msaa },
                    .resolve_target = .{ .transient = hdr_resolved },
                    .load_op = .clear,
                    .store_op = .resolve,
                    .clear_color = self.clear_color,
                };
            } else graph_mod.GraphColorAttachment{
                .target = .{ .transient = hdr_resolved },
                .load_op = .clear,
                .store_op = .store,
                .clear_color = self.clear_color,
            };

            const ct_slice = try frame.arena.dupe(graph_mod.GraphColorAttachment, &.{color_target});
            _ = try graph.addGraphicsPass(.{
                .name = "pass.render3d_hdr",
                .color_targets = ct_slice,
                .depth_target = .{
                    .target = .{ .transient = scene_depth },
                    .load_op = .clear,
                    .store_op = .dont_care,
                    .stencil_load_op = if (depth_fmt.hasStencil()) .clear else .dont_care,
                    .stencil_store_op = .dont_care,
                    .clear_depth = 1.0,
                },
                .ctx = &pass_ctx,
                .execute = struct {
                    fn run(rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
                        const ctx: *PassCtx = @ptrCast(@alignCast(raw_ctx.?));
                        ctx.app.r3d.render(rp, ctx.w, ctx.h);
                        if (ctx.app.debug_draw.vertexCount3D() > 0) {
                            const aspect = @as(f32, @floatFromInt(ctx.w)) / @as(f32, @floatFromInt(@max(ctx.h, 1)));
                            ctx.app.debug_draw.render3D(rp, ctx.app.r3d.camera.viewProj(aspect), ctx.w, ctx.h);
                        }
                    }
                }.run,
            });

            try self.postprocess.addPasses(&graph, sc.width, sc.height, hdr_resolved, self.device.swapchainFormat());
        } else {
            try self.r3d.configureTarget(&self.device, self.device.swapchainFormat(), self.device.depthFormat(), .x1);
            if (self.debug_draw.vertexCount3D() > 0) {
                try self.debug_draw.configure3DTarget(&self.device, self.device.swapchainFormat(), self.device.depthFormat(), .x1);
            }
            const color_clear = try frame.arena.dupe(graph_mod.GraphColorAttachment, &.{.{
                .target = .swapchain,
                .load_op = .clear,
                .store_op = .store,
                .clear_color = self.clear_color,
            }});
            _ = try graph.addGraphicsPass(.{
                .name = "pass.render3d",
                .color_targets = color_clear,
                .depth_target = .{
                    .target = .default_depth,
                    .load_op = .clear,
                    .store_op = .dont_care,
                    .clear_depth = 1.0,
                },
                .ctx = &pass_ctx,
                .execute = struct {
                    fn run(rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
                        const ctx: *PassCtx = @ptrCast(@alignCast(raw_ctx.?));
                        ctx.app.r3d.render(rp, ctx.w, ctx.h);
                        if (ctx.app.debug_draw.vertexCount3D() > 0) {
                            const aspect = @as(f32, @floatFromInt(ctx.w)) / @as(f32, @floatFromInt(@max(ctx.h, 1)));
                            ctx.app.debug_draw.render3D(rp, ctx.app.r3d.camera.viewProj(aspect), ctx.w, ctx.h);
                        }
                    }
                }.run,
            });
        }

        // Unified 2D Overlay / HUD / MSDF Text / Debug Draw Pass
        if (self.r2d.queuedCount() > 0 or self.text.queuedCount() > 0 or self.debug_draw.vertexCount2D() > 0 or hud_active) {
            const color_load = try frame.arena.dupe(graph_mod.GraphColorAttachment, &.{.{
                .target = .swapchain,
                .load_op = .load,
                .store_op = .store,
            }});
            _ = try graph.addGraphicsPass(.{
                .name = "pass.render2d",
                .color_targets = color_load,
                .ctx = &pass_ctx,
                .execute = struct {
                    fn run(rp: *rhi.RenderPass, raw_ctx: ?*anyopaque) !void {
                        const ctx: *PassCtx = @ptrCast(@alignCast(raw_ctx.?));
                        const fw: f32 = @floatFromInt(@max(ctx.w, 1));
                        const fh: f32 = @floatFromInt(@max(ctx.h, 1));
                        const world_vp = ctx.app.r2d.camera.viewProj(fw, fh);
                        const screen_vp = math.Mat4.orthographicRH_ZO(0.0, fw, fh, 0.0, -1.0, 1.0);

                        ctx.app.r2d.render(rp, ctx.w, ctx.h);
                        ctx.app.text.renderWithWorld(rp, screen_vp, world_vp, ctx.w, ctx.h);
                        ctx.app.debug_draw.render2D(rp, world_vp, ctx.w, ctx.h);
                        if (ctx.app.isPerfHudActive()) {
                            ctx.app.hud.?.render(rp, screen_vp, ctx.w, ctx.h);
                        }
                    }
                }.run,
            });
        }

        self.last_aliasing = try graph.executeWithPool(
            &self.device,
            &cmd,
            &self.transient_pool,
            frame.frame_index,
            &self.profiler,
            self.io,
        );
        finalized = true;
        try self.device.submitTimed(&cmd, self.io);
    }

    fn commitPendingStage(
        self: *App,
        gpa: Allocator,
        stage: HotReloadStage,
        pending: *[hot_reload_stage_count]?OwnedStageBytecode,
    ) usize {
        const idx = @backingInt(stage);
        if (pending[idx]) |new_bytes| {
            self.hot_reload_bytecodes[idx].deinit(gpa);
            self.hot_reload_bytecodes[idx] = new_bytes;
            pending[idx] = null;
            return 1;
        }
        return 0;
    }

    fn runHotReloadCheck(self: *App, force: bool) void {
        const gpa = self.tracker.allocator();
        var pending_bytecodes: [hot_reload_stage_count]?OwnedStageBytecode = @splat(null);
        defer for (&pending_bytecodes) |*slot| {
            if (slot.*) |*b| b.deinit(gpa);
        };

        var next_2d = self.bundle_2d;
        var next_msdf = self.bundle_msdf;
        var next_debug = self.bundle_debug;
        var next_3d = self.bundle_3d;
        var next_pp = self.bundle_pp;
        var next_pbr = self.bundle_pbr;

        var dirty_2d = false;
        var dirty_msdf = false;
        var dirty_debug = false;
        var dirty_3d = false;
        var dirty_pp = false;
        var dirty_pbr = false;

        var custom_reloaded: std.ArrayList(rhi.ReloadedShader) = .empty;
        defer {
            for (custom_reloaded.items) |*item| item.deinit(gpa);
            custom_reloaded.deinit(gpa);
        }

        for (0..self.shader_reloader.watched.items.len) |i| {
            const res = self.shader_reloader.checkEntry(self.io, i, force) catch |err| {
                core.log.app.err("shader reload check failed: {t}", .{err});
                continue;
            };
            if (res) |reloaded_val| {
                var reloaded = reloaded_val;
                var keep_reloaded = false;
                defer if (!keep_reloaded) reloaded.deinit(gpa);

                var adopted = false;
                if (HotReloadStage.fromName(reloaded.name)) |stage| {
                    switch (stage) {
                        .sprite2d_vert => if (next_2d) |*b| {
                            b.vertex = reloaded.desc.?;
                            dirty_2d = true;
                            adopted = true;
                        },
                        .sprite2d_frag => if (next_2d) |*b| {
                            b.fragment = reloaded.desc.?;
                            dirty_2d = true;
                            adopted = true;
                        },
                        .msdf_text_vert => if (next_msdf) |*b| {
                            b.vertex = reloaded.desc.?;
                            dirty_msdf = true;
                            adopted = true;
                        },
                        .msdf_text_frag => if (next_msdf) |*b| {
                            b.fragment = reloaded.desc.?;
                            dirty_msdf = true;
                            adopted = true;
                        },
                        .debug_line_vert => if (next_debug) |*b| {
                            b.vertex = reloaded.desc.?;
                            dirty_debug = true;
                            adopted = true;
                        },
                        .debug_line_frag => if (next_debug) |*b| {
                            b.fragment = reloaded.desc.?;
                            dirty_debug = true;
                            adopted = true;
                        },
                        .mesh3d_basic_vert => if (next_3d) |*b| {
                            b.vertex = reloaded.desc.?;
                            dirty_3d = true;
                            adopted = true;
                        },
                        .mesh3d_basic_frag => if (next_3d) |*b| {
                            b.fragment = reloaded.desc.?;
                            dirty_3d = true;
                            adopted = true;
                        },
                        .fullscreen_vert => if (next_pp) |*bpp| {
                            bpp.fullscreen_vert = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .bloom_prefilter_frag => if (next_pp) |*bpp| {
                            bpp.bloom_prefilter_frag = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .kawase_down_frag => if (next_pp) |*bpp| {
                            bpp.kawase_down_frag = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .kawase_up_frag => if (next_pp) |*bpp| {
                            bpp.kawase_up_frag = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .tonemap_frag => if (next_pp) |*bpp| {
                            bpp.tonemap_frag = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .fxaa_frag => if (next_pp) |*bpp| {
                            bpp.fxaa_frag = reloaded.desc.?;
                            dirty_pp = true;
                            adopted = true;
                        },
                        .frustum_cull_comp => if (next_pbr) |*bpbr| {
                            if (reloaded.compute_desc) |cd| {
                                bpbr.frustum_cull = cd;
                                dirty_pbr = true;
                                adopted = true;
                            }
                        },
                        .cluster_cull_comp => if (next_pbr) |*bpbr| {
                            if (reloaded.compute_desc) |cd| {
                                bpbr.cluster_cull = cd;
                                dirty_pbr = true;
                                adopted = true;
                            }
                        },
                        .pbr_shadow_vert => if (next_pbr) |*bpbr| {
                            bpbr.shadow_vert = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .pbr_shadow_frag => if (next_pbr) |*bpbr| {
                            bpbr.shadow_frag = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .pbr_shadow_mask_vert => if (next_pbr) |*bpbr| {
                            bpbr.shadow_mask_vert = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .pbr_shadow_mask_frag => if (next_pbr) |*bpbr| {
                            bpbr.shadow_mask_frag = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .pbr_mesh_vert => if (next_pbr) |*bpbr| {
                            bpbr.mesh_vert = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .pbr_mesh_frag => if (next_pbr) |*bpbr| {
                            bpbr.mesh_frag = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .skybox_vert => if (next_pbr) |*bpbr| {
                            bpbr.skybox_vert = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        .skybox_frag => if (next_pbr) |*bpbr| {
                            bpbr.skybox_frag = reloaded.desc.?;
                            dirty_pbr = true;
                            adopted = true;
                        },
                        // Extended engine stages (particles, IBL, UI, editor) are forwarded to registered reload hooks.
                        .particle_emit_comp,
                        .particle_sim_comp,
                        .particle_render_vert,
                        .particle_render_frag,
                        .ibl_irradiance_comp,
                        .ibl_prefilter_comp,
                        .ibl_brdf_lut_comp,
                        .ui_rect_vert,
                        .ui_rect_frag,
                        .ui_curve_vert,
                        .ui_curve_frag,
                        .editor_pick_vert,
                        .editor_pick_frag,
                        .editor_mask_frag,
                        .editor_outline_frag,
                        => {},
                    }

                    if (adopted) {
                        const idx = @backingInt(stage);
                        if (pending_bytecodes[idx]) |*prev| {
                            prev.deinit(gpa);
                        }
                        pending_bytecodes[idx] = OwnedStageBytecode.takeFrom(&reloaded);
                    }
                }

                if (!adopted and self.shader_reload_hooks.items.len > 0) {
                    if (custom_reloaded.append(gpa, reloaded)) |_| {
                        keep_reloaded = true;
                    } else |err| {
                        core.log.app.err("failed to queue custom reloaded shader '{s}': {t}", .{ reloaded.name, err });
                    }
                }
            }
        }

        if (!dirty_2d and !dirty_msdf and !dirty_debug and !dirty_3d and !dirty_pp and !dirty_pbr and custom_reloaded.items.len == 0) return;

        self.device.waitIdle();
        var applied_stages: usize = 0;

        if (dirty_2d) {
            if (next_2d) |b| {
                if (self.r2d.setShaders(&self.device, b)) {
                    self.bundle_2d = b;
                    applied_stages += self.commitPendingStage(gpa, .sprite2d_vert, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .sprite2d_frag, &pending_bytecodes);
                    if (self.hud) |*h| {
                        h.setShaders(&self.device, b, null) catch |err| {
                            core.log.app.err("failed to reload PerfHud 2D shaders: {t}", .{err});
                        };
                    }
                } else |err| {
                    core.log.app.err("failed to reload 2D shaders: {t}", .{err});
                }
            }
        }
        if (dirty_msdf) {
            if (next_msdf) |b| {
                if (self.text.setShaders(&self.device, b)) {
                    self.bundle_msdf = b;
                    applied_stages += self.commitPendingStage(gpa, .msdf_text_vert, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .msdf_text_frag, &pending_bytecodes);
                    if (self.hud) |*h| {
                        h.setShaders(&self.device, null, b) catch |err| {
                            core.log.app.err("failed to reload PerfHud MSDF shaders: {t}", .{err});
                        };
                    }
                } else |err| {
                    core.log.app.err("failed to reload MSDF shaders: {t}", .{err});
                }
            }
        }
        if (dirty_debug) {
            if (next_debug) |b| {
                if (self.debug_draw.setShaders(&self.device, b)) {
                    self.bundle_debug = b;
                    applied_stages += self.commitPendingStage(gpa, .debug_line_vert, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .debug_line_frag, &pending_bytecodes);
                } else |err| {
                    core.log.app.err("failed to reload DebugDraw shaders: {t}", .{err});
                }
            }
        }
        if (dirty_3d) {
            if (next_3d) |b| {
                if (self.r3d.setShaders(&self.device, b)) {
                    self.bundle_3d = b;
                    applied_stages += self.commitPendingStage(gpa, .mesh3d_basic_vert, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .mesh3d_basic_frag, &pending_bytecodes);
                } else |err| {
                    core.log.app.err("failed to reload 3D shaders: {t}", .{err});
                }
            }
        }
        if (dirty_pp) {
            if (next_pp) |b| {
                if (self.postprocess.setShaders(&self.device, b)) {
                    self.bundle_pp = b;
                    applied_stages += self.commitPendingStage(gpa, .fullscreen_vert, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .bloom_prefilter_frag, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .kawase_down_frag, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .kawase_up_frag, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .tonemap_frag, &pending_bytecodes);
                    applied_stages += self.commitPendingStage(gpa, .fxaa_frag, &pending_bytecodes);
                } else |err| {
                    core.log.app.err("failed to reload postprocess shaders: {t}", .{err});
                }
            }
        }
        if (dirty_pbr) {
            if (self.pbr_target) |pbr| {
                if (next_pbr) |b| {
                    if (pbr.setShaders(&self.device, b)) {
                        self.bundle_pbr = b;
                        applied_stages += self.commitPendingStage(gpa, .frustum_cull_comp, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .cluster_cull_comp, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_shadow_vert, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_shadow_frag, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_shadow_mask_vert, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_shadow_mask_frag, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_mesh_vert, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .pbr_mesh_frag, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .skybox_vert, &pending_bytecodes);
                        applied_stages += self.commitPendingStage(gpa, .skybox_frag, &pending_bytecodes);
                    } else |err| {
                        core.log.app.err("failed to reload PBR shaders: {t}", .{err});
                    }
                }
            }
        }
        for (custom_reloaded.items) |*custom_item| {
            for (self.shader_reload_hooks.items) |hook| {
                hook.on_reload(self, custom_item, hook.ctx) catch |err| {
                    core.log.app.err("custom shader reload hook failed for '{s}': {t}", .{ custom_item.name, err });
                };
            }
            applied_stages += 1;
        }
        if (applied_stages > 0) {
            core.log.app.info("hot-reloaded {d} shader stage(s)", .{applied_stages});
        }
    }
};

fn registerDefaultWatchedShaders(
    reloader: *rhi.ShaderHotReloader,
    arena: Allocator,
    io: core.Io,
    compiled_dir: []const u8,
    src_dir: ?[]const u8,
) !void {
    const specs = [_]struct { stem: []const u8, stage: rhi.HotReloadShaderStage }{
        .{ .stem = "sprite2d.vert", .stage = .vertex },
        .{ .stem = "sprite2d.frag", .stage = .fragment },
        .{ .stem = "msdf_text.vert", .stage = .vertex },
        .{ .stem = "msdf_text.frag", .stage = .fragment },
        .{ .stem = "debug_line.vert", .stage = .vertex },
        .{ .stem = "debug_line.frag", .stage = .fragment },
        .{ .stem = "mesh3d_basic.vert", .stage = .vertex },
        .{ .stem = "mesh3d_basic.frag", .stage = .fragment },
        .{ .stem = "fullscreen.vert", .stage = .vertex },
        .{ .stem = "bloom_prefilter.frag", .stage = .fragment },
        .{ .stem = "kawase_down.frag", .stage = .fragment },
        .{ .stem = "kawase_up.frag", .stage = .fragment },
        .{ .stem = "tonemap.frag", .stage = .fragment },
        .{ .stem = "fxaa.frag", .stage = .fragment },
    };

    for (specs) |s| {
        const hlsl_path: ?[]const u8 = if (src_dir) |sd|
            try std.fmt.allocPrint(arena, "{s}/{s}.hlsl", .{ sd, s.stem })
        else
            null;

        try reloader.watch(io, .{
            .name = s.stem,
            .stage = s.stage,
            .hlsl_path = hlsl_path,
            .spirv_path = try std.fmt.allocPrint(arena, "{s}/{s}.spv", .{ compiled_dir, s.stem }),
            .dxil_path = try std.fmt.allocPrint(arena, "{s}/{s}.dxil", .{ compiled_dir, s.stem }),
            .msl_path = try std.fmt.allocPrint(arena, "{s}/{s}.msl", .{ compiled_dir, s.stem }),
            .wgsl_path = try std.fmt.allocPrint(arena, "{s}/{s}.wgsl", .{ compiled_dir, s.stem }),
            .json_path = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ compiled_dir, s.stem }),
        });
    }
}

test "App full headless HDR + MSAA + PostProcess + 2D lifecycle runs with zero memory leaks" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Headless Milestone 0.2 Test",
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
        .shaders_postprocess = .{
            .fullscreen_vert = .{ .stage = .vertex, .spirv = "fvs" },
            .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "bpf" },
            .kawase_down_frag = .{ .stage = .fragment, .spirv = "kd" },
            .kawase_up_frag = .{ .stage = .fragment, .spirv = "ku" },
            .tonemap_frag = .{ .stage = .fragment, .spirv = "tm" },
            .fxaa_frag = .{ .stage = .fragment, .spirv = "fx" },
        },
        .postprocess = .{
            .tonemap = .agx,
            .bloom_enabled = true,
            .aa_mode = .msaa_4x_fxaa,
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
    // 1 (3D) + 5 (Bloom) + 1 (Tonemap) + 1 (FXAA) + 1 (2D) = 9 render passes
    try std.testing.expectEqual(@as(u32, 9), st.render_passes);
    // 1 (3D) + 5 (Bloom) + 1 (Tonemap) + 1 (FXAA) + 1 (2D) = 9 draw calls
    try std.testing.expectEqual(@as(u32, 9), st.draw_calls);
    try std.testing.expect(st.gpu_frame_time_ns > 0);
    try std.testing.expect(st.transient_virtual_textures >= 7);
    try std.testing.expect(!@hasField(FrameContext, "update_end_ts"));
    try std.testing.expect(st.cpu_update_ns + st.cpu_render_ns + st.swapchain_wait_ns <= st.frame_time_ns + 1_000_000);
}

test "App Milestone 0.3 headless MSDF text + DebugDraw 2D/3D + CopyHook runs with zero leaks" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Headless Milestone 0.3 Test",
        .width = 640,
        .height = 360,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
        },
        .shaders_msdf = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs_msdf" },
            .fragment = .{ .stage = .fragment, .spirv = "fs_msdf" },
        },
        .shaders_debug = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs_dbg" },
            .fragment = .{ .stage = .fragment, .spirv = "fs_dbg" },
        },
        .shaders_3d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs3d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs3d" },
        },
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    var font = try render2d.MsdfFont.initBuiltinAscii(app.allocator(), &app.device);
    defer font.deinit(&app.device);

    app.copy_hook = .{
        .ctx = &font,
        .run = struct {
            fn upload(cp: *rhi.CopyPass, ctx: ?*anyopaque) !void {
                const f: *render2d.MsdfFont = @ptrCast(@alignCast(ctx.?));
                try f.uploadIfDirty(cp);
            }
        }.upload,
    };

    for (0..2) |_| {
        const frame = app.beginFrame().?;
        app.r2d.drawQuad(.{ .pos = math.Vec2.init(10, 10), .size = math.Vec2.init(100, 30), .color = math.Color.slate_dark });
        app.text.drawText(&font, "Milestone 0.3", math.Vec2.init(16, 16), .{ .font_size = 18.0 });
        app.debug_draw.rect2D(math.Rect.init(10, 10, 100, 30), math.Color.green);
        app.debug_draw.box3D(math.Aabb.fromCenterExtents(math.Vec3.zero, math.Vec3.one), math.Color.amber);
        app.endFrame(frame);
    }

    const st = app.stats();
    try std.testing.expectEqual(@as(u64, 2), st.frame_index);
    // 3D pass (1 debug3d draw) + 2D pass (1 quad + 1 msdf + 1 debug2d = 3 draws) = 4 draw calls
    try std.testing.expectEqual(@as(u32, 4), st.draw_calls);
    // Dynamic per-frame buffers (r2d, msdf, debug 2D/3D = 4/frame * 2) and full font atlas upload must cycle.
    try std.testing.expectEqual(@as(u64, 8), app.device.cycled_buffer_uploads);
    try std.testing.expectEqual(@as(u64, 1), app.device.cycled_texture_uploads);
}

test "App shader hot-reload preserves bytecode lifetime across partial, repeated, and >16-shader reloads" {
    const io = std.testing.io;
    const tmp_dir = ".zig-cache/tmp_app_hot_reload_test";
    std.Io.Dir.cwd().createDirPath(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const default_stems = [_][]const u8{
        "sprite2d.vert",
        "sprite2d.frag",
        "msdf_text.vert",
        "msdf_text.frag",
        "debug_line.vert",
        "debug_line.frag",
        "mesh3d_basic.vert",
        "mesh3d_basic.frag",
        "fullscreen.vert",
        "bloom_prefilter.frag",
        "kawase_down.frag",
        "kawase_up.frag",
        "tonemap.frag",
        "fxaa.frag",
    };

    var path_buf: [256]u8 = undefined;
    var data_buf: [128]u8 = undefined;
    const sample_json =
        \\{ "samplers": 2, "storage_textures": 0, "storage_buffers": 0, "uniform_buffers": 3 }
    ;

    for (default_stems) |stem| {
        const spv_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.spv", .{ tmp_dir, stem });
        const spv_data = try std.fmt.bufPrint(&data_buf, "spv-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, spv_path, spv_data);

        const dxil_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.dxil", .{ tmp_dir, stem });
        const dxil_data = try std.fmt.bufPrint(&data_buf, "dxil-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, dxil_path, dxil_data);

        const msl_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.msl", .{ tmp_dir, stem });
        const msl_data = try std.fmt.bufPrint(&data_buf, "msl-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, msl_path, msl_data);

        const json_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.json", .{ tmp_dir, stem });
        try core.compat.writeFileAll(io, json_path, sample_json);
    }

    // Create 6 extra custom shaders so total watched entries = 20 (> 16)
    const extra_stems = [_][]const u8{
        "custom_extra_0.frag",
        "custom_extra_1.frag",
        "custom_extra_2.frag",
        "custom_extra_3.frag",
        "custom_extra_4.frag",
        "custom_extra_5.frag",
    };
    for (extra_stems) |stem| {
        const spv_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.spv", .{ tmp_dir, stem });
        try core.compat.writeFileAll(io, spv_path, "extra-shader-spv");
    }

    var app = try App.init(std.testing.allocator, io, .{
        .title = "Hot Reload Lifetime Test",
        .width = 320,
        .height = 240,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "init-2d-vs" },
            .fragment = .{ .stage = .fragment, .spirv = "init-2d-fs" },
        },
        .shaders_msdf = .{
            .vertex = .{ .stage = .vertex, .spirv = "init-msdf-vs" },
            .fragment = .{ .stage = .fragment, .spirv = "init-msdf-fs" },
        },
        .shaders_debug = .{
            .vertex = .{ .stage = .vertex, .spirv = "init-dbg-vs" },
            .fragment = .{ .stage = .fragment, .spirv = "init-dbg-fs" },
        },
        .shaders_3d = .{
            .vertex = .{ .stage = .vertex, .spirv = "init-3d-vs" },
            .fragment = .{ .stage = .fragment, .spirv = "init-3d-fs" },
        },
        .shaders_postprocess = .{
            .fullscreen_vert = .{ .stage = .vertex, .spirv = "init-fvs" },
            .bloom_prefilter_frag = .{ .stage = .fragment, .spirv = "init-bpf" },
            .kawase_down_frag = .{ .stage = .fragment, .spirv = "init-kd" },
            .kawase_up_frag = .{ .stage = .fragment, .spirv = "init-ku" },
            .tonemap_frag = .{ .stage = .fragment, .spirv = "init-tm" },
            .fxaa_frag = .{ .stage = .fragment, .spirv = "init-fx" },
        },
        .enable_shader_hot_reload = true,
        .shader_compiled_dir = tmp_dir,
    });
    defer app.deinit();

    for (extra_stems) |stem| {
        const spv_owned = try std.fmt.allocPrint(app.hot_reload_arena.allocator(), "{s}/{s}.spv", .{ tmp_dir, stem });
        try app.shader_reloader.watch(io, .{
            .name = stem,
            .stage = .fragment,
            .spirv_path = spv_owned,
        });
    }
    try std.testing.expectEqual(@as(usize, 20), app.shader_reloader.watched.items.len);

    // 1. Full reload across all 20 watched shaders: bytecode slices must remain live and intact.
    app.reloadShadersNow();

    try std.testing.expectEqualStrings("spv-sprite2d.vert-v1", app.bundle_2d.?.vertex.spirv.?);
    try std.testing.expectEqualStrings("dxil-sprite2d.vert-v1", app.bundle_2d.?.vertex.dxil.?);
    try std.testing.expectEqualStrings("msl-sprite2d.vert-v1", app.bundle_2d.?.vertex.msl.?);
    try std.testing.expectEqual(@as(u32, 2), app.bundle_2d.?.vertex.num_samplers);
    try std.testing.expectEqual(@as(u32, 3), app.bundle_2d.?.vertex.num_uniform_buffers);
    try std.testing.expectEqualStrings("spv-sprite2d.frag-v1", app.bundle_2d.?.fragment.spirv.?);
    try std.testing.expectEqualStrings("spv-msdf_text.vert-v1", app.bundle_msdf.?.vertex.spirv.?);
    try std.testing.expectEqualStrings("spv-msdf_text.frag-v1", app.bundle_msdf.?.fragment.spirv.?);
    try std.testing.expectEqualStrings("spv-debug_line.vert-v1", app.bundle_debug.?.vertex.spirv.?);
    try std.testing.expectEqualStrings("spv-debug_line.frag-v1", app.bundle_debug.?.fragment.spirv.?);
    try std.testing.expectEqualStrings("spv-mesh3d_basic.vert-v1", app.bundle_3d.?.vertex.spirv.?);
    try std.testing.expectEqualStrings("spv-mesh3d_basic.frag-v1", app.bundle_3d.?.fragment.spirv.?);
    try std.testing.expectEqualStrings("spv-fullscreen.vert-v1", app.bundle_pp.?.fullscreen_vert.spirv.?);
    try std.testing.expectEqualStrings("spv-tonemap.frag-v1", app.bundle_pp.?.tonemap_frag.spirv.?);
    try std.testing.expectEqualStrings("spv-fxaa.frag-v1", app.bundle_pp.?.fxaa_frag.spirv.?);

    // 2. Partial single-stage reload: update only sprite2d.frag and tonemap.frag.
    // Unchanged sibling stages (sprite2d.vert, fullscreen.vert, etc.) must remain valid.
    try core.compat.writeFileAll(io, tmp_dir ++ "/sprite2d.frag.spv", "spv-sprite2d.frag-v2");
    try core.compat.writeFileAll(io, tmp_dir ++ "/sprite2d.frag.dxil", "dxil-sprite2d.frag-v2");
    try core.compat.writeFileAll(io, tmp_dir ++ "/tonemap.frag.spv", "spv-tonemap.frag-v2");
    for (app.shader_reloader.watched.items) |*w| {
        if (std.mem.eql(u8, w.name, "sprite2d.frag") or std.mem.eql(u8, w.name, "tonemap.frag")) {
            w.last_mtime = 0;
        }
    }
    app.runHotReloadCheck(false);

    try std.testing.expectEqualStrings("spv-sprite2d.vert-v1", app.bundle_2d.?.vertex.spirv.?);
    try std.testing.expectEqualStrings("dxil-sprite2d.vert-v1", app.bundle_2d.?.vertex.dxil.?);
    try std.testing.expectEqualStrings("msl-sprite2d.vert-v1", app.bundle_2d.?.vertex.msl.?);
    try std.testing.expectEqualStrings("spv-sprite2d.frag-v2", app.bundle_2d.?.fragment.spirv.?);
    try std.testing.expectEqualStrings("dxil-sprite2d.frag-v2", app.bundle_2d.?.fragment.dxil.?);
    try std.testing.expectEqualStrings("spv-fullscreen.vert-v1", app.bundle_pp.?.fullscreen_vert.spirv.?);
    try std.testing.expectEqualStrings("spv-tonemap.frag-v2", app.bundle_pp.?.tonemap_frag.spirv.?);

    // 3. Repeated reloads replace previous owned buffers without unbounded heap growth.
    const live_after_v2 = app.memoryStats().live_bytes;
    const versions = [_][]const u8{ "v3", "v4", "v5", "v6" };
    for (versions) |ver| {
        const spv_data = try std.fmt.bufPrint(&data_buf, "spv-sprite2d.frag-{s}", .{ver});
        try core.compat.writeFileAll(io, tmp_dir ++ "/sprite2d.frag.spv", spv_data);
        for (app.shader_reloader.watched.items) |*w| {
            if (std.mem.eql(u8, w.name, "sprite2d.frag")) w.last_mtime = 0;
        }
        app.runHotReloadCheck(false);
        try std.testing.expectEqualStrings(spv_data, app.bundle_2d.?.fragment.spirv.?);
    }
    try std.testing.expectEqual(live_after_v2, app.memoryStats().live_bytes);

    // 4. Render a frame after hot-reload to verify pipelines remain operational.
    const frame = app.beginFrame().?;
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(4, 4), .size = math.Vec2.init(32, 32), .color = math.Color.white });
    app.endFrame(frame);
    try std.testing.expectEqual(@as(u64, 1), app.stats().frame_index);

    // 5. Partial bundle configuration (null bundles) must not leak unadopted reloaded shaders.
    var partial_app = try App.init(std.testing.allocator, io, .{
        .title = "Hot Reload Null Bundles Test",
        .width = 320,
        .height = 240,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "init-2d-vs" },
            .fragment = .{ .stage = .fragment, .spirv = "init-2d-fs" },
        },
        .postprocess = .{ .enabled = false },
        .enable_shader_hot_reload = true,
        .shader_compiled_dir = tmp_dir,
    });
    defer partial_app.deinit();
    partial_app.reloadShadersNow();
    try std.testing.expectEqualStrings("spv-sprite2d.vert-v1", partial_app.bundle_2d.?.vertex.spirv.?);
    try std.testing.expect(partial_app.bundle_3d == null);
    try std.testing.expect(partial_app.bundle_pp == null);
}

test "App.renderFrame cancels command buffer on mid-frame error and recovers cleanly" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "CommandBuffer Error Cancel Test",
        .width = 640,
        .height = 360,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
        },
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    // Inject a mid-frame failure during the CopyPass (after beginCommandBuffer & acquireSwapchain).
    var fail_once = true;
    app.copy_hook = .{
        .ctx = &fail_once,
        .run = struct {
            fn run(_: *rhi.CopyPass, raw: ?*anyopaque) !void {
                const flag: *bool = @ptrCast(@alignCast(raw.?));
                if (flag.*) {
                    flag.* = false;
                    return error.UploadFailed;
                }
            }
        }.run,
    };

    // Frame 1 fails mid-frame: renderFrame must cancel cmd so zero command buffers remain leaked.
    const f1 = app.beginFrame().?;
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(8, 8), .size = math.Vec2.init(32, 32), .color = math.Color.white });
    try std.testing.expectError(error.UploadFailed, app.renderFrame(f1));
    app.frame_arena.reset();

    try std.testing.expectEqual(@as(u32, 0), app.device.active_command_buffers);
    try std.testing.expectEqual(@as(u64, 1), app.device.cancelled_command_buffers);
    try std.testing.expectEqual(@as(u64, 0), app.device.submitted_frames);

    // Frame 2 succeeds cleanly with zero lingering leaked command buffers.
    const f2 = app.beginFrame().?;
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(8, 8), .size = math.Vec2.init(32, 32), .color = math.Color.white });
    app.endFrame(f2);

    try std.testing.expectEqual(@as(u32, 0), app.device.active_command_buffers);
    try std.testing.expectEqual(@as(u64, 1), app.device.cancelled_command_buffers);
    try std.testing.expectEqual(@as(u64, 1), app.device.submitted_frames);
    try std.testing.expectEqual(@as(u32, 1), app.stats().draw_calls);
    // Also verifies dynamic 2D instance upload cycled cleanly.
    try std.testing.expectEqual(@as(u64, 1), app.device.cycled_buffer_uploads);
}

test "App 2D camera culling uses current frame camera after mid-frame teleport and mode switch" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "2D Cull Timing Test",
        .width = 400,
        .height = 300,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
        },
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    app.r2d.cull_to_camera = true;

    // Frame 1: switch camera from default screen_pixels to world_ortho at (5000, 0) INSIDE the frame body.
    // A sprite at (5000, 0) must NOT be culled by the stale screen_pixels bounds from before beginFrame()!
    const f1 = app.beginFrame().?;
    app.r2d.camera.mode = .world_ortho;
    app.r2d.camera.position = math.Vec2.init(5000.0, 0.0);
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(4990.0, -10.0), .size = math.Vec2.init(20.0, 20.0), .color = math.Color.white });
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(10.0, 10.0), .size = math.Vec2.init(20.0, 20.0), .color = math.Color.red });
    app.endFrame(f1);

    try std.testing.expectEqual(@as(u32, 1), app.r2d.culled_count);
    try std.testing.expectEqual(@as(u32, 1), app.stats().instances);

    // Frame 2: teleport camera to (-3000, 1000) AFTER submitting quads.
    const f2 = app.beginFrame().?;
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(4990.0, -10.0), .size = math.Vec2.init(20.0, 20.0), .color = math.Color.white });
    app.r2d.drawQuad(.{ .pos = math.Vec2.init(-3010.0, 990.0), .size = math.Vec2.init(20.0, 20.0), .color = math.Color.green });
    app.r2d.camera.position = math.Vec2.init(-3000.0, 1000.0);
    app.endFrame(f2);

    try std.testing.expectEqual(@as(u32, 1), app.r2d.culled_count);
    try std.testing.expectEqual(@as(u32, 1), app.stats().instances);
    try std.testing.expectApproxEqAbs(@as(f32, -3010.0), app.r2d.sorted_instances.items[0].pos_size[0], 1e-5);
}

test "App hot-reloads PBR compute/graphics shaders and custom compute hooks cleanly" {
    const io = std.testing.io;
    const tmp_dir = ".zig-cache/tmp_app_pbr_hot_reload_test";
    std.Io.Dir.cwd().createDirPath(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const pbr_stems = [_][]const u8{
        "frustum_cull.comp",
        "cluster_cull.comp",
        "pbr_shadow.vert",
        "pbr_shadow.frag",
        "pbr_shadow_mask.vert",
        "pbr_shadow_mask.frag",
        "pbr_mesh.vert",
        "pbr_mesh.frag",
        "skybox.vert",
        "skybox.frag",
        "ibl_irradiance.comp",
    };

    var path_buf: [256]u8 = undefined;
    var data_buf: [128]u8 = undefined;
    const gfx_json =
        \\{ "samplers": 1, "storage_textures": 0, "storage_buffers": 1, "uniform_buffers": 1 }
    ;
    const cs_json =
        \\{ "samplers": 0, "readonly_storage_textures": 0, "readonly_storage_buffers": 1, "readwrite_storage_textures": 0, "readwrite_storage_buffers": 1, "uniform_buffers": 1, "threadcount_x": 64, "threadcount_y": 1, "threadcount_z": 1 }
    ;

    for (pbr_stems) |stem| {
        const spv_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.spv", .{ tmp_dir, stem });
        const spv_data = try std.fmt.bufPrint(&data_buf, "spv-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, spv_path, spv_data);
        const json_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.json", .{ tmp_dir, stem });
        const is_cs = std.mem.endsWith(u8, stem, ".comp");
        try core.compat.writeFileAll(io, json_path, if (is_cs) cs_json else gfx_json);
    }

    var app = try App.init(std.testing.allocator, io, .{
        .title = "PBR Hot Reload Test",
        .width = 320,
        .height = 240,
        .postprocess = .{ .enabled = false },
        .enable_shader_hot_reload = false,
    });
    defer app.deinit();

    const init_bundle: render3d.PbrShaderBundle = .{
        .frustum_cull = .{ .spirv = "init_cull", .threadcount_x = 64 },
        .cluster_cull = .{ .spirv = "init_cluster", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .spirv = "init_svs" },
        .shadow_frag = .{ .stage = .fragment, .spirv = "init_sfs" },
        .shadow_mask_vert = .{ .stage = .vertex, .spirv = "init_smvs" },
        .shadow_mask_frag = .{ .stage = .fragment, .spirv = "init_smfs" },
        .mesh_vert = .{ .stage = .vertex, .spirv = "init_mvs" },
        .mesh_frag = .{ .stage = .fragment, .spirv = "init_mfs" },
        .skybox_vert = .{ .stage = .vertex, .spirv = "init_skvs" },
        .skybox_frag = .{ .stage = .fragment, .spirv = "init_skfs" },
    };
    var pbr = try render3d.PbrRenderer.init(app.allocator(), &app.device, init_bundle, .{});
    defer pbr.deinit(&app.device);

    app.bindPbrHotReload(&pbr, init_bundle);
    try app.watchPbrShaders(tmp_dir, null);
    try app.watchShader("ibl_irradiance.comp", .compute, tmp_dir, null);

    const HookState = struct {
        called: usize = 0,
        last_thread_x: u32 = 0,
        fn onReload(_: *App, reloaded: *rhi.ReloadedShader, ctx: ?*anyopaque) !void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.called += 1;
            if (reloaded.compute_desc) |cd| {
                st.last_thread_x = cd.threadcount_x;
            }
        }
    };
    var hook_state: HookState = .{};
    try app.addShaderReloadHook(.{ .ctx = &hook_state, .on_reload = HookState.onReload });

    const old_cull_pipe = pbr.culler.cull_pipeline;
    const old_shadow_pipe = pbr.shadows.shadow_pipeline;
    app.reloadShadersNow();

    try std.testing.expect(!pbr.culler.cull_pipeline.eql(old_cull_pipe));
    try std.testing.expect(!pbr.shadows.shadow_pipeline.eql(old_shadow_pipe));
    try std.testing.expectEqualStrings("spv-frustum_cull.comp-v1", app.bundle_pbr.?.frustum_cull.spirv.?);
    try std.testing.expectEqualStrings("spv-pbr_shadow_mask.frag-v1", app.bundle_pbr.?.shadow_mask_frag.?.spirv.?);
    try std.testing.expectEqualStrings("spv-pbr_mesh.frag-v1", app.bundle_pbr.?.mesh_frag.spirv.?);
    try std.testing.expectEqual(@as(usize, 1), hook_state.called);
    try std.testing.expectEqual(@as(u32, 64), hook_state.last_thread_x);
}

test "App Milestone 0.6 wires PerfHud, JobSystem, AllocatorRegistry, and FrameHistory with zero leaks" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Milestone 0.6 Headless Test",
        .width = 800,
        .height = 600,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs2d" },
            .fragment = .{ .stage = .fragment, .spirv = "fs2d" },
        },
        .shaders_msdf = .{
            .vertex = .{ .stage = .vertex, .spirv = "vs_msdf" },
            .fragment = .{ .stage = .fragment, .spirv = "fs_msdf" },
        },
        .postprocess = .{ .enabled = false },
        .job_worker_count = 2,
        .enable_perf_hud = true,
    });
    defer app.deinit();

    try std.testing.expect(app.isPerfHudVisible());
    try std.testing.expectEqual(@as(u32, 2), app.jobs.workerCount());

    const game_trk = try app.registerSubsystemAllocator("gameplay", 4096);
    const buf = try game_trk.allocator().alloc(u8, 512);
    defer game_trk.allocator().free(buf);

    for (0..4) |_| {
        const frame = app.beginFrame().?;
        // Parallel ECS job inside App frame
        var counter = core.JobCounter.init(0);
        try app.jobs.submit(.{
            .func = struct {
                fn noop(_: ?*anyopaque) void {}
            }.noop,
            .counter = &counter,
        });
        app.jobs.wait(&counter);
        app.endFrame(frame);
    }

    try std.testing.expectEqual(@as(usize, 4), app.frameHistory().len());
    try std.testing.expect(app.stats().draw_calls >= 2);
    try std.testing.expect(app.jobs.stats().jobs_executed >= 4);

    if (core.profiler.enabled) {
        var zone_buf: [core.Profiler.max_zones]core.ZoneSample = undefined;
        const prev_zones = app.profiler.prevSnapshot(&zone_buf);
        var saw_upload = false;
        var saw_render3d = false;
        var saw_render2d = false;
        for (prev_zones) |z| {
            if (std.mem.eql(u8, z.name(), "upload.renderers")) saw_upload = true;
            if (std.mem.eql(u8, z.name(), "pass.render3d")) saw_render3d = true;
            if (std.mem.eql(u8, z.name(), "pass.render2d")) saw_render2d = true;
        }
        try std.testing.expect(saw_upload);
        try std.testing.expect(saw_render3d);
        try std.testing.expect(saw_render2d);
    }

    // Toggle HUD off and verify 2D pass is skipped when no other 2D draws are queued
    app.togglePerfHud();
    try std.testing.expect(!app.isPerfHudVisible());
    const f5 = app.beginFrame().?;
    app.endFrame(f5);
    try std.testing.expectEqual(@as(u32, 0), app.stats().draw_calls);
    try std.testing.expectEqual(@as(usize, 5), app.frameHistory().len());

    // Reference perf_hud decls
    _ = perf_hud;
}

test {
    _ = perf_hud;
}

test "App shader hot-reload owns WGSL bytecode across default and PBR reloads without UAF or leaks" {
    const io = std.testing.io;
    const tmp_dir = ".zig-cache/tmp_app_wgsl_hot_reload_test";
    std.Io.Dir.cwd().createDirPath(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const default_stems = [_][]const u8{
        "sprite2d.vert",
        "sprite2d.frag",
        "msdf_text.vert",
        "msdf_text.frag",
        "debug_line.vert",
        "debug_line.frag",
        "mesh3d_basic.vert",
        "mesh3d_basic.frag",
        "fullscreen.vert",
        "bloom_prefilter.frag",
        "kawase_down.frag",
        "kawase_up.frag",
        "tonemap.frag",
        "fxaa.frag",
    };

    var path_buf: [256]u8 = undefined;
    var data_buf: [128]u8 = undefined;
    const gfx_json =
        \\{ "samplers": 1, "storage_textures": 0, "storage_buffers": 0, "uniform_buffers": 1 }
    ;
    const cs_json =
        \\{ "samplers": 0, "readonly_storage_textures": 0, "readonly_storage_buffers": 1, "readwrite_storage_textures": 0, "readwrite_storage_buffers": 1, "uniform_buffers": 1, "threadcount_x": 64, "threadcount_y": 1, "threadcount_z": 1 }
    ;

    for (default_stems) |stem| {
        const wgsl_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.wgsl", .{ tmp_dir, stem });
        const wgsl_data = try std.fmt.bufPrint(&data_buf, "// wgsl-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, wgsl_path, wgsl_data);
        const json_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.json", .{ tmp_dir, stem });
        try core.compat.writeFileAll(io, json_path, gfx_json);
    }

    const pbr_stems = [_][]const u8{
        "frustum_cull.comp",
        "cluster_cull.comp",
        "pbr_shadow.vert",
        "pbr_shadow.frag",
        "pbr_shadow_mask.vert",
        "pbr_shadow_mask.frag",
        "pbr_mesh.vert",
        "pbr_mesh.frag",
        "skybox.vert",
        "skybox.frag",
    };
    for (pbr_stems) |stem| {
        const wgsl_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.wgsl", .{ tmp_dir, stem });
        const wgsl_data = try std.fmt.bufPrint(&data_buf, "// wgsl-{s}-v1", .{stem});
        try core.compat.writeFileAll(io, wgsl_path, wgsl_data);
        const json_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.json", .{ tmp_dir, stem });
        const is_cs = std.mem.endsWith(u8, stem, ".comp");
        try core.compat.writeFileAll(io, json_path, if (is_cs) cs_json else gfx_json);
    }

    var app = try App.init(std.testing.allocator, io, .{
        .title = "WGSL Hot Reload Ownership Test",
        .width = 320,
        .height = 240,
        .shaders_2d = .{
            .vertex = .{ .stage = .vertex, .wgsl = "init-2d-vs" },
            .fragment = .{ .stage = .fragment, .wgsl = "init-2d-fs" },
        },
        .postprocess = .{ .enabled = false },
        .enable_shader_hot_reload = true,
        .shader_compiled_dir = tmp_dir,
    });
    defer app.deinit();

    const init_pbr: render3d.PbrShaderBundle = .{
        .frustum_cull = .{ .wgsl = "init_cull", .threadcount_x = 64 },
        .cluster_cull = .{ .wgsl = "init_cluster", .threadcount_x = 64 },
        .shadow_vert = .{ .stage = .vertex, .wgsl = "init_svs" },
        .shadow_frag = .{ .stage = .fragment, .wgsl = "init_sfs" },
        .shadow_mask_vert = .{ .stage = .vertex, .wgsl = "init_smvs" },
        .shadow_mask_frag = .{ .stage = .fragment, .wgsl = "init_smfs" },
        .mesh_vert = .{ .stage = .vertex, .wgsl = "init_mvs" },
        .mesh_frag = .{ .stage = .fragment, .wgsl = "init_mfs" },
        .skybox_vert = .{ .stage = .vertex, .wgsl = "init_skvs" },
        .skybox_frag = .{ .stage = .fragment, .wgsl = "init_skfs" },
    };
    var pbr = try render3d.PbrRenderer.init(app.allocator(), &app.device, init_pbr, .{});
    defer pbr.deinit(&app.device);

    app.bindPbrHotReload(&pbr, init_pbr);
    try app.watchPbrShaders(tmp_dir, null);

    // 1. Initial full reload: owned WGSL slices must survive past runHotReloadCheck return.
    app.reloadShadersNow();
    try std.testing.expectEqualStrings("// wgsl-sprite2d.vert-v1", app.bundle_2d.?.vertex.wgsl.?);
    try std.testing.expectEqualStrings("// wgsl-sprite2d.frag-v1", app.bundle_2d.?.fragment.wgsl.?);
    try std.testing.expectEqualStrings("// wgsl-frustum_cull.comp-v1", app.bundle_pbr.?.frustum_cull.wgsl.?);
    try std.testing.expectEqualStrings("// wgsl-pbr_mesh.frag-v1", app.bundle_pbr.?.mesh_frag.wgsl.?);

    // 2. Repeated partial WGSL reloads replace owned buffers cleanly with steady live_bytes.
    const baseline_live = app.memoryStats().live_bytes;
    const versions = [_][]const u8{ "v2", "v3", "v4" };
    for (versions) |ver| {
        const frag_src = try std.fmt.bufPrint(&data_buf, "// wgsl-sprite2d.frag-{s}", .{ver});
        try core.compat.writeFileAll(io, tmp_dir ++ "/sprite2d.frag.wgsl", frag_src);
        var cull_buf: [128]u8 = undefined;
        const cull_src = try std.fmt.bufPrint(&cull_buf, "// wgsl-frustum_cull.comp-{s}", .{ver});
        try core.compat.writeFileAll(io, tmp_dir ++ "/frustum_cull.comp.wgsl", cull_src);
        for (app.shader_reloader.watched.items) |*w| {
            if (std.mem.eql(u8, w.name, "sprite2d.frag") or std.mem.eql(u8, w.name, "frustum_cull.comp")) {
                w.last_mtime = 0;
            }
        }
        app.runHotReloadCheck(false);
        try std.testing.expectEqualStrings("// wgsl-sprite2d.vert-v1", app.bundle_2d.?.vertex.wgsl.?);
        try std.testing.expectEqualStrings(frag_src, app.bundle_2d.?.fragment.wgsl.?);
        try std.testing.expectEqualStrings(cull_src, app.bundle_pbr.?.frustum_cull.wgsl.?);
        try std.testing.expectEqualStrings("// wgsl-pbr_mesh.frag-v1", app.bundle_pbr.?.mesh_frag.wgsl.?);
        try std.testing.expectEqual(baseline_live, app.memoryStats().live_bytes);
    }
}

test "App.beginFrameMulti polls secondary window events without dropping" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Multi-Window Poll Test",
        .width = 320,
        .height = 240,
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    var sec_win = try platform.Window.init(.{ .width = 480, .height = 360 });
    defer sec_win.deinit();
    try app.device.claimWindow(&sec_win);
    defer app.device.releaseWindow(&sec_win);

    var sec_inp: platform.InputState = .{};
    sec_win.quit_requested = true;
    var sec_res = [_]platform.PollResult{.{}};
    var extra_wins = [_]*platform.Window{&sec_win};
    var extra_inps = [_]*platform.InputState{&sec_inp};
    const frame = app.beginFrameMulti(&extra_wins, &extra_inps, &sec_res).?;
    try std.testing.expect(sec_res[0].quit_requested);
    app.endFrame(frame);
}

test "App.beginFrameMulti polls more than 15 extra windows via heap path" {
    var app = try App.init(std.testing.allocator, std.testing.io, .{
        .title = "Many-Window Poll Test",
        .width = 320,
        .height = 240,
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    const extra_n = 18;
    var wins: [extra_n]platform.Window = undefined;
    var inps: [extra_n]platform.InputState = undefined;
    var win_ptrs: [extra_n]*platform.Window = undefined;
    var inp_ptrs: [extra_n]*platform.InputState = undefined;
    var res: [extra_n]platform.PollResult = undefined;

    for (0..extra_n) |i| {
        wins[i] = try platform.Window.init(.{ .width = 160, .height = 120 });
        wins[i].quit_requested = (i == extra_n - 1);
        inps[i] = .{};
        win_ptrs[i] = &wins[i];
        inp_ptrs[i] = &inps[i];
        res[i] = .{};
    }
    defer for (0..extra_n) |i| wins[i].deinit();

    const frame = app.beginFrameMulti(&win_ptrs, &inp_ptrs, &res).?;
    try std.testing.expect(res[extra_n - 1].quit_requested);
    try std.testing.expect(!res[0].quit_requested);
    app.endFrame(frame);
}
