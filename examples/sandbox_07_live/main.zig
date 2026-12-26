//! Milestone 0.7 Live Showcase:
//!   Demonstrates `InputSystem` action mapping, `TransformPropagator` scene sync,
//!   async GPU texture readback (`r32_uint` with `rgba8_unorm` fallback), and
//!   optional secondary OS window swapchain claiming (`--multi-window`).
//!
//! CLI options:
//!   --frames=N       : Exit cleanly after N frames
//!   --driver=NAME    : Preferred SDL_GPU driver (vulkan, direct3d12, metal)
//!   --validate       : Enable GPU debug validation layers
//!   --multi-window   : Open and render to a second OS window on the same RHI Device

const std = @import("std");
const gq = @import("gamique");
const shaders = @import("gamique_shaders");

const CliOptions = struct {
    max_frames: ?u64 = null,
    driver: ?[:0]const u8 = null,
    validate: bool = false,
    multi_window: bool = false,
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
        } else if (std.mem.eql(u8, arg, "--multi-window")) {
            out.multi_window = true;
        }
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);

    var app = try gq.App.init(init.gpa, io, .{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — M0.7 Scene, Input & Multi-Window",
        .width = 1024,
        .height = 640,
        .present_mode = .vsync,
        .gpu_validation = cli.validate,
        .preferred_driver = cli.driver,
        .shaders_2d = shaders.sprite2d_bundle,
        .shaders_msdf = shaders.msdf_text_bundle,
        .shaders_debug = shaders.debug_line_bundle,
        .shaders_3d = shaders.mesh3d_basic_bundle,
        .shaders_postprocess = shaders.postprocess_bundle,
    });
    defer app.deinit();

    var input_sys = gq.input.InputSystem.init(init.gpa);
    defer input_sys.deinit();
    _ = try input_sys.registerAction(.{ .name = "move", .value_type = .axis2d });
    _ = try input_sys.registerAction(.{ .name = "quit", .value_type = .digital, .trigger = .pressed });
    var ctx = gq.input.InputMappingContext.init("main", 0);
    try ctx.bindKey2D(init.gpa, "move", .w, .s, .a, .d);
    try ctx.bindKey(init.gpa, "quit", .escape);
    _ = try input_sys.addContext(ctx);

    var propagator = gq.scene.TransformPropagator.init(init.gpa);
    defer propagator.deinit();

    const root = try app.world.spawn();
    try app.world.set(root, gq.Transform3D{ .position = gq.Vec3.init(0, 0, 0) });
    const child = try app.world.spawn();
    try app.world.set(child, gq.Transform3D{ .position = gq.Vec3.init(2, 0, 0) });
    try gq.scene.setParent(&app.world, child, root);

    // Optional readback probe texture (query driver support for R32_UINT color target)
    const pick_usage: gq.rhi.TextureUsage = .{ .color_target = true };
    const pick_fmt: gq.rhi.TextureFormat = if (app.device.supportsTextureFormat(.r32_uint, pick_usage))
        .r32_uint
    else
        .rgba8_unorm;
    const pick_tex = try app.device.createTexture(.{
        .width = 2,
        .height = 2,
        .format = pick_fmt,
        .usage = pick_usage,
    });
    defer app.device.destroyTexture(pick_tex);
    {
        const seed = [_]u32{ 10, 20, 30, 40 };
        var cmd = try app.device.beginCommandBuffer();
        var cp = try app.device.beginCopyPass(&cmd);
        try cp.uploadTexture(pick_tex, .{ .width = 2, .height = 2 }, std.mem.sliceAsBytes(&seed));
        const rb = try cp.downloadTexture(pick_tex, .{ .x = 1, .y = 0, .width = 1, .height = 1 });
        cp.end();
        try app.device.submit(&cmd);
        try app.device.waitReadback(rb);
        var px: [4]u8 = undefined;
        _ = try app.device.readbackData(rb, &px);
        const val = std.mem.readInt(u32, &px, .little);
        app.device.destroyReadback(rb);
        gq.core.log.app.info("M0.7 GPU readback ({t}) verified pixel(1,0) = {d}", .{ pick_fmt, val });
    }

    var secondary_win: ?gq.platform.Window = null;
    var secondary_input: gq.platform.InputState = .{};
    defer if (secondary_win) |*sw| {
        app.device.releaseWindow(sw);
        sw.deinit();
    };
    if (cli.multi_window) {
        secondary_win = try gq.platform.Window.init(.{
            .title = "Gamique M0.7 — Secondary Viewport",
            .width = 480,
            .height = 320,
        });
        errdefer if (secondary_win) |*sw| {
            sw.deinit();
            secondary_win = null;
        };
        try app.device.claimWindow(&secondary_win.?);
    }

    var frame_count: u64 = 0;
    while (true) {
        var sec_poll = [_]gq.platform.PollResult{.{}};
        const frame_opt = if (secondary_win) |*sw| blk: {
            var extra_wins = [_]*gq.platform.Window{sw};
            var extra_inps = [_]*gq.platform.InputState{&secondary_input};
            break :blk app.beginFrameMulti(&extra_wins, &extra_inps, &sec_poll);
        } else app.beginFrame();
        const frame = frame_opt orelse break;

        if (secondary_win != null and sec_poll[0].quit_requested) {
            if (secondary_win) |*sw| {
                app.device.releaseWindow(sw);
                sw.deinit();
            }
            secondary_win = null;
        }

        input_sys.update(&app.input, frame.dt);
        if (input_sys.isTriggered("quit")) {
            app.endFrame(frame);
            break;
        }
        const move = input_sys.value2D("move");
        if (app.world.get(gq.Transform3D, root)) |tx| {
            tx.position.x += move.x * frame.dt * 4.0;
            tx.position.y += move.y * frame.dt * 4.0;
        }
        try propagator.propagate(&app.world, &app.jobs);

        app.endFrame(frame);

        if (secondary_win) |*sw| {
            if (!sec_poll[0].minimized) {
                var cmd2 = try app.device.beginCommandBuffer();
                var cmd2_done = false;
                errdefer if (!cmd2_done) app.device.cancel(&cmd2);
                if (try app.device.acquireSwapchainFor(&cmd2, sw)) |_| {
                    var rp2 = try app.device.beginRenderPass(&cmd2, .{
                        .color_attachments = &.{.{
                            .target = .swapchain,
                            .load_op = .clear,
                            .store_op = .store,
                            .clear_color = gq.Color.rgba(0.10, 0.14, 0.22, 1.0),
                        }},
                    });
                    rp2.end();
                    cmd2_done = true;
                    try app.device.submit(&cmd2);
                } else {
                    cmd2_done = true;
                    app.device.cancel(&cmd2);
                }
            }
        }

        frame_count += 1;
        if (cli.max_frames) |limit| {
            if (frame_count >= limit) break;
        }
    }
}
