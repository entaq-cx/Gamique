//! Structured subsystem loggers built on `std.log.scoped`, plus a zero-alloc
//! thread-safe `LogRingSink` for editor consoles and in-game debug overlays.

const std = @import("std");
const compat = @import("compat.zig");

pub const core = std.log.scoped(.gamique_core);
pub const jobs = std.log.scoped(.gamique_jobs);
pub const math = std.log.scoped(.gamique_math);
pub const ecs = std.log.scoped(.gamique_ecs);
pub const sdl3 = std.log.scoped(.gamique_sdl3);
pub const platform = std.log.scoped(.gamique_platform);
pub const rhi = std.log.scoped(.gamique_rhi);
pub const graph = std.log.scoped(.gamique_graph);
pub const render2d = std.log.scoped(.gamique_render2d);
pub const render3d = std.log.scoped(.gamique_render3d);
pub const ui = std.log.scoped(.gamique_ui);
pub const assets = std.log.scoped(.gamique_assets);
pub const audio = std.log.scoped(.gamique_audio);
pub const physics2d = std.log.scoped(.gamique_physics2d);
pub const physics3d = std.log.scoped(.gamique_physics3d);
pub const app = std.log.scoped(.gamique_app);
pub const editor = std.log.scoped(.gamique_editor);
pub const sandbox = std.log.scoped(.gamique_sandbox);

pub const LogLevel = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,

    pub fn fromStd(level: std.log.Level) LogLevel {
        return switch (level) {
            .debug => .debug,
            .info => .info,
            .warn => .warn,
            .err => .err,
        };
    }

    pub fn label(self: LogLevel) []const u8 {
        return switch (self) {
            .debug => "DBG",
            .info => "INF",
            .warn => "WRN",
            .err => "ERR",
        };
    }
};

pub const LogCounts = struct {
    debug: u32 = 0,
    info: u32 = 0,
    warn: u32 = 0,
    err: u32 = 0,
};

pub const LogEntry = struct {
    pub const max_scope_len: usize = 32;
    pub const max_msg_len: usize = 256;

    level: LogLevel = .info,
    scope_buf: [max_scope_len]u8 = @splat(0),
    scope_len: u8 = 0,
    msg_buf: [max_msg_len]u8 = @splat(0),
    msg_len: u16 = 0,
    timestamp_ns: u64 = 0,
    repeat_count: u32 = 1,
    seq: u64 = 0,

    pub inline fn scope(self: *const LogEntry) []const u8 {
        return self.scope_buf[0..self.scope_len];
    }

    pub inline fn message(self: *const LogEntry) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

/// Fixed-capacity, zero-allocation, thread-safe log ring buffer with
/// consecutive duplicate-message collapsing.
pub const LogRingSink = struct {
    pub const capacity: usize = 512;

    entries: [capacity]LogEntry = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    next_seq: u64 = 1,
    total_counts: LogCounts = .{},
    lock: std.atomic.Value(bool) = .init(false),

    pub fn init() LogRingSink {
        return .{};
    }

    inline fn acquire(self: *LogRingSink) void {
        var spins: usize = 0;
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                if (!@import("builtin").single_threaded) {
                    std.Thread.yield() catch {};
                } else {
                    std.atomic.spinLoopHint();
                }
                spins = 0;
            }
        }
    }

    inline fn release(self: *LogRingSink) void {
        self.lock.store(false, .release);
    }

    fn utf8TruncateLen(bytes: []const u8, max_len: usize) usize {
        if (bytes.len <= max_len) return bytes.len;
        var end = max_len;
        while (end > 0 and (bytes[end] & 0xC0) == 0x80) : (end -= 1) {}
        return end;
    }

    pub fn push(self: *LogRingSink, level: LogLevel, scope_slice: []const u8, msg_slice: []const u8) void {
        self.pushWithTimestamp(level, scope_slice, msg_slice, 0);
    }

    pub fn pushWithTimestamp(
        self: *LogRingSink,
        level: LogLevel,
        scope_slice: []const u8,
        msg_slice: []const u8,
        timestamp_ns: u64,
    ) void {
        const s_len = utf8TruncateLen(scope_slice, LogEntry.max_scope_len);
        const m_len = utf8TruncateLen(msg_slice, LogEntry.max_msg_len);
        const s_trunc = scope_slice[0..s_len];
        const m_trunc = msg_slice[0..m_len];

        self.acquire();
        defer self.release();

        switch (level) {
            .debug => self.total_counts.debug +%= 1,
            .info => self.total_counts.info +%= 1,
            .warn => self.total_counts.warn +%= 1,
            .err => self.total_counts.err +%= 1,
        }

        // Collapse consecutive identical messages
        if (self.count > 0) {
            const last_idx = if (self.head == 0) capacity - 1 else self.head - 1;
            const last = &self.entries[last_idx];
            if (last.level == level and
                std.mem.eql(u8, last.scope(), s_trunc) and
                std.mem.eql(u8, last.message(), m_trunc))
            {
                last.repeat_count +|= 1;
                if (timestamp_ns != 0) last.timestamp_ns = timestamp_ns;
                return;
            }
        }

        var entry: LogEntry = .{
            .level = level,
            .scope_len = @intCast(s_len),
            .msg_len = @intCast(m_len),
            .timestamp_ns = timestamp_ns,
            .repeat_count = 1,
            .seq = self.next_seq,
        };
        self.next_seq +%= 1;
        if (s_len > 0) @memcpy(entry.scope_buf[0..s_len], s_trunc);
        if (m_len > 0) @memcpy(entry.msg_buf[0..m_len], m_trunc);

        self.entries[self.head] = entry;
        self.head = (self.head + 1) % capacity;
        if (self.count < capacity) self.count += 1;
    }

    pub fn pushFmt(self: *LogRingSink, level: LogLevel, scope_slice: []const u8, comptime fmt: []const u8, args: anytype) void {
        var buf: [LogEntry.max_msg_len]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print(fmt, args) catch {};
        self.push(level, scope_slice, w.buffered());
    }

    pub fn clear(self: *LogRingSink) void {
        self.acquire();
        defer self.release();
        self.head = 0;
        self.count = 0;
        self.total_counts = .{};
    }

    pub fn counts(self: *LogRingSink) LogCounts {
        self.acquire();
        defer self.release();
        return self.total_counts;
    }

    /// Copies entries in chronological order (oldest first) into `out` and returns the written slice.
    pub fn snapshot(self: *LogRingSink, out: []LogEntry) []const LogEntry {
        self.acquire();
        defer self.release();
        const n = @min(self.count, out.len);
        if (n == 0) return out[0..0];
        const skip = self.count - n;
        const base = if (self.count == capacity) self.head else 0;
        for (0..n) |i| {
            out[i] = self.entries[(base + skip + i) % capacity];
        }
        return out[0..n];
    }

    pub fn len(self: *LogRingSink) usize {
        self.acquire();
        defer self.release();
        return self.count;
    }
};

var global_sink: std.atomic.Value(?*LogRingSink) = .init(null);
// Reader-writer spinlock protecting `global_sink` pointer dereferences against
// concurrent `detachGlobalSink` / sink destruction. High bit marks an active
// writer; lower bits count in-flight readers inside `forwardStdLog`.
const global_sink_writer_bit: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);
var global_sink_rwlock: std.atomic.Value(usize) = .init(0);

inline fn acquireGlobalSinkRead() void {
    while (true) {
        const cur = global_sink_rwlock.load(.acquire);
        if ((cur & global_sink_writer_bit) != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        if (global_sink_rwlock.cmpxchgWeak(cur, cur + 1, .acquire, .monotonic) == null) {
            return;
        }
    }
}

inline fn releaseGlobalSinkRead() void {
    _ = global_sink_rwlock.fetchSub(1, .release);
}

inline fn acquireGlobalSinkWrite() void {
    while (true) {
        const cur = global_sink_rwlock.load(.acquire);
        if ((cur & global_sink_writer_bit) != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        if (global_sink_rwlock.cmpxchgWeak(cur, cur | global_sink_writer_bit, .acq_rel, .monotonic) == null) {
            break;
        }
    }
    while ((global_sink_rwlock.load(.acquire) & ~global_sink_writer_bit) != 0) {
        std.atomic.spinLoopHint();
    }
}

inline fn releaseGlobalSinkWrite() void {
    _ = global_sink_rwlock.fetchAnd(~global_sink_writer_bit, .release);
}

pub fn attachGlobalSink(sink: *LogRingSink) void {
    acquireGlobalSinkWrite();
    defer releaseGlobalSinkWrite();
    global_sink.store(sink, .release);
}

pub fn detachGlobalSink(sink: *LogRingSink) void {
    acquireGlobalSinkWrite();
    defer releaseGlobalSinkWrite();
    _ = global_sink.cmpxchgStrong(sink, null, .acq_rel, .acquire);
}

/// Forwards a `std.log` call into the attached `LogRingSink`, if any.
pub fn forwardStdLog(
    comptime message_level: std.log.Level,
    comptime scope_tag: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (global_sink.load(.acquire) == null) return;
    acquireGlobalSinkRead();
    defer releaseGlobalSinkRead();
    const sink = global_sink.load(.acquire) orelse return;
    sink.pushFmt(LogLevel.fromStd(message_level), @tagName(scope_tag), format, args);
}

test "LogRingSink collapses consecutive duplicates and wraps ring cleanly" {
    var sink = LogRingSink.init();
    sink.push(.info, "core", "boot");
    sink.push(.warn, "rhi", "slow frame");
    sink.push(.warn, "rhi", "slow frame");
    sink.push(.warn, "rhi", "slow frame");
    sink.push(.err, "assets", "missing tex");

    var buf: [LogRingSink.capacity]LogEntry = undefined;
    const snap = sink.snapshot(&buf);
    try std.testing.expectEqual(@as(usize, 3), snap.len);
    try std.testing.expectEqual(@as(u32, 3), snap[1].repeat_count);
    try std.testing.expectEqualStrings("slow frame", snap[1].message());

    const c = sink.counts();
    try std.testing.expectEqual(@as(u32, 1), c.info);
    try std.testing.expectEqual(@as(u32, 3), c.warn);
    try std.testing.expectEqual(@as(u32, 1), c.err);

    // Overflow ring past capacity
    for (0..LogRingSink.capacity + 25) |i| {
        sink.pushFmt(.debug, "loop", "msg {d}", .{i});
    }
    try std.testing.expectEqual(LogRingSink.capacity, sink.len());
    const wrapped = sink.snapshot(&buf);
    try std.testing.expectEqualStrings("msg 25", wrapped[0].message());
    try std.testing.expectEqualStrings("msg 536", wrapped[wrapped.len - 1].message());

    sink.clear();
    try std.testing.expectEqual(@as(usize, 0), sink.len());
}

test "LogRingSink is thread-safe under concurrent writers and reader" {
    var sink = LogRingSink.init();
    const Writer = struct {
        fn run(s: *LogRingSink, id: usize) void {
            for (0..100) |i| {
                s.pushFmt(.info, "worker", "t{d}:{d}", .{ id, i });
            }
        }
    };
    const Reader = struct {
        fn run(s: *LogRingSink, done: *const std.atomic.Value(bool)) void {
            var buf: [64]LogEntry = undefined;
            while (!done.load(.acquire)) {
                _ = s.snapshot(&buf);
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var r = try compat.Thread.spawn(.{}, Reader.run, .{ &sink, &done });
    var threads: [4]compat.Thread = undefined;
    for (&threads, 0..) |*t, id| {
        t.* = try compat.Thread.spawn(.{}, Writer.run, .{ &sink, id });
    }
    for (threads) |t| t.join();
    done.store(true, .release);
    r.join();

    try std.testing.expectEqual(@as(u32, 400), sink.counts().info);
}

test "global sink attach/detach waits for concurrent forwardStdLog calls without UAF" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var stop = std.atomic.Value(bool).init(false);

    const Worker = struct {
        fn run(flag: *const std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (!flag.load(.acquire)) : (i +%= 1) {
                forwardStdLog(.info, .gamique_core, "stress {d}", .{i});
            }
        }
    };

    var workers: [4]compat.Thread = undefined;
    for (&workers) |*t| {
        t.* = try compat.Thread.spawn(.{}, Worker.run, .{&stop});
    }

    for (0..40) |_| {
        const s = try gpa.create(LogRingSink);
        s.* = LogRingSink.init();
        attachGlobalSink(s);
        compat.sleepNs(io, 100_000);
        detachGlobalSink(s);
        // Poison freed sink memory to surface any racing dereference immediately.
        @memset(std.mem.asBytes(s), 0xAA);
        gpa.destroy(s);
    }

    stop.store(true, .release);
    for (workers) |t| t.join();
    try std.testing.expect(global_sink.load(.acquire) == null);
}

test "LogRingSink snaps truncation to UTF-8 codepoint boundaries" {
    var sink = LogRingSink.init();
    var msg: [LogEntry.max_msg_len + 8]u8 = undefined;
    @memset(msg[0 .. LogEntry.max_msg_len - 1], 'a');
    // Place a 3-byte UTF-8 sequence straddling index 255/256/257.
    msg[LogEntry.max_msg_len - 1] = 0xE2;
    msg[LogEntry.max_msg_len + 0] = 0x9C;
    msg[LogEntry.max_msg_len + 1] = 0x93;
    @memset(msg[LogEntry.max_msg_len + 2 ..], 'b');

    sink.push(.info, "utf8", &msg);
    var out: [4]LogEntry = undefined;
    const snap = sink.snapshot(&out);
    try std.testing.expectEqual(@as(usize, 1), snap.len);
    try std.testing.expectEqual(LogEntry.max_msg_len - 1, snap[0].message().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(snap[0].message()));
}
