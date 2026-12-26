//! Milestone 0.5 Live Showcase (`SDL_GPU` + `AudioEngine` + `AssetServer` + `Physics2D` + `Physics3D`).
//!
//! Controls:
//!   WASD / Arrows : Move 3D character controller
//!   Space         : Jump & apply upward impulse to 2D/3D bodies + spatial chime
//!   M             : Mute/unmute SFX bus
//!   Escape        : Quit
//!
//! CLI options:
//!   --frames=N    : Exit cleanly after N frames (for automated smoke testing)
//!   --driver=NAME : Preferred SDL_GPU driver (e.g. vulkan, direct3d12, metal)
//!   --validate    : Enable GPU backend debug validation layers

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
};

fn parseCli(init: std.process.Init) CliOptions {
    var out: CliOptions = .{};
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch return out;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--frames=")) {
            out.max_frames = std.fmt.parseInt(u64, arg["--frames=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, arg, "--driver=")) {
            out.driver = arg["--driver=".len..];
        } else if (std.mem.eql(u8, arg, "--validate")) {
            out.validate = true;
        }
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);
    const max_frames = cli.max_frames;

    var app = try gq.App.init(init.gpa, io, .{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — Assets + Spatial Audio + Box2D + Jolt Showcase",
        .width = 1280,
        .height = 720,
        .present_mode = .vsync,
        .gpu_validation = cli.validate,
        .preferred_driver = cli.driver,
        .fixed_hz = 60,
        .clear_color = gq.Color.rgba(0.05, 0.07, 0.12, 1.0),
        .shaders_2d = shaders.sprite2d_bundle,
        .shaders_msdf = shaders.msdf_text_bundle,
        .shaders_debug = shaders.debug_line_bundle,
        .shaders_3d = shaders.mesh3d_basic_bundle,
        .shaders_postprocess = shaders.postprocess_bundle,
        .postprocess = .{ .tonemap = .agx, .bloom_enabled = true, .aa_mode = .msaa_4x },
    });
    defer app.deinit();

    const gpa = app.allocator();

    var hud_font = try gq.render2d.MsdfFont.initBuiltinAscii(gpa, &app.device);
    defer hud_font.deinit(&app.device);
    app.copy_hook = .{
        .ctx = &hud_font,
        .run = struct {
            fn upload(cp: *gq.rhi.CopyPass, ctx: ?*anyopaque) !void {
                const f: *gq.render2d.MsdfFont = @ptrCast(@alignCast(ctx.?));
                try f.uploadIfDirty(cp);
            }
        }.upload,
    };

    var asset_srv = try gq.assets.AssetServer.init(gpa, io, .{ .worker_count = 2 });
    defer asset_srv.deinit();

    var audio = try gq.audio.AudioEngine.init(gpa, io, .{ .sample_rate = 48_000, .master_gain = 0.65 });
    defer audio.deinit();
    const chime_clip = try gq.audio.clip.generateSine(gpa, 523.25, 0.22, 48_000, 0.35);
    const chime_h = try audio.registerClip(chime_clip);

    var p2d = try gq.physics2d.World.init(gpa, io, .{ .gravity = gq.Vec2.init(0.0, -9.81), .worker_count = 2 });
    defer p2d.deinit();
    const floor2d = try p2d.createBody(.{ .body_type = .static, .position = gq.Vec2.init(0.0, -2.0) });
    _ = try p2d.addShape(floor2d, .{ .geometry = .{ .box = .{ .half_width = 12.0, .half_height = 0.5 } } });
    const ball2d = try p2d.createBody(.{ .body_type = .dynamic, .position = gq.Vec2.init(0.0, 2.5) });
    _ = try p2d.addShape(ball2d, .{ .geometry = .{ .circle = .{ .radius = 0.45 } }, .material = .{ .restitution = 0.75 } });

    var p3d = try gq.physics3d.World.init(gpa, io, .{ .gravity = gq.Vec3.init(0.0, -9.81, 0.0), .worker_count = 2 });
    defer p3d.deinit();
    _ = try p3d.createBody(.{
        .shape = .{ .box = .{ .half_extents = gq.Vec3.init(18.0, 1.0, 18.0) } },
        .motion_type = .static,
        .position = gq.Vec3.init(0.0, -1.0, 0.0),
    });
    const crate3d = try p3d.createBody(.{
        .shape = .{ .box = .{ .half_extents = gq.Vec3.splat(0.55) } },
        .motion_type = .dynamic,
        .position = gq.Vec3.init(-2.5, 4.0, -3.0),
        .restitution = 0.45,
        .mass_override = 1.0,
    });
    const player3d = try p3d.createCharacter(.{ .position = gq.Vec3.init(1.5, 0.5, -2.0) });

    const cube_mesh = try app.r3d.createCubeMesh(&app.device, 1.1);
    const sphere_mesh = try app.r3d.createSphereMesh(&app.device, 0.42, 14, 20);
    const ground_mesh = try app.r3d.createPlaneMesh(&app.device, 20.0, 20.0);

    app.r3d.camera.position = gq.Vec3.init(0.0, 4.5, 9.0);
    app.r3d.camera.target = gq.Vec3.init(0.0, 0.8, -2.0);
    app.r3d.camera.fov_y_degrees = 52.0;

    var sfx_muted = false;
    var vertical_vel: f32 = 0.0;

    while (app.beginFrame()) |frame| {
        defer app.endFrame(frame);

        if (app.input.isKeyJustPressed(.escape)) app.requestQuit();
        if (app.input.isKeyJustPressed(.m)) {
            sfx_muted = !sfx_muted;
            audio.setBusMute(.sfx, sfx_muted);
        }

        var move_x: f32 = 0.0;
        var move_z: f32 = 0.0;
        if (app.input.isKeyDown(.a) or app.input.isKeyDown(.left)) move_x -= 4.5;
        if (app.input.isKeyDown(.d) or app.input.isKeyDown(.right)) move_x += 4.5;
        if (app.input.isKeyDown(.w) or app.input.isKeyDown(.up)) move_z -= 4.5;
        if (app.input.isKeyDown(.s) or app.input.isKeyDown(.down)) move_z += 4.5;

        if (app.input.isKeyJustPressed(.space)) {
            vertical_vel = 5.5;
            p2d.setLinearVelocity(ball2d, gq.Vec2.init(0.0, 5.0));
            p3d.addImpulse(crate3d, gq.Vec3.init(0.0, 4.0, 0.0));
            const cp = p3d.getPosition(crate3d) orelse gq.Vec3.zero;
            _ = try audio.playSfx3D(chime_h, cp, .{ .bus = .sfx });
        }

        var step_frame = frame;
        while (step_frame.consumeFixedStep()) {
            const ch_st = p3d.getCharacterState(player3d).?;
            if (ch_st.ground_state == .on_ground and vertical_vel < 0.0) {
                vertical_vel = -0.5;
            } else {
                vertical_vel -= 9.81 * frame.fixed_dt;
            }
            p3d.setCharacterVelocity(player3d, gq.Vec3.init(move_x, vertical_vel, move_z));
            p3d.updateCharacter(player3d, frame.fixed_dt);
            p3d.step(frame.fixed_dt);
            p2d.step(frame.fixed_dt);
        }

        audio.setListener3D(.{
            .position = app.r3d.camera.position,
            .forward = app.r3d.camera.target.sub(app.r3d.camera.position).normalize(),
            .up = gq.Vec3.up,
        });
        audio.update();
        try asset_srv.update(frame.dt);

        // Submit 3D scene
        app.r3d.drawMesh(ground_mesh, .{
            .transform = gq.Transform3D.identity,
            .color = gq.Color.rgb(0.18, 0.22, 0.28),
        });
        if (p3d.getPosition(crate3d)) |cp| {
            app.r3d.drawMesh(cube_mesh, .{
                .transform = .{
                    .position = cp,
                    .rotation = p3d.getRotation(crate3d) orelse gq.Quat.identity,
                },
                .color = gq.Color.cornflower_blue,
            });
        }
        if (p3d.getCharacterState(player3d)) |pst| {
            app.r3d.drawMesh(sphere_mesh, .{
                .transform = .{
                    .position = pst.position.add(gq.Vec3.init(0.0, 0.85, 0.0)),
                },
                .color = gq.Color.rgba(0.4, 1.7, 0.9, 1.0),
            });
        }

        // Submit 2D Physics2D visualization + MSDF HUD
        if (p2d.getPosition(ball2d)) |bp| {
            const sx = @as(f32, @floatFromInt(frame.viewport_width)) * 0.82 + bp.x * 28.0;
            const sy = 140.0 - bp.y * 28.0;
            app.r2d.drawQuad(.{
                .pos = gq.Vec2.init(sx - 14.0, sy - 14.0),
                .size = gq.Vec2.init(28.0, 28.0),
                .color = gq.Color.amber,
            });
        }

        var hud_buf: [192]u8 = undefined;
        const hud = std.fmt.bufPrint(&hud_buf, "Gamique {s} | Physics2D + Physics3D + Spatial Audio | Space: Impulse | M: Mute", .{
            gq.core.engine_version.string,
        }) catch "Gamique " ++ gq.core.engine_version.string;
        app.text.drawText(&hud_font, hud, gq.Vec2.init(24.0, 24.0), .{
            .font_size = 18.0,
            .color = gq.Color.white,
        });

        if (max_frames) |limit| {
            if (frame.frame_index >= limit) app.requestQuit();
        }
    }

    const final = app.stats();
    try gq.core.compat.printStdout(
        io,
        "Sandbox 0.5 exited cleanly (driver={s}, frames={d}, peak_heap={d} B)\n",
        .{
            app.device.driverName(),
            final.frame_index,
            final.peak_heap_bytes,
        },
    );
}
