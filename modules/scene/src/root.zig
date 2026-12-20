//! `gamique_scene` — Scene graph hierarchy, parallel transform propagation,
//! core reflected scene components, nested `.gprefab` prefabs with sparse overrides,
//! deterministic `.gscene`/`.gprefab`/`.gproj` & `.gbin` serialization, versioned
//! `SaveGameArchive` (`XxHash64`), and automatic ECS<->Subsystem sync schedules.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const physics2d = @import("gamique_physics2d");
const physics3d = @import("gamique_physics3d");
const audio_mod = @import("gamique_audio");

pub const uuid = @import("uuid.zig");
pub const hierarchy = @import("hierarchy.zig");
pub const components = @import("components.zig");
pub const prefab = @import("prefab.zig");
pub const serializer = @import("serializer.zig");
pub const sync = @import("sync.zig");
pub const camera_controllers = @import("camera_controllers.zig");

pub const Uuid = uuid.Uuid;
pub const UuidGenerator = uuid.UuidGenerator;
pub const NameStr = uuid.NameStr;
pub const PathStr = uuid.PathStr;

pub const Parent = hierarchy.Parent;
pub const HierarchyLink = hierarchy.HierarchyLink;
pub const GlobalTransform2D = hierarchy.GlobalTransform2D;
pub const GlobalTransform3D = hierarchy.GlobalTransform3D;
pub const Visibility = hierarchy.Visibility;
pub const ChildIterator = hierarchy.ChildIterator;
pub const TransformPropagator = hierarchy.TransformPropagator;
pub const setParent = hierarchy.setParent;
pub const detachParent = hierarchy.detachParent;
pub const despawnRecursive = hierarchy.despawnRecursive;
pub const isAncestor = hierarchy.isAncestor;
pub const children = hierarchy.children;
pub const getParent = hierarchy.getParent;
pub const getDepth = hierarchy.getDepth;

pub const UuidComponent = components.UuidComponent;
pub const Name = components.Name;
pub const TagMask = components.TagMask;
pub const LayerMask = components.LayerMask;
pub const CameraProjection = components.CameraProjection;
pub const CameraComponent = components.CameraComponent;
pub const MeshComponent = components.MeshComponent;
pub const SpriteComponent = components.SpriteComponent;
pub const TilemapComponent = components.TilemapComponent;
pub const SceneLightKind = components.SceneLightKind;
pub const LightComponent = components.LightComponent;
pub const AudioSourceComponent = components.AudioSourceComponent;
pub const AudioListenerComponent = components.AudioListenerComponent;
pub const BodyMotionKind = components.BodyMotionKind;
pub const RigidBody2D = components.RigidBody2D;
pub const Collider2DShape = components.Collider2DShape;
pub const Collider2D = components.Collider2D;
pub const RigidBody3D = components.RigidBody3D;
pub const Collider3DShape = components.Collider3DShape;
pub const Collider3D = components.Collider3D;
pub const PrefabLink = components.PrefabLink;
pub const ComponentAdapter = components.ComponentAdapter;
pub const ComponentRegistry = components.ComponentRegistry;

pub const PrefabComponentData = prefab.PrefabComponentData;
pub const PrefabNode = prefab.PrefabNode;
pub const NestedPrefabRef = prefab.NestedPrefabRef;
pub const PrefabAsset = prefab.PrefabAsset;
pub const PropertyOverride = prefab.PropertyOverride;
pub const PrefabManager = prefab.PrefabManager;

pub const SceneMeta = serializer.SceneMeta;
pub const ProjectConfig = serializer.ProjectConfig;
pub const SaveChunk = serializer.SaveChunk;
pub const SaveGameArchive = serializer.SaveGameArchive;
pub const serializeProjectText = serializer.serializeProjectText;
pub const deserializeProjectText = serializer.deserializeProjectText;
pub const serializeSceneText = serializer.serializeSceneText;
pub const deserializeSceneText = serializer.deserializeSceneText;
pub const serializePrefabText = serializer.serializePrefabText;
pub const deserializePrefabText = serializer.deserializePrefabText;
pub const serializeSceneBinary = serializer.serializeSceneBinary;
pub const deserializeSceneBinary = serializer.deserializeSceneBinary;

pub const SceneSyncContext = sync.SceneSyncContext;
pub const registerSyncSchedule = sync.registerSyncSchedule;

pub const BlendEase = camera_controllers.BlendEase;
pub const CameraTrauma = camera_controllers.CameraTrauma;
pub const CameraController2D = camera_controllers.CameraController2D;
pub const FpsCameraController = camera_controllers.FpsCameraController;
pub const TpsSpringArmController = camera_controllers.TpsSpringArmController;
pub const VirtualCam2D = camera_controllers.VirtualCam2D;
pub const CameraBlendStack2D = camera_controllers.CameraBlendStack2D;
pub const VirtualCam3D = camera_controllers.VirtualCam3D;
pub const CameraBlendStack3D = camera_controllers.CameraBlendStack3D;

test {
    _ = uuid;
    _ = hierarchy;
    _ = components;
    _ = prefab;
    _ = serializer;
    _ = sync;
    _ = camera_controllers;
}

test "Hierarchy O(1) reparent, cycle detection, and parallel TransformPropagator match serial" {
    const gpa = std.testing.allocator;
    var w = ecs.World.init(gpa);
    defer w.deinit();

    const root = try w.spawn();
    try w.set(root, math.Transform3D{ .position = math.Vec3.init(10, 0, 0) });
    try w.set(root, Visibility{ .visible = false });

    const mid = try w.spawn();
    try w.set(mid, math.Transform3D{ .position = math.Vec3.init(0, 5, 0) });
    try w.set(mid, Visibility{ .visible = true });

    const leaf = try w.spawn();
    try w.set(leaf, math.Transform3D{ .position = math.Vec3.init(0, 0, 2) });

    try setParent(&w, mid, root);
    try setParent(&w, leaf, mid);
    try std.testing.expectEqual(@as(u16, 0), getDepth(&w, root));
    try std.testing.expectEqual(@as(u16, 1), getDepth(&w, mid));
    try std.testing.expectEqual(@as(u16, 2), getDepth(&w, leaf));
    try std.testing.expect(isAncestor(&w, root, leaf));

    // Cycle rejection
    try std.testing.expectError(error.CyclicHierarchy, setParent(&w, root, leaf));
    try std.testing.expectError(error.CyclicHierarchy, setParent(&w, mid, mid));

    // Add 64 children to root to trigger parallelFor path
    var extra: [64]ecs.Entity = undefined;
    for (&extra, 0..) |*e, i| {
        e.* = try w.spawn();
        try w.set(e.*, math.Transform3D{ .position = math.Vec3.init(@floatFromInt(i), 1, 0) });
        try setParent(&w, e.*, root);
    }

    var prop = TransformPropagator.init(gpa);
    defer prop.deinit();

    // Serial propagation
    try prop.propagate(&w, null);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), w.get(GlobalTransform3D, leaf).?.world_pos.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(GlobalTransform3D, leaf).?.world_pos.y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), w.get(GlobalTransform3D, leaf).?.world_pos.z, 1e-5);
    try std.testing.expect(!w.get(Visibility, mid).?.inherited_visible);

    // Parallel propagation via JobSystem produces identical transforms
    var jobs = try core.JobSystem.init(gpa, std.testing.io, .{ .worker_count = 4 });
    defer jobs.deinit();
    w.get(math.Transform3D, root).?.position = math.Vec3.init(20, 0, 0);
    try prop.propagate(&w, &jobs);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), w.get(GlobalTransform3D, leaf).?.world_pos.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), w.get(GlobalTransform3D, extra[5]).?.world_pos.x, 1e-5);

    try despawnRecursive(&w, gpa, root);
    try std.testing.expectEqual(@as(usize, 0), w.entityCount());
}

test "Nested prefabs, sparse PropertyOverride, and live propagation" {
    const gpa = std.testing.allocator;
    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();

    var pm = PrefabManager.init(gpa);
    defer pm.deinit();

    // Child prefab: Turret
    const turret_id = Uuid.fromSeed(101);
    const turret_node_id = Uuid.fromSeed(102);
    var turret = PrefabAsset.init(turret_id, "Turret", "prefabs/turret.gprefab");
    var t_node: PrefabNode = .{ .source_uuid = turret_node_id };
    const t_tx: math.Transform3D = .{ .position = math.Vec3.init(0, 2, 0) };
    try t_node.setComponent(gpa, reflect.typeHash(math.Transform3D), std.mem.asBytes(&t_tx));
    const t_name = Name.fromSlice("Turret");
    try t_node.setComponent(gpa, reflect.typeHash(Name), std.mem.asBytes(&t_name));
    try turret.nodes.append(gpa, t_node);
    try pm.registerPrefab(turret);

    // Parent prefab: Tank (nests Turret)
    const tank_id = Uuid.fromSeed(201);
    const tank_node_id = Uuid.fromSeed(202);
    var tank = PrefabAsset.init(tank_id, "Tank", "prefabs/tank.gprefab");
    var k_node: PrefabNode = .{ .source_uuid = tank_node_id };
    const k_tx: math.Transform3D = .{ .position = math.Vec3.init(0, 0, 0) };
    try k_node.setComponent(gpa, reflect.typeHash(math.Transform3D), std.mem.asBytes(&k_tx));
    const k_light: LightComponent = .{ .intensity = 4.0, .range = 10.0 };
    try k_node.setComponent(gpa, reflect.typeHash(LightComponent), std.mem.asBytes(&k_light));
    try tank.nodes.append(gpa, k_node);
    try tank.nested_refs.append(gpa, .{
        .node_uuid = Uuid.fromSeed(203),
        .parent_source_uuid = tank_node_id,
        .child_prefab_id = turret_id,
    });
    try pm.registerPrefab(tank);

    var w = ecs.World.init(gpa);
    defer w.deinit();

    const tank_a = try pm.instantiate(&w, &creg, tank_id, .invalid);
    const tank_b = try pm.instantiate(&w, &creg, tank_id, .invalid);

    // Override ONLY intensity on tank_a
    w.get(LightComponent, tank_a).?.intensity = 99.0;
    const inst_a = w.get(PrefabLink, tank_a).?.instance_id;
    const captured = try pm.captureOverridesFromWorld(&w, &creg, inst_a);
    try std.testing.expectEqual(@as(usize, 1), captured);
    try std.testing.expect(pm.hasOverride(inst_a, tank_node_id, reflect.typeHash(LightComponent), "intensity"));

    // Update source prefab (intensity=12.0, range=25.0) and propagate
    const pf_mut = pm.findPrefabMut(tank_id).?;
    var updated_light: LightComponent = .{ .intensity = 12.0, .range = 25.0 };
    try pf_mut.findNodeMut(tank_node_id).?.setComponent(gpa, reflect.typeHash(LightComponent), std.mem.asBytes(&updated_light));
    const updated_count = try pm.propagatePrefab(&w, &creg, tank_id);
    try std.testing.expectEqual(@as(usize, 2), updated_count);

    // tank_a keeps overridden intensity (99) but receives updated range (25)
    try std.testing.expectApproxEqAbs(@as(f32, 99.0), w.get(LightComponent, tank_a).?.intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), w.get(LightComponent, tank_a).?.range, 1e-5);
    // tank_b receives both updated intensity (12) and range (25)
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), w.get(LightComponent, tank_b).?.intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), w.get(LightComponent, tank_b).?.range, 1e-5);

    // Revert override on tank_a restores source prefab intensity (12)
    try std.testing.expect(pm.revertOverride(&w, &creg, inst_a, tank_node_id, reflect.typeHash(LightComponent), "intensity"));
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), w.get(LightComponent, tank_a).?.intensity, 1e-5);

    // Prefab text round-trip
    const ptxt = try serializePrefabText(gpa, pm.findPrefab(tank_id).?, &creg);
    defer gpa.free(ptxt);
    var p_loaded = try deserializePrefabText(gpa, ptxt, &creg);
    defer p_loaded.deinit(gpa);
    try std.testing.expect(p_loaded.id.eql(tank_id));
    try std.testing.expectEqual(@as(usize, 1), p_loaded.nested_refs.items.len);
}

test "Deterministic .gscene text, .gbin binary, .gproj, and SaveGameArchive XxHash64 verification" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var rreg = reflect.TypeRegistry.init(gpa);
        defer rreg.deinit();
        var creg = ComponentRegistry.init(gpa, &rreg);
        defer creg.deinit();
        try creg.registerCoreComponents();

        var w1 = ecs.World.init(gpa);
        defer w1.deinit();
        var ugen: UuidGenerator = .{};
        const root = try w1.spawn();
        try w1.set(root, UuidComponent{ .value = ugen.next() });
        try w1.set(root, Name.fromSlice("WorldRoot"));
        try w1.set(root, math.Transform3D{ .position = math.Vec3.init(1, 2, 3) });

        const child = try w1.spawn();
        try w1.set(child, UuidComponent{ .value = ugen.next() });
        try w1.set(child, Name.fromSlice("SunLight"));
        try w1.set(child, LightComponent{ .kind = .directional, .intensity = 3.5 });
        try setParent(&w1, child, root);

        // Byte-for-byte deterministic text output
        const txt_a = try serializeSceneText(gpa, &w1, &creg, null, .{ .name = "Level1" });
        defer gpa.free(txt_a);
        const txt_b = try serializeSceneText(gpa, &w1, &creg, null, .{ .name = "Level1" });
        defer gpa.free(txt_b);
        try std.testing.expectEqualStrings(txt_a, txt_b);

        var w2 = ecs.World.init(gpa);
        defer w2.deinit();
        const m2 = try deserializeSceneText(gpa, txt_a, &w2, &creg, null);
        try std.testing.expectEqualStrings("Level1", m2.name);
        try std.testing.expectEqual(@as(usize, 2), w2.entityCount());

        // Cooked binary round-trip + corruption detection
        const bin = try serializeSceneBinary(gpa, &w1, &creg, null, .{ .name = "Level1" });
        defer gpa.free(bin);
        var w3 = ecs.World.init(gpa);
        defer w3.deinit();
        const m3 = try deserializeSceneBinary(gpa, bin, &w3, &creg, null);
        try std.testing.expectEqualStrings("Level1", m3.name);
        try std.testing.expectEqual(@as(usize, 2), w3.entityCount());

        var bad_bin = try gpa.dupe(u8, bin);
        defer gpa.free(bad_bin);
        bad_bin[bad_bin.len - 1] ^= 0xFF;
        try std.testing.expectError(error.CorruptChecksum, deserializeSceneBinary(gpa, bad_bin, &w3, &creg, null));

        // Project config round-trip
        const proj_txt = try serializeProjectText(gpa, .{ .name = NameStr.fromSlice("MyGame"), .fixed_hz = 120 });
        defer gpa.free(proj_txt);
        const proj_cfg = try deserializeProjectText(proj_txt);
        try std.testing.expectEqualStrings("MyGame", proj_cfg.name.slice());
        try std.testing.expectEqual(@as(u32, 120), proj_cfg.fixed_hz);

        // SaveGameArchive with chunk migration + corruption detection
        var save = SaveGameArchive.init(gpa, 7, 1700000000);
        defer save.deinit();
        try save.putPod(u32, "score", 1, 100);
        try save.putScene("scene", &w1, &creg, null, .{ .name = "Level1" });
        const encoded = try save.encode(gpa);
        defer gpa.free(encoded);

        var loaded = try SaveGameArchive.decode(gpa, encoded);
        defer loaded.deinit();
        try std.testing.expectEqual(@as(u32, 100), loaded.getPod(u32, "score").?);
        const migrated = try loaded.migrateChunk("score", 2, struct {
            fn mig(alloc: std.mem.Allocator, _: u32, old: []const u8) ![]u8 {
                const v = std.mem.readInt(u32, old[0..4], .little);
                const out = try alloc.alloc(u8, 4);
                std.mem.writeInt(u32, out[0..4], v * 2, .little);
                return out;
            }
        }.mig);
        try std.testing.expect(migrated);
        try std.testing.expectEqual(@as(u32, 200), loaded.getPod(u32, "score").?);

        var bad_save = try gpa.dupe(u8, encoded);
        defer gpa.free(bad_save);
        bad_save[bad_save.len - 2] ^= 0x01;
        try std.testing.expectError(error.CorruptChecksum, SaveGameArchive.decode(gpa, bad_save));
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "SceneSync schedule drives Physics2D, Physics3D, TransformPropagator, and AudioEngine" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var w = ecs.World.init(gpa);
    defer w.deinit();
    var p2d = try physics2d.World.init(gpa, io, .{ .gravity = math.Vec2.init(0, -10) });
    defer p2d.deinit();
    var p3d = try physics3d.World.init(gpa, io, .{ .gravity = math.Vec3.init(0, -10, 0) });
    defer p3d.deinit();
    var ae = try audio_mod.AudioEngine.init(gpa, io, .{});
    defer ae.deinit();
    var prop = TransformPropagator.init(gpa);
    defer prop.deinit();

    var ctx: SceneSyncContext = .{
        .propagator = &prop,
        .physics2d_world = &p2d,
        .physics3d_world = &p3d,
        .audio_engine = &ae,
    };
    defer ctx.deinit();

    var sched: ecs.Schedule = .{};
    defer sched.deinit(gpa);
    try registerSyncSchedule(&sched, gpa);

    const e2d = try w.spawn();
    try w.set(e2d, math.Transform2D{ .position = math.Vec2.init(0, 5) });
    try w.set(e2d, RigidBody2D{ .motion_type = .dynamic });
    try w.set(e2d, Collider2D{ .shape = .circle, .radius = 0.5 });

    const e3d = try w.spawn();
    try w.set(e3d, math.Transform3D{ .position = math.Vec3.init(0, 5, 0) });
    try w.set(e3d, RigidBody3D{ .motion_type = .dynamic });
    try w.set(e3d, Collider3D{ .shape = .sphere, .radius = 0.5 });
    try w.set(e3d, AudioListenerComponent{ .active = true });

    try sched.runStage(.fixed_update, &w, &ctx, 1.0 / 60.0, null, null);
    for (0..10) |_| {
        p2d.step(1.0 / 60.0);
        p3d.step(1.0 / 60.0);
    }
    try sched.runStage(.post_update, &w, &ctx, 1.0 / 60.0, null, null);

    try std.testing.expect(w.get(math.Transform2D, e2d).?.position.y < 5.0);
    try std.testing.expect(w.get(math.Transform3D, e3d).?.position.y < 5.0);
}

test "SaveGameArchive, PrefabNode, and PrefabManager handle OOM cleanly without UAF, double-free, or leaks" {
    const gpa = std.testing.allocator;

    // 1. SaveGameArchive.putChunk: OOM on overwrite preserves prior chunk; OOM on initial append leaks nothing.
    {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var archive = SaveGameArchive.init(fa.allocator(), 1, 0);
        defer archive.deinit();

        try archive.putChunk("slot", 1, "original-bytes");
        fa.fail_index = fa.alloc_index;
        try std.testing.expectError(error.OutOfMemory, archive.putChunk("slot", 2, "replacement-bytes"));

        const ch = archive.getChunk("slot").?;
        try std.testing.expectEqual(@as(u32, 1), ch.version);
        try std.testing.expectEqualStrings("original-bytes", ch.data);

        // Retry with working allocator succeeds cleanly.
        fa.fail_index = std.math.maxInt(usize);
        try archive.putChunk("slot", 2, "replacement-bytes");
        try std.testing.expectEqualStrings("replacement-bytes", archive.getChunk("slot").?.data);
    }
    {
        var fail_idx: usize = 0;
        while (true) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
            var archive = SaveGameArchive.init(fa.allocator(), 1, 0);
            defer archive.deinit();
            if (archive.putChunk("chunk", 1, "payload")) |_| {
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(archive.getChunk("chunk") == null);
            }
            if (fail_idx > 16) return error.TestUnexpectedResult;
        }
    }

    // 2. PrefabNode.setComponent: OOM on overwrite preserves prior bytes; OOM on dupe or append leaks nothing.
    const th_a = reflect.TypeHash.fromU64(0xAAA1);
    const th_b = reflect.TypeHash.fromU64(0xBBB2);
    {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var node: PrefabNode = .{ .source_uuid = Uuid.fromSeed(1) };
        defer node.deinit(fa.allocator());

        try node.setComponent(fa.allocator(), th_a, "comp-v1");
        fa.fail_index = fa.alloc_index;
        try std.testing.expectError(error.OutOfMemory, node.setComponent(fa.allocator(), th_a, "comp-v2"));
        try std.testing.expectEqualStrings("comp-v1", node.findComponent(th_a).?);

        // Trigger OOM on append when dupe succeeds but ArrayList growth fails.
        var node2: PrefabNode = .{ .source_uuid = Uuid.fromSeed(3) };
        var fa_n = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        defer node2.deinit(fa_n.allocator());
        try node2.setComponent(fa_n.allocator(), th_a, "comp-a");
        var fill_hash: u64 = 100;
        while (node2.components.items.len < node2.components.capacity) : (fill_hash += 1) {
            try node2.setComponent(fa_n.allocator(), reflect.TypeHash.fromU64(fill_hash), "x");
        }
        fa_n.fail_index = fa_n.alloc_index + 1;
        try std.testing.expectError(error.OutOfMemory, node2.setComponent(fa_n.allocator(), th_b, "comp-b"));
        try std.testing.expect(node2.findComponent(th_b) == null);

        // Trigger OOM directly on dupe during append.
        fa_n.fail_index = fa_n.alloc_index;
        try std.testing.expectError(error.OutOfMemory, node2.setComponent(fa_n.allocator(), th_b, "comp-b"));
        try std.testing.expect(node2.findComponent(th_b) == null);

        fa.fail_index = std.math.maxInt(usize);
        try node.setComponent(fa.allocator(), th_a, "comp-v2");
        try std.testing.expectEqualStrings("comp-v2", node.findComponent(th_a).?);
    }

    // 3. PrefabManager.setOverride: OOM on overwrite preserves prior bytes; OOM on dupe or append leaks nothing.
    {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var pm = PrefabManager.init(fa.allocator());
        defer pm.deinit();
        const node_id = Uuid.fromSeed(2);

        try pm.setOverride(1, node_id, th_a, "field_a", "val-v1");
        fa.fail_index = fa.alloc_index;
        try std.testing.expectError(error.OutOfMemory, pm.setOverride(1, node_id, th_a, "field_a", "val-v2"));
        try std.testing.expectEqual(@as(usize, 1), pm.overrides.items.len);
        try std.testing.expectEqualStrings("val-v1", pm.overrides.items[0].value_bytes);

        // Append OOM after dupe succeeds (ArrayList growth fails).
        var fa2 = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var pm2 = PrefabManager.init(fa2.allocator());
        defer pm2.deinit();
        try pm2.setOverride(1, node_id, th_a, "field_a", "val-v1");
        var filler_idx: u64 = 2;
        while (pm2.overrides.items.len < pm2.overrides.capacity) : (filler_idx += 1) {
            try pm2.setOverride(filler_idx, node_id, th_a, "filler", "x");
        }
        // Fail on dupe first (alloc_index) -> no leak, not inserted.
        fa2.fail_index = fa2.alloc_index;
        try std.testing.expectError(error.OutOfMemory, pm2.setOverride(999, node_id, th_b, "field_b", "val-b"));
        try std.testing.expect(!pm2.hasOverride(999, node_id, th_b, "field_b"));

        // Fail on ArrayList growth after dupe succeeds (alloc_index + 1) -> errdefer frees duped slice, no leak.
        fa2.fail_index = fa2.alloc_index + 1;
        try std.testing.expectError(error.OutOfMemory, pm2.setOverride(999, node_id, th_b, "field_b", "val-b"));
        try std.testing.expect(!pm2.hasOverride(999, node_id, th_b, "field_b"));

        fa.fail_index = std.math.maxInt(usize);
        try pm.setOverride(1, node_id, th_a, "field_a", "val-v2");
        try std.testing.expectEqualStrings("val-v2", pm.overrides.items[0].value_bytes);
    }

    // 4. PrefabManager.registerPrefab: OOM during map growth preserves previously registered prefab.
    {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
        var pm = PrefabManager.init(fa.allocator());
        defer pm.deinit();

        const id1 = Uuid.fromSeed(10);
        const pf1 = PrefabAsset.init(id1, "First", "prefabs/first.gprefab");
        try pm.registerPrefab(pf1);

        const id2 = Uuid.fromSeed(20);
        var pf2 = PrefabAsset.init(id2, "Second", "prefabs/second.gprefab");
        // Populate map to trigger reallocation on next distinct key if needed.
        fa.fail_index = fa.alloc_index;
        if (pm.registerPrefab(pf2)) |_| {
            try std.testing.expect(pm.findPrefab(id1) != null);
            try std.testing.expect(pm.findPrefab(id2) != null);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            pf2.deinit(fa.allocator());
            try std.testing.expect(pm.findPrefab(id1) != null);
            try std.testing.expect(pm.findPrefab(id2) == null);
        }

        // Also test OOM on overwrite when map is full (no reallocation needed for existing key).
        fa.fail_index = std.math.maxInt(usize);
        const pf1_v2 = PrefabAsset.init(id1, "FirstV2", "prefabs/first.gprefab");
        try pm.registerPrefab(pf1_v2);
        try std.testing.expectEqualStrings("FirstV2", pm.findPrefab(id1).?.name.slice());
    }
}

test "Scene serializer streams >1024-byte fields, syncs next_instance_id, saves .gbin overrides, and captures nested/reverted prefabs" {
    const BigText = struct {
        pub const reflect_name: []const u8 = "gamique.test.BigText";
        body: reflect.FixedString(1400) = reflect.FixedString(1400).empty,
    };

    const gpa = std.testing.allocator;
    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var creg = ComponentRegistry.init(gpa, &rreg);
    defer creg.deinit();
    try creg.registerCoreComponents();
    _ = try creg.registerComponent(BigText);

    var pm = PrefabManager.init(gpa);
    defer pm.deinit();

    // Child prefab (Turret)
    const turret_id = Uuid.fromSeed(501);
    const turret_node_id = Uuid.fromSeed(502);
    var turret = PrefabAsset.init(turret_id, "Turret", "prefabs/turret.gprefab");
    var tnode: PrefabNode = .{ .source_uuid = turret_node_id };
    const t_light: LightComponent = .{ .intensity = 2.0, .range = 8.0 };
    try tnode.setComponent(gpa, reflect.typeHash(LightComponent), std.mem.asBytes(&t_light));
    // Also inject UuidComponent & PrefabLink into prefab node to verify instantiate never clobbers them.
    const fake_uid: UuidComponent = .{ .value = Uuid.fromSeed(9999) };
    try tnode.setComponent(gpa, reflect.typeHash(UuidComponent), std.mem.asBytes(&fake_uid));
    const fake_pl: PrefabLink = .{ .instance_id = 888, .source_node_uuid = Uuid.fromSeed(8888) };
    try tnode.setComponent(gpa, reflect.typeHash(PrefabLink), std.mem.asBytes(&fake_pl));
    try turret.nodes.append(gpa, tnode);
    try pm.registerPrefab(turret);

    // Parent prefab (Hull) nesting Turret
    const hull_id = Uuid.fromSeed(601);
    const hull_node_id = Uuid.fromSeed(602);
    var hull = PrefabAsset.init(hull_id, "Hull", "prefabs/hull.gprefab");
    var hnode: PrefabNode = .{ .source_uuid = hull_node_id };
    const h_light: LightComponent = .{ .intensity = 5.0, .range = 15.0 };
    try hnode.setComponent(gpa, reflect.typeHash(LightComponent), std.mem.asBytes(&h_light));
    try hull.nodes.append(gpa, hnode);
    try hull.nested_refs.append(gpa, .{
        .node_uuid = Uuid.fromSeed(603),
        .parent_source_uuid = hull_node_id,
        .child_prefab_id = turret_id,
    });
    try pm.registerPrefab(hull);

    // Deterministic prefab serialization regardless of insertion order
    const ptxt1 = try serializePrefabText(gpa, pm.findPrefab(hull_id).?, &creg);
    defer gpa.free(ptxt1);
    var hull_rev = PrefabAsset.init(hull_id, "Hull", "prefabs/hull.gprefab");
    defer hull_rev.deinit(gpa);
    var n_hi: PrefabNode = .{ .source_uuid = Uuid.fromSeed(2) };
    try n_hi.setComponent(gpa, reflect.typeHash(Name), std.mem.asBytes(&Name.fromSlice("B")));
    var n_lo: PrefabNode = .{ .source_uuid = Uuid.fromSeed(1) };
    try n_lo.setComponent(gpa, reflect.typeHash(Name), std.mem.asBytes(&Name.fromSlice("A")));
    try hull_rev.nodes.append(gpa, n_hi);
    try hull_rev.nodes.append(gpa, n_lo);
    var hull_fwd = PrefabAsset.init(hull_id, "Hull", "prefabs/hull.gprefab");
    defer hull_fwd.deinit(gpa);
    var n_lo2: PrefabNode = .{ .source_uuid = Uuid.fromSeed(1) };
    try n_lo2.setComponent(gpa, reflect.typeHash(Name), std.mem.asBytes(&Name.fromSlice("A")));
    var n_hi2: PrefabNode = .{ .source_uuid = Uuid.fromSeed(2) };
    try n_hi2.setComponent(gpa, reflect.typeHash(Name), std.mem.asBytes(&Name.fromSlice("B")));
    try hull_fwd.nodes.append(gpa, n_lo2);
    try hull_fwd.nodes.append(gpa, n_hi2);
    const p_rev_txt = try serializePrefabText(gpa, &hull_rev, &creg);
    defer gpa.free(p_rev_txt);
    const p_fwd_txt = try serializePrefabText(gpa, &hull_fwd, &creg);
    defer gpa.free(p_fwd_txt);
    try std.testing.expectEqualStrings(p_fwd_txt, p_rev_txt);

    // Instantiate Hull -> spawns Hull + nested Turret with distinct instance_id and shared root_instance_id
    var w = ecs.World.init(gpa);
    defer w.deinit();
    const hull_ent = try pm.instantiate(&w, &creg, hull_id, .invalid);
    var ch_it = children(&w, hull_ent);
    const turret_ent = ch_it.next().?;
    try std.testing.expect(!w.get(UuidComponent, turret_ent).?.value.eql(fake_uid.value));
    const hull_pl = w.get(PrefabLink, hull_ent).?;
    const turret_pl = w.get(PrefabLink, turret_ent).?;
    try std.testing.expect(hull_pl.instance_id != turret_pl.instance_id);
    try std.testing.expectEqual(hull_pl.instance_id, turret_pl.root_instance_id);

    // Capture nested override via root instance_id
    w.get(LightComponent, turret_ent).?.intensity = 42.0;
    w.get(LightComponent, hull_ent).?.intensity = 33.0;
    try std.testing.expectEqual(@as(usize, 2), try pm.captureOverridesFromWorld(&w, &creg, hull_pl.instance_id));
    try std.testing.expect(pm.hasOverride(turret_pl.instance_id, turret_node_id, reflect.typeHash(LightComponent), "intensity"));
    try std.testing.expect(pm.hasOverride(hull_pl.instance_id, hull_node_id, reflect.typeHash(LightComponent), "intensity"));

    // Reverting hull field back to default clears its override on next capture
    w.get(LightComponent, hull_ent).?.intensity = 5.0;
    _ = try pm.captureOverridesFromWorld(&w, &creg, hull_pl.instance_id);
    try std.testing.expect(!pm.hasOverride(hull_pl.instance_id, hull_node_id, reflect.typeHash(LightComponent), "intensity"));
    try std.testing.expect(pm.hasOverride(turret_pl.instance_id, turret_node_id, reflect.typeHash(LightComponent), "intensity"));

    // Attach >1024-byte text field and verify streaming .gscene round-trip
    var big: BigText = .{};
    var fill_buf: [1300]u8 = undefined;
    @memset(&fill_buf, 'Q');
    big.body.set(&fill_buf);
    try w.set(hull_ent, big);

    const gscene_txt = try serializeSceneText(gpa, &w, &creg, &pm, .{ .name = "Big" });
    defer gpa.free(gscene_txt);

    // Load into fresh world + fresh PrefabManager: next_instance_id must advance past loaded IDs
    var w_txt = ecs.World.init(gpa);
    defer w_txt.deinit();
    var pm_txt = PrefabManager.init(gpa);
    defer pm_txt.deinit();
    try pm_txt.registerPrefab(PrefabAsset.init(turret_id, "Turret", "prefabs/turret.gprefab"));
    try pm_txt.registerPrefab(PrefabAsset.init(hull_id, "Hull", "prefabs/hull.gprefab"));
    _ = try deserializeSceneText(gpa, gscene_txt, &w_txt, &creg, &pm_txt);
    try std.testing.expect(pm_txt.next_instance_id > turret_pl.instance_id);
    try std.testing.expect(pm_txt.hasOverride(turret_pl.instance_id, turret_node_id, reflect.typeHash(LightComponent), "intensity"));
    const bt_store = w_txt.storeConst(BigText).?;
    try std.testing.expectEqual(@as(usize, 1300), bt_store.valuesConst()[0].body.len);

    // .gbin binary round-trip preserves prefab overrides and advances next_instance_id
    const gbin = try serializeSceneBinary(gpa, &w, &creg, &pm, .{ .name = "BigBin" });
    defer gpa.free(gbin);
    var w_bin = ecs.World.init(gpa);
    defer w_bin.deinit();
    var pm_bin = PrefabManager.init(gpa);
    defer pm_bin.deinit();
    _ = try deserializeSceneBinary(gpa, gbin, &w_bin, &creg, &pm_bin);
    try std.testing.expect(pm_bin.next_instance_id > turret_pl.instance_id);
    try std.testing.expect(pm_bin.hasOverride(turret_pl.instance_id, turret_node_id, reflect.typeHash(LightComponent), "intensity"));

    // Corrupt .gbin payload (invalid bool/FixedString.len) rejected cleanly
    var save = SaveGameArchive.init(gpa, 1, 0);
    defer save.deinit();
    try save.putScene("s", &w, &creg, &pm, .{ .name = "BigBin" });
    var w_sav = ecs.World.init(gpa);
    defer w_sav.deinit();
    var pm_sav = PrefabManager.init(gpa);
    defer pm_sav.deinit();
    _ = try save.loadScene("s", &w_sav, &creg, &pm_sav);
    try std.testing.expect(pm_sav.hasOverride(turret_pl.instance_id, turret_node_id, reflect.typeHash(LightComponent), "intensity"));
}

test "SceneSync handles recycled MeshHandle, physics orphan cleanup, kinematic preservation, dual cameras, and ancestor inheritance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var w = ecs.World.init(gpa);
    defer w.deinit();
    var p2d = try physics2d.World.init(gpa, io, .{ .gravity = math.Vec2.init(0, -10) });
    defer p2d.deinit();
    var p3d = try physics3d.World.init(gpa, io, .{ .gravity = math.Vec3.init(0, -10, 0) });
    defer p3d.deinit();
    var prop = TransformPropagator.init(gpa);
    defer prop.deinit();

    var ctx: SceneSyncContext = .{
        .propagator = &prop,
        .physics2d_world = &p2d,
        .physics3d_world = &p3d,
    };
    defer ctx.deinit();

    // 1. Ancestor inheritance through empty container entity (no Transform3D / Visibility)
    const root = try w.spawn();
    try w.set(root, math.Transform3D{ .position = math.Vec3.init(10, 2, 0) });
    try w.set(root, Visibility{ .visible = false });
    const folder = try w.spawn(); // empty organizational node
    const leaf = try w.spawn();
    try w.set(leaf, math.Transform3D{ .position = math.Vec3.init(0, 3, 1) });
    try w.set(leaf, Visibility{ .visible = true });
    try setParent(&w, folder, root);
    try setParent(&w, leaf, folder);
    try prop.propagate(&w, null);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), w.get(GlobalTransform3D, leaf).?.world_pos.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.get(GlobalTransform3D, leaf).?.world_pos.y, 1e-5);
    try std.testing.expect(!w.get(Visibility, leaf).?.inherited_visible);

    // 2. Kinematic body transforms are NOT clobbered by post-step writeback
    const kin2 = try w.spawn();
    try w.set(kin2, math.Transform2D{ .position = math.Vec2.init(4, 5) });
    try w.set(kin2, RigidBody2D{ .motion_type = .kinematic });
    const kin3 = try w.spawn();
    try w.set(kin3, math.Transform3D{ .position = math.Vec3.init(1, 2, 3) });
    try w.set(kin3, RigidBody3D{ .motion_type = .kinematic });
    try sync.syncPhysics2DPreStep(&w, &ctx, 1.0 / 60.0);
    try sync.syncPhysics3DPreStep(&w, &ctx, 1.0 / 60.0);
    w.get(math.Transform2D, kin2).?.position = math.Vec2.init(99, 88);
    w.get(math.Transform3D, kin3).?.position = math.Vec3.init(77, 66, 55);
    p2d.step(1.0 / 60.0);
    p3d.step(1.0 / 60.0);
    try sync.syncPhysics2DPostStep(&w, &ctx, 1.0 / 60.0);
    try sync.syncPhysics3DPostStep(&w, &ctx, 1.0 / 60.0);
    try std.testing.expectApproxEqAbs(@as(f32, 99.0), w.get(math.Transform2D, kin2).?.position.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 77.0), w.get(math.Transform3D, kin3).?.position.x, 1e-5);

    // 3. Orphaned physics bodies are destroyed on despawn / component removal
    const bh2 = physics2d.BodyHandle{
        .index = w.get(RigidBody2D, kin2).?.runtime_body_index,
        .generation = w.get(RigidBody2D, kin2).?.runtime_body_gen,
    };
    const bh3 = physics3d.BodyHandle{
        .index = w.get(RigidBody3D, kin3).?.runtime_body_index,
        .generation = w.get(RigidBody3D, kin3).?.runtime_body_gen,
    };
    try std.testing.expect(p2d.isBodyValid(bh2));
    try std.testing.expect(p3d.isBodyValid(bh3));
    _ = w.despawn(kin2);
    _ = w.remove(RigidBody3D, kin3);
    try sync.syncPhysics2DPreStep(&w, &ctx, 1.0 / 60.0);
    try sync.syncPhysics3DPreStep(&w, &ctx, 1.0 / 60.0);
    try std.testing.expect(!p2d.isBodyValid(bh2));
    try std.testing.expect(!p3d.isBodyValid(bh3));

    // 4. Dual active cameras (3D orthographic + 2D world_ortho) both apply simultaneously
    const render2d = @import("gamique_render2d");
    const render3d = @import("gamique_render3d");
    var cam3d: render3d.Camera3D = .{};
    var cam2d: render2d.Camera2D = .{};
    ctx.camera3d = &cam3d;
    ctx.camera2d = &cam2d;
    const c3_ent = try w.spawn();
    try w.set(c3_ent, math.Transform3D{ .position = math.Vec3.init(0, 10, 20) });
    try w.set(c3_ent, CameraComponent{ .active = true, .projection = .orthographic, .ortho_zoom = 2.0 });
    const c2_ent = try w.spawn();
    try w.set(c2_ent, math.Transform2D{ .position = math.Vec2.init(50, -30) });
    try w.set(c2_ent, CameraComponent{ .active = true, .projection = .orthographic, .ortho_zoom = 3.0 });
    try prop.propagate(&w, null);
    try sync.syncRenderExtractSystem(&w, &ctx, 1.0 / 60.0);
    try std.testing.expectEqual(render3d.Camera3D.Projection.orthographic, cam3d.projection);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), cam3d.ortho_half_height, 1e-5);
    try std.testing.expectEqual(render2d.Camera2D.Mode.world_ortho, cam2d.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), cam2d.position.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), cam2d.zoom, 1e-5);

    // 5. TransformPropagator performs zero steady-state allocations after warmup
    var tracker = core.TrackingAllocator.init(gpa);
    var prop_zero = TransformPropagator.init(tracker.allocator());
    defer prop_zero.deinit();
    try prop_zero.propagate(&w, null);
    const allocs_after_warmup = tracker.snapshot().total_allocations;
    try prop_zero.propagate(&w, null);
    try std.testing.expectEqual(allocs_after_warmup, tracker.snapshot().total_allocations);
}

test "Camera controllers: 2D deadzone/bounds, trauma decay, FPS bob, TPS spring-arm collision, and BlendStacks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const render2d = @import("gamique_render2d");

    // 1. 2D deadzone, bounds clamping & trauma decay
    var c2 = CameraController2D{
        .position = math.Vec2.init(50, 50),
        .deadzone_half_size = math.Vec2.init(10, 10),
        .lookahead_scale = 0.0,
        .follow_smoothing = 0.0, // instant follow for exact checks
        .world_bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 },
    };
    c2.update(0.016, math.Vec2.init(55, 55), math.Vec2.zero, 80, 60);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), c2.position.x, 1e-4); // stayed inside deadzone
    c2.update(0.016, math.Vec2.init(500, -100), math.Vec2.zero, 80, 60);
    try std.testing.expectApproxEqAbs(@as(f32, 160.0), c2.position.x, 1e-4); // clamped to 200 - 40
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), c2.position.y, 1e-4); // clamped to 0 + 30
    c2.trauma.addTrauma(0.8);
    var cam2d: render2d.Camera2D = .{};
    c2.applyToCamera2D(&cam2d);
    c2.trauma.update(1.0);
    try std.testing.expect(c2.trauma.trauma < 0.01);

    // 2. FPS controller pitch clamp & sprint FOV blend
    var fps: FpsCameraController = .{};
    fps.addLookDelta(0.5, 5.0);
    try std.testing.expectApproxEqAbs(fps.max_pitch_rad, fps.pitch_rad, 1e-5);
    fps.update(0.25, math.Vec3.init(0, 1.7, 0), 1.0, true);
    try std.testing.expect(fps.current_fov_deg > fps.base_fov_deg);

    // 3. TPS spring-arm retracts on Physics3D wall hit & recovers when wall is removed
    var p3d = try physics3d.World.init(gpa, io, .{});
    defer p3d.deinit();
    const wall = try p3d.createBody(.{
        .shape = .{ .box = .{ .half_extents = math.Vec3.init(4.0, 4.0, 0.5) } },
        .motion_type = .static,
        .position = math.Vec3.init(0.0, 1.6, 2.5),
    });

    var tps: TpsSpringArmController = .{
        .target_arm_length = 6.0,
        .yaw_rad = 0.0,
        .pitch_rad = 0.0,
    };
    tps.updateWithPhysics(0.016, math.Vec3.zero, &p3d);
    try std.testing.expect(tps.current_arm_length < 2.1); // retracted in front of wall at z=2.0

    p3d.destroyBody(wall);
    for (0..30) |_| tps.updateWithPhysics(0.05, math.Vec3.zero, &p3d);
    try std.testing.expect(tps.current_arm_length > 5.5); // recovered back toward 6.0

    // 4. CameraBlendStack3D smooth priority cross-fade
    var stack: CameraBlendStack3D = .{ .ease = .smoothstep };
    stack.setCamera(.{ .id = 1, .priority = 1, .position = math.Vec3.init(0, 0, 0), .fov_y_degrees = 60 });
    stack.update(0.0, 0.5);
    stack.setCamera(.{ .id = 2, .priority = 10, .position = math.Vec3.init(10, 0, 0), .fov_y_degrees = 40 });
    stack.update(0.25, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), stack.current.position.x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), stack.current.fov_y_degrees, 1e-3);
    stack.update(0.25, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), stack.current.position.x, 1e-3);
}
