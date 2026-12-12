// Gamique Dual Kawase 5-tap downsample filter for HDR bloom pyramid.

Texture2D src_tex : register(t0, space2);
SamplerState linear_sampler : register(s0, space2);

cbuffer KawaseUniform : register(b0, space3) {
    float4 texel_size_offset; // xy = 1/src_size, z = filter_offset, w = unused
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float4 main(PSInput input) : SV_Target0 {
    float2 hp = texel_size_offset.xy * texel_size_offset.z;

    float3 sum = src_tex.Sample(linear_sampler, input.uv).rgb * 4.0;
    sum += src_tex.Sample(linear_sampler, input.uv - hp).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv + hp).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv + float2(hp.x, -hp.y)).rgb;
    sum += src_tex.Sample(linear_sampler, input.uv - float2(hp.x, -hp.y)).rgb;

    return float4(sum * (1.0 / 8.0), 1.0);
}
