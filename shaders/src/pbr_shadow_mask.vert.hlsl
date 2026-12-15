// Alpha-masked depth shadow vertex shader supporting GPU skeletal skinning and GPU-driven object buffers.

struct GpuObject {
    column_major float4x4 model;
    column_major float4x4 normal_matrix;
    uint4 meta; // x = material_id, y = skin_offset, z = skin_count, w = flags
    float4 color_tint;
};

StructuredBuffer<GpuObject> objects : register(t0, space0);
StructuredBuffer<column_major float4x4> joint_matrices : register(t1, space0);

cbuffer ShadowUniform : register(b0, space1) {
    column_major float4x4 light_view_proj;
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
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
    float4 color    : TEXCOORD1;
    nointerpolation uint material_id : TEXCOORD2;
};

VSOutput main(VSInput input) {
    VSOutput output;
    GpuObject obj = objects[input.object_id];

    float4 local_pos = float4(input.pos, 1.0);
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
        }
    }

    float4 world_pos = mul(obj.model, local_pos);
    output.clip_pos = mul(light_view_proj, world_pos);
    output.uv = input.uv;
    output.color = input.color * obj.color_tint;
    output.material_id = obj.meta.x;
    return output;
}
