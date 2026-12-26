//! Console / Output Log panel backed by `core.log.LogRingSink` with severity
//! filtering, duplicate collapse badges, clipboard copy, and interactive command bar.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const ui = @import("gamique_ui");

pub const ConsoleCommandFn = *const fn (user_ctx: *anyopaque, args: []const u8, sink: *core.log.LogRingSink) void;

pub const ConsoleCommand = struct {
    name: []const u8,
    help: []const u8,
    handler: ConsoleCommandFn,
};

pub const ConsoleState = struct {
    gpa: Allocator,
    show_debug: bool = true,
    show_info: bool = true,
    show_warn: bool = true,
    show_err: bool = true,
    collapse_duplicates: bool = true,
    search_buf: std.ArrayList(u8) = .empty,
    input_buf: std.ArrayList(u8) = .empty,
    commands: std.ArrayList(ConsoleCommand) = .empty,
    cmd_history: std.ArrayList([]u8) = .empty,
    snapshot_buf: []core.log.LogEntry,

    pub fn init(gpa: Allocator) !ConsoleState {
        const snap = try gpa.alloc(core.log.LogEntry, core.log.LogRingSink.capacity);
        return .{
            .gpa = gpa,
            .snapshot_buf = snap,
        };
    }

    pub fn deinit(self: *ConsoleState) void {
        for (self.cmd_history.items) |h| self.gpa.free(h);
        self.cmd_history.deinit(self.gpa);
        self.commands.deinit(self.gpa);
        self.input_buf.deinit(self.gpa);
        self.search_buf.deinit(self.gpa);
        self.gpa.free(self.snapshot_buf);
    }

    pub fn registerCommand(self: *ConsoleState, cmd: ConsoleCommand) !void {
        for (self.commands.items) |*c| {
            if (std.mem.eql(u8, c.name, cmd.name)) {
                c.* = cmd;
                return;
            }
        }
        try self.commands.append(self.gpa, cmd);
    }

    pub fn executeCommand(
        self: *ConsoleState,
        raw_line: []const u8,
        sink: *core.log.LogRingSink,
        user_ctx: *anyopaque,
    ) bool {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) return false;

        if (self.gpa.dupe(u8, line)) |copy| {
            self.cmd_history.append(self.gpa, copy) catch self.gpa.free(copy);
        } else |_| {}

        const space = std.mem.indexOfScalar(u8, line, ' ');
        const cmd_name = if (space) |sp| line[0..sp] else line;
        const args = if (space) |sp| std.mem.trim(u8, line[sp + 1 ..], " \t") else "";

        if (std.mem.eql(u8, cmd_name, "clear")) {
            sink.clear();
            return true;
        }
        if (std.mem.eql(u8, cmd_name, "help")) {
            sink.push(.info, "console", "Built-in: help, clear, r.wireframe <0|1>, stats.reset, pie.play, pie.stop");
            for (self.commands.items) |c| {
                sink.pushFmt(.info, "console", "  {s} - {s}", .{ c.name, c.help });
            }
            return true;
        }
        for (self.commands.items) |c| {
            if (std.mem.eql(u8, c.name, cmd_name)) {
                c.handler(user_ctx, args, sink);
                return true;
            }
        }
        sink.pushFmt(.warn, "console", "Unknown command: {s}", .{cmd_name});
        return false;
    }

    pub fn draw(
        self: *ConsoleState,
        ui_ctx: *ui.UiContext,
        sink: *core.log.LogRingSink,
        user_ctx: *anyopaque,
    ) !void {
        const counts = sink.counts();

        // Filter bar
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .gap = 4.0,
                .cross_align = .center,
            },
            .flags = .{ .clip_children = true },
        });
        if ((try ui.widgets.button(ui_ctx, "Clear", .{})).clicked) sink.clear();
        _ = try ui.widgets.toggleButton(ui_ctx, try ui_ctx.fmtText("Dbg {d}", .{counts.debug}), &self.show_debug);
        _ = try ui.widgets.toggleButton(ui_ctx, try ui_ctx.fmtText("Info {d}", .{counts.info}), &self.show_info);
        _ = try ui.widgets.toggleButton(ui_ctx, try ui_ctx.fmtText("Warn {d}", .{counts.warn}), &self.show_warn);
        _ = try ui.widgets.toggleButton(ui_ctx, try ui_ctx.fmtText("Err {d}", .{counts.err}), &self.show_err);
        _ = try ui.widgets.toggleButton(ui_ctx, "Collapse", &self.collapse_duplicates);
        _ = try ui.widgets.searchBoxWithAllocator(ui_ctx, "console_search", &self.search_buf, self.gpa, "Filter log...");
        if ((try ui.widgets.button(ui_ctx, "Copy", .{})).clicked) {
            const entries = sink.snapshot(self.snapshot_buf);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            for (entries) |*e| {
                const line = std.fmt.allocPrint(self.gpa, "[{s}][{s}] {s}\n", .{ e.level.label(), e.scope(), e.message() }) catch continue;
                defer self.gpa.free(line);
                out.appendSlice(self.gpa, line) catch {};
            }
            const z = self.gpa.dupeSentinel(u8, out.items, 0) catch null;
            if (z) |zs| {
                defer self.gpa.free(zs);
                _ = ui_ctx.window.setClipboardText(zs);
            }
        }
        ui_ctx.closeBox();

        // Log entry list
        const entries = sink.snapshot(self.snapshot_buf);
        const query = std.mem.trim(u8, self.search_buf.items, " \t");
        try ui.widgets.beginScrollArea(ui_ctx, "console_log_scroll", .{ .grow = .{} }, .{ .grow = .{ .min = 60.0 } });
        var log_row_i: usize = 0;
        for (entries) |*e| {
            const allowed = switch (e.level) {
                .debug => self.show_debug,
                .info => self.show_info,
                .warn => self.show_warn,
                .err => self.show_err,
            };
            if (!allowed) continue;
            if (query.len > 0 and !containsInsensitive(e.message(), query) and !containsInsensitive(e.scope(), query)) continue;

            const col: math.Color = switch (e.level) {
                .debug => ui_ctx.theme.text_secondary,
                .info => ui_ctx.theme.text_primary,
                .warn => ui_ctx.theme.warning,
                .err => ui_ctx.theme.danger,
            };
            if (self.collapse_duplicates) {
                const text = if (e.repeat_count > 1)
                    try ui_ctx.fmtText("[{s}][{s}] {s} (x{d})", .{ e.level.label(), e.scope(), e.message(), e.repeat_count })
                else
                    try ui_ctx.fmtText("[{s}][{s}] {s}", .{ e.level.label(), e.scope(), e.message() });
                _ = try ui_ctx.openBox(.{
                    .layout = .{ .direction = .row, .width = .{ .grow = .{} }, .padding = ui.Edges.xy(6.0, 2.0) },
                    .paint = .{ .bg_color = if ((log_row_i & 1) == 1) ui_ctx.theme.bg_row_alt else math.Color.transparent },
                    .flags = .{ .draw_background = true, .clip_children = true },
                });
                try ui.widgets.label(ui_ctx, text, .{ .variant = .mono, .color = col, .wrap = .word });
                ui_ctx.closeBox();
                log_row_i += 1;
            } else {
                const emit_n: usize = @min(e.repeat_count, 64);
                const text = try ui_ctx.fmtText("[{s}][{s}] {s}", .{ e.level.label(), e.scope(), e.message() });
                for (0..emit_n) |_| {
                    _ = try ui_ctx.openBox(.{
                        .layout = .{ .direction = .row, .width = .{ .grow = .{} }, .padding = ui.Edges.xy(6.0, 2.0) },
                        .paint = .{ .bg_color = if ((log_row_i & 1) == 1) ui_ctx.theme.bg_row_alt else math.Color.transparent },
                        .flags = .{ .draw_background = true, .clip_children = true },
                    });
                    try ui.widgets.label(ui_ctx, text, .{ .variant = .mono, .color = col, .wrap = .word });
                    ui_ctx.closeBox();
                    log_row_i += 1;
                }
            }
        }
        ui.widgets.endScrollArea(ui_ctx);

        // Command input bar
        _ = try ui_ctx.beginRow(4.0);
        const cmd_res = try ui.widgets.textInputEx(ui_ctx, "console_cmd", &self.input_buf, .{
            .placeholder = "Type console command (help, clear, r.wireframe 1)...",
            .buf_gpa = self.gpa,
        });
        const run_btn = (try ui.widgets.button(ui_ctx, "Run", .{ .primary = true })).clicked;
        ui_ctx.endRow();

        if (cmd_res.submitted or run_btn) {
            if (self.input_buf.items.len > 0) {
                _ = self.executeCommand(self.input_buf.items, sink, user_ctx);
                self.input_buf.clearRetainingCapacity();
                const cmd_id = ui_ctx.makeId("console_cmd");
                if (ui_ctx.retained.get(cmd_id)) |rs| {
                    if (rs.text_edit) |*te| {
                        te.buf.clearRetainingCapacity();
                        te.cursor = 0;
                        te.anchor = 0;
                        te.submitted = false;
                        te.dirty = false;
                    }
                }
            }
        }
    }
};

fn containsInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

test "ConsoleState.draw does not execute or clear on typing and submits on Enter" {
    const platform = @import("gamique_platform");
    const rhi = @import("gamique_rhi");
    const gpa = std.testing.allocator;

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui_ctx = try ui.UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui_ctx.deinit(&dev);
    var arena = core.FrameArena.init(gpa);
    defer arena.deinit();

    var sink = core.log.LogRingSink.init();
    var console = try ConsoleState.init(gpa);
    defer console.deinit();
    var dummy: u8 = 0;

    // Frame 1: draw once so widget ID/rect is registered, then focus it.
    var inp: platform.InputState = .{};
    try ui_ctx.beginFrame(arena.allocator(), &win, &inp, 1.0 / 60.0);
    try console.draw(&ui_ctx, &sink, &dummy);
    try ui_ctx.endFrame(&win);

    // Focus console_cmd directly via router to simulate clicking the input bar.
    const cmd_id = ui_ctx.makeId("console_cmd");
    ui_ctx.router.focused_id = cmd_id;

    // Frame 2: type "help" without Enter -> must NOT execute or clear input_buf.
    arena.reset();
    inp.beginFrame();
    inp.onTextInput("help");
    try ui_ctx.beginFrame(arena.allocator(), &win, &inp, 1.0 / 60.0);
    try console.draw(&ui_ctx, &sink, &dummy);
    try ui_ctx.endFrame(&win);
    try std.testing.expectEqualStrings("help", console.input_buf.items);
    try std.testing.expectEqual(@as(usize, 0), console.cmd_history.items.len);
    try std.testing.expectEqual(@as(usize, 0), sink.len());

    // Frame 3: press Enter -> executes "help" and clears both input_buf and retained text_edit.
    arena.reset();
    inp.beginFrame();
    inp.onKeyEvent(@backingInt(platform.Key.enter), true);
    try ui_ctx.beginFrame(arena.allocator(), &win, &inp, 1.0 / 60.0);
    try console.draw(&ui_ctx, &sink, &dummy);
    try ui_ctx.endFrame(&win);
    try std.testing.expectEqualStrings("", console.input_buf.items);
    try std.testing.expectEqual(@as(usize, 1), console.cmd_history.items.len);
    try std.testing.expect(sink.len() > 0);

    // Case-insensitive search helper matches mixed-case queries.
    try std.testing.expect(containsInsensitive("Shader Hot-Reload Complete", "HOT-reload"));
    try std.testing.expect(!containsInsensitive("RenderGraph Pass", "audio"));
}
