//! Nested `.gprefab` assets, sparse field-level `PropertyOverride` tracking,
//! and live propagation from updated prefabs to instantiated scene entities.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const uuid_mod = @import("uuid.zig");
const hierarchy = @import("hierarchy.zig");
const comp_mod = @import("components.zig");

pub const Uuid = uuid_mod.Uuid;
pub const NameStr = uuid_mod.NameStr;
pub const PathStr = uuid_mod.PathStr;

pub const PrefabComponentData = struct {
    type_hash: reflect.TypeHash,
    bytes: []u8,

    pub fn deinit(self: *PrefabComponentData, gpa: Allocator) void {
        gpa.free(self.bytes);
    }
};

pub const PrefabNode = struct {
    source_uuid: Uuid,
    parent_source_uuid: Uuid = Uuid.nil,
    components: std.ArrayList(PrefabComponentData) = .empty,

    pub fn deinit(self: *PrefabNode, gpa: Allocator) void {
        for (self.components.items) |*c| c.deinit(gpa);
        self.components.deinit(gpa);
    }

    pub fn setComponent(self: *PrefabNode, gpa: Allocator, th: reflect.TypeHash, bytes: []const u8) !void {
        for (self.components.items) |*c| {
            if (c.type_hash.eql(th)) {
                const duped = try gpa.dupe(u8, bytes);
                gpa.free(c.bytes);
                c.bytes = duped;
                return;
            }
        }
        const duped = try gpa.dupe(u8, bytes);
        errdefer gpa.free(duped);
        try self.components.append(gpa, .{
            .type_hash = th,
            .bytes = duped,
        });
    }

    pub fn findComponent(self: *const PrefabNode, th: reflect.TypeHash) ?[]const u8 {
        for (self.components.items) |c| {
            if (c.type_hash.eql(th)) return c.bytes;
        }
        return null;
    }

    pub fn removeComponent(self: *PrefabNode, gpa: Allocator, th: reflect.TypeHash) bool {
        for (self.components.items, 0..) |*c, i| {
            if (c.type_hash.eql(th)) {
                c.deinit(gpa);
                _ = self.components.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

pub const NestedPrefabRef = struct {
    node_uuid: Uuid,
    parent_source_uuid: Uuid,
    child_prefab_id: Uuid,
};

pub const PrefabAsset = struct {
    id: Uuid,
    name: NameStr = NameStr.empty,
    path: PathStr = PathStr.empty,
    nodes: std.ArrayList(PrefabNode) = .empty,
    nested_refs: std.ArrayList(NestedPrefabRef) = .empty,

    pub fn init(id: Uuid, name: []const u8, path: []const u8) PrefabAsset {
        return .{
            .id = id,
            .name = NameStr.fromSlice(name),
            .path = PathStr.fromSlice(path),
        };
    }

    pub fn deinit(self: *PrefabAsset, gpa: Allocator) void {
        for (self.nodes.items) |*n| n.deinit(gpa);
        self.nodes.deinit(gpa);
        self.nested_refs.deinit(gpa);
    }

    pub fn findNode(self: *const PrefabAsset, source_uuid: Uuid) ?*const PrefabNode {
        for (self.nodes.items) |*n| {
            if (n.source_uuid.eql(source_uuid)) return n;
        }
        return null;
    }

    pub fn findNodeMut(self: *PrefabAsset, source_uuid: Uuid) ?*PrefabNode {
        for (self.nodes.items) |*n| {
            if (n.source_uuid.eql(source_uuid)) return n;
        }
        return null;
    }
};

pub const PropertyOverride = struct {
    instance_id: u64,
    source_node_uuid: Uuid,
    component_hash: reflect.TypeHash,
    field_name: NameStr,
    value_bytes: []u8,

    pub fn deinit(self: *PropertyOverride, gpa: Allocator) void {
        gpa.free(self.value_bytes);
    }
};

pub const PrefabManager = struct {
    gpa: Allocator,
    prefabs: std.AutoHashMapUnmanaged(Uuid, PrefabAsset) = .empty,
    overrides: std.ArrayList(PropertyOverride) = .empty,
    next_instance_id: u64 = 1,
    uuid_gen: uuid_mod.UuidGenerator = .{},

    pub fn init(gpa: Allocator) PrefabManager {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *PrefabManager) void {
        var it = self.prefabs.valueIterator();
        while (it.next()) |pf| pf.deinit(self.gpa);
        self.prefabs.deinit(self.gpa);
        for (self.overrides.items) |*ov| ov.deinit(self.gpa);
        self.overrides.deinit(self.gpa);
    }

    pub fn registerPrefab(self: *PrefabManager, asset: PrefabAsset) !void {
        const gop = try self.prefabs.getOrPut(self.gpa, asset.id);
        if (gop.found_existing) {
            gop.value_ptr.deinit(self.gpa);
        }
        gop.value_ptr.* = asset;
    }

    pub fn findPrefab(self: *const PrefabManager, id: Uuid) ?*const PrefabAsset {
        return self.prefabs.getPtr(id);
    }

    pub fn findPrefabMut(self: *PrefabManager, id: Uuid) ?*PrefabAsset {
        return self.prefabs.getPtr(id);
    }

    pub fn findPrefabByPath(self: *const PrefabManager, path: []const u8) ?*const PrefabAsset {
        var it = self.prefabs.valueIterator();
        while (it.next()) |pf| {
            if (std.mem.eql(u8, pf.path.slice(), path)) return pf;
        }
        return null;
    }

    pub fn hasOverride(
        self: *const PrefabManager,
        instance_id: u64,
        source_node_uuid: Uuid,
        component_hash: reflect.TypeHash,
        field_name: []const u8,
    ) bool {
        for (self.overrides.items) |ov| {
            if (ov.instance_id == instance_id and
                ov.source_node_uuid.eql(source_node_uuid) and
                ov.component_hash.eql(component_hash) and
                std.mem.eql(u8, ov.field_name.slice(), field_name))
            {
                return true;
            }
        }
        return false;
    }

    pub fn setOverride(
        self: *PrefabManager,
        instance_id: u64,
        source_node_uuid: Uuid,
        component_hash: reflect.TypeHash,
        field_name: []const u8,
        value_bytes: []const u8,
    ) !void {
        for (self.overrides.items) |*ov| {
            if (ov.instance_id == instance_id and
                ov.source_node_uuid.eql(source_node_uuid) and
                ov.component_hash.eql(component_hash) and
                std.mem.eql(u8, ov.field_name.slice(), field_name))
            {
                const duped = try self.gpa.dupe(u8, value_bytes);
                self.gpa.free(ov.value_bytes);
                ov.value_bytes = duped;
                return;
            }
        }
        const duped = try self.gpa.dupe(u8, value_bytes);
        errdefer self.gpa.free(duped);
        try self.overrides.append(self.gpa, .{
            .instance_id = instance_id,
            .source_node_uuid = source_node_uuid,
            .component_hash = component_hash,
            .field_name = NameStr.fromSlice(field_name),
            .value_bytes = duped,
        });
    }

    pub fn revertOverride(
        self: *PrefabManager,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        instance_id: u64,
        source_node_uuid: Uuid,
        component_hash: reflect.TypeHash,
        field_name: []const u8,
    ) bool {
        var removed = false;
        var i: usize = 0;
        while (i < self.overrides.items.len) {
            const ov = &self.overrides.items[i];
            if (ov.instance_id == instance_id and
                ov.source_node_uuid.eql(source_node_uuid) and
                ov.component_hash.eql(component_hash) and
                std.mem.eql(u8, ov.field_name.slice(), field_name))
            {
                ov.deinit(self.gpa);
                _ = self.overrides.orderedRemove(i);
                removed = true;
                break;
            }
            i += 1;
        }
        if (!removed) return false;

        // Restore field value from source prefab on matching live entity
        if (world.storeConst(comp_mod.PrefabLink)) |pl_store| {
            const ents = pl_store.entities();
            const vals = pl_store.valuesConst();
            for (ents, vals) |ent, pl| {
                if (pl.instance_id == instance_id and pl.source_node_uuid.eql(source_node_uuid)) {
                    const pf = self.findPrefab(pl.prefab_id) orelse return true;
                    const node = pf.findNode(source_node_uuid) orelse return true;
                    const src_bytes = node.findComponent(component_hash) orelse return true;
                    const desc = comp_reg.reflect_reg.find(component_hash) orelse return true;
                    const f = reflect.TypeRegistry.findField(desc, field_name) orelse return true;
                    const ad = comp_reg.adapter(component_hash) orelse return true;
                    if (ad.get_mut_bytes_fn(world, ent)) |dst_bytes| {
                        reflect.TypeRegistry.setFieldBytes(dst_bytes.ptr, f, reflect.TypeRegistry.getFieldBytes(src_bytes.ptr, f)) catch {};
                    }
                    break;
                }
            }
        }
        return true;
    }

    pub fn removeOverridesForInstance(self: *PrefabManager, instance_id: u64) void {
        if (instance_id == 0) return;
        var i: usize = 0;
        while (i < self.overrides.items.len) {
            if (self.overrides.items[i].instance_id == instance_id) {
                self.overrides.items[i].deinit(self.gpa);
                _ = self.overrides.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn syncNextInstanceId(self: *PrefabManager, world: *const ecs.World) void {
        for (self.overrides.items) |ov| {
            self.next_instance_id = @max(self.next_instance_id, ov.instance_id +| 1);
        }
        if (world.storeConst(comp_mod.PrefabLink)) |pl_store| {
            for (pl_store.valuesConst()) |pl| {
                self.next_instance_id = @max(self.next_instance_id, pl.instance_id +| 1);
                self.next_instance_id = @max(self.next_instance_id, pl.root_instance_id +| 1);
            }
        }
    }

    /// Instantiates a prefab (and any nested `.gprefab` references) into `world`.
    pub fn instantiate(
        self: *PrefabManager,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        prefab_id: Uuid,
        parent: ecs.Entity,
    ) !ecs.Entity {
        var visited: std.ArrayList(Uuid) = .empty;
        defer visited.deinit(self.gpa);
        return self.instantiateInternal(world, comp_reg, prefab_id, parent, null, &visited);
    }

    fn instantiateInternal(
        self: *PrefabManager,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        prefab_id: Uuid,
        parent: ecs.Entity,
        root_inst_id_opt: ?u64,
        visited: *std.ArrayList(Uuid),
    ) anyerror!ecs.Entity {
        for (visited.items) |vid| {
            if (vid.eql(prefab_id)) return error.CyclicPrefab;
        }
        const pf = self.findPrefab(prefab_id) orelse return error.PrefabNotFound;
        try visited.append(self.gpa, prefab_id);
        defer _ = visited.pop();

        const inst_id = self.next_instance_id;
        self.next_instance_id += 1;
        const root_inst_id = root_inst_id_opt orelse inst_id;

        const uuid_hash = reflect.typeHash(comp_mod.UuidComponent);
        const plink_hash = reflect.typeHash(comp_mod.PrefabLink);

        var src_to_ent: std.AutoHashMapUnmanaged(Uuid, ecs.Entity) = .empty;
        defer src_to_ent.deinit(self.gpa);

        var root_ent: ecs.Entity = .invalid;

        // 1. Spawn entities & attach components + PrefabLink
        for (pf.nodes.items) |node| {
            const ent = try world.spawn();
            try src_to_ent.put(self.gpa, node.source_uuid, ent);
            if (!root_ent.isValid() and node.parent_source_uuid.isNil()) {
                root_ent = ent;
            }
            try world.set(ent, comp_mod.UuidComponent{ .value = self.uuid_gen.next() });
            try world.set(ent, comp_mod.PrefabLink{
                .prefab_path = pf.path,
                .prefab_id = pf.id,
                .instance_id = inst_id,
                .root_instance_id = root_inst_id,
                .source_node_uuid = node.source_uuid,
            });
            for (node.components.items) |cd| {
                if (cd.type_hash.eql(uuid_hash) or cd.type_hash.eql(plink_hash)) continue;
                if (comp_reg.adapter(cd.type_hash)) |ad| {
                    try ad.set_bytes_fn(world, ent, cd.bytes);
                }
            }
        }

        // 2. Wire parent-child relationships within prefab
        for (pf.nodes.items) |node| {
            const ent = src_to_ent.get(node.source_uuid).?;
            if (node.parent_source_uuid.isNil()) {
                if (parent.isValid()) {
                    try hierarchy.setParent(world, ent, parent);
                }
            } else if (src_to_ent.get(node.parent_source_uuid)) |p_ent| {
                try hierarchy.setParent(world, ent, p_ent);
            }
        }

        // 3. Instantiate nested prefab references sharing `root_inst_id`
        for (pf.nested_refs.items) |nref| {
            const attach_parent = if (nref.parent_source_uuid.isNil())
                parent
            else
                (src_to_ent.get(nref.parent_source_uuid) orelse root_ent);
            _ = try self.instantiateInternal(world, comp_reg, nref.child_prefab_id, attach_parent, root_inst_id, visited);
        }

        if (!root_ent.isValid() and pf.nodes.items.len > 0) {
            root_ent = src_to_ent.get(pf.nodes.items[0].source_uuid).?;
        }
        return root_ent;
    }

    /// Compares every live entity belonging to `instance_id` (including nested prefab
    /// descendants sharing `root_instance_id`) against its source prefab, recording
    /// sparse field-level `PropertyOverride` entries for differences and removing any
    /// previously stored override whose field was reverted back to the prefab default.
    pub fn captureOverridesFromWorld(
        self: *PrefabManager,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        instance_id: u64,
    ) !usize {
        const uuid_hash = reflect.typeHash(comp_mod.UuidComponent);
        const plink_hash = reflect.typeHash(comp_mod.PrefabLink);
        const pl_store = world.storeConst(comp_mod.PrefabLink) orelse return 0;
        const ents = pl_store.entities();
        const links = pl_store.valuesConst();
        var captured: usize = 0;

        for (ents, links) |ent, pl| {
            if (pl.instance_id != instance_id and pl.root_instance_id != instance_id) continue;
            const pf = self.findPrefab(pl.prefab_id) orelse continue;
            const node = pf.findNode(pl.source_node_uuid) orelse continue;

            for (node.components.items) |cd| {
                if (cd.type_hash.eql(uuid_hash) or cd.type_hash.eql(plink_hash)) continue;
                const desc = comp_reg.reflect_reg.find(cd.type_hash) orelse continue;
                const ad = comp_reg.adapter(cd.type_hash) orelse continue;
                const live_bytes = ad.get_const_bytes_fn(world, ent) orelse continue;
                if (live_bytes.len != cd.bytes.len) continue;

                const diffs = try comp_reg.reflect_reg.diffValues(desc, cd.bytes.ptr, live_bytes.ptr, self.gpa);
                defer reflect.freeDiffs(self.gpa, diffs);
                for (diffs) |d| {
                    try self.setOverride(pl.instance_id, pl.source_node_uuid, cd.type_hash, d.field_name, d.new_bytes);
                    captured += 1;
                }

                // Clear overrides for fields that now match the source prefab default.
                var oi: usize = 0;
                while (oi < self.overrides.items.len) {
                    const ov = &self.overrides.items[oi];
                    if (ov.instance_id == pl.instance_id and
                        ov.source_node_uuid.eql(pl.source_node_uuid) and
                        ov.component_hash.eql(cd.type_hash))
                    {
                        var still_diff = false;
                        for (diffs) |d| {
                            if (std.mem.eql(u8, d.field_name, ov.field_name.slice())) {
                                still_diff = true;
                                break;
                            }
                        }
                        if (!still_diff) {
                            ov.deinit(self.gpa);
                            _ = self.overrides.orderedRemove(oi);
                            continue;
                        }
                    }
                    oi += 1;
                }
            }
        }
        return captured;
    }

    /// Propagates updated field values from `prefab_id` to all live instances in `world`,
    /// preserving every field that has a sparse `PropertyOverride`.
    pub fn propagatePrefab(
        self: *const PrefabManager,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        prefab_id: Uuid,
    ) !usize {
        const uuid_hash = reflect.typeHash(comp_mod.UuidComponent);
        const plink_hash = reflect.typeHash(comp_mod.PrefabLink);
        const pf = self.findPrefab(prefab_id) orelse return error.PrefabNotFound;
        const pl_store = world.storeConst(comp_mod.PrefabLink) orelse return 0;
        const ents = pl_store.entities();
        const links = pl_store.valuesConst();
        var updated_entities: usize = 0;

        for (ents, links) |ent, pl| {
            if (!pl.prefab_id.eql(prefab_id)) continue;
            const node = pf.findNode(pl.source_node_uuid) orelse continue;
            var touched = false;

            for (node.components.items) |cd| {
                if (cd.type_hash.eql(uuid_hash) or cd.type_hash.eql(plink_hash)) continue;
                const desc = comp_reg.reflect_reg.find(cd.type_hash) orelse continue;
                const ad = comp_reg.adapter(cd.type_hash) orelse continue;
                const live_bytes = ad.get_mut_bytes_fn(world, ent) orelse continue;
                if (live_bytes.len != cd.bytes.len) continue;

                for (desc.fields) |*f| {
                    if (f.meta.transient) continue;
                    if (self.hasOverride(pl.instance_id, pl.source_node_uuid, cd.type_hash, f.name)) continue;
                    const src_field = reflect.TypeRegistry.getFieldBytes(cd.bytes.ptr, f);
                    try reflect.TypeRegistry.setFieldBytes(live_bytes.ptr, f, src_field);
                }
                touched = true;
            }
            if (touched) updated_entities += 1;
        }
        return updated_entities;
    }
};
