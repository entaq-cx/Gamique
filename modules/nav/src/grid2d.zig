//! 2D Tilemap / Grid Navigation:
//! - Weighted A* (4-way or 8-way with diagonal corner-cut prevention)
//! - Canonical 8-way Jump Point Search (JPS) with forced-neighbor pruning
//! - Multi-agent Dijkstra Flow Fields (`FlowField2D`)
//! - Direct `render2d.Tilemap` synchronization (`TileFlags.solid`)

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const render2d = @import("gamique_render2d");

pub const CellCoord = struct {
    x: i32,
    y: i32,

    pub inline fn eql(a: CellCoord, b: CellCoord) bool {
        return a.x == b.x and a.y == b.y;
    }
};

pub const NavSearchStats = struct {
    nodes_expanded: u32 = 0,
    path_cost: f32 = 0.0,
};

pub const PathOptions2D = struct {
    allow_diagonal: bool = true,
    prevent_corner_cut: bool = true,
    smooth: bool = false,
};

pub const NavGrid2D = struct {
    gpa: Allocator,
    width: u32,
    height: u32,
    cell_size: f32 = 1.0,
    origin: math.Vec2 = math.Vec2.zero,
    /// 0 = blocked/solid, 1..255 = traversal cost weight (1 = default walkable).
    costs: []u8,

    pub fn init(gpa: Allocator, width: u32, height: u32, cell_size: f32, origin: math.Vec2) !NavGrid2D {
        if (width > std.math.maxInt(i32) or height > std.math.maxInt(i32)) return error.GridTooLarge;
        const total = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.GridTooLarge;
        if (total >= std.math.maxInt(u32)) return error.GridTooLarge;
        const costs = try gpa.alloc(u8, total);
        @memset(costs, 1);
        return .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .cell_size = @max(cell_size, 1e-4),
            .origin = origin,
            .costs = costs,
        };
    }

    pub fn deinit(self: *NavGrid2D) void {
        self.gpa.free(self.costs);
    }

    pub fn fromTilemap(gpa: Allocator, tilemap: *const render2d.Tilemap) !NavGrid2D {
        var grid = try init(
            gpa,
            tilemap.config.width_tiles,
            tilemap.config.height_tiles,
            tilemap.config.tile_size,
            tilemap.config.origin,
        );
        grid.syncFromTilemap(tilemap);
        return grid;
    }

    pub fn syncFromTilemap(self: *NavGrid2D, tilemap: *const render2d.Tilemap) void {
        const w = @min(self.width, tilemap.config.width_tiles);
        const h = @min(self.height, tilemap.config.height_tiles);
        for (0..h) |y| {
            for (0..w) |x| {
                const tile = tilemap.getTile(@intCast(x), @intCast(y)) orelse continue;
                const blocked = !tile.isEmpty() and tile.flags.solid;
                self.setCost(@intCast(x), @intCast(y), if (blocked) 0 else 1);
            }
        }
    }

    pub inline fn inBounds(self: *const NavGrid2D, x: i32, y: i32) bool {
        return x >= 0 and y >= 0 and x < @as(i32, @intCast(self.width)) and y < @as(i32, @intCast(self.height));
    }

    pub inline fn index(self: *const NavGrid2D, x: i32, y: i32) usize {
        return @as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x));
    }

    pub inline fn getCost(self: *const NavGrid2D, x: i32, y: i32) u8 {
        if (!self.inBounds(x, y)) return 0;
        return self.costs[self.index(x, y)];
    }

    pub inline fn setCost(self: *NavGrid2D, x: u32, y: u32, cost: u8) void {
        if (x < self.width and y < self.height) {
            self.costs[@as(usize, y) * self.width + x] = cost;
        }
    }

    pub inline fn isWalkable(self: *const NavGrid2D, x: i32, y: i32) bool {
        return self.getCost(x, y) > 0;
    }

    fn floatToCellCoord(v: f32) i32 {
        if (!std.math.isFinite(v)) return std.math.minInt(i32);
        const lo: f32 = @floatFromInt(@divTrunc(std.math.minInt(i32), 2));
        const hi: f32 = @floatFromInt(@divTrunc(std.math.maxInt(i32), 2));
        return @intFromFloat(std.math.clamp(@floor(v), lo, hi));
    }

    pub fn worldToCell(self: *const NavGrid2D, pos: math.Vec2) CellCoord {
        if (!std.math.isFinite(self.cell_size) or self.cell_size <= 0.0) {
            return .{ .x = std.math.minInt(i32), .y = std.math.minInt(i32) };
        }
        const lx = (pos.x - self.origin.x) / self.cell_size;
        const ly = (pos.y - self.origin.y) / self.cell_size;
        return .{
            .x = floatToCellCoord(lx),
            .y = floatToCellCoord(ly),
        };
    }

    pub fn cellToWorldCenter(self: *const NavGrid2D, c: CellCoord) math.Vec2 {
        return math.Vec2.init(
            self.origin.x + (@as(f32, @floatFromInt(c.x)) + 0.5) * self.cell_size,
            self.origin.y + (@as(f32, @floatFromInt(c.y)) + 0.5) * self.cell_size,
        );
    }

    fn octileHeuristic(a: CellCoord, b: CellCoord) f32 {
        const dx: f32 = @floatFromInt(@abs(@as(i64, a.x) - @as(i64, b.x)));
        const dy: f32 = @floatFromInt(@abs(@as(i64, a.y) - @as(i64, b.y)));
        const diag = @min(dx, dy);
        return (dx + dy) + (@as(f32, std.math.sqrt2) - 2.0) * diag;
    }

    fn manhattanHeuristic(a: CellCoord, b: CellCoord) f32 {
        const dx: f32 = @floatFromInt(@abs(@as(i64, a.x) - @as(i64, b.x)));
        const dy: f32 = @floatFromInt(@abs(@as(i64, a.y) - @as(i64, b.y)));
        return dx + dy;
    }

    const HeapNode = struct {
        idx: u32,
        f: f32,
        g: f32,
    };

    fn heapLess(_: void, a: HeapNode, b: HeapNode) std.math.Order {
        if (a.f != b.f) return std.math.order(a.f, b.f);
        return std.math.order(a.g, b.g);
    }

    pub fn lineOfSight(self: *const NavGrid2D, a: CellCoord, b: CellCoord) bool {
        if (!self.isWalkable(a.x, a.y) or !self.isWalkable(b.x, b.y)) return false;
        var x = a.x;
        var y = a.y;
        const dx: i64 = @intCast(@abs(@as(i64, b.x) - @as(i64, a.x)));
        const dy: i64 = @intCast(@abs(@as(i64, b.y) - @as(i64, a.y)));
        const sx: i32 = if (a.x < b.x) 1 else -1;
        const sy: i32 = if (a.y < b.y) 1 else -1;
        var err: i64 = dx - dy;

        while (true) {
            if (!self.isWalkable(x, y)) return false;
            if (x == b.x and y == b.y) return true;
            const e2: i64 = err * 2;
            const step_x = e2 > -dy;
            const step_y = e2 < dx;
            if (step_x and step_y) {
                if (!self.isWalkable(x + sx, y) or !self.isWalkable(x, y + sy)) return false;
            }
            if (step_x) {
                err -= dy;
                x += sx;
            }
            if (step_y) {
                err += dx;
                y += sy;
            }
        }
    }

    pub fn smoothPath(self: *const NavGrid2D, gpa: Allocator, path: *std.ArrayList(CellCoord)) !void {
        if (path.items.len <= 2) return;
        var out: std.ArrayList(CellCoord) = .empty;
        defer out.deinit(gpa);

        try out.append(gpa, path.items[0]);
        var anchor: usize = 0;
        while (anchor + 1 < path.items.len) {
            var farthest = anchor + 1;
            var test_idx = path.items.len - 1;
            while (test_idx > anchor + 1) : (test_idx -= 1) {
                if (self.lineOfSight(path.items[anchor], path.items[test_idx])) {
                    farthest = test_idx;
                    break;
                }
            }
            try out.append(gpa, path.items[farthest]);
            anchor = farthest;
        }
        path.clearRetainingCapacity();
        try path.appendSlice(gpa, out.items);
    }

    pub fn findPathAStar(
        self: *const NavGrid2D,
        gpa: Allocator,
        start: CellCoord,
        goal: CellCoord,
        opts: PathOptions2D,
        out_path: *std.ArrayList(CellCoord),
        out_stats: ?*NavSearchStats,
    ) !bool {
        out_path.clearRetainingCapacity();
        if (out_stats) |s| s.* = .{};
        if (!self.isWalkable(start.x, start.y) or !self.isWalkable(goal.x, goal.y)) return false;
        if (start.eql(goal)) {
            try out_path.append(gpa, start);
            return true;
        }

        const total = self.costs.len;
        const g_score = try gpa.alloc(f32, total);
        defer gpa.free(g_score);
        @memset(g_score, std.math.inf(f32));

        const came_from = try gpa.alloc(u32, total);
        defer gpa.free(came_from);
        @memset(came_from, std.math.maxInt(u32));

        const closed = try gpa.alloc(bool, total);
        defer gpa.free(closed);
        @memset(closed, false);

        var open: std.PriorityQueue(HeapNode, void, heapLess) = .empty;
        defer open.deinit(gpa);

        const start_idx: u32 = @intCast(self.index(start.x, start.y));
        const goal_idx: u32 = @intCast(self.index(goal.x, goal.y));
        g_score[start_idx] = 0.0;
        const h0 = if (opts.allow_diagonal) octileHeuristic(start, goal) else manhattanHeuristic(start, goal);
        try open.push(gpa, .{ .idx = start_idx, .f = h0, .g = 0.0 });

        const dirs_4 = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
        const dirs_8 = [_][2]i32{
            .{ 1, 0 },  .{ -1, 0 }, .{ 0, 1 },  .{ 0, -1 },
            .{ 1, 1 },  .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 },
        };
        const dirs: []const [2]i32 = if (opts.allow_diagonal) &dirs_8 else &dirs_4;

        var expanded: u32 = 0;
        while (open.pop()) |cur| {
            if (closed[cur.idx]) continue;
            closed[cur.idx] = true;
            expanded += 1;

            if (cur.idx == goal_idx) {
                try self.reconstructPath(gpa, came_from, start_idx, goal_idx, out_path);
                if (opts.smooth) try self.smoothPath(gpa, out_path);
                if (out_stats) |s| s.* = .{ .nodes_expanded = expanded, .path_cost = g_score[goal_idx] };
                return true;
            }

            const cx: i32 = @intCast(cur.idx % self.width);
            const cy: i32 = @intCast(cur.idx / self.width);
            for (dirs) |d| {
                const nx = cx + d[0];
                const ny = cy + d[1];
                const cost_u8 = self.getCost(nx, ny);
                if (cost_u8 == 0) continue;

                const is_diag = (d[0] != 0 and d[1] != 0);
                if (is_diag and opts.prevent_corner_cut) {
                    if (!self.isWalkable(cx + d[0], cy) or !self.isWalkable(cx, cy + d[1])) continue;
                }

                const n_idx: u32 = @intCast(self.index(nx, ny));
                if (closed[n_idx]) continue;

                const step_dist: f32 = if (is_diag) @floatCast(std.math.sqrt2) else 1.0;
                const tentative_g = g_score[cur.idx] + step_dist * @as(f32, @floatFromInt(cost_u8));
                if (tentative_g < g_score[n_idx]) {
                    g_score[n_idx] = tentative_g;
                    came_from[n_idx] = cur.idx;
                    const nc = CellCoord{ .x = nx, .y = ny };
                    const h = if (opts.allow_diagonal) octileHeuristic(nc, goal) else manhattanHeuristic(nc, goal);
                    try open.push(gpa, .{ .idx = n_idx, .f = tentative_g + h, .g = tentative_g });
                }
            }
        }

        if (out_stats) |s| s.* = .{ .nodes_expanded = expanded, .path_cost = 0.0 };
        return false;
    }

    fn jumpStep(self: *const NavGrid2D, x_in: i32, y_in: i32, dx: i32, dy: i32, goal: CellCoord) ?CellCoord {
        var x = x_in;
        var y = y_in;
        while (true) {
            const nx = x + dx;
            const ny = y + dy;
            if (!self.isWalkable(nx, ny)) return null;
            if (dx != 0 and dy != 0) {
                if (!self.isWalkable(x + dx, y) or !self.isWalkable(x, y + dy)) return null;
            }
            if (nx == goal.x and ny == goal.y) return .{ .x = nx, .y = ny };

            if (dx != 0 and dy != 0) {
                // Forced neighbors on diagonal
                if ((self.isWalkable(nx - dx, ny + dy) and !self.isWalkable(nx - dx, ny)) or
                    (self.isWalkable(nx + dx, ny - dy) and !self.isWalkable(nx, ny - dy)))
                {
                    return .{ .x = nx, .y = ny };
                }
                if (self.jumpStep(nx, ny, dx, 0, goal) != null or self.jumpStep(nx, ny, 0, dy, goal) != null) {
                    return .{ .x = nx, .y = ny };
                }
            } else if (dx != 0) {
                // Horizontal forced neighbors (no corner cutting): obstacle at (nx-dx, ny±1) with open (nx, ny±1)
                if ((self.isWalkable(nx, ny + 1) and !self.isWalkable(nx - dx, ny + 1)) or
                    (self.isWalkable(nx, ny - 1) and !self.isWalkable(nx - dx, ny - 1)))
                {
                    return .{ .x = nx, .y = ny };
                }
            } else {
                // Vertical forced neighbors (no corner cutting): obstacle at (nx±1, ny-dy) with open (nx±1, ny)
                if ((self.isWalkable(nx + 1, ny) and !self.isWalkable(nx + 1, ny - dy)) or
                    (self.isWalkable(nx - 1, ny) and !self.isWalkable(nx - 1, ny - dy)))
                {
                    return .{ .x = nx, .y = ny };
                }
            }
            x = nx;
            y = ny;
        }
    }

    /// Canonical 8-way Jump Point Search (JPS) for uniform-cost grids.
    /// Produces optimal path lengths while expanding far fewer nodes than A* on open maps.
    pub fn findPathJps(
        self: *const NavGrid2D,
        gpa: Allocator,
        start: CellCoord,
        goal: CellCoord,
        out_path: *std.ArrayList(CellCoord),
        out_stats: ?*NavSearchStats,
    ) !bool {
        out_path.clearRetainingCapacity();
        if (out_stats) |s| s.* = .{};
        if (!self.isWalkable(start.x, start.y) or !self.isWalkable(goal.x, goal.y)) return false;
        if (start.eql(goal)) {
            try out_path.append(gpa, start);
            return true;
        }

        const total = self.costs.len;
        const g_score = try gpa.alloc(f32, total);
        defer gpa.free(g_score);
        @memset(g_score, std.math.inf(f32));

        const came_from = try gpa.alloc(u32, total);
        defer gpa.free(came_from);
        @memset(came_from, std.math.maxInt(u32));

        const closed = try gpa.alloc(bool, total);
        defer gpa.free(closed);
        @memset(closed, false);

        var open: std.PriorityQueue(HeapNode, void, heapLess) = .empty;
        defer open.deinit(gpa);

        const start_idx: u32 = @intCast(self.index(start.x, start.y));
        const goal_idx: u32 = @intCast(self.index(goal.x, goal.y));
        g_score[start_idx] = 0.0;
        try open.push(gpa, .{ .idx = start_idx, .f = octileHeuristic(start, goal), .g = 0.0 });

        const dirs_8 = [_][2]i32{
            .{ 1, 0 },  .{ -1, 0 }, .{ 0, 1 },  .{ 0, -1 },
            .{ 1, 1 },  .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 },
        };

        var expanded: u32 = 0;
        while (open.pop()) |cur| {
            if (closed[cur.idx]) continue;
            closed[cur.idx] = true;
            expanded += 1;

            if (cur.idx == goal_idx) {
                try self.reconstructPath(gpa, came_from, start_idx, goal_idx, out_path);
                if (out_stats) |s| s.* = .{ .nodes_expanded = expanded, .path_cost = g_score[goal_idx] };
                return true;
            }

            const cx: i32 = @intCast(cur.idx % self.width);
            const cy: i32 = @intCast(cur.idx / self.width);

            var pruned_dirs: [8][2]i32 = undefined;
            var dir_count: usize = 0;
            const p_idx = came_from[cur.idx];
            if (p_idx == std.math.maxInt(u32)) {
                @memcpy(&pruned_dirs, &dirs_8);
                dir_count = 8;
            } else {
                const px: i32 = @intCast(p_idx % self.width);
                const py: i32 = @intCast(p_idx / self.width);
                const dx = std.math.clamp(cx - px, -1, 1);
                const dy = std.math.clamp(cy - py, -1, 1);

                if (dx != 0 and dy != 0) {
                    if (self.isWalkable(cx, cy + dy)) {
                        pruned_dirs[dir_count] = .{ 0, dy };
                        dir_count += 1;
                    }
                    if (self.isWalkable(cx + dx, cy)) {
                        pruned_dirs[dir_count] = .{ dx, 0 };
                        dir_count += 1;
                    }
                    if (self.isWalkable(cx, cy + dy) and self.isWalkable(cx + dx, cy)) {
                        pruned_dirs[dir_count] = .{ dx, dy };
                        dir_count += 1;
                    }
                    if (!self.isWalkable(cx - dx, cy) and self.isWalkable(cx, cy + dy)) {
                        pruned_dirs[dir_count] = .{ -dx, dy };
                        dir_count += 1;
                    }
                    if (!self.isWalkable(cx, cy - dy) and self.isWalkable(cx + dx, cy)) {
                        pruned_dirs[dir_count] = .{ dx, -dy };
                        dir_count += 1;
                    }
                } else if (dx != 0) {
                    if (self.isWalkable(cx + dx, cy)) {
                        pruned_dirs[dir_count] = .{ dx, 0 };
                        dir_count += 1;
                    }
                    if (!self.isWalkable(cx - dx, cy + 1) and self.isWalkable(cx, cy + 1)) {
                        pruned_dirs[dir_count] = .{ 0, 1 };
                        dir_count += 1;
                        if (self.isWalkable(cx + dx, cy)) {
                            pruned_dirs[dir_count] = .{ dx, 1 };
                            dir_count += 1;
                        }
                    }
                    if (!self.isWalkable(cx - dx, cy - 1) and self.isWalkable(cx, cy - 1)) {
                        pruned_dirs[dir_count] = .{ 0, -1 };
                        dir_count += 1;
                        if (self.isWalkable(cx + dx, cy)) {
                            pruned_dirs[dir_count] = .{ dx, -1 };
                            dir_count += 1;
                        }
                    }
                } else if (dy != 0) {
                    if (self.isWalkable(cx, cy + dy)) {
                        pruned_dirs[dir_count] = .{ 0, dy };
                        dir_count += 1;
                    }
                    if (!self.isWalkable(cx + 1, cy - dy) and self.isWalkable(cx + 1, cy)) {
                        pruned_dirs[dir_count] = .{ 1, 0 };
                        dir_count += 1;
                        if (self.isWalkable(cx, cy + dy)) {
                            pruned_dirs[dir_count] = .{ 1, dy };
                            dir_count += 1;
                        }
                    }
                    if (!self.isWalkable(cx - 1, cy - dy) and self.isWalkable(cx - 1, cy)) {
                        pruned_dirs[dir_count] = .{ -1, 0 };
                        dir_count += 1;
                        if (self.isWalkable(cx, cy + dy)) {
                            pruned_dirs[dir_count] = .{ -1, dy };
                            dir_count += 1;
                        }
                    }
                }
            }

            for (pruned_dirs[0..dir_count]) |d| {
                const jp = self.jumpStep(cx, cy, d[0], d[1], goal) orelse continue;
                const j_idx: u32 = @intCast(self.index(jp.x, jp.y));
                if (closed[j_idx]) continue;

                const step_cost = octileHeuristic(.{ .x = cx, .y = cy }, jp);
                const tentative_g = g_score[cur.idx] + step_cost;
                if (tentative_g < g_score[j_idx]) {
                    g_score[j_idx] = tentative_g;
                    came_from[j_idx] = cur.idx;
                    const f = tentative_g + octileHeuristic(jp, goal);
                    try open.push(gpa, .{ .idx = j_idx, .f = f, .g = tentative_g });
                }
            }
        }

        if (out_stats) |s| s.* = .{ .nodes_expanded = expanded, .path_cost = 0.0 };
        return false;
    }

    fn reconstructPath(
        self: *const NavGrid2D,
        gpa: Allocator,
        came_from: []const u32,
        start_idx: u32,
        goal_idx: u32,
        out_path: *std.ArrayList(CellCoord),
    ) !void {
        var cur = goal_idx;
        while (true) {
            try out_path.append(gpa, .{
                .x = @intCast(cur % self.width),
                .y = @intCast(cur / self.width),
            });
            if (cur == start_idx) break;
            const prev = came_from[cur];
            if (prev == std.math.maxInt(u32)) break;
            cur = prev;
        }
        std.mem.reverse(CellCoord, out_path.items);
    }
};

/// Multi-goal Dijkstra integration + normalized flow vector field for large 2D crowds.
pub const FlowField2D = struct {
    gpa: Allocator,
    width: u32,
    height: u32,
    cell_size: f32,
    origin: math.Vec2,
    integration: []f32,
    directions: []math.Vec2,

    pub fn init(gpa: Allocator, grid: *const NavGrid2D) !FlowField2D {
        const total = grid.costs.len;
        const integ = try gpa.alloc(f32, total);
        errdefer gpa.free(integ);
        @memset(integ, std.math.inf(f32));
        const dirs = try gpa.alloc(math.Vec2, total);
        @memset(dirs, math.Vec2.zero);
        return .{
            .gpa = gpa,
            .width = grid.width,
            .height = grid.height,
            .cell_size = grid.cell_size,
            .origin = grid.origin,
            .integration = integ,
            .directions = dirs,
        };
    }

    pub fn deinit(self: *FlowField2D) void {
        self.gpa.free(self.integration);
        self.gpa.free(self.directions);
    }

    const DijkNode = struct {
        idx: u32,
        cost: f32,
    };

    fn dijkLess(_: void, a: DijkNode, b: DijkNode) std.math.Order {
        return std.math.order(a.cost, b.cost);
    }

    pub fn build(self: *FlowField2D, grid: *const NavGrid2D, goals: []const CellCoord) !void {
        if (self.width != grid.width or self.height != grid.height) return error.GridDimensionMismatch;
        @memset(self.integration, std.math.inf(f32));
        @memset(self.directions, math.Vec2.zero);

        var open: std.PriorityQueue(DijkNode, void, dijkLess) = .empty;
        defer open.deinit(self.gpa);

        for (goals) |g| {
            if (!grid.isWalkable(g.x, g.y)) continue;
            const gi: u32 = @intCast(grid.index(g.x, g.y));
            self.integration[gi] = 0.0;
            try open.push(self.gpa, .{ .idx = gi, .cost = 0.0 });
        }

        const dirs_4 = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
        while (open.pop()) |cur| {
            if (cur.cost > self.integration[cur.idx]) continue;
            const cx: i32 = @intCast(cur.idx % self.width);
            const cy: i32 = @intCast(cur.idx / self.width);
            for (dirs_4) |d| {
                const nx = cx + d[0];
                const ny = cy + d[1];
                const c = grid.getCost(nx, ny);
                if (c == 0) continue;
                const ni: u32 = @intCast(grid.index(nx, ny));
                const next_cost = cur.cost + @as(f32, @floatFromInt(c));
                if (next_cost < self.integration[ni]) {
                    self.integration[ni] = next_cost;
                    try open.push(self.gpa, .{ .idx = ni, .cost = next_cost });
                }
            }
        }

        // Compute normalized steepest-descent vector per walkable cell (avoiding blocked corners)
        const dirs_8 = [_][2]i32{
            .{ 1, 0 },  .{ -1, 0 }, .{ 0, 1 },  .{ 0, -1 },
            .{ 1, 1 },  .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 },
        };
        for (0..self.height) |uy| {
            for (0..self.width) |ux| {
                const x: i32 = @intCast(ux);
                const y: i32 = @intCast(uy);
                const idx = uy * self.width + ux;
                const cur_val = self.integration[idx];
                if (!std.math.isFinite(cur_val) or cur_val <= 0.0) continue;

                var best_val = cur_val;
                var best_dir = math.Vec2.zero;
                for (dirs_8) |d| {
                    const nx = x + d[0];
                    const ny = y + d[1];
                    if (!grid.isWalkable(nx, ny)) continue;
                    if (d[0] != 0 and d[1] != 0) {
                        if (!grid.isWalkable(x + d[0], y) or !grid.isWalkable(x, y + d[1])) continue;
                    }
                    const nv = self.integration[grid.index(nx, ny)];
                    if (nv < best_val) {
                        best_val = nv;
                        best_dir = math.Vec2.init(@floatFromInt(d[0]), @floatFromInt(d[1])).normalize();
                    }
                }
                self.directions[idx] = best_dir;
            }
        }
    }

    pub fn sampleCell(self: *const FlowField2D, c: CellCoord) math.Vec2 {
        if (c.x < 0 or c.y < 0 or c.x >= @as(i32, @intCast(self.width)) or c.y >= @as(i32, @intCast(self.height))) {
            return math.Vec2.zero;
        }
        return self.directions[@as(usize, @intCast(c.y)) * self.width + @as(usize, @intCast(c.x))];
    }

    pub fn sampleDirection(self: *const FlowField2D, world_pos: math.Vec2) math.Vec2 {
        if (!std.math.isFinite(self.cell_size) or self.cell_size <= 0.0) return math.Vec2.zero;
        const cx = NavGrid2D.floatToCellCoord((world_pos.x - self.origin.x) / self.cell_size);
        const cy = NavGrid2D.floatToCellCoord((world_pos.y - self.origin.y) / self.cell_size);
        return self.sampleCell(.{ .x = cx, .y = cy });
    }
};

test "NavGrid2D and FlowField2D guard non-finite coordinates and dimension mismatch" {
    var grid = try NavGrid2D.init(std.testing.allocator, 8, 8, 1.0, math.Vec2.zero);
    defer grid.deinit();
    var other = try NavGrid2D.init(std.testing.allocator, 4, 4, 1.0, math.Vec2.zero);
    defer other.deinit();

    var flow = try FlowField2D.init(std.testing.allocator, &grid);
    defer flow.deinit();

    try std.testing.expectError(error.GridDimensionMismatch, flow.build(&other, &.{.{ .x = 0, .y = 0 }}));

    const bad_coords = [_]math.Vec2{
        math.Vec2.init(std.math.nan(f32), 0.0),
        math.Vec2.init(0.0, std.math.inf(f32)),
        math.Vec2.init(1.0e20, -1.0e20),
    };
    for (bad_coords) |p| {
        const c = grid.worldToCell(p);
        try std.testing.expect(!grid.inBounds(c.x, c.y));
        const d = flow.sampleDirection(p);
        try std.testing.expectEqual(@as(f32, 0.0), d.x);
        try std.testing.expectEqual(@as(f32, 0.0), d.y);
    }

    // Overflowing dimensions must return error.GridTooLarge rather than wrapping/panicking.
    try std.testing.expectError(error.GridTooLarge, NavGrid2D.init(std.testing.allocator, 100_000, 100_000, 1.0, math.Vec2.zero));
    try std.testing.expectError(error.GridTooLarge, NavGrid2D.init(std.testing.allocator, std.math.maxInt(u32), 2, 1.0, math.Vec2.zero));
}
