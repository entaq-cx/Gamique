// Gamique FXAA 3.11 edge-antialiasing fragment shader (expects perceptual luma in `.a`).

Texture2D ldr_tex : register(t0, space2);
SamplerState linear_sampler : register(s0, space2);

cbuffer FxaaUniform : register(b0, space3) {
    float4 inv_res_params; // xy = 1/viewport_size, z = contrast_threshold, w = relative_threshold
    float4 output_params;  // x = decode_srgb_to_linear (1.0 for sRGB swapchain, 0.0 for UNORM), yzw = reserved
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
};

float3 srgbToLinear(float3 c) {
    float3 clamped = max(c, 0.0);
    float3 lo = clamped / 12.92;
    float3 hi = pow((clamped + 0.055) / 1.055, 2.4);
    return lerp(lo, hi, step(0.04045, clamped));
}

float3 finalizeOutput(float3 srgb_rgb) {
    if (output_params.x > 0.5) {
        return srgbToLinear(srgb_rgb);
    }
    return srgb_rgb;
}

float sampleLuma(float2 uv) {
    float4 s = ldr_tex.Sample(linear_sampler, uv);
    return s.a;
}

float4 main(PSInput input) : SV_Target0 {
    float2 rcp = inv_res_params.xy;
    float2 uv = input.uv;

    float4 center = ldr_tex.Sample(linear_sampler, uv);
    float luma_m = center.a;
    float luma_n = sampleLuma(uv + float2(0.0, -rcp.y));
    float luma_s = sampleLuma(uv + float2(0.0,  rcp.y));
    float luma_w = sampleLuma(uv + float2(-rcp.x, 0.0));
    float luma_e = sampleLuma(uv + float2( rcp.x, 0.0));

    float luma_min = min(luma_m, min(min(luma_n, luma_s), min(luma_w, luma_e)));
    float luma_max = max(luma_m, max(max(luma_n, luma_s), max(luma_w, luma_e)));
    float luma_range = luma_max - luma_min;

    if (luma_range < max(inv_res_params.z, luma_max * inv_res_params.w)) {
        return float4(finalizeOutput(center.rgb), 1.0);
    }

    float luma_nw = sampleLuma(uv + float2(-rcp.x, -rcp.y));
    float luma_ne = sampleLuma(uv + float2( rcp.x, -rcp.y));
    float luma_sw = sampleLuma(uv + float2(-rcp.x,  rcp.y));
    float luma_se = sampleLuma(uv + float2( rcp.x,  rcp.y));

    float luma_ns = luma_n + luma_s;
    float luma_we = luma_w + luma_e;
    float subpix_rcp_range = 1.0 / luma_range;
    float subpix_nswe = luma_ns + luma_we;

    float edge_horz = abs(-2.0 * luma_w + (luma_nw + luma_sw))
                    + abs(-2.0 * luma_m + luma_ns) * 2.0
                    + abs(-2.0 * luma_e + (luma_ne + luma_se));
    float edge_vert = abs(-2.0 * luma_n + (luma_nw + luma_ne))
                    + abs(-2.0 * luma_m + luma_we) * 2.0
                    + abs(-2.0 * luma_s + (luma_sw + luma_se));
    bool is_horz = edge_horz >= edge_vert;

    float luma1 = is_horz ? luma_n : luma_w;
    float luma2 = is_horz ? luma_s : luma_e;
    float grad1 = luma1 - luma_m;
    float grad2 = luma2 - luma_m;
    bool is_1_steepest = abs(grad1) >= abs(grad2);

    float grad_scaled = 0.25 * max(abs(grad1), abs(grad2));
    float step_len = is_horz ? rcp.y : rcp.x;
    float luma_local_avg = 0.5 * (is_1_steepest ? (luma1 + luma_m) : (luma2 + luma_m));
    if (is_1_steepest) step_len = -step_len;

    float2 cur_uv = uv;
    if (is_horz) {
        cur_uv.y += step_len * 0.5;
    } else {
        cur_uv.x += step_len * 0.5;
    }

    float2 offset = is_horz ? float2(rcp.x, 0.0) : float2(0.0, rcp.y);
    float2 uv1 = cur_uv - offset;
    float2 uv2 = cur_uv + offset;

    float luma_end1 = sampleLuma(uv1) - luma_local_avg;
    float luma_end2 = sampleLuma(uv2) - luma_local_avg;
    bool reached1 = abs(luma_end1) >= grad_scaled;
    bool reached2 = abs(luma_end2) >= grad_scaled;

    if (!reached1) uv1 -= offset * 1.5;
    if (!reached2) uv2 += offset * 1.5;

    if (!reached1 || !reached2) {
        [unroll]
        for (int i = 0; i < 3; i++) {
            if (!reached1) luma_end1 = sampleLuma(uv1) - luma_local_avg;
            if (!reached2) luma_end2 = sampleLuma(uv2) - luma_local_avg;
            reached1 = abs(luma_end1) >= grad_scaled;
            reached2 = abs(luma_end2) >= grad_scaled;
            if (!reached1) uv1 -= offset * 2.0;
            if (!reached2) uv2 += offset * 2.0;
        }
    }

    float dist1 = is_horz ? (uv.x - uv1.x) : (uv.y - uv1.y);
    float dist2 = is_horz ? (uv2.x - uv.x) : (uv2.y - uv.y);
    bool is_dir1 = dist1 < dist2;
    float dist_final = min(dist1, dist2);
    float edge_thickness = dist1 + dist2;

    float pixel_offset = -dist_final / max(edge_thickness, 1e-5) + 0.5;
    bool is_luma_center_smaller = luma_m < luma_local_avg;
    bool correct_variation = ((is_dir1 ? luma_end1 : luma_end2) < 0.0) != is_luma_center_smaller;
    float final_offset = correct_variation ? pixel_offset : 0.0;

    float luma_avg = (1.0 / 12.0) * (2.0 * subpix_nswe + (luma_nw + luma_ne + luma_sw + luma_se));
    float subpix_offset1 = clamp(abs(luma_avg - luma_m) * subpix_rcp_range, 0.0, 1.0);
    float subpix_offset2 = (-2.0 * subpix_offset1 + 3.0) * subpix_offset1 * subpix_offset1;
    float subpix_offset_final = subpix_offset2 * subpix_offset2 * 0.75;

    final_offset = max(final_offset, subpix_offset_final);

    float2 final_uv = uv;
    if (is_horz) {
        final_uv.y += final_offset * step_len;
    } else {
        final_uv.x += final_offset * step_len;
    }

    return float4(finalizeOutput(ldr_tex.Sample(linear_sampler, final_uv).rgb), 1.0);
}
