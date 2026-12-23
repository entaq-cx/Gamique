//! Typed asset loader registry and built-in loaders (`BytesAsset`, `TextAsset`, `ManifestAsset`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const handle = @import("handle.zig");

pub const AssetTypeId = handle.AssetTypeId;

/// Context passed to an asset loader (executed on background worker threads).
pub const LoadContext = struct {
    gpa: Allocator,
    io: core.Io,
    path: []const u8,
    raw_bytes: []const u8,
    /// Loaders can append dependency asset paths (owned by `gpa` via `addDependencyPath`).
    discovered_deps: *std.ArrayList([]u8),

    pub fn addDependencyPath(self: *LoadContext, dep_path: []const u8) !void {
        const owned = try self.gpa.dupe(u8, dep_path);
        errdefer self.gpa.free(owned);
        try self.discovered_deps.append(self.gpa, owned);
    }
};

pub const LoaderVTable = struct {
    type_id: AssetTypeId,
    type_name: []const u8,
    extensions: []const []const u8 = &.{},
    ctx: ?*anyopaque = null,
    loadFn: *const fn (ctx: ?*anyopaque, load_ctx: *LoadContext) anyerror!*anyopaque,
    destroyFn: *const fn (gpa: Allocator, ptr: *anyopaque) void,
    deinitInPlaceFn: ?*const fn (gpa: Allocator, ptr: *anyopaque) void = null,
};

/// Generates a type-safe `LoaderVTable` for any Zig struct `T`.
pub fn TypedLoader(comptime T: type) type {
    return struct {
        pub fn make(
            extensions: []const []const u8,
            ctx: ?*anyopaque,
            comptime loadTypedFn: fn (ctx: ?*anyopaque, load_ctx: *LoadContext) anyerror!T,
            comptime deinitTypedFn: fn (gpa: Allocator, value: *T) void,
        ) LoaderVTable {
            const Adapter = struct {
                fn loadOpaque(user_ctx: ?*anyopaque, load_ctx: *LoadContext) anyerror!*anyopaque {
                    var value = try loadTypedFn(user_ctx, load_ctx);
                    errdefer deinitTypedFn(load_ctx.gpa, &value);
                    const box = try load_ctx.gpa.create(T);
                    box.* = value;
                    return @ptrCast(box);
                }

                fn destroyOpaque(gpa: Allocator, raw_ptr: *anyopaque) void {
                    const typed_ptr: *T = @ptrCast(@alignCast(raw_ptr));
                    deinitTypedFn(gpa, typed_ptr);
                    gpa.destroy(typed_ptr);
                }

                fn deinitInPlaceOpaque(gpa: Allocator, raw_ptr: *anyopaque) void {
                    const typed_ptr: *T = @ptrCast(@alignCast(raw_ptr));
                    deinitTypedFn(gpa, typed_ptr);
                }
            };

            return .{
                .type_id = handle.assetTypeId(T),
                .type_name = @typeName(T),
                .extensions = extensions,
                .ctx = ctx,
                .loadFn = Adapter.loadOpaque,
                .destroyFn = Adapter.destroyOpaque,
                .deinitInPlaceFn = Adapter.deinitInPlaceOpaque,
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Built-in Asset Types
// ---------------------------------------------------------------------------

pub const BytesAsset = struct {
    data: []u8,

    pub fn deinit(gpa: Allocator, self: *BytesAsset) void {
        gpa.free(self.data);
        self.data = &.{};
    }

    pub fn loader() LoaderVTable {
        return TypedLoader(BytesAsset).make(&.{ ".bin", ".dat", ".wav", ".json" }, null, loadFn, deinit);
    }

    fn loadFn(_: ?*anyopaque, ctx: *LoadContext) !BytesAsset {
        return .{ .data = try ctx.gpa.dupe(u8, ctx.raw_bytes) };
    }
};

pub const TextAsset = struct {
    text: []u8,

    pub fn deinit(gpa: Allocator, self: *TextAsset) void {
        gpa.free(self.text);
        self.text = &.{};
    }

    pub fn loader() LoaderVTable {
        return TypedLoader(TextAsset).make(&.{ ".txt", ".json", ".hlsl", ".ini", ".cfg" }, null, loadFn, deinit);
    }

    fn loadFn(_: ?*anyopaque, ctx: *LoadContext) !TextAsset {
        if (!std.unicode.utf8ValidateSlice(ctx.raw_bytes)) return error.InvalidUtf8;
        return .{ .text = try ctx.gpa.dupe(u8, ctx.raw_bytes) };
    }
};

/// Simple line-oriented manifest asset (`key=value` and `dep=<path>` lines).
/// `dep=<path>` lines automatically register asset dependencies in `AssetServer`!
pub const ManifestAsset = struct {
    pub const Entry = struct {
        key: []u8,
        value: []u8,
    };

    entries: []Entry,
    deps: [][]u8,

    pub fn deinit(gpa: Allocator, self: *ManifestAsset) void {
        for (self.entries) |e| {
            gpa.free(e.key);
            gpa.free(e.value);
        }
        gpa.free(self.entries);
        for (self.deps) |d| gpa.free(d);
        gpa.free(self.deps);
        self.entries = &.{};
        self.deps = &.{};
    }

    pub fn get(self: *const ManifestAsset, key: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn loader() LoaderVTable {
        return TypedLoader(ManifestAsset).make(&.{".manifest"}, null, loadFn, deinit);
    }

    fn loadFn(_: ?*anyopaque, ctx: *LoadContext) !ManifestAsset {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |e| {
                ctx.gpa.free(e.key);
                ctx.gpa.free(e.value);
            }
            entries.deinit(ctx.gpa);
        }
        var deps: std.ArrayList([]u8) = .empty;
        errdefer {
            for (deps.items) |d| ctx.gpa.free(d);
            deps.deinit(ctx.gpa);
        }

        var it = std.mem.splitScalar(u8, ctx.raw_bytes, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const k = std.mem.trim(u8, line[0..eq], " \t");
            const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (k.len == 0) continue;

            if (std.mem.eql(u8, k, "dep")) {
                if (v.len > 0) {
                    try ctx.addDependencyPath(v);
                    const owned_dep = try ctx.gpa.dupe(u8, v);
                    errdefer ctx.gpa.free(owned_dep);
                    try deps.append(ctx.gpa, owned_dep);
                }
            } else {
                const ok = try ctx.gpa.dupe(u8, k);
                errdefer ctx.gpa.free(ok);
                const ov = try ctx.gpa.dupe(u8, v);
                errdefer ctx.gpa.free(ov);
                try entries.append(ctx.gpa, .{ .key = ok, .value = ov });
            }
        }

        const owned_entries = try entries.toOwnedSlice(ctx.gpa);
        errdefer {
            for (owned_entries) |e| {
                ctx.gpa.free(e.key);
                ctx.gpa.free(e.value);
            }
            ctx.gpa.free(owned_entries);
        }
        const owned_deps = try deps.toOwnedSlice(ctx.gpa);
        return .{
            .entries = owned_entries,
            .deps = owned_deps,
        };
    }
};

test "TypedLoader creates and destroys ManifestAsset with discovered dependencies" {
    const vtable = ManifestAsset.loader();
    var deps: std.ArrayList([]u8) = .empty;
    defer {
        for (deps.items) |d| std.testing.allocator.free(d);
        deps.deinit(std.testing.allocator);
    }

    var ctx: LoadContext = .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .path = "test.manifest",
        .raw_bytes = "# comment\nname=hero\ndep=textures/hero.bin\ndep=audio/step.wav\n",
        .discovered_deps = &deps,
    };

    const ptr = try vtable.loadFn(vtable.ctx, &ctx);
    defer vtable.destroyFn(std.testing.allocator, ptr);

    const m: *const ManifestAsset = @ptrCast(@alignCast(ptr));
    try std.testing.expectEqualStrings("hero", m.get("name").?);
    try std.testing.expectEqual(@as(usize, 2), deps.items.len);
    try std.testing.expectEqualStrings("textures/hero.bin", deps.items[0]);
    try std.testing.expectEqualStrings("audio/step.wav", deps.items[1]);
}
