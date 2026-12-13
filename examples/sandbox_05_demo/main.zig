//! Milestone 0.5 Headless Showcase (`gamique_assets` + `gamique_audio` + `gamique_physics2d` + `gamique_physics3d`).
//!
//! Runs deterministically with `TrackingAllocator` asserting zero leaked bytes at shutdown.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const assets = @import("gamique_assets");
const audio_mod = @import("gamique_audio");
const physics2d = @import("gamique_physics2d");
const physics3d = @import("gamique_physics3d");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var tracker = core.TrackingAllocator.init(init.gpa);
    const gpa = tracker.allocator();

    {
        // 1. AssetServer: background worker streaming + dependency graph + hot-reload hook
        std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
        const cfg_path = ".zig-cache/demo05_config.txt";
        const mat_path = ".zig-cache/demo05_scene.manifest";
        defer std.Io.Dir.cwd().deleteFile(io, cfg_path) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, mat_path) catch {};

        try core.compat.writeFileAll(io, cfg_path, "gravity=9.81\nbounce=0.55\n");
        try core.compat.writeFileAll(io, mat_path, "scene=05_demo\ndep=.zig-cache/demo05_config.txt\n");

        var asset_srv = try assets.AssetServer.init(gpa, io, .{
            .worker_count = 2,
            .enable_hot_reload = true,
            .hot_reload_poll_interval_s = 0.05,
        });
        defer asset_srv.deinit();

        const cfg_h = try asset_srv.load(assets.TextAsset, cfg_path);
        const man_h = try asset_srv.load(assets.ManifestAsset, mat_path);
        try asset_srv.addDependency(man_h.raw(), cfg_h.raw());
        try asset_srv.waitAll(2_000_000_000);

        // 2. AudioEngine: spatial 2D/3D SFX + streaming music + bus DSP
        var audio = try audio_mod.AudioEngine.init(gpa, io, .{ .sample_rate = 48_000 });
        defer audio.deinit();
        audio.setBusFilter(.sfx, .lowpass, 3200.0, 0.707);

        const sfx_clip = try audio_mod.clip.generateSine(gpa, 440.0, 0.3, 48_000, 0.45);
        const sfx_h = try audio.registerClip(sfx_clip);
        _ = try audio.playSfx3D(sfx_h, math.Vec3.init(3.0, 1.0, -2.0), .{
            .bus = .sfx,
            .doppler_factor = 1.0,
            .velocity = math.Vec3.init(-8.0, 0.0, 0.0),
        });

        var mix_buf: [512 * 2]f32 = undefined;
        var max_peak_r: f32 = 0.0;
        audio.renderFrames(&mix_buf);
        max_peak_r = @max(max_peak_r, audio.stats().master_peak_r);

        // 3. Physics2D (Box2D v3.2.0 or Builtin): falling ball + revolute pendulum + raycast
        var p2d = try physics2d.World.init(gpa, io, .{
            .gravity = math.Vec2.init(0.0, -9.81),
            .worker_count = 2,
        });
        defer p2d.deinit();

        const ground2d = try p2d.createBody(.{ .body_type = .static, .position = math.Vec2.init(0.0, -1.0) });
        _ = try p2d.addShape(ground2d, .{ .geometry = .{ .box = .{ .half_width = 15.0, .half_height = 1.0 } } });

        const ball2d = try p2d.createBody(.{ .body_type = .dynamic, .position = math.Vec2.init(0.0, 4.0) });
        _ = try p2d.addShape(ball2d, .{
            .geometry = .{ .circle = .{ .radius = 0.5 } },
            .material = .{ .restitution = 0.5, .friction = 0.4, .density = 1.0 },
        });

        // 4. Physics3D (Jolt Physics v5.7.0 or Builtin): falling box + CharacterVirtual climbing step
        var p3d = try physics3d.World.init(gpa, io, .{
            .gravity = math.Vec3.init(0.0, -9.81, 0.0),
            .worker_count = 2,
        });
        defer p3d.deinit();

        _ = try p3d.createBody(.{
            .shape = .{ .box = .{ .half_extents = math.Vec3.init(20.0, 1.0, 20.0) } },
            .motion_type = .static,
            .position = math.Vec3.init(0.0, -1.0, 0.0),
        });
        _ = try p3d.createBody(.{
            .shape = .{ .box = .{ .half_extents = math.Vec3.init(2.0, 0.15, 2.0) } },
            .motion_type = .static,
            .position = math.Vec3.init(4.0, 0.15, 0.0),
        });
        const crate3d = try p3d.createBody(.{
            .shape = .{ .box = .{ .half_extents = math.Vec3.splat(0.5) } },
            .motion_type = .dynamic,
            .position = math.Vec3.init(-2.0, 5.0, 0.0),
        });
        const player3d = try p3d.createCharacter(.{
            .position = math.Vec3.init(0.0, 0.2, 0.0),
            .step_up_height = 0.45,
        });

        for (0..60) |_| {
            p2d.step(1.0 / 60.0);
            p3d.step(1.0 / 60.0);
            p3d.setCharacterVelocity(player3d, math.Vec3.init(4.0, -1.5, 0.0));
            p3d.updateCharacter(player3d, 1.0 / 60.0);
            audio.renderFrames(&mix_buf);
            max_peak_r = @max(max_peak_r, audio.stats().master_peak_r);
            try asset_srv.update(1.0 / 60.0);
        }

        const p2_pos = p2d.getPosition(ball2d).?;
        const p3_pos = p3d.getPosition(crate3d).?;
        const ch_st = p3d.getCharacterState(player3d).?;
        const a_stats = audio.stats();

        try core.compat.printStdout(
            io,
            "Gamique {s} Milestone 0.5 Demo\n" ++
                "  Assets: {s} (ready={d})\n" ++
                "  Audio:  frames_mixed={d}, peak_r={d:.3}, drops={d}\n" ++
                "  Phys2D: ball_y={d:.3}\n" ++
                "  Phys3D: crate_y={d:.3}, character=({d:.2}, {d:.2}, {d:.2}) ground={t}\n",
            .{
                core.engine_version.string,
                asset_srv.get(assets.ManifestAsset, man_h).?.get("scene").?,
                asset_srv.stats().ready_count,
                a_stats.frames_mixed,
                max_peak_r,
                a_stats.command_drops,
                p2_pos.y,
                p3_pos.y,
                ch_st.position.x,
                ch_st.position.y,
                ch_st.position.z,
                ch_st.ground_state,
            },
        );
    }

    const mem = tracker.snapshot();
    try core.compat.printStdout(io, "  Memory: live_bytes={d}, peak_bytes={d}\n", .{
        mem.live_bytes,
        mem.peak_bytes,
    });
    if (mem.live_bytes != 0) return error.MemoryLeakDetected;
}
