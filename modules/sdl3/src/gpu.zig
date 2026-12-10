//! Idiomatic Zig error helpers over raw `SDL_GPU` C calls.

const std = @import("std");
const core = @import("gamique_core");
const c = @import("c_api.zig");

pub const Error = error{
    InitFailed,
    WindowCreationFailed,
    GpuDeviceCreationFailed,
    SwapchainClaimFailed,
    SwapchainAcquireFailed,
    CommandBufferFailed,
    BufferCreationFailed,
    TextureCreationFailed,
    ShaderCreationFailed,
    PipelineCreationFailed,
    TransferMapFailed,
    PassCreationFailed,
    SubmitFailed,
};

pub fn logLastError(comptime context: []const u8) void {
    const err_str = std.mem.span(c.SDL_GetError());
    core.log.sdl3.err("{s}: {s}", .{ context, err_str });
}

pub fn check(ok: bool, comptime context: []const u8, err_val: Error) Error!void {
    if (!ok) {
        logLastError(context);
        return err_val;
    }
}

pub fn checkPtr(comptime T: type, ptr: ?T, comptime context: []const u8, err_val: Error) Error!T {
    return ptr orelse {
        logLastError(context);
        return err_val;
    };
}
