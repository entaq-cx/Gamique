//! Project Settings & Export Modal driving offline asset cooking and shipping
//! game builds with `gamique_editor` strictly stripped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");

pub const ExportTarget = enum(u8) {
    windows_x64 = 0,
    linux_x64 = 1,
    macos_arm64 = 2,

    pub fn cliName(self: ExportTarget) []const u8 {
        return switch (self) {
            .windows_x64 => "windows",
            .linux_x64 => "linux",
            .macos_arm64 => "macos",
        };
    }

    pub fn displayName(self: ExportTarget) []const u8 {
        return switch (self) {
            .windows_x64 => "Windows (x64)",
            .linux_x64 => "Linux (x64)",
            .macos_arm64 => "macOS (ARM64)",
        };
    }
};

pub const ExportOptimize = enum(u8) {
    debug = 0,
    release_safe = 1,
    release_fast = 2,
    release_small = 3,

    pub fn cliName(self: ExportOptimize) []const u8 {
        return switch (self) {
            .debug => "debug",
            .release_safe => "safe",
            .release_fast => "fast",
            .release_small => "small",
        };
    }
};

pub const ExportConfig = struct {
    project: scene.ProjectConfig = .{},
    target: ExportTarget = .windows_x64,
    optimize: ExportOptimize = .release_fast,
    output_dir: scene.PathStr = scene.PathStr.fromSlice("dist/"),
    cook_assets: bool = true,
    pack_gpak: bool = true,
    strip_editor: bool = true,

    pub fn validateOutputDir(dir: []const u8) bool {
        if (dir.len == 0 or dir[0] == '-') return false;
        for (dir) |c| {
            if (c < 0x20 or c == 0x7F) return false;
            switch (c) {
                ';', '&', '|', '`', '$', '(', ')', '<', '>', '"', '\'' => return false,
                else => {},
            }
        }
        return true;
    }

    pub fn formatExportCommand(self: *const ExportConfig, gpa: Allocator) ![]u8 {
        const out_dir = self.output_dir.slice();
        if (!validateOutputDir(out_dir)) return error.InvalidExportPath;
        const needs_quote = std.mem.indexOfScalar(u8, out_dir, ' ') != null;
        if (needs_quote) {
            return std.fmt.allocPrint(
                gpa,
                "gamique export --target={s} --optimize={s} --out=\"{s}\"{s}{s}",
                .{
                    self.target.cliName(),
                    self.optimize.cliName(),
                    out_dir,
                    if (self.cook_assets) " --cook" else "",
                    if (self.pack_gpak) " --pak" else "",
                },
            );
        }
        return std.fmt.allocPrint(
            gpa,
            "gamique export --target={s} --optimize={s} --out={s}{s}{s}",
            .{
                self.target.cliName(),
                self.optimize.cliName(),
                out_dir,
                if (self.cook_assets) " --cook" else "",
                if (self.pack_gpak) " --pak" else "",
            },
        );
    }

    pub fn saveProjectFile(self: *const ExportConfig, gpa: Allocator, io: core.Io, path: []const u8) !void {
        const txt = try scene.serializeProjectText(gpa, self.project);
        defer gpa.free(txt);
        try core.compat.writeFileAll(io, path, txt);
    }
};

pub const ExportModalState = struct {
    open: bool = false,
    config: ExportConfig = .{},
    target_idx: usize = 0,
    opt_idx: usize = 2,
    status_buf: [128]u8 = @splat(0),
    status_len: u8 = 0,

    pub fn setStatus(self: *ExportModalState, msg: []const u8) void {
        const n = @min(msg.len, self.status_buf.len);
        self.status_buf = @splat(0);
        if (n > 0) @memcpy(self.status_buf[0..n], msg[0..n]);
        self.status_len = @intCast(n);
    }

    pub fn status(self: *const ExportModalState) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn drawModal(self: *ExportModalState, ui_ctx: *ui.UiContext, sink: ?*core.log.LogRingSink) !void {
        if (!try ui.widgets.beginModal(ui_ctx, "Export Project", &self.open, 460.0, 320.0)) return;
        defer ui.widgets.endModal(ui_ctx);

        try ui.widgets.label(ui_ctx, "Export Shipping Build (Editor Stripped)", .{ .variant = .heading });
        try ui.widgets.separator(ui_ctx, true);

        _ = try ui_ctx.beginRow(8.0);
        try ui.widgets.label(ui_ctx, "Target Platform", .{ .variant = .small, .width = .{ .fixed = 110.0 } });
        _ = try ui.widgets.dropdown(ui_ctx, "Target Platform", &.{ "Windows (x64)", "Linux (x64)", "macOS (ARM64)" }, &self.target_idx);
        self.config.target = @fromBackingInt(@as(u8, @intCast(@min(self.target_idx, 2))));
        ui_ctx.endRow();

        _ = try ui_ctx.beginRow(8.0);
        try ui.widgets.label(ui_ctx, "Optimize Mode", .{ .variant = .small, .width = .{ .fixed = 110.0 } });
        _ = try ui.widgets.dropdown(ui_ctx, "Optimize Mode", &.{ "Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall" }, &self.opt_idx);
        self.config.optimize = @fromBackingInt(@as(u8, @intCast(@min(self.opt_idx, 3))));
        ui_ctx.endRow();

        _ = try ui.widgets.checkbox(ui_ctx, "Cook Assets (.gscene -> .gbin)", &self.config.cook_assets);
        _ = try ui.widgets.checkbox(ui_ctx, "Pack .gpak Archive", &self.config.pack_gpak);
        self.config.strip_editor = true;

        var proj_buf: std.ArrayList(u8) = .empty;
        try proj_buf.appendSlice(ui_ctx.frame_arena, self.config.project.name.slice());
        _ = try ui_ctx.beginRow(8.0);
        try ui.widgets.label(ui_ctx, "Project Name", .{ .variant = .small, .width = .{ .fixed = 110.0 } });
        if (try ui.widgets.textInput(ui_ctx, "Project Name", &proj_buf, .{ .buf_gpa = ui_ctx.frame_arena })) {
            self.config.project.name = scene.NameStr.fromSlice(proj_buf.items);
        }
        ui_ctx.endRow();

        var out_buf: std.ArrayList(u8) = .empty;
        try out_buf.appendSlice(ui_ctx.frame_arena, self.config.output_dir.slice());
        _ = try ui_ctx.beginRow(8.0);
        try ui.widgets.label(ui_ctx, "Output Dir", .{ .variant = .small, .width = .{ .fixed = 110.0 } });
        if (try ui.widgets.textInput(ui_ctx, "Output Dir", &out_buf, .{ .buf_gpa = ui_ctx.frame_arena })) {
            self.config.output_dir = scene.PathStr.fromSlice(out_buf.items);
        }
        ui_ctx.endRow();

        const cmd_opt: ?[]u8 = self.config.formatExportCommand(ui_ctx.frame_arena) catch |err| blk: {
            self.setStatus(@errorName(err));
            break :blk null;
        };
        if (cmd_opt) |cmd| {
            try ui.widgets.label(ui_ctx, cmd, .{ .variant = .mono, .wrap = .word });
        }

        if (self.status_len > 0) {
            try ui.widgets.badge(ui_ctx, self.status(), ui_ctx.theme.accent_muted, null);
        }

        try ui_ctx.spacer();
        _ = try ui_ctx.beginRow(8.0);
        try ui_ctx.spacer();
        if ((try ui.widgets.button(ui_ctx, "Cancel", .{})).clicked) self.open = false;
        if ((try ui.widgets.button(ui_ctx, "Export Plan", .{ .primary = true })).clicked) {
            if (cmd_opt) |cmd| {
                self.setStatus("Export command queued for gamique_cli (M0.11)");
                if (sink) |s| s.pushFmt(.info, "export", "Queued: {s}", .{cmd});
            }
        }
        ui_ctx.endRow();
    }
};

test "ExportConfig formats deterministic CLI export command and round-trips .gproj" {
    const gpa = std.testing.allocator;
    const cfg: ExportConfig = .{
        .project = .{ .name = scene.NameStr.fromSlice("StarQuest"), .fixed_hz = 120 },
        .target = .linux_x64,
        .optimize = .release_fast,
        .output_dir = scene.PathStr.fromSlice("build/linux"),
    };
    const cmd = try cfg.formatExportCommand(gpa);
    defer gpa.free(cmd);
    try std.testing.expectEqualStrings(
        "gamique export --target=linux --optimize=fast --out=build/linux --cook --pak",
        cmd,
    );

    // Paths with spaces are quoted cleanly; shell metacharacters & leading '-' are rejected.
    var spaced_cfg = cfg;
    spaced_cfg.output_dir = scene.PathStr.fromSlice("build/my game");
    const spaced_cmd = try spaced_cfg.formatExportCommand(gpa);
    defer gpa.free(spaced_cmd);
    try std.testing.expect(std.mem.indexOf(u8, spaced_cmd, "--out=\"build/my game\"") != null);

    var bad_cfg = cfg;
    bad_cfg.output_dir = scene.PathStr.fromSlice("dist;rm -rf /");
    try std.testing.expectError(error.InvalidExportPath, bad_cfg.formatExportCommand(gpa));
    bad_cfg.output_dir = scene.PathStr.fromSlice("--bad");
    try std.testing.expectError(error.InvalidExportPath, bad_cfg.formatExportCommand(gpa));

    const proj_txt = try scene.serializeProjectText(gpa, cfg.project);
    defer gpa.free(proj_txt);
    const parsed = try scene.deserializeProjectText(proj_txt);
    try std.testing.expectEqualStrings("StarQuest", parsed.name.slice());
    try std.testing.expectEqual(@as(u32, 120), parsed.fixed_hz);
}
