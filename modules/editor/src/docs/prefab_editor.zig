//! Prefab Isolation Stage Document Editor (`.gprefab`).
//! Owns an isolated `ecs.World` populated from a `scene.PrefabAsset`, supporting
//! live component edits (including added/removed entities and components),
//! stage instance isolation, auto-propagate toggle, and save-back into `PrefabManager`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");

pub const PrefabEditorState = struct {
    gpa: Allocator,
    prefab_id: scene.Uuid = scene.Uuid.nil,
    active_path: scene.PathStr = scene.PathStr.empty,
    stage_instance_id: u64 = 0,
    stage_world: ecs.World,
    root_entity: ecs.Entity = .invalid,
    auto_propagate: bool = true,
    dirty: bool = false,

    pub fn init(gpa: Allocator) PrefabEditorState {
        return .{
            .gpa = gpa,
            .stage_world = ecs.World.init(gpa),
        };
    }

    pub fn deinit(self: *PrefabEditorState) void {
        self.stage_world.deinit();
    }

    pub fn closeStage(self: *PrefabEditorState, prefab_mgr: ?*scene.PrefabManager) void {
        if (prefab_mgr) |pm| {
            if (self.stage_instance_id != 0) {
                pm.removeOverridesForInstance(self.stage_instance_id);
            }
        }
        self.stage_instance_id = 0;
        self.stage_world.deinit();
        self.stage_world = ecs.World.init(self.gpa);
        self.prefab_id = scene.Uuid.nil;
        self.active_path = scene.PathStr.empty;
        self.root_entity = .invalid;
        self.dirty = false;
    }

    pub fn openPrefab(
        self: *PrefabEditorState,
        prefab_mgr: *scene.PrefabManager,
        comp_reg: *const scene.ComponentRegistry,
        prefab_id: scene.Uuid,
    ) !void {
        const pf = prefab_mgr.findPrefab(prefab_id) orelse return error.PrefabNotFound;
        const pf_path = pf.path;

        // Build new stage world before replacing existing state so failure leaves the current stage intact.
        var new_stage = ecs.World.init(self.gpa);
        errdefer new_stage.deinit();

        const saved_next_id = prefab_mgr.next_instance_id;
        errdefer {
            prefab_mgr.removeOverridesForInstance(saved_next_id);
            prefab_mgr.next_instance_id = saved_next_id;
        }

        const root_ent = try prefab_mgr.instantiate(&new_stage, comp_reg, prefab_id, .invalid);

        if (self.stage_instance_id != 0) {
            prefab_mgr.removeOverridesForInstance(self.stage_instance_id);
        }
        self.stage_world.deinit();
        self.stage_world = new_stage;
        self.stage_instance_id = saved_next_id;
        self.prefab_id = prefab_id;
        self.active_path = pf_path;
        self.root_entity = root_ent;
        self.dirty = false;
    }

    /// Writes edited entities and components (including added/deleted entities and
    /// added/removed components) from the isolated stage world back into `PrefabAsset`,
    /// and optionally propagates changes live to all instances in `main_world`.
    pub fn saveAndPropagate(
        self: *PrefabEditorState,
        prefab_mgr: *scene.PrefabManager,
        main_world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
    ) !usize {
        if (self.prefab_id.isNil()) return 0;
        const pf = prefab_mgr.findPrefabMut(self.prefab_id) orelse return error.PrefabNotFound;
        const uuid_hash = reflect.typeHash(scene.UuidComponent);
        const pl_hash = reflect.typeHash(scene.PrefabLink);
        const parent_hash = reflect.typeHash(scene.Parent);
        const hlink_hash = reflect.typeHash(scene.HierarchyLink);

        var live_node_uuids: std.AutoHashMapUnmanaged(scene.Uuid, void) = .empty;
        defer live_node_uuids.deinit(self.gpa);

        // 1. Ensure every live entity in `stage_world` has a `PrefabLink` and corresponding `PrefabNode`.
        var idx: u32 = 0;
        while (idx < self.stage_world.generations.items.len) : (idx += 1) {
            if (!self.stage_world.alive.items[idx]) continue;
            const ent: ecs.Entity = .{ .index = idx, .generation = self.stage_world.generations.items[idx] };
            var link: scene.PrefabLink = undefined;
            if (self.stage_world.get(scene.PrefabLink, ent)) |pl| {
                if (!pl.prefab_id.eql(self.prefab_id)) continue;
                link = pl.*;
            } else {
                const new_uuid = prefab_mgr.uuid_gen.next();
                link = .{
                    .prefab_path = pf.path,
                    .prefab_id = self.prefab_id,
                    .instance_id = self.stage_instance_id,
                    .root_instance_id = self.stage_instance_id,
                    .source_node_uuid = new_uuid,
                };
                try self.stage_world.set(ent, link);
                try pf.nodes.append(prefab_mgr.gpa, .{ .source_uuid = new_uuid });
            }
            try live_node_uuids.put(self.gpa, link.source_node_uuid, {});
            if (pf.findNodeMut(link.source_node_uuid) == null) {
                try pf.nodes.append(prefab_mgr.gpa, .{ .source_uuid = link.source_node_uuid });
            }
        }

        // 2. Sync parent links and added/updated/removed components for every live stage entity.
        idx = 0;
        while (idx < self.stage_world.generations.items.len) : (idx += 1) {
            if (!self.stage_world.alive.items[idx]) continue;
            const ent: ecs.Entity = .{ .index = idx, .generation = self.stage_world.generations.items[idx] };
            const pl = self.stage_world.get(scene.PrefabLink, ent) orelse continue;
            if (!pl.prefab_id.eql(self.prefab_id)) continue;
            const node = pf.findNodeMut(pl.source_node_uuid) orelse continue;

            const parent_ent = scene.getParent(&self.stage_world, ent);
            if (parent_ent.isValid()) {
                if (self.stage_world.get(scene.PrefabLink, parent_ent)) |ppl| {
                    node.parent_source_uuid = if (ppl.prefab_id.eql(self.prefab_id)) ppl.source_node_uuid else scene.Uuid.nil;
                } else {
                    node.parent_source_uuid = scene.Uuid.nil;
                }
            } else {
                node.parent_source_uuid = scene.Uuid.nil;
            }

            // Update/add present components.
            var ad_it = comp_reg.adapters.valueIterator();
            while (ad_it.next()) |ad| {
                if (ad.hash.eql(uuid_hash) or ad.hash.eql(pl_hash) or ad.hash.eql(parent_hash) or ad.hash.eql(hlink_hash)) continue;
                if (ad.get_const_bytes_fn(&self.stage_world, ent)) |bytes| {
                    try node.setComponent(prefab_mgr.gpa, ad.hash, bytes);
                } else {
                    _ = node.removeComponent(prefab_mgr.gpa, ad.hash);
                }
            }

            // Remove any stale component entry no longer present in `comp_reg` or on the stage entity.
            var ci: usize = 0;
            while (ci < node.components.items.len) {
                const th = node.components.items[ci].type_hash;
                const present = if (comp_reg.adapter(th)) |ad|
                    ad.get_const_bytes_fn(&self.stage_world, ent) != null
                else
                    true;
                if (!present) {
                    node.components.items[ci].deinit(prefab_mgr.gpa);
                    _ = node.components.orderedRemove(ci);
                } else {
                    ci += 1;
                }
            }
        }

        // 3. Remove prefab nodes whose entities were deleted from the stage world.
        var ni: usize = 0;
        while (ni < pf.nodes.items.len) {
            if (!live_node_uuids.contains(pf.nodes.items[ni].source_uuid)) {
                pf.nodes.items[ni].deinit(prefab_mgr.gpa);
                _ = pf.nodes.orderedRemove(ni);
            } else {
                ni += 1;
            }
        }

        self.dirty = false;
        if (self.auto_propagate) {
            return try prefab_mgr.propagatePrefab(main_world, comp_reg, self.prefab_id);
        }
        return 0;
    }

    pub fn draw(
        self: *PrefabEditorState,
        ui_ctx: *ui.UiContext,
        prefab_mgr: *scene.PrefabManager,
        main_world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
    ) !void {
        _ = try ui_ctx.beginRow(6.0);
        try ui.widgets.badge(ui_ctx, "Prefab Isolation Stage", ui_ctx.theme.accent_muted, null);
        _ = try ui.widgets.toggleButton(ui_ctx, "Auto-Propagate", &self.auto_propagate);
        if ((try ui.widgets.button(ui_ctx, "Save & Propagate", .{ .primary = true })).clicked) {
            _ = self.saveAndPropagate(prefab_mgr, main_world, comp_reg) catch {};
        }
        ui_ctx.endRow();

        if (self.prefab_id.isNil()) {
            try ui.widgets.label(ui_ctx, "Double-click a .gprefab in the Asset Browser to isolate & edit.", .{ .variant = .secondary });
            return;
        }
        const ent_lbl = try ui_ctx.fmtText("Path: {s} | Stage Entities: {d}", .{ self.active_path.slice(), self.stage_world.entityCount() });
        try ui.widgets.label(ui_ctx, ent_lbl, .{ .variant = .mono });
    }
};
