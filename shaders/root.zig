//! Embedded AOT-compiled cross-platform shader bundles (`SPIR-V`, `DXIL`, `MSL`).
//!
//! Regenerate after editing `shaders/src/*.hlsl` by running:
//!   `zig build shaders`

const render2d = @import("gamique_render2d");
const render3d = @import("gamique_render3d");

pub const sprite2d_bundle: render2d.ShaderBundle = .{
    .vertex = .{
        .stage = .vertex,
        .entrypoint = "main",
        .spirv = @embedFile("compiled/sprite2d.vert.spv"),
        .dxil = @embedFile("compiled/sprite2d.vert.dxil"),
        .msl = @embedFile("compiled/sprite2d.vert.msl"),
        .num_uniform_buffers = 1,
    },
    .fragment = .{
        .stage = .fragment,
        .entrypoint = "main",
        .spirv = @embedFile("compiled/sprite2d.frag.spv"),
        .dxil = @embedFile("compiled/sprite2d.frag.dxil"),
        .msl = @embedFile("compiled/sprite2d.frag.msl"),
        .num_uniform_buffers = 0,
    },
};

pub const mesh3d_basic_bundle: render3d.ShaderBundle = .{
    .vertex = .{
        .stage = .vertex,
        .entrypoint = "main",
        .spirv = @embedFile("compiled/mesh3d_basic.vert.spv"),
        .dxil = @embedFile("compiled/mesh3d_basic.vert.dxil"),
        .msl = @embedFile("compiled/mesh3d_basic.vert.msl"),
        .num_uniform_buffers = 1,
    },
    .fragment = .{
        .stage = .fragment,
        .entrypoint = "main",
        .spirv = @embedFile("compiled/mesh3d_basic.frag.spv"),
        .dxil = @embedFile("compiled/mesh3d_basic.frag.dxil"),
        .msl = @embedFile("compiled/mesh3d_basic.frag.msl"),
        .num_uniform_buffers = 1,
    },
};
