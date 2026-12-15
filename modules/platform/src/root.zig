//! `gamique_platform` — Window lifecycle, snapshot input, and deterministic frame clock.

const std = @import("std");
const build_options = @import("gamique_options");

pub const input = @import("input.zig");
pub const clock = @import("clock.zig");
pub const window = @import("window.zig");

pub const Key = input.Key;
pub const MouseButton = input.MouseButton;
pub const InputState = input.InputState;
pub const FrameClock = clock.FrameClock;
pub const WindowDesc = window.WindowDesc;
pub const PollResult = window.PollResult;
pub const SdlWindow = window.SdlWindow;
pub const MockWindow = window.MockWindow;

/// Comptime-selected Window implementation (`SdlWindow` for desktop, `MockWindow` for headless `-Drhi=null`).
pub const Window = switch (build_options.rhi_backend) {
    .sdl3 => SdlWindow,
    .null => MockWindow,
};

pub const pollEventsMulti = Window.pollEventsMulti;

test {
    _ = input;
    _ = clock;
    _ = window;
}
