//! Headless Milestone 0.10 Showcase: `sandbox_10_demo`
//!
//! Exercises `gamique_editor` headlessly on `NullDevice` + `MockWindow`
//! (detailed unit tests for `CommandHistory`, Inspector multi-edit/prefab overrides,
//! tear-off windows, picking, and document editors run in `zig build test`):
//!   - `EditorContext` initialization and full UI draw loop under `TrackingAllocator`
//!   - Sample `AssetDatabase` registration, scene hierarchy, and `SelectionManager`
//!   - `RenderGraph` snapshot capture for the DAG Inspector
//!   - Editing -> PIE -> Stop -> `DockManager` workspace preset switching
//!   - `.zon` layout serialization round-trip and zero live bytes at shutdown

const std = @import("std");
const gq = @import("gamique");
const ed_mod = @import("gamique_editor");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    {
        const gpa = tracker.allocator();

        var win = try gq.platform.MockWindow.init(.{ .width = 1280, .height = 720 });
        defer win.deinit();
        var dev = try gq.rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        var ui_ctx = try gq.ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 512, .font_atlas_height = 512 });
        defer ui_ctx.deinit(&dev);

        var ed = try ed_mod.EditorContext.init(gpa, &dev, .{
            .project_name = "ShowcaseProject",
            .scene_name = "MainLevel.gscene",
            .preset = .default_unified,
        });
        defer ed.deinit(&dev);

        // Register sample assets into UUID database
        _ = try ed.asset_db.registerOrUpdate("assets/scenes/main.gscene", .{ .uuid = gq.assets.AssetUuid.fromSeed(1), .importer = .scene });
        _ = try ed.asset_db.registerOrUpdate("assets/prefabs/hero.gprefab", .{ .uuid = gq.assets.AssetUuid.fromSeed(2), .importer = .prefab });
        _ = try ed.asset_db.registerOrUpdate("assets/materials/metal.gmat", .{ .uuid = gq.assets.AssetUuid.fromSeed(3), .importer = .generic });

        // Populate sample scene hierarchy
        const root = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "WorldRoot", .empty);
        const hero = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "Hero", .mesh3d);
        const sun = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "SunLight", .point_light);
        const cam = try ed_mod.panels.outliner.spawnQuickEntity(&ed.world, "MainCamera", .camera);
        try gq.scene.setParent(&ed.world, hero, root);
        try gq.scene.setParent(&ed.world, sun, root);
        try gq.scene.setParent(&ed.world, cam, root);
        try ed.selection_mgr.selectSingle(hero);

        // Capture a sample RenderGraph snapshot for the DAG Inspector
        var frame_arena = gq.core.FrameArena.init(gpa);
        defer frame_arena.deinit();
        var rg = gq.graph.RenderGraph.init(frame_arena.allocator());
        const hdr_res = try rg.createTransientTexture("hdr_color", .{
            .width = 1280,
            .height = 720,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        const noop = struct {
            fn run(_: *gq.rhi.RenderPass, _: ?*anyopaque) !void {}
        }.run;
        _ = try rg.addGraphicsPass(.{ .name = "pbr_forward+", .color_targets = &.{.{ .target = .{ .transient = hdr_res } }}, .execute = noop });
        _ = try rg.addGraphicsPass(.{ .name = "tonemap_fxaa", .reads = &.{hdr_res}, .color_targets = &.{.{ .target = .swapchain }}, .execute = noop });
        try rg.compile();
        try ed.captureRenderGraphSnapshot(&rg, .{ .virtual_textures = 1, .physical_textures_used = 1, .aliased_count = 0 });

        // Run editor frames across Editing -> PIE -> Stop -> Preset switch
        var inp: gq.platform.InputState = .{};
        try ed.viewport_state.ensureTargets(&dev, 640, 360);
        for (0..8) |frame| {
            inp.beginFrame();
            frame_arena.reset();
            if (frame == 2) try ed.enterPlay(io);
            if (frame == 5) ed.stopPie();
            if (frame == 6) try ed.dock_mgr.applyPreset(.studio_2d, &dev);
            if (frame == 7) try ed.dock_mgr.applyPreset(.profiling_rendering, &dev);

            try ed.updateSimulation(1.0 / 60.0, null);
            ed.frame_history.push(.{ .frame_index = frame, .frame_ms = 4.2 });
            try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            try ed.drawFrame(&ui_ctx, &dev, io);
            try ui_ctx.endFrame(&win);
        }

        // Verify .zon layout round-trip
        const zon = try ed.dock_mgr.serializeLayoutZon(gpa);
        defer gpa.free(zon);
        try ed.dock_mgr.deserializeLayoutZon(zon, &dev);

        try gq.core.compat.printStdout(
            io,
            "Gamique M0.10 headless editor demo OK: entities={d}, assets={d}, layout_zon={d}B, live_before_deinit={d}B\n",
            .{ ed.world.entityCount(), ed.asset_db.count(), zon.len, tracker.snapshot().live_bytes },
        );
    }

    const final_live = tracker.snapshot().live_bytes;
    try gq.core.compat.printStdout(io, "TrackingAllocator live bytes after shutdown: {d}\n", .{final_live});
    if (final_live != 0) return error.MemoryLeakDetected;
}
