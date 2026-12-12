// Gamique unified GPU 2D sprite/quad fragment shader with normal mapping,
// dynamic point/spot lights (up to 16), and 2D ray-segment shadow casting (up to 32).

Texture2D albedo_tex : register(t0, space2);
SamplerState albedo_sampler : register(s0, space2);

Texture2D normal_tex : register(t1, space2);
SamplerState normal_sampler : register(s1, space2);

cbuffer Lighting2DUniform : register(b0, space3) {
    float4 ambient_and_enable;   // rgb = ambient, w = enabled (> 0.5)
    float4 counts_and_bias;      // x = light_count, y = seg_count, z = penumbra_px, w = specular_strength
    float4 light_pos_rad[16];    // x, y, z_height, inv_radius
    float4 light_col_int[16];    // r, g, b, signed_intensity (< 0 => no shadow)
    float4 light_spot[16];       // dir_x, dir_y, cos_inner, cos_outer (< -1.5 => point)
    float4 shadow_segs[32];      // ax, ay, bx, by
};

struct PSInput {
    float4 clip_pos      : SV_Position;
    float2 uv            : TEXCOORD0;
    float4 color         : TEXCOORD1;
    float4 world_and_rot : TEXCOORD2;
    float4 flags         : TEXCOORD3;
};

float cross2(float2 a, float2 b) {
    return a.x * b.y - a.y * b.x;
}

float3 safeNormalize3(float3 v, float3 fallback) {
    float len_sq = dot(v, v);
    return (len_sq > 1e-12) ? (v * rsqrt(len_sq)) : fallback;
}

float evalShadowOcclusion(float2 light_xy, float2 frag_xy, int seg_count, float penumbra_px) {
    float2 ray_d = frag_xy - light_xy;
    float ray_len = length(ray_d);
    if (ray_len <= 1e-3 || seg_count <= 0) return 1.0;

    float min_vis = 1.0;

    for (int s = 0; s < 32; ++s) {
        if (s >= seg_count) break;
        float4 seg = shadow_segs[s];
        float2 a = seg.xy;
        float2 b = seg.zw;
        float2 seg_v = b - a;
        float denom = cross2(ray_d, seg_v);
        if (abs(denom) <= 1e-6) continue;

        float2 q_p = a - light_xy;
        float t = cross2(q_p, seg_v) / denom;
        float u = cross2(q_p, ray_d) / denom;

        if (t > 0.002 && t < 0.996) {
            if (u >= 0.0 && u <= 1.0) {
                return 0.0;
            }
            // Soft penumbra margin past segment endpoints
            float edge_dist = (u < 0.0) ? (-u * length(seg_v)) : ((u - 1.0) * length(seg_v));
            float penumbra_w = max(penumbra_px * t, 0.001);
            if (edge_dist < penumbra_w) {
                min_vis = min(min_vis, edge_dist / penumbra_w);
            }
        }
    }
    return saturate(min_vis);
}

float4 main(PSInput input) : SV_Target0 {
    float has_tex = input.flags.x;
    float lit_factor = input.flags.y;
    float is_upright = input.flags.w;

    float4 texel = albedo_tex.Sample(albedo_sampler, input.uv);
    float3 normal_sample = normal_tex.Sample(normal_sampler, input.uv).xyz * 2.0 - 1.0;

    float4 base_col = (has_tex > 0.5) ? (texel * input.color) : input.color;

    if (ambient_and_enable.w < 0.5 || lit_factor < 0.5) {
        return base_col;
    }

    float c = input.world_and_rot.z;
    float s = input.world_and_rot.w;
    float nz = max(normal_sample.z, 0.05);
    float3 N;
    float3 V;
    if (is_upright > 0.5) {
        // Upright HD-2D sprite stands vertically in the rotated XZ plane facing (s, -c, 0) (-Y when rot = 0):
        // Tangent T = (c, s, 0), Bitangent B = (0, 0, 1) (+Z), Front Normal N_face = (s, -c, 0).
        float3 n_world = float3(
            normal_sample.x * c + nz * s,
            normal_sample.x * s - nz * c,
            normal_sample.y
        );
        N = safeNormalize3(n_world, float3(s, -c, 0.0));
        V = normalize(float3(0.0, -0.55, 0.84));
    } else {
        float2 n_rot = float2(
            normal_sample.x * c - normal_sample.y * s,
            normal_sample.x * s + normal_sample.y * c
        );
        N = safeNormalize3(float3(n_rot.x, n_rot.y, nz), float3(0.0, 0.0, 1.0));
        V = float3(0.0, 0.0, 1.0);
    }

    float3 world_pos = float3(input.world_and_rot.xy, input.flags.z);

    float3 accum = base_col.rgb * ambient_and_enable.rgb;
    int light_count = min((int)counts_and_bias.x, 16);
    int seg_count = min((int)counts_and_bias.y, 32);
    float penumbra_px = counts_and_bias.z;
    float spec_strength = counts_and_bias.w;

    for (int i = 0; i < 16; ++i) {
        if (i >= light_count) break;

        float4 lpr = light_pos_rad[i];
        float4 lci = light_col_int[i];
        float4 lsp = light_spot[i];

        float3 light_pos = float3(lpr.x, lpr.y, lpr.z);
        float3 to_light = light_pos - world_pos;
        float dist_2d = length(to_light.xy);
        float norm_d = saturate(dist_2d * lpr.w);
        if (norm_d >= 1.0) continue;

        float atten = 1.0 - norm_d * norm_d;
        atten *= atten;

        // Spotlight cone attenuation when cos_outer > -1.5
        float spot_atten = 1.0;
        if (lsp.w > -1.5 && dist_2d > 1e-4) {
            float2 frag_from_light = (world_pos.xy - light_pos.xy) / dist_2d;
            float cos_theta = dot(frag_from_light, lsp.xy);
            spot_atten = (lsp.z > lsp.w + 1e-5) ? smoothstep(lsp.w, lsp.z, cos_theta) : step(lsp.w, cos_theta);
            if (spot_atten <= 0.001) continue;
        }

        float shadow = 1.0;
        if (lci.w >= 0.0 && seg_count > 0) {
            shadow = evalShadowOcclusion(light_pos.xy, world_pos.xy, seg_count, penumbra_px);
            if (shadow <= 0.001) continue;
        }

        float3 L = safeNormalize3(to_light, N);
        float ndotl = saturate(dot(N, L));
        float3 half_vec = L + V;
        float half_len_sq = dot(half_vec, half_vec);
        float ndoth = (half_len_sq > 1e-12) ? saturate(dot(N, half_vec * rsqrt(half_len_sq))) : 0.0;
        float spec = (ndotl > 0.0 && ndoth > 0.0) ? pow(ndoth, 24.0) * spec_strength : 0.0;

        float intensity = abs(lci.w);
        accum += (base_col.rgb * ndotl + spec) * lci.rgb * (intensity * atten * spot_atten * shadow);
    }

    return float4(accum, base_col.a);
}
