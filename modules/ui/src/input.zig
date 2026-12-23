//! Hit-testing, Z-layer routing, focus graph (Tab + 2D Gamepad directional navigation),
//! pointer capture, drag-and-drop payload system, popup dismissal, OS cursor reconciliation,
//! and IME text input area management.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const style_mod = @import("style.zig");

const UiId = style_mod.UiId;
const UiFlags = style_mod.UiFlags;
const ZLayer = style_mod.ZLayer;
const Interaction = style_mod.Interaction;

pub const HitRecord = struct {
    id: UiId = .none,
    rect: math.Rect = .{},
    clip_rect: math.Rect = .{},
    z_layer: i16 = ZLayer.base,
    order: u32 = 0,
    flags: UiFlags = .{},
    cursor_shape: platform.CursorShape = .default,
    scroll_parent_id: UiId = .none,
};

pub const NavDir = enum(u8) {
    up,
    down,
    left,
    right,
};

/// Fixed-capacity drag-and-drop payload (zero heap allocations during drags).
pub const DragDropPayload = struct {
    pub const max_tag: usize = 48;
    pub const max_bytes: usize = 512;
    pub const max_label: usize = 96;

    active: bool = false,
    tag_buf: [max_tag]u8 = @splat(0),
    tag_len: u8 = 0,
    bytes_buf: [max_bytes]u8 = @splat(0),
    bytes_len: u16 = 0,
    label_buf: [max_label]u8 = @splat(0),
    label_len: u8 = 0,
    source_id: UiId = .none,
    is_os_drop: bool = false,

    pub fn set(self: *DragDropPayload, payload_tag: []const u8, bytes: []const u8, label: []const u8, source_id: UiId, is_os_drop: bool) void {
        self.active = true;
        self.tag_len = @intCast(@min(payload_tag.len, max_tag));
        if (self.tag_len > 0) @memcpy(self.tag_buf[0..self.tag_len], payload_tag[0..self.tag_len]);
        self.bytes_len = @intCast(@min(bytes.len, max_bytes));
        if (self.bytes_len > 0) @memcpy(self.bytes_buf[0..self.bytes_len], bytes[0..self.bytes_len]);
        self.label_len = @intCast(@min(label.len, max_label));
        if (self.label_len > 0) @memcpy(self.label_buf[0..self.label_len], label[0..self.label_len]);
        self.source_id = source_id;
        self.is_os_drop = is_os_drop;
    }

    pub fn clear(self: *DragDropPayload) void {
        self.active = false;
        self.tag_len = 0;
        self.bytes_len = 0;
        self.label_len = 0;
        self.source_id = .none;
        self.is_os_drop = false;
    }

    pub inline fn tag(self: *const DragDropPayload) []const u8 {
        return self.tag_buf[0..self.tag_len];
    }

    pub inline fn data(self: *const DragDropPayload) []const u8 {
        return self.bytes_buf[0..self.bytes_len];
    }

    pub inline fn previewLabel(self: *const DragDropPayload) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub const InputRouter = struct {
    gpa: Allocator,

    // Previous frame's finalized hit/focus records (retained capacity -> 0 steady-state allocs)
    prev_hits: std.ArrayList(HitRecord) = .empty,
    focus_candidates: std.ArrayList(HitRecord) = .empty,

    // Pointer state (logical UI coordinates)
    mouse_pos: math.Vec2 = math.Vec2.zero,
    mouse_delta: math.Vec2 = math.Vec2.zero,
    scroll_delta: math.Vec2 = math.Vec2.zero,
    mouse_down_left: bool = false,
    mouse_pressed_left: bool = false,
    mouse_released_left: bool = false,
    mouse_pressed_right: bool = false,
    mouse_released_right: bool = false,

    // Multi-click detection
    last_click_id: UiId = .none,
    last_click_pos: math.Vec2 = math.Vec2.zero,
    last_click_time: f64 = -10.0,
    click_streak: u8 = 0,
    elapsed_time: f64 = 0.0,

    // Persistent interaction IDs
    hot_id: UiId = .none,
    active_id: UiId = .none,
    focused_id: UiId = .none,
    text_focus_active: bool = false,
    active_modal_z: i16 = ZLayer.base,
    dismiss_popups_requested: bool = false,
    focus_activated_this_frame: bool = false,
    focus_nav_active: bool = false,

    // Gamepad stick repeat timer
    stick_repeat_timer: f32 = 0.0,
    last_stick_dir: ?NavDir = null,

    // Scroll target under pointer
    hot_scroll_id: UiId = .none,

    // Drag-and-drop payload
    drag_drop: DragDropPayload = .{},
    drag_drop_delivered: bool = false,

    // OS cursor reconciliation (highest priority wins each frame)
    requested_cursor: platform.CursorShape = .default,
    requested_cursor_priority: i32 = -1,
    applied_cursor: platform.CursorShape = .default,

    // Text input / IME state
    ime_rect_requested: ?platform.TextInputRect = null,
    ime_was_active: bool = false,

    pub fn init(gpa: Allocator) InputRouter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *InputRouter) void {
        self.prev_hits.deinit(self.gpa);
        self.focus_candidates.deinit(self.gpa);
    }

    pub fn requestCursor(self: *InputRouter, shape: platform.CursorShape, priority: i32) void {
        if (priority >= self.requested_cursor_priority) {
            self.requested_cursor = shape;
            self.requested_cursor_priority = priority;
        }
    }

    pub fn requestTextInput(self: *InputRouter, rect: platform.TextInputRect) void {
        self.ime_rect_requested = rect;
    }

    pub fn beginDragDrop(self: *InputRouter, tag: []const u8, bytes: []const u8, label: []const u8, source_id: UiId) void {
        self.drag_drop.set(tag, bytes, label, source_id, false);
        self.drag_drop_delivered = false;
    }

    pub fn acceptDragDrop(self: *InputRouter, expected_tag: []const u8, target_id: UiId) ?DragDropPayload {
        if (!self.drag_drop.active) return null;
        if (!std.mem.eql(u8, self.drag_drop.tag(), expected_tag)) return null;
        if (self.hot_id != target_id) return null;
        if (self.mouse_released_left or self.drag_drop.is_os_drop) {
            const copy = self.drag_drop;
            self.drag_drop.clear();
            self.drag_drop_delivered = true;
            return copy;
        }
        return null;
    }

    /// Re-projects pointer coordinates under a new frame scale (used by `UiCanvas.begin`)
    /// and updates hover/scroll targets accordingly.
    pub fn rescalePointer(
        self: *InputRouter,
        input: *const platform.InputState,
        pixel_scale_x: f32,
        pixel_scale_y: f32,
    ) void {
        const inv_sx = if (pixel_scale_x > 0.001) 1.0 / pixel_scale_x else 1.0;
        const inv_sy = if (pixel_scale_y > 0.001) 1.0 / pixel_scale_y else 1.0;
        self.mouse_pos = math.Vec2.init(input.mouse_x * inv_sx, input.mouse_y * inv_sy);
        self.mouse_delta = math.Vec2.init(input.mouse_dx * inv_sx, input.mouse_dy * inv_sy);

        self.hot_id = .none;
        self.hot_scroll_id = .none;
        var best_z: i16 = std.math.minInt(i16);
        var best_order: u32 = 0;
        var best_scroll_z: i16 = std.math.minInt(i16);
        var best_scroll_order: u32 = 0;
        for (self.prev_hits.items) |rec| {
            if (rec.z_layer < self.active_modal_z) continue;
            if (rec.flags.pass_through or rec.flags.disabled) continue;
            if (!style_mod.rectContainsStrict(rec.clip_rect, self.mouse_pos)) continue;
            if (!style_mod.rectContainsStrict(rec.rect, self.mouse_pos)) continue;
            if (rec.flags.scrollable_x or rec.flags.scrollable_y) {
                if (rec.z_layer > best_scroll_z or (rec.z_layer == best_scroll_z and rec.order >= best_scroll_order)) {
                    self.hot_scroll_id = rec.id;
                    best_scroll_z = rec.z_layer;
                    best_scroll_order = rec.order;
                }
            } else if (rec.scroll_parent_id.isValid() and !self.hot_scroll_id.isValid()) {
                self.hot_scroll_id = rec.scroll_parent_id;
            }
            if (rec.flags.clickable or rec.flags.draggable or rec.flags.focusable or rec.flags.drop_target) {
                if (rec.z_layer > best_z or (rec.z_layer == best_z and rec.order >= best_order)) {
                    self.hot_id = rec.id;
                    best_z = rec.z_layer;
                    best_order = rec.order;
                }
            }
        }
        if (self.mouse_pressed_left) {
            if (self.hot_id.isValid()) {
                self.active_id = self.hot_id;
                self.focused_id = self.hot_id;
                self.last_click_id = self.hot_id;
                self.last_click_pos = self.mouse_pos;
            } else {
                self.active_id = .none;
                self.focused_id = .none;
            }
        }
    }

    pub fn beginFrame(
        self: *InputRouter,
        input: *const platform.InputState,
        pixel_scale_x: f32,
        pixel_scale_y: f32,
        dt: f32,
    ) void {
        self.elapsed_time += @max(@as(f64, dt), 0.0);
        const inv_sx = if (pixel_scale_x > 0.001) 1.0 / pixel_scale_x else 1.0;
        const inv_sy = if (pixel_scale_y > 0.001) 1.0 / pixel_scale_y else 1.0;

        self.mouse_pos = math.Vec2.init(input.mouse_x * inv_sx, input.mouse_y * inv_sy);
        self.mouse_delta = math.Vec2.init(input.mouse_dx * inv_sx, input.mouse_dy * inv_sy);
        self.scroll_delta = math.Vec2.init(input.scroll_x, input.scroll_y);

        self.mouse_down_left = input.isMouseDown(.left);
        self.mouse_pressed_left = input.isMouseJustPressed(.left);
        self.mouse_released_left = input.isMouseJustReleased(.left);
        self.mouse_pressed_right = input.isMouseJustPressed(.right);
        self.mouse_released_right = input.isMouseJustReleased(.right);

        self.dismiss_popups_requested = false;
        self.focus_activated_this_frame = false;
        self.requested_cursor = .default;
        self.requested_cursor_priority = -1;
        self.ime_rect_requested = null;
        self.drag_drop_delivered = false;

        // Clear OS drops from previous frame if undelivered
        if (self.drag_drop.active and self.drag_drop.is_os_drop) {
            self.drag_drop.clear();
        }
        // Translate external OS file drop events into `"os.file_path"` drag payload
        for (input.dropEventSlice()) |ev| {
            if (ev.kind == .file and ev.data().len > 0) {
                self.mouse_pos = math.Vec2.init(ev.x * inv_sx, ev.y * inv_sy);
                self.drag_drop.set("os.file_path", ev.data(), std.fs.path.basename(ev.data()), .none, true);
            }
        }

        // Compute highest active modal Z-layer from previous frame
        self.active_modal_z = ZLayer.base;
        for (self.prev_hits.items) |rec| {
            if (rec.flags.is_modal and rec.z_layer > self.active_modal_z) {
                self.active_modal_z = rec.z_layer;
            }
        }

        // Hit-test topmost interactive widget and topmost scroll container
        self.hot_id = .none;
        self.hot_scroll_id = .none;
        var best_z: i16 = std.math.minInt(i16);
        var best_order: u32 = 0;
        var best_scroll_z: i16 = std.math.minInt(i16);
        var best_scroll_order: u32 = 0;
        var clicked_in_popup = false;

        for (self.prev_hits.items) |rec| {
            if (rec.z_layer < self.active_modal_z) continue;
            if (rec.flags.pass_through or rec.flags.disabled) continue;
            if (!style_mod.rectContainsStrict(rec.clip_rect, self.mouse_pos)) continue;
            if (!style_mod.rectContainsStrict(rec.rect, self.mouse_pos)) continue;

            if (rec.flags.is_popup) clicked_in_popup = true;

            if (rec.flags.scrollable_x or rec.flags.scrollable_y) {
                if (rec.z_layer > best_scroll_z or (rec.z_layer == best_scroll_z and rec.order >= best_scroll_order)) {
                    self.hot_scroll_id = rec.id;
                    best_scroll_z = rec.z_layer;
                    best_scroll_order = rec.order;
                }
            } else if (rec.scroll_parent_id.isValid() and !self.hot_scroll_id.isValid()) {
                self.hot_scroll_id = rec.scroll_parent_id;
            }

            if (rec.flags.clickable or rec.flags.draggable or rec.flags.focusable or rec.flags.drop_target) {
                if (rec.z_layer > best_z or (rec.z_layer == best_z and rec.order >= best_order)) {
                    self.hot_id = rec.id;
                    best_z = rec.z_layer;
                    best_order = rec.order;
                    if (rec.cursor_shape != .default) {
                        self.requestCursor(rec.cursor_shape, 10);
                    }
                }
            }
        }

        // If user moved mouse actively, hide gamepad focus ring until next keyboard/pad nav
        if (self.mouse_delta.lengthSq() > 4.0) {
            self.focus_nav_active = false;
        }

        // Popup dismissal on outside click
        if ((self.mouse_pressed_left or self.mouse_pressed_right) and !clicked_in_popup and self.active_modal_z < ZLayer.modal) {
            self.dismiss_popups_requested = true;
        }

        // Pointer capture transitions
        if (self.mouse_pressed_left) {
            if (self.hot_id.isValid()) {
                self.active_id = self.hot_id;
                self.focused_id = self.hot_id;
                const dist_sq = self.mouse_pos.sub(self.last_click_pos).lengthSq();
                if (self.last_click_id == self.hot_id and (self.elapsed_time - self.last_click_time) <= 0.35 and dist_sq <= 36.0) {
                    self.click_streak = @min(self.click_streak + 1, 3);
                } else {
                    self.click_streak = 1;
                }
                self.last_click_id = self.hot_id;
                self.last_click_pos = self.mouse_pos;
                self.last_click_time = self.elapsed_time;
            } else {
                self.active_id = .none;
                self.focused_id = .none;
            }
        }

        if (self.mouse_released_left) {
            if (self.drag_drop.active and !self.drag_drop.is_os_drop and !self.drag_drop_delivered) {
                // Keep payload alive for the frame so acceptDragDrop calls inside widget building see it;
                // it will be cleared in endFrame if still unaccepted.
            }
        }

        // Linear Tab / Shift+Tab focus navigation
        const shift = input.isKeyDown(.lshift) or input.isKeyDown(.rshift);
        if (input.isKeyJustPressed(.tab)) {
            self.moveFocusLinear(if (shift) -1 else 1);
            self.focus_nav_active = true;
        }

        // 2D Spatial Directional Navigation (D-Pad, Left Stick, Arrow keys when not editing text)
        var nav_dir: ?NavDir = null;
        if (!self.text_focus_active) {
            if (input.isKeyJustPressed(.up)) nav_dir = .up
            else if (input.isKeyJustPressed(.down)) nav_dir = .down
            else if (input.isKeyJustPressed(.left)) nav_dir = .left
            else if (input.isKeyJustPressed(.right)) nav_dir = .right;
        }

        if (input.gamepad(0)) |gp| {
            if (gp.isButtonJustPressed(.dpad_up)) nav_dir = .up
            else if (gp.isButtonJustPressed(.dpad_down)) nav_dir = .down
            else if (gp.isButtonJustPressed(.dpad_left)) nav_dir = .left
            else if (gp.isButtonJustPressed(.dpad_right)) nav_dir = .right
            else {
                const lx = gp.axis(.left_x);
                const ly = gp.axis(.left_y);
                var stick_dir: ?NavDir = null;
                if (@abs(lx) > 0.55 or @abs(ly) > 0.55) {
                    if (@abs(lx) > @abs(ly)) {
                        stick_dir = if (lx < 0) .left else .right;
                    } else {
                        stick_dir = if (ly < 0) .up else .down;
                    }
                }
                if (stick_dir) |sd| {
                    if (self.last_stick_dir != sd) {
                        nav_dir = sd;
                        self.last_stick_dir = sd;
                        self.stick_repeat_timer = 0.35;
                    } else {
                        self.stick_repeat_timer -= dt;
                        if (self.stick_repeat_timer <= 0.0) {
                            nav_dir = sd;
                            self.stick_repeat_timer = 0.12;
                        }
                    }
                } else {
                    self.last_stick_dir = null;
                    self.stick_repeat_timer = 0.0;
                }
            }

            if (gp.isButtonJustPressed(.south) and self.focused_id.isValid()) {
                self.focus_activated_this_frame = true;
            }
        }

        if (!self.text_focus_active and self.focused_id.isValid()) {
            if (input.isKeyJustPressed(.enter) or input.isKeyJustPressed(.kp_enter) or input.isKeyJustPressed(.space)) {
                self.focus_activated_this_frame = true;
            }
        }

        if (nav_dir) |dir| {
            self.moveFocusDirectional(dir);
            self.focus_nav_active = true;
        }
    }

    pub fn endFrame(self: *InputRouter, window: *platform.Window) void {
        if (self.mouse_released_left) {
            self.active_id = .none;
            if (self.drag_drop.active and !self.drag_drop.is_os_drop) {
                self.drag_drop.clear();
            }
        }

        // Reconcile OS cursor once per frame to avoid flicker
        if (self.requested_cursor != self.applied_cursor) {
            window.setCursor(self.requested_cursor);
            self.applied_cursor = self.requested_cursor;
        }

        // Manage OS text input / IME candidate window
        if (self.ime_rect_requested) |rect| {
            if (!self.ime_was_active) {
                window.startTextInput(rect);
                self.ime_was_active = true;
            } else {
                window.setTextInputArea(rect);
            }
            self.text_focus_active = true;
        } else {
            if (self.ime_was_active) {
                window.stopTextInput();
                self.ime_was_active = false;
            }
            self.text_focus_active = false;
        }
    }

    pub fn interactionFor(self: *const InputRouter, id: UiId, rect: math.Rect, flags: UiFlags) Interaction {
        if (!id.isValid() or flags.disabled) {
            return .{ .id = id, .rect = rect };
        }
        const hovered = (self.hot_id == id) and (!self.active_id.isValid() or self.active_id == id);
        const pressed = (self.active_id == id) and self.mouse_down_left;
        const clicked = (self.active_id == id) and (self.hot_id == id) and self.mouse_released_left;
        const right_clicked = hovered and self.mouse_pressed_right;
        const focused = (self.focused_id == id);
        const focus_activated = focused and self.focus_activated_this_frame;
        const dragging = (self.active_id == id) and self.mouse_down_left and (self.mouse_delta.lengthSq() > 0.0);

        return .{
            .id = id,
            .hovered = hovered,
            .pressed = pressed,
            .clicked = clicked or focus_activated,
            .double_clicked = clicked and self.click_streak == 2,
            .triple_clicked = clicked and self.click_streak >= 3,
            .right_clicked = right_clicked,
            .dragging = dragging,
            .drag_delta = if (self.active_id == id) self.mouse_delta else math.Vec2.zero,
            .focused = focused,
            .focus_activated = focus_activated,
            .rect = rect,
        };
    }

    /// Synchronously raises `active_modal_z` on the frame a modal opens so lower-layer
    /// widgets cannot receive clicks or hover on the opening frame.
    pub fn notifyModalLayer(self: *InputRouter, z: i16) void {
        if (z <= self.active_modal_z) return;
        self.active_modal_z = z;
        for (self.prev_hits.items) |rec| {
            if (rec.id == self.hot_id and rec.z_layer < self.active_modal_z) {
                self.hot_id = .none;
            }
            if (rec.id == self.active_id and rec.z_layer < self.active_modal_z) {
                self.active_id = .none;
            }
        }
    }

    pub fn replaceHitRecords(self: *InputRouter, records: []const HitRecord) !void {
        self.prev_hits.clearRetainingCapacity();
        try self.prev_hits.appendSlice(self.gpa, records);

        self.active_modal_z = ZLayer.base;
        for (records) |rec| {
            if (rec.flags.is_modal and rec.z_layer > self.active_modal_z) {
                self.active_modal_z = rec.z_layer;
            }
        }

        self.focus_candidates.clearRetainingCapacity();
        for (records) |rec| {
            if (rec.flags.focusable and !rec.flags.disabled and !style_mod.rectIsEmpty(rec.rect) and rec.z_layer >= self.active_modal_z) {
                try self.focus_candidates.append(self.gpa, rec);
            }
        }
    }

    pub fn moveFocusLinear(self: *InputRouter, delta: i32) void {
        const list = self.focus_candidates.items;
        if (list.len == 0) return;

        var cur_idx: ?usize = null;
        for (list, 0..) |rec, i| {
            if (rec.id == self.focused_id) {
                cur_idx = i;
                break;
            }
        }
        const n: i32 = @intCast(list.len);
        const next_idx: usize = if (cur_idx) |ci| blk: {
            const raw = @mod(@as(i32, @intCast(ci)) + delta, n);
            break :blk @intCast(raw);
        } else if (delta >= 0) 0 else list.len - 1;
        self.focused_id = list[next_idx].id;
    }

    pub fn moveFocusDirectional(self: *InputRouter, dir: NavDir) void {
        const list = self.focus_candidates.items;
        if (list.len == 0) return;

        var cur_rect: ?math.Rect = null;
        for (list) |rec| {
            if (rec.id == self.focused_id) {
                cur_rect = rec.rect;
                break;
            }
        }
        const origin = cur_rect orelse {
            self.focused_id = list[0].id;
            return;
        };
        const ox = origin.x + origin.w * 0.5;
        const oy = origin.y + origin.h * 0.5;

        var best_id: ?UiId = null;
        var best_score: f32 = std.math.inf(f32);

        for (list) |cand| {
            if (cand.id == self.focused_id) continue;
            const cx = cand.rect.x + cand.rect.w * 0.5;
            const cy = cand.rect.y + cand.rect.h * 0.5;
            const dx = cx - ox;
            const dy = cy - oy;

            const primary: f32 = switch (dir) {
                .right => dx,
                .left => -dx,
                .down => dy,
                .up => -dy,
            };
            const perp: f32 = switch (dir) {
                .right, .left => @abs(dy),
                .up, .down => @abs(dx),
            };
            if (primary <= 1.0) continue;

            // Favor aligned widgets in the direction of travel over off-axis neighbors
            const score = primary + perp * 2.5;
            if (score < best_score) {
                best_score = score;
                best_id = cand.id;
            }
        }

        if (best_id) |id| {
            self.focused_id = id;
        }
    }

    pub inline fn wantsPointer(self: *const InputRouter) bool {
        return self.hot_id.isValid() or self.active_id.isValid() or self.active_modal_z >= ZLayer.modal or self.drag_drop.active;
    }

    pub inline fn wantsKeyboard(self: *const InputRouter) bool {
        return self.text_focus_active or self.active_modal_z >= ZLayer.modal;
    }

    pub inline fn wantsGamepad(self: *const InputRouter) bool {
        return self.focus_nav_active or self.active_modal_z >= ZLayer.modal;
    }
};

test "InputRouter enforces Z-order modal blocking, clipped hit-testing, and popup dismissal" {
    const gpa = std.testing.allocator;
    var router = InputRouter.init(gpa);
    defer router.deinit();

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    const id_bg = UiId.fromLabel(.none, "bg_btn");
    const id_clipped = UiId.fromLabel(.none, "clipped_btn");
    const id_modal = UiId.fromLabel(.none, "modal_btn");

    const hits = [_]HitRecord{
        .{ .id = id_bg, .rect = math.Rect.init(0, 0, 200, 200), .clip_rect = math.Rect.init(0, 0, 800, 600), .z_layer = ZLayer.base, .order = 1, .flags = .{ .clickable = true, .focusable = true } },
        .{ .id = id_clipped, .rect = math.Rect.init(300, 0, 100, 100), .clip_rect = math.Rect.init(0, 0, 250, 250), .z_layer = ZLayer.base, .order = 2, .flags = .{ .clickable = true } },
        .{ .id = id_modal, .rect = math.Rect.init(50, 50, 100, 50), .clip_rect = math.Rect.init(0, 0, 800, 600), .z_layer = ZLayer.modal, .order = 3, .flags = .{ .clickable = true, .is_modal = true } },
    };
    try router.replaceHitRecords(&hits);

    var inp: platform.InputState = .{};
    // Mouse over background button outside modal must be blocked by modal Z-layer
    inp.beginFrame();
    inp.setMousePos(10, 10);
    router.beginFrame(&inp, 1.0, 1.0, 0.016);
    try std.testing.expectEqual(UiId.none, router.hot_id);

    // Mouse over clipped button outside its clip_rect must reject hit
    inp.beginFrame();
    inp.setMousePos(350, 20);
    router.beginFrame(&inp, 1.0, 1.0, 0.016);
    try std.testing.expectEqual(UiId.none, router.hot_id);

    // Mouse inside modal button must hit modal
    inp.beginFrame();
    inp.setMousePos(75, 75);
    router.beginFrame(&inp, 1.0, 1.0, 0.016);
    try std.testing.expectEqual(id_modal, router.hot_id);
    router.endFrame(&win);
}

test "InputRouter supports 2D Gamepad directional focus navigation and Tab wrap-around" {
    const gpa = std.testing.allocator;
    var router = InputRouter.init(gpa);
    defer router.deinit();

    const id_tl = UiId.fromLabel(.none, "tl");
    const id_tr = UiId.fromLabel(.none, "tr");
    const id_bl = UiId.fromLabel(.none, "bl");
    const id_br = UiId.fromLabel(.none, "br");

    const hits = [_]HitRecord{
        .{ .id = id_tl, .rect = math.Rect.init(10, 10, 80, 40), .clip_rect = math.Rect.init(0, 0, 400, 400), .flags = .{ .focusable = true } },
        .{ .id = id_tr, .rect = math.Rect.init(120, 10, 80, 40), .clip_rect = math.Rect.init(0, 0, 400, 400), .flags = .{ .focusable = true } },
        .{ .id = id_bl, .rect = math.Rect.init(10, 80, 80, 40), .clip_rect = math.Rect.init(0, 0, 400, 400), .flags = .{ .focusable = true } },
        .{ .id = id_br, .rect = math.Rect.init(120, 80, 80, 40), .clip_rect = math.Rect.init(0, 0, 400, 400), .flags = .{ .focusable = true } },
    };
    try router.replaceHitRecords(&hits);

    router.focused_id = id_tl;
    router.moveFocusDirectional(.right);
    try std.testing.expectEqual(id_tr, router.focused_id);
    router.moveFocusDirectional(.down);
    try std.testing.expectEqual(id_br, router.focused_id);
    router.moveFocusDirectional(.left);
    try std.testing.expectEqual(id_bl, router.focused_id);
    router.moveFocusDirectional(.up);
    try std.testing.expectEqual(id_tl, router.focused_id);

    // Shift+Tab from index 0 wraps to last item (id_br)
    router.moveFocusLinear(-1);
    try std.testing.expectEqual(id_br, router.focused_id);
    router.moveFocusLinear(1);
    try std.testing.expectEqual(id_tl, router.focused_id);
}

test "InputRouter handles drag-and-drop and OS file drop payloads" {
    const gpa = std.testing.allocator;
    var router = InputRouter.init(gpa);
    defer router.deinit();

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    const drop_target = UiId.fromLabel(.none, "asset_slot");
    try router.replaceHitRecords(&.{
        .{ .id = drop_target, .rect = math.Rect.init(0, 0, 200, 200), .clip_rect = math.Rect.init(0, 0, 800, 600), .flags = .{ .drop_target = true } },
    });

    var inp: platform.InputState = .{};
    inp.beginFrame();
    inp.onDropEvent(.file, 50, 50, "assets/hero.gprefab");
    router.beginFrame(&inp, 1.0, 1.0, 0.016);
    const accepted = router.acceptDragDrop("os.file_path", drop_target);
    try std.testing.expect(accepted != null);
    try std.testing.expectEqualStrings("assets/hero.gprefab", accepted.?.data());
    router.endFrame(&win);
}
