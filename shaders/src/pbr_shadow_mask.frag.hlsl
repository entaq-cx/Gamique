// Alpha-masked depth shadow fragment shader (discards fragments below alpha_cutoff).

struct GpuMaterial {
    float4 base_color;
    float4 mr_ao_alpha;    // x = metallic, y = roughness, z = ao_strength, w = alpha_cutoff
    float4 emissive_flags; // rgb = emissive_factor, w = asfloat(flags)
    float4 uv_scale_offset;// xy = scale, zw = offset
    float4 extra_params;   // x = normal_scale, yzw = reserved
};

Texture2D<float4> base_color_tex : register(t0, space2);
SamplerState      base_color_smp : register(s0, space2);
StructuredBuffer<GpuMaterial> materials : register(t1, space2);

struct PSInput {
    float4 clip_pos : SV_Position;
    float2 uv       : TEXCOORD0;
    float4 color    : TEXCOORD1;
    nointerpolation uint material_id : TEXCOORD2;
};

void main(PSInput input) {
    GpuMaterial mat = materials[input.material_id];
    float2 uv = input.uv * mat.uv_scale_offset.xy + mat.uv_scale_offset.zw;
    float alpha = base_color_tex.Sample(base_color_smp, uv).a * mat.base_color.a * input.color.a;
    if (alpha < mat.mr_ao_alpha.w) {
        discard;
    }
}
