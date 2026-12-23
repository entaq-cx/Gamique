//! Headless Milestone 0.3 Benchmark (`-Drhi=null`, Zero SDL3/GPU Required).
//!
//! Measures:
//! 1. High-throughput O(N) 2D sprite mega-batching at 100,000 and 200,000 sprites/frame
//! 2. 256x256 chunked Tilemap O(1) viewport culling
//! 3. 2D segment raycasting & visibility polygon construction

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const render2d = @import("gamique_render2d");

fn benchSprites(gpa: std.mem.Allocator, io: core.Io, sprite_count: u32) !void {
    var win = try platform.MockWindow.init(.{ .width = 1920, .height = 1080 });
    defer win.deinit();

    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var r2d = try render2d.Render2D.init(gpa, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    });
    defer r2d.deinit(&dev);

    var texs: [4]rhi.TextureHandle = undefined;
    for (&texs) |*t| {
        t.* = try dev.createTexture(.{ .width = 64, .height = 64, .format = .rgba8_unorm, .usage = .{ .sampler = true } });
    }
    defer for (texs) |t| dev.destroyTexture(t);

    try r2d.reserveSprites(&dev, sprite_count);

    // Warmup frame
    r2d.beginFrame();
    for (0..sprite_count) |i| {
        r2d.drawQuad(.{
            .pos = math.Vec2.init(@floatFromInt(i % 1000), @floatFromInt(i / 1000)),
            .size = math.Vec2.init(16, 16),
            .layer = @intCast((i * 7) % 8),
            .texture = texs[(i / 8) % 4],
        });
    }
    try r2d.prepareBatches();

    const iterations: usize = 10;
    const t0 = core.compat.now(io);
    for (0..iterations) |_| {
        r2d.beginFrame();
        for (0..sprite_count) |i| {
            r2d.drawQuad(.{
                .pos = math.Vec2.init(@floatFromInt(i % 1000), @floatFromInt(i / 1000)),
                .size = math.Vec2.init(16, 16),
                .layer = @intCast((i * 7) % 8),
                .texture = texs[(i / 8) % 4],
            });
        }
        try r2d.prepareBatches();
    }
    const t1 = core.compat.now(io);
    const total_ns = core.compat.elapsedNs(t0, t1);
    const per_frame_ms = (@as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iterations))) / 1_000_000.0;
    const sprites_per_sec = (@as(f64, @floatFromInt(sprite_count)) / (per_frame_ms / 1000.0)) / 1_000_000.0;

    try core.compat.printStdout(
        io,
        "[Mega-Batch {d:>6} sprites] {d:.2} ms/frame ({d:.2} M sprites/s) | merged into {d} draw calls\n",
        .{ sprite_count, per_frame_ms, sprites_per_sec, r2d.batchCount() },
    );
}

fn benchTilemap(gpa: std.mem.Allocator, io: core.Io) !void {
    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();

    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var atlas = try render2d.TextureAtlas.init(gpa, &dev, .{ .width = 64, .height = 64 });
    defer atlas.deinit(&dev);
    const tile_id = (try atlas.addSolidRegion("tile", 16, 16, math.Color.green)).?;

    var r2d = try render2d.Render2D.init(gpa, &dev, null);
    defer r2d.deinit(&dev);

    var map = try render2d.Tilemap.init(gpa, .{
        .width_tiles = 256,
        .height_tiles = 256,
        .tile_size = 32.0,
    });
    defer map.deinit();
    map.fillRect(0, 0, 256, 256, .{ .region_id = tile_id });

    const view = math.Rect.init(1200.0, 1200.0, 1280.0, 720.0);
    const iters: usize = 200;
    const t0 = core.compat.now(io);
    var last_stats: render2d.TilemapCullStats = .{};
    for (0..iters) |_| {
        r2d.beginFrame();
        last_stats = map.submitVisible(&r2d, &atlas, view);
    }
    const t1 = core.compat.now(io);
    const per_frame_us = (@as(f64, @floatFromInt(core.compat.elapsedNs(t0, t1))) / @as(f64, @floatFromInt(iters))) / 1_000.0;

    try core.compat.printStdout(
        io,
        "[Tilemap 256x256] {d:.2} us/frame | visible={d}/{d} chunks ({d} culled), {d} tiles submitted\n",
        .{ per_frame_us, last_stats.visible_chunks, last_stats.total_chunks, last_stats.culled_chunks, last_stats.submitted_tiles },
    );
}

fn benchRaycast(gpa: std.mem.Allocator, io: core.Io) !void {
    var lighting: render2d.Lighting2D = .{ .enabled = true };
    defer lighting.deinit(gpa);

    for (0..8) |i| {
        const fi: f32 = @floatFromInt(i);
        try lighting.addShadowBox(gpa, math.Rect.init(80.0 + fi * 45.0, -40.0 + (fi - 4.0) * 18.0, 24.0, 24.0));
    }

    var poly: std.ArrayList(math.Vec2) = .empty;
    defer poly.deinit(gpa);

    const iters: usize = 500;
    const t0 = core.compat.now(io);
    for (0..iters) |_| {
        try render2d.lighting2d.computeVisibilityPolygon(
            gpa,
            math.Vec2.zero,
            450.0,
            lighting.shadow_segments.items,
            &poly,
        );
    }
    const t1 = core.compat.now(io);
    const per_frame_us = (@as(f64, @floatFromInt(core.compat.elapsedNs(t0, t1))) / @as(f64, @floatFromInt(iters))) / 1_000.0;

    try core.compat.printStdout(
        io,
        "[2D Visibility Poly (32 occluder segments)] {d:.2} us/call | {d} boundary vertices\n",
        .{ per_frame_us, poly.items.len },
    );
}

pub fn main(init: std.process.Init) !void {
    var tracker = core.TrackingAllocator.init(init.gpa);
    const gpa = tracker.allocator();
    const io = init.io;

    try core.compat.printStdout(io, "=== Gamique {s} Headless 2D Suite Benchmark ===\n", .{core.engine_version.string});
    try benchSprites(gpa, io, 100_000);
    try benchSprites(gpa, io, 200_000);
    try benchTilemap(gpa, io);
    try benchRaycast(gpa, io);

    const mem = tracker.snapshot();
    try core.compat.printStdout(io, "Peak heap: {d} B | Live leaked bytes: {d} B\n", .{ mem.peak_bytes, mem.live_bytes });
    if (mem.live_bytes != 0) return error.MemoryLeakDetected;
}
