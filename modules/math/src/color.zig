//! Linear / sRGB RGBA color utilities (`extern struct` matching GPU float4 layout).

const std = @import("std");

pub const Color = extern struct {
    r: f32 = 1.0,
    g: f32 = 1.0,
    b: f32 = 1.0,
    a: f32 = 1.0,

    pub const white: Color = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 };
    pub const black: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 };
    pub const transparent: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 };
    pub const red: Color = .{ .r = 0.95, .g = 0.22, .b = 0.24, .a = 1.0 };
    pub const green: Color = .{ .r = 0.18, .g = 0.85, .b = 0.45, .a = 1.0 };
    pub const blue: Color = .{ .r = 0.20, .g = 0.52, .b = 0.96, .a = 1.0 };
    pub const cornflower_blue: Color = .{ .r = 0.392, .g = 0.584, .b = 0.929, .a = 1.0 };
    pub const slate_dark: Color = .{ .r = 0.075, .g = 0.090, .b = 0.125, .a = 1.0 };
    pub const amber: Color = .{ .r = 0.96, .g = 0.68, .b = 0.16, .a = 1.0 };

    pub inline fn rgba(r: f32, g: f32, b: f32, a: f32) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub inline fn rgb(r: f32, g: f32, b: f32) Color {
        return .{ .r = r, .g = g, .b = b, .a = 1.0 };
    }

    pub fn fromRgba8(r: u8, g: u8, b: u8, a: u8) Color {
        return .{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b)) / 255.0,
            .a = @as(f32, @floatFromInt(a)) / 255.0,
        };
    }

    pub fn toRgba8(c: Color) [4]u8 {
        return .{
            @intFromFloat(std.math.clamp(c.r, 0.0, 1.0) * 255.0 + 0.5),
            @intFromFloat(std.math.clamp(c.g, 0.0, 1.0) * 255.0 + 0.5),
            @intFromFloat(std.math.clamp(c.b, 0.0, 1.0) * 255.0 + 0.5),
            @intFromFloat(std.math.clamp(c.a, 0.0, 1.0) * 255.0 + 0.5),
        };
    }

    fn channelSrgbToLinear(c: f32) f32 {
        if (c <= 0.04045) return c / 12.92;
        return std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }

    fn channelLinearToSrgb(c: f32) f32 {
        if (c <= 0.0031308) return c * 12.92;
        return 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
    }

    pub fn srgbToLinear(c: Color) Color {
        return .{
            .r = channelSrgbToLinear(c.r),
            .g = channelSrgbToLinear(c.g),
            .b = channelSrgbToLinear(c.b),
            .a = c.a,
        };
    }

    pub fn linearToSrgb(c: Color) Color {
        return .{
            .r = channelLinearToSrgb(c.r),
            .g = channelLinearToSrgb(c.g),
            .b = channelLinearToSrgb(c.b),
            .a = c.a,
        };
    }
};

test "Color sRGB <-> linear roundtrip" {
    const orig = Color.fromRgba8(180, 92, 40, 255);
    const roundtrip = orig.srgbToLinear().linearToSrgb();
    try std.testing.expectApproxEqAbs(orig.r, roundtrip.r, 1e-4);
    try std.testing.expectApproxEqAbs(orig.g, roundtrip.g, 1e-4);
    try std.testing.expectApproxEqAbs(orig.b, roundtrip.b, 1e-4);
}
