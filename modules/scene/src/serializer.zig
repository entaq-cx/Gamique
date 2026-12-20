//! Deterministic text serialization (`.gscene`, `.gprefab`, `.gproj`),
//! fast cooked binary format (`.gbin`), and versioned `SaveGameArchive` with `XxHash64`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const uuid_mod = @import("uuid.zig");
const hierarchy = @import("hierarchy.zig");
const comp_mod = @import("components.zig");
const prefab_mod = @import("prefab.zig");

pub const Uuid = uuid_mod.Uuid;
pub const NameStr = uuid_mod.NameStr;
pub const PathStr = uuid_mod.PathStr;

pub const SceneMeta = struct {
    name: []const u8 = "Untitled",
    format_version: u32 = 1,
};

pub const ProjectConfig = struct {
    name: NameStr = NameStr.fromSlice("GamiqueGame"),
    version: NameStr = NameStr.fromSlice("0.1.0"),
    entry_scene: PathStr = PathStr.fromSlice("assets/scenes/main.gscene"),
    asset_root: PathStr = PathStr.fromSlice("assets"),
    fixed_hz: u32 = 60,
    default_width: u32 = 1280,
    default_height: u32 = 720,
};

fn isInternalSkipComponent(name: []const u8) bool {
    return std.mem.eql(u8, name, "gamique.scene.Parent") or
        std.mem.eql(u8, name, "gamique.scene.HierarchyLink") or
        std.mem.eql(u8, name, "gamique.scene.GlobalTransform2D") or
        std.mem.eql(u8, name, "gamique.scene.GlobalTransform3D");
}

fn appendFmt(out: *std.ArrayList(u8), gpa: Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print(fmt, args) catch |err| switch (err) {
        error.WriteFailed => {
            const dyn = try std.fmt.allocPrint(gpa, fmt, args);
            defer gpa.free(dyn);
            try out.appendSlice(gpa, dyn);
            return;
        },
    };
    try out.appendSlice(gpa, w.buffered());
}

// ---------------------------------------------------------------------------
// Project config (`.gproj`)
// ---------------------------------------------------------------------------

pub fn serializeProjectText(gpa: Allocator, cfg: ProjectConfig) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendFmt(&out, gpa, "GPROJ 1\n", .{});
    try appendFmt(&out, gpa, "name={s}\n", .{cfg.name.slice()});
    try appendFmt(&out, gpa, "version={s}\n", .{cfg.version.slice()});
    try appendFmt(&out, gpa, "entry_scene={s}\n", .{cfg.entry_scene.slice()});
    try appendFmt(&out, gpa, "asset_root={s}\n", .{cfg.asset_root.slice()});
    try appendFmt(&out, gpa, "fixed_hz={d}\n", .{cfg.fixed_hz});
    try appendFmt(&out, gpa, "default_width={d}\n", .{cfg.default_width});
    try appendFmt(&out, gpa, "default_height={d}\n", .{cfg.default_height});
    return out.toOwnedSlice(gpa);
}

pub fn deserializeProjectText(text: []const u8) !ProjectConfig {
    var cfg: ProjectConfig = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trim(u8, lines.next() orelse return error.InvalidProjectFile, " \t\r");
    if (!std.mem.startsWith(u8, first, "GPROJ ")) return error.InvalidProjectFile;

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, k, "name")) cfg.name = NameStr.fromSlice(v) else if (std.mem.eql(u8, k, "version")) cfg.version = NameStr.fromSlice(v) else if (std.mem.eql(u8, k, "entry_scene")) cfg.entry_scene = PathStr.fromSlice(v) else if (std.mem.eql(u8, k, "asset_root")) cfg.asset_root = PathStr.fromSlice(v) else if (std.mem.eql(u8, k, "fixed_hz")) cfg.fixed_hz = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, k, "default_width")) cfg.default_width = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, k, "default_height")) cfg.default_height = try std.fmt.parseInt(u32, v, 10);
    }
    return cfg;
}

// ---------------------------------------------------------------------------
// Deterministic text scene format (`.gscene`)
// ---------------------------------------------------------------------------

const SortedEntity = struct {
    entity: ecs.Entity,
    uuid: Uuid,
};

fn collectSortedEntities(gpa: Allocator, world: *const ecs.World) ![]SortedEntity {
    var list: std.ArrayList(SortedEntity) = .empty;
    errdefer list.deinit(gpa);

    if (world.storeConst(comp_mod.UuidComponent)) |us| {
        const ents = us.entities();
        const vals = us.valuesConst();
        for (ents, vals) |e, u| {
            if (!world.isAlive(e)) continue;
            try list.append(gpa, .{ .entity = e, .uuid = u.value });
        }
    }

    std.mem.sort(SortedEntity, list.items, {}, struct {
        fn lessThan(_: void, a: SortedEntity, b: SortedEntity) bool {
            return a.uuid.order(b.uuid) == .lt;
        }
    }.lessThan);
    return list.toOwnedSlice(gpa);
}

fn formatValueToList(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    reg: *const reflect.TypeRegistry,
    field: *const reflect.FieldDesc,
    bytes: []const u8,
) !void {
    var aw = std.Io.Writer.Allocating.fromArrayList(gpa, out);
    defer out.* = aw.toArrayList();
    try reg.formatFieldValue(&aw.writer, field, bytes);
}

fn collectSortedOverrides(gpa: Allocator, pm: *const prefab_mod.PrefabManager) ![]*const prefab_mod.PropertyOverride {
    const list = try gpa.alloc(*const prefab_mod.PropertyOverride, pm.overrides.items.len);
    for (pm.overrides.items, 0..) |*ov, i| list[i] = ov;
    std.mem.sort(*const prefab_mod.PropertyOverride, list, {}, struct {
        fn lessThan(_: void, a: *const prefab_mod.PropertyOverride, b: *const prefab_mod.PropertyOverride) bool {
            if (a.instance_id != b.instance_id) return a.instance_id < b.instance_id;
            const uord = a.source_node_uuid.order(b.source_node_uuid);
            if (uord != .eq) return uord == .lt;
            if (a.component_hash.toU64() != b.component_hash.toU64()) return a.component_hash.toU64() < b.component_hash.toU64();
            return std.mem.order(u8, a.field_name.slice(), b.field_name.slice()) == .lt;
        }
    }.lessThan);
    return list;
}

pub fn serializeSceneText(
    gpa: Allocator,
    world: *const ecs.World,
    comp_reg: *const comp_mod.ComponentRegistry,
    prefab_mgr: ?*const prefab_mod.PrefabManager,
    meta: SceneMeta,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try appendFmt(&out, gpa, "GSCENE {d}\nname={s}\n\n", .{ meta.format_version, meta.name });

    const entities = try collectSortedEntities(gpa, world);
    defer gpa.free(entities);

    const adapters = try comp_reg.listAdaptersSorted(gpa);
    defer gpa.free(adapters);

    var uuid_buf: [36]u8 = undefined;
    var puuid_buf: [36]u8 = undefined;

    for (entities) |se| {
        const p_ent = hierarchy.getParent(world, se.entity);
        var p_uuid: Uuid = Uuid.nil;
        if (p_ent.isValid()) {
            if (world.storeConst(comp_mod.UuidComponent)) |us| {
                if (us.getConst(p_ent)) |pu| p_uuid = pu.value;
            }
        }
        try appendFmt(&out, gpa, "[entity {s}]\n", .{se.uuid.toHex(&uuid_buf)});
        if (!p_uuid.isNil()) {
            try appendFmt(&out, gpa, "parent={s}\n", .{p_uuid.toHex(&puuid_buf)});
        }

        for (adapters) |ad| {
            if (isInternalSkipComponent(ad.name)) continue;
            if (std.mem.eql(u8, ad.name, "gamique.scene.UuidComponent")) continue;
            const bytes = ad.get_const_bytes_fn(world, se.entity) orelse continue;
            const desc = comp_reg.reflect_reg.find(ad.hash) orelse continue;

            try appendFmt(&out, gpa, "comp {s}\n", .{ad.name});
            for (desc.fields) |*f| {
                if (f.meta.transient) continue;
                try appendFmt(&out, gpa, "  {s} = ", .{f.name});
                try formatValueToList(&out, gpa, comp_reg.reflect_reg, f, reflect.TypeRegistry.getFieldBytes(bytes.ptr, f));
                try out.append(gpa, '\n');
            }
        }
        try out.append(gpa, '\n');
    }

    if (prefab_mgr) |pm| {
        const sorted_ovs = try collectSortedOverrides(gpa, pm);
        defer gpa.free(sorted_ovs);
        var hex_buf: [36]u8 = undefined;
        for (sorted_ovs) |ov| {
            const desc = comp_reg.reflect_reg.find(ov.component_hash) orelse continue;
            const field = reflect.TypeRegistry.findField(desc, ov.field_name.slice()) orelse continue;
            try appendFmt(&out, gpa, "[override {d} {s} {s} {s}]\nvalue = ", .{
                ov.instance_id,
                ov.source_node_uuid.toHex(&hex_buf),
                desc.name,
                ov.field_name.slice(),
            });
            try formatValueToList(&out, gpa, comp_reg.reflect_reg, field, ov.value_bytes);
            try out.append(gpa, '\n');
        }
    }

    return out.toOwnedSlice(gpa);
}

pub fn deserializeSceneText(
    gpa: Allocator,
    text: []const u8,
    world: *ecs.World,
    comp_reg: *const comp_mod.ComponentRegistry,
    prefab_mgr: ?*prefab_mod.PrefabManager,
) !SceneMeta {
    var meta: SceneMeta = .{};
    var uuid_to_ent: std.AutoHashMapUnmanaged(Uuid, ecs.Entity) = .empty;
    defer uuid_to_ent.deinit(gpa);

    const PendingParent = struct { child: ecs.Entity, parent_uuid: Uuid };
    var pending_parents: std.ArrayList(PendingParent) = .empty;
    defer pending_parents.deinit(gpa);

    var cur_ent: ecs.Entity = .invalid;
    var cur_comp_hash: reflect.TypeHash = .invalid;
    var cur_override: ?struct {
        inst_id: u64,
        src_uuid: Uuid,
        comp_hash: reflect.TypeHash,
        field_name: []const u8,
    } = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = std.mem.trim(u8, lines.next() orelse return error.InvalidSceneFile, " \t\r");
    if (!std.mem.startsWith(u8, header, "GSCENE ")) return error.InvalidSceneFile;
    meta.format_version = std.fmt.parseInt(u32, header["GSCENE ".len..], 10) catch 1;

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.startsWith(u8, line, "[entity ") and line[line.len - 1] == ']') {
            const id_str = line["[entity ".len .. line.len - 1];
            const id = try Uuid.parse(id_str);
            cur_ent = try world.spawn();
            cur_comp_hash = .invalid;
            cur_override = null;
            try world.set(cur_ent, comp_mod.UuidComponent{ .value = id });
            try uuid_to_ent.put(gpa, id, cur_ent);
            continue;
        }

        if (std.mem.startsWith(u8, line, "[override ") and line[line.len - 1] == ']') {
            cur_ent = .invalid;
            cur_comp_hash = .invalid;
            const inner = line["[override ".len .. line.len - 1];
            var toks = std.mem.tokenizeScalar(u8, inner, ' ');
            const inst_s = toks.next() orelse return error.InvalidSceneFile;
            const src_s = toks.next() orelse return error.InvalidSceneFile;
            const comp_name = toks.next() orelse return error.InvalidSceneFile;
            const field_name = toks.next() orelse return error.InvalidSceneFile;
            const desc = comp_reg.reflect_reg.findByName(comp_name) orelse {
                cur_override = null;
                continue;
            };
            cur_override = .{
                .inst_id = try std.fmt.parseInt(u64, inst_s, 10),
                .src_uuid = try Uuid.parse(src_s),
                .comp_hash = desc.hash,
                .field_name = field_name,
            };
            continue;
        }

        if (std.mem.startsWith(u8, line, "comp ")) {
            const comp_name = std.mem.trim(u8, line["comp ".len..], " \t");
            cur_comp_hash = .invalid;
            if (cur_ent.isValid()) {
                if (comp_reg.adapterByName(comp_name)) |ad| {
                    if (comp_reg.reflect_reg.find(ad.hash)) |desc| {
                        const buf = try gpa.alloc(u8, ad.size);
                        defer gpa.free(buf);
                        desc.default_fn(buf.ptr);
                        try ad.set_bytes_fn(world, cur_ent, buf);
                        cur_comp_hash = ad.hash;
                    }
                }
            }
            continue;
        }

        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");

            if (cur_override) |ov| {
                if (std.mem.eql(u8, key, "value")) {
                    if (prefab_mgr) |pm| {
                        if (comp_reg.reflect_reg.find(ov.comp_hash)) |desc| {
                            if (reflect.TypeRegistry.findField(desc, ov.field_name)) |f| {
                                const fbuf = try gpa.alloc(u8, f.size);
                                defer gpa.free(fbuf);
                                @memset(fbuf, 0);
                                try comp_reg.reflect_reg.parseFieldValue(val, f, fbuf);
                                try pm.setOverride(ov.inst_id, ov.src_uuid, ov.comp_hash, ov.field_name, fbuf);
                            }
                        }
                    }
                }
                continue;
            }

            if (!cur_ent.isValid() and std.mem.eql(u8, key, "name")) {
                meta.name = val;
                continue;
            }

            if (cur_ent.isValid() and !cur_comp_hash.isValid() and std.mem.eql(u8, key, "parent")) {
                try pending_parents.append(gpa, .{
                    .child = cur_ent,
                    .parent_uuid = try Uuid.parse(val),
                });
                continue;
            }

            if (cur_ent.isValid() and cur_comp_hash.isValid()) {
                const desc = comp_reg.reflect_reg.find(cur_comp_hash) orelse continue;
                const ad = comp_reg.adapter(cur_comp_hash) orelse continue;
                const f = reflect.TypeRegistry.findField(desc, key) orelse continue;
                if (ad.get_mut_bytes_fn(world, cur_ent)) |dst| {
                    try comp_reg.reflect_reg.parseFieldValue(val, f, dst[f.offset .. f.offset + f.size]);
                }
            }
        }
    }

    for (pending_parents.items) |pp| {
        if (uuid_to_ent.get(pp.parent_uuid)) |p_ent| {
            try hierarchy.setParent(world, pp.child, p_ent);
        }
    }

    if (prefab_mgr) |pm| {
        pm.syncNextInstanceId(world);
    }

    return meta;
}

// ---------------------------------------------------------------------------
// Deterministic text prefab format (`.gprefab`)
// ---------------------------------------------------------------------------

pub fn serializePrefabText(
    gpa: Allocator,
    asset: *const prefab_mod.PrefabAsset,
    comp_reg: *const comp_mod.ComponentRegistry,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var uuid_buf: [36]u8 = undefined;
    var puuid_buf: [36]u8 = undefined;

    try appendFmt(&out, gpa, "GPREFAB 1\nid={s}\nname={s}\npath={s}\n\n", .{
        asset.id.toHex(&uuid_buf),
        asset.name.slice(),
        asset.path.slice(),
    });

    const sorted_nodes = try gpa.alloc(*const prefab_mod.PrefabNode, asset.nodes.items.len);
    defer gpa.free(sorted_nodes);
    for (asset.nodes.items, 0..) |*n, i| sorted_nodes[i] = n;
    std.mem.sort(*const prefab_mod.PrefabNode, sorted_nodes, {}, struct {
        fn lessThan(_: void, a: *const prefab_mod.PrefabNode, b: *const prefab_mod.PrefabNode) bool {
            return a.source_uuid.order(b.source_uuid) == .lt;
        }
    }.lessThan);

    for (sorted_nodes) |node| {
        try appendFmt(&out, gpa, "[node {s}]\n", .{node.source_uuid.toHex(&uuid_buf)});
        if (!node.parent_source_uuid.isNil()) {
            try appendFmt(&out, gpa, "parent={s}\n", .{node.parent_source_uuid.toHex(&puuid_buf)});
        }
        const CompSortItem = struct {
            name: []const u8,
            desc: *const reflect.TypeDesc,
            cd: *const prefab_mod.PrefabComponentData,
        };
        var sorted_comps: std.ArrayList(CompSortItem) = .empty;
        defer sorted_comps.deinit(gpa);
        for (node.components.items) |*cd| {
            const desc = comp_reg.reflect_reg.find(cd.type_hash) orelse continue;
            try sorted_comps.append(gpa, .{ .name = desc.name, .desc = desc, .cd = cd });
        }
        std.mem.sort(CompSortItem, sorted_comps.items, {}, struct {
            fn lessThan(_: void, a: CompSortItem, b: CompSortItem) bool {
                const ord = std.mem.order(u8, a.name, b.name);
                if (ord != .eq) return ord == .lt;
                return a.cd.type_hash.toU64() < b.cd.type_hash.toU64();
            }
        }.lessThan);
        for (sorted_comps.items) |item| {
            try appendFmt(&out, gpa, "comp {s}\n", .{item.name});
            for (item.desc.fields) |*f| {
                if (f.meta.transient) continue;
                try appendFmt(&out, gpa, "  {s} = ", .{f.name});
                try formatValueToList(&out, gpa, comp_reg.reflect_reg, f, reflect.TypeRegistry.getFieldBytes(item.cd.bytes.ptr, f));
                try out.append(gpa, '\n');
            }
        }
        try out.append(gpa, '\n');
    }

    const sorted_refs = try gpa.alloc(*const prefab_mod.NestedPrefabRef, asset.nested_refs.items.len);
    defer gpa.free(sorted_refs);
    for (asset.nested_refs.items, 0..) |*nr, i| sorted_refs[i] = nr;
    std.mem.sort(*const prefab_mod.NestedPrefabRef, sorted_refs, {}, struct {
        fn lessThan(_: void, a: *const prefab_mod.NestedPrefabRef, b: *const prefab_mod.NestedPrefabRef) bool {
            const o1 = a.node_uuid.order(b.node_uuid);
            if (o1 != .eq) return o1 == .lt;
            const o2 = a.parent_source_uuid.order(b.parent_source_uuid);
            if (o2 != .eq) return o2 == .lt;
            return a.child_prefab_id.order(b.child_prefab_id) == .lt;
        }
    }.lessThan);

    for (sorted_refs) |nr| {
        try appendFmt(&out, gpa, "[nested {s} {s} {s}]\n", .{
            nr.node_uuid.toHex(&uuid_buf),
            nr.parent_source_uuid.toHex(&puuid_buf),
            blk: {
                var cb: [36]u8 = undefined;
                break :blk nr.child_prefab_id.toHex(&cb);
            },
        });
    }
    return out.toOwnedSlice(gpa);
}

pub fn deserializePrefabText(
    gpa: Allocator,
    text: []const u8,
    comp_reg: *const comp_mod.ComponentRegistry,
) !prefab_mod.PrefabAsset {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = std.mem.trim(u8, lines.next() orelse return error.InvalidPrefabFile, " \t\r");
    if (!std.mem.startsWith(u8, header, "GPREFAB ")) return error.InvalidPrefabFile;

    var asset = prefab_mod.PrefabAsset.init(Uuid.nil, "", "");
    errdefer asset.deinit(gpa);

    var cur_node_idx: ?usize = null;
    var cur_comp_hash: reflect.TypeHash = .invalid;

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.startsWith(u8, line, "[node ") and line[line.len - 1] == ']') {
            const nid = try Uuid.parse(line["[node ".len .. line.len - 1]);
            cur_node_idx = asset.nodes.items.len;
            cur_comp_hash = .invalid;
            try asset.nodes.append(gpa, .{ .source_uuid = nid });
            continue;
        }
        if (std.mem.startsWith(u8, line, "[nested ") and line[line.len - 1] == ']') {
            var toks = std.mem.tokenizeScalar(u8, line["[nested ".len .. line.len - 1], ' ');
            const n_id = try Uuid.parse(toks.next() orelse return error.InvalidPrefabFile);
            const p_id = try Uuid.parse(toks.next() orelse return error.InvalidPrefabFile);
            const c_id = try Uuid.parse(toks.next() orelse return error.InvalidPrefabFile);
            try asset.nested_refs.append(gpa, .{ .node_uuid = n_id, .parent_source_uuid = p_id, .child_prefab_id = c_id });
            continue;
        }
        if (std.mem.startsWith(u8, line, "comp ")) {
            const cname = std.mem.trim(u8, line["comp ".len..], " \t");
            cur_comp_hash = .invalid;
            if (cur_node_idx) |idx| {
                if (comp_reg.reflect_reg.findByName(cname)) |desc| {
                    const buf = try gpa.alloc(u8, desc.size);
                    defer gpa.free(buf);
                    desc.default_fn(buf.ptr);
                    try asset.nodes.items[idx].setComponent(gpa, desc.hash, buf);
                    cur_comp_hash = desc.hash;
                }
            }
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const k = std.mem.trim(u8, line[0..eq], " \t");
            const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (cur_node_idx == null) {
                if (std.mem.eql(u8, k, "id")) asset.id = try Uuid.parse(v) else if (std.mem.eql(u8, k, "name")) asset.name = NameStr.fromSlice(v) else if (std.mem.eql(u8, k, "path")) asset.path = PathStr.fromSlice(v);
            } else if (!cur_comp_hash.isValid() and std.mem.eql(u8, k, "parent")) {
                asset.nodes.items[cur_node_idx.?].parent_source_uuid = try Uuid.parse(v);
            } else if (cur_comp_hash.isValid()) {
                const desc = comp_reg.reflect_reg.find(cur_comp_hash) orelse continue;
                const f = reflect.TypeRegistry.findField(desc, k) orelse continue;
                for (asset.nodes.items[cur_node_idx.?].components.items) |*cd| {
                    if (cd.type_hash.eql(cur_comp_hash)) {
                        try comp_reg.reflect_reg.parseFieldValue(v, f, cd.bytes[f.offset .. f.offset + f.size]);
                        break;
                    }
                }
            }
        }
    }
    return asset;
}

// ---------------------------------------------------------------------------
// Fast cooked binary scene format (`.gbin`) with `XxHash64` checksum
// ---------------------------------------------------------------------------

const gbin_magic: [4]u8 = .{ 'G', 'B', 'I', 'N' };
const gbin_header_size: usize = 24; // magic(4) + ver(4) + count(4) + payload_len(4) + checksum(8)

fn appendInt(out: *std.ArrayList(u8), gpa: Allocator, comptime T: type, val: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, val, .little);
    try out.appendSlice(gpa, &b);
}

fn readIntChecked(data: []const u8, pos: *usize, comptime T: type) !T {
    const end = std.math.add(usize, pos.*, @sizeOf(T)) catch return error.TruncatedData;
    if (end > data.len) return error.TruncatedData;
    const v = std.mem.readInt(T, data[pos.*..][0..@sizeOf(T)], .little);
    pos.* = end;
    return v;
}

fn readSliceChecked(data: []const u8, pos: *usize, len: usize) ![]const u8 {
    const end = std.math.add(usize, pos.*, len) catch return error.TruncatedData;
    if (end > data.len) return error.TruncatedData;
    const s = data[pos.*..end];
    pos.* = end;
    return s;
}

pub fn serializeSceneBinary(
    gpa: Allocator,
    world: *const ecs.World,
    comp_reg: *const comp_mod.ComponentRegistry,
    prefab_mgr: ?*const prefab_mod.PrefabManager,
    meta: SceneMeta,
) ![]u8 {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);

    try appendInt(&payload, gpa, u32, @intCast(meta.name.len));
    try payload.appendSlice(gpa, meta.name);

    const entities = try collectSortedEntities(gpa, world);
    defer gpa.free(entities);
    const adapters = try comp_reg.listAdaptersSorted(gpa);
    defer gpa.free(adapters);

    for (entities) |se| {
        try payload.appendSlice(gpa, &se.uuid.bytes);
        var p_uuid: Uuid = Uuid.nil;
        const p_ent = hierarchy.getParent(world, se.entity);
        if (p_ent.isValid()) {
            if (world.storeConst(comp_mod.UuidComponent)) |us| {
                if (us.getConst(p_ent)) |pu| p_uuid = pu.value;
            }
        }
        try payload.appendSlice(gpa, &p_uuid.bytes);

        var comp_count: u32 = 0;
        for (adapters) |ad| {
            if (isInternalSkipComponent(ad.name) or std.mem.eql(u8, ad.name, "gamique.scene.UuidComponent")) continue;
            if (ad.has_fn(world, se.entity)) comp_count += 1;
        }
        try appendInt(&payload, gpa, u32, comp_count);

        for (adapters) |ad| {
            if (isInternalSkipComponent(ad.name) or std.mem.eql(u8, ad.name, "gamique.scene.UuidComponent")) continue;
            const bytes = ad.get_const_bytes_fn(world, se.entity) orelse continue;
            try appendInt(&payload, gpa, u64, ad.hash.toU64());
            try appendInt(&payload, gpa, u32, @intCast(bytes.len));
            try payload.appendSlice(gpa, bytes);
        }
    }

    if (prefab_mgr) |pm| {
        const sorted_ovs = try collectSortedOverrides(gpa, pm);
        defer gpa.free(sorted_ovs);
        try appendInt(&payload, gpa, u32, @intCast(sorted_ovs.len));
        for (sorted_ovs) |ov| {
            const fname = ov.field_name.slice();
            try appendInt(&payload, gpa, u64, ov.instance_id);
            try payload.appendSlice(gpa, &ov.source_node_uuid.bytes);
            try appendInt(&payload, gpa, u64, ov.component_hash.toU64());
            try appendInt(&payload, gpa, u32, @intCast(fname.len));
            try payload.appendSlice(gpa, fname);
            try appendInt(&payload, gpa, u32, @intCast(ov.value_bytes.len));
            try payload.appendSlice(gpa, ov.value_bytes);
        }
    } else {
        try appendInt(&payload, gpa, u32, 0);
    }

    const checksum = std.hash.XxHash64.hash(0, payload.items);
    var out = try gpa.alloc(u8, gbin_header_size + payload.items.len);
    @memcpy(out[0..4], &gbin_magic);
    std.mem.writeInt(u32, out[4..8], meta.format_version, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(entities.len), .little);
    std.mem.writeInt(u32, out[12..16], @intCast(payload.items.len), .little);
    std.mem.writeInt(u64, out[16..24], checksum, .little);
    @memcpy(out[gbin_header_size..], payload.items);
    return out;
}

pub fn deserializeSceneBinary(
    gpa: Allocator,
    bytes: []const u8,
    world: *ecs.World,
    comp_reg: *const comp_mod.ComponentRegistry,
    prefab_mgr: ?*prefab_mod.PrefabManager,
) !SceneMeta {
    if (bytes.len < gbin_header_size) return error.InvalidBinaryScene;
    if (!std.mem.eql(u8, bytes[0..4], &gbin_magic)) return error.InvalidBinaryScene;

    const ver = std.mem.readInt(u32, bytes[4..8], .little);
    const entity_count = std.mem.readInt(u32, bytes[8..12], .little);
    const payload_len = std.mem.readInt(u32, bytes[12..16], .little);
    const expected_hash = std.mem.readInt(u64, bytes[16..24], .little);
    const total_len = std.math.add(usize, gbin_header_size, payload_len) catch return error.TruncatedData;
    if (bytes.len < total_len) return error.TruncatedData;

    const payload = bytes[gbin_header_size..total_len];
    if (std.hash.XxHash64.hash(0, payload) != expected_hash) return error.CorruptChecksum;

    var pos: usize = 0;
    const name_len = try readIntChecked(payload, &pos, u32);
    const name_slice = try readSliceChecked(payload, &pos, name_len);

    var uuid_to_ent: std.AutoHashMapUnmanaged(Uuid, ecs.Entity) = .empty;
    defer uuid_to_ent.deinit(gpa);
    const PendingParent = struct { child: ecs.Entity, parent_uuid: Uuid };
    var pending_parents: std.ArrayList(PendingParent) = .empty;
    defer pending_parents.deinit(gpa);

    for (0..entity_count) |_| {
        const u_bytes = try readSliceChecked(payload, &pos, 16);
        const p_bytes = try readSliceChecked(payload, &pos, 16);
        var uid: Uuid = .{};
        var pid: Uuid = .{};
        @memcpy(&uid.bytes, u_bytes);
        @memcpy(&pid.bytes, p_bytes);

        const ent = try world.spawn();
        try world.set(ent, comp_mod.UuidComponent{ .value = uid });
        try uuid_to_ent.put(gpa, uid, ent);
        if (!pid.isNil()) {
            try pending_parents.append(gpa, .{ .child = ent, .parent_uuid = pid });
        }

        const comp_count = try readIntChecked(payload, &pos, u32);
        for (0..comp_count) |_| {
            const th = reflect.TypeHash.fromU64(try readIntChecked(payload, &pos, u64));
            const csize = try readIntChecked(payload, &pos, u32);
            const cdata = try readSliceChecked(payload, &pos, csize);
            if (comp_reg.adapter(th)) |ad| {
                if (isInternalSkipComponent(ad.name) or std.mem.eql(u8, ad.name, "gamique.scene.UuidComponent")) continue;
                if (ad.size == csize) {
                    const tmp = try gpa.alloc(u8, csize);
                    defer gpa.free(tmp);
                    @memcpy(tmp, cdata);
                    if (comp_reg.reflect_reg.find(th)) |desc| {
                        try comp_reg.reflect_reg.validateAndSanitizeBytes(desc, tmp);
                    }
                    try ad.set_bytes_fn(world, ent, tmp);
                }
            }
        }
    }

    // Optional trailing prefab overrides section (present in current .gbin payloads).
    if (pos < payload.len) {
        const override_count = try readIntChecked(payload, &pos, u32);
        for (0..override_count) |_| {
            const inst_id = try readIntChecked(payload, &pos, u64);
            const src_bytes = try readSliceChecked(payload, &pos, 16);
            var src_uuid: Uuid = .{};
            @memcpy(&src_uuid.bytes, src_bytes);
            const comp_hash = reflect.TypeHash.fromU64(try readIntChecked(payload, &pos, u64));
            const fname_len = try readIntChecked(payload, &pos, u32);
            const fname = try readSliceChecked(payload, &pos, fname_len);
            const vlen = try readIntChecked(payload, &pos, u32);
            const vdata = try readSliceChecked(payload, &pos, vlen);

            if (prefab_mgr) |pm| {
                if (comp_reg.reflect_reg.find(comp_hash)) |desc| {
                    if (reflect.TypeRegistry.findField(desc, fname)) |f| {
                        if (vlen == f.size) {
                            const tmp = try gpa.alloc(u8, vlen);
                            defer gpa.free(tmp);
                            @memcpy(tmp, vdata);
                            try comp_reg.reflect_reg.validateAndSanitizeField(f, tmp);
                            try pm.setOverride(inst_id, src_uuid, comp_hash, fname, tmp);
                        }
                    }
                }
            }
        }
    }

    for (pending_parents.items) |pp| {
        if (uuid_to_ent.get(pp.parent_uuid)) |p_ent| {
            try hierarchy.setParent(world, pp.child, p_ent);
        }
    }

    if (prefab_mgr) |pm| {
        pm.syncNextInstanceId(world);
    }

    return .{ .name = name_slice, .format_version = ver };
}

// ---------------------------------------------------------------------------
// Versioned `SaveGameArchive` with `XxHash64` checksums
// ---------------------------------------------------------------------------

const gsav_magic: [4]u8 = .{ 'G', 'S', 'A', 'V' };
const gsav_header_size: usize = 32; // magic(4)+archive_ver(4)+game_ver(4)+chunk_count(4)+timestamp(8)+checksum(8)

pub const SaveChunk = struct {
    name: []u8,
    version: u32,
    data: []u8,

    pub fn deinit(self: *SaveChunk, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.data);
    }
};

pub const SaveGameArchive = struct {
    gpa: Allocator,
    archive_version: u32 = 1,
    game_version: u32 = 1,
    timestamp_unix: i64 = 0,
    chunks: std.ArrayList(SaveChunk) = .empty,

    pub fn init(gpa: Allocator, game_version: u32, timestamp_unix: i64) SaveGameArchive {
        return .{
            .gpa = gpa,
            .archive_version = 1,
            .game_version = game_version,
            .timestamp_unix = timestamp_unix,
        };
    }

    pub fn deinit(self: *SaveGameArchive) void {
        for (self.chunks.items) |*c| c.deinit(self.gpa);
        self.chunks.deinit(self.gpa);
    }

    pub fn putChunk(self: *SaveGameArchive, name: []const u8, version: u32, data: []const u8) !void {
        for (self.chunks.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) {
                const duped = try self.gpa.dupe(u8, data);
                self.gpa.free(c.data);
                c.data = duped;
                c.version = version;
                return;
            }
        }
        const ncopy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(ncopy);
        const dcopy = try self.gpa.dupe(u8, data);
        errdefer self.gpa.free(dcopy);
        try self.chunks.append(self.gpa, .{ .name = ncopy, .version = version, .data = dcopy });
    }

    pub fn getChunk(self: *const SaveGameArchive, name: []const u8) ?*const SaveChunk {
        for (self.chunks.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    pub fn putPod(self: *SaveGameArchive, comptime T: type, name: []const u8, version: u32, value: T) !void {
        try self.putChunk(name, version, std.mem.asBytes(&value));
    }

    pub fn getPod(self: *const SaveGameArchive, comptime T: type, name: []const u8) ?T {
        const ch = self.getChunk(name) orelse return null;
        if (ch.data.len != @sizeOf(T)) return null;
        var v: T = undefined;
        @memcpy(std.mem.asBytes(&v), ch.data);
        return v;
    }

    pub fn putScene(
        self: *SaveGameArchive,
        name: []const u8,
        world: *const ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        prefab_mgr: ?*const prefab_mod.PrefabManager,
        meta: SceneMeta,
    ) !void {
        const bin = try serializeSceneBinary(self.gpa, world, comp_reg, prefab_mgr, meta);
        defer self.gpa.free(bin);
        try self.putChunk(name, meta.format_version, bin);
    }

    pub fn loadScene(
        self: *const SaveGameArchive,
        name: []const u8,
        world: *ecs.World,
        comp_reg: *const comp_mod.ComponentRegistry,
        prefab_mgr: ?*prefab_mod.PrefabManager,
    ) !SceneMeta {
        const ch = self.getChunk(name) orelse return error.ChunkNotFound;
        return deserializeSceneBinary(self.gpa, ch.data, world, comp_reg, prefab_mgr);
    }

    pub fn migrateChunk(
        self: *SaveGameArchive,
        name: []const u8,
        target_version: u32,
        migrate_fn: *const fn (gpa: Allocator, old_version: u32, old_data: []const u8) anyerror![]u8,
    ) !bool {
        for (self.chunks.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) {
                if (c.version >= target_version) return false;
                const next = try migrate_fn(self.gpa, c.version, c.data);
                self.gpa.free(c.data);
                c.data = next;
                c.version = target_version;
                return true;
            }
        }
        return false;
    }

    pub fn encode(self: *const SaveGameArchive, gpa: Allocator) ![]u8 {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(gpa);

        for (self.chunks.items) |c| {
            try appendInt(&payload, gpa, u32, @intCast(c.name.len));
            try payload.appendSlice(gpa, c.name);
            try appendInt(&payload, gpa, u32, c.version);
            try appendInt(&payload, gpa, u32, @intCast(c.data.len));
            try payload.appendSlice(gpa, c.data);
        }

        const checksum = std.hash.XxHash64.hash(0, payload.items);
        var out = try gpa.alloc(u8, gsav_header_size + payload.items.len);
        @memcpy(out[0..4], &gsav_magic);
        std.mem.writeInt(u32, out[4..8], self.archive_version, .little);
        std.mem.writeInt(u32, out[8..12], self.game_version, .little);
        std.mem.writeInt(u32, out[12..16], @intCast(self.chunks.items.len), .little);
        std.mem.writeInt(i64, out[16..24], self.timestamp_unix, .little);
        std.mem.writeInt(u64, out[24..32], checksum, .little);
        @memcpy(out[gsav_header_size..], payload.items);
        return out;
    }

    pub fn decode(gpa: Allocator, bytes: []const u8) !SaveGameArchive {
        if (bytes.len < gsav_header_size) return error.InvalidArchive;
        if (!std.mem.eql(u8, bytes[0..4], &gsav_magic)) return error.InvalidArchive;

        const arch_ver = std.mem.readInt(u32, bytes[4..8], .little);
        const game_ver = std.mem.readInt(u32, bytes[8..12], .little);
        const chunk_count = std.mem.readInt(u32, bytes[12..16], .little);
        const ts = std.mem.readInt(i64, bytes[16..24], .little);
        const expected = std.mem.readInt(u64, bytes[24..32], .little);
        const payload = bytes[gsav_header_size..];

        if (std.hash.XxHash64.hash(0, payload) != expected) return error.CorruptChecksum;

        var archive: SaveGameArchive = .{
            .gpa = gpa,
            .archive_version = arch_ver,
            .game_version = game_ver,
            .timestamp_unix = ts,
        };
        errdefer archive.deinit();

        var pos: usize = 0;
        for (0..chunk_count) |_| {
            const nlen = try readIntChecked(payload, &pos, u32);
            const name = try readSliceChecked(payload, &pos, nlen);
            const cver = try readIntChecked(payload, &pos, u32);
            const dlen = try readIntChecked(payload, &pos, u32);
            const data = try readSliceChecked(payload, &pos, dlen);
            try archive.putChunk(name, cver, data);
        }
        return archive;
    }
};
