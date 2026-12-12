// Gamique immediate-mode 2D/3D debug line vertex shader.

cbuffer DebugUniform : register(b0, space1) {
    column_major float4x4 view_proj;
};

struct VSInput {
    float3 pos   : TEXCOORD0;
    float4 color : TEXCOORD1;
};

struct VSOutput {
    float4 clip_pos : SV_Position;
    float4 color    : TEXCOORD0;
};

VSOutput main(VSInput input) {
    VSOutput output;
    output.clip_pos = mul(view_proj, float4(input.pos, 1.0));
    output.color = input.color;
    return output;
}
