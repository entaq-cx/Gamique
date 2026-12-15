//! Directed acyclic dependency graph for assets.
//!
//! Tracks forward edges (`asset -> dependencies`) and reverse edges
//! (`dependency -> dependents`), rejects cycles on insertion, and computes
//! topological load orders and transitive dependent sets for hot-reloading.

const std = @import("std");
const Allocator = std.mem.Allocator;
const handle = @import("handle.zig");

pub const AssetId = handle.AssetId;

pub const DependencyGraph = struct {
    /// Forward edges: asset.toU64() -> list of dependency AssetIds
    forward: std.AutoHashMapUnmanaged(u64, std.ArrayList(AssetId)) = .{},
    /// Reverse edges: dep.toU64() -> list of dependent AssetIds
    reverse: std.AutoHashMapUnmanaged(u64, std.ArrayList(AssetId)) = .{},

    pub fn deinit(self: *DependencyGraph, gpa: Allocator) void {
        var fit = self.forward.valueIterator();
        while (fit.next()) |list| list.deinit(gpa);
        self.forward.deinit(gpa);

        var rit = self.reverse.valueIterator();
        while (rit.next()) |list| list.deinit(gpa);
        self.reverse.deinit(gpa);
    }

    pub fn dependenciesOf(self: *const DependencyGraph, asset: AssetId) []const AssetId {
        const list = self.forward.get(asset.toU64()) orelse return &.{};
        return list.items;
    }

    pub fn dependentsOf(self: *const DependencyGraph, dep: AssetId) []const AssetId {
        const list = self.reverse.get(dep.toU64()) orelse return &.{};
        return list.items;
    }

    /// Adds edge `asset -> dep` (meaning `asset` depends on `dep`).
    /// Rejects self-edges and cycles with `error.CyclicDependency`.
    pub fn addDependency(self: *DependencyGraph, gpa: Allocator, asset: AssetId, dep: AssetId) !void {
        if (!asset.isValid() or !dep.isValid()) return error.InvalidHandle;
        if (asset.eql(dep)) return error.CyclicDependency;

        // Avoid duplicate edge
        for (self.dependenciesOf(asset)) |existing| {
            if (existing.eql(dep)) return;
        }

        // Cycle check: if `asset` is reachable by following `dep -> ...` dependencies, adding `asset -> dep` forms a cycle.
        if (try self.isReachable(gpa, dep, asset)) {
            return error.CyclicDependency;
        }

        try appendUnique(gpa, &self.forward, asset.toU64(), dep);
        errdefer removeFromList(&self.forward, asset.toU64(), dep);
        try appendUnique(gpa, &self.reverse, dep.toU64(), asset);
    }

    /// Removes a single dependency edge `asset -> dep`.
    pub fn removeDependency(self: *DependencyGraph, asset: AssetId, dep: AssetId) void {
        removeFromList(&self.forward, asset.toU64(), dep);
        removeFromList(&self.reverse, dep.toU64(), asset);
    }

    /// Replaces all dependencies of `asset` with `deps`.
    /// Validates cycles and reserves all allocations before mutating so failure leaves prior state intact.
    pub fn setDependencies(self: *DependencyGraph, gpa: Allocator, asset: AssetId, deps: []const AssetId) !void {
        if (!asset.isValid()) return error.InvalidHandle;

        var unique_deps: std.ArrayList(AssetId) = .empty;
        defer unique_deps.deinit(gpa);

        for (deps) |dep| {
            if (!dep.isValid()) return error.InvalidHandle;
            if (asset.eql(dep)) return error.CyclicDependency;
            var duplicate = false;
            for (unique_deps.items) |u| {
                if (u.eql(dep)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            if (try self.isReachable(gpa, dep, asset)) {
                return error.CyclicDependency;
            }
            try unique_deps.append(gpa, dep);
        }

        // Phase 1: Pre-allocate all map entries and list capacities before mutating edges.
        const fgop = try self.forward.getOrPut(gpa, asset.toU64());
        if (!fgop.found_existing) {
            fgop.value_ptr.* = .empty;
        }
        try fgop.value_ptr.ensureTotalCapacity(gpa, unique_deps.items.len);

        for (unique_deps.items) |dep| {
            const rgop = try self.reverse.getOrPut(gpa, dep.toU64());
            if (!rgop.found_existing) {
                rgop.value_ptr.* = .empty;
            }
            var already_present = false;
            for (rgop.value_ptr.items) |existing| {
                if (existing.eql(asset)) {
                    already_present = true;
                    break;
                }
            }
            if (!already_present) {
                try rgop.value_ptr.ensureUnusedCapacity(gpa, 1);
            }
        }

        // Phase 2: Infallible commit (no allocations from here on).
        const fwd_list = self.forward.getPtr(asset.toU64()).?;
        for (fwd_list.items) |old_dep| {
            removeFromList(&self.reverse, old_dep.toU64(), asset);
        }
        fwd_list.clearRetainingCapacity();

        for (unique_deps.items) |dep| {
            fwd_list.appendAssumeCapacity(dep);
            self.reverse.getPtr(dep.toU64()).?.appendAssumeCapacity(asset);
        }
    }

    /// Removes `node` and all incoming/outgoing edges referencing it.
    pub fn removeNode(self: *DependencyGraph, gpa: Allocator, node: AssetId) void {
        const key = node.toU64();

        if (self.forward.fetchRemove(key)) |kv| {
            var list = kv.value;
            for (list.items) |dep| {
                removeFromList(&self.reverse, dep.toU64(), node);
            }
            list.deinit(gpa);
        }

        if (self.reverse.fetchRemove(key)) |kv| {
            var list = kv.value;
            for (list.items) |dependent| {
                removeFromList(&self.forward, dependent.toU64(), node);
            }
            list.deinit(gpa);
        }
    }

    /// Collects all unique transitive dependents of `root` in breadth-first order
    /// (direct dependents before deeper dependents). Caller owns the returned slice.
    pub fn collectTransitiveDependents(self: *const DependencyGraph, gpa: Allocator, root: AssetId) ![]AssetId {
        var visited: std.AutoHashMapUnmanaged(u64, void) = .{};
        defer visited.deinit(gpa);
        var out: std.ArrayList(AssetId) = .empty;
        errdefer out.deinit(gpa);

        try visited.put(gpa, root.toU64(), {});

        var head: usize = 0;
        for (self.dependentsOf(root)) |dep_of_root| {
            const k = dep_of_root.toU64();
            if (!visited.contains(k)) {
                try visited.put(gpa, k, {});
                try out.append(gpa, dep_of_root);
            }
        }

        while (head < out.items.len) : (head += 1) {
            const cur = out.items[head];
            for (self.dependentsOf(cur)) |next_dep| {
                const k = next_dep.toU64();
                if (!visited.contains(k)) {
                    try visited.put(gpa, k, {});
                    try out.append(gpa, next_dep);
                }
            }
        }

        return out.toOwnedSlice(gpa);
    }

    /// Produces a topological order for `nodes` such that dependencies appear before dependents.
    /// Caller owns the returned slice.
    pub fn topologicalOrder(self: *const DependencyGraph, gpa: Allocator, nodes: []const AssetId) ![]AssetId {
        var in_set: std.AutoHashMapUnmanaged(u64, AssetId) = .{};
        defer in_set.deinit(gpa);
        for (nodes) |n| try in_set.put(gpa, n.toU64(), n);

        var visited: std.AutoHashMapUnmanaged(u64, u8) = .{}; // 1=visiting, 2=done
        defer visited.deinit(gpa);
        var out: std.ArrayList(AssetId) = .empty;
        errdefer out.deinit(gpa);

        for (nodes) |n| {
            try self.topoVisit(gpa, n, &in_set, &visited, &out);
        }

        return out.toOwnedSlice(gpa);
    }

    fn topoVisit(
        self: *const DependencyGraph,
        gpa: Allocator,
        node: AssetId,
        in_set: *const std.AutoHashMapUnmanaged(u64, AssetId),
        visited: *std.AutoHashMapUnmanaged(u64, u8),
        out: *std.ArrayList(AssetId),
    ) !void {
        const key = node.toU64();
        if (visited.get(key)) |state| {
            if (state == 1) return error.CyclicDependency;
            return;
        }
        try visited.put(gpa, key, 1);

        for (self.dependenciesOf(node)) |dep| {
            if (in_set.contains(dep.toU64())) {
                try self.topoVisit(gpa, dep, in_set, visited, out);
            }
        }

        try visited.put(gpa, key, 2);
        try out.append(gpa, node);
    }

    fn isReachable(self: *const DependencyGraph, gpa: Allocator, start: AssetId, target: AssetId) !bool {
        if (start.eql(target)) return true;

        var visited: std.AutoHashMapUnmanaged(u64, void) = .{};
        defer visited.deinit(gpa);
        var stack: std.ArrayList(AssetId) = .empty;
        defer stack.deinit(gpa);

        try visited.put(gpa, start.toU64(), {});
        try stack.append(gpa, start);

        while (stack.pop()) |cur| {
            for (self.dependenciesOf(cur)) |next| {
                if (next.eql(target)) return true;
                const k = next.toU64();
                if (!visited.contains(k)) {
                    try visited.put(gpa, k, {});
                    try stack.append(gpa, next);
                }
            }
        }
        return false;
    }

    fn appendUnique(
        gpa: Allocator,
        map: *std.AutoHashMapUnmanaged(u64, std.ArrayList(AssetId)),
        key: u64,
        val: AssetId,
    ) !void {
        const gop = try map.getOrPut(gpa, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        for (gop.value_ptr.items) |existing| {
            if (existing.eql(val)) return;
        }
        try gop.value_ptr.append(gpa, val);
    }

    fn removeFromList(
        map: *std.AutoHashMapUnmanaged(u64, std.ArrayList(AssetId)),
        key: u64,
        val: AssetId,
    ) void {
        const list = map.getPtr(key) orelse return;
        for (list.items, 0..) |item, i| {
            if (item.eql(val)) {
                _ = list.orderedRemove(i);
                return;
            }
        }
    }
};

test "DependencyGraph rejects cycles, cleans nodes, and computes transitive dependents" {
    var graph: DependencyGraph = .{};
    defer graph.deinit(std.testing.allocator);

    const a: AssetId = .{ .index = 0, .generation = 1 };
    const b: AssetId = .{ .index = 1, .generation = 1 };
    const c: AssetId = .{ .index = 2, .generation = 1 };

    // a -> b -> c
    try graph.addDependency(std.testing.allocator, a, b);
    try graph.addDependency(std.testing.allocator, b, c);

    // Self-cycle and 3-cycle rejected
    try std.testing.expectError(error.CyclicDependency, graph.addDependency(std.testing.allocator, a, a));
    try std.testing.expectError(error.CyclicDependency, graph.addDependency(std.testing.allocator, c, a));

    // Transitive dependents of c: [b, a]
    const deps = try graph.collectTransitiveDependents(std.testing.allocator, c);
    defer std.testing.allocator.free(deps);
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expect(deps[0].eql(b));
    try std.testing.expect(deps[1].eql(a));

    // Topological order: c before b before a
    const ordered = try graph.topologicalOrder(std.testing.allocator, &.{ a, b, c });
    defer std.testing.allocator.free(ordered);
    try std.testing.expect(ordered[0].eql(c));
    try std.testing.expect(ordered[1].eql(b));
    try std.testing.expect(ordered[2].eql(a));

    graph.removeNode(std.testing.allocator, b);
    try std.testing.expectEqual(@as(usize, 0), graph.dependenciesOf(a).len);
    try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(c).len);
}

test "DependencyGraph.setDependencies preserves prior edges atomically on OutOfMemory" {
    var graph: DependencyGraph = .{};
    defer graph.deinit(std.testing.allocator);

    const a: AssetId = .{ .index = 0, .generation = 1 };
    const b: AssetId = .{ .index = 1, .generation = 1 };
    const c: AssetId = .{ .index = 2, .generation = 1 };
    const d: AssetId = .{ .index = 3, .generation = 1 };
    const e: AssetId = .{ .index = 4, .generation = 1 };
    const f: AssetId = .{ .index = 5, .generation = 1 };

    try graph.addDependency(std.testing.allocator, a, b);
    try graph.addDependency(std.testing.allocator, a, c);

    const new_deps = [_]AssetId{ d, e, f, d };
    var fail_idx: usize = 0;
    while (true) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        const res = graph.setDependencies(fa.allocator(), a, &new_deps);
        if (res) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // Prior edges a -> [b, c] and reverse edges b -> [a], c -> [a] must be intact.
            const cur = graph.dependenciesOf(a);
            try std.testing.expectEqual(@as(usize, 2), cur.len);
            try std.testing.expect(cur[0].eql(b));
            try std.testing.expect(cur[1].eql(c));
            try std.testing.expectEqual(@as(usize, 1), graph.dependentsOf(b).len);
            try std.testing.expectEqual(@as(usize, 1), graph.dependentsOf(c).len);
            try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(d).len);
            try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(e).len);
            try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(f).len);
        }
        if (fail_idx > 64) return error.TestUnexpectedResult;
    }

    // After success, new deduplicated edges [d, e, f] are active and old reverse links removed.
    const updated = graph.dependenciesOf(a);
    try std.testing.expectEqual(@as(usize, 3), updated.len);
    try std.testing.expect(updated[0].eql(d));
    try std.testing.expect(updated[1].eql(e));
    try std.testing.expect(updated[2].eql(f));
    try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(b).len);
    try std.testing.expectEqual(@as(usize, 0), graph.dependentsOf(c).len);
    try std.testing.expectEqual(@as(usize, 1), graph.dependentsOf(d).len);
}
