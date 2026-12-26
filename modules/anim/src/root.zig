//! `gamique_anim` — 3D Skeletal Animation Graphs, Blend Spaces, Bone Masks,
//! Additive Layering, Root Motion, 2-Bone & FABRIK IK, 2D Sprite/Cutout Animation,
//! and Reflected Component Property Timelines.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const reflect = @import("gamique_reflect");
const render3d = @import("gamique_render3d");

pub const curve = @import("curve.zig");
pub const sprite2d = @import("sprite2d.zig");
pub const ik = @import("ik.zig");
pub const skeletal = @import("skeletal.zig");

pub const WrapMode = curve.WrapMode;
pub const CurveInterp = curve.CurveInterp;
pub const Keyframe = curve.Keyframe;
pub const AnimationCurve = curve.AnimationCurve;
pub const TimelineEvent = curve.TimelineEvent;
pub const PropertyChannel = curve.PropertyChannel;
pub const PropertyTrack = curve.PropertyTrack;
pub const Timeline = curve.Timeline;
pub const TimelinePlayer = curve.TimelinePlayer;

pub const SpriteFrame = sprite2d.SpriteFrame;
pub const SpriteClip = sprite2d.SpriteClip;
pub const SpriteEvent = sprite2d.SpriteEvent;
pub const SpriteAnimator = sprite2d.SpriteAnimator;
pub const Bone2D = sprite2d.Bone2D;
pub const Bone2DTrack = sprite2d.Bone2DTrack;
pub const CutoutClip2D = sprite2d.CutoutClip2D;
pub const Skeleton2DPose = sprite2d.Skeleton2DPose;

pub const solveTwoBoneIK = ik.solveTwoBoneIK;
pub const solveFabrik = ik.solveFabrik;

pub const BoneMask = skeletal.BoneMask;
pub const RootMotionConfig = skeletal.RootMotionConfig;
pub const RootMotionDelta = skeletal.RootMotionDelta;
pub const BlendSample1D = skeletal.BlendSample1D;
pub const BlendSpace1D = skeletal.BlendSpace1D;
pub const BlendSample2D = skeletal.BlendSample2D;
pub const BlendSpace2D = skeletal.BlendSpace2D;
pub const AnimNotify = skeletal.AnimNotify;
pub const ParamKind = skeletal.ParamKind;
pub const ParamValue = skeletal.ParamValue;
pub const CompareOp = skeletal.CompareOp;
pub const Condition = skeletal.Condition;
pub const StateSource = skeletal.StateSource;
pub const StateNode = skeletal.StateNode;
pub const Transition = skeletal.Transition;
pub const LayerBlendMode = skeletal.LayerBlendMode;
pub const AnimLayerDesc = skeletal.AnimLayerDesc;
pub const AnimationGraph = skeletal.AnimationGraph;
pub const AnimationGraphInstance = skeletal.AnimationGraphInstance;

test {
    _ = curve;
    _ = sprite2d;
    _ = ik;
    _ = skeletal;
}

test "AnimationCurve cubic Bezier and Timeline reflected property evaluation with events" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var c: AnimationCurve = .{ .wrap = .clamp };
        defer c.deinit(gpa);
        try c.addKey(gpa, .{ .time = 0.0, .value = 0.0, .interp = .cubic_bezier });
        try c.addKey(gpa, .{ .time = 1.0, .value = 10.0, .interp = .cubic_bezier });
        try c.addKey(gpa, .{ .time = 2.0, .value = 0.0, .interp = .cubic_bezier });
        c.autoTangents();
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), c.evaluate(0.0), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 10.0), c.evaluate(1.0), 1e-4);
        try std.testing.expect(c.evaluate(0.5) > 3.0 and c.evaluate(0.5) < 8.0);

        const LightSample = struct {
            pub const reflect_name: []const u8 = "gamique.test.AnimLight";
            intensity: f32 = 0.0,
            pos: math.Vec3 = math.Vec3.zero,
            rot: math.Quat = math.Quat.identity,
        };
        var reg = reflect.TypeRegistry.init(gpa);
        defer reg.deinit();
        const th = try reg.register(LightSample);

        var tl = try Timeline.init(gpa, "flash", .loop);
        defer tl.deinit(gpa);
        const tr_int = try tl.addPropertyTrack(gpa, th, "intensity", .scalar);
        try tr_int.curves[0].addKey(gpa, .{ .time = 0.0, .value = 1.0 });
        try tr_int.curves[0].addKey(gpa, .{ .time = 1.0, .value = 5.0 });
        const tr_pos = try tl.addPropertyTrack(gpa, th, "pos", .vec3);
        try tr_pos.curves[0].addKey(gpa, .{ .time = 0.0, .value = 0.0 });
        try tr_pos.curves[0].addKey(gpa, .{ .time = 1.0, .value = 4.0 });
        const tr_rot = try tl.addPropertyTrack(gpa, th, "rot", .quat_euler);
        try tr_rot.curves[1].addKey(gpa, .{ .time = 0.0, .value = 0.0 });
        try tr_rot.curves[1].addKey(gpa, .{ .time = 1.0, .value = 90.0 });
        try tl.addEvent(gpa, 0.5, "spark", 7, 1.5);
        tl.recomputeDuration();

        var player = TimelinePlayer.init(&tl);
        player.play();
        var events: std.ArrayList(TimelineEvent) = .empty;
        defer events.deinit(gpa);

        try player.step(gpa, 0.6, &events);
        try std.testing.expectEqual(@as(usize, 1), events.items.len);
        try std.testing.expectEqualStrings("spark", events.items[0].name);

        var sample: LightSample = .{};
        const written = player.applyToComponent(&reg, th, @ptrCast(&sample));
        try std.testing.expectEqual(@as(usize, 3), written);
        try std.testing.expectApproxEqAbs(@as(f32, 3.4), sample.intensity, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 2.4), sample.pos.x, 1e-4);

        // Wrap around loop triggers spark a second time
        events.clearRetainingCapacity();
        try player.step(gpa, 1.0, &events);
        try std.testing.expectEqual(@as(usize, 1), events.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "SpriteAnimator variable frame timings, events, and 2D cutout skeleton with 2-bone IK" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var anim = SpriteAnimator.init(gpa);
        defer anim.deinit();

        var run_clip = try SpriteClip.init(gpa, "run", .loop);
        try run_clip.addFrame(gpa, .{ .region_id = 1, .duration_s = 0.1, .event_name = "step_l" });
        try run_clip.addFrame(gpa, .{ .region_id = 2, .duration_s = 0.2 });
        try run_clip.addFrame(gpa, .{ .region_id = 3, .duration_s = 0.1, .event_name = "step_r" });
        _ = try anim.addClip(run_clip);
        try std.testing.expect(anim.play("run", true));

        var ev: std.ArrayList(SpriteEvent) = .empty;
        defer ev.deinit(gpa);
        try anim.update(gpa, 0.15, &ev);
        try std.testing.expectEqual(@as(usize, 1), anim.currentFrameIndex());
        try std.testing.expectEqual(@as(usize, 1), ev.items.len);
        try std.testing.expectEqualStrings("step_l", ev.items[0].name);

        ev.clearRetainingCapacity();
        try anim.update(gpa, 0.2, &ev);
        try std.testing.expectEqual(@as(usize, 2), anim.currentFrameIndex());
        try std.testing.expectEqual(@as(usize, 1), ev.items.len);
        try std.testing.expectEqualStrings("step_r", ev.items[0].name);

        // 2D cutout skeleton + 2-bone IK
        const bones = [_]Bone2D{
            .{ .name = "shoulder", .parent = null, .rest_pos = math.Vec2.zero, .length = 10.0 },
            .{ .name = "elbow", .parent = 0, .rest_pos = math.Vec2.init(10.0, 0.0), .length = 10.0 },
            .{ .name = "hand", .parent = 1, .rest_pos = math.Vec2.init(10.0, 0.0), .length = 0.0 },
        };
        var pose = try Skeleton2DPose.init(gpa, &bones);
        defer pose.deinit();
        const target = math.Vec2.init(12.0, 6.0);
        pose.solveTwoBoneIK2D(&bones, 0, 1, 2, target, 1.0, 1.0);
        const err_dist = pose.world_pos[2].sub(target).length();
        try std.testing.expect(err_dist < 0.05);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "3D AnimationGraph cross-fade, blend space, bone mask, additive layer, notifies, and root motion" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        const glb = try render3d.gltf.buildTestSkinnedGlb(gpa, 8, 8);
        defer gpa.free(glb);
        var scene = try render3d.gltf.loadGlb(gpa, glb, null, null);
        defer scene.deinit();

        var graph = AnimationGraph.init(gpa);
        defer graph.deinit();
        const p_speed = try graph.addParam("speed", .{ .float = 0.0 });
        const p_jump = try graph.addParam("jump", .{ .trigger = false });
        graph.root_motion = .{ .root_node = 0, .extract_translation_xz = true, .zero_pose_root_motion = true };

        var bs1 = BlendSpace1D{};
        try bs1.addSample(gpa, .{ .position = 0.0, .clip_index = 0 });
        try bs1.addSample(gpa, .{ .position = 1.0, .clip_index = 0, .speed = 1.5 });
        const bs_idx = try graph.addBlendSpace1D(bs1);

        const base = try graph.addLayer("Base", .override, 1.0, null);
        const s_loco = try base.addState(gpa, "Loco", .{ .blend_space_1d = bs_idx }, 1.0, true);
        base.states.items[s_loco].param_x = p_speed;
        try base.states.items[s_loco].addNotify(gpa, 0.5, "footstep", 1, 1.0);
        const s_jump = try base.addState(gpa, "Jump", .{ .clip = 0 }, 1.0, false);

        const tr_jump = try base.addTransition(gpa, s_loco, s_jump, 0.2);
        try tr_jump.addCondition(gpa, .{ .param_index = p_jump, .op = .is_true });

        // Masked additive upper-body layer
        var mask = try BoneMask.init(gpa, scene.nodes.len, 0.0);
        mask.setSubtreeWeight(&scene, @min(1, scene.nodes.len - 1), 1.0);
        const upper = try graph.addLayer("UpperAdditive", .additive, 0.5, mask);
        _ = try upper.addState(gpa, "Breath", .{ .clip = 0 }, 1.0, true);

        var inst = try AnimationGraphInstance.init(gpa, &graph, &scene);
        defer inst.deinit();
        var out_pose = try render3d.gltf.SkeletonPose.init(gpa, &scene);
        defer out_pose.deinit();
        var notifies: std.ArrayList(AnimNotify) = .empty;
        defer notifies.deinit(gpa);

        inst.setFloat("speed", 0.5);
        const dur = @max(scene.animations[0].duration, 0.1);
        _ = try inst.update(gpa, &scene, dur * 0.6, &out_pose, &notifies);
        try std.testing.expectEqual(@as(usize, 1), notifies.items.len);
        try std.testing.expectEqualStrings("footstep", notifies.items[0].name);

        // Trigger transition -> smooth cross-fade starts and trigger auto-resets
        inst.setTrigger("jump");
        _ = try inst.update(gpa, &scene, 0.05, &out_pose, &notifies);
        try std.testing.expectEqual(s_jump, inst.currentState(0).?);
        try std.testing.expect(inst.isTransitioning(0));
        try std.testing.expect(!inst.params[p_jump].trigger);

        // Advance past cross-fade duration
        _ = try inst.update(gpa, &scene, 0.25, &out_pose, &notifies);
        try std.testing.expect(!inst.isTransitioning(0));
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "3D Two-Bone IK and multi-bone FABRIK reach targets accurately" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        // Build a synthetic 3-node vertical arm: root(0,0,0) -> mid(0,1,0) -> eff(0,2,0)
        var n0_children = try gpa.alloc(usize, 1);
        n0_children[0] = 1;
        var n1_children = try gpa.alloc(usize, 1);
        n1_children[0] = 2;
        const n2_children = try gpa.alloc(usize, 0);
        const nodes = try gpa.alloc(render3d.gltf.GltfNode, 3);
        nodes[0] = .{ .name = try gpa.dupe(u8, "root"), .parent = null, .children = n0_children, .translation = math.Vec3.zero };
        nodes[1] = .{ .name = try gpa.dupe(u8, "mid"), .parent = 0, .children = n1_children, .translation = math.Vec3.init(0, 1, 0) };
        nodes[2] = .{ .name = try gpa.dupe(u8, "eff"), .parent = 1, .children = n2_children, .translation = math.Vec3.init(0, 1, 0) };
        const roots = try gpa.alloc(usize, 1);
        roots[0] = 0;

        var scene: render3d.gltf.GltfScene = .{
            .gpa = gpa,
            .nodes = nodes,
            .root_nodes = roots,
        };
        defer scene.deinit();

        // 1. Two-Bone IK
        var pose = try render3d.gltf.SkeletonPose.init(gpa, &scene);
        defer pose.deinit();
        const target = math.Vec3.init(1.0, 1.0, 0.0);
        solveTwoBoneIK(&pose, &scene, 0, 1, 2, target, math.Vec3.init(0, 1, 2), 1.0, 0.999);
        const eff_pos = math.Vec3.init(pose.world_matrices[2].cols[3][0], pose.world_matrices[2].cols[3][1], pose.world_matrices[2].cols[3][2]);
        try std.testing.expect(eff_pos.sub(target).length() < 0.02);

        // 2. FABRIK
        pose.resetToBindPose(&scene);
        const chain = [_]usize{ 0, 1, 2 };
        const target2 = math.Vec3.init(0.5, 1.2, 0.6);
        solveFabrik(&pose, &scene, &chain, target2, 0.005, 16, 1.0, null);
        const eff_pos2 = math.Vec3.init(pose.world_matrices[2].cols[3][0], pose.world_matrices[2].cols[3][1], pose.world_matrices[2].cols[3][2]);
        try std.testing.expect(eff_pos2.sub(target2).length() < 0.03);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "Timeline.addEvent and StateNode.addNotify are double-free safe under OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const fgpa = failing.allocator();

    // 1. Timeline.addEvent across repeated growth boundaries
    var saw_event_oom = false;
    {
        var tl = try Timeline.init(std.testing.allocator, "oom_tl", .clamp);
        defer tl.deinit(fgpa);
        // Copy name into fgpa so deinit frees via fgpa cleanly
        std.testing.allocator.free(tl.name);
        tl.name = try fgpa.dupe(u8, "oom_tl");

        // Pre-seed owned_event_names slightly ahead of events to force asymmetric growth
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            var step: usize = 0;
            while (step < 8) : (step += 1) {
                failing.fail_index = failing.alloc_index + step;
                const res = tl.addEvent(fgpa, @floatFromInt(i), "evt_name", @intCast(i), 1.0);
                failing.fail_index = std.math.maxInt(usize);
                if (res) |_| {
                    break;
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    saw_event_oom = true;
                }
            }
            try std.testing.expectEqual(tl.owned_event_names.items.len, tl.events.items.len);
        }
    }
    try std.testing.expect(saw_event_oom);

    // 2. StateNode.addNotify across repeated growth boundaries
    var saw_notify_oom = false;
    {
        var node: StateNode = .{
            .name = try fgpa.dupe(u8, "oom_state"),
            .source = .{ .clip = 0 },
        };
        defer node.deinit(fgpa);

        var i: usize = 0;
        while (i < 16) : (i += 1) {
            var step: usize = 0;
            while (step < 8) : (step += 1) {
                failing.fail_index = failing.alloc_index + step;
                const res = node.addNotify(fgpa, 0.5, "footstep", @intCast(i), 1.0);
                failing.fail_index = std.math.maxInt(usize);
                if (res) |_| {
                    break;
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    saw_notify_oom = true;
                }
            }
            try std.testing.expectEqual(node.owned_notify_names.items.len, node.notifies.items.len);
        }
    }
    try std.testing.expect(saw_notify_oom);
}

test "Animation P1 fixes: type-safe applyToComponent, +Inf/negative speed, cross-allocator lists, t=0 notify, non-+X 2D IK & out-of-order parents" {
    const gpa = std.testing.allocator;

    // 1. Type-safe applyToComponent rejects mismatched kinds and handles NaN/Inf/u32 safely
    {
        const Sample = struct {
            pub const reflect_name: []const u8 = "gamique.test.AnimP1Sample";
            tag: u32 = 123,
            flag_vec: [3]f32 = .{ 1, 2, 3 },
            v3: math.Vec3 = math.Vec3.zero,
            count: u32 = 0,
        };
        var reg = reflect.TypeRegistry.init(gpa);
        defer reg.deinit();
        const th = try reg.register(Sample);

        var tl = try Timeline.init(gpa, "safe_tl", .clamp);
        defer tl.deinit(gpa);
        // Wrong channel kind for [3]f32 array field -> must NOT write!
        const tr_bad = try tl.addPropertyTrack(gpa, th, "flag_vec", .vec3);
        try tr_bad.curves[0].addKey(gpa, .{ .time = 0.0, .value = 99.0 });
        // Valid vec3
        const tr_ok = try tl.addPropertyTrack(gpa, th, "v3", .vec3);
        try tr_ok.curves[0].addKey(gpa, .{ .time = 0.0, .value = 5.0 });
        // Unsigned int with negative/NaN value -> clamped safely to 0 without panic
        const tr_u = try tl.addPropertyTrack(gpa, th, "count", .scalar);
        try tr_u.curves[0].addKey(gpa, .{ .time = 0.0, .value = -42.0 });
        try tr_u.curves[0].addKey(gpa, .{ .time = 1.0, .value = std.math.nan(f32) });
        tl.recomputeDuration();

        var s: Sample = .{};
        const wrote = tl.applyToComponent(0.0, &reg, th, @ptrCast(&s));
        try std.testing.expectEqual(@as(usize, 2), wrote);
        try std.testing.expectEqual(@as(f32, 1.0), s.flag_vec[0]);
        try std.testing.expectEqual(@as(f32, 5.0), s.v3.x);
        try std.testing.expectEqual(@as(u32, 0), s.count);
        _ = tl.applyToComponent(1.0, &reg, th, @ptrCast(&s));
    }

    // 2. +Inf speed returns cleanly without hanging; negative speed wraps backward
    {
        var tl = try Timeline.init(gpa, "speed_tl", .loop);
        defer tl.deinit(gpa);
        tl.duration_s = 1.0;
        var player = TimelinePlayer.init(&tl);
        player.play();
        player.speed = std.math.inf(f32);
        try player.step(gpa, 0.1, null);
        player.speed = -1.0;
        player.time_s = 0.2;
        try player.step(gpa, 0.5, null);
        try std.testing.expectApproxEqAbs(@as(f32, 0.7), player.time_s, 1e-4);
    }

    // 3. SpriteAnimator accepts separate out_gpa, guards +Inf, wraps backward on negative speed
    {
        var anim = SpriteAnimator.init(gpa);
        defer anim.deinit();
        var clip = try SpriteClip.init(gpa, "walk", .loop);
        try clip.addFrame(gpa, .{ .region_id = 0, .duration_s = 0.2, .event_name = "f0" });
        try clip.addFrame(gpa, .{ .region_id = 1, .duration_s = 0.2, .event_name = "f1" });
        _ = try anim.addClip(clip);
        _ = anim.play("walk", true);

        var arena = core.FrameArena.init(gpa);
        defer arena.deinit();
        var evs: std.ArrayList(SpriteEvent) = .empty;
        anim.speed = std.math.inf(f32);
        try anim.update(arena.allocator(), 0.1, &evs);
        anim.speed = -1.0;
        try anim.update(arena.allocator(), 0.1, &evs);
        try std.testing.expect(anim.time_s > 0.2);
    }

    // 4. AnimationGraphInstance: t==0.0 notify fires on first pass, out_gpa works, bind_r preserved
    {
        const glb = try render3d.gltf.buildTestSkinnedGlb(gpa, 4, 4);
        defer gpa.free(glb);
        var scene = try render3d.gltf.loadGlb(gpa, glb, null, null);
        defer scene.deinit();

        var graph = AnimationGraph.init(gpa);
        defer graph.deinit();
        const base = try graph.addLayer("Base", .override, 1.0, null);
        const s0 = try base.addState(gpa, "Idle", .{ .clip = 0 }, 1.0, true);
        try base.states.items[s0].addNotify(gpa, 0.0, "start_evt", 9, 0.0);

        var inst = try AnimationGraphInstance.init(gpa, &graph, &scene);
        defer inst.deinit();
        var out_pose = try render3d.gltf.SkeletonPose.init(gpa, &scene);
        defer out_pose.deinit();
        var arena = core.FrameArena.init(gpa);
        defer arena.deinit();
        var notifies: std.ArrayList(AnimNotify) = .empty;
        _ = try inst.update(arena.allocator(), &scene, 0.05, &out_pose, &notifies);
        try std.testing.expectEqual(@as(usize, 1), notifies.items.len);
        try std.testing.expectEqualStrings("start_evt", notifies.items[0].name);
    }

    // 5. 2D skeleton out-of-order parent indices and non-+X (+Y) two-bone IK
    {
        const bones = [_]Bone2D{
            // Child listed BEFORE parent!
            .{ .name = "hand", .parent = 1, .rest_pos = math.Vec2.init(0.0, 10.0), .length = 0.0 },
            .{ .name = "elbow", .parent = 2, .rest_pos = math.Vec2.init(0.0, 10.0), .length = 10.0 },
            .{ .name = "shoulder", .parent = null, .rest_pos = math.Vec2.zero, .length = 10.0 },
        };
        var pose = try Skeleton2DPose.init(gpa, &bones);
        defer pose.deinit();
        try std.testing.expectApproxEqAbs(@as(f32, 20.0), pose.world_pos[0].y, 1e-4);
        const target = math.Vec2.init(10.0, 8.0);
        pose.solveTwoBoneIK2D(&bones, 2, 1, 0, target, 1.0, 1.0);
        try std.testing.expect(pose.world_pos[0].sub(target).length() < 0.05);
    }
}

test "Animation P2 fixes: negative loop, ping_pong events, >256 cyclic rig, zero IK, NaN time & vec3" {
    const gpa = std.testing.allocator;

    // 1. Negative loop landing on exact boundary does not emit duplicate end events on next step.
    {
        var clip = try SpriteClip.init(gpa, "walk", .loop);
        try clip.addFrame(gpa, .{ .region_id = 1, .duration_s = 0.5, .event_name = "f0" });
        try clip.addFrame(gpa, .{ .region_id = 2, .duration_s = 0.5, .event_name = "f1" });
        var anim_st = SpriteAnimator.init(gpa);
        defer anim_st.deinit();
        _ = try anim_st.addClip(clip);
        _ = anim_st.play("walk", true);
        anim_st.speed = -1.0;
        anim_st.time_s = 0.5;
        anim_st.last_frame_idx = 1;

        var evs: std.ArrayList(SpriteEvent) = .empty;
        defer evs.deinit(gpa);
        try anim_st.update(gpa, 0.5, &evs);
        try std.testing.expect(anim_st.time_s >= 0.0 and anim_st.time_s < anim_st.clips.items[0].total_duration_s);
        const first_count = evs.items.len;
        try std.testing.expect(first_count >= 1);
        evs.clearRetainingCapacity();
        try anim_st.update(gpa, 0.25, &evs);
        try std.testing.expect(anim_st.time_s >= 0.0 and anim_st.time_s < anim_st.clips.items[0].total_duration_s);
    }

    // 2. ping_pong emits intermediate frame events and terminates cleanly for tiny durations.
    {
        var clip = try SpriteClip.init(gpa, "pp", .ping_pong);
        try clip.addFrame(gpa, .{ .region_id = 1, .duration_s = 0.1, .event_name = "a" });
        try clip.addFrame(gpa, .{ .region_id = 2, .duration_s = 0.1, .event_name = "b" });
        try clip.addFrame(gpa, .{ .region_id = 3, .duration_s = 0.1, .event_name = "c" });
        var anim_st = SpriteAnimator.init(gpa);
        defer anim_st.deinit();
        _ = try anim_st.addClip(clip);
        _ = anim_st.play("pp", true);
        var evs: std.ArrayList(SpriteEvent) = .empty;
        defer evs.deinit(gpa);
        try anim_st.update(gpa, 0.28, &evs);
        try std.testing.expect(evs.items.len >= 2);
        try anim_st.update(gpa, 1000.0, &evs);
        try std.testing.expect(std.math.isFinite(anim_st.time_s));
    }

    // 3. >256-bone cyclic Skeleton2DPose terminates cleanly & IK at root does not produce NaN.
    {
        var bones: [300]Bone2D = undefined;
        for (&bones, 0..) |*b, i| {
            b.* = .{
                .name = "b",
                .parent = if (i == 0) 299 else @intCast(i - 1),
                .rest_pos = math.Vec2.init(1.0, 0.0),
                .length = 1.0,
            };
        }
        var pose = try Skeleton2DPose.init(gpa, &bones);
        defer pose.deinit();
        pose.solveTwoBoneIK2D(&bones, 1, 2, 3, pose.world_pos[1], 1.0, 1.0);
        try std.testing.expect(std.math.isFinite(pose.world_pos[3].x));
    }

    // 4. AnimationCurve.addKey rejects NaN time; Timeline ignores NaN vec3 tracks; negative loop keeps [0, dur).
    {
        var c: AnimationCurve = .{};
        defer c.deinit(gpa);
        try std.testing.expectError(error.InvalidKeyframe, c.addKey(gpa, .{ .time = std.math.nan(f32), .value = 1.0 }));

        const VBox = struct { v: math.Vec3 = math.Vec3.init(1.0, 2.0, 3.0) };
        var reg = reflect.TypeRegistry.init(gpa);
        defer reg.deinit();
        const th = try reg.register(VBox);
        var tl = try Timeline.init(gpa, "nan_vec", .loop);
        defer tl.deinit(gpa);
        const tr = try tl.addPropertyTrack(gpa, th, "v", .vec3);
        try tr.curves[0].addKey(gpa, .{ .time = 0.0, .value = std.math.nan(f32) });
        tl.duration_s = 1.0;

        var box: VBox = .{};
        try std.testing.expectEqual(@as(usize, 0), tl.applyToComponent(0.0, &reg, th, @ptrCast(&box)));
        try std.testing.expectEqual(@as(f32, 1.0), box.v.x);

        var player = TimelinePlayer.init(&tl);
        player.play();
        player.speed = -1.0;
        player.time_s = 0.5;
        try player.step(gpa, 0.5, null);
        try std.testing.expect(player.time_s >= 0.0 and player.time_s < tl.duration_s);
    }
}
