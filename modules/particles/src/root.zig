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

        try trail.buildMesh(math.Vec3.init(1, 0, 5), &verts, &indices);
        try std.testing.expectEqual(@as(usize, 6), verts.items.len);
        try std.testing.expectEqual(@as(usize, 12), indices.items.len);

        trail.update(0.6);
        try trail.buildMesh(math.Vec3.init(1, 0, 5), &verts, &indices);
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
