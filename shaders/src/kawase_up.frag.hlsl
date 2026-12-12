// Gamique Dual Kawase 8-tap tent upsample filter (blended additively).

Texture2D src_tex : register(t0, space2);
SamplerState linear_sampler : register(s0, space2);

cbuffer KawaseUniform : register(b0, space3) {
    float4 texel_size_offset; // xy = 1/src_size, z = filter_offset, w = intensity_scale
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float4 main(PSInput input) : SV_Target0 {
    float2 hp = texel_size_offset.xy * texel_size_offset.z;

    float3 sum = 0.0;
    sum += src_tex.Sample(linear_sampler, input.uv + float2(-hp.x * 2.0, 0.0)).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv + float2( hp.x * 2.0, 0.0)).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv + float2(0.0, -hp.y * 2.0)).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv + float2(0.0,  hp.y * 2.0)).rgb;

    sum += src_tex.Sample(linear_sampler, input.uv + float2(-hp.x,  hp.y)).rgb * 2.0;
    sum += src_tex.Sample(linear_sampler, input.uv + float2( hp.x,  hp.y)).rgb * 2.0;
    sum += src_tex.Sample(linear_sampler, input.uv + float2(-hp.x, -hp.y)).rgb * 2.0;
    sum += src_tex.Sample(linear_sampler, input.uv + float2( hp.x, -hp.y)).rgb * 2.0;

    return float4(sum * (1.0 / 12.0) * texel_size_offset.w, 1.0);
}
