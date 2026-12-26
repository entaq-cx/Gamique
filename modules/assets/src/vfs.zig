//! Virtual File System (`Vfs`), pure-Zig LZ4 block compression, and indexed `.gpak` archives.
//!
//! Development builds mount loose directories (hot-reloadable with mtime queries),
//! while release builds mount single-file compressed `.gpak` archives with O(log N)
//! sorted hash lookup and `XxHash64` / `CRC32` integrity verification.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const handle_mod = @import("handle.zig");

// ---------------------------------------------------------------------------
// Pure-Zig LZ4 Block Compressor & Decompressor
// ---------------------------------------------------------------------------

pub fn lz4Compress(gpa: Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (src.len == 0) return out.toOwnedSlice(gpa);

    const min_match: usize = 4;
    const hash_bits: usize = 12;
    const hash_size: usize = 1 << hash_bits;
    const invalid_ref: usize = std.math.maxInt(usize);
    var table: [hash_size]usize = @splat(invalid_ref);

    var anchor: usize = 0;
    var ip: usize = 0;
    const limit = if (src.len > 12) src.len - 12 else 0;

    while (ip < limit) {
        const seq = std.mem.readInt(u32, src[ip..][0..4], .little);
        const h = (seq *% 2654435761) >> (32 - hash_bits);
        const ref = table[h];
        table[h] = ip;

        if (ref != invalid_ref) {
            const dist = ip - ref;
            if (dist > 0 and dist <= 65535 and std.mem.eql(u8, src[ref .. ref + 4], src[ip .. ip + 4])) {
                // Extend match
                var match_len: usize = min_match;
                while (ip + match_len < src.len and src[ref + match_len] == src[ip + match_len]) {
                    match_len += 1;
                }

                const lit_len = ip - anchor;
                const lit_tok: u8 = @intCast(@min(lit_len, 15));
                const match_tok: u8 = @intCast(@min(match_len - min_match, 15));
                try out.append(gpa, (lit_tok << 4) | match_tok);

                if (lit_len >= 15) {
                    var rem = lit_len - 15;
                    while (rem >= 255) : (rem -= 255) try out.append(gpa, 255);
                    try out.append(gpa, @intCast(rem));
                }
                try out.appendSlice(gpa, src[anchor..ip]);

                var off_bytes: [2]u8 = undefined;
                std.mem.writeInt(u16, &off_bytes, @intCast(dist), .little);
                try out.appendSlice(gpa, &off_bytes);

                if (match_len - min_match >= 15) {
                    var rem = match_len - min_match - 15;
                    while (rem >= 255) : (rem -= 255) try out.append(gpa, 255);
                    try out.append(gpa, @intCast(rem));
                }

                ip += match_len;
                anchor = ip;
                continue;
            }
        }
        ip += 1;
    }

    // Trailing literals
    const lit_len = src.len - anchor;
    const lit_tok: u8 = @intCast(@min(lit_len, 15));
    try out.append(gpa, lit_tok << 4);
    if (lit_len >= 15) {
        var rem = lit_len - 15;
        while (rem >= 255) : (rem -= 255) try out.append(gpa, 255);
        try out.append(gpa, @intCast(rem));
    }
    try out.appendSlice(gpa, src[anchor..]);
    return out.toOwnedSlice(gpa);
}

pub fn lz4Decompress(gpa: Allocator, src: []const u8, uncompressed_size: usize) ![]u8 {
    const out = try gpa.alloc(u8, uncompressed_size);
    errdefer gpa.free(out);
    if (uncompressed_size == 0) return out;

    var ip: usize = 0;
    var op: usize = 0;
    while (ip < src.len) {
        const token = src[ip];
        ip += 1;

        var lit_len: usize = token >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= src.len) return error.CorruptCompressedData;
                const b = src[ip];
                ip += 1;
                lit_len = std.math.add(usize, lit_len, b) catch return error.CorruptCompressedData;
                if (lit_len > out.len - op) return error.CorruptCompressedData;
                if (b != 255) break;
            }
        }
        if (lit_len > src.len - ip or lit_len > out.len - op) return error.CorruptCompressedData;
        @memcpy(out[op .. op + lit_len], src[ip .. ip + lit_len]);
        ip += lit_len;
        op += lit_len;

        if (ip >= src.len) break;
        if (src.len - ip < 2) return error.CorruptCompressedData;
        const offset: usize = std.mem.readInt(u16, src[ip..][0..2], .little);
        ip += 2;
        if (offset == 0 or offset > op) return error.CorruptCompressedData;

        var match_len: usize = (token & 0x0F) + 4;
        if ((token & 0x0F) == 15) {
            while (true) {
                if (ip >= src.len) return error.CorruptCompressedData;
                const b = src[ip];
                ip += 1;
                match_len = std.math.add(usize, match_len, b) catch return error.CorruptCompressedData;
                if (match_len > out.len - op) return error.CorruptCompressedData;
                if (b != 255) break;
            }
        }
        if (match_len > out.len - op) return error.CorruptCompressedData;
        const match_src = op - offset;
        for (0..match_len) |mi| {
            out[op + mi] = out[match_src + mi];
        }
        op += match_len;
    }

    if (op != uncompressed_size) return error.CorruptCompressedData;
    return out;
}

// ---------------------------------------------------------------------------
// `.gpak` Indexed Archive Format (v1)
// ---------------------------------------------------------------------------

pub const pak_magic = "GPAK";
pub const pak_version: u32 = 1;

pub const CompressionMethod = enum(u8) {
    none = 0,
    lz4 = 1,
};

pub const PakEntry = extern struct {
    path_hash: u64,
    data_offset: u64,
    compressed_size: u64,
    uncompressed_size: u64,
    crc32: u32,
    compression: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(PakEntry) == 40);
}

const PakHeader = extern struct {
    magic: [4]u8 = pak_magic.*,
    version: u32 = pak_version,
    entry_count: u32 = 0,
    flags: u32 = 0,
    table_offset: u64 = 0,
    table_checksum: u64 = 0, // XxHash64 over entry table bytes
};

comptime {
    std.debug.assert(@sizeOf(PakHeader) == 32);
}

pub fn normalizeVirtualPath(buf: []u8, path: []const u8) []const u8 {
    var trimmed = path;
    while (trimmed.len > 0 and (trimmed[0] == '/' or trimmed[0] == '\\')) trimmed = trimmed[1..];
    const len = @min(trimmed.len, buf.len);
    for (0..len) |i| {
        buf[i] = if (trimmed[i] == '\\') '/' else trimmed[i];
    }
    return buf[0..len];
}

pub const PakWriter = struct {
    const Pending = struct {
        entry: PakEntry,
        payload: []u8,
    };

    gpa: Allocator,
    items: std.ArrayList(Pending) = .empty,

    pub fn init(gpa: Allocator) PakWriter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *PakWriter) void {
        for (self.items.items) |it| self.gpa.free(it.payload);
        self.items.deinit(self.gpa);
    }

    pub fn addFile(self: *PakWriter, virtual_path: []const u8, raw_data: []const u8, compress: bool) !void {
        var pbuf: [512]u8 = undefined;
        const norm = normalizeVirtualPath(&pbuf, virtual_path);
        const h = handle_mod.fnv1a64(norm);
        const crc = std.hash.Crc32.hash(raw_data);

        var method: CompressionMethod = .none;
        var payload: []u8 = undefined;
        if (compress and raw_data.len > 32) {
            const comp = try lz4Compress(self.gpa, raw_data);
            if (comp.len + 16 < raw_data.len) {
                method = .lz4;
                payload = comp;
            } else {
                self.gpa.free(comp);
                payload = try self.gpa.dupe(u8, raw_data);
            }
        } else {
            payload = try self.gpa.dupe(u8, raw_data);
        }
        errdefer self.gpa.free(payload);

        try self.items.append(self.gpa, .{
            .entry = .{
                .path_hash = h,
                .data_offset = 0,
                .compressed_size = payload.len,
                .uncompressed_size = raw_data.len,
                .crc32 = crc,
                .compression = @intFromEnum(method),
            },
            .payload = payload,
        });
    }

    pub fn finishBytes(self: *PakWriter, gpa: Allocator) ![]u8 {
        std.mem.sort(Pending, self.items.items, {}, struct {
            fn less(_: void, a: Pending, b: Pending) bool {
                return a.entry.path_hash < b.entry.path_hash;
            }
        }.less);

        var cursor: u64 = @sizeOf(PakHeader);
        for (self.items.items) |*it| {
            it.entry.data_offset = cursor;
            cursor = std.math.add(u64, cursor, it.entry.compressed_size) catch return error.InvalidPak;
        }
        const table_offset = cursor;
        const table_bytes_len = std.math.mul(usize, self.items.items.len, @sizeOf(PakEntry)) catch return error.InvalidPak;
        const total_u64 = std.math.add(u64, table_offset, @as(u64, table_bytes_len)) catch return error.InvalidPak;
        const total_len: usize = std.math.cast(usize, total_u64) orelse return error.InvalidPak;

        const out = try gpa.alloc(u8, total_len);
        errdefer gpa.free(out);

        var write_off: usize = @sizeOf(PakHeader);
        for (self.items.items) |it| {
            const sz: usize = @intCast(it.entry.compressed_size);
            @memcpy(out[write_off .. write_off + sz], it.payload);
            write_off += sz;
        }

        const table_start = write_off;
        for (self.items.items) |it| {
            const eb = std.mem.asBytes(&it.entry);
            @memcpy(out[write_off .. write_off + eb.len], eb);
            write_off += eb.len;
        }

        const hdr: PakHeader = .{
            .entry_count = @intCast(self.items.items.len),
            .table_offset = table_offset,
            .table_checksum = std.hash.XxHash64.hash(0, out[table_start .. table_start + table_bytes_len]),
        };
        @memcpy(out[0..@sizeOf(PakHeader)], std.mem.asBytes(&hdr));
        return out;
    }

    pub fn writeToFile(self: *PakWriter, io: core.Io, path: []const u8) !void {
        const bytes = try self.finishBytes(self.gpa);
        defer self.gpa.free(bytes);
        try core.compat.writeFileAll(io, path, bytes);
    }
};

pub const PakArchive = struct {
    gpa: Allocator,
    entries: []PakEntry,
    backing_bytes: ?[]const u8 = null,
    owned_bytes: ?[]u8 = null,
    file: ?std.Io.File = null,
    io: ?core.Io = null,

    pub fn openMemory(gpa: Allocator, bytes: []const u8, take_ownership: bool) !PakArchive {
        if (bytes.len < @sizeOf(PakHeader)) return error.InvalidPak;
        var hdr: PakHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), bytes[0..@sizeOf(PakHeader)]);
        if (!std.mem.eql(u8, &hdr.magic, pak_magic) or hdr.version != pak_version) return error.InvalidPak;

        const table_len = std.math.mul(usize, hdr.entry_count, @sizeOf(PakEntry)) catch return error.InvalidPak;
        const table_off = std.math.cast(usize, hdr.table_offset) orelse return error.InvalidPak;
        const table_end = std.math.add(usize, table_off, table_len) catch return error.InvalidPak;
        if (table_end > bytes.len) return error.InvalidPak;

        const table_slice = bytes[table_off..table_end];
        if (std.hash.XxHash64.hash(0, table_slice) != hdr.table_checksum) return error.CorruptPakChecksum;

        const entries = try gpa.alloc(PakEntry, hdr.entry_count);
        errdefer gpa.free(entries);
        for (entries, 0..) |*e, i| {
            const off = i * @sizeOf(PakEntry);
            @memcpy(std.mem.asBytes(e), table_slice[off .. off + @sizeOf(PakEntry)]);
        }

        return .{
            .gpa = gpa,
            .entries = entries,
            .backing_bytes = bytes,
            .owned_bytes = if (take_ownership) @constCast(bytes) else null,
        };
    }

    pub fn openFile(gpa: Allocator, io: core.Io, path: []const u8) !PakArchive {
        const bytes = try core.compat.readFileAlloc(io, gpa, path, 512 * 1024 * 1024);
        errdefer gpa.free(bytes);
        return openMemory(gpa, bytes, true);
    }

    pub fn deinit(self: *PakArchive) void {
        if (self.file) |f| {
            if (self.io) |io| f.close(io);
        }
        if (self.owned_bytes) |b| self.gpa.free(b);
        self.gpa.free(self.entries);
    }

    pub fn findEntry(self: *const PakArchive, virtual_path: []const u8) ?PakEntry {
        var pbuf: [512]u8 = undefined;
        const norm = normalizeVirtualPath(&pbuf, virtual_path);
        const h = handle_mod.fnv1a64(norm);

        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const mh = self.entries[mid].path_hash;
            if (mh == h) return self.entries[mid];
            if (mh < h) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    pub const default_max_entry_bytes: usize = 512 * 1024 * 1024;

    pub fn readFile(self: *const PakArchive, gpa: Allocator, virtual_path: []const u8) ![]u8 {
        return self.readFileBounded(gpa, virtual_path, default_max_entry_bytes);
    }

    pub fn readFileBounded(self: *const PakArchive, gpa: Allocator, virtual_path: []const u8, max_bytes: usize) ![]u8 {
        const e = self.findEntry(virtual_path) orelse return error.FileNotFound;
        const src_all = self.backing_bytes orelse return error.FileNotFound;
        const off = std.math.cast(usize, e.data_offset) orelse return error.InvalidPak;
        const csz = std.math.cast(usize, e.compressed_size) orelse return error.InvalidPak;
        const usz = std.math.cast(usize, e.uncompressed_size) orelse return error.InvalidPak;
        const data_end = std.math.add(usize, off, csz) catch return error.InvalidPak;
        if (data_end > src_all.len) return error.InvalidPak;

        const method: CompressionMethod = switch (e.compression) {
            @intFromEnum(CompressionMethod.none) => .none,
            @intFromEnum(CompressionMethod.lz4) => .lz4,
            else => return error.InvalidPak,
        };
        if (usz > max_bytes) return error.FileTooBig;

        const comp_slice = src_all[off..data_end];
        const out = switch (method) {
            .none => blk: {
                if (csz != usz) return error.InvalidPak;
                break :blk try gpa.dupe(u8, comp_slice);
            },
            .lz4 => try lz4Decompress(gpa, comp_slice, usz),
        };
        errdefer gpa.free(out);
        if (std.hash.Crc32.hash(out) != e.crc32) return error.CorruptPakChecksum;
        return out;
    }
};

// ---------------------------------------------------------------------------
// Virtual File System (`Vfs`)
// ---------------------------------------------------------------------------

const MountKind = union(enum) {
    directory: []u8,
    pak_owned: PakArchive,
    pak_borrowed: *const PakArchive,
};

const MountPoint = struct {
    prefix: []u8,
    priority: i32,
    kind: MountKind,
};

pub const Vfs = struct {
    gpa: Allocator,
    io: core.Io,
    mounts: std.ArrayList(MountPoint) = .empty,

    pub fn init(gpa: Allocator, io: core.Io) Vfs {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Vfs) void {
        for (self.mounts.items) |*m| {
            self.gpa.free(m.prefix);
            switch (m.kind) {
                .directory => |d| self.gpa.free(d),
                .pak_owned => |*p| p.deinit(),
                .pak_borrowed => {},
            }
        }
        self.mounts.deinit(self.gpa);
    }

    fn sortMounts(self: *Vfs) void {
        std.mem.sort(MountPoint, self.mounts.items, {}, struct {
            fn less(_: void, a: MountPoint, b: MountPoint) bool {
                return a.priority > b.priority; // higher priority searched first
            }
        }.less);
    }

    pub fn mountDirectory(self: *Vfs, mount_prefix: []const u8, host_dir: []const u8, priority: i32) !void {
        var pbuf: [256]u8 = undefined;
        const norm_p = normalizeVirtualPath(&pbuf, mount_prefix);
        const owned_p = try self.gpa.dupe(u8, norm_p);
        errdefer self.gpa.free(owned_p);
        const owned_d = try self.gpa.dupe(u8, host_dir);
        errdefer self.gpa.free(owned_d);
        try self.mounts.append(self.gpa, .{
            .prefix = owned_p,
            .priority = priority,
            .kind = .{ .directory = owned_d },
        });
        self.sortMounts();
    }

    pub fn mountPak(self: *Vfs, mount_prefix: []const u8, pak: PakArchive, priority: i32) !void {
        var pbuf: [256]u8 = undefined;
        const norm_p = normalizeVirtualPath(&pbuf, mount_prefix);
        const owned_p = try self.gpa.dupe(u8, norm_p);
        errdefer self.gpa.free(owned_p);
        try self.mounts.append(self.gpa, .{
            .prefix = owned_p,
            .priority = priority,
            .kind = .{ .pak_owned = pak },
        });
        self.sortMounts();
    }

    pub fn mountPakRef(self: *Vfs, mount_prefix: []const u8, pak: *const PakArchive, priority: i32) !void {
        var pbuf: [256]u8 = undefined;
        const norm_p = normalizeVirtualPath(&pbuf, mount_prefix);
        const owned_p = try self.gpa.dupe(u8, norm_p);
        errdefer self.gpa.free(owned_p);
        try self.mounts.append(self.gpa, .{
            .prefix = owned_p,
            .priority = priority,
            .kind = .{ .pak_borrowed = pak },
        });
        self.sortMounts();
    }

    fn stripMountPrefix(prefix: []const u8, norm_path: []const u8) ?[]const u8 {
        if (prefix.len == 0) return norm_path;
        if (!std.mem.startsWith(u8, norm_path, prefix)) return null;
        if (norm_path.len == prefix.len) return "";
        if (norm_path[prefix.len] != '/') return null;
        return norm_path[prefix.len + 1 ..];
    }

    fn normalizeVirtualPathAlloc(gpa: Allocator, stack_buf: *[512]u8, path: []const u8) !struct { slice: []const u8, heap: ?[]u8 } {
        var trimmed = path;
        while (trimmed.len > 0 and (trimmed[0] == '/' or trimmed[0] == '\\')) trimmed = trimmed[1..];
        if (trimmed.len <= stack_buf.len) {
            for (0..trimmed.len) |i| {
                stack_buf[i] = if (trimmed[i] == '\\') '/' else trimmed[i];
            }
            return .{ .slice = stack_buf[0..trimmed.len], .heap = null };
        }
        const heap = try gpa.alloc(u8, trimmed.len);
        for (0..trimmed.len) |i| {
            heap[i] = if (trimmed[i] == '\\') '/' else trimmed[i];
        }
        return .{ .slice = heap, .heap = heap };
    }

    pub fn readFileAlloc(self: *const Vfs, gpa: Allocator, virtual_path: []const u8, max_bytes: usize) ![]u8 {
        var pbuf: [512]u8 = undefined;
        const norm_res = try normalizeVirtualPathAlloc(gpa, &pbuf, virtual_path);
        defer if (norm_res.heap) |h| gpa.free(h);
        const norm = norm_res.slice;

        for (self.mounts.items) |*m| {
            const rel = stripMountPrefix(m.prefix, norm) orelse continue;
            switch (m.kind) {
                .directory => |dir| {
                    const host_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, rel });
                    defer gpa.free(host_path);
                    return core.compat.readFileAlloc(self.io, gpa, host_path, max_bytes) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                },
                .pak_owned => |*pak| {
                    return pak.readFileBounded(gpa, rel, max_bytes) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                },
                .pak_borrowed => |pak| {
                    return pak.readFileBounded(gpa, rel, max_bytes) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                },
            }
        }
        return error.FileNotFound;
    }

    pub fn exists(self: *const Vfs, virtual_path: []const u8) bool {
        var pbuf: [512]u8 = undefined;
        const norm_res = normalizeVirtualPathAlloc(self.gpa, &pbuf, virtual_path) catch return false;
        defer if (norm_res.heap) |h| self.gpa.free(h);
        const norm = norm_res.slice;
        for (self.mounts.items) |*m| {
            const rel = stripMountPrefix(m.prefix, norm) orelse continue;
            switch (m.kind) {
                .directory => |dir| {
                    const host_path = std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ dir, rel }) catch return false;
                    defer self.gpa.free(host_path);
                    var f = (if (std.fs.path.isAbsolute(host_path))
                        std.Io.Dir.openFileAbsolute(self.io, host_path, .{})
                    else
                        std.Io.Dir.cwd().openFile(self.io, host_path, .{})) catch continue;
                    f.close(self.io);
                    return true;
                },
                .pak_owned => |*pak| {
                    if (pak.findEntry(rel) != null) return true;
                },
                .pak_borrowed => |pak| {
                    if (pak.findEntry(rel) != null) return true;
                },
            }
        }
        return false;
    }

    /// Resolves a virtual path to its backing loose host filesystem path if the
    /// highest-priority matching mount is a directory containing that file.
    /// Returns `null` when shadowed by a `.gpak` archive entry or missing.
    pub fn resolveHostPathAlloc(self: *const Vfs, gpa: Allocator, virtual_path: []const u8) !?[]u8 {
        var pbuf: [512]u8 = undefined;
        const norm = normalizeVirtualPath(&pbuf, virtual_path);
        for (self.mounts.items) |*m| {
            const rel = stripMountPrefix(m.prefix, norm) orelse continue;
            switch (m.kind) {
                .directory => |dir| {
                    const host_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, rel });
                    errdefer gpa.free(host_path);
                    var f = (if (std.fs.path.isAbsolute(host_path))
                        std.Io.Dir.openFileAbsolute(self.io, host_path, .{})
                    else
                        std.Io.Dir.cwd().openFile(self.io, host_path, .{})) catch {
                        gpa.free(host_path);
                        continue;
                    };
                    f.close(self.io);
                    return host_path;
                },
                .pak_owned => |*pak| {
                    if (pak.findEntry(rel) != null) return null;
                },
                .pak_borrowed => |pak| {
                    if (pak.findEntry(rel) != null) return null;
                },
            }
        }
        return null;
    }
};
