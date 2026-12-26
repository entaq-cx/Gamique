//! Generic animation curves, cubic Bezier / Hermite evaluation, event markers,
//! and reflected component property timelines (`gamique_reflect`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const reflect = @import("gamique_reflect");

pub const WrapMode = enum(u8) {
    clamp = 0,
    loop = 1,
    ping_pong = 2,
};

pub const CurveInterp = enum(u8) {
    step = 0,
    linear = 1,
    cubic_bezier = 2,
};

pub const Keyframe = struct {
    time: f32,
    value: f32,
    in_tangent: f32 = 0.0,
    out_tangent: f32 = 0.0,
    interp: CurveInterp = .linear,
};

/// Maps an arbitrary time `t` into `[0, dur]` according to `wrap`.
pub fn wrapTime(t: f32, dur: f32, wrap: WrapMode) f32 {
    if (dur <= 1e-6 or !std.math.isFinite(t)) return 0.0;
    return switch (wrap) {
        .clamp => std.math.clamp(t, 0.0, dur),
        .loop => blk: {
            const m = @mod(t, dur);
            break :blk if (m < 0.0) m + dur else m;
        },
        .ping_pong => blk: {
            const period = dur * 2.0;
            var m = @mod(t, period);
            if (m < 0.0) m += period;
            break :blk if (m <= dur) m else (period - m);
        },
    };
}

/// 1D piecewise animation curve supporting step, linear, and cubic Hermite/Bezier tangents.
pub const AnimationCurve = struct {
    keys: std.ArrayList(Keyframe) = .empty,
    wrap: WrapMode = .clamp,

    pub fn init() AnimationCurve {
        return .{};
    }

    pub fn deinit(self: *AnimationCurve, gpa: Allocator) void {
        self.keys.deinit(gpa);
    }

    pub fn clone(self: *const AnimationCurve, gpa: Allocator) !AnimationCurve {
        var out: AnimationCurve = .{ .wrap = self.wrap };
        try out.keys.appendSlice(gpa, self.keys.items);
        return out;
    }

    pub fn duration(self: *const AnimationCurve) f32 {
        if (self.keys.items.len == 0) return 0.0;
        return @max(0.0, self.keys.items[self.keys.items.len - 1].time);
    }

    pub fn addKey(self: *AnimationCurve, gpa: Allocator, key_in: Keyframe) !void {
        if (!std.math.isFinite(key_in.time)) return error.InvalidKeyframe;
        var key = key_in;
        if (!std.math.isFinite(key.in_tangent)) key.in_tangent = 0.0;
        if (!std.math.isFinite(key.out_tangent)) key.out_tangent = 0.0;
        var insert_idx: usize = self.keys.items.len;
        for (self.keys.items, 0..) |existing, i| {
            if (@abs(existing.time - key.time) <= 1e-6) {
                self.keys.items[i] = key;
                return;
            }
            if (key.time < existing.time) {
                insert_idx = i;
                break;
            }
        }
        try self.keys.insert(gpa, insert_idx, key);
    }

    /// Computes Catmull-Rom smooth tangents across all keyframes.
    pub fn autoTangents(self: *AnimationCurve) void {
        const items = self.keys.items;
        if (items.len < 2) return;
        for (items, 0..) |*k, i| {
            const slope: f32 = if (i == 0) blk: {
                const dt = @max(items[1].time - items[0].time, 1e-6);
                break :blk (items[1].value - items[0].value) / dt;
            } else if (i + 1 == items.len) blk: {
                const dt = @max(items[i].time - items[i - 1].time, 1e-6);
                break :blk (items[i].value - items[i - 1].value) / dt;
            } else blk: {
                const dt = @max(items[i + 1].time - items[i - 1].time, 1e-6);
                break :blk (items[i + 1].value - items[i - 1].value) / dt;
            };
            k.in_tangent = slope;
            k.out_tangent = slope;
        }
    }

    pub fn evaluate(self: *const AnimationCurve, raw_t: f32) f32 {
        const items = self.keys.items;
        if (items.len == 0) return 0.0;
        if (items.len == 1) return items[0].value;

        const dur = self.duration();
        const t = if (self.wrap == .clamp) raw_t else wrapTime(raw_t, dur, self.wrap);

        if (t <= items[0].time) return items[0].value;
        const last = items[items.len - 1];
        if (t >= last.time) return last.value;

        // Binary search segment [lo, lo + 1]
        var lo: usize = 0;
        var hi: usize = items.len - 1;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].time <= t) {
                lo = mid;
            } else {
                hi = mid;
            }
        }

        const k0 = items[lo];
        const k1 = items[lo + 1];
        const dt = k1.time - k0.time;
        if (dt <= 1e-6) return k1.value;
        const u = std.math.clamp((t - k0.time) / dt, 0.0, 1.0);

        return switch (k0.interp) {
            .step => k0.value,
            .linear => k0.value + (k1.value - k0.value) * u,
            .cubic_bezier => blk: {
                // Equivalent cubic Hermite / Bezier form: p0, p0 + m0*dt/3, p1 - m1*dt/3, p1
                const p0 = k0.value;
                const p1 = k0.value + (k0.out_tangent * dt) / 3.0;
                const p2 = k1.value - (k1.in_tangent * dt) / 3.0;
                const p3 = k1.value;
                const omt = 1.0 - u;
                const omt_sq = omt * omt;
                const u_sq = u * u;
                break :blk (omt_sq * omt) * p0 +
                    (3.0 * omt_sq * u) * p1 +
                    (3.0 * omt * u_sq) * p2 +
                    (u_sq * u) * p3;
            },
        };
    }
};

pub const TimelineEvent = struct {
    time_s: f32,
    name: []const u8,
    tag: u32 = 0,
    payload_f32: f32 = 0.0,
};

pub const PropertyChannel = enum(u8) {
    scalar = 0,
    vec2 = 1,
    vec3 = 2,
    vec4 = 3,
    color = 4,
    quat_euler = 5, // 3 curves evaluated in degrees XYZ -> Quat
};

pub const PropertyTrack = struct {
    component_hash: reflect.TypeHash,
    field_name: []u8,
    channel: PropertyChannel,
    curves: [4]AnimationCurve = .{ .{}, .{}, .{}, .{} },

    pub fn deinit(self: *PropertyTrack, gpa: Allocator) void {
        gpa.free(self.field_name);
        for (&self.curves) |*c| c.deinit(gpa);
    }

    pub fn duration(self: *const PropertyTrack) f32 {
        var max_d: f32 = 0.0;
        for (self.curves) |c| {
            max_d = @max(max_d, c.duration());
        }
        return max_d;
    }

    pub fn eval4(self: *const PropertyTrack, t: f32) [4]f32 {
        return .{
            self.curves[0].evaluate(t),
            self.curves[1].evaluate(t),
            self.curves[2].evaluate(t),
            self.curves[3].evaluate(t),
        };
    }
};

pub const Timeline = struct {
    name: []u8,
    duration_s: f32 = 0.0,
    wrap: WrapMode = .clamp,
    tracks: std.ArrayList(PropertyTrack) = .empty,
    events: std.ArrayList(TimelineEvent) = .empty,
    owned_event_names: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator, name: []const u8, wrap: WrapMode) !Timeline {
        return .{
            .name = try gpa.dupe(u8, name),
            .wrap = wrap,
        };
    }

    pub fn deinit(self: *Timeline, gpa: Allocator) void {
        gpa.free(self.name);
        for (self.tracks.items) |*tr| tr.deinit(gpa);
        self.tracks.deinit(gpa);
        self.events.deinit(gpa);
        for (self.owned_event_names.items) |s| gpa.free(s);
        self.owned_event_names.deinit(gpa);
    }

    pub fn addPropertyTrack(
        self: *Timeline,
        gpa: Allocator,
        component_hash: reflect.TypeHash,
        field_name: []const u8,
        channel: PropertyChannel,
    ) !*PropertyTrack {
        const owned_field = try gpa.dupe(u8, field_name);
        errdefer gpa.free(owned_field);
        try self.tracks.append(gpa, .{
            .component_hash = component_hash,
            .field_name = owned_field,
            .channel = channel,
        });
        return &self.tracks.items[self.tracks.items.len - 1];
    }

    pub fn addEvent(self: *Timeline, gpa: Allocator, time_s: f32, name: []const u8, tag: u32, payload_f32: f32) !void {
        try self.owned_event_names.ensureUnusedCapacity(gpa, 1);
        try self.events.ensureUnusedCapacity(gpa, 1);
        const owned_name = try gpa.dupe(u8, name);
        self.owned_event_names.appendAssumeCapacity(owned_name);
        self.events.appendAssumeCapacity(.{
            .time_s = time_s,
            .name = owned_name,
            .tag = tag,
            .payload_f32 = payload_f32,
        });
        self.duration_s = @max(self.duration_s, time_s);
    }

    pub fn recomputeDuration(self: *Timeline) void {
        var max_d: f32 = self.duration_s;
        for (self.tracks.items) |*tr| max_d = @max(max_d, tr.duration());
        for (self.events.items) |ev| max_d = @max(max_d, ev.time_s);
        self.duration_s = max_d;
    }

    /// Evaluates all tracks targeting `component_hash` and writes directly into reflected fields.
    pub fn applyToComponent(
        self: *const Timeline,
        t: f32,
        registry: *const reflect.TypeRegistry,
        component_hash: reflect.TypeHash,
        dst_bytes: [*]u8,
    ) usize {
        const desc = registry.find(component_hash) orelse return 0;
        var written: usize = 0;
        for (self.tracks.items) |*tr| {
            if (!tr.component_hash.eql(component_hash)) continue;
            const field = reflect.TypeRegistry.findField(desc, tr.field_name) orelse continue;
            const v = tr.eval4(t);
            const ptr = dst_bytes + field.offset;
            switch (tr.channel) {
                .scalar => switch (field.kind) {
                    .float => if (std.math.isFinite(v[0])) {
                        if (field.size == @sizeOf(f32)) {
                            @memcpy(ptr[0..@sizeOf(f32)], std.mem.asBytes(&v[0]));
                            written += 1;
                        } else if (field.size == @sizeOf(f64)) {
                            const d: f64 = @floatCast(v[0]);
                            @memcpy(ptr[0..@sizeOf(f64)], std.mem.asBytes(&d));
                            written += 1;
                        }
                    },
                    .int => if (std.math.isFinite(v[0])) {
                        const r: f64 = @round(@as(f64, v[0]));
                        if (field.is_signed) {
                            switch (field.size) {
                                1 => {
                                    const iv: i8 = @intFromFloat(std.math.clamp(r, @as(f64, std.math.minInt(i8)), @as(f64, std.math.maxInt(i8))));
                                    @memcpy(ptr[0..1], std.mem.asBytes(&iv));
                                    written += 1;
                                },
                                2 => {
                                    const iv: i16 = @intFromFloat(std.math.clamp(r, @as(f64, std.math.minInt(i16)), @as(f64, std.math.maxInt(i16))));
                                    @memcpy(ptr[0..2], std.mem.asBytes(&iv));
                                    written += 1;
                                },
                                4 => {
                                    const iv: i32 = @intFromFloat(std.math.clamp(r, @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32))));
                                    @memcpy(ptr[0..4], std.mem.asBytes(&iv));
                                    written += 1;
                                },
                                8 => {
                                    const iv: i64 = @intFromFloat(std.math.clamp(r, @as(f64, -9.223372036854776e18), @as(f64, 9.223372036854775e18)));
                                    @memcpy(ptr[0..8], std.mem.asBytes(&iv));
                                    written += 1;
                                },
                                else => {},
                            }
                        } else {
                            switch (field.size) {
                                1 => {
                                    const uv: u8 = @intFromFloat(std.math.clamp(r, 0.0, @as(f64, std.math.maxInt(u8))));
                                    @memcpy(ptr[0..1], std.mem.asBytes(&uv));
                                    written += 1;
                                },
                                2 => {
                                    const uv: u16 = @intFromFloat(std.math.clamp(r, 0.0, @as(f64, std.math.maxInt(u16))));
                                    @memcpy(ptr[0..2], std.mem.asBytes(&uv));
                                    written += 1;
                                },
                                4 => {
                                    const uv: u32 = @intFromFloat(std.math.clamp(r, 0.0, @as(f64, std.math.maxInt(u32))));
                                    @memcpy(ptr[0..4], std.mem.asBytes(&uv));
                                    written += 1;
                                },
                                8 => {
                                    const uv: u64 = @intFromFloat(std.math.clamp(r, 0.0, @as(f64, 1.844674407370955e19)));
                                    @memcpy(ptr[0..8], std.mem.asBytes(&uv));
                                    written += 1;
                                },
                                else => {},
                            }
                        }
                    },
                    .bool => if (field.size == @sizeOf(bool)) {
                        const bv: bool = v[0] >= 0.5;
                        @memcpy(ptr[0..@sizeOf(bool)], std.mem.asBytes(&bv));
                        written += 1;
                    },
                    else => {},
                },
                .vec2 => if (field.kind == .vec2 and field.size == @sizeOf(math.Vec2) and
                    std.math.isFinite(v[0]) and std.math.isFinite(v[1]))
                {
                    const out = math.Vec2.init(v[0], v[1]);
                    @memcpy(ptr[0..@sizeOf(math.Vec2)], std.mem.asBytes(&out));
                    written += 1;
                },
                .vec3 => if (field.kind == .vec3 and field.size == @sizeOf(math.Vec3) and
                    std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]))
                {
                    const out = math.Vec3.init(v[0], v[1], v[2]);
                    @memcpy(ptr[0..@sizeOf(math.Vec3)], std.mem.asBytes(&out));
                    written += 1;
                },
                .vec4 => if (field.kind == .vec4 and field.size == @sizeOf(math.Vec4) and
                    std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]) and std.math.isFinite(v[3]))
                {
                    const out = math.Vec4.init(v[0], v[1], v[2], v[3]);
                    @memcpy(ptr[0..@sizeOf(math.Vec4)], std.mem.asBytes(&out));
                    written += 1;
                },
                .color => if (field.kind == .color and field.size == @sizeOf(math.Color) and
                    std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]) and std.math.isFinite(v[3]))
                {
                    const out = math.Color.rgba(v[0], v[1], v[2], v[3]);
                    @memcpy(ptr[0..@sizeOf(math.Color)], std.mem.asBytes(&out));
                    written += 1;
                },
                .quat_euler => if (field.kind == .quat and field.size == @sizeOf(math.Quat) and
                    std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]))
                {
                    const q = math.Quat.fromEulerXYZ(
                        math.radians(v[0]),
                        math.radians(v[1]),
                        math.radians(v[2]),
                    ).normalize();
                    @memcpy(ptr[0..@sizeOf(math.Quat)], std.mem.asBytes(&q));
                    written += 1;
                },
            }
        }
        return written;
    }

    /// Collects events firing in half-open interval `(prev_t, curr_t]`.
    pub fn collectEventsInRange(
        self: *const Timeline,
        gpa: Allocator,
        prev_t: f32,
        curr_t: f32,
        inclusive_start: bool,
        out_events: *std.ArrayList(TimelineEvent),
    ) !void {
        for (self.events.items) |ev| {
            const after_start = if (inclusive_start) ev.time_s >= prev_t else ev.time_s > prev_t;
            if (after_start and ev.time_s <= curr_t) {
                try out_events.append(gpa, ev);
            }
        }
    }
};

pub const TimelinePlayer = struct {
    timeline: *const Timeline,
    time_s: f32 = 0.0,
    speed: f32 = 1.0,
    playing: bool = false,
    started_emit_pending: bool = true,
    direction: f32 = 1.0, // for ping_pong

    pub fn init(timeline: *const Timeline) TimelinePlayer {
        return .{ .timeline = timeline };
    }

    pub fn play(self: *TimelinePlayer) void {
        self.playing = true;
    }

    pub fn pause(self: *TimelinePlayer) void {
        self.playing = false;
    }

    pub fn stop(self: *TimelinePlayer) void {
        self.playing = false;
        self.time_s = 0.0;
        self.direction = 1.0;
        self.started_emit_pending = true;
    }

    pub fn scrub(self: *TimelinePlayer, t: f32) void {
        self.time_s = wrapTime(t, self.timeline.duration_s, self.timeline.wrap);
        self.started_emit_pending = false;
    }

    pub fn step(
        self: *TimelinePlayer,
        gpa: Allocator,
        dt_s: f32,
        out_events: ?*std.ArrayList(TimelineEvent),
    ) !void {
        if (!self.playing or !std.math.isFinite(dt_s) or !std.math.isFinite(self.speed) or dt_s <= 0.0) return;
        const dur = self.timeline.duration_s;
        if (dur <= 1e-6) {
            if (self.started_emit_pending) {
                self.started_emit_pending = false;
                if (out_events) |ev| {
                    try self.timeline.collectEventsInRange(gpa, 0.0, 0.0, true, ev);
                }
            }
            return;
        }

        const prev_t = self.time_s;
        const inc_start = self.started_emit_pending;
        self.started_emit_pending = false;
        const delta = dt_s * self.speed;
        if (!std.math.isFinite(delta)) return;

        switch (self.timeline.wrap) {
            .clamp => {
                const next_t = std.math.clamp(prev_t + delta, 0.0, dur);
                if (out_events) |ev| {
                    if (delta >= 0.0) {
                        try self.timeline.collectEventsInRange(gpa, prev_t, next_t, inc_start, ev);
                    } else {
                        for (self.timeline.events.items) |event| {
                            if (event.time_s < prev_t and event.time_s >= next_t) {
                                try ev.append(gpa, event);
                            }
                        }
                    }
                }
                self.time_s = next_t;
                if ((next_t >= dur and delta > 0.0) or (next_t <= 0.0 and delta < 0.0)) {
                    self.playing = false;
                }
            },
            .loop => {
                if (delta == 0.0) return;
                // Cap full loop event emissions for astronomically large deltas to avoid hangs.
                const max_loops: usize = 64;
                if (delta > 0.0) {
                    var rem = delta;
                    if (rem > dur * @as(f32, @floatFromInt(max_loops))) rem = @mod(rem, dur) + dur;
                    var cur = prev_t;
                    var first = inc_start;
                    var iters: usize = 0;
                    while (rem > 0.0 and iters < max_loops + 2) : (iters += 1) {
                        const space = dur - cur;
                        if (rem < space) {
                            const nxt = cur + rem;
                            if (out_events) |ev| {
                                try self.timeline.collectEventsInRange(gpa, cur, nxt, first, ev);
                            }
                            cur = nxt;
                            rem = 0.0;
                        } else {
                            if (out_events) |ev| {
                                try self.timeline.collectEventsInRange(gpa, cur, dur, first, ev);
                            }
                            rem -= space;
                            cur = 0.0;
                            first = true;
                        }
                    }
                    self.time_s = @mod(cur, dur);
                } else {
                    var rem = -delta;
                    if (rem > dur * @as(f32, @floatFromInt(max_loops))) rem = @mod(rem, dur) + dur;
                    var cur = prev_t;
                    var iters: usize = 0;
                    while (rem > 0.0 and iters < max_loops + 2) : (iters += 1) {
                        const space = cur;
                        if (space > 0.0 and rem <= space) {
                            const nxt = cur - rem;
                            if (out_events) |ev| {
                                for (self.timeline.events.items) |event| {
                                    if (event.time_s < cur and event.time_s >= nxt) {
                                        try ev.append(gpa, event);
                                    }
                                }
                            }
                            cur = nxt;
                            rem = 0.0;
                        } else {
                            if (out_events) |ev| {
                                for (self.timeline.events.items) |event| {
                                    if (event.time_s < cur and event.time_s >= 0.0) {
                                        try ev.append(gpa, event);
                                    }
                                }
                            }
                            rem -= space;
                            cur = dur;
                        }
                    }
                    self.time_s = if (cur >= dur or cur < 0.0) @mod(cur, dur) else cur;
                }
            },
            .ping_pong => {
                if (delta == 0.0) return;
                const period = dur * 2.0;
                const max_legs: usize = 128;
                var rem = @abs(delta);
                var dir = if (delta >= 0.0) self.direction else -self.direction;
                if (rem > period * @as(f32, @floatFromInt(max_legs / 2))) {
                    rem = @mod(rem, period) + period;
                }
                var cur = prev_t;
                var first = inc_start;
                var iters: usize = 0;
                while (rem > 0.0 and iters < max_legs + 2) : (iters += 1) {
                    if (dir >= 0.0) {
                        const space = dur - cur;
                        if (rem < space) {
                            const nxt = cur + rem;
                            if (out_events) |ev| try self.timeline.collectEventsInRange(gpa, cur, nxt, first, ev);
                            cur = nxt;
                            rem = 0.0;
                        } else {
                            if (out_events) |ev| try self.timeline.collectEventsInRange(gpa, cur, dur, first, ev);
                            rem -= space;
                            cur = dur;
                            dir = -1.0;
                            first = false;
                        }
                    } else {
                        const space = cur;
                        if (rem < space) {
                            const nxt = cur - rem;
                            if (out_events) |ev| {
                                for (self.timeline.events.items) |event| {
                                    if (event.time_s < cur and event.time_s >= nxt) {
                                        try ev.append(gpa, event);
                                    }
                                }
                            }
                            cur = nxt;
                            rem = 0.0;
                        } else {
                            if (out_events) |ev| {
                                for (self.timeline.events.items) |event| {
                                    if (event.time_s < cur and event.time_s >= 0.0) {
                                        try ev.append(gpa, event);
                                    }
                                }
                            }
                            rem -= space;
                            cur = 0.0;
                            dir = 1.0;
                            first = false;
                        }
                    }
                }
                self.time_s = cur;
                self.direction = if (delta >= 0.0) dir else -dir;
            },
        }
    }

    pub fn applyToComponent(
        self: *const TimelinePlayer,
        registry: *const reflect.TypeRegistry,
        component_hash: reflect.TypeHash,
        dst_bytes: [*]u8,
    ) usize {
        return self.timeline.applyToComponent(self.time_s, registry, component_hash, dst_bytes);
    }
};
