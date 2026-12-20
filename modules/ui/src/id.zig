//! Hierarchical 64-bit FNV-1a UI identity (`UiId`) and scope stack.
//!
//! Supports Dear ImGui-style `##` and `###` label disambiguation:
//! - `"Delete##entity_42"` displays `"Delete"` and hashes the full string.
//! - `"Inspector##id###stable_key"` displays `"Inspector"` and hashes `"stable_key"`.

const std = @import("std");

pub const UiId = enum(u64) {
    none = 0,
    _,

    const fnv_offset: u64 = 0xcbf29ce484222325;
    const fnv_prime: u64 = 0x100000001b3;

    pub fn hash(seed: UiId, bytes: []const u8) UiId {
        var h: u64 = if (seed == .none) fnv_offset else @backingInt(seed);
        for (bytes) |b| {
            h ^= b;
            h *%= fnv_prime;
        }
        return if (h == 0) @fromBackingInt(1) else @fromBackingInt(h);
    }

    pub fn hashIndex(seed: UiId, index: u64) UiId {
        const bytes = std.mem.asBytes(&index);
        return hash(seed, bytes);
    }

    pub fn fromLabel(seed: UiId, raw_label: []const u8) UiId {
        const parsed = parseLabel(raw_label);
        return hash(seed, parsed.id_key);
    }

    pub inline fn isValid(self: UiId) bool {
        return self != .none;
    }

    pub inline fn eql(a: UiId, b: UiId) bool {
        return a == b;
    }
};

pub const ParsedLabel = struct {
    display: []const u8,
    id_key: []const u8,
};

/// Splits a raw UI label into its visible display prefix and its hash key.
/// - `"foo"` -> display `"foo"`, key `"foo"`
/// - `"foo##bar"` -> display `"foo"`, key `"foo##bar"`
/// - `"foo###bar"` -> display `"foo"`, key `"bar"`
pub fn parseLabel(raw: []const u8) ParsedLabel {
    if (std.mem.indexOf(u8, raw, "###")) |idx| {
        return .{
            .display = raw[0..idx],
            .id_key = raw[idx + 3 ..],
        };
    }
    if (std.mem.indexOf(u8, raw, "##")) |idx| {
        return .{
            .display = raw[0..idx],
            .id_key = raw,
        };
    }
    return .{
        .display = raw,
        .id_key = raw,
    };
}

/// Fixed-capacity hierarchical ID scope stack (zero heap allocations).
pub const IdStack = struct {
    pub const max_depth: usize = 64;

    stack: [max_depth]UiId = @splat(.none),
    depth: usize = 0,

    pub fn reset(self: *IdStack) void {
        self.depth = 0;
    }

    pub inline fn top(self: *const IdStack) UiId {
        return if (self.depth == 0) .none else self.stack[self.depth - 1];
    }

    pub fn push(self: *IdStack, label: []const u8) void {
        const id = UiId.fromLabel(self.top(), label);
        self.pushRaw(id);
    }

    pub fn pushIndex(self: *IdStack, index: u64) void {
        const id = UiId.hashIndex(self.top(), index);
        self.pushRaw(id);
    }

    pub fn pushRaw(self: *IdStack, id: UiId) void {
        if (self.depth < max_depth) {
            self.stack[self.depth] = id;
            self.depth += 1;
        }
    }

    pub fn pop(self: *IdStack) void {
        if (self.depth > 0) {
            self.depth -= 1;
        }
    }

    pub fn makeId(self: *const IdStack, label: []const u8) UiId {
        return UiId.fromLabel(self.top(), label);
    }

    pub fn makeIndexId(self: *const IdStack, index: u64) UiId {
        return UiId.hashIndex(self.top(), index);
    }
};

test "UiId hashing is deterministic, non-zero, and supports ## / ### label syntax" {
    const p0 = parseLabel("Save");
    try std.testing.expectEqualStrings("Save", p0.display);
    try std.testing.expectEqualStrings("Save", p0.id_key);

    const p1 = parseLabel("Delete##entity_42");
    try std.testing.expectEqualStrings("Delete", p1.display);
    try std.testing.expectEqualStrings("Delete##entity_42", p1.id_key);

    const p2 = parseLabel("Count: 5###counter_panel");
    try std.testing.expectEqualStrings("Count: 5", p2.display);
    try std.testing.expectEqualStrings("counter_panel", p2.id_key);

    const a = UiId.fromLabel(.none, "Delete##1");
    const b = UiId.fromLabel(.none, "Delete##2");
    try std.testing.expect(a.isValid());
    try std.testing.expect(a != b);

    const c1 = UiId.fromLabel(.none, "FPS: 60###fps");
    const c2 = UiId.fromLabel(.none, "FPS: 120###fps");
    try std.testing.expectEqual(c1, c2);

    var stack: IdStack = .{};
    stack.push("row");
    stack.pushIndex(7);
    const id_a = stack.makeId("btn");
    stack.pop();
    stack.pushIndex(8);
    const id_b = stack.makeId("btn");
    stack.pop();
    stack.pop();
    try std.testing.expect(id_a != id_b);
    try std.testing.expectEqual(UiId.none, stack.top());
}
