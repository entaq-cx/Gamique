//! Shared particle types, emitter descriptors, gradients/curves LUT baking,
//! flipbook UV helpers, and GPU uniform/buffer layouts.

const std = @import("std");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

pub const lut_resolution: usize = 64;
pub const lut_vec4_count: usize = lut_resolution + lut_resolution / 4; // 64 colors + 16 packed size vec4s = 80
pub const max_gradient_stops: usize = 8;

pub const EmitterShape = enum(u32) {
    point = 0,
    sphere = 1,
    hemisphere = 2,
    box = 3,
    cone = 4,
    circle2d = 5,
    ring2d = 6,
    edge = 7,
};

pub const RenderMode = enum(u32) {
    billboard_3d = 0,
    stretched_3d = 1,
    quad_2d = 2,
};

pub const BlendMode = enum(u8) {
    alpha = 0,
    additive = 1,
};

pub const ColorStop = struct {
    t: f32,
    color: math.Color,
};

pub const ColorGradient = struct {
    stops: [max_gradient_stops]ColorStop = blk: {
        var s: [max_gradient_stops]ColorStop = undefined;
        for (&s) |*item| item.* = .{ .t = 1.0, .color = math.Color.white };
        s[0] = .{ .t = 0.0, .color = math.Color.white };
        s[1] = .{ .t = 1.0, .color = math.Color.rgba(1.0, 1.0, 1.0, 0.0) };
        break :blk s;
    },
    count: usize = 2,

    pub fn constant(c: math.Color) ColorGradient {
        var g: ColorGradient = .{ .count = 2 };
        g.stops[0] = .{ .t = 0.0, .color = c };
        g.stops[1] = .{ .t = 1.0, .color = c };
        return g;
    }

    pub fn twoStop(a: math.Color, b: math.Color) ColorGradient {
        var g: ColorGradient = .{ .count = 2 };
        g.stops[0] = .{ .t = 0.0, .color = a };
        g.stops[1] = .{ .t = 1.0, .color = b };
        return g;
    }

    pub fn sample(self: *const ColorGradient, raw_t: f32) math.Color {
        if (self.count == 0) return math.Color.white;
        const t = std.math.clamp(raw_t, 0.0, 1.0);
        if (self.count == 1 or t <= self.stops[0].t) return self.stops[0].color;
        const last = self.stops[self.count - 1];
        if (t >= last.t) return last.color;
        var i: usize = 0;
        while (i + 1 < self.count and self.stops[i + 1].t < t) : (i += 1) {}
        const s0 = self.stops[i];
        const s1 = self.stops[i + 1];
        const span = s1.t - s0.t;
        const u = if (span > 1e-6) std.math.clamp((t - s0.t) / span, 0.0, 1.0) else 0.0;
        return math.Color.rgba(
            s0.color.r + (s1.color.r - s0.color.r) * u,
            s0.color.g + (s1.color.g - s0.color.g) * u,
            s0.color.b + (s1.color.b - s0.color.b) * u,
            s0.color.a + (s1.color.a - s0.color.a) * u,
        );
    }

    pub fn bakeLut(self: *const ColorGradient, out: *[lut_resolution][4]f32) void {
        for (0..lut_resolution) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(lut_resolution - 1));
            const c = self.sample(t);
            out[i] = .{ c.r, c.g, c.b, c.a };
        }
    }
};

pub const SizeStop = struct {
    t: f32,
    size: f32,
};

pub const SizeCurve = struct {
    stops: [max_gradient_stops]SizeStop = blk: {
        var s: [max_gradient_stops]SizeStop = undefined;
        for (&s) |*item| item.* = .{ .t = 1.0, .size = 0.0 };
        s[0] = .{ .t = 0.0, .size = 1.0 };
        s[1] = .{ .t = 1.0, .size = 0.0 };
        break :blk s;
    },
    count: usize = 2,

    pub fn constant(val: f32) SizeCurve {
        var c: SizeCurve = .{ .count = 2 };
        c.stops[0] = .{ .t = 0.0, .size = val };
        c.stops[1] = .{ .t = 1.0, .size = val };
        return c;
    }

    pub fn sample(self: *const SizeCurve, raw_t: f32) f32 {
        if (self.count == 0) return 1.0;
        const t = std.math.clamp(raw_t, 0.0, 1.0);
        if (self.count == 1 or t <= self.stops[0].t) return self.stops[0].size;
        const last = self.stops[self.count - 1];
        if (t >= last.t) return last.size;
        var i: usize = 0;
        while (i + 1 < self.count and self.stops[i + 1].t < t) : (i += 1) {}
        const s0 = self.stops[i];
        const s1 = self.stops[i + 1];
        const span = s1.t - s0.t;
        const u = if (span > 1e-6) std.math.clamp((t - s0.t) / span, 0.0, 1.0) else 0.0;
        return s0.size + (s1.size - s0.size) * u;
    }

    pub fn bakeLut(self: *const SizeCurve, out: *[lut_resolution]f32) void {
        for (0..lut_resolution) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(lut_resolution - 1));
            out[i] = @max(self.sample(t), 0.0);
        }
    }
};

pub const FlipbookConfig = struct {
    cols: u32 = 1,
    rows: u32 = 1,
    total_frames: u32 = 1,
    speed: f32 = 1.0,

    pub fn uvRect(self: FlipbookConfig, frame_index: u32) [4]f32 {
        const cols = @max(self.cols, 1);
        const rows = @max(self.rows, 1);
        const total = @max(self.total_frames, 1);
        const f = @min(frame_index, total - 1);
        const fx = f % cols;
        const fy = f / cols;
        const cw = 1.0 / @as(f32, @floatFromInt(cols));
        const ch = 1.0 / @as(f32, @floatFromInt(rows));
        return .{
            @as(f32, @floatFromInt(fx)) * cw,
            @as(f32, @floatFromInt(fy)) * ch,
            @as(f32, @floatFromInt(fx + 1)) * cw,
            @as(f32, @floatFromInt(fy + 1)) * ch,
        };
    }
};

pub const ForceFieldConfig = struct {
    gravity: math.Vec3 = math.Vec3.init(0.0, -9.81, 0.0),
    drag: f32 = 0.25,
    curl_strength: f32 = 0.0,
    curl_frequency: f32 = 0.5,
    curl_speed: f32 = 0.5,
    attractor_pos: math.Vec3 = math.Vec3.zero,
    attractor_strength: f32 = 0.0,
    vortex_axis: math.Vec3 = math.Vec3.unit_y,
    vortex_strength: f32 = 0.0,
};

pub const EmitterConfig = struct {
    is_2d: bool = false,
    position: math.Vec3 = math.Vec3.zero,
    shape: EmitterShape = .cone,
    shape_extents: math.Vec3 = math.Vec3.init(0.3, 0.3, 0.3),
    cone_angle_rad: f32 = 0.45,
    base_direction: math.Vec3 = math.Vec3.unit_y,
    speed_min: f32 = 2.0,
    speed_max: f32 = 5.0,
    life_min: f32 = 0.6,
    life_max: f32 = 1.8,
    size_min: f32 = 0.15,
    size_max: f32 = 0.35,
    base_size_scale: f32 = 0.25,
    rotation_min: f32 = 0.0,
    rotation_max: f32 = std.math.pi * 2.0,
    angular_vel_max: f32 = 1.5,
    emit_rate: f32 = 250.0,
    max_particles: u32 = 4096,
    render_mode: RenderMode = .billboard_3d,
    blend_mode: BlendMode = .additive,
    stretch_factor: f32 = 0.08,
    soft_depth_fade: f32 = 0.0,
    use_soft_disc: bool = true,
    alpha_clip: f32 = 0.005,
    color_over_life: ColorGradient = ColorGradient.twoStop(
        math.Color.rgba(1.0, 0.75, 0.25, 1.0),
        math.Color.rgba(1.0, 0.15, 0.05, 0.0),
    ),
    size_over_life: SizeCurve = .{},
    flipbook: FlipbookConfig = .{},
    forces: ForceFieldConfig = .{},
};

/// 64-byte GPU particle payload matching `particle_emit.comp`, `particle_sim.comp`, and `particle_render.vert`.
pub const GpuParticle = extern struct {
    pos_age: [4]f32 = .{ 0, 0, 0, 0 },
    vel_life: [4]f32 = .{ 0, 0, 0, 0 },
    color: [4]f32 = .{ 1, 1, 1, 1 },
    size_rot_aux: [4]f32 = .{ 0.1, 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(GpuParticle) == 64);
}

pub const EmitUniform = extern struct {
    emitter_pos_shape: [4]f32,
    shape_extents_angle: [4]f32,
    base_vel_speed: [4]f32,
    life_size_range: [4]f32,
    rot_speed_extra: [4]f32,
    spawn_color: [4]f32,
    counts_seed: [4]u32,
};

pub const SimUniform = extern struct {
    gravity_drag: [4]f32,
    curl_params: [4]f32,
    attractor_pos_str: [4]f32,
    vortex_axis_str: [4]f32,
    sim_dt_size: [4]f32,
    sim_counts: [4]u32,
};

pub const RenderVertUniform = extern struct {
    view_proj: math.Mat4,
    view_mat: math.Mat4,
    cam_right_mode: [4]f32,
    cam_up_stretch: [4]f32,
    flipbook_dims: [4]u32,
};

pub const RenderFragUniform = extern struct {
    depth_fade_params: [4]f32,
    screen_params: [4]f32,
};

pub const ParticleShaderBundle = struct {
    emit_comp: rhi.ComputePipelineDesc,
    sim_comp: rhi.ComputePipelineDesc,
    render_vert: rhi.ShaderDesc,
    render_frag: rhi.ShaderDesc,
};

pub fn packCombinedLut(color_grad: *const ColorGradient, size_curve: *const SizeCurve, out: *[lut_vec4_count][4]f32) void {
    var colors: [lut_resolution][4]f32 = undefined;
    var sizes: [lut_resolution]f32 = undefined;
    color_grad.bakeLut(&colors);
    size_curve.bakeLut(&sizes);
    for (0..lut_resolution) |i| {
        out[i] = colors[i];
    }
    for (0..(lut_resolution / 4)) |i| {
        out[lut_resolution + i] = .{
            sizes[i * 4 + 0],
            sizes[i * 4 + 1],
            sizes[i * 4 + 2],
            sizes[i * 4 + 3],
        };
    }
}
