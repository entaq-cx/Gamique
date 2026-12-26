//! `gamique_core` — Foundation utilities, Zig pre-1.0 compatibility shim,
//! explicit allocators, generational handle pools, work-stealing job system,
//! logging, and profiling/Tracy bridge.

const std = @import("std");

pub const compat = @import("compat.zig");
pub const log = @import("log.zig");
pub const allocators = @import("allocators.zig");
pub const handle_pool = @import("handle_pool.zig");
pub const tracy = @import("tracy.zig");
pub const profiler = @import("profiler.zig");
pub const jobs = @import("jobs.zig");

pub const Io = compat.Io;
pub const Timestamp = compat.Timestamp;
pub const Duration = compat.Duration;
pub const Mutex = compat.Mutex;
pub const Condition = compat.Condition;
pub const Thread = compat.Thread;
pub const FrameArena = allocators.FrameArena;
pub const TrackingAllocator = allocators.TrackingAllocator;
pub const AllocStats = allocators.AllocStats;
pub const AllocatorRegistry = allocators.AllocatorRegistry;
pub const SubsystemBudget = allocators.SubsystemBudget;
pub const SubsystemSnapshot = allocators.SubsystemSnapshot;
pub const Handle = handle_pool.Handle;
pub const HandlePool = handle_pool.HandlePool;
pub const Profiler = profiler.Profiler;
pub const FrameStats = profiler.FrameStats;
pub const ZoneSample = profiler.ZoneSample;
pub const FrameSample = profiler.FrameSample;
pub const FrameHistory = profiler.FrameHistory;
pub const FrameHistorySummary = profiler.FrameHistorySummary;
pub const JobSystem = jobs.JobSystem;
pub const JobSystemConfig = jobs.JobSystemConfig;
pub const JobCounter = jobs.JobCounter;
pub const JobDesc = jobs.JobDesc;
pub const JobPriority = jobs.JobPriority;
pub const JobStats = jobs.JobStats;
pub const JobFn = jobs.JobFn;

/// Semantic version of Gamique (0.1.0 gated on playable-game readiness; 1.0.0 gated on Zig 1.0.0).
pub const engine_version = struct {
    pub const major: u32 = 0;
    pub const minor: u32 = 0;
    pub const patch: u32 = 10;
    pub const string: [:0]const u8 = "0.0.10-dev";
};

test {
    std.testing.refAllDecls(@This());
}
