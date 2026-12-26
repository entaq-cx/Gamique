//! Pure-Zig SoA CPU Particle Simulator with optional `core.JobSystem` parallel stepping,
//! curl-noise turbulence, vortex/attractor fields, LUT evaluation, and flipbook frames.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const types = @import("types.zig");

fn hash31(p: math.Vec3) f32 {
    var x = p.x * 0.1031;
    var y = p.y * 0.1031;
    var z = p.z * 0.1031;
    x -= @floor(x);
    y -= @floor(y);
    z -= @floor(z);
    const d = x * (y + 33.33) + y * (z + 33.33) + z * (x + 33.33);
    x += d;
    y += d;
    z += d;
    const r = (x + y) * z;
    return r - @floor(r);
}

fn noise3(p: math.Vec3) f32 {
    const ix = @floor(p.x);
    const iy = @floor(p.y);
    const iz = @floor(p.z);
    var fx = p.x - ix;
    var fy = p.y - iy;
    var fz = p.z - iz;
    fx = fx * fx * (3.0 - 2.0 * fx);
    fy = fy * fy * (3.0 - 2.0 * fy);
    fz = fz * fz * (3.0 - 2.0 * fz);

    const n000 = hash31(math.Vec3.init(ix, iy, iz));
    const n100 = hash31(math.Vec3.init(ix + 1, iy, iz));
    const n010 = hash31(math.Vec3.init(ix, iy + 1, iz));
    const n110 = hash31(math.Vec3.init(ix + 1, iy + 1, iz));
    const n001 = hash31(math.Vec3.init(ix, iy, iz + 1));
    const n101 = hash31(math.Vec3.init(ix + 1, iy, iz + 1));
    const n011 = hash31(math.Vec3.init(ix, iy + 1, iz + 1));
    const n111 = hash31(math.Vec3.init(ix + 1, iy + 1, iz + 1));

    const nx00 = n000 + (n100 - n000) * fx;
    const nx10 = n010 + (n110 - n010) * fx;
    const nx01 = n001 + (n101 - n001) * fx;
    const nx11 = n011 + (n111 - n011) * fx;
    const nxy0 = nx00 + (nx10 - nx00) * fy;
    const nxy1 = nx01 + (nx11 - nx01) * fy;
    return (nxy0 + (nxy1 - nxy0) * fz) * 2.0 - 1.0;
}

fn potential3(p: math.Vec3) math.Vec3 {
    return math.Vec3.init(
        noise3(math.Vec3.init(p.x, p.y + 13.7, p.z + 7.1)),
        noise3(math.Vec3.init(p.x + 19.3, p.y, p.z + 29.4)),
        noise3(math.Vec3.init(p.x + 5.9, p.y + 41.2, p.z)),
    );
}

pub fn curlNoise3D(p: math.Vec3) math.Vec3 {
    const e: f32 = 0.05;
    const px0 = potential3(math.Vec3.init(p.x - e, p.y, p.z));
    const px1 = potential3(math.Vec3.init(p.x + e, p.y, p.z));
    const py0 = potential3(math.Vec3.init(p.x, p.y - e, p.z));
    const py1 = potential3(math.Vec3.init(p.x, p.y + e, p.z));
    const pz0 = potential3(math.Vec3.init(p.x, p.y, p.z - e));
    const pz1 = potential3(math.Vec3.init(p.x, p.y, p.z + e));
    const inv = 1.0 / (2.0 * e);
    return math.Vec3.init(
        ((py1.z - py0.z) - (pz1.y - pz0.y)) * inv,
        ((pz1.x - pz0.x) - (px1.z - px0.z)) * inv,
        ((px1.y - px0.y) - (py1.x - py0.x)) * inv,
    );
}

pub const CpuParticleEmitter = struct {
    gpa: Allocator,
    config: types.EmitterConfig,
    particles: []types.GpuParticle,
    initial_sizes: []f32,
    alive_indices: std.ArrayList(u32) = .empty,
    color_lut: [types.lut_resolution][4]f32 = undefined,
    size_lut: [types.lut_resolution]f32 = undefined,
    emit_cursor: u32 = 0,
    emit_accum: f32 = 0.0,
    time_s: f32 = 0.0,
    rng: std.Random.DefaultPrng,

    pub fn init(gpa: Allocator, config: types.EmitterConfig, seed: u64) !CpuParticleEmitter {
        const cap = @max(config.max_particles, 1);
        const buf = try gpa.alloc(types.GpuParticle, cap);
        errdefer gpa.free(buf);
        @memset(buf, .{});
        const init_sizes = try gpa.alloc(f32, cap);
        @memset(init_sizes, 1.0);
        var self: CpuParticleEmitter = .{
            .gpa = gpa,
            .config = config,
            .particles = buf,
            .initial_sizes = init_sizes,
            .rng = std.Random.DefaultPrng.init(seed),
        };
        self.rebuildLuts();
        return self;
    }

    pub fn deinit(self: *CpuParticleEmitter) void {
        self.alive_indices.deinit(self.gpa);
        self.gpa.free(self.initial_sizes);
        self.gpa.free(self.particles);
    }

    pub fn rebuildLuts(self: *CpuParticleEmitter) void {
        self.config.color_over_life.bakeLut(&self.color_lut);
        self.config.size_over_life.bakeLut(&self.size_lut);
    }

    fn rand01(self: *CpuParticleEmitter) f32 {
        return self.rng.random().float(f32);
    }

    fn randRange(self: *CpuParticleEmitter, lo: f32, hi: f32) f32 {
        return lo + (hi - lo) * self.rand01();
    }

    fn randUnitSphere(self: *CpuParticleEmitter) math.Vec3 {
        const z = self.randRange(-1.0, 1.0);
        const a = self.randRange(0.0, std.math.pi * 2.0);
        const r = @sqrt(@max(0.0, 1.0 - z * z));
        return math.Vec3.init(r * @cos(a), r * @sin(a), z);
    }

    pub fn emitBurst(self: *CpuParticleEmitter, count: u32) void {
        const cap: u32 = @intCast(self.particles.len);
        const cfg = self.config;
        const ext = cfg.shape_extents;
        const base_dir = if (cfg.base_direction.lengthSq() > 1e-6) cfg.base_direction.normalize() else math.Vec3.unit_y;
        const init_color = cfg.color_over_life.sample(0.0);

        for (0..count) |_| {
            const slot = self.emit_cursor % cap;
            self.emit_cursor +%= 1;

            var offset = math.Vec3.zero;
            var dir = base_dir;
            switch (cfg.shape) {
                .point => {},
                .sphere => {
                    const d = self.randUnitSphere();
                    const r = std.math.pow(f32, self.rand01(), 1.0 / 3.0) * ext.x;
                    offset = d.scale(r);
                    dir = d;
                },
                .hemisphere => {
                    var d = self.randUnitSphere();
                    d.y = @abs(d.y);
                    const r = std.math.pow(f32, self.rand01(), 1.0 / 3.0) * ext.x;
                    offset = d.scale(r);
                    dir = d;
                },
                .box => {
                    offset = math.Vec3.init(
                        self.randRange(-ext.x, ext.x),
                        self.randRange(-ext.y, ext.y),
                        if (cfg.is_2d) 0.0 else self.randRange(-ext.z, ext.z),
                    );
                },
                .cone => {
                    const ca = @max(cfg.cone_angle_rad, 0.001);
                    const cos_max = @cos(ca);
                    const cos_t = cos_max + (1.0 - cos_max) * self.rand01();
                    const sin_t = @sqrt(@max(0.0, 1.0 - cos_t * cos_t));
                    const phi = self.randRange(0.0, std.math.pi * 2.0);
                    const up_ref = if (@abs(base_dir.y) < 0.99) math.Vec3.unit_y else math.Vec3.unit_x;
                    const right = up_ref.cross(base_dir).normalize();
                    const fwd = base_dir.cross(right);
                    const radial = right.scale(@cos(phi)).add(fwd.scale(@sin(phi)));
                    dir = base_dir.scale(cos_t).add(radial.scale(sin_t)).normalize();
                    offset = radial.scale(sin_t * ext.x);
                },
                .circle2d => {
                    const a = self.randRange(0.0, std.math.pi * 2.0);
                    const r = @sqrt(self.rand01()) * ext.x;
                    offset = math.Vec3.init(@cos(a) * r, @sin(a) * r, 0.0);
                    dir = math.Vec3.init(@cos(a), @sin(a), 0.0);
                },
                .ring2d => {
                    const a = self.randRange(0.0, std.math.pi * 2.0);
                    offset = math.Vec3.init(@cos(a) * ext.x, @sin(a) * ext.x, 0.0);
                    dir = math.Vec3.init(@cos(a), @sin(a), 0.0);
                },
                .edge => {
                    offset = ext.scale(self.randRange(-1.0, 1.0));
                },
            }

            const speed = self.randRange(cfg.speed_min, @max(cfg.speed_max, cfg.speed_min));
            const life = @max(self.randRange(cfg.life_min, @max(cfg.life_max, cfg.life_min)), 0.001);
            const size = @max(self.randRange(cfg.size_min, @max(cfg.size_max, cfg.size_min)), 0.001);
            const rot = self.randRange(cfg.rotation_min, @max(cfg.rotation_max, cfg.rotation_min));
            const ang_vel = self.randRange(-@abs(cfg.angular_vel_max), @abs(cfg.angular_vel_max));
            const pos = cfg.position.add(offset);
            const vel = dir.scale(speed);

            self.initial_sizes[slot] = size;
            self.particles[slot] = .{
                .pos_age = .{ pos.x, pos.y, if (cfg.is_2d) 0.0 else pos.z, 0.0 },
                .vel_life = .{ vel.x, vel.y, if (cfg.is_2d) 0.0 else vel.z, life },
                .color = .{ init_color.r, init_color.g, init_color.b, init_color.a },
                .size_rot_aux = .{ size, rot, ang_vel, 0.0 },
            };
        }
    }

    fn sampleColorLut(self: *const CpuParticleEmitter, t: f32) [4]f32 {
        const idx_f = std.math.clamp(t, 0.0, 1.0) * @as(f32, @floatFromInt(types.lut_resolution - 1));
        const idx0: usize = @intFromFloat(idx_f);
        const idx1 = @min(idx0 + 1, types.lut_resolution - 1);
        const f = idx_f - @as(f32, @floatFromInt(idx0));
        const a = self.color_lut[idx0];
        const b = self.color_lut[idx1];
        return .{
            a[0] + (b[0] - a[0]) * f,
            a[1] + (b[1] - a[1]) * f,
            a[2] + (b[2] - a[2]) * f,
            a[3] + (b[3] - a[3]) * f,
        };
    }

    fn sampleSizeLut(self: *const CpuParticleEmitter, t: f32) f32 {
        const idx_f = std.math.clamp(t, 0.0, 1.0) * @as(f32, @floatFromInt(types.lut_resolution - 1));
        const idx0: usize = @intFromFloat(idx_f);
        const idx1 = @min(idx0 + 1, types.lut_resolution - 1);
        const f = idx_f - @as(f32, @floatFromInt(idx0));
        return self.size_lut[idx0] + (self.size_lut[idx1] - self.size_lut[idx0]) * f;
    }

    fn stepRange(self: *CpuParticleEmitter, start: usize, end: usize, dt: f32) void {
        const cfg = self.config;
        const f = cfg.forces;
        const drag_mul = @exp(-@max(f.drag, 0.0) * dt);
        const total_frames: f32 = @floatFromInt(@max(cfg.flipbook.total_frames, 1));
        const vortex_axis = if (f.vortex_axis.lengthSq() > 1e-6) f.vortex_axis.normalize() else math.Vec3.unit_y;

        for (self.particles[start..end], start..) |*p, idx| {
            const life = p.vel_life[3];
            if (life <= 0.0 or p.pos_age[3] >= life) continue;
            const age = p.pos_age[3] + dt;
            if (age >= life) {
                p.pos_age[3] = age;
                continue;
            }

            var pos = math.Vec3.init(p.pos_age[0], p.pos_age[1], p.pos_age[2]);
            var vel = math.Vec3.init(p.vel_life[0], p.vel_life[1], p.vel_life[2]);

            vel = vel.add(f.gravity.scale(dt));

            if (@abs(f.curl_strength) > 1e-5) {
                const np = math.Vec3.init(
                    pos.x * f.curl_frequency,
                    pos.y * f.curl_frequency + self.time_s * f.curl_speed,
                    pos.z * f.curl_frequency,
                );
                var cn = curlNoise3D(np);
                if (cfg.is_2d) cn.z = 0.0;
                vel = vel.add(cn.scale(f.curl_strength * dt));
            }

            if (@abs(f.attractor_strength) > 1e-5) {
                const to_attr = f.attractor_pos.sub(pos);
                const d2 = @max(to_attr.lengthSq(), 0.25);
                if (to_attr.lengthSq() > 1e-8) {
                    vel = vel.add(to_attr.normalize().scale((f.attractor_strength / d2) * dt));
                }
            }

            if (@abs(f.vortex_strength) > 1e-5) {
                const rel = pos.sub(f.attractor_pos);
                const tang = vortex_axis.cross(rel);
                if (tang.lengthSq() > 1e-6) {
                    vel = vel.add(tang.normalize().scale(f.vortex_strength * dt));
                }
            }

            vel = vel.scale(drag_mul);
            pos = pos.add(vel.scale(dt));
            if (cfg.is_2d) {
                pos.z = 0.0;
                vel.z = 0.0;
            }

            const t_norm = std.math.clamp(age / life, 0.0, 1.0);
            const col = self.sampleColorLut(t_norm);
            const base_sz = @max(self.initial_sizes[idx], 0.001);
            const sz = @max(self.sampleSizeLut(t_norm) * base_sz * cfg.base_size_scale, 0.001);
            const rot = p.size_rot_aux[1] + p.size_rot_aux[2] * dt;
            const frame = if (total_frames > 1.0)
                @min(@floor(std.math.clamp(t_norm * cfg.flipbook.speed, 0.0, 1.0) * total_frames), total_frames - 1.0)
            else
                0.0;

            p.pos_age = .{ pos.x, pos.y, pos.z, age };
            p.vel_life = .{ vel.x, vel.y, vel.z, life };
            p.color = col;
            p.size_rot_aux = .{ sz, rot, p.size_rot_aux[2], frame };
        }
    }

    pub fn update(self: *CpuParticleEmitter, dt_s: f32, job_system: ?*core.JobSystem) !usize {
        if (!std.math.isFinite(dt_s) or dt_s <= 0.0) return self.alive_indices.items.len;
        self.time_s += dt_s;

        if (std.math.isFinite(self.config.emit_rate) and self.config.emit_rate > 0.0) {
            const cap_f: f32 = @floatFromInt(@max(self.particles.len, 1));
            const added = self.config.emit_rate * dt_s;
            if (!std.math.isFinite(self.emit_accum) or self.emit_accum < 0.0) self.emit_accum = 0.0;
            if (!std.math.isFinite(added) or added >= cap_f) {
                self.emit_accum = cap_f;
            } else {
                self.emit_accum = std.math.clamp(self.emit_accum + added, 0.0, cap_f);
            }
            const spawn_n: u32 = @intFromFloat(@floor(std.math.clamp(self.emit_accum, 0.0, cap_f)));
            if (spawn_n > 0) {
                self.emit_accum = @max(0.0, self.emit_accum - @as(f32, @floatFromInt(spawn_n)));
                self.emitBurst(spawn_n);
            }
        }

        const n = self.particles.len;
        if (job_system) |js| {
            if (n >= 512 and js.workerCount() > 0) {
                const Ctx = struct {
                    emitter: *CpuParticleEmitter,
                    dt: f32,
                    fn run(c: *@This(), range_start: usize, range_end: usize) void {
                        c.emitter.stepRange(range_start, range_end, c.dt);
                    }
                };
                var ctx: Ctx = .{ .emitter = self, .dt = dt_s };
                try js.parallelFor(n, 256, &ctx, Ctx.run);
            } else {
                self.stepRange(0, n, dt_s);
            }
        } else {
            self.stepRange(0, n, dt_s);
        }

        self.alive_indices.clearRetainingCapacity();
        for (self.particles, 0..) |p, i| {
            if (p.vel_life[3] > 0.0 and p.pos_age[3] < p.vel_life[3]) {
                try self.alive_indices.append(self.gpa, @intCast(i));
            }
        }
        return self.alive_indices.items.len;
    }

    pub fn aliveCount(self: *const CpuParticleEmitter) usize {
        return self.alive_indices.items.len;
    }
};

test "CpuParticleEmitter.update guards non-finite and huge emit_rate without panicking" {
    const gpa = std.testing.allocator;
    var emitter = try CpuParticleEmitter.init(gpa, .{ .max_particles = 16, .emit_rate = 0.0 }, 42);
    defer emitter.deinit();

    const bad_rates = [_]f32{ std.math.inf(f32), std.math.nan(f32), -5.0, 1.0e30 };
    for (bad_rates) |r| {
        emitter.config.emit_rate = r;
        _ = try emitter.update(1.0 / 60.0, null);
        try std.testing.expect(std.math.isFinite(emitter.emit_accum));
    }
    try std.testing.expect(emitter.aliveCount() <= 16);
}
