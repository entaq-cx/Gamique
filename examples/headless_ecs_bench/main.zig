//! Headless ECS benchmark proving Gamique's modular DAG independence.
//!
//! Imports ONLY `gamique_core`, `gamique_math`, and `gamique_ecs` — zero SDL3,
//! zero GPU dependencies — and steps 100,000 entities across 120 frames while
//! tracking exact frame times and allocator budgets.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");

const Position = struct { v: math.Vec3 };
const Velocity = struct { v: math.Vec3 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var tracker = core.TrackingAllocator.init(init.gpa);
    const gpa = tracker.allocator();

    const entity_count: usize = 100_000;
    const frame_count: usize = 120;
    const dt: f32 = 1.0 / 60.0;

    try core.compat.printStdout(io, "=== Gamique {s} — Headless ECS Benchmark ===\n", .{core.engine_version.string});
    try core.compat.printStdout(io, "Spawning {d} entities with Position + Velocity...\n", .{entity_count});

    {
        var world = ecs.World.init(gpa);
        defer world.deinit();

        const spawn_start = core.compat.now(io);
        for (0..entity_count) |i| {
            const e = try world.spawn();
            const fi: f32 = @floatFromInt(i);
            try world.set(e, Position{ .v = math.Vec3.init(fi * 0.01, 0.0, -fi * 0.005) });
            try world.set(e, Velocity{ .v = math.Vec3.init(1.5, -0.25, 0.75) });
        }
        const spawn_ns = core.compat.elapsedNs(spawn_start, core.compat.now(io));

        const sim_start = core.compat.now(io);
        for (0..frame_count) |_| {
            var view = world.view2(Position, Velocity);
            while (view.next()) |item| {
                item.a.v = item.a.v.add(item.b.v.scale(dt));
            }
        }
        const sim_ns = core.compat.elapsedNs(sim_start, core.compat.now(io));

        const avg_us = @as(f64, @floatFromInt(sim_ns)) / @as(f64, @floatFromInt(frame_count)) / 1000.0;
        const eps = (@as(f64, @floatFromInt(entity_count * frame_count))) /
            (@as(f64, @floatFromInt(@max(sim_ns, 1))) / 1_000_000_000.0);

        // Read back one entity so ReleaseFast cannot optimize away the loop
        const sample_pos = world.store(Position).?.valuesConst()[0].v;
        const mem_live = tracker.snapshot();

        try core.compat.printStdout(io, "Spawn time       : {d:.2} ms\n", .{@as(f64, @floatFromInt(spawn_ns)) / 1_000_000.0});
        try core.compat.printStdout(io, "Sim ({d} frames) : {d:.2} us/frame ({d:.2}M entity updates/sec)\n", .{
            frame_count,
            avg_us,
            eps / 1_000_000.0,
        });
        try core.compat.printStdout(io, "Entity[0] pos    : ({d:.2}, {d:.2}, {d:.2})\n", .{ sample_pos.x, sample_pos.y, sample_pos.z });
        try core.compat.printStdout(io, "Peak heap usage  : {d:.2} MiB ({d} live allocs during run)\n", .{
            @as(f64, @floatFromInt(mem_live.peak_bytes)) / (1024.0 * 1024.0),
            mem_live.live_allocations,
        });
    }

    const mem_end = tracker.snapshot();
    try core.compat.printStdout(io, "Shutdown leak chk: {d} live bytes ({d} live allocs)\n", .{
        mem_end.live_bytes,
        mem_end.live_allocations,
    });
    if (mem_end.live_bytes != 0) return error.MemoryLeakDetected;
}
