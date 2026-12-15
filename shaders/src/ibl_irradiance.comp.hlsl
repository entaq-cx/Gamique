// IBL Diffuse Irradiance Cubemap convolution compute shader (Milestone 0.4).

TextureCube<float4> env_map : register(t0, space0);
SamplerState env_smp : register(s0, space0);
RWTexture2D<float4> out_face : register(u0, space1);

cbuffer IblParams : register(b0, space2) {
    uint face_index;
    uint face_size;
    float roughness;
    uint sample_count;
};

static const float PI = 3.14159265359;

float3 cubeDirection(uint face, float2 uv) {
    float2 st = uv * 2.0 - 1.0;
    float3 dir = float3(0.0, 0.0, 1.0);
    if (face == 0u) dir = float3( 1.0, -st.y, -st.x); // +X
    else if (face == 1u) dir = float3(-1.0, -st.y,  st.x); // -X
    else if (face == 2u) dir = float3( st.x,  1.0,  st.y); // +Y
    else if (face == 3u) dir = float3( st.x, -1.0, -st.y); // -Y
    else if (face == 4u) dir = float3( st.x, -st.y,  1.0); // +Z
    else                 dir = float3(-st.x, -st.y, -1.0); // -Z
    return normalize(dir);
}

[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= face_size || dtid.y >= face_size) return;

    float2 uv = (float2(dtid.xy) + 0.5) / (float)face_size;
    float3 N = cubeDirection(face_index, uv);
    float3 up = abs(N.y) < 0.999 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
    float3 right = normalize(cross(up, N));
    up = cross(N, right);

    float3 irradiance = float3(0.0, 0.0, 0.0);
    uint phi_steps = max(sample_count, 4u);
    uint theta_steps = max(phi_steps / 4u, 2u);
    float nr_samples = (float)(phi_steps * theta_steps);

    for (uint pi = 0u; pi < phi_steps; ++pi) {
        float phi = ((float)pi + 0.5) / (float)phi_steps * (2.0 * PI);
        float cos_phi = cos(phi);
        float sin_phi = sin(phi);
        for (uint ti = 0u; ti < theta_steps; ++ti) {
            float theta = ((float)ti + 0.5) / (float)theta_steps * (0.5 * PI);
            float sin_theta = sin(theta);
            float cos_theta = cos(theta);
            float3 tangent_sample = float3(sin_theta * cos_phi, sin_theta * sin_phi, cos_theta);
            float3 sample_vec = tangent_sample.x * right + tangent_sample.y * up + tangent_sample.z * N;
            irradiance += env_map.SampleLevel(env_smp, sample_vec, 0.0).rgb * cos_theta * sin_theta;
        }
    }

    irradiance = PI * irradiance / max(nr_samples, 1.0);
    out_face[dtid.xy] = float4(irradiance, 1.0);
}
