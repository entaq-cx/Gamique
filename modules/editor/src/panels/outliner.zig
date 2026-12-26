//! Virtualized Scene Outliner panel (`VirtualList` + `TreeNode` + prefab badges +
//! search filtering + drag-drop reparenting + undoable Add Entity menu).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");
const selection_mod = @import("../selection.zig");

pub const OutlinerRow = struct {
    entity: ecs.Entity,
    depth: u16,
    has_children: bool,
    is_prefab: bool,
    visible: bool,
};

pub const OutlinerState = struct {
    gpa: Allocator,
    search_buf: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(OutlinerRow) = .empty,
    collapsed: std.AutoHashMapUnmanaged(ecs.Entity, void) = .empty,
    add_menu_open: bool = false,
    pending_frame_entity: ecs.Entity = .invalid,

    pub fn init(gpa: Allocator) OutlinerState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *OutlinerState) void {
        self.search_buf.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.collapsed.deinit(self.gpa);
    }

    pub fn toggleExpanded(self: *OutlinerState, entity: ecs.Entity) !void {
        if (self.collapsed.remove(entity)) return;
        try self.collapsed.put(self.gpa, entity, {});
    }

    pub fn rebuildRows(self: *OutlinerState, world: *const ecs.World) !void {
        self.rows.clearRetainingCapacity();
        const query = std.mem.trim(u8, self.search_buf.items, " \t");

        var idx: u32 = 0;
        while (idx < world.generations.items.len) : (idx += 1) {
            if (!world.alive.items[idx]) continue;
            const e: ecs.Entity = .{ .index = idx, .generation = world.generations.items[idx] };
            const parent = scene.getParent(world, e);
            if (parent.isValid() and world.isAlive(parent)) continue;
            try self.appendSubtree(world, e, 0, query);
        }
    }

    fn subtreeMatchesQuery(world: *const ecs.World, entity: ecs.Entity, query: []const u8) bool {
        var name_buf: [64]u8 = undefined;
        const label = entityDisplayName(world, entity, &name_buf);
        if (containsInsensitive(label, query)) return true;
        var it = scene.children(world, entity);
        while (it.next()) |ch| {
            if (subtreeMatchesQuery(world, ch, query)) return true;
        }
        return false;
    }

    fn appendSubtree(
        self: *OutlinerState,
        world: *const ecs.World,
        entity: ecs.Entity,
        depth: u16,
        query: []const u8,
    ) anyerror!void {
        var has_children = false;
        if (world.storeConst(scene.HierarchyLink)) |hl| {
            if (hl.getConst(entity)) |link| {
                has_children = link.first_child.isValid();
            }
        }
        const is_prefab = if (world.storeConst(scene.PrefabLink)) |pl| pl.getConst(entity) != null else false;
        const visible = if (world.storeConst(scene.Visibility)) |vs|
            if (vs.getConst(entity)) |v| v.visible else true
        else
            true;

        const searching = query.len > 0;
        const include_row = !searching or subtreeMatchesQuery(world, entity, query);
        if (!include_row) return;

        try self.rows.append(self.gpa, .{
            .entity = entity,
            .depth = depth,
            .has_children = has_children,
            .is_prefab = is_prefab,
            .visible = visible,
        });

        // While searching, descend into collapsed subtrees so matching descendants remain
        // visible at their true hierarchy depth under their actual parent rows.
        if (has_children and (searching or !self.collapsed.contains(entity))) {
            var it = scene.children(world, entity);
            while (it.next()) |ch| {
                try self.appendSubtree(world, ch, depth + 1, query);
            }
        }
    }

    pub fn spawnEntityUndoable(
        world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        selection: *selection_mod.SelectionManager,
        history: *commands.CommandHistory,
        uuid_gen: *scene.UuidGenerator,
        name: []const u8,
        kind: QuickEntityKind,
    ) !ecs.Entity {
        const uuid_comp: scene.UuidComponent = .{ .value = uuid_gen.next() };
        const name_comp = scene.Name.fromSlice(name);
        const vis_comp: scene.Visibility = .{ .visible = true };

        var target: commands.CommandTarget = .{ .world = world, .comp_reg = comp_reg };
        const cmd = switch (kind) {
            .empty => blk: {
                const tx: math.Transform3D = .identity;
                break :blk try commands.SpawnEntityCommand.create(history.gpa, &.{
                    .{ .type_hash = reflect.typeHash(scene.UuidComponent), .bytes = std.mem.asBytes(&uuid_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Visibility), .bytes = std.mem.asBytes(&vis_comp) },
                    .{ .type_hash = reflect.typeHash(math.Transform3D), .bytes = std.mem.asBytes(&tx) },
                }, "Spawn Entity");
            },
            .mesh3d => blk: {
                const tx: math.Transform3D = .identity;
                const mc: scene.MeshComponent = .{};
                break :blk try commands.SpawnEntityCommand.create(history.gpa, &.{
                    .{ .type_hash = reflect.typeHash(scene.UuidComponent), .bytes = std.mem.asBytes(&uuid_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Visibility), .bytes = std.mem.asBytes(&vis_comp) },
                    .{ .type_hash = reflect.typeHash(math.Transform3D), .bytes = std.mem.asBytes(&tx) },
                    .{ .type_hash = reflect.typeHash(scene.MeshComponent), .bytes = std.mem.asBytes(&mc) },
                }, "Spawn 3D Mesh");
            },
            .point_light => blk: {
                const tx: math.Transform3D = .{ .position = math.Vec3.init(0, 3, 0) };
                const lc: scene.LightComponent = .{ .kind = .point, .intensity = 8.0, .range = 15.0 };
                break :blk try commands.SpawnEntityCommand.create(history.gpa, &.{
                    .{ .type_hash = reflect.typeHash(scene.UuidComponent), .bytes = std.mem.asBytes(&uuid_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Visibility), .bytes = std.mem.asBytes(&vis_comp) },
                    .{ .type_hash = reflect.typeHash(math.Transform3D), .bytes = std.mem.asBytes(&tx) },
                    .{ .type_hash = reflect.typeHash(scene.LightComponent), .bytes = std.mem.asBytes(&lc) },
                }, "Spawn Point Light");
            },
            .camera => blk: {
                const tx: math.Transform3D = .{ .position = math.Vec3.init(0, 2, 6) };
                const cc: scene.CameraComponent = .{};
                break :blk try commands.SpawnEntityCommand.create(history.gpa, &.{
                    .{ .type_hash = reflect.typeHash(scene.UuidComponent), .bytes = std.mem.asBytes(&uuid_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Visibility), .bytes = std.mem.asBytes(&vis_comp) },
                    .{ .type_hash = reflect.typeHash(math.Transform3D), .bytes = std.mem.asBytes(&tx) },
                    .{ .type_hash = reflect.typeHash(scene.CameraComponent), .bytes = std.mem.asBytes(&cc) },
                }, "Spawn Camera");
            },
            .sprite2d => blk: {
                const tx: math.Transform2D = .identity;
                const sc: scene.SpriteComponent = .{};
                break :blk try commands.SpawnEntityCommand.create(history.gpa, &.{
                    .{ .type_hash = reflect.typeHash(scene.UuidComponent), .bytes = std.mem.asBytes(&uuid_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Name), .bytes = std.mem.asBytes(&name_comp) },
                    .{ .type_hash = reflect.typeHash(scene.Visibility), .bytes = std.mem.asBytes(&vis_comp) },
                    .{ .type_hash = reflect.typeHash(math.Transform2D), .bytes = std.mem.asBytes(&tx) },
                    .{ .type_hash = reflect.typeHash(scene.SpriteComponent), .bytes = std.mem.asBytes(&sc) },
                }, "Spawn 2D Sprite");
            },
        };
        try history.execute(cmd, &target);
        const e = commands.SpawnEntityCommand.entityFromBox(cmd);
        if (e.isValid()) selection.selectSingle(e) catch {};
        return e;
    }

    pub fn draw(
        self: *OutlinerState,
        ui_ctx: *ui.UiContext,
        world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        selection: *selection_mod.SelectionManager,
        history: *commands.CommandHistory,
        uuid_gen: *scene.UuidGenerator,
    ) !void {
        try self.rebuildRows(world);

        // Header toolbar: Search + Add Entity + Count badge
        const t = &ui_ctx.theme;
        _ = try ui_ctx.beginRow(4.0);
        _ = try ui.widgets.searchBoxWithAllocator(ui_ctx, "outliner_search", &self.search_buf, self.gpa, "Search entities...");
        if (try ui.widgets.beginPopupMenu(ui_ctx, "+ Add##add_ent")) {
            if (try ui.widgets.menuItem(ui_ctx, "Empty Entity")) {
                _ = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "Entity", .empty);
            }
            if (try ui.widgets.menuItem(ui_ctx, "3D Mesh")) {
                _ = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "Mesh", .mesh3d);
            }
            if (try ui.widgets.menuItem(ui_ctx, "Point Light")) {
                _ = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "PointLight", .point_light);
            }
            if (try ui.widgets.menuItem(ui_ctx, "Camera")) {
                _ = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "Camera", .camera);
            }
            if (try ui.widgets.menuItem(ui_ctx, "2D Sprite")) {
                _ = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "Sprite", .sprite2d);
            }
            ui.widgets.endPopupMenu(ui_ctx);
        }
        ui_ctx.endRow();

        // Virtualized entity tree with type icons, zebra striping, visibility eye toggles & context menu
        const vw = try ui.widgets.beginVirtualList(ui_ctx, "outliner_vlist", self.rows.items.len, 24.0, .{ .grow = .{} });
        var target: commands.CommandTarget = .{ .world = world, .comp_reg = comp_reg };

        for (vw.first_index..vw.end_index) |i| {
            const row = self.rows.items[i];
            var name_buf: [64]u8 = undefined;
            const raw_name = entityDisplayName(world, row.entity, &name_buf);
            const row_key = try ui_ctx.fmtText("{s}##ent_{d}", .{ raw_name, row.entity.index });
            const row_id = ui_ctx.makeId(row_key);
            const is_sel = selection.isSelected(row.entity);
            const is_exp = !self.collapsed.contains(row.entity);

            const inter = ui_ctx.router.interactionFor(
                row_id,
                if (ui_ctx.retained.getConst(row_id)) |rs| rs.last_rect else .{},
                .{ .clickable = true, .focusable = true, .draggable = true, .drop_target = true },
            );

            // Row container
            const bg_col = if (is_sel)
                t.bg_selected
            else if (inter.hovered)
                t.bg_hover
            else if ((i & 1) == 1)
                t.bg_row_alt
            else
                math.Color.transparent;

            _ = try ui_ctx.openBox(.{
                .id = row_id,
                .layout = .{
                    .direction = .row,
                    .width = .{ .grow = .{} },
                    .height = .{ .fixed = 22.0 },
                    .padding = .{
                        .top = 1.0,
                        .right = 4.0,
                        .bottom = 1.0,
                        .left = 4.0 + @as(f32, @floatFromInt(row.depth)) * 14.0,
                    },
                    .gap = 4.0,
                    .cross_align = .center,
                },
                .paint = .{
                    .bg_color = bg_col,
                    .corner_radius = ui.style.radiiUniform(3.0),
                },
                .cursor_shape = .pointer,
                .flags = .{
                    .clickable = true,
                    .focusable = true,
                    .draggable = true,
                    .drop_target = true,
                    .clip_children = true,
                    .draw_background = true,
                },
            });

            // Disclosure chevron
            if (row.has_children) {
                const chev_id = ui_ctx.makeId(try ui_ctx.fmtText("chev_{d}", .{row.entity.index}));
                const chev_inter = ui_ctx.interactionFor(chev_id);
                _ = try ui_ctx.leafBox(.{
                    .id = chev_id,
                    .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = 18.0 } },
                    .icon = if (is_exp) .chevron_down else .chevron_right,
                    .icon_size = 10.0,
                    .icon_color = if (is_sel) t.text_on_accent else t.text_secondary,
                    .cursor_shape = .pointer,
                    .flags = .{ .clickable = true, .draw_icon = true },
                });
                if (chev_inter.clicked) {
                    try self.toggleExpanded(row.entity);
                }
            } else {
                _ = try ui_ctx.leafBox(.{
                    .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = 18.0 } },
                });
            }

            // Semantic entity-type icon
            const ent_icon = entityTypeIcon(world, row.entity, row.has_children);
            const ent_icon_col = if (is_sel)
                t.text_on_accent
            else
                entityTypeColor(t, ent_icon);
            _ = try ui_ctx.leafBox(.{
                .layout = .{ .width = .{ .fixed = 14.0 }, .height = .{ .fixed = 14.0 } },
                .icon = ent_icon,
                .icon_size = 13.0,
                .icon_color = ent_icon_col,
                .flags = .{ .draw_icon = true, .pass_through = true },
            });

            // Ellipsized entity name
            try ui.widgets.label(ui_ctx, raw_name, .{
                .variant = .body,
                .color = if (is_sel) t.text_on_accent else if (row.visible) t.text_primary else t.text_disabled,
                .overflow = .ellipsis,
            });

            if (row.is_prefab) {
                try ui.widgets.badge(ui_ctx, "Prefab", if (is_sel) t.accent_hover else t.accent_muted, if (is_sel) t.text_on_accent else t.info);
            }

            // Visibility eye toggle on right (UE5/Unity style)
            const eye_id = ui_ctx.makeId(try ui_ctx.fmtText("eye_{d}", .{row.entity.index}));
            const eye_inter = ui_ctx.interactionFor(eye_id);
            const show_eye = !row.visible or inter.hovered or eye_inter.hovered or is_sel;
            _ = try ui_ctx.leafBox(.{
                .id = eye_id,
                .layout = .{ .width = .{ .fixed = 18.0 }, .height = .{ .fixed = 18.0 } },
                .paint = .{
                    .bg_color = if (eye_inter.hovered) t.bg_active else math.Color.transparent,
                    .corner_radius = ui.style.radiiUniform(3.0),
                },
                .icon = if (row.visible) .eye else .eye_off,
                .icon_size = 12.0,
                .icon_color = if (!row.visible) t.warning else if (is_sel) t.text_on_accent else t.text_secondary,
                .cursor_shape = .pointer,
                .flags = .{ .clickable = true, .draw_background = eye_inter.hovered, .draw_icon = show_eye },
            });
            ui_ctx.closeBox();

            if (eye_inter.clicked) {
                if (world.get(scene.Visibility, row.entity)) |v| {
                    v.visible = !v.visible;
                } else {
                    try world.set(row.entity, scene.Visibility{ .visible = false });
                }
            } else if (inter.double_clicked) {
                try selection.selectSingle(row.entity);
                self.pending_frame_entity = row.entity;
            } else if (inter.clicked) {
                const ctrl = ui_ctx.input.isKeyDown(.lctrl) or ui_ctx.input.isKeyDown(.rctrl);
                const shift = ui_ctx.input.isKeyDown(.lshift) or ui_ctx.input.isKeyDown(.rshift);
                if (ctrl) {
                    try selection.toggleEntity(row.entity);
                } else if (shift) {
                    try selection.addEntity(row.entity);
                } else {
                    try selection.selectSingle(row.entity);
                }
            }

            // Right-click context menu
            if (try ui.widgets.beginContextMenu(ui_ctx, try ui_ctx.fmtText("ent_ctx_{d}", .{row.entity.index}), inter)) {
                if (try ui.widgets.menuItem(ui_ctx, "Focus in Viewport (F)")) {
                    try selection.selectSingle(row.entity);
                    self.pending_frame_entity = row.entity;
                }
                if (try ui.widgets.menuItem(ui_ctx, "Add Child Entity")) {
                    const ch = try spawnEntityUndoable(world, comp_reg, selection, history, uuid_gen, "ChildEntity", .empty);
                    try scene.setParent(world, ch, row.entity);
                }
                if (try ui.widgets.menuItem(ui_ctx, if (row.visible) "Hide Entity" else "Show Entity")) {
                    if (world.get(scene.Visibility, row.entity)) |v| {
                        v.visible = !v.visible;
                    } else {
                        try world.set(row.entity, scene.Visibility{ .visible = false });
                    }
                }
                ui.widgets.endContextMenu(ui_ctx);
            }

            // Drag source & drop target for undoable hierarchy reparenting
            if (inter.dragging) {
                ui_ctx.router.beginDragDrop("editor.entity", std.mem.asBytes(&row.entity), raw_name, row_id);
            }
            if (ui_ctx.router.acceptDragDrop("editor.entity", row_id)) |payload| {
                if (payload.data().len == @sizeOf(ecs.Entity)) {
                    var dragged: ecs.Entity = undefined;
                    @memcpy(std.mem.asBytes(&dragged), payload.data());
                    if (world.isAlive(dragged) and !dragged.eql(row.entity) and !scene.isAncestor(world, dragged, row.entity)) {
                        const old_p = scene.getParent(world, dragged);
                        const cmd = try commands.ReparentEntityCommand.create(history.gpa, dragged, old_p, row.entity);
                        history.execute(cmd, &target) catch {};
                    }
                }
            }
        }
        try ui.widgets.endVirtualList(ui_ctx, vw);
    }
};

fn entityTypeIcon(world: *const ecs.World, entity: ecs.Entity, has_children: bool) ui.IconId {
    if (world.storeConst(scene.CameraComponent)) |cs| {
        if (cs.getConst(entity) != null) return .camera;
    }
    if (world.storeConst(scene.LightComponent)) |ls| {
        if (ls.getConst(entity) != null) return .sun;
    }
    if (world.storeConst(scene.MeshComponent)) |ms| {
        if (ms.getConst(entity) != null) return .cube;
    }
    if (world.storeConst(scene.SpriteComponent)) |ss| {
        if (ss.getConst(entity) != null) return .layers;
    }
    return if (has_children) .folder else .cube;
}

fn entityTypeColor(t: *const ui.Theme, icon: ui.IconId) math.Color {
    return switch (icon) {
        .sun => t.warning,
        .camera => t.info,
        .cube => t.accent,
        .layers => t.success,
        else => t.text_secondary,
    };
}

pub const QuickEntityKind = enum {
    empty,
    mesh3d,
    point_light,
    camera,
    sprite2d,
};

var quick_uuid_counter: std.atomic.Value(u64) = .init(1);

pub fn spawnQuickEntity(world: *ecs.World, name: []const u8, kind: QuickEntityKind) !ecs.Entity {
    const seq = quick_uuid_counter.fetchAdd(1, .monotonic);
    const e = try world.spawn();
    try world.set(e, scene.UuidComponent{ .value = scene.Uuid.fromU64Pair(0x4741_4D49_5155_4500, seq) });
    try world.set(e, scene.Name.fromSlice(name));
    try world.set(e, scene.Visibility{ .visible = true });

    switch (kind) {
        .empty => try world.set(e, math.Transform3D.identity),
        .mesh3d => {
            try world.set(e, math.Transform3D.identity);
            try world.set(e, scene.MeshComponent{});
        },
        .point_light => {
            try world.set(e, math.Transform3D{ .position = math.Vec3.init(0, 3, 0) });
            try world.set(e, scene.LightComponent{ .kind = .point, .intensity = 8.0, .range = 15.0 });
        },
        .camera => {
            try world.set(e, math.Transform3D{ .position = math.Vec3.init(0, 2, 6) });
            try world.set(e, scene.CameraComponent{});
        },
        .sprite2d => {
            try world.set(e, math.Transform2D.identity);
            try world.set(e, scene.SpriteComponent{});
        },
    }
    return e;
}

pub fn entityDisplayName(world: *const ecs.World, entity: ecs.Entity, out: *[64]u8) []const u8 {
    if (world.storeConst(scene.Name)) |ns| {
        if (ns.getConst(entity)) |n| {
            if (!n.value.isEmpty()) return n.slice();
        }
    }
    return std.fmt.bufPrint(out, "Entity #{d}", .{entity.index}) catch "Entity";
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

test "OutlinerState keeps parent entities expanded across frames and spawns undoable entities" {
    const core = @import("gamique_core");
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");
    const gpa = std.testing.allocator;

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui_ctx = try ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui_ctx.deinit(&dev);
    var arena = core.FrameArena.init(gpa);
    defer arena.deinit();

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var w = ecs.World.init(gpa);
    defer w.deinit();
    var sel = selection_mod.SelectionManager.init(gpa);
    defer sel.deinit();
    var history = commands.CommandHistory.init(gpa);
    defer history.deinit();
    var uuid_gen: scene.UuidGenerator = .{};
    var outliner = OutlinerState.init(gpa);
    defer outliner.deinit();

    const parent = try OutlinerState.spawnEntityUndoable(&w, &creg, &sel, &history, &uuid_gen, "Parent", .empty);
    const child = try OutlinerState.spawnEntityUndoable(&w, &creg, &sel, &history, &uuid_gen, "Child", .mesh3d);
    try scene.setParent(&w, child, parent);
    try std.testing.expectEqual(@as(usize, 2), history.undoCount());

    var inp: platform.InputState = .{};
    for (0..3) |_| {
        arena.reset();
        try ui_ctx.beginFrame(arena.allocator(), &win, &inp, 1.0 / 60.0);
        try outliner.draw(&ui_ctx, &w, &creg, &sel, &history, &uuid_gen);
        try ui_ctx.endFrame(&win);
    }
    try std.testing.expect(!outliner.collapsed.contains(parent));
    try std.testing.expectEqual(@as(usize, 2), outliner.rows.items.len);
    try std.testing.expect(outliner.rows.items[0].has_children);
    try std.testing.expect(!outliner.rows.items[1].has_children);

    // Undo removes spawned child entity cleanly.
    var target: commands.CommandTarget = .{ .world = &w, .comp_reg = &creg };
    try std.testing.expect(try history.undo(&target));
    try std.testing.expect(!w.isAlive(child));

    // Searching descends into collapsed parent subtrees and preserves ancestor depth.
    const hidden_child = try OutlinerState.spawnEntityUndoable(&w, &creg, &sel, &history, &uuid_gen, "SecretNeedle", .mesh3d);
    try scene.setParent(&w, hidden_child, parent);
    try outliner.toggleExpanded(parent);
    try std.testing.expect(outliner.collapsed.contains(parent));
    try outliner.search_buf.appendSlice(gpa, "needle");
    try outliner.rebuildRows(&w);
    try std.testing.expectEqual(@as(usize, 2), outliner.rows.items.len);
    try std.testing.expect(outliner.rows.items[0].entity.eql(parent));
    try std.testing.expectEqual(@as(u16, 0), outliner.rows.items[0].depth);
    try std.testing.expect(outliner.rows.items[1].entity.eql(hidden_child));
    try std.testing.expectEqual(@as(u16, 1), outliner.rows.items[1].depth);
}
