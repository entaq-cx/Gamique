//! Hand-curated, zero-`@cImport` Zig C-ABI bindings matching `jolt_c_bridge.h` verbatim.

pub const World = opaque {};
pub const Character = opaque {};

pub const MotionType = enum(c_int) {
    static = 0,
    kinematic = 1,
    dynamic = 2,
};

pub const ShapeKind = enum(c_int) {
    box = 0,
    sphere = 1,
    capsule = 2,
    cylinder = 3,
};

pub const GroundState = enum(c_int) {
    on_ground = 0,
    on_steep_ground = 1,
    not_supported = 2,
    in_air = 3,
};

pub const Vec3 = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
};

pub const Quat = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
    w: f32 = 1.0,
};

pub const WorldConfig = extern struct {
    gravity: Vec3 = .{ .x = 0.0, .y = -9.81, .z = 0.0 },
    max_bodies: u32 = 4096,
    max_body_pairs: u32 = 8192,
    max_contact_constraints: u32 = 4096,
    temp_allocator_bytes: u32 = 4 * 1024 * 1024,
    worker_count: u32 = 1,
    collision_steps: u32 = 1,
};

pub const BodyDesc = extern struct {
    shape_kind: ShapeKind,
    shape_extents: Vec3,
    motion_type: MotionType,
    object_layer: u16,
    is_sensor: u8,
    allow_sleeping: u8,
    position: Vec3,
    rotation: Quat,
    linear_velocity: Vec3,
    angular_velocity: Vec3,
    friction: f32,
    restitution: f32,
    linear_damping: f32,
    angular_damping: f32,
    gravity_factor: f32,
    mass_override: f32,
    user_data: u64,
};

pub const CharacterDesc = extern struct {
    position: Vec3,
    rotation: Quat,
    capsule_half_height: f32,
    capsule_radius: f32,
    mass: f32,
    max_strength: f32,
    max_slope_angle_rad: f32,
    step_up_height: f32,
    stick_to_floor_down: f32,
    character_padding: f32,
    user_data: u64,
};

pub const CharacterState = extern struct {
    position: Vec3 = .{},
    linear_velocity: Vec3 = .{},
    ground_state: GroundState = .in_air,
    ground_normal: Vec3 = .{ .x = 0, .y = 1, .z = 0 },
    ground_velocity: Vec3 = .{},
    ground_body_id: u32 = 0xFFFF_FFFF,
    ground_body_user_data: u64 = 0,
};

pub const RayHit = extern struct {
    body_id: u32 = 0xFFFF_FFFF,
    body_user_data: u64 = 0,
    point: Vec3 = .{},
    normal: Vec3 = .{},
    fraction: f32 = 0.0,
    hit: bool = false,
};

pub const BroadPhaseHit = extern struct {
    body_id: u32 = 0xFFFF_FFFF,
    body_user_data: u64 = 0,
};

pub const RayHitCallback = *const fn (hit: *const RayHit, context: ?*anyopaque) callconv(.c) void;
pub const BroadPhaseCallback = *const fn (hit: *const BroadPhaseHit, context: ?*anyopaque) callconv(.c) void;

pub extern "c" fn gamique_jph_world_create(config: *const WorldConfig) ?*World;
pub extern "c" fn gamique_jph_world_destroy(world: *World) void;
pub extern "c" fn gamique_jph_world_step(world: *World, dt: f32) void;
pub extern "c" fn gamique_jph_world_set_gravity(world: *World, gravity: Vec3) void;
pub extern "c" fn gamique_jph_world_get_gravity(world: *const World) Vec3;
pub extern "c" fn gamique_jph_world_get_num_active_bodies(world: *const World) u32;

pub extern "c" fn gamique_jph_body_create(world: *World, desc: *const BodyDesc) u32;
pub extern "c" fn gamique_jph_body_destroy(world: *World, body_id: u32) void;
pub extern "c" fn gamique_jph_body_is_valid(world: *const World, body_id: u32) bool;
pub extern "c" fn gamique_jph_body_get_transform(world: *const World, body_id: u32, out_pos: *Vec3, out_rot: *Quat) void;
pub extern "c" fn gamique_jph_body_set_transform(world: *World, body_id: u32, pos: Vec3, rot: Quat) void;
pub extern "c" fn gamique_jph_body_get_linear_velocity(world: *const World, body_id: u32) Vec3;
pub extern "c" fn gamique_jph_body_set_linear_velocity(world: *World, body_id: u32, vel: Vec3) void;
pub extern "c" fn gamique_jph_body_get_angular_velocity(world: *const World, body_id: u32) Vec3;
pub extern "c" fn gamique_jph_body_set_angular_velocity(world: *World, body_id: u32, vel: Vec3) void;
pub extern "c" fn gamique_jph_body_add_force(world: *World, body_id: u32, force: Vec3) void;
pub extern "c" fn gamique_jph_body_add_impulse(world: *World, body_id: u32, impulse: Vec3) void;
pub extern "c" fn gamique_jph_body_get_user_data(world: *const World, body_id: u32) u64;

pub extern "c" fn gamique_jph_character_create(world: *World, desc: *const CharacterDesc) ?*Character;
pub extern "c" fn gamique_jph_character_destroy(character: *Character) void;
pub extern "c" fn gamique_jph_character_set_velocity(character: *Character, vel: Vec3) void;
pub extern "c" fn gamique_jph_character_set_position(character: *Character, pos: Vec3) void;
pub extern "c" fn gamique_jph_character_update(world: *World, character: *Character, dt: f32, gravity: Vec3) void;
pub extern "c" fn gamique_jph_character_get_state(world: *const World, character: *const Character, out_state: *CharacterState) void;

pub extern "c" fn gamique_jph_cast_ray_closest(world: *const World, origin: Vec3, direction: Vec3) RayHit;
pub extern "c" fn gamique_jph_cast_ray_all(world: *const World, origin: Vec3, direction: Vec3, cb: RayHitCallback, ctx: ?*anyopaque) void;
pub extern "c" fn gamique_jph_broadphase_aabb(world: *const World, min_pt: Vec3, max_pt: Vec3, cb: BroadPhaseCallback, ctx: ?*anyopaque) void;
pub extern "c" fn gamique_jph_broadphase_sphere(world: *const World, center: Vec3, radius: f32, cb: BroadPhaseCallback, ctx: ?*anyopaque) void;
