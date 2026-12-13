//! Shared types, handles, descriptors, and query/event structs for `gamique_physics2d`.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");

const Vec2 = math.Vec2;

pub const BodyTag = struct {};
pub const ShapeTag = struct {};
pub const JointTag = struct {};

pub const BodyHandle = core.Handle(BodyTag);
pub const ShapeHandle = core.Handle(ShapeTag);
pub const JointHandle = core.Handle(JointTag);

pub const BodyType = enum(u8) {
    static = 0,
    kinematic = 1,
    dynamic = 2,
};

pub const WorldConfig = struct {
    gravity: Vec2 = Vec2.init(0.0, -9.81),
    worker_count: u32 = 1,
    enable_sleep: bool = true,
    enable_continuous: bool = true,
    restitution_threshold: f32 = 1.0,
    sub_steps: u32 = 4,
};

pub const BodyDesc = struct {
    body_type: BodyType = .dynamic,
    position: Vec2 = Vec2.zero,
    rotation: f32 = 0.0,
    linear_velocity: Vec2 = Vec2.zero,
    angular_velocity: f32 = 0.0,
    linear_damping: f32 = 0.0,
    angular_damping: f32 = 0.0,
    gravity_scale: f32 = 1.0,
    fixed_rotation: bool = false,
    is_bullet: bool = false,
    enable_sleep: bool = true,
    user_data: u64 = 0,
};

pub const Material = struct {
    friction: f32 = 0.6,
    restitution: f32 = 0.0,
    density: f32 = 1.0,
};

pub const Filter = struct {
    category_bits: u64 = 1,
    mask_bits: u64 = std.math.maxInt(u64),
    group_index: i32 = 0,
};

pub const max_polygon_vertices: usize = 8;

pub const ShapeGeometry = union(enum) {
    circle: struct {
        center: Vec2 = Vec2.zero,
        radius: f32,
    },
    box: struct {
        half_width: f32,
        half_height: f32,
        center: Vec2 = Vec2.zero,
        rotation: f32 = 0.0,
    },
    capsule: struct {
        center1: Vec2,
        center2: Vec2,
        radius: f32,
    },
    segment: struct {
        point1: Vec2,
        point2: Vec2,
    },
    polygon: struct {
        vertices: []const Vec2,
        radius: f32 = 0.0,
    },
};

pub const ShapeDesc = struct {
    geometry: ShapeGeometry,
    material: Material = .{},
    filter: Filter = .{},
    is_sensor: bool = false,
    enable_contact_events: bool = false,
    enable_sensor_events: bool = false,
    user_data: u64 = 0,
};

pub const JointDesc = union(enum) {
    distance: struct {
        body_a: BodyHandle,
        body_b: BodyHandle,
        local_anchor_a: Vec2 = Vec2.zero,
        local_anchor_b: Vec2 = Vec2.zero,
        length: f32 = 1.0,
        enable_spring: bool = false,
        hertz: f32 = 4.0,
        damping_ratio: f32 = 0.5,
        enable_limit: bool = false,
        min_length: f32 = 0.0,
        max_length: f32 = 100.0,
        collide_connected: bool = false,
    },
    revolute: struct {
        body_a: BodyHandle,
        body_b: BodyHandle,
        local_anchor_a: Vec2 = Vec2.zero,
        local_anchor_b: Vec2 = Vec2.zero,
        enable_limit: bool = false,
        lower_angle: f32 = 0.0,
        upper_angle: f32 = 0.0,
        enable_motor: bool = false,
        motor_speed: f32 = 0.0,
        max_motor_torque: f32 = 0.0,
        collide_connected: bool = false,
    },
    weld: struct {
        body_a: BodyHandle,
        body_b: BodyHandle,
        local_anchor_a: Vec2 = Vec2.zero,
        local_anchor_b: Vec2 = Vec2.zero,
        reference_angle: f32 = 0.0,
        linear_hertz: f32 = 0.0,
        angular_hertz: f32 = 0.0,
        collide_connected: bool = false,
    },
    prismatic: struct {
        body_a: BodyHandle,
        body_b: BodyHandle,
        local_anchor_a: Vec2 = Vec2.zero,
        local_anchor_b: Vec2 = Vec2.zero,
        local_axis_a: Vec2 = Vec2.unit_x,
        enable_limit: bool = false,
        lower_translation: f32 = 0.0,
        upper_translation: f32 = 0.0,
        enable_motor: bool = false,
        motor_speed: f32 = 0.0,
        max_motor_force: f32 = 0.0,
        collide_connected: bool = false,
    },
};

pub const RayCastHit2D = struct {
    shape: ShapeHandle,
    body: BodyHandle,
    point: Vec2,
    normal: Vec2,
    fraction: f32,
    user_data: u64 = 0,
};

pub const OverlapHit2D = struct {
    shape: ShapeHandle,
    body: BodyHandle,
    user_data: u64 = 0,
};

pub const ContactEvent2D = struct {
    kind: enum { begin_touch, end_touch },
    shape_a: ShapeHandle,
    shape_b: ShapeHandle,
    body_a: BodyHandle,
    body_b: BodyHandle,
};

pub const SensorEvent2D = struct {
    kind: enum { begin_touch, end_touch },
    sensor_shape: ShapeHandle,
    visitor_shape: ShapeHandle,
    sensor_body: BodyHandle,
    visitor_body: BodyHandle,
};

pub const Physics2DStats = struct {
    body_count: usize = 0,
    shape_count: usize = 0,
    joint_count: usize = 0,
    awake_bodies: usize = 0,
    step_count: u64 = 0,
};
