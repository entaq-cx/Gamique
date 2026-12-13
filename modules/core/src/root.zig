//! `gamique_core` — Foundation utilities, Zig pre-1.0 compatibility shim,
//! explicit allocators, generational handle pools, logging, and profiling.

const std = @import("std");

pub const compat = @import("compat.zig");
pub const log = @import("log.zig");
pub const allocators = @import("allocators.zig");
pub const handle_pool = @import("handle_pool.zig");
pub const profiler = @import("profiler.zig");

pub const Io = compat.Io;
pub const Timestamp = compat.Timestamp;
pub const Duration = compat.Duration;
pub const Mutex = compat.Mutex;
pub const Condition = compat.Condition;
pub const Thread = compat.Thread;
pub const FrameArena = allocators.FrameArena;
pub const TrackingAllocator = allocators.TrackingAllocator;
pub const AllocStats = allocators.AllocStats;
pub const Handle = handle_pool.Handle;
pub const HandlePool = handle_pool.HandlePool;
pub const Profiler = profiler.Profiler;
pub const FrameStats = profiler.FrameStats;
pub const ZoneSample = profiler.ZoneSample;

/// Semantic version of Gamique (0.1.0 gated on playable-game readiness; 1.0.0 gated on Zig 1.0.0).
pub const engine_version = struct {
    pub const major: u32 = 0;
    pub const minor: u32 = 0;
    pub const patch: u32 = 5;
    pub const string: [:0]const u8 = "0.0.5-dev";
};

test {
    std.testing.refAllDecls(@This());
}
