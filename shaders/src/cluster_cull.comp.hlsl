// Clustered Forward+ light assignment compute shader (Milestone 0.4).
// 1 thread per view-frustum cluster; builds view-space AABB and culls active point & spot lights.

struct GpuLight {
    float4 pos_range;       // xyz = world position, w = range
    float4 color_intensity; // rgb = color, w = intensity
    float4 dir_inner_cos;   // xyz = normalized direction, w = cos(inner)
    uint4 type_outer_shadow;// x = type (0=point, 1=spot), y = asuint(cos(outer)), z = shadow_index, w = shadow_count
};

StructuredBuffer<GpuLight> lights : register(t0, space0);
RWStructuredBuffer<uint2> cluster_grid : register(u0, space1);
RWStructuredBuffer<uint> cluster_indices : register(u1, space1);

cbuffer ClusterUniform : register(b0, space2) {
    column_major float4x4 inv_proj;
    column_major float4x4 view_mat;
    float4 screen_near_far;        // x = width, y = height, z = near, w = far
    uint4 cluster_dims_light_count;// x = tiles_x, y = tiles_y, z = slices_z, w = light_count
    uint4 cluster_capacity;        // x = max_lights_per_cluster
};

float3 unprojectNdc(float2 ndc_xy, float ndc_z) {
    float4 clip = float4(ndc_xy, ndc_z, 1.0);
    float4 view = mul(inv_proj, clip);
    float inv_w = (abs(view.w) > 1e-6) ? (1.0 / view.w) : 1.0;
    return view.xyz * inv_w;
}

float3 intersectViewRayZ(float3 p_near, float3 p_far, float target_neg_z) {
    float dz = p_far.z - p_near.z;
    float t = (abs(dz) > 1e-5) ? ((target_neg_z - p_near.z) / dz) : 0.0;
    return lerp(p_near, p_far, t);
}

bool sphereIntersectsAabb(float3 center, float radius, float3 bmin, float3 bmax) {
    float3 closest = clamp(center, bmin, bmax);
    float3 d = center - closest;
    return dot(d, d) <= (radius * radius);
}

[numthreads(64, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    uint cluster_id = dtid.x;
    uint nx = cluster_dims_light_count.x;
    uint ny = cluster_dims_light_count.y;
    uint nz = cluster_dims_light_count.z;
    uint total_clusters = nx * ny * nz;
    if (cluster_id >= total_clusters) return;

    uint tile_x = cluster_id % nx;
    uint tile_y = (cluster_id / nx) % ny;
    uint slice_z = cluster_id / (nx * ny);

    float near_z = max(screen_near_far.z, 1e-3);
    float far_z = max(screen_near_far.w, near_z + 1.0);
    float ratio = far_z / near_z;
    float z_near = near_z * pow(ratio, (float)slice_z / (float)nz);
    float z_far  = near_z * pow(ratio, (float)(slice_z + 1u) / (float)nz);

    // NDC X in [-1, 1] left->right, NDC Y in [-1, 1] bottom->top.
    // Note: Screen pixel Y=0 is top, so row 0 corresponds to top (+1 NDC Y down to bottom -1).
    float u0 = (float)tile_x / (float)nx;
    float u1 = (float)(tile_x + 1u) / (float)nx;
    float v0 = (float)tile_y / (float)ny;
    float v1 = (float)(tile_y + 1u) / (float)ny;

    float2 ndc_min = float2(u0 * 2.0 - 1.0, 1.0 - v1 * 2.0);
    float2 ndc_max = float2(u1 * 2.0 - 1.0, 1.0 - v0 * 2.0);

    float3 n00 = unprojectNdc(float2(ndc_min.x, ndc_min.y), 0.0);
    float3 f00 = unprojectNdc(float2(ndc_min.x, ndc_min.y), 1.0);
    float3 n10 = unprojectNdc(float2(ndc_max.x, ndc_min.y), 0.0);
    float3 f10 = unprojectNdc(float2(ndc_max.x, ndc_min.y), 1.0);
    float3 n01 = unprojectNdc(float2(ndc_min.x, ndc_max.y), 0.0);
    float3 f01 = unprojectNdc(float2(ndc_min.x, ndc_max.y), 1.0);
    float3 n11 = unprojectNdc(float2(ndc_max.x, ndc_max.y), 0.0);
    float3 f11 = unprojectNdc(float2(ndc_max.x, ndc_max.y), 1.0);

    float3 p00_n = intersectViewRayZ(n00, f00, -z_near);
    float3 p10_n = intersectViewRayZ(n10, f10, -z_near);
    float3 p01_n = intersectViewRayZ(n01, f01, -z_near);
    float3 p11_n = intersectViewRayZ(n11, f11, -z_near);
    float3 p00_f = intersectViewRayZ(n00, f00, -z_far);
    float3 p10_f = intersectViewRayZ(n10, f10, -z_far);
    float3 p01_f = intersectViewRayZ(n01, f01, -z_far);
    float3 p11_f = intersectViewRayZ(n11, f11, -z_far);

    float3 bmin = min(min(min(p00_n, p10_n), min(p01_n, p11_n)), min(min(p00_f, p10_f), min(p01_f, p11_f)));
    float3 bmax = max(max(max(p00_n, p10_n), max(p01_n, p11_n)), max(max(p00_f, p10_f), max(p01_f, p11_f)));

    uint max_per_cluster = cluster_capacity.x;
    uint base_offset = cluster_id * max_per_cluster;
    uint count = 0u;
    uint light_count = cluster_dims_light_count.w;

    for (uint li = 0u; li < light_count; ++li) {
        GpuLight l = lights[li];
        float3 pos_view = mul(view_mat, float4(l.pos_range.xyz, 1.0)).xyz;
        float range = l.pos_range.w;
        if (sphereIntersectsAabb(pos_view, range, bmin, bmax)) {
            if (count < max_per_cluster) {
                cluster_indices[base_offset + count] = li;
                count += 1u;
            }
        }
    }

    cluster_grid[cluster_id] = uint2(base_offset, count);
}
