// Gamique Editor selection mask fragment shader (writes r8_unorm weight: 1.0 = primary, 0.5 = secondary).

cbuffer MaskFragUniform : register(b0, space3) {
    float4 mask_params; // x = mask weight in [0, 1]
};

float4 main() : SV_Target0 {
    return float4(mask_params.x, 0.0, 0.0, 1.0);
}
