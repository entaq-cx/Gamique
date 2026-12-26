//! `gamique_editor` — Layer-4 Gamique Engine Editor (strictly stripped from shipping builds).
//!
//! Built 100% on Gamique's in-house UI framework (`gamique_ui`), `gamique_reflect`,
//! `gamique_scene`, `gamique_assets`, `gamique_graph`, and `gamique_rhi`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const graph = @import("gamique_graph");
const debug_draw = @import("gamique_debug_draw");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");
const anim = @import("gamique_anim");
const assets = @import("gamique_assets");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");

pub const selection = @import("selection.zig");
pub const commands = @import("commands.zig");
pub const dock = @import("dock.zig");
pub const gizmos = @import("gizmos.zig");
pub const picking = @import("picking.zig");
pub const pie = @import("pie.zig");
pub const game_host = @import("game_host.zig");
pub const exporter = @import("exporter.zig");

pub const panels = struct {
    pub const outliner = @import("panels/outliner.zig");
    pub const viewport = @import("panels/viewport.zig");
    pub const inspector = @import("panels/inspector.zig");
    pub const asset_browser = @import("panels/asset_browser.zig");
    pub const console = @import("panels/console.zig");
    pub const profiler = @import("panels/profiler.zig");
};

pub const docs = struct {
    pub const prefab_editor = @import("docs/prefab_editor.zig");
    pub const material_editor = @import("docs/material_editor.zig");
    pub const tilemap_editor = @import("docs/tilemap_editor.zig");
    pub const timeline_editor = @import("docs/timeline_editor.zig");
    pub const ui_canvas_editor = @import("docs/ui_canvas_editor.zig");
};

pub const SelectionManager = selection.SelectionManager;
pub const CommandHistory = commands.CommandHistory;
pub const CommandRegistry = commands.CommandRegistry;
pub const DockManager = dock.DockManager;
pub const WorkspacePreset = dock.WorkspacePreset;
pub const GizmoState = gizmos.GizmoState;
pub const PickingPipeline = picking.PickingPipeline;
pub const EditorShaderBundle = picking.EditorShaderBundle;
pub const PieSession = pie.PieSession;
pub const PieState = pie.PieState;
pub const GameModuleHost = game_host.GameModuleHost;
pub const GamiqueGameVTable = game_host.GamiqueGameVTable;
pub const ExportModalState = exporter.ExportModalState;

pub const EditorConfig = struct {
    project_name: []const u8 = "GamiqueProject",
    scene_name: []const u8 = "MainLevel.gscene",
    preset: WorkspacePreset = .default_unified,
    editor_shaders: ?EditorShaderBundle = null,
    worker_count: ?u32 = 0,
};

pub const EditorContext = struct {
    gpa: Allocator,
    project_name: scene.NameStr,
    scene_name: scene.NameStr,

    // Core reflection, scene & world
    reflect_reg: reflect.TypeRegistry,
    comp_reg: scene.ComponentRegistry,
    prefab_mgr: scene.PrefabManager,
    world: ecs.World,
    propagator: scene.TransformPropagator,

    // Editor services
    selection_mgr: SelectionManager,
    history: CommandHistory,
    pie_history: CommandHistory,
    saved_editor_selection: std.ArrayList(ecs.Entity) = .empty,
    saved_editor_primary: ecs.Entity = .invalid,
    cmd_reg: CommandRegistry,
    dock_mgr: DockManager,
    pie_session: PieSession,
    game_host: GameModuleHost,
    asset_db: assets.AssetDatabase,
    log_sink: core.log.LogRingSink,
    profiler: core.Profiler,
    frame_history: core.FrameHistory = .{},
    alloc_registry: core.AllocatorRegistry = .{},
    rg_snapshot: ?graph.RenderGraphSnapshot = null,

    // Interactive tools & GPU picking
    gizmo: GizmoState = .{},
    picking_pipe: PickingPipeline,

    // Panel states
    outliner_state: panels.outliner.OutlinerState,
    viewport_state: panels.viewport.ViewportState = .{},
    inspector_state: panels.inspector.InspectorState,
    asset_browser_state: panels.asset_browser.AssetBrowserState,
    console_state: panels.console.ConsoleState,
    profiler_state: panels.profiler.ProfilerPanelState = .{},
    export_modal: ExportModalState = .{},

    // Built-in Document Editors (per-tab instances stored in `doc_materials` / `doc_prefabs`)
    prefab_ed: docs.prefab_editor.PrefabEditorState,
    material_ed: docs.material_editor.MaterialEditorState = .{},
    tilemap_ed: docs.tilemap_editor.TilemapEditorState,
    timeline_ed: docs.timeline_editor.TimelineEditorState,
    ui_canvas_ed: docs.ui_canvas_editor.UiCanvasEditorState,
    doc_materials: std.AutoHashMapUnmanaged(u64, docs.material_editor.MaterialEditorState) = .empty,
    doc_prefabs: std.AutoHashMapUnmanaged(u64, docs.prefab_editor.PrefabEditorState) = .empty,
    next_doc_slot: u64 = 1,
    last_io: ?core.Io = null,

    // Chrome & monotonic timing state
    start_time: ?core.compat.Timestamp = null,
    frame_time_ns: u64 = 0,
    uuid_gen: scene.UuidGenerator = .{},
    palette_open: bool = false,
    palette_search: std.ArrayList(u8) = .empty,
    preset_idx: usize = 0,
    shader_reload_count: u32 = 0,
    on_reload_shaders: ?*const fn (ctx: ?*anyopaque) void = null,
    on_reload_game_module: ?*const fn (ctx: ?*anyopaque) void = null,
    hook_user_ctx: ?*anyopaque = null,
    pending_pie_action: enum(u8) { none, play, simulate, stop } = .none,
    last_frame_ms: f64 = 0.0,
    last_gpu_ms: f64 = 0.0,
    wireframe_enabled: bool = false,
    quit_requested: bool = false,

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        cfg: EditorConfig,
    ) !*EditorContext {
        const self = try gpa.create(EditorContext);
        var initialized = false;
        errdefer if (!initialized) gpa.destroy(self);

        var dock_mgr = try DockManager.init(gpa);
        errdefer if (!initialized) dock_mgr.deinit(device);

        var picking_pipe = try PickingPipeline.init(gpa, device, cfg.editor_shaders, device.swapchainFormat());
        errdefer if (!initialized) picking_pipe.deinit(device);

        var console_state = try panels.console.ConsoleState.init(gpa);
        errdefer if (!initialized) console_state.deinit();

        var tilemap_ed = try docs.tilemap_editor.TilemapEditorState.init(gpa, 16, 16, 32.0);
        errdefer if (!initialized) tilemap_ed.deinit();

        var timeline_ed = try docs.timeline_editor.TimelineEditorState.init(gpa);
        errdefer if (!initialized) timeline_ed.deinit();

        var ui_canvas_ed = try docs.ui_canvas_editor.UiCanvasEditorState.init(gpa);
        errdefer if (!initialized) ui_canvas_ed.deinit();

        self.* = .{
            .gpa = gpa,
            .project_name = scene.NameStr.fromSlice(cfg.project_name),
            .scene_name = scene.NameStr.fromSlice(cfg.scene_name),
            .reflect_reg = reflect.TypeRegistry.init(gpa),
            .comp_reg = undefined,
            .prefab_mgr = scene.PrefabManager.init(gpa),
            .world = ecs.World.init(gpa),
            .propagator = scene.TransformPropagator.init(gpa),
            .selection_mgr = SelectionManager.init(gpa),
            .history = CommandHistory.init(gpa),
            .pie_history = CommandHistory.init(gpa),
            .cmd_reg = CommandRegistry.init(gpa),
            .dock_mgr = dock_mgr,
            .pie_session = PieSession.init(gpa),
            .game_host = GameModuleHost.init(gpa),
            .asset_db = assets.AssetDatabase.init(gpa),
            .log_sink = core.log.LogRingSink.init(),
            .profiler = core.Profiler.init(),
            .picking_pipe = picking_pipe,
            .outliner_state = panels.outliner.OutlinerState.init(gpa),
            .inspector_state = panels.inspector.InspectorState.init(gpa),
            .asset_browser_state = panels.asset_browser.AssetBrowserState.init(gpa),
            .console_state = console_state,
            .prefab_ed = docs.prefab_editor.PrefabEditorState.init(gpa),
            .tilemap_ed = tilemap_ed,
            .timeline_ed = timeline_ed,
            .ui_canvas_ed = ui_canvas_ed,
            .preset_idx = @intFromEnum(cfg.preset),
        };
        self.comp_reg = scene.ComponentRegistry.init(gpa, &self.reflect_reg);
        initialized = true;
        errdefer self.deinit(device);

        try self.comp_reg.registerCoreComponents();

        self.asset_browser_state.on_open_asset = onAssetOpen;
        try self.registerSpawners();
        try self.registerDefaultCommands();
        try self.dock_mgr.applyPreset(cfg.preset, device);

        self.log_sink.pushFmt(.info, "editor", "Gamique Editor v{s} initialized", .{core.engine_version.string});
        return self;
    }

    pub fn deinit(self: *EditorContext, device: *rhi.Device) void {
        if (self.rg_snapshot) |*snap| {
            snap.deinit(self.gpa);
            self.rg_snapshot = null;
        }
        // Clear undo/redo stacks before destroying document editors so no DocSnapshotCommand
        // holds a dangling pointer to a freed editor state.
        self.pie_history.deinit();
        self.history.deinit();

        self.palette_search.deinit(self.gpa);
        self.saved_editor_selection.deinit(self.gpa);

        var p_it = self.doc_prefabs.valueIterator();
        while (p_it.next()) |ped| {
            ped.closeStage(&self.prefab_mgr);
            ped.deinit();
        }
        self.doc_prefabs.deinit(self.gpa);
        self.doc_materials.deinit(self.gpa);

        self.ui_canvas_ed.deinit();
        self.timeline_ed.deinit();
        self.tilemap_ed.deinit();
        self.prefab_ed.closeStage(&self.prefab_mgr);
        self.prefab_ed.deinit();
        self.console_state.deinit();
        self.asset_browser_state.deinit(device);
        self.inspector_state.deinit();
        self.viewport_state.deinit(device);
        self.outliner_state.deinit();
        self.picking_pipe.deinit(device);
        self.asset_db.deinit();
        var svc: game_host.EngineServices = .{
            .world = &self.world,
            .type_registry = &self.reflect_reg,
            .component_registry = &self.comp_reg,
        };
        self.game_host.deinit(&svc);
        self.pie_session.deinit();
        self.dock_mgr.deinit(device);
        self.cmd_reg.deinit();
        self.selection_mgr.deinit();
        self.propagator.deinit();
        self.world.deinit();
        self.prefab_mgr.deinit();
        self.comp_reg.deinit();
        self.reflect_reg.deinit();
        self.gpa.destroy(self);
    }

    fn registerSpawners(self: *EditorContext) !void {
        const spawners = [_]dock.TabSpawner{
            .{ .type_id = "editor.outliner", .display_name = "Scene Outliner", .role = .panel, .draw_fn = drawOutlinerTab },
            .{ .type_id = "editor.inspector", .display_name = "Inspector", .role = .panel, .draw_fn = drawInspectorTab },
            .{ .type_id = "editor.viewport.scene", .display_name = "Scene (3D)", .role = .document, .draw_fn = drawSceneViewportTab },
            .{ .type_id = "editor.viewport.game", .display_name = "Game", .role = .document, .draw_fn = drawGameViewportTab },
            .{ .type_id = "editor.asset_browser", .display_name = "Asset Browser", .role = .panel, .draw_fn = drawAssetBrowserTab },
            .{ .type_id = "editor.console", .display_name = "Console", .role = .panel, .draw_fn = drawConsoleTab },
            .{ .type_id = "editor.profiler", .display_name = "Profiler & RenderGraph", .role = .panel, .draw_fn = drawProfilerTab },
            .{ .type_id = "editor.doc.prefab", .display_name = "Prefab Editor", .role = .document, .singleton = false, .draw_fn = drawPrefabDocTab },
            .{ .type_id = "editor.doc.material", .display_name = "Material Editor", .role = .document, .singleton = false, .draw_fn = drawMaterialDocTab },
            .{ .type_id = "editor.doc.tilemap", .display_name = "Tilemap Painter", .role = .document, .singleton = true, .draw_fn = drawTilemapDocTab },
            .{ .type_id = "editor.doc.timeline", .display_name = "Timeline & Curves", .role = .document, .singleton = true, .draw_fn = drawTimelineDocTab },
            .{ .type_id = "editor.doc.ui_canvas", .display_name = "UI Canvas Editor", .role = .document, .singleton = true, .draw_fn = drawUiCanvasDocTab },
        };
        for (spawners) |sp| try self.dock_mgr.registerSpawner(sp);

        // Register console debug commands
        try self.console_state.registerCommand(.{ .name = "r.wireframe", .help = "Toggle wireframe (0|1)", .handler = consoleWireframe });
        try self.console_state.registerCommand(.{ .name = "stats.reset", .help = "Reset profiler frame history", .handler = consoleStatsReset });
        try self.console_state.registerCommand(.{ .name = "pie.play", .help = "Enter Play-In-Editor session", .handler = consolePiePlay });
        try self.console_state.registerCommand(.{ .name = "pie.stop", .help = "Stop active PIE session", .handler = consolePieStop });
    }

    fn registerDefaultCommands(self: *EditorContext) !void {
        try self.cmd_reg.register(.{ .id = "edit.undo", .label = "Undo", .category = "Edit", .shortcut = .{ .key = .z, .ctrl = true }, .callback = cmdUndo });
        try self.cmd_reg.register(.{ .id = "edit.redo", .label = "Redo", .category = "Edit", .shortcut = .{ .key = .y, .ctrl = true }, .callback = cmdRedo });
        try self.cmd_reg.register(.{ .id = "tool.select", .label = "Select Tool", .category = "Tools", .shortcut = .{ .key = .q }, .callback = cmdToolSelect });
        try self.cmd_reg.register(.{ .id = "tool.translate", .label = "Move Tool", .category = "Tools", .shortcut = .{ .key = .w }, .callback = cmdToolTranslate });
        try self.cmd_reg.register(.{ .id = "tool.rotate", .label = "Rotate Tool", .category = "Tools", .shortcut = .{ .key = .e }, .callback = cmdToolRotate });
        try self.cmd_reg.register(.{ .id = "tool.scale", .label = "Scale Tool", .category = "Tools", .shortcut = .{ .key = .r }, .callback = cmdToolScale });
        try self.cmd_reg.register(.{ .id = "tool.rect2d", .label = "2D Rect Tool", .category = "Tools", .shortcut = .{ .key = .t }, .callback = cmdToolRect });
        try self.cmd_reg.register(.{ .id = "view.drawer", .label = "Toggle Content Drawer", .category = "View", .shortcut = .{ .key = .space, .ctrl = true }, .callback = cmdToggleDrawer });
        try self.cmd_reg.register(.{ .id = "view.palette", .label = "Command Palette", .category = "View", .shortcut = .{ .key = .p, .ctrl = true }, .callback = cmdTogglePalette });
        try self.cmd_reg.register(.{ .id = "build.shaders", .label = "Shader Hot-Reload", .category = "Build", .shortcut = .{ .key = .f5 }, .callback = cmdReloadShaders });
        try self.cmd_reg.register(.{ .id = "build.export", .label = "Export Project...", .category = "Build", .callback = cmdOpenExport });
        try self.cmd_reg.register(.{ .id = "doc.material", .label = "Open Material Editor", .category = "Assets", .callback = cmdOpenMaterialDoc });
        try self.cmd_reg.register(.{ .id = "doc.tilemap", .label = "Open Tilemap Painter", .category = "Assets", .callback = cmdOpenTilemapDoc });
        try self.cmd_reg.register(.{ .id = "doc.timeline", .label = "Open Timeline & Curves", .category = "Assets", .callback = cmdOpenTimelineDoc });
        try self.cmd_reg.register(.{ .id = "doc.ui_canvas", .label = "Open UI Canvas Editor", .category = "Assets", .callback = cmdOpenUiCanvasDoc });
    }

    pub fn activeWorld(self: *EditorContext) *ecs.World {
        return self.pie_session.getActiveWorld(&self.world);
    }

    pub fn activeHistory(self: *EditorContext) *CommandHistory {
        return if (self.pie_session.state.isRunning()) &self.pie_history else &self.history;
    }

    pub fn activePrefabManager(self: *EditorContext) *scene.PrefabManager {
        return if (self.pie_session.pie_prefabs) |*pm| pm else &self.prefab_mgr;
    }

    fn findEntityByUuid(world: *const ecs.World, uuid: scene.Uuid) ecs.Entity {
        const store = world.storeConst(scene.UuidComponent) orelse return .invalid;
        for (store.entities()) |e| {
            if (store.getConst(e)) |uc| {
                if (uc.value.eql(uuid)) return e;
            }
        }
        return .invalid;
    }

    fn enterPieSession(self: *EditorContext, simulate: bool, io: core.Io) !void {
        var sel_uuids: std.ArrayList(scene.Uuid) = .empty;
        defer sel_uuids.deinit(self.gpa);
        var primary_uuid: ?scene.Uuid = null;

        if (self.pie_session.state == .editing) {
            self.saved_editor_selection.clearRetainingCapacity();
            try self.saved_editor_selection.appendSlice(self.gpa, self.selection_mgr.entities.items);
            self.saved_editor_primary = self.selection_mgr.primary_entity;

            for (self.selection_mgr.entities.items) |ent| {
                if (self.world.get(scene.UuidComponent, ent)) |uc| {
                    try sel_uuids.append(self.gpa, uc.value);
                }
            }
            if (self.selection_mgr.primary_entity.isValid()) {
                if (self.world.get(scene.UuidComponent, self.selection_mgr.primary_entity)) |uc| {
                    primary_uuid = uc.value;
                }
            }
        }

        if (simulate) {
            try self.pie_session.enterSimulate(&self.world, &self.comp_reg, &self.prefab_mgr, io);
        } else {
            try self.pie_session.enterPlay(&self.world, &self.comp_reg, &self.prefab_mgr, io);
        }
        self.pie_history.clear();

        // Remap editor selection to matching UUID entities inside the isolated PIE world.
        self.selection_mgr.clearEntities();
        if (self.pie_session.pie_world) |*pw| {
            for (sel_uuids.items) |uid| {
                const pie_ent = findEntityByUuid(pw, uid);
                if (pie_ent.isValid()) self.selection_mgr.addEntity(pie_ent) catch {};
            }
            if (primary_uuid) |puid| {
                const pie_primary = findEntityByUuid(pw, puid);
                if (pie_primary.isValid()) self.selection_mgr.primary_entity = pie_primary;
            }
            self.selection_mgr.pruneDead(pw);
        }
    }

    pub fn enterPlay(self: *EditorContext, io: core.Io) !void {
        try self.enterPieSession(false, io);
    }

    pub fn enterSimulate(self: *EditorContext, io: core.Io) !void {
        try self.enterPieSession(true, io);
    }

    pub fn stopPie(self: *EditorContext) void {
        self.pie_session.stop();
        self.pie_history.clear();
        self.selection_mgr.setEntities(self.saved_editor_selection.items) catch {
            self.selection_mgr.clearEntities();
        };
        if (self.saved_editor_primary.isValid() and self.world.isAlive(self.saved_editor_primary)) {
            self.selection_mgr.primary_entity = self.saved_editor_primary;
        }
        self.selection_mgr.pruneDead(&self.world);
        self.saved_editor_selection.clearRetainingCapacity();
        self.saved_editor_primary = .invalid;
    }

    pub fn updateSimulation(self: *EditorContext, dt: f32, jobs: ?*core.JobSystem) !void {
        self.timeline_ed.tick(dt);
        if (self.pie_session.state.isStepping()) {
            try self.pie_session.update(dt, jobs);
        }
        try self.propagator.propagate(self.activeWorld(), jobs);
        self.selection_mgr.pruneDead(self.activeWorld());
    }

    pub fn captureRenderGraphSnapshot(self: *EditorContext, rg: *const graph.RenderGraph, aliasing: graph.AliasingStats) !void {
        const next = try rg.captureSnapshot(self.gpa, aliasing);
        if (self.rg_snapshot) |*old| old.deinit(self.gpa);
        self.rg_snapshot = next;
    }

    pub fn drawFrame(self: *EditorContext, ui_ctx: *ui.UiContext, device: *rhi.Device, io: core.Io) !void {
        self.last_io = io;
        switch (self.pending_pie_action) {
            .none => {},
            .play => {
                self.pending_pie_action = .none;
                self.enterPlay(io) catch |err| {
                    self.log_sink.pushFmt(.err, "pie", "Failed to enter PIE: {s}", .{@errorName(err)});
                };
            },
            .simulate => {
                self.pending_pie_action = .none;
                self.enterSimulate(io) catch |err| {
                    self.log_sink.pushFmt(.err, "pie", "Failed to enter Simulate: {s}", .{@errorName(err)});
                };
            },
            .stop => {
                self.pending_pie_action = .none;
                self.stopPie();
            },
        }
        const now_ts = core.compat.now(io);
        if (self.start_time == null) self.start_time = now_ts;
        self.frame_time_ns = core.compat.elapsedNs(self.start_time.?, now_ts);

        // Sync PIE master audio mute toggle
        if (self.pie_session.audio_engine) |*ae| {
            ae.setMasterGain(if (self.viewport_state.game_muted) 0.0 else 1.0);
        }

        // Handle Escape contextually (close palette, export modal, or unpinned drawer) instead of quitting.
        if (ui_ctx.input.isKeyJustPressed(.escape)) {
            if (self.palette_open) {
                self.palette_open = false;
            } else if (self.export_modal.open) {
                self.export_modal.open = false;
            } else if (self.dock_mgr.drawer_open and !self.dock_mgr.drawer_pinned) {
                self.dock_mgr.drawer_open = false;
            }
        }

        // Dispatch keyboard shortcuts only when no text input or modal is active.
        const shortcuts_allowed = !ui_ctx.router.text_focus_active and
            !self.palette_open and
            !self.export_modal.open and
            ui_ctx.router.active_modal_z < ui.ZLayer.modal;
        if (shortcuts_allowed) {
            _ = self.cmd_reg.processShortcuts(ui_ctx.input, self);
        }

        // Consume double-click frame request from Outliner
        if (self.outliner_state.pending_frame_entity.isValid()) {
            const fe = self.outliner_state.pending_frame_entity;
            self.outliner_state.pending_frame_entity = .invalid;
            if (self.activeWorld().isAlive(fe)) {
                self.viewport_state.frameEntity(self.activeWorld(), fe);
            }
        }

        // Root full-screen vertical layout
        _ = try ui_ctx.openBox(.{
            .id = ui_ctx.makeId("editor_root"),
            .layout = .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .height = .{ .grow = .{} },
                .gap = 0.0,
            },
            .paint = .{ .bg_color = ui_ctx.theme.bg_canvas },
            .flags = .{ .draw_background = true, .clip_children = true },
        });
        defer ui_ctx.closeBox();

        // 1. Custom Titlebar & Menu Bar (28px)
        try self.drawMenuBar(ui_ctx, device);

        // 2. Global Action Toolbar (38px)
        try self.drawGlobalToolbar(ui_ctx, io);

        // 3. Docked Workspace Area
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .height = .{ .grow = .{} },
                .padding = ui.Edges.all(2.0),
            },
            .paint = .{ .bg_color = ui_ctx.theme.bg_canvas },
            .flags = .{ .draw_background = true, .clip_children = true },
        });
        try self.dock_mgr.drawWindow(self.dock_mgr.main_window, ui_ctx, self, device);
        ui_ctx.closeBox();

        // 4. Status Bar (24px)
        try self.drawStatusBar(ui_ctx);

        // 5. Overlays (Slide-up Content Drawer, Command Palette, Export Modal)
        try self.dock_mgr.drawDrawerOverlay(ui_ctx, self);
        try self.drawCommandPalette(ui_ctx);
        try self.export_modal.drawModal(ui_ctx, &self.log_sink);
    }

    fn drawMenuBar(self: *EditorContext, ui_ctx: *ui.UiContext, device: *rhi.Device) !void {
        const t = &ui_ctx.theme;
        try ui.widgets.beginMenuBar(ui_ctx);
        defer ui.widgets.endMenuBar(ui_ctx);

        // Brand emblem pill
        _ = try ui_ctx.leafBox(.{
            .layout = .{
                .width = .{ .fixed = 20.0 },
                .height = .{ .fixed = 20.0 },
                .margin = .{ .right = 4.0 },
            },
            .paint = .{
                .bg_color = t.accent,
                .bg_color_end = t.accent_hover,
                .gradient_angle_rad = 0.785,
                .corner_radius = ui.style.radiiUniform(4.0),
            },
            .text = .{
                .text = "G",
                .color = t.text_on_accent,
                .font_size = t.font_size_small,
                .font_slot = .heading,
                .align_mode = .center,
            },
            .flags = .{ .draw_background = true, .draw_text = true, .clip_children = true },
        });

        if (try ui.widgets.beginPopupMenu(ui_ctx, "File")) {
            if (try ui.widgets.menuItem(ui_ctx, "Export Project...")) self.export_modal.open = true;
            if (try ui.widgets.menuItem(ui_ctx, "Exit")) self.quit_requested = true;
            ui.widgets.endPopupMenu(ui_ctx);
        }
        if (try ui.widgets.beginPopupMenu(ui_ctx, "Edit")) {
            if (try ui.widgets.menuItem(ui_ctx, "Undo (Ctrl+Z)")) _ = self.cmd_reg.invoke("edit.undo", self);
            if (try ui.widgets.menuItem(ui_ctx, "Redo (Ctrl+Y)")) _ = self.cmd_reg.invoke("edit.redo", self);
            ui.widgets.endPopupMenu(ui_ctx);
        }
        if (try ui.widgets.beginPopupMenu(ui_ctx, "Entity")) {
            if (try ui.widgets.menuItem(ui_ctx, "Empty Entity")) {
                _ = panels.outliner.OutlinerState.spawnEntityUndoable(self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen, "Entity", .empty) catch {};
            }
            if (try ui.widgets.menuItem(ui_ctx, "3D Mesh")) {
                _ = panels.outliner.OutlinerState.spawnEntityUndoable(self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen, "Mesh", .mesh3d) catch {};
            }
            if (try ui.widgets.menuItem(ui_ctx, "Point Light")) {
                _ = panels.outliner.OutlinerState.spawnEntityUndoable(self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen, "PointLight", .point_light) catch {};
            }
            if (try ui.widgets.menuItem(ui_ctx, "Camera")) {
                _ = panels.outliner.OutlinerState.spawnEntityUndoable(self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen, "Camera", .camera) catch {};
            }
            if (try ui.widgets.menuItem(ui_ctx, "2D Sprite")) {
                _ = panels.outliner.OutlinerState.spawnEntityUndoable(self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen, "Sprite", .sprite2d) catch {};
            }
            ui.widgets.endPopupMenu(ui_ctx);
        }
        if (try ui.widgets.beginPopupMenu(ui_ctx, "View")) {
            if (try ui.widgets.menuItem(ui_ctx, "Content Drawer (Ctrl+Space)")) self.dock_mgr.toggleDrawer(.invalid);
            if (try ui.widgets.menuItem(ui_ctx, "Command Palette (Ctrl+P)")) self.palette_open = !self.palette_open;
            if (try ui.widgets.menuItem(ui_ctx, "Material Editor")) _ = self.cmd_reg.invoke("doc.material", self);
            if (try ui.widgets.menuItem(ui_ctx, "Tilemap Painter")) _ = self.cmd_reg.invoke("doc.tilemap", self);
            if (try ui.widgets.menuItem(ui_ctx, "Timeline & Curves")) _ = self.cmd_reg.invoke("doc.timeline", self);
            if (try ui.widgets.menuItem(ui_ctx, "UI Canvas Editor")) _ = self.cmd_reg.invoke("doc.ui_canvas", self);
            ui.widgets.endPopupMenu(ui_ctx);
        }
        if (try ui.widgets.beginPopupMenu(ui_ctx, "Build")) {
            if (try ui.widgets.menuItem(ui_ctx, "Shader Hot-Reload (F5)")) _ = self.cmd_reg.invoke("build.shaders", self);
            if (try ui.widgets.menuItem(ui_ctx, "Export...")) self.export_modal.open = true;
            ui.widgets.endPopupMenu(ui_ctx);
        }
        if (try ui.widgets.beginPopupMenu(ui_ctx, "Theme")) {
            if (try ui.widgets.menuItem(ui_ctx, "Obsidian (Dark)")) ui_ctx.setThemePreset(.obsidian);
            if (try ui.widgets.menuItem(ui_ctx, "Slate Light")) ui_ctx.setThemePreset(.slate_light);
            if (try ui.widgets.menuItem(ui_ctx, "High Contrast")) ui_ctx.setThemePreset(.high_contrast);
            ui.widgets.endPopupMenu(ui_ctx);
        }

        try ui_ctx.spacer();
        const title_txt = try ui_ctx.fmtText("{s}  /  {s}{s}", .{
            self.project_name.slice(),
            self.scene_name.slice(),
            if (self.history.isDirty()) " *" else "",
        });
        try ui.widgets.label(ui_ctx, title_txt, .{
            .variant = .small,
            .color = if (self.history.isDirty()) t.warning else t.text_secondary,
        });
        try ui_ctx.spacer();

        if (try ui.widgets.dropdownWithWidth(ui_ctx, "Preset", &.{ "Default", "2D Studio", "Wide", "Profiler" }, &self.preset_idx, .{ .fixed = 112.0 })) {
            const p: WorkspacePreset = @fromBackingInt(@as(u8, @intCast(@min(self.preset_idx, 3))));
            self.dock_mgr.applyPreset(p, device) catch {};
        }
    }

    fn drawGlobalToolbar(self: *EditorContext, ui_ctx: *ui.UiContext, io: core.Io) !void {
        const t = &ui_ctx.theme;
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .height = .{ .fixed = 38.0 },
                .padding = ui.Edges.xy(8.0, 4.0),
                .gap = 6.0,
                .cross_align = .center,
            },
            .paint = .{
                .bg_color = t.bg_panel,
                .border_color = t.border_subtle,
                .border_width = 1.0,
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        defer ui_ctx.closeBox();

        // Left: Gizmo tools
        var tool_idx: usize = @intFromEnum(self.gizmo.tool);
        if (try ui.widgets.segmentedControl(ui_ctx, "gizmo_tools", &.{ "Q Sel", "W Move", "E Rot", "R Scl", "T Rect" }, &tool_idx)) {
            self.gizmo.tool = @fromBackingInt(@as(u8, @intCast(@min(tool_idx, 4))));
        }
        try ui.widgets.separator(ui_ctx, false);
        var local_mode = self.gizmo.coord_space == .local;
        if ((try ui.widgets.toggleButton(ui_ctx, if (local_mode) "Local" else "World", &local_mode)).clicked) {
            self.gizmo.coord_space = if (local_mode) .local else .world;
        }
        _ = try ui.widgets.toggleButton(ui_ctx, "Snap", &self.gizmo.snap.enabled);

        try ui_ctx.spacer();

        // Center: UE5-inspired PIE Transport Pill
        const pie_running = self.pie_session.state.isRunning();
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .height = .{ .fixed = 28.0 },
                .padding = ui.Edges.xy(4.0, 2.0),
                .gap = 4.0,
                .cross_align = .center,
            },
            .paint = .{
                .bg_color = t.bg_input,
                .border_color = if (pie_running) t.pie_accent else t.border_subtle,
                .border_width = 1.0,
                .corner_radius = ui.style.radiiUniform(t.corner_md),
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        if (self.pie_session.state == .editing) {
            if ((try ui.widgets.button(ui_ctx, "Play", .{ .height = 22.0, .primary = true, .icon = .play })).clicked) {
                self.enterPlay(io) catch |err| {
                    self.log_sink.pushFmt(.err, "pie", "Failed to enter PIE: {s}", .{@errorName(err)});
                };
                if (self.pie_session.state == .playing) {
                    self.log_sink.push(.info, "pie", "Entered Play-In-Editor (isolated world clone)");
                }
            }
            if ((try ui.widgets.button(ui_ctx, "Simulate", .{ .height = 22.0 })).clicked) {
                self.enterSimulate(io) catch |err| {
                    self.log_sink.pushFmt(.err, "pie", "Failed to enter Simulate: {s}", .{@errorName(err)});
                };
                if (self.pie_session.state == .simulating) {
                    self.log_sink.push(.info, "pie", "Entered Simulate mode");
                }
            }
        } else {
            if ((try ui.widgets.button(ui_ctx, if (self.pie_session.state == .paused) "Resume" else "Pause", .{ .height = 22.0, .icon = .pause })).clicked) {
                self.pie_session.togglePause();
            }
            if ((try ui.widgets.button(ui_ctx, "Step", .{ .height = 22.0 })).clicked) {
                self.pie_session.stepFixed(1.0 / 60.0, null) catch {};
            }
            if (self.pie_session.state == .ejected) {
                if ((try ui.widgets.button(ui_ctx, "Possess", .{ .height = 22.0 })).clicked) self.pie_session.possess();
            } else if (self.pie_session.state == .playing) {
                if ((try ui.widgets.button(ui_ctx, "Eject", .{ .height = 22.0 })).clicked) self.pie_session.eject();
            }
            if ((try ui.widgets.button(ui_ctx, "Stop", .{ .height = 22.0, .danger = true, .icon = .stop })).clicked) {
                self.stopPie();
                self.log_sink.push(.info, "pie", "Stopped PIE — editor world restored");
            }
        }
        ui_ctx.closeBox();

        try ui_ctx.spacer();

        // Right: Hot-Reload / Shaders / Command Palette
        const hr_lbl = try ui_ctx.fmtText("Reload ({s})", .{self.game_host.getStatus().label()});
        if ((try ui.widgets.button(ui_ctx, hr_lbl, .{ .icon = .refresh })).clicked) {
            if (self.on_reload_game_module) |cb| {
                cb(self.hook_user_ctx);
                self.log_sink.push(.info, "hot_reload", "Triggered game module hot-reload");
            } else {
                self.log_sink.push(.info, "hot_reload", "No game module configured for hot-reload");
            }
        }
        if ((try ui.widgets.button(ui_ctx, "Shaders", .{})).clicked) {
            _ = self.cmd_reg.invoke("build.shaders", self);
        }
        if ((try ui.widgets.button(ui_ctx, "Ctrl+P", .{ .icon = .search })).clicked) {
            self.palette_open = !self.palette_open;
        }
    }

    fn drawStatusBar(self: *EditorContext, ui_ctx: *ui.UiContext) !void {
        const t = &ui_ctx.theme;
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .height = .{ .fixed = 24.0 },
                .padding = ui.Edges.xy(8.0, 2.0),
                .gap = 8.0,
                .cross_align = .center,
            },
            .paint = .{
                .bg_color = t.bg_header,
                .border_color = t.border_subtle,
                .border_width = 1.0,
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        defer ui_ctx.closeBox();

        if ((try ui.widgets.button(ui_ctx, "Content Drawer", .{ .height = 19.0, .icon = .panel_bottom })).clicked) {
            self.dock_mgr.toggleDrawer(.invalid);
        }
        try ui.widgets.separator(ui_ctx, false);

        var name_buf: [64]u8 = undefined;
        const sel_lbl = if (self.selection_mgr.count() == 1 and self.selection_mgr.primary_entity.isValid() and self.activeWorld().isAlive(self.selection_mgr.primary_entity))
            try ui_ctx.fmtText("Selected: {s}", .{panels.outliner.entityDisplayName(self.activeWorld(), self.selection_mgr.primary_entity, &name_buf)})
        else
            try ui_ctx.fmtText("Selected: {d}", .{self.selection_mgr.count()});
        try ui.widgets.label(ui_ctx, sel_lbl, .{ .variant = .small });

        const pie_lbl = try ui_ctx.fmtText("{s}", .{@tagName(self.pie_session.state)});
        try ui.widgets.badge(ui_ctx, pie_lbl, if (self.pie_session.state.isRunning()) t.pie_accent else t.bg_elevated, if (self.pie_session.state.isRunning()) t.text_on_accent else t.text_secondary);

        try ui_ctx.spacer();

        const c = self.log_sink.counts();
        const log_lbl = try ui_ctx.fmtText("{d} Err  {d} Warn", .{ c.err, c.warn });
        const log_btn_id = ui_ctx.makeId("status_log_btn");
        const log_inter = ui_ctx.interactionFor(log_btn_id);
        _ = try ui_ctx.leafBox(.{
            .id = log_btn_id,
            .layout = .{
                .width = .{ .fit_content = .{} },
                .height = .{ .fixed = 19.0 },
                .padding = ui.Edges.xy(6.0, 1.0),
            },
            .paint = .{
                .bg_color = if (log_inter.hovered) t.bg_hover else math.Color.transparent,
                .corner_radius = ui.style.radiiUniform(3.0),
            },
            .text = .{
                .text = log_lbl,
                .color = if (c.err > 0) t.danger else if (c.warn > 0) t.warning else t.text_secondary,
                .font_size = t.font_size_small,
            },
            .cursor_shape = .pointer,
            .flags = .{ .clickable = true, .draw_background = true, .draw_text = true, .clip_children = true },
        });
        if (log_inter.clicked) {
            const ctab = self.dock_mgr.findTabByType("editor.console");
            if (ctab.isValid()) self.dock_mgr.focusTab(ctab);
        }

        try ui.widgets.separator(ui_ctx, false);

        const fps = if (self.last_frame_ms > 0.01) 1000.0 / self.last_frame_ms else 0.0;
        const perf_lbl = try ui_ctx.fmtText("{d:.0} FPS  |  {d:.2} ms CPU  |  {d:.2} ms GPU", .{ fps, self.last_frame_ms, self.last_gpu_ms });
        try ui.widgets.label(ui_ctx, perf_lbl, .{ .variant = .small, .color = t.text_secondary });
    }

    fn drawCommandPalette(self: *EditorContext, ui_ctx: *ui.UiContext) !void {
        if (!try ui.widgets.beginModal(ui_ctx, "Command Palette", &self.palette_open, 480.0, 340.0)) return;
        defer ui.widgets.endModal(ui_ctx);

        try ui.widgets.label(ui_ctx, "Command Palette", .{ .variant = .heading });
        _ = try ui.widgets.searchBoxWithAllocator(ui_ctx, "palette_search", &self.palette_search, self.gpa, "Type a command or action...");
        const matches = try self.cmd_reg.searchFuzzy(ui_ctx.frame_arena, self.palette_search.items);
        try ui.widgets.beginScrollArea(ui_ctx, "palette_list", .{ .grow = .{} }, .{ .grow = .{ .min = 180.0 } });
        for (matches[0..@min(matches.len, 16)]) |m| {
            const e = self.cmd_reg.entries.items[m.entry_index];
            var sc_buf: [32]u8 = undefined;
            const sc_txt = e.shortcut.format(&sc_buf);
            const row_id = ui_ctx.makeId(try ui_ctx.fmtText("pal_row_{s}", .{e.id}));
            const inter = ui_ctx.interactionFor(row_id);
            _ = try ui_ctx.openBox(.{
                .id = row_id,
                .layout = .{
                    .direction = .row,
                    .width = .{ .grow = .{} },
                    .height = .{ .fixed = 26.0 },
                    .padding = ui.Edges.xy(8.0, 2.0),
                    .gap = 8.0,
                    .cross_align = .center,
                },
                .paint = .{
                    .bg_color = if (inter.hovered) ui_ctx.theme.accent else ui_ctx.theme.bg_elevated,
                    .corner_radius = ui.style.radiiUniform(ui_ctx.theme.corner_sm),
                },
                .cursor_shape = .pointer,
                .flags = .{ .clickable = true, .draw_background = true, .clip_children = true },
            });
            try ui.widgets.badge(ui_ctx, e.category, if (inter.hovered) ui_ctx.theme.accent_hover else ui_ctx.theme.bg_input, if (inter.hovered) ui_ctx.theme.text_on_accent else ui_ctx.theme.text_secondary);
            try ui.widgets.label(ui_ctx, e.label, .{
                .variant = .body,
                .color = if (inter.hovered) ui_ctx.theme.text_on_accent else ui_ctx.theme.text_primary,
                .overflow = .ellipsis,
            });
            if (sc_txt.len > 0) {
                try ui.widgets.badge(ui_ctx, sc_txt, if (inter.hovered) ui_ctx.theme.accent_hover else ui_ctx.theme.bg_input, if (inter.hovered) ui_ctx.theme.text_on_accent else ui_ctx.theme.text_secondary);
            }
            ui_ctx.closeBox();
            if (inter.clicked) {
                _ = self.cmd_reg.invoke(e.id, self);
                self.palette_open = false;
            }
        }
        ui.widgets.endScrollArea(ui_ctx);
    }

    // -----------------------------------------------------------------------
    // Tab draw thunks
    // -----------------------------------------------------------------------

    fn cast(ptr: *anyopaque) *EditorContext {
        return @ptrCast(@alignCast(ptr));
    }

    fn drawOutlinerTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.outliner_state.draw(ui_ctx, self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.uuid_gen) catch {};
    }

    fn drawInspectorTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.inspector_state.draw(ui_ctx, self.activeWorld(), &self.comp_reg, self.activePrefabManager(), &self.asset_db, &self.selection_mgr, self.activeHistory(), self.frame_time_ns) catch {};
    }

    fn drawSceneViewportTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.viewport_state.drawSceneViewport(ui_ctx, self.activeWorld(), &self.comp_reg, &self.selection_mgr, self.activeHistory(), &self.gizmo, self.frame_time_ns) catch {};
    }

    fn drawGameViewportTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.viewport_state.drawGameViewport(ui_ctx, self.last_frame_ms) catch {};
    }

    fn drawAssetBrowserTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.asset_browser_state.draw(ui_ctx, &self.asset_db, &self.selection_mgr, self) catch {};
    }

    fn drawConsoleTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.console_state.draw(ui_ctx, &self.log_sink, self) catch {};
    }

    fn drawProfilerTab(ptr: *anyopaque, _: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        const rg_ptr: ?*const graph.RenderGraphSnapshot = if (self.rg_snapshot) |*s| s else null;
        self.profiler_state.draw(ui_ctx, &self.frame_history, &self.profiler, &self.alloc_registry, rg_ptr, null) catch {};
    }

    fn drawPrefabDocTab(ptr: *anyopaque, tab: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        const state = if (tab.user_data != 0) self.doc_prefabs.getPtr(tab.user_data) orelse &self.prefab_ed else &self.prefab_ed;
        const path = tab.docPath();
        if (path.len > 0 and !std.mem.eql(u8, state.active_path.slice(), path)) {
            if (self.prefab_mgr.findPrefabByPath(path)) |pf| {
                state.openPrefab(&self.prefab_mgr, &self.comp_reg, pf.id) catch {};
            }
        }
        state.draw(ui_ctx, &self.prefab_mgr, &self.world, &self.comp_reg) catch {};
        tab.dirty = state.dirty;
    }

    fn drawMaterialDocTab(ptr: *anyopaque, tab: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        const state = if (tab.user_data != 0) self.doc_materials.getPtr(tab.user_data) orelse &self.material_ed else &self.material_ed;
        const path = tab.docPath();
        if (path.len > 0 and !std.mem.eql(u8, state.doc_path.slice(), path)) {
            if (self.last_io) |io| {
                state.loadFromFile(io, self.gpa, path) catch {
                    state.doc_path = scene.PathStr.fromSlice(path);
                };
            } else {
                state.doc_path = scene.PathStr.fromSlice(path);
            }
        }
        state.drawWithHistory(ui_ctx, &self.history, self.last_io, self.frame_time_ns) catch {};
        tab.dirty = state.dirty;
    }

    fn drawTilemapDocTab(ptr: *anyopaque, tab: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.tilemap_ed.drawWithHistory(ui_ctx, &self.history, self.frame_time_ns) catch {};
        tab.dirty = self.tilemap_ed.dirty;
    }

    fn drawTimelineDocTab(ptr: *anyopaque, tab: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.timeline_ed.drawWithHistory(ui_ctx, &self.history, self.frame_time_ns) catch {};
        tab.dirty = self.timeline_ed.dirty;
    }

    fn drawUiCanvasDocTab(ptr: *anyopaque, tab: *dock.TabInstance, ui_ctx: *ui.UiContext) void {
        const self = cast(ptr);
        self.ui_canvas_ed.drawWithHistory(ui_ctx, &self.history, self.frame_time_ns) catch {};
        tab.dirty = self.ui_canvas_ed.dirty;
    }

    fn onAssetOpen(ptr: *anyopaque, path: []const u8, _: assets.AssetUuid) void {
        const self = cast(ptr);
        const ext = std.fs.path.extension(path);
        const base = std.fs.path.basename(path);
        if (std.ascii.eqlIgnoreCase(ext, ".gprefab")) {
            const tid = self.dock_mgr.openTab("editor.doc.prefab", base, path, .invalid) catch return;
            if (self.dock_mgr.tabs.get(tid)) |tab| {
                if (tab.user_data == 0) {
                    const slot = self.next_doc_slot;
                    self.next_doc_slot += 1;
                    var st = docs.prefab_editor.PrefabEditorState.init(self.gpa);
                    if (self.prefab_mgr.findPrefabByPath(path)) |pf| {
                        st.openPrefab(&self.prefab_mgr, &self.comp_reg, pf.id) catch {};
                    }
                    if (self.doc_prefabs.put(self.gpa, slot, st)) |_| {
                        tab.user_data = slot;
                    } else |_| {
                        st.closeStage(&self.prefab_mgr);
                        st.deinit();
                    }
                }
            }
        } else if (std.ascii.eqlIgnoreCase(ext, ".gmat")) {
            const tid = self.dock_mgr.openTab("editor.doc.material", base, path, .invalid) catch return;
            if (self.dock_mgr.tabs.get(tid)) |tab| {
                if (tab.user_data == 0) {
                    const slot = self.next_doc_slot;
                    self.next_doc_slot += 1;
                    var st: docs.material_editor.MaterialEditorState = .{};
                    if (self.last_io) |io| {
                        st.loadFromFile(io, self.gpa, path) catch {
                            st.doc_path = scene.PathStr.fromSlice(path);
                        };
                    } else {
                        st.doc_path = scene.PathStr.fromSlice(path);
                    }
                    if (self.doc_materials.put(self.gpa, slot, st)) |_| {
                        tab.user_data = slot;
                    } else |_| {}
                }
            }
        } else if (std.ascii.eqlIgnoreCase(ext, ".gtilemap")) {
            self.tilemap_ed.doc_path = scene.PathStr.fromSlice(path);
            _ = self.dock_mgr.openTab("editor.doc.tilemap", base, path, .invalid) catch {};
        } else if (std.ascii.eqlIgnoreCase(ext, ".ganim")) {
            self.timeline_ed.doc_path = scene.PathStr.fromSlice(path);
            _ = self.dock_mgr.openTab("editor.doc.timeline", base, path, .invalid) catch {};
        } else if (std.ascii.eqlIgnoreCase(ext, ".gui")) {
            self.ui_canvas_ed.doc_path = scene.PathStr.fromSlice(path);
            _ = self.dock_mgr.openTab("editor.doc.ui_canvas", base, path, .invalid) catch {};
        }
    }

    // -----------------------------------------------------------------------
    // Command & Console handlers
    // -----------------------------------------------------------------------

    fn cmdUndo(ptr: ?*anyopaque) void {
        const self = cast(ptr.?);
        var t: commands.CommandTarget = .{ .world = self.activeWorld(), .comp_reg = &self.comp_reg, .prefab_mgr = self.activePrefabManager() };
        _ = self.activeHistory().undo(&t) catch {};
    }
    fn cmdRedo(ptr: ?*anyopaque) void {
        const self = cast(ptr.?);
        var t: commands.CommandTarget = .{ .world = self.activeWorld(), .comp_reg = &self.comp_reg, .prefab_mgr = self.activePrefabManager() };
        _ = self.activeHistory().redo(&t) catch {};
    }
    fn cmdToolSelect(ptr: ?*anyopaque) void {
        cast(ptr.?).gizmo.tool = .select;
    }
    fn cmdToolTranslate(ptr: ?*anyopaque) void {
        cast(ptr.?).gizmo.tool = .translate;
    }
    fn cmdToolRotate(ptr: ?*anyopaque) void {
        cast(ptr.?).gizmo.tool = .rotate;
    }
    fn cmdToolScale(ptr: ?*anyopaque) void {
        cast(ptr.?).gizmo.tool = .scale;
    }
    fn cmdToolRect(ptr: ?*anyopaque) void {
        cast(ptr.?).gizmo.tool = .rect_2d;
    }
    fn cmdToggleDrawer(ptr: ?*anyopaque) void {
        cast(ptr.?).dock_mgr.toggleDrawer(.invalid);
    }
    fn cmdTogglePalette(ptr: ?*anyopaque) void {
        const self = cast(ptr.?);
        self.palette_open = !self.palette_open;
    }
    fn cmdReloadShaders(ptr: ?*anyopaque) void {
        const self = cast(ptr.?);
        self.shader_reload_count += 1;
        if (self.on_reload_shaders) |cb| {
            cb(self.hook_user_ctx);
            self.log_sink.pushFmt(.info, "shaders", "Shader hot-reload #{d} executed", .{self.shader_reload_count});
        } else {
            self.log_sink.pushFmt(.info, "shaders", "No shader reload hook bound (check #{d})", .{self.shader_reload_count});
        }
    }
    fn cmdOpenExport(ptr: ?*anyopaque) void {
        cast(ptr.?).export_modal.open = true;
    }
    fn cmdOpenMaterialDoc(ptr: ?*anyopaque) void {
        _ = cast(ptr.?).dock_mgr.openTab("editor.doc.material", "Material Editor", null, .invalid) catch {};
    }
    fn cmdOpenTilemapDoc(ptr: ?*anyopaque) void {
        _ = cast(ptr.?).dock_mgr.openTab("editor.doc.tilemap", "Tilemap Painter", null, .invalid) catch {};
    }
    fn cmdOpenTimelineDoc(ptr: ?*anyopaque) void {
        _ = cast(ptr.?).dock_mgr.openTab("editor.doc.timeline", "Timeline & Curves", null, .invalid) catch {};
    }
    fn cmdOpenUiCanvasDoc(ptr: ?*anyopaque) void {
        _ = cast(ptr.?).dock_mgr.openTab("editor.doc.ui_canvas", "UI Canvas Editor", null, .invalid) catch {};
    }

    fn consoleWireframe(ptr: *anyopaque, arg: []const u8, sink: *core.log.LogRingSink) void {
        const self = cast(ptr);
        self.wireframe_enabled = std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true");
        sink.pushFmt(.info, "render", "r.wireframe = {s}", .{if (self.wireframe_enabled) "1" else "0"});
    }
    fn consoleStatsReset(ptr: *anyopaque, _: []const u8, sink: *core.log.LogRingSink) void {
        cast(ptr).frame_history = .{};
        sink.push(.info, "profiler", "Frame history cleared");
    }
    fn consolePiePlay(ptr: *anyopaque, _: []const u8, sink: *core.log.LogRingSink) void {
        cast(ptr).pending_pie_action = .play;
        sink.push(.info, "pie", "Queued Play-In-Editor start");
    }
    fn consolePieStop(ptr: *anyopaque, _: []const u8, sink: *core.log.LogRingSink) void {
        cast(ptr).stopPie();
        sink.push(.info, "pie", "Stopped PIE session");
    }
};

test {
    _ = selection;
    _ = commands;
    _ = dock;
    _ = gizmos;
    _ = picking;
    _ = pie;
    _ = game_host;
    _ = exporter;
    _ = panels.outliner;
    _ = panels.viewport;
    _ = panels.inspector;
    _ = panels.asset_browser;
    _ = panels.console;
    _ = panels.profiler;
}

test "Inspector reflection multi-object edit and prefab override revert/apply round-trip" {
    const gpa = std.testing.allocator;
    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var pm = scene.PrefabManager.init(gpa);
    defer pm.deinit();

    const pf_id = scene.Uuid.fromSeed(900);
    const node_id = scene.Uuid.fromSeed(901);
    var pf = scene.PrefabAsset.init(pf_id, "Lamp", "prefabs/lamp.gprefab");
    var node: scene.PrefabNode = .{ .source_uuid = node_id };
    const base_light: scene.LightComponent = .{ .intensity = 5.0, .range = 10.0 };
    try node.setComponent(gpa, reflect.typeHash(scene.LightComponent), std.mem.asBytes(&base_light));
    try pf.nodes.append(gpa, node);
    try pm.registerPrefab(pf);

    var w = ecs.World.init(gpa);
    defer w.deinit();
    const a = try pm.instantiate(&w, &creg, pf_id, .invalid);
    const b = try pm.instantiate(&w, &creg, pf_id, .invalid);

    // Differing values detected as mixed
    w.get(scene.LightComponent, b).?.intensity = 12.0;
    const l_hash = reflect.typeHash(scene.LightComponent);
    const l_desc = rreg.find(l_hash).?;
    const int_field = reflect.TypeRegistry.findField(l_desc, "intensity").?;
    try std.testing.expect(!panels.inspector.InspectorState.areFieldValuesEqual(&w, &.{ a, b }, &creg, l_hash, int_field));

    var insp = panels.inspector.InspectorState.init(gpa);
    defer insp.deinit();
    var history = CommandHistory.init(gpa);
    defer history.deinit();

    // Multi-edit writes cleanly to both entities inside one undo transaction
    const new_intensity: f32 = 22.0;
    const count = try insp.applyFieldEdit(&w, &.{ a, b }, &creg, &pm, &history, l_hash, "intensity", std.mem.asBytes(&new_intensity), 55, 1000);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 1), history.undoCount());
    try std.testing.expectApproxEqAbs(@as(f32, 22.0), w.get(scene.LightComponent, a).?.intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 22.0), w.get(scene.LightComponent, b).?.intensity, 1e-5);
    try std.testing.expect(panels.inspector.InspectorState.areFieldValuesEqual(&w, &.{ a, b }, &creg, l_hash, int_field));

    // Apply override from `a` to source prefab & verify prefab updates
    const pl_a = w.get(scene.PrefabLink, a).?;
    try std.testing.expect(pm.hasOverride(pl_a.instance_id, node_id, l_hash, "intensity"));
    try std.testing.expect(try panels.inspector.InspectorState.applyOverrideToPrefab(&w, a, &creg, &pm, l_hash, "intensity"));
    try std.testing.expect(!pm.hasOverride(pl_a.instance_id, node_id, l_hash, "intensity"));

    // Undo restores a=5, b=12
    var target: commands.CommandTarget = .{ .world = &w, .comp_reg = &creg, .prefab_mgr = &pm };
    _ = try history.undo(&target);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(scene.LightComponent, a).?.intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), w.get(scene.LightComponent, b).?.intensity, 1e-5);
}

test "Document editors: prefab stage, material .gmat, tilemap flood fill, timeline eval, and UI canvas anchors" {
    const gpa = std.testing.allocator;

    // 1. Material .gmat round-trip
    var mat: docs.material_editor.MaterialAsset = .{
        .name = scene.NameStr.fromSlice("Chrome"),
        .material = .{ .metallic_factor = 1.0, .roughness_factor = 0.08, .alpha_mode = .mask, .double_sided = true },
    };
    const mat_txt = try mat.serializeText(gpa);
    defer gpa.free(mat_txt);
    const mat_parsed = try docs.material_editor.MaterialAsset.deserializeText(mat_txt);
    try std.testing.expectEqualStrings("Chrome", mat_parsed.name.slice());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mat_parsed.material.metallic_factor, 1e-4);
    try std.testing.expectEqual(render3d.AlphaMode.mask, mat_parsed.material.alpha_mode);
    try std.testing.expect(mat_parsed.material.double_sided);

    // 1b. Material validation rejects bad version and non-finite floats
    try std.testing.expectError(error.InvalidMaterialFile, docs.material_editor.MaterialAsset.deserializeText("GMAT 99\n"));
    try std.testing.expectError(error.InvalidMaterialFile, docs.material_editor.MaterialAsset.deserializeText("GMAT 1\nmetallic=nan\n"));
    var mat_ed: docs.material_editor.MaterialEditorState = .{};
    mat_ed.loadAsset(mat_parsed, "assets/materials/chrome.gmat");
    try std.testing.expectEqual(@as(usize, 1), mat_ed.alpha_idx);

    // 2. Tilemap editor brush, flood fill (preserving flags) & shadow occluder painting
    var tm_ed = try docs.tilemap_editor.TilemapEditorState.init(gpa, 8, 8, 16.0);
    defer tm_ed.deinit();
    tm_ed.active_tool = .shadow_occluder_paint;
    try tm_ed.applyToolAt(2, 2);
    try std.testing.expect(tm_ed.map.getTile(2, 2).?.flags.blocks_light);
    tm_ed.active_tool = .flood_fill;
    tm_ed.selected_region = 3;
    try tm_ed.applyToolAt(0, 0);
    try std.testing.expectEqual(@as(u16, 3), tm_ed.map.getTile(7, 7).?.region_id);
    tm_ed.active_tool = .rect;
    tm_ed.selected_region = 5;
    tm_ed.applyRectBetween(1, 1, 3, 2);
    try std.testing.expectEqual(@as(u16, 5), tm_ed.map.getTile(3, 2).?.region_id);

    // 3. Timeline editor curve playback (NaN/negative dt ignored) & bidirectional curve sync
    var tl_ed = try docs.timeline_editor.TimelineEditorState.init(gpa);
    defer tl_ed.deinit();
    tl_ed.playing = true;
    tl_ed.tick(std.math.nan(f32));
    tl_ed.tick(-1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl_ed.playhead_s, 1e-6);
    tl_ed.tick(1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tl_ed.timeline.tracks.items[0].curves[1].evaluate(tl_ed.playhead_s), 1e-3);
    tl_ed.curve_ui.c1.y = 0.0;
    tl_ed.applyCurveUiToTrack();
    try std.testing.expect(tl_ed.dirty);

    // 4. UI Canvas editor nodes & anchors (initial anchor_idx matches nodes[0].anchor)
    var ui_ed = try docs.ui_canvas_editor.UiCanvasEditorState.init(gpa);
    defer ui_ed.deinit();
    try std.testing.expectEqual(@as(usize, @intFromEnum(ui_ed.nodes.items[0].anchor)), ui_ed.anchor_idx);
    try ui_ed.addNode("Minimap", .image, .top_right);
    try std.testing.expectEqual(@as(usize, 4), ui_ed.nodes.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), docs.ui_canvas_editor.AnchorPreset.top_right.normalizedAnchor().x, 1e-5);
}

test "EditorContext end-to-end headless startup, frame loop, PIE cycle, and shutdown leak-free" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    {
        const gpa = tracker.allocator();
        const io = std.testing.io;

        var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        var ui_ctx = try ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 512, .font_atlas_height = 512 });
        defer ui_ctx.deinit(&dev);

        var ed = try EditorContext.init(gpa, &dev, .{
            .project_name = "TestProj",
            .scene_name = "TestScene.gscene",
        });
        defer ed.deinit(&dev);

        const e = try panels.outliner.spawnQuickEntity(&ed.world, "Hero", .mesh3d);
        try ed.selection_mgr.selectSingle(e);
        try ed.viewport_state.ensureTargets(&dev, 320, 200);

        var frame_arena = core.FrameArena.init(gpa);
        defer frame_arena.deinit();
        var inp: platform.InputState = .{};

        // Run frames across Editing + PIE + Playing + Stop
        for (0..6) |i| {
            inp.beginFrame();
            frame_arena.reset();
            if (i == 2) try ed.enterPlay(io);
            if (i == 4) ed.stopPie();

            try ed.updateSimulation(1.0 / 60.0, null);
            try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
            try ed.drawFrame(&ui_ctx, &dev, io);
            try ui_ctx.endFrame(&win);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "EditorContext isolates PIE CommandHistory, PrefabManager, and UUID-remapped SelectionManager" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var ed = try EditorContext.init(gpa, &dev, .{ .project_name = "PieIso", .scene_name = "Iso.gscene" });
    defer ed.deinit(&dev);

    // Author-time prefab instance
    const pf_id = scene.Uuid.fromSeed(500);
    const node_id = scene.Uuid.fromSeed(501);
    var pf = scene.PrefabAsset.init(pf_id, "IsoLamp", "prefabs/iso_lamp.gprefab");
    var pnode: scene.PrefabNode = .{ .source_uuid = node_id };
    const base_light: scene.LightComponent = .{ .intensity = 3.0, .range = 8.0 };
    try pnode.setComponent(gpa, reflect.typeHash(scene.LightComponent), std.mem.asBytes(&base_light));
    try pf.nodes.append(gpa, pnode);
    try ed.prefab_mgr.registerPrefab(pf);

    const author_ent = try ed.prefab_mgr.instantiate(&ed.world, &ed.comp_reg, pf_id, .invalid);
    const author_uuid = ed.world.get(scene.UuidComponent, author_ent).?.value;
    try ed.selection_mgr.selectSingle(author_ent);

    const l_hash = reflect.typeHash(scene.LightComponent);
    const author_val: f32 = 7.0;
    _ = try ed.inspector_state.applyFieldEdit(&ed.world, &.{author_ent}, &ed.comp_reg, &ed.prefab_mgr, &ed.history, l_hash, "intensity", std.mem.asBytes(&author_val), 10, 100);
    try std.testing.expectEqual(@as(usize, 1), ed.history.undoCount());

    // Enter PIE: selection must remap to PIE entity with same UUID, history & prefabs isolated.
    try ed.enterPlay(io);
    try std.testing.expect(ed.activeHistory() == &ed.pie_history);
    try std.testing.expect(ed.activePrefabManager() == &ed.pie_session.pie_prefabs.?);
    const pie_ent = ed.selection_mgr.primary_entity;
    try std.testing.expect(pie_ent.isValid());
    try std.testing.expect(ed.activeWorld().isAlive(pie_ent));
    try std.testing.expect(ed.activeWorld().get(scene.UuidComponent, pie_ent).?.value.eql(author_uuid));

    // Edit during PIE via active accessors: author history and author prefab overrides stay untouched.
    const author_pl = ed.world.get(scene.PrefabLink, author_ent).?;
    const pie_val: f32 = 99.0;
    _ = try ed.inspector_state.applyFieldEdit(ed.activeWorld(), &.{pie_ent}, &ed.comp_reg, ed.activePrefabManager(), ed.activeHistory(), l_hash, "intensity", std.mem.asBytes(&pie_val), 20, 200);
    try std.testing.expectEqual(@as(usize, 1), ed.history.undoCount());
    try std.testing.expectEqual(@as(usize, 1), ed.pie_history.undoCount());
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), ed.world.get(scene.LightComponent, author_ent).?.intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 99.0), ed.activeWorld().get(scene.LightComponent, pie_ent).?.intensity, 1e-5);
    try std.testing.expect(ed.prefab_mgr.hasOverride(author_pl.instance_id, node_id, l_hash, "intensity"));

    // Undo during PIE affects ONLY pie_history / pie_world.
    _ = ed.cmd_reg.invoke("edit.undo", ed);
    try std.testing.expectEqual(@as(usize, 1), ed.history.undoCount());
    try std.testing.expectEqual(@as(usize, 0), ed.pie_history.undoCount());
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), ed.activeWorld().get(scene.LightComponent, pie_ent).?.intensity, 1e-5);

    // Stop PIE: author selection restored, pie_history cleared, author edit still undoable.
    ed.stopPie();
    try std.testing.expect(ed.activeHistory() == &ed.history);
    try std.testing.expect(ed.activePrefabManager() == &ed.prefab_mgr);
    try std.testing.expect(ed.selection_mgr.primary_entity.eql(author_ent));
    try std.testing.expectEqual(@as(usize, 0), ed.pie_history.undoCount());
    try std.testing.expectEqual(@as(usize, 1), ed.history.undoCount());
    _ = ed.cmd_reg.invoke("edit.undo", ed);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), ed.world.get(scene.LightComponent, author_ent).?.intensity, 1e-5);
}

test "EditorContext.init and document/thumbnail inits are leak-free under OOM" {
    const base_gpa = std.testing.allocator;

    // 1. TimelineEditorState.init OOM sweep
    for (0..32) |fi| {
        var failing = std.testing.FailingAllocator.init(base_gpa, .{ .fail_index = fi });
        var tl = docs.timeline_editor.TimelineEditorState.init(failing.allocator()) catch continue;
        tl.deinit();
        break;
    }

    // 2. UiCanvasEditorState.init OOM sweep
    for (0..32) |fi| {
        var failing = std.testing.FailingAllocator.init(base_gpa, .{ .fail_index = fi });
        var uc = docs.ui_canvas_editor.UiCanvasEditorState.init(failing.allocator()) catch continue;
        uc.deinit();
        break;
    }

    // 3. ThumbnailBaker.ensureThumbnail OOM sweep
    {
        var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win.deinit();
        var dev = try rhi.Device.init(base_gpa, &win, .{});
        defer dev.deinit();
        for (0..16) |fi| {
            var failing = std.testing.FailingAllocator.init(base_gpa, .{ .fail_index = fi });
            var tb = panels.asset_browser.ThumbnailBaker.init(failing.allocator());
            defer tb.deinit(&dev);
            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            _ = tb.ensureThumbnail(&dev, &cp, assets.AssetUuid.fromSeed(@intCast(fi + 1)), .{ 200, 100, 50, 255 }) catch {
                cp.end();
                dev.cancel(&cmd);
                continue;
            };
            cp.end();
            try dev.submit(&cmd);
            break;
        }
    }

    // 4. EditorContext.init OOM sweep
    {
        var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
        defer win.deinit();
        var dev = try rhi.Device.init(base_gpa, &win, .{});
        defer dev.deinit();
        var tracker = core.TrackingAllocator.init(base_gpa);
        var succeeded = false;
        var fi: usize = 0;
        while (fi < 256) : (fi += 1) {
            var failing = std.testing.FailingAllocator.init(tracker.allocator(), .{ .fail_index = fi });
            const ed = EditorContext.init(failing.allocator(), &dev, .{}) catch {
                try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
                continue;
            };
            ed.deinit(&dev);
            try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
            succeeded = true;
            break;
        }
        try std.testing.expect(succeeded);
    }
}

test "PrefabEditorState preserves stage on failed open and syncs added/removed entities & components" {
    const gpa = std.testing.allocator;
    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var pm = scene.PrefabManager.init(gpa);
    defer pm.deinit();
    var main_w = ecs.World.init(gpa);
    defer main_w.deinit();

    const pf_id = scene.Uuid.fromU64Pair(1, 100);
    const root_node_id = scene.Uuid.fromU64Pair(1, 101);
    var pf = scene.PrefabAsset.init(pf_id, "Crate", "assets/prefabs/crate.gprefab");
    var root_node: scene.PrefabNode = .{ .source_uuid = root_node_id };
    const tx0: math.Transform3D = .identity;
    const vis0: scene.Visibility = .{ .visible = true };
    try root_node.setComponent(gpa, reflect.typeHash(math.Transform3D), std.mem.asBytes(&tx0));
    try root_node.setComponent(gpa, reflect.typeHash(scene.Visibility), std.mem.asBytes(&vis0));
    try pf.nodes.append(gpa, root_node);
    try pm.registerPrefab(pf);

    const inst = try pm.instantiate(&main_w, &creg, pf_id, .invalid);
    var ped = docs.prefab_editor.PrefabEditorState.init(gpa);
    defer ped.deinit();

    try ped.openPrefab(&pm, &creg, pf_id);
    try std.testing.expectEqual(@as(usize, 1), ped.stage_world.entityCount());

    // Failed open (missing prefab) preserves current stage intact.
    try std.testing.expectError(error.PrefabNotFound, ped.openPrefab(&pm, &creg, scene.Uuid.fromU64Pair(99, 99)));
    try std.testing.expectEqual(@as(usize, 1), ped.stage_world.entityCount());

    // Remove Visibility component, add child entity, save & propagate.
    _ = ped.stage_world.remove(scene.Visibility, ped.root_entity);
    const child_e = try ped.stage_world.spawn();
    try ped.stage_world.set(child_e, math.Transform3D{ .position = math.Vec3.init(0, 2, 0) });
    try scene.setParent(&ped.stage_world, child_e, ped.root_entity);
    _ = try ped.saveAndPropagate(&pm, &main_w, &creg);
    const updated_pf = pm.findPrefab(pf_id).?;
    try std.testing.expectEqual(@as(usize, 2), updated_pf.nodes.items.len);
    try std.testing.expect(updated_pf.findNode(root_node_id).?.findComponent(reflect.typeHash(scene.Visibility)) == null);
    try std.testing.expect(main_w.isAlive(inst));

    // Delete added child entity from stage & save -> node removed from prefab asset.
    try scene.detachParent(&ped.stage_world, child_e);
    _ = ped.stage_world.despawn(child_e);
    _ = try ped.saveAndPropagate(&pm, &main_w, &creg);
    try std.testing.expectEqual(@as(usize, 1), pm.findPrefab(pf_id).?.nodes.items.len);
    ped.closeStage(&pm);
}

test "DocSnapshotCommand execute, undo, redo, coalescing and pie.play command registration" {
    const gpa = std.testing.allocator;
    const DummyDoc = struct {
        val: u32 = 1,
        fn apply(raw: *anyopaque, bytes: []const u8) anyerror!void {
            const d: *@This() = @ptrCast(@alignCast(raw));
            @memcpy(std.mem.asBytes(&d.val), bytes);
        }
    };
    var doc: DummyDoc = .{};
    var w = ecs.World.init(gpa);
    defer w.deinit();
    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = scene.ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    var target: commands.CommandTarget = .{ .world = &w, .comp_reg = &creg };
    var history = CommandHistory.init(gpa);
    defer history.deinit();

    const v1: u32 = 1;
    const v2: u32 = 5;
    const v3: u32 = 9;
    doc.val = v2;
    try history.pushCommitted(try commands.DocSnapshotCommand.create(gpa, &doc, DummyDoc.apply, std.mem.asBytes(&v1), std.mem.asBytes(&v2), "Edit1", 42, 100));
    doc.val = v3;
    try history.pushCommitted(try commands.DocSnapshotCommand.create(gpa, &doc, DummyDoc.apply, std.mem.asBytes(&v2), std.mem.asBytes(&v3), "Edit2", 42, 200));
    try std.testing.expectEqual(@as(usize, 1), history.undoCount());
    try std.testing.expect(try history.undo(&target));
    try std.testing.expectEqual(@as(u32, 1), doc.val);
    try std.testing.expect(try history.redo(&target));
    try std.testing.expectEqual(@as(u32, 9), doc.val);

    // Console registers pie.play and executes case-insensitive search cleanly.
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ed = try EditorContext.init(gpa, &dev, .{});
    defer ed.deinit(&dev);
    try std.testing.expect(ed.console_state.executeCommand("pie.play", &ed.log_sink, ed));
    try std.testing.expectEqual(@as(u8, @backingInt(ed.pending_pie_action)), 1);
}
