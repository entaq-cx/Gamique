//! Debug shader hot-reloader watching compiled bytecode/JSON or HLSL sources.
//!
//! Polls file modification timestamps at a configurable interval (or on manual
//! trigger) and optionally invokes `shadercross` when an `.hlsl` file changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const types = @import("types.zig");
const reflection = @import("shader_reflection.zig");

pub const HotReloadShaderStage = enum {
    vertex,
    fragment,
    compute,
};

pub const WatchedShader = struct {
    name: []const u8,
    stage: HotReloadShaderStage,
    hlsl_path: ?[]const u8 = null,
    spirv_path: ?[]const u8 = null,
    dxil_path: ?[]const u8 = null,
    msl_path: ?[]const u8 = null,
    wgsl_path: ?[]const u8 = null,
    json_path: ?[]const u8 = null,
    last_mtime: i96 = 0,
};

pub const ReloadedShader = struct {
    name: []const u8,
    stage: HotReloadShaderStage = .fragment,
    desc: ?types.ShaderDesc = null,
    compute_desc: ?types.ComputePipelineDesc = null,
    owned_spirv: ?[]u8 = null,
    owned_dxil: ?[]u8 = null,
    owned_msl: ?[]u8 = null,
    owned_wgsl: ?[]u8 = null,

    pub fn deinit(self: *ReloadedShader, gpa: Allocator) void {
        if (self.owned_spirv) |b| gpa.free(b);
        if (self.owned_dxil) |b| gpa.free(b);
        if (self.owned_msl) |b| gpa.free(b);
        if (self.owned_wgsl) |b| gpa.free(b);
    }
};

pub const ShaderHotReloader = struct {
    gpa: Allocator,
    watched: std.ArrayList(WatchedShader) = .empty,
    shadercross_exe: ?[]const u8 = null,
    /// Bytecode formats to cross-compile when an `.hlsl` source changes.
    /// Defaults to formats relevant to the current host OS; `App` narrows this
    /// further to the active GPU backend's supported shader formats.
    target_formats: types.ShaderFormatMask = types.ShaderFormatMask.hostDefault(),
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
        copy.last_mtime = maxMtime(io, copy, self.shadercross_exe != null);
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
        return self.checkEntryWithRunner(io, index, force, defaultCompileRunner, null);
    }

    const CompileRunnerFn = *const fn (
        ctx: ?*anyopaque,
        gpa: Allocator,
        io: core.Io,
        argv: []const []const u8,
    ) anyerror!core.compat.RunOutput;

    fn defaultCompileRunner(
        _: ?*anyopaque,
        gpa: Allocator,
        io: core.Io,
        argv: []const []const u8,
    ) anyerror!core.compat.RunOutput {
        return core.compat.runCommand(gpa, io, argv);
    }

    fn checkEntryWithRunner(
        self: *ShaderHotReloader,
        io: core.Io,
        index: usize,
        force: bool,
        runner: CompileRunnerFn,
        runner_ctx: ?*anyopaque,
    ) !?ReloadedShader {
        if (index >= self.watched.items.len) return null;
        const entry = &self.watched.items[index];

        const can_compile_hlsl = (self.shadercross_exe != null and entry.hlsl_path != null);
        const cur_mtime = maxMtime(io, entry.*, can_compile_hlsl);
        if (!force and (cur_mtime == 0 or cur_mtime == entry.last_mtime)) {
            return null;
        }

        var load_formats: types.ShaderFormatMask = types.ShaderFormatMask.all;
        if (can_compile_hlsl) {
            const hlsl_path = entry.hlsl_path.?;
            const hlsl_mtime = core.compat.fileMtimeNs(io, hlsl_path) catch 0;
            const hlsl_changed = force or (hlsl_mtime != 0 and hlsl_mtime > entry.last_mtime);
            if (hlsl_changed) {
                load_formats = self.compileHlslWithRunner(
                    io,
                    self.shadercross_exe.?,
                    hlsl_path,
                    entry.*,
                    runner,
                    runner_ctx,
                ) catch |err| {
                    // Advance past a broken HLSL save so polling waits for the next edit
                    // instead of spawning shadercross repeatedly every tick.
                    if (hlsl_mtime > entry.last_mtime) entry.last_mtime = hlsl_mtime;
                    return err;
                };
            }
        }

        const max_bytes: usize = 16 * 1024 * 1024;
        var spv: ?[]u8 = null;
        errdefer if (spv) |b| self.gpa.free(b);
        var dxil: ?[]u8 = null;
        errdefer if (dxil) |b| self.gpa.free(b);
        var msl: ?[]u8 = null;
        errdefer if (msl) |b| self.gpa.free(b);
        var wgsl: ?[]u8 = null;
        errdefer if (wgsl) |b| self.gpa.free(b);

        if (load_formats.spirv) {
            if (entry.spirv_path) |p| {
                spv = readNonEmptyFile(io, self.gpa, p, max_bytes);
            }
        }
        if (load_formats.dxil) {
            if (entry.dxil_path) |p| {
                dxil = readNonEmptyFile(io, self.gpa, p, max_bytes);
            }
        }
        if (load_formats.msl) {
            if (entry.msl_path) |p| {
                msl = readNonEmptyFile(io, self.gpa, p, max_bytes);
            }
        }
        if (load_formats.wgsl) {
            if (entry.wgsl_path) |p| {
                wgsl = readNonEmptyFile(io, self.gpa, p, max_bytes);
            }
        }

        if (spv == null and dxil == null and msl == null and wgsl == null) {
            return error.ShaderBytecodeMissing;
        }

        var num_samplers: u32 = 0;
        var num_storage_textures: u32 = 0;
        var num_storage_buffers: u32 = 0;
        var num_uniform_buffers: u32 = 0;
        var num_ro_tex: u32 = 0;
        var num_ro_buf: u32 = 0;
        var num_rw_tex: u32 = 0;
        var num_rw_buf: u32 = 0;
        var tc_x: u32 = 1;
        var tc_y: u32 = 1;
        var tc_z: u32 = 1;

        if (entry.json_path) |jp| {
            const json_bytes = core.compat.readFileAlloc(io, self.gpa, jp, 1024 * 1024) catch |err| {
                core.log.rhi.warn("failed to read shader reflection JSON '{s}': {t}", .{ jp, err });
                return error.ShaderReflectionFailed;
            };
            defer self.gpa.free(json_bytes);

            var parsed = reflection.parseJson(self.gpa, json_bytes) catch |err| {
                core.log.rhi.warn("failed to parse shader reflection JSON '{s}': {t}", .{ jp, err });
                return error.ShaderReflectionFailed;
            };
            defer parsed.deinit();

            const v = parsed.value();
            num_samplers = v.samplers;
            num_storage_textures = v.storage_textures;
            num_storage_buffers = v.storage_buffers;
            num_uniform_buffers = v.uniform_buffers;
            num_ro_tex = v.readonly_storage_textures;
            num_ro_buf = v.readonly_storage_buffers;
            num_rw_tex = v.readwrite_storage_textures;
            num_rw_buf = v.readwrite_storage_buffers;
            tc_x = @max(v.threadcount_x, 1);
            tc_y = @max(v.threadcount_y, 1);
            tc_z = @max(v.threadcount_z, 1);
        }

        entry.last_mtime = maxMtime(io, entry.*, can_compile_hlsl);
        self.reload_count += 1;

        const gfx_desc: ?types.ShaderDesc = switch (entry.stage) {
            .vertex => .{
                .stage = .vertex,
                .entrypoint = "main",
                .spirv = spv,
                .dxil = dxil,
                .msl = msl,
                .wgsl = wgsl,
                .num_samplers = num_samplers,
                .num_storage_textures = num_storage_textures,
                .num_storage_buffers = num_storage_buffers,
                .num_uniform_buffers = num_uniform_buffers,
            },
            .fragment => .{
                .stage = .fragment,
                .entrypoint = "main",
                .spirv = spv,
                .dxil = dxil,
                .msl = msl,
                .wgsl = wgsl,
                .num_samplers = num_samplers,
                .num_storage_textures = num_storage_textures,
                .num_storage_buffers = num_storage_buffers,
                .num_uniform_buffers = num_uniform_buffers,
            },
            .compute => null,
        };
        const compute_desc: ?types.ComputePipelineDesc = if (entry.stage == .compute) .{
            .entrypoint = "main",
            .spirv = spv,
            .dxil = dxil,
            .msl = msl,
            .wgsl = wgsl,
            .num_samplers = num_samplers,
            .num_readonly_storage_textures = num_ro_tex,
            .num_readonly_storage_buffers = num_ro_buf,
            .num_readwrite_storage_textures = num_rw_tex,
            .num_readwrite_storage_buffers = num_rw_buf,
            .num_uniform_buffers = num_uniform_buffers,
            .threadcount_x = tc_x,
            .threadcount_y = tc_y,
            .threadcount_z = tc_z,
            .label = entry.name,
        } else null;

        return .{
            .name = entry.name,
            .stage = entry.stage,
            .desc = gfx_desc,
            .compute_desc = compute_desc,
            .owned_spirv = spv,
            .owned_dxil = dxil,
            .owned_msl = msl,
            .owned_wgsl = wgsl,
        };
    }

    fn resolveCompileMask(entry: WatchedShader, target_formats: types.ShaderFormatMask) types.ShaderFormatMask {
        const available: types.ShaderFormatMask = .{
            .spirv = entry.spirv_path != null,
            .dxil = entry.dxil_path != null,
            .msl = entry.msl_path != null,
            .wgsl = entry.wgsl_path != null,
        };
        const selected = types.ShaderFormatMask.intersect(available, target_formats);
        if (selected.any()) return selected;
        // If caller configured only format(s) outside the default mask (e.g. an explicit
        // single-format test entry), fall back to whichever bytecode paths were configured.
        return available;
    }

    fn compileHlslWithRunner(
        self: *ShaderHotReloader,
        io: core.Io,
        sc_exe: []const u8,
        hlsl_path: []const u8,
        entry: WatchedShader,
        runner: CompileRunnerFn,
        runner_ctx: ?*anyopaque,
    ) !types.ShaderFormatMask {
        const stage_str: []const u8 = switch (entry.stage) {
            .vertex => "vertex",
            .fragment => "fragment",
            .compute => "compute",
        };
        const wanted = resolveCompileMask(entry, self.target_formats);
        if (!wanted.any()) {
            return error.ShaderBytecodeMissing;
        }

        const BytecodeTarget = struct {
            fmt: []const u8,
            path: ?[]const u8,
            enabled: bool,
            kind: types.ShaderFormat,
        };
        const bytecode_targets = [_]BytecodeTarget{
            .{ .fmt = "SPIRV", .path = entry.spirv_path, .enabled = wanted.spirv, .kind = .spirv },
            .{ .fmt = "DXIL", .path = entry.dxil_path, .enabled = wanted.dxil, .kind = .dxil },
            .{ .fmt = "MSL", .path = entry.msl_path, .enabled = wanted.msl, .kind = .msl },
            .{ .fmt = "WGSL", .path = entry.wgsl_path, .enabled = wanted.wgsl, .kind = .wgsl },
        };

        var succeeded: types.ShaderFormatMask = .{};
        for (bytecode_targets) |t| {
            if (!t.enabled) continue;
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
            var res = runner(runner_ctx, self.gpa, io, &argv) catch |err| {
                core.log.rhi.warn("shadercross invocation failed for {s} ({s}): {t}", .{
                    hlsl_path,
                    t.fmt,
                    err,
                });
                continue;
            };
            defer res.deinit(self.gpa);
            if (!res.exited_ok) {
                core.log.rhi.warn("shadercross failed for {s} ({s}): {s}", .{
                    hlsl_path,
                    t.fmt,
                    res.stderr,
                });
                continue;
            }
            switch (t.kind) {
                .spirv => succeeded.spirv = true,
                .dxil => succeeded.dxil = true,
                .msl => succeeded.msl = true,
                .wgsl => succeeded.wgsl = true,
            }
        }

        if (!succeeded.any()) {
            return error.ShaderCompileFailed;
        }

        if (entry.json_path) |json_out| {
            const argv = [_][]const u8{
                sc_exe,
                hlsl_path,
                "-s",
                "HLSL",
                "-d",
                "JSON",
                "-t",
                stage_str,
                "-e",
                "main",
                "-o",
                json_out,
            };
            var res = try runner(runner_ctx, self.gpa, io, &argv);
            defer res.deinit(self.gpa);
            if (!res.exited_ok) {
                core.log.rhi.warn("shadercross failed for {s} (JSON): {s}", .{
                    hlsl_path,
                    res.stderr,
                });
                return error.ShaderCompileFailed;
            }
        }

        return succeeded;
    }
};

fn readNonEmptyFile(io: core.Io, gpa: Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    const bytes = core.compat.readFileAlloc(io, gpa, path, max_bytes) catch return null;
    if (bytes.len == 0) {
        gpa.free(bytes);
        return null;
    }
    return bytes;
}

fn maxMtime(io: core.Io, entry: WatchedShader, include_hlsl: bool) i96 {
    var best: i96 = 0;
    const paths = [_]?[]const u8{
        if (include_hlsl) entry.hlsl_path else null,
        entry.spirv_path,
        entry.dxil_path,
        entry.msl_path,
        entry.wgsl_path,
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
    try std.testing.expectEqualStrings("spv-v2", reloaded.desc.?.spirv.?);
    try std.testing.expectEqual(@as(u32, 1), reloaded.desc.?.num_samplers);
    try std.testing.expectEqual(@as(u32, 2), reloaded.desc.?.num_uniform_buffers);
    try std.testing.expectEqual(@as(u64, 1), reloader.reload_count);
}

test "ShaderHotReloader rejects missing or malformed reflection JSON without emitting zeroed bindings" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const spv_path = ".zig-cache/tmp_hot_reload_json_err.spv";
    const json_path = ".zig-cache/tmp_hot_reload_json_err.json";
    defer std.Io.Dir.cwd().deleteFile(io, spv_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, json_path) catch {};

    try core.compat.writeFileAll(io, spv_path, "spv-ok");
    std.Io.Dir.cwd().deleteFile(io, json_path) catch {};

    var reloader = ShaderHotReloader.init(std.testing.allocator, null);
    defer reloader.deinit();

    try reloader.watch(io, .{
        .name = "bad_json_frag",
        .stage = .fragment,
        .spirv_path = spv_path,
        .json_path = json_path,
    });
    // Simulate a pending mtime change so non-forced polls also attempt reload.
    const saved_mtime = reloader.watched.items[0].last_mtime - 10;
    reloader.watched.items[0].last_mtime = saved_mtime;

    // Missing JSON file must fail with ShaderReflectionFailed (not emit 0 samplers/uniforms!)
    try std.testing.expectError(error.ShaderReflectionFailed, reloader.checkEntry(io, 0, false));
    try std.testing.expectEqual(@as(u64, 0), reloader.reload_count);
    try std.testing.expectEqual(saved_mtime, reloader.watched.items[0].last_mtime);

    // Truncated/corrupt JSON during transient editor save must also fail cleanly without advancing mtime.
    try core.compat.writeFileAll(io, json_path, "{ \"samplers\": ");
    try std.testing.expectError(error.ShaderReflectionFailed, reloader.checkEntry(io, 0, false));
    try std.testing.expectEqual(@as(u64, 0), reloader.reload_count);
    try std.testing.expectEqual(saved_mtime, reloader.watched.items[0].last_mtime);

    // Once valid JSON lands, the very next non-forced poll succeeds with exact binding counts!
    try core.compat.writeFileAll(
        io,
        json_path,
        \\{ "samplers": 3, "storage_textures": 1, "storage_buffers": 2, "uniform_buffers": 4 }
    );
    var reloaded = (try reloader.checkEntry(io, 0, false)).?;
    defer reloaded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 3), reloaded.desc.?.num_samplers);
    try std.testing.expectEqual(@as(u32, 1), reloaded.desc.?.num_storage_textures);
    try std.testing.expectEqual(@as(u32, 2), reloaded.desc.?.num_storage_buffers);
    try std.testing.expectEqual(@as(u32, 4), reloaded.desc.?.num_uniform_buffers);
    try std.testing.expectEqual(@as(u64, 1), reloader.reload_count);
}

test "ShaderHotReloader ignores HLSL edits when shadercross_exe is null" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const hlsl_path = ".zig-cache/tmp_hot_reload_no_sc.hlsl";
    const spv_path = ".zig-cache/tmp_hot_reload_no_sc.spv";
    defer std.Io.Dir.cwd().deleteFile(io, hlsl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, spv_path) catch {};

    try core.compat.writeFileAll(io, spv_path, "spv-v1");
    std.Io.Dir.cwd().deleteFile(io, hlsl_path) catch {};

    var reloader = ShaderHotReloader.init(std.testing.allocator, null);
    defer reloader.deinit();

    try reloader.watch(io, .{
        .name = "no_sc_shader",
        .stage = .fragment,
        .hlsl_path = hlsl_path,
        .spirv_path = spv_path,
    });
    const mtime_before = reloader.watched.items[0].last_mtime;

    // Create/touch HLSL file with a strictly future mtime while compiled SPIR-V is unchanged.
    try core.compat.writeFileAll(io, hlsl_path, "// edited hlsl");
    {
        var f = try std.Io.Dir.cwd().openFile(io, hlsl_path, .{ .mode = .read_write });
        defer f.close(io);
        const future_ts: std.Io.Timestamp = .{ .nanoseconds = mtime_before + 10_000_000_000 };
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = future_ts } });
    }
    try std.testing.expect((try core.compat.fileMtimeNs(io, hlsl_path)) > mtime_before);

    // Without shadercross_exe, editing HLSL must NOT trigger a spurious reload or bump reload_count!
    try std.testing.expect((try reloader.checkEntry(io, 0, false)) == null);
    try std.testing.expectEqual(@as(u64, 0), reloader.reload_count);
    try std.testing.expectEqual(mtime_before, reloader.watched.items[0].last_mtime);
}

test "ShaderHotReloader compiles only target platform formats and tolerates unused format failures" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const hlsl_path = ".zig-cache/tmp_hot_reload_compile.hlsl";
    const spv_path = ".zig-cache/tmp_hot_reload_compile.spv";
    const dxil_path = ".zig-cache/tmp_hot_reload_compile.dxil";
    const msl_path = ".zig-cache/tmp_hot_reload_compile.msl";
    const json_path = ".zig-cache/tmp_hot_reload_compile.json";
    defer std.Io.Dir.cwd().deleteFile(io, hlsl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, spv_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, dxil_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, msl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, json_path) catch {};

    try core.compat.writeFileAll(io, hlsl_path, "float4 main() : SV_Target0 { return 1; }");
    try core.compat.writeFileAll(io, spv_path, "stale-spv");
    try core.compat.writeFileAll(io, dxil_path, "stale-dxil");
    try core.compat.writeFileAll(io, msl_path, "stale-msl");
    try core.compat.writeFileAll(io, json_path, "{ \"samplers\": 0, \"uniform_buffers\": 0 }");

    const MockState = struct {
        fail_dxil: bool = false,
        fail_all_bytecode: bool = false,
        saw_spirv: bool = false,
        saw_dxil: bool = false,
        saw_msl: bool = false,
        saw_json: bool = false,
    };

    const mockRunner = struct {
        fn run(raw_ctx: ?*anyopaque, gpa: Allocator, run_io: core.Io, argv: []const []const u8) !core.compat.RunOutput {
            const st: *MockState = @ptrCast(@alignCast(raw_ctx.?));
            // argv layout: [exe, hlsl, "-s", "HLSL", "-d", FMT, "-t", stage, "-e", "main", "-o", out_path]
            const fmt = argv[5];
            const out_path = argv[11];

            if (std.mem.eql(u8, fmt, "SPIRV")) {
                st.saw_spirv = true;
                if (st.fail_all_bytecode) {
                    return .{ .exited_ok = false, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "spv fail") };
                }
                try core.compat.writeFileAll(run_io, out_path, "fresh-spv");
            } else if (std.mem.eql(u8, fmt, "DXIL")) {
                st.saw_dxil = true;
                if (st.fail_dxil or st.fail_all_bytecode) {
                    return .{ .exited_ok = false, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "dxil unsupported") };
                }
                try core.compat.writeFileAll(run_io, out_path, "fresh-dxil");
            } else if (std.mem.eql(u8, fmt, "MSL")) {
                st.saw_msl = true;
                if (st.fail_all_bytecode) {
                    return .{ .exited_ok = false, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "msl fail") };
                }
                try core.compat.writeFileAll(run_io, out_path, "fresh-msl");
            } else if (std.mem.eql(u8, fmt, "JSON")) {
                st.saw_json = true;
                try core.compat.writeFileAll(run_io, out_path, "{ \"samplers\": 1, \"uniform_buffers\": 1 }");
            }
            return .{ .exited_ok = true, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "") };
        }
    }.run;

    var reloader = ShaderHotReloader.init(std.testing.allocator, "mock-shadercross");
    defer reloader.deinit();

    try reloader.watch(io, .{
        .name = "multi_fmt",
        .stage = .fragment,
        .hlsl_path = hlsl_path,
        .spirv_path = spv_path,
        .dxil_path = dxil_path,
        .msl_path = msl_path,
        .json_path = json_path,
    });

    // Case 1: Vulkan/Linux target_formats (SPIRV only) never invokes DXIL or MSL and loads only fresh SPIR-V.
    {
        reloader.target_formats = .{ .spirv = true };
        var mock: MockState = .{ .fail_dxil = true };
        var reloaded = (try reloader.checkEntryWithRunner(io, 0, true, mockRunner, &mock)).?;
        defer reloaded.deinit(std.testing.allocator);

        try std.testing.expect(mock.saw_spirv);
        try std.testing.expect(!mock.saw_dxil);
        try std.testing.expect(!mock.saw_msl);
        try std.testing.expect(mock.saw_json);
        try std.testing.expectEqualStrings("fresh-spv", reloaded.desc.?.spirv.?);
        try std.testing.expect(reloaded.desc.?.dxil == null);
        try std.testing.expect(reloaded.desc.?.msl == null);
        try std.testing.expectEqual(@as(u32, 1), reloaded.desc.?.num_samplers);
    }

    // Case 2: Dual-format (SPIRV + DXIL) where DXIL fails -> succeeds with fresh SPIR-V and omits stale DXIL!
    {
        reloader.target_formats = .{ .spirv = true, .dxil = true };
        var mock: MockState = .{ .fail_dxil = true };
        var reloaded = (try reloader.checkEntryWithRunner(io, 0, true, mockRunner, &mock)).?;
        defer reloaded.deinit(std.testing.allocator);

        try std.testing.expect(mock.saw_spirv);
        try std.testing.expect(mock.saw_dxil);
        try std.testing.expect(!mock.saw_msl);
        try std.testing.expectEqualStrings("fresh-spv", reloaded.desc.?.spirv.?);
        try std.testing.expect(reloaded.desc.?.dxil == null);
    }

    // Case 3: All enabled bytecode formats fail -> returns ShaderCompileFailed!
    {
        reloader.target_formats = .{ .spirv = true, .dxil = true };
        var mock: MockState = .{ .fail_all_bytecode = true };
        try std.testing.expectError(
            error.ShaderCompileFailed,
            reloader.checkEntryWithRunner(io, 0, true, mockRunner, &mock),
        );
    }
}

test "ShaderHotReloader compiles compute HLSL and parses ComputePipelineDesc reflection" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const hlsl_path = ".zig-cache/tmp_hot_reload_cs.hlsl";
    const spv_path = ".zig-cache/tmp_hot_reload_cs.spv";
    const json_path = ".zig-cache/tmp_hot_reload_cs.json";
    defer std.Io.Dir.cwd().deleteFile(io, hlsl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, spv_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, json_path) catch {};

    try core.compat.writeFileAll(io, hlsl_path, "[numthreads(64,1,1)] void main() {}");
    try core.compat.writeFileAll(io, spv_path, "old-cs");
    try core.compat.writeFileAll(io, json_path, "{}");

    const MockState = struct {
        saw_compute_stage: bool = false,
    };
    const mockRunner = struct {
        fn run(raw_ctx: ?*anyopaque, gpa: Allocator, run_io: core.Io, argv: []const []const u8) !core.compat.RunOutput {
            const st: *MockState = @ptrCast(@alignCast(raw_ctx.?));
            const fmt = argv[5];
            const stage = argv[7];
            const out_path = argv[11];
            if (std.mem.eql(u8, stage, "compute")) st.saw_compute_stage = true;
            if (std.mem.eql(u8, fmt, "SPIRV")) {
                try core.compat.writeFileAll(run_io, out_path, "fresh-cs-spv");
            } else if (std.mem.eql(u8, fmt, "JSON")) {
                try core.compat.writeFileAll(
                    run_io,
                    out_path,
                    \\{
                    \\  "samplers": 1,
                    \\  "readonly_storage_textures": 0,
                    \\  "readonly_storage_buffers": 2,
                    \\  "readwrite_storage_textures": 1,
                    \\  "readwrite_storage_buffers": 3,
                    \\  "uniform_buffers": 1,
                    \\  "threadcount_x": 64,
                    \\  "threadcount_y": 2,
                    \\  "threadcount_z": 1
                    \\}
                );
            }
            return .{ .exited_ok = true, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "") };
        }
    }.run;

    var reloader = ShaderHotReloader.init(std.testing.allocator, "mock-shadercross");
    defer reloader.deinit();
    reloader.target_formats = .{ .spirv = true };

    try reloader.watch(io, .{
        .name = "frustum_cull.comp",
        .stage = .compute,
        .hlsl_path = hlsl_path,
        .spirv_path = spv_path,
        .json_path = json_path,
    });

    var mock: MockState = .{};
    var reloaded = (try reloader.checkEntryWithRunner(io, 0, true, mockRunner, &mock)).?;
    defer reloaded.deinit(std.testing.allocator);

    try std.testing.expect(mock.saw_compute_stage);
    try std.testing.expectEqual(HotReloadShaderStage.compute, reloaded.stage);
    try std.testing.expect(reloaded.desc == null);
    const cd = reloaded.compute_desc.?;
    try std.testing.expectEqualStrings("fresh-cs-spv", cd.spirv.?);
    try std.testing.expectEqual(@as(u32, 1), cd.num_samplers);
    try std.testing.expectEqual(@as(u32, 2), cd.num_readonly_storage_buffers);
    try std.testing.expectEqual(@as(u32, 1), cd.num_readwrite_storage_textures);
    try std.testing.expectEqual(@as(u32, 3), cd.num_readwrite_storage_buffers);
    try std.testing.expectEqual(@as(u32, 1), cd.num_uniform_buffers);
    try std.testing.expectEqual(@as(u32, 64), cd.threadcount_x);
    try std.testing.expectEqual(@as(u32, 2), cd.threadcount_y);
    try std.testing.expectEqual(@as(u32, 1), cd.threadcount_z);
    try std.testing.expectEqualStrings("frustum_cull.comp", cd.label);
}

test "ShaderHotReloader supports direct and HLSL-compiled WGSL shaders" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};

    const hlsl_path = ".zig-cache/tmp_hot_reload_wgsl.hlsl";
    const wgsl_path = ".zig-cache/tmp_hot_reload_wgsl.wgsl";
    const wgsl_cs_path = ".zig-cache/tmp_hot_reload_wgsl_cs.wgsl";
    defer std.Io.Dir.cwd().deleteFile(io, hlsl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, wgsl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, wgsl_cs_path) catch {};

    try core.compat.writeFileAll(io, hlsl_path, "float4 main() : SV_Target0 { return 1; }");
    try core.compat.writeFileAll(io, wgsl_path, "@fragment fn main() -> @location(0) vec4<f32> { return vec4(1.0); }");
    try core.compat.writeFileAll(io, wgsl_cs_path, "@compute @workgroup_size(64) fn main() {}");

    // 1. Direct WGSL reload for graphics and compute without shadercross
    {
        var reloader = ShaderHotReloader.init(std.testing.allocator, null);
        defer reloader.deinit();

        try reloader.watch(io, .{ .name = "wgsl_frag", .stage = .fragment, .wgsl_path = wgsl_path });
        try reloader.watch(io, .{ .name = "wgsl_cs", .stage = .compute, .wgsl_path = wgsl_cs_path });

        var rf = (try reloader.checkEntry(io, 0, true)).?;
        defer rf.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("@fragment fn main() -> @location(0) vec4<f32> { return vec4(1.0); }", rf.desc.?.wgsl.?);
        try std.testing.expect(rf.owned_wgsl != null);

        var rc = (try reloader.checkEntry(io, 1, true)).?;
        defer rc.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("@compute @workgroup_size(64) fn main() {}", rc.compute_desc.?.wgsl.?);
        try std.testing.expect(rc.owned_wgsl != null);
    }

    // 2. HLSL -> WGSL compilation via mock runner
    {
        const MockState = struct { saw_wgsl: bool = false };
        const mockRunner = struct {
            fn run(raw_ctx: ?*anyopaque, gpa: Allocator, run_io: core.Io, argv: []const []const u8) !core.compat.RunOutput {
                const st: *MockState = @ptrCast(@alignCast(raw_ctx.?));
                if (std.mem.eql(u8, argv[5], "WGSL")) {
                    st.saw_wgsl = true;
                    try core.compat.writeFileAll(run_io, argv[11], "fresh-wgsl");
                }
                return .{ .exited_ok = true, .stdout = try gpa.dupe(u8, ""), .stderr = try gpa.dupe(u8, "") };
            }
        }.run;

        var reloader = ShaderHotReloader.init(std.testing.allocator, "mock-shadercross");
        defer reloader.deinit();
        reloader.target_formats = .{ .wgsl = true };

        try reloader.watch(io, .{
            .name = "hlsl_to_wgsl",
            .stage = .fragment,
            .hlsl_path = hlsl_path,
            .wgsl_path = wgsl_path,
        });

        var mock: MockState = .{};
        var reloaded = (try reloader.checkEntryWithRunner(io, 0, true, mockRunner, &mock)).?;
        defer reloaded.deinit(std.testing.allocator);

        try std.testing.expect(mock.saw_wgsl);
        try std.testing.expectEqualStrings("fresh-wgsl", reloaded.desc.?.wgsl.?);
    }
}
