//! 3D Skeletal `AnimationGraph` state machine, 1D/2D Blend Spaces, bone masks,
//! additive pose layering, animation notify events, and root-motion extraction.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const render3d = @import("gamique_render3d");

const GltfScene = render3d.gltf.GltfScene;
const SkeletonPose = render3d.gltf.SkeletonPose;

// ---------------------------------------------------------------------------
// Bone Masks & Masked / Additive Pose Blending
// ---------------------------------------------------------------------------

pub const BoneMask = struct {
    weights: []f32,

    pub fn init(gpa: Allocator, node_count: usize, default_weight: f32) !BoneMask {
        const weights = try gpa.alloc(f32, node_count);
        @memset(weights, std.math.clamp(default_weight, 0.0, 1.0));
        return .{ .weights = weights };
    }

    pub fn deinit(self: *BoneMask, gpa: Allocator) void {
        gpa.free(self.weights);
        self.weights = &.{};
    }

    pub fn setBoneWeight(self: *BoneMask, node_index: usize, weight: f32) void {
        if (node_index < self.weights.len) {
            self.weights[node_index] = std.math.clamp(weight, 0.0, 1.0);
        }
    }

    pub fn setSubtreeWeight(self: *BoneMask, scene: *const GltfScene, root_node: usize, weight: f32) void {
        if (root_node >= scene.nodes.len or root_node >= self.weights.len) return;
        const w = std.math.clamp(weight, 0.0, 1.0);
        self.setSubtreeRecursive(scene, root_node, w, 0);
    }

    fn setSubtreeRecursive(self: *BoneMask, scene: *const GltfScene, node_idx: usize, weight: f32, depth: usize) void {
        if (node_idx >= scene.nodes.len or node_idx >= self.weights.len or depth >= scene.nodes.len) return;
        self.weights[node_idx] = weight;
        for (scene.nodes[node_idx].children) |ch| {
            self.setSubtreeRecursive(scene, ch, weight, depth + 1);
        }
    }

    pub inline fn weightAt(self: *const BoneMask, node_index: usize) f32 {
        return if (node_index < self.weights.len) self.weights[node_index] else 1.0;
    }
};

fn quatConjugate(q: math.Quat) math.Quat {
    return math.Quat.init(-q.x, -q.y, -q.z, q.w);
}

pub fn blendPosesMasked(dst: *SkeletonPose, src: *const SkeletonPose, alpha: f32, mask: ?*const BoneMask) void {
    const base_w = std.math.clamp(alpha, 0.0, 1.0);
    if (base_w <= 1e-6) return;
    const n = @min(dst.translations.len, src.translations.len);
    for (0..n) |i| {
        const mw = if (mask) |m| m.weightAt(i) else 1.0;
        const w = base_w * mw;
        if (w <= 1e-6) continue;
        dst.translations[i] = dst.translations[i].lerp(src.translations[i], w);
        dst.rotations[i] = dst.rotations[i].slerp(src.rotations[i], w).normalize();
        dst.scales[i] = dst.scales[i].lerp(src.scales[i], w);
        if (src.trs_overridden[i]) dst.trs_overridden[i] = true;
    }
}

/// Computes `out_add = pose - ref_pose` (translation delta, rotation delta, scale ratio).
pub fn makeAdditivePose(out_add: *SkeletonPose, pose: *const SkeletonPose, ref_pose: *const SkeletonPose) void {
    const n = @min(out_add.translations.len, @min(pose.translations.len, ref_pose.translations.len));
    for (0..n) |i| {
        out_add.translations[i] = pose.translations[i].sub(ref_pose.translations[i]);
        out_add.rotations[i] = pose.rotations[i].mul(quatConjugate(ref_pose.rotations[i])).normalize();
        out_add.scales[i] = math.Vec3.init(
            if (@abs(ref_pose.scales[i].x) > 1e-6) pose.scales[i].x / ref_pose.scales[i].x else 1.0,
            if (@abs(ref_pose.scales[i].y) > 1e-6) pose.scales[i].y / ref_pose.scales[i].y else 1.0,
            if (@abs(ref_pose.scales[i].z) > 1e-6) pose.scales[i].z / ref_pose.scales[i].z else 1.0,
        );
        out_add.trs_overridden[i] = pose.trs_overridden[i];
    }
}

/// Applies an additive pose delta onto `dst` weighted by `weight * mask[i]`.
pub fn applyAdditivePose(dst: *SkeletonPose, additive: *const SkeletonPose, weight: f32, mask: ?*const BoneMask) void {
    const base_w = std.math.clamp(weight, 0.0, 1.0);
    if (base_w <= 1e-6) return;
    const n = @min(dst.translations.len, additive.translations.len);
    for (0..n) |i| {
        const mw = if (mask) |m| m.weightAt(i) else 1.0;
        const w = base_w * mw;
        if (w <= 1e-6) continue;
        dst.translations[i] = dst.translations[i].add(additive.translations[i].scale(w));
        const delta_q = math.Quat.identity.slerp(additive.rotations[i], w).normalize();
        dst.rotations[i] = delta_q.mul(dst.rotations[i]).normalize();
        const add_scale = math.Vec3.one.lerp(additive.scales[i], w);
        dst.scales[i] = math.Vec3.init(
            dst.scales[i].x * add_scale.x,
            dst.scales[i].y * add_scale.y,
            dst.scales[i].z * add_scale.z,
        );
        if (additive.trs_overridden[i]) dst.trs_overridden[i] = true;
    }
}

// ---------------------------------------------------------------------------
// Root-Motion Extraction
// ---------------------------------------------------------------------------

pub const RootMotionConfig = struct {
    root_node: usize = 0,
    extract_translation_xz: bool = true,
    extract_translation_y: bool = false,
    extract_rotation_y: bool = true,
    zero_pose_root_motion: bool = true,
};

pub const RootMotionDelta = struct {
    delta_translation: math.Vec3 = math.Vec3.zero,
    delta_rotation: math.Quat = math.Quat.identity,

    pub fn add(self: RootMotionDelta, other: RootMotionDelta) RootMotionDelta {
        return .{
            .delta_translation = self.delta_translation.add(other.delta_translation),
            .delta_rotation = other.delta_rotation.mul(self.delta_rotation).normalize(),
        };
    }
};

fn sampleNodeLocalTRS(
    pose: *SkeletonPose,
    scene: *const GltfScene,
    clip_index: usize,
    time_s: f32,
    node_idx: usize,
) struct { t: math.Vec3, r: math.Quat } {
    pose.resetToBindPose(scene);
    pose.sampleClip(scene, clip_index, time_s, false);
    if (node_idx < pose.translations.len) {
        return .{ .t = pose.translations[node_idx], .r = pose.rotations[node_idx] };
    }
    return .{ .t = math.Vec3.zero, .r = math.Quat.identity };
}

fn filterRootDelta(raw_dt: math.Vec3, raw_dr: math.Quat, cfg: RootMotionConfig) RootMotionDelta {
    var dt = math.Vec3.zero;
    if (cfg.extract_translation_xz) {
        dt.x = raw_dt.x;
        dt.z = raw_dt.z;
    }
    if (cfg.extract_translation_y) {
        dt.y = raw_dt.y;
    }
    var dr = math.Quat.identity;
    if (cfg.extract_rotation_y) {
        // Project rotation onto Y twist axis
        const fwd = raw_dr.rotateVec3(math.Vec3.unit_z);
        const yaw = std.math.atan2(fwd.x, fwd.z);
        dr = math.Quat.fromAxisAngle(math.Vec3.unit_y, yaw);
    }
    return .{ .delta_translation = dt, .delta_rotation = dr };
}

pub fn extractRootMotion(
    scratch_pose: *SkeletonPose,
    scene: *const GltfScene,
    clip_index: usize,
    prev_time_s: f32,
    curr_time_s: f32,
    looping: bool,
    cfg: RootMotionConfig,
) RootMotionDelta {
    if (clip_index >= scene.animations.len or cfg.root_node >= scene.nodes.len) return .{};
    const clip = scene.animations[clip_index];
    const dur = clip.duration;
    if (dur <= 1e-6 or curr_time_s == prev_time_s) return .{};

    if (!looping or curr_time_s >= prev_time_s) {
        const a = sampleNodeLocalTRS(scratch_pose, scene, clip_index, std.math.clamp(prev_time_s, 0.0, dur), cfg.root_node);
        const b = sampleNodeLocalTRS(scratch_pose, scene, clip_index, std.math.clamp(curr_time_s, 0.0, dur), cfg.root_node);
        return filterRootDelta(b.t.sub(a.t), b.r.mul(quatConjugate(a.r)).normalize(), cfg);
    }

    // Looped wrap-around: [prev_time, dur] + [0, curr_time]
    const p_prev = sampleNodeLocalTRS(scratch_pose, scene, clip_index, std.math.clamp(prev_time_s, 0.0, dur), cfg.root_node);
    const p_end = sampleNodeLocalTRS(scratch_pose, scene, clip_index, dur, cfg.root_node);
    const p_start = sampleNodeLocalTRS(scratch_pose, scene, clip_index, 0.0, cfg.root_node);
    const p_curr = sampleNodeLocalTRS(scratch_pose, scene, clip_index, std.math.clamp(curr_time_s, 0.0, dur), cfg.root_node);

    const d1 = filterRootDelta(p_end.t.sub(p_prev.t), p_end.r.mul(quatConjugate(p_prev.r)).normalize(), cfg);
    const d2 = filterRootDelta(p_curr.t.sub(p_start.t), p_curr.r.mul(quatConjugate(p_start.r)).normalize(), cfg);
    return d1.add(d2);
}

pub fn zeroPoseRootMotion(pose: *SkeletonPose, scene: *const GltfScene, cfg: RootMotionConfig) void {
    if (!cfg.zero_pose_root_motion or cfg.root_node >= scene.nodes.len or cfg.root_node >= pose.translations.len) return;
    const bind_t = scene.nodes[cfg.root_node].translation;
    if (cfg.extract_translation_xz) {
        pose.translations[cfg.root_node].x = bind_t.x;
        pose.translations[cfg.root_node].z = bind_t.z;
    }
    if (cfg.extract_translation_y) {
        pose.translations[cfg.root_node].y = bind_t.y;
    }
    if (cfg.extract_rotation_y) {
        const bind_r = scene.nodes[cfg.root_node].rotation;
        const bind_fwd = bind_r.rotateVec3(math.Vec3.unit_z);
        const bind_yaw = std.math.atan2(bind_fwd.x, bind_fwd.z);
        const cur_fwd = pose.rotations[cfg.root_node].rotateVec3(math.Vec3.unit_z);
        const cur_yaw = std.math.atan2(cur_fwd.x, cur_fwd.z);
        const inv_delta_yaw = math.Quat.fromAxisAngle(math.Vec3.unit_y, -(cur_yaw - bind_yaw));
        pose.rotations[cfg.root_node] = inv_delta_yaw.mul(pose.rotations[cfg.root_node]).normalize();
    }
}

// ---------------------------------------------------------------------------
// 1D & 2D Blend Spaces
// ---------------------------------------------------------------------------

pub const BlendSample1D = struct {
    position: f32,
    clip_index: usize,
    speed: f32 = 1.0,
};

pub const BlendSpace1D = struct {
    samples: std.ArrayList(BlendSample1D) = .empty,

    pub fn deinit(self: *BlendSpace1D, gpa: Allocator) void {
        self.samples.deinit(gpa);
    }

    pub fn addSample(self: *BlendSpace1D, gpa: Allocator, sample: BlendSample1D) !void {
        var idx: usize = self.samples.items.len;
        for (self.samples.items, 0..) |s, i| {
            if (sample.position < s.position) {
                idx = i;
                break;
            }
        }
        try self.samples.insert(gpa, idx, sample);
    }

    pub fn evaluate(
        self: *const BlendSpace1D,
        scene: *const GltfScene,
        out_pose: *SkeletonPose,
        scratch_pose: *SkeletonPose,
        param: f32,
        phase_normalized: f32,
        looping: bool,
    ) void {
        const items = self.samples.items;
        if (items.len == 0) {
            out_pose.resetToBindPose(scene);
            return;
        }
        const phase = if (looping) @mod(phase_normalized, 1.0) else std.math.clamp(phase_normalized, 0.0, 1.0);

        if (items.len == 1 or param <= items[0].position) {
            const s = items[0];
            const dur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
            out_pose.resetToBindPose(scene);
            out_pose.sampleClip(scene, s.clip_index, phase * dur, looping);
            return;
        }
        if (param >= items[items.len - 1].position) {
            const s = items[items.len - 1];
            const dur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
            out_pose.resetToBindPose(scene);
            out_pose.sampleClip(scene, s.clip_index, phase * dur, looping);
            return;
        }

        var lo: usize = 0;
        while (lo + 1 < items.len and items[lo + 1].position < param) : (lo += 1) {}
        const a = items[lo];
        const b = items[lo + 1];
        const span = b.position - a.position;
        const w = if (span > 1e-6) std.math.clamp((param - a.position) / span, 0.0, 1.0) else 0.0;

        const dur_a = if (a.clip_index < scene.animations.len) scene.animations[a.clip_index].duration else 0.0;
        const dur_b = if (b.clip_index < scene.animations.len) scene.animations[b.clip_index].duration else 0.0;

        out_pose.resetToBindPose(scene);
        out_pose.sampleClip(scene, a.clip_index, phase * dur_a, looping);

        scratch_pose.resetToBindPose(scene);
        scratch_pose.sampleClip(scene, b.clip_index, phase * dur_b, looping);
        out_pose.blendWith(scratch_pose, w);
    }

    pub fn blendedDuration(self: *const BlendSpace1D, scene: *const GltfScene, param: f32) f32 {
        const items = self.samples.items;
        if (items.len == 0) return 0.0;
        if (items.len == 1 or param <= items[0].position) {
            const s = items[0];
            const dur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
            return if (s.speed > 1e-4) dur / s.speed else dur;
        }
        if (param >= items[items.len - 1].position) {
            const s = items[items.len - 1];
            const dur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
            return if (s.speed > 1e-4) dur / s.speed else dur;
        }
        var lo: usize = 0;
        while (lo + 1 < items.len and items[lo + 1].position < param) : (lo += 1) {}
        const a = items[lo];
        const b = items[lo + 1];
        const span = b.position - a.position;
        const w = if (span > 1e-6) std.math.clamp((param - a.position) / span, 0.0, 1.0) else 0.0;
        const da = if (a.clip_index < scene.animations.len and a.speed > 1e-4) scene.animations[a.clip_index].duration / a.speed else 0.0;
        const db = if (b.clip_index < scene.animations.len and b.speed > 1e-4) scene.animations[b.clip_index].duration / b.speed else 0.0;
        return da + (db - da) * w;
    }
};

pub const BlendSample2D = struct {
    position: math.Vec2,
    clip_index: usize,
    speed: f32 = 1.0,
};

pub const BlendSpace2D = struct {
    samples: std.ArrayList(BlendSample2D) = .empty,

    pub fn deinit(self: *BlendSpace2D, gpa: Allocator) void {
        self.samples.deinit(gpa);
    }

    pub fn addSample(self: *BlendSpace2D, gpa: Allocator, sample: BlendSample2D) !void {
        try self.samples.append(gpa, sample);
    }

    /// Computes normalized inverse-distance-squared weights summing to 1.0.
    pub fn computeWeights(self: *const BlendSpace2D, param: math.Vec2, out_weights: []f32) usize {
        const count = @min(self.samples.items.len, out_weights.len);
        if (count == 0) return 0;

        var total: f32 = 0.0;
        for (self.samples.items[0..count], 0..) |s, i| {
            const d_sq = param.sub(s.position).lengthSq();
            if (d_sq < 1e-8) {
                @memset(out_weights[0..count], 0.0);
                out_weights[i] = 1.0;
                return count;
            }
            const w = 1.0 / d_sq;
            out_weights[i] = w;
            total += w;
        }
        if (total > 1e-8) {
            const inv = 1.0 / total;
            for (out_weights[0..count]) |*w| w.* *= inv;
        }
        return count;
    }

    pub fn evaluate(
        self: *const BlendSpace2D,
        scene: *const GltfScene,
        out_pose: *SkeletonPose,
        scratch_pose: *SkeletonPose,
        param: math.Vec2,
        phase_normalized: f32,
        looping: bool,
    ) void {
        const items = self.samples.items;
        if (items.len == 0) {
            out_pose.resetToBindPose(scene);
            return;
        }
        var weights_buf: [32]f32 = undefined;
        const count = self.computeWeights(param, &weights_buf);
        const phase = if (looping) @mod(phase_normalized, 1.0) else std.math.clamp(phase_normalized, 0.0, 1.0);

        var accum_w: f32 = 0.0;
        var initialized = false;
        for (items[0..count], 0..) |s, i| {
            const wi = weights_buf[i];
            if (wi <= 1e-4) continue;
            const dur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
            if (!initialized) {
                out_pose.resetToBindPose(scene);
                out_pose.sampleClip(scene, s.clip_index, phase * dur, looping);
                accum_w = wi;
                initialized = true;
            } else {
                scratch_pose.resetToBindPose(scene);
                scratch_pose.sampleClip(scene, s.clip_index, phase * dur, looping);
                accum_w += wi;
                out_pose.blendWith(scratch_pose, wi / accum_w);
            }
        }
        if (!initialized) out_pose.resetToBindPose(scene);
    }

    pub fn blendedDuration(self: *const BlendSpace2D, scene: *const GltfScene, param: math.Vec2) f32 {
        var weights_buf: [32]f32 = undefined;
        const count = self.computeWeights(param, &weights_buf);
        if (count == 0) return 0.0;
        var dur: f32 = 0.0;
        for (self.samples.items[0..count], 0..) |s, i| {
            if (s.clip_index < scene.animations.len and s.speed > 1e-4) {
                dur += (scene.animations[s.clip_index].duration / s.speed) * weights_buf[i];
            }
        }
        return dur;
    }
};

// ---------------------------------------------------------------------------
// Animation Graph State Machine
// ---------------------------------------------------------------------------

pub const AnimNotify = struct {
    time_normalized: f32,
    name: []const u8,
    tag: u32 = 0,
    payload_f32: f32 = 0.0,
    layer_index: usize = 0,
    state_index: usize = 0,
};

pub const ParamKind = enum(u8) {
    float = 0,
    int = 1,
    boolean = 2,
    trigger = 3,
};

pub const ParamValue = union(ParamKind) {
    float: f32,
    int: i32,
    boolean: bool,
    trigger: bool,
};

pub const ParamDesc = struct {
    name: []u8,
    default_value: ParamValue,
};

pub const CompareOp = enum(u8) {
    eq,
    ne,
    gt,
    ge,
    lt,
    le,
    is_true,
    is_false,
};

pub const Condition = struct {
    param_index: usize,
    op: CompareOp,
    float_threshold: f32 = 0.0,
    int_threshold: i32 = 0,

    pub fn evaluate(self: Condition, val: ParamValue) bool {
        return switch (val) {
            .float => |f| switch (self.op) {
                .eq => @abs(f - self.float_threshold) <= 1e-5,
                .ne => @abs(f - self.float_threshold) > 1e-5,
                .gt => f > self.float_threshold,
                .ge => f >= self.float_threshold,
                .lt => f < self.float_threshold,
                .le => f <= self.float_threshold,
                .is_true => f != 0.0,
                .is_false => f == 0.0,
            },
            .int => |iv| switch (self.op) {
                .eq => iv == self.int_threshold,
                .ne => iv != self.int_threshold,
                .gt => iv > self.int_threshold,
                .ge => iv >= self.int_threshold,
                .lt => iv < self.int_threshold,
                .le => iv <= self.int_threshold,
                .is_true => iv != 0,
                .is_false => iv == 0,
            },
            .boolean, .trigger => |b| switch (self.op) {
                .is_true, .eq => b,
                .is_false, .ne => !b,
                else => b,
            },
        };
    }
};

pub const StateSource = union(enum) {
    clip: usize,
    blend_space_1d: usize,
    blend_space_2d: usize,
};

pub const StateNode = struct {
    name: []u8,
    source: StateSource,
    param_x: ?usize = null, // for blend_space_1d / 2d
    param_y: ?usize = null, // for blend_space_2d
    speed: f32 = 1.0,
    looping: bool = true,
    notifies: std.ArrayList(AnimNotify) = .empty,
    owned_notify_names: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *StateNode, gpa: Allocator) void {
        gpa.free(self.name);
        self.notifies.deinit(gpa);
        for (self.owned_notify_names.items) |s| gpa.free(s);
        self.owned_notify_names.deinit(gpa);
    }

    pub fn addNotify(self: *StateNode, gpa: Allocator, time_normalized: f32, name: []const u8, tag: u32, payload_f32: f32) !void {
        try self.owned_notify_names.ensureUnusedCapacity(gpa, 1);
        try self.notifies.ensureUnusedCapacity(gpa, 1);
        const owned = try gpa.dupe(u8, name);
        self.owned_notify_names.appendAssumeCapacity(owned);
        self.notifies.appendAssumeCapacity(.{
            .time_normalized = std.math.clamp(time_normalized, 0.0, 1.0),
            .name = owned,
            .tag = tag,
            .payload_f32 = payload_f32,
        });
    }
};

pub const Transition = struct {
    from_state: ?usize = null, // null = AnyState
    to_state: usize,
    duration_s: f32 = 0.2,
    has_exit_time: bool = false,
    exit_time_normalized: f32 = 0.9,
    can_interrupt: bool = true,
    conditions: std.ArrayList(Condition) = .empty,

    pub fn deinit(self: *Transition, gpa: Allocator) void {
        self.conditions.deinit(gpa);
    }

    pub fn addCondition(self: *Transition, gpa: Allocator, cond: Condition) !void {
        try self.conditions.append(gpa, cond);
    }
};

pub const LayerBlendMode = enum(u8) {
    override = 0,
    additive = 1,
};

pub const AnimLayerDesc = struct {
    name: []u8,
    blend_mode: LayerBlendMode = .override,
    weight: f32 = 1.0,
    mask: ?BoneMask = null,
    states: std.ArrayList(StateNode) = .empty,
    transitions: std.ArrayList(Transition) = .empty,
    default_state: usize = 0,

    pub fn deinit(self: *AnimLayerDesc, gpa: Allocator) void {
        gpa.free(self.name);
        if (self.mask) |*m| m.deinit(gpa);
        for (self.states.items) |*s| s.deinit(gpa);
        self.states.deinit(gpa);
        for (self.transitions.items) |*t| t.deinit(gpa);
        self.transitions.deinit(gpa);
    }

    pub fn addState(self: *AnimLayerDesc, gpa: Allocator, name: []const u8, source: StateSource, speed: f32, looping: bool) !usize {
        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        const idx = self.states.items.len;
        try self.states.append(gpa, .{
            .name = owned,
            .source = source,
            .speed = speed,
            .looping = looping,
        });
        return idx;
    }

    pub fn addTransition(self: *AnimLayerDesc, gpa: Allocator, from_state: ?usize, to_state: usize, duration_s: f32) !*Transition {
        try self.transitions.append(gpa, .{
            .from_state = from_state,
            .to_state = to_state,
            .duration_s = @max(duration_s, 0.0),
        });
        return &self.transitions.items[self.transitions.items.len - 1];
    }
};

pub const AnimationGraph = struct {
    gpa: Allocator,
    params: std.ArrayList(ParamDesc) = .empty,
    blend_spaces_1d: std.ArrayList(BlendSpace1D) = .empty,
    blend_spaces_2d: std.ArrayList(BlendSpace2D) = .empty,
    layers: std.ArrayList(AnimLayerDesc) = .empty,
    root_motion: ?RootMotionConfig = null,

    pub fn init(gpa: Allocator) AnimationGraph {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *AnimationGraph) void {
        for (self.params.items) |p| self.gpa.free(p.name);
        self.params.deinit(self.gpa);
        for (self.blend_spaces_1d.items) |*bs| bs.deinit(self.gpa);
        self.blend_spaces_1d.deinit(self.gpa);
        for (self.blend_spaces_2d.items) |*bs| bs.deinit(self.gpa);
        self.blend_spaces_2d.deinit(self.gpa);
        for (self.layers.items) |*l| l.deinit(self.gpa);
        self.layers.deinit(self.gpa);
    }

    pub fn addParam(self: *AnimationGraph, name: []const u8, default_val: ParamValue) !usize {
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        const idx = self.params.items.len;
        try self.params.append(self.gpa, .{ .name = owned, .default_value = default_val });
        return idx;
    }

    pub fn findParam(self: *const AnimationGraph, name: []const u8) ?usize {
        for (self.params.items, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) return i;
        }
        return null;
    }

    pub fn addBlendSpace1D(self: *AnimationGraph, bs: BlendSpace1D) !usize {
        const idx = self.blend_spaces_1d.items.len;
        try self.blend_spaces_1d.append(self.gpa, bs);
        return idx;
    }

    pub fn addBlendSpace2D(self: *AnimationGraph, bs: BlendSpace2D) !usize {
        const idx = self.blend_spaces_2d.items.len;
        try self.blend_spaces_2d.append(self.gpa, bs);
        return idx;
    }

    pub fn addLayer(self: *AnimationGraph, name: []const u8, blend_mode: LayerBlendMode, weight: f32, mask: ?BoneMask) !*AnimLayerDesc {
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try self.layers.append(self.gpa, .{
            .name = owned,
            .blend_mode = blend_mode,
            .weight = std.math.clamp(weight, 0.0, 1.0),
            .mask = mask,
        });
        return &self.layers.items[self.layers.items.len - 1];
    }
};

const LayerRuntime = struct {
    current_state: usize = 0,
    state_time_s: f32 = 0.0,
    prev_state: ?usize = null,
    prev_time_s: f32 = 0.0,
    blend_elapsed_s: f32 = 0.0,
    blend_duration_s: f32 = 0.0,
    weight: f32 = 1.0,
    first_frame_in_state: bool = true,
    use_snapshot_pose: bool = false,
};

pub const AnimationGraphInstance = struct {
    gpa: Allocator,
    graph: *const AnimationGraph,
    params: []ParamValue,
    layers: []LayerRuntime,
    pose_a: SkeletonPose,
    pose_b: SkeletonPose,
    pose_scratch: SkeletonPose,
    pose_blend_from: SkeletonPose,
    ref_pose: SkeletonPose,
    additive_pose: SkeletonPose,
    last_root_motion: RootMotionDelta = .{},

    pub fn init(gpa: Allocator, graph: *const AnimationGraph, scene: *const GltfScene) !AnimationGraphInstance {
        const params = try gpa.alloc(ParamValue, graph.params.items.len);
        errdefer gpa.free(params);
        for (graph.params.items, 0..) |p, i| params[i] = p.default_value;

        const layers = try gpa.alloc(LayerRuntime, graph.layers.items.len);
        errdefer gpa.free(layers);
        for (graph.layers.items, 0..) |l, i| {
            layers[i] = .{
                .current_state = l.default_state,
                .weight = l.weight,
            };
        }

        var pose_a = try SkeletonPose.init(gpa, scene);
        errdefer pose_a.deinit();
        var pose_b = try SkeletonPose.init(gpa, scene);
        errdefer pose_b.deinit();
        var pose_scratch = try SkeletonPose.init(gpa, scene);
        errdefer pose_scratch.deinit();
        var pose_blend_from = try SkeletonPose.init(gpa, scene);
        errdefer pose_blend_from.deinit();
        var ref_pose = try SkeletonPose.init(gpa, scene);
        errdefer ref_pose.deinit();
        var additive_pose = try SkeletonPose.init(gpa, scene);
        errdefer additive_pose.deinit();

        return .{
            .gpa = gpa,
            .graph = graph,
            .params = params,
            .layers = layers,
            .pose_a = pose_a,
            .pose_b = pose_b,
            .pose_scratch = pose_scratch,
            .pose_blend_from = pose_blend_from,
            .ref_pose = ref_pose,
            .additive_pose = additive_pose,
        };
    }

    pub fn deinit(self: *AnimationGraphInstance) void {
        self.pose_a.deinit();
        self.pose_b.deinit();
        self.pose_scratch.deinit();
        self.pose_blend_from.deinit();
        self.ref_pose.deinit();
        self.additive_pose.deinit();
        self.gpa.free(self.layers);
        self.gpa.free(self.params);
    }

    pub fn setFloat(self: *AnimationGraphInstance, name: []const u8, v: f32) void {
        if (self.graph.findParam(name)) |idx| self.params[idx] = .{ .float = v };
    }

    pub fn setInt(self: *AnimationGraphInstance, name: []const u8, v: i32) void {
        if (self.graph.findParam(name)) |idx| self.params[idx] = .{ .int = v };
    }

    pub fn setBool(self: *AnimationGraphInstance, name: []const u8, v: bool) void {
        if (self.graph.findParam(name)) |idx| self.params[idx] = .{ .boolean = v };
    }

    pub fn setTrigger(self: *AnimationGraphInstance, name: []const u8) void {
        if (self.graph.findParam(name)) |idx| self.params[idx] = .{ .trigger = true };
    }

    pub fn setLayerWeight(self: *AnimationGraphInstance, layer_index: usize, weight: f32) void {
        if (layer_index < self.layers.len) {
            self.layers[layer_index].weight = std.math.clamp(weight, 0.0, 1.0);
        }
    }

    pub fn currentState(self: *const AnimationGraphInstance, layer_index: usize) ?usize {
        if (layer_index >= self.layers.len) return null;
        return self.layers[layer_index].current_state;
    }

    pub fn isTransitioning(self: *const AnimationGraphInstance, layer_index: usize) bool {
        if (layer_index >= self.layers.len) return false;
        return self.layers[layer_index].prev_state != null;
    }

    fn getFloatParam(self: *const AnimationGraphInstance, idx: ?usize) f32 {
        const i = idx orelse return 0.0;
        if (i >= self.params.len) return 0.0;
        return switch (self.params[i]) {
            .float => |f| f,
            .int => |iv| @floatFromInt(iv),
            .boolean, .trigger => |b| if (b) 1.0 else 0.0,
        };
    }

    fn stateDuration(self: *const AnimationGraphInstance, scene: *const GltfScene, st: *const StateNode) f32 {
        const base: f32 = switch (st.source) {
            .clip => |ci| if (ci < scene.animations.len) scene.animations[ci].duration else 0.0,
            .blend_space_1d => |bi| if (bi < self.graph.blend_spaces_1d.items.len)
                self.graph.blend_spaces_1d.items[bi].blendedDuration(scene, self.getFloatParam(st.param_x))
            else
                0.0,
            .blend_space_2d => |bi| if (bi < self.graph.blend_spaces_2d.items.len)
                self.graph.blend_spaces_2d.items[bi].blendedDuration(
                    scene,
                    math.Vec2.init(self.getFloatParam(st.param_x), self.getFloatParam(st.param_y)),
                )
            else
                0.0,
        };
        return if (st.speed > 1e-4) base / st.speed else base;
    }

    fn sampleState(
        self: *AnimationGraphInstance,
        scene: *const GltfScene,
        st: *const StateNode,
        time_s: f32,
        out_pose: *SkeletonPose,
    ) void {
        const dur = self.stateDuration(scene, st);
        const phase = if (dur > 1e-6) time_s / dur else 0.0;
        switch (st.source) {
            .clip => |ci| {
                out_pose.resetToBindPose(scene);
                out_pose.sampleClip(scene, ci, time_s * st.speed, st.looping);
            },
            .blend_space_1d => |bi| {
                if (bi < self.graph.blend_spaces_1d.items.len) {
                    self.graph.blend_spaces_1d.items[bi].evaluate(
                        scene,
                        out_pose,
                        &self.pose_scratch,
                        self.getFloatParam(st.param_x),
                        phase,
                        st.looping,
                    );
                } else {
                    out_pose.resetToBindPose(scene);
                }
            },
            .blend_space_2d => |bi| {
                if (bi < self.graph.blend_spaces_2d.items.len) {
                    self.graph.blend_spaces_2d.items[bi].evaluate(
                        scene,
                        out_pose,
                        &self.pose_scratch,
                        math.Vec2.init(self.getFloatParam(st.param_x), self.getFloatParam(st.param_y)),
                        phase,
                        st.looping,
                    );
                } else {
                    out_pose.resetToBindPose(scene);
                }
            },
        }
    }

    fn emitNotifies(
        out_gpa: Allocator,
        layer_idx: usize,
        state_idx: usize,
        st: *const StateNode,
        prev_norm: f32,
        curr_norm: f32,
        wrapped: bool,
        inclusive_start: bool,
        out_notifies: ?*std.ArrayList(AnimNotify),
    ) !void {
        const list = out_notifies orelse return;
        for (st.notifies.items) |n| {
            const fired = if (!wrapped) blk: {
                const after_start = if (inclusive_start) n.time_normalized >= prev_norm else n.time_normalized > prev_norm;
                break :blk (after_start and n.time_normalized <= curr_norm);
            } else (n.time_normalized > prev_norm or n.time_normalized <= curr_norm);
            if (fired) {
                var ev = n;
                ev.layer_index = layer_idx;
                ev.state_index = state_idx;
                try list.append(out_gpa, ev);
            }
        }
    }

    fn extractStateRootMotion(
        self: *AnimationGraphInstance,
        scene: *const GltfScene,
        st: *const StateNode,
        prev_t: f32,
        next_t: f32,
        rm_cfg: RootMotionConfig,
    ) RootMotionDelta {
        switch (st.source) {
            .clip => |ci| {
                return extractRootMotion(&self.pose_scratch, scene, ci, prev_t * st.speed, next_t * st.speed, st.looping, rm_cfg);
            },
            .blend_space_1d => |bs_idx| {
                if (bs_idx >= self.graph.blend_spaces_1d.items.len) return .{};
                const bs = &self.graph.blend_spaces_1d.items[bs_idx];
                const items = bs.samples.items;
                if (items.len == 0) return .{};
                const param = self.getFloatParam(st.param_x);
                const dur = @max(self.stateDuration(scene, st), 1e-6);
                const p0 = if (st.looping) @mod(prev_t / dur, 1.0) else std.math.clamp(prev_t / dur, 0.0, 1.0);
                const p1 = if (st.looping) @mod(next_t / dur, 1.0) else std.math.clamp(next_t / dur, 0.0, 1.0);
                if (items.len == 1 or param <= items[0].position) {
                    const s = items[0];
                    const cdur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
                    return extractRootMotion(&self.pose_scratch, scene, s.clip_index, p0 * cdur, p1 * cdur, st.looping, rm_cfg);
                }
                if (param >= items[items.len - 1].position) {
                    const s = items[items.len - 1];
                    const cdur = if (s.clip_index < scene.animations.len) scene.animations[s.clip_index].duration else 0.0;
                    return extractRootMotion(&self.pose_scratch, scene, s.clip_index, p0 * cdur, p1 * cdur, st.looping, rm_cfg);
                }
                var lo: usize = 0;
                while (lo + 1 < items.len and items[lo + 1].position < param) : (lo += 1) {}
                const a = items[lo];
                const b = items[lo + 1];
                const span = b.position - a.position;
                const w = if (span > 1e-6) std.math.clamp((param - a.position) / span, 0.0, 1.0) else 0.0;
                const da = if (a.clip_index < scene.animations.len) scene.animations[a.clip_index].duration else 0.0;
                const db = if (b.clip_index < scene.animations.len) scene.animations[b.clip_index].duration else 0.0;
                const rma = extractRootMotion(&self.pose_scratch, scene, a.clip_index, p0 * da, p1 * da, st.looping, rm_cfg);
                const rmb = extractRootMotion(&self.pose_scratch, scene, b.clip_index, p0 * db, p1 * db, st.looping, rm_cfg);
                return .{
                    .delta_translation = rma.delta_translation.lerp(rmb.delta_translation, w),
                    .delta_rotation = rma.delta_rotation.slerp(rmb.delta_rotation, w).normalize(),
                };
            },
            .blend_space_2d => |bs_idx| {
                if (bs_idx >= self.graph.blend_spaces_2d.items.len) return .{};
                const bs = &self.graph.blend_spaces_2d.items[bs_idx];
                var weights_buf: [32]f32 = undefined;
                const count = bs.computeWeights(math.Vec2.init(self.getFloatParam(st.param_x), self.getFloatParam(st.param_y)), &weights_buf);
                if (count == 0) return .{};
                const dur = @max(self.stateDuration(scene, st), 1e-6);
                const p0 = if (st.looping) @mod(prev_t / dur, 1.0) else std.math.clamp(prev_t / dur, 0.0, 1.0);
                const p1 = if (st.looping) @mod(next_t / dur, 1.0) else std.math.clamp(next_t / dur, 0.0, 1.0);
                var sum_t = math.Vec3.zero;
                var accum_r = math.Quat.identity;
                var accum_w: f32 = 0.0;
                for (bs.samples.items[0..count], 0..) |s, i| {
                    const wi = weights_buf[i];
                    if (wi <= 1e-4 or s.clip_index >= scene.animations.len) continue;
                    const cdur = scene.animations[s.clip_index].duration;
                    const rm = extractRootMotion(&self.pose_scratch, scene, s.clip_index, p0 * cdur, p1 * cdur, st.looping, rm_cfg);
                    sum_t = sum_t.add(rm.delta_translation.scale(wi));
                    if (accum_w <= 1e-6) {
                        accum_r = rm.delta_rotation;
                    } else {
                        accum_r = accum_r.slerp(rm.delta_rotation, wi / (accum_w + wi)).normalize();
                    }
                    accum_w += wi;
                }
                return .{ .delta_translation = sum_t, .delta_rotation = accum_r };
            },
        }
    }

    /// Advances all graph layers, resolves transitions, emits notifies, extracts root motion,
    /// and writes the composed final pose into `out_pose`.
    /// `out_gpa` must be the allocator owning `out_notifies` (if provided).
    pub fn update(
        self: *AnimationGraphInstance,
        out_gpa: Allocator,
        scene: *const GltfScene,
        dt_s: f32,
        out_pose: *SkeletonPose,
        out_notifies: ?*std.ArrayList(AnimNotify),
    ) !RootMotionDelta {
        const dt = if (std.math.isFinite(dt_s) and dt_s > 0.0) dt_s else 0.0;
        self.last_root_motion = .{};
        out_pose.resetToBindPose(scene);
        self.ref_pose.resetToBindPose(scene);

        for (self.graph.layers.items, 0..) |*layer_desc, li| {
            if (layer_desc.states.items.len == 0) continue;
            var lr = &self.layers[li];
            if (lr.current_state >= layer_desc.states.items.len) lr.current_state = 0;

            const cur_st = &layer_desc.states.items[lr.current_state];
            const dur = self.stateDuration(scene, cur_st);
            const prev_t = lr.state_time_s;
            const prev_norm = if (dur > 1e-6) std.math.clamp(prev_t / dur, 0.0, 1.0) else 0.0;

            const raw_next_t = prev_t + dt;
            const raw_norm = if (dur > 1e-6) raw_next_t / dur else 0.0;
            var next_t = raw_next_t;
            var wrapped = false;
            if (dur > 1e-6) {
                if (cur_st.looping) {
                    if (next_t >= dur) {
                        wrapped = true;
                        next_t = @mod(next_t, dur);
                    }
                } else {
                    next_t = std.math.clamp(next_t, 0.0, dur);
                }
            } else {
                next_t = 0.0;
            }
            const curr_norm = if (dur > 1e-6) std.math.clamp(next_t / dur, 0.0, 1.0) else 0.0;
            lr.state_time_s = next_t;

            // Root motion extraction on base layer (clip + 1D/2D blend spaces)
            if (li == 0) {
                if (self.graph.root_motion) |rm_cfg| {
                    self.last_root_motion = self.extractStateRootMotion(scene, cur_st, prev_t, next_t, rm_cfg);
                }
            }

            try emitNotifies(out_gpa, li, lr.current_state, cur_st, prev_norm, curr_norm, wrapped, lr.first_frame_in_state, out_notifies);
            lr.first_frame_in_state = false;

            // Evaluate transitions (respect can_interrupt & pre-wrap exit_time on looping states)
            var transitioned_this_frame = false;
            for (layer_desc.transitions.items) |*tr| {
                if (tr.to_state >= layer_desc.states.items.len or tr.to_state == lr.current_state) continue;
                if (tr.from_state) |fs| {
                    if (fs != lr.current_state) continue;
                }
                if (lr.prev_state != null and !tr.can_interrupt) continue;
                if (tr.has_exit_time and raw_norm < tr.exit_time_normalized) continue;

                var all_ok = true;
                for (tr.conditions.items) |c| {
                    if (c.param_index >= self.params.len or !c.evaluate(self.params[c.param_index])) {
                        all_ok = false;
                        break;
                    }
                }
                if (!all_ok) continue;

                // Consume trigger params used by this transition
                for (tr.conditions.items) |c| {
                    if (c.param_index < self.params.len and self.params[c.param_index] == .trigger) {
                        self.params[c.param_index] = .{ .trigger = false };
                    }
                }

                if (tr.duration_s > 1e-4) {
                    if (lr.prev_state) |old_ps| {
                        // Interrupting an active cross-fade: snapshot current blended pose to prevent popping.
                        if (old_ps < layer_desc.states.items.len) {
                            const alpha = if (lr.blend_duration_s > 1e-6)
                                std.math.clamp(lr.blend_elapsed_s / lr.blend_duration_s, 0.0, 1.0)
                            else
                                1.0;
                            const smooth = alpha * alpha * (3.0 - 2.0 * alpha);
                            self.sampleState(scene, cur_st, lr.state_time_s, &self.pose_a);
                            if (lr.use_snapshot_pose) {
                                @memcpy(self.pose_b.translations, self.pose_blend_from.translations);
                                @memcpy(self.pose_b.rotations, self.pose_blend_from.rotations);
                                @memcpy(self.pose_b.scales, self.pose_blend_from.scales);
                                @memcpy(self.pose_b.trs_overridden, self.pose_blend_from.trs_overridden);
                            } else {
                                self.sampleState(scene, &layer_desc.states.items[old_ps], lr.prev_time_s, &self.pose_b);
                            }
                            self.pose_b.blendWith(&self.pose_a, smooth);
                            @memcpy(self.pose_blend_from.translations, self.pose_b.translations);
                            @memcpy(self.pose_blend_from.rotations, self.pose_b.rotations);
                            @memcpy(self.pose_blend_from.scales, self.pose_b.scales);
                            @memcpy(self.pose_blend_from.trs_overridden, self.pose_b.trs_overridden);
                            lr.use_snapshot_pose = true;
                        } else {
                            lr.use_snapshot_pose = false;
                        }
                    } else {
                        lr.use_snapshot_pose = false;
                    }
                    lr.prev_state = lr.current_state;
                    lr.prev_time_s = lr.state_time_s;
                    lr.blend_elapsed_s = 0.0;
                    lr.blend_duration_s = tr.duration_s;
                } else {
                    lr.prev_state = null;
                    lr.use_snapshot_pose = false;
                    lr.blend_elapsed_s = 0.0;
                    lr.blend_duration_s = 0.0;
                }
                lr.current_state = tr.to_state;
                lr.state_time_s = 0.0;
                lr.first_frame_in_state = true;
                transitioned_this_frame = true;
                break;
            }

            // Sample active state into pose_a
            const active_st = &layer_desc.states.items[lr.current_state];
            self.sampleState(scene, active_st, lr.state_time_s, &self.pose_a);

            // Cross-fade with previous state (or interrupted snapshot) without double-counting dt on transition frame
            if (lr.prev_state) |ps_idx| {
                lr.blend_elapsed_s += dt;
                if (!transitioned_this_frame) {
                    lr.prev_time_s += dt;
                }
                const alpha = if (lr.blend_duration_s > 1e-6)
                    std.math.clamp(lr.blend_elapsed_s / lr.blend_duration_s, 0.0, 1.0)
                else
                    1.0;
                if (alpha >= 1.0 or ps_idx >= layer_desc.states.items.len) {
                    lr.prev_state = null;
                    lr.use_snapshot_pose = false;
                } else {
                    const smooth = alpha * alpha * (3.0 - 2.0 * alpha);
                    if (lr.use_snapshot_pose) {
                        @memcpy(self.pose_b.translations, self.pose_blend_from.translations);
                        @memcpy(self.pose_b.rotations, self.pose_blend_from.rotations);
                        @memcpy(self.pose_b.scales, self.pose_blend_from.scales);
                        @memcpy(self.pose_b.trs_overridden, self.pose_blend_from.trs_overridden);
                    } else {
                        const prev_st = &layer_desc.states.items[ps_idx];
                        self.sampleState(scene, prev_st, lr.prev_time_s, &self.pose_b);
                    }
                    self.pose_b.blendWith(&self.pose_a, smooth);
                    @memcpy(self.pose_a.translations, self.pose_b.translations);
                    @memcpy(self.pose_a.rotations, self.pose_b.rotations);
                    @memcpy(self.pose_a.scales, self.pose_b.scales);
                    @memcpy(self.pose_a.trs_overridden, self.pose_b.trs_overridden);
                }
            }

            if (li == 0) {
                if (self.graph.root_motion) |rm_cfg| {
                    zeroPoseRootMotion(&self.pose_a, scene, rm_cfg);
                }
            }

            const mask_ptr: ?*const BoneMask = if (layer_desc.mask) |*m| m else null;
            switch (layer_desc.blend_mode) {
                .override => {
                    if (li == 0 and mask_ptr == null and lr.weight >= 0.9999) {
                        @memcpy(out_pose.translations, self.pose_a.translations);
                        @memcpy(out_pose.rotations, self.pose_a.rotations);
                        @memcpy(out_pose.scales, self.pose_a.scales);
                        @memcpy(out_pose.trs_overridden, self.pose_a.trs_overridden);
                    } else {
                        blendPosesMasked(out_pose, &self.pose_a, lr.weight, mask_ptr);
                    }
                },
                .additive => {
                    makeAdditivePose(&self.additive_pose, &self.pose_a, &self.ref_pose);
                    applyAdditivePose(out_pose, &self.additive_pose, lr.weight, mask_ptr);
                },
            }
        }

        out_pose.updateWorldTransforms(scene);
        return self.last_root_motion;
    }
};
