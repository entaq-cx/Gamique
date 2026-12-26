//! 3D Voxel Heightfield NavMesh Builder, Polygon A* + Simple Stupid Funnel (SSFA)
//! path smoothing, dynamic obstacle carving, and off-mesh links.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const render3d = @import("gamique_render3d");

pub const invalid_poly: u32 = std.math.maxInt(u32);
pub const max_poly_verts: usize = 6;

pub const NavMeshBuildConfig = struct {
    cell_size: f32 = 0.5,
    cell_height: f32 = 0.25,
    agent_height: f32 = 1.8,
    agent_radius: f32 = 0.3,
    agent_max_climb: f32 = 0.5,
    agent_max_slope_deg: f32 = 45.0,
    double_sided_floors: bool = false,
    max_grid_dim: u32 = 256,
};

pub const NavPoly = struct {
    verts: [max_poly_verts]math.Vec3 = @splat(math.Vec3.zero),
    neighbors: [max_poly_verts]u32 = @splat(invalid_poly),
    vert_count: u8 = 0,
    area_flags: u16 = 1,
    active: bool = true,
    center: math.Vec3 = math.Vec3.zero,
    bounds: math.Aabb = .{},
};

pub const OffMeshLink = struct {
    id: u32,
    start: math.Vec3,
    end: math.Vec3,
    radius: f32 = 0.5,
    bidirectional: bool = true,
    cost_multiplier: f32 = 1.0,
    user_tag: u32 = 0,
    start_poly: u32 = invalid_poly,
    end_poly: u32 = invalid_poly,
};

pub const DynamicObstacleShape = union(enum) {
    box: math.Aabb,
    cylinder: struct { center: math.Vec3, radius: f32, half_height: f32 },
    sphere: struct { center: math.Vec3, radius: f32 },
};

pub const DynamicObstacle = struct {
    id: u32,
    shape: DynamicObstacleShape,
};

pub const NavPathPoint = struct {
    position: math.Vec3,
    poly_id: u32,
    is_off_mesh_link: bool = false,
    link_tag: u32 = 0,
};

const Span = struct {
    min_y: i32,
    max_y: i32,
    walkable: bool,
    poly_id: u32 = invalid_poly,
};

pub const NavMesh = struct {
    gpa: Allocator,
    config: NavMeshBuildConfig,
    polys: std.ArrayList(NavPoly) = .empty,
    obstacles: std.ArrayList(DynamicObstacle) = .empty,
    off_mesh_links: std.ArrayList(OffMeshLink) = .empty,
    next_obstacle_id: u32 = 1,
    next_link_id: u32 = 1,

    pub fn init(gpa: Allocator, config: NavMeshBuildConfig) NavMesh {
        return .{ .gpa = gpa, .config = config };
    }

    pub fn deinit(self: *NavMesh) void {
        self.polys.deinit(self.gpa);
        self.obstacles.deinit(self.gpa);
        self.off_mesh_links.deinit(self.gpa);
    }

    pub fn activePolyCount(self: *const NavMesh) usize {
        var c: usize = 0;
        for (self.polys.items) |p| {
            if (p.active) c += 1;
        }
        return c;
    }

    pub fn findNearestPoly(self: *const NavMesh, pos: math.Vec3, include_inactive: bool) ?u32 {
        var best_id: ?u32 = null;
        var best_dist_sq: f32 = std.math.inf(f32);
        for (self.polys.items, 0..) |p, i| {
            if (!include_inactive and !p.active) continue;
            // Distance to polygon AABB clamped in XZ + vertical penalty
            const cx = std.math.clamp(pos.x, p.bounds.min.x, p.bounds.max.x);
            const cz = std.math.clamp(pos.z, p.bounds.min.z, p.bounds.max.z);
            const cy = std.math.clamp(pos.y, p.bounds.min.y, p.bounds.max.y);
            const d_sq = (pos.x - cx) * (pos.x - cx) + (pos.y - cy) * (pos.y - cy) * 2.0 + (pos.z - cz) * (pos.z - cz);
            if (d_sq < best_dist_sq) {
                best_dist_sq = d_sq;
                best_id = @intCast(i);
            }
        }
        return best_id;
    }

    pub fn addObstacle(self: *NavMesh, shape: DynamicObstacleShape) !u32 {
        const id = self.next_obstacle_id;
        self.next_obstacle_id += 1;
        try self.obstacles.append(self.gpa, .{ .id = id, .shape = shape });
        self.rebuildObstacleCarving();
        return id;
    }

    pub fn removeObstacle(self: *NavMesh, id: u32) bool {
        for (self.obstacles.items, 0..) |ob, i| {
            if (ob.id == id) {
                _ = self.obstacles.swapRemove(i);
                self.rebuildObstacleCarving();
                return true;
            }
        }
        return false;
    }

    /// Recomputes active polygon flags against all dynamic obstacles cleanly so removing an obstacle restores walkability.
    pub fn rebuildObstacleCarving(self: *NavMesh) void {
        for (self.polys.items) |*p| {
            p.active = true;
            for (self.obstacles.items) |ob| {
                if (polyIntersectsObstacle(p, ob.shape)) {
                    p.active = false;
                    break;
                }
            }
        }
    }

    fn polyIntersectsObstacle(p: *const NavPoly, shape: DynamicObstacleShape) bool {
        switch (shape) {
            .box => |b| return p.bounds.intersects(b),
            .sphere => |s| {
                const cx = std.math.clamp(s.center.x, p.bounds.min.x, p.bounds.max.x);
                const cy = std.math.clamp(s.center.y, p.bounds.min.y, p.bounds.max.y);
                const cz = std.math.clamp(s.center.z, p.bounds.min.z, p.bounds.max.z);
                const dx = s.center.x - cx;
                const dy = s.center.y - cy;
                const dz = s.center.z - cz;
                return (dx * dx + dy * dy + dz * dz) <= s.radius * s.radius;
            },
            .cylinder => |c| {
                if (p.bounds.max.y < c.center.y - c.half_height or p.bounds.min.y > c.center.y + c.half_height) {
                    return false;
                }
                const cx = std.math.clamp(c.center.x, p.bounds.min.x, p.bounds.max.x);
                const cz = std.math.clamp(c.center.z, p.bounds.min.z, p.bounds.max.z);
                const dx = c.center.x - cx;
                const dz = c.center.z - cz;
                return (dx * dx + dz * dz) <= c.radius * c.radius;
            },
        }
    }

    pub fn addOffMeshLink(
        self: *NavMesh,
        start: math.Vec3,
        end: math.Vec3,
        radius: f32,
        bidirectional: bool,
        cost_multiplier: f32,
        user_tag: u32,
    ) !u32 {
        const id = self.next_link_id;
        self.next_link_id += 1;
        const sp = self.findNearestPoly(start, true) orelse invalid_poly;
        const ep = self.findNearestPoly(end, true) orelse invalid_poly;
        try self.off_mesh_links.append(self.gpa, .{
            .id = id,
            .start = start,
            .end = end,
            .radius = radius,
            .bidirectional = bidirectional,
            .cost_multiplier = @max(cost_multiplier, 0.01),
            .user_tag = user_tag,
            .start_poly = sp,
            .end_poly = ep,
        });
        return id;
    }

    pub fn removeOffMeshLink(self: *NavMesh, id: u32) bool {
        for (self.off_mesh_links.items, 0..) |l, i| {
            if (l.id == id) {
                _ = self.off_mesh_links.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    const AStarItem = struct {
        poly: u32,
        f: f32,
        g: f32,
    };

    fn astarLess(_: void, a: AStarItem, b: AStarItem) std.math.Order {
        if (a.f != b.f) return std.math.order(a.f, b.f);
        return std.math.order(a.g, b.g);
    }

    const ParentEdge = struct {
        prev_poly: u32 = invalid_poly,
        portal_left: math.Vec3 = math.Vec3.zero,
        portal_right: math.Vec3 = math.Vec3.zero,
        via_link: ?u32 = null,
        link_entry: math.Vec3 = math.Vec3.zero,
        link_exit: math.Vec3 = math.Vec3.zero,
    };

    fn sharedPortal(a: *const NavPoly, b_idx: u32, edge_idx: usize) struct { l: math.Vec3, r: math.Vec3 } {
        _ = b_idx;
        const v0 = a.verts[edge_idx];
        const v1 = a.verts[(edge_idx + 1) % a.vert_count];
        return .{ .l = v0, .r = v1 };
    }

    /// Polygon A* corridor search followed by Simple Stupid Funnel Algorithm (SSFA) path smoothing.
    pub fn findPath(
        self: *const NavMesh,
        gpa: Allocator,
        start_pos: math.Vec3,
        goal_pos: math.Vec3,
        out_path: *std.ArrayList(NavPathPoint),
    ) !bool {
        out_path.clearRetainingCapacity();
        const start_poly = self.findNearestPoly(start_pos, false) orelse return false;
        const goal_poly = self.findNearestPoly(goal_pos, false) orelse return false;

        if (start_poly == goal_poly) {
            try out_path.append(gpa, .{ .position = start_pos, .poly_id = start_poly });
            try out_path.append(gpa, .{ .position = goal_pos, .poly_id = goal_poly });
            return true;
        }

        const n = self.polys.items.len;
        const g_score = try gpa.alloc(f32, n);
        defer gpa.free(g_score);
        @memset(g_score, std.math.inf(f32));

        const closed = try gpa.alloc(bool, n);
        defer gpa.free(closed);
        @memset(closed, false);

        const parents = try gpa.alloc(ParentEdge, n);
        defer gpa.free(parents);
        @memset(parents, .{});

        var open: std.PriorityQueue(AStarItem, void, astarLess) = .empty;
        defer open.deinit(gpa);

        g_score[start_poly] = 0.0;
        try open.push(gpa, .{ .poly = start_poly, .f = start_pos.sub(goal_pos).length(), .g = 0.0 });

        var found = false;
        while (open.pop()) |cur| {
            if (closed[cur.poly]) continue;
            closed[cur.poly] = true;
            if (cur.poly == goal_poly) {
                found = true;
                break;
            }

            const p = &self.polys.items[cur.poly];
            // Shared polygon edges
            for (0..p.vert_count) |ei| {
                const nb = p.neighbors[ei];
                if (nb == invalid_poly or nb >= n or closed[nb]) continue;
                const nb_p = &self.polys.items[nb];
                if (!nb_p.active) continue;

                const step = nb_p.center.sub(p.center).length();
                const tg = g_score[cur.poly] + step;
                if (tg < g_score[nb]) {
                    g_score[nb] = tg;
                    const portal = sharedPortal(p, nb, ei);
                    parents[nb] = .{
                        .prev_poly = cur.poly,
                        .portal_left = portal.l,
                        .portal_right = portal.r,
                    };
                    const h = nb_p.center.sub(goal_pos).length();
                    try open.push(gpa, .{ .poly = nb, .f = tg + h, .g = tg });
                }
            }

            // Off-mesh links
            for (self.off_mesh_links.items, 0..) |link, li| {
                var target_poly: u32 = invalid_poly;
                var entry_pt = link.start;
                var exit_pt = link.end;
                if (link.start_poly == cur.poly) {
                    target_poly = link.end_poly;
                } else if (link.bidirectional and link.end_poly == cur.poly) {
                    target_poly = link.start_poly;
                    entry_pt = link.end;
                    exit_pt = link.start;
                } else continue;

                if (target_poly == invalid_poly or target_poly >= n or closed[target_poly]) continue;
                if (!self.polys.items[target_poly].active) continue;

                const dist = exit_pt.sub(entry_pt).length() * link.cost_multiplier;
                const tg = g_score[cur.poly] + dist;
                if (tg < g_score[target_poly]) {
                    g_score[target_poly] = tg;
                    parents[target_poly] = .{
                        .prev_poly = cur.poly,
                        .via_link = @intCast(li),
                        .link_entry = entry_pt,
                        .link_exit = exit_pt,
                    };
                    const h = self.polys.items[target_poly].center.sub(goal_pos).length();
                    try open.push(gpa, .{ .poly = target_poly, .f = tg + h, .g = tg });
                }
            }
        }

        if (!found) return false;

        // Reconstruct corridor edges forward
        var corridor: std.ArrayList(u32) = .empty;
        defer corridor.deinit(gpa);
        var c = goal_poly;
        while (true) {
            try corridor.append(gpa, c);
            if (c == start_poly) break;
            const prev = parents[c].prev_poly;
            if (prev == invalid_poly) break;
            c = prev;
        }
        std.mem.reverse(u32, corridor.items);

        // Build segments split at off-mesh links so each contiguous polygon walk runs through SSFA funnel
        var seg_start_pos = start_pos;
        var seg_start_idx: usize = 0;

        for (1..corridor.items.len) |ci| {
            const poly_id = corridor.items[ci];
            const edge = parents[poly_id];
            if (edge.via_link) |li| {
                const link = self.off_mesh_links.items[li];
                try self.runFunnelSegment(gpa, corridor.items[seg_start_idx..ci], parents, seg_start_pos, edge.link_entry, out_path);
                try out_path.append(gpa, .{
                    .position = edge.link_entry,
                    .poly_id = corridor.items[ci - 1],
                    .is_off_mesh_link = true,
                    .link_tag = link.user_tag,
                });
                try out_path.append(gpa, .{
                    .position = edge.link_exit,
                    .poly_id = poly_id,
                    .is_off_mesh_link = true,
                    .link_tag = link.user_tag,
                });
                seg_start_pos = edge.link_exit;
                seg_start_idx = ci;
            }
        }

        try self.runFunnelSegment(gpa, corridor.items[seg_start_idx..], parents, seg_start_pos, goal_pos, out_path);
        return out_path.items.len > 0;
    }

    fn triArea2XZ(a: math.Vec3, b: math.Vec3, c: math.Vec3) f32 {
        return (c.x - a.x) * (b.z - a.z) - (b.x - a.x) * (c.z - a.z);
    }

    fn distSqXZ(a: math.Vec3, b: math.Vec3) f32 {
        const dx = a.x - b.x;
        const dz = a.z - b.z;
        return dx * dx + dz * dz;
    }

    fn runFunnelSegment(
        self: *const NavMesh,
        gpa: Allocator,
        corridor: []const u32,
        parents: []const ParentEdge,
        start_pos: math.Vec3,
        end_pos: math.Vec3,
        out_path: *std.ArrayList(NavPathPoint),
    ) !void {
        if (corridor.len == 0) return;

        if (out_path.items.len == 0 or out_path.items[out_path.items.len - 1].position.sub(start_pos).lengthSq() > 1e-6) {
            try out_path.append(gpa, .{ .position = start_pos, .poly_id = corridor[0] });
        }
        if (corridor.len == 1) {
            if (out_path.items[out_path.items.len - 1].position.sub(end_pos).lengthSq() > 1e-6) {
                try out_path.append(gpa, .{ .position = end_pos, .poly_id = corridor[0] });
            }
            return;
        }

        const Portal = struct { l: math.Vec3, r: math.Vec3, poly: u32 };
        var portals: std.ArrayList(Portal) = .empty;
        defer portals.deinit(gpa);

        try portals.append(gpa, .{ .l = start_pos, .r = start_pos, .poly = corridor[0] });
        for (1..corridor.len) |i| {
            const e = parents[corridor[i]];
            // Ensure consistent left/right winding relative to forward corridor travel:
            // triArea2XZ(apex, left, right) >= 0 matches the SSFA checks below.
            var pl = e.portal_left;
            var pr = e.portal_right;
            const prev_pt = portals.items[portals.items.len - 1];
            const prev_mid = prev_pt.l.add(prev_pt.r).scale(0.5);
            var area = triArea2XZ(prev_mid, pl, pr);
            if (@abs(area) < 1e-6) {
                area = triArea2XZ(self.polys.items[corridor[i - 1]].center, pl, pr);
            }
            if (area < 0.0) {
                const tmp = pl;
                pl = pr;
                pr = tmp;
            }
            try portals.append(gpa, .{ .l = pl, .r = pr, .poly = corridor[i] });
        }
        try portals.append(gpa, .{ .l = end_pos, .r = end_pos, .poly = corridor[corridor.len - 1] });

        var apex_idx: usize = 0;
        var left_idx: usize = 0;
        var right_idx: usize = 0;
        var portal_apex = portals.items[0].l;
        var portal_left = portals.items[0].l;
        var portal_right = portals.items[0].r;

        var i: usize = 1;
        while (i < portals.items.len) : (i += 1) {
            const left = portals.items[i].l;
            const right = portals.items[i].r;

            // Update right vertex
            if (triArea2XZ(portal_apex, portal_right, right) <= 0.0) {
                if (distSqXZ(portal_apex, portal_right) < 1e-8 or triArea2XZ(portal_apex, portal_left, right) >= -1e-6) {
                    portal_right = right;
                    right_idx = i;
                } else {
                    if (distSqXZ(portal_left, out_path.items[out_path.items.len - 1].position) > 1e-6) {
                        try out_path.append(gpa, .{ .position = portal_left, .poly_id = portals.items[left_idx].poly });
                    }
                    portal_apex = portal_left;
                    apex_idx = left_idx;
                    portal_left = portal_apex;
                    portal_right = portal_apex;
                    left_idx = apex_idx;
                    right_idx = apex_idx;
                    i = apex_idx;
                    continue;
                }
            }

            // Update left vertex
            if (triArea2XZ(portal_apex, portal_left, left) >= 0.0) {
                if (distSqXZ(portal_apex, portal_left) < 1e-8 or triArea2XZ(portal_apex, portal_right, left) <= 1e-6) {
                    portal_left = left;
                    left_idx = i;
                } else {
                    if (distSqXZ(portal_right, out_path.items[out_path.items.len - 1].position) > 1e-6) {
                        try out_path.append(gpa, .{ .position = portal_right, .poly_id = portals.items[right_idx].poly });
                    }
                    portal_apex = portal_right;
                    apex_idx = right_idx;
                    portal_left = portal_apex;
                    portal_right = portal_apex;
                    left_idx = apex_idx;
                    right_idx = apex_idx;
                    i = apex_idx;
                    continue;
                }
            }
        }

        if (out_path.items[out_path.items.len - 1].position.sub(end_pos).lengthSq() > 1e-6) {
            try out_path.append(gpa, .{ .position = end_pos, .poly_id = corridor[corridor.len - 1] });
        }
    }
};

// ---------------------------------------------------------------------------
// Voxel Heightfield NavMesh Builder
// ---------------------------------------------------------------------------

pub const NavMeshBuilder = struct {
    pub fn buildFromMesh(gpa: Allocator, mesh: *const render3d.MeshData, cfg: NavMeshBuildConfig) !NavMesh {
        const positions = try gpa.alloc(math.Vec3, mesh.vertices.len);
        defer gpa.free(positions);
        for (mesh.vertices, 0..) |v, i| {
            positions[i] = v.pos;
        }
        return buildFromTriangles(gpa, positions, mesh.indices, cfg);
    }

    pub fn buildFromTriangles(
        gpa: Allocator,
        vertices: []const math.Vec3,
        indices: []const u32,
        cfg: NavMeshBuildConfig,
    ) !NavMesh {
        var nav = NavMesh.init(gpa, cfg);
        errdefer nav.deinit();
        if (vertices.len < 3 or indices.len < 3) return nav;

        const cs: f32 = if (std.math.isFinite(cfg.cell_size) and cfg.cell_size > 0.0) @max(cfg.cell_size, 0.05) else 0.3;
        const ch: f32 = if (std.math.isFinite(cfg.cell_height) and cfg.cell_height > 0.0) @max(cfg.cell_height, 0.05) else 0.2;
        const max_dim: u32 = @max(cfg.max_grid_dim, 1);
        const slope_deg: f32 = if (std.math.isFinite(cfg.agent_max_slope_deg)) std.math.clamp(cfg.agent_max_slope_deg, 1.0, 89.0) else 45.0;
        const slope_cos = @cos(math.radians(slope_deg));
        const safe_agent_h: f32 = if (std.math.isFinite(cfg.agent_height)) std.math.clamp(cfg.agent_height, 0.0, 1000.0) else 2.0;
        const safe_climb: f32 = if (std.math.isFinite(cfg.agent_max_climb)) std.math.clamp(cfg.agent_max_climb, 0.0, 1000.0) else 0.5;
        const agent_height_vox: i32 = @max(1, @as(i32, @intFromFloat(@ceil(safe_agent_h / ch))));
        const max_climb_vox: i32 = @max(1, @as(i32, @intFromFloat(@ceil(safe_climb / ch))));

        var bmin = vertices[0];
        var bmax = vertices[0];
        for (vertices) |v| {
            if (!std.math.isFinite(v.x) or !std.math.isFinite(v.y) or !std.math.isFinite(v.z)) {
                return error.WorldBoundsExceeded;
            }
            bmin = math.Vec3.init(@min(bmin.x, v.x), @min(bmin.y, v.y), @min(bmin.z, v.z));
            bmax = math.Vec3.init(@max(bmax.x, v.x), @max(bmax.y, v.y), @max(bmax.z, v.z));
        }

        const span_x = @as(f64, bmax.x) - @as(f64, bmin.x);
        const span_y = @as(f64, bmax.y) - @as(f64, bmin.y);
        const span_z = @as(f64, bmax.z) - @as(f64, bmin.z);
        const max_y_vox: i32 = std.math.maxInt(i32) / 2;
        const max_y_vox_f: f64 = @floatFromInt(max_y_vox);
        const raw_w_f = @ceil(span_x / @as(f64, cs)) + 1.0;
        const raw_h_f = @ceil(span_y / @as(f64, ch)) + 2.0;
        const raw_d_f = @ceil(span_z / @as(f64, cs)) + 1.0;
        if (!std.math.isFinite(raw_w_f) or !std.math.isFinite(raw_h_f) or !std.math.isFinite(raw_d_f) or
            raw_w_f > @as(f64, @floatFromInt(max_dim)) or
            raw_h_f > max_y_vox_f or
            raw_d_f > @as(f64, @floatFromInt(max_dim)))
        {
            return error.WorldBoundsExceeded;
        }
        const grid_w: u32 = @max(1, @as(u32, @intFromFloat(@max(raw_w_f, 1.0))));
        const grid_d: u32 = @max(1, @as(u32, @intFromFloat(@max(raw_d_f, 1.0))));
        const cell_count = @as(usize, grid_w) * @as(usize, grid_d);

        const columns = try gpa.alloc(std.ArrayList(Span), cell_count);
        defer {
            for (columns) |*col| col.deinit(gpa);
            gpa.free(columns);
        }
        @memset(columns, .empty);

        // 1. Voxelize triangles into vertical column spans
        var ti: usize = 0;
        while (ti + 2 < indices.len) : (ti += 3) {
            const idx0 = indices[ti];
            const idx1 = indices[ti + 1];
            const idx2 = indices[ti + 2];
            if (idx0 >= vertices.len or idx1 >= vertices.len or idx2 >= vertices.len) continue;
            const v0 = vertices[idx0];
            const v1 = vertices[idx1];
            const v2 = vertices[idx2];

            const e1 = v1.sub(v0);
            const e2 = v2.sub(v0);
            var n = e1.cross(e2);
            const nl = n.length();
            if (nl < 1e-6) continue;
            n = n.scale(1.0 / nl);
            const walkable = if (cfg.double_sided_floors) @abs(n.y) >= slope_cos else n.y >= slope_cos;

            const t_min_x = @min(v0.x, @min(v1.x, v2.x));
            const t_max_x = @max(v0.x, @max(v1.x, v2.x));
            const t_min_y = @min(v0.y, @min(v1.y, v2.y));
            const t_max_y = @max(v0.y, @max(v1.y, v2.y));
            const t_min_z = @min(v0.z, @min(v1.z, v2.z));
            const t_max_z = @max(v0.z, @max(v1.z, v2.z));

            const gx0 = @min(grid_w - 1, @as(u32, @intFromFloat(@max(0.0, @floor((t_min_x - bmin.x) / cs)))));
            const gx1 = @min(grid_w - 1, @as(u32, @intFromFloat(@max(0.0, @floor((t_max_x - bmin.x) / cs)))));
            const gz0 = @min(grid_d - 1, @as(u32, @intFromFloat(@max(0.0, @floor((t_min_z - bmin.z) / cs)))));
            const gz1 = @min(grid_d - 1, @as(u32, @intFromFloat(@max(0.0, @floor((t_max_z - bmin.z) / cs)))));

            const is_vertical = @abs(n.y) < 1e-4;
            const vy_min_f = std.math.clamp(@floor((@as(f64, t_min_y) - @as(f64, bmin.y)) / @as(f64, ch)), 0.0, max_y_vox_f);
            const vy_max_f = std.math.clamp(@ceil((@as(f64, t_max_y) - @as(f64, bmin.y)) / @as(f64, ch)), 0.0, max_y_vox_f);
            const vy_min: i32 = @intFromFloat(vy_min_f);
            const vy_max: i32 = @max(vy_min +| 1, @as(i32, @intFromFloat(vy_max_f)));

            var gz = gz0;
            while (gz <= gz1) : (gz += 1) {
                var gx = gx0;
                while (gx <= gx1) : (gx += 1) {
                    const px = bmin.x + (@as(f32, @floatFromInt(gx)) + 0.5) * cs;
                    const pz = bmin.z + (@as(f32, @floatFromInt(gz)) + 0.5) * cs;
                    const col = &columns[@as(usize, gz) * grid_w + gx];
                    if (!is_vertical) {
                        if (pointInTriangleXZ(px, pz, v0, v1, v2)) |py| {
                            if (std.math.isFinite(py)) {
                                const vy_f = std.math.clamp(@floor((@as(f64, py) - @as(f64, bmin.y)) / @as(f64, ch)), 0.0, max_y_vox_f);
                                const vy: i32 = @intFromFloat(vy_f);
                                try insertSpan(gpa, col, .{ .min_y = vy, .max_y = vy +| 1, .walkable = walkable });
                            }
                            continue;
                        }
                    }
                    if (is_vertical or !walkable) {
                        const cell_half = cs * 0.65;
                        const d01 = distPointToSegXZ(px, pz, v0.x, v0.z, v1.x, v1.z);
                        const d12 = distPointToSegXZ(px, pz, v1.x, v1.z, v2.x, v2.z);
                        const d20 = distPointToSegXZ(px, pz, v2.x, v2.z, v0.x, v0.z);
                        if (d01 <= cell_half or d12 <= cell_half or d20 <= cell_half) {
                            try insertSpan(gpa, col, .{ .min_y = vy_min, .max_y = vy_max, .walkable = false });
                        }
                    }
                }
            }
        }

        // 2. Filter low-clearance ceilings under higher spans
        for (columns) |*col| {
            std.mem.sort(Span, col.items, {}, struct {
                fn less(_: void, a: Span, b: Span) bool {
                    return a.min_y < b.min_y;
                }
            }.less);
            for (col.items, 0..) |*sp, si| {
                if (!sp.walkable) continue;
                if (si + 1 < col.items.len) {
                    const above = col.items[si + 1];
                    if (above.min_y - sp.max_y < agent_height_vox) {
                        sp.walkable = false;
                    }
                }
            }
        }

        // 2b. Erode walkable spans by `agent_radius` using multi-source BFS distance field
        if (cfg.agent_radius > 0.0) {
            var span_offsets = try gpa.alloc(usize, cell_count + 1);
            defer gpa.free(span_offsets);
            var total_spans: usize = 0;
            for (columns, 0..) |col, ci| {
                span_offsets[ci] = total_spans;
                total_spans += col.items.len;
            }
            span_offsets[cell_count] = total_spans;

            if (total_spans > 0) {
                const inf_dist: u32 = std.math.maxInt(u32);
                const dist = try gpa.alloc(u32, total_spans);
                defer gpa.free(dist);
                @memset(dist, inf_dist);

                const QueueNode = struct { col_idx: usize, span_idx: usize };
                var queue: std.ArrayList(QueueNode) = .empty;
                defer queue.deinit(gpa);

                const dirs = [_]struct { dx: i32, dz: i32 }{
                    .{ .dx = 0, .dz = -1 },
                    .{ .dx = 1, .dz = 0 },
                    .{ .dx = 0, .dz = 1 },
                    .{ .dx = -1, .dz = 0 },
                };

                // Seed boundary walkable spans (touching world edge, wall, or drop-off)
                for (0..grid_d) |ugz| {
                    for (0..grid_w) |ugx| {
                        const col_idx = ugz * grid_w + ugx;
                        const col = &columns[col_idx];
                        const gx: i32 = @intCast(ugx);
                        const gz: i32 = @intCast(ugz);
                        for (col.items, 0..) |sp, si| {
                            if (!sp.walkable) continue;
                            var is_boundary = false;
                            for (dirs) |d| {
                                const nx = gx + d.dx;
                                const nz = gz + d.dz;
                                if (nx < 0 or nz < 0 or nx >= @as(i32, @intCast(grid_w)) or nz >= @as(i32, @intCast(grid_d))) {
                                    is_boundary = true;
                                    break;
                                }
                                const ncol = &columns[@as(usize, @intCast(nz)) * grid_w + @as(usize, @intCast(nx))];
                                var has_walkable_nbr = false;
                                for (ncol.items) |nsp| {
                                    if (nsp.walkable and @abs(nsp.max_y - sp.max_y) <= max_climb_vox) {
                                        has_walkable_nbr = true;
                                        break;
                                    }
                                }
                                if (!has_walkable_nbr) {
                                    is_boundary = true;
                                    break;
                                }
                            }
                            if (is_boundary) {
                                const flat = span_offsets[col_idx] + si;
                                dist[flat] = 0;
                                try queue.append(gpa, .{ .col_idx = col_idx, .span_idx = si });
                            }
                        }
                    }
                }

                // BFS outward to measure distance (in voxels) to nearest obstacle/ledge
                var qhead: usize = 0;
                while (qhead < queue.items.len) : (qhead += 1) {
                    const cur = queue.items[qhead];
                    const cur_flat = span_offsets[cur.col_idx] + cur.span_idx;
                    const cur_d = dist[cur_flat];
                    const cur_sp = columns[cur.col_idx].items[cur.span_idx];
                    const ugx = cur.col_idx % grid_w;
                    const ugz = cur.col_idx / grid_w;
                    const gx: i32 = @intCast(ugx);
                    const gz: i32 = @intCast(ugz);

                    for (dirs) |d| {
                        const nx = gx + d.dx;
                        const nz = gz + d.dz;
                        if (nx < 0 or nz < 0 or nx >= @as(i32, @intCast(grid_w)) or nz >= @as(i32, @intCast(grid_d))) continue;
                        const ncol_idx = @as(usize, @intCast(nz)) * grid_w + @as(usize, @intCast(nx));
                        const ncol = &columns[ncol_idx];
                        for (ncol.items, 0..) |nsp, nsi| {
                            if (!nsp.walkable or @abs(nsp.max_y - cur_sp.max_y) > max_climb_vox) continue;
                            const nflat = span_offsets[ncol_idx] + nsi;
                            if (dist[nflat] > cur_d + 1) {
                                dist[nflat] = cur_d + 1;
                                try queue.append(gpa, .{ .col_idx = ncol_idx, .span_idx = nsi });
                            }
                        }
                    }
                }

                // Erode walkable spans closer than `agent_radius` to any boundary
                for (columns, 0..) |*col, ci| {
                    for (col.items, 0..) |*sp, si| {
                        if (!sp.walkable) continue;
                        const d = dist[span_offsets[ci] + si];
                        if (d != inf_dist and (@as(f32, @floatFromInt(d)) + 0.5) * cs < cfg.agent_radius) {
                            sp.walkable = false;
                        }
                    }
                }
            }
        }

        // 3. Emit convex quad NavPolys per walkable span
        for (0..grid_d) |gz| {
            for (0..grid_w) |gx| {
                const col = &columns[gz * grid_w + gx];
                for (col.items) |*sp| {
                    if (!sp.walkable) continue;
                    const x0 = bmin.x + @as(f32, @floatFromInt(gx)) * cs;
                    const x1 = x0 + cs;
                    const z0 = bmin.z + @as(f32, @floatFromInt(gz)) * cs;
                    const z1 = z0 + cs;
                    const y = bmin.y + @as(f32, @floatFromInt(sp.max_y)) * ch;

                    var poly: NavPoly = .{
                        .vert_count = 4,
                        .active = true,
                        .center = math.Vec3.init((x0 + x1) * 0.5, y, (z0 + z1) * 0.5),
                        .bounds = .{
                            .min = math.Vec3.init(x0, y - 0.1, z0),
                            .max = math.Vec3.init(x1, y + cfg.agent_height * 0.25, z1),
                        },
                    };
                    // Edges: 0=(x0,z0)->(x1,z0) [-Z], 1=(x1,z0)->(x1,z1) [+X], 2=(x1,z1)->(x0,z1) [+Z], 3=(x0,z1)->(x0,z0) [-X]
                    poly.verts[0] = math.Vec3.init(x0, y, z0);
                    poly.verts[1] = math.Vec3.init(x1, y, z0);
                    poly.verts[2] = math.Vec3.init(x1, y, z1);
                    poly.verts[3] = math.Vec3.init(x0, y, z1);

                    sp.poly_id = @intCast(nav.polys.items.len);
                    try nav.polys.append(gpa, poly);
                }
            }
        }

        // 4. Link adjacent walkable spans within `agent_max_climb`
        const edge_dirs = [_]struct { dx: i32, dz: i32, edge_idx: usize }{
            .{ .dx = 0, .dz = -1, .edge_idx = 0 },
            .{ .dx = 1, .dz = 0, .edge_idx = 1 },
            .{ .dx = 0, .dz = 1, .edge_idx = 2 },
            .{ .dx = -1, .dz = 0, .edge_idx = 3 },
        };
        for (0..grid_d) |ugz| {
            for (0..grid_w) |ugx| {
                const gx: i32 = @intCast(ugx);
                const gz: i32 = @intCast(ugz);
                const col = &columns[ugz * grid_w + ugx];
                for (col.items) |sp| {
                    if (sp.poly_id == invalid_poly) continue;
                    const poly = &nav.polys.items[sp.poly_id];
                    for (edge_dirs) |ed| {
                        const nx = gx + ed.dx;
                        const nz = gz + ed.dz;
                        if (nx < 0 or nz < 0 or nx >= @as(i32, @intCast(grid_w)) or nz >= @as(i32, @intCast(grid_d))) continue;
                        const ncol = &columns[@as(usize, @intCast(nz)) * grid_w + @as(usize, @intCast(nx))];
                        for (ncol.items) |nsp| {
                            if (nsp.poly_id == invalid_poly) continue;
                            if (@abs(nsp.max_y - sp.max_y) <= max_climb_vox) {
                                poly.neighbors[ed.edge_idx] = nsp.poly_id;
                                break;
                            }
                        }
                    }
                }
            }
        }

        return nav;
    }

    fn insertSpan(gpa: Allocator, col: *std.ArrayList(Span), span: Span) !void {
        for (col.items) |*existing| {
            if (span.min_y <= existing.max_y and span.max_y >= existing.min_y) {
                if (span.max_y > existing.max_y) {
                    existing.walkable = span.walkable;
                } else if (span.max_y == existing.max_y) {
                    // Non-walkable wall/obstacle overrides walkable floor at the same height
                    existing.walkable = existing.walkable and span.walkable;
                }
                existing.min_y = @min(existing.min_y, span.min_y);
                existing.max_y = @max(existing.max_y, span.max_y);
                return;
            }
        }
        try col.append(gpa, span);
    }

    fn distPointToSegXZ(px: f32, pz: f32, ax: f32, az: f32, bx: f32, bz: f32) f32 {
        const abx = bx - ax;
        const abz = bz - az;
        const apx = px - ax;
        const apz = pz - az;
        const ab_len_sq = abx * abx + abz * abz;
        const t = if (ab_len_sq > 1e-8) std.math.clamp((apx * abx + apz * abz) / ab_len_sq, 0.0, 1.0) else 0.0;
        const dx = px - (ax + abx * t);
        const dz = pz - (az + abz * t);
        return @sqrt(dx * dx + dz * dz);
    }

    fn pointInTriangleXZ(px: f32, pz: f32, a: math.Vec3, b: math.Vec3, c: math.Vec3) ?f32 {
        const v0x = c.x - a.x;
        const v0z = c.z - a.z;
        const v1x = b.x - a.x;
        const v1z = b.z - a.z;
        const v2x = px - a.x;
        const v2z = pz - a.z;

        const d00 = v0x * v0x + v0z * v0z;
        const d01 = v0x * v1x + v0z * v1z;
        const d02 = v0x * v2x + v0z * v2z;
        const d11 = v1x * v1x + v1z * v1z;
        const d12 = v1x * v2x + v1z * v2z;

        const denom = d00 * d11 - d01 * d01;
        if (@abs(denom) < 1e-8) return null;
        const inv = 1.0 / denom;
        const u = (d11 * d02 - d01 * d12) * inv;
        const v = (d00 * d12 - d01 * d02) * inv;
        const eps: f32 = -0.02;
        if (u >= eps and v >= eps and (u + v) <= 1.0 - eps) {
            const w = 1.0 - u - v;
            return w * a.y + v * b.y + u * c.y;
        }
        return null;
    }
};

test "NavMeshBuilder rejects excessive Y voxel span and sanitizes NaN config fields" {
    const gpa = std.testing.allocator;
    // Small X/Z footprint with huge Y span must return WorldBoundsExceeded instead of panicking.
    const tall_verts = [_]math.Vec3{
        math.Vec3.init(0.0, -1.0e9, 0.0),
        math.Vec3.init(2.0, 0.0, 0.0),
        math.Vec3.init(0.0, 1.0e9, 2.0),
    };
    const indices = [_]u32{ 0, 1, 2 };
    try std.testing.expectError(error.WorldBoundsExceeded, NavMeshBuilder.buildFromTriangles(gpa, &tall_verts, &indices, .{}));

    // NaN agent parameters and cell_height must sanitize safely without panicking.
    const flat_verts = [_]math.Vec3{
        math.Vec3.init(0.0, 0.0, 0.0),
        math.Vec3.init(0.0, 0.0, 4.0),
        math.Vec3.init(4.0, 0.0, 0.0),
    };
    var nav = try NavMeshBuilder.buildFromTriangles(gpa, &flat_verts, &indices, .{
        .cell_height = std.math.nan(f32),
        .agent_height = std.math.nan(f32),
        .agent_max_climb = std.math.nan(f32),
        .agent_max_slope_deg = std.math.nan(f32),
    });
    defer nav.deinit();
    try std.testing.expect(nav.activePolyCount() > 0);
}
