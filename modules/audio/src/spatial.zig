//! 2D & 3D spatial audio panning, distance attenuation, and Doppler pitch shift.

const std = @import("std");
const math = @import("gamique_math");

const Vec2 = math.Vec2;
const Vec3 = math.Vec3;

pub const AttenuationModel = enum(u8) {
    none = 0,
    inverse_distance = 1,
    linear = 2,
    exponential = 3,
};

pub const SpatialMode = enum(u8) {
    none = 0,
    spatial_2d = 1,
    spatial_3d = 2,
};

pub const ListenerState = struct {
    position: Vec3 = Vec3.zero,
    velocity: Vec3 = Vec3.zero,
    forward: Vec3 = Vec3.forward,
    up: Vec3 = Vec3.up,
    doppler_scale: f32 = 1.0,
    speed_of_sound: f32 = 343.3,

    pub fn from2D(pos: Vec2, vel: Vec2, rotation_rad: f32) ListenerState {
        const s = @sin(rotation_rad);
        const c = @cos(rotation_rad);
        // 2D listener faces +Y rotated by `rotation_rad`, mapped into XZ/XY right-handed basis where right = (c, 0, s) or (c, s, 0).
        // Using XY plane for 2D (+X right, +Y up, -Z forward): forward = (-sin(rot), cos(rot), 0)? No, let's keep 2D pan intuitive:
        // right = (c, s, 0), up = (-s, c, 0), forward = (0, 0, -1). At rotation=0: right=+X, up=+Y.
        _ = s;
        _ = c;
        // Wait: for computeSpatial, 3D right = forward.cross(up).
        // With forward = (0, 0, -1) and up = (-sin(rot), cos(rot), 0):
        // forward x up = (0*0 - (-1)*cos, (-1)*(-sin) - 0*0, 0*cos - 0*(-sin)) = (cos(rot), sin(rot), 0).
        return .{
            .position = Vec3.init(pos.x, pos.y, 0.0),
            .velocity = Vec3.init(vel.x, vel.y, 0.0),
            .forward = Vec3.init(0.0, 0.0, -1.0),
            .up = Vec3.init(-@sin(rotation_rad), @cos(rotation_rad), 0.0),
        };
    }
};

pub const SpatialSource = struct {
    mode: SpatialMode = .none,
    position: Vec3 = Vec3.zero,
    velocity: Vec3 = Vec3.zero,
    min_distance: f32 = 1.0,
    max_distance: f32 = 50.0,
    rolloff: f32 = 1.0,
    attenuation: AttenuationModel = .inverse_distance,
    doppler_factor: f32 = 0.0,
    /// Manual pan `[-1, 1]` used when `mode == .none`.
    pan: f32 = 0.0,
};

pub const SpatialResult = struct {
    gain_l: f32 = 1.0,
    gain_r: f32 = 1.0,
    pitch_scale: f32 = 1.0,
    attenuation: f32 = 1.0,
};

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

fn finiteVec3(v: Vec3, fallback: Vec3) Vec3 {
    return if (std.math.isFinite(v.x) and std.math.isFinite(v.y) and std.math.isFinite(v.z)) v else fallback;
}

pub fn computeSpatial(listener: ListenerState, source: SpatialSource) SpatialResult {
    if (source.mode == .none) {
        const pan = std.math.clamp(finiteOr(source.pan, 0.0), -1.0, 1.0);
        const angle = (pan + 1.0) * (std.math.pi * 0.25);
        return .{
            .gain_l = @cos(angle),
            .gain_r = @sin(angle),
            .pitch_scale = 1.0,
            .attenuation = 1.0,
        };
    }

    const raw_src_pos = finiteVec3(source.position, Vec3.zero);
    const raw_lst_pos = finiteVec3(listener.position, Vec3.zero);
    const src_pos = if (source.mode == .spatial_2d)
        Vec3.init(raw_src_pos.x, raw_src_pos.y, 0.0)
    else
        raw_src_pos;
    const lst_pos = if (source.mode == .spatial_2d)
        Vec3.init(raw_lst_pos.x, raw_lst_pos.y, 0.0)
    else
        raw_lst_pos;

    const delta = src_pos.sub(lst_pos);
    const raw_dist = delta.length();
    const dist = if (std.math.isFinite(raw_dist)) raw_dist else 0.0;
    const min_d = @max(finiteOr(source.min_distance, 1.0), 0.001);
    const max_d = @max(finiteOr(source.max_distance, 50.0), min_d + 0.001);
    const clamped_d = std.math.clamp(dist, min_d, max_d);
    const rolloff = @max(finiteOr(source.rolloff, 1.0), 0.0);

    const raw_atten: f32 = switch (source.attenuation) {
        .none => 1.0,
        .inverse_distance => min_d / (min_d + rolloff * (clamped_d - min_d)),
        .linear => blk: {
            const t = (clamped_d - min_d) / (max_d - min_d);
            break :blk std.math.clamp(1.0 - rolloff * t, 0.0, 1.0);
        },
        .exponential => std.math.pow(f32, @max(clamped_d / min_d, 1.0), -rolloff),
    };
    const atten = if (std.math.isFinite(raw_atten)) std.math.clamp(raw_atten, 0.0, 1.0) else 0.0;

    // Equal-power panning along listener right axis
    var pan: f32 = 0.0;
    if (dist > 1e-4) {
        const dir = delta.scale(1.0 / dist);
        const fwd = finiteVec3(listener.forward, Vec3.forward).normalize();
        const up = finiteVec3(listener.up, Vec3.up).normalize();
        const right = fwd.cross(up).normalize();
        const raw_pan = dir.dot(right);
        if (std.math.isFinite(raw_pan)) {
            // Smooth pan ramp near listener so sound doesn't jump across stereo field at tiny offsets
            const proximity = std.math.clamp(dist / min_d, 0.0, 1.0);
            pan = std.math.clamp(raw_pan * proximity, -1.0, 1.0);
        }
    }

    const angle = (pan + 1.0) * (std.math.pi * 0.25);
    const gain_l = finiteOr(@cos(angle) * atten, 0.0);
    const gain_r = finiteOr(@sin(angle) * atten, 0.0);

    // Doppler shift
    var pitch_scale: f32 = 1.0;
    const doppler_factor = @max(finiteOr(source.doppler_factor, 0.0), 0.0);
    const doppler_scale = @max(finiteOr(listener.doppler_scale, 1.0), 0.0);
    if (doppler_factor > 0.0 and doppler_scale > 0.0 and dist > 1e-4) {
        const dir = delta.scale(1.0 / dist); // listener -> source
        const raw_src_vel = finiteVec3(source.velocity, Vec3.zero);
        const raw_lst_vel = finiteVec3(listener.velocity, Vec3.zero);
        const src_vel = if (source.mode == .spatial_2d)
            Vec3.init(raw_src_vel.x, raw_src_vel.y, 0.0)
        else
            raw_src_vel;
        const lst_vel = if (source.mode == .spatial_2d)
            Vec3.init(raw_lst_vel.x, raw_lst_vel.y, 0.0)
        else
            raw_lst_vel;

        const c = @max(finiteOr(listener.speed_of_sound, 343.3), 10.0);
        const eff = finiteOr(doppler_factor * doppler_scale, 0.0);
        // Positive dot(vel, dir) means moving away from listener / toward source along line of sight.
        const v_ls = std.math.clamp(finiteOr(lst_vel.dot(dir) * eff, 0.0), -c * 0.45, c * 0.45);
        const v_ss = std.math.clamp(finiteOr(src_vel.dot(dir) * eff, 0.0), -c * 0.45, c * 0.45);
        pitch_scale = finiteOr(std.math.clamp((c + v_ls) / (c + v_ss), 0.5, 2.0), 1.0);
    }

    return .{
        .gain_l = gain_l,
        .gain_r = gain_r,
        .pitch_scale = pitch_scale,
        .attenuation = atten,
    };
}

test "computeSpatial handles 2D/3D equal-power panning, distance attenuation, and Doppler" {
    const lst = ListenerState{};

    // Source directly to the right (+X)
    const right_res = computeSpatial(lst, .{
        .mode = .spatial_3d,
        .position = Vec3.init(4.0, 0.0, 0.0),
        .min_distance = 1.0,
        .max_distance = 20.0,
        .attenuation = .inverse_distance,
    });
    try std.testing.expect(right_res.gain_r > 0.9 * right_res.attenuation);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), right_res.gain_l, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), right_res.attenuation, 1e-4);

    // Source directly to the left (-X)
    const left_res = computeSpatial(lst, .{
        .mode = .spatial_2d,
        .position = Vec3.init(-2.0, 0.0, 0.0),
        .min_distance = 1.0,
        .max_distance = 10.0,
        .attenuation = .linear,
    });
    try std.testing.expect(left_res.gain_l > 0.8);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), left_res.gain_r, 1e-4);

    // Source approaching listener -> higher pitch (> 1.0)
    const approach = computeSpatial(lst, .{
        .mode = .spatial_3d,
        .position = Vec3.init(0.0, 0.0, -10.0),
        .velocity = Vec3.init(0.0, 0.0, 50.0), // Moving +Z toward origin
        .doppler_factor = 1.0,
    });
    try std.testing.expect(approach.pitch_scale > 1.1);
}

test "computeSpatial guards NaN and Inf across all listener and source fields" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const bad_lst: ListenerState = .{
        .position = Vec3.init(nan, inf, -inf),
        .velocity = Vec3.init(inf, nan, 0.0),
        .forward = Vec3.init(nan, 0.0, 0.0),
        .up = Vec3.init(0.0, inf, 0.0),
        .doppler_scale = inf,
        .speed_of_sound = nan,
    };
    const cases = [_]SpatialSource{
        .{ .mode = .none, .pan = nan },
        .{ .mode = .none, .pan = inf },
        .{
            .mode = .spatial_3d,
            .position = Vec3.init(inf, nan, 0.0),
            .velocity = Vec3.init(nan, inf, 0.0),
            .min_distance = nan,
            .max_distance = inf,
            .rolloff = inf,
            .attenuation = .exponential,
            .doppler_factor = inf,
        },
        .{
            .mode = .spatial_2d,
            .position = Vec3.init(1.0e38, -1.0e38, 0.0),
            .min_distance = -inf,
            .max_distance = nan,
            .rolloff = nan,
            .attenuation = .inverse_distance,
            .doppler_factor = 1.0,
        },
    };
    for (cases) |src| {
        const res = computeSpatial(bad_lst, src);
        try std.testing.expect(std.math.isFinite(res.gain_l));
        try std.testing.expect(std.math.isFinite(res.gain_r));
        try std.testing.expect(std.math.isFinite(res.pitch_scale));
        try std.testing.expect(std.math.isFinite(res.attenuation));
    }
}
