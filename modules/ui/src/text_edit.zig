//! UTF-8 text editing state machine with selection, word jump, clipboard, IME preedit,
//! and bounded local undo/redo history.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("gamique_platform");

const UndoSnapshot = struct {
    bytes: []u8,
    cursor: usize,
    anchor: usize,

    fn deinit(self: *UndoSnapshot, gpa: Allocator) void {
        gpa.free(self.bytes);
    }
};

pub const TextEditState = struct {
    pub const max_undo_entries: usize = 64;

    buf: std.ArrayList(u8) = .empty,
    ime_preedit: std.ArrayList(u8) = .empty,
    ime_start: i32 = 0,
    ime_length: i32 = 0,

    cursor: usize = 0,
    anchor: usize = 0,
    preferred_x: ?f32 = null,
    blink_timer: f32 = 0.0,
    dirty: bool = false,
    submitted: bool = false,

    undo_stack: std.ArrayList(UndoSnapshot) = .empty,
    redo_stack: std.ArrayList(UndoSnapshot) = .empty,

    pub fn deinit(self: *TextEditState, gpa: Allocator) void {
        self.buf.deinit(gpa);
        self.ime_preedit.deinit(gpa);
        for (self.undo_stack.items) |*s| s.deinit(gpa);
        self.undo_stack.deinit(gpa);
        for (self.redo_stack.items) |*s| s.deinit(gpa);
        self.redo_stack.deinit(gpa);
    }

    pub inline fn slice(self: *const TextEditState) []const u8 {
        return self.buf.items;
    }

    pub inline fn hasSelection(self: *const TextEditState) bool {
        return self.cursor != self.anchor;
    }

    pub inline fn selectionRange(self: *const TextEditState) struct { start: usize, end: usize } {
        return if (self.cursor <= self.anchor)
            .{ .start = self.cursor, .end = self.anchor }
        else
            .{ .start = self.anchor, .end = self.cursor };
    }

    pub inline fn selectedSlice(self: *const TextEditState) []const u8 {
        const r = self.selectionRange();
        return self.buf.items[r.start..r.end];
    }

    pub inline fn caretVisible(self: *const TextEditState) bool {
        return @mod(self.blink_timer, 1.0) < 0.55;
    }

    pub fn setText(self: *TextEditState, gpa: Allocator, text: []const u8) !void {
        if (std.mem.eql(u8, self.buf.items, text)) return;
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(gpa, text);
        self.cursor = @min(self.cursor, self.buf.items.len);
        self.anchor = @min(self.anchor, self.buf.items.len);
        self.cursor = snapToCharBoundary(self.buf.items, self.cursor);
        self.anchor = snapToCharBoundary(self.buf.items, self.anchor);
    }

    pub fn clearUndo(self: *TextEditState, gpa: Allocator) void {
        for (self.undo_stack.items) |*s| s.deinit(gpa);
        self.undo_stack.clearRetainingCapacity();
        for (self.redo_stack.items) |*s| s.deinit(gpa);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn pushUndo(self: *TextEditState, gpa: Allocator) !void {
        for (self.redo_stack.items) |*s| s.deinit(gpa);
        self.redo_stack.clearRetainingCapacity();

        if (self.undo_stack.items.len >= max_undo_entries) {
            var oldest = self.undo_stack.orderedRemove(0);
            oldest.deinit(gpa);
        }
        const copy = try gpa.dupe(u8, self.buf.items);
        errdefer gpa.free(copy);
        try self.undo_stack.append(gpa, .{
            .bytes = copy,
            .cursor = self.cursor,
            .anchor = self.anchor,
        });
    }

    pub fn undo(self: *TextEditState, gpa: Allocator) !bool {
        if (self.undo_stack.items.len == 0) return false;
        const prev_len = self.undo_stack.items[self.undo_stack.items.len - 1].bytes.len;
        try self.buf.ensureTotalCapacity(gpa, prev_len);
        try self.redo_stack.ensureUnusedCapacity(gpa, 1);

        const current_copy = try gpa.dupe(u8, self.buf.items);
        self.redo_stack.appendAssumeCapacity(.{
            .bytes = current_copy,
            .cursor = self.cursor,
            .anchor = self.anchor,
        });

        var prev = self.undo_stack.pop().?;
        defer prev.deinit(gpa);
        self.buf.clearRetainingCapacity();
        self.buf.appendSliceAssumeCapacity(prev.bytes);
        self.cursor = prev.cursor;
        self.anchor = prev.anchor;
        self.blink_timer = 0.0;
        self.dirty = true;
        return true;
    }

    pub fn redo(self: *TextEditState, gpa: Allocator) !bool {
        if (self.redo_stack.items.len == 0) return false;
        const next_len = self.redo_stack.items[self.redo_stack.items.len - 1].bytes.len;
        try self.buf.ensureTotalCapacity(gpa, next_len);
        try self.undo_stack.ensureUnusedCapacity(gpa, 1);

        const current_copy = try gpa.dupe(u8, self.buf.items);
        self.undo_stack.appendAssumeCapacity(.{
            .bytes = current_copy,
            .cursor = self.cursor,
            .anchor = self.anchor,
        });

        var next = self.redo_stack.pop().?;
        defer next.deinit(gpa);
        self.buf.clearRetainingCapacity();
        self.buf.appendSliceAssumeCapacity(next.bytes);
        self.cursor = next.cursor;
        self.anchor = next.anchor;
        self.blink_timer = 0.0;
        self.dirty = true;
        return true;
    }

    pub fn selectAll(self: *TextEditState) void {
        self.anchor = 0;
        self.cursor = self.buf.items.len;
        self.blink_timer = 0.0;
    }

    pub fn selectWordAt(self: *TextEditState, pos: usize) void {
        const clamped = snapToCharBoundary(self.buf.items, @min(pos, self.buf.items.len));
        self.anchor = prevWordBoundary(self.buf.items, clamped);
        self.cursor = nextWordBoundary(self.buf.items, clamped);
        self.blink_timer = 0.0;
    }

    pub fn selectLineAt(self: *TextEditState, pos: usize) void {
        const clamped = snapToCharBoundary(self.buf.items, @min(pos, self.buf.items.len));
        self.anchor = lineStart(self.buf.items, clamped);
        self.cursor = lineEnd(self.buf.items, clamped);
        self.blink_timer = 0.0;
    }

    fn deleteSelectionInternal(self: *TextEditState) void {
        if (!self.hasSelection()) return;
        const r = self.selectionRange();
        const tail_len = self.buf.items.len - r.end;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf.items[r.start .. r.start + tail_len], self.buf.items[r.end..]);
        }
        self.buf.items.len -= (r.end - r.start);
        self.cursor = r.start;
        self.anchor = r.start;
        self.dirty = true;
    }

    pub fn insertText(self: *TextEditState, gpa: Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        try self.pushUndo(gpa);
        self.deleteSelectionInternal();
        try self.buf.insertSlice(gpa, self.cursor, text);
        self.cursor += text.len;
        self.anchor = self.cursor;
        self.preferred_x = null;
        self.blink_timer = 0.0;
        self.dirty = true;
    }

    pub fn backspace(self: *TextEditState, gpa: Allocator, by_word: bool) !void {
        if (self.hasSelection()) {
            try self.pushUndo(gpa);
            self.deleteSelectionInternal();
            self.blink_timer = 0.0;
            return;
        }
        if (self.cursor == 0) return;
        try self.pushUndo(gpa);
        const start = if (by_word) prevWordBoundary(self.buf.items, self.cursor) else prevCharBoundary(self.buf.items, self.cursor);
        const tail_len = self.buf.items.len - self.cursor;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf.items[start .. start + tail_len], self.buf.items[self.cursor..]);
        }
        self.buf.items.len -= (self.cursor - start);
        self.cursor = start;
        self.anchor = start;
        self.preferred_x = null;
        self.blink_timer = 0.0;
        self.dirty = true;
    }

    pub fn deleteForward(self: *TextEditState, gpa: Allocator, by_word: bool) !void {
        if (self.hasSelection()) {
            try self.pushUndo(gpa);
            self.deleteSelectionInternal();
            self.blink_timer = 0.0;
            return;
        }
        if (self.cursor >= self.buf.items.len) return;
        try self.pushUndo(gpa);
        const end = if (by_word) nextWordBoundary(self.buf.items, self.cursor) else nextCharBoundary(self.buf.items, self.cursor);
        const tail_len = self.buf.items.len - end;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf.items[self.cursor .. self.cursor + tail_len], self.buf.items[end..]);
        }
        self.buf.items.len -= (end - self.cursor);
        self.preferred_x = null;
        self.blink_timer = 0.0;
        self.dirty = true;
    }

    pub fn moveLeft(self: *TextEditState, by_word: bool, keep_selection: bool) void {
        if (!keep_selection and self.hasSelection() and !by_word) {
            const r = self.selectionRange();
            self.cursor = r.start;
            self.anchor = r.start;
        } else {
            self.cursor = if (by_word) prevWordBoundary(self.buf.items, self.cursor) else prevCharBoundary(self.buf.items, self.cursor);
            if (!keep_selection) self.anchor = self.cursor;
        }
        self.preferred_x = null;
        self.blink_timer = 0.0;
    }

    pub fn moveRight(self: *TextEditState, by_word: bool, keep_selection: bool) void {
        if (!keep_selection and self.hasSelection() and !by_word) {
            const r = self.selectionRange();
            self.cursor = r.end;
            self.anchor = r.end;
        } else {
            self.cursor = if (by_word) nextWordBoundary(self.buf.items, self.cursor) else nextCharBoundary(self.buf.items, self.cursor);
            if (!keep_selection) self.anchor = self.cursor;
        }
        self.preferred_x = null;
        self.blink_timer = 0.0;
    }

    pub fn moveHome(self: *TextEditState, keep_selection: bool) void {
        self.cursor = lineStart(self.buf.items, self.cursor);
        if (!keep_selection) self.anchor = self.cursor;
        self.preferred_x = null;
        self.blink_timer = 0.0;
    }

    pub fn moveEnd(self: *TextEditState, keep_selection: bool) void {
        self.cursor = lineEnd(self.buf.items, self.cursor);
        if (!keep_selection) self.anchor = self.cursor;
        self.preferred_x = null;
        self.blink_timer = 0.0;
    }

    pub fn moveVertical(self: *TextEditState, delta_lines: i32, keep_selection: bool) void {
        const s = self.buf.items;
        const cur_ls = lineStart(s, self.cursor);
        const col = self.preferred_x orelse @as(f32, @floatFromInt(countCodepoints(s[cur_ls..self.cursor])));
        self.preferred_x = col;
        const target_col: usize = @intFromFloat(@max(col, 0.0));

        var ls = cur_ls;
        if (delta_lines < 0) {
            var remaining = -delta_lines;
            while (remaining > 0 and ls > 0) : (remaining -= 1) {
                ls = lineStart(s, ls - 1);
            }
        } else {
            var remaining = delta_lines;
            while (remaining > 0) : (remaining -= 1) {
                const le = lineEnd(s, ls);
                if (le >= s.len) break;
                ls = le + 1;
            }
        }
        const target_le = lineEnd(s, ls);
        var idx = ls;
        var c: usize = 0;
        while (idx < target_le and c < target_col) : (c += 1) {
            idx = nextCharBoundary(s, idx);
        }
        self.cursor = idx;
        if (!keep_selection) self.anchor = self.cursor;
        self.blink_timer = 0.0;
    }

    pub fn copyToClipboard(self: *const TextEditState, gpa: Allocator, window: *platform.Window) !void {
        if (!self.hasSelection()) return;
        const sel = self.selectedSlice();
        const z = try gpa.dupeSentinel(u8, sel, 0);
        defer gpa.free(z);
        _ = window.setClipboardText(z);
    }

    pub fn cutToClipboard(self: *TextEditState, gpa: Allocator, window: *platform.Window) !void {
        if (!self.hasSelection()) return;
        try self.copyToClipboard(gpa, window);
        try self.pushUndo(gpa);
        self.deleteSelectionInternal();
        self.blink_timer = 0.0;
    }

    pub fn pasteFromClipboard(self: *TextEditState, gpa: Allocator, window: *platform.Window, multiline: bool) !void {
        const clip = (try window.getClipboardText(gpa)) orelse return;
        defer gpa.free(clip);
        if (multiline) {
            try self.insertText(gpa, clip);
        } else {
            var filtered = try std.ArrayList(u8).initCapacity(gpa, clip.len);
            defer filtered.deinit(gpa);
            for (clip) |b| {
                if (b != '\n' and b != '\r') filtered.appendAssumeCapacity(b);
            }
            if (filtered.items.len > 0) try self.insertText(gpa, filtered.items);
        }
    }

    pub fn processInput(
        self: *TextEditState,
        gpa: Allocator,
        input: *const platform.InputState,
        window: *platform.Window,
        multiline: bool,
        dt: f32,
    ) !bool {
        self.blink_timer += @max(dt, 0.0);
        self.dirty = false;
        self.submitted = false;

        const ctrl = input.isKeyDown(.lctrl) or input.isKeyDown(.rctrl) or
            input.isKeyDown(.lsuper) or input.isKeyDown(.rsuper);
        const shift = input.isKeyDown(.lshift) or input.isKeyDown(.rshift);

        // Update IME preedit composition state
        if (input.text_editing_updated) {
            self.ime_preedit.clearRetainingCapacity();
            if (input.text_editing) |ed| {
                try self.ime_preedit.appendSlice(gpa, ed.slice());
                self.ime_start = ed.start;
                self.ime_length = ed.length;
            } else {
                self.ime_start = 0;
                self.ime_length = 0;
            }
        }

        // Handle committed UTF-8 text input events
        for (input.textInputSlice()) |ev| {
            const raw = ev.slice();
            if (raw.len == 0) continue;
            self.ime_preedit.clearRetainingCapacity();
            if (multiline) {
                try self.insertText(gpa, raw);
            } else {
                var filtered = try std.ArrayList(u8).initCapacity(gpa, raw.len);
                defer filtered.deinit(gpa);
                for (raw) |b| {
                    if (b != '\n' and b != '\r') filtered.appendAssumeCapacity(b);
                }
                if (filtered.items.len > 0) try self.insertText(gpa, filtered.items);
            }
        }

        // Navigation & editing shortcuts
        if (ctrl and input.isKeyJustPressed(.a)) self.selectAll();
        if (ctrl and input.isKeyJustPressed(.c)) try self.copyToClipboard(gpa, window);
        if (ctrl and input.isKeyJustPressed(.x)) try self.cutToClipboard(gpa, window);
        if (ctrl and input.isKeyJustPressed(.v)) try self.pasteFromClipboard(gpa, window, multiline);
        if (ctrl and input.isKeyJustPressed(.z)) {
            if (shift) {
                _ = try self.redo(gpa);
            } else {
                _ = try self.undo(gpa);
            }
        }
        if (ctrl and input.isKeyJustPressed(.y)) {
            _ = try self.redo(gpa);
        }

        if (input.isKeyJustPressed(.left)) self.moveLeft(ctrl, shift);
        if (input.isKeyJustPressed(.right)) self.moveRight(ctrl, shift);
        if (input.isKeyJustPressed(.home)) self.moveHome(shift);
        if (input.isKeyJustPressed(.end)) self.moveEnd(shift);
        if (multiline and input.isKeyJustPressed(.up)) self.moveVertical(-1, shift);
        if (multiline and input.isKeyJustPressed(.down)) self.moveVertical(1, shift);

        if (input.isKeyJustPressed(.backspace)) try self.backspace(gpa, ctrl);
        if (input.isKeyJustPressed(.delete)) try self.deleteForward(gpa, ctrl);

        if (input.isKeyJustPressed(.enter) or input.isKeyJustPressed(.kp_enter)) {
            if (multiline) {
                try self.insertText(gpa, "\n");
            } else {
                self.submitted = true;
            }
        }

        return self.dirty;
    }
};

pub fn snapToCharBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    var i = pos;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn prevCharBoundary(s: []const u8, pos: usize) usize {
    if (pos == 0 or s.len == 0) return 0;
    var i = @min(pos, s.len) - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn nextCharBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const len = std.unicode.utf8ByteSequenceLength(s[pos]) catch return @min(pos + 1, s.len);
    return @min(pos + len, s.len);
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

pub fn prevWordBoundary(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i > 0 and !isWordByte(s[i - 1])) : (i = prevCharBoundary(s, i)) {}
    while (i > 0 and isWordByte(s[i - 1])) : (i = prevCharBoundary(s, i)) {}
    return i;
}

pub fn nextWordBoundary(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i < s.len and isWordByte(s[i])) : (i = nextCharBoundary(s, i)) {}
    while (i < s.len and !isWordByte(s[i])) : (i = nextCharBoundary(s, i)) {}
    return i;
}

pub fn lineStart(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i > 0 and s[i - 1] != '\n') : (i -= 1) {}
    return i;
}

pub fn lineEnd(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    while (i < s.len and s[i] != '\n') : (i += 1) {}
    return i;
}

fn countCodepoints(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (count += 1) {
        i = nextCharBoundary(s, i);
    }
    return count;
}

test "TextEditState handles UTF-8 editing, word jump, selection, clipboard, IME, and undo/redo" {
    const gpa = std.testing.allocator;
    var edit: TextEditState = .{};
    defer edit.deinit(gpa);

    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    // Multi-byte UTF-8 insertion and cursor stepping
    try edit.insertText(gpa, "Hello 世界!");
    try std.testing.expectEqualStrings("Hello 世界!", edit.slice());
    edit.moveLeft(false, false); // before '!'
    edit.moveLeft(false, true); // select '界'
    try std.testing.expectEqualStrings("界", edit.selectedSlice());

    // Clipboard copy/cut/paste
    try edit.copyToClipboard(gpa, &win);
    try edit.insertText(gpa, "Zig");
    try std.testing.expectEqualStrings("Hello 世Zig!", edit.slice());

    // Undo / Redo
    try std.testing.expect(try edit.undo(gpa));
    try std.testing.expectEqualStrings("Hello 世界!", edit.slice());
    try std.testing.expect(try edit.redo(gpa));
    try std.testing.expectEqualStrings("Hello 世Zig!", edit.slice());

    // Paste copied UTF-8 rune
    try edit.pasteFromClipboard(gpa, &win, false);
    try std.testing.expectEqualStrings("Hello 世Zig界!", edit.slice());

    // Word jump deletion
    edit.moveEnd(false);
    try edit.backspace(gpa, true);
    try std.testing.expectEqualStrings("Hello ", edit.slice());

    // processInput with IME preedit and Enter submit
    var inp: platform.InputState = .{};
    inp.beginFrame();
    inp.onTextEditing("ni", 0, 2);
    _ = try edit.processInput(gpa, &inp, &win, false, 0.016);
    try std.testing.expectEqualStrings("ni", edit.ime_preedit.items);

    inp.beginFrame();
    inp.onTextInput("你");
    inp.onKeyEvent(@backingInt(platform.Key.enter), true);
    const changed = try edit.processInput(gpa, &inp, &win, false, 0.016);
    try std.testing.expect(changed);
    try std.testing.expect(edit.submitted);
    try std.testing.expectEqualStrings("Hello 你", edit.slice());
    try std.testing.expectEqual(@as(usize, 0), edit.ime_preedit.items.len);
}

test "snapToCharBoundary and prevCharBoundary handle empty, end, past-end, and UTF-8 indices" {
    // Empty slice
    try std.testing.expectEqual(@as(usize, 0), snapToCharBoundary("", 0));
    try std.testing.expectEqual(@as(usize, 0), snapToCharBoundary("", 5));
    try std.testing.expectEqual(@as(usize, 0), prevCharBoundary("", 0));
    try std.testing.expectEqual(@as(usize, 0), prevCharBoundary("", 5));

    // Multi-byte UTF-8: "世界" is 6 bytes (0..3 and 3..6)
    const s = "世界";
    try std.testing.expectEqual(@as(usize, 0), snapToCharBoundary(s, 0));
    try std.testing.expectEqual(@as(usize, 0), snapToCharBoundary(s, 1));
    try std.testing.expectEqual(@as(usize, 0), snapToCharBoundary(s, 2));
    try std.testing.expectEqual(@as(usize, 3), snapToCharBoundary(s, 3));
    try std.testing.expectEqual(@as(usize, 3), snapToCharBoundary(s, 4));
    try std.testing.expectEqual(@as(usize, 3), snapToCharBoundary(s, 5));
    try std.testing.expectEqual(@as(usize, 6), snapToCharBoundary(s, s.len));
    try std.testing.expectEqual(@as(usize, 6), snapToCharBoundary(s, s.len + 10));

    try std.testing.expectEqual(@as(usize, 0), prevCharBoundary(s, 0));
    try std.testing.expectEqual(@as(usize, 0), prevCharBoundary(s, 1));
    try std.testing.expectEqual(@as(usize, 0), prevCharBoundary(s, 3));
    try std.testing.expectEqual(@as(usize, 3), prevCharBoundary(s, 4));
    try std.testing.expectEqual(@as(usize, 3), prevCharBoundary(s, s.len));
    try std.testing.expectEqual(@as(usize, 3), prevCharBoundary(s, s.len + 10));
}
