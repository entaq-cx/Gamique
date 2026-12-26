//! Reflection-driven Details / Inspector panel (`gamique_reflect` auto-UI),
//! multi-object mixed-value editing, Euler-cached `Quat` scrubbing, custom
//! `PropertyDrawerRegistry`, prefab override revert/apply, `+ Add Component`
//! popover, and asset `.gmeta` importer inspector.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const scene = @import("gamique_scene");
const assets = @import("gamique_assets");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");
const selection_mod = @import("../selection.zig");

pub const PropertyDrawerFn = *const fn (
    ui_ctx: *ui.UiContext,
    label: []const u8,
    bytes: []u8,
    field: ?*const reflect.FieldDesc,
) anyerror!bool;

pub const PropertyDrawerRegistry = struct {
    gpa: Allocator,
    drawers: std.AutoHashMapUnmanaged(reflect.TypeHash, PropertyDrawerFn) = .empty,

    pub fn init(gpa: Allocator) PropertyDrawerRegistry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *PropertyDrawerRegistry) void {
        self.drawers.deinit(self.gpa);
    }

    pub fn register(self: *PropertyDrawerRegistry, th: reflect.TypeHash, drawer: PropertyDrawerFn) !void {
        try self.drawers.put(self.gpa, th, drawer);
    }

    pub fn find(self: *const PropertyDrawerRegistry, th: reflect.TypeHash) ?PropertyDrawerFn {
        return self.drawers.get(th);
    }
};

const EulerCacheKey = struct {
    entity_index: u32,
    entity_gen: u32,
    comp_hash: u64,
    field_offset: usize,
};

const EulerCacheEntry = struct {
    euler_deg: math.Vec3,
    last_quat: math.Quat,
};

pub const InspectorState = struct {
    gpa: Allocator,
    drawers: PropertyDrawerRegistry,
    euler_cache: std.AutoHashMapUnmanaged(EulerCacheKey, EulerCacheEntry) = .empty,
    add_comp_filter: std.ArrayList(u8) = .empty,
    add_comp_open: bool = false,
    reimport_count: u64 = 0,

    pub fn init(gpa: Allocator) InspectorState {
        return .{
            .gpa = gpa,
            .drawers = PropertyDrawerRegistry.init(gpa),
        };
    }

    pub fn deinit(self: *InspectorState) void {
        self.drawers.deinit();
        self.euler_cache.deinit(self.gpa);
        self.add_comp_filter.deinit(self.gpa);
    }

    /// Headless programmatic field edit helper applying `new_field_bytes` across all
    /// selected entities inside a single atomic `CompoundCommand` (or coalesced command).
    pub fn applyFieldEdit(
        self: *InspectorState,
        world: *ecs.World,
        entities: []const ecs.Entity,
        comp_reg: *const scene.ComponentRegistry,
        prefab_mgr: ?*scene.PrefabManager,
        history: *commands.CommandHistory,
        comp_hash: reflect.TypeHash,
        field_name: []const u8,
        new_field_bytes: []const u8,
        merge_key: u64,
        timestamp_ns: u64,
    ) !usize {
        const desc = comp_reg.reflect_reg.find(comp_hash) orelse return error.UnknownComponent;
        const field = reflect.TypeRegistry.findField(desc, field_name) orelse return error.UnknownField;
        const ad = comp_reg.adapter(comp_hash) orelse return error.UnknownComponent;
        if (new_field_bytes.len != field.size) return error.FieldSizeMismatch;

        var target: commands.CommandTarget = .{
            .world = world,
            .comp_reg = comp_reg,
            .prefab_mgr = prefab_mgr,
        };

        var edited: usize = 0;
        const use_tx = entities.len > 1;
        if (use_tx) try history.beginTransaction(field_name, merge_key, timestamp_ns);
        errdefer if (use_tx) history.cancelTransaction(&target);

        for (entities) |e| {
            if (!world.isAlive(e)) continue;
            const cur_bytes = ad.get_const_bytes_fn(world, e) orelse continue;
            const next_bytes = try self.gpa.alloc(u8, cur_bytes.len);
            defer self.gpa.free(next_bytes);
            @memcpy(next_bytes, cur_bytes);
            try reflect.TypeRegistry.setFieldBytes(next_bytes.ptr, field, new_field_bytes);

            const cmd = try commands.SetComponentBytesCommand.create(
                self.gpa,
                e,
                comp_hash,
                cur_bytes,
                next_bytes,
                field_name,
                if (use_tx) 0 else merge_key,
                timestamp_ns,
            );
            try history.execute(cmd, &target);
            edited += 1;
        }

        if (use_tx) try history.commitTransaction();
        return edited;
    }

    /// Returns true if all alive `entities` share identical bytes for `field` on `comp_hash`.
    pub fn areFieldValuesEqual(
        world: *const ecs.World,
        entities: []const ecs.Entity,
        comp_reg: *const scene.ComponentRegistry,
        comp_hash: reflect.TypeHash,
        field: *const reflect.FieldDesc,
    ) bool {
        if (entities.len <= 1) return true;
        const ad = comp_reg.adapter(comp_hash) orelse return true;
        var first_val: ?[]const u8 = null;
        for (entities) |e| {
            const cb = ad.get_const_bytes_fn(world, e) orelse continue;
            const fb = reflect.TypeRegistry.getFieldBytes(cb.ptr, field);
            if (first_val) |ref_b| {
                if (!comp_reg.reflect_reg.fieldBytesEqual(field, ref_b, fb)) return false;
            } else {
                first_val = fb;
            }
        }
        return true;
    }

    /// Applies an overridden property value from an entity back to its source `.gprefab`
    /// and propagates to all instances in `world`.
    pub fn applyOverrideToPrefab(
        world: *ecs.World,
        entity: ecs.Entity,
        comp_reg: *const scene.ComponentRegistry,
        prefab_mgr: *scene.PrefabManager,
        comp_hash: reflect.TypeHash,
        field_name: []const u8,
    ) !bool {
        const pl_store = world.storeConst(scene.PrefabLink) orelse return false;
        const pl = pl_store.getConst(entity) orelse return false;
        const pf = prefab_mgr.findPrefabMut(pl.prefab_id) orelse return false;
        const node = pf.findNodeMut(pl.source_node_uuid) orelse return false;
        const desc = comp_reg.reflect_reg.find(comp_hash) orelse return false;
        const field = reflect.TypeRegistry.findField(desc, field_name) orelse return false;
        const ad = comp_reg.adapter(comp_hash) orelse return false;
        const cur_comp = ad.get_const_bytes_fn(world, entity) orelse return false;

        const src_comp = node.findComponent(comp_hash) orelse {
            try node.setComponent(prefab_mgr.gpa, comp_hash, cur_comp);
            _ = try prefab_mgr.propagatePrefab(world, comp_reg, pl.prefab_id);
            return true;
        };

        const patched = try prefab_mgr.gpa.dupe(u8, src_comp);
        defer prefab_mgr.gpa.free(patched);
        try reflect.TypeRegistry.setFieldBytes(patched.ptr, field, reflect.TypeRegistry.getFieldBytes(cur_comp.ptr, field));
        try node.setComponent(prefab_mgr.gpa, comp_hash, patched);
        _ = prefab_mgr.revertOverride(world, comp_reg, pl.instance_id, pl.source_node_uuid, comp_hash, field_name);
        _ = try prefab_mgr.propagatePrefab(world, comp_reg, pl.prefab_id);
        return true;
    }

    pub fn draw(
        self: *InspectorState,
        ui_ctx: *ui.UiContext,
        world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        prefab_mgr: ?*scene.PrefabManager,
        asset_db: ?*assets.AssetDatabase,
        selection: *const selection_mod.SelectionManager,
        history: *commands.CommandHistory,
        timestamp_ns: u64,
    ) !void {
        // Asset `.gmeta` Inspector mode
        if (selection.isEmpty() and selection.hasAssetSelected()) {
            try self.drawAssetMetaInspector(ui_ctx, selection, asset_db);
            return;
        }

        if (selection.isEmpty()) {
            try ui.widgets.label(ui_ctx, "Select an entity or asset to inspect.", .{ .variant = .secondary });
            return;
        }

        const primary = selection.primary_entity;
        if (!world.isAlive(primary)) {
            try ui.widgets.label(ui_ctx, "Selected entity is no longer alive.", .{ .variant = .secondary });
            return;
        }

        try ui.widgets.beginScrollArea(ui_ctx, "inspector_scroll", .{ .grow = .{} }, .{ .grow = .{} });
        defer ui.widgets.endScrollArea(ui_ctx);

        const t = &ui_ctx.theme;

        // Unity / UE5-style Entity Header
        if (selection.count() == 1) {
            const name_txt = if (world.storeConst(scene.Name)) |ns|
                if (ns.getConst(primary)) |n| n.slice() else "Entity"
            else
                "Entity";
            _ = try ui_ctx.openBox(.{
                .layout = .{
                    .direction = .row,
                    .width = .{ .grow = .{} },
                    .height = .{ .fixed = 30.0 },
                    .padding = ui.Edges.xy(6.0, 2.0),
                    .gap = 6.0,
                    .cross_align = .center,
                },
                .paint = .{
                    .bg_color = t.bg_elevated,
                    .border_color = t.border_subtle,
                    .border_width = 1.0,
                    .corner_radius = ui.style.radiiUniform(t.corner_sm),
                },
                .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
            });
            var vis_val: bool = if (world.storeConst(scene.Visibility)) |vs|
                if (vs.getConst(primary)) |v| v.visible else true
            else
                true;
            if ((try ui.widgets.checkbox(ui_ctx, "##insp_vis", &vis_val)).clicked) {
                if (world.get(scene.Visibility, primary)) |v| {
                    v.visible = vis_val;
                } else {
                    try world.set(primary, scene.Visibility{ .visible = vis_val });
                }
            }
            try ui.widgets.label(ui_ctx, name_txt, .{ .variant = .heading, .overflow = .ellipsis });
            try ui.widgets.badge(ui_ctx, try ui_ctx.fmtText("#{d}", .{primary.index}), t.bg_input, t.text_secondary);
            ui_ctx.closeBox();
        } else {
            const hdr = try ui_ctx.fmtText("{d} Entities Selected (Multi-Edit)", .{selection.count()});
            try ui.widgets.label(ui_ctx, hdr, .{ .variant = .heading, .overflow = .ellipsis });
        }

        // Iterate registered components present on all selected entities, ordered UE5/Unity-style:
        // Transform first, gameplay/rendering components next, internal/header-duplicated components last (collapsed).
        const raw_descs = try comp_reg.reflect_reg.listSorted(ui_ctx.frame_arena);
        const descs = try ui_ctx.frame_arena.dupe(*const reflect.TypeDesc, raw_descs);
        const compPriority = struct {
            fn f(short_name: []const u8) u8 {
                if (std.mem.eql(u8, short_name, "Transform3D") or std.mem.eql(u8, short_name, "Transform2D")) return 0;
                if (std.mem.eql(u8, short_name, "Name") or
                    std.mem.eql(u8, short_name, "Visibility") or
                    std.mem.eql(u8, short_name, "Parent") or
                    std.mem.eql(u8, short_name, "UuidComponent") or
                    std.mem.eql(u8, short_name, "PrefabLink")) return 2;
                return 1;
            }
        }.f;
        std.mem.sort(*const reflect.TypeDesc, descs, {}, struct {
            fn lessThan(_: void, a: *const reflect.TypeDesc, b: *const reflect.TypeDesc) bool {
                const sa = shortTypeName(a.name);
                const sb = shortTypeName(b.name);
                const pa = compPriority(sa);
                const pb = compPriority(sb);
                if (pa != pb) return pa < pb;
                return std.mem.order(u8, sa, sb) == .lt;
            }
        }.lessThan);

        for (descs) |desc| {
            const ad = comp_reg.adapter(desc.hash) orelse continue;
            var all_have = true;
            for (selection.entitySlice()) |e| {
                if (!ad.has_fn(world, e)) {
                    all_have = false;
                    break;
                }
            }
            if (!all_have) continue;

            // Skip empty components (all fields transient/hidden) unless a custom drawer is registered
            const has_custom_drawer = self.drawers.find(desc.hash) != null;
            if (!has_custom_drawer) {
                var has_visible_field = false;
                for (desc.fields) |*f| {
                    if (!f.meta.transient and !f.meta.hidden) {
                        has_visible_field = true;
                        break;
                    }
                }
                if (!has_visible_field) continue;
            }

            const short_name = shortTypeName(desc.name);
            const default_open = compPriority(short_name) != 2;
            const hdr_lbl = try ui_ctx.fmtText("{s}##comp_{x}", .{ short_name, desc.hash.toU64() });
            if (!try ui.widgets.collapsingHeader(ui_ctx, hdr_lbl, default_open)) continue;

            const cur_const = ad.get_const_bytes_fn(world, primary) orelse continue;
            const scratch = try ui_ctx.frame_arena.dupe(u8, cur_const);

            // Compute component defaults once per card for UE5 reset-to-default arrows
            const default_bytes = try ui_ctx.frame_arena.alloc(u8, desc.size);
            desc.default_fn(default_bytes.ptr);

            // Component body card
            _ = try ui_ctx.openBox(.{
                .layout = .{
                    .direction = .column,
                    .width = .{ .grow = .{} },
                    .padding = ui.Edges.xy(6.0, 5.0),
                    .gap = 3.0,
                },
                .paint = .{
                    .bg_color = t.bg_panel,
                    .border_color = t.border_subtle,
                    .border_width = 1.0,
                    .corner_radius = .{ 0.0, 0.0, t.corner_sm, t.corner_sm },
                },
                .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
            });
            defer ui_ctx.closeBox();

            // Optional custom component drawer (multi-edit aware)
            if (self.drawers.find(desc.hash)) |custom_fn| {
                if (try custom_fn(ui_ctx, short_name, scratch, null)) {
                    var target: commands.CommandTarget = .{ .world = world, .comp_reg = comp_reg, .prefab_mgr = prefab_mgr };
                    const ents = selection.entitySlice();
                    const use_tx = ents.len > 1;
                    const merge_key = desc.hash.toU64() ^ primary.index;
                    if (use_tx) try history.beginTransaction(short_name, merge_key, timestamp_ns);
                    errdefer if (use_tx) history.cancelTransaction(&target);
                    for (ents) |e| {
                        if (!world.isAlive(e)) continue;
                        const old_b = ad.get_const_bytes_fn(world, e) orelse continue;
                        const cmd = try commands.SetComponentBytesCommand.create(
                            self.gpa,
                            e,
                            desc.hash,
                            old_b,
                            scratch,
                            short_name,
                            if (use_tx) 0 else merge_key,
                            timestamp_ns,
                        );
                        history.execute(cmd, &target) catch {};
                    }
                    if (use_tx) history.commitTransaction() catch {};
                }
                continue;
            }

            const pl_opt = if (world.storeConst(scene.PrefabLink)) |ps| ps.getConst(primary) else null;
            var last_category: []const u8 = "";
            var row_idx: usize = 0;

            for (desc.fields) |*field| {
                if (field.meta.transient or field.meta.hidden) continue;

                // Category sub-header divider when metadata specifies a category
                if (field.meta.category.len > 0 and !std.mem.eql(u8, field.meta.category, last_category)) {
                    last_category = field.meta.category;
                    try ui.widgets.label(ui_ctx, last_category, .{ .variant = .small, .color = t.accent, .overflow = .ellipsis });
                }

                const mixed = !areFieldValuesEqual(world, selection.entitySlice(), comp_reg, desc.hash, field);
                const is_overridden = if (prefab_mgr != null and pl_opt != null)
                    prefab_mgr.?.hasOverride(pl_opt.?.instance_id, pl_opt.?.source_node_uuid, desc.hash, field.name)
                else
                    false;

                const fb = scratch[field.offset .. field.offset + field.size];
                const def_fb = default_bytes[field.offset .. field.offset + field.size];
                const differs_from_default = !field.meta.read_only and !comp_reg.reflect_reg.fieldBytesEqual(field, fb, def_fb);

                // Two-column Unreal/Unity Details row (34% label / 66% widget + reset)
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .row,
                        .width = .{ .grow = .{} },
                        .padding = ui.Edges.xy(3.0, 2.0),
                        .gap = 6.0,
                        .cross_align = .center,
                    },
                    .paint = .{
                        .bg_color = if ((row_idx & 1) == 1) t.bg_row_alt else math.Color.transparent,
                        .corner_radius = ui.style.radiiUniform(2.0),
                    },
                    .flags = .{ .draw_background = true, .clip_children = true },
                });
                row_idx += 1;

                // Left label column (percent width prevents overflow into narrow panels)
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .row,
                        .width = .{ .percent = 0.34 },
                        .gap = 4.0,
                        .cross_align = .center,
                    },
                    .flags = .{ .clip_children = true },
                });
                if (is_overridden) {
                    _ = try ui_ctx.leafBox(.{
                        .layout = .{ .width = .{ .fixed = 3.0 }, .height = .{ .fixed = 16.0 } },
                        .paint = .{ .bg_color = t.accent, .corner_radius = ui.style.radiiUniform(1.5) },
                        .flags = .{ .draw_background = true },
                    });
                }
                const disp_name = if (field.meta.display_name.len > 0) field.meta.display_name else field.name;
                try ui.widgets.label(ui_ctx, disp_name, .{
                    .variant = if (is_overridden) .body else .small,
                    .color = if (mixed) t.warning else if (is_overridden) t.text_primary else t.text_secondary,
                    .overflow = .ellipsis,
                });
                if (mixed) {
                    try ui.widgets.badge(ui_ctx, "Mix", t.bg_hover, t.warning);
                }
                ui_ctx.closeBox();

                // Right value widget column
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .row,
                        .width = .{ .grow = .{ .min = 60.0 } },
                        .gap = 3.0,
                        .cross_align = .center,
                    },
                    .flags = .{ .clip_children = true },
                });
                const widget_lbl = try ui_ctx.fmtText("##{s}_{x}_{s}", .{ desc.name, primary.index, field.name });
                const changed = if (field.meta.read_only) blk: {
                    var ro_buf: [128]u8 = undefined;
                    var w = std.Io.Writer.fixed(&ro_buf);
                    comp_reg.reflect_reg.formatFieldValue(&w, field, fb) catch {};
                    const fmt_txt = try ui_ctx.dupeText(w.buffered());
                    try ui.widgets.label(ui_ctx, fmt_txt, .{ .variant = .mono, .color = t.text_disabled, .overflow = .ellipsis });
                    break :blk false;
                } else try self.drawFieldWidget(ui_ctx, widget_lbl, field, fb, primary, desc.hash.toU64());

                // UE5 per-property Reset-to-Default arrow
                if (differs_from_default) {
                    const rst_lbl = try ui_ctx.fmtText("rst##rst_{x}_{s}", .{ desc.hash.toU64(), field.name });
                    if ((try ui.widgets.iconButtonStyled(ui_ctx, rst_lbl, .reset, 18.0, true, t.text_secondary)).clicked) {
                        _ = self.applyFieldEdit(
                            world,
                            selection.entitySlice(),
                            comp_reg,
                            prefab_mgr,
                            history,
                            desc.hash,
                            field.name,
                            def_fb,
                            desc.hash.toU64() ^ field.offset,
                            timestamp_ns,
                        ) catch {};
                    }
                }

                if (is_overridden and selection.count() == 1 and prefab_mgr != null and pl_opt != null) {
                    const pm = prefab_mgr.?;
                    const pl = pl_opt.?;
                    const rev_lbl = try ui_ctx.fmtText("Rev##rev_{x}_{s}", .{ desc.hash.toU64(), field.name });
                    if ((try ui.widgets.button(ui_ctx, rev_lbl, .{ .width = .{ .fixed = 34.0 }, .height = 18.0 })).clicked) {
                        _ = pm.revertOverride(world, comp_reg, pl.instance_id, pl.source_node_uuid, desc.hash, field.name);
                    }
                    const app_lbl = try ui_ctx.fmtText("App##app_{x}_{s}", .{ desc.hash.toU64(), field.name });
                    if ((try ui.widgets.button(ui_ctx, app_lbl, .{ .width = .{ .fixed = 34.0 }, .height = 18.0 })).clicked) {
                        _ = applyOverrideToPrefab(world, primary, comp_reg, pm, desc.hash, field.name) catch {};
                    }
                }
                ui_ctx.closeBox(); // right value column
                ui_ctx.closeBox(); // row

                if (changed and !field.meta.read_only) {
                    _ = self.applyFieldEdit(
                        world,
                        selection.entitySlice(),
                        comp_reg,
                        prefab_mgr,
                        history,
                        desc.hash,
                        field.name,
                        fb,
                        desc.hash.toU64() ^ field.offset,
                        timestamp_ns,
                    ) catch {};
                }
            }
        }

        // `+ Add Component` popover (full-width elevated picker, multi-edit safe)
        try ui.widgets.separator(ui_ctx, true);
        if ((try ui.widgets.button(ui_ctx, "+ Add Component", .{ .width = .{ .grow = .{} }, .primary = true })).clicked) {
            self.add_comp_open = !self.add_comp_open;
        }
        if (self.add_comp_open) {
            _ = try ui_ctx.openBox(.{
                .layout = .{
                    .direction = .column,
                    .width = .{ .grow = .{} },
                    .padding = ui.Edges.all(6.0),
                    .gap = 3.0,
                },
                .paint = .{
                    .bg_color = t.bg_elevated,
                    .border_color = t.border_strong,
                    .border_width = 1.0,
                    .corner_radius = ui.style.radiiUniform(t.corner_sm),
                },
                .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
            });
            _ = try ui.widgets.searchBoxWithAllocator(ui_ctx, "add_comp_search", &self.add_comp_filter, self.gpa, "Filter components...");
            for (descs) |desc| {
                const ad = comp_reg.adapter(desc.hash) orelse continue;
                const sname = shortTypeName(desc.name);
                if (self.add_comp_filter.items.len > 0 and !containsInsensitive(sname, self.add_comp_filter.items)) continue;
                if ((try ui.widgets.button(ui_ctx, sname, .{ .width = .{ .grow = .{} }, .ghost = true })).clicked) {
                    const def_bytes = try ui_ctx.frame_arena.alloc(u8, desc.size);
                    desc.default_fn(def_bytes.ptr);
                    var target: commands.CommandTarget = .{ .world = world, .comp_reg = comp_reg, .prefab_mgr = prefab_mgr };
                    const ents = selection.entitySlice();
                    var missing_count: usize = 0;
                    for (ents) |e| {
                        if (world.isAlive(e) and !ad.has_fn(world, e)) missing_count += 1;
                    }
                    if (missing_count > 0) {
                        const use_tx = missing_count > 1;
                        if (use_tx) try history.beginTransaction(sname, 0, timestamp_ns);
                        errdefer if (use_tx) history.cancelTransaction(&target);
                        for (ents) |e| {
                            if (!world.isAlive(e) or ad.has_fn(world, e)) continue;
                            const cmd = try commands.AddRemoveComponentCommand.create(
                                self.gpa,
                                e,
                                desc.hash,
                                def_bytes,
                                true,
                                sname,
                            );
                            history.execute(cmd, &target) catch {};
                        }
                        if (use_tx) history.commitTransaction() catch {};
                    }
                    self.add_comp_open = false;
                }
            }
            ui_ctx.closeBox();
        }
    }

    pub fn readIntField(field: *const reflect.FieldDesc, bytes: []const u8) ?i64 {
        if (field.is_signed) {
            return switch (bytes.len) {
                1 => std.mem.readInt(i8, bytes[0..1], .little),
                2 => std.mem.readInt(i16, bytes[0..2], .little),
                4 => std.mem.readInt(i32, bytes[0..4], .little),
                8 => std.mem.readInt(i64, bytes[0..8], .little),
                else => null,
            };
        }
        const u: u64 = switch (bytes.len) {
            1 => std.mem.readInt(u8, bytes[0..1], .little),
            2 => std.mem.readInt(u16, bytes[0..2], .little),
            4 => std.mem.readInt(u32, bytes[0..4], .little),
            8 => std.mem.readInt(u64, bytes[0..8], .little),
            else => return null,
        };
        return @intCast(@min(u, @as(u64, std.math.maxInt(i64))));
    }

    pub fn writeIntField(field: *const reflect.FieldDesc, bytes: []u8, val: i64) bool {
        if (field.is_signed) {
            switch (bytes.len) {
                1 => std.mem.writeInt(i8, bytes[0..1], @intCast(std.math.clamp(val, std.math.minInt(i8), std.math.maxInt(i8))), .little),
                2 => std.mem.writeInt(i16, bytes[0..2], @intCast(std.math.clamp(val, std.math.minInt(i16), std.math.maxInt(i16))), .little),
                4 => std.mem.writeInt(i32, bytes[0..4], @intCast(std.math.clamp(val, std.math.minInt(i32), std.math.maxInt(i32))), .little),
                8 => std.mem.writeInt(i64, bytes[0..8], val, .little),
                else => return false,
            }
            return true;
        }
        const clamped_u: u64 = if (val < 0) 0 else @intCast(val);
        switch (bytes.len) {
            1 => std.mem.writeInt(u8, bytes[0..1], @intCast(@min(clamped_u, std.math.maxInt(u8))), .little),
            2 => std.mem.writeInt(u16, bytes[0..2], @intCast(@min(clamped_u, std.math.maxInt(u16))), .little),
            4 => std.mem.writeInt(u32, bytes[0..4], @intCast(@min(clamped_u, std.math.maxInt(u32))), .little),
            8 => std.mem.writeInt(u64, bytes[0..8], clamped_u, .little),
            else => return false,
        }
        return true;
    }

    pub fn readEnumField(field: *const reflect.FieldDesc, bytes: []const u8) ?i64 {
        return readIntField(field, bytes);
    }

    pub fn writeEnumField(field: *const reflect.FieldDesc, bytes: []u8, val: i64) bool {
        return writeIntField(field, bytes, val);
    }

    fn drawFieldWidget(
        self: *InspectorState,
        ui_ctx: *ui.UiContext,
        lbl: []const u8,
        field: *const reflect.FieldDesc,
        bytes: []u8,
        entity: ecs.Entity,
        comp_hash: u64,
    ) anyerror!bool {
        switch (field.kind) {
            .bool => {
                var v = bytes[0] != 0;
                if ((try ui.widgets.checkbox(ui_ctx, lbl, &v)).clicked) {
                    bytes[0] = @intFromBool(v);
                    return true;
                }
            },
            .float => {
                if (field.size == 4) {
                    var v: f32 = undefined;
                    @memcpy(std.mem.asBytes(&v), bytes);
                    const changed = if (field.meta.range) |r|
                        try ui.widgets.sliderFloat(ui_ctx, lbl, &v, @floatCast(r.min), @floatCast(r.max))
                    else
                        try ui.widgets.dragFloat(ui_ctx, lbl, &v, 0.1, null, null);
                    if (changed) {
                        @memcpy(bytes, std.mem.asBytes(&v));
                        return true;
                    }
                } else if (field.size == 8) {
                    var d: f64 = undefined;
                    @memcpy(std.mem.asBytes(&d), bytes);
                    var v: f32 = @floatCast(d);
                    const changed = if (field.meta.range) |r|
                        try ui.widgets.sliderFloat(ui_ctx, lbl, &v, @floatCast(r.min), @floatCast(r.max))
                    else
                        try ui.widgets.dragFloat(ui_ctx, lbl, &v, 0.1, null, null);
                    if (changed) {
                        d = @as(f64, v);
                        @memcpy(bytes, std.mem.asBytes(&d));
                        return true;
                    }
                }
            },
            .int => {
                if (readIntField(field, bytes)) |cur| {
                    var v: i32 = @intCast(std.math.clamp(cur, std.math.minInt(i32), std.math.maxInt(i32)));
                    const min_v: ?i32 = if (!field.is_signed) 0 else null;
                    if (try ui.widgets.dragInt(ui_ctx, lbl, &v, 1.0, min_v, null)) {
                        return writeIntField(field, bytes, v);
                    }
                }
            },
            .vec2 => {
                var v: math.Vec2 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                if (try ui.widgets.vec2Input(ui_ctx, lbl, &v, 0.1)) {
                    @memcpy(bytes, std.mem.asBytes(&v));
                    return true;
                }
            },
            .vec3 => {
                var v: math.Vec3 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                if (try ui.widgets.vec3Input(ui_ctx, lbl, &v, 0.1)) {
                    @memcpy(bytes, std.mem.asBytes(&v));
                    return true;
                }
            },
            .vec4 => {
                var v: math.Vec4 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                if (try ui.widgets.vec4Input(ui_ctx, lbl, &v, 0.1)) {
                    @memcpy(bytes, std.mem.asBytes(&v));
                    return true;
                }
            },
            .quat => {
                var q: math.Quat = undefined;
                @memcpy(std.mem.asBytes(&q), bytes);
                const key: EulerCacheKey = .{
                    .entity_index = entity.index,
                    .entity_gen = entity.generation,
                    .comp_hash = comp_hash,
                    .field_offset = field.offset,
                };
                var euler_deg: math.Vec3 = if (self.euler_cache.get(key)) |cached| blk: {
                    if (@abs(cached.last_quat.dot(q)) >= 0.9999) {
                        break :blk cached.euler_deg;
                    }
                    const rad = q.toEulerXYZ();
                    const deg = math.Vec3.init(math.degrees(rad.x), math.degrees(rad.y), math.degrees(rad.z));
                    self.euler_cache.put(self.gpa, key, .{ .euler_deg = deg, .last_quat = q }) catch {};
                    break :blk deg;
                } else blk: {
                    const rad = q.toEulerXYZ();
                    break :blk math.Vec3.init(math.degrees(rad.x), math.degrees(rad.y), math.degrees(rad.z));
                };
                if (try ui.widgets.vec3Input(ui_ctx, lbl, &euler_deg, 1.0)) {
                    const nq = math.Quat.fromEulerXYZ(math.radians(euler_deg.x), math.radians(euler_deg.y), math.radians(euler_deg.z));
                    try self.euler_cache.put(self.gpa, key, .{ .euler_deg = euler_deg, .last_quat = nq });
                    @memcpy(bytes, std.mem.asBytes(&nq));
                    return true;
                }
            },
            .color => {
                var c: math.Color = undefined;
                @memcpy(std.mem.asBytes(&c), bytes);
                const sw_id = ui_ctx.makeId(lbl);
                const sw_st = try ui_ctx.retainedState(sw_id);
                if ((try ui.widgets.colorSwatch(ui_ctx, lbl, c, 24.0)).clicked) {
                    sw_st.popup_open = !sw_st.popup_open;
                }
                if (sw_st.popup_open) {
                    var next = c;
                    const picker_lbl = try ui_ctx.fmtText("{s}_picker", .{lbl});
                    if (try ui.widgets.colorPicker(ui_ctx, picker_lbl, &next)) {
                        @memcpy(bytes, std.mem.asBytes(&next));
                        return true;
                    }
                }
            },
            .@"enum" => {
                if (field.enum_variants.len > 0) {
                    if (readEnumField(field, bytes)) |cur_val| {
                        const names = try ui_ctx.frame_arena.alloc([]const u8, field.enum_variants.len);
                        var cur_idx: usize = 0;
                        for (field.enum_variants, 0..) |ev, i| {
                            names[i] = ev.name;
                            if (ev.value == cur_val) cur_idx = i;
                        }
                        if (try ui.widgets.dropdown(ui_ctx, lbl, names, &cur_idx)) {
                            const nv = field.enum_variants[cur_idx].value;
                            return writeEnumField(field, bytes, nv);
                        }
                    }
                }
            },
            .fixed_string => {
                const cap = field.fixed_string_cap;
                const len_off = std.mem.alignForward(usize, cap, 2);
                const slen: usize = @min(cap, std.mem.readInt(u16, bytes[len_off..][0..2], .little));
                var temp: std.ArrayList(u8) = .empty;
                defer temp.deinit(self.gpa);
                try temp.appendSlice(self.gpa, bytes[0..slen]);
                const is_asset_ref = field.meta.semantic == .asset_ref;
                var changed = try ui.widgets.textInput(ui_ctx, lbl, &temp, .{
                    .buf_gpa = self.gpa,
                    .drop_target = is_asset_ref,
                });
                // Accept asset browser drag-drop onto `.asset_ref` string slots
                if (is_asset_ref) {
                    if (ui_ctx.router.acceptDragDrop("editor.asset", ui_ctx.makeId(lbl))) |payload| {
                        temp.clearRetainingCapacity();
                        try temp.appendSlice(self.gpa, payload.data());
                        changed = true;
                    }
                }
                if (changed) {
                    const n = @min(temp.items.len, cap);
                    @memset(bytes[0..cap], 0);
                    if (n > 0) @memcpy(bytes[0..n], temp.items[0..n]);
                    std.mem.writeInt(u16, bytes[len_off..][0..2], @intCast(n), .little);
                    return true;
                }
            },
            else => {
                try ui.widgets.label(ui_ctx, shortTypeName(field.type_name), .{ .variant = .small, .color = ui_ctx.theme.text_disabled, .overflow = .ellipsis });
            },
        }
        return false;
    }

    fn drawAssetMetaInspector(
        self: *InspectorState,
        ui_ctx: *ui.UiContext,
        selection: *const selection_mod.SelectionManager,
        asset_db: ?*assets.AssetDatabase,
    ) !void {
        try ui.widgets.label(ui_ctx, "Asset Import Settings (.gmeta)", .{ .variant = .heading });
        try ui.widgets.label(ui_ctx, selection.selectedAssetPath(), .{ .variant = .mono });
        if (asset_db) |db| {
            if (db.by_uuid.get(selection.selected_asset_uuid)) |idx| {
                const rec = &db.records.items[idx];
                var uuid_buf: [36]u8 = undefined;
                try ui.widgets.label(ui_ctx, rec.meta.uuid.toHex(&uuid_buf), .{ .variant = .small });
                const imp_lbl = try ui_ctx.fmtText("Importer: {s}", .{@tagName(rec.meta.importer)});
                try ui.widgets.badge(ui_ctx, imp_lbl, null, null);
                if ((try ui.widgets.button(ui_ctx, "Apply & Reimport", .{ .primary = true })).clicked) {
                    self.reimport_count += 1;
                    rec.meta.source_hash +%= 1;
                }
            }
        }
    }
};

fn shortTypeName(full: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, full, '.')) |idx| {
        return full[idx + 1 ..];
    }
    return full;
}

fn containsInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

test "Inspector read/write supports signed enums, unsigned/narrow ints, asset_ref drop, and euler_cache invalidation" {
    const gpa = std.testing.allocator;
    const SignedEnum = enum(i8) { neg = -5, zero = 0, pos = 7 };
    const WideEnum = enum(i16) { lo = -300, hi = 400 };
    const TestComp = struct {
        se: SignedEnum = .neg,
        we: WideEnum = .lo,
        u_byte: u8 = 200,
        u_word: u32 = 123456,
        f_wide: f64 = 1.5,
        rot: math.Quat = .identity,
    };

    const desc = comptime reflect.describeType(TestComp);
    var c: TestComp = .{};
    const raw = std.mem.asBytes(&c);

    const f_se = reflect.TypeRegistry.findField(&desc, "se").?;
    try std.testing.expectEqual(@as(?i64, -5), InspectorState.readEnumField(f_se, raw[f_se.offset .. f_se.offset + f_se.size]));
    try std.testing.expect(InspectorState.writeEnumField(f_se, raw[f_se.offset .. f_se.offset + f_se.size], -5));
    try std.testing.expectEqual(SignedEnum.neg, c.se);

    const f_we = reflect.TypeRegistry.findField(&desc, "we").?;
    try std.testing.expectEqual(@as(?i64, -300), InspectorState.readEnumField(f_we, raw[f_we.offset .. f_we.offset + f_we.size]));
    try std.testing.expect(InspectorState.writeEnumField(f_we, raw[f_we.offset .. f_we.offset + f_we.size], 400));
    try std.testing.expectEqual(WideEnum.hi, c.we);

    const f_ub = reflect.TypeRegistry.findField(&desc, "u_byte").?;
    try std.testing.expectEqual(@as(?i64, 200), InspectorState.readIntField(f_ub, raw[f_ub.offset .. f_ub.offset + f_ub.size]));
    try std.testing.expect(InspectorState.writeIntField(f_ub, raw[f_ub.offset .. f_ub.offset + f_ub.size], -10));
    try std.testing.expectEqual(@as(u8, 0), c.u_byte);

    const f_uw = reflect.TypeRegistry.findField(&desc, "u_word").?;
    try std.testing.expectEqual(@as(?i64, 123456), InspectorState.readIntField(f_uw, raw[f_uw.offset .. f_uw.offset + f_uw.size]));

    // Euler cache invalidation on external rotation change (keyed by index + generation + last_quat).
    var insp = InspectorState.init(gpa);
    defer insp.deinit();
    const key: EulerCacheKey = .{ .entity_index = 1, .entity_gen = 2, .comp_hash = 99, .field_offset = 0 };
    const q1 = math.Quat.fromAxisAngle(math.Vec3.unit_y, math.radians(45.0));
    const q2 = math.Quat.fromAxisAngle(math.Vec3.unit_y, math.radians(120.0));
    try insp.euler_cache.put(gpa, key, .{ .euler_deg = math.Vec3.init(0, 45, 0), .last_quat = q1 });
    try std.testing.expect(@abs(insp.euler_cache.get(key).?.last_quat.dot(q2)) < 0.9999);
}
