// Gamique unified GPU 2D instanced sprite/quad fragment shader.

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
    float4 color    : TEXCOORD1;
};

float4 main(PSInput input) : SV_Target0 {
    // Subtle soft highlight gradient across the quad for clean UI/HUD readability
    float grad = lerp(1.06, 0.92, input.uv.y);
    return float4(input.color.rgb * grad, input.color.a);
}
