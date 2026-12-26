//! Embedded AOT-compiled cross-platform shader bundles (`SPIR-V`, `DXIL`, `MSL`)
//! with build-time JSON reflection metadata and comptime layout verification.
//!
//! Regenerate after editing `shaders/src/*.hlsl` by running:
//!   `zig build shaders`

const rhi = @import("gamique_rhi");
const postprocess = @import("gamique_postprocess");
const debug_draw = @import("gamique_debug_draw");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");
const particles = @import("gamique_particles");
const ui = @import("gamique_ui");
pub const reflection = @import("gamique_shader_reflection");

comptime {
    @setEvalBranchQuota(4000);
    reflection.assertVertexLayout(reflection.sprite2d_vert, &render2d.Render2D.vertex_attributes);
    reflection.assertVertexLayout(reflection.msdf_text_vert, &render2d.MsdfTextRenderer.vertex_attributes);
    reflection.assertVertexLayout(reflection.debug_line_vert, &debug_draw.DebugDraw.vertex_attributes);
    reflection.assertVertexLayout(reflection.mesh3d_basic_vert, &render3d.Render3D.vertex_attributes);
    reflection.assertVertexLayout(reflection.pbr_mesh_vert, &render3d.PbrRenderer.vertex_attributes);
    reflection.assertVertexLayout(reflection.pbr_shadow_vert, &render3d.PbrRenderer.shadow_vertex_attributes);
    reflection.assertVertexLayout(reflection.pbr_shadow_mask_vert, &render3d.PbrRenderer.shadow_mask_vertex_attributes);

    reflection.assertBindings(reflection.sprite2d_vert, 1, 0);
    reflection.assertBindings(reflection.sprite2d_frag, 1, 2);
    reflection.assertBindings(reflection.msdf_text_vert, 1, 0);
    reflection.assertBindings(reflection.msdf_text_frag, 1, 1);
    reflection.assertBindings(reflection.debug_line_vert, 1, 0);
    reflection.assertBindings(reflection.debug_line_frag, 0, 0);
    reflection.assertBindings(reflection.mesh3d_basic_vert, 1, 0);
    reflection.assertBindings(reflection.mesh3d_basic_frag, 1, 0);

    reflection.assertBindings(reflection.fullscreen_vert, 0, 0);
    reflection.assertBindings(reflection.bloom_prefilter_frag, 1, 1);
    reflection.assertBindings(reflection.kawase_down_frag, 1, 1);
    reflection.assertBindings(reflection.kawase_up_frag, 1, 1);
    reflection.assertBindings(reflection.tonemap_frag, 1, 2);
    reflection.assertBindings(reflection.fxaa_frag, 1, 1);

    reflection.assertComputeBindings(reflection.frustum_cull_comp, .{
        .readonly_storage_buffers = 1,
        .readwrite_storage_buffers = 1,
        .uniform_buffers = 1,
        .threadcount_x = 64,
    });
    reflection.assertComputeBindings(reflection.cluster_cull_comp, .{
        .readonly_storage_buffers = 1,
        .readwrite_storage_buffers = 2,
        .uniform_buffers = 1,
        .threadcount_x = 64,
    });
    reflection.assertComputeBindings(reflection.ibl_brdf_lut_comp, .{
        .readwrite_storage_textures = 1,
        .uniform_buffers = 1,
        .threadcount_x = 8,
        .threadcount_y = 8,
    });
    reflection.assertComputeBindings(reflection.ibl_irradiance_comp, .{
        .samplers = 1,
        .readwrite_storage_textures = 1,
        .uniform_buffers = 1,
        .threadcount_x = 8,
        .threadcount_y = 8,
    });
    reflection.assertComputeBindings(reflection.ibl_prefilter_comp, .{
        .samplers = 1,
        .readwrite_storage_textures = 1,
        .uniform_buffers = 1,
        .threadcount_x = 8,
        .threadcount_y = 8,
    });
    reflection.assertResourceBindings(reflection.pbr_shadow_vert, .{
        .uniform_buffers = 1,
        .storage_buffers = 2,
    });
    reflection.assertBindings(reflection.pbr_shadow_frag, 0, 0);
    reflection.assertResourceBindings(reflection.pbr_shadow_mask_vert, .{
        .uniform_buffers = 1,
        .storage_buffers = 2,
    });
    reflection.assertResourceBindings(reflection.pbr_shadow_mask_frag, .{
        .samplers = 1,
        .storage_buffers = 1,
    });
    reflection.assertResourceBindings(reflection.pbr_mesh_vert, .{
        .uniform_buffers = 1,
        .storage_buffers = 2,
    });
    reflection.assertResourceBindings(reflection.pbr_mesh_frag, .{
        .uniform_buffers = 1,
        .samplers = 10,
        .storage_buffers = 5,
    });
    reflection.assertBindings(reflection.skybox_vert, 1, 0);
    reflection.assertBindings(reflection.skybox_frag, 1, 1);

    reflection.assertVertexLayout(reflection.ui_rect_vert, &ui.UiRenderer.rect_vertex_attributes);
    reflection.assertVertexLayout(reflection.ui_curve_vert, &ui.UiRenderer.curve_vertex_attributes);
    reflection.assertBindings(reflection.ui_rect_vert, 1, 0);
    reflection.assertBindings(reflection.ui_rect_frag, 0, 1);
    reflection.assertBindings(reflection.ui_curve_vert, 1, 0);
    reflection.assertBindings(reflection.ui_curve_frag, 0, 0);

    reflection.assertComputeBindings(reflection.particle_emit_comp, .{
        .readwrite_storage_buffers = 2,
        .uniform_buffers = 1,
        .threadcount_x = 64,
    });
    reflection.assertComputeBindings(reflection.particle_sim_comp, .{
        .readonly_storage_buffers = 1,
        .readwrite_storage_buffers = 3,
        .uniform_buffers = 1,
        .threadcount_x = 64,
    });
    reflection.assertResourceBindings(reflection.particle_render_vert, .{
        .uniform_buffers = 1,
        .storage_buffers = 2,
    });
    reflection.assertResourceBindings(reflection.particle_render_frag, .{
        .uniform_buffers = 1,
        .samplers = 2,
    });
    reflection.assertBindings(reflection.editor_pick_vert, 1, 0);
    reflection.assertVertexLayout(reflection.editor_pick_vert, &editor_pick_vertex_attributes);
    reflection.assertBindings(reflection.editor_pick_frag, 1, 0);
    reflection.assertBindings(reflection.editor_mask_frag, 1, 0);
    reflection.assertBindings(reflection.editor_outline_frag, 1, 1);
}

pub const sprite2d_bundle: render2d.ShaderBundle = .{
    .vertex = reflection.toShaderDesc(
        reflection.sprite2d_vert,
        .vertex,
        @embedFile("compiled/sprite2d.vert.spv"),
        @embedFile("compiled/sprite2d.vert.dxil"),
        @embedFile("compiled/sprite2d.vert.msl"),
    ),
    .fragment = reflection.toShaderDesc(
        reflection.sprite2d_frag,
        .fragment,
        @embedFile("compiled/sprite2d.frag.spv"),
        @embedFile("compiled/sprite2d.frag.dxil"),
        @embedFile("compiled/sprite2d.frag.msl"),
    ),
};

pub const mesh3d_basic_bundle: render3d.ShaderBundle = .{
    .vertex = reflection.toShaderDesc(
        reflection.mesh3d_basic_vert,
        .vertex,
        @embedFile("compiled/mesh3d_basic.vert.spv"),
        @embedFile("compiled/mesh3d_basic.vert.dxil"),
        @embedFile("compiled/mesh3d_basic.vert.msl"),
    ),
    .fragment = reflection.toShaderDesc(
        reflection.mesh3d_basic_frag,
        .fragment,
        @embedFile("compiled/mesh3d_basic.frag.spv"),
        @embedFile("compiled/mesh3d_basic.frag.dxil"),
        @embedFile("compiled/mesh3d_basic.frag.msl"),
    ),
};

pub const postprocess_bundle: postprocess.ShaderBundle = .{
    .fullscreen_vert = reflection.toShaderDesc(
        reflection.fullscreen_vert,
        .vertex,
        @embedFile("compiled/fullscreen.vert.spv"),
        @embedFile("compiled/fullscreen.vert.dxil"),
        @embedFile("compiled/fullscreen.vert.msl"),
    ),
    .bloom_prefilter_frag = reflection.toShaderDesc(
        reflection.bloom_prefilter_frag,
        .fragment,
        @embedFile("compiled/bloom_prefilter.frag.spv"),
        @embedFile("compiled/bloom_prefilter.frag.dxil"),
        @embedFile("compiled/bloom_prefilter.frag.msl"),
    ),
    .kawase_down_frag = reflection.toShaderDesc(
        reflection.kawase_down_frag,
        .fragment,
        @embedFile("compiled/kawase_down.frag.spv"),
        @embedFile("compiled/kawase_down.frag.dxil"),
        @embedFile("compiled/kawase_down.frag.msl"),
    ),
    .kawase_up_frag = reflection.toShaderDesc(
        reflection.kawase_up_frag,
        .fragment,
        @embedFile("compiled/kawase_up.frag.spv"),
        @embedFile("compiled/kawase_up.frag.dxil"),
        @embedFile("compiled/kawase_up.frag.msl"),
    ),
    .tonemap_frag = reflection.toShaderDesc(
        reflection.tonemap_frag,
        .fragment,
        @embedFile("compiled/tonemap.frag.spv"),
        @embedFile("compiled/tonemap.frag.dxil"),
        @embedFile("compiled/tonemap.frag.msl"),
    ),
    .fxaa_frag = reflection.toShaderDesc(
        reflection.fxaa_frag,
        .fragment,
        @embedFile("compiled/fxaa.frag.spv"),
        @embedFile("compiled/fxaa.frag.dxil"),
        @embedFile("compiled/fxaa.frag.msl"),
    ),
};

pub const msdf_text_bundle: render2d.MsdfShaderBundle = .{
    .vertex = reflection.toShaderDesc(
        reflection.msdf_text_vert,
        .vertex,
        @embedFile("compiled/msdf_text.vert.spv"),
        @embedFile("compiled/msdf_text.vert.dxil"),
        @embedFile("compiled/msdf_text.vert.msl"),
    ),
    .fragment = reflection.toShaderDesc(
        reflection.msdf_text_frag,
        .fragment,
        @embedFile("compiled/msdf_text.frag.spv"),
        @embedFile("compiled/msdf_text.frag.dxil"),
        @embedFile("compiled/msdf_text.frag.msl"),
    ),
};

pub const debug_line_bundle: debug_draw.ShaderBundle = .{
    .vertex = reflection.toShaderDesc(
        reflection.debug_line_vert,
        .vertex,
        @embedFile("compiled/debug_line.vert.spv"),
        @embedFile("compiled/debug_line.vert.dxil"),
        @embedFile("compiled/debug_line.vert.msl"),
    ),
    .fragment = reflection.toShaderDesc(
        reflection.debug_line_frag,
        .fragment,
        @embedFile("compiled/debug_line.frag.spv"),
        @embedFile("compiled/debug_line.frag.dxil"),
        @embedFile("compiled/debug_line.frag.msl"),
    ),
};

pub const pbr_bundle: render3d.PbrShaderBundle = .{
    .frustum_cull = reflection.toComputePipelineDesc(
        reflection.frustum_cull_comp,
        @embedFile("compiled/frustum_cull.comp.spv"),
        @embedFile("compiled/frustum_cull.comp.dxil"),
        @embedFile("compiled/frustum_cull.comp.msl"),
        "pbr.frustum_cull",
    ),
    .cluster_cull = reflection.toComputePipelineDesc(
        reflection.cluster_cull_comp,
        @embedFile("compiled/cluster_cull.comp.spv"),
        @embedFile("compiled/cluster_cull.comp.dxil"),
        @embedFile("compiled/cluster_cull.comp.msl"),
        "pbr.cluster_cull",
    ),
    .shadow_vert = reflection.toShaderDesc(
        reflection.pbr_shadow_vert,
        .vertex,
        @embedFile("compiled/pbr_shadow.vert.spv"),
        @embedFile("compiled/pbr_shadow.vert.dxil"),
        @embedFile("compiled/pbr_shadow.vert.msl"),
    ),
    .shadow_frag = reflection.toShaderDesc(
        reflection.pbr_shadow_frag,
        .fragment,
        @embedFile("compiled/pbr_shadow.frag.spv"),
        @embedFile("compiled/pbr_shadow.frag.dxil"),
        @embedFile("compiled/pbr_shadow.frag.msl"),
    ),
    .shadow_mask_vert = reflection.toShaderDesc(
        reflection.pbr_shadow_mask_vert,
        .vertex,
        @embedFile("compiled/pbr_shadow_mask.vert.spv"),
        @embedFile("compiled/pbr_shadow_mask.vert.dxil"),
        @embedFile("compiled/pbr_shadow_mask.vert.msl"),
    ),
    .shadow_mask_frag = reflection.toShaderDesc(
        reflection.pbr_shadow_mask_frag,
        .fragment,
        @embedFile("compiled/pbr_shadow_mask.frag.spv"),
        @embedFile("compiled/pbr_shadow_mask.frag.dxil"),
        @embedFile("compiled/pbr_shadow_mask.frag.msl"),
    ),
    .mesh_vert = reflection.toShaderDesc(
        reflection.pbr_mesh_vert,
        .vertex,
        @embedFile("compiled/pbr_mesh.vert.spv"),
        @embedFile("compiled/pbr_mesh.vert.dxil"),
        @embedFile("compiled/pbr_mesh.vert.msl"),
    ),
    .mesh_frag = reflection.toShaderDesc(
        reflection.pbr_mesh_frag,
        .fragment,
        @embedFile("compiled/pbr_mesh.frag.spv"),
        @embedFile("compiled/pbr_mesh.frag.dxil"),
        @embedFile("compiled/pbr_mesh.frag.msl"),
    ),
    .skybox_vert = reflection.toShaderDesc(
        reflection.skybox_vert,
        .vertex,
        @embedFile("compiled/skybox.vert.spv"),
        @embedFile("compiled/skybox.vert.dxil"),
        @embedFile("compiled/skybox.vert.msl"),
    ),
    .skybox_frag = reflection.toShaderDesc(
        reflection.skybox_frag,
        .fragment,
        @embedFile("compiled/skybox.frag.spv"),
        @embedFile("compiled/skybox.frag.dxil"),
        @embedFile("compiled/skybox.frag.msl"),
    ),
};

pub const ibl_compute_bundle: render3d.ibl.IblComputeShaders = .{
    .brdf_lut = reflection.toComputePipelineDesc(
        reflection.ibl_brdf_lut_comp,
        @embedFile("compiled/ibl_brdf_lut.comp.spv"),
        @embedFile("compiled/ibl_brdf_lut.comp.dxil"),
        @embedFile("compiled/ibl_brdf_lut.comp.msl"),
        "ibl.brdf_lut",
    ),
    .irradiance = reflection.toComputePipelineDesc(
        reflection.ibl_irradiance_comp,
        @embedFile("compiled/ibl_irradiance.comp.spv"),
        @embedFile("compiled/ibl_irradiance.comp.dxil"),
        @embedFile("compiled/ibl_irradiance.comp.msl"),
        "ibl.irradiance",
    ),
    .prefilter = reflection.toComputePipelineDesc(
        reflection.ibl_prefilter_comp,
        @embedFile("compiled/ibl_prefilter.comp.spv"),
        @embedFile("compiled/ibl_prefilter.comp.dxil"),
        @embedFile("compiled/ibl_prefilter.comp.msl"),
        "ibl.prefilter",
    ),
};

pub const ui_bundle: ui.UiShaderBundle = .{
    .rect_vert = reflection.toShaderDesc(
        reflection.ui_rect_vert,
        .vertex,
        @embedFile("compiled/ui_rect.vert.spv"),
        @embedFile("compiled/ui_rect.vert.dxil"),
        @embedFile("compiled/ui_rect.vert.msl"),
    ),
    .rect_frag = reflection.toShaderDesc(
        reflection.ui_rect_frag,
        .fragment,
        @embedFile("compiled/ui_rect.frag.spv"),
        @embedFile("compiled/ui_rect.frag.dxil"),
        @embedFile("compiled/ui_rect.frag.msl"),
    ),
    .curve_vert = reflection.toShaderDesc(
        reflection.ui_curve_vert,
        .vertex,
        @embedFile("compiled/ui_curve.vert.spv"),
        @embedFile("compiled/ui_curve.vert.dxil"),
        @embedFile("compiled/ui_curve.vert.msl"),
    ),
    .curve_frag = reflection.toShaderDesc(
        reflection.ui_curve_frag,
        .fragment,
        @embedFile("compiled/ui_curve.frag.spv"),
        @embedFile("compiled/ui_curve.frag.dxil"),
        @embedFile("compiled/ui_curve.frag.msl"),
    ),
    .msdf_vert = msdf_text_bundle.vertex,
    .msdf_frag = msdf_text_bundle.fragment,
};

pub const particles_bundle: particles.ParticleShaderBundle = .{
    .emit_comp = reflection.toComputePipelineDesc(
        reflection.particle_emit_comp,
        @embedFile("compiled/particle_emit.comp.spv"),
        @embedFile("compiled/particle_emit.comp.dxil"),
        @embedFile("compiled/particle_emit.comp.msl"),
        "particles.emit",
    ),
    .sim_comp = reflection.toComputePipelineDesc(
        reflection.particle_sim_comp,
        @embedFile("compiled/particle_sim.comp.spv"),
        @embedFile("compiled/particle_sim.comp.dxil"),
        @embedFile("compiled/particle_sim.comp.msl"),
        "particles.sim",
    ),
    .render_vert = reflection.toShaderDesc(
        reflection.particle_render_vert,
        .vertex,
        @embedFile("compiled/particle_render.vert.spv"),
        @embedFile("compiled/particle_render.vert.dxil"),
        @embedFile("compiled/particle_render.vert.msl"),
    ),
    .render_frag = reflection.toShaderDesc(
        reflection.particle_render_frag,
        .fragment,
        @embedFile("compiled/particle_render.frag.spv"),
        @embedFile("compiled/particle_render.frag.dxil"),
        @embedFile("compiled/particle_render.frag.msl"),
    ),
};

pub const editor_pick_vertex_attributes = [_]rhi.VertexAttribute{
    .{ .location = 0, .buffer_slot = 0, .format = .float3, .offset = 0 },
};

pub const EditorShaderBundle = struct {
    pick_vert: rhi.ShaderDesc,
    pick_frag: rhi.ShaderDesc,
    mask_frag: ?rhi.ShaderDesc = null,
    outline_vert: rhi.ShaderDesc,
    outline_frag: rhi.ShaderDesc,
};

pub const editor_bundle: EditorShaderBundle = .{
    .pick_vert = reflection.toShaderDesc(
        reflection.editor_pick_vert,
        .vertex,
        @embedFile("compiled/editor_pick.vert.spv"),
        @embedFile("compiled/editor_pick.vert.dxil"),
        @embedFile("compiled/editor_pick.vert.msl"),
    ),
    .pick_frag = reflection.toShaderDesc(
        reflection.editor_pick_frag,
        .fragment,
        @embedFile("compiled/editor_pick.frag.spv"),
        @embedFile("compiled/editor_pick.frag.dxil"),
        @embedFile("compiled/editor_pick.frag.msl"),
    ),
    .mask_frag = reflection.toShaderDesc(
        reflection.editor_mask_frag,
        .fragment,
        @embedFile("compiled/editor_mask.frag.spv"),
        @embedFile("compiled/editor_mask.frag.dxil"),
        @embedFile("compiled/editor_mask.frag.msl"),
    ),
    .outline_vert = postprocess_bundle.fullscreen_vert,
    .outline_frag = reflection.toShaderDesc(
        reflection.editor_outline_frag,
        .fragment,
        @embedFile("compiled/editor_outline.frag.spv"),
        @embedFile("compiled/editor_outline.frag.dxil"),
        @embedFile("compiled/editor_outline.frag.msl"),
    ),
};

test "embedded shader bundles are non-empty and match comptime reflection" {
    const std = @import("std");
    const stages = .{
        .{ sprite2d_bundle.vertex, reflection.sprite2d_vert },
        .{ sprite2d_bundle.fragment, reflection.sprite2d_frag },
        .{ mesh3d_basic_bundle.vertex, reflection.mesh3d_basic_vert },
        .{ mesh3d_basic_bundle.fragment, reflection.mesh3d_basic_frag },
        .{ postprocess_bundle.fullscreen_vert, reflection.fullscreen_vert },
        .{ postprocess_bundle.bloom_prefilter_frag, reflection.bloom_prefilter_frag },
        .{ postprocess_bundle.kawase_down_frag, reflection.kawase_down_frag },
        .{ postprocess_bundle.kawase_up_frag, reflection.kawase_up_frag },
        .{ postprocess_bundle.tonemap_frag, reflection.tonemap_frag },
        .{ postprocess_bundle.fxaa_frag, reflection.fxaa_frag },
        .{ msdf_text_bundle.vertex, reflection.msdf_text_vert },
        .{ msdf_text_bundle.fragment, reflection.msdf_text_frag },
        .{ debug_line_bundle.vertex, reflection.debug_line_vert },
        .{ debug_line_bundle.fragment, reflection.debug_line_frag },
        .{ pbr_bundle.shadow_vert, reflection.pbr_shadow_vert },
        .{ pbr_bundle.shadow_frag, reflection.pbr_shadow_frag },
        .{ pbr_bundle.shadow_mask_vert.?, reflection.pbr_shadow_mask_vert },
        .{ pbr_bundle.shadow_mask_frag.?, reflection.pbr_shadow_mask_frag },
        .{ pbr_bundle.mesh_vert, reflection.pbr_mesh_vert },
        .{ pbr_bundle.mesh_frag, reflection.pbr_mesh_frag },
        .{ pbr_bundle.skybox_vert, reflection.skybox_vert },
        .{ pbr_bundle.skybox_frag, reflection.skybox_frag },
        .{ ui_bundle.rect_vert, reflection.ui_rect_vert },
        .{ ui_bundle.rect_frag, reflection.ui_rect_frag },
        .{ ui_bundle.curve_vert, reflection.ui_curve_vert },
        .{ ui_bundle.curve_frag, reflection.ui_curve_frag },
        .{ particles_bundle.render_vert, reflection.particle_render_vert },
        .{ particles_bundle.render_frag, reflection.particle_render_frag },
        .{ editor_bundle.pick_vert, reflection.editor_pick_vert },
        .{ editor_bundle.pick_frag, reflection.editor_pick_frag },
        .{ editor_bundle.mask_frag.?, reflection.editor_mask_frag },
        .{ editor_bundle.outline_vert, reflection.fullscreen_vert },
        .{ editor_bundle.outline_frag, reflection.editor_outline_frag },
    };

    inline for (stages) |pair| {
        const desc = pair[0];
        const refl = pair[1];
        try std.testing.expect(desc.spirv.?.len > 0);
        try std.testing.expect(desc.dxil.?.len > 0);
        try std.testing.expect(desc.msl.?.len > 0);
        try std.testing.expectEqual(refl.samplers, desc.num_samplers);
        try std.testing.expectEqual(refl.storage_textures, desc.num_storage_textures);
        try std.testing.expectEqual(refl.storage_buffers, desc.num_storage_buffers);
        try std.testing.expectEqual(refl.uniform_buffers, desc.num_uniform_buffers);
    }

    const compute_stages = .{
        .{ pbr_bundle.frustum_cull, reflection.frustum_cull_comp },
        .{ pbr_bundle.cluster_cull, reflection.cluster_cull_comp },
        .{ ibl_compute_bundle.brdf_lut, reflection.ibl_brdf_lut_comp },
        .{ ibl_compute_bundle.irradiance, reflection.ibl_irradiance_comp },
        .{ ibl_compute_bundle.prefilter, reflection.ibl_prefilter_comp },
        .{ particles_bundle.emit_comp, reflection.particle_emit_comp },
        .{ particles_bundle.sim_comp, reflection.particle_sim_comp },
    };
    inline for (compute_stages) |pair| {
        const desc = pair[0];
        const refl = pair[1];
        try std.testing.expect(desc.spirv.?.len > 0);
        try std.testing.expect(desc.dxil.?.len > 0);
        try std.testing.expect(desc.msl.?.len > 0);
        try std.testing.expectEqual(refl.samplers, desc.num_samplers);
        try std.testing.expectEqual(refl.readonly_storage_textures, desc.num_readonly_storage_textures);
        try std.testing.expectEqual(refl.readonly_storage_buffers, desc.num_readonly_storage_buffers);
        try std.testing.expectEqual(refl.readwrite_storage_textures, desc.num_readwrite_storage_textures);
        try std.testing.expectEqual(refl.readwrite_storage_buffers, desc.num_readwrite_storage_buffers);
        try std.testing.expectEqual(refl.uniform_buffers, desc.num_uniform_buffers);
    }
}
