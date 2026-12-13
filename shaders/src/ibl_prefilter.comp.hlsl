// IBL Prefiltered Specular Environment Map compute shader (Milestone 0.4).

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
    if (face == 0u) dir = float3( 1.0, -st.y, -st.x);
    else if (face == 1u) dir = float3(-1.0, -st.y,  st.x);
    else if (face == 2u) dir = float3( st.x,  1.0,  st.y);
    else if (face == 3u) dir = float3( st.x, -1.0, -st.y);
    else if (face == 4u) dir = float3( st.x, -st.y,  1.0);
    else                 dir = float3(-st.x, -st.y, -1.0);
    return normalize(dir);
}

float radicalInverseVdC(uint bits) {
    bits = (bits << 16u) | (bits >> 16u);
    bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
    bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
    bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
    bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
    return (float)bits * 2.3283064365386963e-10;
}

float2 hammersley(uint i, uint n) {
    return float2((float)i / (float)n, radicalInverseVdC(i));
}

float3 importanceSampleGGX(float2 xi, float3 N, float r) {
    float a = r * r;
    float phi = 2.0 * PI * xi.x;
    float cos_theta = sqrt((1.0 - xi.y) / (1.0 + (a * a - 1.0) * xi.y));
    float sin_theta = sqrt(max(1.0 - cos_theta * cos_theta, 0.0));

    float3 H = float3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
    float3 up = abs(N.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 tangent = normalize(cross(up, N));
    float3 bitangent = cross(N, tangent);
    return normalize(tangent * H.x + bitangent * H.y + N * H.z);
}

[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= face_size || dtid.y >= face_size) return;

    float2 uv = (float2(dtid.xy) + 0.5) / (float)face_size;
    float3 N = cubeDirection(face_index, uv);
    float3 R = N;
    float3 V = R;

    float3 prefiltered = float3(0.0, 0.0, 0.0);
    float total_weight = 0.0;
    uint n = max(sample_count, 1u);

    for (uint i = 0u; i < n; ++i) {
        float2 xi = hammersley(i, n);
        float3 H = importanceSampleGGX(xi, N, roughness);
        float3 L = normalize(2.0 * dot(V, H) * H - V);

        float ndotl = max(dot(N, L), 0.0);
        if (ndotl > 0.0) {
            prefiltered += env_map.SampleLevel(env_smp, L, 0.0).rgb * ndotl;
            total_weight += ndotl;
        }
    }

    prefiltered /= max(total_weight, 1e-4);
    out_face[dtid.xy] = float4(prefiltered, 1.0);
}
