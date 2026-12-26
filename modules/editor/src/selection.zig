//! `SelectionManager`: Tracks primary/multi-selected entities, selected assets,
//! and active sub-object edit mode inside `gamique_editor`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecs = @import("gamique_ecs");
const assets = @import("gamique_assets");

pub const EditMode = enum(u8) {
    entity = 0,
    tilemap = 1,
    ui_canvas = 2,
    navmesh = 3,
};

pub const SelectionManager = struct {
    gpa: Allocator,
    entities: std.ArrayList(ecs.Entity) = .empty,
    primary_entity: ecs.Entity = .invalid,
    selected_asset_uuid: assets.AssetUuid = assets.AssetUuid.nil,
    selected_asset_path_buf: [256]u8 = @splat(0),
    selected_asset_path_len: u16 = 0,
    edit_mode: EditMode = .entity,
    revision: u64 = 0,

    pub fn init(gpa: Allocator) SelectionManager {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *SelectionManager) void {
        self.entities.deinit(self.gpa);
    }

    pub inline fn entitySlice(self: *const SelectionManager) []const ecs.Entity {
        return self.entities.items;
    }

    pub inline fn count(self: *const SelectionManager) usize {
        return self.entities.items.len;
    }

    pub inline fn isEmpty(self: *const SelectionManager) bool {
        return self.entities.items.len == 0;
    }

    pub fn isPrimary(self: *const SelectionManager, entity: ecs.Entity) bool {
        return entity.isValid() and self.primary_entity.eql(entity);
    }

    pub fn isSelected(self: *const SelectionManager, entity: ecs.Entity) bool {
        if (!entity.isValid()) return false;
        for (self.entities.items) |e| {
            if (e.eql(entity)) return true;
        }
        return false;
    }

    pub fn clearEntities(self: *SelectionManager) void {
        if (self.entities.items.len == 0 and !self.primary_entity.isValid()) return;
        self.entities.clearRetainingCapacity();
        self.primary_entity = .invalid;
        self.revision +%= 1;
    }

    pub fn selectSingle(self: *SelectionManager, entity: ecs.Entity) !void {
        if (!entity.isValid()) {
            self.clearEntities();
            return;
        }
        self.entities.clearRetainingCapacity();
        try self.entities.append(self.gpa, entity);
        self.primary_entity = entity;
        self.clearAsset();
        self.revision +%= 1;
    }

    pub fn addEntity(self: *SelectionManager, entity: ecs.Entity) !void {
        if (!entity.isValid()) return;
        if (!self.isSelected(entity)) {
            try self.entities.append(self.gpa, entity);
        }
        self.primary_entity = entity;
        self.clearAsset();
        self.revision +%= 1;
    }

    pub fn removeEntity(self: *SelectionManager, entity: ecs.Entity) void {
        for (self.entities.items, 0..) |e, i| {
            if (e.eql(entity)) {
                _ = self.entities.orderedRemove(i);
                if (self.primary_entity.eql(entity)) {
                    self.primary_entity = if (self.entities.items.len > 0)
                        self.entities.items[self.entities.items.len - 1]
                    else
                        .invalid;
                }
                self.revision +%= 1;
                return;
            }
        }
    }

    pub fn toggleEntity(self: *SelectionManager, entity: ecs.Entity) !void {
        if (!entity.isValid()) return;
        if (self.isSelected(entity)) {
            self.removeEntity(entity);
        } else {
            try self.addEntity(entity);
        }
    }

    pub fn setEntities(self: *SelectionManager, list: []const ecs.Entity) !void {
        self.entities.clearRetainingCapacity();
        self.primary_entity = .invalid;
        for (list) |e| {
            if (!e.isValid() or self.isSelected(e)) continue;
            try self.entities.append(self.gpa, e);
            self.primary_entity = e;
        }
        if (self.entities.items.len > 0) self.clearAsset();
        self.revision +%= 1;
    }

    pub fn selectAsset(self: *SelectionManager, uuid: assets.AssetUuid, path: []const u8) void {
        self.selected_asset_uuid = uuid;
        const n = @min(path.len, self.selected_asset_path_buf.len);
        self.selected_asset_path_buf = @splat(0);
        if (n > 0) @memcpy(self.selected_asset_path_buf[0..n], path[0..n]);
        self.selected_asset_path_len = @intCast(n);
        self.revision +%= 1;
    }

    pub fn selectedAssetPath(self: *const SelectionManager) []const u8 {
        return self.selected_asset_path_buf[0..self.selected_asset_path_len];
    }

    pub fn hasAssetSelected(self: *const SelectionManager) bool {
        return !self.selected_asset_uuid.isNil() or self.selected_asset_path_len > 0;
    }

    pub fn clearAsset(self: *SelectionManager) void {
        self.selected_asset_uuid = assets.AssetUuid.nil;
        self.selected_asset_path_len = 0;
    }

    /// Removes any entities that are no longer alive in `world`.
    pub fn pruneDead(self: *SelectionManager, world: *const ecs.World) void {
        var i: usize = 0;
        var changed = false;
        while (i < self.entities.items.len) {
            if (!world.isAlive(self.entities.items[i])) {
                _ = self.entities.orderedRemove(i);
                changed = true;
            } else {
                i += 1;
            }
        }
        if (!self.primary_entity.isValid() or !world.isAlive(self.primary_entity)) {
            const next_p: ecs.Entity = if (self.entities.items.len > 0)
                self.entities.items[self.entities.items.len - 1]
            else
                .invalid;
            if (!next_p.eql(self.primary_entity)) {
                self.primary_entity = next_p;
                changed = true;
            }
        }
        if (changed) self.revision +%= 1;
    }
};

test "SelectionManager single, multi, toggle, asset selection, and dead pruning" {
    const gpa = std.testing.allocator;
    var w = ecs.World.init(gpa);
    defer w.deinit();

    const e1 = try w.spawn();
    const e2 = try w.spawn();
    const e3 = try w.spawn();

    var sel = SelectionManager.init(gpa);
    defer sel.deinit();

    try sel.selectSingle(e1);
    try std.testing.expectEqual(@as(usize, 1), sel.count());
    try std.testing.expect(sel.isPrimary(e1));

    try sel.addEntity(e2);
    try std.testing.expectEqual(@as(usize, 2), sel.count());
    try std.testing.expect(sel.isPrimary(e2));
    try std.testing.expect(sel.isSelected(e1));

    try sel.toggleEntity(e1);
    try std.testing.expectEqual(@as(usize, 1), sel.count());
    try std.testing.expect(!sel.isSelected(e1));

    try sel.setEntities(&.{ e1, e2, e3, e2 });
    try std.testing.expectEqual(@as(usize, 3), sel.count());
    try std.testing.expect(sel.isPrimary(e3));

    _ = w.despawn(e3);
    sel.pruneDead(&w);
    try std.testing.expectEqual(@as(usize, 2), sel.count());
    try std.testing.expect(sel.isPrimary(e2));

    sel.selectAsset(assets.AssetUuid.fromSeed(42), "assets/hero.gprefab");
    try std.testing.expect(sel.hasAssetSelected());
    try std.testing.expectEqualStrings("assets/hero.gprefab", sel.selectedAssetPath());
}
