// Gamique unified GPU 2D instanced sprite/quad vertex shader.
// Supports flat 2D quads and upright HD-2D standing sprites.
// Cross-compiled AOT via SDL_shadercross to SPIR-V, DXIL, and MSL.

cbuffer Uniform2D : register(b0, space1) {
    column_major float4x4 view_proj;
    float4 camera_params; // x = y_up (1.0 when +Y is visual up, 0.0 when +Y is visual down)
};

struct VSInput {
    float2 corner_pos : TEXCOORD0; // [0..1, 0..1]
    float2 corner_uv  : TEXCOORD1;
    float4 pos_size   : TEXCOORD2; // x, y, w, h
    float4 uv_rect    : TEXCOORD3; // u0, v0, u1, v1
    float4 color      : TEXCOORD4; // r, g, b, a
    float4 params     : TEXCOORD5; // rotation_rad, z_depth, mode_flags (has_tex + 2*upright), lit_factor
};

struct VSOutput {
    float4 clip_pos      : SV_Position;
    float2 uv            : TEXCOORD0;
    float4 color         : TEXCOORD1;
    float4 world_and_rot : TEXCOORD2; // world_x, world_y, cos_r, sin_r
    float4 flags         : TEXCOORD3; // has_tex, lit_factor, world_z, is_upright
};

VSOutput main(VSInput input) {
    VSOutput output;

    float mode_flags = input.params.z;
    float is_upright = (mode_flags >= 1.5) ? 1.0 : 0.0;
    float has_tex = (fmod(mode_flags, 2.0) >= 0.5) ? 1.0 : 0.0;

    float s = sin(input.params.x);
    float c = cos(input.params.x);
    float3 world_pos;

    if (is_upright > 0.5) {
        // Upright HD-2D sprite: bottom edge sits at (x..x+w, y, z_depth), rises along +Z
        float local_x = (input.corner_pos.x - 0.5) * input.pos_size.z;
        float world_x = input.pos_size.x + input.pos_size.z * 0.5 + local_x * c;
        float world_y = input.pos_size.y + local_x * s;
        float world_z = input.params.y + (1.0 - input.corner_pos.y) * input.pos_size.w;
        world_pos = float3(world_x, world_y, world_z);
    } else {
        // Rotate around quad center in XY plane
        float2 centered = (input.corner_pos - 0.5) * input.pos_size.zw;
        float2 rotated = float2(
            centered.x * c - centered.y * s,
            centered.x * s + centered.y * c
        );
        float2 world_xy = input.pos_size.xy + input.pos_size.zw * 0.5 + rotated;
        world_pos = float3(world_xy, input.params.y);
    }

    float2 corner_uv = input.corner_uv;
    if (camera_params.x > 0.5 && is_upright < 0.5) {
        // In Y-up camera modes, flat quads place corner_pos.y = 0 at pos.y (visual bottom)
        // and corner_pos.y = 1 at pos.y + h (visual top). Flip local V so uv_rect.y (v0)
        // stays at the visual top across all camera modes.
        corner_uv.y = 1.0 - corner_uv.y;
    }

    output.clip_pos = mul(view_proj, float4(world_pos, 1.0));
    output.uv = lerp(input.uv_rect.xy, input.uv_rect.zw, corner_uv);
    output.color = input.color;
    output.world_and_rot = float4(world_pos.x, world_pos.y, c, s);
    output.flags = float4(has_tex, input.params.w, world_pos.z, is_upright);
    return output;
}
