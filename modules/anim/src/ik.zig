//! 3D Inverse Kinematics solvers operating on `render3d.gltf.SkeletonPose`:
//! - Analytic 2-bone law-of-cosines IK with pole vector plane alignment.
//! - Multi-bone FABRIK (Forward And Backward Reaching IK) with optional cone limits.

const std = @import("std");
const math = @import("gamique_math");
const render3d = @import("gamique_render3d");

const GltfScene = render3d.gltf.GltfScene;
const SkeletonPose = render3d.gltf.SkeletonPose;

fn worldPos(m: math.Mat4) math.Vec3 {
    return math.Vec3.init(m.cols[3][0], m.cols[3][1], m.cols[3][2]);
}

fn quatConjugate(q: math.Quat) math.Quat {
    return math.Quat.init(-q.x, -q.y, -q.z, q.w);
}

fn quatFromTo(from_in: math.Vec3, to_in: math.Vec3) math.Quat {
    const from_len = from_in.length();
    const to_len = to_in.length();
    if (from_len < 1e-6 or to_len < 1e-6) return math.Quat.identity;
    const f = from_in.scale(1.0 / from_len);
    const t = to_in.scale(1.0 / to_len);
    const d = std.math.clamp(f.dot(t), -1.0, 1.0);
    if (d > 1.0 - 1e-6) return math.Quat.identity;
    if (d < -1.0 + 1e-6) {
        var ortho = math.Vec3.unit_x.cross(f);
        if (ortho.lengthSq() < 1e-6) ortho = math.Vec3.unit_y.cross(f);
        return math.Quat.fromAxisAngle(ortho.normalize(), std.math.pi);
    }
    const axis = f.cross(t);
    return math.Quat.init(axis.x, axis.y, axis.z, 1.0 + d).normalize();
}

fn extractWorldRotation(m: math.Mat4) math.Quat {
    const c0 = math.Vec3.init(m.cols[0][0], m.cols[0][1], m.cols[0][2]);
    const c1 = math.Vec3.init(m.cols[1][0], m.cols[1][1], m.cols[1][2]);
    const c2 = math.Vec3.init(m.cols[2][0], m.cols[2][1], m.cols[2][2]);
    const l0 = c0.length();
    const l1 = c1.length();
    const l2 = c2.length();
    if (l0 < 1e-8 or l1 < 1e-8 or l2 < 1e-8) return math.Quat.identity;
    const r0 = c0.scale(1.0 / l0);
    const r1 = c1.scale(1.0 / l1);
    const r2 = c2.scale(1.0 / l2);

    const trace = r0.x + r1.y + r2.z;
    if (trace > 0.0) {
        const s = 2.0 * @sqrt(trace + 1.0);
        return math.Quat.init((r1.z - r2.y) / s, (r2.x - r0.z) / s, (r0.y - r1.x) / s, 0.25 * s).normalize();
    } else if (r0.x > r1.y and r0.x > r2.z) {
        const s = 2.0 * @sqrt(@max(1.0 + r0.x - r1.y - r2.z, 1e-12));
        return math.Quat.init(0.25 * s, (r0.y + r1.x) / s, (r2.x + r0.z) / s, (r1.z - r2.y) / s).normalize();
    } else if (r1.y > r2.z) {
        const s = 2.0 * @sqrt(@max(1.0 + r1.y - r0.x - r2.z, 1e-12));
        return math.Quat.init((r0.y + r1.x) / s, 0.25 * s, (r1.z + r2.y) / s, (r2.x - r0.z) / s).normalize();
    }
    const s = 2.0 * @sqrt(@max(1.0 + r2.z - r0.x - r1.y, 1e-12));
    return math.Quat.init((r2.x + r0.z) / s, (r1.z + r2.y) / s, 0.25 * s, (r0.y - r1.x) / s).normalize();
}

fn applyWorldDeltaRotation(
    pose: *SkeletonPose,
    scene: *const GltfScene,
    node_idx: usize,
    world_delta: math.Quat,
    weight: f32,
) void {
    const cur_world_q = extractWorldRotation(pose.world_matrices[node_idx]);
    const target_world_q = world_delta.mul(cur_world_q).normalize();
    const parent_world_q: math.Quat = if (scene.nodes[node_idx].parent) |pi|
        (if (pi < pose.world_matrices.len) extractWorldRotation(pose.world_matrices[pi]) else math.Quat.identity)
    else
        math.Quat.identity;
    const desired_local = quatConjugate(parent_world_q).mul(target_world_q).normalize();
    pose.rotations[node_idx] = pose.rotations[node_idx].slerp(desired_local, weight).normalize();
    pose.trs_overridden[node_idx] = true;
}

/// Analytic 3D two-bone IK solver (law of cosines + pole-vector bend plane alignment).
pub fn solveTwoBoneIK(
    pose: *SkeletonPose,
    scene: *const GltfScene,
    root_node: usize,
    mid_node: usize,
    effector_node: usize,
    target_world: math.Vec3,
    pole_target: math.Vec3,
    weight: f32,
    max_extension_ratio: f32,
) void {
    const w = std.math.clamp(weight, 0.0, 1.0);
    if (w <= 1e-6) return;
    if (root_node >= scene.nodes.len or mid_node >= scene.nodes.len or effector_node >= scene.nodes.len) return;

    pose.updateWorldTransforms(scene);

    const p_root = worldPos(pose.world_matrices[root_node]);
    const p_mid = worldPos(pose.world_matrices[mid_node]);
    const p_eff = worldPos(pose.world_matrices[effector_node]);

    const len_a = p_mid.sub(p_root).length();
    const len_b = p_eff.sub(p_mid).length();
    if (len_a < 1e-5 or len_b < 1e-5) return;

    const to_target = target_world.sub(p_root);
    const raw_dist = to_target.length();
    if (raw_dist < 1e-5) return;

    const ext_ratio = std.math.clamp(max_extension_ratio, 0.5, 0.9999);
    const min_d = @max(@abs(len_a - len_b) + 1e-4, 1e-4);
    const max_d = @max((len_a + len_b) * ext_ratio, min_d);
    const d = std.math.clamp(raw_dist, min_d, max_d);
    const dir = to_target.scale(1.0 / raw_dist);

    // Determine bend plane orthogonal to root->target using pole_target
    var pole_vec = pole_target.sub(p_root);
    var bend_perp = pole_vec.sub(dir.scale(pole_vec.dot(dir)));
    if (bend_perp.lengthSq() < 1e-8) {
        // Fallback to current mid joint bend offset
        pole_vec = p_mid.sub(p_root);
        bend_perp = pole_vec.sub(dir.scale(pole_vec.dot(dir)));
        if (bend_perp.lengthSq() < 1e-8) {
            bend_perp = dir.cross(math.Vec3.unit_y);
            if (bend_perp.lengthSq() < 1e-8) bend_perp = dir.cross(math.Vec3.unit_x);
        }
    }
    bend_perp = bend_perp.normalize();

    const cos_alpha = std.math.clamp((len_a * len_a + d * d - len_b * len_b) / (2.0 * len_a * d), -1.0, 1.0);
    const sin_alpha = @sqrt(@max(0.0, 1.0 - cos_alpha * cos_alpha));
    const desired_mid = p_root.add(dir.scale(len_a * cos_alpha)).add(bend_perp.scale(len_a * sin_alpha));
    const desired_eff = p_root.add(dir.scale(d));

    // Rotate root bone so mid moves onto desired_mid
    const cur_upper_dir = p_mid.sub(p_root);
    const new_upper_dir = desired_mid.sub(p_root);
    const root_delta = quatFromTo(cur_upper_dir, new_upper_dir);
    applyWorldDeltaRotation(pose, scene, root_node, root_delta, w);
    pose.updateWorldTransforms(scene);

    // Rotate mid bone so effector moves onto desired_eff
    const p_mid_after = worldPos(pose.world_matrices[mid_node]);
    const p_eff_after = worldPos(pose.world_matrices[effector_node]);
    const cur_lower_dir = p_eff_after.sub(p_mid_after);
    const new_lower_dir = desired_eff.sub(p_mid_after);
    const mid_delta = quatFromTo(cur_lower_dir, new_lower_dir);
    applyWorldDeltaRotation(pose, scene, mid_node, mid_delta, w);
    pose.updateWorldTransforms(scene);
}

fn clampToCone(dir: math.Vec3, axis: math.Vec3, max_angle_rad: f32) math.Vec3 {
    const d_len = dir.length();
    const a_len = axis.length();
    if (d_len < 1e-6 or a_len < 1e-6) return dir;
    const d = dir.scale(1.0 / d_len);
    const a = axis.scale(1.0 / a_len);
    const cos_max = @cos(std.math.clamp(max_angle_rad, 0.01, std.math.pi));
    const dot_val = std.math.clamp(d.dot(a), -1.0, 1.0);
    if (dot_val >= cos_max) return d;

    const perp = d.sub(a.scale(dot_val));
    const p_len = perp.length();
    if (p_len < 1e-6) return a;
    const sin_max = @sin(std.math.clamp(max_angle_rad, 0.01, std.math.pi));
    return a.scale(cos_max).add(perp.scale(sin_max / p_len)).normalize();
}

/// Multi-bone FABRIK solver operating on an ordered chain `[root, ..., effector]`.
pub fn solveFabrik(
    pose: *SkeletonPose,
    scene: *const GltfScene,
    chain_nodes: []const usize,
    target_world: math.Vec3,
    tolerance: f32,
    max_iterations: u32,
    weight: f32,
    cone_limit_rad: ?f32,
) void {
    const w = std.math.clamp(weight, 0.0, 1.0);
    if (w <= 1e-6 or chain_nodes.len < 2 or chain_nodes.len > 32) return;
    for (chain_nodes) |ni| {
        if (ni >= scene.nodes.len) return;
    }

    pose.updateWorldTransforms(scene);
    const n = chain_nodes.len;
    var positions: [32]math.Vec3 = undefined;
    var lengths: [32]f32 = undefined;
    var total_len: f32 = 0.0;

    for (chain_nodes, 0..) |ni, i| {
        positions[i] = worldPos(pose.world_matrices[ni]);
    }
    for (0..n - 1) |i| {
        const l = positions[i + 1].sub(positions[i]).length();
        lengths[i] = l;
        total_len += l;
    }

    const origin = positions[0];
    const to_target = target_world.sub(origin);
    const dist = to_target.length();

    if (dist >= total_len) {
        // Unreachable: stretch chain straight toward target
        const dir = if (dist > 1e-6) to_target.scale(1.0 / dist) else math.Vec3.unit_y;
        for (0..n - 1) |i| {
            positions[i + 1] = positions[i].add(dir.scale(lengths[i]));
        }
    } else {
        const tol = @max(tolerance, 1e-5);
        const iters = @max(max_iterations, 1);
        var iter: u32 = 0;
        while (iter < iters) : (iter += 1) {
            if (positions[n - 1].sub(target_world).length() <= tol) break;

            // Backward pass: pin effector at target
            positions[n - 1] = target_world;
            var i: usize = n - 1;
            while (i > 0) {
                i -= 1;
                const d = positions[i].sub(positions[i + 1]);
                const dl = d.length();
                const dir = if (dl > 1e-6) d.scale(1.0 / dl) else math.Vec3.unit_y;
                positions[i] = positions[i + 1].add(dir.scale(lengths[i]));
            }

            // Forward pass: pin root back at origin
            positions[0] = origin;
            for (0..n - 1) |j| {
                const d = positions[j + 1].sub(positions[j]);
                const dl = d.length();
                var dir = if (dl > 1e-6) d.scale(1.0 / dl) else math.Vec3.unit_y;
                if (cone_limit_rad) |limit| {
                    if (j > 0) {
                        const prev_dir = positions[j].sub(positions[j - 1]);
                        dir = clampToCone(dir, prev_dir, limit);
                    }
                }
                positions[j + 1] = positions[j].add(dir.scale(lengths[j]));
            }
        }
    }

    // Reconstruct local bone rotations along the chain from solved world positions
    for (0..n - 1) |i| {
        const node_a = chain_nodes[i];
        const node_b = chain_nodes[i + 1];
        const cur_a = worldPos(pose.world_matrices[node_a]);
        const cur_b = worldPos(pose.world_matrices[node_b]);
        const cur_dir = cur_b.sub(cur_a);
        const new_dir = positions[i + 1].sub(cur_a);
        const delta = quatFromTo(cur_dir, new_dir);
        applyWorldDeltaRotation(pose, scene, node_a, delta, w);
        pose.updateWorldTransforms(scene);
    }
}
