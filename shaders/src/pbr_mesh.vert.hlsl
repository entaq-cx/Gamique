// Milestone 0.4 PBR mesh vertex shader with GPU skeletal skinning & GPU-driven object indirection.

struct GpuObject {
    column_major float4x4 model;
    column_major float4x4 normal_matrix;
    uint4 meta; // x = material_id, y = skin_offset, z = skin_count, w = flags
    float4 color_tint;
};

StructuredBuffer<GpuObject> objects : register(t0, space0);
StructuredBuffer<column_major float4x4> joint_matrices : register(t1, space0);

cbuffer PbrCameraUniform : register(b0, space1) {
    column_major float4x4 view_proj;
    column_major float4x4 view_mat;
    float4 camera_pos;
};

struct VSInput {
    float3 pos       : TEXCOORD0;
    float3 normal    : TEXCOORD1;
    float4 tangent   : TEXCOORD2;
    float2 uv        : TEXCOORD3;
    float4 color     : TEXCOORD4;
    uint4  joints    : TEXCOORD5;
    float4 weights   : TEXCOORD6;
    uint   object_id : TEXCOORD7;
};

struct VSOutput {
    float4 clip_pos      : SV_Position;
    float3 world_pos     : TEXCOORD0;
    float3 world_normal  : TEXCOORD1;
    float4 world_tangent : TEXCOORD2;
    float2 uv            : TEXCOORD3;
    float4 color         : TEXCOORD4;
    nointerpolation uint material_id : TEXCOORD5;
    float  view_depth    : TEXCOORD6;
};

float3 safeNorm3(float3 v, float3 fb) {
    float l2 = dot(v, v);
    return (l2 > 1e-12) ? (v * rsqrt(l2)) : fb;
}

VSOutput main(VSInput input) {
    VSOutput output;
    GpuObject obj = objects[input.object_id];

    float4 local_pos = float4(input.pos, 1.0);
    float3 local_n = input.normal;
    float3 local_t = input.tangent.xyz;

    if (obj.meta.z > 0u) {
        float w_sum = input.weights.x + input.weights.y + input.weights.z + input.weights.w;
        if (w_sum > 1e-5) {
            uint base = obj.meta.y;
            uint max_j = obj.meta.z - 1u;
            uint4 j = min(input.joints, uint4(max_j, max_j, max_j, max_j));
            float4 w = input.weights / w_sum;
            float4x4 skin_mat =
                joint_matrices[base + j.x] * w.x +
                joint_matrices[base + j.y] * w.y +
                joint_matrices[base + j.z] * w.z +
                joint_matrices[base + j.w] * w.w;
            local_pos = mul(skin_mat, local_pos);
            local_n = mul((float3x3)skin_mat, local_n);
            local_t = mul((float3x3)skin_mat, local_t);
        }
    }

    float4 world_pos = mul(obj.model, local_pos);
    float4 view_pos = mul(view_mat, world_pos);

    output.clip_pos = mul(view_proj, world_pos);
    output.world_pos = world_pos.xyz;
    output.world_normal = safeNorm3(mul((float3x3)obj.normal_matrix, local_n), float3(0.0, 1.0, 0.0));
    output.world_tangent = float4(safeNorm3(mul((float3x3)obj.model, local_t), float3(1.0, 0.0, 0.0)), input.tangent.w);
    output.uv = input.uv;
    output.color = input.color * obj.color_tint;
    output.material_id = obj.meta.x;
    output.view_depth = max(-view_pos.z, 0.0);
    return output;
}
