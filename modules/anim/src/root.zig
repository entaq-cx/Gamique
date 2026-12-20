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
        try anim.update(0.15, &ev);
        try std.testing.expectEqual(@as(usize, 1), anim.currentFrameIndex());
        try std.testing.expectEqual(@as(usize, 1), ev.items.len);
        try std.testing.expectEqualStrings("step_l", ev.items[0].name);

        ev.clearRetainingCapacity();
        try anim.update(0.2, &ev);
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
        _ = try inst.update(&scene, dur * 0.6, &out_pose, &notifies);
        try std.testing.expectEqual(@as(usize, 1), notifies.items.len);
        try std.testing.expectEqualStrings("footstep", notifies.items[0].name);

        // Trigger transition -> smooth cross-fade starts and trigger auto-resets
        inst.setTrigger("jump");
        _ = try inst.update(&scene, 0.05, &out_pose, &notifies);
        try std.testing.expectEqual(s_jump, inst.currentState(0).?);
        try std.testing.expect(inst.isTransitioning(0));
        try std.testing.expect(!inst.params[p_jump].trigger);

        // Advance past cross-fade duration
        _ = try inst.update(&scene, 0.25, &out_pose, &notifies);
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
