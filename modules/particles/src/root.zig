//! `gamique_particles` — Unified 2D & 3D CPU/JobSystem + GPU Compute Particle / VFX System
//! with emitter shapes, curl-noise fields, color/size LUTs, flipbooks, soft depth-fade, and ribbons.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const graph = @import("gamique_graph");

pub const types = @import("types.zig");
pub const cpu_sim = @import("cpu_sim.zig");
pub const gpu_sim = @import("gpu_sim.zig");
pub const ribbon = @import("ribbon.zig");

pub const EmitterShape = types.EmitterShape;
pub const RenderMode = types.RenderMode;
pub const BlendMode = types.BlendMode;
pub const ColorStop = types.ColorStop;
pub const ColorGradient = types.ColorGradient;
pub const SizeStop = types.SizeStop;
pub const SizeCurve = types.SizeCurve;
pub const FlipbookConfig = types.FlipbookConfig;
pub const ForceFieldConfig = types.ForceFieldConfig;
pub const EmitterConfig = types.EmitterConfig;
pub const GpuParticle = types.GpuParticle;
pub const ParticleShaderBundle = types.ParticleShaderBundle;
pub const CpuParticleEmitter = cpu_sim.CpuParticleEmitter;
pub const curlNoise3D = cpu_sim.curlNoise3D;
pub const GpuParticleEmitter = gpu_sim.GpuParticleEmitter;
pub const RibbonVertex = ribbon.RibbonVertex;
pub const RibbonPoint = ribbon.RibbonPoint;
pub const RibbonConfig = ribbon.RibbonConfig;
pub const RibbonTrail = ribbon.RibbonTrail;

test {
    _ = types;
    _ = cpu_sim;
    _ = gpu_sim;
    _ = ribbon;
}

test "CpuParticleEmitter supports shapes, curl noise, LUTs, flipbook UVs, and JobSystem stepping" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var js = try core.JobSystem.init(gpa, std.testing.io, .{ .worker_count = 2 });
        defer js.deinit();

        var emitter = try CpuParticleEmitter.init(gpa, .{
            .shape = .cone,
            .max_particles = 1024,
            .emit_rate = 0.0,
            .life_min = 1.0,
            .life_max = 1.0,
            .forces = .{
                .gravity = math.Vec3.init(0, -4.0, 0),
                .curl_strength = 2.0,
                .vortex_strength = 1.5,
            },
            .flipbook = .{ .cols = 4, .rows = 2, .total_frames = 8, .speed = 1.0 },
        }, 42);
        defer emitter.deinit();

        emitter.emitBurst(600);
        const alive_1 = try emitter.update(0.25, &js);
        try std.testing.expectEqual(@as(usize, 600), alive_1);

        // Verify flipbook sub-rect math
        const uv0 = emitter.config.flipbook.uvRect(0);
        const uv5 = emitter.config.flipbook.uvRect(5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), uv0[2], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), uv5[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), uv5[1], 1e-5);

        // Advance past lifetime -> all particles expire
        const alive_2 = try emitter.update(1.0, &js);
        try std.testing.expectEqual(@as(usize, 0), alive_2);

        // Verify curl noise is finite
        const cn = curlNoise3D(math.Vec3.init(1.2, 3.4, 5.6));
        try std.testing.expect(std.math.isFinite(cn.x) and std.math.isFinite(cn.y) and std.math.isFinite(cn.z));
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "RibbonTrail emits points, decays old segments, and builds valid camera-facing mesh" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var trail = RibbonTrail.init(gpa, .{
            .max_points = 16,
            .point_lifetime_s = 0.5,
            .min_vertex_distance = 0.2,
            .base_width = 0.4,
        });
        defer trail.deinit();

        try trail.emit(math.Vec3.init(0, 0, 0), 1.0);
        try trail.emit(math.Vec3.init(1, 0, 0), 1.0);
        try trail.emit(math.Vec3.init(2, 0.5, 0), 1.0);

        var verts: std.ArrayList(RibbonVertex) = .empty;
        defer verts.deinit(gpa);
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(gpa);

        try trail.buildMesh(gpa, math.Vec3.init(1, 0, 5), &verts, &indices);
        try std.testing.expectEqual(@as(usize, 6), verts.items.len);
        try std.testing.expectEqual(@as(usize, 12), indices.items.len);

        trail.update(0.6);
        try trail.buildMesh(gpa, math.Vec3.init(1, 0, 5), &verts, &indices);
        try std.testing.expectEqual(@as(usize, 0), verts.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "GpuParticleEmitter compiles and executes emit, sim, and indirect draw in RenderGraph on NullDevice" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var win = try @import("gamique_platform").MockWindow.init(.{ .width = 64, .height = 64 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        const dummy_bundle: ParticleShaderBundle = .{
            .emit_comp = .{ .spirv = &.{0} },
            .sim_comp = .{ .spirv = &.{0} },
            .render_vert = .{ .stage = .vertex, .spirv = &.{0} },
            .render_frag = .{ .stage = .fragment, .spirv = &.{0} },
        };

        var emitter = try GpuParticleEmitter.init(&dev, dummy_bundle, .{
            .max_particles = 512,
            .emit_rate = 120.0,
        }, .rgba16_float, .d32_float);
        defer emitter.deinit(&dev);

        var arena = core.FrameArena.init(gpa);
        defer arena.deinit();
        var rg = graph.RenderGraph.init(arena.allocator());

        const color_tex = try dev.createTexture(.{
            .width = 64,
            .height = 64,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        defer dev.destroyTexture(color_tex);
        const depth_tex = try dev.createTexture(.{
            .width = 64,
            .height = 64,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true, .sampler = true },
        });
        defer dev.destroyTexture(depth_tex);

        try emitter.recordPasses(&rg, .{ .external = color_tex }, .{ .target = .{ .external = depth_tex } }, .{
            .dt_s = 1.0 / 60.0,
            .view_proj = math.Mat4.identity,
            .view_mat = math.Mat4.identity,
            .cam_right = math.Vec3.unit_x,
            .cam_up = math.Vec3.unit_y,
            .burst_count = 32,
            .screen_w = 64,
            .screen_h = 64,
        });

        try rg.compile();
        var cmd = try dev.beginCommandBuffer();
        try rg.execute(&dev, &cmd, null, std.testing.io);
        try dev.submit(&cmd);
        try std.testing.expect(dev.counters.compute_dispatches >= 2);
        try std.testing.expect(dev.counters.indirect_draw_calls >= 1);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "GpuParticleEmitter zero-initializes particles_buf once on frame 1 before simulation" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var win = try @import("gamique_platform").MockWindow.init(.{ .width = 64, .height = 64 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        const dummy_bundle: ParticleShaderBundle = .{
            .emit_comp = .{ .spirv = &.{0} },
            .sim_comp = .{ .spirv = &.{0} },
            .render_vert = .{ .stage = .vertex, .spirv = &.{0} },
            .render_frag = .{ .stage = .fragment, .spirv = &.{0} },
        };

        var emitter = try GpuParticleEmitter.init(&dev, dummy_bundle, .{
            .max_particles = 128,
            .emit_rate = 0.0,
        }, .rgba16_float, .d32_float);
        defer emitter.deinit(&dev);

        const buf_bytes = emitter.max_particles * @sizeOf(GpuParticle);
        // Simulate dirty VRAM contents with non-zero bytes
        const dirty = try gpa.alloc(u8, buf_bytes);
        defer gpa.free(dirty);
        @memset(dirty, 0xCD);
        {
            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            try cp.uploadBuffer(emitter.particles_buf, 0, dirty);
            cp.end();
            try dev.submit(&cmd);
        }

        const color_tex = try dev.createTexture(.{
            .width = 64,
            .height = 64,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        defer dev.destroyTexture(color_tex);

        var arena = core.FrameArena.init(gpa);
        defer arena.deinit();

        // Frame 1: must clear particles_buf to zero during upload before sim dispatch
        {
            var rg = graph.RenderGraph.init(arena.allocator());
            try emitter.recordPasses(&rg, .{ .external = color_tex }, null, .{
                .dt_s = 1.0 / 60.0,
                .view_proj = math.Mat4.identity,
                .view_mat = math.Mat4.identity,
                .cam_right = math.Vec3.unit_x,
                .cam_up = math.Vec3.unit_y,
                .burst_count = 0,
                .screen_w = 64,
                .screen_h = 64,
            });
            try rg.compile();
            var cmd = try dev.beginCommandBuffer();
            try rg.execute(&dev, &cmd, null, std.testing.io);
            try dev.submit(&cmd);
        }

        // Verify every byte in particles_buf is now 0x00
        {
            var cmd = try dev.beginCommandBuffer();
            var cp = try dev.beginCopyPass(&cmd);
            const rh = try cp.downloadBuffer(emitter.particles_buf, .{ .offset = 0, .size = buf_bytes });
            cp.end();
            try dev.submit(&cmd);
            try dev.waitReadback(rh);
            defer dev.destroyReadback(rh);

            const read_buf = try gpa.alloc(u8, buf_bytes);
            defer gpa.free(read_buf);
            const got = try dev.readbackData(rh, read_buf);
            for (got) |b| {
                try std.testing.expectEqual(@as(u8, 0), b);
            }
        }

        // Frame 2: must NOT re-upload particles_buf zeroes
        const upload_before = dev.counters.upload_bytes;
        arena.reset();
        {
            var rg = graph.RenderGraph.init(arena.allocator());
            try emitter.recordPasses(&rg, .{ .external = color_tex }, null, .{
                .dt_s = 1.0 / 60.0,
                .view_proj = math.Mat4.identity,
                .view_mat = math.Mat4.identity,
                .cam_right = math.Vec3.unit_x,
                .cam_up = math.Vec3.unit_y,
                .burst_count = 0,
                .screen_w = 64,
                .screen_h = 64,
            });
            try rg.compile();
            var cmd = try dev.beginCommandBuffer();
            try rg.execute(&dev, &cmd, null, std.testing.io);
            try dev.submit(&cmd);
        }
        const upload_delta = dev.counters.upload_bytes - upload_before;
        try std.testing.expect(upload_delta < buf_bytes);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "CpuParticleEmitter preserves size variance, orients cone along base_direction, and RibbonTrail handles slow motion & separate allocator" {
    const gpa = std.testing.allocator;

    // 1. Per-particle size_min..size_max preserved after update
    {
        var emitter = try CpuParticleEmitter.init(gpa, .{
            .max_particles = 64,
            .emit_rate = 0.0,
            .size_min = 0.5,
            .size_max = 2.0,
            .base_size_scale = 1.0,
            .size_over_life = types.SizeCurve.constant(1.0),
            .life_min = 2.0,
            .life_max = 2.0,
            .forces = .{ .gravity = math.Vec3.zero },
        }, 123);
        defer emitter.deinit();
        emitter.emitBurst(32);
        _ = try emitter.update(0.1, null);
        var min_sz: f32 = std.math.inf(f32);
        var max_sz: f32 = 0.0;
        for (emitter.particles[0..32]) |p| {
            min_sz = @min(min_sz, p.size_rot_aux[0]);
            max_sz = @max(max_sz, p.size_rot_aux[0]);
        }
        try std.testing.expect(max_sz - min_sz > 0.3);
    }

    // 2. Cone oriented along +X emits along +X (not +Y)
    {
        var emitter = try CpuParticleEmitter.init(gpa, .{
            .shape = .cone,
            .base_direction = math.Vec3.unit_x,
            .cone_angle_rad = 0.2,
            .speed_min = 5.0,
            .speed_max = 5.0,
            .max_particles = 64,
            .emit_rate = 0.0,
            .forces = .{ .gravity = math.Vec3.zero, .drag = 0.0 },
        }, 456);
        defer emitter.deinit();
        emitter.emitBurst(32);
        for (emitter.particles[0..32]) |p| {
            try std.testing.expect(p.vel_life[0] > 4.0);
            try std.testing.expect(@abs(p.vel_life[1]) < 2.0);
        }
    }

    // 3. Attractor directly on particle stays finite (no NaN)
    {
        var emitter = try CpuParticleEmitter.init(gpa, .{
            .shape = .point,
            .position = math.Vec3.zero,
            .speed_min = 0.0,
            .speed_max = 0.0,
            .max_particles = 4,
            .emit_rate = 0.0,
            .forces = .{ .gravity = math.Vec3.zero, .attractor_pos = math.Vec3.zero, .attractor_strength = 10.0 },
        }, 789);
        defer emitter.deinit();
        emitter.emitBurst(1);
        _ = try emitter.update(0.05, null);
        const p = emitter.particles[0];
        try std.testing.expect(std.math.isFinite(p.vel_life[0]) and std.math.isFinite(p.vel_life[1]) and std.math.isFinite(p.vel_life[2]));
    }

    // 4. Slow movement emits > 2 trail points and buildMesh uses caller allocator (FrameArena)
    {
        var trail = RibbonTrail.init(gpa, .{
            .max_points = 32,
            .point_lifetime_s = 10.0,
            .min_vertex_distance = 0.2,
        });
        defer trail.deinit();

        var x: f32 = 0.0;
        for (0..20) |_| {
            try trail.emit(math.Vec3.init(x, 0.0, 0.0), 1.0);
            x += 0.05;
        }
        try std.testing.expect(trail.points.items.len >= 5);

        var arena = core.FrameArena.init(gpa);
        defer arena.deinit();
        var verts: std.ArrayList(RibbonVertex) = .empty;
        var indices: std.ArrayList(u32) = .empty;
        try trail.buildMesh(arena.allocator(), math.Vec3.init(0, 0, 5), &verts, &indices);
        try std.testing.expectEqual(trail.points.items.len * 2, verts.items.len);
    }
}
