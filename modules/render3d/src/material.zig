//! PBR Metallic-Roughness material descriptors and GPU-packed material params.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");

const MaterialTag = struct {};
pub const MaterialHandle = core.Handle(MaterialTag);

pub const AlphaMode = enum {
    opaque_mode,
    mask,
    blend,
};

pub const PbrMaterial = struct {
    base_color_factor: math.Color = math.Color.white,
    metallic_factor: f32 = 0.0,
    roughness_factor: f32 = 0.5,
    occlusion_strength: f32 = 1.0,
    normal_scale: f32 = 1.0,
    emissive_factor: math.Vec3 = math.Vec3.zero,
    alpha_mode: AlphaMode = .opaque_mode,
    alpha_cutoff: f32 = 0.5,
    double_sided: bool = false,
    unlit: bool = false,
    uv_scale: math.Vec2 = math.Vec2.one,
    uv_offset: math.Vec2 = math.Vec2.zero,

    base_color_tex: rhi.TextureHandle = .invalid,
    base_color_sampler: rhi.SamplerHandle = .invalid,
    metallic_roughness_tex: rhi.TextureHandle = .invalid,
    metallic_roughness_sampler: rhi.SamplerHandle = .invalid,
    normal_tex: rhi.TextureHandle = .invalid,
    normal_sampler: rhi.SamplerHandle = .invalid,
    occlusion_tex: rhi.TextureHandle = .invalid,
    occlusion_sampler: rhi.SamplerHandle = .invalid,
    emissive_tex: rhi.TextureHandle = .invalid,
    emissive_sampler: rhi.SamplerHandle = .invalid,

    pub fn toGpuParams(self: PbrMaterial) GpuMaterialParams {
        var flags: u32 = 0;
        if (self.alpha_mode == .mask) flags |= 1;
        if (self.unlit) flags |= 2;

        return .{
            .base_color = .{
                self.base_color_factor.r,
                self.base_color_factor.g,
                self.base_color_factor.b,
                self.base_color_factor.a,
            },
            .mr_ao_alpha = .{
                std.math.clamp(self.metallic_factor, 0.0, 1.0),
                std.math.clamp(self.roughness_factor, 0.04, 1.0),
                std.math.clamp(self.occlusion_strength, 0.0, 1.0),
                self.alpha_cutoff,
            },
            .emissive_flags = .{
                self.emissive_factor.x,
                self.emissive_factor.y,
                self.emissive_factor.z,
                @bitCast(flags),
            },
            .uv_scale_offset = .{
                self.uv_scale.x,
                self.uv_scale.y,
                self.uv_offset.x,
                self.uv_offset.y,
            },
            .extra_params = .{
                self.normal_scale,
                0.0,
                0.0,
                0.0,
            },
        };
    }
};

/// GPU StructuredBuffer payload matching `GpuMaterial` in `pbr_mesh.frag.hlsl` (80 bytes).
pub const GpuMaterialParams = extern struct {
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    mr_ao_alpha: [4]f32 = .{ 0, 0.5, 1, 0.5 },
    emissive_flags: [4]f32 = .{ 0, 0, 0, 0 },
    uv_scale_offset: [4]f32 = .{ 1, 1, 0, 0 },
    extra_params: [4]f32 = .{ 1, 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(GpuMaterialParams) == 80);
}

test "PbrMaterial packs GPU parameters and flags accurately" {
    const mat: PbrMaterial = .{
        .base_color_factor = math.Color.rgba(0.8, 0.4, 0.2, 0.9),
        .metallic_factor = 1.0,
        .roughness_factor = 0.25,
        .normal_scale = 0.65,
        .alpha_mode = .mask,
        .alpha_cutoff = 0.45,
        .emissive_factor = math.Vec3.init(2.0, 1.0, 0.5),
    };
    const gpu = mat.toGpuParams();
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), gpu.base_color[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), gpu.mr_ao_alpha[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), gpu.mr_ao_alpha[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), gpu.extra_params[0], 1e-6);
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @bitCast(gpu.emissive_flags[3])));
}
