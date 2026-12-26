//! Zig pre-1.0 compatibility quarantine layer.
//!
//! Higher Gamique modules MUST route volatile Zig `std` APIs (`std.Io`, clocks,
//! file reads, compiler/target metadata, stdout streaming) through this module.
//! When Zig upgrades across minor versions (`0.17` -> `0.18` -> `1.0`), only this
//! file needs updating rather than the entire engine.

const std = @import("std");
const builtin = @import("builtin");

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
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        try std.Io.File.stdout().writeStreamingAll(io, bytes);
    }
}

/// Formats and flushes a message to stdout using a stack buffer.
pub fn printStdout(io: Io, comptime fmt: []const u8, args: anytype) !void {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        var buf: [2048]u8 = undefined;
        var writer = std.Io.File.stdout().writer(io, &buf);
        try writer.interface.print(fmt, args);
        try writer.interface.flush();
    }
}

/// Reads an entire file (relative to CWD or absolute) into a newly allocated slice, enforcing `max_bytes`.
pub fn readFileAlloc(
    io: Io,
    gpa: std.mem.Allocator,
    file_path: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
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
}

/// Returns the file modification timestamp in nanoseconds (supports relative or absolute paths).
pub fn fileMtimeNs(io: Io, file_path: []const u8) !i96 {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        var file = if (std.fs.path.isAbsolute(file_path))
            try std.Io.Dir.openFileAbsolute(io, file_path, .{})
        else
            try std.Io.Dir.cwd().openFile(io, file_path, .{});
        defer file.close(io);
        const st = try file.stat(io);
        return st.mtime.toNanoseconds();
    }
}

/// Creates or truncates `file_path` (relative to CWD or absolute) and writes `bytes`.
pub fn writeFileAll(io: Io, file_path: []const u8, bytes: []const u8) !void {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        var file = if (std.fs.path.isAbsolute(file_path))
            try std.Io.Dir.createFileAbsolute(io, file_path, .{})
        else
            try std.Io.Dir.cwd().createFile(io, file_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
    }
}

/// Deletes `file_path` (relative to CWD or absolute).
pub fn deleteFile(io: Io, file_path: []const u8) !void {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        if (std.fs.path.isAbsolute(file_path)) {
            try std.Io.Dir.deleteFileAbsolute(io, file_path);
        } else {
            try std.Io.Dir.cwd().deleteFile(io, file_path);
        }
    }
}

/// Ensures `dir_path` (relative to CWD or absolute) and all parent directories exist.
pub fn makePath(io: Io, dir_path: []const u8) !void {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        if (dir_path.len == 0) return;
        if (std.fs.path.isAbsolute(dir_path)) {
            if (builtin.os.tag == .windows) {
                if (dir_path.len >= 3 and dir_path[1] == ':' and (dir_path[2] == '\\' or dir_path[2] == '/')) {
                    const root = dir_path[0..3];
                    const rel = std.mem.trimStart(u8, dir_path[3..], "\\/");
                    if (rel.len == 0) return;
                    var root_dir = try std.Io.Dir.openDirAbsolute(io, root, .{});
                    defer root_dir.close(io);
                    root_dir.createDirPath(io, rel) catch |err| switch (err) {
                        error.PathAlreadyExists => {},
                        else => return err,
                    };
                    return;
                }
            }
            const rel = std.mem.trimStart(u8, dir_path, "/\\");
            if (rel.len == 0) return;
            var root_dir = try std.Io.Dir.openDirAbsolute(io, "/", .{});
            defer root_dir.close(io);
            root_dir.createDirPath(io, rel) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            return;
        }
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

/// Streams a file from `src_path` to `dst_path` using a fixed stack buffer,
/// creating parent directories for both relative and absolute destinations.
pub fn copyFile(io: Io, _: std.mem.Allocator, src_path: []const u8, dst_path: []const u8) !void {
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
        var src = if (std.fs.path.isAbsolute(src_path))
            try std.Io.Dir.openFileAbsolute(io, src_path, .{})
        else
            try std.Io.Dir.cwd().openFile(io, src_path, .{});
        defer src.close(io);

        if (std.fs.path.dirname(dst_path)) |dir| {
            try makePath(io, dir);
        }

        var dst = if (std.fs.path.isAbsolute(dst_path))
            try std.Io.Dir.createFileAbsolute(io, dst_path, .{})
        else
            try std.Io.Dir.cwd().createFile(io, dst_path, .{});
        defer dst.close(io);

        var buf: [64 * 1024]u8 = undefined;
        var reader = src.reader(io, &.{});
        while (true) {
            const n = reader.interface.readSliceShort(&buf) catch |err| switch (err) {
                error.ReadFailed => return reader.err orelse error.Unexpected,
            };
            if (n == 0) break;
            try dst.writeStreamingAll(io, buf[0..n]);
        }
    }
}

/// Cross-platform dynamic library loader supporting Windows, Linux, macOS, and stubbed WASM32.
pub const DynLib = struct {
    handle: if (builtin.os.tag == .windows)
        *anyopaque
    else if (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd)
        std.DynLib
    else
        void,

    pub const Error = error{
        FileNotFound,
        OpenFailed,
        UnsupportedPlatform,
        InvalidPath,
    };

    const WinApi = if (builtin.os.tag == .windows) struct {
        const load_library_search_dll_load_dir: u32 = 0x00000100;
        const load_library_search_default_dirs: u32 = 0x00001000;
        extern "kernel32" fn GetFullPathNameW(
            lpFileName: [*:0]const u16,
            nBufferLength: u32,
            lpBuffer: [*]u16,
            lpFilePart: ?*?[*]u16,
        ) callconv(.winapi) u32;
        extern "kernel32" fn LoadLibraryExW(
            lpLibFileName: [*:0]const u16,
            hFile: ?*anyopaque,
            dwFlags: u32,
        ) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
        extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    } else struct {};

    pub fn open(path: []const u8) Error!DynLib {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        if (builtin.os.tag == .windows) {
            var wide_buf: [1024]u16 = undefined;
            const len = std.unicode.utf8ToUtf16Le(&wide_buf, path) catch return error.InvalidPath;
            if (len >= wide_buf.len) return error.InvalidPath;
            wide_buf[len] = 0;

            var full_buf: [1024]u16 = undefined;
            const full_len = WinApi.GetFullPathNameW(
                @ptrCast(wide_buf[0..len :0].ptr),
                @intCast(full_buf.len),
                &full_buf,
                null,
            );
            if (full_len == 0 or full_len >= full_buf.len) return error.InvalidPath;
            full_buf[full_len] = 0;

            const h = WinApi.LoadLibraryExW(
                @ptrCast(full_buf[0..full_len :0].ptr),
                null,
                WinApi.load_library_search_dll_load_dir | WinApi.load_library_search_default_dirs,
            ) orelse return error.OpenFailed;
            return .{ .handle = h };
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd) {
            const lib = std.DynLib.open(path) catch |err| switch (err) {
                error.FileNotFound => return error.FileNotFound,
                else => return error.OpenFailed,
            };
            return .{ .handle = lib };
        } else {
            return error.UnsupportedPlatform;
        }
    }

    pub fn close(self: *DynLib) void {
        if (builtin.os.tag == .windows) {
            _ = WinApi.FreeLibrary(self.handle);
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd) {
            self.handle.close();
        }
    }

    pub fn lookup(self: *DynLib, comptime T: type, symbol_name: [:0]const u8) ?T {
        if (builtin.os.tag == .windows) {
            const ptr = WinApi.GetProcAddress(self.handle, symbol_name.ptr) orelse return null;
            return @ptrCast(@alignCast(ptr));
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd) {
            return self.handle.lookup(T, symbol_name);
        } else {
            return null;
        }
    }
};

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
    if (comptime builtin.os.tag == .freestanding) {
        return error.UnsupportedPlatform;
    } else {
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

test "compat makePath, streaming copyFile, and DynLib NUL rejection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const base_rel = ".zig-cache/tmp_compat_copy_test";
    defer std.Io.Dir.cwd().deleteTree(io, base_rel) catch {};

    try makePath(io, base_rel ++ "/src");
    const abs_base = try std.Io.Dir.cwd().realPathFileAlloc(io, base_rel, gpa);
    defer gpa.free(abs_base);

    const src_path = try std.fs.path.join(gpa, &.{ abs_base, "src", "data.bin" });
    defer gpa.free(src_path);
    const dst_path = try std.fs.path.join(gpa, &.{ abs_base, "nested", "dir", "data.bin" });
    defer gpa.free(dst_path);

    const payload = "gamique-streaming-copy-payload-0123456789";
    try writeFileAll(io, src_path, payload);
    try copyFile(io, gpa, src_path, dst_path);

    const got = try readFileAlloc(io, gpa, dst_path, 1024);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(payload, got);

    try std.testing.expectError(error.InvalidPath, DynLib.open("foo\x00bar.dll"));
    try std.testing.expectError(error.InvalidPath, DynLib.open(""));
}
