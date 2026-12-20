//! Cache-friendly Sparse-Set Component Storage (`ComponentStore(T)`).
//!
//! - `dense_values` & `dense_entities` remain tightly packed in contiguous memory
//!   for maximum L1/L2 cache locality and SIMD friendliness.
//! - Insert, lookup, and swap-remove are all O(1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const Entity = @import("entity.zig").Entity;

pub const empty_slot: u32 = std.math.maxInt(u32);

pub fn ComponentStore(comptime T: type) type {
    return struct {
        const Self = @This();

        sparse: std.ArrayList(u32) = .empty,
        dense_entities: std.ArrayList(Entity) = .empty,
        dense_values: std.ArrayList(T) = .empty,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.sparse.deinit(gpa);
            self.dense_entities.deinit(gpa);
            self.dense_values.deinit(gpa);
        }

        pub inline fn len(self: *const Self) usize {
            return self.dense_values.items.len;
        }

        pub inline fn entities(self: *const Self) []const Entity {
            return self.dense_entities.items;
        }

        pub inline fn values(self: *Self) []T {
            return self.dense_values.items;
        }

        pub inline fn valuesConst(self: *const Self) []const T {
            return self.dense_values.items;
        }

        pub inline fn has(self: *const Self, entity: Entity) bool {
            if (!entity.isValid()) return false;
            if (entity.index >= self.sparse.items.len) return false;
            const dense_idx = self.sparse.items[entity.index];
            if (dense_idx == empty_slot) return false;
            return self.dense_entities.items[dense_idx].eql(entity);
        }

        pub inline fn get(self: *Self, entity: Entity) ?*T {
            if (!entity.isValid()) return null;
            if (entity.index >= self.sparse.items.len) return null;
            const dense_idx = self.sparse.items[entity.index];
            if (dense_idx == empty_slot) return null;
            if (!self.dense_entities.items[dense_idx].eql(entity)) return null;
            return &self.dense_values.items[dense_idx];
        }

        pub inline fn getConst(self: *const Self, entity: Entity) ?*const T {
            if (!entity.isValid()) return null;
            if (entity.index >= self.sparse.items.len) return null;
            const dense_idx = self.sparse.items[entity.index];
            if (dense_idx == empty_slot) return null;
            if (!self.dense_entities.items[dense_idx].eql(entity)) return null;
            return &self.dense_values.items[dense_idx];
        }

        pub fn set(self: *Self, gpa: Allocator, entity: Entity, value: T) !void {
            if (!entity.isValid()) return error.InvalidEntity;
            if (entity.index >= self.sparse.items.len) {
                const old_len = self.sparse.items.len;
                const new_len = @as(usize, entity.index) + 1;
                try self.sparse.resize(gpa, new_len);
                @memset(self.sparse.items[old_len..new_len], empty_slot);
            }

            const existing_idx = self.sparse.items[entity.index];
            if (existing_idx != empty_slot) {
                if (!self.dense_entities.items[existing_idx].eql(entity)) {
                    return error.StaleEntity;
                }
                self.dense_values.items[existing_idx] = value;
                return;
            }

            const dense_idx: u32 = @intCast(self.dense_values.items.len);
            try self.dense_entities.append(gpa, entity);
            errdefer _ = self.dense_entities.pop();
            try self.dense_values.append(gpa, value);
            self.sparse.items[entity.index] = dense_idx;
        }

        pub fn remove(self: *Self, entity: Entity) bool {
            if (!self.has(entity)) return false;

            const dense_idx = self.sparse.items[entity.index];
            const last_idx: u32 = @intCast(self.dense_values.items.len - 1);

            if (dense_idx != last_idx) {
                const moved_entity = self.dense_entities.items[last_idx];
                self.dense_entities.items[dense_idx] = moved_entity;
                self.dense_values.items[dense_idx] = self.dense_values.items[last_idx];
                self.sparse.items[moved_entity.index] = dense_idx;
            }

            _ = self.dense_entities.pop();
            _ = self.dense_values.pop();
            self.sparse.items[entity.index] = empty_slot;
            return true;
        }

        /// Executes `func(ctx, entity, *T)` in parallel over disjoint dense slices via `JobSystem`.
        pub fn parallelForEach(
            self: *Self,
            jobs: *core.JobSystem,
            grain_size: usize,
            ctx: anytype,
            comptime func: fn (ctx: @TypeOf(ctx), entity: Entity, value: *T) void,
        ) !void {
            const ents = self.dense_entities.items;
            const vals = self.dense_values.items;
            if (ents.len == 0) return;

            const SliceCtx = struct {
                ents: []const Entity,
                vals: []T,
                user_ctx: @TypeOf(ctx),
            };
            var sctx: SliceCtx = .{ .ents = ents, .vals = vals, .user_ctx = ctx };
            try jobs.parallelFor(ents.len, grain_size, &sctx, struct {
                fn run(s: *SliceCtx, start: usize, end: usize) void {
                    for (start..end) |i| {
                        func(s.user_ctx, s.ents[i], &s.vals[i]);
                    }
                }
            }.run);
        }

        /// Const variant of `parallelForEach`.
        pub fn parallelForEachConst(
            self: *const Self,
            jobs: *core.JobSystem,
            grain_size: usize,
            ctx: anytype,
            comptime func: fn (ctx: @TypeOf(ctx), entity: Entity, value: *const T) void,
        ) !void {
            const ents = self.dense_entities.items;
            const vals = self.dense_values.items;
            if (ents.len == 0) return;

            const SliceCtx = struct {
                ents: []const Entity,
                vals: []const T,
                user_ctx: @TypeOf(ctx),
            };
            var sctx: SliceCtx = .{ .ents = ents, .vals = vals, .user_ctx = ctx };
            try jobs.parallelFor(ents.len, grain_size, &sctx, struct {
                fn run(s: *SliceCtx, start: usize, end: usize) void {
                    for (start..end) |i| {
                        func(s.user_ctx, s.ents[i], &s.vals[i]);
                    }
                }
            }.run);
        }
    };
}

test "ComponentStore maintains dense packing across swap-removes" {
    const Pos = struct { x: f32, y: f32 };
    var store: ComponentStore(Pos) = .{};
    defer store.deinit(std.testing.allocator);

    const e0: Entity = .{ .index = 0, .generation = 1 };
    const e1: Entity = .{ .index = 5, .generation = 1 };
    const e2: Entity = .{ .index = 2, .generation = 1 };

    try store.set(std.testing.allocator, e0, .{ .x = 1, .y = 2 });
    try store.set(std.testing.allocator, e1, .{ .x = 3, .y = 4 });
    try store.set(std.testing.allocator, e2, .{ .x = 5, .y = 6 });
    try std.testing.expectEqual(@as(usize, 3), store.len());

    try std.testing.expect(store.remove(e0));
    try std.testing.expect(!store.has(e0));
    try std.testing.expectEqual(@as(usize, 2), store.len());
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), store.get(e1).?.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), store.get(e2).?.x, 1e-6);
}

test "ComponentStore set rejects invalid and mismatched-generation entity handles" {
    const Pos = struct { x: f32, y: f32 };
    var store: ComponentStore(Pos) = .{};
    defer store.deinit(std.testing.allocator);

    try std.testing.expectError(error.InvalidEntity, store.set(std.testing.allocator, Entity.invalid, .{ .x = 0, .y = 0 }));

    const live: Entity = .{ .index = 3, .generation = 2 };
    const stale: Entity = .{ .index = 3, .generation = 1 };
    try store.set(std.testing.allocator, live, .{ .x = 42, .y = 99 });

    // Stale handle with matching index but different generation must NOT overwrite live entry!
    try std.testing.expectError(error.StaleEntity, store.set(std.testing.allocator, stale, .{ .x = -1, .y = -1 }));
    try std.testing.expectEqual(@as(usize, 1), store.len());
    try std.testing.expect(store.has(live));
    try std.testing.expect(!store.has(stale));
    try std.testing.expectApproxEqAbs(@as(f32, 42.0), store.get(live).?.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 99.0), store.get(live).?.y, 1e-6);

    // Updating with exact same generation still succeeds in-place.
    try store.set(std.testing.allocator, live, .{ .x = 7, .y = 8 });
    try std.testing.expectEqual(@as(usize, 1), store.len());
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), store.get(live).?.x, 1e-6);
}
