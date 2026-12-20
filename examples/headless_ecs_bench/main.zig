//! Headless ECS benchmark proving Gamique's modular DAG independence and
//! Milestone 0.6 work-stealing `JobSystem` parallel ECS speedup.
//!
//! Imports ONLY `gamique_core`, `gamique_math`, and `gamique_ecs` — zero SDL3,
//! zero GPU dependencies — and steps 100,000 entities across 120 frames in both
//! serial and multi-threaded parallel modes while checking for 0 leaked bytes.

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

    try core.compat.printStdout(io, "=== Gamique {s} — Headless ECS Benchmark (Serial vs Parallel) ===\n", .{core.engine_version.string});
    try core.compat.printStdout(io, "Spawning {d} entities with Position + Velocity...\n", .{entity_count});

    {
        var jobs = try core.JobSystem.init(gpa, io, .{ .worker_count = core.JobSystem.recommendedWorkerCount() });
        defer jobs.deinit();

        var w_serial = ecs.World.init(gpa);
        defer w_serial.deinit();
        var w_parallel = ecs.World.init(gpa);
        defer w_parallel.deinit();

        const spawn_start = core.compat.now(io);
        var e0_serial: ecs.Entity = .invalid;
        var e0_parallel: ecs.Entity = .invalid;
        for (0..entity_count) |i| {
            const es = try w_serial.spawn();
            const ep = try w_parallel.spawn();
            if (i == 0) {
                e0_serial = es;
                e0_parallel = ep;
            }
            const fi: f32 = @floatFromInt(i);
            const p = Position{ .v = math.Vec3.init(fi * 0.01, 0.0, -fi * 0.005) };
            const v = Velocity{ .v = math.Vec3.init(1.5, -0.25, 0.75) };
            try w_serial.set(es, p);
            try w_serial.set(es, v);
            try w_parallel.set(ep, p);
            try w_parallel.set(ep, v);
        }
        const spawn_ns = core.compat.elapsedNs(spawn_start, core.compat.now(io));

        // 1. Serial benchmark
        const serial_start = core.compat.now(io);
        for (0..frame_count) |_| {
            var view = w_serial.view2(Position, Velocity);
            while (view.next()) |item| {
                item.a.v = item.a.v.add(item.b.v.scale(dt));
            }
        }
        const serial_ns = core.compat.elapsedNs(serial_start, core.compat.now(io));

        // 2. Parallel benchmark via work-stealing JobSystem
        const parallel_start = core.compat.now(io);
        for (0..frame_count) |_| {
            try w_parallel.parallelForEach2(Position, Velocity, &jobs, 2048, dt, struct {
                fn step(step_dt: f32, _: ecs.Entity, pos: *Position, vel: *Velocity) void {
                    pos.v = pos.v.add(vel.v.scale(step_dt));
                }
            }.step);
        }
        const parallel_ns = core.compat.elapsedNs(parallel_start, core.compat.now(io));

        const serial_us = @as(f64, @floatFromInt(serial_ns)) / @as(f64, @floatFromInt(frame_count)) / 1000.0;
        const parallel_us = @as(f64, @floatFromInt(parallel_ns)) / @as(f64, @floatFromInt(frame_count)) / 1000.0;
        const speedup = serial_us / @max(parallel_us, 0.001);
        const total_updates: f64 = @floatFromInt(entity_count * frame_count);
        const eps_serial = total_updates / (@as(f64, @floatFromInt(@max(serial_ns, 1))) / 1_000_000_000.0);
        const eps_parallel = total_updates / (@as(f64, @floatFromInt(@max(parallel_ns, 1))) / 1_000_000_000.0);

        const p_serial = w_serial.get(Position, e0_serial).?.v;
        const p_parallel = w_parallel.get(Position, e0_parallel).?.v;
        if (@abs(p_serial.x - p_parallel.x) > 1e-3 or @abs(p_serial.y - p_parallel.y) > 1e-3) {
            return error.ParallelMismatch;
        }

        const jstats = jobs.stats();
        const mem_live = tracker.snapshot();

        try core.compat.printStdout(io, "Spawn time       : {d:.2} ms\n", .{@as(f64, @floatFromInt(spawn_ns)) / 1_000_000.0});
        try core.compat.printStdout(io, "Serial  ({d} fr) : {d:.2} us/frame ({d:.2}M entity updates/sec)\n", .{
            frame_count,
            serial_us,
            eps_serial / 1_000_000.0,
        });
        try core.compat.printStdout(io, "Parallel({d}w)   : {d:.2} us/frame ({d:.2}M entity updates/sec, {d:.2}x speedup)\n", .{
            jstats.worker_count,
            parallel_us,
            eps_parallel / 1_000_000.0,
            speedup,
        });
        try core.compat.printStdout(io, "JobSystem stats  : executed={d} stolen={d} local_pops={d}\n", .{
            jstats.jobs_executed,
            jstats.jobs_stolen,
            jstats.local_pops,
        });
        try core.compat.printStdout(io, "Entity[0] pos    : ({d:.2}, {d:.2}, {d:.2}) [parity verified]\n", .{ p_parallel.x, p_parallel.y, p_parallel.z });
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
