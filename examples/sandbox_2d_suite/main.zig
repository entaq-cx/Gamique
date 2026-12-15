//! Gamique Milestone 0.3 — Modern 2D Rendering Suite Live GPU Showcase.
//!
//! Demonstrates:
//! - Procedural TextureAtlas + paired tangent-space Normal-Map Atlas
//! - Chunked 64x64 Tilemap with O(1) viewport chunk culling & shadow occluders
//! - 2D Normal-Mapped Dynamic Point & Spot Lights with real-time 2D ray shadows
//! - Camera2D modes: world_ortho -> pixel_perfect -> hd2d (with upright sprites)
//! - Crisp scalable MSDF Text (HUD + world-space labels)
//! - Immediate-mode 2D Debug Draw (visibility polygon, chunk bounds, light cones)
//! - Optional 100,000-sprite mega-batch stress test layer (`T`)
//!
//! Controls:
//!   WASD / Arrows : Pan camera
//!   Q / E         : Zoom out / in
//!   C             : Cycle camera mode (world_ortho -> pixel_perfect -> hd2d)
//!   G             : Toggle 2D Debug Draw overlay (visibility polygon & chunks)
//!   L             : Toggle 2D normal-mapped dynamic lighting & shadows
//!   T             : Toggle 100,000-sprite mega-batch stress layer
//!   Escape        : Quit
//!
//! CLI options:
//!   --frames=N    : Exit cleanly after N frames (for automated GPU smoke tests)
//!   --driver=NAME : Preferred SDL_GPU driver (vulkan, direct3d12, metal)
//!   --validate    : Enable SDL_GPU validation layers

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

fn fillProceduralBrickTile(albedo: []u8, normal: []u8, size: u32, base_r: u8, base_g: u8, base_b: u8, is_wall: bool) void {
    for (0..size) |y| {
        for (0..size) |x| {
            const idx = (y * size + x) * 4;
            const border = x == 0 or y == 0 or x == size - 1 or y == size - 1;
            const mortar = if (is_wall) (y % 16 == 0 or ((x + (y / 16) * 8) % 16 == 0)) else border;

            if (mortar) {
                albedo[idx + 0] = base_r / 2;
                albedo[idx + 1] = base_g / 2;
                albedo[idx + 2] = base_b / 2;
                albedo[idx + 3] = 255;
            } else {
                const grain: i32 = @intCast(((x * 13 + y * 29) % 19));
                albedo[idx + 0] = @intCast(std.math.clamp(@as(i32, base_r) + grain - 9, 0, 255));
                albedo[idx + 1] = @intCast(std.math.clamp(@as(i32, base_g) + grain - 9, 0, 255));
                albedo[idx + 2] = @intCast(std.math.clamp(@as(i32, base_b) + grain - 9, 0, 255));
                albedo[idx + 3] = 255;
            }

            // Procedural beveled tangent-space normal map
            var nx: f32 = 0.0;
            var ny: f32 = 0.0;
            if (x < 3) nx = -0.65 else if (x >= size - 3) nx = 0.65;
            if (y < 3) ny = -0.65 else if (y >= size - 3) ny = 0.65;
            if (is_wall and !mortar) {
                if ((y % 16) < 2) ny = -0.55;
                if (((x + (y / 16) * 8) % 16) < 2) nx = -0.55;
            }
            const nz = @sqrt(@max(0.1, 1.0 - nx * nx - ny * ny));
            normal[idx + 0] = @intFromFloat((nx * 0.5 + 0.5) * 255.0);
            normal[idx + 1] = @intFromFloat((ny * 0.5 + 0.5) * 255.0);
            normal[idx + 2] = @intFromFloat((nz * 0.5 + 0.5) * 255.0);
            normal[idx + 3] = 255;
        }
    }
}

fn fillProceduralCharacter(albedo: []u8, normal: []u8, size: u32) void {
    const fsize: f32 = @floatFromInt(size);
    for (0..size) |y| {
        for (0..size) |x| {
            const idx = (y * size + x) * 4;
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / fsize;
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / fsize;

            // Simple stylized knight/hero silhouette (head + cloak + visor)
            const dx_head = u - 0.5;
            const dy_head = v - 0.28;
            const in_head = (dx_head * dx_head + dy_head * dy_head) < 0.032;
            const in_body = u > 0.25 and u < 0.75 and v >= 0.36 and v < 0.90;

            if (in_head or in_body) {
                if (in_head) {
                    const is_visor = v > 0.24 and v < 0.32 and @abs(u - 0.5) < 0.12;
                    albedo[idx + 0] = if (is_visor) 90 else 235;
                    albedo[idx + 1] = if (is_visor) 220 else 210;
                    albedo[idx + 2] = if (is_visor) 255 else 185;
                    albedo[idx + 3] = 255;
                } else {
                    const is_trim = u < 0.33 or u > 0.67;
                    albedo[idx + 0] = if (is_trim) 230 else 65;
                    albedo[idx + 1] = if (is_trim) 170 else 130;
                    albedo[idx + 2] = if (is_trim) 55 else 225;
                    albedo[idx + 3] = 255;
                }
                const nx = (u - 0.5) * 1.4;
                const ny = (v - 0.5) * 0.8;
                const nz = @sqrt(@max(0.15, 1.0 - nx * nx - ny * ny));
                normal[idx + 0] = @intFromFloat(std.math.clamp((nx * 0.5 + 0.5) * 255.0, 0.0, 255.0));
                normal[idx + 1] = @intFromFloat(std.math.clamp((ny * 0.5 + 0.5) * 255.0, 0.0, 255.0));
                normal[idx + 2] = @intFromFloat(std.math.clamp((nz * 0.5 + 0.5) * 255.0, 0.0, 255.0));
                normal[idx + 3] = 255;
            } else {
                albedo[idx + 0] = 0;
                albedo[idx + 1] = 0;
                albedo[idx + 2] = 0;
                albedo[idx + 3] = 0;
                normal[idx + 0] = 128;
                normal[idx + 1] = 128;
                normal[idx + 2] = 255;
                normal[idx + 3] = 255;
            }
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cli = parseCli(init);

    var app = try gq.App.init(init.gpa, io, .{
        .title = "Gamique " ++ gq.core.engine_version.string ++ " — Modern 2D Rendering Suite (Atlas + Tilemap + 2D Lights + MSDF + HD-2D)",
        .width = 1280,
        .height = 720,
        .present_mode = .vsync,
        .gpu_validation = cli.validate,
        .preferred_driver = cli.driver,
        .clear_color = gq.Color.rgba(0.03, 0.04, 0.07, 1.0),
        .shaders_2d = shaders.sprite2d_bundle,
        .shaders_msdf = shaders.msdf_text_bundle,
        .shaders_debug = shaders.debug_line_bundle,
        .postprocess = .{ .enabled = false },
    });
    defer app.deinit();

    const gpa = app.allocator();

    // 1. Create paired Albedo & Tangent-Space Normal TextureAtlases
    var albedo_atlas = try gq.render2d.TextureAtlas.init(gpa, &app.device, .{
        .width = 256,
        .height = 256,
        .padding = 1,
        .label = "suite.albedo_atlas",
    });
    defer albedo_atlas.deinit(&app.device);

    var normal_atlas = try gq.render2d.TextureAtlas.init(gpa, &app.device, .{
        .width = 256,
        .height = 256,
        .padding = 1,
        .label = "suite.normal_atlas",
    });
    defer normal_atlas.deinit(&app.device);

    var tile_alb: [32 * 32 * 4]u8 = undefined;
    var tile_nrm: [32 * 32 * 4]u8 = undefined;

    fillProceduralBrickTile(&tile_alb, &tile_nrm, 32, 72, 82, 102, false);
    const floor_reg = (try albedo_atlas.addRegion("floor", 32, 32, &tile_alb)).?;
    try normal_atlas.blitRegionAt(albedo_atlas.getRegion(floor_reg).?.pixel_rect, &tile_nrm, true);

    fillProceduralBrickTile(&tile_alb, &tile_nrm, 32, 155, 102, 78, true);
    const wall_reg = (try albedo_atlas.addRegion("wall", 32, 32, &tile_alb)).?;
    try normal_atlas.blitRegionAt(albedo_atlas.getRegion(wall_reg).?.pixel_rect, &tile_nrm, true);

    fillProceduralCharacter(&tile_alb, &tile_nrm, 32);
    const hero_reg = (try albedo_atlas.addRegion("hero", 32, 32, &tile_alb)).?;
    try normal_atlas.blitRegionAt(albedo_atlas.getRegion(hero_reg).?.pixel_rect, &tile_nrm, true);

    // 2. Built-in crisp ASCII MSDF Font
    var font = try gq.render2d.MsdfFont.initBuiltinAscii(gpa, &app.device);
    defer font.deinit(&app.device);

    const UploadBundle = struct {
        albedo: *gq.render2d.TextureAtlas,
        normal: *gq.render2d.TextureAtlas,
        font: *gq.render2d.MsdfFont,
    };
    var upload_bundle: UploadBundle = .{
        .albedo = &albedo_atlas,
        .normal = &normal_atlas,
        .font = &font,
    };
    app.copy_hook = .{
        .ctx = &upload_bundle,
        .run = struct {
            fn upload(cp: *gq.rhi.CopyPass, raw: ?*anyopaque) !void {
                const b: *UploadBundle = @ptrCast(@alignCast(raw.?));
                try b.albedo.uploadIfDirty(cp);
                try b.normal.uploadIfDirty(cp);
                try b.font.uploadIfDirty(cp);
            }
        }.upload,
    };

    // 3. Build 64x64 Chunked Tilemap with central dungeon rooms & pillars
    const tile_size: f32 = 32.0;
    const map_origin = gq.Vec2.init(-1024.0, -1024.0);
    var tilemap = try gq.render2d.Tilemap.init(gpa, .{
        .width_tiles = 64,
        .height_tiles = 64,
        .tile_size = tile_size,
        .origin = map_origin,
        .layer = -10,
        .normal_texture = normal_atlas.textureHandle(),
        .sampler_mode = .nearest,
        .lit = true,
    });
    defer tilemap.deinit();

    tilemap.fillRect(0, 0, 64, 64, .{ .region_id = floor_reg, .color = gq.Color.rgb(0.85, 0.88, 0.96) });
    // Shadow-casting pillar walls around center (32, 32)
    tilemap.fillRect(28, 29, 2, 3, .{ .region_id = wall_reg, .flags = .{ .blocks_light = true, .solid = true } });
    tilemap.fillRect(35, 30, 2, 3, .{ .region_id = wall_reg, .flags = .{ .blocks_light = true, .solid = true } });
    tilemap.fillRect(30, 35, 4, 2, .{ .region_id = wall_reg, .flags = .{ .blocks_light = true, .solid = true } });
    tilemap.fillRect(30, 26, 4, 2, .{ .region_id = wall_reg, .flags = .{ .blocks_light = true, .solid = true } });

    var wall_occluders: std.ArrayList(gq.render2d.ShadowSegment) = .empty;
    defer wall_occluders.deinit(gpa);
    try tilemap.extractShadowOccluders(gpa, null, &wall_occluders);

    // Camera & Interactive Toggles
    app.r2d.camera.mode = .world_ortho;
    app.r2d.camera.position = gq.Vec2.init(0.0, 0.0);
    app.r2d.camera.zoom = 1.4;
    app.r2d.camera.virtual_width = 480.0;
    app.r2d.camera.virtual_height = 270.0;

    var show_debug = true;
    var lighting_on = true;
    var stress_100k = false;
    var hud_buf: [256]u8 = undefined;

    while (app.beginFrame()) |frame| {
        defer app.endFrame(frame);

        if (app.input.isKeyJustPressed(.escape)) app.requestQuit();
        if (app.input.isKeyJustPressed(.g)) show_debug = !show_debug;
        if (app.input.isKeyJustPressed(.l)) lighting_on = !lighting_on;
        if (app.input.isKeyJustPressed(.t)) {
            stress_100k = !stress_100k;
            if (stress_100k) {
                try app.r2d.reserveSprites(&app.device, 102_000);
            }
        }
        if (app.input.isKeyJustPressed(.c)) {
            app.r2d.camera.mode = switch (app.r2d.camera.mode) {
                .world_ortho => .pixel_perfect,
                .pixel_perfect => .hd2d,
                .hd2d, .screen_pixels => .world_ortho,
            };
        }

        const pan_speed: f32 = 220.0 * frame.dt / @max(app.r2d.camera.zoom, 0.25);
        if (app.input.isKeyDown(.a) or app.input.isKeyDown(.left)) app.r2d.camera.position.x -= pan_speed;
        if (app.input.isKeyDown(.d) or app.input.isKeyDown(.right)) app.r2d.camera.position.x += pan_speed;
        if (app.input.isKeyDown(.w) or app.input.isKeyDown(.up)) app.r2d.camera.position.y += pan_speed;
        if (app.input.isKeyDown(.s) or app.input.isKeyDown(.down)) app.r2d.camera.position.y -= pan_speed;
        if (app.input.isKeyDown(.q)) app.r2d.camera.zoom = @max(0.35, app.r2d.camera.zoom - 1.2 * frame.dt);
        if (app.input.isKeyDown(.e)) app.r2d.camera.zoom = @min(4.0, app.r2d.camera.zoom + 1.2 * frame.dt);

        const t: f32 = @floatCast(frame.elapsed_seconds);
        const view_bounds = app.r2d.camera.visibleBounds(
            @floatFromInt(@max(frame.viewport_width, 1)),
            @floatFromInt(@max(frame.viewport_height, 1)),
        );

        // Configure 2D Lighting & Shadow Segments
        app.r2d.lighting.enabled = lighting_on;
        app.r2d.lighting.ambient_color = gq.Color.rgba(0.10, 0.13, 0.20, 1.0);
        const orbit_light_pos = gq.Vec2.init(@cos(t * 0.85) * 145.0, @sin(t * 0.85) * 95.0);
        const spot_pos = gq.Vec2.init(-10.0, 20.0);
        const spot_dir = gq.Vec2.init(@cos(t * 0.55), @sin(t * 0.55));

        if (lighting_on) {
            try app.r2d.lighting.addLight(gpa, .{
                .kind = .point,
                .position = orbit_light_pos,
                .height = 42.0,
                .color = gq.Color.rgba(1.0, 0.72, 0.34, 1.0),
                .intensity = 1.9,
                .radius = 280.0,
                .casts_shadows = true,
            });
            try app.r2d.lighting.addLight(gpa, .{
                .kind = .spot,
                .position = spot_pos,
                .height = 36.0,
                .direction = spot_dir,
                .inner_cone_rad = 0.28,
                .outer_cone_rad = 0.62,
                .color = gq.Color.rgba(0.35, 0.85, 1.0, 1.0),
                .intensity = 2.2,
                .radius = 340.0,
                .casts_shadows = true,
            });
            for (wall_occluders.items) |seg| {
                try app.r2d.lighting.addShadowSegment(gpa, seg.a, seg.b);
            }
        }

        // Submit visible tilemap chunks (O(1) culling!)
        const cull_stats = tilemap.submitVisible(&app.r2d, &albedo_atlas, view_bounds);

        // Submit upright/flat hero sprites & glowing light sprites
        const is_hd2d = (app.r2d.camera.mode == .hd2d);
        for (0..5) |h| {
            const fh: f32 = @floatFromInt(h);
            const hx = -96.0 + fh * 48.0;
            const hy = -16.0 + @sin(t * 2.0 + fh) * 28.0;
            app.r2d.drawSprite(&albedo_atlas, hero_reg, .{
                .pos = gq.Vec2.init(hx, hy),
                .size = gq.Vec2.init(36.0, 36.0),
                .layer = 5,
                .sort_order = @intFromFloat(std.math.clamp(2000.0 - hy, 0.0, 65000.0)),
                .normal_texture = normal_atlas.textureHandle(),
                .sampler_mode = .nearest,
                .stand_upright = is_hd2d,
            });
        }

        // Additive glow quads on lights
        app.r2d.drawQuad(.{
            .pos = orbit_light_pos.sub(gq.Vec2.splat(10.0)),
            .size = gq.Vec2.splat(20.0),
            .color = gq.Color.rgba(1.0, 0.8, 0.4, 0.85),
            .layer = 10,
            .blend_mode = .additive,
            .lit = false,
        });

        // Optional 100,000-sprite mega-batch stress test (`T`)
        if (stress_100k) {
            for (0..100_000) |i| {
                const col: f32 = @floatFromInt(i % 250);
                const row: f32 = @floatFromInt(i / 250);
                app.r2d.drawSprite(&albedo_atlas, floor_reg, .{
                    .pos = gq.Vec2.init(-500.0 + col * 4.0, -400.0 + row * 2.0),
                    .size = gq.Vec2.init(3.0, 3.0),
                    .color = gq.Color.rgba(0.6, 0.8, 1.0, 0.25),
                    .layer = 1,
                    .lit = false,
                });
            }
        }

        // World-space MSDF label
        app.text.drawWorldText(&font, "HD-2D / Normal-Mapped Zone", gq.Vec2.init(0.0, 128.0), .{
            .font_size = 18.0,
            .color = gq.Color.amber,
            .outline_color = gq.Color.black,
            .outline_width = 0.12,
            .align_mode = .center,
            .y_down = false,
        });

        // 2D Debug Draw Overlay (`G`)
        if (show_debug) {
            app.debug_draw.circle2D(orbit_light_pos, 280.0, 48, gq.Color.rgba(1.0, 0.72, 0.34, 0.45));
            app.debug_draw.arrow2D(spot_pos, spot_pos.add(spot_dir.scale(80.0)), 12.0, gq.Color.rgba(0.35, 0.85, 1.0, 0.85));

            var vis_poly: std.ArrayList(gq.Vec2) = .empty;
            try gq.render2d.lighting2d.computeVisibilityPolygon(
                frame.arena,
                orbit_light_pos,
                220.0,
                wall_occluders.items,
                &vis_poly,
            );
            app.debug_draw.polygon2D(vis_poly.items, true, gq.Color.rgba(1.0, 0.95, 0.35, 0.45));

            for (wall_occluders.items) |seg| {
                app.debug_draw.line2D(seg.a, seg.b, gq.Color.red);
            }
        }

        // Screen-space MSDF HUD
        const st = app.stats();
        const hud_txt = std.fmt.bufPrint(
            &hud_buf,
            "Gamique {s} | Mode [C]: {t} | Chunks: {d}/{d} ({d} tiles) | Draws: {d} | Sprites: {d} | [L] Light: {s} | [G] Debug: {s} | [T] 100k: {s}",
            .{
                gq.core.engine_version.string,
                app.r2d.camera.mode,
                cull_stats.visible_chunks,
                cull_stats.total_chunks,
                cull_stats.submitted_tiles,
                st.draw_calls,
                app.r2d.queuedCount(),
                if (lighting_on) "ON" else "OFF",
                if (show_debug) "ON" else "OFF",
                if (stress_100k) "ON" else "OFF",
            },
        ) catch "Gamique 2D Suite";
        app.text.drawText(&font, hud_txt, gq.Vec2.init(18.0, 16.0), .{
            .font_size = 16.0,
            .color = gq.Color.white,
            .outline_color = gq.Color.rgba(0.05, 0.07, 0.12, 0.95),
            .outline_width = 0.12,
        });

        if (cli.max_frames) |limit| {
            if (frame.frame_index >= limit) app.requestQuit();
        }
    }

    const final = app.stats();
    try gq.core.compat.printStdout(
        io,
        "2D Suite exited cleanly after {d} frames (gpu={d:.2} ms, draws={d}, tris={d}, peak heap={d} B)\n",
        .{
            final.frame_index,
            final.gpuFrameTimeMs(),
            final.draw_calls,
            final.triangles,
            final.peak_heap_bytes,
        },
    );
}
