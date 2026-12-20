//! Core reflected scene components and ECS `ComponentRegistry` binding
//! `gamique_reflect` metadata directly onto `gamique_ecs` stores.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");
const uuid_mod = @import("uuid.zig");
const hierarchy = @import("hierarchy.zig");

pub const Uuid = uuid_mod.Uuid;
pub const NameStr = uuid_mod.NameStr;
pub const PathStr = uuid_mod.PathStr;

pub const UuidComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.UuidComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Identity";
    pub const reflect_meta = .{
        .value = reflect.FieldMeta{ .semantic = .uuid, .read_only = true },
    };

    value: Uuid = Uuid.nil,
};

pub const Name = struct {
    pub const reflect_name: []const u8 = "gamique.scene.Name";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Identity";

    value: NameStr = NameStr.empty,

    pub fn fromSlice(s: []const u8) Name {
        return .{ .value = NameStr.fromSlice(s) };
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.value.slice();
    }
};

pub const TagMask = struct {
    pub const reflect_name: []const u8 = "gamique.scene.TagMask";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Identity";
    pub const reflect_meta = .{
        .bits = reflect.FieldMeta{ .semantic = .bitmask },
    };

    bits: u64 = 0,
};

pub const LayerMask = struct {
    pub const reflect_name: []const u8 = "gamique.scene.LayerMask";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Identity";
    pub const reflect_meta = .{
        .bits = reflect.FieldMeta{ .semantic = .bitmask },
    };

    bits: u32 = 1,
};

pub const CameraProjection = enum(u8) {
    perspective = 0,
    orthographic = 1,
    pixel_perfect = 2,
    hd2d = 3,
};

pub const CameraComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.CameraComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Camera";
    pub const reflect_meta = .{
        .fov_deg = reflect.FieldMeta{ .range = .{ .min = 5.0, .max = 170.0, .step = 0.5 }, .tooltip = "Vertical field of view (degrees)" },
        .near = reflect.FieldMeta{ .range = .{ .min = 0.001, .max = 100.0 } },
        .far = reflect.FieldMeta{ .range = .{ .min = 1.0, .max = 100000.0 } },
    };

    active: bool = true,
    projection: CameraProjection = .perspective,
    fov_deg: f32 = 60.0,
    ortho_zoom: f32 = 1.0,
    near: f32 = 0.1,
    far: f32 = 500.0,
};

pub const MeshComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.MeshComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Rendering";
    pub const reflect_meta = .{
        .mesh_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "Mesh" },
        .material_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "Material" },
        .mesh_handle = reflect.FieldMeta{ .transient = true },
    };

    mesh_path: PathStr = PathStr.empty,
    material_path: PathStr = PathStr.empty,
    color: math.Color = math.Color.white,
    mesh_handle: u64 = 0,
    cast_shadows: bool = true,
};

pub const SpriteComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.SpriteComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Rendering";
    pub const reflect_meta = .{
        .texture_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "Texture" },
        .tint = reflect.FieldMeta{ .semantic = .color },
        .texture_handle = reflect.FieldMeta{ .transient = true },
    };

    texture_path: PathStr = PathStr.empty,
    size: math.Vec2 = math.Vec2.init(32.0, 32.0),
    tint: math.Color = math.Color.white,
    layer: i16 = 0,
    uv_min: math.Vec2 = math.Vec2.zero,
    uv_max: math.Vec2 = math.Vec2.one,
    flip_x: bool = false,
    flip_y: bool = false,
    texture_handle: u64 = 0,
};

pub const TilemapComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.TilemapComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Rendering";
    pub const reflect_meta = .{
        .tilemap_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "Tilemap" },
    };

    tilemap_path: PathStr = PathStr.empty,
    tile_size: f32 = 16.0,
    layer: i16 = 0,
    visible: bool = true,
};

pub const SceneLightKind = enum(u8) {
    directional = 0,
    point = 1,
    spot = 2,
};

pub const LightComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.LightComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Lighting";
    pub const reflect_meta = .{
        .color = reflect.FieldMeta{ .semantic = .color },
        .intensity = reflect.FieldMeta{ .range = .{ .min = 0.0, .max = 100.0, .step = 0.1 } },
        .range = reflect.FieldMeta{ .range = .{ .min = 0.1, .max = 500.0 } },
    };

    kind: SceneLightKind = .point,
    color: math.Color = math.Color.white,
    intensity: f32 = 5.0,
    range: f32 = 15.0,
    inner_cone_deg: f32 = 18.0,
    outer_cone_deg: f32 = 30.0,
    cast_shadows: bool = false,
};

pub const AudioSourceComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.AudioSourceComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Audio";
    pub const reflect_meta = .{
        .clip_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "AudioClip" },
        .gain = reflect.FieldMeta{ .range = .{ .min = 0.0, .max = 4.0, .step = 0.05 } },
        .pitch = reflect.FieldMeta{ .range = .{ .min = 0.1, .max = 4.0, .step = 0.05 } },
        .runtime_voice_index = reflect.FieldMeta{ .transient = true },
        .runtime_voice_gen = reflect.FieldMeta{ .transient = true },
    };

    clip_path: PathStr = PathStr.empty,
    gain: f32 = 1.0,
    pitch: f32 = 1.0,
    min_distance: f32 = 1.0,
    max_distance: f32 = 50.0,
    looping: bool = false,
    spatial_3d: bool = true,
    play_on_start: bool = false,
    runtime_voice_index: u32 = std.math.maxInt(u32),
    runtime_voice_gen: u32 = 0,
};

pub const AudioListenerComponent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.AudioListenerComponent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Audio";

    active: bool = true,
};

pub const BodyMotionKind = enum(u8) {
    static = 0,
    kinematic = 1,
    dynamic = 2,
};

pub const RigidBody2D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.RigidBody2D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Physics2D";
    pub const reflect_meta = .{
        .runtime_body_index = reflect.FieldMeta{ .transient = true },
        .runtime_body_gen = reflect.FieldMeta{ .transient = true },
    };

    motion_type: BodyMotionKind = .dynamic,
    gravity_scale: f32 = 1.0,
    linear_damping: f32 = 0.0,
    fixed_rotation: bool = false,
    runtime_body_index: u32 = std.math.maxInt(u32),
    runtime_body_gen: u32 = 0,
};

pub const Collider2DShape = enum(u8) {
    circle = 0,
    box = 1,
};

pub const Collider2D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.Collider2D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Physics2D";

    shape: Collider2DShape = .box,
    half_extents: math.Vec2 = math.Vec2.init(0.5, 0.5),
    radius: f32 = 0.5,
    friction: f32 = 0.5,
    restitution: f32 = 0.1,
    density: f32 = 1.0,
    is_sensor: bool = false,
};

pub const RigidBody3D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.RigidBody3D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Physics3D";
    pub const reflect_meta = .{
        .runtime_body_index = reflect.FieldMeta{ .transient = true },
        .runtime_body_gen = reflect.FieldMeta{ .transient = true },
    };

    motion_type: BodyMotionKind = .dynamic,
    gravity_factor: f32 = 1.0,
    linear_damping: f32 = 0.05,
    angular_damping: f32 = 0.05,
    mass_override: f32 = 0.0,
    runtime_body_index: u32 = std.math.maxInt(u32),
    runtime_body_gen: u32 = 0,
};

pub const Collider3DShape = enum(u8) {
    sphere = 0,
    box = 1,
    capsule = 2,
};

pub const Collider3D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.Collider3D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Physics3D";

    shape: Collider3DShape = .box,
    half_extents: math.Vec3 = math.Vec3.init(0.5, 0.5, 0.5),
    radius: f32 = 0.5,
    half_height: f32 = 0.5,
    friction: f32 = 0.5,
    restitution: f32 = 0.1,
};

pub const PrefabLink = struct {
    pub const reflect_name: []const u8 = "gamique.scene.PrefabLink";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Prefab";
    pub const reflect_meta = .{
        .prefab_path = reflect.FieldMeta{ .semantic = .asset_ref, .asset_type_name = "Prefab" },
        .prefab_id = reflect.FieldMeta{ .semantic = .uuid, .read_only = true },
        .source_node_uuid = reflect.FieldMeta{ .semantic = .uuid, .read_only = true },
    };

    prefab_path: PathStr = PathStr.empty,
    prefab_id: Uuid = Uuid.nil,
    instance_id: u64 = 0,
    root_instance_id: u64 = 0,
    source_node_uuid: Uuid = Uuid.nil,
};

pub const ComponentAdapter = struct {
    hash: reflect.TypeHash,
    name: []const u8,
    size: usize,
    alignment: usize,
    set_bytes_fn: *const fn (world: *ecs.World, entity: ecs.Entity, bytes: []const u8) anyerror!void,
    get_const_bytes_fn: *const fn (world: *const ecs.World, entity: ecs.Entity) ?[]const u8,
    get_mut_bytes_fn: *const fn (world: *ecs.World, entity: ecs.Entity) ?[]u8,
    has_fn: *const fn (world: *const ecs.World, entity: ecs.Entity) bool,
    remove_fn: *const fn (world: *ecs.World, entity: ecs.Entity) bool,
};

/// Couples a `reflect.TypeRegistry` with type-erased ECS component adapters for
/// scene serialization, prefab diffing/propagation, and editor inspection.
pub const ComponentRegistry = struct {
    gpa: Allocator,
    reflect_reg: *reflect.TypeRegistry,
    adapters: std.AutoHashMapUnmanaged(reflect.TypeHash, ComponentAdapter) = .empty,

    pub fn init(gpa: Allocator, reflect_reg: *reflect.TypeRegistry) ComponentRegistry {
        return .{ .gpa = gpa, .reflect_reg = reflect_reg };
    }

    pub fn deinit(self: *ComponentRegistry) void {
        self.adapters.deinit(self.gpa);
    }

    pub fn registerComponent(self: *ComponentRegistry, comptime T: type) !reflect.TypeHash {
        const th = try self.reflect_reg.register(T);
        const Thunks = struct {
            fn setBytes(world: *ecs.World, entity: ecs.Entity, bytes: []const u8) anyerror!void {
                if (bytes.len != @sizeOf(T)) return error.ComponentSizeMismatch;
                var val: T = undefined;
                if (@sizeOf(T) > 0) @memcpy(std.mem.asBytes(&val), bytes);
                try world.set(entity, val);
            }
            fn getConstBytes(world: *const ecs.World, entity: ecs.Entity) ?[]const u8 {
                if (!world.isAlive(entity)) return null;
                const s = world.storeConst(T) orelse return null;
                const ptr = s.getConst(entity) orelse return null;
                return std.mem.asBytes(ptr);
            }
            fn getMutBytes(world: *ecs.World, entity: ecs.Entity) ?[]u8 {
                const ptr = world.get(T, entity) orelse return null;
                return std.mem.asBytes(ptr);
            }
            fn hasComp(world: *const ecs.World, entity: ecs.Entity) bool {
                return world.has(T, entity);
            }
            fn removeComp(world: *ecs.World, entity: ecs.Entity) bool {
                return world.remove(T, entity);
            }
        };
        try self.adapters.put(self.gpa, th, .{
            .hash = th,
            .name = reflect.canonicalTypeName(T),
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .set_bytes_fn = Thunks.setBytes,
            .get_const_bytes_fn = Thunks.getConstBytes,
            .get_mut_bytes_fn = Thunks.getMutBytes,
            .has_fn = Thunks.hasComp,
            .remove_fn = Thunks.removeComp,
        });
        return th;
    }

    pub fn registerCoreComponents(self: *ComponentRegistry) !void {
        _ = try self.registerComponent(UuidComponent);
        _ = try self.registerComponent(Name);
        _ = try self.registerComponent(TagMask);
        _ = try self.registerComponent(LayerMask);
        _ = try self.registerComponent(hierarchy.Parent);
        _ = try self.registerComponent(hierarchy.HierarchyLink);
        _ = try self.registerComponent(hierarchy.Visibility);
        _ = try self.registerComponent(math.Transform2D);
        _ = try self.registerComponent(math.Transform3D);
        _ = try self.registerComponent(hierarchy.GlobalTransform2D);
        _ = try self.registerComponent(hierarchy.GlobalTransform3D);
        _ = try self.registerComponent(CameraComponent);
        _ = try self.registerComponent(MeshComponent);
        _ = try self.registerComponent(SpriteComponent);
        _ = try self.registerComponent(TilemapComponent);
        _ = try self.registerComponent(LightComponent);
        _ = try self.registerComponent(AudioSourceComponent);
        _ = try self.registerComponent(AudioListenerComponent);
        _ = try self.registerComponent(RigidBody2D);
        _ = try self.registerComponent(Collider2D);
        _ = try self.registerComponent(RigidBody3D);
        _ = try self.registerComponent(Collider3D);
        _ = try self.registerComponent(PrefabLink);
    }

    pub fn adapter(self: *const ComponentRegistry, th: reflect.TypeHash) ?*const ComponentAdapter {
        return self.adapters.getPtr(th);
    }

    pub fn adapterByName(self: *const ComponentRegistry, name: []const u8) ?*const ComponentAdapter {
        const desc = self.reflect_reg.findByName(name) orelse return null;
        return self.adapters.getPtr(desc.hash);
    }

    /// Returns all registered component adapters sorted deterministically by canonical name.
    pub fn listAdaptersSorted(self: *const ComponentRegistry, gpa: Allocator) ![]*const ComponentAdapter {
        const list = try gpa.alloc(*const ComponentAdapter, self.adapters.count());
        var i: usize = 0;
        var it = self.adapters.valueIterator();
        while (it.next()) |ptr| {
            list[i] = ptr;
            i += 1;
        }
        std.mem.sort(*const ComponentAdapter, list, {}, struct {
            fn lessThan(_: void, a: *const ComponentAdapter, b: *const ComponentAdapter) bool {
                const ord = std.mem.order(u8, a.name, b.name);
                if (ord != .eq) return ord == .lt;
                return a.hash.toU64() < b.hash.toU64();
            }
        }.lessThan);
        return list;
    }
};
