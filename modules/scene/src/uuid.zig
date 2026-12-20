//! Stable 128-bit UUIDs and fixed-capacity string aliases for scenes and prefabs.

const std = @import("std");
const reflect = @import("gamique_reflect");

pub const NameStr = reflect.FixedString(64);
pub const PathStr = reflect.FixedString(128);

/// Deterministic 128-bit identifier formatted as lowercase RFC-4122 hex (`8-4-4-4-12`).
pub const Uuid = extern struct {
    pub const reflect_name: []const u8 = "gamique.scene.Uuid";
    pub const reflect_version: u32 = 1;

    bytes: [16]u8 = @splat(0),

    pub const nil: Uuid = .{ .bytes = @splat(0) };

    pub fn fromU64Pair(hi: u64, lo: u64) Uuid {
        var b: [16]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], hi, .big);
        std.mem.writeInt(u64, b[8..16], lo, .big);
        return .{ .bytes = b };
    }

    /// Derives a deterministic non-nil UUID from a 64-bit seed (useful for tests/procedural scenes).
    pub fn fromSeed(seed: u64) Uuid {
        var prng = std.Random.DefaultPrng.init(seed);
        var b: [16]u8 = undefined;
        prng.random().bytes(&b);
        b[6] = (b[6] & 0x0F) | 0x40; // version 4 marker
        b[8] = (b[8] & 0x3F) | 0x80; // RFC variant
        return .{ .bytes = b };
    }

    pub fn generate(rng: std.Random) Uuid {
        var b: [16]u8 = undefined;
        rng.bytes(&b);
        b[6] = (b[6] & 0x0F) | 0x40;
        b[8] = (b[8] & 0x3F) | 0x80;
        return .{ .bytes = b };
    }

    pub fn isNil(self: Uuid) bool {
        return std.mem.eql(u8, &self.bytes, &nil.bytes);
    }

    pub fn eql(a: Uuid, b: Uuid) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn order(a: Uuid, b: Uuid) std.math.Order {
        return std.mem.order(u8, &a.bytes, &b.bytes);
    }

    pub fn toHex(self: Uuid, out: *[36]u8) []const u8 {
        const digits = "0123456789abcdef";
        const b = self.bytes;
        var wi: usize = 0;
        for (0..16) |i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) {
                out[wi] = '-';
                wi += 1;
            }
            out[wi] = digits[b[i] >> 4];
            out[wi + 1] = digits[b[i] & 0x0F];
            wi += 2;
        }
        return out[0..36];
    }

    pub fn parse(text: []const u8) !Uuid {
        const s = std.mem.trim(u8, text, " \t\r\n\"");
        if (s.len != 36) return error.InvalidUuid;
        if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return error.InvalidUuid;
        var out: [16]u8 = undefined;
        var bi: usize = 0;
        var ri: usize = 0;
        while (ri < 36) {
            if (s[ri] == '-') {
                ri += 1;
                continue;
            }
            out[bi] = try std.fmt.parseInt(u8, s[ri .. ri + 2], 16);
            bi += 1;
            ri += 2;
        }
        return .{ .bytes = out };
    }
};

/// Monotonic deterministic UUID generator for scene creation / authoring tools.
pub const UuidGenerator = struct {
    namespace: u64 = 0x4741_4D49_5155_4500, // "GAMIQUE\0"
    counter: u64 = 1,

    pub fn next(self: *UuidGenerator) Uuid {
        const c = self.counter;
        self.counter += 1;
        return Uuid.fromU64Pair(self.namespace, c);
    }
};

test "Uuid formats, parses, compares, and round-trips deterministically" {
    const id = Uuid.fromSeed(0xCAFE_BABE_1234_5678);
    try std.testing.expect(!id.isNil());

    var buf: [36]u8 = undefined;
    const text = id.toHex(&buf);
    const parsed = try Uuid.parse(text);
    try std.testing.expect(id.eql(parsed));
    try std.testing.expectEqual(std.math.Order.eq, id.order(parsed));
    try std.testing.expectError(error.InvalidUuid, Uuid.parse("not-a-uuid"));
}
