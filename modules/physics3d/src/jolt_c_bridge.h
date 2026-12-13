#pragma once

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GamiqueJphWorld GamiqueJphWorld;
typedef struct GamiqueJphCharacter GamiqueJphCharacter;

typedef enum GamiqueJphMotionType {
    GAMIQUE_JPH_MOTION_STATIC = 0,
    GAMIQUE_JPH_MOTION_KINEMATIC = 1,
    GAMIQUE_JPH_MOTION_DYNAMIC = 2,
} GamiqueJphMotionType;

typedef enum GamiqueJphShapeKind {
    GAMIQUE_JPH_SHAPE_BOX = 0,
    GAMIQUE_JPH_SHAPE_SPHERE = 1,
    GAMIQUE_JPH_SHAPE_CAPSULE = 2,
    GAMIQUE_JPH_SHAPE_CYLINDER = 3,
} GamiqueJphShapeKind;

typedef enum GamiqueJphGroundState {
    GAMIQUE_JPH_GROUND_ON_GROUND = 0,
    GAMIQUE_JPH_GROUND_ON_STEEP_GROUND = 1,
    GAMIQUE_JPH_GROUND_NOT_SUPPORTED = 2,
    GAMIQUE_JPH_GROUND_IN_AIR = 3,
} GamiqueJphGroundState;

typedef struct GamiqueJphVec3 {
    float x;
    float y;
    float z;
} GamiqueJphVec3;

typedef struct GamiqueJphQuat {
    float x;
    float y;
    float z;
    float w;
} GamiqueJphQuat;

typedef struct GamiqueJphWorldConfig {
    GamiqueJphVec3 gravity;
    uint32_t max_bodies;
    uint32_t max_body_pairs;
    uint32_t max_contact_constraints;
    uint32_t temp_allocator_bytes;
    uint32_t worker_count;
    uint32_t collision_steps;
} GamiqueJphWorldConfig;

typedef struct GamiqueJphBodyDesc {
    GamiqueJphShapeKind shape_kind;
    GamiqueJphVec3 shape_extents; // box: (hx,hy,hz); sphere: (r,0,0); capsule/cyl: (half_h,r,0)
    GamiqueJphMotionType motion_type;
    uint16_t object_layer;
    uint8_t is_sensor;
    uint8_t allow_sleeping;
    GamiqueJphVec3 position;
    GamiqueJphQuat rotation;
    GamiqueJphVec3 linear_velocity;
    GamiqueJphVec3 angular_velocity;
    float friction;
    float restitution;
    float linear_damping;
    float angular_damping;
    float gravity_factor;
    float mass_override;
    uint64_t user_data;
} GamiqueJphBodyDesc;

typedef struct GamiqueJphCharacterDesc {
    GamiqueJphVec3 position;
    GamiqueJphQuat rotation;
    float capsule_half_height;
    float capsule_radius;
    float mass;
    float max_strength;
    float max_slope_angle_rad;
    float step_up_height;
    float stick_to_floor_down;
    float character_padding;
    uint64_t user_data;
} GamiqueJphCharacterDesc;

typedef struct GamiqueJphCharacterState {
    GamiqueJphVec3 position;
    GamiqueJphVec3 linear_velocity;
    GamiqueJphGroundState ground_state;
    GamiqueJphVec3 ground_normal;
    GamiqueJphVec3 ground_velocity;
    uint32_t ground_body_id;
    uint64_t ground_body_user_data;
} GamiqueJphCharacterState;

typedef struct GamiqueJphRayHit {
    uint32_t body_id;
    uint64_t body_user_data;
    GamiqueJphVec3 point;
    GamiqueJphVec3 normal;
    float fraction;
    bool hit;
} GamiqueJphRayHit;

typedef struct GamiqueJphBroadPhaseHit {
    uint32_t body_id;
    uint64_t body_user_data;
} GamiqueJphBroadPhaseHit;

typedef void (*GamiqueJphRayHitCallback)(const GamiqueJphRayHit *hit, void *context);
typedef void (*GamiqueJphBroadPhaseCallback)(const GamiqueJphBroadPhaseHit *hit, void *context);

GamiqueJphWorld *gamique_jph_world_create(const GamiqueJphWorldConfig *config);
void gamique_jph_world_destroy(GamiqueJphWorld *world);
void gamique_jph_world_step(GamiqueJphWorld *world, float dt);
void gamique_jph_world_set_gravity(GamiqueJphWorld *world, GamiqueJphVec3 gravity);
GamiqueJphVec3 gamique_jph_world_get_gravity(const GamiqueJphWorld *world);
uint32_t gamique_jph_world_get_num_active_bodies(const GamiqueJphWorld *world);

uint32_t gamique_jph_body_create(GamiqueJphWorld *world, const GamiqueJphBodyDesc *desc);
void gamique_jph_body_destroy(GamiqueJphWorld *world, uint32_t body_id);
bool gamique_jph_body_is_valid(const GamiqueJphWorld *world, uint32_t body_id);
void gamique_jph_body_get_transform(const GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 *out_pos, GamiqueJphQuat *out_rot);
void gamique_jph_body_set_transform(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 pos, GamiqueJphQuat rot);
GamiqueJphVec3 gamique_jph_body_get_linear_velocity(const GamiqueJphWorld *world, uint32_t body_id);
void gamique_jph_body_set_linear_velocity(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 vel);
GamiqueJphVec3 gamique_jph_body_get_angular_velocity(const GamiqueJphWorld *world, uint32_t body_id);
void gamique_jph_body_set_angular_velocity(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 vel);
void gamique_jph_body_add_force(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 force);
void gamique_jph_body_add_impulse(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 impulse);
uint64_t gamique_jph_body_get_user_data(const GamiqueJphWorld *world, uint32_t body_id);

GamiqueJphCharacter *gamique_jph_character_create(GamiqueJphWorld *world, const GamiqueJphCharacterDesc *desc);
void gamique_jph_character_destroy(GamiqueJphCharacter *character);
void gamique_jph_character_set_velocity(GamiqueJphCharacter *character, GamiqueJphVec3 vel);
void gamique_jph_character_set_position(GamiqueJphCharacter *character, GamiqueJphVec3 pos);
void gamique_jph_character_update(GamiqueJphWorld *world, GamiqueJphCharacter *character, float dt, GamiqueJphVec3 gravity);
void gamique_jph_character_get_state(const GamiqueJphWorld *world, const GamiqueJphCharacter *character, GamiqueJphCharacterState *out_state);

GamiqueJphRayHit gamique_jph_cast_ray_closest(const GamiqueJphWorld *world, GamiqueJphVec3 origin, GamiqueJphVec3 direction);
void gamique_jph_cast_ray_all(const GamiqueJphWorld *world, GamiqueJphVec3 origin, GamiqueJphVec3 direction, GamiqueJphRayHitCallback cb, void *ctx);
void gamique_jph_broadphase_aabb(const GamiqueJphWorld *world, GamiqueJphVec3 min_pt, GamiqueJphVec3 max_pt, GamiqueJphBroadPhaseCallback cb, void *ctx);
void gamique_jph_broadphase_sphere(const GamiqueJphWorld *world, GamiqueJphVec3 center, float radius, GamiqueJphBroadPhaseCallback cb, void *ctx);

#ifdef __cplusplus
}
#endif
