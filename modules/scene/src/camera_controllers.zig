//! Reusable 2D & 3D Gameplay Camera Controllers:
//! - `CameraTrauma`: quadratic trauma shake with smooth deterministic oscillators.
//! - `CameraController2D`: smooth follow, deadzone, velocity lookahead, world bounds, zoom, trauma.
//! - `FpsCameraController`: yaw/pitch look, head bobbing, sprint FOV smoothing, trauma.
//! - `TpsSpringArmController`: orbit yaw/pitch, smooth lag, `physics3d` raycast collision spring-arm.
//! - `CameraBlendStack2D` & `CameraBlendStack3D`: priority-ordered virtual camera blend stacks.

const std = @import("std");
const math = @import("gamique_math");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");
const physics3d = @import("gamique_physics3d");

fn smoothFactor(smoothing: f32, dt: f32) f32 {
    if (smoothing <= 0.0) return 1.0;
    return 1.0 - @exp(-smoothing * @max(dt, 0.0));
}

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

pub const BlendEase = enum(u8) {
    linear = 0,
    smoothstep = 1,
    cubic_in_out = 2,

    pub fn eval(self: BlendEase, raw_t: f32) f32 {
        const t = std.math.clamp(raw_t, 0.0, 1.0);
        return switch (self) {
            .linear => t,
            .smoothstep => t * t * (3.0 - 2.0 * t),
            .cubic_in_out => if (t < 0.5) 4.0 * t * t * t else 1.0 - std.math.pow(f32, -2.0 * t + 2.0, 3.0) * 0.5,
        };
    }
};

// ---------------------------------------------------------------------------
// Camera Trauma / Screen Shake
// ---------------------------------------------------------------------------

pub const CameraTrauma = struct {
    trauma: f32 = 0.0,
    decay_rate: f32 = 1.6,
    time_s: f32 = 0.0,
    frequency_hz: f32 = 18.0,
    max_offset_2d: math.Vec2 = math.Vec2.init(14.0, 10.0),
    max_roll_2d_rad: f32 = 0.04,
    max_offset_3d: math.Vec3 = math.Vec3.init(0.25, 0.2, 0.15),
    max_pitch_3d_rad: f32 = 0.035,
    max_yaw_3d_rad: f32 = 0.035,

    pub fn addTrauma(self: *CameraTrauma, amount: f32) void {
        if (!std.math.isFinite(amount)) return;
        self.trauma = std.math.clamp(self.trauma + amount, 0.0, 1.0);
    }

    pub fn update(self: *CameraTrauma, dt_s: f32) void {
        if (!std.math.isFinite(dt_s) or dt_s <= 0.0) return;
        self.time_s += dt_s;
        self.trauma = @max(0.0, self.trauma - self.decay_rate * dt_s);
    }

    pub inline fn shakeIntensity(self: *const CameraTrauma) f32 {
        return self.trauma * self.trauma;
    }

    fn osc(t: f32, seed: f32) f32 {
        return (@sin(t + seed * 1.7) * 0.65 + @sin(t * 2.13 + seed * 4.3) * 0.35);
    }

    pub fn sample2D(self: *const CameraTrauma) struct { offset: math.Vec2, roll: f32 } {
        const s = self.shakeIntensity();
        if (s <= 1e-6) return .{ .offset = math.Vec2.zero, .roll = 0.0 };
        const ph = self.time_s * self.frequency_hz;
        return .{
            .offset = math.Vec2.init(
                osc(ph, 1.0) * self.max_offset_2d.x * s,
                osc(ph, 2.0) * self.max_offset_2d.y * s,
            ),
            .roll = osc(ph, 3.0) * self.max_roll_2d_rad * s,
        };
    }

    pub fn sample3D(self: *const CameraTrauma) struct { offset: math.Vec3, pitch: f32, yaw: f32 } {
        const s = self.shakeIntensity();
        if (s <= 1e-6) return .{ .offset = math.Vec3.zero, .pitch = 0.0, .yaw = 0.0 };
        const ph = self.time_s * self.frequency_hz;
        return .{
            .offset = math.Vec3.init(
                osc(ph, 1.0) * self.max_offset_3d.x * s,
                osc(ph, 2.0) * self.max_offset_3d.y * s,
                osc(ph, 3.0) * self.max_offset_3d.z * s,
            ),
            .pitch = osc(ph, 4.0) * self.max_pitch_3d_rad * s,
            .yaw = osc(ph, 5.0) * self.max_yaw_3d_rad * s,
        };
    }
};

// ---------------------------------------------------------------------------
// 2D Gameplay Camera Controller
// ---------------------------------------------------------------------------

pub const CameraController2D = struct {
    position: math.Vec2 = math.Vec2.zero,
    zoom: f32 = 1.0,
    target_zoom: f32 = 1.0,
    rotation: f32 = 0.0,
    follow_smoothing: f32 = 8.0,
    zoom_smoothing: f32 = 6.0,
    deadzone_half_size: math.Vec2 = math.Vec2.init(24.0, 16.0),
    lookahead_scale: f32 = 0.15,
    world_bounds: ?math.Rect = null,
    trauma: CameraTrauma = .{},

    pub fn update(
        self: *CameraController2D,
        dt_s: f32,
        target_pos: math.Vec2,
        target_velocity: math.Vec2,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        const dt = if (std.math.isFinite(dt_s) and dt_s > 0.0) dt_s else 0.0;
        self.trauma.update(dt);

        const lz = smoothFactor(self.zoom_smoothing, dt);
        self.zoom = @max(0.05, self.zoom + (self.target_zoom - self.zoom) * lz);

        const focus = target_pos.add(target_velocity.scale(self.lookahead_scale));
        var desired = self.position;

        // Deadzone box: camera only chases once focus leaves the inner deadzone
        const dx = focus.x - self.position.x;
        const dy = focus.y - self.position.y;
        if (dx > self.deadzone_half_size.x) {
            desired.x = focus.x - self.deadzone_half_size.x;
        } else if (dx < -self.deadzone_half_size.x) {
            desired.x = focus.x + self.deadzone_half_size.x;
        }
        if (dy > self.deadzone_half_size.y) {
            desired.y = focus.y - self.deadzone_half_size.y;
        } else if (dy < -self.deadzone_half_size.y) {
            desired.y = focus.y + self.deadzone_half_size.y;
        }

        const lf = smoothFactor(self.follow_smoothing, dt);
        self.position = self.position.lerp(desired, lf);

        // Clamp camera center inside world_bounds accounting for viewport half-extents
        if (self.world_bounds) |b| {
            const eff_z = @max(self.zoom, 0.05);
            const hw = (@max(viewport_w, 1.0) * 0.5) / eff_z;
            const hh = (@max(viewport_h, 1.0) * 0.5) / eff_z;
            if (b.w > hw * 2.0) {
                self.position.x = std.math.clamp(self.position.x, b.x + hw, b.x + b.w - hw);
            } else {
                self.position.x = b.x + b.w * 0.5;
            }
            if (b.h > hh * 2.0) {
                self.position.y = std.math.clamp(self.position.y, b.y + hh, b.y + b.h - hh);
            } else {
                self.position.y = b.y + b.h * 0.5;
            }
        }
    }

    pub fn applyToCamera2D(self: *const CameraController2D, cam: *render2d.Camera2D) void {
        const shake = self.trauma.sample2D();
        cam.position = self.position.add(shake.offset);
        cam.zoom = @max(self.zoom, 0.05);
        cam.rotation = self.rotation + shake.roll;
    }
};

// ---------------------------------------------------------------------------
// 3D FPS Camera Controller
// ---------------------------------------------------------------------------

pub const FpsCameraController = struct {
    position: math.Vec3 = math.Vec3.init(0.0, 1.7, 0.0),
    yaw_rad: f32 = 0.0,
    pitch_rad: f32 = 0.0,
    min_pitch_rad: f32 = -1.48,
    max_pitch_rad: f32 = 1.48,
    base_fov_deg: f32 = 75.0,
    sprint_fov_deg: f32 = 88.0,
    current_fov_deg: f32 = 75.0,
    fov_smoothing: f32 = 10.0,
    bob_frequency_hz: f32 = 9.0,
    bob_amplitude_y: f32 = 0.05,
    bob_phase: f32 = 0.0,
    bob_offset_y: f32 = 0.0,
    trauma: CameraTrauma = .{},

    pub fn addLookDelta(self: *FpsCameraController, delta_yaw: f32, delta_pitch: f32) void {
        self.yaw_rad += delta_yaw;
        self.pitch_rad = std.math.clamp(self.pitch_rad + delta_pitch, self.min_pitch_rad, self.max_pitch_rad);
    }

    pub fn forwardDir(self: *const FpsCameraController) math.Vec3 {
        const cp = @cos(self.pitch_rad);
        return math.Vec3.init(@sin(self.yaw_rad) * cp, @sin(self.pitch_rad), -@cos(self.yaw_rad) * cp).normalize();
    }

    pub fn update(self: *FpsCameraController, dt_s: f32, eye_position: math.Vec3, move_speed_norm: f32, sprinting: bool) void {
        const dt = if (std.math.isFinite(dt_s) and dt_s > 0.0) dt_s else 0.0;
        self.trauma.update(dt);
        self.position = eye_position;

        const target_fov = if (sprinting) self.sprint_fov_deg else self.base_fov_deg;
        self.current_fov_deg += (target_fov - self.current_fov_deg) * smoothFactor(self.fov_smoothing, dt);

        if (move_speed_norm > 0.05) {
            self.bob_phase += dt * self.bob_frequency_hz * std.math.clamp(move_speed_norm, 0.25, 2.0);
            self.bob_offset_y = @sin(self.bob_phase) * self.bob_amplitude_y;
        } else {
            self.bob_offset_y += (0.0 - self.bob_offset_y) * smoothFactor(10.0, dt);
            if (@abs(self.bob_offset_y) < 1e-4) {
                self.bob_offset_y = 0.0;
                self.bob_phase = 0.0;
            }
        }
    }

    pub fn applyToCamera3D(self: *const FpsCameraController, cam: *render3d.Camera3D) void {
        const shake = self.trauma.sample3D();
        const yaw = self.yaw_rad + shake.yaw;
        const pitch = std.math.clamp(self.pitch_rad + shake.pitch, self.min_pitch_rad, self.max_pitch_rad);
        const cp = @cos(pitch);
        const fwd = math.Vec3.init(@sin(yaw) * cp, @sin(pitch), -@cos(yaw) * cp).normalize();
        const eye = self.position.add(math.Vec3.init(shake.offset.x, shake.offset.y + self.bob_offset_y, shake.offset.z));
        cam.position = eye;
        cam.target = eye.add(fwd);
        cam.fov_y_degrees = self.current_fov_deg;
        cam.up = math.Vec3.unit_y;
    }
};

// ---------------------------------------------------------------------------
// 3D TPS Collision Spring-Arm Controller
// ---------------------------------------------------------------------------

pub const TpsSpringArmController = struct {
    pivot_offset: math.Vec3 = math.Vec3.init(0.0, 1.6, 0.0),
    yaw_rad: f32 = 0.0,
    pitch_rad: f32 = -0.35,
    min_pitch_rad: f32 = -1.35,
    max_pitch_rad: f32 = 0.9,
    target_arm_length: f32 = 5.0,
    current_arm_length: f32 = 5.0,
    min_arm_length: f32 = 0.6,
    max_arm_length: f32 = 12.0,
    probe_margin: f32 = 0.25,
    extend_smoothing: f32 = 6.0,
    follow_smoothing: f32 = 12.0,
    smoothed_pivot: math.Vec3 = math.Vec3.zero,
    initialized: bool = false,
    camera_pos: math.Vec3 = math.Vec3.init(0.0, 2.0, 5.0),
    camera_target: math.Vec3 = math.Vec3.zero,
    fov_y_deg: f32 = 60.0,
    trauma: CameraTrauma = .{},

    pub fn addOrbitDelta(self: *TpsSpringArmController, delta_yaw: f32, delta_pitch: f32) void {
        self.yaw_rad += delta_yaw;
        self.pitch_rad = std.math.clamp(self.pitch_rad + delta_pitch, self.min_pitch_rad, self.max_pitch_rad);
    }

    pub fn setArmLength(self: *TpsSpringArmController, length: f32) void {
        const min_arm = @max(finiteOr(self.min_arm_length, 0.6), 0.0);
        const max_arm = @max(finiteOr(self.max_arm_length, 12.0), min_arm);
        self.target_arm_length = std.math.clamp(finiteOr(length, min_arm), min_arm, max_arm);
    }

    pub fn updateWithPhysics(
        self: *TpsSpringArmController,
        dt_s: f32,
        target_pos: math.Vec3,
        phys_world: ?*const physics3d.World,
    ) void {
        const dt = if (std.math.isFinite(dt_s) and dt_s > 0.0) dt_s else 0.0;
        self.trauma.update(dt);

        const min_arm = @max(finiteOr(self.min_arm_length, 0.6), 0.0);
        const max_arm = @max(finiteOr(self.max_arm_length, 12.0), min_arm);
        const target_arm = std.math.clamp(finiteOr(self.target_arm_length, min_arm), min_arm, max_arm);

        const desired_pivot = target_pos.add(self.pivot_offset);
        if (!self.initialized) {
            self.smoothed_pivot = desired_pivot;
            self.current_arm_length = target_arm;
            self.initialized = true;
        } else {
            self.smoothed_pivot = self.smoothed_pivot.lerp(desired_pivot, smoothFactor(self.follow_smoothing, dt));
        }

        const cp = @cos(self.pitch_rad);
        // Direction from pivot backward toward camera
        const back_dir = math.Vec3.init(
            @sin(self.yaw_rad) * cp,
            -@sin(self.pitch_rad),
            @cos(self.yaw_rad) * cp,
        ).normalize();

        var allowed_len = target_arm;
        if (phys_world) |pw| {
            const ray_dir = back_dir.scale(target_arm + self.probe_margin);
            if (pw.castRayClosest(self.smoothed_pivot, ray_dir)) |hit| {
                const hit_dist = hit.point.sub(self.smoothed_pivot).length();
                allowed_len = std.math.clamp(hit_dist - self.probe_margin, min_arm, target_arm);
            }
        }

        if (allowed_len < self.current_arm_length) {
            // Retract immediately so camera never clips inside geometry
            self.current_arm_length = allowed_len;
        } else {
            // Smoothly extend back when obstacle clears
            self.current_arm_length += (allowed_len - self.current_arm_length) * smoothFactor(self.extend_smoothing, dt);
        }

        self.camera_target = self.smoothed_pivot;
        self.camera_pos = self.smoothed_pivot.add(back_dir.scale(self.current_arm_length));
    }

    pub fn applyToCamera3D(self: *const TpsSpringArmController, cam: *render3d.Camera3D) void {
        const shake = self.trauma.sample3D();
        cam.position = self.camera_pos.add(shake.offset);
        cam.target = self.camera_target;
        cam.fov_y_degrees = self.fov_y_deg;
        cam.up = math.Vec3.unit_y;
    }
};

// ---------------------------------------------------------------------------
// Priority-Ordered Virtual Camera Blend Stacks
// ---------------------------------------------------------------------------

pub const VirtualCam2D = struct {
    id: u32,
    priority: i32 = 0,
    position: math.Vec2 = math.Vec2.zero,
    zoom: f32 = 1.0,
    rotation: f32 = 0.0,
};

pub const CameraBlendStack2D = struct {
    const max_cams: usize = 8;
    cams: [max_cams]?VirtualCam2D = @splat(null),
    active_id: ?u32 = null,
    from_state: VirtualCam2D = .{ .id = 0 },
    current: VirtualCam2D = .{ .id = 0 },
    blend_elapsed: f32 = 0.0,
    blend_duration: f32 = 0.0,
    ease: BlendEase = .smoothstep,

    pub fn setCamera(self: *CameraBlendStack2D, cam: VirtualCam2D) void {
        for (&self.cams) |*slot| {
            if (slot.*) |*c| {
                if (c.id == cam.id) {
                    c.* = cam;
                    return;
                }
            }
        }
        for (&self.cams) |*slot| {
            if (slot.* == null) {
                slot.* = cam;
                return;
            }
        }
    }

    pub fn removeCamera(self: *CameraBlendStack2D, id: u32) void {
        for (&self.cams) |*slot| {
            if (slot.*) |c| {
                if (c.id == id) slot.* = null;
            }
        }
    }

    pub fn update(self: *CameraBlendStack2D, dt_s: f32, default_blend_s: f32) void {
        var best: ?VirtualCam2D = null;
        for (self.cams) |slot| {
            if (slot) |c| {
                if (best == null or c.priority > best.?.priority) best = c;
            }
        }
        const target = best orelse {
            self.active_id = null;
            self.blend_elapsed = 0.0;
            self.blend_duration = 0.0;
            return;
        };
        if (self.active_id == null) {
            self.active_id = target.id;
            self.current = target;
            self.from_state = target;
            self.blend_duration = 0.0;
            self.blend_elapsed = 0.0;
            return;
        }
        if (target.id != self.active_id.?) {
            self.from_state = self.current;
            self.active_id = target.id;
            self.blend_elapsed = 0.0;
            self.blend_duration = @max(default_blend_s, 0.0);
        }

        if (self.blend_duration <= 1e-5) {
            self.current = target;
            return;
        }
        self.blend_elapsed = @min(self.blend_duration, self.blend_elapsed + @max(dt_s, 0.0));
        const alpha = self.ease.eval(self.blend_elapsed / self.blend_duration);
        const rot_diff = @mod(target.rotation - self.from_state.rotation + std.math.pi, std.math.tau) - std.math.pi;
        self.current = .{
            .id = target.id,
            .priority = target.priority,
            .position = self.from_state.position.lerp(target.position, alpha),
            .zoom = self.from_state.zoom + (target.zoom - self.from_state.zoom) * alpha,
            .rotation = self.from_state.rotation + rot_diff * alpha,
        };
    }

    pub fn applyToCamera2D(self: *const CameraBlendStack2D, cam: *render2d.Camera2D) void {
        cam.position = self.current.position;
        cam.zoom = @max(self.current.zoom, 0.05);
        cam.rotation = self.current.rotation;
    }
};

pub const VirtualCam3D = struct {
    id: u32,
    priority: i32 = 0,
    position: math.Vec3 = math.Vec3.init(0, 2, 5),
    target: math.Vec3 = math.Vec3.zero,
    fov_y_degrees: f32 = 60.0,
    near: f32 = 0.1,
    far: f32 = 500.0,
};

pub const CameraBlendStack3D = struct {
    const max_cams: usize = 8;
    cams: [max_cams]?VirtualCam3D = @splat(null),
    active_id: ?u32 = null,
    from_state: VirtualCam3D = .{ .id = 0 },
    current: VirtualCam3D = .{ .id = 0 },
    blend_elapsed: f32 = 0.0,
    blend_duration: f32 = 0.0,
    ease: BlendEase = .smoothstep,

    pub fn setCamera(self: *CameraBlendStack3D, cam: VirtualCam3D) void {
        for (&self.cams) |*slot| {
            if (slot.*) |*c| {
                if (c.id == cam.id) {
                    c.* = cam;
                    return;
                }
            }
        }
        for (&self.cams) |*slot| {
            if (slot.* == null) {
                slot.* = cam;
                return;
            }
        }
    }

    pub fn removeCamera(self: *CameraBlendStack3D, id: u32) void {
        for (&self.cams) |*slot| {
            if (slot.*) |c| {
                if (c.id == id) slot.* = null;
            }
        }
    }

    pub fn update(self: *CameraBlendStack3D, dt_s: f32, default_blend_s: f32) void {
        var best: ?VirtualCam3D = null;
        for (self.cams) |slot| {
            if (slot) |c| {
                if (best == null or c.priority > best.?.priority) best = c;
            }
        }
        const target = best orelse {
            self.active_id = null;
            self.blend_elapsed = 0.0;
            self.blend_duration = 0.0;
            return;
        };
        if (self.active_id == null) {
            self.active_id = target.id;
            self.current = target;
            self.from_state = target;
            self.blend_duration = 0.0;
            self.blend_elapsed = 0.0;
            return;
        }
        if (target.id != self.active_id.?) {
            self.from_state = self.current;
            self.active_id = target.id;
            self.blend_elapsed = 0.0;
            self.blend_duration = @max(default_blend_s, 0.0);
        }

        if (self.blend_duration <= 1e-5) {
            self.current = target;
            return;
        }
        self.blend_elapsed = @min(self.blend_duration, self.blend_elapsed + @max(dt_s, 0.0));
        const alpha = self.ease.eval(self.blend_elapsed / self.blend_duration);
        self.current = .{
            .id = target.id,
            .priority = target.priority,
            .position = self.from_state.position.lerp(target.position, alpha),
            .target = self.from_state.target.lerp(target.target, alpha),
            .fov_y_degrees = self.from_state.fov_y_degrees + (target.fov_y_degrees - self.from_state.fov_y_degrees) * alpha,
            .near = self.from_state.near + (target.near - self.from_state.near) * alpha,
            .far = self.from_state.far + (target.far - self.from_state.far) * alpha,
        };
    }

    pub fn applyToCamera3D(self: *const CameraBlendStack3D, cam: *render3d.Camera3D) void {
        cam.position = self.current.position;
        cam.target = self.current.target;
        cam.fov_y_degrees = self.current.fov_y_degrees;
        cam.near = self.current.near;
        cam.far = self.current.far;
    }
};

test "camera controllers handle inverted TPS arm, FPS bob decay, and 2D shortest-angle blend + reset" {
    // 1. TPS spring arm with inverted target < min does not panic against physics geometry.
    var pw = try physics3d.World.init(std.testing.allocator, std.testing.io, .{});
    defer pw.deinit();
    _ = try pw.createBody(.{
        .motion_type = .static,
        .position = math.Vec3.init(0.0, 1.6, 2.0),
        .shape = .{ .box = .{ .half_extents = math.Vec3.splat(1.0) } },
    });
    var tps: TpsSpringArmController = .{
        .min_arm_length = 4.0,
        .target_arm_length = 1.0, // inverted via direct field edit
        .max_arm_length = 8.0,
        .yaw_rad = 0.0,
        .pitch_rad = 0.0,
    };
    tps.updateWithPhysics(1.0 / 60.0, math.Vec3.zero, &pw);
    try std.testing.expect(tps.current_arm_length >= 4.0);

    // 2. FPS head bob decays cleanly back to 0.0 when stopping mid-stride.
    var fps: FpsCameraController = .{};
    for (0..10) |_| fps.update(1.0 / 60.0, math.Vec3.init(0, 1.7, 0), 1.0, false);
    try std.testing.expect(@abs(fps.bob_offset_y) > 1e-3);
    for (0..120) |_| fps.update(1.0 / 60.0, math.Vec3.init(0, 1.7, 0), 0.0, false);
    try std.testing.expectEqual(@as(f32, 0.0), fps.bob_offset_y);
    try std.testing.expectEqual(@as(f32, 0.0), fps.bob_phase);

    // 3. CameraBlendStack2D interpolates shortest angle across +-pi and resets active_id when empty.
    var stack: CameraBlendStack2D = .{ .ease = .linear };
    stack.setCamera(.{ .id = 1, .priority = 1, .rotation = std.math.pi - 0.1 });
    stack.update(0.016, 1.0);
    stack.setCamera(.{ .id = 2, .priority = 2, .rotation = -std.math.pi + 0.1 });
    stack.update(0.5, 1.0);
    try std.testing.expect(@abs(@abs(stack.current.rotation) - std.math.pi) < 0.05);

    stack.removeCamera(1);
    stack.removeCamera(2);
    stack.update(0.016, 1.0);
    try std.testing.expect(stack.active_id == null);
}
