// Skybox cubemap sampling fragment shader.

TextureCube<float4> env_map : register(t0, space2);
SamplerState        env_smp : register(s0, space2);

cbuffer SkyboxFragUniform : register(b0, space3) {
    float4 sky_params; // x = ibl_intensity
};

struct PSInput {
    float4 clip_pos : SV_Position;
    float3 view_dir : TEXCOORD0;
};

float4 main(PSInput input) : SV_Target0 {
    float3 dir = normalize(input.view_dir);
    float3 col = env_map.SampleLevel(env_smp, dir, 0.0).rgb * max(sky_params.x, 0.0);
    return float4(col, 1.0);
}
