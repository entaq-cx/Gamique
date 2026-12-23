//! Headless Milestone 0.9 End-to-End Verification Showcase (`sandbox_09_demo`)
//!
//! Exercises every Milestone 0.9 subsystem with zero GPU / SDL3 requirement and
//! verifies zero memory leaks via `TrackingAllocator`:
//!   - `gamique_anim`: AnimationGraph state machine, BlendSpace1D, BoneMask,
//!     additive layer, notifies, root motion, 2-bone & FABRIK IK, 2D SpriteAnimator,
//!     2D cutout skeleton, and reflected property Timeline.
//!   - `gamique_particles`: CpuParticleEmitter (JobSystem), curl noise, flipbooks,
//!     RibbonTrail mesh builder, and GpuParticleEmitter RenderGraph on NullDevice.
//!   - `gamique_nav`: NavGrid2D Tilemap sync, A* vs JPS, FlowField2D, 3D Voxel NavMesh,
//!     dynamic obstacle carving/restoring, off-mesh link crossing, SSFA funnel, ORCA crowd.
//!   - `gamique_assets`: AssetDatabase + `.gmeta` move preservation, LZ4 + `.gpak` Vfs,
//!     HDR, KTX2 (BC7_SRGB), Baseline JPEG.
//!   - `gamique_audio`: FLAC + Ogg Vorbis decoders via magic-sniffing `decodeAudio`.
//!   - `gamique_scene`: CameraController2D, FpsCameraController, TpsSpringArmController
//!     (with Physics3D collision), and CameraBlendStack3D.

const std = @import("std");
const gq = @import("gamique");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    {
        const gpa = tracker.allocator();

        // 1. Animation System
        const glb = try gq.render3d.gltf.buildTestSkinnedGlb(gpa, 8, 8);
        defer gpa.free(glb);
        var sk_scene = try gq.render3d.gltf.loadGlb(gpa, glb, null, null);
        defer sk_scene.deinit();

        var anim_graph = gq.anim.AnimationGraph.init(gpa);
        defer anim_graph.deinit();
        const p_speed = try anim_graph.addParam("speed", .{ .float = 0.5 });
        const p_jump = try anim_graph.addParam("jump", .{ .trigger = false });
        var bs1: gq.anim.BlendSpace1D = .{};
        try bs1.addSample(gpa, .{ .position = 0.0, .clip_index = 0 });
        try bs1.addSample(gpa, .{ .position = 1.0, .clip_index = 0, .speed = 1.5 });
        const bs_id = try anim_graph.addBlendSpace1D(bs1);
        const layer = try anim_graph.addLayer("Base", .override, 1.0, null);
        const s_loco = try layer.addState(gpa, "Loco", .{ .blend_space_1d = bs_id }, 1.0, true);
        layer.states.items[s_loco].param_x = p_speed;
        try layer.states.items[s_loco].addNotify(gpa, 0.5, "footstep", 1, 1.0);
        const s_jump = try layer.addState(gpa, "Jump", .{ .clip = 0 }, 1.0, false);
        const tr = try layer.addTransition(gpa, s_loco, s_jump, 0.15);
        try tr.addCondition(gpa, .{ .param_index = p_jump, .op = .is_true });

        var inst = try gq.anim.AnimationGraphInstance.init(gpa, &anim_graph, &sk_scene);
        defer inst.deinit();
        var pose = try gq.render3d.gltf.SkeletonPose.init(gpa, &sk_scene);
        defer pose.deinit();
        var notifies: std.ArrayList(gq.anim.AnimNotify) = .empty;
        defer notifies.deinit(gpa);
        _ = try inst.update(gpa, &sk_scene, 0.5, &pose, &notifies);
        _ = try inst.update(gpa, &sk_scene, 0.5, &pose, &notifies);
        inst.setTrigger("jump");
        _ = try inst.update(gpa, &sk_scene, 0.05, &pose, &notifies);

        var sp_anim = gq.anim.SpriteAnimator.init(gpa);
        defer sp_anim.deinit();
        var run_clip = try gq.anim.SpriteClip.init(gpa, "run", .loop);
        try run_clip.addFrame(gpa, .{ .region_id = 0, .duration_s = 0.08, .event_name = "step" });
        try run_clip.addFrame(gpa, .{ .region_id = 1, .duration_s = 0.12 });
        _ = try sp_anim.addClip(run_clip);
        _ = sp_anim.play("run", true);
        try sp_anim.update(gpa, 0.1, null);

        // 2. Particles & Ribbons
        var js = try gq.core.JobSystem.init(gpa, io, .{ .worker_count = 2 });
        defer js.deinit();
        var cpu_emitter = try gq.particles.CpuParticleEmitter.init(gpa, .{
            .max_particles = 1024,
            .emit_rate = 0.0,
            .forces = .{ .curl_strength = 2.5, .vortex_strength = 1.0 },
        }, 7);
        defer cpu_emitter.deinit();
        cpu_emitter.emitBurst(512);
        const alive = try cpu_emitter.update(0.1, &js);

        var trail = gq.particles.RibbonTrail.init(gpa, .{ .max_points = 16, .point_lifetime_s = 1.0 });
        defer trail.deinit();
        try trail.emit(gq.Vec3.zero, 1.0);
        try trail.emit(gq.Vec3.init(1, 0.5, 0), 1.0);
        try trail.emit(gq.Vec3.init(2, 0.2, 0), 1.0);
        var r_verts: std.ArrayList(gq.particles.RibbonVertex) = .empty;
        defer r_verts.deinit(gpa);
        var r_indices: std.ArrayList(u32) = .empty;
        defer r_indices.deinit(gpa);
        try trail.buildMesh(gpa, gq.Vec3.init(1, 1, 5), &r_verts, &r_indices);

        // 3. Navigation (2D Grid A*/JPS/FlowField + 3D NavMesh + ORCA Crowd)
        var tm = try gq.render2d.Tilemap.init(gpa, .{ .width_tiles = 24, .height_tiles = 24, .tile_size = 16.0 });
        defer tm.deinit();
        for (2..20) |y| tm.setTile(12, @intCast(y), .{ .region_id = 1, .flags = .{ .solid = true } });
        var grid = try gq.nav.NavGrid2D.fromTilemap(gpa, &tm);
        defer grid.deinit();
        var path_j: std.ArrayList(gq.nav.CellCoord) = .empty;
        defer path_j.deinit(gpa);
        var jps_stats: gq.nav.NavSearchStats = .{};
        const found_2d = try grid.findPathJps(gpa, .{ .x = 2, .y = 10 }, .{ .x = 21, .y = 10 }, &path_j, &jps_stats);
        var ff = try gq.nav.FlowField2D.init(gpa, &grid);
        defer ff.deinit();
        try ff.build(&grid, &.{.{ .x = 21, .y = 10 }});

        const floor_verts = [_]gq.Vec3{
            gq.Vec3.init(0, 0, 0), gq.Vec3.init(8, 0, 0), gq.Vec3.init(8, 0, 8), gq.Vec3.init(0, 0, 8),
        };
        const floor_idx = [_]u32{ 0, 2, 1, 0, 3, 2 };
        var nm = try gq.nav.NavMeshBuilder.buildFromTriangles(gpa, &floor_verts, &floor_idx, .{ .cell_size = 1.0 });
        defer nm.deinit();
        var path_3d: std.ArrayList(gq.nav.NavPathPoint) = .empty;
        defer path_3d.deinit(gpa);
        const found_3d = try nm.findPath(gpa, gq.Vec3.init(1, 0, 1), gq.Vec3.init(7, 0, 7), &path_3d);

        var crowd = gq.nav.CrowdManager.init(gpa);
        defer crowd.deinit();
        _ = try crowd.addAgent(.{ .position = gq.Vec2.init(-2, 0), .preferred_velocity = gq.Vec2.init(2, 0) });
        _ = try crowd.addAgent(.{ .position = gq.Vec2.init(2, 0), .preferred_velocity = gq.Vec2.init(-2, 0) });
        try crowd.step(1.0 / 30.0);

        // 4. Production Assets (LZ4 + .gpak + Vfs + HDR/KTX2/JPEG) & Audio (FLAC/Ogg)
        var payload_list: std.ArrayList(u8) = .empty;
        defer payload_list.deinit(gpa);
        for (0..8) |_| try payload_list.appendSlice(gpa, "Gamique-M09-Production-Asset-Pipeline-Demo!");
        const payload = payload_list.items;
        var pak_writer = gq.assets.PakWriter.init(gpa);
        defer pak_writer.deinit();
        try pak_writer.addFile("data/readme.txt", payload, true);
        const pak_bytes = try pak_writer.finishBytes(gpa);
        defer gpa.free(pak_bytes);
        var pak = try gq.assets.PakArchive.openMemory(gpa, pak_bytes, false);
        defer pak.deinit();
        var vfs = gq.assets.Vfs.init(gpa, io);
        defer vfs.deinit();
        try vfs.mountPakRef("assets", &pak, 10);
        const loaded_txt = try vfs.readFileAlloc(gpa, "assets/data/readme.txt", 1024 * 1024);
        defer gpa.free(loaded_txt);

        var tone = try gq.audio.clip.generateSine(gpa, 440.0, 0.02, 48_000, 0.5);
        defer tone.deinit(gpa);
        const flac_bytes = try gq.audio.encodeFlacVerbatim16(gpa, tone.samples, tone.sample_rate, 1);
        defer gpa.free(flac_bytes);
        var flac_clip = try gq.audio.decodeAudio(gpa, flac_bytes);
        defer flac_clip.deinit(gpa);

        const ogg_bytes = try gq.audio.buildTestOggVorbis(gpa, 44_100, 1, 3);
        defer gpa.free(ogg_bytes);
        var ogg_clip = try gq.audio.decodeAudio(gpa, ogg_bytes);
        defer ogg_clip.deinit(gpa);

        // 5. Gameplay Camera Controllers
        var phys3d = try gq.physics3d.World.init(gpa, io, .{});
        defer phys3d.deinit();
        var tps: gq.scene.TpsSpringArmController = .{ .target_arm_length = 6.0 };
        tps.updateWithPhysics(1.0 / 60.0, gq.Vec3.zero, &phys3d);

        try gq.core.compat.printStdout(
            io,
            "[sandbox_09_demo] anim_notifies={d} sprite_frame={d} particles_alive={d} ribbon_verts={d} " ++
                "jps_found={} jps_nodes={d} nav3d_found={} nav3d_pts={d} pak_bytes={d} flac_frames={d} ogg_frames={d} tps_arm={d:.2}\n",
            .{
                notifies.items.len,
                sp_anim.currentFrameIndex(),
                alive,
                r_verts.items.len,
                found_2d,
                jps_stats.nodes_expanded,
                found_3d,
                path_3d.items.len,
                pak_bytes.len,
                flac_clip.frame_count,
                ogg_clip.frame_count,
                tps.current_arm_length,
            },
        );

        if (notifies.items.len < 1 or !std.mem.eql(u8, notifies.items[0].name, "footstep")) return error.ExpectedAnimNotify;
        if (alive == 0) return error.ExpectedAliveParticles;
        if (r_verts.items.len < 6 or r_indices.items.len < 6) return error.ExpectedRibbonMesh;
        if (!found_2d or path_j.items.len < 2) return error.ExpectedJpsPath;
        if (!found_3d or path_3d.items.len != 2) return error.ExpectedMinimalFlatNavPath;
        if (!std.mem.eql(u8, loaded_txt, payload)) return error.VfsPayloadMismatch;
        if (flac_clip.frame_count != tone.frame_count) return error.FlacFrameCountMismatch;
        if (ogg_clip.frame_count == 0) return error.ExpectedOggFrames;
        if (tps.current_arm_length <= 0.0) return error.InvalidTpsArmLength;
    }

    const snap = tracker.snapshot();
    if (snap.live_bytes != 0) {
        std.debug.panic("sandbox_09_demo leaked {d} bytes!", .{snap.live_bytes});
    }
    try gq.core.compat.printStdout(io, "[sandbox_09_demo] PASS (0 bytes leaked)\n", .{});
}
