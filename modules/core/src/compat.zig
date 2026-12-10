//! Zig pre-1.0 compatibility quarantine layer.
//!
//! Higher Gamique modules MUST route volatile Zig `std` APIs (`std.Io`, clocks,
//! file reads, compiler/target metadata, stdout streaming) through this module.
//! When Zig upgrades across minor versions (`0.17` -> `0.18` -> `1.0`), only this
//! file needs updating rather than the entire engine.

const std = @import("std");

pub const Io = std.Io;
pub const Timestamp = std.Io.Timestamp;
pub const Duration = std.Io.Duration;
pub const SourceLocation = std.lang.SourceLocation;
pub const Optimize = std.lang.Optimize;
pub const ProcessInit = std.process.Init;

/// Monotonic awake clock timestamp suitable for frame deltas and profiling.
pub inline fn now(io: Io) Timestamp {
    return std.Io.Clock.awake.now(io);
}

/// Elapsed nanoseconds between two monotonic timestamps (clamped >= 0).
pub inline fn elapsedNs(start: Timestamp, end: Timestamp) u64 {
    const ns = start.durationTo(end).toNanoseconds();
    if (ns <= 0) return 0;
    return @intCast(ns);
}

/// Elapsed seconds as `f64` between two monotonic timestamps.
pub inline fn elapsedSeconds(start: Timestamp, end: Timestamp) f64 {
    return @as(f64, @floatFromInt(elapsedNs(start, end))) / @as(f64, @floatFromInt(std.time.ns_per_s));
}

/// Writes raw bytes to stdout via explicit `std.Io`.
pub fn writeStdout(io: Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

/// Formats and flushes a message to stdout using a stack buffer.
pub fn printStdout(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [2048]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buf);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

/// Reads an entire file from CWD into a newly allocated slice, enforcing `max_bytes`.
pub fn readFileAlloc(
    io: Io,
    gpa: std.mem.Allocator,
    file_path: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);

    const st = try file.stat(io);
    if (st.size > max_bytes) return error.FileTooBig;
    const len: usize = @intCast(st.size);

    const out = try gpa.alloc(u8, len);
    errdefer gpa.free(out);

    var reader = file.reader(io, &.{});
    reader.interface.readSliceAll(out) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.Unexpected,
        error.EndOfStream => return error.UnexpectedEndOfStream,
    };
    return out;
}

test "compat monotonic clock advances non-negatively" {
    const io = std.testing.io;
    const t0 = now(io);
    const t1 = now(io);
    try std.testing.expect(elapsedNs(t0, t1) >= 0);
    try std.testing.expect(elapsedSeconds(t0, t1) >= 0.0);
}
