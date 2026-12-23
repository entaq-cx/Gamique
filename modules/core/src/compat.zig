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
pub const Mutex = std.Io.Mutex;
pub const Condition = std.Io.Condition;
pub const Thread = std.Thread;

/// Sleeps for at least `ns` nanoseconds on the monotonic awake clock.
pub inline fn sleepNs(io: Io, ns: u64) void {
    std.Io.sleep(io, Duration.fromNanoseconds(@intCast(ns)), .awake) catch {};
}

/// Waits on `cond` up to `timeout_ns` nanoseconds using the monotonic awake clock.
pub inline fn condWaitTimeoutNs(cond: *Condition, io: Io, mutex: *Mutex, timeout_ns: u64) void {
    cond.waitTimeout(io, mutex, .{
        .duration = .{
            .raw = Duration.fromNanoseconds(@intCast(timeout_ns)),
            .clock = .awake,
        },
    }) catch {};
}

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

/// Reads an entire file (relative to CWD or absolute) into a newly allocated slice, enforcing `max_bytes`.
pub fn readFileAlloc(
    io: Io,
    gpa: std.mem.Allocator,
    file_path: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = if (std.fs.path.isAbsolute(file_path))
        try std.Io.Dir.openFileAbsolute(io, file_path, .{})
    else
        try std.Io.Dir.cwd().openFile(io, file_path, .{});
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

/// Returns the file modification timestamp in nanoseconds (supports relative or absolute paths).
pub fn fileMtimeNs(io: Io, file_path: []const u8) !i96 {
    var file = if (std.fs.path.isAbsolute(file_path))
        try std.Io.Dir.openFileAbsolute(io, file_path, .{})
    else
        try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    const st = try file.stat(io);
    return st.mtime.toNanoseconds();
}

/// Creates or truncates `file_path` (relative to CWD or absolute) and writes `bytes`.
pub fn writeFileAll(io: Io, file_path: []const u8, bytes: []const u8) !void {
    var file = if (std.fs.path.isAbsolute(file_path))
        try std.Io.Dir.createFileAbsolute(io, file_path, .{})
    else
        try std.Io.Dir.cwd().createFile(io, file_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

pub const RunOutput = struct {
    exited_ok: bool,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *RunOutput, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// Executes a child process with explicit `std.Io` and captures stdout/stderr.
pub fn runCommand(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) !RunOutput {
    const res = try std.process.run(gpa, io, .{ .argv = argv });
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{
        .exited_ok = ok,
        .stdout = res.stdout,
        .stderr = res.stderr,
    };
}

test "compat monotonic clock advances non-negatively" {
    const io = std.testing.io;
    const t0 = now(io);
    const t1 = now(io);
    try std.testing.expect(elapsedNs(t0, t1) >= 0);
    try std.testing.expect(elapsedSeconds(t0, t1) >= 0.0);
}

test "compat file write, read, and mtime helpers round-trip cleanly" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const tmp_path = ".zig-cache/tmp_compat_test.txt";
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    try writeFileAll(io, tmp_path, "gamique-0.0.2");
    const contents = try readFileAlloc(io, std.testing.allocator, tmp_path, 1024);
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("gamique-0.0.2", contents);

    const mtime = try fileMtimeNs(io, tmp_path);
    try std.testing.expect(mtime != 0);
}

test "compat Mutex, Condition, and sleepNs work across threads" {
    const io = std.testing.io;
    const Shared = struct {
        mutex: Mutex = .init,
        cond: Condition = .init,
        ready: bool = false,
    };
    var shared: Shared = .{};
    const worker = try Thread.spawn(.{}, struct {
        fn run(s: *Shared, worker_io: Io) void {
            sleepNs(worker_io, 1_000_000);
            s.mutex.lockUncancelable(worker_io);
            s.ready = true;
            s.cond.signal(worker_io);
            s.mutex.unlock(worker_io);
        }
    }.run, .{ &shared, io });
    defer worker.join();

    shared.mutex.lockUncancelable(io);
    while (!shared.ready) {
        shared.cond.waitUncancelable(io, &shared.mutex);
    }
    try std.testing.expect(shared.ready);
    shared.mutex.unlock(io);
}
