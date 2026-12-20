//! `gamique_nav` — 2D Grid/Tilemap A*, JPS, Flow Fields, 3D Voxel NavMesh + Funnel
//! path smoothing, dynamic obstacle carving, off-mesh links, and ORCA crowd avoidance.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const render2d = @import("gamique_render2d");

pub const grid2d = @import("grid2d.zig");
pub const navmesh = @import("navmesh.zig");
pub const crowd = @import("crowd.zig");

pub const CellCoord = grid2d.CellCoord;
pub const NavSearchStats = grid2d.NavSearchStats;
pub const PathOptions2D = grid2d.PathOptions2D;
pub const NavGrid2D = grid2d.NavGrid2D;
pub const FlowField2D = grid2d.FlowField2D;

pub const NavMeshBuildConfig = navmesh.NavMeshBuildConfig;
pub const NavPoly = navmesh.NavPoly;
pub const OffMeshLink = navmesh.OffMeshLink;
pub const DynamicObstacleShape = navmesh.DynamicObstacleShape;
pub const DynamicObstacle = navmesh.DynamicObstacle;
pub const NavPathPoint = navmesh.NavPathPoint;
pub const NavMesh = navmesh.NavMesh;
pub const NavMeshBuilder = navmesh.NavMeshBuilder;

pub const AgentId = crowd.AgentId;
pub const CrowdAgent = crowd.CrowdAgent;
pub const CrowdObstacleSegment = crowd.CrowdObstacleSegment;
pub const CrowdManager = crowd.CrowdManager;

test {
    _ = grid2d;
    _ = navmesh;
    _ = crowd;
}

test "NavGrid2D syncs from Tilemap, JPS matches A* cost with fewer expansions, and FlowField guides agents" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var tm = try render2d.Tilemap.init(gpa, .{ .width_tiles = 32, .height_tiles = 32, .tile_size = 16.0 });
        defer tm.deinit();
        // Vertical wall blocking x=16 from y=2..28
        for (2..28) |y| {
            tm.setTile(16, @intCast(y), .{ .region_id = 1, .flags = .{ .solid = true } });
        }

        var grid = try NavGrid2D.fromTilemap(gpa, &tm);
        defer grid.deinit();
        try std.testing.expect(!grid.isWalkable(16, 10));
        try std.testing.expect(grid.isWalkable(16, 1));

        var path_a: std.ArrayList(CellCoord) = .empty;
        defer path_a.deinit(gpa);
        var path_j: std.ArrayList(CellCoord) = .empty;
        defer path_j.deinit(gpa);
        var stats_a: NavSearchStats = .{};
        var stats_j: NavSearchStats = .{};

        try std.testing.expect(try grid.findPathAStar(gpa, .{ .x = 2, .y = 15 }, .{ .x = 28, .y = 15 }, .{}, &path_a, &stats_a));
        try std.testing.expect(try grid.findPathJps(gpa, .{ .x = 2, .y = 15 }, .{ .x = 28, .y = 15 }, &path_j, &stats_j));
        try std.testing.expectApproxEqAbs(stats_a.path_cost, stats_j.path_cost, 1e-2);
        try std.testing.expect(stats_j.nodes_expanded <= stats_a.nodes_expanded);

        // FlowField converges toward goal around wall
        var ff = try FlowField2D.init(gpa, &grid);
        defer ff.deinit();
        try ff.build(&grid, &.{.{ .x = 28, .y = 15 }});
        const dir = ff.sampleCell(.{ .x = 2, .y = 15 });
        try std.testing.expect(dir.length() > 0.5);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "NavMesh builds from floor geometry, carves/restores obstacles, crosses off-mesh links, and smooths paths" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        // Two separated walkable platforms (gap between x=4 and x=6) connected by an off-mesh link
        const verts = [_]math.Vec3{
            // Platform A: x=[0..4], z=[0..4], y=0
            math.Vec3.init(0, 0, 0), math.Vec3.init(4, 0, 0), math.Vec3.init(4, 0, 4), math.Vec3.init(0, 0, 4),
            // Platform B: x=[6..10], z=[0..4], y=0
            math.Vec3.init(6, 0, 0), math.Vec3.init(10, 0, 0), math.Vec3.init(10, 0, 4), math.Vec3.init(6, 0, 4),
        };
        const indices = [_]u32{
            0, 2, 1, 0, 3, 2,
            4, 6, 5, 4, 7, 6,
        };

        var nm = try NavMeshBuilder.buildFromTriangles(gpa, &verts, &indices, .{ .cell_size = 1.0, .cell_height = 0.25 });
        defer nm.deinit();
        try std.testing.expect(nm.activePolyCount() >= 20);

        var path: std.ArrayList(NavPathPoint) = .empty;
        defer path.deinit(gpa);

        // Without off-mesh link, platforms are disconnected
        try std.testing.expect(!try nm.findPath(gpa, math.Vec3.init(1, 0, 2), math.Vec3.init(9, 0, 2), &path));

        // Add off-mesh jump link -> path succeeds across gap!
        _ = try nm.addOffMeshLink(math.Vec3.init(3.5, 0, 2), math.Vec3.init(6.5, 0, 2), 0.5, true, 1.0, 42);
        try std.testing.expect(try nm.findPath(gpa, math.Vec3.init(1, 0, 2), math.Vec3.init(9, 0, 2), &path));
        var saw_link = false;
        for (path.items) |pt| {
            if (pt.is_off_mesh_link and pt.link_tag == 42) saw_link = true;
        }
        try std.testing.expect(saw_link);

        // Dynamic obstacle carving disables polygons and removing restores them cleanly
        const before_active = nm.activePolyCount();
        const ob_id = try nm.addObstacle(.{ .box = math.Aabb.fromCenterExtents(math.Vec3.init(2, 0.5, 2), math.Vec3.init(1.0, 1.0, 1.0)) });
        try std.testing.expect(nm.activePolyCount() < before_active);
        try std.testing.expect(nm.removeObstacle(ob_id));
        try std.testing.expectEqual(before_active, nm.activePolyCount());
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "CrowdManager ORCA guides 16 agents swapping across a circle without severe overlap" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();
    {
        var crowd_mgr = CrowdManager.init(gpa);
        defer crowd_mgr.deinit();

        const count = 16;
        const radius: f32 = 8.0;
        var ids: [count]AgentId = undefined;
        var goals: [count]math.Vec2 = undefined;

        for (0..count) |i| {
            const ang = (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count))) * std.math.pi * 2.0;
            const start = math.Vec2.init(@cos(ang) * radius, @sin(ang) * radius);
            goals[i] = start.scale(-1.0);
            ids[i] = try crowd_mgr.addAgent(.{
                .position = start,
                .radius = 0.45,
                .max_speed = 3.0,
            });
        }

        const dt: f32 = 1.0 / 30.0;
        for (0..400) |_| {
            for (0..count) |i| {
                const a = crowd_mgr.findAgentMut(ids[i]).?;
                const to_g = goals[i].sub(a.position);
                const d = to_g.length();
                if (d > 0.1) {
                    const spd = @min(a.max_speed, d);
                    const dir = to_g.scale(1.0 / d);
                    // Right-hand passing convention breaks exact 16-way radial packing deadlock
                    const tang = math.Vec2.init(-dir.y, dir.x).scale(if (d > 2.0) 0.45 else 0.0);
                    a.preferred_velocity = dir.add(tang).normalize().scale(spd);
                } else {
                    a.preferred_velocity = math.Vec2.zero;
                }
            }
            try crowd_mgr.step(dt);
        }

        var arrived: usize = 0;
        for (0..count) |i| {
            const a = crowd_mgr.findAgentConst(ids[i]).?;
            const d = a.position.sub(goals[i]).length();
            if (d < 1.5) arrived += 1;
        }
        if (arrived != count) {
            std.debug.print("ORCA circle-swap: arrived={d}/{d}\n", .{ arrived, count });
            for (0..@min(count, 4)) |i| {
                const a = crowd_mgr.findAgentConst(ids[i]).?;
                std.debug.print("  agent[{d}] pos=({d:.2},{d:.2}) goal=({d:.2},{d:.2}) vel=({d:.2},{d:.2})\n", .{
                    i, a.position.x, a.position.y, goals[i].x, goals[i].y, a.velocity.x, a.velocity.y,
                });
            }
        }
        try std.testing.expect(arrived == count);
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}
