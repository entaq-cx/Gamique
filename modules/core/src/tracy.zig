//! Optional Tracy C-API profiler bridge (`-Dtracy=true`).
//!
//! When `-Dtracy=false` (default), every zone, frame mark, plot, message,
//! thread name, and named memory allocation compiles away to a zero-instruction no-op.
//! When `-Dtracy=true`, `Profiler` and `TrackingAllocator` automatically forward
//! telemetry to Tracy with zero API changes to game or engine code.

const std = @import("std");
const build_options = @import("gamique_options");

pub const enabled: bool = build_options.enable_tracy;

pub const SourceLocationData = extern struct {
    name: ?[*:0]const u8,
    function: [*:0]const u8,
    file: [*:0]const u8,
    line: u32,
    color: u32,
};

pub const CZoneCtx = extern struct {
    id: u32 = 0,
    active: c_int = 0,
};

pub const ZoneCtx = if (enabled) CZoneCtx else struct {};

pub const c = struct {
    pub extern "c" fn ___tracy_emit_zone_begin(srcloc: *const SourceLocationData, active: c_int) CZoneCtx;
    pub extern "c" fn ___tracy_emit_zone_begin_alloc(srcloc_hash: u64, active: c_int) CZoneCtx;
    pub extern "c" fn ___tracy_alloc_srcloc_name(
        line: u32,
        source: [*]const u8,
        source_sz: usize,
        function: [*]const u8,
        function_sz: usize,
        name: [*]const u8,
        name_sz: usize,
        color: u32,
    ) u64;
    pub extern "c" fn ___tracy_emit_zone_end(ctx: CZoneCtx) void;
    pub extern "c" fn ___tracy_emit_frame_mark(name: ?[*:0]const u8) void;
    pub extern "c" fn ___tracy_emit_plot(name: [*:0]const u8, val: f64) void;
    pub extern "c" fn ___tracy_emit_message(txt: [*]const u8, size: usize, callstack: c_int) void;
    pub extern "c" fn ___tracy_emit_memory_alloc_named(ptr: ?*const anyopaque, size: usize, secure: c_int, name: [*:0]const u8) void;
    pub extern "c" fn ___tracy_emit_memory_free_named(ptr: ?*const anyopaque, secure: c_int, name: [*:0]const u8) void;
    pub extern "c" fn ___tracy_set_thread_name(name: [*:0]const u8) void;
};

pub inline fn beginZone(
    comptime name: [:0]const u8,
    comptime src: std.lang.SourceLocation,
    comptime color: u32,
) ZoneCtx {
    if (comptime enabled) {
        const Static = struct {
            const loc: SourceLocationData = .{
                .name = name.ptr,
                .function = src.fn_name.ptr,
                .file = src.file.ptr,
                .line = src.line,
                .color = color,
            };
        };
        return c.___tracy_emit_zone_begin(&Static.loc, 1);
    } else {
        return .{};
    }
}

pub inline fn beginZoneDynamic(
    name: []const u8,
    src: std.lang.SourceLocation,
    color: u32,
) ZoneCtx {
    if (comptime enabled) {
        const srcloc = c.___tracy_alloc_srcloc_name(
            src.line,
            src.file.ptr,
            src.file.len,
            src.fn_name.ptr,
            src.fn_name.len,
            name.ptr,
            name.len,
            color,
        );
        return c.___tracy_emit_zone_begin_alloc(srcloc, 1);
    } else {
        return .{};
    }
}

pub inline fn endZone(ctx: ZoneCtx) void {
    if (comptime enabled) {
        c.___tracy_emit_zone_end(ctx);
    }
}

pub inline fn frameMark(name: ?[:0]const u8) void {
    if (comptime enabled) {
        c.___tracy_emit_frame_mark(if (name) |n| n.ptr else null);
    }
}

pub inline fn plot(name: [:0]const u8, val: f64) void {
    if (comptime enabled) {
        c.___tracy_emit_plot(name.ptr, val);
    }
}

pub inline fn message(txt: []const u8) void {
    if (comptime enabled) {
        c.___tracy_emit_message(txt.ptr, txt.len, 0);
    }
}

pub inline fn allocNamed(ptr: ?*const anyopaque, size: usize, name: [:0]const u8) void {
    if (comptime enabled) {
        c.___tracy_emit_memory_alloc_named(ptr, size, 0, name.ptr);
    }
}

pub inline fn freeNamed(ptr: ?*const anyopaque, name: [:0]const u8) void {
    if (comptime enabled) {
        c.___tracy_emit_memory_free_named(ptr, 0, name.ptr);
    }
}

pub inline fn setThreadName(name: [:0]const u8) void {
    if (comptime enabled) {
        c.___tracy_set_thread_name(name.ptr);
    }
}

test "tracy wrapper compiles cleanly and ZoneCtx is zero-sized when disabled" {
    if (!enabled) {
        try std.testing.expectEqual(@as(usize, 0), @sizeOf(ZoneCtx));
    }
    const z = beginZone("test.zone", @src(), 0);
    endZone(z);
    frameMark(null);
    plot("test_plot", 1.0);
    message("hello");
    allocNamed(null, 0, "test");
    freeNamed(null, "test");
    setThreadName("main");
}
