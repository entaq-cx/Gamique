#include "jolt_c_bridge.h"

#include <Jolt/Jolt.h>
#include <Jolt/RegisterTypes.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Core/JobSystemThreadPool.h>
#include <Jolt/Physics/PhysicsSettings.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/Collision/Shape/CylinderShape.h>
#include <Jolt/Physics/Collision/Shape/RotatedTranslatedShape.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseQuery.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>

#include <atomic>
#include <cmath>
#include <mutex>

JPH_SUPPRESS_WARNINGS

using namespace JPH;

namespace {

static std::mutex g_jolt_init_mutex;
static int g_jolt_ref_count = 0;

void EnsureJoltInitialized() {
    std::lock_guard<std::mutex> lock(g_jolt_init_mutex);
    if (g_jolt_ref_count == 0) {
        RegisterDefaultAllocator();
        Factory::sInstance = new Factory();
        RegisterTypes();
    }
    ++g_jolt_ref_count;
}

void ReleaseJoltInitialized() {
    std::lock_guard<std::mutex> lock(g_jolt_init_mutex);
    if (g_jolt_ref_count > 0) {
        --g_jolt_ref_count;
        if (g_jolt_ref_count == 0) {
            UnregisterTypes();
            delete Factory::sInstance;
            Factory::sInstance = nullptr;
        }
    }
}

namespace Layers {
    static constexpr ObjectLayer NON_MOVING = 0;
    static constexpr ObjectLayer MOVING = 1;
    static constexpr ObjectLayer NUM_LAYERS = 2;
}

namespace BroadPhaseLayers {
    static constexpr BroadPhaseLayer NON_MOVING(0);
    static constexpr BroadPhaseLayer MOVING(1);
    static constexpr uint NUM_LAYERS(2);
}

class BPLayerInterfaceImpl final : public BroadPhaseLayerInterface {
public:
    BPLayerInterfaceImpl() {
        mObjectToBroadPhase[Layers::NON_MOVING] = BroadPhaseLayers::NON_MOVING;
        mObjectToBroadPhase[Layers::MOVING] = BroadPhaseLayers::MOVING;
    }

    uint GetNumBroadPhaseLayers() const override {
        return BroadPhaseLayers::NUM_LAYERS;
    }

    BroadPhaseLayer GetBroadPhaseLayer(ObjectLayer inLayer) const override {
        return inLayer < Layers::NUM_LAYERS ? mObjectToBroadPhase[inLayer] : BroadPhaseLayers::MOVING;
    }

#if defined(JPH_EXTERNAL_PROFILE) || defined(JPH_PROFILE_ENABLED)
    const char *GetBroadPhaseLayerName(BroadPhaseLayer inLayer) const override {
        switch (static_cast<BroadPhaseLayer::Type>(inLayer)) {
            case static_cast<BroadPhaseLayer::Type>(BroadPhaseLayers::NON_MOVING): return "NON_MOVING";
            case static_cast<BroadPhaseLayer::Type>(BroadPhaseLayers::MOVING): return "MOVING";
            default: return "INVALID";
        }
    }
#endif

private:
    BroadPhaseLayer mObjectToBroadPhase[Layers::NUM_LAYERS];
};

class ObjectVsBroadPhaseLayerFilterImpl final : public ObjectVsBroadPhaseLayerFilter {
public:
    bool ShouldCollide(ObjectLayer inLayer1, BroadPhaseLayer inLayer2) const override {
        if (inLayer1 == Layers::NON_MOVING) return inLayer2 == BroadPhaseLayers::MOVING;
        return true;
    }
};

class ObjectLayerPairFilterImpl final : public ObjectLayerPairFilter {
public:
    bool ShouldCollide(ObjectLayer inObject1, ObjectLayer inObject2) const override {
        if (inObject1 == Layers::NON_MOVING) return inObject2 == Layers::MOVING;
        return true;
    }
};

inline Vec3 ToJphVec3(GamiqueJphVec3 v) { return Vec3(v.x, v.y, v.z); }
inline GamiqueJphVec3 FromJphVec3(Vec3Arg v) { return { v.GetX(), v.GetY(), v.GetZ() }; }
inline Quat ToJphQuat(GamiqueJphQuat q) {
    Quat raw(q.x, q.y, q.z, q.w);
    float len_sq = raw.LengthSq();
    if (!(len_sq > 1e-12f) || !std::isfinite(len_sq)) {
        return Quat::sIdentity();
    }
    return raw.Normalized();
}
inline GamiqueJphQuat FromJphQuat(QuatArg q) { return { q.GetX(), q.GetY(), q.GetZ(), q.GetW() }; }

} // namespace

struct GamiqueJphWorld {
    BPLayerInterfaceImpl bp_interface;
    ObjectVsBroadPhaseLayerFilterImpl obj_vs_bp_filter;
    ObjectLayerPairFilterImpl obj_pair_filter;
    TempAllocatorImpl temp_allocator;
    JobSystemThreadPool job_system;
    PhysicsSystem system;
    uint32_t collision_steps;

    explicit GamiqueJphWorld(const GamiqueJphWorldConfig &cfg)
        : temp_allocator(cfg.temp_allocator_bytes > 0 ? cfg.temp_allocator_bytes : 4 * 1024 * 1024)
        , job_system(cMaxPhysicsJobs, cMaxPhysicsBarriers, cfg.worker_count > 1 ? static_cast<int>(cfg.worker_count - 1) : 0)
        , collision_steps(cfg.collision_steps > 0 ? cfg.collision_steps : 1)
    {
        uint32_t max_bodies = cfg.max_bodies > 0 ? cfg.max_bodies : 4096;
        uint32_t max_pairs = cfg.max_body_pairs > 0 ? cfg.max_body_pairs : 8192;
        uint32_t max_constraints = cfg.max_contact_constraints > 0 ? cfg.max_contact_constraints : 4096;
        system.Init(max_bodies, 0, max_pairs, max_constraints, bp_interface, obj_vs_bp_filter, obj_pair_filter);
        system.SetGravity(ToJphVec3(cfg.gravity));
    }
};

struct GamiqueJphCharacter {
    Ref<CharacterVirtual> impl;
    float step_up_height;
    float stick_to_floor_down;
};

extern "C" {

GamiqueJphWorld *gamique_jph_world_create(const GamiqueJphWorldConfig *config) {
    if (!config) return nullptr;
    EnsureJoltInitialized();
    return new GamiqueJphWorld(*config);
}

void gamique_jph_world_destroy(GamiqueJphWorld *world) {
    if (!world) return;
    delete world;
    ReleaseJoltInitialized();
}

void gamique_jph_world_step(GamiqueJphWorld *world, float dt) {
    if (!world || dt <= 0.0f) return;
    world->system.Update(dt, static_cast<int>(world->collision_steps), &world->temp_allocator, &world->job_system);
}

void gamique_jph_world_set_gravity(GamiqueJphWorld *world, GamiqueJphVec3 gravity) {
    if (!world) return;
    world->system.SetGravity(ToJphVec3(gravity));
}

GamiqueJphVec3 gamique_jph_world_get_gravity(const GamiqueJphWorld *world) {
    if (!world) return { 0, -9.81f, 0 };
    return FromJphVec3(world->system.GetGravity());
}

uint32_t gamique_jph_world_get_num_active_bodies(const GamiqueJphWorld *world) {
    if (!world) return 0;
    return world->system.GetNumActiveBodies(EBodyType::RigidBody);
}

uint32_t gamique_jph_body_create(GamiqueJphWorld *world, const GamiqueJphBodyDesc *desc) {
    if (!world || !desc) return BodyID::cInvalidBodyID;

    RefConst<Shape> shape;
    switch (desc->shape_kind) {
        case GAMIQUE_JPH_SHAPE_BOX:
            shape = new BoxShape(Vec3(
                desc->shape_extents.x > 0.005f ? desc->shape_extents.x : 0.005f,
                desc->shape_extents.y > 0.005f ? desc->shape_extents.y : 0.005f,
                desc->shape_extents.z > 0.005f ? desc->shape_extents.z : 0.005f));
            break;
        case GAMIQUE_JPH_SHAPE_SPHERE:
            shape = new SphereShape(desc->shape_extents.x > 0.005f ? desc->shape_extents.x : 0.005f);
            break;
        case GAMIQUE_JPH_SHAPE_CAPSULE:
            shape = new CapsuleShape(
                desc->shape_extents.x > 0.005f ? desc->shape_extents.x : 0.005f,
                desc->shape_extents.y > 0.005f ? desc->shape_extents.y : 0.005f);
            break;
        case GAMIQUE_JPH_SHAPE_CYLINDER:
            shape = new CylinderShape(
                desc->shape_extents.x > 0.005f ? desc->shape_extents.x : 0.005f,
                desc->shape_extents.y > 0.005f ? desc->shape_extents.y : 0.005f);
            break;
        default:
            return BodyID::cInvalidBodyID;
    }

    EMotionType motion = EMotionType::Dynamic;
    switch (desc->motion_type) {
        case GAMIQUE_JPH_MOTION_STATIC: motion = EMotionType::Static; break;
        case GAMIQUE_JPH_MOTION_KINEMATIC: motion = EMotionType::Kinematic; break;
        case GAMIQUE_JPH_MOTION_DYNAMIC: motion = EMotionType::Dynamic; break;
    }

    BodyCreationSettings bcs(
        shape,
        RVec3(desc->position.x, desc->position.y, desc->position.z),
        ToJphQuat(desc->rotation),
        motion,
        desc->object_layer
    );
    bcs.mLinearVelocity = ToJphVec3(desc->linear_velocity);
    bcs.mAngularVelocity = ToJphVec3(desc->angular_velocity);
    bcs.mFriction = desc->friction;
    bcs.mRestitution = desc->restitution;
    bcs.mLinearDamping = desc->linear_damping;
    bcs.mAngularDamping = desc->angular_damping;
    bcs.mGravityFactor = desc->gravity_factor;
    bcs.mIsSensor = desc->is_sensor != 0;
    bcs.mAllowSleeping = desc->allow_sleeping != 0;
    bcs.mUserData = desc->user_data;
    if (desc->mass_override > 0.0f && motion == EMotionType::Dynamic) {
        bcs.mOverrideMassProperties = EOverrideMassProperties::CalculateInertia;
        bcs.mMassPropertiesOverride.mMass = desc->mass_override;
    }

    BodyInterface &bi = world->system.GetBodyInterface();
    EActivation act = (motion == EMotionType::Static) ? EActivation::DontActivate : EActivation::Activate;
    BodyID id = bi.CreateAndAddBody(bcs, act);
    return id.GetIndexAndSequenceNumber();
}

void gamique_jph_body_destroy(GamiqueJphWorld *world, uint32_t body_id) {
    if (!world) return;
    BodyID id(body_id);
    if (id.IsInvalid()) return;
    BodyInterface &bi = world->system.GetBodyInterface();
    if (bi.IsAdded(id)) {
        bi.RemoveBody(id);
    }
    bi.DestroyBody(id);
}

bool gamique_jph_body_is_valid(const GamiqueJphWorld *world, uint32_t body_id) {
    if (!world) return false;
    BodyID id(body_id);
    return !id.IsInvalid() && world->system.GetBodyInterface().IsAdded(id);
}

void gamique_jph_body_get_transform(const GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 *out_pos, GamiqueJphQuat *out_rot) {
    if (!world) return;
    BodyID id(body_id);
    RVec3 pos;
    Quat rot;
    world->system.GetBodyInterface().GetPositionAndRotation(id, pos, rot);
    if (out_pos) *out_pos = { static_cast<float>(pos.GetX()), static_cast<float>(pos.GetY()), static_cast<float>(pos.GetZ()) };
    if (out_rot) *out_rot = FromJphQuat(rot);
}

void gamique_jph_body_set_transform(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 pos, GamiqueJphQuat rot) {
    if (!world) return;
    world->system.GetBodyInterface().SetPositionAndRotation(
        BodyID(body_id),
        RVec3(pos.x, pos.y, pos.z),
        ToJphQuat(rot),
        EActivation::Activate
    );
}

GamiqueJphVec3 gamique_jph_body_get_linear_velocity(const GamiqueJphWorld *world, uint32_t body_id) {
    if (!world) return { 0, 0, 0 };
    return FromJphVec3(world->system.GetBodyInterface().GetLinearVelocity(BodyID(body_id)));
}

void gamique_jph_body_set_linear_velocity(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 vel) {
    if (!world) return;
    world->system.GetBodyInterface().SetLinearVelocity(BodyID(body_id), ToJphVec3(vel));
}

GamiqueJphVec3 gamique_jph_body_get_angular_velocity(const GamiqueJphWorld *world, uint32_t body_id) {
    if (!world) return { 0, 0, 0 };
    return FromJphVec3(world->system.GetBodyInterface().GetAngularVelocity(BodyID(body_id)));
}

void gamique_jph_body_set_angular_velocity(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 vel) {
    if (!world) return;
    world->system.GetBodyInterface().SetAngularVelocity(BodyID(body_id), ToJphVec3(vel));
}

void gamique_jph_body_add_force(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 force) {
    if (!world) return;
    world->system.GetBodyInterface().AddForce(BodyID(body_id), ToJphVec3(force), EActivation::Activate);
}

void gamique_jph_body_add_impulse(GamiqueJphWorld *world, uint32_t body_id, GamiqueJphVec3 impulse) {
    if (!world) return;
    world->system.GetBodyInterface().AddImpulse(BodyID(body_id), ToJphVec3(impulse));
}

uint64_t gamique_jph_body_get_user_data(const GamiqueJphWorld *world, uint32_t body_id) {
    if (!world) return 0;
    return world->system.GetBodyInterface().GetUserData(BodyID(body_id));
}

GamiqueJphCharacter *gamique_jph_character_create(GamiqueJphWorld *world, const GamiqueJphCharacterDesc *desc) {
    if (!world || !desc) return nullptr;

    float half_h = (desc->capsule_half_height > 0.005f && std::isfinite(desc->capsule_half_height)) ? desc->capsule_half_height : 0.005f;
    float radius = (desc->capsule_radius > 0.005f && std::isfinite(desc->capsule_radius)) ? desc->capsule_radius : 0.005f;
    float mass = (desc->mass > 0.0f && std::isfinite(desc->mass)) ? desc->mass : 70.0f;
    float padding = (desc->character_padding >= 0.0f && std::isfinite(desc->character_padding)) ? desc->character_padding : 0.02f;

    CapsuleShapeSettings inner_settings(half_h, radius);
    ShapeSettings::ShapeResult inner_res = inner_settings.Create();
    if (inner_res.HasError()) return nullptr;

    RotatedTranslatedShapeSettings stand_settings(
        Vec3(0.0f, half_h + radius, 0.0f),
        Quat::sIdentity(),
        inner_res.Get()
    );
    ShapeSettings::ShapeResult stand_res = stand_settings.Create();
    if (stand_res.HasError()) return nullptr;

    Ref<CharacterVirtualSettings> settings = new CharacterVirtualSettings();
    settings->mMass = mass;
    settings->mMaxStrength = desc->max_strength;
    settings->mMaxSlopeAngle = desc->max_slope_angle_rad;
    settings->mCharacterPadding = padding;
    settings->mSupportingVolume = Plane(Vec3::sAxisY(), -radius);
    // Bottom of the character capsule sits at local y = 0 (Jolt CharacterVirtual convention).
    settings->mShape = stand_res.Get();

    auto *ch = new GamiqueJphCharacter();
    ch->impl = new CharacterVirtual(
        settings,
        RVec3(desc->position.x, desc->position.y, desc->position.z),
        ToJphQuat(desc->rotation),
        desc->user_data,
        &world->system
    );
    ch->step_up_height = desc->step_up_height;
    ch->stick_to_floor_down = desc->stick_to_floor_down;
    return ch;
}

void gamique_jph_character_destroy(GamiqueJphCharacter *character) {
    delete character;
}

void gamique_jph_character_set_velocity(GamiqueJphCharacter *character, GamiqueJphVec3 vel) {
    if (!character) return;
    character->impl->SetLinearVelocity(ToJphVec3(vel));
}

void gamique_jph_character_set_position(GamiqueJphCharacter *character, GamiqueJphVec3 pos) {
    if (!character) return;
    character->impl->SetPosition(RVec3(pos.x, pos.y, pos.z));
}

void gamique_jph_character_update(GamiqueJphWorld *world, GamiqueJphCharacter *character, float dt, GamiqueJphVec3 gravity) {
    if (!world || !character || dt <= 0.0f) return;

    CharacterVirtual::ExtendedUpdateSettings ext;
    ext.mStickToFloorStepDown = Vec3(0.0f, -character->stick_to_floor_down, 0.0f);
    ext.mWalkStairsStepUp = Vec3(0.0f, character->step_up_height, 0.0f);

    character->impl->ExtendedUpdate(
        dt,
        ToJphVec3(gravity),
        ext,
        world->system.GetDefaultBroadPhaseLayerFilter(Layers::MOVING),
        world->system.GetDefaultLayerFilter(Layers::MOVING),
        {},
        {},
        world->temp_allocator
    );
}

void gamique_jph_character_get_state(const GamiqueJphWorld *world, const GamiqueJphCharacter *character, GamiqueJphCharacterState *out_state) {
    if (!world || !character || !out_state) return;
    RVec3 pos = character->impl->GetPosition();
    out_state->position = { static_cast<float>(pos.GetX()), static_cast<float>(pos.GetY()), static_cast<float>(pos.GetZ()) };
    out_state->linear_velocity = FromJphVec3(character->impl->GetLinearVelocity());
    switch (character->impl->GetGroundState()) {
        case CharacterBase::EGroundState::OnGround: out_state->ground_state = GAMIQUE_JPH_GROUND_ON_GROUND; break;
        case CharacterBase::EGroundState::OnSteepGround: out_state->ground_state = GAMIQUE_JPH_GROUND_ON_STEEP_GROUND; break;
        case CharacterBase::EGroundState::NotSupported: out_state->ground_state = GAMIQUE_JPH_GROUND_NOT_SUPPORTED; break;
        case CharacterBase::EGroundState::InAir: out_state->ground_state = GAMIQUE_JPH_GROUND_IN_AIR; break;
    }
    out_state->ground_normal = FromJphVec3(character->impl->GetGroundNormal());
    out_state->ground_velocity = FromJphVec3(character->impl->GetGroundVelocity());
    BodyID g_id = character->impl->GetGroundBodyID();
    out_state->ground_body_id = g_id.GetIndexAndSequenceNumber();
    out_state->ground_body_user_data = !g_id.IsInvalid() ? character->impl->GetGroundUserData() : 0;
}

GamiqueJphRayHit gamique_jph_cast_ray_closest(const GamiqueJphWorld *world, GamiqueJphVec3 origin, GamiqueJphVec3 direction) {
    GamiqueJphRayHit out = {};
    if (!world) return out;

    RRayCast ray(RVec3(origin.x, origin.y, origin.z), ToJphVec3(direction));
    RayCastResult result;
    if (world->system.GetNarrowPhaseQuery().CastRay(ray, result)) {
        out.hit = true;
        out.fraction = result.mFraction;
        RVec3 pt = ray.GetPointOnRay(result.mFraction);
        out.point = { static_cast<float>(pt.GetX()), static_cast<float>(pt.GetY()), static_cast<float>(pt.GetZ()) };
        out.body_id = result.mBodyID.GetIndexAndSequenceNumber();

        BodyLockRead lock(world->system.GetBodyLockInterface(), result.mBodyID);
        if (lock.Succeeded()) {
            const Body &b = lock.GetBody();
            out.normal = FromJphVec3(b.GetWorldSpaceSurfaceNormal(result.mSubShapeID2, pt));
            out.body_user_data = b.GetUserData();
        }
    }
    return out;
}

void gamique_jph_cast_ray_all(const GamiqueJphWorld *world, GamiqueJphVec3 origin, GamiqueJphVec3 direction, GamiqueJphRayHitCallback cb, void *ctx) {
    if (!world || !cb) return;
    RRayCast ray(RVec3(origin.x, origin.y, origin.z), ToJphVec3(direction));
    RayCastSettings settings;
    AllHitCollisionCollector<CastRayCollector> collector;
    world->system.GetNarrowPhaseQuery().CastRay(ray, settings, collector);
    collector.Sort();

    for (const RayCastResult &r : collector.mHits) {
        GamiqueJphRayHit hit = {};
        hit.hit = true;
        hit.fraction = r.mFraction;
        RVec3 pt = ray.GetPointOnRay(r.mFraction);
        hit.point = { static_cast<float>(pt.GetX()), static_cast<float>(pt.GetY()), static_cast<float>(pt.GetZ()) };
        hit.body_id = r.mBodyID.GetIndexAndSequenceNumber();

        BodyLockRead lock(world->system.GetBodyLockInterface(), r.mBodyID);
        if (lock.Succeeded()) {
            const Body &b = lock.GetBody();
            hit.normal = FromJphVec3(b.GetWorldSpaceSurfaceNormal(r.mSubShapeID2, pt));
            hit.body_user_data = b.GetUserData();
        }
        cb(&hit, ctx);
    }
}

void gamique_jph_broadphase_aabb(const GamiqueJphWorld *world, GamiqueJphVec3 min_pt, GamiqueJphVec3 max_pt, GamiqueJphBroadPhaseCallback cb, void *ctx) {
    if (!world || !cb) return;
    AABox box(ToJphVec3(min_pt), ToJphVec3(max_pt));
    AllHitCollisionCollector<CollideShapeBodyCollector> collector;
    world->system.GetBroadPhaseQuery().CollideAABox(box, collector);
    for (const BodyID &id : collector.mHits) {
        GamiqueJphBroadPhaseHit hit = {};
        hit.body_id = id.GetIndexAndSequenceNumber();
        hit.body_user_data = world->system.GetBodyInterface().GetUserData(id);
        cb(&hit, ctx);
    }
}

void gamique_jph_broadphase_sphere(const GamiqueJphWorld *world, GamiqueJphVec3 center, float radius, GamiqueJphBroadPhaseCallback cb, void *ctx) {
    if (!world || !cb) return;
    AllHitCollisionCollector<CollideShapeBodyCollector> collector;
    world->system.GetBroadPhaseQuery().CollideSphere(ToJphVec3(center), radius, collector);
    for (const BodyID &id : collector.mHits) {
        GamiqueJphBroadPhaseHit hit = {};
        hit.body_id = id.GetIndexAndSequenceNumber();
        hit.body_user_data = world->system.GetBodyInterface().GetUserData(id);
        cb(&hit, ctx);
    }
}

} // extern "C"
