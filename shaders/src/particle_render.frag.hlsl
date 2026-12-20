// GPU particle fragment shader with flipbook sampling & soft depth-fade (Milestone 0.9).

Texture2D<float4> sprite_tex     : register(t0, space2);
SamplerState      sprite_sampler : register(s0, space2);
Texture2D<float>  depth_tex      : register(t1, space2);
SamplerState      depth_sampler  : register(s1, space2);

cbuffer ParticleRenderFragUniform : register(b0, space3) {
    float4 depth_fade_params; // x = near_z, y = far_z, z = fade_distance (0 = off), w = use_soft_disc (1 = procedural)
    float4 screen_params;     // x = inv_screen_w, y = inv_screen_h, z = alpha_clip, w = reserved
};

struct PSInput {
    float4 clip_pos   : SV_Position;
    float2 uv         : TEXCOORD0;
    float2 local_uv   : TEXCOORD1;
    float4 color      : TEXCOORD2;
    float  view_depth : TEXCOORD3;
};

float linearizeDepthZO(float d, float near_z, float far_z) {
    return (near_z * far_z) / max(far_z - d * (far_z - near_z), 1e-5);
}

float4 main(PSInput input) : SV_Target0 {
    float4 tex_col = sprite_tex.Sample(sprite_sampler, input.uv);
    float2 screen_uv = input.clip_pos.xy * screen_params.xy;
    float raw_depth = depth_tex.Sample(depth_sampler, screen_uv);

    float4 col = input.color * tex_col;
    if (depth_fade_params.w > 0.5) {
        float2 centered = (input.local_uv - 0.5) * 2.0;
        float r2 = dot(centered, centered);
        float disc = saturate(1.0 - r2);
        col.a *= disc * disc;
    }

    float fade_dist = depth_fade_params.z;
    if (fade_dist > 1e-4) {
        float scene_z = linearizeDepthZO(raw_depth, depth_fade_params.x, depth_fade_params.y);
        float depth_diff = scene_z - input.view_depth;
        col.a *= saturate(depth_diff / fade_dist);
    }

    if (col.a <= screen_params.z) {
        discard;
    }
    return col;
}
