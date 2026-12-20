//! Milestone 0.7 Headless Showcase:
//!   - `gamique_reflect`: Comptime reflection, metadata, stable FNV-1a `TypeHash`, diffing
//!   - `gamique_scene`: Parallel transform hierarchy, nested `.gprefab` + sparse overrides,
//!     deterministic `.gscene` text, cooked `.gbin` binary, `SaveGameArchive` (`XxHash64`),
//!     and ECS <-> Physics/Audio sync schedule
//!   - `gamique_ecs`: Frame-buffered `EventBus`
//!   - `gamique_input`: Priority-stacked `InputMappingContext`, triggers, modifiers & keybinds
//!   - `gamique_rhi`: Multi-window swapchain claiming & async GPU readback (`NullDevice`)

const std = @import("std");
const gq = @import("gamique");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var tracker = gq.core.TrackingAllocator.init(init.gpa);
    const gpa = tracker.allocator();

    {
        // 1. Reflection & Scene Component Registry
        var rreg = gq.reflect.TypeRegistry.init(gpa);
        defer rreg.deinit();
        var creg = gq.scene.ComponentRegistry.init(gpa, &rreg);
        defer creg.deinit();
        try creg.registerCoreComponents();

        // 2. JobSystem + Scene Hierarchy + Nested Prefabs
        var jobs = try gq.core.JobSystem.init(gpa, io, .{ .worker_count = 2 });
        defer jobs.deinit();
        var prop = gq.scene.TransformPropagator.init(gpa);
        defer prop.deinit();
        var prefabs = gq.scene.PrefabManager.init(gpa);
        defer prefabs.deinit();

        const prop_id = gq.scene.Uuid.fromSeed(701);
        const prop_node_id = gq.scene.Uuid.fromSeed(702);
        var pf = gq.scene.PrefabAsset.init(prop_id, "Beacon", "assets/prefabs/beacon.gprefab");
        var pn: gq.scene.PrefabNode = .{ .source_uuid = prop_node_id };
        const tx: gq.Transform3D = .{ .position = gq.Vec3.init(0, 2, 0) };
        try pn.setComponent(gpa, gq.reflect.typeHash(gq.Transform3D), std.mem.asBytes(&tx));
        const light: gq.scene.LightComponent = .{ .kind = .point, .intensity = 6.0, .range = 12.0 };
        try pn.setComponent(gpa, gq.reflect.typeHash(gq.scene.LightComponent), std.mem.asBytes(&light));
        try pf.nodes.append(gpa, pn);
        try prefabs.registerPrefab(pf);

        var world = gq.ecs.World.init(gpa);
        defer world.deinit();

        const root = try world.spawn();
        try world.set(root, gq.scene.UuidComponent{ .value = gq.scene.Uuid.fromSeed(1) });
        try world.set(root, gq.scene.Name.fromSlice("LevelRoot"));
        try world.set(root, gq.Transform3D{ .position = gq.Vec3.init(5, 0, -2) });

        const beacon_a = try prefabs.instantiate(&world, &creg, prop_id, root);
        const beacon_b = try prefabs.instantiate(&world, &creg, prop_id, root);
        world.get(gq.scene.LightComponent, beacon_a).?.intensity = 24.0;
        const inst_a = world.get(gq.scene.PrefabLink, beacon_a).?.instance_id;
        _ = try prefabs.captureOverridesFromWorld(&world, &creg, inst_a);

        // Live propagation preserves beacon_a's overridden intensity while updating range
        const new_light: gq.scene.LightComponent = .{ .kind = .point, .intensity = 10.0, .range = 30.0 };
        try prefabs.findPrefabMut(prop_id).?.findNodeMut(prop_node_id).?.setComponent(
            gpa,
            gq.reflect.typeHash(gq.scene.LightComponent),
            std.mem.asBytes(&new_light),
        );
        _ = try prefabs.propagatePrefab(&world, &creg, prop_id);
        try prop.propagate(&world, &jobs);

        // 3. Deterministic .gscene text, cooked .gbin, and SaveGameArchive (XxHash64)
        const scene_txt = try gq.scene.serializeSceneText(gpa, &world, &creg, &prefabs, .{ .name = "Demo07" });
        defer gpa.free(scene_txt);
        const scene_bin = try gq.scene.serializeSceneBinary(gpa, &world, &creg, &prefabs, .{ .name = "Demo07" });
        defer gpa.free(scene_bin);

        var archive = gq.scene.SaveGameArchive.init(gpa, 1, 1734650000);
        defer archive.deinit();
        try archive.putScene("main", &world, &creg, &prefabs, .{ .name = "Demo07" });
        const encoded = try archive.encode(gpa);
        defer gpa.free(encoded);
        var decoded = try gq.scene.SaveGameArchive.decode(gpa, encoded);
        defer decoded.deinit();

        // 4. EventBus + Enhanced InputSystem
        var events = gq.ecs.EventBus.init(gpa);
        defer events.deinit();
        try events.emit(gq.ecs.Entity.invalid);
        events.swapAllBuffers();

        var input_sys = gq.input.InputSystem.init(gpa);
        defer input_sys.deinit();
        _ = try input_sys.registerAction(.{ .name = "move", .value_type = .axis2d });
        var ctx = gq.input.InputMappingContext.init("gameplay", 10);
        try ctx.bindKey2D(gpa, "move", .w, .s, .a, .d);
        _ = try input_sys.addContext(ctx);
        var inp: gq.platform.InputState = .{};
        inp.beginFrame();
        inp.onKeyEvent(@backingInt(gq.Key.d), true);
        input_sys.update(&inp, 1.0 / 60.0);

        // 5. Multi-window RHI & async readback on NullDevice
        var win_a = try gq.platform.MockWindow.init(.{ .width = 640, .height = 480 });
        defer win_a.deinit();
        var win_b = try gq.platform.MockWindow.init(.{ .width = 320, .height = 240 });
        defer win_b.deinit();
        var dev = try gq.rhi.backend_null.NullDevice.init(gpa, &win_a, .{});
        defer dev.deinit();
        try dev.claimWindow(&win_b);
        const pick_tex = try dev.createTexture(.{
            .width = 4,
            .height = 4,
            .format = .r32_uint,
            .usage = .{ .color_target = true, .sampler = true },
        });
        defer dev.destroyTexture(pick_tex);
        const pick_data = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
        var cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&cmd);
        try cp.uploadTexture(pick_tex, .{ .width = 4, .height = 4 }, std.mem.sliceAsBytes(&pick_data));
        const rb = try cp.downloadTexture(pick_tex, .{ .x = 2, .y = 1, .width = 1, .height = 1 });
        cp.end();
        try dev.submit(&cmd);
        var out_px: [4]u8 = undefined;
        _ = try dev.readbackData(rb, &out_px);
        const picked_id = std.mem.readInt(u32, &out_px, .little);
        dev.destroyReadback(rb);

        try gq.core.compat.printStdout(io,
            \\[sandbox_07_scene] OK
            \\  reflected_types   = {d}
            \\  beacon_a intensity= {d:.1} (overridden), range={d:.1} (propagated)
            \\  beacon_b intensity= {d:.1} (propagated), world_y={d:.1}
            \\  gscene_bytes      = {d}, gbin_bytes={d}, gsav_bytes={d}
            \\  input_move_x      = {d:.1}
            \\  claimed_windows   = {d}, picked_id={d}
            \\
        , .{
            rreg.count(),
            world.get(gq.scene.LightComponent, beacon_a).?.intensity,
            world.get(gq.scene.LightComponent, beacon_a).?.range,
            world.get(gq.scene.LightComponent, beacon_b).?.intensity,
            world.get(gq.scene.GlobalTransform3D, beacon_b).?.world_pos.y,
            scene_txt.len,
            scene_bin.len,
            encoded.len,
            input_sys.value2D("move").x,
            dev.claimedWindowCount(),
            picked_id,
        });
    }

    const leaked = tracker.snapshot().live_bytes;
    if (leaked != 0) {
        std.debug.print("MEMORY LEAK DETECTED: {d} bytes\n", .{leaked});
        return error.MemoryLeak;
    }
    try gq.core.compat.printStdout(io, "  leaked_bytes      = 0\n", .{});
}
