// GPU particle emitter compute shader (Milestone 0.9).
// Spawns particles using PCG32 RNG into a ring-buffered GpuParticle storage buffer.

struct GpuParticle {
    float4 pos_age;      // xyz = position, w = age (seconds)
    float4 vel_life;     // xyz = velocity, w = max_life (seconds)
    float4 color;        // linear RGBA
    float4 size_rot_aux; // x = size, y = rotation (rad), z = angular_vel, w = initial_size_scale
};

RWStructuredBuffer<GpuParticle> particles : register(u0, space1);
RWStructuredBuffer<uint> emit_cursor      : register(u1, space1);

cbuffer EmitUniform : register(b0, space2) {
    float4 emitter_pos_shape;   // xyz = origin, w = asfloat(shape_id)
    float4 shape_extents_angle; // xyz = extents/radii, w = cone_angle_rad
    float4 base_vel_speed;      // xyz = direction/base_vel, w = speed_min
    float4 life_size_range;     // x = life_min, y = life_max, z = size_min, w = size_max
    float4 rot_speed_extra;     // x = rot_min, y = rot_max, z = ang_vel_max, w = speed_max
    float4 spawn_color;         // initial linear RGBA
    uint4  counts_seed;         // x = emit_count, y = max_particles, z = rng_seed, w = is_2d
};

uint pcg32(inout uint state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float rand01(inout uint state) {
    return float(pcg32(state) & 0x00FFFFFFu) / float(0x01000000u);
}

float randRange(inout uint state, float lo, float hi) {
    return lerp(lo, hi, rand01(state));
}

float3 randUnitSphere(inout uint state) {
    float z = randRange(state, -1.0, 1.0);
    float a = randRange(state, 0.0, 6.2831853);
    float r = sqrt(max(0.0, 1.0 - z * z));
    return float3(r * cos(a), r * sin(a), z);
}

[numthreads(64, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    uint local_id = dtid.x;
    uint emit_count = counts_seed.x;
    uint max_particles = counts_seed.y;
    if (local_id >= emit_count || max_particles == 0u) return;

    uint slot = 0u;
    InterlockedAdd(emit_cursor[0], 1u, slot);
    slot = slot % max_particles;

    uint rng = counts_seed.z ^ (local_id * 9781u + slot * 6271u + 1u);
    uint shape = asuint(emitter_pos_shape.w);
    float3 ext = shape_extents_angle.xyz;
    float3 offset = float3(0.0, 0.0, 0.0);
    float3 dir = base_vel_speed.xyz;
    if (dot(dir, dir) < 1e-6) {
        dir = float3(0.0, 1.0, 0.0);
    } else {
        dir = normalize(dir);
    }

    if (shape == 1u) {
        // Sphere
        float3 d = randUnitSphere(rng);
        float r = pow(rand01(rng), 0.3333333) * ext.x;
        offset = d * r;
        dir = d;
    } else if (shape == 2u) {
        // Hemisphere (+Y)
        float3 d = randUnitSphere(rng);
        d.y = abs(d.y);
        float r = pow(rand01(rng), 0.3333333) * ext.x;
        offset = d * r;
        dir = d;
    } else if (shape == 3u) {
        // Box
        offset = float3(
            randRange(rng, -ext.x, ext.x),
            randRange(rng, -ext.y, ext.y),
            counts_seed.w != 0u ? 0.0 : randRange(rng, -ext.z, ext.z)
        );
    } else if (shape == 4u) {
        // Cone oriented along normalized base_direction
        float cone_a = max(shape_extents_angle.w, 0.001);
        float cos_max = cos(cone_a);
        float cos_t = lerp(cos_max, 1.0, rand01(rng));
        float sin_t = sqrt(max(0.0, 1.0 - cos_t * cos_t));
        float phi = randRange(rng, 0.0, 6.2831853);
        float3 axis = dir;
        float3 up_ref = (abs(axis.y) < 0.99) ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
        float3 right = normalize(cross(up_ref, axis));
        float3 fwd = cross(axis, right);
        float3 radial = right * cos(phi) + fwd * sin(phi);
        dir = normalize(axis * cos_t + radial * sin_t);
        offset = radial * (sin_t * ext.x);
    } else if (shape == 5u) {
        // Circle 2D
        float a = randRange(rng, 0.0, 6.2831853);
        float r = sqrt(rand01(rng)) * ext.x;
        offset = float3(cos(a) * r, sin(a) * r, 0.0);
        dir = float3(cos(a), sin(a), 0.0);
    } else if (shape == 6u) {
        // Ring 2D
        float a = randRange(rng, 0.0, 6.2831853);
        offset = float3(cos(a) * ext.x, sin(a) * ext.x, 0.0);
        dir = float3(cos(a), sin(a), 0.0);
    } else if (shape == 7u) {
        // Edge
        float t = randRange(rng, -1.0, 1.0);
        offset = ext * t;
    }

    float speed = randRange(rng, base_vel_speed.w, max(rot_speed_extra.w, base_vel_speed.w));
    float life = max(randRange(rng, life_size_range.x, max(life_size_range.y, life_size_range.x)), 0.001);
    float size = max(randRange(rng, life_size_range.z, max(life_size_range.w, life_size_range.z)), 0.001);
    float rot = randRange(rng, rot_speed_extra.x, max(rot_speed_extra.y, rot_speed_extra.x));
    float ang_vel = randRange(rng, -abs(rot_speed_extra.z), abs(rot_speed_extra.z));

    float3 spawn_pos = emitter_pos_shape.xyz + offset;
    float3 spawn_vel = dir * speed;
    if (counts_seed.w != 0u) {
        spawn_pos.z = 0.0;
        spawn_vel.z = 0.0;
    }

    GpuParticle p;
    p.pos_age = float4(spawn_pos, 0.0);
    p.vel_life = float4(spawn_vel, life);
    p.color = spawn_color;
    // size_rot_aux.w stores per-particle initial size scale so sim preserves size_min..size_max variance
    p.size_rot_aux = float4(size, rot, ang_vel, size);
    particles[slot] = p;
}
