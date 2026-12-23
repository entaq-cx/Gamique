// GPU particle instanced billboard / stretched / 2D quad vertex shader (Milestone 0.9).

struct GpuParticle {
    float4 pos_age;
    float4 vel_life;
    float4 color;
    float4 size_rot_aux; // x = size, y = rotation, z = angular_vel, w = initial_size_scale
};

StructuredBuffer<GpuParticle> particles : register(t0, space0);
StructuredBuffer<uint> alive_indices    : register(t1, space0);

cbuffer ParticleRenderVertUniform : register(b0, space1) {
    column_major float4x4 view_proj;
    column_major float4x4 view_mat;
    float4 cam_right_mode; // xyz = camera right, w = asfloat(render_mode: 0=billboard3d, 1=stretched3d, 2=quad2d)
    float4 cam_up_stretch; // xyz = camera up, w = stretch_factor
    uint4  flipbook_dims;  // x = cols, y = rows, z = total_frames, w = asuint(flipbook_speed)
};

struct VSOutput {
    float4 clip_pos   : SV_Position;
    float2 uv         : TEXCOORD0;
    float2 local_uv   : TEXCOORD1;
    float4 color      : TEXCOORD2;
    float  view_depth : TEXCOORD3;
};

VSOutput main(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
    static const float2 corners[6] = {
        float2(-0.5, -0.5),
        float2( 0.5, -0.5),
        float2( 0.5,  0.5),
        float2(-0.5, -0.5),
        float2( 0.5,  0.5),
        float2(-0.5,  0.5),
    };
    static const float2 uvs[6] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(0.0, 0.0),
    };

    uint p_idx = alive_indices[instance_id];
    GpuParticle p = particles[p_idx];

    uint corner_idx = vertex_id % 6u;
    float2 corner = corners[corner_idx];
    float2 base_uv = uvs[corner_idx];

    float size = max(p.size_rot_aux.x, 0.001);
    float rot = p.size_rot_aux.y;
    float c = cos(rot);
    float s = sin(rot);
    float2 r_corner = float2(corner.x * c - corner.y * s, corner.x * s + corner.y * c);

    uint mode = asuint(cam_right_mode.w);
    float3 world_pos = p.pos_age.xyz;

    if (mode == 2u) {
        // 2D XY quad
        world_pos += float3(r_corner.x * size, r_corner.y * size, 0.0);
    } else if (mode == 1u) {
        // Velocity-stretched 3D billboard
        float3 vel = p.vel_life.xyz;
        float speed = length(vel);
        float3 v_dir = (speed > 1e-4) ? (vel / speed) : cam_up_stretch.xyz;
        float3 cam_fwd = normalize(cross(cam_up_stretch.xyz, cam_right_mode.xyz));
        float3 side = cross(v_dir, cam_fwd);
        if (dot(side, side) < 1e-5) side = cam_right_mode.xyz;
        side = normalize(side);
        float stretch_len = size + speed * max(cam_up_stretch.w, 0.0);
        world_pos += side * (corner.x * size) + v_dir * (corner.y * stretch_len);
    } else {
        // Camera-facing 3D billboard
        world_pos += cam_right_mode.xyz * (r_corner.x * size) + cam_up_stretch.xyz * (r_corner.y * size);
    }

    // Flipbook UV sub-rect computed from normalized age and flipbook speed
    uint cols = max(flipbook_dims.x, 1u);
    uint rows = max(flipbook_dims.y, 1u);
    uint total = max(flipbook_dims.z, 1u);
    float flip_speed = asfloat(flipbook_dims.w);
    float t_norm = saturate(p.pos_age.w / max(p.vel_life.w, 1e-6));
    uint frame = (total > 1u) ? min((uint)floor(saturate(t_norm * flip_speed) * float(total)), total - 1u) : 0u;
    uint fx = frame % cols;
    uint fy = frame / cols;
    float2 cell = float2(1.0 / float(cols), 1.0 / float(rows));
    float2 uv = (float2(float(fx), float(fy)) + base_uv) * cell;

    float4 view_pos = mul(view_mat, float4(world_pos, 1.0));
    VSOutput output;
    output.clip_pos = mul(view_proj, float4(world_pos, 1.0));
    output.uv = uv;
    output.local_uv = base_uv;
    output.color = p.color;
    output.view_depth = -view_pos.z;
    return output;
}
