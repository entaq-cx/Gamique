// Gamique UI Uber SDF Rounded-Rect fragment shader.
// Evaluates per-corner rounded box SDF with derivative AA, gradients, borders,
// analytical soft drop shadows, RGBA textures, and r8_unorm dynamic glyph masks.

Texture2D albedo_tex : register(t0, space2);
SamplerState albedo_sampler : register(s0, space2);

struct PSInput {
    float4 clip_pos     : SV_Position;
    float2 uv           : TEXCOORD0;
    float2 local_pos    : TEXCOORD1;
    float2 half_size    : TEXCOORD2;
    float2 screen_pos   : TEXCOORD3;
    float4 clip_rect    : TEXCOORD4;
    float4 color_top    : TEXCOORD5;
    float4 color_bot    : TEXCOORD6;
    float4 border_color : TEXCOORD7;
    float4 corner_radii : TEXCOORD8;
    float4 params       : TEXCOORD9;
    float4 grad_params  : TEXCOORD10;
};

// p: point relative to box center (y-down screen coords)
// b: box half-size
// r: corner radii (TL, TR, BR, BL)
float sdRoundedBox(float2 p, float2 b, float4 r) {
    float radius;
    if (p.x <= 0.0) {
        radius = (p.y <= 0.0) ? r.x : r.w;
    } else {
        radius = (p.y <= 0.0) ? r.y : r.z;
    }
    radius = clamp(radius, 0.0, min(b.x, b.y));
    float2 q = abs(p) - b + radius;
    return min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - radius;
}

// Fast erf approximation for analytical rounded-box shadow falloff (Abramowitz & Stegun).
float approxErf(float x) {
    float s = sign(x);
    float a = abs(x);
    float t = 1.0 / (1.0 + 0.3275911 * a);
    float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
    return s * y;
}

float4 main(PSInput input) : SV_Target0 {
    float border_width = max(input.params.x, 0.0);
    float shadow_blur = max(input.params.y, 0.0);
    float mode = input.params.z;
    float opacity = saturate(input.params.w);

    float dist = sdRoundedBox(input.local_pos, input.half_size, input.corner_radii);
    // Compute screen-space derivative unconditionally before any branch/return.
    float aa = max(fwidth(dist), 0.75);

    // Sample texture unconditionally before dynamic branches for safe mip/derivative behavior.
    float4 tex_sample = albedo_tex.Sample(albedo_sampler, input.uv);

    // Analytical clip rect mask
    if (input.screen_pos.x < input.clip_rect.x || input.screen_pos.x > input.clip_rect.z ||
        input.screen_pos.y < input.clip_rect.y || input.screen_pos.y > input.clip_rect.w)
    {
        discard;
    }

    // Mode 3: soft analytical drop shadow
    if (mode >= 2.5) {
        float spread = input.grad_params.z;
        float sigma = max(shadow_blur * 0.5, 0.5);
        float d_shadow = dist - spread;
        // Map signed distance through erf for smooth Gaussian-like rounded-box shadow.
        float shadow_alpha = 0.5 - 0.5 * approxErf(d_shadow / (sigma * 1.41421356));
        return float4(input.border_color.rgb, input.border_color.a * saturate(shadow_alpha) * opacity);
    }

    // Directional linear gradient across box extent
    float2 grad_dir = input.grad_params.xy;
    float2 norm_p = input.local_pos / max(input.half_size, float2(1e-4, 1e-4));
    float grad_t = saturate(dot(norm_p, grad_dir) * 0.5 + 0.5);
    float4 fill_col = lerp(input.color_top, input.color_bot, grad_t);

    if (mode >= 1.5) {
        // Mode 2: r8_unorm dynamic glyph coverage alpha mask with perceptual gamma compensation
        float glyph_cov = saturate(tex_sample.r);
        float fg_luma = dot(fill_col.rgb, float3(0.299, 0.587, 0.114));
        // Lift mid-tone coverage for light-on-dark text (compensating gamma-space blending)
        // while keeping dark-on-light text crisp without bloating.
        float gamma_exp = lerp(1.05, 0.72, saturate(fg_luma));
        glyph_cov = pow(glyph_cov, gamma_exp);
        return float4(fill_col.rgb, fill_col.a * glyph_cov * opacity);
    }

    if (mode >= 0.5) {
        // Mode 1: RGBA texture or embedded offscreen viewport
        fill_col *= tex_sample;
    }

    float outer_cov = saturate(0.5 - dist / aa);
    if (outer_cov <= 0.001) {
        discard;
    }

    float4 out_col = fill_col;
    if (border_width > 0.01 && input.border_color.a > 0.001) {
        float inner_cov = saturate(0.5 - (dist + border_width) / aa);
        float border_mix = saturate(1.0 - inner_cov);
        // Premultiplied-style blend between fill and border inside the rounded silhouette.
        float3 rgb = lerp(fill_col.rgb * fill_col.a, input.border_color.rgb * input.border_color.a, border_mix);
        float a = lerp(fill_col.a, input.border_color.a, border_mix);
        out_col = float4((a > 1e-4) ? (rgb / a) : input.border_color.rgb, a);
    }

    return float4(out_col.rgb, out_col.a * outer_cov * opacity);
}
