// GGX Split-Sum BRDF Integration LUT compute shader (Milestone 0.4).

RWTexture2D<float4> out_lut : register(u0, space1);

cbuffer LutParams : register(b0, space2) {
    uint2 lut_size;
    uint sample_count;
    uint pad0;
};

static const float PI = 3.14159265359;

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

float3 importanceSampleGGX(float2 xi, float3 N, float roughness) {
    float a = roughness * roughness;
    float phi = 2.0 * PI * xi.x;
    float cos_theta = sqrt((1.0 - xi.y) / (1.0 + (a * a - 1.0) * xi.y));
    float sin_theta = sqrt(max(1.0 - cos_theta * cos_theta, 0.0));

    float3 H = float3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
    float3 up = abs(N.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 tangent = normalize(cross(up, N));
    float3 bitangent = cross(N, tangent);
    return normalize(tangent * H.x + bitangent * H.y + N * H.z);
}

float geometrySchlickGGX(float ndotv, float roughness) {
    float a = roughness;
    float k = (a * a) * 0.5;
    return ndotv / max(ndotv * (1.0 - k) + k, 1e-5);
}

float geometrySmith(float ndotv, float ndotl, float roughness) {
    return geometrySchlickGGX(ndotv, roughness) * geometrySchlickGGX(ndotl, roughness);
}

[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= lut_size.x || dtid.y >= lut_size.y) return;

    float ndotv = max(((float)dtid.x + 0.5) / (float)lut_size.x, 1e-3);
    float roughness = clamp(((float)dtid.y + 0.5) / (float)lut_size.y, 0.02, 1.0);

    float3 V = float3(sqrt(max(1.0 - ndotv * ndotv, 0.0)), 0.0, ndotv);
    float3 N = float3(0.0, 0.0, 1.0);

    float scale = 0.0;
    float bias = 0.0;
    uint n = max(sample_count, 1u);

    for (uint i = 0u; i < n; ++i) {
        float2 xi = hammersley(i, n);
        float3 H = importanceSampleGGX(xi, N, roughness);
        float3 L = normalize(2.0 * dot(V, H) * H - V);

        float ndotl = max(L.z, 0.0);
        float ndoth = max(H.z, 0.0);
        float vdoth = max(dot(V, H), 0.0);

        if (ndotl > 0.0) {
            float G = geometrySmith(ndotv, ndotl, roughness);
            float G_vis = (G * vdoth) / max(ndoth * ndotv, 1e-5);
            float fc = pow(1.0 - vdoth, 5.0);
            scale += (1.0 - fc) * G_vis;
            bias += fc * G_vis;
        }
    }

    scale /= (float)n;
    bias /= (float)n;
    out_lut[dtid.xy] = float4(scale, bias, 0.0, 1.0);
}
