// Gamique Editor entity-ID picking vertex shader (RH, [0, 1] depth).
// Cross-compiled AOT via SDL_shadercross to SPIR-V, DXIL, and MSL.

cbuffer PickVertUniform : register(b0, space1) {
    column_major float4x4 mvp;
};

struct VSInput {
    float3 pos : TEXCOORD0;
};

float4 main(VSInput input) : SV_Position {
    return mul(mvp, float4(input.pos, 1.0));
}
