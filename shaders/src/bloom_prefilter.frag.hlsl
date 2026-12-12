// Gamique Karis-weighted HDR bloom prefilter & soft-knee threshold extraction.

Texture2D scene_tex : register(t0, space2);
SamplerState linear_sampler : register(s0, space2);

cbuffer BloomPrefilterUniform : register(b0, space3) {
    float4 texel_size_thresh; // xy = 1/src_size, z = threshold, w = soft_knee
    float4 knee_clamp;        // x = max_luminance_clamp
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float karisWeight(float3 c) {
    float luma = max(0.0, max(c.r, max(c.g, c.b)));
    return 1.0 / (1.0 + luma);
}

float4 main(PSInput input) : SV_Target0 {
    float2 ts = texel_size_thresh.xy;
    float3 s0 = max(scene_tex.Sample(linear_sampler, input.uv + float2(-ts.x, -ts.y) * 0.5).rgb, 0.0);
    float3 s1 = max(scene_tex.Sample(linear_sampler, input.uv + float2( ts.x, -ts.y) * 0.5).rgb, 0.0);
    float3 s2 = max(scene_tex.Sample(linear_sampler, input.uv + float2(-ts.x,  ts.y) * 0.5).rgb, 0.0);
    float3 s3 = max(scene_tex.Sample(linear_sampler, input.uv + float2( ts.x,  ts.y) * 0.5).rgb, 0.0);

    float w0 = karisWeight(s0);
    float w1 = karisWeight(s1);
    float w2 = karisWeight(s2);
    float w3 = karisWeight(s3);
    float3 color = (s0 * w0 + s1 * w1 + s2 * w2 + s3 * w3) / max(w0 + w1 + w2 + w3, 1e-5);
    color = clamp(color, 0.0, max(knee_clamp.xxx, 0.0));

    float brightness = max(0.0, max(color.r, max(color.g, color.b)));
    float threshold = max(texel_size_thresh.z, 0.0);
    float knee = max(threshold * max(texel_size_thresh.w, 0.0), 1e-4);

    float soft = clamp(brightness - threshold + knee, 0.0, 2.0 * knee);
    soft = (soft * soft) / (4.0 * knee + 1e-5);
    float contribution = max(soft, brightness - threshold) / max(brightness, 1e-5);

    return float4(color * max(contribution, 0.0), 1.0);
}
