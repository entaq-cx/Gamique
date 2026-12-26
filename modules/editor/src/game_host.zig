//! Native Zig Game Module Hot-Reload Host (`GameModuleHost`).
//!
//! Compiles user game code as a shared library in development (`zig build game-module`),
//! copies to `.gamique/hot/game_<gen>.{dll,so,dylib}` to avoid OS file locking on Windows,
//! preserves state across reloads via `serialize_hot_state` / `deserialize_hot_state`,
//! and streams compiler diagnostics directly into `core.log.LogRingSink`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const reflect = @import("gamique_reflect");

pub const current_abi_version: u32 = 1;
const initial_hot_state_cap: usize = 64 * 1024;
const max_hot_state_bytes: usize = 64 * 1024 * 1024;

pub const LogCallbackFn = *const fn (level: u8, scope: [*:0]const u8, msg: [*:0]const u8) callconv(.c) void;

pub const RegisterPodTypeFn = *const fn (
    host_ctx: ?*anyopaque,
    type_hash: u64,
    name_ptr: [*]const u8,
    name_len: usize,
    size: usize,
    alignment: usize,
    kind: u8,
) callconv(.c) bool;

pub const RegisterZigTypeDescFn = *const fn (
    host_ctx: ?*anyopaque,
    desc_ptr: *const anyopaque,
    desc_size: usize,
    desc_align: usize,
) callconv(.c) bool;

/// Strictly C-ABI (`extern struct`) trampoline passed to game modules during
/// `register_types`. Ensures descriptors are tagged with the module generation
/// owner so outgoing DLL types are purged before `FreeLibrary`/`dlclose`.
pub const TypeRegisterHost = extern struct {
    ctx: ?*anyopaque = null,
    owner_tag: u32 = 0,
    _pad: u32 = 0,
    register_pod_type: ?RegisterPodTypeFn = null,
    register_zig_type_desc: ?RegisterZigTypeDescFn = null,

    pub fn registerPod(
        self: *TypeRegisterHost,
        th: reflect.TypeHash,
        name: []const u8,
        size: usize,
        alignment: usize,
        kind: reflect.FieldKind,
    ) bool {
        const f = self.register_pod_type orelse return false;
        return f(self.ctx, th.toU64(), name.ptr, name.len, size, alignment, @intFromEnum(kind));
    }

    pub fn registerZigType(self: *TypeRegisterHost, comptime T: type) bool {
        const f = self.register_zig_type_desc orelse return false;
        const desc = comptime reflect.describeType(T);
        return f(self.ctx, &desc, @sizeOf(reflect.TypeDesc), @alignOf(reflect.TypeDesc));
    }
};

pub const EngineServices = extern struct {
    world: ?*anyopaque = null,
    type_registry: ?*anyopaque = null,
    component_registry: ?*anyopaque = null,
    input_system: ?*anyopaque = null,
    asset_server: ?*anyopaque = null,
    audio_engine: ?*anyopaque = null,
    log_fn: ?LogCallbackFn = null,
};

pub const HotStateBuffer = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
    cap: usize = 0,

    pub fn writeSlice(self: *HotStateBuffer, data: []const u8) bool {
        self.len = data.len;
        if (self.ptr == null or data.len > self.cap) return false;
        if (data.len > 0) @memcpy(self.ptr.?[0..data.len], data);
        return true;
    }

    pub fn readSlice(self: *const HotStateBuffer) []const u8 {
        if (self.ptr == null or self.len == 0) return &.{};
        return self.ptr.?[0..@min(self.len, self.cap)];
    }
};

/// C-ABI entry table exported by user game modules when built with `-Dhot-reload=true`.
pub const GamiqueGameVTable = extern struct {
    abi_version: u32,
    register_types: *const fn (host: *TypeRegisterHost) callconv(.c) void,
    init_game: *const fn (ctx: *EngineServices) callconv(.c) ?*anyopaque,
    update: *const fn (state: *anyopaque, ctx: *EngineServices, dt: f32) callconv(.c) void,
    fixed_update: *const fn (state: *anyopaque, ctx: *EngineServices, fixed_dt: f32) callconv(.c) void,
    serialize_hot_state: *const fn (state: *anyopaque, out_buf: *HotStateBuffer) callconv(.c) bool,
    deserialize_hot_state: *const fn (state: *anyopaque, in_ptr: [*]const u8, in_len: usize) callconv(.c) bool,
    deinit_game: *const fn (state: *anyopaque, ctx: *EngineServices) callconv(.c) void,
};

pub const HostStatus = enum(u8) {
    unloaded = 0,
    building = 1,
    ready = 2,
    build_failed = 3,
    load_failed = 4,

    pub fn label(self: HostStatus) []const u8 {
        return switch (self) {
            .unloaded => "Unloaded",
            .building => "Building...",
            .ready => "Ready",
            .build_failed => "Build Failed",
            .load_failed => "Load Failed",
        };
    }
};

pub fn sharedLibExt() []const u8 {
    return switch (builtin.os.tag) {
        .windows => ".dll",
        .macos, .ios => ".dylib",
        else => ".so",
    };
}

const TypeRegCtx = struct {
    registry: *reflect.TypeRegistry,
    owner_tag: u32,
};

fn hostRegisterPodType(
    host_ctx: ?*anyopaque,
    type_hash: u64,
    name_ptr: [*]const u8,
    name_len: usize,
    size: usize,
    alignment: usize,
    kind_raw: u8,
) callconv(.c) bool {
    const ctx: *TypeRegCtx = @ptrCast(@alignCast(host_ctx orelse return false));
    if (name_len == 0 or name_len > 256) return false;
    const kind: reflect.FieldKind = blk: {
        const ei = @typeInfo(reflect.FieldKind).@"enum";
        inline for (ei.field_values) |v| {
            if (kind_raw == v) break :blk @fromBackingInt(v);
        }
        return false;
    };
    _ = ctx.registry.registerOwnedPod(
        reflect.TypeHash.fromU64(type_hash),
        name_ptr[0..name_len],
        size,
        alignment,
        kind,
        ctx.owner_tag,
    ) catch return false;
    return true;
}

fn hostRegisterZigTypeDesc(
    host_ctx: ?*anyopaque,
    desc_ptr: *const anyopaque,
    desc_size: usize,
    desc_align: usize,
) callconv(.c) bool {
    const ctx: *TypeRegCtx = @ptrCast(@alignCast(host_ctx orelse return false));
    if (desc_size != @sizeOf(reflect.TypeDesc) or desc_align != @alignOf(reflect.TypeDesc)) return false;
    const desc: *const reflect.TypeDesc = @ptrCast(@alignCast(desc_ptr));
    _ = ctx.registry.registerDynamicWithOwner(desc.*, ctx.owner_tag) catch return false;
    return true;
}

fn invokeRegisterTypes(vt: *const GamiqueGameVTable, registry: *reflect.TypeRegistry, owner_tag: u32) void {
    var reg_ctx: TypeRegCtx = .{ .registry = registry, .owner_tag = owner_tag };
    var host: TypeRegisterHost = .{
        .ctx = &reg_ctx,
        .owner_tag = owner_tag,
        .register_pod_type = hostRegisterPodType,
        .register_zig_type_desc = hostRegisterZigTypeDesc,
    };
    vt.register_types(&host);
}

const SerializedHotState = struct {
    backing: []u8,
    len: usize,

    fn slice(self: *const SerializedHotState) []const u8 {
        return self.backing[0..self.len];
    }

    fn deinit(self: *SerializedHotState, gpa: Allocator) void {
        gpa.free(self.backing);
        self.backing = &.{};
        self.len = 0;
    }
};

pub const GameModuleHost = struct {
    gpa: Allocator,
    state_lock: std.atomic.Value(bool) = .init(false),
    status: std.atomic.Value(u8) = .init(@intFromEnum(HostStatus.unloaded)),
    generation: u32 = 0,
    active_owner_tag: u32 = 0,
    active_registry: ?*reflect.TypeRegistry = null,
    active_lib: ?core.compat.DynLib = null,
    active_vtable: ?*const GamiqueGameVTable = null,
    active_state: ?*anyopaque = null,
    active_hot_path: ?[]u8 = null,
    is_static: bool = false,
    hot_dir: []const u8 = ".gamique/hot",

    pub fn init(gpa: Allocator) GameModuleHost {
        return .{ .gpa = gpa };
    }

    inline fn lockState(self: *GameModuleHost) void {
        var spins: usize = 0;
        while (self.state_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                if (!builtin.single_threaded) {
                    std.Thread.yield() catch {};
                } else {
                    std.atomic.spinLoopHint();
                }
                spins = 0;
            }
        }
    }

    inline fn unlockState(self: *GameModuleHost) void {
        self.state_lock.store(false, .release);
    }

    pub fn deinit(self: *GameModuleHost, services: ?*EngineServices) void {
        self.unload(services);
    }

    pub fn getStatus(self: *const GameModuleHost) HostStatus {
        return @fromBackingInt(self.status.load(.acquire));
    }

    fn setStatus(self: *GameModuleHost, s: HostStatus) void {
        self.status.store(@intFromEnum(s), .release);
    }

    fn nextGeneration(self: *const GameModuleHost) u32 {
        return if (self.generation == std.math.maxInt(u32)) 1 else self.generation + 1;
    }

    pub fn unload(self: *GameModuleHost, services: ?*EngineServices) void {
        self.lockState();
        defer self.unlockState();
        var fallback_svc: EngineServices = .{};
        const svc_ptr = services orelse &fallback_svc;
        if (self.active_vtable) |vt| {
            if (self.active_state) |st| {
                vt.deinit_game(st, svc_ptr);
                self.active_state = null;
            }
            self.active_vtable = null;
        }
        // Purge all descriptors registered by the outgoing module BEFORE unmapping its library.
        if (self.active_registry) |reg| {
            if (self.active_owner_tag != 0) {
                _ = reg.unregisterByOwner(self.active_owner_tag);
            }
            self.active_registry = null;
        }
        self.active_owner_tag = 0;
        if (self.active_lib) |*lib| {
            lib.close();
            self.active_lib = null;
        }
        if (self.active_hot_path) |p| {
            self.gpa.free(p);
            self.active_hot_path = null;
        }
        self.is_static = false;
        self.setStatus(.unloaded);
    }

    fn serializeHotStateAlloc(
        self: *GameModuleHost,
        old_vt: *const GamiqueGameVTable,
        old_st: *anyopaque,
        sink: ?*core.log.LogRingSink,
    ) !?SerializedHotState {
        var buf = try self.gpa.alloc(u8, initial_hot_state_cap);
        errdefer self.gpa.free(buf);

        var hot_buf: HotStateBuffer = .{ .ptr = buf.ptr, .len = 0, .cap = buf.len };
        var saved = old_vt.serialize_hot_state(old_st, &hot_buf);
        if (!saved and hot_buf.len > hot_buf.cap) {
            if (hot_buf.len > max_hot_state_bytes) {
                if (sink) |s| s.pushFmt(.err, "hot_reload", "Hot state too large ({d} bytes, max {d})", .{ hot_buf.len, max_hot_state_bytes });
                self.gpa.free(buf);
                return null;
            }
            const needed = hot_buf.len;
            buf = try self.gpa.realloc(buf, needed);
            hot_buf = .{ .ptr = buf.ptr, .len = 0, .cap = buf.len };
            saved = old_vt.serialize_hot_state(old_st, &hot_buf);
        }

        if (!saved) {
            self.gpa.free(buf);
            return null;
        }
        if (hot_buf.ptr == null or hot_buf.len > hot_buf.cap) {
            if (sink) |s| s.pushFmt(.err, "hot_reload", "Invalid hot state buffer length {d} (cap {d})", .{ hot_buf.len, hot_buf.cap });
            self.gpa.free(buf);
            return null;
        }
        return .{ .backing = buf, .len = hot_buf.len };
    }

    /// Performs a non-destructive swap from any active module to `vt`.
    /// On `init_game` failure, rolls back `next_gen` types and keeps the existing module running.
    fn swapToVTable(
        self: *GameModuleHost,
        vt: *const GamiqueGameVTable,
        new_lib: ?core.compat.DynLib,
        new_hot_path: ?[]u8,
        is_static: bool,
        registry: *reflect.TypeRegistry,
        services: *EngineServices,
        io: ?core.Io,
        sink: ?*core.log.LogRingSink,
    ) !u32 {
        const next_gen = self.nextGeneration();

        // Capture outgoing hot state without destroying the live module first.
        var saved_state: ?SerializedHotState = null;
        defer if (saved_state) |*ss| ss.deinit(self.gpa);
        if (self.active_vtable) |old_vt| {
            if (self.active_state) |old_st| {
                saved_state = self.serializeHotStateAlloc(old_vt, old_st, sink) catch null;
            }
        }

        // Register incoming module types under `next_gen` and initialize its state.
        invokeRegisterTypes(vt, registry, next_gen);
        const new_state = vt.init_game(services) orelse {
            _ = registry.unregisterByOwner(next_gen);
            if (self.active_vtable) |old_vt| {
                if (self.active_registry) |old_reg| {
                    if (self.active_owner_tag != 0) {
                        invokeRegisterTypes(old_vt, old_reg, self.active_owner_tag);
                    }
                }
            } else {
                self.setStatus(.load_failed);
            }
            if (sink) |s| s.push(.err, "hot_reload", "Incoming game module init_game returned null; keeping previous module");
            return error.GameInitFailed;
        };

        if (saved_state) |*ss| {
            if (ss.len > 0) {
                const hs = ss.slice();
                _ = vt.deserialize_hot_state(new_state, hs.ptr, hs.len);
            }
        }

        // Tear down outgoing module and purge its stale type descriptors BEFORE closing its library.
        const old_vt = self.active_vtable;
        const old_st = self.active_state;
        const old_reg = self.active_registry;
        const old_owner = self.active_owner_tag;
        var old_lib = self.active_lib;
        const old_hot_path = self.active_hot_path;

        if (old_vt) |ov| {
            if (old_st) |os| ov.deinit_game(os, services);
        }
        if (old_reg) |oreg| {
            if (old_owner != 0) _ = oreg.unregisterByOwner(old_owner);
        }
        if (old_lib) |*lib| lib.close();
        if (old_hot_path) |p| {
            if (io) |valid_io| core.compat.deleteFile(valid_io, p) catch {};
            self.gpa.free(p);
        }

        self.active_lib = new_lib;
        self.active_vtable = vt;
        self.active_state = new_state;
        self.active_registry = registry;
        self.active_owner_tag = next_gen;
        self.active_hot_path = new_hot_path;
        self.is_static = is_static;
        self.generation = next_gen;
        self.setStatus(.ready);
        return next_gen;
    }

    /// Binds a statically linked / in-process `GamiqueGameVTable` (used in shipping builds and tests).
    pub fn loadStaticVTable(
        self: *GameModuleHost,
        vt: *const GamiqueGameVTable,
        registry: *reflect.TypeRegistry,
        services: *EngineServices,
    ) !void {
        self.lockState();
        defer self.unlockState();
        if (vt.abi_version != current_abi_version) {
            if (self.active_vtable == null) self.setStatus(.load_failed);
            return error.AbiVersionMismatch;
        }
        _ = try self.swapToVTable(vt, null, null, true, registry, services, null, null);
    }

    /// Copies `src_lib_path` to `.gamique/hot/game_<gen>.{dll,so,dylib}`, swaps the
    /// live dynamic library, verifies ABI version, purges stale descriptors, and preserves hot state.
    pub fn reloadFromFile(
        self: *GameModuleHost,
        io: core.Io,
        src_lib_path: []const u8,
        registry: *reflect.TypeRegistry,
        services: *EngineServices,
        sink: ?*core.log.LogRingSink,
    ) !void {
        self.lockState();
        defer self.unlockState();
        const next_gen = self.nextGeneration();
        const dst_path = try std.fmt.allocPrint(self.gpa, "{s}/game_{d}{s}", .{ self.hot_dir, next_gen, sharedLibExt() });
        var owns_dst = true;
        defer if (owns_dst) self.gpa.free(dst_path);

        core.compat.copyFile(io, self.gpa, src_lib_path, dst_path) catch |err| {
            if (self.active_vtable == null) self.setStatus(.load_failed);
            if (sink) |s| s.pushFmt(.err, "hot_reload", "Copy failed: {s}", .{@errorName(err)});
            return err;
        };
        errdefer core.compat.deleteFile(io, dst_path) catch {};

        var new_lib = core.compat.DynLib.open(dst_path) catch |err| {
            if (self.active_vtable == null) self.setStatus(.load_failed);
            if (sink) |s| s.pushFmt(.err, "hot_reload", "Open failed: {s}", .{@errorName(err)});
            return err;
        };
        var owns_lib = true;
        errdefer if (owns_lib) new_lib.close();

        const vt = new_lib.lookup(*const GamiqueGameVTable, "gamique_game_vtable") orelse {
            if (self.active_vtable == null) self.setStatus(.load_failed);
            if (sink) |s| s.push(.err, "hot_reload", "Missing symbol gamique_game_vtable");
            return error.MissingVTableSymbol;
        };
        if (vt.abi_version != current_abi_version) {
            if (self.active_vtable == null) self.setStatus(.load_failed);
            if (sink) |s| s.pushFmt(.err, "hot_reload", "ABI mismatch: got {d}, expected {d}", .{ vt.abi_version, current_abi_version });
            return error.AbiVersionMismatch;
        }

        const gen = try self.swapToVTable(vt, new_lib, dst_path, false, registry, services, io, sink);
        owns_lib = false;
        owns_dst = false;
        if (sink) |s| s.pushFmt(.info, "hot_reload", "Reloaded game module gen {d}", .{gen});
    }

    pub fn update(self: *GameModuleHost, services: *EngineServices, dt: f32) void {
        self.lockState();
        defer self.unlockState();
        if (self.active_vtable) |vt| {
            if (self.active_state) |st| vt.update(st, services, dt);
        }
    }

    pub fn fixedUpdate(self: *GameModuleHost, services: *EngineServices, fixed_dt: f32) void {
        self.lockState();
        defer self.unlockState();
        if (self.active_vtable) |vt| {
            if (self.active_state) |st| vt.fixed_update(st, services, fixed_dt);
        }
    }

    pub fn isValidStepName(step_name: []const u8) bool {
        if (step_name.len == 0 or step_name.len > 128) return false;
        if (step_name[0] == '-') return false;
        for (step_name) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == ':')) return false;
        }
        return true;
    }

    /// Parses compiler stderr/stdout lines and forwards errors/warnings to `sink`.
    pub fn forwardDiagnostics(sink: *core.log.LogRingSink, text: []const u8) usize {
        var lines_sent: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const lvl: core.log.LogLevel = if (std.mem.indexOf(u8, line, "error:") != null)
                .err
            else if (std.mem.indexOf(u8, line, "warning:") != null)
                .warn
            else
                .info;
            sink.push(lvl, "zig_build", line);
            lines_sent += 1;
        }
        return lines_sent;
    }

    /// Runs `zig build <step>` synchronously (or via `JobSystem`) and streams diagnostics.
    pub fn buildModuleSync(self: *GameModuleHost, io: core.Io, step_name: []const u8, sink: ?*core.log.LogRingSink) bool {
        if (!isValidStepName(step_name)) {
            self.setStatus(.build_failed);
            if (sink) |s| s.pushFmt(.err, "zig_build", "Rejected invalid build step name: {s}", .{step_name});
            return false;
        }
        self.setStatus(.building);
        const argv = [_][]const u8{ "zig", "build", step_name };
        var res = core.compat.runCommand(self.gpa, io, &argv) catch |err| {
            self.setStatus(.build_failed);
            if (sink) |s| s.pushFmt(.err, "zig_build", "Failed to spawn zig: {s}", .{@errorName(err)});
            return false;
        };
        defer res.deinit(self.gpa);

        if (sink) |s| {
            _ = forwardDiagnostics(s, res.stderr);
            _ = forwardDiagnostics(s, res.stdout);
        }
        if (res.exited_ok) {
            self.lockState();
            const has_module = self.active_vtable != null;
            self.unlockState();
            self.setStatus(if (has_module) .ready else .unloaded);
            return true;
        }
        self.setStatus(.build_failed);
        return false;
    }
};

test "GameModuleHost validates ABI version, preserves hot state on swap, and parses diagnostics" {
    const gpa = std.testing.allocator;

    const DummyState = struct {
        score: u32 = 0,
        ticks: u32 = 0,
    };
    const V1 = struct {
        var storage: DummyState = .{};
        var deinit_count: u32 = 0;
        fn reg(host: *TypeRegisterHost) callconv(.c) void {
            _ = host.registerPod(reflect.typeHashFromName("game.TypeA"), "TypeA", 8, 4, .@"struct");
            _ = host.registerPod(reflect.typeHashFromName("game.TypeB"), "TypeB", 4, 4, .int);
        }
        fn initG(_: *EngineServices) callconv(.c) ?*anyopaque {
            storage = .{ .score = 10, .ticks = 0 };
            return &storage;
        }
        fn upd(raw: *anyopaque, _: *EngineServices, _: f32) callconv(.c) void {
            const s: *DummyState = @ptrCast(@alignCast(raw));
            s.score += 5;
        }
        fn fupd(raw: *anyopaque, _: *EngineServices, _: f32) callconv(.c) void {
            const s: *DummyState = @ptrCast(@alignCast(raw));
            s.ticks += 1;
        }
        fn ser(raw: *anyopaque, out: *HotStateBuffer) callconv(.c) bool {
            const s: *DummyState = @ptrCast(@alignCast(raw));
            return out.writeSlice(std.mem.asBytes(s));
        }
        fn deser(raw: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
            if (len != @sizeOf(DummyState)) return false;
            const s: *DummyState = @ptrCast(@alignCast(raw));
            @memcpy(std.mem.asBytes(s), ptr[0..len]);
            return true;
        }
        fn deinitG(_: *anyopaque, _: *EngineServices) callconv(.c) void {
            deinit_count += 1;
        }

        const vt: GamiqueGameVTable = .{
            .abi_version = current_abi_version,
            .register_types = reg,
            .init_game = initG,
            .update = upd,
            .fixed_update = fupd,
            .serialize_hot_state = ser,
            .deserialize_hot_state = deser,
            .deinit_game = deinitG,
        };
        const bad_vt: GamiqueGameVTable = .{
            .abi_version = 999,
            .register_types = reg,
            .init_game = initG,
            .update = upd,
            .fixed_update = fupd,
            .serialize_hot_state = ser,
            .deserialize_hot_state = deser,
            .deinit_game = deinitG,
        };
    };

    const V2 = struct {
        fn reg(host: *TypeRegisterHost) callconv(.c) void {
            // Only re-register TypeA; TypeB must be purged when V1 unloads!
            _ = host.registerPod(reflect.typeHashFromName("game.TypeA"), "TypeA", 16, 8, .@"struct");
        }
        const vt: GamiqueGameVTable = .{
            .abi_version = current_abi_version,
            .register_types = reg,
            .init_game = V1.initG,
            .update = V1.upd,
            .fixed_update = V1.fupd,
            .serialize_hot_state = V1.ser,
            .deserialize_hot_state = V1.deser,
            .deinit_game = V1.deinitG,
        };
    };

    const FailInit = struct {
        fn reg(host: *TypeRegisterHost) callconv(.c) void {
            _ = host.registerPod(reflect.typeHashFromName("game.FailOnly"), "FailOnly", 4, 4, .int);
        }
        fn initNull(_: *EngineServices) callconv(.c) ?*anyopaque {
            return null;
        }
        const vt: GamiqueGameVTable = .{
            .abi_version = current_abi_version,
            .register_types = reg,
            .init_game = initNull,
            .update = V1.upd,
            .fixed_update = V1.fupd,
            .serialize_hot_state = V1.ser,
            .deserialize_hot_state = V1.deser,
            .deinit_game = V1.deinitG,
        };
    };

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    const math = @import("gamique_math");
    const host_vec3 = try rreg.register(math.Vec3);
    var svc: EngineServices = .{};

    var host = GameModuleHost.init(gpa);
    defer host.deinit(&svc);

    // Reject wrong ABI version
    try std.testing.expectError(error.AbiVersionMismatch, host.loadStaticVTable(&V1.bad_vt, &rreg, &svc));
    try std.testing.expectEqual(HostStatus.load_failed, host.getStatus());

    // Load v1, advance state, swap v1 -> v2, verify state preserved & TypeB purged
    try host.loadStaticVTable(&V1.vt, &rreg, &svc);
    try std.testing.expectEqual(HostStatus.ready, host.getStatus());
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeA")) != null);
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeB")) != null);
    host.update(&svc, 0.016);
    host.fixedUpdate(&svc, 0.016);
    try std.testing.expectEqual(@as(u32, 15), V1.storage.score);
    try std.testing.expectEqual(@as(u32, 1), V1.storage.ticks);

    try host.loadStaticVTable(&V2.vt, &rreg, &svc);
    try std.testing.expectEqual(@as(u32, 15), V1.storage.score);
    try std.testing.expectEqual(@as(u32, 1), V1.storage.ticks);
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeA")) != null);
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeB")) == null);
    try std.testing.expect(rreg.find(host_vec3) != null);

    // Failed init_game rolls back new types and preserves active V2 module intact
    try std.testing.expectError(error.GameInitFailed, host.loadStaticVTable(&FailInit.vt, &rreg, &svc));
    try std.testing.expectEqual(HostStatus.ready, host.getStatus());
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.FailOnly")) == null);
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeA")) != null);

    // unload(null) still invokes deinit_game and purges dynamic types while keeping host types
    const prev_deinit = V1.deinit_count;
    host.unload(null);
    try std.testing.expectEqual(prev_deinit + 1, V1.deinit_count);
    try std.testing.expect(rreg.find(reflect.typeHashFromName("game.TypeA")) == null);
    try std.testing.expect(rreg.find(host_vec3) != null);

    // Forward compiler diagnostics into LogRingSink
    var sink = core.log.LogRingSink.init();
    const sent = GameModuleHost.forwardDiagnostics(&sink,
        \\src/game.zig:14:9: error: expected type 'u32', found 'f32'
        \\src/game.zig:22:1: warning: unused local variable
        \\info: compiling module
    );
    try std.testing.expectEqual(@as(usize, 3), sent);
    try std.testing.expectEqual(@as(u32, 1), sink.counts().err);
    try std.testing.expectEqual(@as(u32, 1), sink.counts().warn);
}

test "GameModuleHost grows hot-state buffer beyond 64 KiB and rejects invalid hot_buf.len" {
    const gpa = std.testing.allocator;
    const BigSize: usize = 128 * 1024;

    const BigMod = struct {
        var payload: [BigSize]u8 = undefined;
        var restored_ok: bool = false;
        var bogus_len_called_deser: bool = false;

        fn reg(_: *TypeRegisterHost) callconv(.c) void {}
        fn initG(_: *EngineServices) callconv(.c) ?*anyopaque {
            return &payload;
        }
        fn upd(_: *anyopaque, _: *EngineServices, _: f32) callconv(.c) void {}
        fn serBig(_: *anyopaque, out: *HotStateBuffer) callconv(.c) bool {
            return out.writeSlice(&payload);
        }
        fn serBogus(_: *anyopaque, out: *HotStateBuffer) callconv(.c) bool {
            out.len = 999_999_999; // invalid length > cap
            return true;
        }
        fn deserBig(_: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
            restored_ok = (len == BigSize and ptr[0] == 0x5A and ptr[BigSize - 1] == 0xA5);
            return restored_ok;
        }
        fn deserBogus(_: *anyopaque, _: [*]const u8, _: usize) callconv(.c) bool {
            bogus_len_called_deser = true;
            return false;
        }
        fn deinitG(_: *anyopaque, _: *EngineServices) callconv(.c) void {}

        const big_vt: GamiqueGameVTable = .{
            .abi_version = current_abi_version,
            .register_types = reg,
            .init_game = initG,
            .update = upd,
            .fixed_update = upd,
            .serialize_hot_state = serBig,
            .deserialize_hot_state = deserBig,
            .deinit_game = deinitG,
        };
        const bogus_vt: GamiqueGameVTable = .{
            .abi_version = current_abi_version,
            .register_types = reg,
            .init_game = initG,
            .update = upd,
            .fixed_update = upd,
            .serialize_hot_state = serBogus,
            .deserialize_hot_state = deserBogus,
            .deinit_game = deinitG,
        };
    };

    @memset(&BigMod.payload, 0x33);
    BigMod.payload[0] = 0x5A;
    BigMod.payload[BigSize - 1] = 0xA5;

    var rreg = reflect.TypeRegistry.init(gpa);
    defer rreg.deinit();
    var svc: EngineServices = .{};
    var host = GameModuleHost.init(gpa);
    defer host.deinit(&svc);

    // 128 KiB hot state round-trips via dynamic buffer growth
    try host.loadStaticVTable(&BigMod.big_vt, &rreg, &svc);
    try host.loadStaticVTable(&BigMod.big_vt, &rreg, &svc);
    try std.testing.expect(BigMod.restored_ok);

    // Invalid hot_buf.len > cap must be rejected without calling deserialize_hot_state
    try host.loadStaticVTable(&BigMod.bogus_vt, &rreg, &svc);
    BigMod.bogus_len_called_deser = false;
    try host.loadStaticVTable(&BigMod.bogus_vt, &rreg, &svc);
    try std.testing.expect(!BigMod.bogus_len_called_deser);

    // Build step validation rejects flag injection / shell metacharacters.
    try std.testing.expect(GameModuleHost.isValidStepName("game-module"));
    try std.testing.expect(!GameModuleHost.isValidStepName("-Doptimize=fast"));
    try std.testing.expect(!GameModuleHost.isValidStepName("step;rm -rf"));
    try std.testing.expect(!GameModuleHost.buildModuleSync(&host, std.testing.io, "--help", null));
    try std.testing.expectEqual(HostStatus.build_failed, host.getStatus());
}
