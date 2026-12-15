// Milestone 0.4 PBR Metallic-Roughness + Split-Sum IBL + Clustered Forward+ + CSM & Shadow Atlas fragment shader.

struct GpuMaterial {
    float4 base_color;
    float4 mr_ao_alpha;    // x = metallic, y = roughness, z = ao_strength, w = alpha_cutoff
    float4 emissive_flags; // rgb = emissive_factor, w = asfloat(flags)
    float4 uv_scale_offset;// xy = scale, zw = offset
    float4 extra_params;   // x = normal_scale, yzw = reserved
};

struct GpuLight {
    float4 pos_range;       // xyz = world position, w = range
    float4 color_intensity; // rgb = linear color, w = intensity
    float4 dir_inner_cos;   // xyz = normalized direction, w = cos(inner)
    uint4 type_outer_shadow;// x = type (0=point, 1=spot), y = asuint(cos(outer)), z = shadow_index, w = shadow_count
};

struct GpuShadowAtlasEntry {
    column_major float4x4 view_proj;
    float4 uv_rect; // x = u_min, y = v_min, z = u_scale, w = v_scale
};

Texture2D<float4> base_color_tex         : register(t0, space2);
SamplerState      base_color_smp         : register(s0, space2);
Texture2D<float4> metallic_roughness_tex : register(t1, space2);
SamplerState      metallic_roughness_smp : register(s1, space2);
Texture2D<float4> normal_tex             : register(t2, space2);
SamplerState      normal_smp             : register(s2, space2);
Texture2D<float4> occlusion_tex          : register(t3, space2);
SamplerState      occlusion_smp          : register(s3, space2);
Texture2D<float4> emissive_tex           : register(t4, space2);
SamplerState      emissive_smp           : register(s4, space2);
TextureCube<float4> ibl_irradiance       : register(t5, space2);
SamplerState        ibl_irradiance_smp   : register(s5, space2);
TextureCube<float4> ibl_prefiltered      : register(t6, space2);
SamplerState        ibl_prefiltered_smp  : register(s6, space2);
Texture2D<float4>   ibl_brdf_lut         : register(t7, space2);
SamplerState        ibl_brdf_lut_smp     : register(s7, space2);
Texture2DArray<float4> csm_shadow_map    : register(t8, space2);
SamplerState           csm_shadow_smp    : register(s8, space2);
Texture2D<float4>      shadow_atlas      : register(t9, space2);
SamplerState           shadow_atlas_smp  : register(s9, space2);

StructuredBuffer<GpuMaterial>         materials            : register(t10, space2);
StructuredBuffer<GpuLight>            lights               : register(t11, space2);
StructuredBuffer<uint2>               cluster_grid         : register(t12, space2);
StructuredBuffer<uint>                cluster_indices      : register(t13, space2);
StructuredBuffer<GpuShadowAtlasEntry> shadow_atlas_entries : register(t14, space2);

cbuffer PbrSceneUniform : register(b0, space3) {
    float4 camera_pos_ibl;       // xyz = camera world pos, w = ibl_intensity
    float4 sun_dir_intensity;    // xyz = normalized dir toward sun, w = sun_intensity
    float4 sun_color_enabled;    // rgb = linear sun color, w = shadow flags bitmask as float (bit 0 = CSM, bit 1 = atlas)
    float4 csm_splits;           // x,y,z,w = far view depth of cascades 0..3
    float4 cluster_params;       // x = screen_w, y = screen_h, z = near_z, w = far_z
    uint4  cluster_dims;         // x = tiles_x, y = tiles_y, z = slices_z, w = prefilter_max_mip
    float4 shadow_params;        // x = csm_texel_size, y = atlas_texel_size, z = csm_bias, w = atlas_bias
    column_major float4x4 csm_view_proj[4];
};

struct PSInput {
    float4 clip_pos      : SV_Position;
    float3 world_pos     : TEXCOORD0;
    float3 world_normal  : TEXCOORD1;
    float4 world_tangent : TEXCOORD2;
    float2 uv            : TEXCOORD3;
    float4 color         : TEXCOORD4;
    nointerpolation uint material_id : TEXCOORD5;
    float  view_depth    : TEXCOORD6;
};

static const float PI = 3.14159265359;

float3 safeNorm3(float3 v, float3 fb) {
    float l2 = dot(v, v);
    return (l2 > 1e-12) ? (v * rsqrt(l2)) : fb;
}

float distributionGGX(float ndoth, float roughness) {
    float a = roughness * roughness;
    float a2 = a * a;
    float denom = (ndoth * ndoth) * (a2 - 1.0) + 1.0;
    return a2 / max(PI * denom * denom, 1e-6);
}

float geometrySmithCorrelated(float ndotv, float ndotl, float roughness) {
    float a = roughness * roughness;
    float a2 = a * a;
    float ggxv = ndotl * sqrt(ndotv * ndotv * (1.0 - a2) + a2);
    float ggxl = ndotv * sqrt(ndotl * ndotl * (1.0 - a2) + a2);
    return 0.5 / max(ggxv + ggxl, 1e-5);
}

float3 fresnelSchlick(float cos_theta, float3 f0) {
    return f0 + (1.0 - f0) * pow(saturate(1.0 - cos_theta), 5.0);
}

float3 fresnelSchlickRoughness(float cos_theta, float3 f0, float roughness) {
    float inv_r = 1.0 - roughness;
    return f0 + (max(float3(inv_r, inv_r, inv_r), f0) - f0) * pow(saturate(1.0 - cos_theta), 5.0);
}

float3 evaluateBRDF(
    float3 N,
    float3 V,
    float3 L,
    float3 albedo,
    float metallic,
    float roughness,
    float3 f0,
    float3 radiance
) {
    float ndotl = max(dot(N, L), 0.0);
    if (ndotl <= 0.0) return float3(0.0, 0.0, 0.0);

    float3 H = safeNorm3(V + L, N);
    float ndotv = max(dot(N, V), 1e-4);
    float ndoth = max(dot(N, H), 0.0);
    float vdoth = max(dot(V, H), 0.0);

    float D = distributionGGX(ndoth, roughness);
    float Vis = geometrySmithCorrelated(ndotv, ndotl, roughness);
    float3 F = fresnelSchlick(vdoth, f0);

    float3 specular = D * Vis * F;
    float3 kD = (1.0 - F) * (1.0 - metallic);
    float3 diffuse = kD * albedo / PI;

    return (diffuse + specular) * radiance * ndotl;
}

float sampleCsmCascade(uint cascade_idx, float3 world_pos, float3 N, float ndotl) {
    float3 biased_pos = world_pos + N * (shadow_params.z * (1.0 + (float)cascade_idx * 0.75));
    float4 lp = mul(csm_view_proj[cascade_idx], float4(biased_pos, 1.0));
    float3 ndc = lp.xyz / max(lp.w, 1e-6);
    float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || ndc.z <= 0.0 || ndc.z >= 1.0) {
        return 1.0;
    }

    float slope_bias = max(0.0012 * (1.0 - ndotl), 0.00035) * (1.0 + (float)cascade_idx * 0.35);
    float ref_z = ndc.z - slope_bias;
    float texel = shadow_params.x;

    float sum = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            float2 suv = clamp(uv + float2((float)dx, (float)dy) * texel, float2(0.0, 0.0), float2(1.0, 1.0));
            float depth = csm_shadow_map.SampleLevel(csm_shadow_smp, float3(suv, (float)cascade_idx), 0.0).r;
            sum += (ref_z <= depth) ? 1.0 : 0.0;
        }
    }
    return sum / 9.0;
}

float sampleDirectionalShadow(float3 world_pos, float3 N, float view_depth, float ndotl) {
    uint shadow_flags = (uint)max(sun_color_enabled.w + 0.5, 0.0);
    if ((shadow_flags & 1u) == 0u) return 1.0;

    uint cascade = 3u;
    if (view_depth < csm_splits.x) cascade = 0u;
    else if (view_depth < csm_splits.y) cascade = 1u;
    else if (view_depth < csm_splits.z) cascade = 2u;

    float s0 = sampleCsmCascade(cascade, world_pos, N, ndotl);
    if (cascade < 3u) {
        float split_end = (cascade == 0u) ? csm_splits.x : ((cascade == 1u) ? csm_splits.y : csm_splits.z);
        float blend_band = split_end * 0.12;
        float dist_to_edge = split_end - view_depth;
        if (dist_to_edge < blend_band) {
            float s1 = sampleCsmCascade(cascade + 1u, world_pos, N, ndotl);
            float t = saturate(1.0 - dist_to_edge / max(blend_band, 1e-4));
            return lerp(s0, s1, t);
        }
    }
    return s0;
}

uint selectCubeFace(float3 dir) {
    float3 ad = abs(dir);
    if (ad.x >= ad.y && ad.x >= ad.z) {
        return (dir.x >= 0.0) ? 0u : 1u;
    } else if (ad.y >= ad.z) {
        return (dir.y >= 0.0) ? 2u : 3u;
    }
    return (dir.z >= 0.0) ? 4u : 5u;
}

float sampleAtlasShadow(uint entry_idx, float3 world_pos, float3 N, float ndotl) {
    GpuShadowAtlasEntry entry = shadow_atlas_entries[entry_idx];
    float3 biased_pos = world_pos + N * shadow_params.w;
    float4 lp = mul(entry.view_proj, float4(biased_pos, 1.0));
    if (lp.w <= 1e-5) return 1.0;

    float3 ndc = lp.xyz / lp.w;
    float2 local_uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (local_uv.x < 0.0 || local_uv.x > 1.0 || local_uv.y < 0.0 || local_uv.y > 1.0 || ndc.z <= 0.0 || ndc.z >= 1.0) {
        return 1.0;
    }

    float texel = shadow_params.y;
    float2 uv_min = entry.uv_rect.xy + float2(texel, texel);
    float2 uv_max = entry.uv_rect.xy + entry.uv_rect.zw - float2(texel, texel);
    float2 atlas_uv = entry.uv_rect.xy + local_uv * entry.uv_rect.zw;

    float ref_z = ndc.z - max(0.0015 * (1.0 - ndotl), 0.0004);
    float sum = 0.0;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            float2 suv = clamp(atlas_uv + float2((float)dx, (float)dy) * texel, uv_min, uv_max);
            float depth = shadow_atlas.SampleLevel(shadow_atlas_smp, suv, 0.0).r;
            sum += (ref_z <= depth) ? 1.0 : 0.0;
        }
    }
    return sum / 9.0;
}

float4 main(PSInput input, bool is_front_face : SV_IsFrontFace) : SV_Target0 {
    GpuMaterial mat = materials[input.material_id];
    float2 uv = input.uv * mat.uv_scale_offset.xy + mat.uv_scale_offset.zw;

    float4 tex_albedo = base_color_tex.Sample(base_color_smp, uv);
    float4 base_rgba = tex_albedo * mat.base_color * input.color;

    uint mat_flags = asuint(mat.emissive_flags.w);
    if ((mat_flags & 1u) != 0u && base_rgba.a < mat.mr_ao_alpha.w) {
        discard;
    }

    if ((mat_flags & 2u) != 0u) {
        return float4(base_rgba.rgb + emissive_tex.Sample(emissive_smp, uv).rgb * mat.emissive_flags.rgb, base_rgba.a);
    }

    float face_sign = is_front_face ? 1.0 : -1.0;
    float3 orig_N = safeNorm3(input.world_normal, float3(0.0, 1.0, 0.0));
    float3 world_T = safeNorm3(input.world_tangent.xyz - orig_N * dot(orig_N, input.world_tangent.xyz), float3(1.0, 0.0, 0.0));
    float3 world_B = cross(orig_N, world_T) * ((input.world_tangent.w < 0.0) ? -1.0 : 1.0);
    float3 normal_sample = normal_tex.Sample(normal_smp, uv).xyz * 2.0 - 1.0;
    normal_sample.xy *= mat.extra_params.x;
    float3 geom_N = orig_N * face_sign;
    float3 N = safeNorm3(world_T * normal_sample.x + world_B * normal_sample.y + orig_N * normal_sample.z, orig_N) * face_sign;

    float4 mr_sample = metallic_roughness_tex.Sample(metallic_roughness_smp, uv);
    float metallic = saturate(mat.mr_ao_alpha.x * mr_sample.b);
    float roughness = clamp(mat.mr_ao_alpha.y * mr_sample.g, 0.04, 1.0);
    float ao = lerp(1.0, occlusion_tex.Sample(occlusion_smp, uv).r, saturate(mat.mr_ao_alpha.z));

    float3 V = safeNorm3(camera_pos_ibl.xyz - input.world_pos, N);
    float3 f0 = lerp(float3(0.04, 0.04, 0.04), base_rgba.rgb, metallic);

    // 1. Directional Sun Light + 4-Cascade CSM
    float3 sun_L = safeNorm3(sun_dir_intensity.xyz, float3(0.0, 1.0, 0.0));
    float sun_ndotl = max(dot(N, sun_L), 0.0);
    float sun_shadow = (sun_ndotl > 0.0) ? sampleDirectionalShadow(input.world_pos, geom_N, input.view_depth, sun_ndotl) : 0.0;
    float3 lo = evaluateBRDF(N, V, sun_L, base_rgba.rgb, metallic, roughness, f0, sun_color_enabled.rgb * sun_dir_intensity.w) * sun_shadow;

    // 2. Clustered Forward+ Point & Spot Lights
    uint nx = cluster_dims.x;
    uint ny = cluster_dims.y;
    uint nz = cluster_dims.z;
    float near_z = max(cluster_params.z, 1e-3);
    float far_z = max(cluster_params.w, near_z + 1.0);
    uint tx = min((uint)(saturate(input.clip_pos.x / max(cluster_params.x, 1.0)) * (float)nx), nx - 1u);
    uint ty = min((uint)(saturate(input.clip_pos.y / max(cluster_params.y, 1.0)) * (float)ny), ny - 1u);
    float log_z = log2(max(input.view_depth, near_z) / near_z) / log2(far_z / near_z);
    uint tz = min((uint)(saturate(log_z) * (float)nz), nz - 1u);
    uint cluster_id = tx + ty * nx + tz * nx * ny;

    uint2 grid_entry = cluster_grid[cluster_id];
    uint list_offset = grid_entry.x;
    uint list_count = grid_entry.y;
    uint shadow_flags = (uint)max(sun_color_enabled.w + 0.5, 0.0);
    bool atlas_shadows_enabled = (shadow_flags & 2u) != 0u;

    for (uint ci = 0u; ci < list_count; ++ci) {
        uint li = cluster_indices[list_offset + ci];
        GpuLight l = lights[li];
        float3 to_light = l.pos_range.xyz - input.world_pos;
        float dist_sq = dot(to_light, to_light);
        float range = max(l.pos_range.w, 1e-3);
        if (dist_sq >= range * range) continue;

        float dist = sqrt(max(dist_sq, 1e-6));
        float3 L = to_light / dist;
        float range_ratio = saturate(1.0 - pow(dist / range, 4.0));
        float attenuation = (range_ratio * range_ratio) / max(dist_sq + 0.15, 0.01);

        if (l.type_outer_shadow.x == 1u) {
            float cos_theta = dot(-L, safeNorm3(l.dir_inner_cos.xyz, float3(0.0, -1.0, 0.0)));
            float outer_cos = asfloat(l.type_outer_shadow.y);
            float inner_cos = l.dir_inner_cos.w;
            float spot_atten = saturate((cos_theta - outer_cos) / max(inner_cos - outer_cos, 1e-4));
            attenuation *= spot_atten;
        }
        if (attenuation <= 1e-5) continue;

        float light_shadow = 1.0;
        if (atlas_shadows_enabled && l.type_outer_shadow.z != 0xFFFFFFFFu) {
            float ndotl = max(dot(N, L), 0.0);
            if (l.type_outer_shadow.w == 6u) {
                uint face = selectCubeFace(-to_light);
                light_shadow = sampleAtlasShadow(l.type_outer_shadow.z + face, input.world_pos, geom_N, ndotl);
            } else {
                light_shadow = sampleAtlasShadow(l.type_outer_shadow.z, input.world_pos, geom_N, ndotl);
            }
        }

        lo += evaluateBRDF(N, V, L, base_rgba.rgb, metallic, roughness, f0, l.color_intensity.rgb * l.color_intensity.w * attenuation) * light_shadow;
    }

    // 3. Split-Sum Image-Based Lighting (IBL)
    float ibl_scale = camera_pos_ibl.w;
    float3 ambient = float3(0.03, 0.03, 0.035) * base_rgba.rgb * ao;
    if (ibl_scale > 0.0) {
        float ndotv = max(dot(N, V), 1e-4);
        float3 F_ibl = fresnelSchlickRoughness(ndotv, f0, roughness);
        float3 kD_ibl = (1.0 - F_ibl) * (1.0 - metallic);
        float3 irradiance = ibl_irradiance.Sample(ibl_irradiance_smp, N).rgb;
        float3 diffuse_ibl = irradiance * base_rgba.rgb;

        float3 R = reflect(-V, N);
        float max_mip = (float)cluster_dims.w;
        float3 prefiltered = ibl_prefiltered.SampleLevel(ibl_prefiltered_smp, R, roughness * max_mip).rgb;
        float2 brdf = ibl_brdf_lut.Sample(ibl_brdf_lut_smp, float2(ndotv, roughness)).rg;
        float3 spec_ibl = prefiltered * (F_ibl * brdf.x + brdf.y);

        ambient = (kD_ibl * diffuse_ibl + spec_ibl) * ao * ibl_scale;
    }

    float3 emissive = emissive_tex.Sample(emissive_smp, uv).rgb * mat.emissive_flags.rgb;
    float3 final_color = max(ambient + lo + emissive, 0.0);
    return float4(final_color, base_rgba.a);
}
