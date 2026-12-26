//! Play-In-Editor (PIE) isolated session host:
//! `Editing -> Playing / Simulating -> Paused -> Step -> Ejected -> Stop`.
//! Deep-clones the author-time `ecs.World` via `scene.serializeSceneBinary` into an
//! isolated `pie_world` with fresh Physics2D/3D, AudioEngine, and TransformPropagator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const physics2d = @import("gamique_physics2d");
const physics3d = @import("gamique_physics3d");
const audio_mod = @import("gamique_audio");
const scene = @import("gamique_scene");

pub const PieState = enum(u8) {
    editing = 0,
    playing = 1,
    simulating = 2,
    paused = 3,
    ejected = 4,

    pub fn isRunning(self: PieState) bool {
        return self != .editing;
    }

    pub fn isStepping(self: PieState) bool {
        return self == .playing or self == .simulating or self == .ejected;
    }

    pub fn isEditorCameraActive(self: PieState) bool {
        return self == .editing or self == .simulating or self == .ejected;
    }
};

pub const PieSession = struct {
    gpa: Allocator,
    state: PieState = .editing,
    prev_run_state: PieState = .playing,
    tick_count: u64 = 0,
    elapsed_s: f64 = 0.0,

    // Isolated runtime resources (allocated only while state != .editing)
    pie_world: ?ecs.World = null,
    pie_prefabs: ?scene.PrefabManager = null,
    propagator: ?scene.TransformPropagator = null,
    phys2d: ?physics2d.World = null,
    phys3d: ?physics3d.World = null,
    audio_engine: ?audio_mod.AudioEngine = null,
    schedule: ecs.Schedule = .{},
    sync_ctx: ?scene.SceneSyncContext = null,

    pub fn init(gpa: Allocator) PieSession {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *PieSession) void {
        self.stop();
        self.schedule.deinit(self.gpa);
    }

    pub fn getActiveWorld(self: *PieSession, editor_world: *ecs.World) *ecs.World {
        if (self.pie_world) |*pw| return pw;
        return editor_world;
    }

    pub fn getActiveWorldConst(self: *const PieSession, editor_world: *const ecs.World) *const ecs.World {
        if (self.pie_world) |*pw| return pw;
        return editor_world;
    }

    fn startSession(
        self: *PieSession,
        target_state: PieState,
        editor_world: *const ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        editor_prefabs: ?*const scene.PrefabManager,
        io: core.Io,
        enable_audio: bool,
    ) !void {
        if (self.state != .editing) self.stop();

        // Deep-clone author-time world deterministically via cooked binary format
        const snapshot = try scene.serializeSceneBinary(self.gpa, editor_world, comp_reg, editor_prefabs, .{ .name = "PIE" });
        defer self.gpa.free(snapshot);

        var pw = ecs.World.init(self.gpa);
        errdefer pw.deinit();

        var p_mgr = scene.PrefabManager.init(self.gpa);
        errdefer p_mgr.deinit();

        _ = try scene.deserializeSceneBinary(self.gpa, snapshot, &pw, comp_reg, &p_mgr);

        var prop = scene.TransformPropagator.init(self.gpa);
        errdefer prop.deinit();
        try prop.propagate(&pw, null);

        var w2d = try physics2d.World.init(self.gpa, io, .{ .gravity = math.Vec2.init(0, -9.81) });
        errdefer w2d.deinit();

        var w3d = try physics3d.World.init(self.gpa, io, .{ .gravity = math.Vec3.init(0, -9.81, 0) });
        errdefer w3d.deinit();

        var ae: ?audio_mod.AudioEngine = null;
        errdefer if (ae) |*a| a.deinit();
        if (enable_audio) {
            ae = audio_mod.AudioEngine.init(self.gpa, io, .{}) catch null;
        }

        self.schedule.deinit(self.gpa);
        self.schedule = .{};
        try scene.registerSyncSchedule(&self.schedule, self.gpa);

        self.pie_world = pw;
        self.pie_prefabs = p_mgr;
        self.propagator = prop;
        self.phys2d = w2d;
        self.phys3d = w3d;
        self.audio_engine = ae;
        self.sync_ctx = .{
            .propagator = &self.propagator.?,
            .physics2d_world = &self.phys2d.?,
            .physics3d_world = &self.phys3d.?,
            .audio_engine = if (self.audio_engine != null) &self.audio_engine.? else null,
        };
        self.state = target_state;
        self.prev_run_state = target_state;
        self.tick_count = 0;
        self.elapsed_s = 0.0;
    }

    pub fn enterPlay(
        self: *PieSession,
        editor_world: *const ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        editor_prefabs: ?*const scene.PrefabManager,
        io: core.Io,
    ) !void {
        try self.startSession(.playing, editor_world, comp_reg, editor_prefabs, io, true);
    }

    pub fn enterSimulate(
        self: *PieSession,
        editor_world: *const ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        editor_prefabs: ?*const scene.PrefabManager,
        io: core.Io,
    ) !void {
        try self.startSession(.simulating, editor_world, comp_reg, editor_prefabs, io, false);
    }

    pub fn pause(self: *PieSession) void {
        if (self.state == .playing or self.state == .simulating or self.state == .ejected) {
            self.prev_run_state = self.state;
            self.state = .paused;
        }
    }

    pub fn resumePlay(self: *PieSession) void {
        if (self.state == .paused) {
            self.state = self.prev_run_state;
        }
    }

    pub fn togglePause(self: *PieSession) void {
        if (self.state == .paused) self.resumePlay() else self.pause();
    }

    pub fn eject(self: *PieSession) void {
        if (self.state == .playing) self.state = .ejected;
    }

    pub fn possess(self: *PieSession) void {
        if (self.state == .ejected) self.state = .playing;
    }

    fn bindSyncPointers(self: *PieSession, sc: *scene.SceneSyncContext) void {
        sc.propagator = &self.propagator.?;
        sc.physics2d_world = if (self.phys2d != null) &self.phys2d.? else null;
        sc.physics3d_world = if (self.phys3d != null) &self.phys3d.? else null;
        sc.audio_engine = if (self.audio_engine != null) &self.audio_engine.? else null;
    }

    /// Advances the isolated PIE simulation by one fixed tick (even when paused for single-step).
    pub fn stepFixed(self: *PieSession, fixed_dt: f32, jobs: ?*core.JobSystem) !void {
        if (self.pie_world == null) return;
        const pw = &self.pie_world.?;
        if (self.sync_ctx) |*sc| {
            self.bindSyncPointers(sc);
            sc.jobs = jobs;
            try self.schedule.runStage(.fixed_update, pw, sc, fixed_dt, null, null);
            if (self.phys2d) |*p2d| p2d.step(fixed_dt);
            if (self.phys3d) |*p3d| p3d.step(fixed_dt);
            try self.schedule.runStage(.post_update, pw, sc, fixed_dt, null, null);
        }
        self.tick_count += 1;
        self.elapsed_s += fixed_dt;
    }

    pub fn update(self: *PieSession, dt: f32, jobs: ?*core.JobSystem) !void {
        if (!self.state.isStepping()) return;
        try self.stepFixed(std.math.clamp(dt, 0.0, 0.05), jobs);
    }

    pub fn stop(self: *PieSession) void {
        if (self.sync_ctx) |*sc| {
            if (self.propagator != null) self.bindSyncPointers(sc);
            sc.deinit();
            self.sync_ctx = null;
        }
        if (self.audio_engine) |*ae| {
            ae.deinit();
            self.audio_engine = null;
        }
        if (self.phys3d) |*p3d| {
            p3d.deinit();
            self.phys3d = null;
        }
        if (self.phys2d) |*p2d| {
            p2d.deinit();
            self.phys2d = null;
        }
        if (self.propagator) |*prop| {
            prop.deinit();
            self.propagator = null;
        }
        if (self.pie_prefabs) |*pm| {
            pm.deinit();
            self.pie_prefabs = null;
        }
        if (self.pie_world) |*pw| {
            pw.deinit();
            self.pie_world = null;
        }
        self.state = .editing;
        self.tick_count = 0;
        self.elapsed_s = 0.0;
    }
};

test "PIE session isolates world mutations and restores exact author-time scene on stop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const reflect = @import("gamique_reflect");

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var editor_world = ecs.World.init(gpa);
    defer editor_world.deinit();

    const e = try editor_world.spawn();
    try editor_world.set(e, scene.UuidComponent{ .value = scene.Uuid.fromSeed(77) });
    try editor_world.set(e, scene.Name.fromSlice("FallingBox"));
    try editor_world.set(e, math.Transform3D{ .position = math.Vec3.init(0, 10, 0) });
    try editor_world.set(e, scene.RigidBody3D{ .motion_type = .dynamic });
    try editor_world.set(e, scene.Collider3D{ .shape = .box });

    const before_bytes = try scene.serializeSceneBinary(gpa, &editor_world, &creg, null, .{ .name = "Test" });
    defer gpa.free(before_bytes);

    var pie = PieSession.init(gpa);
    defer pie.deinit();

    try pie.enterPlay(&editor_world, &creg, null, io);
    try std.testing.expectEqual(PieState.playing, pie.state);

    // Mutate PIE world: step physics + spawn extra enemy
    for (0..10) |_| try pie.stepFixed(1.0 / 60.0, null);
    const spawned_pie = try pie.pie_world.?.spawn();
    try pie.pie_world.?.set(spawned_pie, scene.Name.fromSlice("RuntimeEnemy"));
    try std.testing.expectEqual(@as(usize, 2), pie.pie_world.?.entityCount());
    try std.testing.expectEqual(@as(usize, 1), editor_world.entityCount());

    // Pause / step / eject / possess transitions
    pie.pause();
    try std.testing.expectEqual(PieState.paused, pie.state);
    try pie.update(1.0 / 60.0, null); // no-op while paused
    try std.testing.expectEqual(@as(u64, 10), pie.tick_count);
    pie.resumePlay();
    pie.eject();
    try std.testing.expectEqual(PieState.ejected, pie.state);
    try std.testing.expect(pie.state.isEditorCameraActive());
    pie.possess();
    try std.testing.expectEqual(PieState.playing, pie.state);

    // Stop restores untouched author-time scene byte-identically
    pie.stop();
    try std.testing.expectEqual(PieState.editing, pie.state);
    const after_bytes = try scene.serializeSceneBinary(gpa, &editor_world, &creg, null, .{ .name = "Test" });
    defer gpa.free(after_bytes);
    try std.testing.expectEqualSlices(u8, before_bytes, after_bytes);
}

test "PieSession remains safe when moved by value while running" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const reflect = @import("gamique_reflect");

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var editor_world = ecs.World.init(gpa);
    defer editor_world.deinit();
    const e = try editor_world.spawn();
    try editor_world.set(e, math.Transform3D{ .position = math.Vec3.init(0, 5, 0) });
    try editor_world.set(e, scene.RigidBody3D{ .motion_type = .dynamic });
    try editor_world.set(e, scene.Collider3D{ .shape = .box });

    var original = PieSession.init(gpa);
    try original.enterPlay(&editor_world, &creg, null, io);
    try original.stepFixed(1.0 / 60.0, null);

    // Move live PieSession to a distinct stack slot; stepping & stopping must not touch dangling pointers.
    var moved = original;
    original = PieSession.init(gpa);
    defer moved.deinit();
    try moved.stepFixed(1.0 / 60.0, null);
    try std.testing.expectEqual(@as(u64, 2), moved.tick_count);
    moved.stop();
    try std.testing.expectEqual(PieState.editing, moved.state);
}
