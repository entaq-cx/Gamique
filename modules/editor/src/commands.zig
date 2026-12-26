//! Transactional Undo/Redo (`CommandHistory`) with continuous drag coalescing,
//! atomic `CompoundCommand` transactions, built-in scene mutation commands, and
//! fuzzy-searchable `CommandRegistry` + `.zon` keymap persistence.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const scene = @import("gamique_scene");
const platform = @import("gamique_platform");

/// Target environment for executing/undoing editor commands.
/// Decoupled from the full `EditorContext` so services & tests stay modular.
pub const CommandTarget = struct {
    world: *ecs.World,
    comp_reg: *const scene.ComponentRegistry,
    prefab_mgr: ?*scene.PrefabManager = null,
    user_ctx: ?*anyopaque = null,
};

pub const CommandVTable = struct {
    execute: *const fn (self: *anyopaque, target: *CommandTarget) anyerror!void,
    undo: *const fn (self: *anyopaque, target: *CommandTarget) anyerror!void,
    can_merge: ?*const fn (self: *const anyopaque, newer: *const anyopaque) bool = null,
    merge: ?*const fn (self: *anyopaque, newer: *const anyopaque) bool = null,
    deinit: *const fn (self: *anyopaque, gpa: Allocator) void,
    label: *const fn (self: *const anyopaque) []const u8,
};

pub const CommandBox = struct {
    ptr: *anyopaque,
    vtable: *const CommandVTable,
    merge_key: u64 = 0,
    timestamp_ns: u64 = 0,
    type_tag: u64 = 0,

    pub fn execute(self: *CommandBox, target: *CommandTarget) !void {
        try self.vtable.execute(self.ptr, target);
    }

    pub fn undo(self: *CommandBox, target: *CommandTarget) !void {
        try self.vtable.undo(self.ptr, target);
    }

    pub fn label(self: *const CommandBox) []const u8 {
        return self.vtable.label(self.ptr);
    }

    pub fn deinit(self: *CommandBox, gpa: Allocator) void {
        self.vtable.deinit(self.ptr, gpa);
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: SetComponentBytesCommand (coalescing enabled)
// ---------------------------------------------------------------------------

pub const SetComponentBytesCommand = struct {
    pub const tag: u64 = 0x5E7C_049B_0000_0001;

    entity: ecs.Entity,
    type_hash: reflect.TypeHash,
    old_bytes: []u8,
    new_bytes: []u8,
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,
    gpa: Allocator,

    pub fn create(
        gpa: Allocator,
        entity: ecs.Entity,
        type_hash: reflect.TypeHash,
        old_bytes: []const u8,
        new_bytes: []const u8,
        lbl: []const u8,
        merge_key: u64,
        timestamp_ns: u64,
    ) !CommandBox {
        const self = try gpa.create(SetComponentBytesCommand);
        errdefer gpa.destroy(self);
        const ob = try gpa.dupe(u8, old_bytes);
        errdefer gpa.free(ob);
        const nb = try gpa.dupe(u8, new_bytes);
        errdefer gpa.free(nb);

        self.* = .{
            .entity = entity,
            .type_hash = type_hash,
            .old_bytes = ob,
            .new_bytes = nb,
            .gpa = gpa,
        };
        const n = @min(lbl.len, self.label_buf.len);
        if (n > 0) @memcpy(self.label_buf[0..n], lbl[0..n]);
        self.label_len = @intCast(n);

        return .{
            .ptr = self,
            .vtable = &vtable,
            .merge_key = merge_key,
            .timestamp_ns = timestamp_ns,
            .type_tag = tag,
        };
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .can_merge = canMergeFn,
        .merge = mergeFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn refreshPrefabOverrides(target: *CommandTarget, entity: ecs.Entity) void {
        if (target.prefab_mgr) |pm| {
            if (target.world.storeConst(scene.PrefabLink)) |pl_store| {
                if (pl_store.getConst(entity)) |pl| {
                    _ = pm.captureOverridesFromWorld(target.world, target.comp_reg, pl.root_instance_id) catch {};
                }
            }
        }
    }

    fn execFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        const ad = target.comp_reg.adapter(self.type_hash) orelse return error.UnknownComponent;
        if (!target.world.isAlive(self.entity)) return error.EntityNotAlive;
        try ad.set_bytes_fn(target.world, self.entity, self.new_bytes);
        refreshPrefabOverrides(target, self.entity);
    }

    fn undoFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        const ad = target.comp_reg.adapter(self.type_hash) orelse return error.UnknownComponent;
        if (!target.world.isAlive(self.entity)) return error.EntityNotAlive;
        try ad.set_bytes_fn(target.world, self.entity, self.old_bytes);
        refreshPrefabOverrides(target, self.entity);
    }

    fn canMergeFn(raw: *const anyopaque, newer_raw: *const anyopaque) bool {
        const self: *const SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        const newer: *const SetComponentBytesCommand = @ptrCast(@alignCast(newer_raw));
        return self.entity.eql(newer.entity) and
            self.type_hash.eql(newer.type_hash) and
            self.new_bytes.len == newer.new_bytes.len;
    }

    fn mergeFn(raw: *anyopaque, newer_raw: *const anyopaque) bool {
        if (!canMergeFn(raw, newer_raw)) return false;
        const self: *SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        const newer: *const SetComponentBytesCommand = @ptrCast(@alignCast(newer_raw));
        @memcpy(self.new_bytes, newer.new_bytes);
        return true;
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        gpa.free(self.old_bytes);
        gpa.free(self.new_bytes);
        gpa.destroy(self);
    }

    fn labelFn(raw: *const anyopaque) []const u8 {
        const self: *const SetComponentBytesCommand = @ptrCast(@alignCast(raw));
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: AddRemoveComponentCommand
// ---------------------------------------------------------------------------

pub const AddRemoveComponentCommand = struct {
    pub const tag: u64 = 0xADDE_C049_0000_0002;

    entity: ecs.Entity,
    type_hash: reflect.TypeHash,
    bytes: []u8,
    is_add: bool,
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn create(
        gpa: Allocator,
        entity: ecs.Entity,
        type_hash: reflect.TypeHash,
        bytes: []const u8,
        is_add: bool,
        lbl: []const u8,
    ) !CommandBox {
        const self = try gpa.create(AddRemoveComponentCommand);
        errdefer gpa.destroy(self);
        const copy = try gpa.dupe(u8, bytes);
        errdefer gpa.free(copy);
        self.* = .{
            .entity = entity,
            .type_hash = type_hash,
            .bytes = copy,
            .is_add = is_add,
        };
        const n = @min(lbl.len, self.label_buf.len);
        if (n > 0) @memcpy(self.label_buf[0..n], lbl[0..n]);
        self.label_len = @intCast(n);
        return .{ .ptr = self, .vtable = &vtable, .type_tag = tag };
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn execFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *AddRemoveComponentCommand = @ptrCast(@alignCast(raw));
        const ad = target.comp_reg.adapter(self.type_hash) orelse return error.UnknownComponent;
        if (!target.world.isAlive(self.entity)) return error.EntityNotAlive;
        if (self.is_add) {
            try ad.set_bytes_fn(target.world, self.entity, self.bytes);
        } else {
            _ = ad.remove_fn(target.world, self.entity);
        }
    }

    fn undoFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *AddRemoveComponentCommand = @ptrCast(@alignCast(raw));
        const ad = target.comp_reg.adapter(self.type_hash) orelse return error.UnknownComponent;
        if (!target.world.isAlive(self.entity)) return error.EntityNotAlive;
        if (self.is_add) {
            _ = ad.remove_fn(target.world, self.entity);
        } else {
            try ad.set_bytes_fn(target.world, self.entity, self.bytes);
        }
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *AddRemoveComponentCommand = @ptrCast(@alignCast(raw));
        gpa.free(self.bytes);
        gpa.destroy(self);
    }

    fn labelFn(raw: *const anyopaque) []const u8 {
        const self: *const AddRemoveComponentCommand = @ptrCast(@alignCast(raw));
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: ReparentEntityCommand
// ---------------------------------------------------------------------------

pub const ReparentEntityCommand = struct {
    pub const tag: u64 = 0x9E9A_4E77_0000_0003;

    entity: ecs.Entity,
    old_parent: ecs.Entity,
    new_parent: ecs.Entity,

    pub fn create(
        gpa: Allocator,
        entity: ecs.Entity,
        old_parent: ecs.Entity,
        new_parent: ecs.Entity,
    ) !CommandBox {
        const self = try gpa.create(ReparentEntityCommand);
        self.* = .{
            .entity = entity,
            .old_parent = old_parent,
            .new_parent = new_parent,
        };
        return .{ .ptr = self, .vtable = &vtable, .type_tag = tag };
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn applyParent(world: *ecs.World, child: ecs.Entity, parent: ecs.Entity) !void {
        if (!world.isAlive(child)) return error.EntityNotAlive;
        if (parent.isValid() and world.isAlive(parent)) {
            try scene.setParent(world, child, parent);
        } else {
            try scene.detachParent(world, child);
        }
    }

    fn execFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *ReparentEntityCommand = @ptrCast(@alignCast(raw));
        try applyParent(target.world, self.entity, self.new_parent);
    }

    fn undoFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *ReparentEntityCommand = @ptrCast(@alignCast(raw));
        try applyParent(target.world, self.entity, self.old_parent);
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *ReparentEntityCommand = @ptrCast(@alignCast(raw));
        gpa.destroy(self);
    }

    fn labelFn(_: *const anyopaque) []const u8 {
        return "Reparent Entity";
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: SpawnEntityCommand (undoable entity creation)
// ---------------------------------------------------------------------------

pub const SpawnEntityCommand = struct {
    pub const tag: u64 = 0x59AA_1E77_0000_0005;

    pub const ComponentInit = struct {
        type_hash: reflect.TypeHash,
        bytes: []const u8,
    };

    const OwnedComp = struct {
        type_hash: reflect.TypeHash,
        bytes: []u8,
    };

    spawned_entity: ecs.Entity = .invalid,
    comps: []OwnedComp,
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn create(
        gpa: Allocator,
        comps_in: []const ComponentInit,
        lbl: []const u8,
    ) !CommandBox {
        const self = try gpa.create(SpawnEntityCommand);
        errdefer gpa.destroy(self);

        const owned = try gpa.alloc(OwnedComp, comps_in.len);
        var filled: usize = 0;
        errdefer {
            for (owned[0..filled]) |c| gpa.free(c.bytes);
            gpa.free(owned);
        }
        for (comps_in, 0..) |ci, i| {
            owned[i] = .{
                .type_hash = ci.type_hash,
                .bytes = try gpa.dupe(u8, ci.bytes),
            };
            filled += 1;
        }

        self.* = .{ .comps = owned };
        const n = @min(lbl.len, self.label_buf.len);
        if (n > 0) @memcpy(self.label_buf[0..n], lbl[0..n]);
        self.label_len = @intCast(n);
        return .{ .ptr = self, .vtable = &vtable, .type_tag = tag };
    }

    pub fn entityFromBox(cmd: CommandBox) ecs.Entity {
        if (cmd.type_tag != tag) return .invalid;
        const self: *const SpawnEntityCommand = @ptrCast(@alignCast(cmd.ptr));
        return self.spawned_entity;
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn execFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *SpawnEntityCommand = @ptrCast(@alignCast(raw));
        const e = try target.world.spawn();
        errdefer _ = target.world.despawn(e);
        for (self.comps) |c| {
            const ad = target.comp_reg.adapter(c.type_hash) orelse return error.UnknownComponent;
            try ad.set_bytes_fn(target.world, e, c.bytes);
        }
        self.spawned_entity = e;
    }

    fn undoFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *SpawnEntityCommand = @ptrCast(@alignCast(raw));
        if (self.spawned_entity.isValid() and target.world.isAlive(self.spawned_entity)) {
            scene.detachParent(target.world, self.spawned_entity) catch {};
            _ = target.world.despawn(self.spawned_entity);
        }
        self.spawned_entity = .invalid;
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *SpawnEntityCommand = @ptrCast(@alignCast(raw));
        for (self.comps) |c| gpa.free(c.bytes);
        gpa.free(self.comps);
        gpa.destroy(self);
    }

    fn labelFn(raw: *const anyopaque) []const u8 {
        const self: *const SpawnEntityCommand = @ptrCast(@alignCast(raw));
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: DocSnapshotCommand (document-editor undo/redo snapshots)
// ---------------------------------------------------------------------------

pub const DocSnapshotCommand = struct {
    pub const tag: u32 = 5;
    pub const ApplyFn = *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void;

    ctx: *anyopaque,
    apply_fn: ApplyFn,
    old_bytes: []u8,
    new_bytes: []u8,
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn create(
        gpa: Allocator,
        ctx: *anyopaque,
        apply_fn: ApplyFn,
        old_bytes: []const u8,
        new_bytes: []const u8,
        lbl: []const u8,
        merge_key: u64,
        timestamp_ns: u64,
    ) !CommandBox {
        const self = try gpa.create(DocSnapshotCommand);
        errdefer gpa.destroy(self);
        const ob = try gpa.dupe(u8, old_bytes);
        errdefer gpa.free(ob);
        const nb = try gpa.dupe(u8, new_bytes);
        errdefer gpa.free(nb);
        self.* = .{
            .ctx = ctx,
            .apply_fn = apply_fn,
            .old_bytes = ob,
            .new_bytes = nb,
        };
        const n = @min(lbl.len, self.label_buf.len);
        if (n > 0) @memcpy(self.label_buf[0..n], lbl[0..n]);
        self.label_len = @intCast(n);
        return .{
            .ptr = self,
            .vtable = &vtable,
            .merge_key = merge_key,
            .timestamp_ns = timestamp_ns,
            .type_tag = tag,
        };
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .merge = mergeFn,
        .can_merge = canMergeFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn execFn(raw: *anyopaque, _: *CommandTarget) anyerror!void {
        const self: *DocSnapshotCommand = @ptrCast(@alignCast(raw));
        try self.apply_fn(self.ctx, self.new_bytes);
    }

    fn undoFn(raw: *anyopaque, _: *CommandTarget) anyerror!void {
        const self: *DocSnapshotCommand = @ptrCast(@alignCast(raw));
        try self.apply_fn(self.ctx, self.old_bytes);
    }

    fn canMergeFn(raw_a: *const anyopaque, raw_b: *const anyopaque) bool {
        const a: *const DocSnapshotCommand = @ptrCast(@alignCast(raw_a));
        const b: *const DocSnapshotCommand = @ptrCast(@alignCast(raw_b));
        return a.ctx == b.ctx and a.apply_fn == b.apply_fn;
    }

    fn mergeFn(raw_a: *anyopaque, raw_b: *const anyopaque) bool {
        if (!canMergeFn(raw_a, raw_b)) return false;
        const a: *DocSnapshotCommand = @ptrCast(@alignCast(raw_a));
        const b: *const DocSnapshotCommand = @ptrCast(@alignCast(raw_b));
        if (a.new_bytes.len != b.new_bytes.len) return false;
        @memcpy(a.new_bytes, b.new_bytes);
        return true;
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *DocSnapshotCommand = @ptrCast(@alignCast(raw));
        gpa.free(self.old_bytes);
        gpa.free(self.new_bytes);
        gpa.destroy(self);
    }

    fn labelFn(raw: *const anyopaque) []const u8 {
        const self: *const DocSnapshotCommand = @ptrCast(@alignCast(raw));
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------
// Built-in Command: CompoundCommand (atomic multi-command transaction)
// ---------------------------------------------------------------------------

pub const CompoundCommand = struct {
    pub const tag: u64 = 0xC049_001D_0000_0004;

    children: std.ArrayList(CommandBox) = .empty,
    label_buf: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn create(gpa: Allocator, lbl: []const u8) !*CompoundCommand {
        const self = try gpa.create(CompoundCommand);
        self.* = .{};
        const n = @min(lbl.len, self.label_buf.len);
        if (n > 0) @memcpy(self.label_buf[0..n], lbl[0..n]);
        self.label_len = @intCast(n);
        return self;
    }

    pub fn intoBox(self: *CompoundCommand, merge_key: u64, timestamp_ns: u64) CommandBox {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .merge_key = merge_key,
            .timestamp_ns = timestamp_ns,
            .type_tag = tag,
        };
    }

    const vtable: CommandVTable = .{
        .execute = execFn,
        .undo = undoFn,
        .can_merge = canMergeFn,
        .merge = mergeFn,
        .deinit = deinitFn,
        .label = labelFn,
    };

    fn execFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *CompoundCommand = @ptrCast(@alignCast(raw));
        var executed: usize = 0;
        for (self.children.items) |*c| {
            c.execute(target) catch |err| {
                // Roll back previously executed children in reverse order.
                while (executed > 0) {
                    executed -= 1;
                    self.children.items[executed].undo(target) catch {};
                }
                return err;
            };
            executed += 1;
        }
    }

    fn undoFn(raw: *anyopaque, target: *CommandTarget) anyerror!void {
        const self: *CompoundCommand = @ptrCast(@alignCast(raw));
        var i = self.children.items.len;
        while (i > 0) {
            i -= 1;
            try self.children.items[i].undo(target);
        }
    }

    fn canMergeFn(raw: *const anyopaque, newer_raw: *const anyopaque) bool {
        const self: *const CompoundCommand = @ptrCast(@alignCast(raw));
        const newer: *const CompoundCommand = @ptrCast(@alignCast(newer_raw));
        if (self.children.items.len != newer.children.items.len) return false;
        for (self.children.items, newer.children.items) |*a, *b| {
            if (a.type_tag != b.type_tag or a.vtable.merge == null) return false;
            if (a.vtable.can_merge) |cm| {
                if (!cm(a.ptr, b.ptr)) return false;
            } else {
                return false;
            }
        }
        return true;
    }

    fn mergeFn(raw: *anyopaque, newer_raw: *const anyopaque) bool {
        if (!canMergeFn(raw, newer_raw)) return false;
        const self: *CompoundCommand = @ptrCast(@alignCast(raw));
        const newer: *const CompoundCommand = @ptrCast(@alignCast(newer_raw));
        for (self.children.items, newer.children.items) |*a, *b| {
            _ = a.vtable.merge.?(a.ptr, b.ptr);
        }
        return true;
    }

    fn deinitFn(raw: *anyopaque, gpa: Allocator) void {
        const self: *CompoundCommand = @ptrCast(@alignCast(raw));
        for (self.children.items) |*c| c.deinit(gpa);
        self.children.deinit(gpa);
        gpa.destroy(self);
    }

    fn labelFn(raw: *const anyopaque) []const u8 {
        const self: *const CompoundCommand = @ptrCast(@alignCast(raw));
        return self.label_buf[0..self.label_len];
    }
};

// ---------------------------------------------------------------------------
// CommandHistory
// ---------------------------------------------------------------------------

pub const CommandHistory = struct {
    pub const default_coalesce_window_ns: u64 = 400_000_000; // 400ms

    gpa: Allocator,
    undo_stack: std.ArrayList(CommandBox) = .empty,
    redo_stack: std.ArrayList(CommandBox) = .empty,
    max_depth: usize = 256,
    coalesce_window_ns: u64 = default_coalesce_window_ns,

    current_revision: u64 = 0,
    saved_revision: u64 = 0,
    /// Stack depth corresponding to the last saved state, or `null` when that
    /// state was invalidated by branching, coalescing, or history eviction.
    saved_depth: ?usize = 0,
    active_tx: ?*CompoundCommand = null,
    active_tx_merge_key: u64 = 0,
    active_tx_timestamp_ns: u64 = 0,

    pub fn init(gpa: Allocator) CommandHistory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *CommandHistory) void {
        if (self.active_tx) |tx| {
            CompoundCommand.deinitFn(tx, self.gpa);
            self.active_tx = null;
        }
        self.clear();
        self.undo_stack.deinit(self.gpa);
        self.redo_stack.deinit(self.gpa);
    }

    pub fn clear(self: *CommandHistory) void {
        if (self.active_tx) |tx| {
            CompoundCommand.deinitFn(tx, self.gpa);
            self.active_tx = null;
        }
        for (self.undo_stack.items) |*c| c.deinit(self.gpa);
        self.undo_stack.clearRetainingCapacity();
        for (self.redo_stack.items) |*c| c.deinit(self.gpa);
        self.redo_stack.clearRetainingCapacity();
        if (self.saved_depth != null and self.saved_depth.? != 0) {
            self.saved_depth = null;
        }
    }

    pub inline fn canUndo(self: *const CommandHistory) bool {
        return self.undo_stack.items.len > 0;
    }

    pub inline fn canRedo(self: *const CommandHistory) bool {
        return self.redo_stack.items.len > 0;
    }

    pub inline fn undoCount(self: *const CommandHistory) usize {
        return self.undo_stack.items.len;
    }

    pub inline fn redoCount(self: *const CommandHistory) usize {
        return self.redo_stack.items.len;
    }

    pub inline fn isDirty(self: *const CommandHistory) bool {
        return self.saved_depth == null or self.saved_depth.? != self.undo_stack.items.len;
    }

    pub fn markSaved(self: *CommandHistory) void {
        self.saved_revision = self.current_revision;
        self.saved_depth = self.undo_stack.items.len;
    }

    pub fn beginTransaction(self: *CommandHistory, lbl: []const u8, merge_key: u64, timestamp_ns: u64) !void {
        if (self.active_tx != null) return error.TransactionAlreadyActive;
        self.active_tx = try CompoundCommand.create(self.gpa, lbl);
        self.active_tx_merge_key = merge_key;
        self.active_tx_timestamp_ns = timestamp_ns;
    }

    pub fn commitTransaction(self: *CommandHistory) !void {
        const tx = self.active_tx orelse return error.NoActiveTransaction;
        self.active_tx = null;
        if (tx.children.items.len == 0) {
            CompoundCommand.deinitFn(tx, self.gpa);
            return;
        }
        var box = tx.intoBox(self.active_tx_merge_key, self.active_tx_timestamp_ns);
        errdefer box.deinit(self.gpa);
        try self.pushCommitted(box);
    }

    pub fn cancelTransaction(self: *CommandHistory, target: *CommandTarget) void {
        const tx = self.active_tx orelse return;
        self.active_tx = null;
        CompoundCommand.undoFn(tx, target) catch {};
        CompoundCommand.deinitFn(tx, self.gpa);
    }

    /// Executes `cmd` and pushes it onto the undo stack (or merges with the top
    /// command when `merge_key` matches within `coalesce_window_ns`).
    pub fn execute(self: *CommandHistory, cmd_in: CommandBox, target: *CommandTarget) !void {
        var cmd = cmd_in;
        errdefer cmd.deinit(self.gpa);
        try cmd.execute(target);

        if (self.active_tx) |tx| {
            try tx.children.append(self.gpa, cmd);
            return;
        }
        try self.pushCommitted(cmd);
    }

    pub fn pushCommitted(self: *CommandHistory, cmd_in: CommandBox) !void {
        var cmd = cmd_in;
        // Pre-reserve before clearing redo_stack or coalescing so OOM leaves history intact.
        try self.undo_stack.ensureUnusedCapacity(self.gpa, 1);

        // Clear redo stack on new edit; invalidate saved_depth if it lived on the redo branch.
        for (self.redo_stack.items) |*r| r.deinit(self.gpa);
        self.redo_stack.clearRetainingCapacity();
        if (self.saved_depth) |sd| {
            if (sd > self.undo_stack.items.len) self.saved_depth = null;
        }

        // Try coalescing with top of undo stack
        if (cmd.merge_key != 0 and self.undo_stack.items.len > 0) {
            const top = &self.undo_stack.items[self.undo_stack.items.len - 1];
            const dt_ns = if (cmd.timestamp_ns >= top.timestamp_ns)
                cmd.timestamp_ns - top.timestamp_ns
            else
                self.coalesce_window_ns + 1;
            if (top.merge_key == cmd.merge_key and
                top.type_tag == cmd.type_tag and
                dt_ns <= self.coalesce_window_ns)
            {
                if (top.vtable.merge) |merge_fn| {
                    if (merge_fn(top.ptr, cmd.ptr)) {
                        top.timestamp_ns = cmd.timestamp_ns;
                        cmd.deinit(self.gpa);
                        if (self.saved_depth) |sd| {
                            if (sd == self.undo_stack.items.len) self.saved_depth = null;
                        }
                        self.current_revision +%= 1;
                        return;
                    }
                }
            }
        }

        self.undo_stack.appendAssumeCapacity(cmd);
        self.current_revision +%= 1;

        while (self.undo_stack.items.len > self.max_depth) {
            var oldest = self.undo_stack.orderedRemove(0);
            oldest.deinit(self.gpa);
            if (self.saved_depth) |sd| {
                self.saved_depth = if (sd == 0) null else sd - 1;
            }
        }
    }

    pub fn undo(self: *CommandHistory, target: *CommandTarget) !bool {
        if (self.undo_stack.items.len == 0) return false;
        try self.redo_stack.ensureUnusedCapacity(self.gpa, 1);
        var cmd = self.undo_stack.pop().?;
        cmd.undo(target) catch |err| {
            self.undo_stack.appendAssumeCapacity(cmd);
            return err;
        };
        self.redo_stack.appendAssumeCapacity(cmd);
        self.current_revision +%= 1;
        return true;
    }

    pub fn redo(self: *CommandHistory, target: *CommandTarget) !bool {
        if (self.redo_stack.items.len == 0) return false;
        try self.undo_stack.ensureUnusedCapacity(self.gpa, 1);
        var cmd = self.redo_stack.pop().?;
        cmd.execute(target) catch |err| {
            self.redo_stack.appendAssumeCapacity(cmd);
            return err;
        };
        self.undo_stack.appendAssumeCapacity(cmd);
        self.current_revision +%= 1;
        return true;
    }

    pub fn peekUndoLabel(self: *const CommandHistory) ?[]const u8 {
        if (self.undo_stack.items.len == 0) return null;
        return self.undo_stack.items[self.undo_stack.items.len - 1].label();
    }

    pub fn peekRedoLabel(self: *const CommandHistory) ?[]const u8 {
        if (self.redo_stack.items.len == 0) return null;
        return self.redo_stack.items[self.redo_stack.items.len - 1].label();
    }
};

// ---------------------------------------------------------------------------
// CommandRegistry, Keymap & Command Palette Fuzzy Search
// ---------------------------------------------------------------------------

pub const Shortcut = struct {
    key: platform.Key = .unknown,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn isBound(self: Shortcut) bool {
        return self.key != .unknown;
    }

    pub fn isPressed(self: Shortcut, input: *const platform.InputState) bool {
        if (self.key == .unknown) return false;
        if (!input.isKeyJustPressed(self.key)) return false;
        const ctrl_down = input.isKeyDown(.lctrl) or input.isKeyDown(.rctrl);
        const shift_down = input.isKeyDown(.lshift) or input.isKeyDown(.rshift);
        const alt_down = input.isKeyDown(.lalt) or input.isKeyDown(.ralt);
        return (ctrl_down == self.ctrl) and (shift_down == self.shift) and (alt_down == self.alt);
    }

    pub fn format(self: Shortcut, out: []u8) []const u8 {
        if (self.key == .unknown) return "";
        var w = std.Io.Writer.fixed(out);
        if (self.ctrl) w.writeAll("Ctrl+") catch {};
        if (self.shift) w.writeAll("Shift+") catch {};
        if (self.alt) w.writeAll("Alt+") catch {};
        w.writeAll(@tagName(self.key)) catch {};
        return w.buffered();
    }
};

pub const ActionEntry = struct {
    id: []const u8,
    label: []const u8,
    category: []const u8 = "General",
    shortcut: Shortcut = .{},
    callback: *const fn (user_ctx: ?*anyopaque) void,
    enabled_fn: ?*const fn (user_ctx: ?*anyopaque) bool = null,
};

pub const FuzzyMatch = struct {
    entry_index: usize,
    score: i32,
};

pub fn fuzzyScore(query: []const u8, text: []const u8) ?i32 {
    if (query.len == 0) return 1;
    var score: i32 = 0;
    var qi: usize = 0;
    var prev_match_idx: ?usize = null;
    for (text, 0..) |ch, ti| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(ch) == std.ascii.toLower(query[qi])) {
            score += 10;
            if (ti == 0 or text[ti - 1] == ' ' or text[ti - 1] == '.' or text[ti - 1] == '/') {
                score += 15;
            }
            if (prev_match_idx) |pm| {
                if (ti == pm + 1) score += 12;
            }
            prev_match_idx = ti;
            qi += 1;
        }
    }
    if (qi < query.len) return null;
    return score - @as(i32, @intCast(@min(text.len, 100)));
}

pub const CommandRegistry = struct {
    gpa: Allocator,
    entries: std.ArrayList(ActionEntry) = .empty,

    pub fn init(gpa: Allocator) CommandRegistry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *CommandRegistry) void {
        self.entries.deinit(self.gpa);
    }

    pub fn register(self: *CommandRegistry, entry: ActionEntry) !void {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, entry.id)) {
                e.* = entry;
                return;
            }
        }
        try self.entries.append(self.gpa, entry);
    }

    pub fn find(self: *const CommandRegistry, id: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, id)) return i;
        }
        return null;
    }

    pub fn invoke(self: *const CommandRegistry, id: []const u8, user_ctx: ?*anyopaque) bool {
        const idx = self.find(id) orelse return false;
        const e = self.entries.items[idx];
        if (e.enabled_fn) |efn| {
            if (!efn(user_ctx)) return false;
        }
        e.callback(user_ctx);
        return true;
    }

    pub fn processShortcuts(self: *const CommandRegistry, input: *const platform.InputState, user_ctx: ?*anyopaque) usize {
        var fired: usize = 0;
        for (self.entries.items) |e| {
            if (e.shortcut.isPressed(input)) {
                if (e.enabled_fn) |efn| {
                    if (!efn(user_ctx)) continue;
                }
                e.callback(user_ctx);
                fired += 1;
            }
        }
        return fired;
    }

    pub fn searchFuzzy(self: *const CommandRegistry, gpa: Allocator, query: []const u8) ![]FuzzyMatch {
        var out: std.ArrayList(FuzzyMatch) = .empty;
        errdefer out.deinit(gpa);
        for (self.entries.items, 0..) |e, i| {
            const lbl_score = fuzzyScore(query, e.label);
            const id_score = fuzzyScore(query, e.id);
            const best: ?i32 = if (lbl_score != null and id_score != null)
                @max(lbl_score.?, id_score.?)
            else
                lbl_score orelse id_score;
            if (best) |sc| {
                try out.append(gpa, .{ .entry_index = i, .score = sc });
            }
        }
        std.mem.sort(FuzzyMatch, out.items, {}, struct {
            fn desc(_: void, a: FuzzyMatch, b: FuzzyMatch) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.entry_index < b.entry_index;
            }
        }.desc);
        return out.toOwnedSlice(gpa);
    }

    fn appendEscapedQuoted(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8) !void {
        try out.append(gpa, '"');
        for (text) |c| {
            switch (c) {
                '\\' => try out.appendSlice(gpa, "\\\\"),
                '"' => try out.appendSlice(gpa, "\\\""),
                '\n' => try out.appendSlice(gpa, "\\n"),
                '\r' => try out.appendSlice(gpa, "\\r"),
                '\t' => try out.appendSlice(gpa, "\\t"),
                else => try out.append(gpa, c),
            }
        }
        try out.append(gpa, '"');
    }

    pub fn serializeKeymapZon(self: *const CommandRegistry, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, ".{\n    .bindings = .{\n");
        for (self.entries.items) |e| {
            if (!e.shortcut.isBound()) continue;
            try out.appendSlice(gpa, "        .{ .id = ");
            try appendEscapedQuoted(&out, gpa, e.id);
            const line = try std.fmt.allocPrint(
                gpa,
                ", .key = .{s}, .ctrl = {s}, .shift = {s}, .alt = {s} }},\n",
                .{
                    @tagName(e.shortcut.key),
                    if (e.shortcut.ctrl) "true" else "false",
                    if (e.shortcut.shift) "true" else "false",
                    if (e.shortcut.alt) "true" else "false",
                },
            );
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        try out.appendSlice(gpa, "    },\n}\n");
        return out.toOwnedSlice(gpa);
    }

    pub fn deserializeKeymapZon(self: *CommandRegistry, text: []const u8) usize {
        var updated: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var id_buf: [256]u8 = undefined;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            const id_tok = extractUnescapedQuotedField(line, ".id = \"", &id_buf) orelse continue;
            const idx = self.find(id_tok) orelse continue;
            const k_name = extractTokenAfter(line, ".key = .") orelse continue;
            var matched_key: ?platform.Key = null;
            inline for (@typeInfo(platform.Key).@"enum".field_names) |fname| {
                if (std.mem.eql(u8, k_name, fname)) {
                    const candidate = @field(platform.Key, fname);
                    if (candidate != .unknown) matched_key = candidate;
                    break;
                }
            }
            const key = matched_key orelse continue;
            const sc: Shortcut = .{
                .key = key,
                .ctrl = std.mem.indexOf(u8, line, ".ctrl = true") != null,
                .shift = std.mem.indexOf(u8, line, ".shift = true") != null,
                .alt = std.mem.indexOf(u8, line, ".alt = true") != null,
            };
            self.entries.items[idx].shortcut = sc;
            updated += 1;
        }
        return updated;
    }
};

fn extractUnescapedQuotedField(line: []const u8, prefix: []const u8, out: []u8) ?[]const u8 {
    const pos = std.mem.indexOf(u8, line, prefix) orelse return null;
    const rest = line[pos + prefix.len ..];
    var i: usize = 0;
    var len: usize = 0;
    while (i < rest.len) {
        const c = rest[i];
        i += 1;
        if (c == '"') return out[0..len];
        const decoded: u8 = if (c == '\\') blk: {
            if (i >= rest.len) return null;
            const esc = rest[i];
            i += 1;
            break :blk switch (esc) {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return null,
            };
        } else c;
        if (len >= out.len) return null;
        out[len] = decoded;
        len += 1;
    }
    return null;
}

fn extractTokenAfter(line: []const u8, prefix: []const u8) ?[]const u8 {
    const pos = std.mem.indexOf(u8, line, prefix) orelse return null;
    const rest = line[pos + prefix.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
    return if (end > 0) rest[0..end] else null;
}

test "CommandHistory execute, undo, redo, coalescing, compound transactions, and dirty tracking" {
    const gpa = std.testing.allocator;
    const math = @import("gamique_math");

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var w = ecs.World.init(gpa);
    defer w.deinit();
    const e = try w.spawn();
    try w.set(e, math.Transform3D{ .position = math.Vec3.init(0, 0, 0) });

    var target: CommandTarget = .{ .world = &w, .comp_reg = &creg };
    var history = CommandHistory.init(gpa);
    defer history.deinit();

    const th = reflect.typeHash(math.Transform3D);
    var t0 = math.Transform3D{ .position = math.Vec3.init(0, 0, 0) };
    var t1 = math.Transform3D{ .position = math.Vec3.init(1, 0, 0) };
    var t2 = math.Transform3D{ .position = math.Vec3.init(5, 0, 0) };

    try std.testing.expect(!history.isDirty());

    // Coalesce two edits within 400ms into a single undo step
    try history.execute(try SetComponentBytesCommand.create(gpa, e, th, std.mem.asBytes(&t0), std.mem.asBytes(&t1), "Move", 99, 1_000_000), &target);
    try history.execute(try SetComponentBytesCommand.create(gpa, e, th, std.mem.asBytes(&t1), std.mem.asBytes(&t2), "Move", 99, 200_000_000), &target);
    try std.testing.expectEqual(@as(usize, 1), history.undoCount());
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(math.Transform3D, e).?.position.x, 1e-5);
    try std.testing.expect(history.isDirty());

    // Undo restores original t0 = 0
    try std.testing.expect(try history.undo(&target));
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), w.get(math.Transform3D, e).?.position.x, 1e-5);

    // Redo restores coalesced final t2 = 5
    try std.testing.expect(try history.redo(&target));
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(math.Transform3D, e).?.position.x, 1e-5);
    history.markSaved();
    try std.testing.expect(!history.isDirty());

    // Compound transaction across two entities
    const e2 = try w.spawn();
    try w.set(e2, math.Transform3D{ .position = math.Vec3.init(0, 0, 0) });
    try history.beginTransaction("Move Pair", 0, 1_000_000_000);
    try history.execute(try SetComponentBytesCommand.create(gpa, e, th, std.mem.asBytes(&t2), std.mem.asBytes(&t1), "M1", 0, 1_000_000_000), &target);
    try history.execute(try SetComponentBytesCommand.create(gpa, e2, th, std.mem.asBytes(&t0), std.mem.asBytes(&t2), "M2", 0, 1_000_000_000), &target);
    try history.commitTransaction();
    try std.testing.expectEqual(@as(usize, 2), history.undoCount());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), w.get(math.Transform3D, e).?.position.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(math.Transform3D, e2).?.position.x, 1e-5);

    _ = try history.undo(&target);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(math.Transform3D, e).?.position.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), w.get(math.Transform3D, e2).?.position.x, 1e-5);
}

test "CommandRegistry fuzzy search and .zon keymap round-trip" {
    const gpa = std.testing.allocator;
    const noop = struct {
        fn run(_: ?*anyopaque) void {}
    }.run;
    var reg = CommandRegistry.init(gpa);
    defer reg.deinit();
    try reg.register(.{ .id = "file.save", .label = "Save Scene", .shortcut = .{ .key = .s, .ctrl = true }, .callback = noop });
    try reg.register(.{ .id = "view.profiler", .label = "Open Profiler", .shortcut = .{ .key = .p, .ctrl = true, .shift = true }, .callback = noop });

    const matches = try reg.searchFuzzy(gpa, "prof");
    defer gpa.free(matches);
    try std.testing.expect(matches.len >= 1);
    try std.testing.expectEqualStrings("view.profiler", reg.entries.items[matches[0].entry_index].id);

    const zon = try reg.serializeKeymapZon(gpa);
    defer gpa.free(zon);
    reg.entries.items[0].shortcut = .{};
    const n = reg.deserializeKeymapZon(zon);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(platform.Key.s, reg.entries.items[0].shortcut.key);
    try std.testing.expect(reg.entries.items[0].shortcut.ctrl);

    // Unknown key variant preserves existing binding and does not increment `updated`.
    const bad_zon = ".{ .bindings = .{ .{ .id = \"file.save\", .key = .nonexistent_key, .ctrl = false } } }";
    try std.testing.expectEqual(@as(usize, 0), reg.deserializeKeymapZon(bad_zon));
    try std.testing.expectEqual(platform.Key.s, reg.entries.items[0].shortcut.key);
    try std.testing.expect(reg.entries.items[0].shortcut.ctrl);
}

test "CommandHistory dirty-tracking clears on undo back to saved state and handles coalescing/branching/atomic merge" {
    const gpa = std.testing.allocator;
    const math = @import("gamique_math");

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var w = ecs.World.init(gpa);
    defer w.deinit();
    const e1 = try w.spawn();
    const e2 = try w.spawn();
    try w.set(e1, math.Transform3D.identity);
    try w.set(e2, math.Transform3D.identity);
    const tx_hash = reflect.typeHash(math.Transform3D);
    var target: CommandTarget = .{ .world = &w, .comp_reg = &creg };

    var history = CommandHistory.init(gpa);
    defer history.deinit();
    try std.testing.expect(!history.isDirty());

    // 1. Edit -> Undo returns to saved state (dirty == false!) -> Redo -> dirty == true.
    const t0: math.Transform3D = .identity;
    const t1: math.Transform3D = .{ .position = math.Vec3.init(1, 0, 0) };
    const t2: math.Transform3D = .{ .position = math.Vec3.init(2, 0, 0) };
    try history.execute(try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t0), std.mem.asBytes(&t1), "Move1", 0, 100), &target);
    try std.testing.expect(history.isDirty());
    try std.testing.expect(try history.undo(&target));
    try std.testing.expect(!history.isDirty());
    try std.testing.expect(try history.redo(&target));
    try std.testing.expect(history.isDirty());

    // 2. markSaved at depth 1 -> Undo -> new branch clears redo -> saved_depth invalidated forever.
    history.markSaved();
    try std.testing.expect(!history.isDirty());
    try std.testing.expect(try history.undo(&target));
    try std.testing.expect(history.isDirty());
    try history.execute(try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t0), std.mem.asBytes(&t2), "Branch", 0, 200), &target);
    try std.testing.expect(history.isDirty());
    try std.testing.expect(try history.undo(&target));
    try std.testing.expect(history.isDirty());

    // 3. Coalescing into saved top invalidates saved_depth.
    try history.execute(try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t0), std.mem.asBytes(&t1), "CoA", 77, 1_000_000), &target);
    history.markSaved();
    try std.testing.expect(!history.isDirty());
    try history.execute(try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t1), std.mem.asBytes(&t2), "CoB", 77, 1_100_000), &target);
    try std.testing.expect(history.isDirty());

    // 4. Atomic CompoundCommand.mergeFn refuses partial mutation when child 1 mismatches.
    const c_a = try CompoundCommand.create(gpa, "PairA");
    try c_a.children.append(gpa, try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t0), std.mem.asBytes(&t1), "A0", 0, 0));
    try c_a.children.append(gpa, try SetComponentBytesCommand.create(gpa, e2, tx_hash, std.mem.asBytes(&t0), std.mem.asBytes(&t1), "A1", 0, 0));
    var box_a = c_a.intoBox(99, 1000);
    defer box_a.deinit(gpa);

    const c_b = try CompoundCommand.create(gpa, "PairB");
    try c_b.children.append(gpa, try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t1), std.mem.asBytes(&t2), "B0", 0, 0));
    // Child 1 targets e1 instead of e2 -> merge must return false WITHOUT mutating child 0!
    try c_b.children.append(gpa, try SetComponentBytesCommand.create(gpa, e1, tx_hash, std.mem.asBytes(&t1), std.mem.asBytes(&t2), "B1", 0, 0));
    var box_b = c_b.intoBox(99, 1100);
    defer box_b.deinit(gpa);

    try std.testing.expect(!CompoundCommand.mergeFn(box_a.ptr, box_b.ptr));
    const child0: *const SetComponentBytesCommand = @ptrCast(@alignCast(c_a.children.items[0].ptr));
    var preserved: math.Transform3D = undefined;
    @memcpy(std.mem.asBytes(&preserved), child0.new_bytes);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), preserved.position.x, 1e-5);

    // 5. SpawnEntityCommand execute / undo / redo
    const name_comp = scene.Name.fromSlice("UndoSpawned");
    const spawn_cmd = try SpawnEntityCommand.create(gpa, &.{
        .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
        .{ .type_hash = tx_hash, .bytes = std.mem.asBytes(&t1) },
    }, "Spawn UndoSpawned");
    try history.execute(spawn_cmd, &target);
    const spawned = SpawnEntityCommand.entityFromBox(spawn_cmd);
    try std.testing.expect(spawned.isValid() and w.isAlive(spawned));
    try std.testing.expect(try history.undo(&target));
    try std.testing.expect(!w.isAlive(spawned));
    try std.testing.expect(try history.redo(&target));
    const respawned = SpawnEntityCommand.entityFromBox(history.undo_stack.items[history.undo_stack.items.len - 1]);
    try std.testing.expect(respawned.isValid() and w.isAlive(respawned));
}
