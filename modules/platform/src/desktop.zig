//! Desktop OS integration types (cursors, hit-testing, IME text area, native file dialogs).

const std = @import("std");

pub const CursorShape = enum(u8) {
    default = 0,
    text = 1,
    wait = 2,
    crosshair = 3,
    progress = 4,
    resize_nwse = 5,
    resize_nesw = 6,
    resize_ew = 7,
    resize_ns = 8,
    move = 9,
    not_allowed = 10,
    pointer = 11,
};

pub const HitTestRegion = enum(u8) {
    normal = 0,
    draggable = 1,
    resize_top_left = 2,
    resize_top = 3,
    resize_top_right = 4,
    resize_right = 5,
    resize_bottom_right = 6,
    resize_bottom = 7,
    resize_bottom_left = 8,
    resize_left = 9,
};

pub const HitTestCallback = *const fn (x: i32, y: i32, user_ctx: ?*anyopaque) HitTestRegion;

pub const TextInputRect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    cursor_offset: i32 = 0,
};

pub const FileDialogFilter = struct {
    name: [:0]const u8,
    /// Semicolon-separated extensions without dots, e.g. `"gscene;gprefab"`, or `"*"`.
    pattern: [:0]const u8,
};

pub const FileDialogKind = enum(u8) {
    open_file,
    save_file,
    open_folder,
};

pub const FileDialogResponse = struct {
    /// UTF-8 paths valid for the duration of the callback invocation.
    paths: []const []const u8 = &.{},
    filter_index: i32 = -1,
    cancelled: bool = false,
    failed: bool = false,
};

pub const FileDialogCallback = *const fn (response: FileDialogResponse, user_ctx: ?*anyopaque) void;
