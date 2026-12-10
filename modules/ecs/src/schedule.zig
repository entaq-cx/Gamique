//! Explicit deterministic system `Schedule` organized into frame stages.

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
        });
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
            if (profiler != null and io != null and core.profiler.enabled) {
                const start = core.compat.now(io.?);
                try sys.run(world, user_ctx, dt);
                const end = core.compat.now(io.?);
                profiler.?.recordSample(sys.name, core.compat.elapsedNs(start, end));
            } else {
                try sys.run(world, user_ctx, dt);
            }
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
