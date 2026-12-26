//! RVO / ORCA (Optimal Reciprocal Collision Avoidance) Crowd Simulation Manager.
//! Supports 2D (`Vec2`) and 3D XZ (`Vec3`) local avoidance with exact 2D linear
//! programming (`linearProgram1/2/3`) and static line-segment obstacle planes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");

pub const AgentId = u32;

pub const OrcaLine = struct {
    point: math.Vec2,
    direction: math.Vec2, // normalized, feasible half-plane is to the LEFT of direction
};

pub const CrowdAgent = struct {
    id: AgentId = 0,
    position: math.Vec2 = math.Vec2.zero,
    height_y: f32 = 0.0,
    velocity: math.Vec2 = math.Vec2.zero,
    preferred_velocity: math.Vec2 = math.Vec2.zero,
    radius: f32 = 0.4,
    max_speed: f32 = 4.0,
    neighbor_dist: f32 = 6.0,
    time_horizon: f32 = 2.0,
    time_horizon_obst: f32 = 1.5,
    active: bool = true,
};

pub const CrowdObstacleSegment = struct {
    a: math.Vec2,
    b: math.Vec2,
};

pub const CrowdManager = struct {
    gpa: Allocator,
    agents: std.ArrayList(CrowdAgent) = .empty,
    free_slots: std.ArrayList(u32) = .empty,
    obstacles: std.ArrayList(CrowdObstacleSegment) = .empty,
    next_velocities: std.ArrayList(math.Vec2) = .empty,
    lines_scratch: std.ArrayList(OrcaLine) = .empty,
    proj_lines_scratch: std.ArrayList(OrcaLine) = .empty,
    next_id: AgentId = 1,

    fn finiteOr(v: f32, fallback: f32) f32 {
        return if (std.math.isFinite(v)) v else fallback;
    }

    fn finiteVec2(v: math.Vec2) math.Vec2 {
        return if (std.math.isFinite(v.x) and std.math.isFinite(v.y)) v else math.Vec2.zero;
    }

    fn sanitizeAgent(a: *CrowdAgent) void {
        a.position = finiteVec2(a.position);
        a.height_y = finiteOr(a.height_y, 0.0);
        a.velocity = finiteVec2(a.velocity);
        a.preferred_velocity = finiteVec2(a.preferred_velocity);
        a.radius = @max(finiteOr(a.radius, 0.4), 0.05);
        a.max_speed = @max(finiteOr(a.max_speed, 4.0), 0.01);
        a.neighbor_dist = @max(finiteOr(a.neighbor_dist, 6.0), 0.0);
        a.time_horizon = @max(finiteOr(a.time_horizon, 2.0), 1e-3);
        a.time_horizon_obst = @max(finiteOr(a.time_horizon_obst, 1.5), 1e-3);
    }

    pub fn init(gpa: Allocator) CrowdManager {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *CrowdManager) void {
        self.agents.deinit(self.gpa);
        self.free_slots.deinit(self.gpa);
        self.obstacles.deinit(self.gpa);
        self.next_velocities.deinit(self.gpa);
        self.lines_scratch.deinit(self.gpa);
        self.proj_lines_scratch.deinit(self.gpa);
    }

    pub fn addAgent(self: *CrowdManager, desc: CrowdAgent) !AgentId {
        var a = desc;
        a.id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        sanitizeAgent(&a);
        a.active = true;
        if (self.free_slots.pop()) |slot| {
            self.agents.items[slot] = a;
        } else {
            // Pre-reserve free-list capacity so `removeAgent` can never drop a freed slot on OOM.
            try self.free_slots.ensureTotalCapacity(self.gpa, self.agents.items.len + 1);
            try self.agents.append(self.gpa, a);
        }
        return a.id;
    }

    pub fn addObstacleSegment(self: *CrowdManager, a: math.Vec2, b: math.Vec2) !void {
        try self.obstacles.append(self.gpa, .{ .a = a, .b = b });
    }

    pub fn findAgentMut(self: *CrowdManager, id: AgentId) ?*CrowdAgent {
        for (self.agents.items) |*a| {
            if (a.id == id and a.active) return a;
        }
        return null;
    }

    pub fn findAgentConst(self: *const CrowdManager, id: AgentId) ?*const CrowdAgent {
        for (self.agents.items) |*a| {
            if (a.id == id and a.active) return a;
        }
        return null;
    }

    pub fn removeAgent(self: *CrowdManager, id: AgentId) bool {
        for (self.agents.items, 0..) |*a, idx| {
            if (a.id == id and a.active) {
                a.active = false;
                a.id = 0;
                self.free_slots.appendAssumeCapacity(@intCast(idx));
                return true;
            }
        }
        return false;
    }

    inline fn det(a: math.Vec2, b: math.Vec2) f32 {
        return a.x * b.y - a.y * b.x;
    }

    inline fn perpRight(v: math.Vec2) math.Vec2 {
        return math.Vec2.init(v.y, -v.x);
    }

    /// Computes collision-free velocities via ORCA half-plane constraints + 2D LP and integrates positions.
    pub fn step(self: *CrowdManager, dt_s: f32) !void {
        if (!std.math.isFinite(dt_s) or dt_s <= 0.0) return;
        const n = self.agents.items.len;
        try self.next_velocities.resize(self.gpa, n);

        const inv_dt = 1.0 / dt_s;

        // Sanitize all active agents upfront so one NaN/Inf agent cannot poison neighbors.
        for (self.agents.items) |*agent| {
            if (agent.active) sanitizeAgent(agent);
        }

        for (self.agents.items, 0..) |*agent, i| {
            if (!agent.active) {
                self.next_velocities.items[i] = math.Vec2.zero;
                continue;
            }

            self.lines_scratch.clearRetainingCapacity();

            // 1. Static segment obstacle avoidance constraints
            for (self.obstacles.items) |seg| {
                if (!std.math.isFinite(seg.a.x) or !std.math.isFinite(seg.a.y) or
                    !std.math.isFinite(seg.b.x) or !std.math.isFinite(seg.b.y)) continue;
                const ab = seg.b.sub(seg.a);
                const ab_len_sq = ab.lengthSq();
                if (ab_len_sq < 1e-8) continue;
                const t = std.math.clamp(agent.position.sub(seg.a).dot(ab) / ab_len_sq, 0.0, 1.0);
                const closest = seg.a.add(ab.scale(t));
                const rel = agent.position.sub(closest);
                const dist = rel.length();
                if (dist > agent.neighbor_dist + agent.radius) continue;

                const normal = if (dist > 1e-6) rel.scale(1.0 / dist) else math.Vec2.init(-ab.y, ab.x).normalize();
                const clearance = dist - agent.radius;
                const min_vel_along_n = if (clearance > 0.0)
                    -clearance / @max(agent.time_horizon_obst, dt_s)
                else
                    -clearance * inv_dt;
                try self.lines_scratch.append(self.gpa, .{
                    .point = normal.scale(min_vel_along_n),
                    .direction = perpRight(normal),
                });
            }
            const num_obst_lines = self.lines_scratch.items.len;

            // 2. Reciprocal agent-agent ORCA half-planes
            const inv_tau = 1.0 / @max(agent.time_horizon, dt_s);
            for (self.agents.items, 0..) |other, j| {
                if (i == j or !other.active) continue;
                const rel_pos = other.position.sub(agent.position);
                const dist_sq = rel_pos.lengthSq();
                const max_d = agent.neighbor_dist + other.radius;
                if (dist_sq > max_d * max_d) continue;

                const rel_vel = agent.velocity.sub(other.velocity);
                const combined_r = agent.radius + other.radius;
                const combined_r_sq = combined_r * combined_r;

                var line_dir: math.Vec2 = math.Vec2.zero;
                var u: math.Vec2 = math.Vec2.zero;

                if (dist_sq > combined_r_sq) {
                    // No collision yet: construct cone boundary
                    const w = rel_vel.sub(rel_pos.scale(inv_tau));
                    const w_len_sq = w.lengthSq();
                    const dot_p = w.dot(rel_pos);
                    if (dot_p < 0.0 and dot_p * dot_p > combined_r_sq * w_len_sq) {
                        // Project on cut-off circle
                        const w_len = @sqrt(@max(w_len_sq, 1e-10));
                        const unit_w = w.scale(1.0 / w_len);
                        line_dir = math.Vec2.init(unit_w.y, -unit_w.x);
                        u = unit_w.scale(combined_r * inv_tau - w_len);
                    } else {
                        // Project on legs
                        const leg = @sqrt(@max(dist_sq - combined_r_sq, 0.0));
                        if (det(rel_pos, w) > 0.0) {
                            line_dir = math.Vec2.init(
                                rel_pos.x * leg - rel_pos.y * combined_r,
                                rel_pos.x * combined_r + rel_pos.y * leg,
                            ).scale(1.0 / dist_sq);
                        } else {
                            line_dir = math.Vec2.init(
                                rel_pos.x * leg + rel_pos.y * combined_r,
                                -rel_pos.x * combined_r + rel_pos.y * leg,
                            ).scale(-1.0 / dist_sq);
                        }
                        const dot2 = rel_vel.dot(line_dir);
                        u = line_dir.scale(dot2).sub(rel_vel);
                    }
                } else {
                    // Collision: resolve within current dt step
                    const w = rel_vel.sub(rel_pos.scale(inv_dt));
                    const w_len = w.length();
                    const unit_w = if (w_len > 1e-6)
                        w.scale(1.0 / w_len)
                    else if (dist_sq > 1e-8)
                        rel_pos.scale(-1.0 / @sqrt(dist_sq))
                    else
                        math.Vec2.init(1.0, 0.0);
                    line_dir = math.Vec2.init(unit_w.y, -unit_w.x);
                    u = unit_w.scale(combined_r * inv_dt - w_len);
                }

                try self.lines_scratch.append(self.gpa, .{
                    .point = agent.velocity.add(u.scale(0.5)),
                    .direction = line_dir,
                });
            }

            var pref = agent.preferred_velocity;
            const pref_len = pref.length();
            if (pref_len > agent.max_speed) {
                pref = pref.scale(agent.max_speed / pref_len);
            }

            var new_vel = pref;
            const fail_idx = linearProgram2(self.lines_scratch.items, agent.max_speed, pref, false, &new_vel);
            if (fail_idx < self.lines_scratch.items.len) {
                try self.linearProgram3(num_obst_lines, fail_idx, agent.max_speed, &new_vel);
            }
            self.next_velocities.items[i] = finiteVec2(new_vel);
        }

        // Apply integrated positions
        for (self.agents.items, 0..) |*agent, i| {
            if (!agent.active) continue;
            agent.velocity = self.next_velocities.items[i];
            agent.position = agent.position.add(agent.velocity.scale(dt_s));
        }
    }

    fn linearProgram1(lines: []const OrcaLine, line_no: usize, radius: f32, opt_vel: math.Vec2, direction_opt: bool, result: *math.Vec2) bool {
        const line = lines[line_no];
        const dot_p = line.point.dot(line.direction);
        const disc = dot_p * dot_p + radius * radius - line.point.lengthSq();
        if (disc < 0.0) return false;

        const sqrt_disc = @sqrt(disc);
        var t_left = -dot_p - sqrt_disc;
        var t_right = -dot_p + sqrt_disc;

        for (0..line_no) |i| {
            const denom = det(line.direction, lines[i].direction);
            const numer = det(lines[i].direction, line.point.sub(lines[i].point));
            if (@abs(denom) <= 1e-6) {
                if (numer < 0.0) return false;
                continue;
            }
            const t = numer / denom;
            if (denom >= 0.0) {
                t_right = @min(t_right, t);
            } else {
                t_left = @max(t_left, t);
            }
            if (t_left > t_right) return false;
        }

        if (direction_opt) {
            if (opt_vel.dot(line.direction) > 0.0) {
                result.* = line.point.add(line.direction.scale(t_right));
            } else {
                result.* = line.point.add(line.direction.scale(t_left));
            }
        } else {
            const t = line.direction.dot(opt_vel.sub(line.point));
            if (t < t_left) {
                result.* = line.point.add(line.direction.scale(t_left));
            } else if (t > t_right) {
                result.* = line.point.add(line.direction.scale(t_right));
            } else {
                result.* = line.point.add(line.direction.scale(t));
            }
        }
        return true;
    }

    fn linearProgram2(lines: []const OrcaLine, radius: f32, opt_vel: math.Vec2, direction_opt: bool, result: *math.Vec2) usize {
        if (direction_opt) {
            result.* = opt_vel.scale(radius);
        } else if (opt_vel.lengthSq() > radius * radius) {
            result.* = opt_vel.normalize().scale(radius);
        } else {
            result.* = opt_vel;
        }

        for (lines, 0..) |line, i| {
            if (det(line.direction, line.point.sub(result.*)) > 0.0) {
                const temp = result.*;
                if (!linearProgram1(lines, i, radius, opt_vel, direction_opt, result)) {
                    result.* = temp;
                    return i;
                }
            }
        }
        return lines.len;
    }

    fn linearProgram3(self: *CrowdManager, num_obst_lines: usize, begin_line: usize, radius: f32, result: *math.Vec2) !void {
        const lines = self.lines_scratch.items;
        var distance: f32 = 0.0;
        var i = begin_line;
        while (i < lines.len) : (i += 1) {
            if (det(lines[i].direction, lines[i].point.sub(result.*)) > distance) {
                self.proj_lines_scratch.clearRetainingCapacity();
                try self.proj_lines_scratch.appendSlice(self.gpa, lines[0..num_obst_lines]);

                var j = num_obst_lines;
                while (j < i) : (j += 1) {
                    const determinant = det(lines[i].direction, lines[j].direction);
                    var pt: math.Vec2 = math.Vec2.zero;
                    if (@abs(determinant) <= 1e-6) {
                        if (lines[i].direction.dot(lines[j].direction) > 0.0) continue;
                        pt = lines[i].point.add(lines[j].point).scale(0.5);
                    } else {
                        const scale = det(lines[j].direction, lines[i].point.sub(lines[j].point)) / determinant;
                        pt = lines[i].point.add(lines[i].direction.scale(scale));
                    }
                    const d = lines[j].direction.sub(lines[i].direction);
                    try self.proj_lines_scratch.append(self.gpa, .{
                        .point = pt,
                        .direction = if (d.lengthSq() > 1e-8) d.normalize() else math.Vec2.init(1.0, 0.0),
                    });
                }

                const temp = result.*;
                const opt_dir = math.Vec2.init(-lines[i].direction.y, lines[i].direction.x);
                if (linearProgram2(self.proj_lines_scratch.items, radius, opt_dir, true, result) < self.proj_lines_scratch.items.len) {
                    result.* = temp;
                }
                distance = det(lines[i].direction, lines[i].point.sub(result.*));
            }
        }
    }
};

test "CrowdManager reuses freed slots and isolates NaN agent state" {
    var crowd = CrowdManager.init(std.testing.allocator);
    defer crowd.deinit();

    var stale_id: AgentId = 0;
    for (0..200) |i| {
        const id = try crowd.addAgent(.{ .position = math.Vec2.init(@floatFromInt(i), 0.0) });
        if (i == 0) stale_id = id;
        try std.testing.expect(crowd.removeAgent(id));
    }
    try std.testing.expectEqual(@as(usize, 1), crowd.agents.items.len);
    try std.testing.expect(crowd.findAgentConst(stale_id) == null);

    const bad = try crowd.addAgent(.{
        .position = math.Vec2.init(0.0, 0.0),
        .preferred_velocity = math.Vec2.init(std.math.nan(f32), std.math.inf(f32)),
    });
    const good = try crowd.addAgent(.{
        .position = math.Vec2.init(1.0, 0.0),
        .preferred_velocity = math.Vec2.init(-1.0, 0.0),
    });
    // Mutate after insertion to simulate corrupt runtime state.
    crowd.findAgentMut(bad).?.position = math.Vec2.init(std.math.nan(f32), 0.0);
    crowd.findAgentMut(bad).?.preferred_velocity = math.Vec2.init(0.0, std.math.nan(f32));

    try crowd.step(1.0 / 60.0);
    const ga = crowd.findAgentConst(good).?;
    try std.testing.expect(std.math.isFinite(ga.position.x));
    try std.testing.expect(std.math.isFinite(ga.position.y));
    try std.testing.expect(std.math.isFinite(ga.velocity.x));
    try std.testing.expect(std.math.isFinite(ga.velocity.y));
}
