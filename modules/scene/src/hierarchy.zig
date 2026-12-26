//! Intrusive O(1) sibling-list hierarchy (`Parent`, `HierarchyLink`) and parallel
//! depth-sorted `GlobalTransform2D/3D` & `Visibility` propagation via `JobSystem`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");
const reflect = @import("gamique_reflect");

pub const Parent = struct {
    pub const reflect_name: []const u8 = "gamique.scene.Parent";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Hierarchy";
    pub const reflect_meta = .{
        .entity = reflect.FieldMeta{
            .semantic = .entity_ref,
            .tooltip = "Parent entity handle in the scene hierarchy",
        },
    };

    entity: ecs.Entity = .invalid,
};

pub const HierarchyLink = struct {
    pub const reflect_name: []const u8 = "gamique.scene.HierarchyLink";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Hierarchy";
    pub const reflect_meta = .{
        .first_child = reflect.FieldMeta{ .transient = true },
        .last_child = reflect.FieldMeta{ .transient = true },
        .prev_sibling = reflect.FieldMeta{ .transient = true },
        .next_sibling = reflect.FieldMeta{ .transient = true },
        .depth = reflect.FieldMeta{ .transient = true },
        .child_count = reflect.FieldMeta{ .transient = true },
    };

    first_child: ecs.Entity = .invalid,
    last_child: ecs.Entity = .invalid,
    prev_sibling: ecs.Entity = .invalid,
    next_sibling: ecs.Entity = .invalid,
    depth: u16 = 0,
    child_count: u32 = 0,
};

pub const GlobalTransform2D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.GlobalTransform2D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Transform";
    pub const reflect_meta = .{
        .world_pos = reflect.FieldMeta{ .transient = true },
        .world_rot = reflect.FieldMeta{ .transient = true },
        .world_scale = reflect.FieldMeta{ .transient = true },
        .matrix = reflect.FieldMeta{ .transient = true },
    };

    world_pos: math.Vec2 = math.Vec2.zero,
    world_rot: f32 = 0.0,
    world_scale: math.Vec2 = math.Vec2.one,
    matrix: math.Mat4 = math.Mat4.identity,

    pub fn fromLocal(local: math.Transform2D) GlobalTransform2D {
        return .{
            .world_pos = local.position,
            .world_rot = local.rotation,
            .world_scale = local.scale,
            .matrix = local.toMat4(0.0),
        };
    }

    pub fn compose(parent: GlobalTransform2D, local: math.Transform2D) GlobalTransform2D {
        const c = @cos(parent.world_rot);
        const s = @sin(parent.world_rot);
        const sx = local.position.x * parent.world_scale.x;
        const sy = local.position.y * parent.world_scale.y;
        const wp = math.Vec2.init(
            parent.world_pos.x + (c * sx - s * sy),
            parent.world_pos.y + (s * sx + c * sy),
        );
        const wr = parent.world_rot + local.rotation;
        const ws = math.Vec2.init(parent.world_scale.x * local.scale.x, parent.world_scale.y * local.scale.y);
        const t: math.Transform2D = .{ .position = wp, .rotation = wr, .scale = ws };
        return .{
            .world_pos = wp,
            .world_rot = wr,
            .world_scale = ws,
            .matrix = t.toMat4(0.0),
        };
    }
};

pub const GlobalTransform3D = struct {
    pub const reflect_name: []const u8 = "gamique.scene.GlobalTransform3D";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Transform";
    pub const reflect_meta = .{
        .world_pos = reflect.FieldMeta{ .transient = true },
        .world_rot = reflect.FieldMeta{ .transient = true },
        .world_scale = reflect.FieldMeta{ .transient = true },
        .matrix = reflect.FieldMeta{ .transient = true },
    };

    world_pos: math.Vec3 = math.Vec3.zero,
    world_rot: math.Quat = math.Quat.identity,
    world_scale: math.Vec3 = math.Vec3.one,
    matrix: math.Mat4 = math.Mat4.identity,

    pub fn fromLocal(local: math.Transform3D) GlobalTransform3D {
        return .{
            .world_pos = local.position,
            .world_rot = local.rotation,
            .world_scale = local.scale,
            .matrix = local.toMat4(),
        };
    }

    pub fn compose(parent: GlobalTransform3D, local: math.Transform3D) GlobalTransform3D {
        const scaled = math.Vec3.init(
            local.position.x * parent.world_scale.x,
            local.position.y * parent.world_scale.y,
            local.position.z * parent.world_scale.z,
        );
        const rotated = parent.world_rot.rotateVec3(scaled);
        const wp = parent.world_pos.add(rotated);
        const wr = parent.world_rot.mul(local.rotation).normalize();
        const ws = math.Vec3.init(
            parent.world_scale.x * local.scale.x,
            parent.world_scale.y * local.scale.y,
            parent.world_scale.z * local.scale.z,
        );
        return .{
            .world_pos = wp,
            .world_rot = wr,
            .world_scale = ws,
            .matrix = math.Mat4.fromTRS(wp, wr, ws),
        };
    }
};

pub const Visibility = struct {
    pub const reflect_name: []const u8 = "gamique.scene.Visibility";
    pub const reflect_version: u32 = 1;
    pub const reflect_category: []const u8 = "Rendering";
    pub const reflect_meta = .{
        .visible = reflect.FieldMeta{ .tooltip = "Local visibility flag" },
        .inherited_visible = reflect.FieldMeta{ .transient = true, .read_only = true },
    };

    visible: bool = true,
    inherited_visible: bool = true,
};

pub const ChildIterator = struct {
    world: *const ecs.World,
    next_entity: ecs.Entity,

    pub fn next(self: *ChildIterator) ?ecs.Entity {
        if (!self.next_entity.isValid() or !self.world.isAlive(self.next_entity)) return null;
        const curr = self.next_entity;
        if (self.world.storeConst(HierarchyLink)) |store| {
            if (store.getConst(curr)) |link| {
                self.next_entity = link.next_sibling;
            } else {
                self.next_entity = .invalid;
            }
        } else {
            self.next_entity = .invalid;
        }
        return curr;
    }
};

pub fn children(world: *const ecs.World, parent: ecs.Entity) ChildIterator {
    if (world.storeConst(HierarchyLink)) |store| {
        if (store.getConst(parent)) |link| {
            return .{ .world = world, .next_entity = link.first_child };
        }
    }
    return .{ .world = world, .next_entity = .invalid };
}

pub fn getParent(world: *const ecs.World, entity: ecs.Entity) ecs.Entity {
    if (world.storeConst(Parent)) |store| {
        if (store.getConst(entity)) |p| {
            return p.entity;
        }
    }
    return .invalid;
}

pub fn getDepth(world: *const ecs.World, entity: ecs.Entity) u16 {
    if (world.storeConst(HierarchyLink)) |store| {
        if (store.getConst(entity)) |link| {
            return link.depth;
        }
    }
    return 0;
}

/// Checks whether `ancestor` appears anywhere in `descendant`'s parent chain.
/// Uses Floyd's tortoise-and-hare cycle detection so chains deeper than 4096 work
/// safely and corrupted cycles always terminate.
pub fn isAncestor(world: *const ecs.World, ancestor: ecs.Entity, descendant: ecs.Entity) bool {
    if (!ancestor.isValid() or !descendant.isValid()) return false;
    var slow = getParent(world, descendant);
    var fast = if (slow.isValid()) getParent(world, slow) else ecs.Entity.invalid;
    while (slow.isValid()) {
        if (slow.eql(ancestor)) return true;
        if (fast.eql(ancestor)) return true;
        if (fast.isValid() and slow.eql(fast)) return false;
        slow = getParent(world, slow);
        if (fast.isValid()) {
            const f1 = getParent(world, fast);
            if (f1.eql(ancestor)) return true;
            fast = if (f1.isValid()) getParent(world, f1) else ecs.Entity.invalid;
        }
    }
    return false;
}

fn ensureLink(world: *ecs.World, entity: ecs.Entity) !*HierarchyLink {
    if (world.get(HierarchyLink, entity)) |l| return l;
    try world.set(entity, HierarchyLink{});
    return world.get(HierarchyLink, entity).?;
}

/// Detaches `child` from its current parent in O(1) time without despawning.
pub fn detachParent(world: *ecs.World, child: ecs.Entity) !void {
    if (!world.isAlive(child)) return error.StaleEntity;
    const p_comp = world.get(Parent, child) orelse return;
    const old_parent = p_comp.entity;
    if (!old_parent.isValid()) {
        _ = world.remove(Parent, child);
        return;
    }

    const child_link = world.get(HierarchyLink, child);
    const prev_sib: ecs.Entity = if (child_link) |cl| cl.prev_sibling else .invalid;
    const next_sib: ecs.Entity = if (child_link) |cl| cl.next_sibling else .invalid;

    if (prev_sib.isValid()) {
        if (world.get(HierarchyLink, prev_sib)) |pl| pl.next_sibling = next_sib;
    }
    if (next_sib.isValid()) {
        if (world.get(HierarchyLink, next_sib)) |nl| nl.prev_sibling = prev_sib;
    }
    if (world.isAlive(old_parent)) {
        if (world.get(HierarchyLink, old_parent)) |parent_link| {
            if (parent_link.first_child.eql(child)) parent_link.first_child = next_sib;
            if (parent_link.last_child.eql(child)) parent_link.last_child = prev_sib;
            if (parent_link.child_count > 0) parent_link.child_count -= 1;
        }
    }
    if (child_link) |cl| {
        cl.prev_sibling = .invalid;
        cl.next_sibling = .invalid;
    }
    _ = world.remove(Parent, child);
    updateSubtreeDepth(world, child, 0);
}

/// Iterative zero-allocation subtree depth update safe for arbitrarily deep hierarchies.
fn updateSubtreeDepth(world: *ecs.World, root: ecs.Entity, root_depth: u16) void {
    const max_steps = world.generations.items.len + 1;
    var cur = root;
    var cur_depth = root_depth;
    var steps: usize = 0;
    while (cur.isValid() and world.isAlive(cur) and steps < max_steps) : (steps += 1) {
        const link = world.get(HierarchyLink, cur) orelse return;
        link.depth = cur_depth;

        // Descend to first living child if present.
        if (link.first_child.isValid() and world.isAlive(link.first_child)) {
            cur = link.first_child;
            cur_depth = cur_depth +| 1;
            continue;
        }

        // Otherwise climb until finding a node with a next sibling (or back at `root`).
        while (!cur.eql(root) and steps < max_steps) {
            const cur_link = world.get(HierarchyLink, cur) orelse return;
            if (cur_link.next_sibling.isValid() and world.isAlive(cur_link.next_sibling)) {
                cur = cur_link.next_sibling;
                break;
            }
            const p = getParent(world, cur);
            if (!p.isValid() or !world.isAlive(p)) return;
            cur = p;
            cur_depth = cur_depth -| 1;
            steps += 1;
        }
        if (cur.eql(root)) return;
    }
}

/// Attaches `child` as the last child of `parent` in O(1) time (with cycle detection).
/// Passing `parent == .invalid` detaches `child` to root level.
pub fn setParent(world: *ecs.World, child: ecs.Entity, parent: ecs.Entity) !void {
    if (!world.isAlive(child)) return error.StaleEntity;
    if (!parent.isValid()) {
        try detachParent(world, child);
        return;
    }
    if (!world.isAlive(parent)) return error.StaleEntity;
    if (child.eql(parent)) return error.CyclicHierarchy;
    if (isAncestor(world, child, parent)) return error.CyclicHierarchy;

    const current_parent = getParent(world, child);
    if (current_parent.eql(parent)) return;

    // Perform all fallible component insertions before mutating any intrusive links.
    _ = try ensureLink(world, parent);
    _ = try ensureLink(world, child);
    if (world.get(Parent, child) == null) {
        try world.set(child, Parent{ .entity = .invalid });
    }

    // Infallibly unlink child from its previous parent (if any).
    if (current_parent.isValid()) {
        const c_old = world.get(HierarchyLink, child).?;
        const prev_sib = c_old.prev_sibling;
        const next_sib = c_old.next_sibling;
        if (prev_sib.isValid()) {
            if (world.get(HierarchyLink, prev_sib)) |pl| pl.next_sibling = next_sib;
        }
        if (next_sib.isValid()) {
            if (world.get(HierarchyLink, next_sib)) |nl| nl.prev_sibling = prev_sib;
        }
        if (world.isAlive(current_parent)) {
            if (world.get(HierarchyLink, current_parent)) |old_pl| {
                if (old_pl.first_child.eql(child)) old_pl.first_child = next_sib;
                if (old_pl.last_child.eql(child)) old_pl.last_child = prev_sib;
                if (old_pl.child_count > 0) old_pl.child_count -= 1;
            }
        }
        c_old.prev_sibling = .invalid;
        c_old.next_sibling = .invalid;
    }

    const p_link = world.get(HierarchyLink, parent).?;
    const c_link = world.get(HierarchyLink, child).?;
    const parent_depth = p_link.depth;
    const old_last = p_link.last_child;

    c_link.prev_sibling = old_last;
    c_link.next_sibling = .invalid;

    if (old_last.isValid()) {
        if (world.get(HierarchyLink, old_last)) |ol| ol.next_sibling = child;
    } else {
        p_link.first_child = child;
    }
    p_link.last_child = child;
    p_link.child_count += 1;

    world.get(Parent, child).?.entity = parent;
    updateSubtreeDepth(world, child, parent_depth +| 1);
}

/// Despawns `root` and all descendants safely without leaving dangling sibling pointers.
pub fn despawnRecursive(world: *ecs.World, gpa: Allocator, root: ecs.Entity) !void {
    if (!world.isAlive(root)) return;
    try detachParent(world, root);

    var stack: std.ArrayList(ecs.Entity) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, root);

    while (stack.pop()) |ent| {
        if (!world.isAlive(ent)) continue;
        var it = children(world, ent);
        while (it.next()) |ch| {
            try stack.append(gpa, ch);
        }
        _ = world.despawn(ent);
    }
}

pub fn findAncestorGlobalTransform2D(world: *const ecs.World, entity: ecs.Entity) ?GlobalTransform2D {
    var cur = getParent(world, entity);
    var guard: usize = 0;
    while (cur.isValid() and world.isAlive(cur) and guard < 4096) : (guard += 1) {
        if (world.storeConst(GlobalTransform2D)) |store| {
            if (store.getConst(cur)) |gt| return gt.*;
        }
        cur = getParent(world, cur);
    }
    return null;
}

pub fn findAncestorGlobalTransform3D(world: *const ecs.World, entity: ecs.Entity) ?GlobalTransform3D {
    var cur = getParent(world, entity);
    var guard: usize = 0;
    while (cur.isValid() and world.isAlive(cur) and guard < 4096) : (guard += 1) {
        if (world.storeConst(GlobalTransform3D)) |store| {
            if (store.getConst(cur)) |gt| return gt.*;
        }
        cur = getParent(world, cur);
    }
    return null;
}

pub fn findAncestorVisibility(world: *const ecs.World, entity: ecs.Entity) bool {
    var cur = getParent(world, entity);
    var guard: usize = 0;
    while (cur.isValid() and world.isAlive(cur) and guard < 4096) : (guard += 1) {
        if (world.storeConst(Visibility)) |store| {
            if (store.getConst(cur)) |v| return v.inherited_visible;
        }
        cur = getParent(world, cur);
    }
    return true;
}

/// Reusable depth-bucketed transform propagator supporting serial or `JobSystem` parallel execution.
pub const TransformPropagator = struct {
    gpa: Allocator,
    buckets: std.ArrayList(std.ArrayList(ecs.Entity)) = .empty,
    seen: std.AutoHashMapUnmanaged(ecs.Entity, void) = .empty,

    pub fn init(gpa: Allocator) TransformPropagator {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *TransformPropagator) void {
        for (self.buckets.items) |*b| b.deinit(self.gpa);
        self.buckets.deinit(self.gpa);
        self.seen.deinit(self.gpa);
    }

    fn ensureDepthBucket(self: *TransformPropagator, depth: usize) !*std.ArrayList(ecs.Entity) {
        while (self.buckets.items.len <= depth) {
            try self.buckets.append(self.gpa, .empty);
        }
        return &self.buckets.items[depth];
    }

    fn propagateEntity(world: *ecs.World, ent: ecs.Entity) void {
        if (world.storeConst(math.Transform2D)) |lt2_store| {
            if (lt2_store.getConst(ent)) |local2| {
                const gt2 = if (findAncestorGlobalTransform2D(world, ent)) |pgt|
                    GlobalTransform2D.compose(pgt, local2.*)
                else
                    GlobalTransform2D.fromLocal(local2.*);
                if (world.get(GlobalTransform2D, ent)) |dst| {
                    dst.* = gt2;
                }
            }
        }

        if (world.storeConst(math.Transform3D)) |lt3_store| {
            if (lt3_store.getConst(ent)) |local3| {
                const gt3 = if (findAncestorGlobalTransform3D(world, ent)) |pgt|
                    GlobalTransform3D.compose(pgt, local3.*)
                else
                    GlobalTransform3D.fromLocal(local3.*);
                if (world.get(GlobalTransform3D, ent)) |dst| {
                    dst.* = gt3;
                }
            }
        }

        if (world.get(Visibility, ent)) |vis| {
            const pvis = findAncestorVisibility(world, ent);
            vis.inherited_visible = pvis and vis.visible;
        }
    }

    pub fn propagate(self: *TransformPropagator, world: *ecs.World, jobs: ?*core.JobSystem) !void {
        for (self.buckets.items) |*b| b.clearRetainingCapacity();

        // Ensure GlobalTransform2D/3D slots exist for all entities that have local transforms
        // BEFORE parallel level passes execute (no structural mutations inside parallelFor!).
        if (world.storeConst(math.Transform2D)) |s2| {
            const ents = s2.entities();
            const vals = s2.valuesConst();
            _ = try world.ensureStore(GlobalTransform2D);
            for (ents, vals) |ent, lv| {
                if (!world.has(GlobalTransform2D, ent)) {
                    try world.set(ent, GlobalTransform2D.fromLocal(lv));
                }
            }
        }
        if (world.storeConst(math.Transform3D)) |s3| {
            const ents = s3.entities();
            const vals = s3.valuesConst();
            _ = try world.ensureStore(GlobalTransform3D);
            for (ents, vals) |ent, lv| {
                if (!world.has(GlobalTransform3D, ent)) {
                    try world.set(ent, GlobalTransform3D.fromLocal(lv));
                }
            }
        }

        var max_depth: usize = 0;
        self.seen.clearRetainingCapacity();

        if (world.storeConst(math.Transform3D)) |s3| {
            for (s3.entities()) |ent| {
                if (!world.isAlive(ent)) continue;
                const d: usize = getDepth(world, ent);
                if (d > max_depth) max_depth = d;
                const gop = try self.seen.getOrPut(self.gpa, ent);
                if (!gop.found_existing) {
                    const b = try self.ensureDepthBucket(d);
                    try b.append(self.gpa, ent);
                }
            }
        }
        if (world.storeConst(math.Transform2D)) |s2| {
            for (s2.entities()) |ent| {
                if (!world.isAlive(ent)) continue;
                const d: usize = getDepth(world, ent);
                if (d > max_depth) max_depth = d;
                const gop = try self.seen.getOrPut(self.gpa, ent);
                if (!gop.found_existing) {
                    const b = try self.ensureDepthBucket(d);
                    try b.append(self.gpa, ent);
                }
            }
        }
        if (world.storeConst(Visibility)) |sv| {
            for (sv.entities()) |ent| {
                if (!world.isAlive(ent)) continue;
                const d: usize = getDepth(world, ent);
                if (d > max_depth) max_depth = d;
                const gop = try self.seen.getOrPut(self.gpa, ent);
                if (!gop.found_existing) {
                    const b = try self.ensureDepthBucket(d);
                    try b.append(self.gpa, ent);
                }
            }
        }

        if (self.buckets.items.len == 0) return;
        const level_count = @min(max_depth + 1, self.buckets.items.len);

        const use_jobs = jobs != null and jobs.?.workerCount() > 0;
        for (0..level_count) |d| {
            const level = self.buckets.items[d].items;
            if (level.len == 0) continue;

            if (use_jobs and level.len >= 32) {
                const Ctx = struct {
                    world: *ecs.World,
                    entities: []const ecs.Entity,
                };
                var ctx: Ctx = .{ .world = world, .entities = level };
                try jobs.?.parallelFor(level.len, 64, &ctx, struct {
                    fn run(c: *Ctx, start: usize, end: usize) void {
                        for (start..end) |i| {
                            propagateEntity(c.world, c.entities[i]);
                        }
                    }
                }.run);
            } else {
                for (level) |ent| propagateEntity(world, ent);
            }
        }
    }
};

test "setParent preserves intrusive links under OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var world = ecs.World.init(failing.allocator());
    defer world.deinit();

    const p1 = try world.spawn();
    const c = try world.spawn();
    try setParent(&world, c, p1);
    try std.testing.expect(getParent(&world, c).eql(p1));
    try std.testing.expectEqual(@as(u32, 1), world.get(HierarchyLink, p1).?.child_count);

    // Fail the allocation needed to create HierarchyLink on a fresh target parent; c must remain attached to p1.
    var saw_oom = false;
    for (0..32) |_| {
        const fresh_p = try world.spawn();
        failing.fail_index = failing.alloc_index;
        const res = setParent(&world, c, fresh_p);
        failing.fail_index = std.math.maxInt(usize);
        if (res) |_| {
            try setParent(&world, c, p1);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(getParent(&world, c).eql(p1));
            try std.testing.expectEqual(@as(u32, 1), world.get(HierarchyLink, p1).?.child_count);
            try std.testing.expect(world.get(HierarchyLink, p1).?.first_child.eql(c));
            saw_oom = true;
            break;
        }
    }
    try std.testing.expect(saw_oom);
}

test "hierarchy handles 5000-deep chains iteratively without stack overflow or bypassing cycle detection" {
    const gpa = std.testing.allocator;
    var w = ecs.World.init(gpa);
    defer w.deinit();

    const first = try w.spawn();
    var prev = first;
    for (0..5000) |_| {
        const cur = try w.spawn();
        try setParent(&w, cur, prev);
        prev = cur;
    }
    try std.testing.expect(isAncestor(&w, first, prev));
    try std.testing.expectError(error.CyclicHierarchy, setParent(&w, first, prev));
    try detachParent(&w, first);
    try std.testing.expectEqual(@as(u16, 0), getDepth(&w, first));
}
