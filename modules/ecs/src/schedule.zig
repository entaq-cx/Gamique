//! Explicit deterministic system `Schedule` organized into frame stages.
//!
//! Sequential systems (`parallel_group = 0`) act as strict execution barriers.
//! Adjacent systems registered with the same non-zero `parallel_group` run
//! concurrently across `core.JobSystem` when `runStageWithJobs` is used.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const World = @import("world.zig").World;

pub const Stage = enum(usize) {
    pre_update = 0,
    fixed_update = 1,
    update = 2,
    post_update = 3,
    render_extract = 4,

    pub const count = @typeInfo(Stage).@"enum".field_names.len;
};

pub const SystemFn = *const fn (world: *World, user_ctx: ?*anyopaque, dt: f32) anyerror!void;

pub const SystemEntry = struct {
    name: []const u8,
    run: SystemFn,
    /// `0` = sequential barrier; `> 0` = concurrent batch with adjacent entries of same group.
    parallel_group: u16 = 0,
};

pub const Schedule = struct {
    stages: [Stage.count]std.ArrayList(SystemEntry) = @splat(.empty),

    pub fn deinit(self: *Schedule, gpa: Allocator) void {
        for (&self.stages) |*list| {
            list.deinit(gpa);
        }
    }

    pub fn addSystem(self: *Schedule, gpa: Allocator, stage: Stage, name: []const u8, func: SystemFn) !void {
        try self.stages[@backingInt(stage)].append(gpa, .{
            .name = name,
            .run = func,
            .parallel_group = 0,
        });
    }

    pub fn addParallelSystem(
        self: *Schedule,
        gpa: Allocator,
        stage: Stage,
        group_id: u16,
        name: []const u8,
        func: SystemFn,
    ) !void {
        std.debug.assert(group_id != 0);
        try self.stages[@backingInt(stage)].append(gpa, .{
            .name = name,
            .run = func,
            .parallel_group = group_id,
        });
    }

    fn executeOne(
        sys: SystemEntry,
        world: *World,
        user_ctx: ?*anyopaque,
        dt: f32,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !void {
        if (profiler != null and io != null and (core.profiler.enabled or core.tracy.enabled)) {
            const z = profiler.?.beginZoneDynamicSrc(io.?, sys.name, @src());
            defer z.end(io.?);
            try sys.run(world, user_ctx, dt);
        } else if (comptime core.tracy.enabled) {
            const tz = core.tracy.beginZoneDynamic(sys.name, @src(), 0);
            defer core.tracy.endZone(tz);
            try sys.run(world, user_ctx, dt);
        } else {
            try sys.run(world, user_ctx, dt);
        }
    }

    pub fn runStage(
        self: *const Schedule,
        stage: Stage,
        world: *World,
        user_ctx: ?*anyopaque,
        dt: f32,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !void {
        const list = self.stages[@backingInt(stage)].items;
        for (list) |sys| {
            try executeOne(sys, world, user_ctx, dt, profiler, io);
        }
    }

    pub fn runStageWithJobs(
        self: *const Schedule,
        stage: Stage,
        world: *World,
        user_ctx: ?*anyopaque,
        dt: f32,
        jobs: ?*core.JobSystem,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !void {
        const list = self.stages[@backingInt(stage)].items;
        const job_sys = jobs orelse {
            try self.runStage(stage, world, user_ctx, dt, profiler, io);
            return;
        };
        if (job_sys.workerCount() == 0) {
            try self.runStage(stage, world, user_ctx, dt, profiler, io);
            return;
        }

        const Task = struct {
            sys: SystemEntry,
            world: *World,
            user_ctx: ?*anyopaque,
            dt: f32,
            profiler: ?*core.Profiler,
            io: ?core.Io,
            err_lock: *std.atomic.Value(bool),
            first_err: *?anyerror,

            fn run(raw: ?*anyopaque) void {
                const t: *@This() = @ptrCast(@alignCast(raw.?));
                executeOne(t.sys, t.world, t.user_ctx, t.dt, t.profiler, t.io) catch |err| {
                    while (t.err_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                        std.atomic.spinLoopHint();
                    }
                    if (t.first_err.* == null) t.first_err.* = err;
                    t.err_lock.store(false, .release);
                };
            }
        };

        var i: usize = 0;
        while (i < list.len) {
            const grp = list[i].parallel_group;
            if (grp == 0) {
                try executeOne(list[i], world, user_ctx, dt, profiler, io);
                i += 1;
                continue;
            }

            var j = i + 1;
            while (j < list.len and list[j].parallel_group == grp) : (j += 1) {}
            const group_len = j - i;
            if (group_len == 1) {
                try executeOne(list[i], world, user_ctx, dt, profiler, io);
                i = j;
                continue;
            }

            var err_lock = std.atomic.Value(bool).init(false);
            var first_err: ?anyerror = null;

            var stack_tasks: [32]Task = undefined;
            var heap_tasks: ?[]Task = null;
            defer if (heap_tasks) |ht| world.gpa.free(ht);

            const tasks: []Task = if (group_len <= stack_tasks.len)
                stack_tasks[0..group_len]
            else blk: {
                const alloc_tasks = try world.gpa.alloc(Task, group_len);
                heap_tasks = alloc_tasks;
                break :blk alloc_tasks;
            };

            var counter = core.JobCounter.init(0);
            var submit_err: ?anyerror = null;
            for (1..group_len) |offset| {
                tasks[offset] = .{
                    .sys = list[i + offset],
                    .world = world,
                    .user_ctx = user_ctx,
                    .dt = dt,
                    .profiler = profiler,
                    .io = io,
                    .err_lock = &err_lock,
                    .first_err = &first_err,
                };
                job_sys.submit(.{
                    .func = Task.run,
                    .ctx = &tasks[offset],
                    .counter = &counter,
                }) catch |err| {
                    submit_err = err;
                    break;
                };
            }

            var inline_err: ?anyerror = null;
            if (submit_err == null) {
                executeOne(list[i], world, user_ctx, dt, profiler, io) catch |err| {
                    inline_err = err;
                };
            }
            job_sys.wait(&counter);

            if (submit_err) |err| return err;
            if (inline_err) |err| return err;
            if (first_err) |err| return err;
            i = j;
        }
    }
};

test "Schedule runs registered systems deterministically in stage order" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var schedule: Schedule = .{};
    defer schedule.deinit(std.testing.allocator);

    const State = struct { order: [2]u8 = .{ 0, 0 }, n: usize = 0 };
    var state: State = .{};

    const sysA = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            s.order[s.n] = 'A';
            s.n += 1;
        }
    }.run;
    const sysB = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            s.order[s.n] = 'B';
            s.n += 1;
        }
    }.run;

    try schedule.addSystem(std.testing.allocator, .update, "sys_a", sysA);
    try schedule.addSystem(std.testing.allocator, .update, "sys_b", sysB);
    try schedule.runStage(.update, &world, &state, 1.0 / 60.0, null, null);

    try std.testing.expectEqualSlices(u8, "AB", &state.order);
}

test "Schedule.runStageWithJobs runs parallel groups concurrently while enforcing sequential barriers" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var jobs = try core.JobSystem.init(std.testing.allocator, std.testing.io, .{ .worker_count = 4 });
    defer jobs.deinit();

    var prof = core.Profiler.init();
    prof.beginFrame();

    var schedule: Schedule = .{};
    defer schedule.deinit(std.testing.allocator);

    const State = struct {
        phase1_count: std.atomic.Value(u32) = .init(0),
        barrier_saw_all_phase1: bool = false,
        phase2_saw_barrier: std.atomic.Value(u32) = .init(0),
        barrier_done: std.atomic.Value(bool) = .init(false),
    };
    var state: State = .{};

    const p1A = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            _ = s.phase1_count.fetchAdd(1, .acq_rel);
        }
    }.run;
    const p1B = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            _ = s.phase1_count.fetchAdd(1, .acq_rel);
        }
    }.run;
    const barrierSys = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            s.barrier_saw_all_phase1 = (s.phase1_count.load(.acquire) == 2);
            s.barrier_done.store(true, .release);
        }
    }.run;
    const p2A = struct {
        fn run(_: *World, ctx: ?*anyopaque, _: f32) !void {
            const s: *State = @ptrCast(@alignCast(ctx.?));
            if (s.barrier_done.load(.acquire)) {
                _ = s.phase2_saw_barrier.fetchAdd(1, .acq_rel);
            }
        }
    }.run;

    try schedule.addParallelSystem(std.testing.allocator, .update, 1, "p1_a", p1A);
    try schedule.addParallelSystem(std.testing.allocator, .update, 1, "p1_b", p1B);
    try schedule.addSystem(std.testing.allocator, .update, "barrier", barrierSys);
    try schedule.addParallelSystem(std.testing.allocator, .update, 2, "p2_a", p2A);
    try schedule.addParallelSystem(std.testing.allocator, .update, 2, "p2_b", p2A);

    try schedule.runStageWithJobs(.update, &world, &state, 1.0 / 60.0, &jobs, &prof, std.testing.io);

    try std.testing.expectEqual(@as(u32, 2), state.phase1_count.load(.acquire));
    try std.testing.expect(state.barrier_saw_all_phase1);
    try std.testing.expectEqual(@as(u32, 2), state.phase2_saw_barrier.load(.acquire));
    if (core.profiler.enabled) {
        var zone_buf: [core.Profiler.max_zones]core.ZoneSample = undefined;
        try std.testing.expectEqual(@as(usize, 5), prof.snapshot(&zone_buf).len);
    }

    // Error propagation from a parallel system
    var err_sched: Schedule = .{};
    defer err_sched.deinit(std.testing.allocator);
    const failSys = struct {
        fn run(_: *World, _: ?*anyopaque, _: f32) !void {
            return error.SystemFailed;
        }
    }.run;
    try err_sched.addParallelSystem(std.testing.allocator, .update, 1, "ok", p1A);
    try err_sched.addParallelSystem(std.testing.allocator, .update, 1, "fail", failSys);
    try std.testing.expectError(error.SystemFailed, err_sched.runStageWithJobs(.update, &world, &state, 0.016, &jobs, null, null));
}
