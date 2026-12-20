//! Automated C-header ABI parity test verifying `tracy.zig` structs against `<tracy/TracyC.h>`.

const std = @import("std");
const tracy = @import("tracy.zig");

const CAbiEntry = extern struct {
    name: [*:0]const u8,
    value: i64,
};

extern "c" fn gamique_tracy_abi_entries(out_count: *usize) [*]const CAbiEntry;

const ZigAbiEntry = struct {
    name: []const u8,
    value: i64,
};

fn eSize(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "sizeof(" ++ name ++ ")", .value = @intCast(@sizeOf(T)) };
}

fn eAlign(comptime name: []const u8, comptime T: type) ZigAbiEntry {
    return .{ .name = "alignof(" ++ name ++ ")", .value = @intCast(@alignOf(T)) };
}

fn eOff(comptime name: []const u8, comptime T: type, comptime field: []const u8) ZigAbiEntry {
    return .{ .name = "offsetof(" ++ name ++ "." ++ field ++ ")", .value = @intCast(@offsetOf(T, field)) };
}

test "tracy.zig C-ABI structs match <tracy/TracyC.h>" {
    const zig_entries = [_]ZigAbiEntry{
        eSize("struct ___tracy_source_location_data", tracy.SourceLocationData),
        eAlign("struct ___tracy_source_location_data", tracy.SourceLocationData),
        eOff("struct ___tracy_source_location_data", tracy.SourceLocationData, "name"),
        eOff("struct ___tracy_source_location_data", tracy.SourceLocationData, "function"),
        eOff("struct ___tracy_source_location_data", tracy.SourceLocationData, "file"),
        eOff("struct ___tracy_source_location_data", tracy.SourceLocationData, "line"),
        eOff("struct ___tracy_source_location_data", tracy.SourceLocationData, "color"),

        eSize("struct ___tracy_c_zone_context", tracy.CZoneCtx),
        eAlign("struct ___tracy_c_zone_context", tracy.CZoneCtx),
        eOff("struct ___tracy_c_zone_context", tracy.CZoneCtx, "id"),
        eOff("struct ___tracy_c_zone_context", tracy.CZoneCtx, "active"),
    };

    var c_count: usize = 0;
    const c_ptr = gamique_tracy_abi_entries(&c_count);
    try std.testing.expectEqual(zig_entries.len, c_count);

    for (zig_entries, 0..) |ze, i| {
        const ce = c_ptr[i];
        const c_name = std.mem.span(ce.name);
        try std.testing.expectEqualStrings(c_name, ze.name);
        try std.testing.expectEqual(ce.value, ze.value);
    }
}
