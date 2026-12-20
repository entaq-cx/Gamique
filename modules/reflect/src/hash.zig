//! Deterministic 64-bit FNV-1a type identity replacing pointer-address `typeId(T)`.

const std = @import("std");

pub const TypeHash = enum(u64) {
    invalid = 0,
    _,

    pub inline fn isValid(self: TypeHash) bool {
        return self != .invalid;
    }

    pub inline fn eql(a: TypeHash, b: TypeHash) bool {
        return a == b;
    }

    pub inline fn toU64(self: TypeHash) u64 {
        return @intFromEnum(self);
    }

    pub inline fn fromU64(raw: u64) TypeHash {
        return @enumFromInt(raw);
    }
};

pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

/// Returns `T.reflect_name` if declared on a struct/enum/union, otherwise `@typeName(T)`.
pub fn canonicalTypeName(comptime T: type) []const u8 {
    const info = @typeInfo(T);
    if ((info == .@"struct" or info == .@"enum" or info == .@"union") and @hasDecl(T, "reflect_name")) {
        return T.reflect_name;
    }
    return @typeName(T);
}

pub fn typeHashFromName(name: []const u8) TypeHash {
    const h = fnv1a64(name);
    return @enumFromInt(if (h == 0) @as(u64, 1) else h);
}

/// Stable compile-time FNV-1a hash of `T`'s canonical type name (never `.invalid`).
pub inline fn typeHash(comptime T: type) TypeHash {
    return comptime typeHashFromName(canonicalTypeName(T));
}

test "TypeHash is deterministic, non-zero, and honors reflect_name" {
    const A = struct { x: f32 };
    const B = struct { x: f32 };
    const Custom = struct {
        pub const reflect_name: []const u8 = "gamique.reflect.Custom";
        v: u32,
    };

    try std.testing.expect(typeHash(A).isValid());
    try std.testing.expect(!typeHash(A).eql(typeHash(B)));
    try std.testing.expect(!typeHash(A).eql(.invalid));
    try std.testing.expectEqual(typeHashFromName("gamique.reflect.Custom"), typeHash(Custom));
    try std.testing.expectEqual(typeHash(Custom), TypeHash.fromU64(typeHash(Custom).toU64()));
}
