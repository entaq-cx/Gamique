#include <stddef.h>
#include <stdint.h>

#define TRACY_ENABLE
#include <tracy/TracyC.h>

typedef struct GamiqueTracyAbiEntry {
    const char *name;
    int64_t value;
} GamiqueTracyAbiEntry;

#define ENTRY_SIZE(T) { "sizeof(" #T ")", (int64_t)sizeof(T) }
#define ENTRY_ALIGN(T) { "alignof(" #T ")", (int64_t)_Alignof(T) }
#define ENTRY_OFF(T, f) { "offsetof(" #T "." #f ")", (int64_t)offsetof(T, f) }

static const GamiqueTracyAbiEntry g_tracy_entries[] = {
    ENTRY_SIZE(struct ___tracy_source_location_data),
    ENTRY_ALIGN(struct ___tracy_source_location_data),
    ENTRY_OFF(struct ___tracy_source_location_data, name),
    ENTRY_OFF(struct ___tracy_source_location_data, function),
    ENTRY_OFF(struct ___tracy_source_location_data, file),
    ENTRY_OFF(struct ___tracy_source_location_data, line),
    ENTRY_OFF(struct ___tracy_source_location_data, color),

    ENTRY_SIZE(struct ___tracy_c_zone_context),
    ENTRY_ALIGN(struct ___tracy_c_zone_context),
    ENTRY_OFF(struct ___tracy_c_zone_context, id),
    ENTRY_OFF(struct ___tracy_c_zone_context, active),
};

const GamiqueTracyAbiEntry *gamique_tracy_abi_entries(size_t *out_count) {
    *out_count = sizeof(g_tracy_entries) / sizeof(g_tracy_entries[0]);
    return g_tracy_entries;
}
