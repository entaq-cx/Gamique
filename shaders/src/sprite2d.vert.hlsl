// Gamique unified GPU 2D instanced sprite/quad vertex shader.
// Cross-compiled AOT via SDL_shadercross to SPIR-V, DXIL, and MSL.

cbuffer Uniform2D : register(b0, space1) {
    column_major float4x4 view_proj;
};

struct VSInput {
    float2 corner_pos : TEXCOORD0; // [0..1, 0..1]
    float2 corner_uv  : TEXCOORD1;
    float4 pos_size   : TEXCOORD2; // x, y, w, h
    float4 uv_rect    : TEXCOORD3; // u0, v0, u1, v1
    float4 color      : TEXCOORD4; // r, g, b, a
    float4 params     : TEXCOORD5; // rotation_rad, z_depth, tex_flags, pad
};

struct VSOutput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
    float4 color    : TEXCOORD1;
};

VSOutput main(VSInput input) {
    VSOutput output;

    // Rotate around quad center in pixel/world space
    float2 centered = (input.corner_pos - 0.5) * input.pos_size.zw;
    float s = sin(input.params.x);
    float c = cos(input.params.x);
    float2 rotated = float2(
        centered.x * c - centered.y * s,
        centered.x * s + centered.y * c
    );
    float2 world_xy = input.pos_size.xy + input.pos_size.zw * 0.5 + rotated;

    output.clip_pos = mul(view_proj, float4(world_xy, input.params.y, 1.0));
    output.uv = lerp(input.uv_rect.xy, input.uv_rect.zw, input.corner_uv);
    output.color = input.color;
    return output;
}
