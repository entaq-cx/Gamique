//! `gamique_render2d` — Unified GPU-instanced 2D rendering subsystem.

const std = @import("std");

pub const camera2d = @import("camera2d.zig");
pub const batcher = @import("batcher.zig");

pub const Camera2D = camera2d.Camera2D;
pub const QuadVertex = batcher.QuadVertex;
pub const SpriteInstance = batcher.SpriteInstance;
pub const Uniform2D = batcher.Uniform2D;
pub const QuadDesc = batcher.QuadDesc;
pub const DrawBatch = batcher.DrawBatch;
pub const ShaderBundle = batcher.ShaderBundle;
pub const Render2D = batcher.Render2D;

test {
    _ = camera2d;
    _ = batcher;
}
