// Gamique 3D basic lit fragment shader (hemisphere ambient + directional diffuse + Blinn-Phong + rim).

cbuffer FragmentUniform3D : register(b0, space3) {
    float4 base_color;
    float4 light_dir_ambient; // xyz = sun dir, w = ambient strength
    float4 camera_pos;        // xyz = camera position, w = roughness hint
};

struct PSInput {
    float4 clip_pos     : SV_Position;
    float3 world_pos    : TEXCOORD0;
    float3 world_normal : TEXCOORD1;
    float2 uv           : TEXCOORD2;
    float4 color        : TEXCOORD3;
};

float3 safeNormalize3(float3 v, float3 fallback) {
    float len_sq = dot(v, v);
    return (len_sq > 1e-12) ? (v * rsqrt(len_sq)) : fallback;
}

float4 main(PSInput input) : SV_Target0 {
    float3 N = safeNormalize3(input.world_normal, float3(0.0, 1.0, 0.0));
    float3 L = safeNormalize3(light_dir_ambient.xyz, float3(0.0, 1.0, 0.0));
    float3 V = safeNormalize3(camera_pos.xyz - input.world_pos, N);
    float3 half_vec = L + V;
    float half_len_sq = dot(half_vec, half_vec);

    float ndotl = max(dot(N, L), 0.0);
    float ndoth = (half_len_sq > 1e-12) ? max(dot(N, half_vec * rsqrt(half_len_sq)), 0.0) : 0.0;
    float fresnel_base = saturate(1.0 - max(dot(N, V), 0.0));
    float fresnel = fresnel_base * fresnel_base * fresnel_base;

    float3 albedo = base_color.rgb * input.color.rgb;

    // Sky/ground hemisphere ambient
    float hemi = N.y * 0.5 + 0.5;
    float3 sky_col = float3(0.55, 0.72, 1.00);
    float3 ground_col = float3(0.18, 0.16, 0.22);
    float3 ambient = lerp(ground_col, sky_col, hemi) * light_dir_ambient.w;

    float3 sun_col = float3(1.0, 0.97, 0.92);
    float3 diffuse = sun_col * ndotl;
    float spec_power = lerp(64.0, 12.0, saturate(camera_pos.w));
    float spec_factor = (ndotl > 0.0 && ndoth > 0.0) ? pow(ndoth, spec_power) : 0.0;
    float3 specular = sun_col * spec_factor * 1.35;
    float3 rim = float3(0.35, 0.65, 1.0) * fresnel * 0.45;

    float3 lit = max(albedo * (ambient + diffuse) + specular + rim, 0.0);
    return float4(lit, base_color.a * input.color.a);
}
