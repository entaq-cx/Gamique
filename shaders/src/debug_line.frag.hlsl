// Gamique immediate-mode 2D/3D debug line fragment shader.

struct PSInput {
    float4 clip_pos : SV_Position;
    float4 color    : TEXCOORD0;
};

float4 main(PSInput input) : SV_Target0 {
    return input.color;
}
