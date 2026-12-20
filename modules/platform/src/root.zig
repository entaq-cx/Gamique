//! `gamique_platform` — Window lifecycle, snapshot input, and deterministic frame clock.

const std = @import("std");
const build_options = @import("gamique_options");

pub const input = @import("input.zig");
pub const desktop = @import("desktop.zig");
pub const clock = @import("clock.zig");
pub const window = @import("window.zig");
pub const web = @import("web.zig");

pub const Key = input.Key;
pub const MouseButton = input.MouseButton;
pub const GamepadButton = input.GamepadButton;
pub const GamepadAxis = input.GamepadAxis;
pub const GamepadState = input.GamepadState;
pub const TextInputEvent = input.TextInputEvent;
pub const TextEditingEvent = input.TextEditingEvent;
pub const DropEventKind = input.DropEventKind;
pub const DropEvent = input.DropEvent;
pub const InputState = input.InputState;
pub const normalizeGamepadAxis = input.normalizeGamepadAxis;
pub const CursorShape = desktop.CursorShape;
pub const HitTestRegion = desktop.HitTestRegion;
pub const HitTestCallback = desktop.HitTestCallback;
pub const TextInputRect = desktop.TextInputRect;
pub const FileDialogFilter = desktop.FileDialogFilter;
pub const FileDialogKind = desktop.FileDialogKind;
pub const FileDialogResponse = desktop.FileDialogResponse;
pub const FileDialogCallback = desktop.FileDialogCallback;
pub const FrameClock = clock.FrameClock;
pub const WindowDesc = window.WindowDesc;
pub const PollResult = window.PollResult;
pub const SdlWindow = window.SdlWindow;
pub const MockWindow = window.MockWindow;
pub const WebWindow = web.WebWindow;
pub const MainLoopRunner = web.MainLoopRunner;

/// Comptime-selected Window implementation (`SdlWindow` for desktop, `WebWindow` for WebGPU, `MockWindow` for headless `-Drhi=null`).
pub const Window = switch (build_options.rhi_backend) {
    .sdl3 => SdlWindow,
    .webgpu => WebWindow,
    .null => MockWindow,
};

pub const pollEventsMulti = Window.pollEventsMulti;

test {
    _ = input;
    _ = clock;
    _ = window;
    _ = web;
}
