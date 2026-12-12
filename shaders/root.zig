//! Embedded AOT-compiled cross-platform shader bundles (`SPIR-V`, `DXIL`, `MSL`)
//! with build-time JSON reflection metadata and comptime layout verification.
//!
//! Regenerate after editing `shaders/src/*.hlsl` by running:
//!   `zig build shaders`

const postprocess = @import("gamique_postprocess");
const debug_draw = @import("gamique_debug_draw");
const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");
pub const reflection = @import("gamique_shader_reflection");

comptime {
    reflection.assertVertexLayout(reflection.sprite2d_vert, &render2d.Render2D.vertex_attributes);
    reflection.assertVertexLayout(reflection.msdf_text_vert, &render2d.MsdfTextRenderer.vertex_attributes);
    reflection.assertVertexLayout(reflection.debug_line_vert, &debug_draw.DebugDraw.vertex_attributes);
    reflection.assertVertexLayout(reflection.mesh3d_basic_vert, &render3d.Render3D.vertex_attributes);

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
