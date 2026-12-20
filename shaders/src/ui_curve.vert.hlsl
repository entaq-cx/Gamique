// Gamique UI anti-aliased polyline / Bezier curve segment vertex shader.

cbuffer UiCurveUniformVert : register(b0, space1) {
    column_major float4x4 view_proj;
};

struct VSInput {
    float2 corner_pos  : TEXCOORD0;
    float2 corner_uv   : TEXCOORD1;
    float4 p0_p1       : TEXCOORD2; // p0.x, p0.y, p1.x, p1.y in physical px
    float4 clip_rect   : TEXCOORD3; // x0, y0, x1, y1
    float4 color_start : TEXCOORD4;
    float4 color_end   : TEXCOORD5;
    float4 params      : TEXCOORD6; // thickness_px, aa_px, dash_period_px, dash_phase_px
};

struct VSOutput {
    float4 clip_pos    : SV_Position;
    float2 screen_pos  : TEXCOORD0;
    float4 p0_p1       : TEXCOORD1;
    float4 clip_rect   : TEXCOORD2;
    float4 color_start : TEXCOORD3;
    float4 color_end   : TEXCOORD4;
    float4 params      : TEXCOORD5;
};

VSOutput main(VSInput input) {
    VSOutput output;
    float2 p0 = input.p0_p1.xy;
    float2 p1 = input.p0_p1.zw;
    float2 delta = p1 - p0;
    float seg_len = length(delta);

    float2 dir = (seg_len > 1e-4) ? (delta / seg_len) : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x);

    float half_t = max(input.params.x, 0.5) * 0.5;
    float aa_px = max(input.params.y, 0.75);
    float pad = half_t + aa_px + 1.0;

    float along = lerp(-pad, seg_len + pad, input.corner_pos.x);
    float across = lerp(-pad, pad, input.corner_pos.y);
    float2 pos = p0 + dir * along + perp * across;

    output.clip_pos = mul(view_proj, float4(pos, 0.0, 1.0));
    output.screen_pos = pos;
    output.p0_p1 = input.p0_p1;
    output.clip_rect = input.clip_rect;
    output.color_start = input.color_start;
    output.color_end = input.color_end;
    output.params = input.params;
    return output;
}
