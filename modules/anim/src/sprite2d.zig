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
                    try ev.append(self.gpa, .{ .frame_index = first_idx, .name = ename });
                }
            }
        }

        if (!self.playing or !std.math.isFinite(dt_s) or dt_s <= 0.0) return;
        const dur = clip.total_duration_s;
        if (dur <= 1e-6) return;

        const delta = dt_s * self.speed;
        switch (clip.wrap) {
            .clamp => {
                self.time_s = std.math.clamp(self.time_s + delta, 0.0, dur);
                const new_idx = clip.frameIndexAt(self.time_s);
                try self.emitBetween(clip, self.last_frame_idx.?, new_idx, out_events);
                self.last_frame_idx = new_idx;
                if (self.time_s >= dur) self.playing = false;
            },
            .loop => {
                var rem = delta;
                var cur = self.time_s;
                var last_idx = self.last_frame_idx.?;
                while (rem > 0.0) {
                    const space = dur - cur;
                    if (rem < space) {
                        cur += rem;
                        const new_idx = clip.frameIndexAt(cur);
                        try self.emitBetween(clip, last_idx, new_idx, out_events);
                        last_idx = new_idx;
                        rem = 0.0;
                    } else {
                        const end_idx = clip.frames.items.len - 1;
                        try self.emitBetween(clip, last_idx, end_idx, out_events);
                        rem -= space;
                        cur = 0.0;
                        last_idx = 0;
                        if (out_events) |ev| {
                            if (clip.frames.items[0].event_name) |ename| {
                                try ev.append(self.gpa, .{ .frame_index = 0, .name = ename });
                            }
                        }
                    }
                }
                self.time_s = cur;
                self.last_frame_idx = last_idx;
            },
            .ping_pong => {
                var next_t = self.time_s + delta * self.direction;
                if (next_t >= dur) {
                    next_t = dur;
                    self.direction = -1.0;
                } else if (next_t <= 0.0) {
                    next_t = 0.0;
                    self.direction = 1.0;
                }
                self.time_s = next_t;
                const new_idx = clip.frameIndexAt(next_t);
                if (new_idx != self.last_frame_idx.?) {
                    if (out_events) |ev| {
                        if (clip.frames.items[new_idx].event_name) |ename| {
                            try ev.append(self.gpa, .{ .frame_index = new_idx, .name = ename });
                        }
                    }
                    self.last_frame_idx = new_idx;
                }
            },
        }
    }

    fn emitBetween(
        self: *SpriteAnimator,
        clip: *const SpriteClip,
        from_idx: usize,
        to_idx: usize,
        out_events: ?*std.ArrayList(SpriteEvent),
    ) !void {
        const ev = out_events orelse return;
        if (to_idx <= from_idx) return;
        var i = from_idx + 1;
        while (i <= to_idx) : (i += 1) {
            if (clip.frames.items[i].event_name) |ename| {
                try ev.append(self.gpa, .{ .frame_index = i, .name = ename });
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
        for (bones, 0..) |b, i| {
            if (b.parent) |pi| {
                if (pi < i) {
                    const pr = self.world_rot[pi];
                    const c = @cos(pr);
                    const s = @sin(pr);
                    const scaled = math.Vec2.init(
                        self.local_pos[i].x * self.world_scale[pi].x,
                        self.local_pos[i].y * self.world_scale[pi].y,
                    );
                    self.world_pos[i] = self.world_pos[pi].add(math.Vec2.init(
                        scaled.x * c - scaled.y * s,
                        scaled.x * s + scaled.y * c,
                    ));
                    self.world_rot[i] = pr + self.local_rot[i];
                    self.world_scale[i] = math.Vec2.init(
                        self.world_scale[pi].x * self.local_scale[i].x,
                        self.world_scale[pi].y * self.local_scale[i].y,
                    );
                    continue;
                }
            }
            self.world_pos[i] = self.local_pos[i];
            self.world_rot[i] = self.local_rot[i];
            self.world_scale[i] = self.local_scale[i];
        }
    }

    /// Analytic 2D two-bone IK solver writing back local rotations for `root_idx` and `mid_idx`.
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

        const l1 = @max(p_mid.sub(p_root).length(), 1e-4);
        const l2 = @max(p_eff.sub(p_mid).length(), 1e-4);
        const to_target = target_world.sub(p_root);
        const raw_dist = to_target.length();
        const min_dist = @max(@abs(l1 - l2) + 1e-4, 1e-4);
        const max_dist = @max(l1 + l2 - 1e-4, min_dist);
        const dist = std.math.clamp(raw_dist, min_dist, max_dist);

        const base_angle = std.math.atan2(to_target.y, to_target.x);
        const cos_a = std.math.clamp((l1 * l1 + dist * dist - l2 * l2) / (2.0 * l1 * dist), -1.0, 1.0);
        const cos_b = std.math.clamp((l1 * l1 + l2 * l2 - dist * dist) / (2.0 * l1 * l2), -1.0, 1.0);
        const sign_val: f32 = if (bend_sign >= 0.0) 1.0 else -1.0;

        const target_root_rot = base_angle - sign_val * std.math.acos(cos_a);
        const target_mid_rot = target_root_rot + sign_val * (std.math.pi - std.math.acos(cos_b));

        const parent_root_rot: f32 = if (bones[root_idx].parent) |pi| self.world_rot[pi] else 0.0;
        const desired_local_root = target_root_rot - parent_root_rot;
        self.local_rot[root_idx] = lerpAngle(self.local_rot[root_idx], desired_local_root, w);
        self.updateWorldTransforms(bones);

        const parent_mid_rot: f32 = if (bones[mid_idx].parent) |pi| self.world_rot[pi] else 0.0;
        const desired_local_mid = target_mid_rot - parent_mid_rot;
        self.local_rot[mid_idx] = lerpAngle(self.local_rot[mid_idx], desired_local_mid, w);
        self.updateWorldTransforms(bones);
    }
};

fn lerpAngle(a: f32, b: f32, t: f32) f32 {
    var diff = @mod(b - a + std.math.pi, std.math.pi * 2.0);
    if (diff < 0.0) diff += std.math.pi * 2.0;
    diff -= std.math.pi;
    return a + diff * t;
}
