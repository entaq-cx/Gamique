//! Live in-engine frame-time graph, CPU profiler zone breakdown, JobSystem stats,
//! and per-subsystem allocator budget HUD overlay (`PerfHud`).
//!
//! Uses a dedicated screen-space `Render2D` + `MsdfTextRenderer` + built-in ASCII
//! `MsdfFont` with stack-allocated formatting buffers (zero steady-state heap allocations).

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const render2d = @import("gamique_render2d");

pub const PerfHudConfig = struct {
    visible: bool = true,
    compact: bool = false,
    position: math.Vec2 = math.Vec2.init(12.0, 12.0),
    panel_width: f32 = 396.0,
    graph_height: f32 = 74.0,
    target_fps: f32 = 60.0,
    max_zones_shown: usize = 6,
    max_subsystems_shown: usize = core.AllocatorRegistry.max_subsystems,
};

pub const PerfHud = struct {
    gpa: Allocator,
    config: PerfHudConfig,
    r2d: render2d.Render2D,
    text: render2d.MsdfTextRenderer,
    font: render2d.MsdfFont,

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        shaders_2d: ?render2d.ShaderBundle,
        shaders_msdf: ?render2d.MsdfShaderBundle,
        config: PerfHudConfig,
    ) !PerfHud {
        var r2d = try render2d.Render2D.init(gpa, device, shaders_2d);
        errdefer r2d.deinit(device);
        r2d.camera.mode = .screen_pixels;
        r2d.cull_to_camera = false;

        var text = try render2d.MsdfTextRenderer.init(gpa, device, shaders_msdf);
        errdefer text.deinit(device);

        var font = try render2d.MsdfFont.initBuiltinAscii(gpa, device);
        errdefer font.deinit(device);

        return .{
            .gpa = gpa,
            .config = config,
            .r2d = r2d,
            .text = text,
            .font = font,
        };
    }

    pub fn deinit(self: *PerfHud, device: *rhi.Device) void {
        self.font.deinit(device);
        self.text.deinit(device);
        self.r2d.deinit(device);
    }

    pub fn setShaders(
        self: *PerfHud,
        device: *rhi.Device,
        shaders_2d: ?render2d.ShaderBundle,
        shaders_msdf: ?render2d.MsdfShaderBundle,
    ) !void {
        if (shaders_2d) |b2d| try self.r2d.setShaders(device, b2d);
        if (shaders_msdf) |bm| try self.text.setShaders(device, bm);
    }

    pub fn beginFrame(self: *PerfHud) void {
        self.r2d.beginFrame();
        self.text.beginFrame();
    }

    pub inline fn effectiveTargetFps(target_fps: f32) f64 {
        if (std.math.isFinite(target_fps) and target_fps >= 1.0) {
            return @floatCast(std.math.clamp(target_fps, 1.0, 1000.0));
        }
        return 60.0;
    }

    pub inline fn frameColorForTarget(ms: f64, target_fps: f32) math.Color {
        const target_ms = 1000.0 / effectiveTargetFps(target_fps);
        if (ms <= target_ms * 0.501) return math.Color.rgba(0.24, 0.88, 0.48, 0.95); // >= 2x target
        if (ms <= target_ms * 1.002) return math.Color.rgba(0.22, 0.78, 0.96, 0.95); // >= target
        if (ms <= target_ms * 2.004) return math.Color.rgba(0.98, 0.72, 0.20, 0.95); // >= 0.5x target
        return math.Color.rgba(0.95, 0.28, 0.28, 0.95); // < 0.5x target
    }

    pub inline fn frameColor(ms: f64) math.Color {
        return frameColorForTarget(ms, 60.0);
    }

    pub inline fn budgetBarColor(snap: core.SubsystemSnapshot) math.Color {
        if (snap.budget_bytes == 0) return math.Color.rgba(0.45, 0.65, 0.88, 0.90);
        const ratio = snap.usageRatio();
        if (ratio > 1.0) return math.Color.rgba(0.95, 0.28, 0.28, 0.95);
        if (ratio >= 0.80) return math.Color.rgba(0.98, 0.72, 0.20, 0.95);
        return math.Color.rgba(0.22, 0.78, 0.96, 0.95);
    }

    fn formatBytes(buf: []u8, bytes: usize) []const u8 {
        if (bytes >= 1024 * 1024) {
            return std.fmt.bufPrint(buf, "{d:.2}M", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)}) catch "?";
        }
        if (bytes >= 1024) {
            return std.fmt.bufPrint(buf, "{d:.1}K", .{@as(f64, @floatFromInt(bytes)) / 1024.0}) catch "?";
        }
        return std.fmt.bufPrint(buf, "{d}B", .{bytes}) catch "?";
    }

    pub fn build(
        self: *PerfHud,
        viewport_w: u32,
        viewport_h: u32,
        stats: core.FrameStats,
        history: *const core.FrameHistory,
        profiler: *core.Profiler,
        alloc_registry: ?*core.AllocatorRegistry,
        job_stats: core.JobStats,
    ) void {
        if (!self.config.visible or viewport_w == 0 or viewport_h == 0) return;

        const pad: f32 = 10.0;
        const vw: f32 = @floatFromInt(viewport_w);
        const vh: f32 = @floatFromInt(viewport_h);
        const raw_w = if (std.math.isFinite(self.config.panel_width) and self.config.panel_width > 0.0)
            self.config.panel_width
        else
            396.0;
        const w = @min(raw_w, @max(vw, 1.0));
        const inner_w = @max(w - pad * 2.0, 1.0);
        const target_fps = effectiveTargetFps(self.config.target_fps);
        const target_ms = 1000.0 / target_fps;

        const summary = history.summary();
        const cur_fps = if (stats.frame_time_ns > 0) stats.fps() else summary.fps_avg;
        const cur_ms = if (stats.frame_time_ns > 0) stats.frameTimeMs() else summary.latest_ms;

        var snaps_buf: [core.AllocatorRegistry.max_subsystems]core.SubsystemSnapshot = undefined;
        const sub_snaps: []const core.SubsystemSnapshot = if (!self.config.compact and alloc_registry != null)
            alloc_registry.?.snapshot(&snaps_buf)
        else
            &.{};
        if (!self.config.compact and sub_snaps.len > self.config.max_subsystems_shown) {
            std.sort.pdq(core.SubsystemSnapshot, snaps_buf[0..sub_snaps.len], {}, struct {
                fn cmp(_: void, a: core.SubsystemSnapshot, b: core.SubsystemSnapshot) bool {
                    const a_over = a.isOverBudget();
                    const b_over = b.isOverBudget();
                    if (a_over != b_over) return a_over;
                    const a_active = a.stats.live_bytes > 0;
                    const b_active = b.stats.live_bytes > 0;
                    if (a_active != b_active) return a_active;
                    return a.stats.live_bytes > b.stats.live_bytes;
                }
            }.cmp);
        }

        const shown_subs = @min(sub_snaps.len, self.config.max_subsystems_shown);

        // Sort top CPU zones from the last completed frame (falling back to active frame) in stack storage.
        var sorted_zones: [core.Profiler.max_zones]core.ZoneSample = undefined;
        var shown_zones: usize = 0;
        if (!self.config.compact) {
            var raw_zones = profiler.prevSnapshot(&sorted_zones);
            if (raw_zones.len == 0) {
                raw_zones = profiler.snapshot(&sorted_zones);
            }
            std.sort.pdq(core.ZoneSample, sorted_zones[0..raw_zones.len], {}, struct {
                fn cmp(_: void, a: core.ZoneSample, b: core.ZoneSample) bool {
                    return a.total_ns > b.total_ns;
                }
            }.cmp);
            shown_zones = @min(raw_zones.len, self.config.max_zones_shown);
        }

        // Compute total panel height cleanly before clamping placement and emitting backdrop quad
        const safe_graph_h: f32 = if (std.math.isFinite(self.config.graph_height))
            @max(self.config.graph_height, 0.0)
        else
            74.0;
        const header_block_h: f32 = if (self.config.compact) 36.0 else 54.0;
        const graph_block_h: f32 = safe_graph_h + 20.0;
        const alloc_block_h: f32 = if (!self.config.compact)
            20.0 + @as(f32, @floatFromInt(@max(shown_subs, 1))) * 15.0 + 8.0
        else
            0.0;
        const zones_block_h: f32 = if (!self.config.compact)
            34.0 + @as(f32, @floatFromInt(@max(shown_zones, 1))) * 14.0
        else
            0.0;
        const total_h = pad * 2.0 + header_block_h + graph_block_h + alloc_block_h + zones_block_h;
        const raw_x = if (std.math.isFinite(self.config.position.x)) self.config.position.x else 0.0;
        const raw_y = if (std.math.isFinite(self.config.position.y)) self.config.position.y else 0.0;
        const x0 = std.math.clamp(raw_x, 0.0, @max(vw - w, 0.0));
        const y0 = std.math.clamp(raw_y, 0.0, @max(vh - total_h, 0.0));
        var cursor_y = y0 + pad;

        // Backdrop + border accent
        self.r2d.drawQuad(.{
            .pos = math.Vec2.init(x0, y0),
            .size = math.Vec2.init(w, total_h),
            .color = math.Color.rgba(0.05, 0.07, 0.11, 0.84),
            .layer = 0,
            .sort_order = 0,
            .lit = false,
        });
        self.r2d.drawQuad(.{
            .pos = math.Vec2.init(x0, y0),
            .size = math.Vec2.init(w, 2.0),
            .color = math.Color.rgba(0.22, 0.78, 0.96, 0.95),
            .layer = 0,
            .sort_order = 1,
            .lit = false,
        });

        // Section 1: Timing & GPU summary
        var line_buf: [192]u8 = undefined;
        const l1 = std.fmt.bufPrint(&line_buf, "FPS {d:.0} (avg {d:.0} | 1%L {d:.0})  {d:.2}ms  p95:{d:.2} p99:{d:.2}", .{
            cur_fps,
            summary.fps_avg,
            summary.one_percent_low_fps,
            cur_ms,
            summary.p95_ms,
            summary.p99_ms,
        }) catch "FPS --";
        self.text.drawText(&self.font, l1, math.Vec2.init(x0 + pad, cursor_y), .{
            .font_size = 13.0,
            .color = frameColorForTarget(cur_ms, self.config.target_fps),
            .y_down = true,
        });
        cursor_y += 17.0;

        if (!self.config.compact) {
            const l2 = std.fmt.bufPrint(&line_buf, "CPU upd:{d:.2}ms rnd:{d:.2}ms wait:{d:.2}ms | GPU:{d:.2}ms", .{
                stats.cpuUpdateMs(),
                stats.cpuRenderMs(),
                stats.swapchainWaitMs(),
                stats.gpuFrameTimeMs(),
            }) catch "CPU/GPU --";
            self.text.drawText(&self.font, l2, math.Vec2.init(x0 + pad, cursor_y), .{
                .font_size = 11.5,
                .color = math.Color.rgba(0.84, 0.89, 0.96, 1.0),
                .y_down = true,
            });
            cursor_y += 15.0;

            const l3 = std.fmt.bufPrint(&line_buf, "Draws:{d} Inst:{d} Tris:{d} | Alias:{d}/{d} tex ({d} pass)", .{
                stats.draw_calls,
                stats.instances,
                stats.triangles,
                stats.transient_physical_textures,
                stats.transient_virtual_textures,
                stats.render_passes,
            }) catch "Draws --";
            self.text.drawText(&self.font, l3, math.Vec2.init(x0 + pad, cursor_y), .{
                .font_size = 11.5,
                .color = math.Color.rgba(0.72, 0.80, 0.90, 1.0),
                .y_down = true,
            });
            cursor_y += 20.0;
        } else {
            cursor_y += 16.0;
        }

        // Section 2: 120-frame live bar graph
        const gx = x0 + pad;
        const gy = cursor_y;
        const gw = inner_w;
        const gh = safe_graph_h;

        self.r2d.drawQuad(.{
            .pos = math.Vec2.init(gx, gy),
            .size = math.Vec2.init(gw, gh),
            .color = math.Color.rgba(0.09, 0.12, 0.18, 0.92),
            .layer = 1,
            .sort_order = 0,
            .lit = false,
        });

        const ceil_ms: f64 = @max(target_ms * 2.0, @min(summary.max_ms * 1.15, target_ms * 4.0));
        const guides = [_]struct { ms: f64, color: math.Color }{
            .{ .ms = target_ms * 0.5, .color = math.Color.rgba(0.24, 0.88, 0.48, 0.35) },
            .{ .ms = target_ms, .color = math.Color.rgba(0.22, 0.78, 0.96, 0.45) },
            .{ .ms = target_ms * 2.0, .color = math.Color.rgba(0.98, 0.72, 0.20, 0.40) },
        };
        for (guides, 0..) |g, gi| {
            const norm = std.math.clamp(@as(f32, @floatCast(g.ms / ceil_ms)), 0.0, 1.0);
            const ly = gy + gh - norm * gh;
            self.r2d.drawQuad(.{
                .pos = math.Vec2.init(gx, ly),
                .size = math.Vec2.init(gw, 1.0),
                .color = g.color,
                .layer = 2,
                .sort_order = @intCast(gi),
                .lit = false,
            });
        }

        const n_hist = history.len();
        if (n_hist > 0) {
            const bar_slot_w = gw / @as(f32, @floatFromInt(core.FrameHistory.capacity));
            const bar_w = @max(bar_slot_w - 0.6, 1.0);
            const start_slot = core.FrameHistory.capacity - n_hist;

            for (0..n_hist) |i| {
                const sample = history.getChronological(i);
                const norm = std.math.clamp(@as(f32, @floatCast(sample.frame_ms / ceil_ms)), 0.02, 1.0);
                const bh = norm * @max(gh - 2.0, 0.0);
                const bx = gx + @as(f32, @floatFromInt(start_slot + i)) * bar_slot_w;
                const by = gy + gh - bh;
                self.r2d.drawQuad(.{
                    .pos = math.Vec2.init(bx, by),
                    .size = math.Vec2.init(bar_w, bh),
                    .color = frameColorForTarget(sample.frame_ms, self.config.target_fps),
                    .layer = 2,
                    .sort_order = @intCast(10 + i),
                    .lit = false,
                });
            }
        }

        const scale_lbl = std.fmt.bufPrint(&line_buf, "Frame Graph (max {d:.1}ms | {d:.1}ms={d:.0}fps)", .{
            ceil_ms,
            target_ms,
            target_fps,
        }) catch "Frame Graph";
        self.text.drawText(&self.font, scale_lbl, math.Vec2.init(gx + 4.0, gy + 3.0), .{
            .font_size = 10.0,
            .color = math.Color.rgba(0.68, 0.74, 0.84, 0.85),
            .y_down = true,
        });

        cursor_y += gh + 10.0;
        if (self.config.compact) return;

        // Section 3: Per-subsystem allocator budgets
        var heap_live_buf: [24]u8 = undefined;
        var heap_peak_buf: [24]u8 = undefined;
        const alloc_hdr = std.fmt.bufPrint(&line_buf, "Allocators (Total Live {s} / Peak {s})", .{
            formatBytes(&heap_live_buf, stats.live_heap_bytes),
            formatBytes(&heap_peak_buf, stats.peak_heap_bytes),
        }) catch "Allocators";
        self.text.drawText(&self.font, alloc_hdr, math.Vec2.init(x0 + pad, cursor_y), .{
            .font_size = 11.5,
            .color = math.Color.rgba(0.55, 0.85, 1.0, 1.0),
            .y_down = true,
        });
        cursor_y += 16.0;

        if (shown_subs == 0) {
            self.text.drawText(&self.font, "  (no subsystems registered)", math.Vec2.init(x0 + pad, cursor_y), .{
                .font_size = 10.5,
                .color = math.Color.rgba(0.62, 0.68, 0.78, 1.0),
                .y_down = true,
            });
            cursor_y += 15.0;
        } else {
            const bar_x = x0 + pad + inner_w * 0.62;
            const bar_w = inner_w * 0.38;
            for (sub_snaps[0..shown_subs], 0..) |snap, si| {
                var live_b: [20]u8 = undefined;
                var bud_b: [20]u8 = undefined;
                const row_txt = if (snap.budget_bytes > 0)
                    std.fmt.bufPrint(&line_buf, "{s}: {s} / {s}", .{
                        snap.name,
                        formatBytes(&live_b, snap.stats.live_bytes),
                        formatBytes(&bud_b, snap.budget_bytes),
                    }) catch snap.name
                else
                    std.fmt.bufPrint(&line_buf, "{s}: {s}", .{
                        snap.name,
                        formatBytes(&live_b, snap.stats.live_bytes),
                    }) catch snap.name;

                self.text.drawText(&self.font, row_txt, math.Vec2.init(x0 + pad, cursor_y), .{
                    .font_size = 10.5,
                    .color = if (snap.isOverBudget()) math.Color.rgba(1.0, 0.45, 0.45, 1.0) else math.Color.rgba(0.86, 0.90, 0.95, 1.0),
                    .y_down = true,
                });

                self.r2d.drawQuad(.{
                    .pos = math.Vec2.init(bar_x, cursor_y + 2.0),
                    .size = math.Vec2.init(bar_w, 8.0),
                    .color = math.Color.rgba(0.12, 0.15, 0.22, 0.95),
                    .layer = 1,
                    .sort_order = @intCast(20 + si),
                    .lit = false,
                });

                const fill_ratio: f32 = if (snap.budget_bytes > 0)
                    std.math.clamp(snap.usageRatio(), 0.0, 1.0)
                else if (snap.stats.live_bytes > 0)
                    0.35
                else
                    0.0;
                if (fill_ratio > 0.0) {
                    self.r2d.drawQuad(.{
                        .pos = math.Vec2.init(bar_x, cursor_y + 2.0),
                        .size = math.Vec2.init(@max(bar_w * fill_ratio, 2.0), 8.0),
                        .color = budgetBarColor(snap),
                        .layer = 2,
                        .sort_order = @intCast(200 + si),
                        .lit = false,
                    });
                }
                cursor_y += 15.0;
            }
        }

        cursor_y += 6.0;

        // Section 4: JobSystem + Top CPU Profiler Zones
        const job_hdr = std.fmt.bufPrint(&line_buf, "Jobs ({d}w | exec:{d} | stolen:{d}) & Top CPU Zones", .{
            job_stats.worker_count,
            job_stats.jobs_executed,
            job_stats.jobs_stolen,
        }) catch "Jobs & Zones";
        self.text.drawText(&self.font, job_hdr, math.Vec2.init(x0 + pad, cursor_y), .{
            .font_size = 11.5,
            .color = math.Color.rgba(0.55, 0.85, 1.0, 1.0),
            .y_down = true,
        });
        cursor_y += 16.0;

        if (shown_zones == 0) {
            self.text.drawText(&self.font, "  (profiler disabled or 0 zones)", math.Vec2.init(x0 + pad, cursor_y), .{
                .font_size = 10.5,
                .color = math.Color.rgba(0.62, 0.68, 0.78, 1.0),
                .y_down = true,
            });
        } else {
            for (sorted_zones[0..shown_zones]) |z| {
                const us = @as(f64, @floatFromInt(z.total_ns)) / 1000.0;
                const z_name = z.name();
                const z_txt = if (us >= 1000.0)
                    std.fmt.bufPrint(&line_buf, "  {s}: {d:.2}ms (x{d})", .{ z_name, us / 1000.0, z.call_count }) catch z_name
                else
                    std.fmt.bufPrint(&line_buf, "  {s}: {d:.0}us (x{d})", .{ z_name, us, z.call_count }) catch z_name;

                self.text.drawText(&self.font, z_txt, math.Vec2.init(x0 + pad, cursor_y), .{
                    .font_size = 10.5,
                    .color = math.Color.rgba(0.84, 0.89, 0.96, 1.0),
                    .y_down = true,
                });
                cursor_y += 14.0;
            }
        }
    }

    pub fn upload(self: *PerfHud, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        try self.font.uploadIfDirty(copy_pass);
        try self.r2d.upload(device, copy_pass);
        try self.text.upload(device, copy_pass);
    }

    pub fn render(self: *const PerfHud, pass: *rhi.RenderPass, screen_vp: math.Mat4, viewport_w: u32, viewport_h: u32) void {
        if (!self.config.visible) return;
        self.r2d.render(pass, viewport_w, viewport_h);
        self.text.render(pass, screen_vp, viewport_w, viewport_h);
    }
};

test "PerfHud builds frame-time graph, allocator budget bars, and profiler zones with zero leaks" {
    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var win = try @import("gamique_platform").Window.init(.{ .width = 1280, .height = 720 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        var hud = try PerfHud.init(
            gpa,
            &dev,
            .{ .vertex = .{ .stage = .vertex, .spirv = "vs2d" }, .fragment = .{ .stage = .fragment, .spirv = "fs2d" } },
            .{ .vertex = .{ .stage = .vertex, .spirv = "vs_msdf" }, .fragment = .{ .stage = .fragment, .spirv = "fs_msdf" } },
            .{},
        );
        defer hud.deinit(&dev);

        var registry = core.AllocatorRegistry.init();
        const r3d_trk = try registry.register("render3d", gpa, 1024);
        const r2d_trk = try registry.register("render2d", gpa, 256);
        const r3d_buf = try r3d_trk.allocator().alloc(u8, 512); // 50%
        defer r3d_trk.allocator().free(r3d_buf);
        const r2d_buf = try r2d_trk.allocator().alloc(u8, 384); // 150% (over budget)
        defer r2d_trk.allocator().free(r2d_buf);

        var hist: core.FrameHistory = .{};
        for (0..30) |i| {
            hist.push(.{
                .frame_index = i + 1,
                .frame_ms = 8.0 + @as(f64, @floatFromInt(i % 20)),
            });
        }

        var prof = core.Profiler.init();
        prof.beginFrame();
        prof.recordSample("pass.pbr", 2_400_000);
        prof.recordSample("pass.post", 900_000);

        const stats: core.FrameStats = .{
            .frame_index = 30,
            .frame_time_ns = 16_600_000,
            .cpu_update_ns = 2_100_000,
            .cpu_render_ns = 3_400_000,
            .gpu_frame_time_ns = 4_800_000,
            .draw_calls = 12,
            .instances = 400,
            .triangles = 24_000,
            .live_heap_bytes = 896,
            .peak_heap_bytes = 1024,
        };

        // Full HUD build
        hud.beginFrame();
        hud.build(1280, 720, stats, &hist, &prof, &registry, .{
            .worker_count = 4,
            .jobs_executed = 150,
            .jobs_stolen = 12,
        });
        try std.testing.expect(hud.r2d.queuedCount() > 35);
        try std.testing.expect(hud.text.queuedCount() > 30);

        // Upload & render through NullDevice
        var cmd = try dev.beginCommandBuffer();
        var cp = try dev.beginCopyPass(&cmd);
        try hud.upload(&dev, &cp);
        cp.end();
        var rp = try dev.beginRenderPass(&cmd, .{
            .color_attachments = &.{.{ .target = .swapchain, .load_op = .clear, .store_op = .store }},
        });
        const vp = math.Mat4.orthographicRH_ZO(0, 1280, 720, 0, -1, 1);
        hud.render(&rp, vp, 1280, 720);
        rp.end();
        try dev.submit(&cmd);
        try std.testing.expect(dev.frameCounters().draw_calls >= 2);

        // Compact mode emits significantly fewer quads/text than full mode
        const full_quads = hud.r2d.queuedCount();
        hud.config.compact = true;
        hud.beginFrame();
        hud.build(1280, 720, stats, &hist, &prof, &registry, .{});
        try std.testing.expect(hud.r2d.queuedCount() < full_quads);

        // Over-budget color check
        var snaps: [core.AllocatorRegistry.max_subsystems]core.SubsystemSnapshot = undefined;
        const list = registry.snapshot(&snaps);
        try std.testing.expect(list[1].isOverBudget());
        try std.testing.expect(PerfHud.budgetBarColor(list[1]).r > 0.9);
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "PerfHud shows all 12+ subsystems by default, prioritizes active/over-budget, respects target_fps, and clamps to viewport" {
    try std.testing.expectEqual(core.AllocatorRegistry.max_subsystems, (PerfHudConfig{}).max_subsystems_shown);

    // target_fps color thresholds & non-finite safety
    try std.testing.expect(PerfHud.frameColorForTarget(10.0, 60.0).b > 0.9); // cyan (>= 60fps)
    try std.testing.expect(PerfHud.frameColorForTarget(10.0, 120.0).r > 0.9 and PerfHud.frameColorForTarget(10.0, 120.0).g > 0.6); // amber (< 120fps)
    try std.testing.expectApproxEqAbs(@as(f64, 60.0), PerfHud.effectiveTargetFps(std.math.nan(f32)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 60.0), PerfHud.effectiveTargetFps(-10.0), 1e-6);

    var tracker = core.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var win = try @import("gamique_platform").Window.init(.{ .width = 1280, .height = 720 });
        defer win.deinit();
        var dev = try rhi.Device.init(gpa, &win, .{});
        defer dev.deinit();

        var hud = try PerfHud.init(
            gpa,
            &dev,
            .{ .vertex = .{ .stage = .vertex, .spirv = "vs2d" }, .fragment = .{ .stage = .fragment, .spirv = "fs2d" } },
            .{ .vertex = .{ .stage = .vertex, .spirv = "vs_msdf" }, .fragment = .{ .stage = .fragment, .spirv = "fs_msdf" } },
            .{ .target_fps = 120.0 },
        );
        defer hud.deinit(&dev);

        var registry = core.AllocatorRegistry.init();
        const names = [_][:0]const u8{
            "rhi",        "graph",     "postprocess", "render2d",
            "render3d",   "debug_draw", "ecs",        "jobs",
            "frame_arena", "hud",      "assets",      "gameplay",
        };
        var trks: [names.len]*core.TrackingAllocator = undefined;
        for (names, 0..) |name, i| {
            trks[i] = try registry.register(name, gpa, 128);
        }
        // Make user subsystems (#10 assets, #11 gameplay) active/over-budget while built-ins stay 0B.
        const a_buf = try trks[10].allocator().alloc(u8, 64);
        defer trks[10].allocator().free(a_buf);
        const g_buf = try trks[11].allocator().alloc(u8, 256); // over budget!
        defer trks[11].allocator().free(g_buf);

        var hist: core.FrameHistory = .{};
        hist.push(.{ .frame_index = 1, .frame_ms = 10.0 });
        var prof = core.Profiler.init();
        const stats: core.FrameStats = .{ .frame_index = 1, .frame_time_ns = 10_000_000 };

        // Default config renders all 12 subsystems (including "assets" and "gameplay")
        hud.beginFrame();
        hud.build(1280, 720, stats, &hist, &prof, &registry, .{});
        const full_12_quads = hud.r2d.queuedCount();
        try std.testing.expectEqual(@as(usize, 21), full_12_quads); // 2 backdrop + 1 graph bg + 3 guides + 1 bar + 12 tracks + 2 active fills

        // 0x0 viewport exits cleanly without emitting quads
        hud.beginFrame();
        hud.build(0, 0, stats, &hist, &prof, &registry, .{});
        try std.testing.expectEqual(@as(usize, 0), hud.r2d.queuedCount());

        // Tiny viewport + off-screen position clamps backdrop within viewport width;
        // truncating to 3 subsystems still prioritizes over-budget "gameplay" (red bar emitted).
        hud.config.position = math.Vec2.init(5000.0, 5000.0);
        hud.config.max_subsystems_shown = 3;
        hud.beginFrame();
        hud.build(160, 64, stats, &hist, &prof, &registry, .{});
        try std.testing.expect(hud.r2d.queuedCount() < full_12_quads);
        try std.testing.expect(hud.r2d.raw_instances.items[0].pos_size[0] >= 0.0);
        try std.testing.expect(hud.r2d.raw_instances.items[0].pos_size[2] <= 160.0 + 0.01);
        try std.testing.expect(hud.r2d.raw_instances.items[0].pos_size[1] >= 0.0);

        var saw_over_budget_bar = false;
        for (hud.r2d.raw_instances.items) |inst| {
            if (inst.color.r > 0.9 and inst.color.g < 0.4 and inst.color.b < 0.4) {
                saw_over_budget_bar = true;
                break;
            }
        }
        try std.testing.expect(saw_over_budget_bar);

        // Negative / zero / NaN / Inf graph_height must produce strictly finite non-negative quads.
        const bad_heights = [_]f32{ -50.0, 0.0, std.math.nan(f32), std.math.inf(f32) };
        for (bad_heights) |bh| {
            hud.config.graph_height = bh;
            hud.config.position = math.Vec2.init(12.0, 12.0);
            hud.beginFrame();
            hud.build(1280, 720, stats, &hist, &prof, &registry, .{});
            for (hud.r2d.raw_instances.items) |inst| {
                for (inst.pos_size) |v| try std.testing.expect(std.math.isFinite(v));
                try std.testing.expect(inst.pos_size[2] >= 0.0);
                try std.testing.expect(inst.pos_size[3] >= 0.0);
            }
        }
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}
