// Gamique UI Uber SDF Rounded-Rect vertex shader.
// Supports solid fills, directional gradients, crisp borders, analytical drop shadows,
// RGBA textures/embedded viewports, and r8_unorm dynamic glyph alpha masks.

cbuffer UiUniformVert : register(b0, space1) {
    column_major float4x4 view_proj;
};

struct VSInput {
    float2 corner_pos   : TEXCOORD0;
    float2 corner_uv    : TEXCOORD1;
    float4 pos_size     : TEXCOORD2; // physical x, y, w, h
    float4 uv_rect      : TEXCOORD3; // u0, v0, u1, v1
    float4 clip_rect    : TEXCOORD4; // x0, y0, x1, y1
    float4 color_top    : TEXCOORD5; // linear RGBA
    float4 color_bot    : TEXCOORD6; // gradient end color
    float4 border_color : TEXCOORD7; // border or shadow tint
    float4 corner_radii : TEXCOORD8; // TL, TR, BR, BL in physical px
    float4 params       : TEXCOORD9; // border_width, shadow_blur, mode_flags (0=solid,1=rgba,2=r8_glyph,3=shadow), opacity
    float4 grad_params  : TEXCOORD10; // cos_angle, sin_angle, shadow_spread, reserved
};

struct VSOutput {
    float4 clip_pos     : SV_Position;
    float2 uv           : TEXCOORD0;
    float2 local_pos    : TEXCOORD1; // pixel offset from box center
    float2 half_size    : TEXCOORD2; // box half extents (w*0.5, h*0.5)
    float2 screen_pos   : TEXCOORD3; // physical screen position
    float4 clip_rect    : TEXCOORD4;
    float4 color_top    : TEXCOORD5;
    float4 color_bot    : TEXCOORD6;
    float4 border_color : TEXCOORD7;
    float4 corner_radii : TEXCOORD8;
    float4 params       : TEXCOORD9;
    float4 grad_params  : TEXCOORD10;
};

VSOutput main(VSInput input) {
    VSOutput output;
    float2 box_pos = input.pos_size.xy;
    float2 box_size = max(input.pos_size.zw, float2(0.0, 0.0));
    float2 half_size = box_size * 0.5;
    float2 center = box_pos + half_size;

    float mode = input.params.z;
    float shadow_blur = max(input.params.y, 0.0);
    float shadow_spread = input.grad_params.z;
    float pad = (mode >= 2.5) ? ceil(shadow_blur * 2.5 + max(shadow_spread, 0.0) + 2.0) : ((mode >= 1.5) ? 0.0 : 1.5);

    float2 quad_pos = box_pos - pad + input.corner_pos * (box_size + pad * 2.0);
    output.clip_pos = mul(view_proj, float4(quad_pos, 0.0, 1.0));
    output.uv = lerp(input.uv_rect.xy, input.uv_rect.zw, (quad_pos - box_pos) / max(box_size, float2(1e-4, 1e-4)));
    output.local_pos = quad_pos - center;
    output.half_size = half_size;
    output.screen_pos = quad_pos;
    output.clip_rect = input.clip_rect;
    output.color_top = input.color_top;
    output.color_bot = input.color_bot;
    output.border_color = input.border_color;
    output.corner_radii = input.corner_radii;
    output.params = input.params;
    output.grad_params = input.grad_params;
    return output;
}
