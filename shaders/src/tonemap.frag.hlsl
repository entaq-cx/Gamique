// Gamique HDR composite & tonemapping shader (None / ACES Filmic / AgX).
// Outputs perceptual luma in `.a` so downstream FXAA needs no extra texture reads.

Texture2D hdr_tex : register(t0, space2);
SamplerState hdr_sampler : register(s0, space2);

Texture2D bloom_tex : register(t1, space2);
SamplerState bloom_sampler : register(s1, space2);

cbuffer TonemapUniform : register(b0, space3) {
    float4 params0; // x = exposure, y = bloom_intensity, z = operator (0=none,1=ACES,2=AgX), w = apply_srgb
    float4 params1; // x = vignette_strength, y = saturation, z = output_luma_in_alpha (1=FXAA luma, 0=opaque 1.0), w = 0
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float3 tonemapACES(float3 x) {
    const float a = 2.51;
    const float b = 0.03;
    const float c = 2.43;
    const float d = 0.59;
    const float e = 0.14;
    return saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

float3 agxDefaultContrastApprox(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return + 15.5     * x4 * x2
           - 40.14    * x4 * x
           + 31.96    * x4
           - 6.868    * x2 * x
           + 0.4298   * x2
           + 0.1191   * x
           - 0.00232;
}

float3 tonemapAgX(float3 val) {
    const float3x3 agx_mat = float3x3(
        0.842479062253094, 0.0784335999999992, 0.0792237451477643,
        0.0423282422610123, 0.878468636469772, 0.0791661274605434,
        0.0423756549057051, 0.0784336, 0.879142973793104
    );
    const float3x3 agx_mat_inv = float3x3(
        1.19687900512017, -0.0980208811401368, -0.0990297440797205,
        -0.0528968517574562, 1.15190312990417, -0.0989611768448433,
        -0.0529716355144438, -0.0980434501171241, 1.15107367264116
    );
    const float min_ev = -12.47393;
    const float max_ev = 4.026069;

    val = mul(agx_mat, max(val, 0.0));
    val = clamp(log2(max(val, 1e-6)), min_ev, max_ev);
    val = (val - min_ev) / (max_ev - min_ev);
    val = agxDefaultContrastApprox(val);
    val = mul(agx_mat_inv, val);
    // AgX EOTF: linearize from display-referred (~2.2 gamma) to linear LDR before
    // downstream linear-luma saturation and sRGB encoding.
    val = pow(max(val, 0.0), 2.2);
    return saturate(val);
}

float3 linearToSrgb(float3 c) {
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055;
    return lerp(lo, hi, step(0.0031308, c));
}

float4 main(PSInput input) : SV_Target0 {
    float3 hdr = hdr_tex.Sample(hdr_sampler, input.uv).rgb;
    float3 bloom = bloom_tex.Sample(bloom_sampler, input.uv).rgb;

    float3 color = (hdr + bloom * params0.y) * params0.x;

    // Subtle optional edge vignette
    float2 centered = input.uv * 2.0 - 1.0;
    float vig = 1.0 - dot(centered, centered) * params1.x;
    color *= saturate(vig);

    float3 ldr;
    if (params0.z > 1.5) {
        ldr = tonemapAgX(color);
    } else if (params0.z > 0.5) {
        ldr = tonemapACES(color);
    } else {
        ldr = saturate(color);
    }

    // Saturation adjustment in LDR
    float luma_pre = dot(ldr, float3(0.2126, 0.7152, 0.0722));
    ldr = saturate(lerp(luma_pre.xxx, ldr, params1.y));

    if (params0.w > 0.5) {
        ldr = linearToSrgb(ldr);
    }

    float out_alpha = (params1.z > 0.5) ? dot(ldr, float3(0.299, 0.587, 0.114)) : 1.0;
    return float4(ldr, out_alpha);
}
