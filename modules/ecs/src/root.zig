//! `gamique_ecs` — Optional sparse-set SoA Entity-Component-System.

const std = @import("std");

pub const entity = @import("entity.zig");
pub const store = @import("store.zig");
pub const world = @import("world.zig");
pub const schedule = @import("schedule.zig");
pub const events = @import("events.zig");

pub const Entity = entity.Entity;
pub const ComponentStore = store.ComponentStore;
pub const World = world.World;
pub const typeId = world.typeId;
pub const fnv1a64 = world.fnv1a64;
pub const View2 = world.View2;
pub const View3 = world.View3;
pub const Stage = schedule.Stage;
pub const Schedule = schedule.Schedule;
pub const SystemEntry = schedule.SystemEntry;
pub const SystemFn = schedule.SystemFn;
pub const EventQueue = events.EventQueue;
pub const EventReader = events.EventReader;
pub const EventBus = events.EventBus;

test {
    std.testing.refAllDecls(@This());
}
