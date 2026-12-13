// GPU-driven frustum culling compute shader (Milestone 0.4).
// Writes IndexedIndirectCmd entries for SDL_DrawGPUIndexedPrimitivesIndirect.

struct CullObject {
    float3 aabb_min;
    uint index_count;
    float3 aabb_max;
    uint first_index;
    int vertex_offset;
    uint flags;
    uint pad0;
    uint pad1;
};

struct IndexedIndirectCmd {
    uint num_indices;
    uint num_instances;
    uint first_index;
    int vertex_offset;
    uint first_instance;
};

StructuredBuffer<CullObject> cull_objects : register(t0, space0);
RWStructuredBuffer<IndexedIndirectCmd> indirect_cmds : register(u0, space1);

cbuffer CullUniform : register(b0, space2) {
    float4 planes[6];
    uint4 counts; // x = object_count, y = cull_enabled
};

bool aabbInFrustum(float3 bmin, float3 bmax) {
    float3 center = (bmin + bmax) * 0.5;
    float3 extents = (bmax - bmin) * 0.5;
    [unroll]
    for (uint i = 0; i < 6; ++i) {
        float4 p = planes[i];
        float r = dot(extents, abs(p.xyz));
        float d = dot(p.xyz, center) + p.w;
        if (d + r < 0.0) {
            return false;
        }
    }
    return true;
}

[numthreads(64, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    uint id = dtid.x;
    if (id >= counts.x) return;

    CullObject obj = cull_objects[id];
    bool visible = true;
    if (counts.y != 0 && (obj.flags & 1u) != 0) {
        visible = aabbInFrustum(obj.aabb_min, obj.aabb_max);
    }

    IndexedIndirectCmd cmd;
    cmd.num_indices = obj.index_count;
    cmd.num_instances = visible ? 1u : 0u;
    cmd.first_index = obj.first_index;
    cmd.vertex_offset = obj.vertex_offset;
    cmd.first_instance = id;
    indirect_cmds[id] = cmd;
}
