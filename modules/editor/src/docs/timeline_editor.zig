//! Animation Timeline & Cubic Bezier Curve Document Editor (`.ganim`)
//! wrapping `anim.Timeline`, `anim.AnimationCurve`, and `ui.widgets.curveEditor`
//! with bidirectional curve synchronization, NaN guards, and full 4-channel key counts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const anim = @import("gamique_anim");
const reflect = @import("gamique_reflect");
const math = @import("gamique_math");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");

pub const TimelineEditorState = struct {
    gpa: Allocator,
    doc_path: scene.PathStr = scene.PathStr.empty,
    timeline: anim.Timeline,
    playhead_s: f32 = 0.0,
    playing: bool = false,
    looping: bool = true,
    curve_ui: ui.widgets.BezierCurveState = .{},
    selected_track: usize = 0,
    selected_curve: usize = 1,
    synced_track: usize = std.math.maxInt(usize),
    synced_curve: usize = std.math.maxInt(usize),
    dirty: bool = false,

    pub fn init(gpa: Allocator) !TimelineEditorState {
        var tl = try anim.Timeline.init(gpa, "DefaultClip", .loop);
        errdefer tl.deinit(gpa);
        const tr = try tl.addPropertyTrack(gpa, reflect.typeHash(math.Transform3D), "position", .vec3);
        try tr.curves[1].addKey(gpa, .{ .time = 0.0, .value = 0.0, .interp = .cubic_bezier });
        try tr.curves[1].addKey(gpa, .{ .time = 1.0, .value = 2.0, .interp = .cubic_bezier });
        try tr.curves[1].addKey(gpa, .{ .time = 2.0, .value = 0.0, .interp = .cubic_bezier });
        tr.curves[1].autoTangents();
        try tl.addEvent(gpa, 1.0, "Apex", 1, 1.0);
        tl.recomputeDuration();

        var self: TimelineEditorState = .{
            .gpa = gpa,
            .timeline = tl,
        };
        self.syncCurveUiFromTrack();
        return self;
    }

    pub fn deinit(self: *TimelineEditorState) void {
        self.timeline.deinit(self.gpa);
    }

    pub fn tick(self: *TimelineEditorState, dt: f32) void {
        if (!self.playing or !std.math.isFinite(dt) or dt <= 0.0) return;
        const dur = @max(self.timeline.duration_s, 0.01);
        self.playhead_s += dt;
        if (!std.math.isFinite(self.playhead_s)) {
            self.playhead_s = 0.0;
            return;
        }
        if (self.playhead_s > dur) {
            if (self.looping) {
                self.playhead_s = @mod(self.playhead_s, dur);
            } else {
                self.playhead_s = dur;
                self.playing = false;
            }
        }
    }

    fn selectedCurvePtr(self: *TimelineEditorState) ?*anim.AnimationCurve {
        if (self.selected_track >= self.timeline.tracks.items.len) return null;
        const ci = @min(self.selected_curve, 3);
        return &self.timeline.tracks.items[self.selected_track].curves[ci];
    }

    pub fn syncCurveUiFromTrack(self: *TimelineEditorState) void {
        self.synced_track = self.selected_track;
        self.synced_curve = self.selected_curve;
        const curve = self.selectedCurvePtr() orelse return;
        if (curve.keys.items.len < 2) {
            self.curve_ui.p0 = math.Vec2.init(0.0, 1.0);
            self.curve_ui.c1 = math.Vec2.init(0.33, 1.0);
            self.curve_ui.c2 = math.Vec2.init(0.66, 0.0);
            self.curve_ui.p3 = math.Vec2.init(1.0, 0.0);
            return;
        }
        const k0 = curve.keys.items[0];
        const k1 = curve.keys.items[1];
        const dt = @max(k1.time - k0.time, 1e-4);
        var v_min = @min(k0.value, k1.value);
        var v_max = @max(k0.value, k1.value);
        if (v_max - v_min < 1e-3) {
            v_min -= 0.5;
            v_max += 0.5;
        }
        const vr = v_max - v_min;
        const normY = struct {
            fn f(v: f32, lo: f32, r: f32) f32 {
                return std.math.clamp(1.0 - (v - lo) / r, 0.0, 1.0);
            }
        }.f;
        self.curve_ui.p0 = math.Vec2.init(0.0, normY(k0.value, v_min, vr));
        self.curve_ui.p3 = math.Vec2.init(1.0, normY(k1.value, v_min, vr));
        self.curve_ui.c1 = math.Vec2.init(0.33, normY(k0.value + k0.out_tangent * dt / 3.0, v_min, vr));
        self.curve_ui.c2 = math.Vec2.init(0.66, normY(k1.value - k1.in_tangent * dt / 3.0, v_min, vr));
    }

    pub fn applyCurveUiToTrack(self: *TimelineEditorState) void {
        const curve = self.selectedCurvePtr() orelse return;
        if (curve.keys.items.len < 2) return;
        const k0 = &curve.keys.items[0];
        const k1 = &curve.keys.items[1];
        const dt = @max(k1.time - k0.time, 1e-4);
        var v_min = @min(k0.value, k1.value);
        var v_max = @max(k0.value, k1.value);
        if (v_max - v_min < 1e-3) {
            v_min -= 0.5;
            v_max += 0.5;
        }
        const vr = v_max - v_min;
        const denormY = struct {
            fn f(y: f32, lo: f32, r: f32) f32 {
                return lo + (1.0 - std.math.clamp(y, 0.0, 1.0)) * r;
            }
        }.f;
        const p1y = denormY(self.curve_ui.c1.y, v_min, vr);
        const p2y = denormY(self.curve_ui.c2.y, v_min, vr);
        k0.out_tangent = (p1y - k0.value) * 3.0 / dt;
        k1.in_tangent = (k1.value - p2y) * 3.0 / dt;
        k0.interp = .cubic_bezier;
        self.timeline.recomputeDuration();
        self.dirty = true;
    }

    fn applyTangentsSnapshot(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *TimelineEditorState = @ptrCast(@alignCast(raw));
        if (bytes.len != @sizeOf(math.Vec2) * 4) return error.InvalidSnapshot;
        var pts: [4]math.Vec2 = undefined;
        @memcpy(std.mem.asBytes(&pts), bytes);
        self.curve_ui.p0 = pts[0];
        self.curve_ui.c1 = pts[1];
        self.curve_ui.c2 = pts[2];
        self.curve_ui.p3 = pts[3];
        self.applyCurveUiToTrack();
    }

    pub fn draw(self: *TimelineEditorState, ui_ctx: *ui.UiContext) !void {
        try self.drawWithHistory(ui_ctx, null, 0);
    }

    pub fn drawWithHistory(
        self: *TimelineEditorState,
        ui_ctx: *ui.UiContext,
        history: ?*commands.CommandHistory,
        timestamp_ns: u64,
    ) !void {
        if (self.synced_track != self.selected_track or self.synced_curve != self.selected_curve) {
            self.syncCurveUiFromTrack();
        }

        _ = try ui_ctx.beginRow(6.0);
        if ((try ui.widgets.button(ui_ctx, if (self.playing) "Pause" else "Play", .{ .primary = true, .icon = if (self.playing) .pause else .play })).clicked) {
            self.playing = !self.playing;
        }
        if ((try ui.widgets.button(ui_ctx, "Stop", .{ .icon = .stop })).clicked) {
            self.playing = false;
            self.playhead_s = 0.0;
        }
        _ = try ui.widgets.toggleButton(ui_ctx, "Loop", &self.looping);
        const dur = @max(self.timeline.duration_s, 0.1);
        _ = try ui.widgets.sliderFloat(ui_ctx, "Playhead", &self.playhead_s, 0.0, dur);
        ui_ctx.endRow();

        try ui.widgets.beginScrollArea(ui_ctx, "tl_scroll", .{ .grow = .{} }, .{ .grow = .{} });
        defer ui.widgets.endScrollArea(ui_ctx);

        _ = try ui_ctx.beginRow(4.0);
        try ui.widgets.label(ui_ctx, "Cubic Bezier F-Curve Editor", .{ .variant = .heading });
        try ui_ctx.spacer();
        var ch_idx: usize = @min(self.selected_curve, 3);
        if (try ui.widgets.segmentedControl(ui_ctx, "tl_ch", &.{ "X", "Y", "Z", "W" }, &ch_idx)) {
            self.selected_curve = ch_idx;
            self.syncCurveUiFromTrack();
        }
        ui_ctx.endRow();

        const before_pts = [4]math.Vec2{ self.curve_ui.p0, self.curve_ui.c1, self.curve_ui.c2, self.curve_ui.p3 };
        if (try ui.widgets.curveEditor(ui_ctx, "tl_curve", &self.curve_ui, 108.0)) {
            self.applyCurveUiToTrack();
            if (history) |h| {
                const after_pts = [4]math.Vec2{ self.curve_ui.p0, self.curve_ui.c1, self.curve_ui.c2, self.curve_ui.p3 };
                const key = @intFromPtr(self) ^ (@as(u64, self.selected_track) << 8) ^ @as(u64, self.selected_curve);
                const cmd = try commands.DocSnapshotCommand.create(
                    h.gpa,
                    self,
                    applyTangentsSnapshot,
                    std.mem.asBytes(&before_pts),
                    std.mem.asBytes(&after_pts),
                    "Edit Curve Tangent",
                    key,
                    timestamp_ns,
                );
                try h.pushCommitted(cmd);
            }
        }

        try ui.widgets.label(ui_ctx, "Dope Sheet Tracks & Events", .{ .variant = .heading });
        for (self.timeline.tracks.items, 0..) |*tr, i| {
            const total_keys = tr.curves[0].keys.items.len +
                tr.curves[1].keys.items.len +
                tr.curves[2].keys.items.len +
                tr.curves[3].keys.items.len;
            const lbl = try ui_ctx.fmtText("{s} ({s}) - {d} keys", .{
                tr.field_name,
                @tagName(tr.channel),
                total_keys,
            });
            if ((try ui.widgets.button(ui_ctx, lbl, .{ .primary = i == self.selected_track })).clicked) {
                self.selected_track = i;
                self.syncCurveUiFromTrack();
            }
        }
        for (self.timeline.events.items) |ev| {
            const ev_lbl = try ui_ctx.fmtText("Notify @ {d:.2}s: {s}", .{ ev.time_s, ev.name });
            try ui.widgets.badge(ui_ctx, ev_lbl, ui_ctx.theme.bg_hover, ui_ctx.theme.info);
        }
    }
};
