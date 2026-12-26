//! 2D sprite-sheet clip animation (`SpriteClip`, `SpriteAnimator`) and
//! 2D hierarchical cutout skeleton + analytic 2-bone IK.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const render2d = @import("gamique_render2d");
const curve = @import("curve.zig");

pub const SpriteFrame = struct {
    region_id: render2d.RegionId = 0,
    uv_rect: render2d.UvRect = render2d.UvRect.full,
    duration_s: f32 = 0.1,
    pivot: math.Vec2 = math.Vec2.init(0.5, 0.5),
    flip_x: bool = false,
    flip_y: bool = false,
    event_name: ?[]const u8 = null,
};

pub const SpriteClip = struct {
    name: []u8,
    frames: std.ArrayList(SpriteFrame) = .empty,
    wrap: curve.WrapMode = .loop,
    total_duration_s: f32 = 0.0,
    owned_events: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator, name: []const u8, wrap: curve.WrapMode) !SpriteClip {
        return .{
            .name = try gpa.dupe(u8, name),
            .wrap = wrap,
        };
    }

    pub fn deinit(self: *SpriteClip, gpa: Allocator) void {
        gpa.free(self.name);
        self.frames.deinit(gpa);
        for (self.owned_events.items) |ev| gpa.free(ev);
        self.owned_events.deinit(gpa);
    }

    pub fn addFrame(self: *SpriteClip, gpa: Allocator, frame: SpriteFrame) !void {
        var f = frame;
        f.duration_s = @max(f.duration_s, 0.001);
        if (frame.event_name) |ev| {
            const duped = try gpa.dupe(u8, ev);
            errdefer gpa.free(duped);
            try self.owned_events.append(gpa, duped);
            f.event_name = duped;
        }
        try self.frames.append(gpa, f);
        self.total_duration_s += f.duration_s;
    }

    pub fn frameIndexAt(self: *const SpriteClip, raw_t: f32) usize {
        if (self.frames.items.len == 0) return 0;
        const t = curve.wrapTime(raw_t, self.total_duration_s, self.wrap);
        var acc: f32 = 0.0;
        for (self.frames.items, 0..) |f, i| {
            acc += f.duration_s;
            if (t < acc or i + 1 == self.frames.items.len) return i;
        }
        return self.frames.items.len - 1;
    }
};

pub const SpriteEvent = struct {
    frame_index: usize,
    name: []const u8,
};

pub const SpriteAnimator = struct {
    gpa: Allocator,
    clips: std.ArrayList(SpriteClip) = .empty,
    active_clip: ?usize = null,
    time_s: f32 = 0.0,
    speed: f32 = 1.0,
    playing: bool = false,
    last_frame_idx: ?usize = null,
    direction: f32 = 1.0,

    pub fn init(gpa: Allocator) SpriteAnimator {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *SpriteAnimator) void {
        for (self.clips.items) |*c| c.deinit(self.gpa);
        self.clips.deinit(self.gpa);
    }

    pub fn addClip(self: *SpriteAnimator, clip: SpriteClip) !usize {
        const idx = self.clips.items.len;
        try self.clips.append(self.gpa, clip);
        return idx;
    }

    pub fn findClip(self: *const SpriteAnimator, name: []const u8) ?usize {
        for (self.clips.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) return i;
        }
        return null;
    }

    pub fn play(self: *SpriteAnimator, name: []const u8, reset: bool) bool {
        const idx = self.findClip(name) orelse return false;
        const switching = self.active_clip == null or self.active_clip.? != idx;
        if (switching or reset) {
            self.active_clip = idx;
            self.time_s = 0.0;
            self.last_frame_idx = null;
            self.direction = 1.0;
        }
        self.playing = true;
        return true;
    }

    pub fn currentFrameIndex(self: *const SpriteAnimator) usize {
        const idx = self.active_clip orelse return 0;
        return self.clips.items[idx].frameIndexAt(self.time_s);
    }

    pub fn currentFrame(self: *const SpriteAnimator) ?SpriteFrame {
        const idx = self.active_clip orelse return null;
        const clip = &self.clips.items[idx];
        if (clip.frames.items.len == 0) return null;
        return clip.frames.items[clip.frameIndexAt(self.time_s)];
    }

    pub fn update(
        self: *SpriteAnimator,
        out_gpa: Allocator,
        dt_s: f32,
        out_events: ?*std.ArrayList(SpriteEvent),
    ) !void {
        const clip_idx = self.active_clip orelse return;
        const clip = &self.clips.items[clip_idx];
        if (clip.frames.items.len == 0) return;

        // Emit frame 0 event on first update
        if (self.last_frame_idx == null) {
            const first_idx = clip.frameIndexAt(self.time_s);
            self.last_frame_idx = first_idx;
            if (out_events) |ev| {
                if (clip.frames.items[first_idx].event_name) |ename| {
                    try ev.append(out_gpa, .{ .frame_index = first_idx, .name = ename });
                }
            }
        }

        if (!self.playing or !std.math.isFinite(dt_s) or !std.math.isFinite(self.speed) or dt_s <= 0.0) return;
        const dur = clip.total_duration_s;
        if (dur <= 1e-6) return;

        const delta = dt_s * self.speed;
        if (!std.math.isFinite(delta) or delta == 0.0) return;

        switch (clip.wrap) {
            .clamp => {
                self.time_s = std.math.clamp(self.time_s + delta, 0.0, dur);
                const new_idx = clip.frameIndexAt(self.time_s);
                try emitBetween(out_gpa, clip, self.last_frame_idx.?, new_idx, out_events);
                self.last_frame_idx = new_idx;
                if ((self.time_s >= dur and delta > 0.0) or (self.time_s <= 0.0 and delta < 0.0)) {
                    self.playing = false;
                }
            },
            .loop => {
                const max_loops: usize = 64;
                if (delta > 0.0) {
                    var rem = delta;
                    if (rem > dur * @as(f32, @floatFromInt(max_loops))) rem = @mod(rem, dur) + dur;
                    var cur = self.time_s;
                    var last_idx = self.last_frame_idx.?;
                    var iters: usize = 0;
                    while (rem > 0.0 and iters < max_loops + 2) : (iters += 1) {
                        const space = dur - cur;
                        if (rem < space) {
                            cur += rem;
                            const new_idx = clip.frameIndexAt(cur);
                            try emitBetween(out_gpa, clip, last_idx, new_idx, out_events);
                            last_idx = new_idx;
                            rem = 0.0;
                        } else {
                            const end_idx = clip.frames.items.len - 1;
                            try emitBetween(out_gpa, clip, last_idx, end_idx, out_events);
                            rem -= space;
                            cur = 0.0;
                            last_idx = 0;
                            if (out_events) |ev| {
                                if (clip.frames.items[0].event_name) |ename| {
                                    try ev.append(out_gpa, .{ .frame_index = 0, .name = ename });
                                }
                            }
                        }
                    }
                    self.time_s = @mod(cur, dur);
                    self.last_frame_idx = last_idx;
                } else {
                    var rem = -delta;
                    if (rem > dur * @as(f32, @floatFromInt(max_loops))) rem = @mod(rem, dur) + dur;
                    var cur = self.time_s;
                    var last_idx = self.last_frame_idx.?;
                    var iters: usize = 0;
                    while (rem > 0.0 and iters < max_loops + 2) : (iters += 1) {
                        const space = cur;
                        if (space > 0.0 and rem <= space) {
                            cur -= rem;
                            const new_idx = clip.frameIndexAt(cur);
                            try emitBetween(out_gpa, clip, last_idx, new_idx, out_events);
                            last_idx = new_idx;
                            rem = 0.0;
                        } else {
                            try emitBetween(out_gpa, clip, last_idx, 0, out_events);
                            rem -= space;
                            cur = dur;
                            const end_idx = clip.frames.items.len - 1;
                            last_idx = end_idx;
                            if (rem > 0.0) {
                                if (out_events) |ev| {
                                    if (clip.frames.items[end_idx].event_name) |ename| {
                                        try ev.append(out_gpa, .{ .frame_index = end_idx, .name = ename });
                                    }
                                }
                            }
                        }
                    }
                    self.time_s = if (cur >= dur or cur < 0.0) @mod(cur, dur) else cur;
                    self.last_frame_idx = clip.frameIndexAt(self.time_s);
                }
            },
            .ping_pong => {
                var rem = @abs(delta);
                const period = dur * 2.0;
                const max_legs: usize = 128;
                if (rem > period * @as(f32, @floatFromInt(max_legs / 2))) {
                    rem = @mod(rem, period) + period;
                }
                var cur = self.time_s;
                var last_idx = self.last_frame_idx.?;
                var dir = if (delta >= 0.0) self.direction else -self.direction;
                var iters: usize = 0;
                while (rem > 0.0 and iters < max_legs + 2) : (iters += 1) {
                    if (dir >= 0.0) {
                        const space = dur - cur;
                        if (rem <= space) {
                            cur += rem;
                            const new_idx = clip.frameIndexAt(cur);
                            try emitBetween(out_gpa, clip, last_idx, new_idx, out_events);
                            last_idx = new_idx;
                            rem = 0.0;
                        } else {
                            const end_idx = clip.frames.items.len - 1;
                            try emitBetween(out_gpa, clip, last_idx, end_idx, out_events);
                            last_idx = end_idx;
                            rem -= space;
                            cur = dur;
                            dir = -1.0;
                        }
                    } else {
                        const space = cur;
                        if (rem <= space) {
                            cur -= rem;
                            const new_idx = clip.frameIndexAt(cur);
                            try emitBetween(out_gpa, clip, last_idx, new_idx, out_events);
                            last_idx = new_idx;
                            rem = 0.0;
                        } else {
                            try emitBetween(out_gpa, clip, last_idx, 0, out_events);
                            last_idx = 0;
                            rem -= space;
                            cur = 0.0;
                            dir = 1.0;
                        }
                    }
                }
                self.direction = if (delta >= 0.0) dir else -dir;
                self.time_s = std.math.clamp(cur, 0.0, dur);
                self.last_frame_idx = last_idx;
            },
        }
    }

    fn emitBetween(
        out_gpa: Allocator,
        clip: *const SpriteClip,
        from_idx: usize,
        to_idx: usize,
        out_events: ?*std.ArrayList(SpriteEvent),
    ) !void {
        const ev = out_events orelse return;
        if (to_idx > from_idx) {
            var i = from_idx + 1;
            while (i <= to_idx) : (i += 1) {
                if (clip.frames.items[i].event_name) |ename| {
                    try ev.append(out_gpa, .{ .frame_index = i, .name = ename });
                }
            }
        } else if (to_idx < from_idx) {
            var i = from_idx;
            while (i > to_idx) {
                i -= 1;
                if (clip.frames.items[i].event_name) |ename| {
                    try ev.append(out_gpa, .{ .frame_index = i, .name = ename });
                }
            }
        }
    }
};

// ---------------------------------------------------------------------------
// 2D Hierarchical Bone / Cutout Skeleton
// ---------------------------------------------------------------------------

pub const Bone2D = struct {
    name: []const u8,
    parent: ?u16 = null,
    rest_pos: math.Vec2 = math.Vec2.zero,
    rest_rot: f32 = 0.0,
    rest_scale: math.Vec2 = math.Vec2.one,
    length: f32 = 16.0,
    z_order: i16 = 0,
};

pub const Bone2DTrack = struct {
    bone_index: u16,
    pos_x: curve.AnimationCurve = .{},
    pos_y: curve.AnimationCurve = .{},
    rot: curve.AnimationCurve = .{},
    scale_x: curve.AnimationCurve = .{},
    scale_y: curve.AnimationCurve = .{},

    pub fn deinit(self: *Bone2DTrack, gpa: Allocator) void {
        self.pos_x.deinit(gpa);
        self.pos_y.deinit(gpa);
        self.rot.deinit(gpa);
        self.scale_x.deinit(gpa);
        self.scale_y.deinit(gpa);
    }

    pub fn duration(self: *const Bone2DTrack) f32 {
        return @max(
            @max(self.pos_x.duration(), self.pos_y.duration()),
            @max(self.rot.duration(), @max(self.scale_x.duration(), self.scale_y.duration())),
        );
    }
};

pub const CutoutClip2D = struct {
    name: []u8,
    duration_s: f32 = 0.0,
    wrap: curve.WrapMode = .loop,
    tracks: std.ArrayList(Bone2DTrack) = .empty,

    pub fn init(gpa: Allocator, name: []const u8, wrap: curve.WrapMode) !CutoutClip2D {
        return .{
            .name = try gpa.dupe(u8, name),
            .wrap = wrap,
        };
    }

    pub fn deinit(self: *CutoutClip2D, gpa: Allocator) void {
        gpa.free(self.name);
        for (self.tracks.items) |*t| t.deinit(gpa);
        self.tracks.deinit(gpa);
    }

    pub fn addTrack(self: *CutoutClip2D, gpa: Allocator, bone_index: u16) !*Bone2DTrack {
        try self.tracks.append(gpa, .{ .bone_index = bone_index });
        return &self.tracks.items[self.tracks.items.len - 1];
    }

    pub fn recomputeDuration(self: *CutoutClip2D) void {
        var max_d: f32 = 0.0;
        for (self.tracks.items) |*tr| max_d = @max(max_d, tr.duration());
        self.duration_s = max_d;
    }
};

pub const Skeleton2DPose = struct {
    gpa: Allocator,
    local_pos: []math.Vec2,
    local_rot: []f32,
    local_scale: []math.Vec2,
    world_pos: []math.Vec2,
    world_rot: []f32,
    world_scale: []math.Vec2,

    pub fn init(gpa: Allocator, bones: []const Bone2D) !Skeleton2DPose {
        const n = bones.len;
        const lp = try gpa.alloc(math.Vec2, n);
        errdefer gpa.free(lp);
        const lr = try gpa.alloc(f32, n);
        errdefer gpa.free(lr);
        const ls = try gpa.alloc(math.Vec2, n);
        errdefer gpa.free(ls);
        const wp = try gpa.alloc(math.Vec2, n);
        errdefer gpa.free(wp);
        const wr = try gpa.alloc(f32, n);
        errdefer gpa.free(wr);
        const ws = try gpa.alloc(math.Vec2, n);
        errdefer gpa.free(ws);

        var pose: Skeleton2DPose = .{
            .gpa = gpa,
            .local_pos = lp,
            .local_rot = lr,
            .local_scale = ls,
            .world_pos = wp,
            .world_rot = wr,
            .world_scale = ws,
        };
        pose.resetToRest(bones);
        pose.updateWorldTransforms(bones);
        return pose;
    }

    pub fn deinit(self: *Skeleton2DPose) void {
        self.gpa.free(self.local_pos);
        self.gpa.free(self.local_rot);
        self.gpa.free(self.local_scale);
        self.gpa.free(self.world_pos);
        self.gpa.free(self.world_rot);
        self.gpa.free(self.world_scale);
    }

    pub fn resetToRest(self: *Skeleton2DPose, bones: []const Bone2D) void {
        for (bones, 0..) |b, i| {
            self.local_pos[i] = b.rest_pos;
            self.local_rot[i] = b.rest_rot;
            self.local_scale[i] = b.rest_scale;
        }
    }

    pub fn sampleClip(self: *Skeleton2DPose, bones: []const Bone2D, clip: *const CutoutClip2D, raw_t: f32) void {
        self.resetToRest(bones);
        const t = curve.wrapTime(raw_t, clip.duration_s, clip.wrap);
        for (clip.tracks.items) |*tr| {
            if (tr.bone_index >= self.local_pos.len) continue;
            const i = tr.bone_index;
            if (tr.pos_x.keys.items.len > 0) self.local_pos[i].x = tr.pos_x.evaluate(t);
            if (tr.pos_y.keys.items.len > 0) self.local_pos[i].y = tr.pos_y.evaluate(t);
            if (tr.rot.keys.items.len > 0) self.local_rot[i] = tr.rot.evaluate(t);
            if (tr.scale_x.keys.items.len > 0) self.local_scale[i].x = tr.scale_x.evaluate(t);
            if (tr.scale_y.keys.items.len > 0) self.local_scale[i].y = tr.scale_y.evaluate(t);
        }
        self.updateWorldTransforms(bones);
    }

    pub fn blendWith(self: *Skeleton2DPose, other: *const Skeleton2DPose, alpha: f32) void {
        const w = std.math.clamp(alpha, 0.0, 1.0);
        const n = @min(self.local_pos.len, other.local_pos.len);
        for (0..n) |i| {
            self.local_pos[i] = self.local_pos[i].lerp(other.local_pos[i], w);
            self.local_rot[i] = lerpAngle(self.local_rot[i], other.local_rot[i], w);
            self.local_scale[i] = self.local_scale[i].lerp(other.local_scale[i], w);
        }
    }

    pub fn updateWorldTransforms(self: *Skeleton2DPose, bones: []const Bone2D) void {
        const n = @min(bones.len, self.world_pos.len);
        var state_buf: [256]u8 = @splat(0); // 0=unvisited, 1=visiting (cycle guard), 2=done
        const heap_states: ?[]u8 = if (n > state_buf.len) self.gpa.alloc(u8, n) catch null else null;
        defer if (heap_states) |hs| self.gpa.free(hs);
        const states: []u8 = if (heap_states) |hs| blk: {
            @memset(hs, 0);
            break :blk hs;
        } else state_buf[0..@min(n, state_buf.len)];

        if (n > state_buf.len and heap_states == null) {
            // OOM fallback: bounded iterative parent walk avoids recursion/stack overflow on cycles.
            for (0..n) |i| {
                var chain: [64]usize = undefined;
                var len: usize = 0;
                var cur = i;
                var steps: usize = 0;
                while (steps < n) : (steps += 1) {
                    const p = bones[cur].parent orelse break;
                    const pi: usize = p;
                    if (pi >= n or pi == cur) break;
                    if (len < chain.len) {
                        chain[len] = pi;
                        len += 1;
                    } else break;
                    cur = pi;
                }
                var wp = self.local_pos[i];
                var wr = self.local_rot[i];
                var ws = self.local_scale[i];
                var k: usize = 0;
                while (k < len) : (k += 1) {
                    const pi = chain[k];
                    const pr = self.local_rot[pi];
                    const c = @cos(pr);
                    const s = @sin(pr);
                    const sx = wp.x * self.local_scale[pi].x;
                    const sy = wp.y * self.local_scale[pi].y;
                    wp = self.local_pos[pi].add(math.Vec2.init(sx * c - sy * s, sx * s + sy * c));
                    wr += pr;
                    ws = math.Vec2.init(ws.x * self.local_scale[pi].x, ws.y * self.local_scale[pi].y);
                }
                self.world_pos[i] = wp;
                self.world_rot[i] = wr;
                self.world_scale[i] = ws;
            }
            return;
        }

        const compute = struct {
            fn eval(pose: *Skeleton2DPose, bs: []const Bone2D, idx: usize, sts: []u8, count: usize) void {
                if (idx >= count) return;
                if (sts[idx] == 2 or sts[idx] == 1) return;
                sts[idx] = 1;
                const b = bs[idx];
                if (b.parent) |pi_u16| {
                    const pi: usize = pi_u16;
                    if (pi < count and pi != idx) {
                        eval(pose, bs, pi, sts, count);
                        const pr = pose.world_rot[pi];
                        const c = @cos(pr);
                        const s = @sin(pr);
                        const scaled = math.Vec2.init(
                            pose.local_pos[idx].x * pose.world_scale[pi].x,
                            pose.local_pos[idx].y * pose.world_scale[pi].y,
                        );
                        pose.world_pos[idx] = pose.world_pos[pi].add(math.Vec2.init(
                            scaled.x * c - scaled.y * s,
                            scaled.x * s + scaled.y * c,
                        ));
                        pose.world_rot[idx] = pr + pose.local_rot[idx];
                        pose.world_scale[idx] = math.Vec2.init(
                            pose.world_scale[pi].x * pose.local_scale[idx].x,
                            pose.world_scale[pi].y * pose.local_scale[idx].y,
                        );
                        sts[idx] = 2;
                        return;
                    }
                }
                pose.world_pos[idx] = pose.local_pos[idx];
                pose.world_rot[idx] = pose.local_rot[idx];
                pose.world_scale[idx] = pose.local_scale[idx];
                sts[idx] = 2;
            }
        }.eval;

        for (0..n) |i| {
            compute(self, bones, i, states, n);
        }
    }

    /// Analytic 2D two-bone IK solver supporting arbitrary rest-axis orientations.
    pub fn solveTwoBoneIK2D(
        self: *Skeleton2DPose,
        bones: []const Bone2D,
        root_idx: u16,
        mid_idx: u16,
        effector_idx: u16,
        target_world: math.Vec2,
        bend_sign: f32,
        weight: f32,
    ) void {
        const w = std.math.clamp(weight, 0.0, 1.0);
        if (w <= 1e-6) return;
        if (root_idx >= bones.len or mid_idx >= bones.len or effector_idx >= bones.len) return;

        self.updateWorldTransforms(bones);
        const p_root = self.world_pos[root_idx];
        const p_mid = self.world_pos[mid_idx];
        const p_eff = self.world_pos[effector_idx];

        const upper = p_mid.sub(p_root);
        const lower = p_eff.sub(p_mid);
        const l1 = @max(upper.length(), 1e-4);
        const l2 = @max(lower.length(), 1e-4);
        const to_target = target_world.sub(p_root);
        const raw_dist = to_target.length();
        if (!std.math.isFinite(raw_dist) or raw_dist < 1e-5) return;
        const min_dist = @max(@abs(l1 - l2) + 1e-4, 1e-4);
        const max_dist = @max(l1 + l2 - 1e-4, min_dist);
        const dist = std.math.clamp(raw_dist, min_dist, max_dist);

        const base_angle = std.math.atan2(to_target.y, to_target.x);
        const cos_a = std.math.clamp((l1 * l1 + dist * dist - l2 * l2) / (2.0 * l1 * dist), -1.0, 1.0);
        const cos_b = std.math.clamp((l1 * l1 + l2 * l2 - dist * dist) / (2.0 * l1 * l2), -1.0, 1.0);
        const sign_val: f32 = if (bend_sign >= 0.0) 1.0 else -1.0;

        // Rotate root by delta between current upper direction and desired upper direction
        const desired_upper_angle = base_angle - sign_val * std.math.acos(cos_a);
        const cur_upper_angle = std.math.atan2(upper.y, upper.x);
        const root_delta = wrapAngleDiff(desired_upper_angle - cur_upper_angle);
        self.local_rot[root_idx] = self.local_rot[root_idx] + root_delta * w;
        self.updateWorldTransforms(bones);

        // Rotate mid by delta between updated lower direction and desired lower direction
        const p_mid_after = self.world_pos[mid_idx];
        const p_eff_after = self.world_pos[effector_idx];
        const lower_after = p_eff_after.sub(p_mid_after);
        const desired_lower_angle = desired_upper_angle + sign_val * (std.math.pi - std.math.acos(cos_b));
        const cur_lower_angle = std.math.atan2(lower_after.y, lower_after.x);
        const mid_delta = wrapAngleDiff(desired_lower_angle - cur_lower_angle);
        self.local_rot[mid_idx] = self.local_rot[mid_idx] + mid_delta * w;
        self.updateWorldTransforms(bones);
    }
};

fn wrapAngleDiff(raw_diff: f32) f32 {
    var diff = @mod(raw_diff + std.math.pi, std.math.pi * 2.0);
    if (diff < 0.0) diff += std.math.pi * 2.0;
    return diff - std.math.pi;
}

fn lerpAngle(a: f32, b: f32, t: f32) f32 {
    return a + wrapAngleDiff(b - a) * t;
}
