//! Shared types, handles, shapes, character controller settings, and query results for `gamique_physics3d`.

const core = @import("gamique_core");
const math = @import("gamique_math");

const Vec3 = math.Vec3;
const Quat = math.Quat;

pub const BodyTag = struct {};
pub const CharacterTag = struct {};

pub const BodyHandle = core.Handle(BodyTag);
pub const CharacterHandle = core.Handle(CharacterTag);

pub const MotionType = enum(u8) {
    static = 0,
    kinematic = 1,
    dynamic = 2,
};

pub const ObjectLayer = struct {
    pub const non_moving: u16 = 0;
    pub const moving: u16 = 1;
};

pub const WorldConfig = struct {
    gravity: Vec3 = Vec3.init(0.0, -9.81, 0.0),
    max_bodies: u32 = 4096,
    max_body_pairs: u32 = 8192,
    max_contact_constraints: u32 = 4096,
    temp_allocator_bytes: u32 = 4 * 1024 * 1024,
    worker_count: u32 = 1,
    collision_steps: u32 = 1,
};

pub const Shape3D = union(enum) {
    box: struct {
        half_extents: Vec3,
    },
    sphere: struct {
        radius: f32,
    },
    capsule: struct {
        half_height: f32,
        radius: f32,
    },
    cylinder: struct {
        half_height: f32,
        radius: f32,
    },
};

pub const BodyDesc = struct {
    shape: Shape3D,
    motion_type: MotionType = .dynamic,
    object_layer: ?u16 = null,
    position: Vec3 = Vec3.zero,
    rotation: Quat = Quat.identity,
    linear_velocity: Vec3 = Vec3.zero,
    angular_velocity: Vec3 = Vec3.zero,
    friction: f32 = 0.5,
    restitution: f32 = 0.0,
    linear_damping: f32 = 0.05,
    angular_damping: f32 = 0.05,
    gravity_factor: f32 = 1.0,
    mass_override: f32 = 0.0, // <= 0 computes from density/shape
    is_sensor: bool = false,
    allow_sleeping: bool = true,
    user_data: u64 = 0,
};

pub const CharacterDesc = struct {
    position: Vec3 = Vec3.zero,
    rotation: Quat = Quat.identity,
    capsule_half_height: f32 = 0.5,
    capsule_radius: f32 = 0.35,
    mass: f32 = 70.0,
    max_strength: f32 = 100.0,
    max_slope_angle_rad: f32 = 0.8726646, // ~50 deg
    step_up_height: f32 = 0.4,
    stick_to_floor_down: f32 = 0.5,
    character_padding: f32 = 0.02,
    user_data: u64 = 0,
};

pub const GroundState = enum(u8) {
    on_ground = 0,
    on_steep_ground = 1,
    not_supported = 2,
    in_air = 3,
};

pub const CharacterState = struct {
    position: Vec3 = Vec3.zero,
    linear_velocity: Vec3 = Vec3.zero,
    ground_state: GroundState = .in_air,
    ground_normal: Vec3 = Vec3.up,
    ground_velocity: Vec3 = Vec3.zero,
    ground_body: BodyHandle = .invalid,
};

pub const RayCastHit3D = struct {
    body: BodyHandle,
    point: Vec3,
    normal: Vec3,
    fraction: f32,
    user_data: u64 = 0,
};

pub const BroadPhaseHit3D = struct {
    body: BodyHandle,
    user_data: u64 = 0,
};

pub const Physics3DStats = struct {
    body_count: usize = 0,
    character_count: usize = 0,
    active_bodies: usize = 0,
    step_count: u64 = 0,
};
