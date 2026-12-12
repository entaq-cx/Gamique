//! Debug shader hot-reloader watching compiled bytecode/JSON or HLSL sources.
//!
//! Polls file modification timestamps at a configurable interval (or on manual
//! trigger) and optionally invokes `shadercross` when an `.hlsl` file changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const types = @import("types.zig");
const reflection = @import("shader_reflection.zig");

pub const WatchedShader = struct {
    name: []const u8,
    stage: types.ShaderStage,
    hlsl_path: ?[]const u8 = null,
    spirv_path: ?[]const u8 = null,
    dxil_path: ?[]const u8 = null,
    msl_path: ?[]const u8 = null,
    json_path: ?[]const u8 = null,
    last_mtime: i96 = 0,
};

pub const ReloadedShader = struct {
    name: []const u8,
    desc: types.ShaderDesc,
    owned_spirv: ?[]u8 = null,
    owned_dxil: ?[]u8 = null,
    owned_msl: ?[]u8 = null,

    pub fn deinit(self: *ReloadedShader, gpa: Allocator) void {
        if (self.owned_spirv) |b| gpa.free(b);
        if (self.owned_dxil) |b| gpa.free(b);
        if (self.owned_msl) |b| gpa.free(b);
    }
};

pub const ShaderHotReloader = struct {
    gpa: Allocator,
    watched: std.ArrayList(WatchedShader) = .empty,
    shadercross_exe: ?[]const u8 = null,
    poll_interval_s: f64 = 0.25,
    accum_s: f64 = 0.0,
    reload_count: u64 = 0,

    pub fn init(gpa: Allocator, shadercross_exe: ?[]const u8) ShaderHotReloader {
        return .{
            .gpa = gpa,
            .shadercross_exe = shadercross_exe,
        };
    }

    pub fn deinit(self: *ShaderHotReloader) void {
        self.watched.deinit(self.gpa);
    }

    pub fn watch(self: *ShaderHotReloader, io: core.Io, entry: WatchedShader) !void {
        var copy = entry;
        copy.last_mtime = maxMtime(io, copy);
        try self.watched.append(self.gpa, copy);
    }

    /// Accumulates frame delta and returns `true` whenever a poll cycle is due.
    pub fn tick(self: *ShaderHotReloader, dt_seconds: f64) bool {
        self.accum_s += dt_seconds;
        if (self.accum_s >= self.poll_interval_s) {
            self.accum_s = 0.0;
            return true;
        }
        return false;
    }

    /// Checks a single watched shader entry for changes (or forces a reload).
    pub fn checkEntry(
        self: *ShaderHotReloader,
        io: core.Io,
        index: usize,
        force: bool,
    ) !?ReloadedShader {
        if (index >= self.watched.items.len) return null;
        const entry = &self.watched.items[index];

        const hlsl_mtime = if (entry.hlsl_path) |p| core.compat.fileMtimeNs(io, p) catch 0 else 0;
        const cur_mtime = maxMtime(io, entry.*);
        if (!force and (cur_mtime == 0 or cur_mtime == entry.last_mtime)) {
            return null;
        }

        const hlsl_changed = force or (hlsl_mtime != 0 and hlsl_mtime > entry.last_mtime);
        entry.last_mtime = cur_mtime;

        if (hlsl_changed) {
            if (entry.hlsl_path) |hlsl| {
                if (self.shadercross_exe) |sc_exe| {
                    try self.compileHlsl(io, sc_exe, hlsl, entry.*);
                    entry.last_mtime = maxMtime(io, entry.*);
                }
            }
        }

        const max_bytes: usize = 16 * 1024 * 1024;
        var spv: ?[]u8 = null;
        errdefer if (spv) |b| self.gpa.free(b);
        var dxil: ?[]u8 = null;
        errdefer if (dxil) |b| self.gpa.free(b);
        var msl: ?[]u8 = null;
        errdefer if (msl) |b| self.gpa.free(b);

        if (entry.spirv_path) |p| {
            spv = core.compat.readFileAlloc(io, self.gpa, p, max_bytes) catch null;
        }
        if (entry.dxil_path) |p| {
            dxil = core.compat.readFileAlloc(io, self.gpa, p, max_bytes) catch null;
        }
        if (entry.msl_path) |p| {
            msl = core.compat.readFileAlloc(io, self.gpa, p, max_bytes) catch null;
        }

        if (spv == null and dxil == null and msl == null) {
            return error.ShaderBytecodeMissing;
        }

        var num_samplers: u32 = 0;
        var num_storage_textures: u32 = 0;
        var num_storage_buffers: u32 = 0;
        var num_uniform_buffers: u32 = 0;

        if (entry.json_path) |jp| {
            if (core.compat.readFileAlloc(io, self.gpa, jp, 1024 * 1024)) |json_bytes| {
                defer self.gpa.free(json_bytes);
                if (reflection.parseJson(self.gpa, json_bytes)) |parsed_const| {
                    var parsed = parsed_const;
                    defer parsed.deinit();
                    const v = parsed.value();
                    num_samplers = v.samplers;
                    num_storage_textures = v.storage_textures;
                    num_storage_buffers = v.storage_buffers;
                    num_uniform_buffers = v.uniform_buffers;
                } else |_| {}
            } else |_| {}
        }

        self.reload_count += 1;
        return .{
            .name = entry.name,
            .desc = .{
                .stage = entry.stage,
                .entrypoint = "main",
                .spirv = spv,
                .dxil = dxil,
                .msl = msl,
                .num_samplers = num_samplers,
                .num_storage_textures = num_storage_textures,
                .num_storage_buffers = num_storage_buffers,
                .num_uniform_buffers = num_uniform_buffers,
            },
            .owned_spirv = spv,
            .owned_dxil = dxil,
            .owned_msl = msl,
        };
    }

    fn compileHlsl(
        self: *ShaderHotReloader,
        io: core.Io,
        sc_exe: []const u8,
        hlsl_path: []const u8,
        entry: WatchedShader,
    ) !void {
        const stage_str: []const u8 = switch (entry.stage) {
            .vertex => "vertex",
            .fragment => "fragment",
        };
        const targets = [_]struct { fmt: []const u8, path: ?[]const u8 }{
            .{ .fmt = "SPIRV", .path = entry.spirv_path },
            .{ .fmt = "DXIL", .path = entry.dxil_path },
            .{ .fmt = "MSL", .path = entry.msl_path },
            .{ .fmt = "JSON", .path = entry.json_path },
        };
        for (targets) |t| {
            const out_path = t.path orelse continue;
            const argv = [_][]const u8{
                sc_exe,
                hlsl_path,
                "-s",
                "HLSL",
                "-d",
                t.fmt,
                "-t",
                stage_str,
                "-e",
                "main",
                "-o",
                out_path,
            };
            var res = try core.compat.runCommand(self.gpa, io, &argv);
            defer res.deinit(self.gpa);
            if (!res.exited_ok) {
                core.log.rhi.err("shadercross failed for {s} ({s}): {s}", .{
                    hlsl_path,
                    t.fmt,
                    res.stderr,
                });
                return error.ShaderCompileFailed;
            }
        }
    }
};

fn maxMtime(io: core.Io, entry: WatchedShader) i96 {
    var best: i96 = 0;
    const paths = [_]?[]const u8{
        entry.hlsl_path,
        entry.spirv_path,
        entry.dxil_path,
        entry.msl_path,
        entry.json_path,
    };
    for (paths) |p_opt| {
        const p = p_opt orelse continue;
        const m = core.compat.fileMtimeNs(io, p) catch 0;
        if (m > best) best = m;
    }
    return best;
}

test "ShaderHotReloader detects updated bytecode and parses reflection JSON" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const spv_path = ".zig-cache/tmp_hot_reload_test.spv";
    const json_path = ".zig-cache/tmp_hot_reload_test.json";
    defer std.Io.Dir.cwd().deleteFile(io, spv_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, json_path) catch {};

    try core.compat.writeFileAll(io, spv_path, "spv-v1");
    try core.compat.writeFileAll(
        io,
        json_path,
        \\{ "samplers": 1, "storage_textures": 0, "storage_buffers": 0, "uniform_buffers": 2 }
    );

    var reloader = ShaderHotReloader.init(std.testing.allocator, null);
    defer reloader.deinit();

    try reloader.watch(io, .{
        .name = "test_frag",
        .stage = .fragment,
        .spirv_path = spv_path,
        .json_path = json_path,
    });

    // No changes yet -> returns null
    try std.testing.expect((try reloader.checkEntry(io, 0, false)) == null);

    // Force reload (simulating an updated mtime across coarse FS clocks)
    try core.compat.writeFileAll(io, spv_path, "spv-v2");
    var reloaded = (try reloader.checkEntry(io, 0, true)).?;
    defer reloaded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("test_frag", reloaded.name);
    try std.testing.expectEqualStrings("spv-v2", reloaded.desc.spirv.?);
    try std.testing.expectEqual(@as(u32, 1), reloaded.desc.num_samplers);
    try std.testing.expectEqual(@as(u32, 2), reloaded.desc.num_uniform_buffers);
    try std.testing.expectEqual(@as(u64, 1), reloader.reload_count);
}
