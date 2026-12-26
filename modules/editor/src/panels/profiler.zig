//! Embedded Profiler, `AllocatorRegistry` Budget Table, and `RenderGraph` DAG Inspector panel.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const graph = @import("gamique_graph");
const ui = @import("gamique_ui");

pub const ProfilerTab = enum(u8) {
    timeline = 0,
    memory = 1,
    render_graph = 2,
};

pub const ProfilerPanelState = struct {
    active_tab: usize = 0,
    selected_frame_idx: usize = 0,
    selected_transient: ?usize = null,
    plot_buf: [core.FrameHistory.capacity]f32 = @splat(0.0),

    pub fn draw(
        self: *ProfilerPanelState,
        ui_ctx: *ui.UiContext,
        history: *const core.FrameHistory,
        profiler: *core.Profiler,
        alloc_registry: *core.AllocatorRegistry,
        rg_snapshot: ?*const graph.RenderGraphSnapshot,
        jobs: ?*const core.JobSystem,
    ) !void {
        _ = try ui.widgets.tabBar(ui_ctx, "prof_tabs", &.{ "Frame Timeline", "Allocator Budgets", "RenderGraph DAG" }, &self.active_tab);

        try ui.widgets.beginScrollArea(ui_ctx, "prof_scroll", .{ .grow = .{} }, .{ .grow = .{} });
        defer ui.widgets.endScrollArea(ui_ctx);

        switch (self.active_tab) {
            0 => try self.drawTimeline(ui_ctx, history, profiler, jobs),
            1 => try self.drawMemoryBudgets(ui_ctx, alloc_registry),
            else => try self.drawRenderGraphDag(ui_ctx, rg_snapshot),
        }
    }

    fn drawTimeline(
        self: *ProfilerPanelState,
        ui_ctx: *ui.UiContext,
        history: *const core.FrameHistory,
        profiler: *core.Profiler,
        jobs: ?*const core.JobSystem,
    ) !void {
        const sum = history.summary();
        const hdr = try ui_ctx.fmtText(
            "Avg: {d:.2} ms ({d:.0} FPS) | p95: {d:.2} ms | p99: {d:.2} ms | 1% low: {d:.0} FPS",
            .{ sum.avg_ms, sum.fps_avg, sum.p95_ms, sum.p99_ms, sum.one_percent_low_fps },
        );
        try ui.widgets.label(ui_ctx, hdr, .{ .variant = .mono, .wrap = .word });

        const n = history.len();
        var max_ms: f32 = 16.6;
        for (0..n) |i| {
            const ms: f32 = @floatCast(history.getChronological(i).frame_ms);
            self.plot_buf[i] = ms;
            if (ms > max_ms) max_ms = ms;
        }
        if (n > 0) {
            try ui.widgets.histogram(ui_ctx, "frame_hist", self.plot_buf[0..n], 0.0, max_ms * 1.1, 84.0, ui_ctx.theme.info);
        }

        if (jobs) |js| {
            const jst = js.stats();
            const j_lbl = try ui_ctx.fmtText("JobSystem Workers: {d} | Submitted: {d}", .{ jst.worker_count, jst.jobs_submitted });
            try ui.widgets.badge(ui_ctx, j_lbl, ui_ctx.theme.bg_hover, ui_ctx.theme.text_secondary);
        }

        // Per-zone CPU breakdown sorted descending by total_ns
        try ui.widgets.separator(ui_ctx, true);
        try ui.widgets.label(ui_ctx, "CPU Profiler Zones (Previous Frame)", .{ .variant = .heading });
        var zone_buf: [core.Profiler.max_zones]core.ZoneSample = undefined;
        const raw_zones = profiler.prevSnapshot(&zone_buf);
        const sorted = try ui_ctx.frame_arena.dupe(core.ZoneSample, raw_zones);
        std.mem.sort(core.ZoneSample, sorted, {}, struct {
            fn desc(_: void, a: core.ZoneSample, b: core.ZoneSample) bool {
                return a.total_ns > b.total_ns;
            }
        }.desc);

        if (sorted.len == 0) {
            try ui.widgets.label(ui_ctx, "No profiler zones recorded.", .{ .variant = .secondary });
        } else {
            const top_ns: f32 = @floatFromInt(@max(sorted[0].total_ns, 1));
            for (sorted[0..@min(sorted.len, 16)]) |*z| {
                const ms = @as(f64, @floatFromInt(z.total_ns)) / 1_000_000.0;
                const lbl = try ui_ctx.fmtText("{s} ({d}x) — {d:.3} ms", .{ z.name(), z.call_count, ms });
                const frac = std.math.clamp(@as(f32, @floatFromInt(z.total_ns)) / top_ns, 0.01, 1.0);
                try ui.widgets.progressBar(ui_ctx, frac, lbl, 18.0);
            }
        }
    }

    fn drawMemoryBudgets(
        _: *ProfilerPanelState,
        ui_ctx: *ui.UiContext,
        alloc_registry: *core.AllocatorRegistry,
    ) !void {
        var snaps: [core.AllocatorRegistry.max_subsystems]core.SubsystemSnapshot = undefined;
        const list = alloc_registry.snapshot(&snaps);
        try ui.widgets.label(ui_ctx, "Per-Subsystem Allocator Budgets", .{ .variant = .heading });
        if (list.len == 0) {
            try ui.widgets.label(ui_ctx, "No tracked subsystems registered.", .{ .variant = .secondary });
            return;
        }
        for (list) |s| {
            const live_kb = @as(f64, @floatFromInt(s.stats.live_bytes)) / 1024.0;
            const peak_kb = @as(f64, @floatFromInt(s.stats.peak_bytes)) / 1024.0;
            const budget_kb = @as(f64, @floatFromInt(s.budget_bytes)) / 1024.0;
            const ratio = std.math.clamp(s.usageRatio(), 0.0, 1.0);
            const lbl = try ui_ctx.fmtText("{s}: {d:.1} KB live / {d:.1} KB peak (Budget {d:.0} KB)", .{
                s.name, live_kb, peak_kb, budget_kb,
            });
            try ui.widgets.progressBar(ui_ctx, ratio, lbl, 20.0);
        }
    }

    fn drawRenderGraphDag(
        self: *ProfilerPanelState,
        ui_ctx: *ui.UiContext,
        rg_snapshot: ?*const graph.RenderGraphSnapshot,
    ) !void {
        const snap = rg_snapshot orelse {
            try ui.widgets.label(ui_ctx, "No RenderGraph snapshot captured yet.", .{ .variant = .secondary });
            return;
        };

        const summary = try ui_ctx.fmtText(
            "Passes: {d} | Transients: {d} virtual / {d} physical ({d} aliased)",
            .{ snap.passes.len, snap.aliasing.virtual_textures, snap.aliasing.physical_textures_used, snap.aliasing.aliased_count },
        );
        try ui.widgets.badge(ui_ctx, summary, ui_ctx.theme.accent_muted, null);

        try ui.widgets.label(ui_ctx, "Execution Order (Topologically Sorted)", .{ .variant = .heading });
        for (snap.passes) |*p| {
            const line = try ui_ctx.fmtText("#{d:0>2} [{s}] {s}  (R:{d} W:{d})", .{
                p.exec_index,
                @tagName(p.kind),
                p.name(),
                p.read_count,
                p.write_count,
            });
            try ui.widgets.label(ui_ctx, line, .{ .variant = .mono });
        }

        try ui.widgets.separator(ui_ctx, true);
        try ui.widgets.label(ui_ctx, "Transient Texture Lifetimes", .{ .variant = .heading });
        for (snap.transients, 0..) |*tr, i| {
            const line = try ui_ctx.fmtText("{s} ({d}x{d} {s}) [{d}..{d}]", .{
                tr.name(), tr.width, tr.height, @tagName(tr.format), tr.first_use, tr.last_use,
            });
            if ((try ui.widgets.button(ui_ctx, line, .{})).clicked) {
                self.selected_transient = i;
            }
        }
        if (self.selected_transient) |idx| {
            if (idx < snap.transients.len) {
                const tr = &snap.transients[idx];
                const bpp: u32 = tr.format.bytesPerBlock() orelse 0;
                const est_bytes: u32 = tr.format.surfaceByteSize(tr.width, tr.height) orelse 0;
                const est_kb = @as(f64, @floatFromInt(est_bytes)) / 1024.0;
                const detail = try ui_ctx.fmtText(
                    "Selected: {s} | {d}x{d} {s} ({s}) | ~{d:.1} KB | blk={d}B | usage: color={s} depth={s} sample={s} | passes [{d}..{d}]",
                    .{
                        tr.name(),
                        tr.width,
                        tr.height,
                        @tagName(tr.format),
                        @tagName(tr.sample_count),
                        est_kb,
                        bpp,
                        if (tr.color_target) "Y" else "N",
                        if (tr.depth_target) "Y" else "N",
                        if (tr.sampleable) "Y" else "N",
                        tr.first_use,
                        tr.last_use,
                    },
                );
                try ui.widgets.label(ui_ctx, detail, .{ .variant = .mono });
                try ui.widgets.label(
                    ui_ctx,
                    "Live transient preview disabled (pool handles are ephemeral/aliased after frame execution).",
                    .{ .variant = .small },
                );
            }
        }
    }
};
