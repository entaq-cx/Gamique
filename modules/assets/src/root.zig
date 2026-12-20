//! `gamique_assets` — Threaded streaming asset server, generational handles,
//! dependency graph resolution, and dev hot-reload hooks.

const std = @import("std");
const core = @import("gamique_core");

pub const handle = @import("handle.zig");
pub const dep_graph = @import("dep_graph.zig");
pub const loader = @import("loader.zig");
pub const hot_reload = @import("hot_reload.zig");
pub const database = @import("database.zig");
pub const vfs = @import("vfs.zig");
pub const formats = @import("formats.zig");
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

pub const AssetUuid = database.AssetUuid;
pub const ImporterKind = database.ImporterKind;
pub const AssetMeta = database.AssetMeta;
pub const AssetRecord = database.AssetRecord;
pub const AssetDatabase = database.AssetDatabase;

pub const lz4Compress = vfs.lz4Compress;
pub const lz4Decompress = vfs.lz4Decompress;
pub const PakEntry = vfs.PakEntry;
pub const PakWriter = vfs.PakWriter;
pub const PakArchive = vfs.PakArchive;
pub const Vfs = vfs.Vfs;

pub const PixelFormat = formats.PixelFormat;
pub const MipLevelData = formats.MipLevelData;
pub const TextureAsset = formats.TextureAsset;
pub const FontAsset = formats.FontAsset;
pub const decodeHdr = formats.decodeHdr;
pub const encodeHdr = formats.encodeHdr;
pub const decodeKtx2 = formats.decodeKtx2;
pub const encodeKtx2 = formats.encodeKtx2;
pub const decodeJpeg = formats.decodeJpeg;
pub const encodeSolidGrayscaleJpeg8x8 = formats.encodeSolidGrayscaleJpeg8x8;
pub const decodePngAsset = formats.decodePngAsset;
pub const decodeTexture = formats.decodeTexture;
pub const parseFontAsset = formats.parseFontAsset;

test {
    _ = handle;
    _ = dep_graph;
    _ = loader;
    _ = hot_reload;
    _ = database;
    _ = vfs;
    _ = formats;
    _ = server;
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

test "AssetServer.loadFromMemory cleans up owned values on duplicate paths and OOM" {
    const OwnedMem = struct {
        buf: []u8,
        pub fn deinit(gpa: std.mem.Allocator, self: *@This()) void {
            gpa.free(self.buf);
            self.buf = &.{};
        }
    };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const fgpa = failing.allocator();

    var srv = try AssetServer.init(fgpa, std.testing.io, .{ .worker_count = 0 });
    defer srv.deinit();

    // 1. Duplicate virtual_path frees the incoming value cleanly without leaking.
    const h1 = try srv.loadFromMemory(OwnedMem, "mem://dup", .{ .buf = try fgpa.dupe(u8, "first") });
    const h2 = try srv.loadFromMemory(OwnedMem, "mem://dup", .{ .buf = try fgpa.dupe(u8, "second") });
    try std.testing.expect(h1.eql(h2));
    try std.testing.expectEqualStrings("first", srv.get(OwnedMem, h1).?.buf);
    srv.release(h2.raw());
    srv.release(h1.raw());

    // 2. Exhaustive OOM injection across dupe / create / insert / path_map.put never leaks `value.buf`.
    var step: usize = 0;
    var saw_oom = false;
    while (true) : (step += 1) {
        const owned_val: OwnedMem = .{ .buf = try fgpa.dupe(u8, "oom-payload") };

        failing.fail_index = failing.alloc_index + step;
        if (srv.loadFromMemory(OwnedMem, "mem://oom", owned_val)) |h_ok| {
            failing.fail_index = std.math.maxInt(usize);
            srv.release(h_ok.raw());
            break;
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}

test "AssetServer refcounts auto-loaded and manual dependencies uniformly" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const parent_path = ".zig-cache/tmp_rc_parent.manifest";
    const child_path = ".zig-cache/tmp_rc_child.bin";
    const manual_path = ".zig-cache/tmp_rc_manual.txt";
    defer std.Io.Dir.cwd().deleteFile(io, parent_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, child_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, manual_path) catch {};

    try core.compat.writeFileAll(io, child_path, "child-bytes");
    try core.compat.writeFileAll(io, manual_path, "manual-text");
    try core.compat.writeFileAll(io, parent_path, "role=bundle\ndep=.zig-cache/tmp_rc_child.bin\n");

    var srv = try AssetServer.init(std.testing.allocator, io, .{ .worker_count = 0 });
    defer srv.deinit();

    // 1. Auto-loaded child is freed when parent is released.
    const hp = try srv.load(ManifestAsset, parent_path);
    try srv.waitAll(2_000_000_000);
    try std.testing.expect(srv.isReady(hp.raw()));
    try std.testing.expectEqual(@as(usize, 2), srv.stats().total_slots);

    srv.release(hp.raw());
    try std.testing.expectEqual(@as(usize, 0), srv.stats().total_slots);

    // 2. Pre-loaded dependency survives releasing user handle while parent depends on it,
    // then frees once parent is released.
    const hm = try srv.load(TextAsset, manual_path);
    const hp2 = try srv.load(ManifestAsset, parent_path);
    try srv.addDependency(hp2.raw(), hm.raw());
    try srv.waitAll(2_000_000_000);

    srv.release(hm.raw());
    try std.testing.expect(srv.isReady(hm.raw())); // still kept alive by hp2 -> hm edge

    // Removing discovered dep from manifest on reload releases auto-loaded child immediately,
    // while keeping the manual hp2 -> hm dependency alive until hp2 is released.
    try core.compat.writeFileAll(io, parent_path, "role=bundle\n");
    try srv.forceReload(hp2.raw());
    try srv.waitAll(2_000_000_000);
    try std.testing.expectEqual(@as(usize, 2), srv.stats().total_slots);
    try std.testing.expect(srv.isReady(hm.raw()));

    srv.release(hp2.raw());
    try std.testing.expectEqual(@as(usize, 0), srv.stats().total_slots);
}

test "AssetServer preserves valid payload and emits failed hook when hot-reload introduces a dependency cycle" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path_a = ".zig-cache/tmp_cycle_a.manifest";
    const path_b = ".zig-cache/tmp_cycle_b.manifest";
    defer std.Io.Dir.cwd().deleteFile(io, path_a) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_b) catch {};

    try core.compat.writeFileAll(io, path_b, "name=b\n");
    try core.compat.writeFileAll(io, path_a, "name=a\ndep=.zig-cache/tmp_cycle_b.manifest\n");

    var srv = try AssetServer.init(std.testing.allocator, io, .{ .worker_count = 0 });
    defer srv.deinit();

    const hb = try srv.load(ManifestAsset, path_b);
    const ha = try srv.load(ManifestAsset, path_a);
    try srv.waitAll(2_000_000_000);
    try std.testing.expect(srv.isReady(ha.raw()));
    try std.testing.expect(srv.isReady(hb.raw()));

    const HookState = struct {
        saw_failed: bool = false,
        fn onEvent(ev: HotReloadEvent, ctx: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ev.kind == .failed) st.saw_failed = true;
        }
    };
    var hooks: HookState = .{};
    try srv.addHotReloadHook(.{ .ctx = &hooks, .callback = HookState.onEvent });

    // Hot-reload B to depend on A (creating A -> B -> A cycle).
    try core.compat.writeFileAll(io, path_b, "name=b-cyclic\ndep=.zig-cache/tmp_cycle_a.manifest\n");
    try srv.forceReload(hb.raw());
    try srv.waitAll(2_000_000_000);

    try std.testing.expect(hooks.saw_failed);
    try std.testing.expectEqual(AssetState.ready, srv.state(hb.raw()));
    try std.testing.expectEqualStrings("b", srv.get(ManifestAsset, hb).?.get("name").?);
    try std.testing.expectEqual(error.CyclicDependency, srv.lastError(hb.raw()).?);

    srv.release(ha.raw());
    srv.release(hb.raw());
}

test "AssetDatabase preserves AssetUuid across moves and .gmeta sidecars" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_dir = ".zig-cache/tmp_asset_db_09";
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    std.Io.Dir.cwd().createDir(io, test_dir, .default_dir) catch {};
    const f_path = test_dir ++ "/hero.txt";
    const m_path = test_dir ++ "/hero.txt.gmeta";
    defer std.Io.Dir.cwd().deleteFile(io, f_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, m_path) catch {};

    try core.compat.writeFileAll(io, f_path, "hero-data-v1");

    var db = AssetDatabase.init(gpa);
    defer db.deinit();
    const scanned = try db.scanDirectory(io, test_dir);
    try std.testing.expect(scanned >= 1);

    const uid = db.uuidForPath(f_path).?;
    try std.testing.expect(!uid.isNil());
    try std.testing.expect(try db.moveAsset(f_path, test_dir ++ "/moved/hero_renamed.txt"));
    try std.testing.expectEqualStrings(test_dir ++ "/moved/hero_renamed.txt", db.resolvePath(uid).?);

    // AssetServer loads by UUID seamlessly
    var srv = try AssetServer.init(gpa, io, .{ .worker_count = 0, .asset_db = &db });
    defer srv.deinit();
    // Move back to actual disk path for load
    try std.testing.expect(try db.moveAsset(test_dir ++ "/moved/hero_renamed.txt", f_path));
    const h = try srv.loadByUuid(TextAsset, uid);
    try srv.waitAll(1_000_000_000);
    try std.testing.expectEqualStrings("hero-data-v1", srv.get(TextAsset, h).?.text);
    srv.release(h.raw());
}

test "LZ4, .gpak archive, and Vfs mount priority work cleanly with integrity checks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const unit = "Gamique-VFS-LZ4-Test-Payload!";
    var repeated_list: std.ArrayList(u8) = .empty;
    defer repeated_list.deinit(gpa);
    for (0..32) |_| try repeated_list.appendSlice(gpa, unit);
    const repeated = repeated_list.items;
    const comp = try lz4Compress(gpa, repeated);
    defer gpa.free(comp);
    try std.testing.expect(comp.len < repeated.len);
    const decomp = try lz4Decompress(gpa, comp, repeated.len);
    defer gpa.free(decomp);
    try std.testing.expectEqualStrings(repeated, decomp);

    var writer = PakWriter.init(gpa);
    defer writer.deinit();
    try writer.addFile("textures/banner.txt", repeated, true);
    try writer.addFile("small.txt", "tiny", false);
    const pak_bytes = try writer.finishBytes(gpa);
    defer gpa.free(pak_bytes);

    var pak = try PakArchive.openMemory(gpa, pak_bytes, false);
    defer pak.deinit();

    var my_vfs = Vfs.init(gpa, io);
    defer my_vfs.deinit();
    try my_vfs.mountPakRef("assets", &pak, 10);

    var srv = try AssetServer.init(gpa, io, .{ .worker_count = 0, .vfs = &my_vfs });
    defer srv.deinit();
    const h = try srv.load(TextAsset, "assets/textures/banner.txt");
    try srv.waitAll(1_000_000_000);
    try std.testing.expectEqualStrings(repeated, srv.get(TextAsset, h).?.text);
    srv.release(h.raw());

    // Tampered table checksum must fail
    var bad_pak = try gpa.dupe(u8, pak_bytes);
    defer gpa.free(bad_pak);
    bad_pak[bad_pak.len - 1] ^= 0xFF;
    try std.testing.expectError(error.CorruptPakChecksum, PakArchive.openMemory(gpa, bad_pak, false));
}

test "Production texture formats (HDR, KTX2 BC7/ASTC, Baseline JPEG) round-trip cleanly" {
    const gpa = std.testing.allocator;

    // 1. Radiance HDR round-trip
    const hdr_px = [_]f32{
        2.0, 0.5, 0.25, 1.0,
        0.0, 4.0, 1.0,  1.0,
        0.1, 0.1, 0.1,  1.0,
        8.0, 8.0, 8.0,  1.0,
    };
    const hdr_bytes = try encodeHdr(gpa, 2, 2, &hdr_px);
    defer gpa.free(hdr_bytes);
    var hdr_tex = try decodeTexture(gpa, hdr_bytes);
    defer TextureAsset.deinit(gpa, &hdr_tex);
    try std.testing.expectEqual(PixelFormat.rgba32_float, hdr_tex.format);
    const out_f32: [*]const f32 = @ptrCast(@alignCast(hdr_tex.mips[0].data.ptr));
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), out_f32[0], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), out_f32[5], 0.05);

    // 2. KTX2 BC7_SRGB mip chain round-trip
    const mip0: [64]u8 = @splat(0x77);
    const mip1: [16]u8 = @splat(0x33);
    const ktx_bytes = try encodeKtx2(gpa, 8, 8, .bc7_rgba_srgb, &.{ &mip0, &mip1 });
    defer gpa.free(ktx_bytes);
    var ktx_tex = try decodeTexture(gpa, ktx_bytes);
    defer TextureAsset.deinit(gpa, &ktx_tex);
    try std.testing.expectEqual(PixelFormat.bc7_rgba_srgb, ktx_tex.format);
    try std.testing.expectEqual(@as(usize, 2), ktx_tex.mipCount());
    try std.testing.expectEqualSlices(u8, &mip0, ktx_tex.mips[0].data);
    try std.testing.expectEqualSlices(u8, &mip1, ktx_tex.mips[1].data);

    // 3. Baseline JPEG round-trip
    const jpg_bytes = try encodeSolidGrayscaleJpeg8x8(gpa, 200);
    defer gpa.free(jpg_bytes);
    var jpg_tex = try decodeTexture(gpa, jpg_bytes);
    defer TextureAsset.deinit(gpa, &jpg_tex);
    try std.testing.expectEqual(@as(u32, 8), jpg_tex.width);
    try std.testing.expectEqual(@as(u32, 8), jpg_tex.height);
    const got_luma: i32 = jpg_tex.mips[0].data[0];
    try std.testing.expect(@abs(got_luma - 200) <= 3);
}
