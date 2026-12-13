#include <stddef.h>
#include <stdint.h>
#include <box2d/box2d.h>

typedef struct GamiqueBox2dAbiEntry {
    const char *name;
    int64_t value;
} GamiqueBox2dAbiEntry;

#define ENTRY_VAL(x) { #x, (int64_t)(x) }
#define ENTRY_SIZE(T) { "sizeof(" #T ")", (int64_t)sizeof(T) }
#define ENTRY_ALIGN(T) { "alignof(" #T ")", (int64_t)_Alignof(T) }
#define ENTRY_OFF(T, f) { "offsetof(" #T "." #f ")", (int64_t)offsetof(T, f) }

static const GamiqueBox2dAbiEntry g_entries[] = {
    ENTRY_VAL(B2_MAX_POLYGON_VERTICES),
    ENTRY_VAL(b2_staticBody),
    ENTRY_VAL(b2_kinematicBody),
    ENTRY_VAL(b2_dynamicBody),
    ENTRY_VAL(b2_circleShape),
    ENTRY_VAL(b2_capsuleShape),
    ENTRY_VAL(b2_segmentShape),
    ENTRY_VAL(b2_polygonShape),
    ENTRY_VAL(b2_chainSegmentShape),
    ENTRY_VAL(b2_distanceJoint),
    ENTRY_VAL(b2_prismaticJoint),
    ENTRY_VAL(b2_revoluteJoint),
    ENTRY_VAL(b2_weldJoint),

    ENTRY_SIZE(b2WorldId), ENTRY_ALIGN(b2WorldId),
    ENTRY_SIZE(b2BodyId), ENTRY_ALIGN(b2BodyId),
    ENTRY_SIZE(b2ShapeId), ENTRY_ALIGN(b2ShapeId),
    ENTRY_SIZE(b2JointId), ENTRY_ALIGN(b2JointId),
    ENTRY_SIZE(b2ContactId), ENTRY_ALIGN(b2ContactId),
    ENTRY_SIZE(b2Vec2), ENTRY_ALIGN(b2Vec2),
    ENTRY_SIZE(b2Rot), ENTRY_ALIGN(b2Rot),
    ENTRY_SIZE(b2Transform), ENTRY_ALIGN(b2Transform),
    ENTRY_SIZE(b2AABB), ENTRY_ALIGN(b2AABB),
    ENTRY_SIZE(b2RayResult), ENTRY_ALIGN(b2RayResult),
    ENTRY_SIZE(b2WorldDef), ENTRY_ALIGN(b2WorldDef),
    ENTRY_SIZE(b2MotionLocks), ENTRY_ALIGN(b2MotionLocks),
    ENTRY_SIZE(b2BodyDef), ENTRY_ALIGN(b2BodyDef),
    ENTRY_SIZE(b2Filter), ENTRY_ALIGN(b2Filter),
    ENTRY_SIZE(b2QueryFilter), ENTRY_ALIGN(b2QueryFilter),
    ENTRY_SIZE(b2SurfaceMaterial), ENTRY_ALIGN(b2SurfaceMaterial),
    ENTRY_SIZE(b2ShapeDef), ENTRY_ALIGN(b2ShapeDef),
    ENTRY_SIZE(b2Circle), ENTRY_ALIGN(b2Circle),
    ENTRY_SIZE(b2Capsule), ENTRY_ALIGN(b2Capsule),
    ENTRY_SIZE(b2Segment), ENTRY_ALIGN(b2Segment),
    ENTRY_SIZE(b2Polygon), ENTRY_ALIGN(b2Polygon),
    ENTRY_SIZE(b2Hull), ENTRY_ALIGN(b2Hull),
    ENTRY_SIZE(b2JointDef), ENTRY_ALIGN(b2JointDef),
    ENTRY_SIZE(b2DistanceJointDef), ENTRY_ALIGN(b2DistanceJointDef),
    ENTRY_SIZE(b2PrismaticJointDef), ENTRY_ALIGN(b2PrismaticJointDef),
    ENTRY_SIZE(b2RevoluteJointDef), ENTRY_ALIGN(b2RevoluteJointDef),
    ENTRY_SIZE(b2WeldJointDef), ENTRY_ALIGN(b2WeldJointDef),
    ENTRY_SIZE(b2SensorEvents), ENTRY_ALIGN(b2SensorEvents),
    ENTRY_SIZE(b2ContactEvents), ENTRY_ALIGN(b2ContactEvents),

    ENTRY_OFF(b2WorldDef, enableRestitutionPropagation),
    ENTRY_OFF(b2WorldDef, workerCount),
    ENTRY_OFF(b2WorldDef, internalValue),
    ENTRY_OFF(b2BodyDef, motionLocks),
    ENTRY_OFF(b2BodyDef, enableContactRecycling),
    ENTRY_OFF(b2BodyDef, internalValue),
    ENTRY_OFF(b2ShapeDef, enableCustomFiltering),
    ENTRY_OFF(b2ShapeDef, updateBodyMass),
    ENTRY_OFF(b2ShapeDef, internalValue),
    ENTRY_OFF(b2Polygon, count),
    ENTRY_OFF(b2JointDef, localFrameA),
    ENTRY_OFF(b2JointDef, collideConnected),
    ENTRY_OFF(b2DistanceJointDef, internalValue),
    ENTRY_OFF(b2PrismaticJointDef, internalValue),
    ENTRY_OFF(b2RevoluteJointDef, internalValue),
    ENTRY_OFF(b2WeldJointDef, internalValue),
};

const GamiqueBox2dAbiEntry *gamique_box2d_abi_entries(size_t *out_count) {
    *out_count = sizeof(g_entries) / sizeof(g_entries[0]);
    return g_entries;
}
