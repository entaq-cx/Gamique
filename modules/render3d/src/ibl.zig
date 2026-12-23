//! Image-Based Lighting (IBL): procedural sky cubemap, equirectangular-to-cubemap,
//! CPU & GPU compute split-sum bakers (Irradiance, Prefiltered Env, BRDF LUT).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

pub const IblComputeShaders = struct {
    brdf_lut: rhi.ComputePipelineDesc,
    irradiance: rhi.ComputePipelineDesc,
    prefilter: rhi.ComputePipelineDesc,
};

pub const CubeFaceData = struct {
    size: u32,
    pixels: []f32, // RGBA32F, len = size * size * 4
};

pub const CubemapCpu = struct {
    gpa: Allocator,
    size: u32,
    faces: [6][]f32, // RGBA32F per face

    pub fn init(gpa: Allocator, size: u32) !CubemapCpu {
        var faces: [6][]f32 = undefined;
        var allocated: usize = 0;
        errdefer for (0..allocated) |i| gpa.free(faces[i]);

        const len = @as(usize, size) * @as(usize, size) * 4;
        for (0..6) |i| {
            faces[i] = try gpa.alloc(f32, len);
            @memset(faces[i], 0.0);
            allocated += 1;
        }
        return .{ .gpa = gpa, .size = size, .faces = faces };
    }

    pub fn deinit(self: *CubemapCpu) void {
        for (self.faces) |f| self.gpa.free(f);
    }

    pub fn sampleDir(self: *const CubemapCpu, dir_in: math.Vec3) [4]f32 {
        const dir = dir_in.normalize();
        const ax = @abs(dir.x);
        const ay = @abs(dir.y);
        const az = @abs(dir.z);

        var face: usize = 0;
        var uc: f32 = 0;
        var vc: f32 = 0;
        var ma: f32 = 1.0;

        if (ax >= ay and ax >= az) {
            ma = ax;
            if (dir.x > 0) {
                face = 0;
                uc = -dir.z;
                vc = -dir.y;
            } else {
                face = 1;
                uc = dir.z;
                vc = -dir.y;
            }
        } else if (ay >= az) {
            ma = ay;
            if (dir.y > 0) {
                face = 2;
                uc = dir.x;
                vc = dir.z;
            } else {
                face = 3;
                uc = dir.x;
                vc = -dir.z;
            }
        } else {
            ma = az;
            if (dir.z > 0) {
                face = 4;
                uc = dir.x;
                vc = -dir.y;
            } else {
                face = 5;
                uc = -dir.x;
                vc = -dir.y;
            }
        }

        const u = std.math.clamp(0.5 * (uc / @max(ma, 1e-6) + 1.0), 0.0, 0.9999);
        const v = std.math.clamp(0.5 * (vc / @max(ma, 1e-6) + 1.0), 0.0, 0.9999);
        const px: usize = @intFromFloat(u * @as(f32, @floatFromInt(self.size)));
        const py: usize = @intFromFloat(v * @as(f32, @floatFromInt(self.size)));
        const idx = (py * @as(usize, self.size) + px) * 4;
        return .{
            self.faces[face][idx + 0],
            self.faces[face][idx + 1],
            self.faces[face][idx + 2],
            self.faces[face][idx + 3],
        };
    }
};

pub fn cubeDirection(face: usize, u: f32, v: f32) math.Vec3 {
    const sx = u * 2.0 - 1.0;
    const sy = v * 2.0 - 1.0;
    const dir = switch (face) {
        0 => math.Vec3.init(1.0, -sy, -sx),
        1 => math.Vec3.init(-1.0, -sy, sx),
        2 => math.Vec3.init(sx, 1.0, sy),
        3 => math.Vec3.init(sx, -1.0, -sy),
        4 => math.Vec3.init(sx, -sy, 1.0),
        else => math.Vec3.init(-sx, -sy, -1.0),
    };
    return dir.normalize();
}

/// Generates an HDR procedural sky + warm sun disk + horizon + ground bounce cubemap.
pub fn generateProceduralSkyCubemap(gpa: Allocator, size: u32, sun_dir_in: math.Vec3) !CubemapCpu {
    var cube = try CubemapCpu.init(gpa, size);
    errdefer cube.deinit();

    const sun_dir = sun_dir_in.normalize();
    const fsize: f32 = @floatFromInt(size);

    for (0..6) |face| {
        for (0..size) |y| {
            for (0..size) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5) / fsize;
                const v = (@as(f32, @floatFromInt(y)) + 0.5) / fsize;
                const d = cubeDirection(face, u, v);

                var col: math.Vec3 = undefined;
                if (d.y >= 0.0) {
                    const zenith = math.Vec3.init(0.08, 0.24, 0.62);
                    const horizon = math.Vec3.init(0.55, 0.72, 0.92);
                    const t = std.math.pow(f32, 1.0 - std.math.clamp(d.y, 0.0, 1.0), 2.5);
                    col = zenith.lerp(horizon, t);
                } else {
                    const horizon = math.Vec3.init(0.40, 0.42, 0.46);
                    const ground = math.Vec3.init(0.06, 0.055, 0.05);
                    const t = std.math.clamp(-d.y * 3.0, 0.0, 1.0);
                    col = horizon.lerp(ground, t);
                }

                // Bright HDR sun lobe for realistic specular highlights & bloom
                const sun_cos = @max(d.dot(sun_dir), 0.0);
                const sun_glow = std.math.pow(f32, sun_cos, 32.0) * 1.4 + std.math.pow(f32, sun_cos, 512.0) * 14.0;
                col = col.add(math.Vec3.init(1.0, 0.92, 0.78).scale(sun_glow));

                const idx = (y * size + x) * 4;
                cube.faces[face][idx + 0] = col.x;
                cube.faces[face][idx + 1] = col.y;
                cube.faces[face][idx + 2] = col.z;
                cube.faces[face][idx + 3] = 1.0;
            }
        }
    }
    return cube;
}

/// Converts a linear HDR equirectangular image (`width x height x 4` floats) into a cubemap.
pub fn equirectangularToCubemap(gpa: Allocator, eq_width: u32, eq_height: u32, eq_rgba32f: []const f32, cube_size: u32) !CubemapCpu {
    if (eq_width == 0 or eq_height == 0 or cube_size == 0) return error.InvalidEquirectangular;
    const px_count = std.math.mul(usize, eq_width, eq_height) catch return error.InvalidEquirectangular;
    const req_floats = std.math.mul(usize, px_count, 4) catch return error.InvalidEquirectangular;
    if (eq_rgba32f.len < req_floats) return error.InvalidEquirectangular;

    var cube = try CubemapCpu.init(gpa, cube_size);
    errdefer cube.deinit();

    const fsize: f32 = @floatFromInt(cube_size);
    const fw: f32 = @floatFromInt(eq_width);
    const fh: f32 = @floatFromInt(eq_height);

    for (0..6) |face| {
        for (0..cube_size) |y| {
            for (0..cube_size) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5) / fsize;
                const v = (@as(f32, @floatFromInt(y)) + 0.5) / fsize;
                const d = cubeDirection(face, u, v);

                const theta = std.math.atan2(d.z, d.x);
                const phi = std.math.asin(std.math.clamp(d.y, -1.0, 1.0));
                const eu = theta / std.math.tau + 0.5;
                const ev = 0.5 - phi / std.math.pi;

                const px = @min(@as(u32, @intFromFloat(std.math.clamp(eu, 0.0, 0.9999) * fw)), eq_width - 1);
                const py = @min(@as(u32, @intFromFloat(std.math.clamp(ev, 0.0, 0.9999) * fh)), eq_height - 1);
                const src = (@as(usize, py) * @as(usize, eq_width) + @as(usize, px)) * 4;
                const dst = (y * cube_size + x) * 4;
                @memcpy(cube.faces[face][dst..][0..4], eq_rgba32f[src..][0..4]);
            }
        }
    }
    return cube;
}

fn radicalInverseVdC(bits_in: u32) f32 {
    var bits = bits_in;
    bits = (bits << 16) | (bits >> 16);
    bits = ((bits & 0x55555555) << 1) | ((bits & 0xAAAAAAAA) >> 1);
    bits = ((bits & 0x33333333) << 2) | ((bits & 0xCCCCCCCC) >> 2);
    bits = ((bits & 0x0F0F0F0F) << 4) | ((bits & 0xF0F0F0F0) >> 4);
    bits = ((bits & 0x00FF00FF) << 8) | ((bits & 0xFF00FF00) >> 8);
    return @as(f32, @floatFromInt(bits)) * 2.3283064365386963e-10;
}

fn importanceSampleGGX(xi_x: f32, xi_y: f32, n: math.Vec3, roughness: f32) math.Vec3 {
    const a = roughness * roughness;
    const phi = std.math.tau * xi_x;
    const cos_theta = @sqrt(@max((1.0 - xi_y) / (1.0 + (a * a - 1.0) * xi_y), 0.0));
    const sin_theta = @sqrt(@max(1.0 - cos_theta * cos_theta, 0.0));

    const h = math.Vec3.init(@cos(phi) * sin_theta, @sin(phi) * sin_theta, cos_theta);
    const up = if (@abs(n.z) < 0.999) math.Vec3.unit_z else math.Vec3.unit_x;
    const tangent = up.cross(n).normalize();
    const bitangent = n.cross(tangent);
    return tangent.scale(h.x).add(bitangent.scale(h.y)).add(n.scale(h.z)).normalize();
}

/// CPU diffuse irradiance convolution from an HDR cubemap.
pub fn bakeIrradianceCpu(gpa: Allocator, env: *const CubemapCpu, out_size: u32) !CubemapCpu {
    var out = try CubemapCpu.init(gpa, out_size);
    errdefer out.deinit();

    const fsize: f32 = @floatFromInt(out_size);
    const phi_steps: usize = 24;
    const theta_steps: usize = 8;

    for (0..6) |face| {
        for (0..out_size) |y| {
            for (0..out_size) |x| {
                const n = cubeDirection(face, (@as(f32, @floatFromInt(x)) + 0.5) / fsize, (@as(f32, @floatFromInt(y)) + 0.5) / fsize);
                const up = if (@abs(n.y) < 0.999) math.Vec3.unit_y else math.Vec3.unit_x;
                const right = up.cross(n).normalize();
                const ortho_up = n.cross(right);

                var acc = math.Vec3.zero;
                var samples: f32 = 0.0;
                for (0..phi_steps) |pi_i| {
                    const phi = (@as(f32, @floatFromInt(pi_i)) + 0.5) / @as(f32, @floatFromInt(phi_steps)) * std.math.tau;
                    for (0..theta_steps) |ti| {
                        const theta = (@as(f32, @floatFromInt(ti)) + 0.5) / @as(f32, @floatFromInt(theta_steps)) * (std.math.pi * 0.5);
                        const sin_t = @sin(theta);
                        const cos_t = @cos(theta);
                        const ts = math.Vec3.init(sin_t * @cos(phi), sin_t * @sin(phi), cos_t);
                        const sample_dir = right.scale(ts.x).add(ortho_up.scale(ts.y)).add(n.scale(ts.z));
                        const s = env.sampleDir(sample_dir);
                        acc = acc.add(math.Vec3.init(s[0], s[1], s[2]).scale(cos_t * sin_t));
                        samples += 1.0;
                    }
                }
                const irr = acc.scale(std.math.pi / @max(samples, 1.0));
                const idx = (y * out_size + x) * 4;
                out.faces[face][idx + 0] = irr.x;
                out.faces[face][idx + 1] = irr.y;
                out.faces[face][idx + 2] = irr.z;
                out.faces[face][idx + 3] = 1.0;
            }
        }
    }
    return out;
}

/// CPU prefiltered specular mip convolution.
pub fn bakePrefilteredCpu(gpa: Allocator, env: *const CubemapCpu, out_size: u32, roughness: f32, sample_count: u32) !CubemapCpu {
    var out = try CubemapCpu.init(gpa, out_size);
    errdefer out.deinit();

    const fsize: f32 = @floatFromInt(out_size);
    const n_samples = @max(sample_count, 1);

    for (0..6) |face| {
        for (0..out_size) |y| {
            for (0..out_size) |x| {
                const n = cubeDirection(face, (@as(f32, @floatFromInt(x)) + 0.5) / fsize, (@as(f32, @floatFromInt(y)) + 0.5) / fsize);
                const v = n;
                var acc = math.Vec3.zero;
                var total_w: f32 = 0.0;

                for (0..n_samples) |i| {
                    const xi_x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n_samples));
                    const xi_y = radicalInverseVdC(@intCast(i));
                    const h = importanceSampleGGX(xi_x, xi_y, n, @max(roughness, 0.02));
                    const l = h.scale(2.0 * v.dot(h)).sub(v).normalize();
                    const ndotl = @max(n.dot(l), 0.0);
                    if (ndotl > 0.0) {
                        const s = env.sampleDir(l);
                        acc = acc.add(math.Vec3.init(s[0], s[1], s[2]).scale(ndotl));
                        total_w += ndotl;
                    }
                }
                const col = acc.scale(1.0 / @max(total_w, 1e-4));
                const idx = (y * out_size + x) * 4;
                out.faces[face][idx + 0] = col.x;
                out.faces[face][idx + 1] = col.y;
                out.faces[face][idx + 2] = col.z;
                out.faces[face][idx + 3] = 1.0;
            }
        }
    }
    return out;
}

/// CPU split-sum GGX BRDF integration LUT (`size x size`, RGBA32F -> scale, bias, 0, 1).
pub fn bakeBrdfLutCpu(gpa: Allocator, size: u32, sample_count: u32) ![]f32 {
    const out = try gpa.alloc(f32, @as(usize, size) * @as(usize, size) * 4);
    const fsize: f32 = @floatFromInt(size);
    const n_samples = @max(sample_count, 1);

    for (0..size) |y| {
        const roughness = std.math.clamp((@as(f32, @floatFromInt(y)) + 0.5) / fsize, 0.02, 1.0);
        for (0..size) |x| {
            const ndotv = @max((@as(f32, @floatFromInt(x)) + 0.5) / fsize, 1e-3);
            const v = math.Vec3.init(@sqrt(@max(1.0 - ndotv * ndotv, 0.0)), 0.0, ndotv);
            const n = math.Vec3.unit_z;

            var scale: f32 = 0.0;
            var bias: f32 = 0.0;
            for (0..n_samples) |i| {
                const xi_x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n_samples));
                const xi_y = radicalInverseVdC(@intCast(i));
                const h = importanceSampleGGX(xi_x, xi_y, n, roughness);
                const l = h.scale(2.0 * v.dot(h)).sub(v).normalize();

                const ndotl = @max(l.z, 0.0);
                const ndoth = @max(h.z, 0.0);
                const vdoth = @max(v.dot(h), 0.0);
                if (ndotl > 0.0) {
                    const k = (roughness * roughness) * 0.5;
                    const g_v = ndotv / @max(ndotv * (1.0 - k) + k, 1e-5);
                    const g_l = ndotl / @max(ndotl * (1.0 - k) + k, 1e-5);
                    const g = g_v * g_l;
                    const g_vis = (g * vdoth) / @max(ndoth * ndotv, 1e-5);
                    const fc = std.math.pow(f32, 1.0 - vdoth, 5.0);
                    scale += (1.0 - fc) * g_vis;
                    bias += fc * g_vis;
                }
            }
            const idx = (y * size + x) * 4;
            out[idx + 0] = scale / @as(f32, @floatFromInt(n_samples));
            out[idx + 1] = bias / @as(f32, @floatFromInt(n_samples));
            out[idx + 2] = 0.0;
            out[idx + 3] = 1.0;
        }
    }
    return out;
}

pub fn floatRgbaToHalfRgba(gpa: Allocator, src: []const f32) ![]u8 {
    const out = try gpa.alloc(u8, src.len * 2);
    for (src, 0..) |v, i| {
        const clamped = if (std.math.isFinite(v)) std.math.clamp(v, -65000.0, 65000.0) else 0.0;
        const f16_val: f16 = @floatCast(clamped);
        std.mem.writeInt(u16, out[i * 2 ..][0..2], @bitCast(f16_val), .little);
    }
    return out;
}

pub const IblEnvironment = struct {
    gpa: Allocator,
    env_cube: rhi.TextureHandle = .invalid,
    irradiance_cube: rhi.TextureHandle = .invalid,
    prefiltered_cube: rhi.TextureHandle = .invalid,
    brdf_lut: rhi.TextureHandle = .invalid,
    cube_sampler: rhi.SamplerHandle = .invalid,
    lut_sampler: rhi.SamplerHandle = .invalid,

    prefilter_mip_levels: u32 = 5,
    intensity: f32 = 1.0,
    uploaded: bool = false,

    cpu_env: ?CubemapCpu = null,
    cpu_irr: ?CubemapCpu = null,
    cpu_prefilter_mips: [5]?CubemapCpu = @splat(null),
    cpu_brdf_lut: ?[]f32 = null,
    lut_size: u32 = 64,
    irr_size: u32 = 16,
    pref_size: u32 = 64,

    pub fn initProcedural(
        gpa: Allocator,
        device: *rhi.Device,
        sun_dir: math.Vec3,
    ) !IblEnvironment {
        const env_size: u32 = 64;
        const irr_size: u32 = 16;
        const pref_size: u32 = 64;
        const lut_size: u32 = 64;
        const pref_mips: u32 = 5;

        var env_cpu = try generateProceduralSkyCubemap(gpa, env_size, sun_dir);
        errdefer env_cpu.deinit();
        var irr_cpu = try bakeIrradianceCpu(gpa, &env_cpu, irr_size);
        errdefer irr_cpu.deinit();
        const lut_cpu = try bakeBrdfLutCpu(gpa, lut_size, 32);
        errdefer gpa.free(lut_cpu);

        var pref_mips_cpu: [5]?CubemapCpu = @splat(null);
        errdefer for (&pref_mips_cpu) |*m_opt| {
            if (m_opt.*) |*m| m.deinit();
        };
        for (0..pref_mips) |mip| {
            const msize = @max(pref_size >> @intCast(mip), 4);
            const r = @as(f32, @floatFromInt(mip)) / @as(f32, @floatFromInt(pref_mips - 1));
            pref_mips_cpu[mip] = try bakePrefilteredCpu(gpa, &env_cpu, msize, r, 32);
        }

        const env_tex = try device.createTexture(.{
            .width = env_size,
            .height = env_size,
            .texture_type = .cube,
            .layer_count = 6,
            .format = .rgba16_float,
            .usage = .{ .sampler = true },
            .label = "ibl.env_cube",
        });
        errdefer device.destroyTexture(env_tex);

        const irr_tex = try device.createTexture(.{
            .width = irr_size,
            .height = irr_size,
            .texture_type = .cube,
            .layer_count = 6,
            .format = .rgba16_float,
            .usage = .{ .sampler = true, .compute_storage_write = true },
            .label = "ibl.irradiance_cube",
        });
        errdefer device.destroyTexture(irr_tex);

        const pref_tex = try device.createTexture(.{
            .width = pref_size,
            .height = pref_size,
            .texture_type = .cube,
            .layer_count = 6,
            .mip_levels = pref_mips,
            .format = .rgba16_float,
            .usage = .{ .sampler = true, .compute_storage_write = true },
            .label = "ibl.prefiltered_cube",
        });
        errdefer device.destroyTexture(pref_tex);

        const lut_tex = try device.createTexture(.{
            .width = lut_size,
            .height = lut_size,
            .format = .rgba16_float,
            .usage = .{ .sampler = true, .compute_storage_write = true },
            .label = "ibl.brdf_lut",
        });
        errdefer device.destroyTexture(lut_tex);

        const cube_smp = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "ibl.cube_sampler",
        });
        errdefer device.destroySampler(cube_smp);

        const lut_smp = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .label = "ibl.lut_sampler",
        });

        return .{
            .gpa = gpa,
            .env_cube = env_tex,
            .irradiance_cube = irr_tex,
            .prefiltered_cube = pref_tex,
            .brdf_lut = lut_tex,
            .cube_sampler = cube_smp,
            .lut_sampler = lut_smp,
            .prefilter_mip_levels = pref_mips,
            .cpu_env = env_cpu,
            .cpu_irr = irr_cpu,
            .cpu_prefilter_mips = pref_mips_cpu,
            .cpu_brdf_lut = lut_cpu,
            .lut_size = lut_size,
            .irr_size = irr_size,
            .pref_size = pref_size,
        };
    }

    pub fn deinit(self: *IblEnvironment, device: *rhi.Device) void {
        if (self.env_cube.isValid()) device.destroyTexture(self.env_cube);
        if (self.irradiance_cube.isValid()) device.destroyTexture(self.irradiance_cube);
        if (self.prefiltered_cube.isValid()) device.destroyTexture(self.prefiltered_cube);
        if (self.brdf_lut.isValid()) device.destroyTexture(self.brdf_lut);
        if (self.cube_sampler.isValid()) device.destroySampler(self.cube_sampler);
        if (self.lut_sampler.isValid()) device.destroySampler(self.lut_sampler);

        if (self.cpu_env) |*c| c.deinit();
        if (self.cpu_irr) |*c| c.deinit();
        for (&self.cpu_prefilter_mips) |*m_opt| {
            if (m_opt.*) |*m| m.deinit();
        }
        if (self.cpu_brdf_lut) |b| self.gpa.free(b);
    }

    pub fn uploadIfDirty(self: *IblEnvironment, copy_pass: *rhi.CopyPass) !void {
        if (self.uploaded) return;

        if (self.cpu_env) |*env| {
            for (0..6) |face| {
                const half_bytes = try floatRgbaToHalfRgba(self.gpa, env.faces[face]);
                defer self.gpa.free(half_bytes);
                try copy_pass.uploadTexture(self.env_cube, .{
                    .layer = @intCast(face),
                    .width = env.size,
                    .height = env.size,
                    .cycle = (face == 0),
                }, half_bytes);
            }
            env.deinit();
            self.cpu_env = null;
        }

        if (self.cpu_irr) |*irr| {
            for (0..6) |face| {
                const half_bytes = try floatRgbaToHalfRgba(self.gpa, irr.faces[face]);
                defer self.gpa.free(half_bytes);
                try copy_pass.uploadTexture(self.irradiance_cube, .{
                    .layer = @intCast(face),
                    .width = irr.size,
                    .height = irr.size,
                    .cycle = (face == 0),
                }, half_bytes);
            }
            irr.deinit();
            self.cpu_irr = null;
        }

        for (&self.cpu_prefilter_mips, 0..) |*m_opt, mip| {
            if (m_opt.*) |*pref| {
                for (0..6) |face| {
                    const half_bytes = try floatRgbaToHalfRgba(self.gpa, pref.faces[face]);
                    defer self.gpa.free(half_bytes);
                    try copy_pass.uploadTexture(self.prefiltered_cube, .{
                        .mip_level = @intCast(mip),
                        .layer = @intCast(face),
                        .width = pref.size,
                        .height = pref.size,
                        .cycle = (mip == 0 and face == 0),
                    }, half_bytes);
                }
                pref.deinit();
                m_opt.* = null;
            }
        }

        if (self.cpu_brdf_lut) |lut| {
            const half_bytes = try floatRgbaToHalfRgba(self.gpa, lut);
            defer self.gpa.free(half_bytes);
            try copy_pass.uploadTexture(self.brdf_lut, .{
                .width = self.lut_size,
                .height = self.lut_size,
                .cycle = true,
            }, half_bytes);
            self.gpa.free(lut);
            self.cpu_brdf_lut = null;
        }

        self.uploaded = true;
    }

    /// Dispatches GPU compute shaders (`ibl_brdf_lut`, `ibl_irradiance`, `ibl_prefilter`) to bake
    /// split-sum IBL textures directly on the GPU when compute storage writes are supported.
    pub fn bakeOnGpu(
        self: *IblEnvironment,
        device: *rhi.Device,
        cmd: *rhi.CommandBuffer,
        shaders: IblComputeShaders,
    ) !void {
        const LutParams = extern struct { size_x: u32, size_y: u32, sample_count: u32, pad0: u32 = 0 };
        const IblParams = extern struct { face: u32, face_size: u32, roughness: f32, sample_count: u32 };

        const brdf_pipe = try device.createComputePipeline(shaders.brdf_lut);
        defer device.destroyComputePipeline(brdf_pipe);
        const irr_pipe = try device.createComputePipeline(shaders.irradiance);
        defer device.destroyComputePipeline(irr_pipe);
        const pref_pipe = try device.createComputePipeline(shaders.prefilter);
        defer device.destroyComputePipeline(pref_pipe);

        // 1. BRDF LUT
        {
            var cp = try device.beginComputePass(cmd, .{
                .storage_textures = &.{.{ .texture = self.brdf_lut, .cycle = true }},
                .label = "ibl.bake_brdf_lut",
            });
            defer cp.end();
            cp.bindPipeline(brdf_pipe);
            const u: LutParams = .{ .size_x = self.lut_size, .size_y = self.lut_size, .sample_count = 64 };
            cp.pushUniform(0, std.mem.asBytes(&u));
            cp.dispatch((self.lut_size + 7) / 8, (self.lut_size + 7) / 8, 1);
        }

        // 2. Irradiance cubemap (6 faces)
        for (0..6) |face| {
            var cp = try device.beginComputePass(cmd, .{
                .storage_textures = &.{.{ .texture = self.irradiance_cube, .layer = @intCast(face), .cycle = (face == 0) }},
                .label = "ibl.bake_irradiance",
            });
            defer cp.end();
            cp.bindPipeline(irr_pipe);
            cp.bindSamplers(0, &.{.{ .texture = self.env_cube, .sampler = self.cube_sampler }});
            const u: IblParams = .{ .face = @intCast(face), .face_size = self.irr_size, .roughness = 0.0, .sample_count = 64 };
            cp.pushUniform(0, std.mem.asBytes(&u));
            cp.dispatch((self.irr_size + 7) / 8, (self.irr_size + 7) / 8, 1);
        }

        // 3. Prefiltered specular cubemap (all mips x 6 faces)
        for (0..self.prefilter_mip_levels) |mip| {
            const msize = rhi.types.mipExtent(self.pref_size, @intCast(mip));
            const r = @as(f32, @floatFromInt(mip)) / @as(f32, @floatFromInt(@max(self.prefilter_mip_levels - 1, 1)));
            for (0..6) |face| {
                var cp = try device.beginComputePass(cmd, .{
                    .storage_textures = &.{.{
                        .texture = self.prefiltered_cube,
                        .mip_level = @intCast(mip),
                        .layer = @intCast(face),
                        .cycle = (mip == 0 and face == 0),
                    }},
                    .label = "ibl.bake_prefilter",
                });
                defer cp.end();
                cp.bindPipeline(pref_pipe);
                cp.bindSamplers(0, &.{.{ .texture = self.env_cube, .sampler = self.cube_sampler }});
                const u: IblParams = .{ .face = @intCast(face), .face_size = msize, .roughness = r, .sample_count = 64 };
                cp.pushUniform(0, std.mem.asBytes(&u));
                cp.dispatch((msize + 7) / 8, (msize + 7) / 8, 1);
            }
        }
    }
};

test "IBL procedural sky, irradiance, prefiltered specular, and BRDF LUT bake cleanly" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var ibl = try IblEnvironment.initProcedural(std.testing.allocator, &dev, math.Vec3.init(0.5, 0.8, 0.3));
    defer ibl.deinit(&dev);

    // Verify BRDF LUT energy-conserving range in [0, 1]
    const lut = ibl.cpu_brdf_lut.?;
    const mid = (32 * 64 + 32) * 4;
    try std.testing.expect(lut[mid + 0] > 0.1 and lut[mid + 0] <= 1.0);
    try std.testing.expect(lut[mid + 1] >= 0.0 and lut[mid + 1] <= 1.0);

    // Equirectangular conversion smoke test
    var eq: [8 * 4 * 4]f32 = undefined;
    for (0..8 * 4) |i| {
        eq[i * 4 + 0] = 0.5;
        eq[i * 4 + 1] = 0.7;
        eq[i * 4 + 2] = 0.9;
        eq[i * 4 + 3] = 1.0;
    }
    var eq_cube = try equirectangularToCubemap(std.testing.allocator, 8, 4, &eq, 4);
    defer eq_cube.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), eq_cube.faces[0][1], 1e-5);

    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try ibl.uploadIfDirty(&cp);
    cp.end();
    try dev.submit(&cmd);
    try std.testing.expect(ibl.uploaded);

    // Exercise GPU compute baking pipeline on NullDevice
    const cs_bundle: IblComputeShaders = .{
        .brdf_lut = .{ .spirv = "lut_cs", .num_readwrite_storage_textures = 1, .num_uniform_buffers = 1, .threadcount_x = 8, .threadcount_y = 8 },
        .irradiance = .{ .spirv = "irr_cs", .num_samplers = 1, .num_readwrite_storage_textures = 1, .num_uniform_buffers = 1, .threadcount_x = 8, .threadcount_y = 8 },
        .prefilter = .{ .spirv = "pref_cs", .num_samplers = 1, .num_readwrite_storage_textures = 1, .num_uniform_buffers = 1, .threadcount_x = 8, .threadcount_y = 8 },
    };
    var gpu_cmd = try dev.beginCommandBuffer();
    try ibl.bakeOnGpu(&dev, &gpu_cmd, cs_bundle);
    try dev.submit(&gpu_cmd);
    try std.testing.expect(dev.frameCounters().compute_dispatches > 30);
}

test "equirectangularToCubemap rejects zero dimensions and truncated buffers" {
    const eq: [8 * 4 * 4]f32 = @splat(0.5);
    try std.testing.expectError(error.InvalidEquirectangular, equirectangularToCubemap(std.testing.allocator, 0, 4, &eq, 4));
    try std.testing.expectError(error.InvalidEquirectangular, equirectangularToCubemap(std.testing.allocator, 8, 0, &eq, 4));
    try std.testing.expectError(error.InvalidEquirectangular, equirectangularToCubemap(std.testing.allocator, 8, 4, &eq, 0));
    try std.testing.expectError(error.InvalidEquirectangular, equirectangularToCubemap(std.testing.allocator, 8, 4, eq[0 .. eq.len - 1], 4));
}
