//! Persistent `AssetUuid` database with deterministic `.gmeta` sidecars.
//!
//! Moving or renaming asset files keeps their `AssetUuid` intact (via sidecar
//! preservation or content `source_hash` matching on rescan), preventing broken
//! scene and prefab references.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const handle_mod = @import("handle.zig");

pub const AssetUuid = extern struct {
    bytes: [16]u8 = @splat(0),

    pub const nil: AssetUuid = .{ .bytes = @splat(0) };

    pub fn fromU64Pair(hi: u64, lo: u64) AssetUuid {
        var b: [16]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], hi, .big);
        std.mem.writeInt(u64, b[8..16], lo, .big);
        return .{ .bytes = b };
    }

    pub fn fromSeed(seed: u64) AssetUuid {
        var prng = std.Random.DefaultPrng.init(seed);
        var b: [16]u8 = undefined;
        prng.random().bytes(&b);
        b[6] = (b[6] & 0x0F) | 0x40;
        b[8] = (b[8] & 0x3F) | 0x80;
        return .{ .bytes = b };
    }

    pub fn fromPathHash(path: []const u8) AssetUuid {
        const h1 = handle_mod.fnv1a64(path);
        var h2_hash = std.hash.Wyhash.init(h1 ^ 0x9E37_79B9_7F4A_7C15);
        h2_hash.update(path);
        var out = fromU64Pair(h1, h2_hash.final());
        out.bytes[6] = (out.bytes[6] & 0x0F) | 0x40;
        out.bytes[8] = (out.bytes[8] & 0x3F) | 0x80;
        return out;
    }

    pub fn generate(rng: std.Random) AssetUuid {
        var b: [16]u8 = undefined;
        rng.bytes(&b);
        b[6] = (b[6] & 0x0F) | 0x40;
        b[8] = (b[8] & 0x3F) | 0x80;
        return .{ .bytes = b };
    }

    pub fn isNil(self: AssetUuid) bool {
        return std.mem.eql(u8, &self.bytes, &nil.bytes);
    }

    pub fn eql(a: AssetUuid, b: AssetUuid) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn toHex(self: AssetUuid, out: *[36]u8) []const u8 {
        const digits = "0123456789abcdef";
        var wi: usize = 0;
        for (0..16) |i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) {
                out[wi] = '-';
                wi += 1;
            }
            out[wi] = digits[self.bytes[i] >> 4];
            out[wi + 1] = digits[self.bytes[i] & 0x0F];
            wi += 2;
        }
        return out[0..36];
    }

    pub fn parse(text: []const u8) !AssetUuid {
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

pub const ImporterKind = enum(u8) {
    generic = 0,
    texture = 1,
    audio = 2,
    font = 3,
    mesh = 4,
    scene = 5,
    prefab = 6,

    pub fn inferFromPath(path: []const u8) ImporterKind {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".png") or
            std.ascii.eqlIgnoreCase(ext, ".jpg") or
            std.ascii.eqlIgnoreCase(ext, ".jpeg") or
            std.ascii.eqlIgnoreCase(ext, ".hdr") or
            std.ascii.eqlIgnoreCase(ext, ".ktx2")) return .texture;
        if (std.ascii.eqlIgnoreCase(ext, ".wav") or
            std.ascii.eqlIgnoreCase(ext, ".flac") or
            std.ascii.eqlIgnoreCase(ext, ".ogg")) return .audio;
        if (std.ascii.eqlIgnoreCase(ext, ".ttf") or
            std.ascii.eqlIgnoreCase(ext, ".otf")) return .font;
        if (std.ascii.eqlIgnoreCase(ext, ".glb") or
            std.ascii.eqlIgnoreCase(ext, ".gltf")) return .mesh;
        if (std.ascii.eqlIgnoreCase(ext, ".gscene")) return .scene;
        if (std.ascii.eqlIgnoreCase(ext, ".gprefab")) return .prefab;
        return .generic;
    }

    pub fn toString(self: ImporterKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ImporterKind {
        return std.meta.stringToEnum(ImporterKind, s) orelse .generic;
    }
};

pub const MetaSetting = struct {
    key: []u8,
    value: []u8,
};

pub const AssetMeta = struct {
    uuid: AssetUuid,
    importer: ImporterKind = .generic,
    source_hash: u64 = 0,
    settings: std.ArrayList(MetaSetting) = .empty,

    pub fn deinit(self: *AssetMeta, gpa: Allocator) void {
        for (self.settings.items) |s| {
            gpa.free(s.key);
            gpa.free(s.value);
        }
        self.settings.deinit(gpa);
    }

    pub fn setSetting(self: *AssetMeta, gpa: Allocator, key: []const u8, value: []const u8) !void {
        for (self.settings.items) |*s| {
            if (std.mem.eql(u8, s.key, key)) {
                const nv = try gpa.dupe(u8, value);
                gpa.free(s.value);
                s.value = nv;
                return;
            }
        }
        const ok = try gpa.dupe(u8, key);
        errdefer gpa.free(ok);
        const ov = try gpa.dupe(u8, value);
        errdefer gpa.free(ov);
        try self.settings.append(gpa, .{ .key = ok, .value = ov });
    }

    pub fn getSetting(self: *const AssetMeta, key: []const u8) ?[]const u8 {
        for (self.settings.items) |s| {
            if (std.mem.eql(u8, s.key, key)) return s.value;
        }
        return null;
    }

    pub fn serialize(self: *const AssetMeta, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        var uuid_buf: [36]u8 = undefined;
        const header = try std.fmt.allocPrint(
            gpa,
            "gamique_meta_v1\nuuid={s}\nimporter={s}\nsource_hash={x:0>16}\n",
            .{ self.uuid.toHex(&uuid_buf), self.importer.toString(), self.source_hash },
        );
        defer gpa.free(header);
        try out.appendSlice(gpa, header);

        if (self.settings.items.len > 0) {
            try out.appendSlice(gpa, "[settings]\n");
            // Sort keys for deterministic `.gmeta` diffs
            const idxs = try gpa.alloc(usize, self.settings.items.len);
            defer gpa.free(idxs);
            for (idxs, 0..) |*v, i| v.* = i;
            std.mem.sort(usize, idxs, self.settings.items, struct {
                fn less(items: []const MetaSetting, a: usize, b: usize) bool {
                    return std.mem.order(u8, items[a].key, items[b].key) == .lt;
                }
            }.less);
            for (idxs) |si| {
                const s = self.settings.items[si];
                const line = try std.fmt.allocPrint(gpa, "{s}={s}\n", .{ s.key, s.value });
                defer gpa.free(line);
                try out.appendSlice(gpa, line);
            }
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn parse(gpa: Allocator, text: []const u8) !AssetMeta {
        var meta: AssetMeta = .{ .uuid = AssetUuid.nil };
        errdefer meta.deinit(gpa);

        var saw_header = false;
        var in_settings = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (!saw_header) {
                if (!std.mem.eql(u8, line, "gamique_meta_v1")) return error.InvalidMetaFormat;
                saw_header = true;
                continue;
            }
            if (std.mem.eql(u8, line, "[settings]")) {
                in_settings = true;
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const k = std.mem.trim(u8, line[0..eq], " \t");
            const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (in_settings) {
                try meta.setSetting(gpa, k, v);
            } else if (std.mem.eql(u8, k, "uuid")) {
                meta.uuid = try AssetUuid.parse(v);
            } else if (std.mem.eql(u8, k, "importer")) {
                meta.importer = ImporterKind.fromString(v);
            } else if (std.mem.eql(u8, k, "source_hash")) {
                meta.source_hash = std.fmt.parseInt(u64, v, 16) catch return error.InvalidMetaFormat;
            }
        }
        if (!saw_header or meta.uuid.isNil()) return error.InvalidMetaFormat;
        return meta;
    }
};

pub const AssetRecord = struct {
    uuid: AssetUuid,
    path: []u8, // normalized forward-slash path
    meta: AssetMeta,
};

fn normalizePathAlloc(gpa: Allocator, path: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, path);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

pub const AssetDatabase = struct {
    gpa: Allocator,
    records: std.ArrayList(AssetRecord) = .empty,
    by_uuid: std.AutoHashMapUnmanaged(AssetUuid, usize) = .{},
    by_path: std.StringHashMapUnmanaged(usize) = .{},
    by_hash: std.AutoHashMapUnmanaged(u64, AssetUuid) = .{},
    next_seed: u64 = 1,

    pub fn init(gpa: Allocator) AssetDatabase {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *AssetDatabase) void {
        for (self.records.items) |*r| {
            self.gpa.free(r.path);
            r.meta.deinit(self.gpa);
        }
        self.records.deinit(self.gpa);
        self.by_uuid.deinit(self.gpa);
        self.by_path.deinit(self.gpa);
        self.by_hash.deinit(self.gpa);
    }

    pub fn count(self: *const AssetDatabase) usize {
        return self.records.items.len;
    }

    pub fn resolvePath(self: *const AssetDatabase, uuid: AssetUuid) ?[]const u8 {
        const idx = self.by_uuid.get(uuid) orelse return null;
        return self.records.items[idx].path;
    }

    pub fn uuidForPath(self: *const AssetDatabase, path: []const u8) ?AssetUuid {
        var buf: [512]u8 = undefined;
        var heap_norm: ?[]u8 = null;
        defer if (heap_norm) |hn| self.gpa.free(hn);
        const norm = if (path.len <= buf.len) blk: {
            @memcpy(buf[0..path.len], path);
            for (buf[0..path.len]) |*ch| {
                if (ch.* == '\\') ch.* = '/';
            }
            break :blk buf[0..path.len];
        } else blk: {
            const hn = self.gpa.dupe(u8, path) catch return null;
            for (hn) |*ch| {
                if (ch.* == '\\') ch.* = '/';
            }
            heap_norm = hn;
            break :blk hn;
        };
        const idx = self.by_path.get(norm) orelse return null;
        return self.records.items[idx].uuid;
    }

    pub fn registerOrUpdate(self: *AssetDatabase, path: []const u8, meta: AssetMeta) !AssetUuid {
        const norm = try normalizePathAlloc(self.gpa, path);
        errdefer self.gpa.free(norm);

        if (self.by_uuid.get(meta.uuid)) |idx| {
            try self.by_path.ensureUnusedCapacity(self.gpa, 1);
            if (meta.source_hash != 0) try self.by_hash.ensureUnusedCapacity(self.gpa, 1);
            const rec = &self.records.items[idx];
            // If another record currently owns `norm`, detach it cleanly to avoid dangling path entries.
            if (self.by_path.get(norm)) |other_idx| {
                if (other_idx != idx) {
                    const other = &self.records.items[other_idx];
                    _ = self.by_path.remove(other.path);
                    _ = self.by_uuid.remove(other.uuid);
                    if (other.meta.source_hash != 0) {
                        if (self.by_hash.get(other.meta.source_hash)) |h_uuid| {
                            if (h_uuid.eql(other.uuid)) _ = self.by_hash.remove(other.meta.source_hash);
                        }
                    }
                    other.uuid = AssetUuid.nil;
                }
            }
            _ = self.by_path.remove(rec.path);
            self.gpa.free(rec.path);
            rec.path = norm;
            rec.meta.deinit(self.gpa);
            rec.meta = meta;
            self.by_path.putAssumeCapacity(rec.path, idx);
            if (meta.source_hash != 0) self.by_hash.putAssumeCapacity(meta.source_hash, meta.uuid);
            return meta.uuid;
        }

        // If a different UUID registers at an already-occupied path, replace that record in place
        // instead of orphaning it in `self.records`.
        if (self.by_path.get(norm)) |existing_idx| {
            try self.by_uuid.ensureUnusedCapacity(self.gpa, 1);
            if (meta.source_hash != 0) try self.by_hash.ensureUnusedCapacity(self.gpa, 1);
            const rec = &self.records.items[existing_idx];
            _ = self.by_uuid.remove(rec.uuid);
            if (rec.meta.source_hash != 0) {
                if (self.by_hash.get(rec.meta.source_hash)) |h_uuid| {
                    if (h_uuid.eql(rec.uuid)) _ = self.by_hash.remove(rec.meta.source_hash);
                }
            }
            _ = self.by_path.remove(rec.path);
            self.gpa.free(rec.path);
            rec.meta.deinit(self.gpa);
            rec.uuid = meta.uuid;
            rec.path = norm;
            rec.meta = meta;
            self.by_uuid.putAssumeCapacity(rec.uuid, existing_idx);
            self.by_path.putAssumeCapacity(rec.path, existing_idx);
            if (meta.source_hash != 0) self.by_hash.putAssumeCapacity(meta.source_hash, meta.uuid);
            return meta.uuid;
        }

        try self.records.ensureUnusedCapacity(self.gpa, 1);
        try self.by_uuid.ensureUnusedCapacity(self.gpa, 1);
        try self.by_path.ensureUnusedCapacity(self.gpa, 1);
        if (meta.source_hash != 0) try self.by_hash.ensureUnusedCapacity(self.gpa, 1);

        const idx = self.records.items.len;
        self.records.appendAssumeCapacity(.{
            .uuid = meta.uuid,
            .path = norm,
            .meta = meta,
        });
        self.by_uuid.putAssumeCapacity(meta.uuid, idx);
        self.by_path.putAssumeCapacity(self.records.items[idx].path, idx);
        if (meta.source_hash != 0) self.by_hash.putAssumeCapacity(meta.source_hash, meta.uuid);
        return meta.uuid;
    }

    /// Renames/moves an asset path while preserving its persistent `AssetUuid`.
    pub fn moveAsset(self: *AssetDatabase, old_path: []const u8, new_path: []const u8) !bool {
        const norm_old = try normalizePathAlloc(self.gpa, old_path);
        defer self.gpa.free(norm_old);
        const idx = self.by_path.get(norm_old) orelse return false;

        const norm_new = try normalizePathAlloc(self.gpa, new_path);
        errdefer self.gpa.free(norm_new);

        try self.by_path.ensureUnusedCapacity(self.gpa, 1);
        _ = self.by_path.remove(self.records.items[idx].path);
        self.gpa.free(self.records.items[idx].path);
        self.records.items[idx].path = norm_new;
        self.by_path.putAssumeCapacity(self.records.items[idx].path, idx);
        return true;
    }

    /// Scans `root_dir` recursively (supporting both relative and absolute paths), loading
    /// existing `.gmeta` sidecars or generating new ones. If a file lacks a `.gmeta` sidecar
    /// but matches a previously known content hash, its `AssetUuid` is preserved automatically!
    pub fn scanDirectory(self: *AssetDatabase, io: core.Io, root_dir: []const u8) !usize {
        const ScanFrame = struct {
            path: []u8,
            depth: u32,
        };
        const max_depth: u32 = 32;

        var stack: std.ArrayList(ScanFrame) = .empty;
        defer {
            for (stack.items) |f| self.gpa.free(f.path);
            stack.deinit(self.gpa);
        }

        const root_copy = try self.gpa.dupe(u8, root_dir);
        errdefer self.gpa.free(root_copy);
        try stack.append(self.gpa, .{ .path = root_copy, .depth = 0 });

        var discovered: usize = 0;
        while (stack.pop()) |frame| {
            defer self.gpa.free(frame.path);

            var dir = if (std.fs.path.isAbsolute(frame.path))
                try std.Io.Dir.openDirAbsolute(io, frame.path, .{ .iterate = true })
            else
                try std.Io.Dir.cwd().openDir(io, frame.path, .{ .iterate = true });
            defer dir.close(io);

            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind == .directory) {
                    if (frame.depth >= max_depth) continue;
                    const sub_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ frame.path, entry.name });
                    errdefer self.gpa.free(sub_path);
                    try stack.append(self.gpa, .{ .path = sub_path, .depth = frame.depth + 1 });
                    continue;
                }
                if (entry.kind != .file) continue;
                if (std.mem.endsWith(u8, entry.name, ".gmeta")) continue;

                const full_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ frame.path, entry.name });
                defer self.gpa.free(full_path);
                const meta_path = try std.fmt.allocPrint(self.gpa, "{s}.gmeta", .{full_path});
                defer self.gpa.free(meta_path);

                const content = core.compat.readFileAlloc(io, self.gpa, full_path, 64 * 1024 * 1024) catch continue;
                defer self.gpa.free(content);
                const content_hash = std.hash.XxHash64.hash(0, content);

                if (core.compat.readFileAlloc(io, self.gpa, meta_path, 64 * 1024)) |meta_txt| {
                    defer self.gpa.free(meta_txt);
                    if (AssetMeta.parse(self.gpa, meta_txt)) |parsed_const| {
                        var parsed = parsed_const;
                        errdefer parsed.deinit(self.gpa);
                        parsed.source_hash = content_hash;
                        _ = try self.registerOrUpdate(full_path, parsed);
                        discovered += 1;
                        continue;
                    } else |_| {}
                } else |_| {}

                // Generate sidecar (preserving UUID if content hash matched a moved asset)
                const uuid = self.by_hash.get(content_hash) orelse AssetUuid.fromPathHash(full_path);
                const meta: AssetMeta = .{
                    .uuid = uuid,
                    .importer = ImporterKind.inferFromPath(full_path),
                    .source_hash = content_hash,
                };
                const txt = try meta.serialize(self.gpa);
                defer self.gpa.free(txt);
                try core.compat.writeFileAll(io, meta_path, txt);
                _ = try self.registerOrUpdate(full_path, meta);
                discovered += 1;
            }
        }
        return discovered;
    }
};
