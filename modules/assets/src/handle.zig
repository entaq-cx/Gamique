//! Generation-safe asset handles, type IDs, and asset lifecycle states.

const std = @import("std");
const core = @import("gamique_core");

pub const AssetTag = struct {};
pub const AssetId = core.Handle(AssetTag);
pub const AssetTypeId = u64;

/// Computes a deterministic 64-bit FNV-1a type identifier for an asset type `T`.
pub fn assetTypeId(comptime T: type) AssetTypeId {
    return comptime fnv1a64(@typeName(T));
}

pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

/// Typed generational asset handle wrapping an `AssetId`.
pub fn AssetHandle(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const AssetType = T;
        pub const type_id: AssetTypeId = assetTypeId(T);

        id: AssetId = .invalid,

        pub const invalid: Self = .{ .id = .invalid };

        pub inline fn isValid(self: Self) bool {
            return self.id.isValid();
        }

        pub inline fn eql(a: Self, b: Self) bool {
            return a.id.eql(b.id);
        }

        pub inline fn raw(self: Self) AssetId {
            return self.id;
        }

        pub inline fn fromRaw(id: AssetId) Self {
            return .{ .id = id };
        }
    };
}

pub const AssetState = enum(u8) {
    unloaded = 0,
    queued = 1,
    loading = 2,
    waiting_deps = 3,
    ready = 4,
    failed = 5,
    reloading = 6,
};

pub const LoadPriority = enum(u8) {
    low = 0,
    normal = 1,
    high = 2,
    immediate = 3,
};

test "AssetHandle typed wrappers preserve generational IDs and unique type IDs" {
    const TypeA = struct { a: u32 };
    const TypeB = struct { b: u32 };
    try std.testing.expect(assetTypeId(TypeA) != assetTypeId(TypeB));
    try std.testing.expectEqual(assetTypeId(TypeA), AssetHandle(TypeA).type_id);

    const h_invalid = AssetHandle(TypeA).invalid;
    try std.testing.expect(!h_invalid.isValid());

    const h = AssetHandle(TypeA).fromRaw(.{ .index = 7, .generation = 3 });
    try std.testing.expect(h.isValid());
    try std.testing.expect(h.eql(AssetHandle(TypeA).fromRaw(h.raw())));
}
