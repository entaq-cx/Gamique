//! `gamique_assets` — Threaded streaming asset server, generational handles,
//! dependency graph resolution, and dev hot-reload hooks.

const std = @import("std");
const core = @import("gamique_core");

pub const handle = @import("handle.zig");
pub const dep_graph = @import("dep_graph.zig");
pub const loader = @import("loader.zig");
pub const hot_reload = @import("hot_reload.zig");
pub const server = @import("server.zig");

pub const AssetId = handle.AssetId;
pub const AssetTypeId = handle.AssetTypeId;
pub const AssetHandle = handle.AssetHandle;
pub const AssetState = handle.AssetState;
pub const LoadPriority = handle.LoadPriority;
pub const DependencyGraph = dep_graph.DependencyGraph;
pub const LoadContext = loader.LoadContext;
pub const LoaderVTable = loader.LoaderVTable;
pub const TypedLoader = loader.TypedLoader;
pub const BytesAsset = loader.BytesAsset;
pub const TextAsset = loader.TextAsset;
pub const ManifestAsset = loader.ManifestAsset;
pub const HotReloadEvent = hot_reload.HotReloadEvent;
pub const HotReloadHook = hot_reload.HotReloadHook;
pub const AssetWatcher = hot_reload.AssetWatcher;
pub const AssetServerConfig = server.AssetServerConfig;
pub const AssetStats = server.AssetStats;
pub const AssetServer = server.AssetServer;

test {
    _ = handle;
    _ = dep_graph;
    _ = loader;
    _ = hot_reload;
}

test "AssetServer streams files on worker threads with deduplication and generational safety" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path_a = ".zig-cache/tmp_assets_a.txt";
    const path_b = ".zig-cache/tmp_assets_b.bin";
    defer std.Io.Dir.cwd().deleteFile(io, path_a) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_b) catch {};

    try core.compat.writeFileAll(io, path_a, "hello gamique assets");
    try core.compat.writeFileAll(io, path_b, "\x01\x02\x03\x04");

    var srv = try AssetServer.init(std.testing.allocator, io, .{
        .worker_count = 2,
        .enable_hot_reload = false,
    });
    defer srv.deinit();

    const h1 = try srv.load(TextAsset, path_a);
    const h1_dup = try srv.load(TextAsset, path_a);
    try std.testing.expect(h1.eql(h1_dup));

    const h2 = try srv.load(BytesAsset, path_b);

    try srv.waitAll(2_000_000_000);

    try std.testing.expect(srv.isReady(h1.raw()));
    try std.testing.expect(srv.isReady(h2.raw()));
    try std.testing.expectEqualStrings("hello gamique assets", srv.get(TextAsset, h1).?.text);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, srv.get(BytesAsset, h2).?.data);

    // Type mismatch safety
    const wrong_typed = AssetHandle(BytesAsset).fromRaw(h1.raw());
    try std.testing.expect(srv.get(BytesAsset, wrong_typed) == null);

    // Refcount: releasing once keeps asset alive, releasing twice frees & invalidates handle.
    srv.release(h1_dup.raw());
    try std.testing.expect(srv.get(TextAsset, h1) != null);
    srv.release(h1.raw());
    try std.testing.expect(srv.get(TextAsset, h1) == null);
    try std.testing.expectEqual(AssetState.unloaded, srv.state(h1.raw()));

    srv.release(h2.raw());
}

test "AssetServer resolves dependency chains and propagates hot-reload hooks in topological order" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path_c = ".zig-cache/tmp_dep_c.txt";
    const path_b = ".zig-cache/tmp_dep_b.manifest";
    const path_a = ".zig-cache/tmp_dep_a.manifest";
    defer std.Io.Dir.cwd().deleteFile(io, path_c) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_b) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_a) catch {};

    try core.compat.writeFileAll(io, path_c, "base-v1");
    try core.compat.writeFileAll(io, path_b, "role=material\ndep=.zig-cache/tmp_dep_c.txt\n");
    try core.compat.writeFileAll(io, path_a, "role=prefab\ndep=.zig-cache/tmp_dep_b.manifest\n");

    var srv = try AssetServer.init(std.testing.allocator, io, .{
        .worker_count = 2,
        .enable_hot_reload = true,
        .hot_reload_poll_interval_s = 0.05,
    });
    defer srv.deinit();

    const hc = try srv.load(TextAsset, path_c);
    const hb = try srv.load(ManifestAsset, path_b);
    const ha = try srv.load(ManifestAsset, path_a);
    try srv.addDependency(hb.raw(), hc.raw());
    try srv.addDependency(ha.raw(), hb.raw());

    try srv.waitAll(2_000_000_000);
    try std.testing.expect(srv.isReady(hc.raw()));
    try std.testing.expect(srv.isReady(hb.raw()));
    try std.testing.expect(srv.isReady(ha.raw()));
    try std.testing.expectEqual(@as(u32, 1), srv.version(hc.raw()));

    // Register hot-reload hook and verify propagation order: C -> B -> A.
    const HookLog = struct {
        ids: [8]AssetId = undefined,
        kinds: [8]HotReloadEvent.Kind = undefined,
        count: usize = 0,

        fn onEvent(ev: HotReloadEvent, raw_ctx: ?*anyopaque) void {
            const log: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (log.count < log.ids.len) {
                log.ids[log.count] = ev.id;
                log.kinds[log.count] = ev.kind;
                log.count += 1;
            }
        }
    };

    var hook_log: HookLog = .{};
    try srv.addHotReloadHook(.{ .ctx = &hook_log, .callback = HookLog.onEvent });

    // Edit C and bump its mtime cleanly.
    try core.compat.writeFileAll(io, path_c, "base-v2");
    {
        var f = try std.Io.Dir.cwd().openFile(io, path_c, .{ .mode = .read_write });
        defer f.close(io);
        const cur = try core.compat.fileMtimeNs(io, path_c);
        const future_ts: std.Io.Timestamp = .{ .nanoseconds = cur + 2_000_000_000 };
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = future_ts } });
    }

    // Tick past poll interval so watcher queues reload of C.
    try srv.update(0.1);
    try srv.waitAll(2_000_000_000);

    try std.testing.expectEqualStrings("base-v2", srv.get(TextAsset, hc).?.text);
    try std.testing.expectEqual(@as(u32, 2), srv.version(hc.raw()));
    try std.testing.expectEqual(@as(usize, 3), hook_log.count);
    try std.testing.expect(hook_log.ids[0].eql(hc.raw()));
    try std.testing.expect(hook_log.ids[1].eql(hb.raw()));
    try std.testing.expect(hook_log.ids[2].eql(ha.raw()));

    // Failed reload (delete file) must preserve previous valid payload (`base-v2`)!
    std.Io.Dir.cwd().deleteFile(io, path_c) catch {};
    hook_log.count = 0;
    try srv.forceReload(hc.raw());
    try srv.waitAll(2_000_000_000);
    try std.testing.expect(srv.isReady(hc.raw()));
    try std.testing.expectEqualStrings("base-v2", srv.get(TextAsset, hc).?.text);
    try std.testing.expectEqual(@as(usize, 1), hook_log.count);
    try std.testing.expectEqual(HotReloadEvent.Kind.failed, hook_log.kinds[0]);
}

test "AssetServer memory assets and synchronous mode (worker_count = 0)" {
    var srv = try AssetServer.init(std.testing.allocator, std.testing.io, .{
        .worker_count = 0,
    });
    defer srv.deinit();

    const Custom = struct {
        value: i32,
    };
    const h = try srv.loadFromMemory(Custom, "mem://magic", .{ .value = 42 });
    try std.testing.expect(srv.isReady(h.raw()));
    try std.testing.expectEqual(@as(i32, 42), srv.get(Custom, h).?.value);
    srv.release(h.raw());
}
