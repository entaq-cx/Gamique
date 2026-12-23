//! Ribbon / trail particle strip generator with distance-threshold sampling,
//! lifetime decay, width & color tapering, and 2D/3D camera-facing triangle mesh builder.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const types = @import("types.zig");

pub const RibbonVertex = extern struct {
    position: [3]f32,
    uv: [2]f32,
    color: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(RibbonVertex) == 36);
}

pub const RibbonPoint = struct {
    position: math.Vec3,
    age: f32 = 0.0,
    max_life: f32 = 0.5,
    width_scale: f32 = 1.0,
};

pub const RibbonConfig = struct {
    max_points: usize = 64,
    point_lifetime_s: f32 = 0.45,
    min_vertex_distance: f32 = 0.1,
    base_width: f32 = 0.25,
    is_2d: bool = false,
    color_over_life: types.ColorGradient = types.ColorGradient.twoStop(
        math.Color.rgba(1.0, 0.9, 0.6, 1.0),
        math.Color.rgba(1.0, 0.3, 0.1, 0.0),
    ),
    width_over_life: types.SizeCurve = .{},
};

pub const RibbonTrail = struct {
    gpa: Allocator,
    config: RibbonConfig,
    points: std.ArrayList(RibbonPoint) = .empty,

    pub fn init(gpa: Allocator, config: RibbonConfig) RibbonTrail {
        return .{ .gpa = gpa, .config = config };
    }

    pub fn deinit(self: *RibbonTrail) void {
        self.points.deinit(self.gpa);
    }

    pub fn clear(self: *RibbonTrail) void {
        self.points.clearRetainingCapacity();
    }

    pub fn emit(self: *RibbonTrail, pos: math.Vec3, width_scale: f32) !void {
        const p = if (self.config.is_2d) math.Vec3.init(pos.x, pos.y, 0.0) else pos;
        const len = self.points.items.len;
        if (len == 1) {
            if (p.sub(self.points.items[0].position).lengthSq() < 1e-10) {
                self.points.items[0].age = 0.0;
                self.points.items[0].width_scale = width_scale;
                return;
            }
        } else if (len >= 2) {
            // Measure against previous committed anchor so slow movement accumulates properly.
            const anchor = self.points.items[len - 2];
            if (p.sub(anchor.position).length() < self.config.min_vertex_distance) {
                const head = &self.points.items[len - 1];
                head.position = p;
                head.age = 0.0;
                head.width_scale = width_scale;
                return;
            }
        }
        if (self.points.items.len >= @max(self.config.max_points, 2)) {
            _ = self.points.orderedRemove(0);
        }
        try self.points.append(self.gpa, .{
            .position = p,
            .age = 0.0,
            .max_life = @max(self.config.point_lifetime_s, 0.01),
            .width_scale = width_scale,
        });
    }

    pub fn update(self: *RibbonTrail, dt_s: f32) void {
        if (!std.math.isFinite(dt_s) or dt_s <= 0.0) return;
        var write_idx: usize = 0;
        for (self.points.items) |pt| {
            var next = pt;
            next.age += dt_s;
            if (next.age < next.max_life) {
                self.points.items[write_idx] = next;
                write_idx += 1;
            }
        }
        self.points.items.len = write_idx;
    }

    /// Builds a camera-facing triangle-list mesh into caller-owned `out_verts` and `out_indices`.
    pub fn buildMesh(
        self: *const RibbonTrail,
        gpa: Allocator,
        cam_pos: math.Vec3,
        out_verts: *std.ArrayList(RibbonVertex),
        out_indices: *std.ArrayList(u32),
    ) !void {
        out_verts.clearRetainingCapacity();
        out_indices.clearRetainingCapacity();
        const pts = self.points.items;
        if (pts.len < 2) return;

        const base_v: u32 = 0;
        const denom: f32 = @floatFromInt(pts.len - 1);
        for (pts, 0..) |pt, i| {
            const tangent: math.Vec3 = if (i == 0)
                pts[1].position.sub(pt.position)
            else if (i + 1 == pts.len)
                pt.position.sub(pts[i - 1].position)
            else
                pts[i + 1].position.sub(pts[i - 1].position);

            const t_dir = if (tangent.lengthSq() > 1e-8) tangent.normalize() else math.Vec3.unit_x;
            const side: math.Vec3 = if (self.config.is_2d) blk: {
                break :blk math.Vec3.init(-t_dir.y, t_dir.x, 0.0).normalize();
            } else blk: {
                const to_cam = cam_pos.sub(pt.position);
                var s = t_dir.cross(if (to_cam.lengthSq() > 1e-8) to_cam.normalize() else math.Vec3.unit_z);
                if (s.lengthSq() < 1e-6) s = t_dir.cross(math.Vec3.unit_y);
                if (s.lengthSq() < 1e-6) s = math.Vec3.unit_x;
                break :blk s.normalize();
            };

            const life_t = std.math.clamp(pt.age / pt.max_life, 0.0, 1.0);
            const u = @as(f32, @floatFromInt(i)) / denom;
            const half_w = 0.5 * self.config.base_width * pt.width_scale * self.config.width_over_life.sample(life_t);
            const col = self.config.color_over_life.sample(life_t);
            const col_arr = [4]f32{ col.r, col.g, col.b, col.a };

            const p_l = pt.position.sub(side.scale(half_w));
            const p_r = pt.position.add(side.scale(half_w));
            try out_verts.append(gpa, .{ .position = .{ p_l.x, p_l.y, p_l.z }, .uv = .{ u, 0.0 }, .color = col_arr });
            try out_verts.append(gpa, .{ .position = .{ p_r.x, p_r.y, p_r.z }, .uv = .{ u, 1.0 }, .color = col_arr });

            if (i + 1 < pts.len) {
                const v0 = base_v + @as(u32, @intCast(i * 2));
                try out_indices.appendSlice(gpa, &.{ v0, v0 + 1, v0 + 2, v0 + 1, v0 + 3, v0 + 2 });
            }
        }
    }
};
