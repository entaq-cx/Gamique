//! `gamique_sdl3` — Isolated, zero-`@cImport` SDL 3.4.x + `SDL_GPU` bindings.

const std = @import("std");

pub const c = @import("c_api.zig");
pub const gpu = @import("gpu.zig");

pub const Error = gpu.Error;

test {
    std.testing.refAllDecls(@This());
}
