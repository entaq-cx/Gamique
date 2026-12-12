//! `gamique_debug_draw` — Shared 2D & 3D immediate-mode debug draw overlay.

const std = @import("std");

pub const debug_draw = @import("debug_draw.zig");

pub const DebugVertex = debug_draw.DebugVertex;
pub const DebugUniform = debug_draw.DebugUniform;
pub const ShaderBundle = debug_draw.ShaderBundle;
pub const DebugDraw = debug_draw.DebugDraw;

test {
    _ = debug_draw;
}
