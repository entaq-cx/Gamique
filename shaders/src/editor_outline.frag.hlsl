// Gamique Editor selection silhouette outline fragment shader.
// Reads an r8_unorm mask with nearest sampling where >0.75 = primary, >0.1 = secondary.

Texture2D mask_tex : register(t0, space2);
SamplerState nearest_sampler : register(s0, space2);

cbuffer OutlineUniform : register(b0, space3) {
    float4 inv_res_params;  // xy = 1/viewport_size, z = thickness_px, w = opacity
    float4 primary_color;   // rgba for primary selected entity
    float4 secondary_color; // rgba for secondary/child selected entities
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float4 main(PSInput input) : SV_Target0 {
    float2 uv = input.uv;
    float center = mask_tex.Sample(nearest_sampler, uv).r;
    if (center >= 0.1) {
        return float4(0.0, 0.0, 0.0, 0.0);
    }

    float2 step_uv = inv_res_params.xy * max(inv_res_params.z, 1.0);
    float m0 = mask_tex.Sample(nearest_sampler, uv + float2(-step_uv.x,  0.0)).r;
    float m1 = mask_tex.Sample(nearest_sampler, uv + float2( step_uv.x,  0.0)).r;
    float m2 = mask_tex.Sample(nearest_sampler, uv + float2( 0.0, -step_uv.y)).r;
    float m3 = mask_tex.Sample(nearest_sampler, uv + float2( 0.0,  step_uv.y)).r;
    float m4 = mask_tex.Sample(nearest_sampler, uv + float2(-step_uv.x, -step_uv.y)).r;
    float m5 = mask_tex.Sample(nearest_sampler, uv + float2( step_uv.x, -step_uv.y)).r;
    float m6 = mask_tex.Sample(nearest_sampler, uv + float2(-step_uv.x,  step_uv.y)).r;
    float m7 = mask_tex.Sample(nearest_sampler, uv + float2( step_uv.x,  step_uv.y)).r;

    float max_n = max(max(max(m0, m1), max(m2, m3)), max(max(m4, m5), max(m6, m7)));
    if (max_n < 0.1) {
        return float4(0.0, 0.0, 0.0, 0.0);
    }

    float4 col = (max_n > 0.75) ? primary_color : secondary_color;
    float edge_alpha = saturate(inv_res_params.w) * col.a;
    return float4(col.rgb, edge_alpha);
}
