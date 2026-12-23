// GPU particle simulation & alive-index compaction compute shader (Milestone 0.9).
// Integrates gravity, drag, curl-noise turbulence, vortex/attractor fields,
// evaluates 64-entry color/size LUTs, and appends alive indices for indirect drawing.

struct GpuParticle {
    float4 pos_age;
    float4 vel_life;
    float4 color;
    float4 size_rot_aux;
};

// Entries [0..63] = RGBA color LUT over normalized lifetime [0..1]
// Entries [64..79] = 64 packed float size multipliers (4 per float4)
StructuredBuffer<float4> lut_data : register(t0, space0);

RWStructuredBuffer<GpuParticle> particles : register(u0, space1);
RWStructuredBuffer<uint> alive_indices    : register(u1, space1);
// Plain uint buffer matching DrawIndirectCommand: [0]=vertex_count(6), [1]=instance_count, [2]=first_vertex(0), [3]=first_instance(0)
RWStructuredBuffer<uint> indirect_cmd     : register(u2, space1);

cbuffer SimUniform : register(b0, space2) {
    float4 gravity_drag;      // xyz = gravity, w = linear_drag
    float4 curl_params;       // x = strength, y = frequency, z = speed, w = time_s
    float4 attractor_pos_str; // xyz = attractor/vortex pos, w = radial_strength
    float4 vortex_axis_str;   // xyz = vortex axis, w = vortex_strength
    float4 sim_dt_size;       // x = dt, y = base_size_scale, z = flipbook_frames, w = flipbook_speed
    uint4  sim_counts;        // x = max_particles, y = is_2d, z = flags, w = reserved
};

float hash31(float3 p) {
    p = frac(p * 0.1031);
    p += dot(p, p.yzx + 33.33);
    return frac((p.x + p.y) * p.z);
}

float noise3(float3 p) {
    float3 i = floor(p);
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);

    float n000 = hash31(i + float3(0, 0, 0));
    float n100 = hash31(i + float3(1, 0, 0));
    float n010 = hash31(i + float3(0, 1, 0));
    float n110 = hash31(i + float3(1, 1, 0));
    float n001 = hash31(i + float3(0, 0, 1));
    float n101 = hash31(i + float3(1, 0, 1));
    float n011 = hash31(i + float3(0, 1, 1));
    float n111 = hash31(i + float3(1, 1, 1));

    float nx00 = lerp(n000, n100, f.x);
    float nx10 = lerp(n010, n110, f.x);
    float nx01 = lerp(n001, n101, f.x);
    float nx11 = lerp(n011, n111, f.x);
    float nxy0 = lerp(nx00, nx10, f.y);
    float nxy1 = lerp(nx01, nx11, f.y);
    return lerp(nxy0, nxy1, f.z) * 2.0 - 1.0;
}

float3 potential3(float3 p) {
    return float3(
        noise3(p + float3(0.0, 13.7, 7.1)),
        noise3(p + float3(19.3, 0.0, 29.4)),
        noise3(p + float3(5.9, 41.2, 0.0))
    );
}

float3 curlNoise(float3 p) {
    const float e = 0.05;
    float3 dx = float3(e, 0.0, 0.0);
    float3 dy = float3(0.0, e, 0.0);
    float3 dz = float3(0.0, 0.0, e);

    float3 px0 = potential3(p - dx);
    float3 px1 = potential3(p + dx);
    float3 py0 = potential3(p - dy);
    float3 py1 = potential3(p + dy);
    float3 pz0 = potential3(p - dz);
    float3 pz1 = potential3(p + dz);

    float x = (py1.z - py0.z) - (pz1.y - pz0.y);
    float y = (pz1.x - pz0.x) - (px1.z - px0.z);
    float z = (px1.y - px0.y) - (py1.x - py0.x);
    return float3(x, y, z) / (2.0 * e);
}

float4 sampleColorLut(float t) {
    float idx_f = saturate(t) * 63.0;
    uint i0 = (uint)idx_f;
    uint i1 = min(i0 + 1u, 63u);
    return lerp(lut_data[i0], lut_data[i1], frac(idx_f));
}

float sampleSizeLut(float t) {
    float idx_f = saturate(t) * 63.0;
    uint i0 = (uint)idx_f;
    uint i1 = min(i0 + 1u, 63u);
    float4 v0 = lut_data[64u + (i0 >> 2u)];
    float4 v1 = lut_data[64u + (i1 >> 2u)];
    uint c0 = i0 & 3u;
    uint c1 = i1 & 3u;
    float s0 = (c0 == 0u) ? v0.x : ((c0 == 1u) ? v0.y : ((c0 == 2u) ? v0.z : v0.w));
    float s1 = (c1 == 0u) ? v1.x : ((c1 == 1u) ? v1.y : ((c1 == 2u) ? v1.z : v1.w));
    return lerp(s0, s1, frac(idx_f));
}

[numthreads(64, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    uint id = dtid.x;
    uint max_particles = sim_counts.x;
    if (id >= max_particles) return;

    GpuParticle p = particles[id];
    float life = p.vel_life.w;
    float age = p.pos_age.w;
    if (life <= 0.0 || age >= life) return;

    float dt = sim_dt_size.x;
    age += dt;
    if (age >= life) {
        p.pos_age.w = age;
        particles[id] = p;
        return;
    }

    float3 pos = p.pos_age.xyz;
    float3 vel = p.vel_life.xyz;

    // Gravity
    vel += gravity_drag.xyz * dt;

    // Curl-noise turbulence
    if (abs(curl_params.x) > 1e-5) {
        float3 np = pos * curl_params.y + float3(0.0, curl_params.w * curl_params.z, 0.0);
        float3 cn = curlNoise(np);
        if (sim_counts.y != 0u) cn.z = 0.0;
        vel += cn * (curl_params.x * dt);
    }

    // Radial attractor / repulsor (guard exact-center zero vector before normalizing)
    if (abs(attractor_pos_str.w) > 1e-5) {
        float3 to_attr = attractor_pos_str.xyz - pos;
        float raw_dist_sq = dot(to_attr, to_attr);
        if (raw_dist_sq > 1e-8) {
            float dist_sq = max(raw_dist_sq, 0.25);
            vel += (to_attr * rsqrt(raw_dist_sq)) * (attractor_pos_str.w / dist_sq) * dt;
        }
    }

    // Vortex swirl
    if (abs(vortex_axis_str.w) > 1e-5) {
        float3 rel = pos - attractor_pos_str.xyz;
        float3 axis = vortex_axis_str.xyz;
        if (dot(axis, axis) > 1e-6) {
            axis = normalize(axis);
            float3 tang = cross(axis, rel);
            if (dot(tang, tang) > 1e-6) {
                vel += normalize(tang) * (vortex_axis_str.w * dt);
            }
        }
    }

    // Exponential linear drag
    float drag = max(gravity_drag.w, 0.0);
    vel *= exp(-drag * dt);

    pos += vel * dt;
    if (sim_counts.y != 0u) {
        pos.z = 0.0;
        vel.z = 0.0;
    }

    float t_norm = saturate(age / life);
    float4 col = sampleColorLut(t_norm);
    float size_mul = sampleSizeLut(t_norm);
    float base_sz = max(p.size_rot_aux.w, 0.001);
    float rot = p.size_rot_aux.y + p.size_rot_aux.z * dt;

    p.pos_age = float4(pos, age);
    p.vel_life = float4(vel, life);
    p.color = col;
    p.size_rot_aux = float4(max(size_mul * base_sz * sim_dt_size.y, 0.001), rot, p.size_rot_aux.z, base_sz);
    particles[id] = p;

    uint out_idx = 0u;
    InterlockedAdd(indirect_cmd[1], 1u, out_idx);
    alive_indices[out_idx] = id;
}
