//! Structured subsystem loggers built on `std.log.scoped`.

const std = @import("std");

pub const core = std.log.scoped(.gamique_core);
pub const math = std.log.scoped(.gamique_math);
pub const ecs = std.log.scoped(.gamique_ecs);
pub const sdl3 = std.log.scoped(.gamique_sdl3);
pub const platform = std.log.scoped(.gamique_platform);
pub const rhi = std.log.scoped(.gamique_rhi);
pub const graph = std.log.scoped(.gamique_graph);
pub const render2d = std.log.scoped(.gamique_render2d);
pub const render3d = std.log.scoped(.gamique_render3d);
pub const app = std.log.scoped(.gamique_app);
pub const sandbox = std.log.scoped(.gamique_sandbox);
