//! Optional Sparse-Set ECS `World` with zero-allocation multi-component views.
//!
//! Direct access to dense component arrays (`world.store(T)`) is always available
//! when writing SIMD or parallel hot loops.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const Entity = @import("entity.zig").Entity;
const ComponentStore = @import("store.zig").ComponentStore;

/// Deterministic 64-bit FNV-1a hash used for stable type identity across reloads and binaries.
pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return if (h == 0) 1 else h;
}

/// Unique compile-time type identity backed by a stable 64-bit FNV-1a hash of
/// `T.reflect_name` (when declared on a container) or `@typeName(T)`.
pub inline fn typeId(comptime T: type) u64 {
    return comptime blk: {
        const info = @typeInfo(T);
        const name: []const u8 = if ((info == .@"struct" or info == .@"enum" or info == .@"union") and @hasDecl(T, "reflect_name"))
            T.reflect_name
        else
            @typeName(T);
        break :blk fnv1a64(name);
    };
}

const ErasedStore = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (*anyopaque, Allocator) void,
    remove_fn: *const fn (*anyopaque, Entity) bool,
};

pub const World = struct {
    gpa: Allocator,
    generations: std.ArrayList(u32) = .empty,
    alive: std.ArrayList(bool) = .empty,
    free_indices: std.ArrayList(u32) = .empty,
    live_entities: usize = 0,
    stores: std.AutoHashMapUnmanaged(u64, ErasedStore) = .empty,

    pub fn init(gpa: Allocator) World {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *World) void {
        var it = self.stores.valueIterator();
        while (it.next()) |erased| {
            erased.deinit_fn(erased.ptr, self.gpa);
        }
        self.stores.deinit(self.gpa);
        self.generations.deinit(self.gpa);
        self.alive.deinit(self.gpa);
        self.free_indices.deinit(self.gpa);
    }

    pub fn entityCount(self: *const World) usize {
        return self.live_entities;
    }

    pub fn spawn(self: *World) !Entity {
        if (self.free_indices.pop()) |idx| {
            self.alive.items[idx] = true;
            self.live_entities += 1;
            return .{ .index = idx, .generation = self.generations.items[idx] };
        }

        const idx: u32 = @intCast(self.generations.items.len);
        // Pre-reserve free-list slot so `despawn` can never drop a recycled index on OOM.
        try self.free_indices.ensureTotalCapacity(self.gpa, self.generations.items.len + 1);
        try self.generations.append(self.gpa, 1);
        errdefer _ = self.generations.pop();
        try self.alive.append(self.gpa, true);
        self.live_entities += 1;
        return .{ .index = idx, .generation = 1 };
    }

    pub fn isAlive(self: *const World, entity: Entity) bool {
        if (!entity.isValid()) return false;
        if (entity.index >= self.generations.items.len) return false;
        return self.alive.items[entity.index] and self.generations.items[entity.index] == entity.generation;
    }

    pub fn despawn(self: *World, entity: Entity) bool {
        if (!self.isAlive(entity)) return false;

        var it = self.stores.valueIterator();
        while (it.next()) |erased| {
            _ = erased.remove_fn(erased.ptr, entity);
        }

        self.alive.items[entity.index] = false;
        var next_gen = self.generations.items[entity.index] +% 1;
        if (next_gen == 0) next_gen = 1;
        self.generations.items[entity.index] = next_gen;
        self.live_entities -= 1;
        self.free_indices.appendAssumeCapacity(entity.index);
        return true;
    }

    /// Returns existing dense store for `T`, or `null` if no `T` has been added yet.
    pub fn store(self: *World, comptime T: type) ?*ComponentStore(T) {
        const erased = self.stores.get(typeId(T)) orelse return null;
        return @ptrCast(@alignCast(erased.ptr));
    }

    /// Returns existing read-only dense store for `T`, or `null` if no `T` has been added yet.
    pub fn storeConst(self: *const World, comptime T: type) ?*const ComponentStore(T) {
        const erased = self.stores.get(typeId(T)) orelse return null;
        return @ptrCast(@alignCast(erased.ptr));
    }

    /// Ensures a dense `ComponentStore(T)` exists and returns it.
    pub fn ensureStore(self: *World, comptime T: type) !*ComponentStore(T) {
        const id = typeId(T);
        if (self.stores.get(id)) |erased| {
            return @ptrCast(@alignCast(erased.ptr));
        }

        const StoreT = ComponentStore(T);
        const typed = try self.gpa.create(StoreT);
        errdefer self.gpa.destroy(typed);
        typed.* = .{};

        const Thunks = struct {
            fn deinitFn(ptr: *anyopaque, gpa: Allocator) void {
                const s: *StoreT = @ptrCast(@alignCast(ptr));
                s.deinit(gpa);
                gpa.destroy(s);
            }
            fn removeFn(ptr: *anyopaque, e: Entity) bool {
                const s: *StoreT = @ptrCast(@alignCast(ptr));
                return s.remove(e);
            }
        };

        try self.stores.put(self.gpa, id, .{
            .ptr = typed,
            .deinit_fn = Thunks.deinitFn,
            .remove_fn = Thunks.removeFn,
        });
        return typed;
    }

    /// Attaches or updates a component on a live entity.
    /// Returns `error.InvalidEntity` if `entity` is invalid or `error.StaleEntity` if not alive.
    pub fn set(self: *World, entity: Entity, component: anytype) !void {
        if (!entity.isValid()) return error.InvalidEntity;
        if (!self.isAlive(entity)) return error.StaleEntity;
        const T = @TypeOf(component);
        const s = try self.ensureStore(T);
        try s.set(self.gpa, entity, component);
    }

    pub fn get(self: *World, comptime T: type, entity: Entity) ?*T {
        if (!self.isAlive(entity)) return null;
        const s = self.store(T) orelse return null;
        return s.get(entity);
    }

    pub fn has(self: *const World, comptime T: type, entity: Entity) bool {
        if (!self.isAlive(entity)) return false;
        const s = self.storeConst(T) orelse return false;
        return s.getConst(entity) != null;
    }

    pub fn remove(self: *World, comptime T: type, entity: Entity) bool {
        if (!self.isAlive(entity)) return false;
        const s = self.store(T) orelse return false;
        return s.remove(entity);
    }

    /// Zero-allocation two-component query driving from the smaller dense array.
    pub fn view2(self: *World, comptime A: type, comptime B: type) View2(A, B) {
        const sa = self.store(A) orelse return .{ .a = null, .b = null, .drive_a = true };
        const sb = self.store(B) orelse return .{ .a = null, .b = null, .drive_a = true };
        return .{
            .a = sa,
            .b = sb,
            .drive_a = sa.len() <= sb.len(),
        };
    }

    /// Zero-allocation three-component query driving from the smallest dense array.
    pub fn view3(self: *World, comptime A: type, comptime B: type, comptime C: type) View3(A, B, C) {
        const sa = self.store(A) orelse return .{ .a = null, .b = null, .c = null, .driver = .a };
        const sb = self.store(B) orelse return .{ .a = null, .b = null, .c = null, .driver = .a };
        const sc = self.store(C) orelse return .{ .a = null, .b = null, .c = null, .driver = .a };
        const la = sa.len();
        const lb = sb.len();
        const lc = sc.len();
        const driver: View3(A, B, C).Driver = if (la <= lb and la <= lc)
            .a
        else if (lb <= lc)
            .b
        else
            .c;
        return .{ .a = sa, .b = sb, .c = sc, .driver = driver };
    }

    /// Parallel single-component iteration over disjoint dense entity slices via `JobSystem`.
    pub fn parallelForEach1(
        self: *World,
        comptime A: type,
        jobs: *core.JobSystem,
        grain_size: usize,
        ctx: anytype,
        comptime func: fn (ctx: @TypeOf(ctx), entity: Entity, a: *A) void,
    ) !void {
        const sa = self.store(A) orelse return;
        try sa.parallelForEach(jobs, grain_size, ctx, func);
    }

    /// Parallel two-component iteration driving from the smaller dense array.
    pub fn parallelForEach2(
        self: *World,
        comptime A: type,
        comptime B: type,
        jobs: *core.JobSystem,
        grain_size: usize,
        ctx: anytype,
        comptime func: fn (ctx: @TypeOf(ctx), entity: Entity, a: *A, b: *B) void,
    ) !void {
        const sa = self.store(A) orelse return;
        const sb = self.store(B) orelse return;
        const drive_a = sa.len() <= sb.len();
        const n = if (drive_a) sa.len() else sb.len();
        if (n == 0) return;

        const SliceCtx = struct {
            sa: *ComponentStore(A),
            sb: *ComponentStore(B),
            drive_a: bool,
            user_ctx: @TypeOf(ctx),
        };
        var sctx: SliceCtx = .{ .sa = sa, .sb = sb, .drive_a = drive_a, .user_ctx = ctx };
        try jobs.parallelFor(n, grain_size, &sctx, struct {
            fn run(s: *SliceCtx, start: usize, end: usize) void {
                if (s.drive_a) {
                    const ents = s.sa.entities();
                    const vals = s.sa.values();
                    for (start..end) |i| {
                        const e = ents[i];
                        if (s.sb.get(e)) |vb| {
                            func(s.user_ctx, e, &vals[i], vb);
                        }
                    }
                } else {
                    const ents = s.sb.entities();
                    const vals = s.sb.values();
                    for (start..end) |i| {
                        const e = ents[i];
                        if (s.sa.get(e)) |va| {
                            func(s.user_ctx, e, va, &vals[i]);
                        }
                    }
                }
            }
        }.run);
    }

    /// Parallel three-component iteration driving from the smallest dense array.
    pub fn parallelForEach3(
        self: *World,
        comptime A: type,
        comptime B: type,
        comptime C: type,
        jobs: *core.JobSystem,
        grain_size: usize,
        ctx: anytype,
        comptime func: fn (ctx: @TypeOf(ctx), entity: Entity, a: *A, b: *B, c: *C) void,
    ) !void {
        const sa = self.store(A) orelse return;
        const sb = self.store(B) orelse return;
        const sc = self.store(C) orelse return;
        const la = sa.len();
        const lb = sb.len();
        const lc = sc.len();
        const driver: View3(A, B, C).Driver = if (la <= lb and la <= lc)
            .a
        else if (lb <= lc)
            .b
        else
            .c;
        const n = @min(la, @min(lb, lc));
        if (n == 0) return;

        const SliceCtx = struct {
            sa: *ComponentStore(A),
            sb: *ComponentStore(B),
            sc: *ComponentStore(C),
            driver: View3(A, B, C).Driver,
            user_ctx: @TypeOf(ctx),
        };
        var sctx: SliceCtx = .{ .sa = sa, .sb = sb, .sc = sc, .driver = driver, .user_ctx = ctx };
        try jobs.parallelFor(n, grain_size, &sctx, struct {
            fn run(s: *SliceCtx, start: usize, end: usize) void {
                switch (s.driver) {
                    .a => {
                        const ents = s.sa.entities();
                        const vals = s.sa.values();
                        for (start..end) |i| {
                            const e = ents[i];
                            if (s.sb.get(e)) |vb| {
                                if (s.sc.get(e)) |vc| {
                                    func(s.user_ctx, e, &vals[i], vb, vc);
                                }
                            }
                        }
                    },
                    .b => {
                        const ents = s.sb.entities();
                        const vals = s.sb.values();
                        for (start..end) |i| {
                            const e = ents[i];
                            if (s.sa.get(e)) |va| {
                                if (s.sc.get(e)) |vc| {
                                    func(s.user_ctx, e, va, &vals[i], vc);
                                }
                            }
                        }
                    },
                    .c => {
                        const ents = s.sc.entities();
                        const vals = s.sc.values();
                        for (start..end) |i| {
                            const e = ents[i];
                            if (s.sa.get(e)) |va| {
                                if (s.sb.get(e)) |vb| {
                                    func(s.user_ctx, e, va, vb, &vals[i]);
                                }
                            }
                        }
                    },
                }
            }
        }.run);
    }
};

pub fn View2(comptime A: type, comptime B: type) type {
    return struct {
        const Self = @This();
        pub const Entry = struct { entity: Entity, a: *A, b: *B };

        a: ?*ComponentStore(A),
        b: ?*ComponentStore(B),
        drive_a: bool,
        cursor: usize = 0,

        pub fn next(self: *Self) ?Entry {
            const sa = self.a orelse return null;
            const sb = self.b orelse return null;

            if (self.drive_a) {
                const ents = sa.entities();
                const vals = sa.values();
                while (self.cursor < ents.len) {
                    const idx = self.cursor;
                    self.cursor += 1;
                    const e = ents[idx];
                    if (sb.get(e)) |vb| {
                        return .{ .entity = e, .a = &vals[idx], .b = vb };
                    }
                }
            } else {
                const ents = sb.entities();
                const vals = sb.values();
                while (self.cursor < ents.len) {
                    const idx = self.cursor;
                    self.cursor += 1;
                    const e = ents[idx];
                    if (sa.get(e)) |va| {
                        return .{ .entity = e, .a = va, .b = &vals[idx] };
                    }
                }
            }
            return null;
        }
    };
}

pub fn View3(comptime A: type, comptime B: type, comptime C: type) type {
    return struct {
        const Self = @This();
        pub const Driver = enum { a, b, c };
        pub const Entry = struct { entity: Entity, a: *A, b: *B, c: *C };

        a: ?*ComponentStore(A),
        b: ?*ComponentStore(B),
        c: ?*ComponentStore(C),
        driver: Driver,
        cursor: usize = 0,

        pub fn next(self: *Self) ?Entry {
            const sa = self.a orelse return null;
            const sb = self.b orelse return null;
            const sc = self.c orelse return null;

            switch (self.driver) {
                .a => {
                    const ents = sa.entities();
                    const vals = sa.values();
                    while (self.cursor < ents.len) {
                        const idx = self.cursor;
                        self.cursor += 1;
                        const e = ents[idx];
                        if (sb.get(e)) |vb| {
                            if (sc.get(e)) |vc| {
                                return .{ .entity = e, .a = &vals[idx], .b = vb, .c = vc };
                            }
                        }
                    }
                },
                .b => {
                    const ents = sb.entities();
                    const vals = sb.values();
                    while (self.cursor < ents.len) {
                        const idx = self.cursor;
                        self.cursor += 1;
                        const e = ents[idx];
                        if (sa.get(e)) |va| {
                            if (sc.get(e)) |vc| {
                                return .{ .entity = e, .a = va, .b = &vals[idx], .c = vc };
                            }
                        }
                    }
                },
                .c => {
                    const ents = sc.entities();
                    const vals = sc.values();
                    while (self.cursor < ents.len) {
                        const idx = self.cursor;
                        self.cursor += 1;
                        const e = ents[idx];
                        if (sa.get(e)) |va| {
                            if (sb.get(e)) |vb| {
                                return .{ .entity = e, .a = va, .b = vb, .c = &vals[idx] };
                            }
                        }
                    }
                },
            }
            return null;
        }
    };
}

test "World spawn, view2, despawn, and entity generation reuse" {
    const Pos = struct { x: f32, y: f32 };
    const Vel = struct { vx: f32, vy: f32 };

    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e1 = try world.spawn();
    const e2 = try world.spawn();
    const e3 = try world.spawn();

    try world.set(e1, Pos{ .x = 1, .y = 0 });
    try world.set(e1, Vel{ .vx = 2, .vy = 3 });
    try world.set(e2, Pos{ .x = 10, .y = 10 }); // no velocity
    try world.set(e3, Pos{ .x = 5, .y = 5 });
    try world.set(e3, Vel{ .vx = -1, .vy = 1 });

    var count: usize = 0;
    var view = world.view2(Pos, Vel);
    while (view.next()) |item| {
        item.a.x += item.b.vx;
        item.a.y += item.b.vy;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), world.get(Pos, e1).?.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), world.get(Pos, e2).?.x, 1e-6);

    try std.testing.expect(world.despawn(e1));
    try std.testing.expect(!world.isAlive(e1));
    try std.testing.expect(world.get(Pos, e1) == null);

    const e4 = try world.spawn();
    try std.testing.expectEqual(e1.index, e4.index);
    try std.testing.expect(e4.generation != e1.generation);
}

test "World set enforces entity validity and liveness at runtime across all optimize modes" {
    const Pos = struct { x: f32, y: f32 };
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    // 1. Invalid handle is rejected cleanly without creating stores.
    try std.testing.expectError(error.InvalidEntity, world.set(Entity.invalid, Pos{ .x = 1, .y = 2 }));
    try std.testing.expect(world.store(Pos) == null);

    // 2. Despawned handle is rejected before and after its index is recycled by a new entity.
    const old_ent = try world.spawn();
    try world.set(old_ent, Pos{ .x = 10, .y = 20 });
    try std.testing.expect(world.despawn(old_ent));

    try std.testing.expectError(error.StaleEntity, world.set(old_ent, Pos{ .x = 999, .y = 999 }));

    const new_ent = try world.spawn();
    try std.testing.expectEqual(old_ent.index, new_ent.index);
    try std.testing.expect(new_ent.generation != old_ent.generation);

    try world.set(new_ent, Pos{ .x = 50, .y = 60 });
    // Stale old_ent must NEVER overwrite live new_ent's component (even in ReleaseFast)!
    try std.testing.expectError(error.StaleEntity, world.set(old_ent, Pos{ .x = -100, .y = -200 }));
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), world.get(Pos, new_ent).?.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), world.get(Pos, new_ent).?.y, 1e-6);
    try std.testing.expect(world.get(Pos, old_ent) == null);
}

test "World parallelForEach1/2/3 matches serial view iteration across sparse components" {
    const Pos = struct { x: f32, y: f32 };
    const Vel = struct { vx: f32, vy: f32 };
    const Acc = struct { ax: f32, ay: f32 };

    const worker_counts = [_]u32{ 0, 4 };
    for (worker_counts) |wc| {
        var jobs = try core.JobSystem.init(std.testing.allocator, std.testing.io, .{ .worker_count = wc });
        defer jobs.deinit();

        var w_serial = World.init(std.testing.allocator);
        defer w_serial.deinit();
        var w_parallel = World.init(std.testing.allocator);
        defer w_parallel.deinit();

        var ents_s: [1000]Entity = undefined;
        var ents_p: [1000]Entity = undefined;
        for (0..1000) |i| {
            const es = try w_serial.spawn();
            const ep = try w_parallel.spawn();
            ents_s[i] = es;
            ents_p[i] = ep;

            const fi: f32 = @floatFromInt(i);
            try w_serial.set(es, Pos{ .x = fi, .y = -fi });
            try w_parallel.set(ep, Pos{ .x = fi, .y = -fi });

            if (i % 2 == 0) {
                try w_serial.set(es, Vel{ .vx = 1.5, .vy = 0.5 });
                try w_parallel.set(ep, Vel{ .vx = 1.5, .vy = 0.5 });
            }
            if (i % 3 == 0) {
                try w_serial.set(es, Acc{ .ax = 0.25, .ay = -0.125 });
                try w_parallel.set(ep, Acc{ .ax = 0.25, .ay = -0.125 });
            }
        }

        // 1-component pass
        const sa1 = w_serial.store(Pos).?;
        for (sa1.values()) |*p| {
            p.x += 1.0;
        }
        try w_parallel.parallelForEach1(Pos, &jobs, 64, {}, struct {
            fn step(_: void, _: Entity, p: *Pos) void {
                p.x += 1.0;
            }
        }.step);

        // 2-component pass
        var v2 = w_serial.view2(Pos, Vel);
        while (v2.next()) |item| {
            item.a.x += item.b.vx;
            item.a.y += item.b.vy;
        }
        try w_parallel.parallelForEach2(Pos, Vel, &jobs, 64, {}, struct {
            fn step(_: void, _: Entity, p: *Pos, v: *Vel) void {
                p.x += v.vx;
                p.y += v.vy;
            }
        }.step);

        // 3-component pass
        var v3 = w_serial.view3(Pos, Vel, Acc);
        while (v3.next()) |item| {
            item.a.x += item.c.ax;
            item.a.y += item.c.ay;
        }
        try w_parallel.parallelForEach3(Pos, Vel, Acc, &jobs, 64, {}, struct {
            fn step(_: void, _: Entity, p: *Pos, _: *Vel, a: *Acc) void {
                p.x += a.ax;
                p.y += a.ay;
            }
        }.step);

        for (0..1000) |i| {
            const ps = w_serial.get(Pos, ents_s[i]).?;
            const pp = w_parallel.get(Pos, ents_p[i]).?;
            try std.testing.expectApproxEqAbs(ps.x, pp.x, 1e-5);
            try std.testing.expectApproxEqAbs(ps.y, pp.y, 1e-5);
        }
    }
}

test "typeId uses deterministic FNV-1a hash and honors reflect_name override" {
    const Alpha = struct { a: u32 };
    const Beta = struct { b: u32 };
    const NamedA = struct {
        pub const reflect_name: []const u8 = "gamique.test.SharedName";
        v: u32,
    };
    const NamedB = struct {
        pub const reflect_name: []const u8 = "gamique.test.SharedName";
        v: f32,
    };

    try std.testing.expect(typeId(Alpha) != 0);
    try std.testing.expect(typeId(Alpha) != typeId(Beta));
    try std.testing.expectEqual(fnv1a64("gamique.test.SharedName"), typeId(NamedA));
    try std.testing.expectEqual(typeId(NamedA), typeId(NamedB));

    var w = World.init(std.testing.allocator);
    defer w.deinit();
    const e = try w.spawn();
    try std.testing.expect(!w.has(Alpha, e));
    try w.set(e, Alpha{ .a = 7 });
    try std.testing.expect(w.has(Alpha, e));
    try std.testing.expect(w.storeConst(Alpha) != null);
    try std.testing.expect(w.storeConst(Beta) == null);
}
