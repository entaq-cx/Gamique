// Gamique 3D PBR-ready vertex shader (RH, [0, 1] depth).
// Cross-compiled AOT via SDL_shadercross to SPIR-V, DXIL, and MSL.

cbuffer VertexUniform3D : register(b0, space1) {
    column_major float4x4 mvp;
    column_major float4x4 model;
    column_major float4x4 normal_matrix;
};

struct VSInput {
    float3 pos    : TEXCOORD0;
    float3 normal : TEXCOORD1;
    float2 uv     : TEXCOORD2;
    float4 color  : TEXCOORD3;
};

struct VSOutput {
    float4 clip_pos     : SV_Position;
    float3 world_pos    : TEXCOORD0;
    float3 world_normal : TEXCOORD1;
    float4 color        : TEXCOORD2;
    float2 uv           : TEXCOORD3;
};

VSOutput main(VSInput input) {
    VSOutput output;
    float4 wp = mul(model, float4(input.pos, 1.0));
    output.clip_pos = mul(mvp, float4(input.pos, 1.0));
    output.world_pos = wp.xyz;
    float3 wn = mul((float3x3)normal_matrix, input.normal);
    float wn_len_sq = dot(wn, wn);
    output.world_normal = (wn_len_sq > 1e-12) ? (wn * rsqrt(wn_len_sq)) : float3(0.0, 1.0, 0.0);
    output.uv = input.uv;
    output.color = input.color;
    return output;
}
