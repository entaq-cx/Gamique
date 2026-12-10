//! Generational ECS Entity handle (64-bit packed `index` + `generation`).

const std = @import("std");
const core = @import("gamique_core");

const EntityTag = struct {};
pub const Entity = core.Handle(EntityTag);

test "Entity invalid sentinel and bitcast equality" {
    try std.testing.expect(!Entity.invalid.isValid());
    const e: Entity = .{ .index = 7, .generation = 1 };
    try std.testing.expect(e.isValid());
    try std.testing.expect(e.eql(Entity.fromU64(e.toU64())));
}
