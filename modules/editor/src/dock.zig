//! Unreal `FTabManager`-inspired flat pool-indexed `DockManager`,
//! interactive 5-way docking compass, collapsible `Ctrl+Space` Content Drawer,
//! native multi-OS-window tear-off hosts, workspace presets, and `.zon` persistence.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const ui = @import("gamique_ui");

const DockNodeTag = struct {};
const TabTag = struct {};
const WindowHostTag = struct {};

pub const DockNodeId = core.Handle(DockNodeTag);
pub const TabId = core.Handle(TabTag);
pub const WindowHostId = core.Handle(WindowHostTag);

pub const TabRole = enum(u8) {
    panel = 0,
    document = 1,
};

pub const DockDropZone = enum(u8) {
    center = 0,
    north = 1,
    south = 2,
    east = 3,
    west = 4,
    root_north = 5,
    root_south = 6,
    root_east = 7,
    root_west = 8,
};

pub const WorkspacePreset = enum(u8) {
    default_unified = 0,
    studio_2d = 1,
    wide_viewport = 2,
    profiling_rendering = 3,

    pub fn displayName(self: WorkspacePreset) []const u8 {
        return switch (self) {
            .default_unified => "Default",
            .studio_2d => "2D Studio",
            .wide_viewport => "Wide Viewport",
            .profiling_rendering => "Profiling",
        };
    }
};

pub const DockNode = union(enum) {
    split: struct {
        orientation: ui.Direction,
        ratio: f32,
        first: DockNodeId,
        second: DockNodeId,
    },
    tab_stack: struct {
        role: TabRole,
        tabs: std.ArrayList(TabId) = .empty,
        active_index: usize = 0,
        closable_tabs: bool = true,
    },

    pub fn deinit(self: *DockNode, gpa: Allocator) void {
        switch (self.*) {
            .split => {},
            .tab_stack => |*ts| ts.tabs.deinit(gpa),
        }
    }
};

pub const TabDrawFn = *const fn (user_ctx: *anyopaque, tab: *TabInstance, ui_ctx: *ui.UiContext) void;

pub const TabSpawner = struct {
    type_id: []const u8,
    display_name: []const u8,
    icon: ui.IconId = .none,
    role: TabRole = .panel,
    singleton: bool = true,
    draw_fn: ?TabDrawFn = null,
};

pub const TabInstance = struct {
    pub const max_type_id_len: usize = 64;

    type_id_buf: [max_type_id_len]u8 = @splat(0),
    type_id_len: u8 = 0,
    title_buf: [64]u8 = @splat(0),
    title_len: u8 = 0,
    doc_path_buf: [256]u8 = @splat(0),
    doc_path_len: u16 = 0,
    role: TabRole = .panel,
    dirty: bool = false,
    closable: bool = true,
    pinned_drawer: bool = false,
    user_data: u64 = 0,
    last_stack_rect: math.Rect = .{},

    pub fn typeId(self: *const TabInstance) []const u8 {
        return self.type_id_buf[0..self.type_id_len];
    }

    pub fn setTypeId(self: *TabInstance, tid: []const u8) void {
        const n = @min(tid.len, self.type_id_buf.len);
        self.type_id_buf = @splat(0);
        if (n > 0) @memcpy(self.type_id_buf[0..n], tid[0..n]);
        self.type_id_len = @intCast(n);
    }

    pub fn title(self: *const TabInstance) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setTitle(self: *TabInstance, t: []const u8) void {
        const n = @min(t.len, self.title_buf.len);
        self.title_buf = @splat(0);
        if (n > 0) @memcpy(self.title_buf[0..n], t[0..n]);
        self.title_len = @intCast(n);
    }

    pub fn docPath(self: *const TabInstance) []const u8 {
        return self.doc_path_buf[0..self.doc_path_len];
    }

    pub fn setDocPath(self: *TabInstance, p: []const u8) void {
        const n = @min(p.len, self.doc_path_buf.len);
        self.doc_path_buf = @splat(0);
        if (n > 0) @memcpy(self.doc_path_buf[0..n], p[0..n]);
        self.doc_path_len = @intCast(n);
    }
};

pub const EditorWindowHost = struct {
    root: DockNodeId = .invalid,
    is_main: bool = false,
    pos_x: i32 = 100,
    pos_y: i32 = 100,
    width: u32 = 640,
    height: u32 = 480,
    os_window: ?platform.Window = null,
    os_input: platform.InputState = .{},
    claimed_swapchain: bool = false,
};

pub const StackRectEntry = struct {
    node_id: DockNodeId,
    rect: math.Rect,
};

const PendingDockOp = struct {
    tab_id: TabId,
    target_stack: DockNodeId,
    zone: DockDropZone,
};

const max_zon_depth: usize = 64;

pub const DockManager = struct {
    gpa: Allocator,
    spawners: std.ArrayList(TabSpawner) = .empty,
    nodes: core.HandlePool(DockNodeTag, DockNode) = .{},
    tabs: core.HandlePool(TabTag, TabInstance) = .{},
    windows: core.HandlePool(WindowHostTag, EditorWindowHost) = .{},
    main_window: WindowHostId = .invalid,

    // Slide-up Content Drawer state (`Ctrl+Space`)
    drawer_tab: TabId = .invalid,
    drawer_open: bool = false,
    drawer_pinned: bool = false,
    drawer_opened_this_frame: bool = false,
    drawer_height: f32 = 260.0,

    // Active drag state for interactive docking compass
    dragging_tab: TabId = .invalid,
    hovered_stack: DockNodeId = .invalid,
    hovered_zone: DockDropZone = .center,
    active_preset: WorkspacePreset = .default_unified,

    // Deferred structural mutations queued during UI draw so callbacks never
    // invalidate live node/tab slices or skip `device.releaseWindow`.
    pending_close_tab: TabId = .invalid,
    pending_dock: ?PendingDockOp = null,

    // Scratch hit rects populated during UI draw
    frame_stack_rects: std.ArrayList(StackRectEntry) = .empty,

    pub fn init(gpa: Allocator) !DockManager {
        var self: DockManager = .{ .gpa = gpa };
        errdefer self.deinit(null);
        const root = try self.nodes.insert(gpa, .{ .tab_stack = .{ .role = .document } });
        self.main_window = try self.windows.insert(gpa, .{ .root = root, .is_main = true });
        return self;
    }

    pub fn deinit(self: *DockManager, device: ?*rhi.Device) void {
        const win_it = self.windows.slots.items;
        for (win_it) |*slot| {
            if (slot.occupied) {
                self.releaseHostWindow(&slot.value, device);
            }
        }
        for (self.nodes.slots.items) |*slot| {
            if (slot.occupied) {
                slot.value.deinit(self.gpa);
            }
        }
        self.frame_stack_rects.deinit(self.gpa);
        self.windows.deinit(self.gpa);
        self.tabs.deinit(self.gpa);
        self.nodes.deinit(self.gpa);
        self.spawners.deinit(self.gpa);
    }

    fn releaseHostWindow(_: *DockManager, host: *EditorWindowHost, device: ?*rhi.Device) void {
        if (host.os_window) |*w| {
            if (host.claimed_swapchain) {
                if (device) |dev| dev.releaseWindow(w);
                host.claimed_swapchain = false;
            }
            w.deinit();
            host.os_window = null;
        }
    }

    pub fn registerSpawner(self: *DockManager, spawner: TabSpawner) !void {
        for (self.spawners.items) |*s| {
            if (std.mem.eql(u8, s.type_id, spawner.type_id)) {
                s.* = spawner;
                return;
            }
        }
        try self.spawners.append(self.gpa, spawner);
    }

    pub fn findSpawner(self: *const DockManager, type_id: []const u8) ?*const TabSpawner {
        for (self.spawners.items) |*s| {
            if (std.mem.eql(u8, s.type_id, type_id)) return s;
        }
        return null;
    }

    pub fn findTabByType(self: *const DockManager, type_id: []const u8) TabId {
        for (self.tabs.slots.items, 0..) |slot, i| {
            if (slot.occupied and std.mem.eql(u8, slot.value.typeId(), type_id)) {
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        return .invalid;
    }

    pub fn findTabByDocPath(self: *const DockManager, doc_path: []const u8) TabId {
        for (self.tabs.slots.items, 0..) |slot, i| {
            if (slot.occupied and std.mem.eql(u8, slot.value.docPath(), doc_path)) {
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        return .invalid;
    }

    /// Returns the live `tab_stack` node containing `tab_id`, if docked in any window.
    pub fn findStackContainingTab(self: *const DockManager, tab_id: TabId) ?DockNodeId {
        if (!self.tabs.isValid(tab_id)) return null;
        for (self.windows.slots.items) |slot| {
            if (!slot.occupied) continue;
            if (self.findStackInSubtree(slot.value.root, tab_id)) |found| return found;
        }
        return null;
    }

    fn findStackInSubtree(self: *const DockManager, node_id: DockNodeId, tab_id: TabId) ?DockNodeId {
        const node = self.nodes.getConst(node_id) orelse return null;
        return switch (node.*) {
            .tab_stack => |ts| blk: {
                for (ts.tabs.items) |t| {
                    if (t.eql(tab_id)) break :blk node_id;
                }
                break :blk null;
            },
            .split => |sp| self.findStackInSubtree(sp.first, tab_id) orelse self.findStackInSubtree(sp.second, tab_id),
        };
    }

    pub fn openTab(
        self: *DockManager,
        type_id: []const u8,
        title_override: ?[]const u8,
        doc_path: ?[]const u8,
        target_stack: DockNodeId,
    ) !TabId {
        const sp = self.findSpawner(type_id);
        if (sp) |s| {
            if (s.singleton) {
                const existing = self.findTabByType(type_id);
                if (existing.isValid()) {
                    self.focusTab(existing);
                    return existing;
                }
            }
        }
        if (doc_path) |dp| {
            if (dp.len > 0) {
                const existing = self.findTabByDocPath(dp);
                if (existing.isValid()) {
                    self.focusTab(existing);
                    return existing;
                }
            }
        }

        var inst: TabInstance = .{
            .role = if (sp) |s| s.role else .panel,
            .closable = true,
        };
        inst.setTypeId(type_id);
        inst.setTitle(title_override orelse (if (sp) |s| s.display_name else type_id));
        if (doc_path) |dp| inst.setDocPath(dp);

        const tid = try self.tabs.insert(self.gpa, inst);
        errdefer _ = self.tabs.remove(self.gpa, tid);

        const main_host = self.windows.getConst(self.main_window);
        const dest = if (target_stack.isValid() and self.nodes.isValid(target_stack))
            target_stack
        else if (main_host) |mh|
            self.findFirstTabStack(mh.root) orelse DockNodeId.invalid
        else
            DockNodeId.invalid;

        if (dest.isValid()) {
            if (self.nodes.get(dest)) |node| {
                switch (node.*) {
                    .tab_stack => |*ts| {
                        try ts.tabs.append(self.gpa, tid);
                        ts.active_index = ts.tabs.items.len - 1;
                    },
                    .split => {},
                }
            }
        }
        return tid;
    }

    pub fn closeTab(self: *DockManager, tab_id: TabId, device: ?*rhi.Device) void {
        if (!self.tabs.isValid(tab_id)) return;
        if (self.drawer_tab.eql(tab_id)) {
            self.drawer_tab = .invalid;
            self.drawer_open = false;
        }
        if (self.dragging_tab.eql(tab_id)) {
            self.dragging_tab = .invalid;
            self.hovered_stack = .invalid;
        }
        self.removeTabFromAllHosts(tab_id, device);
        _ = self.tabs.remove(self.gpa, tab_id);
    }

    pub fn focusTab(self: *DockManager, tab_id: TabId) void {
        for (self.nodes.slots.items) |*slot| {
            if (!slot.occupied) continue;
            switch (slot.value) {
                .tab_stack => |*ts| {
                    for (ts.tabs.items, 0..) |t, i| {
                        if (t.eql(tab_id)) {
                            ts.active_index = i;
                            return;
                        }
                    }
                },
                .split => {},
            }
        }
    }

    pub fn findFirstTabStack(self: *const DockManager, root: DockNodeId) ?DockNodeId {
        const node = self.nodes.getConst(root) orelse return null;
        return switch (node.*) {
            .tab_stack => root,
            .split => |sp| self.findFirstTabStack(sp.first) orelse self.findFirstTabStack(sp.second),
        };
    }

    pub fn splitNode(
        self: *DockManager,
        target_node: DockNodeId,
        orientation: ui.Direction,
        ratio: f32,
        new_role: TabRole,
        place_new_first: bool,
    ) !DockNodeId {
        const existing = self.nodes.getConst(target_node) orelse return error.InvalidDockNode;
        var cloned_list: std.ArrayList(TabId) = .empty;
        var owns_cloned_list = false;
        errdefer if (owns_cloned_list) cloned_list.deinit(self.gpa);

        const cloned_existing: DockNode = switch (existing.*) {
            .split => |sp| .{ .split = sp },
            .tab_stack => |ts| blk: {
                try cloned_list.appendSlice(self.gpa, ts.tabs.items);
                owns_cloned_list = true;
                break :blk .{ .tab_stack = .{
                    .role = ts.role,
                    .tabs = cloned_list,
                    .active_index = ts.active_index,
                    .closable_tabs = ts.closable_tabs,
                } };
            },
        };
        const moved_id = try self.nodes.insert(self.gpa, cloned_existing);
        owns_cloned_list = false;
        errdefer {
            if (self.nodes.get(moved_id)) |m| m.deinit(self.gpa);
            _ = self.nodes.remove(self.gpa, moved_id);
        }

        const new_stack_id = try self.nodes.insert(self.gpa, .{ .tab_stack = .{ .role = new_role } });

        // Replace target_node in place with split so parent pointers stay valid!
        const dst = self.nodes.get(target_node).?;
        dst.deinit(self.gpa);
        dst.* = .{ .split = .{
            .orientation = orientation,
            .ratio = std.math.clamp(ratio, 0.05, 0.95),
            .first = if (place_new_first) new_stack_id else moved_id,
            .second = if (place_new_first) moved_id else new_stack_id,
        } };
        return new_stack_id;
    }

    /// Docks `tab_id` into `target_stack` using the specified drop zone.
    /// Inserts into the destination stack before removing from prior stacks so
    /// newly split stacks and self-`.center` drops are never prematurely pruned.
    pub fn dockTab(
        self: *DockManager,
        tab_id: TabId,
        target_stack: DockNodeId,
        zone: DockDropZone,
        device: ?*rhi.Device,
    ) !void {
        if (!self.tabs.isValid(tab_id)) return error.InvalidTab;
        if (!self.nodes.isValid(target_stack)) return error.InvalidDockNode;

        const role = self.tabs.getConst(tab_id).?.role;
        if (zone == .center) {
            const node = self.nodes.get(target_stack) orelse return error.InvalidDockNode;
            switch (node.*) {
                .tab_stack => |*ts| {
                    for (ts.tabs.items, 0..) |existing, i| {
                        if (existing.eql(tab_id)) {
                            ts.active_index = i;
                            self.removeTabFromAllHostsExcept(tab_id, target_stack, device);
                            return;
                        }
                    }
                    try ts.tabs.append(self.gpa, tab_id);
                    ts.active_index = ts.tabs.items.len - 1;
                },
                .split => return error.InvalidDockNode,
            }
            self.removeTabFromAllHostsExcept(tab_id, target_stack, device);
            return;
        }

        const split_target: DockNodeId = switch (zone) {
            .root_west, .root_east, .root_north, .root_south => blk: {
                const main_host = self.windows.getConst(self.main_window) orelse return error.InvalidDockNode;
                if (!self.nodes.isValid(main_host.root)) return error.InvalidDockNode;
                break :blk main_host.root;
            },
            else => target_stack,
        };

        const dest_stack: DockNodeId = switch (zone) {
            .center => unreachable,
            .west => try self.splitNode(split_target, .row, 0.35, role, true),
            .east => try self.splitNode(split_target, .row, 0.65, role, false),
            .north => try self.splitNode(split_target, .column, 0.35, role, true),
            .south => try self.splitNode(split_target, .column, 0.65, role, false),
            .root_west => try self.splitNode(split_target, .row, 0.2, role, true),
            .root_east => try self.splitNode(split_target, .row, 0.8, role, false),
            .root_north => try self.splitNode(split_target, .column, 0.25, role, true),
            .root_south => try self.splitNode(split_target, .column, 0.75, role, false),
        };
        errdefer self.pruneEmptyNodes(device);

        if (self.nodes.get(dest_stack)) |node| {
            switch (node.*) {
                .tab_stack => |*ts| {
                    try ts.tabs.append(self.gpa, tab_id);
                    ts.active_index = ts.tabs.items.len - 1;
                },
                .split => return error.InvalidDockNode,
            }
        } else {
            return error.InvalidDockNode;
        }
        self.removeTabFromAllHostsExcept(tab_id, dest_stack, device);
    }

    /// Tears a tab off into a floating `EditorWindowHost`. Uses commit-last ordering
    /// so OOM or window-creation failure leaves the tab intact in its original stack.
    pub fn tearOffTab(
        self: *DockManager,
        tab_id: TabId,
        screen_x: i32,
        screen_y: i32,
        width: u32,
        height: u32,
        device: ?*rhi.Device,
        create_os_window: bool,
    ) !WindowHostId {
        if (!self.tabs.isValid(tab_id)) return error.InvalidTab;
        const tab_title = self.tabs.getConst(tab_id).?.title();
        const role = self.tabs.getConst(tab_id).?.role;

        var stack_list: std.ArrayList(TabId) = .empty;
        var owns_stack_list = true;
        errdefer if (owns_stack_list) stack_list.deinit(self.gpa);
        try stack_list.append(self.gpa, tab_id);

        const root = try self.nodes.insert(self.gpa, .{
            .tab_stack = .{ .role = role, .tabs = stack_list, .active_index = 0 },
        });
        owns_stack_list = false;
        errdefer {
            if (self.nodes.get(root)) |n| n.deinit(self.gpa);
            _ = self.nodes.remove(self.gpa, root);
        }

        var host: EditorWindowHost = .{
            .root = root,
            .is_main = false,
            .pos_x = screen_x,
            .pos_y = screen_y,
            .width = @max(width, 200),
            .height = @max(height, 150),
        };
        errdefer self.releaseHostWindow(&host, device);

        if (create_os_window) {
            var title_z: [80]u8 = @splat(0);
            const n = @min(tab_title.len, title_z.len - 1);
            if (n > 0) @memcpy(title_z[0..n], tab_title[0..n]);
            var os_win = try platform.Window.init(.{
                .title = title_z[0..n :0],
                .width = host.width,
                .height = host.height,
                .resizable = true,
            });
            errdefer os_win.deinit();
            if (device) |dev| {
                try dev.claimWindow(&os_win);
                host.claimed_swapchain = true;
            }
            host.os_window = os_win;
        }

        const win_id = try self.windows.insert(self.gpa, host);
        // Commit succeeded: remove tab from prior hosts (keeping the new floating root).
        self.removeTabFromAllHostsExcept(tab_id, root, device);
        return win_id;
    }

    pub fn floatingWindowCount(self: *const DockManager) usize {
        var c: usize = 0;
        for (self.windows.slots.items) |slot| {
            if (slot.occupied and !slot.value.is_main) c += 1;
        }
        return c;
    }

    pub fn toggleDrawer(self: *DockManager, tab_id: TabId) void {
        if (tab_id.isValid()) self.drawer_tab = tab_id;
        self.drawer_open = !self.drawer_open;
        if (self.drawer_open) {
            self.drawer_opened_this_frame = true;
        }
    }

    pub fn openDrawerTab(self: *DockManager, type_id: []const u8, title_override: ?[]const u8) !TabId {
        const sp = self.findSpawner(type_id);
        if (sp) |s| {
            if (s.singleton) {
                const existing = self.findTabByType(type_id);
                if (existing.isValid()) {
                    self.drawer_tab = existing;
                    self.drawer_open = false;
                    return existing;
                }
            }
        }
        var inst: TabInstance = .{
            .role = if (sp) |s| s.role else .panel,
            .closable = true,
        };
        inst.setTypeId(type_id);
        inst.setTitle(title_override orelse (if (sp) |s| s.display_name else type_id));
        const tid = try self.tabs.insert(self.gpa, inst);
        self.drawer_tab = tid;
        self.drawer_open = false;
        return tid;
    }

    pub fn pinDrawer(self: *DockManager, pinned: bool) void {
        self.drawer_pinned = pinned;
        if (pinned) self.drawer_open = true;
    }

    fn removeTabFromAllHosts(self: *DockManager, tab_id: TabId, device: ?*rhi.Device) void {
        self.removeTabFromAllHostsExcept(tab_id, .invalid, device);
    }

    fn removeTabFromAllHostsExcept(self: *DockManager, tab_id: TabId, except_stack: DockNodeId, device: ?*rhi.Device) void {
        for (self.nodes.slots.items, 0..) |*slot, slot_idx| {
            if (!slot.occupied) continue;
            const node_id: DockNodeId = .{ .index = @intCast(slot_idx), .generation = slot.generation };
            if (except_stack.isValid() and node_id.eql(except_stack)) continue;
            switch (slot.value) {
                .tab_stack => |*ts| {
                    var i: usize = 0;
                    while (i < ts.tabs.items.len) {
                        if (ts.tabs.items[i].eql(tab_id)) {
                            _ = ts.tabs.orderedRemove(i);
                            if (ts.active_index >= ts.tabs.items.len and ts.tabs.items.len > 0) {
                                ts.active_index = ts.tabs.items.len - 1;
                            }
                        } else {
                            i += 1;
                        }
                    }
                },
                .split => {},
            }
        }
        self.pruneEmptyNodes(device);
    }

    fn pruneEmptyNodes(self: *DockManager, device: ?*rhi.Device) void {
        for (self.windows.slots.items, 0..) |*slot, i| {
            if (!slot.occupied) continue;
            const host_id: WindowHostId = .{ .index = @intCast(i), .generation = slot.generation };
            const collapsed = self.pruneSubtree(slot.value.root, slot.value.is_main);
            if (collapsed) |new_root| {
                slot.value.root = new_root;
            } else if (!slot.value.is_main) {
                self.releaseHostWindow(&slot.value, device);
                _ = self.windows.remove(self.gpa, host_id);
            } else {
                // Ensure main window always retains at least one empty document tab_stack
                if (!self.nodes.isValid(slot.value.root)) {
                    slot.value.root = self.nodes.insert(self.gpa, .{ .tab_stack = .{ .role = .document } }) catch .invalid;
                }
            }
        }
    }

    fn pruneSubtree(self: *DockManager, node_id: DockNodeId, keep_empty_root: bool) ?DockNodeId {
        const node = self.nodes.get(node_id) orelse return null;
        switch (node.*) {
            .tab_stack => |*ts| {
                if (ts.tabs.items.len == 0 and !keep_empty_root) {
                    ts.tabs.deinit(self.gpa);
                    _ = self.nodes.remove(self.gpa, node_id);
                    return null;
                }
                return node_id;
            },
            .split => |sp| {
                const a = self.pruneSubtree(sp.first, false);
                const b = self.pruneSubtree(sp.second, false);
                if (a != null and b != null) {
                    if (self.nodes.get(node_id)) |n| {
                        n.split.first = a.?;
                        n.split.second = b.?;
                    }
                    return node_id;
                }
                const survivor = a orelse b;
                _ = self.nodes.remove(self.gpa, node_id);
                return survivor;
            },
        }
    }

    fn destroySubtree(self: *DockManager, node_id: DockNodeId) void {
        const node = self.nodes.get(node_id) orelse return;
        switch (node.*) {
            .split => |sp| {
                const first = sp.first;
                const second = sp.second;
                _ = self.nodes.remove(self.gpa, node_id);
                self.destroySubtree(first);
                self.destroySubtree(second);
            },
            .tab_stack => |*ts| {
                for (ts.tabs.items) |tid| {
                    _ = self.tabs.remove(self.gpa, tid);
                }
                ts.tabs.deinit(self.gpa);
                _ = self.nodes.remove(self.gpa, node_id);
            },
        }
    }

    pub fn clearLayout(self: *DockManager, device: ?*rhi.Device) !void {
        for (self.windows.slots.items) |*slot| {
            if (slot.occupied) self.releaseHostWindow(&slot.value, device);
        }
        for (self.nodes.slots.items) |*slot| {
            if (slot.occupied) slot.value.deinit(self.gpa);
        }
        self.windows.clearRetainingCapacity();
        self.nodes.clearRetainingCapacity();
        self.tabs.clearRetainingCapacity();
        self.drawer_tab = .invalid;
        self.drawer_open = false;
        self.drawer_opened_this_frame = false;
        self.dragging_tab = .invalid;
        self.hovered_stack = .invalid;
        self.pending_close_tab = .invalid;
        self.pending_dock = null;

        const root = try self.nodes.insert(self.gpa, .{ .tab_stack = .{ .role = .document } });
        self.main_window = try self.windows.insert(self.gpa, .{ .root = root, .is_main = true });
    }

    /// Rebuilds the main window dock forest into one of the four built-in presets.
    pub fn applyPreset(self: *DockManager, preset: WorkspacePreset, device: ?*rhi.Device) !void {
        try self.clearLayout(device);
        self.active_preset = preset;
        const root = self.windows.getConst(self.main_window).?.root;

        switch (preset) {
            .default_unified => {
                // Bottom dock (28%) | Top area (72%): Left Outliner (18%), Center Docs (60%), Right Inspector (22%)
                const bottom_id = try self.splitNode(root, .column, 0.72, .panel, false);
                const top_id = self.nodes.getConst(root).?.split.first;
                const left_id = try self.splitNode(top_id, .row, 0.18, .panel, true);
                const mid_right_id = self.nodes.getConst(top_id).?.split.second;
                const right_id = try self.splitNode(mid_right_id, .row, 0.73, .panel, false);
                const center_id = self.nodes.getConst(mid_right_id).?.split.first;

                _ = try self.openTab("editor.outliner", "Scene Outliner", null, left_id);
                _ = try self.openTab("editor.viewport.scene", "Scene (3D)", null, center_id);
                _ = try self.openTab("editor.viewport.game", "Game", null, center_id);
                self.focusTab(self.findTabByType("editor.viewport.scene"));
                _ = try self.openTab("editor.inspector", "Inspector", null, right_id);

                const ab_tab = try self.openTab("editor.asset_browser", "Asset Browser", null, bottom_id);
                _ = try self.openTab("editor.console", "Console", null, bottom_id);
                _ = try self.openTab("editor.profiler", "Profiler & RenderGraph", null, bottom_id);
                self.focusTab(ab_tab);
                self.drawer_tab = ab_tab;
            },
            .studio_2d => {
                const bottom_id = try self.splitNode(root, .column, 0.72, .panel, false);
                const top_id = self.nodes.getConst(root).?.split.first;
                const left_id = try self.splitNode(top_id, .row, 0.20, .panel, true);
                const mid_right_id = self.nodes.getConst(top_id).?.split.second;
                const right_id = try self.splitNode(mid_right_id, .row, 0.72, .panel, false);
                const center_id = self.nodes.getConst(mid_right_id).?.split.first;

                _ = try self.openTab("editor.outliner", "Scene Outliner", null, left_id);
                _ = try self.openTab("editor.doc.tilemap", "Tilemap Painter", null, left_id);
                _ = try self.openTab("editor.viewport.scene", "Scene (2D)", null, center_id);
                _ = try self.openTab("editor.viewport.game", "Game", null, center_id);
                self.focusTab(self.findTabByType("editor.viewport.scene"));
                _ = try self.openTab("editor.inspector", "Inspector", null, right_id);
                _ = try self.openTab("editor.doc.timeline", "Timeline", null, bottom_id);
                _ = try self.openTab("editor.asset_browser", "Asset Browser", null, bottom_id);
                self.focusTab(self.findTabByType("editor.doc.timeline"));
            },
            .wide_viewport => {
                const left_id = try self.splitNode(root, .row, 0.16, .panel, true);
                const mid_right_id = self.nodes.getConst(root).?.split.second;
                const right_id = try self.splitNode(mid_right_id, .row, 0.75, .panel, false);
                const center_id = self.nodes.getConst(mid_right_id).?.split.first;

                _ = try self.openTab("editor.outliner", "Scene Outliner", null, left_id);
                _ = try self.openTab("editor.viewport.scene", "Scene (3D)", null, center_id);
                _ = try self.openTab("editor.viewport.game", "Game", null, center_id);
                self.focusTab(self.findTabByType("editor.viewport.scene"));
                _ = try self.openTab("editor.inspector", "Inspector", null, right_id);
                // Put Asset Browser in collapsible drawer only (not docked into Outliner stack).
                const ab_tab = try self.openDrawerTab("editor.asset_browser", "Asset Browser");
                self.drawer_tab = ab_tab;
                self.drawer_open = false;
            },
            .profiling_rendering => {
                const left_id = try self.splitNode(root, .row, 0.48, .document, true);
                const right_id = self.nodes.getConst(root).?.split.second;
                _ = try self.openTab("editor.viewport.scene", "Scene (3D)", null, left_id);
                _ = try self.openTab("editor.viewport.game", "Game", null, left_id);
                self.focusTab(self.findTabByType("editor.viewport.scene"));
                _ = try self.openTab("editor.profiler", "Profiler & RenderGraph", null, right_id);
                _ = try self.openTab("editor.console", "Console", null, right_id);
                self.focusTab(self.findTabByType("editor.profiler"));
            },
        }
    }

    /// Computes drop zone inside a tab stack rect (5-way compass).
    pub fn hitTestCompass(stack_rect: math.Rect, mouse: math.Vec2) DockDropZone {
        if (stack_rect.w <= 1.0 or stack_rect.h <= 1.0) return .center;
        const nx = (mouse.x - stack_rect.x) / stack_rect.w;
        const ny = (mouse.y - stack_rect.y) / stack_rect.h;
        if (nx < 0.25) return .west;
        if (nx > 0.75) return .east;
        if (ny < 0.25) return .north;
        if (ny > 0.75) return .south;
        return .center;
    }

    /// Draws a window dock tree via `gamique_ui` and applies deferred structural
    /// mutations (tab close / compass dock) with `device` after traversal completes.
    pub fn drawWindow(
        self: *DockManager,
        host_id: WindowHostId,
        ui_ctx: *ui.UiContext,
        user_ctx: *anyopaque,
        device: ?*rhi.Device,
    ) !void {
        const host = self.windows.getConst(host_id) orelse return;
        const root = host.root;
        self.pending_close_tab = .invalid;
        self.pending_dock = null;
        self.frame_stack_rects.clearRetainingCapacity();

        if (root.isValid()) {
            try self.drawNode(root, ui_ctx, user_ctx);
        }
        if (self.dragging_tab.isValid()) {
            try self.drawDockCompass(ui_ctx);
        }

        // Apply deferred mutations after traversal so no node/tab slices are invalidated
        // mid-frame and claimed floating OS swapchains are released cleanly.
        if (self.pending_close_tab.isValid()) {
            const close_id = self.pending_close_tab;
            self.pending_close_tab = .invalid;
            self.closeTab(close_id, device);
        }
        if (self.pending_dock) |pd| {
            self.pending_dock = null;
            self.dockTab(pd.tab_id, pd.target_stack, pd.zone, device) catch {};
        }
    }

    fn drawNode(
        self: *DockManager,
        node_id: DockNodeId,
        ui_ctx: *ui.UiContext,
        user_ctx: *anyopaque,
    ) anyerror!void {
        const node_ptr = self.nodes.get(node_id) orelse return;
        switch (node_ptr.*) {
            .split => |sp| {
                const orient = sp.orientation;
                const first_id = sp.first;
                const second_id = sp.second;
                var ratio = std.math.clamp(sp.ratio, 0.1, 0.9);

                _ = try ui_ctx.openBox(.{
                    .id = ui_ctx.makeId(try ui_ctx.fmtText("dock_split_{d}", .{node_id.index})),
                    .layout = .{
                        .direction = orient,
                        .width = .{ .grow = .{} },
                        .height = .{ .grow = .{} },
                        .gap = 0.0,
                    },
                });
                defer ui_ctx.closeBox();

                // First child
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .column,
                        .width = if (orient == .row) .{ .percent = ratio } else .{ .grow = .{} },
                        .height = if (orient == .column) .{ .percent = ratio } else .{ .grow = .{} },
                    },
                });
                try self.drawNode(first_id, ui_ctx, user_ctx);
                ui_ctx.closeBox();

                // Splitter bar
                const split_lbl = try ui_ctx.fmtText("dock_bar_{d}", .{node_id.index});
                const extent = if (orient == .row) ui_ctx.logical_w else ui_ctx.logical_h;
                if (try ui.widgets.splitter(ui_ctx, split_lbl, orient == .row, &ratio, @max(extent, 200.0))) {
                    if (self.nodes.get(node_id)) |mut_n| {
                        mut_n.split.ratio = std.math.clamp(ratio, 0.1, 0.9);
                    }
                }

                // Second child
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .column,
                        .width = .{ .grow = .{} },
                        .height = .{ .grow = .{} },
                    },
                });
                try self.drawNode(second_id, ui_ctx, user_ctx);
                ui_ctx.closeBox();
            },
            .tab_stack => |*ts| {
                const t = &ui_ctx.theme;
                const stack_id = ui_ctx.makeId(try ui_ctx.fmtText("dock_stack_{d}", .{node_id.index}));
                const st_rect = if (ui_ctx.retained.getConst(stack_id)) |rs| rs.last_rect else math.Rect{};
                try self.frame_stack_rects.append(self.gpa, .{ .node_id = node_id, .rect = st_rect });

                _ = try ui_ctx.openBox(.{
                    .id = stack_id,
                    .layout = .{
                        .direction = .column,
                        .width = .{ .grow = .{} },
                        .height = .{ .grow = .{} },
                    },
                    .paint = .{
                        .bg_color = t.bg_panel,
                        .border_color = t.border_subtle,
                        .border_width = t.border_width,
                    },
                    .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
                });
                defer ui_ctx.closeBox();

                // Tab header bar (UE5 Slate style)
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .row,
                        .width = .{ .grow = .{} },
                        .height = .{ .fixed = 28.0 },
                        .padding = .{ .top = 3.0, .right = 4.0, .bottom = 0.0, .left = 4.0 },
                        .gap = 2.0,
                        .cross_align = .end,
                    },
                    .paint = .{
                        .bg_color = t.bg_header,
                        .border_color = t.border_subtle,
                        .border_width = 1.0,
                    },
                    .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
                });

                const tab_count = ts.tabs.items.len;
                if (ts.active_index >= tab_count and tab_count > 0) ts.active_index = tab_count - 1;
                var active_idx = ts.active_index;

                for (ts.tabs.items, 0..) |tid, i| {
                    const tab = self.tabs.get(tid) orelse continue;
                    const is_active = i == active_idx;
                    const lbl = try ui_ctx.fmtText("{s}{s}##tab_{d}", .{
                        tab.title(),
                        if (tab.dirty) "*" else "",
                        tid.index,
                    });
                    const tab_ui_id = ui_ctx.makeId(lbl);
                    const inter = ui_ctx.interactionFor(tab_ui_id);
                    if (inter.clicked) {
                        ts.active_index = i;
                        active_idx = i;
                    }
                    if (inter.dragging and !self.dragging_tab.isValid()) {
                        self.dragging_tab = tid;
                    }
                    const tab_box = try ui_ctx.openBox(.{
                        .id = tab_ui_id,
                        .layout = .{
                            .direction = .row,
                            .width = .{ .fit_content = .{ .max = 220.0 } },
                            .height = .{ .fixed = 24.0 },
                            .padding = ui.Edges.xy(10.0, 2.0),
                            .gap = 5.0,
                            .cross_align = .center,
                        },
                        .paint = .{
                            .bg_color = if (is_active) t.bg_panel else if (inter.hovered) t.bg_hover else math.Color.transparent,
                            .corner_radius = .{ t.corner_sm, t.corner_sm, 0.0, 0.0 },
                        },
                        .cursor_shape = .pointer,
                        .flags = .{ .clickable = true, .draggable = true, .clip_children = true, .draw_background = true },
                    });
                    if (is_active) {
                        try ui_ctx.addOverlayRect(.{
                            .box_idx = tab_box,
                            .z_layer = 1,
                            .rect_rel = math.Rect.init(0.0, 0.0, 1.0, 2.0),
                            .color = t.accent,
                            .normalized_x = true,
                        });
                    }
                    const tab_title = if (tab.dirty)
                        try ui_ctx.fmtText("{s} *", .{tab.title()})
                    else
                        tab.title();
                    try ui.widgets.label(ui_ctx, tab_title, .{
                        .variant = .small,
                        .color = if (is_active) t.text_primary else t.text_secondary,
                        .overflow = .ellipsis,
                        .width = .{ .fit_content = .{ .max = 175.0 } },
                    });
                    if (ts.closable_tabs and tab.closable and tab.role == .document) {
                        const x_lbl = try ui_ctx.fmtText("close##close_{d}", .{tid.index});
                        if ((try ui.widgets.iconButtonStyled(ui_ctx, x_lbl, .close, 16.0, true, if (is_active) t.text_secondary else null)).clicked) {
                            self.pending_close_tab = tid;
                        }
                    }
                    ui_ctx.closeBox();
                }
                ui_ctx.closeBox();

                // Snapshot active TabId before invoking user callback so re-entrant
                // `openTab`/`applyPreset` calls cannot invalidate `ts` or `tab`.
                const active_tid: TabId = if (ts.tabs.items.len > 0) ts.tabs.items[active_idx] else .invalid;

                // Active tab content body
                _ = try ui_ctx.openBox(.{
                    .layout = .{
                        .direction = .column,
                        .width = .{ .grow = .{} },
                        .height = .{ .grow = .{} },
                        .padding = ui.Edges.all(6.0),
                        .gap = 4.0,
                    },
                    .flags = .{ .clip_children = true },
                });
                if (active_tid.isValid()) {
                    if (self.tabs.get(active_tid)) |tab| {
                        tab.last_stack_rect = st_rect;
                        if (self.drawer_open and self.drawer_tab.eql(active_tid)) {
                            try ui.widgets.label(ui_ctx, "Shown in Content Drawer (Ctrl+Space)", .{ .variant = .secondary });
                        } else {
                            const draw_fn = if (self.findSpawner(tab.typeId())) |sp| sp.draw_fn else null;
                            if (draw_fn) |dfn| {
                                dfn(user_ctx, tab, ui_ctx);
                            }
                        }
                    }
                }
                ui_ctx.closeBox();
            },
        }
    }

    fn drawDockCompass(self: *DockManager, ui_ctx: *ui.UiContext) !void {
        const m = ui_ctx.router.mouse_pos;
        const t = &ui_ctx.theme;
        self.hovered_stack = .invalid;
        var hovered_rect: math.Rect = .{};
        for (self.frame_stack_rects.items) |entry| {
            if (ui.style.rectContainsStrict(entry.rect, m)) {
                self.hovered_stack = entry.node_id;
                self.hovered_zone = hitTestCompass(entry.rect, m);
                hovered_rect = entry.rect;
                break;
            }
        }
        // Highlight actual split/merge destination preview on hovered stack
        if (self.hovered_stack.isValid() and hovered_rect.w > 16.0 and hovered_rect.h > 16.0) {
            const preview: math.Rect = switch (self.hovered_zone) {
                .west => math.Rect.init(hovered_rect.x, hovered_rect.y, hovered_rect.w * 0.35, hovered_rect.h),
                .east => math.Rect.init(hovered_rect.x + hovered_rect.w * 0.65, hovered_rect.y, hovered_rect.w * 0.35, hovered_rect.h),
                .north => math.Rect.init(hovered_rect.x, hovered_rect.y, hovered_rect.w, hovered_rect.h * 0.35),
                .south => math.Rect.init(hovered_rect.x, hovered_rect.y + hovered_rect.h * 0.65, hovered_rect.w, hovered_rect.h * 0.35),
                else => hovered_rect,
            };
            _ = try ui_ctx.leafBox(.{
                .layout = .{
                    .position_mode = .overlay_root,
                    .offset = math.Vec2.init(preview.x, preview.y),
                    .width = .{ .fixed = preview.w },
                    .height = .{ .fixed = preview.h },
                    .z_layer = ui.ZLayer.tooltip - 1,
                },
                .paint = .{
                    .bg_color = math.Color.rgba(t.accent.r, t.accent.g, t.accent.b, 0.18),
                    .border_color = t.accent,
                    .border_width = 2.0,
                    .corner_radius = ui.style.radiiUniform(t.corner_sm),
                },
                .flags = .{ .draw_background = true, .draw_border = true, .pass_through = true },
            });

            // 5-tile UE5-style compass centered inside the hovered stack
            const ccx = hovered_rect.x + hovered_rect.w * 0.5;
            const ccy = hovered_rect.y + hovered_rect.h * 0.5;
            const tiles = [_]struct { zone: DockDropZone, dx: f32, dy: f32 }{
                .{ .zone = .center, .dx = 0.0, .dy = 0.0 },
                .{ .zone = .north, .dx = 0.0, .dy = -26.0 },
                .{ .zone = .south, .dx = 0.0, .dy = 26.0 },
                .{ .zone = .west, .dx = -26.0, .dy = 0.0 },
                .{ .zone = .east, .dx = 26.0, .dy = 0.0 },
            };
            for (tiles) |tile| {
                const active = self.hovered_zone == tile.zone;
                _ = try ui_ctx.leafBox(.{
                    .layout = .{
                        .position_mode = .overlay_root,
                        .offset = math.Vec2.init(ccx + tile.dx - 10.0, ccy + tile.dy - 10.0),
                        .width = .{ .fixed = 20.0 },
                        .height = .{ .fixed = 20.0 },
                        .z_layer = ui.ZLayer.tooltip,
                    },
                    .paint = .{
                        .bg_color = if (active) t.accent else t.bg_elevated,
                        .border_color = if (active) t.text_on_accent else t.border_strong,
                        .border_width = 1.0,
                        .corner_radius = ui.style.radiiUniform(4.0),
                        .opacity = 0.92,
                    },
                    .flags = .{ .draw_background = true, .draw_border = true, .pass_through = true },
                });
            }
        }
        if (ui_ctx.router.mouse_released_left) {
            if (self.hovered_stack.isValid() and self.dragging_tab.isValid()) {
                self.pending_dock = .{
                    .tab_id = self.dragging_tab,
                    .target_stack = self.hovered_stack,
                    .zone = self.hovered_zone,
                };
            }
            self.dragging_tab = .invalid;
            self.hovered_stack = .invalid;
        }
    }

    pub fn drawDrawerOverlay(self: *DockManager, ui_ctx: *ui.UiContext, user_ctx: *anyopaque) !void {
        if (!self.drawer_open or !self.drawer_tab.isValid()) return;
        const tab = self.tabs.get(self.drawer_tab) orelse return;
        const t = &ui_ctx.theme;
        const req_h = if (std.math.isFinite(self.drawer_height)) self.drawer_height else 260.0;
        const max_h = @max(60.0, ui_ctx.logical_h * 0.65);
        const min_h = @min(140.0, max_h);
        const h = std.math.clamp(req_h, min_h, max_h);
        const drawer_y = @max(0.0, ui_ctx.logical_h - 24.0 - h);
        const drawer_rect = math.Rect.init(0.0, drawer_y, ui_ctx.logical_w, h);

        const just_opened = self.drawer_opened_this_frame;
        self.drawer_opened_this_frame = false;
        if (!self.drawer_pinned and !just_opened and ui_ctx.router.mouse_pressed_left and !ui.style.rectContainsStrict(drawer_rect, ui_ctx.router.mouse_pos)) {
            self.drawer_open = false;
            return;
        }

        ui_ctx.pushId("content_drawer");
        defer ui_ctx.popId();

        _ = try ui_ctx.openBox(.{
            .id = ui_ctx.makeId("content_drawer_overlay"),
            .layout = .{
                .position_mode = .overlay_root,
                .offset = math.Vec2.init(0.0, drawer_y),
                .width = .{ .fixed = ui_ctx.logical_w },
                .height = .{ .fixed = h },
                .direction = .column,
                .padding = ui.Edges.all(6.0),
                .gap = 4.0,
                .z_layer = ui.ZLayer.floating,
            },
            .paint = .{
                .bg_color = t.bg_panel,
                .border_color = t.accent,
                .border_width = 1.0,
                .shadow_color = t.shadow_color,
                .shadow_blur = 14.0,
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        defer ui_ctx.closeBox();

        _ = try ui_ctx.beginRow(6.0);
        try ui.widgets.label(ui_ctx, tab.title(), .{ .variant = .heading });
        try ui_ctx.spacer();
        _ = try ui.widgets.toggleButton(ui_ctx, "Pin", &self.drawer_pinned);
        if ((try ui.widgets.iconButtonStyled(ui_ctx, "close_drawer##drawer", .close, 22.0, true, null)).clicked) self.drawer_open = false;
        ui_ctx.endRow();

        const draw_fn = if (self.findSpawner(tab.typeId())) |sp| sp.draw_fn else null;
        if (draw_fn) |dfn| dfn(user_ctx, tab, ui_ctx);
    }

    // -----------------------------------------------------------------------
    // Deterministic `.zon` layout serialization & bounded recursive-descent parser
    // -----------------------------------------------------------------------

    fn writeQuotedEscaped(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8) !void {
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

    pub fn serializeLayoutZon(self: *const DockManager, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const drawer_h = if (std.math.isFinite(self.drawer_height)) self.drawer_height else 260.0;
        const hdr = try std.fmt.allocPrint(
            gpa,
            ".{{\n    .preset = .{s},\n    .drawer_open = {s},\n    .drawer_pinned = {s},\n    .drawer_height = {d:.2},\n    .drawer_tab = ",
            .{
                @tagName(self.active_preset),
                if (self.drawer_open) "true" else "false",
                if (self.drawer_pinned) "true" else "false",
                drawer_h,
            },
        );
        defer gpa.free(hdr);
        try out.appendSlice(gpa, hdr);
        if (self.tabs.getConst(self.drawer_tab)) |dt| {
            try writeQuotedEscaped(&out, gpa, dt.typeId());
        } else {
            try out.appendSlice(gpa, "null");
        }
        try out.appendSlice(gpa, ",\n    .windows = .{\n");

        for (self.windows.slots.items) |slot| {
            if (!slot.occupied) continue;
            const wh = try std.fmt.allocPrint(gpa, "        .{{ .is_main = {s}, .x = {d}, .y = {d}, .w = {d}, .h = {d}, .root = ", .{
                if (slot.value.is_main) "true" else "false",
                slot.value.pos_x,
                slot.value.pos_y,
                slot.value.width,
                slot.value.height,
            });
            defer gpa.free(wh);
            try out.appendSlice(gpa, wh);
            try self.writeNodeZon(&out, gpa, slot.value.root);
            try out.appendSlice(gpa, " },\n");
        }
        try out.appendSlice(gpa, "    },\n}\n");
        return out.toOwnedSlice(gpa);
    }

    fn writeNodeZon(self: *const DockManager, out: *std.ArrayList(u8), gpa: Allocator, node_id: DockNodeId) anyerror!void {
        const node = self.nodes.getConst(node_id) orelse {
            try out.appendSlice(gpa, "null");
            return;
        };
        switch (node.*) {
            .split => |sp| {
                const s = try std.fmt.allocPrint(gpa, ".{{ .split = .{{ .dir = .{s}, .ratio = {d:.4}, .first = ", .{
                    @tagName(sp.orientation),
                    sp.ratio,
                });
                defer gpa.free(s);
                try out.appendSlice(gpa, s);
                try self.writeNodeZon(out, gpa, sp.first);
                try out.appendSlice(gpa, ", .second = ");
                try self.writeNodeZon(out, gpa, sp.second);
                try out.appendSlice(gpa, " } }");
            },
            .tab_stack => |ts| {
                const s = try std.fmt.allocPrint(gpa, ".{{ .stack = .{{ .role = .{s}, .active = {d}, .tabs = .{{", .{
                    @tagName(ts.role),
                    ts.active_index,
                });
                defer gpa.free(s);
                try out.appendSlice(gpa, s);
                for (ts.tabs.items, 0..) |tid, i| {
                    const tab = self.tabs.getConst(tid) orelse continue;
                    if (i > 0) try out.appendSlice(gpa, ", ");
                    try writeQuotedEscaped(out, gpa, tab.typeId());
                }
                try out.appendSlice(gpa, "} } }");
            },
        }
    }

    const ParsedWindow = struct {
        is_main: bool = false,
        pos_x: i32 = 100,
        pos_y: i32 = 100,
        width: u32 = 640,
        height: u32 = 480,
        root: DockNodeId = .invalid,
    };

    const LayoutZonParser = struct {
        src: []const u8,
        pos: usize = 0,

        fn skipWs(self: *LayoutZonParser) void {
            while (self.pos < self.src.len) {
                switch (self.src[self.pos]) {
                    ' ', '\t', '\r', '\n' => self.pos += 1,
                    else => break,
                }
            }
        }

        fn consume(self: *LayoutZonParser, lit: []const u8) bool {
            self.skipWs();
            if (std.mem.startsWith(u8, self.src[self.pos..], lit)) {
                self.pos += lit.len;
                return true;
            }
            return false;
        }

        fn expect(self: *LayoutZonParser, lit: []const u8) !void {
            if (!self.consume(lit)) return error.InvalidLayoutZon;
        }

        fn parseIdent(self: *LayoutZonParser) ![]const u8 {
            self.skipWs();
            const start = self.pos;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const c = self.src[self.pos];
                if (!(std.ascii.isAlphanumeric(c) or c == '_')) break;
            }
            if (self.pos == start) return error.InvalidLayoutZon;
            return self.src[start..self.pos];
        }

        fn parseEnumLiteral(self: *LayoutZonParser) ![]const u8 {
            try self.expect(".");
            return self.parseIdent();
        }

        fn parseBool(self: *LayoutZonParser) !bool {
            const id = try self.parseIdent();
            if (std.mem.eql(u8, id, "true")) return true;
            if (std.mem.eql(u8, id, "false")) return false;
            return error.InvalidLayoutZon;
        }

        fn parseInt(self: *LayoutZonParser, comptime T: type) !T {
            self.skipWs();
            const start = self.pos;
            if (self.pos < self.src.len and self.src[self.pos] == '-') self.pos += 1;
            const digits_start = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
            if (self.pos == digits_start) return error.InvalidLayoutZon;
            return std.fmt.parseInt(T, self.src[start..self.pos], 10) catch error.InvalidLayoutZon;
        }

        fn parseFloat(self: *LayoutZonParser) !f32 {
            self.skipWs();
            const start = self.pos;
            if (self.pos < self.src.len and (self.src[self.pos] == '-' or self.src[self.pos] == '+')) self.pos += 1;
            var has_digit = false;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const c = self.src[self.pos];
                if (std.ascii.isDigit(c)) {
                    has_digit = true;
                } else if (c == '.' or c == 'e' or c == 'E' or c == '-' or c == '+') {
                    // continue
                } else {
                    break;
                }
            }
            if (!has_digit) return error.InvalidLayoutZon;
            const v = std.fmt.parseFloat(f32, self.src[start..self.pos]) catch return error.InvalidLayoutZon;
            if (!std.math.isFinite(v)) return error.InvalidLayoutZon;
            return v;
        }

        fn parseQuotedStringInto(self: *LayoutZonParser, out_buf: []u8) ![]const u8 {
            try self.expect("\"");
            var len: usize = 0;
            while (self.pos < self.src.len) {
                const c = self.src[self.pos];
                self.pos += 1;
                if (c == '"') return out_buf[0..len];
                const decoded: u8 = if (c == '\\') blk: {
                    if (self.pos >= self.src.len) return error.InvalidLayoutZon;
                    const esc = self.src[self.pos];
                    self.pos += 1;
                    break :blk switch (esc) {
                        '\\' => '\\',
                        '"' => '"',
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => return error.InvalidLayoutZon,
                    };
                } else c;
                if (len < out_buf.len) {
                    out_buf[len] = decoded;
                    len += 1;
                }
            }
            return error.InvalidLayoutZon;
        }

        fn skipValue(self: *LayoutZonParser, depth: usize) anyerror!void {
            if (depth > max_zon_depth) return error.InvalidLayoutZon;
            self.skipWs();
            if (self.pos >= self.src.len) return error.InvalidLayoutZon;
            if (self.consume(".{")) {
                while (!self.consume("}")) {
                    if (self.pos >= self.src.len) return error.InvalidLayoutZon;
                    if (self.consume(".")) {
                        _ = try self.parseIdent();
                        try self.expect("=");
                    }
                    try self.skipValue(depth + 1);
                    _ = self.consume(",");
                }
                return;
            }
            if (self.src[self.pos] == '"') {
                var scratch: [TabInstance.max_type_id_len]u8 = undefined;
                _ = try self.parseQuotedStringInto(&scratch);
                return;
            }
            if (self.consume(".")) {
                _ = try self.parseIdent();
                return;
            }
            const start = self.pos;
            while (self.pos < self.src.len) : (self.pos += 1) {
                switch (self.src[self.pos]) {
                    ',', '}', ' ', '\t', '\r', '\n' => break,
                    else => {},
                }
            }
            if (self.pos == start) return error.InvalidLayoutZon;
        }

        fn parseNode(self: *LayoutZonParser, dm: *DockManager, depth: usize) anyerror!DockNodeId {
            if (depth > max_zon_depth) return error.InvalidLayoutZon;
            if (self.consume("null")) return .invalid;
            try self.expect(".{");
            try self.expect(".");
            const tag = try self.parseIdent();
            try self.expect("=");

            if (std.mem.eql(u8, tag, "split")) {
                try self.expect(".{");
                var orient: ui.Direction = .row;
                var ratio: f32 = 0.5;
                var first: DockNodeId = .invalid;
                var second: DockNodeId = .invalid;
                errdefer {
                    if (first.isValid()) dm.destroySubtree(first);
                    if (second.isValid()) dm.destroySubtree(second);
                }
                while (!self.consume("}")) {
                    try self.expect(".");
                    const field = try self.parseIdent();
                    try self.expect("=");
                    if (std.mem.eql(u8, field, "dir")) {
                        const d = try self.parseEnumLiteral();
                        if (std.mem.eql(u8, d, "column")) {
                            orient = .column;
                        } else if (std.mem.eql(u8, d, "row")) {
                            orient = .row;
                        } else {
                            return error.InvalidLayoutZon;
                        }
                    } else if (std.mem.eql(u8, field, "ratio")) {
                        ratio = std.math.clamp(try self.parseFloat(), 0.05, 0.95);
                    } else if (std.mem.eql(u8, field, "first")) {
                        if (first.isValid()) dm.destroySubtree(first);
                        first = try self.parseNode(dm, depth + 1);
                    } else if (std.mem.eql(u8, field, "second")) {
                        if (second.isValid()) dm.destroySubtree(second);
                        second = try self.parseNode(dm, depth + 1);
                    } else {
                        try self.skipValue(depth + 1);
                    }
                    _ = self.consume(",");
                }
                _ = self.consume(",");
                try self.expect("}");
                if (!first.isValid() or !second.isValid()) return error.InvalidLayoutZon;
                return try dm.nodes.insert(dm.gpa, .{ .split = .{
                    .orientation = orient,
                    .ratio = ratio,
                    .first = first,
                    .second = second,
                } });
            } else if (std.mem.eql(u8, tag, "stack")) {
                try self.expect(".{");
                var role: TabRole = .panel;
                var active_idx: usize = 0;
                var tab_list: std.ArrayList(TabId) = .empty;
                errdefer {
                    for (tab_list.items) |tid| _ = dm.tabs.remove(dm.gpa, tid);
                    tab_list.deinit(dm.gpa);
                }
                while (!self.consume("}")) {
                    try self.expect(".");
                    const field = try self.parseIdent();
                    try self.expect("=");
                    if (std.mem.eql(u8, field, "role")) {
                        const r = try self.parseEnumLiteral();
                        if (std.mem.eql(u8, r, "document")) {
                            role = .document;
                        } else if (std.mem.eql(u8, r, "panel")) {
                            role = .panel;
                        } else {
                            return error.InvalidLayoutZon;
                        }
                    } else if (std.mem.eql(u8, field, "active")) {
                        active_idx = try self.parseInt(usize);
                    } else if (std.mem.eql(u8, field, "tabs")) {
                        try self.expect(".{");
                        while (!self.consume("}")) {
                            var tid_buf: [TabInstance.max_type_id_len]u8 = undefined;
                            const type_slice = try self.parseQuotedStringInto(&tid_buf);
                            const sp = dm.findSpawner(type_slice);
                            var inst: TabInstance = .{ .role = if (sp) |s| s.role else role };
                            inst.setTypeId(type_slice);
                            inst.setTitle(if (sp) |s| s.display_name else inst.typeId());
                            const tid = try dm.tabs.insert(dm.gpa, inst);
                            errdefer _ = dm.tabs.remove(dm.gpa, tid);
                            try tab_list.append(dm.gpa, tid);
                            _ = self.consume(",");
                        }
                    } else {
                        try self.skipValue(depth + 1);
                    }
                    _ = self.consume(",");
                }
                _ = self.consume(",");
                try self.expect("}");
                if (active_idx >= tab_list.items.len and tab_list.items.len > 0) active_idx = tab_list.items.len - 1;
                return try dm.nodes.insert(dm.gpa, .{ .tab_stack = .{
                    .role = role,
                    .tabs = tab_list,
                    .active_index = active_idx,
                } });
            }
            return error.InvalidLayoutZon;
        }
    };

    pub fn deserializeLayoutZon(self: *DockManager, text: []const u8, device: ?*rhi.Device) !void {
        var preset: WorkspacePreset = .default_unified;
        var drawer_open = false;
        var drawer_pinned = false;
        var drawer_height: f32 = 260.0;
        var drawer_tab_buf: [TabInstance.max_type_id_len]u8 = undefined;
        var drawer_tab_len: usize = 0;
        var has_windows_field = false;

        try self.clearLayout(device);

        var parsed_windows: std.ArrayList(ParsedWindow) = .empty;
        defer parsed_windows.deinit(self.gpa);
        errdefer {
            for (parsed_windows.items) |pw| {
                if (pw.root.isValid()) self.destroySubtree(pw.root);
            }
        }

        var parser: LayoutZonParser = .{ .src = text };
        try parser.expect(".{");
        while (!parser.consume("}")) {
            try parser.expect(".");
            const field = try parser.parseIdent();
            try parser.expect("=");
            if (std.mem.eql(u8, field, "preset")) {
                const p_name = try parser.parseEnumLiteral();
                if (std.mem.eql(u8, p_name, "default_unified")) {
                    preset = .default_unified;
                } else if (std.mem.eql(u8, p_name, "studio_2d")) {
                    preset = .studio_2d;
                } else if (std.mem.eql(u8, p_name, "wide_viewport")) {
                    preset = .wide_viewport;
                } else if (std.mem.eql(u8, p_name, "profiling_rendering")) {
                    preset = .profiling_rendering;
                } else {
                    return error.InvalidLayoutZon;
                }
            } else if (std.mem.eql(u8, field, "drawer_open")) {
                drawer_open = try parser.parseBool();
            } else if (std.mem.eql(u8, field, "drawer_pinned")) {
                drawer_pinned = try parser.parseBool();
            } else if (std.mem.eql(u8, field, "drawer_height")) {
                drawer_height = try parser.parseFloat();
            } else if (std.mem.eql(u8, field, "drawer_tab")) {
                if (parser.consume("null")) {
                    drawer_tab_len = 0;
                } else {
                    const s = try parser.parseQuotedStringInto(&drawer_tab_buf);
                    drawer_tab_len = s.len;
                }
            } else if (std.mem.eql(u8, field, "windows")) {
                has_windows_field = true;
                try parser.expect(".{");
                while (!parser.consume("}")) {
                    try parser.expect(".{");
                    var pw: ParsedWindow = .{};
                    errdefer if (pw.root.isValid()) self.destroySubtree(pw.root);
                    while (!parser.consume("}")) {
                        try parser.expect(".");
                        const wf = try parser.parseIdent();
                        try parser.expect("=");
                        if (std.mem.eql(u8, wf, "is_main")) {
                            pw.is_main = try parser.parseBool();
                        } else if (std.mem.eql(u8, wf, "x")) {
                            pw.pos_x = try parser.parseInt(i32);
                        } else if (std.mem.eql(u8, wf, "y")) {
                            pw.pos_y = try parser.parseInt(i32);
                        } else if (std.mem.eql(u8, wf, "w")) {
                            pw.width = @max(try parser.parseInt(u32), 200);
                        } else if (std.mem.eql(u8, wf, "h")) {
                            pw.height = @max(try parser.parseInt(u32), 150);
                        } else if (std.mem.eql(u8, wf, "root")) {
                            if (pw.root.isValid()) self.destroySubtree(pw.root);
                            pw.root = try parser.parseNode(self, 0);
                        } else {
                            try parser.skipValue(1);
                        }
                        _ = parser.consume(",");
                    }
                    try parsed_windows.append(self.gpa, pw);
                    _ = parser.consume(",");
                }
            } else {
                try parser.skipValue(1);
            }
            _ = parser.consume(",");
        }

        if (!has_windows_field or parsed_windows.items.len == 0) {
            try self.applyPreset(preset, device);
            self.drawer_open = drawer_open;
            self.drawer_pinned = drawer_pinned;
            self.drawer_height = drawer_height;
            return;
        }

        // Choose main window entry (explicit `is_main = true`, else index 0).
        var main_idx: usize = 0;
        for (parsed_windows.items, 0..) |pw, i| {
            if (pw.is_main) {
                main_idx = i;
                break;
            }
        }

        // Replace placeholder main root with parsed main window root.
        const main_pw = parsed_windows.items[main_idx];
        if (self.windows.get(self.main_window)) |mw| {
            if (main_pw.root.isValid()) {
                if (self.nodes.get(mw.root)) |old_n| old_n.deinit(self.gpa);
                _ = self.nodes.remove(self.gpa, mw.root);
                mw.root = main_pw.root;
            }
            mw.pos_x = main_pw.pos_x;
            mw.pos_y = main_pw.pos_y;
            mw.width = main_pw.width;
            mw.height = main_pw.height;
        }
        parsed_windows.items[main_idx].root = .invalid;

        // Restore floating windows (without spawning OS windows during load).
        for (parsed_windows.items, 0..) |*pw, i| {
            if (i == main_idx) continue;
            if (!pw.root.isValid()) continue;
            _ = try self.windows.insert(self.gpa, .{
                .root = pw.root,
                .is_main = false,
                .pos_x = pw.pos_x,
                .pos_y = pw.pos_y,
                .width = pw.width,
                .height = pw.height,
            });
            pw.root = .invalid;
        }

        self.active_preset = preset;
        self.drawer_open = drawer_open;
        self.drawer_pinned = drawer_pinned;
        self.drawer_height = drawer_height;
        if (drawer_tab_len > 0) {
            const dt_id_str = drawer_tab_buf[0..drawer_tab_len];
            const existing = self.findTabByType(dt_id_str);
            if (existing.isValid()) {
                self.drawer_tab = existing;
            } else {
                const sp = self.findSpawner(dt_id_str);
                var inst: TabInstance = .{ .role = if (sp) |s| s.role else .panel };
                inst.setTypeId(dt_id_str);
                inst.setTitle(if (sp) |s| s.display_name else dt_id_str);
                self.drawer_tab = try self.tabs.insert(self.gpa, inst);
            }
        }
    }

    pub fn saveLayoutFile(self: *const DockManager, io: core.Io, path: []const u8) !void {
        const zon = try self.serializeLayoutZon(self.gpa);
        defer self.gpa.free(zon);
        if (std.fs.path.dirname(path)) |dir| {
            core.compat.makePath(io, dir) catch {};
        }
        try core.compat.writeFileAll(io, path, zon);
    }

    pub fn loadLayoutFile(self: *DockManager, io: core.Io, path: []const u8, device: ?*rhi.Device) !void {
        const bytes = try core.compat.readFileAlloc(io, self.gpa, path, 2 * 1024 * 1024);
        defer self.gpa.free(bytes);
        try self.deserializeLayoutZon(bytes, device);
    }
};

test "DockManager split, dock, close, tear-off window lifecycle, presets, and .zon round-trip" {
    const gpa = std.testing.allocator;
    var dm = try DockManager.init(gpa);
    defer dm.deinit(null);

    try dm.registerSpawner(.{ .type_id = "editor.outliner", .display_name = "Scene Outliner", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.inspector", .display_name = "Inspector", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.viewport.scene", .display_name = "Scene (3D)", .role = .document });
    try dm.registerSpawner(.{ .type_id = "editor.viewport.game", .display_name = "Game", .role = .document });
    try dm.registerSpawner(.{ .type_id = "editor.asset_browser", .display_name = "Asset Browser", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.console", .display_name = "Console", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.profiler", .display_name = "Profiler", .role = .panel });

    try dm.applyPreset(.default_unified, null);
    try std.testing.expectEqual(@as(usize, 0), dm.floatingWindowCount());
    const insp_tab = dm.findTabByType("editor.inspector");
    try std.testing.expect(insp_tab.isValid());

    // Tear off inspector into floating host (no OS window in headless test)
    const float_id = try dm.tearOffTab(insp_tab, 50, 50, 400, 600, null, false);
    try std.testing.expect(float_id.isValid());
    try std.testing.expectEqual(@as(usize, 1), dm.floatingWindowCount());

    // Docking the last tab back to main auto-destroys the floating host AND keeps the tab live!
    const main_stack = dm.findFirstTabStack(dm.windows.getConst(dm.main_window).?.root).?;
    try dm.dockTab(insp_tab, main_stack, .east, null);
    try std.testing.expectEqual(@as(usize, 0), dm.floatingWindowCount());
    try std.testing.expect(dm.findStackContainingTab(insp_tab) != null);

    // Every split drop zone and self-.center drop must preserve the tab in a live stack.
    const zones = [_]DockDropZone{ .west, .east, .north, .south, .root_west, .root_east, .root_north, .root_south };
    for (zones) |z| {
        const cur_stack = dm.findStackContainingTab(insp_tab).?;
        try dm.dockTab(insp_tab, cur_stack, z, null);
        try std.testing.expect(dm.findStackContainingTab(insp_tab) != null);
    }
    const sole_stack = dm.findStackContainingTab(insp_tab).?;
    try dm.dockTab(insp_tab, sole_stack, .center, null);
    try std.testing.expect(dm.findStackContainingTab(insp_tab) != null);

    // Serialize & round-trip `.zon` including a floating window and drawer state.
    const float_id2 = try dm.tearOffTab(insp_tab, 120, 80, 360, 520, null, false);
    try std.testing.expect(float_id2.isValid());
    dm.drawer_open = true;
    dm.drawer_pinned = true;
    dm.drawer_height = 240.0;
    const zon = try dm.serializeLayoutZon(gpa);
    defer gpa.free(zon);
    try dm.deserializeLayoutZon(zon, null);
    try std.testing.expect(dm.findTabByType("editor.outliner").isValid());
    try std.testing.expect(dm.findTabByType("editor.viewport.scene").isValid());
    try std.testing.expect(dm.findTabByType("editor.inspector").isValid());
    try std.testing.expectEqual(@as(usize, 1), dm.floatingWindowCount());
    try std.testing.expect(dm.drawer_open);
    try std.testing.expect(dm.drawer_pinned);
    try std.testing.expectApproxEqAbs(@as(f32, 240.0), dm.drawer_height, 0.1);

    // Compass hit-test
    const rect = math.Rect.init(0, 0, 400, 400);
    try std.testing.expectEqual(DockDropZone.center, DockManager.hitTestCompass(rect, math.Vec2.init(200, 200)));
    try std.testing.expectEqual(DockDropZone.west, DockManager.hitTestCompass(rect, math.Vec2.init(20, 200)));
    try std.testing.expectEqual(DockDropZone.east, DockManager.hitTestCompass(rect, math.Vec2.init(380, 200)));
    try std.testing.expectEqual(DockDropZone.north, DockManager.hitTestCompass(rect, math.Vec2.init(200, 20)));
    try std.testing.expectEqual(DockDropZone.south, DockManager.hitTestCompass(rect, math.Vec2.init(200, 380)));

    // Wide viewport preset puts asset browser into drawer only (not docked in any stack)
    try dm.applyPreset(.wide_viewport, null);
    const wide_ab = dm.findTabByType("editor.asset_browser");
    try std.testing.expect(wide_ab.isValid());
    try std.testing.expect(dm.findStackContainingTab(wide_ab) == null);
    try std.testing.expect(dm.drawer_tab.eql(wide_ab));
    dm.toggleDrawer(.invalid);
    try std.testing.expect(dm.drawer_open);
    dm.closeTab(dm.findTabByType("editor.inspector"), null);
    try std.testing.expect(!dm.findTabByType("editor.inspector").isValid());
}

test "DockManager drawer scopes IDs, avoids double-draw, and auto-hides unpinned on click outside" {
    const gpa = std.testing.allocator;
    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui_ctx = try ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui_ctx.deinit(&dev);
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var dm = try DockManager.init(gpa);
    defer dm.deinit(&dev);

    const Counter = struct {
        draws: usize = 0,
        last_btn_id: u64 = 0,
        fn draw(ptr: *anyopaque, _: *TabInstance, u: *ui.UiContext) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.draws += 1;
            c.last_btn_id = @backingInt(u.makeId("ab_unique_btn"));
            _ = ui.widgets.button(u, "ab_unique_btn", .{}) catch {};
        }
    };
    var counter: Counter = .{};
    try dm.registerSpawner(.{ .type_id = "editor.asset_browser", .display_name = "Asset Browser", .role = .panel, .draw_fn = Counter.draw });
    try dm.registerSpawner(.{ .type_id = "editor.outliner", .display_name = "Outliner", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.inspector", .display_name = "Inspector", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.viewport.scene", .display_name = "Scene", .role = .document });
    try dm.registerSpawner(.{ .type_id = "editor.viewport.game", .display_name = "Game", .role = .document });
    try dm.registerSpawner(.{ .type_id = "editor.console", .display_name = "Console", .role = .panel });
    try dm.registerSpawner(.{ .type_id = "editor.profiler", .display_name = "Profiler", .role = .panel });

    try dm.applyPreset(.default_unified, &dev);
    var inp: platform.InputState = .{};

    // Frame 1: drawer closed -> docked copy draws once.
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawWindow(dm.main_window, &ui_ctx, &counter, &dev);
    try dm.drawDrawerOverlay(&ui_ctx, &counter);
    try ui_ctx.endFrame(&win);
    try std.testing.expectEqual(@as(usize, 1), counter.draws);
    const docked_id = counter.last_btn_id;

    // Frame 2: open drawer & click outside on opening frame -> drawer stays open, draws ONCE with distinct scoped UiId!
    counter.draws = 0;
    dm.toggleDrawer(.invalid);
    frame_arena.reset();
    inp.beginFrame();
    inp.onMouseMove(10.0, 10.0, 0.0, 0.0);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawWindow(dm.main_window, &ui_ctx, &counter, &dev);
    try dm.drawDrawerOverlay(&ui_ctx, &counter);
    try ui_ctx.endFrame(&win);
    try std.testing.expect(dm.drawer_open);
    try std.testing.expectEqual(@as(usize, 1), counter.draws);
    try std.testing.expect(counter.last_btn_id != docked_id);

    // Frame 3: unpinned click outside after opening frame -> auto-hides drawer.
    frame_arena.reset();
    inp.beginFrame();
    inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
    inp.beginFrame();
    inp.onMouseMove(10.0, 10.0, 0.0, 0.0);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawDrawerOverlay(&ui_ctx, &counter);
    try ui_ctx.endFrame(&win);
    try std.testing.expect(!dm.drawer_open);

    // Frame 4: pinned drawer stays open on click outside.
    dm.pinDrawer(true);
    frame_arena.reset();
    inp.beginFrame();
    inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawDrawerOverlay(&ui_ctx, &counter);
    try ui_ctx.endFrame(&win);
    frame_arena.reset();
    inp.beginFrame();
    inp.onMouseMove(10.0, 10.0, 0.0, 0.0);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawDrawerOverlay(&ui_ctx, &counter);
    try ui_ctx.endFrame(&win);
    try std.testing.expect(dm.drawer_open);
}

test "DockManager.deserializeLayoutZon owns unknown type_ids and rejects deeply nested .zon" {
    const gpa = std.testing.allocator;
    var dm = try DockManager.init(gpa);
    defer dm.deinit(null);

    const unknown_zon =
        \\.{
        \\    .preset = .default_unified,
        \\    .drawer_open = false,
        \\    .windows = .{
        \\        .{ .is_main = true, .x = 0, .y = 0, .w = 800, .h = 600, .root = .{ .stack = .{ .role = .panel, .active = 0, .tabs = .{"plugin.unknown_tab"} } } },
        \\    },
        \\}
    ;
    const copy = try gpa.dupe(u8, unknown_zon);
    try dm.deserializeLayoutZon(copy, null);
    // Poison and free source buffer immediately to catch any dangling slice UAF.
    @memset(copy, 'Z');
    gpa.free(copy);

    const tid = dm.findTabByType("plugin.unknown_tab");
    try std.testing.expect(tid.isValid());
    try std.testing.expectEqualStrings("plugin.unknown_tab", dm.tabs.getConst(tid).?.typeId());

    const reserialized = try dm.serializeLayoutZon(gpa);
    defer gpa.free(reserialized);
    try std.testing.expect(std.mem.indexOf(u8, reserialized, "\"plugin.unknown_tab\"") != null);

    // Build deeply nested `.zon` exceeding `max_zon_depth` -> must reject cleanly with 0 leaks.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, ".{ .preset = .default_unified, .windows = .{ .{ .is_main = true, .root = ");
    for (0..max_zon_depth + 4) |_| {
        try deep.appendSlice(gpa, ".{ .split = .{ .dir = .row, .ratio = 0.5, .first = ");
    }
    try deep.appendSlice(gpa, ".{ .stack = .{ .role = .panel, .active = 0, .tabs = .{} } }");
    for (0..max_zon_depth + 4) |_| {
        try deep.appendSlice(gpa, ", .second = .{ .stack = .{ .role = .panel, .active = 0, .tabs = .{} } } } }");
    }
    try deep.appendSlice(gpa, " } } }");
    try std.testing.expectError(error.InvalidLayoutZon, dm.deserializeLayoutZon(deep.items, null));
}

test "DockManager.drawDrawerOverlay small window height and re-entrant drawWindow safety" {
    const gpa = std.testing.allocator;
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 100 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui_ctx = try ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui_ctx.deinit(&dev);
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var dm = try DockManager.init(gpa);
    defer dm.deinit(&dev);

    const Reentrant = struct {
        fn draw(ptr: *anyopaque, _: *TabInstance, _: *ui.UiContext) void {
            const mgr: *DockManager = @ptrCast(@alignCast(ptr));
            // Force many tabs into the stack to reallocate `ts.tabs` / `tabs.slots` mid-draw.
            for (0..16) |_| {
                _ = mgr.openTab("editor.reentrant_child", "Child", null, .invalid) catch {};
            }
        }
    };
    try dm.registerSpawner(.{ .type_id = "editor.reentrant_root", .display_name = "Root", .role = .panel, .draw_fn = Reentrant.draw });
    try dm.registerSpawner(.{ .type_id = "editor.reentrant_child", .display_name = "Child", .role = .panel, .singleton = false });

    const root_tab = try dm.openTab("editor.reentrant_root", "Root", null, .invalid);
    dm.drawer_tab = root_tab;
    dm.drawer_open = true;
    dm.drawer_height = 300.0;

    var inp: platform.InputState = .{};
    // Test tiny window height (100px < 215.4px) — must not panic in clamp!
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    try dm.drawWindow(dm.main_window, &ui_ctx, &dm, &dev);
    try dm.drawDrawerOverlay(&ui_ctx, &dm);
    try ui_ctx.endFrame(&win);

    // Test zero window height — must not panic in clamp!
    frame_arena.reset();
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 1.0 / 60.0);
    ui_ctx.logical_h = 0.0;
    try dm.drawDrawerOverlay(&ui_ctx, &dm);
    try ui_ctx.endFrame(&win);
}

test "DockManager openTab, splitNode, and tearOffTab are leak-free under OOM" {
    const base_gpa = std.testing.allocator;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(base_gpa, .{ .fail_index = fail_index });
        var dm = DockManager.init(base_gpa) catch return;
        defer dm.deinit(null);
        const root = dm.windows.getConst(dm.main_window).?.root;
        dm.gpa = failing.allocator();

        const ok = blk: {
            const t = dm.openTab("editor.oom_test", "OOM", null, root) catch break :blk false;
            _ = dm.splitNode(root, .row, 0.5, .panel, false) catch break :blk false;
            _ = dm.tearOffTab(t, 10, 10, 300, 200, null, false) catch break :blk false;
            break :blk true;
        };
        dm.gpa = base_gpa;
        if (ok) break;
    }
}
