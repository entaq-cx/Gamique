//! Asset hot-reload file watcher and event hook dispatch.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const handle = @import("handle.zig");

pub const AssetId = handle.AssetId;
pub const AssetTypeId = handle.AssetTypeId;

pub const HotReloadEvent = struct {
    pub const Kind = enum {
        reloaded,
        failed,
    };

    kind: Kind,
    id: AssetId,
    type_id: AssetTypeId,
    path: []const u8,
    version: u32,
    err_name: ?[]const u8 = null,
};

pub const HotReloadHook = struct {
    ctx: ?*anyopaque = null,
    callback: *const fn (event: HotReloadEvent, ctx: ?*anyopaque) void,

    pub fn eql(a: HotReloadHook, b: HotReloadHook) bool {
        return a.ctx == b.ctx and a.callback == b.callback;
    }
};

pub const WatchedEntry = struct {
    id: AssetId,
    path: []u8,
    last_mtime: i96,
};

pub const AssetWatcher = struct {
    entries: std.ArrayList(WatchedEntry) = .empty,
    poll_interval_s: f64 = 0.25,
    accum_s: f64 = 0.0,

    pub fn deinit(self: *AssetWatcher, gpa: Allocator) void {
        for (self.entries.items) |e| gpa.free(e.path);
        self.entries.deinit(gpa);
    }

    pub fn watch(self: *AssetWatcher, gpa: Allocator, io: core.Io, id: AssetId, path: []const u8) !void {
        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);

        for (self.entries.items) |*e| {
            if (e.id.eql(id)) {
                gpa.free(e.path);
                e.path = owned_path;
                e.last_mtime = core.compat.fileMtimeNs(io, owned_path) catch 0;
                return;
            }
        }
        try self.entries.append(gpa, .{
            .id = id,
            .path = owned_path,
            .last_mtime = core.compat.fileMtimeNs(io, owned_path) catch 0,
        });
    }

    pub fn unwatch(self: *AssetWatcher, gpa: Allocator, id: AssetId) void {
        for (self.entries.items, 0..) |e, i| {
            if (e.id.eql(id)) {
                gpa.free(e.path);
                _ = self.entries.orderedRemove(i);
                return;
            }
        }
    }

    pub fn tick(self: *AssetWatcher, dt_seconds: f64) bool {
        if (!std.math.isFinite(dt_seconds) or dt_seconds <= 0.0 or !std.math.isFinite(self.poll_interval_s)) return false;
        self.accum_s += dt_seconds;
        if (self.accum_s >= self.poll_interval_s) {
            self.accum_s = 0.0;
            return true;
        }
        return false;
    }

    /// Scans watched files and returns `AssetId`s whose mtime changed since last check.
    /// Caller owns the returned slice.
    pub fn pollChanged(self: *AssetWatcher, gpa: Allocator, io: core.Io) ![]AssetId {
        var changed: std.ArrayList(AssetId) = .empty;
        errdefer changed.deinit(gpa);

        for (self.entries.items) |*e| {
            const cur_mtime = core.compat.fileMtimeNs(io, e.path) catch 0;
            if (cur_mtime != 0 and cur_mtime != e.last_mtime) {
                e.last_mtime = cur_mtime;
                try changed.append(gpa, e.id);
            }
        }
        return changed.toOwnedSlice(gpa);
    }
};

test "AssetWatcher detects modified files on poll interval" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const tmp_path = ".zig-cache/tmp_asset_watch_test.txt";
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    try core.compat.writeFileAll(io, tmp_path, "v1");

    var watcher: AssetWatcher = .{ .poll_interval_s = 0.1 };
    defer watcher.deinit(std.testing.allocator);

    const id: AssetId = .{ .index = 0, .generation = 1 };
    try watcher.watch(std.testing.allocator, io, id, tmp_path);

    const none = try watcher.pollChanged(std.testing.allocator, io);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    // Bump modification timestamp cleanly to avoid coarse filesystem mtime granularity.
    try core.compat.writeFileAll(io, tmp_path, "v2");
    {
        var f = try std.Io.Dir.cwd().openFile(io, tmp_path, .{ .mode = .read_write });
        defer f.close(io);
        const cur = try core.compat.fileMtimeNs(io, tmp_path);
        const future_ts: std.Io.Timestamp = .{ .nanoseconds = cur + 2_000_000_000 };
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = future_ts } });
    }

    try std.testing.expect(!watcher.tick(0.05));
    try std.testing.expect(watcher.tick(0.06));

    const changed = try watcher.pollChanged(std.testing.allocator, io);
    defer std.testing.allocator.free(changed);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expect(changed[0].eql(id));
}
