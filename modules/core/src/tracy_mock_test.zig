//! Verifies the Tracy C-API bridge (`-Dtracy=true`) end-to-end against mock
//! exported `___tracy_*` C-ABI symbols without requiring external Tracy C++ sources.

const std = @import("std");
const core = @import("gamique_core");
const ecs = @import("gamique_ecs");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const render_graph = @import("gamique_render_graph");
const tracy = core.tracy;

const MockState = struct {
    zone_begin: std.atomic.Value(u32) = .init(0),
    zone_begin_alloc: std.atomic.Value(u32) = .init(0),
    zone_end: std.atomic.Value(u32) = .init(0),
    frame_marks: std.atomic.Value(u32) = .init(0),
    plots: std.atomic.Value(u32) = .init(0),
    messages: std.atomic.Value(u32) = .init(0),
    allocs_named: std.atomic.Value(u32) = .init(0),
    frees_named: std.atomic.Value(u32) = .init(0),
    thread_names: std.atomic.Value(u32) = .init(0),
    last_plot_val: f64 = 0.0,
    last_alloc_name: [64]u8 = @splat(0),
    last_alloc_name_len: usize = 0,
    last_zone_name: [64]u8 = @splat(0),
    last_zone_name_len: usize = 0,
    last_dyn_name: [64]u8 = @splat(0),
    last_dyn_name_len: usize = 0,
    last_zone_file: [128]u8 = @splat(0),
    last_zone_file_len: usize = 0,
    last_zone_fn: [64]u8 = @splat(0),
    last_zone_fn_len: usize = 0,
    last_dyn_file: [128]u8 = @splat(0),
    last_dyn_file_len: usize = 0,
    last_dyn_fn: [64]u8 = @splat(0),
    last_dyn_fn_len: usize = 0,
    last_freed_ptr: ?*const anyopaque = null,
};

var mock_state: MockState = .{};

export fn ___tracy_emit_zone_begin(srcloc: *const tracy.SourceLocationData, active: c_int) callconv(.c) tracy.CZoneCtx {
    _ = mock_state.zone_begin.fetchAdd(1, .monotonic);
    if (srcloc.name) |n| {
        const span = std.mem.span(n);
        const len = @min(span.len, mock_state.last_zone_name.len);
        @memcpy(mock_state.last_zone_name[0..len], span[0..len]);
        mock_state.last_zone_name_len = len;
    }
    const fspan = std.mem.span(srcloc.file);
    const flen = @min(fspan.len, mock_state.last_zone_file.len);
    @memcpy(mock_state.last_zone_file[0..flen], fspan[0..flen]);
    mock_state.last_zone_file_len = flen;
    const fnspan = std.mem.span(srcloc.function);
    const fnlen = @min(fnspan.len, mock_state.last_zone_fn.len);
    @memcpy(mock_state.last_zone_fn[0..fnlen], fnspan[0..fnlen]);
    mock_state.last_zone_fn_len = fnlen;
    return .{ .id = 42, .active = active };
}

export fn ___tracy_emit_zone_begin_alloc(_: u64, active: c_int) callconv(.c) tracy.CZoneCtx {
    _ = mock_state.zone_begin_alloc.fetchAdd(1, .monotonic);
    return .{ .id = 99, .active = active };
}

export fn ___tracy_alloc_srcloc_name(
    line: u32,
    source: [*]const u8,
    source_sz: usize,
    function: [*]const u8,
    function_sz: usize,
    name: [*]const u8,
    name_sz: usize,
    _: u32,
) callconv(.c) u64 {
    const flen = @min(source_sz, mock_state.last_dyn_file.len);
    @memcpy(mock_state.last_dyn_file[0..flen], source[0..flen]);
    mock_state.last_dyn_file_len = flen;
    const fnlen = @min(function_sz, mock_state.last_dyn_fn.len);
    @memcpy(mock_state.last_dyn_fn[0..fnlen], function[0..fnlen]);
    mock_state.last_dyn_fn_len = fnlen;
    const len = @min(name_sz, mock_state.last_dyn_name.len);
    @memcpy(mock_state.last_dyn_name[0..len], name[0..len]);
    mock_state.last_dyn_name_len = len;
    return @as(u64, line) + 1;
}

export fn ___tracy_emit_zone_end(_: tracy.CZoneCtx) callconv(.c) void {
    _ = mock_state.zone_end.fetchAdd(1, .monotonic);
}

export fn ___tracy_emit_frame_mark(_: ?[*:0]const u8) callconv(.c) void {
    _ = mock_state.frame_marks.fetchAdd(1, .monotonic);
}

export fn ___tracy_emit_plot(_: [*:0]const u8, val: f64) callconv(.c) void {
    _ = mock_state.plots.fetchAdd(1, .monotonic);
    mock_state.last_plot_val = val;
}

export fn ___tracy_emit_message(_: [*]const u8, _: usize, _: c_int) callconv(.c) void {
    _ = mock_state.messages.fetchAdd(1, .monotonic);
}

export fn ___tracy_emit_memory_alloc_named(_: ?*const anyopaque, _: usize, _: c_int, name: [*:0]const u8) callconv(.c) void {
    _ = mock_state.allocs_named.fetchAdd(1, .monotonic);
    const span = std.mem.span(name);
    const len = @min(span.len, mock_state.last_alloc_name.len);
    @memcpy(mock_state.last_alloc_name[0..len], span[0..len]);
    mock_state.last_alloc_name_len = len;
}

export fn ___tracy_emit_memory_free_named(ptr: ?*const anyopaque, _: c_int, _: [*:0]const u8) callconv(.c) void {
    mock_state.last_freed_ptr = ptr;
    _ = mock_state.frees_named.fetchAdd(1, .monotonic);
}

export fn ___tracy_set_thread_name(_: [*:0]const u8) callconv(.c) void {
    _ = mock_state.thread_names.fetchAdd(1, .monotonic);
}

test "Tracy bridge emits zones, frame marks, plots, messages, memory tracking, and worker thread names" {
    try std.testing.expect(tracy.enabled);
    mock_state = .{};

    const io = std.testing.io;
    var prof = core.Profiler.init();
    prof.beginFrame();

    const z = prof.beginZoneSrc(io, "update.tracy_test", @src());
    z.end(io);

    const zd = prof.beginZoneDynamicSrc(io, "pass.dynamic_tracy", @src());
    zd.end(io);

    core.Profiler.plot("frame_ms", 16.5);
    core.Profiler.message("tracy test message");
    prof.endFrame();

    var tracker = core.TrackingAllocator.initNamed(std.testing.allocator, "render3d");
    const mem = try tracker.allocator().alloc(u8, 64);
    tracker.allocator().free(mem);

    var jobs = try core.JobSystem.init(std.testing.allocator, io, .{ .worker_count = 2 });
    jobs.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock_state.zone_begin.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.zone_begin_alloc.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), mock_state.zone_end.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.frame_marks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.plots.load(.acquire));
    try std.testing.expectApproxEqAbs(@as(f64, 16.5), mock_state.last_plot_val, 1e-6);
    try std.testing.expectEqual(@as(u32, 1), mock_state.messages.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.allocs_named.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.frees_named.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), mock_state.thread_names.load(.acquire));
    try std.testing.expectEqualStrings("update.tracy_test", mock_state.last_zone_name[0..mock_state.last_zone_name_len]);
    try std.testing.expectEqualStrings("pass.dynamic_tracy", mock_state.last_dyn_name[0..mock_state.last_dyn_name_len]);
    try std.testing.expectEqualStrings("render3d", mock_state.last_alloc_name[0..mock_state.last_alloc_name_len]);
    try std.testing.expect(std.mem.endsWith(u8, mock_state.last_zone_file[0..mock_state.last_zone_file_len], "tracy_mock_test.zig"));
    try std.testing.expect(std.mem.endsWith(u8, mock_state.last_dyn_file[0..mock_state.last_dyn_file_len], "tracy_mock_test.zig"));
    try std.testing.expect(!std.mem.eql(u8, mock_state.last_zone_fn[0..mock_state.last_zone_fn_len], "beginZone"));
    try std.testing.expect(!std.mem.eql(u8, mock_state.last_dyn_fn[0..mock_state.last_dyn_fn_len], "beginZoneDynamic"));

    // Shorthand beginZone / beginZoneDynamic omit source location instead of pointing to profiler.zig.
    const z_short = prof.beginZone(io, "user.shorthand");
    z_short.end(io);
    const zd_short = prof.beginZoneDynamic(io, "user.dyn_shorthand");
    zd_short.end(io);
    try std.testing.expectEqual(@as(usize, 0), mock_state.last_zone_file_len);
    try std.testing.expectEqual(@as(usize, 0), mock_state.last_zone_fn_len);
    try std.testing.expectEqual(@as(usize, 0), mock_state.last_dyn_file_len);
    try std.testing.expectEqual(@as(usize, 0), mock_state.last_dyn_fn_len);
}

test "TrackingAllocator.remapFn avoids rawRemap race under Tracy and frees before child.rawFree" {
    mock_state = .{};

    const CheckedChild = struct {
        inner: std.mem.Allocator,
        free_checked: bool = false,
        saw_remap_nonzero: bool = false,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: std.mem.Allocator.VTable = .{
            .alloc = allocFn,
            .resize = resizeFn,
            .remap = remapFn,
            .free = freeFn,
        };

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            // Force relocation path in `realloc`.
            return false;
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (memory.len > 0) {
                self.saw_remap_nonzero = true;
                @panic("child.rawRemap must not be called for non-empty memory under Tracy");
            }
            return null;
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(mock_state.last_freed_ptr == @as(?*const anyopaque, memory.ptr));
            self.free_checked = true;
            self.inner.rawFree(memory, alignment, ret_addr);
        }
    };

    var child: CheckedChild = .{ .inner = std.testing.allocator };
    var tracker = core.TrackingAllocator.initNamed(child.allocator(), "tracy_remap");
    const gpa = tracker.allocator();

    var buf = try gpa.alloc(u8, 64);
    @memset(buf, 0xAB);
    buf = try gpa.realloc(buf, 256);
    try std.testing.expect(!child.saw_remap_nonzero);
    try std.testing.expect(child.free_checked);
    try std.testing.expectEqual(@as(u8, 0xAB), buf[0]);
    try std.testing.expectEqual(@as(u8, 0xAB), buf[63]);
    gpa.free(buf);
    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
    try std.testing.expectEqual(@as(u32, 2), mock_state.allocs_named.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), mock_state.frees_named.load(.acquire));
}

test "Schedule.executeOne emits Tracy zones even when profiler and io are null" {
    try std.testing.expect(tracy.enabled);
    mock_state = .{};

    var world = ecs.World.init(std.testing.allocator);
    defer world.deinit();

    var schedule: ecs.Schedule = .{};
    defer schedule.deinit(std.testing.allocator);

    const noop = struct {
        fn run(_: *ecs.World, _: ?*anyopaque, _: f32) !void {}
    }.run;

    try schedule.addSystem(std.testing.allocator, .update, "ecs.headless_tracy_sys", noop);
    try schedule.runStage(.update, &world, null, 1.0 / 60.0, null, null);

    try std.testing.expectEqual(@as(u32, 1), mock_state.zone_begin_alloc.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock_state.zone_end.load(.acquire));
    try std.testing.expectEqualStrings("ecs.headless_tracy_sys", mock_state.last_dyn_name[0..mock_state.last_dyn_name_len]);
}

test "RenderGraph emits Tracy zones for upload, compute, and graphics passes when profiler and io are null" {
    try std.testing.expect(tracy.enabled);
    mock_state = .{};

    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();
    var pool = render_graph.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);
    var arena = core.FrameArena.init(std.testing.allocator);
    defer arena.deinit();

    var g = render_graph.RenderGraph.init(arena.allocator());
    const rt = try g.createTransientTexture("tracy_rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
    });
    const res = g.declareResource();

    try g.addUpload(.{
        .name = "rg.upload",
        .execute = struct {
            fn run(_: *rhi.CopyPass, _: ?*anyopaque) !void {}
        }.run,
    });
    _ = try g.addComputePass(.{
        .name = "rg.compute",
        .writes = &.{res},
        .execute = struct {
            fn run(_: *rhi.ComputePass, _: ?*anyopaque) !void {}
        }.run,
    });
    _ = try g.addGraphicsPass(.{
        .name = "rg.graphics",
        .reads = &.{res},
        .color_targets = &.{.{ .target = .{ .transient = rt } }},
        .execute = struct {
            fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
        }.run,
    });

    // executeWithPool with profiler = null, io = null -> 3 zones
    var cmd1 = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd1, &win);
    _ = try g.executeWithPool(&dev, &cmd1, &pool, 1, null, null);
    try dev.submit(&cmd1);

    try std.testing.expectEqual(@as(u32, 3), mock_state.zone_begin_alloc.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), mock_state.zone_end.load(.acquire));

    // execute with profiler = null, io = null -> +3 zones (total 6)
    var cmd2 = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd2, &win);
    try g.execute(&dev, &cmd2, null, null);
    try dev.submit(&cmd2);

    try std.testing.expectEqual(@as(u32, 6), mock_state.zone_begin_alloc.load(.acquire));
    try std.testing.expectEqual(@as(u32, 6), mock_state.zone_end.load(.acquire));
}
