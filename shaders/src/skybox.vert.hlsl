// Procedural skybox fullscreen vertex shader (z = 1.0 at far plane).

cbuffer SkyboxUniform : register(b0, space1) {
    column_major float4x4 inv_view_proj;
    float4 sky_params; // x = ibl_intensity
};

struct VSOutput {
    float4 clip_pos : SV_Position;
    float3 view_dir : TEXCOORD0;
};

VSOutput main(uint vid : SV_VertexID) {
    VSOutput output;
    float2 pos = float2((vid == 1u) ? 3.0 : -1.0, (vid == 2u) ? 3.0 : -1.0);
    output.clip_pos = float4(pos, 1.0, 1.0);

    float4 far_world = mul(inv_view_proj, float4(pos, 1.0, 1.0));
    output.view_dir = far_world.xyz;
    return output;
}
