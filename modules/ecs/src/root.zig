//! `gamique_ecs` — Optional sparse-set SoA Entity-Component-System.

const std = @import("std");

pub const entity = @import("entity.zig");
pub const store = @import("store.zig");
pub const world = @import("world.zig");
pub const schedule = @import("schedule.zig");

pub const Entity = entity.Entity;
pub const ComponentStore = store.ComponentStore;
pub const World = world.World;
pub const View2 = world.View2;
pub const View3 = world.View3;
pub const Stage = schedule.Stage;
pub const Schedule = schedule.Schedule;
pub const SystemFn = schedule.SystemFn;

test {
    std.testing.refAllDecls(@This());
}
