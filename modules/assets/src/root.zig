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

test "Assets P2 fixes: VFS FileTooBig, HDR old-RLE ce=0, AssetDatabase path collision, Watcher NaN" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Vfs.readFileAlloc propagates error.FileTooBig on directory mounts
    const tmp_dir = ".zig-cache/tmp_vfs_p2_test";
    std.Io.Dir.cwd().createDirPath(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try core.compat.writeFileAll(io, tmp_dir ++ "/big.bin", "0123456789ABCDEF");
    var my_vfs = vfs.Vfs.init(gpa, io);
    defer my_vfs.deinit();
    try my_vfs.mountDirectory("data", tmp_dir, 10);
    try std.testing.expectError(error.FileTooBig, my_vfs.readFileAlloc(gpa, "data/big.bin", 4));

    // 2. Old-style Radiance HDR RLE supports ce == 0 marker in a 256-pixel run
    var hdr_buf: std.ArrayList(u8) = .empty;
    defer hdr_buf.deinit(gpa);
    try hdr_buf.appendSlice(gpa, "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 257\n");
    try hdr_buf.appendSlice(gpa, &.{ 128, 0, 0, 128 }); // pixel 0
    try hdr_buf.appendSlice(gpa, &.{ 1, 1, 1, 0 }); // low byte 0
    try hdr_buf.appendSlice(gpa, &.{ 1, 1, 1, 1 }); // high byte 1 => repeat 256 times
    var hdr_tex = try formats.decodeHdr(gpa, hdr_buf.items);
    defer formats.TextureAsset.deinit(gpa, &hdr_tex);
    try std.testing.expectEqual(@as(u32, 257), hdr_tex.width);

    // 3. AssetDatabase.registerOrUpdate replaces existing path record in place without orphaning
    var db = database.AssetDatabase.init(gpa);
    defer db.deinit();
    const uuid1 = AssetUuid.fromSeed(11);
    const uuid2 = AssetUuid.fromSeed(22);
    _ = try db.registerOrUpdate("assets/foo.png", .{ .uuid = uuid1, .source_hash = 0xAA });
    _ = try db.registerOrUpdate("assets/foo.png", .{ .uuid = uuid2, .source_hash = 0xBB });
    try std.testing.expectEqual(@as(usize, 1), db.count());
    try std.testing.expect(db.uuidForPath("assets/foo.png").?.eql(uuid2));
    try std.testing.expect(db.resolvePath(uuid1) == null);

    // 4. AssetWatcher.tick(NaN) does not poison accum_s
    var watcher: hot_reload.AssetWatcher = .{ .poll_interval_s = 0.1 };
    defer watcher.deinit(gpa);
    try std.testing.expect(!watcher.tick(std.math.nan(f64)));
    try std.testing.expect(watcher.tick(0.11));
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
    const readF32 = struct {
        fn at(buf: []const u8, idx: usize) f32 {
            var v: f32 = undefined;
            @memcpy(std.mem.asBytes(&v), buf[idx * 4 ..][0..4]);
            return v;
        }
    }.at;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), readF32(hdr_tex.mips[0].data, 0), 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), readF32(hdr_tex.mips[0].data, 5), 0.05);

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

test "AssetDatabase.registerOrUpdate and moveAsset are double-free safe under OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const fgpa = failing.allocator();

    var db = AssetDatabase.init(fgpa);
    defer db.deinit();

    var saw_oom = false;
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const uid = AssetUuid.fromSeed(100 + i);
        var path_buf: [64]u8 = undefined;
        const p = try std.fmt.bufPrint(&path_buf, "assets/item_{d}.txt", .{i});

        var step: usize = 0;
        while (step < 12) : (step += 1) {
            var meta: AssetMeta = .{ .uuid = uid, .importer = .generic, .source_hash = 0xABC0 + i };
            try meta.setSetting(fgpa, "key", "val");
            failing.fail_index = failing.alloc_index + step;
            const res = db.registerOrUpdate(p, meta);
            failing.fail_index = std.math.maxInt(usize);
            if (res) |_| {
                break;
            } else |err| {
                meta.deinit(fgpa);
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
            }
        }
        try std.testing.expect(db.resolvePath(uid) != null);
        try std.testing.expect(db.uuidForPath(p) != null);
    }

    // Update existing UUID with new path and settings under OOM sweep
    const update_uid = AssetUuid.fromSeed(100);
    var ustep: usize = 0;
    while (ustep < 12) : (ustep += 1) {
        var meta: AssetMeta = .{ .uuid = update_uid, .importer = .texture, .source_hash = 0xDEAD_BEEF };
        try meta.setSetting(fgpa, "srgb", "true");
        failing.fail_index = failing.alloc_index + ustep;
        const res = db.registerOrUpdate("assets/renamed_0.png", meta);
        failing.fail_index = std.math.maxInt(usize);
        if (res) |_| {
            break;
        } else |err| {
            meta.deinit(fgpa);
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expectEqualStrings("assets/renamed_0.png", db.resolvePath(update_uid).?);
    try std.testing.expect(db.uuidForPath("assets/renamed_0.png").?.eql(update_uid));

    // moveAsset under OOM sweep
    var mstep: usize = 0;
    while (mstep < 12) : (mstep += 1) {
        failing.fail_index = failing.alloc_index + mstep;
        const res = db.moveAsset("assets/renamed_0.png", "assets/moved_0.png");
        failing.fail_index = std.math.maxInt(usize);
        if (res) |moved| {
            try std.testing.expect(moved);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expectEqualStrings("assets/moved_0.png", db.resolvePath(update_uid).?);
    try std.testing.expect(db.uuidForPath("assets/moved_0.png").?.eql(update_uid));
    try std.testing.expect(saw_oom);
}

test "decodeHdr works on unaligned byte-aligned arena allocations" {
    const gpa = std.testing.allocator;
    const hdr_px = [_]f32{
        1.5, 0.25, 0.75, 1.0,
        3.0, 2.0,  0.5,  1.0,
    };
    const hdr_bytes = try encodeHdr(gpa, 2, 1, &hdr_px);
    defer gpa.free(hdr_bytes);

    var arena = core.FrameArena.init(gpa);
    defer arena.deinit();
    // Force a non-4-byte-aligned allocation cursor inside the arena.
    const pad = try arena.allocator().alloc(u8, 1);
    _ = pad;

    var tex = try decodeHdr(arena.allocator(), hdr_bytes);
    try std.testing.expectEqual(@as(u32, 2), tex.width);
    try std.testing.expectEqual(@as(u32, 1), tex.height);
    var px0: [4]f32 = undefined;
    @memcpy(std.mem.asBytes(&px0), tex.mips[0].data[0..16]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), px0[0], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), px0[1], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), px0[2], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), px0[3], 0.05);
    TextureAsset.deinit(arena.allocator(), &tex);
}

test "Untrusted .gpak, LZ4, KTX2, JPEG, and PNG parsers reject malformed/overflow inputs safely" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. .gpak invalid compression enum (>= 2) returns error.InvalidPak instead of panicking.
    {
        var writer = PakWriter.init(gpa);
        defer writer.deinit();
        try writer.addFile("data.bin", "0123456789abcdefghijklmnopqrstuvwxyz0123456789", false);
        const pak_bytes = try writer.finishBytes(gpa);
        defer gpa.free(pak_bytes);

        // Patch entry compression byte (using @offsetOf for exact layout)
        var bad = try gpa.dupe(u8, pak_bytes);
        defer gpa.free(bad);
        const entry_off = bad.len - @sizeOf(PakEntry);
        bad[entry_off + @offsetOf(PakEntry, "compression")] = 99;
        // Recompute table checksum so openMemory succeeds and readFile hits the enum check
        const new_crc = std.hash.XxHash64.hash(0, bad[entry_off..]);
        std.mem.writeInt(u64, bad[24..32], new_crc, .little);

        var pak = try PakArchive.openMemory(gpa, bad, false);
        defer pak.deinit();
        try std.testing.expectError(error.InvalidPak, pak.readFile(gpa, "data.bin"));

        // 2. Vfs.readFileAlloc enforces max_bytes on mounted .gpak archives
        var good_pak = try PakArchive.openMemory(gpa, pak_bytes, false);
        defer good_pak.deinit();
        var my_vfs = Vfs.init(gpa, io);
        defer my_vfs.deinit();
        try my_vfs.mountPakRef("assets", &good_pak, 10);
        try std.testing.expectError(error.FileTooBig, my_vfs.readFileAlloc(gpa, "assets/data.bin", 16));
    }

    // 3. LZ4 overflow/truncated extension bytes fail cleanly
    {
        const bad_lz4 = [_]u8{ 0xF0, 0xFF, 0xFF, 0xFF, 0xFF };
        try std.testing.expectError(error.CorruptCompressedData, lz4Decompress(gpa, &bad_lz4, 32));
    }

    // 4. KTX2 huge uncomp_len & offset overflow fail cleanly before allocation
    {
        var ktx: [80 + 24]u8 = @splat(0);
        @memcpy(ktx[0..12], &formats.ktx2_identifier);
        std.mem.writeInt(u32, ktx[12..16], 37, .little); // rgba8_unorm
        std.mem.writeInt(u32, ktx[20..24], 4, .little);
        std.mem.writeInt(u32, ktx[24..28], 4, .little);
        std.mem.writeInt(u32, ktx[36..40], 1, .little); // faceCount
        std.mem.writeInt(u32, ktx[40..44], 1, .little); // levelCount
        std.mem.writeInt(u32, ktx[44..48], 3, .little); // zlib
        std.mem.writeInt(u64, ktx[80..88], 104, .little);
        std.mem.writeInt(u64, ktx[88..96], 0, .little);
        std.mem.writeInt(u64, ktx[96..104], 1024 * 1024 * 1024, .little); // 1 GiB claim on 4x4 tex
        try std.testing.expectError(error.InvalidKtx2, decodeKtx2(gpa, &ktx));

        // Offset + length overflow
        std.mem.writeInt(u64, ktx[80..88], std.math.maxInt(u64) - 4, .little);
        std.mem.writeInt(u64, ktx[88..96], 16, .little);
        try std.testing.expectError(error.InvalidKtx2, decodeKtx2(gpa, &ktx));
    }

    // 5. JPEG rejects > 16384 dimensions cleanly (and wraps dc_pred on maximal DC diffs)
    {
        var bad_jpg: [21]u8 = .{
            0xFF, 0xD8,
            0xFF, 0xC0, 0x00, 0x0B, 8, 0xFF, 0xFF, 0xFF, 0xFF, 1, 1, 0x11, 0,
            0xFF, 0xDA, 0x00, 0x03, 0, 0xFF,
        };
        try std.testing.expectError(error.InvalidJpeg, decodeJpeg(gpa, &bad_jpg));
    }

    // 6. PNG missing IHDR and interlaced PNG must be rejected cleanly
    {
        const png_sig = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
        var no_ihdr: std.ArrayList(u8) = .empty;
        defer no_ihdr.deinit(gpa);
        try no_ihdr.appendSlice(gpa, &png_sig);
        try no_ihdr.appendSlice(gpa, &.{ 0, 0, 0, 0, 'I', 'D', 'A', 'T', 0, 0, 0, 0 });
        try std.testing.expectError(error.InvalidPng, decodePngAsset(gpa, no_ihdr.items));

        var interlaced: std.ArrayList(u8) = .empty;
        defer interlaced.deinit(gpa);
        try interlaced.appendSlice(gpa, &png_sig);
        // IHDR: 1x1, depth=8, color=6, comp=0, filter=0, interlace=1 (Adam7)
        try interlaced.appendSlice(gpa, &.{
            0, 0, 0, 13, 'I', 'H', 'D', 'R',
            0, 0, 0, 1,  0,   0,   0,   1,
            8, 6, 0, 0,  1,   0,   0,   0, 0,
        });
        try std.testing.expectError(error.UnsupportedPng, decodePngAsset(gpa, interlaced.items));
    }
}

test "assets P2 regressions: KTX2 cubemap mipCount, HDR +Inf/old-RLE, JPEG subsampling, absolute recursive scan, VFS hot-reload, ManifestAsset OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. KTX2 cubemap (faceCount=6, levelCount=2) reports logical mipCount() == 2.
    {
        const mip0_bytes = 2 * 2 * 4 * 6;
        const mip1_bytes = 1 * 1 * 4 * 6;
        const data_off: usize = 80 + 2 * 24;
        var ktx = try gpa.alloc(u8, data_off + mip0_bytes + mip1_bytes);
        defer gpa.free(ktx);
        @memset(ktx, 0);
        @memcpy(ktx[0..12], &formats.ktx2_identifier);
        std.mem.writeInt(u32, ktx[12..16], 37, .little); // rgba8_unorm
        std.mem.writeInt(u32, ktx[20..24], 2, .little); // width
        std.mem.writeInt(u32, ktx[24..28], 2, .little); // height
        std.mem.writeInt(u32, ktx[36..40], 6, .little); // faceCount
        std.mem.writeInt(u32, ktx[40..44], 2, .little); // levelCount
        std.mem.writeInt(u32, ktx[44..48], 0, .little); // scheme none
        std.mem.writeInt(u64, ktx[80..88], data_off, .little);
        std.mem.writeInt(u64, ktx[88..96], mip0_bytes, .little);
        std.mem.writeInt(u64, ktx[96..104], mip0_bytes, .little);
        std.mem.writeInt(u64, ktx[104..112], data_off + mip0_bytes, .little);
        std.mem.writeInt(u64, ktx[112..120], mip1_bytes, .little);
        std.mem.writeInt(u64, ktx[120..128], mip1_bytes, .little);
        var tex = try decodeKtx2(gpa, ktx);
        defer TextureAsset.deinit(gpa, &tex);
        try std.testing.expectEqual(@as(usize, 2), tex.mipCount());
    }

    // 2. encodeHdr sanitizes +Inf and NaN without panicking; decodeHdr handles old-style RLE.
    {
        const hdr_px = [_]f32{
            std.math.inf(f32), std.math.nan(f32), 1.0, 1.0,
            0.5,               1.5,               0.2, 1.0,
        };
        const enc = try encodeHdr(gpa, 2, 1, &hdr_px);
        defer gpa.free(enc);
        var dec = try decodeHdr(gpa, enc);
        defer TextureAsset.deinit(gpa, &dec);
        try std.testing.expectEqual(@as(u32, 2), dec.width);

        // Old-style Radiance RLE: pixel (128,64,32,128) repeated 3 more times via (1,1,1,3).
        const old_rle = "#?RADIANCE\n\n-Y 1 +X 4\n" ++ [_]u8{
            128, 64, 32, 128,
            1,   1,  1,  3,
        };
        var dec_rle = try decodeHdr(gpa, old_rle);
        defer TextureAsset.deinit(gpa, &dec_rle);
        const f0 = std.mem.bytesToValue([4]f32, dec_rle.mips[0].data[0..16]);
        const f3 = std.mem.bytesToValue([4]f32, dec_rle.mips[0].data[48..64]);
        try std.testing.expectApproxEqAbs(f0[0], f3[0], 1e-6);
        try std.testing.expectApproxEqAbs(f0[1], f3[1], 1e-6);
        try std.testing.expectApproxEqAbs(f0[2], f3[2], 1e-6);
    }

    // 3. decodeJpeg rejects unsupported 4:1:1 / cb.h=2 subsampling factors.
    {
        const jpg_411 = [_]u8{
            0xFF, 0xD8,
            0xFF, 0xC0, 0x00, 0x11, 8, 0x00, 0x08, 0x00, 0x08, 3,
            1, 0x41, 0, // Y h=4, v=1
            2, 0x11, 1, // Cb
            3, 0x11, 1, // Cr
            0xFF, 0xDA, 0x00, 0x03, 0, 0xFF,
        };
        try std.testing.expectError(error.UnsupportedJpeg, decodeJpeg(gpa, &jpg_411));
    }

    // 4. Vfs.exists, AssetDatabase.scanDirectory (recursive + absolute), and VFS hot-reload.
    {
        std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
        const base = ".zig-cache/tmp_assets_p2";
        std.Io.Dir.cwd().deleteTree(io, base) catch {};
        defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
        try std.Io.Dir.cwd().createDir(io, base, .default_dir);
        try std.Io.Dir.cwd().createDir(io, base ++ "/nested", .default_dir);
        try core.compat.writeFileAll(io, base ++ "/nested/item.txt", "hello-v1");

        const abs_base = try std.Io.Dir.cwd().realPathFileAlloc(io, base, gpa);
        defer gpa.free(abs_base);

        var db = AssetDatabase.init(gpa);
        defer db.deinit();
        const found = try db.scanDirectory(io, abs_base);
        try std.testing.expectEqual(@as(usize, 1), found);

        var test_vfs = Vfs.init(gpa, io);
        defer test_vfs.deinit();
        try test_vfs.mountDirectory("assets", abs_base, 10);
        try std.testing.expect(test_vfs.exists("assets/nested/item.txt"));

        var srv = try AssetServer.init(gpa, io, .{
            .worker_count = 0,
            .vfs = &test_vfs,
            .enable_hot_reload = true,
            .hot_reload_poll_interval_s = 0.05,
        });
        defer srv.deinit();

        const txt_handle = try srv.load(TextAsset, "assets/nested/item.txt");
        try srv.update(0.0);
        try std.testing.expectEqualStrings("hello-v1", srv.get(TextAsset, txt_handle).?.text);

        // Modify underlying file and bump mtime so VFS hot-reload triggers.
        const abs_file = try std.fmt.allocPrint(gpa, "{s}/nested/item.txt", .{abs_base});
        defer gpa.free(abs_file);
        try core.compat.writeFileAll(io, abs_file, "hello-v2");
        {
            var f = try std.Io.Dir.openFileAbsolute(io, abs_file, .{ .mode = .read_write });
            defer f.close(io);
            const cur = try core.compat.fileMtimeNs(io, abs_file);
            try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = cur + 2_000_000_000 } } });
        }
        try srv.update(0.1);
        try srv.update(0.0);
        try std.testing.expectEqualStrings("hello-v2", srv.get(TextAsset, txt_handle).?.text);
    }

    // 5. ManifestAsset.loadFn leaks zero bytes under every OOM failure point.
    const OomCtx = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const vtable = ManifestAsset.loader();
            var deps: std.ArrayList([]u8) = .empty;
            defer {
                for (deps.items) |d| alloc.free(d);
                deps.deinit(alloc);
            }
            var ctx: LoadContext = .{
                .gpa = alloc,
                .io = std.testing.io,
                .path = "m.manifest",
                .raw_bytes = "name=hero\nversion=2\ndep=tex.png\n",
                .discovered_deps = &deps,
            };
            const ptr = try vtable.loadFn(vtable.ctx, &ctx);
            vtable.destroyFn(alloc, ptr);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomCtx.run, .{});
}
