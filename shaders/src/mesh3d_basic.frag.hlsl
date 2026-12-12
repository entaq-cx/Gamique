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

float4 main(PSInput input) : SV_Target0 {
    float3 N = normalize(input.world_normal);
    float3 L = normalize(light_dir_ambient.xyz);
    float3 V = normalize(camera_pos.xyz - input.world_pos);
    float3 H = normalize(L + V);

    float ndotl = max(dot(N, L), 0.0);
    float ndoth = max(dot(N, H), 0.0);
    float fresnel = pow(1.0 - max(dot(N, V), 0.0), 3.0);

    // Subtle procedural grid accent on surfaces for clear 3D spatial depth
    float2 grid = abs(frac(input.uv * 4.0 - 0.5) - 0.5);
    float edge = smoothstep(0.45, 0.49, max(grid.x, grid.y));
    float3 albedo = (base_color.rgb * input.color.rgb) * lerp(1.0, 0.88, edge);

    // Sky/ground hemisphere ambient
    float hemi = N.y * 0.5 + 0.5;
    float3 sky_col = float3(0.55, 0.72, 1.00);
    float3 ground_col = float3(0.18, 0.16, 0.22);
    float3 ambient = lerp(ground_col, sky_col, hemi) * light_dir_ambient.w;

    float3 sun_col = float3(1.0, 0.97, 0.92);
    float3 diffuse = sun_col * ndotl;
    float spec_power = lerp(64.0, 12.0, saturate(camera_pos.w));
    float3 specular = sun_col * pow(ndoth, spec_power) * 1.35;
    float3 rim = float3(0.35, 0.65, 1.0) * fresnel * 0.45;

    float3 lit = max(albedo * (ambient + diffuse) + specular + rim, 0.0);
    return float4(lit, base_color.a * input.color.a);
}
