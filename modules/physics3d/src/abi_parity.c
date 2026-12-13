#include <stddef.h>
#include <stdint.h>
#include "jolt_c_bridge.h"

typedef struct GamiqueJoltAbiEntry {
    const char *name;
    int64_t value;
} GamiqueJoltAbiEntry;

#define ENTRY_VAL(x) { #x, (int64_t)(x) }
#define ENTRY_SIZE(T) { "sizeof(" #T ")", (int64_t)sizeof(T) }
#define ENTRY_ALIGN(T) { "alignof(" #T ")", (int64_t)_Alignof(T) }
#define ENTRY_OFF(T, f) { "offsetof(" #T "." #f ")", (int64_t)offsetof(T, f) }

static const GamiqueJoltAbiEntry g_entries[] = {
    ENTRY_VAL(GAMIQUE_JPH_MOTION_STATIC),
    ENTRY_VAL(GAMIQUE_JPH_MOTION_KINEMATIC),
    ENTRY_VAL(GAMIQUE_JPH_MOTION_DYNAMIC),
    ENTRY_VAL(GAMIQUE_JPH_SHAPE_BOX),
    ENTRY_VAL(GAMIQUE_JPH_SHAPE_SPHERE),
    ENTRY_VAL(GAMIQUE_JPH_SHAPE_CAPSULE),
    ENTRY_VAL(GAMIQUE_JPH_SHAPE_CYLINDER),
    ENTRY_VAL(GAMIQUE_JPH_GROUND_ON_GROUND),
    ENTRY_VAL(GAMIQUE_JPH_GROUND_ON_STEEP_GROUND),
    ENTRY_VAL(GAMIQUE_JPH_GROUND_NOT_SUPPORTED),
    ENTRY_VAL(GAMIQUE_JPH_GROUND_IN_AIR),

    ENTRY_SIZE(GamiqueJphVec3), ENTRY_ALIGN(GamiqueJphVec3),
    ENTRY_SIZE(GamiqueJphQuat), ENTRY_ALIGN(GamiqueJphQuat),
    ENTRY_SIZE(GamiqueJphWorldConfig), ENTRY_ALIGN(GamiqueJphWorldConfig),
    ENTRY_SIZE(GamiqueJphBodyDesc), ENTRY_ALIGN(GamiqueJphBodyDesc),
    ENTRY_SIZE(GamiqueJphCharacterDesc), ENTRY_ALIGN(GamiqueJphCharacterDesc),
    ENTRY_SIZE(GamiqueJphCharacterState), ENTRY_ALIGN(GamiqueJphCharacterState),
    ENTRY_SIZE(GamiqueJphRayHit), ENTRY_ALIGN(GamiqueJphRayHit),
    ENTRY_SIZE(GamiqueJphBroadPhaseHit), ENTRY_ALIGN(GamiqueJphBroadPhaseHit),

    ENTRY_OFF(GamiqueJphWorldConfig, collision_steps),
    ENTRY_OFF(GamiqueJphBodyDesc, object_layer),
    ENTRY_OFF(GamiqueJphBodyDesc, position),
    ENTRY_OFF(GamiqueJphBodyDesc, user_data),
    ENTRY_OFF(GamiqueJphCharacterDesc, user_data),
    ENTRY_OFF(GamiqueJphCharacterState, ground_state),
    ENTRY_OFF(GamiqueJphCharacterState, ground_body_user_data),
    ENTRY_OFF(GamiqueJphRayHit, body_user_data),
    ENTRY_OFF(GamiqueJphRayHit, hit),
};

const GamiqueJoltAbiEntry *gamique_jolt_abi_entries(size_t *out_count) {
    *out_count = sizeof(g_entries) / sizeof(g_entries[0]);
    return g_entries;
}
