// Gamique MSDF (Multi-Channel Signed Distance Field) text fragment shader.
// Uses Chlumsky's median-of-3 reconstruction with screen-space derivative AA and optional outline.

Texture2D msdf_tex : register(t0, space2);
SamplerState msdf_sampler : register(s0, space2);

cbuffer MsdfUniformFrag : register(b0, space3) {
    float4 params; // x = atlas_w, y = atlas_h, z = px_range, w = outline_width_norm
};

struct PSInput {
    float4 clip_pos      : SV_Position;
    float2 uv            : TEXCOORD0;
    float4 color         : TEXCOORD1;
    float4 outline_color : TEXCOORD2;
};

float median3(float r, float g, float b) {
    return max(min(r, g), min(max(r, g), b));
}

float4 main(PSInput input) : SV_Target0 {
    float3 msdf = msdf_tex.Sample(msdf_sampler, input.uv).rgb;
    float sig_dist = median3(msdf.r, msdf.g, msdf.b) - 0.5;

    float2 unit_range = params.zz / max(params.xy, float2(1.0, 1.0));
    float2 screen_tex_size = 1.0 / max(fwidth(input.uv), float2(1e-5, 1e-5));
    float screen_px_range = max(0.5 * dot(unit_range, screen_tex_size), 1.0);

    float fill_alpha = clamp(sig_dist * screen_px_range + 0.5, 0.0, 1.0);
    float outline_w = params.w;

    if (outline_w > 0.001 && input.outline_color.a > 0.001) {
        float outer_alpha = clamp((sig_dist + outline_w) * screen_px_range + 0.5, 0.0, 1.0);
        float4 col = lerp(input.outline_color, input.color, fill_alpha);
        return float4(col.rgb, col.a * outer_alpha);
    }

    return float4(input.color.rgb, input.color.a * fill_alpha);
}
