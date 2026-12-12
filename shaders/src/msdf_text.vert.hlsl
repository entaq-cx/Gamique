// Gamique MSDF (Multi-Channel Signed Distance Field) text vertex shader.

cbuffer MsdfUniformVert : register(b0, space1) {
    column_major float4x4 view_proj;
};

struct VSInput {
    float2 corner_pos    : TEXCOORD0;
    float2 corner_uv     : TEXCOORD1;
    float4 pos_size      : TEXCOORD2;
    float4 uv_rect       : TEXCOORD3;
    float4 color         : TEXCOORD4;
    float4 outline_color : TEXCOORD5;
};

struct VSOutput {
    float4 clip_pos      : SV_Position;
    float2 uv            : TEXCOORD0;
    float4 color         : TEXCOORD1;
    float4 outline_color : TEXCOORD2;
};

VSOutput main(VSInput input) {
    VSOutput output;
    float2 world_xy = input.pos_size.xy + input.corner_pos * input.pos_size.zw;
    output.clip_pos = mul(view_proj, float4(world_xy, 0.0, 1.0));
    output.uv = lerp(input.uv_rect.xy, input.uv_rect.zw, input.corner_uv);
    output.color = input.color;
    output.outline_color = input.outline_color;
    return output;
}
