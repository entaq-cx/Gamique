//! 4-Stage Linear Flexbox & Constraint Layout Solver.
//!
//! Runs in O(N) time (plus bounded water-filling iterations for clamped `.grow` children)
//! using a flat topological index array allocated from `FrameArena` with zero recursion:
//!   1. Pass 1 — Fit Widths (Bottom-Up Post-Order)
//!   2. Pass 2 — Grow/Percent Widths & Text Wrapping (Top-Down Pre-Order)
//!   3. Pass 3 — Fit Heights (Bottom-Up Post-Order)
//!   4. Pass 4 — Grow/Percent Heights, Positioning, Scrolling & Scissor Clipping (Top-Down Pre-Order)

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const style_mod = @import("style.zig");
const font_mod = @import("font.zig");

const UiBox = style_mod.UiBox;
const BoxIdx = style_mod.BoxIdx;
const null_box = style_mod.null_box;
const UiId = style_mod.UiId;
const WrappedLineSpan = style_mod.WrappedLineSpan;

pub const ScrollLookup = struct {
    ctx: ?*anyopaque = null,
    get_fn: *const fn (ctx: ?*anyopaque, id: UiId) math.Vec2,
    clamp_fn: ?*const fn (ctx: ?*anyopaque, id: UiId, clamped: math.Vec2, max_scroll: math.Vec2) void = null,
};

fn defaultGetScroll(_: ?*anyopaque, _: UiId) math.Vec2 {
    return math.Vec2.zero;
}

pub const empty_scroll_lookup: ScrollLookup = .{
    .ctx = null,
    .get_fn = defaultGetScroll,
};

fn buildPreOrder(arena: Allocator, boxes: []const UiBox, root: BoxIdx) ![]BoxIdx {
    var order: std.ArrayList(BoxIdx) = .empty;
    var stack: std.ArrayList(BoxIdx) = .empty;
    try order.ensureTotalCapacity(arena, boxes.len);
    try stack.ensureTotalCapacity(arena, @min(boxes.len, 64));

    if (root == null_box or root >= boxes.len) return order.items;
    try stack.append(arena, root);

    while (stack.pop()) |idx| {
        try order.append(arena, idx);
        // Push children in reverse so first_child is popped first
        var child = boxes[idx].last_child;
        while (child != null_box) {
            try stack.append(arena, child);
            child = boxes[child].prev_sibling;
        }
    }
    return order.items;
}

fn clampGrow(val: f32, min_v: f32, max_v: f32) f32 {
    const lo: f32 = if (std.math.isFinite(min_v)) @max(min_v, 0.0) else 0.0;
    const hi: f32 = if (std.math.isNan(max_v)) std.math.inf(f32) else @max(lo, max_v);
    const v: f32 = if (std.math.isFinite(val)) val else lo;
    return std.math.clamp(v, lo, hi);
}

fn clampSize(val: f32, spec: style_mod.SizeSpec) f32 {
    return clampGrow(val, spec.minSize(), spec.maxSize());
}

fn intrinsicLeafWidth(box: *const UiBox, fonts: ?*const font_mod.FontSystem) f32 {
    if (box.natural_size.x > 0.0) {
        return box.natural_size.x;
    }
    var w: f32 = 0.0;
    if (box.flags.draw_icon and box.icon != .none) {
        w += box.icon_size;
    }
    if (box.flags.draw_text and box.text.text.len > 0) {
        if (box.flags.draw_icon and box.icon != .none) w += box.layout.gap;
        var max_lw: f32 = 0.0;
        var lines = std.mem.splitScalar(u8, box.text.text, '\n');
        while (lines.next()) |line| {
            const lw = if (fonts) |fs|
                fs.measureSingleLine(line, @intFromEnum(box.text.font_slot), box.text.font_size, box.text.use_msdf)
            else
                @as(f32, @floatFromInt(line.len)) * box.text.font_size * 0.56;
            if (lw > max_lw) max_lw = lw;
        }
        w += max_lw;
    }
    return w;
}

fn distributeFlexSpace(
    arena: Allocator,
    boxes: []UiBox,
    parent_idx: BoxIdx,
    comptime is_width: bool,
    available_inner: f32,
) !void {
    const parent = &boxes[parent_idx];
    const dir = parent.layout.direction;
    const is_main_axis = (is_width and dir == .row) or (!is_width and dir == .column);

    if (!is_main_axis) {
        // Cross axis: resolve .percent and .grow against parent inner size
        var child = parent.first_child;
        while (child != null_box) : (child = boxes[child].next_sibling) {
            const cb = &boxes[child];
            if (cb.layout.position_mode != .flow) continue;
            const spec = if (is_width) cb.layout.width else cb.layout.height;
            const margin = if (is_width) cb.layout.margin.horizontal() else cb.layout.margin.vertical();
            const avail = @max(0.0, available_inner - margin);
            switch (spec) {
                .percent => |pct| {
                    const sz = @max(0.0, avail * pct);
                    if (is_width) cb.computed_size.x = sz else cb.computed_size.y = sz;
                },
                .grow => |g| {
                    const sz = clampGrow(avail, g.min, g.max);
                    if (is_width) cb.computed_size.x = sz else cb.computed_size.y = sz;
                },
                else => {
                    if (parent.layout.cross_align == .stretch and spec == .fit_content) {
                        const sz = clampSize(avail, spec);
                        if (is_width) cb.computed_size.x = sz else cb.computed_size.y = sz;
                    }
                },
            }
        }
        return;
    }

    // Main axis: first resolve .percent children and tally fixed/fit usage + .grow candidates
    var flow_count: u32 = 0;
    var used: f32 = 0.0;
    var grow_indices: std.ArrayList(BoxIdx) = .empty;
    var grow_frozen: std.ArrayList(bool) = .empty;

    var child = parent.first_child;
    while (child != null_box) : (child = boxes[child].next_sibling) {
        const cb = &boxes[child];
        if (cb.layout.position_mode != .flow) continue;
        flow_count += 1;
        const spec = if (is_width) cb.layout.width else cb.layout.height;
        const margin = if (is_width) cb.layout.margin.horizontal() else cb.layout.margin.vertical();
        used += margin;

        switch (spec) {
            .percent => |pct| {
                const sz = @max(0.0, (available_inner - margin) * pct);
                if (is_width) cb.computed_size.x = sz else cb.computed_size.y = sz;
                used += sz;
            },
            .grow => |g| {
                const gmin = if (std.math.isFinite(g.min)) @max(g.min, 0.0) else 0.0;
                if (is_width) cb.computed_size.x = gmin else cb.computed_size.y = gmin;
                used += gmin;
                try grow_indices.append(arena, child);
                try grow_frozen.append(arena, false);
            },
            else => {
                used += if (is_width) cb.computed_size.x else cb.computed_size.y;
            },
        }
    }

    if (flow_count > 1) {
        used += @as(f32, @floatFromInt(flow_count - 1)) * parent.layout.gap;
    }

    if (grow_indices.items.len == 0) return;

    // Water-filling distribution loop (bounded by number of grow children)
    var remaining = available_inner - used;
    if (remaining <= 0.0) return;

    var iter: usize = 0;
    while (iter < grow_indices.items.len and remaining > 0.01) : (iter += 1) {
        var total_weight: f32 = 0.0;
        for (grow_indices.items, 0..) |ci, k| {
            if (grow_frozen.items[k]) continue;
            const g = (if (is_width) boxes[ci].layout.width else boxes[ci].layout.height).grow;
            const w = if (std.math.isFinite(g.weight)) @max(g.weight, 0.001) else 0.001;
            total_weight += w;
        }
        if (total_weight <= 0.0) break;

        var any_clamped = false;
        for (grow_indices.items, 0..) |ci, k| {
            if (grow_frozen.items[k]) continue;
            const cb = &boxes[ci];
            const g = (if (is_width) cb.layout.width else cb.layout.height).grow;
            const w = if (std.math.isFinite(g.weight)) @max(g.weight, 0.001) else 0.001;
            const share = remaining * (w / total_weight);
            const cur = if (is_width) cb.computed_size.x else cb.computed_size.y;
            const proposed = cur + share;
            const gmin = if (std.math.isFinite(g.min)) @max(g.min, 0.0) else 0.0;
            const max_sz = if (std.math.isFinite(g.max)) @max(gmin, g.max) else std.math.inf(f32);
            if (proposed >= max_sz) {
                const delta = @max(0.0, max_sz - cur);
                if (is_width) cb.computed_size.x = max_sz else cb.computed_size.y = max_sz;
                grow_frozen.items[k] = true;
                remaining -= delta;
                any_clamped = true;
                break; // Recompute remaining shares over unfrozen items
            }
        }
        if (!any_clamped) {
            for (grow_indices.items, 0..) |ci, k| {
                if (grow_frozen.items[k]) continue;
                const cb = &boxes[ci];
                const g = (if (is_width) cb.layout.width else cb.layout.height).grow;
                const w = if (std.math.isFinite(g.weight)) @max(g.weight, 0.001) else 0.001;
                const share = remaining * (w / total_weight);
                if (is_width) cb.computed_size.x += share else cb.computed_size.y += share;
            }
            break;
        }
    }
}

pub fn solveLayout(
    arena: Allocator,
    boxes: []UiBox,
    root_idx: BoxIdx,
    viewport_w: f32,
    viewport_h: f32,
    pixel_scale_x: f32,
    pixel_scale_y: f32,
    fonts: ?*const font_mod.FontSystem,
    wrapped_lines_out: *std.ArrayList(WrappedLineSpan),
    scroll_lookup: ScrollLookup,
) !void {
    if (boxes.len == 0 or root_idx == null_box or root_idx >= boxes.len) return;
    _ = pixel_scale_x;
    _ = pixel_scale_y;

    const order = try buildPreOrder(arena, boxes, root_idx);

    // -----------------------------------------------------------------------
    // Pass 1: Fit Widths (Bottom-Up Post-Order)
    // -----------------------------------------------------------------------
    var rev = order.len;
    while (rev > 0) {
        rev -= 1;
        const idx = order[rev];
        const b = &boxes[idx];
        const pad_x = b.layout.padding.horizontal();

        switch (b.layout.width) {
            .fixed => |fw| {
                b.computed_size.x = @max(fw, 0.0);
                continue;
            },
            .percent => |pct| {
                if (idx == root_idx) {
                    b.computed_size.x = @max(0.0, viewport_w * pct);
                } else {
                    b.computed_size.x = 0.0;
                }
                continue;
            },
            .grow => |g| {
                b.computed_size.x = if (idx == root_idx)
                    clampGrow(viewport_w, g.min, g.max)
                else
                    if (std.math.isFinite(g.min)) @max(g.min, 0.0) else 0.0;
                continue;
            },
            .fit_content => {},
        }

        if (b.first_child == null_box) {
            const inner = intrinsicLeafWidth(b, fonts);
            b.computed_size.x = clampSize(inner + pad_x, b.layout.width);
        } else {
            var content_w: f32 = 0.0;
            var flow_count: u32 = 0;
            var child = b.first_child;
            while (child != null_box) : (child = boxes[child].next_sibling) {
                const cb = &boxes[child];
                if (cb.layout.position_mode != .flow) continue;
                const cw = cb.computed_size.x + cb.layout.margin.horizontal();
                if (b.layout.direction == .row) {
                    content_w += cw;
                } else {
                    content_w = @max(content_w, cw);
                }
                flow_count += 1;
            }
            if (b.layout.direction == .row and flow_count > 1) {
                content_w += @as(f32, @floatFromInt(flow_count - 1)) * b.layout.gap;
            }
            b.computed_size.x = clampSize(content_w + pad_x, b.layout.width);
        }
    }

    // Clamp root width to viewport if root is fit_content/grow
    if (boxes[root_idx].layout.width == .grow) {
        boxes[root_idx].computed_size.x = viewport_w;
    }

    // -----------------------------------------------------------------------
    // Pass 2: Grow / Percent Widths & Multi-Line Text Wrapping (Top-Down Pre-Order)
    // -----------------------------------------------------------------------
    for (order) |idx| {
        const b = &boxes[idx];
        const inner_w = @max(0.0, b.computed_size.x - b.layout.padding.horizontal());

        if (b.first_child != null_box) {
            try distributeFlexSpace(arena, boxes, idx, true, inner_w);
            // Also size overlay_root & absolute_parent children using percent/fixed
            var child = b.first_child;
            while (child != null_box) : (child = boxes[child].next_sibling) {
                const cb = &boxes[child];
                if (cb.layout.position_mode == .overlay_root) {
                    switch (cb.layout.width) {
                        .percent => |pct| cb.computed_size.x = @max(0.0, viewport_w * pct),
                        .grow => |g| cb.computed_size.x = clampGrow(viewport_w, g.min, g.max),
                        else => {},
                    }
                } else if (cb.layout.position_mode == .absolute_parent) {
                    switch (cb.layout.width) {
                        .percent => |pct| cb.computed_size.x = @max(0.0, b.computed_size.x * pct),
                        .grow => |g| cb.computed_size.x = clampGrow(b.computed_size.x, g.min, g.max),
                        else => {},
                    }
                }
            }
        }

        // Perform word-wrapping (or explicit newline splitting when wrap == .none) against finalized inner width
        const has_newline = b.flags.draw_text and b.text.text.len > 0 and (std.mem.indexOfScalar(u8, b.text.text, '\n') != null);
        if (b.flags.draw_text and b.text.text.len > 0 and (b.text.wrap == .word or has_newline)) {
            const start: u32 = @intCast(wrapped_lines_out.items.len);
            const wrap_w: f32 = if (b.text.wrap == .word) inner_w else 0.0;
            if (fonts) |fs| {
                var tmp_lines: std.ArrayList(font_mod.FontSystem.WrappedLine) = .empty;
                const count = try fs.wrapText(
                    arena,
                    b.text.text,
                    @intFromEnum(b.text.font_slot),
                    b.text.font_size,
                    wrap_w,
                    b.text.use_msdf,
                    &tmp_lines,
                );
                for (tmp_lines.items) |wl| {
                    try wrapped_lines_out.append(arena, .{
                        .start = wl.start,
                        .end = wl.end,
                        .width = wl.width,
                    });
                }
                b.wrapped_line_start = start;
                b.wrapped_line_count = count;
            } else {
                var ls: usize = 0;
                var line_count: u32 = 0;
                while (ls <= b.text.text.len) {
                    const nl = std.mem.indexOfScalarPos(u8, b.text.text, ls, '\n') orelse b.text.text.len;
                    try wrapped_lines_out.append(arena, .{
                        .start = @intCast(ls),
                        .end = @intCast(nl),
                        .width = inner_w,
                    });
                    line_count += 1;
                    if (nl >= b.text.text.len) break;
                    ls = nl + 1;
                }
                b.wrapped_line_start = start;
                b.wrapped_line_count = line_count;
            }
        } else {
            b.wrapped_line_start = 0;
            b.wrapped_line_count = 0;
        }
    }

    // -----------------------------------------------------------------------
    // Pass 3: Fit Heights (Bottom-Up Post-Order)
    // -----------------------------------------------------------------------
    rev = order.len;
    while (rev > 0) {
        rev -= 1;
        const idx = order[rev];
        const b = &boxes[idx];
        const pad_y = b.layout.padding.vertical();

        switch (b.layout.height) {
            .fixed => |fh| {
                b.computed_size.y = @max(fh, 0.0);
                continue;
            },
            .percent => |pct| {
                b.computed_size.y = if (idx == root_idx) @max(0.0, viewport_h * pct) else 0.0;
                continue;
            },
            .grow => |g| {
                b.computed_size.y = if (idx == root_idx)
                    clampGrow(viewport_h, g.min, g.max)
                else
                    if (std.math.isFinite(g.min)) @max(g.min, 0.0) else 0.0;
                continue;
            },
            .fit_content => {},
        }

        if (b.first_child == null_box) {
            var inner_h: f32 = b.natural_size.y;
            if (inner_h <= 0.0) {
                if (b.flags.draw_text and b.text.text.len > 0) {
                    const line_h = b.text.font_size * b.text.line_height_scale;
                    const lines: f32 = if (b.wrapped_line_count > 0)
                        @floatFromInt(b.wrapped_line_count)
                    else
                        @floatFromInt(std.mem.count(u8, b.text.text, "\n") + 1);
                    inner_h = lines * line_h;
                }
                if (b.flags.draw_icon and b.icon != .none) {
                    inner_h = @max(inner_h, b.icon_size);
                }
            }
            b.computed_size.y = clampSize(inner_h + pad_y, b.layout.height);
        } else {
            var content_h: f32 = 0.0;
            var flow_count: u32 = 0;
            var child = b.first_child;
            while (child != null_box) : (child = boxes[child].next_sibling) {
                const cb = &boxes[child];
                if (cb.layout.position_mode != .flow) continue;
                const ch = cb.computed_size.y + cb.layout.margin.vertical();
                if (b.layout.direction == .column) {
                    content_h += ch;
                } else {
                    content_h = @max(content_h, ch);
                }
                flow_count += 1;
            }
            if (b.layout.direction == .column and flow_count > 1) {
                content_h += @as(f32, @floatFromInt(flow_count - 1)) * b.layout.gap;
            }
            b.computed_size.y = clampSize(content_h + pad_y, b.layout.height);
        }
    }

    if (boxes[root_idx].layout.height == .grow) {
        boxes[root_idx].computed_size.y = viewport_h;
    }

    // -----------------------------------------------------------------------
    // Pass 4: Grow/Percent Heights, Positioning, Scrolling & Scissor Clipping
    // -----------------------------------------------------------------------
    const vp_rect = math.Rect.init(0, 0, viewport_w, viewport_h);
    boxes[root_idx].rect = math.Rect.init(0, 0, boxes[root_idx].computed_size.x, boxes[root_idx].computed_size.y);
    boxes[root_idx].clip_rect = vp_rect;
    boxes[root_idx].effective_z = boxes[root_idx].layout.z_layer;

    for (order) |idx| {
        const b = &boxes[idx];
        const inner_w = @max(0.0, b.computed_size.x - b.layout.padding.horizontal());
        const inner_h = @max(0.0, b.computed_size.y - b.layout.padding.vertical());

        const clips_self = b.flags.clip_children or b.layout.overflow_x != .visible or b.layout.overflow_y != .visible;
        if (clips_self) {
            b.clip_rect = style_mod.intersectRect(b.clip_rect, b.rect);
        }

        if (b.first_child != null_box) {
            try distributeFlexSpace(arena, boxes, idx, false, inner_h);

            // Compute total flow content size for main_align + scroll clamping
            var total_flow_w: f32 = 0.0;
            var total_flow_h: f32 = 0.0;
            var flow_count: u32 = 0;

            var child = b.first_child;
            while (child != null_box) : (child = boxes[child].next_sibling) {
                const cb = &boxes[child];
                if (cb.layout.position_mode == .overlay_root) {
                    switch (cb.layout.height) {
                        .percent => |pct| cb.computed_size.y = @max(0.0, viewport_h * pct),
                        .grow => |g| cb.computed_size.y = clampGrow(viewport_h, g.min, g.max),
                        else => {},
                    }
                    continue;
                } else if (cb.layout.position_mode == .absolute_parent) {
                    switch (cb.layout.height) {
                        .percent => |pct| cb.computed_size.y = @max(0.0, b.computed_size.y * pct),
                        .grow => |g| cb.computed_size.y = clampGrow(b.computed_size.y, g.min, g.max),
                        else => {},
                    }
                    continue;
                }
                flow_count += 1;
                const cw = cb.computed_size.x + cb.layout.margin.horizontal();
                const ch = cb.computed_size.y + cb.layout.margin.vertical();
                if (b.layout.direction == .row) {
                    total_flow_w += cw;
                    total_flow_h = @max(total_flow_h, ch);
                } else {
                    total_flow_w = @max(total_flow_w, cw);
                    total_flow_h += ch;
                }
            }
            if (flow_count > 1) {
                const gap_total = @as(f32, @floatFromInt(flow_count - 1)) * b.layout.gap;
                if (b.layout.direction == .row) total_flow_w += gap_total else total_flow_h += gap_total;
            }
            b.content_size = math.Vec2.init(total_flow_w, total_flow_h);

            // Resolve & clamp scroll offset
            const max_scroll_x = @max(0.0, total_flow_w - inner_w);
            const max_scroll_y = @max(0.0, total_flow_h - inner_h);
            var scroll = if (b.layout.overflow_x == .scroll or b.layout.overflow_y == .scroll)
                scroll_lookup.get_fn(scroll_lookup.ctx, b.id)
            else
                math.Vec2.zero;
            scroll.x = if (b.layout.overflow_x == .scroll) std.math.clamp(scroll.x, 0.0, max_scroll_x) else 0.0;
            scroll.y = if (b.layout.overflow_y == .scroll) std.math.clamp(scroll.y, 0.0, max_scroll_y) else 0.0;
            b.scroll_offset = scroll;
            if (scroll_lookup.clamp_fn) |cf| {
                if (b.layout.overflow_x == .scroll or b.layout.overflow_y == .scroll) {
                    cf(scroll_lookup.ctx, b.id, scroll, math.Vec2.init(max_scroll_x, max_scroll_y));
                }
            }

            // Determine main-axis starting cursor and inter-item extra spacing
            const free_main = if (b.layout.direction == .row)
                @max(0.0, inner_w - total_flow_w)
            else
                @max(0.0, inner_h - total_flow_h);
            var main_offset: f32 = 0.0;
            var extra_gap: f32 = 0.0;
            switch (b.layout.main_align) {
                .start => {},
                .center => main_offset = free_main * 0.5,
                .end => main_offset = free_main,
                .space_between => {
                    if (flow_count > 1) {
                        extra_gap = free_main / @as(f32, @floatFromInt(flow_count - 1));
                    }
                },
            }

            const child_clip_base = b.clip_rect;

            var cursor_x = b.rect.x + b.layout.padding.left - scroll.x + (if (b.layout.direction == .row) main_offset else 0.0);
            var cursor_y = b.rect.y + b.layout.padding.top - scroll.y + (if (b.layout.direction == .column) main_offset else 0.0);

            child = b.first_child;
            while (child != null_box) : (child = boxes[child].next_sibling) {
                const cb = &boxes[child];
                cb.effective_z = @max(b.effective_z, cb.layout.z_layer);

                switch (cb.layout.position_mode) {
                    .flow => {
                        var px = cursor_x + cb.layout.margin.left;
                        var py = cursor_y + cb.layout.margin.top;
                        if (b.layout.direction == .row) {
                            const free_c = @max(0.0, inner_h - (cb.computed_size.y + cb.layout.margin.vertical()));
                            switch (b.layout.cross_align) {
                                .center => py += free_c * 0.5,
                                .end => py += free_c,
                                else => {},
                            }
                            cursor_x += cb.computed_size.x + cb.layout.margin.horizontal() + b.layout.gap + extra_gap;
                        } else {
                            const free_c = @max(0.0, inner_w - (cb.computed_size.x + cb.layout.margin.horizontal()));
                            switch (b.layout.cross_align) {
                                .center => px += free_c * 0.5,
                                .end => px += free_c,
                                else => {},
                            }
                            cursor_y += cb.computed_size.y + cb.layout.margin.vertical() + b.layout.gap + extra_gap;
                        }
                        cb.rect = math.Rect.init(px, py, cb.computed_size.x, cb.computed_size.y);
                        cb.clip_rect = child_clip_base;
                    },
                    .absolute_parent => {
                        const ax = b.rect.x + cb.layout.anchor.x * b.rect.w;
                        const ay = b.rect.y + cb.layout.anchor.y * b.rect.h;
                        const px = ax - cb.layout.pivot.x * cb.computed_size.x + cb.layout.offset.x;
                        const py = ay - cb.layout.pivot.y * cb.computed_size.y + cb.layout.offset.y;
                        cb.rect = math.Rect.init(px, py, cb.computed_size.x, cb.computed_size.y);
                        cb.clip_rect = child_clip_base;
                    },
                    .overlay_root => {
                        const ax = cb.layout.anchor.x * viewport_w;
                        const ay = cb.layout.anchor.y * viewport_h;
                        var px = ax - cb.layout.pivot.x * cb.computed_size.x + cb.layout.offset.x;
                        var py = ay - cb.layout.pivot.y * cb.computed_size.y + cb.layout.offset.y;
                        if (cb.flags.is_popup or cb.layout.z_layer == style_mod.ZLayer.tooltip) {
                            const max_x = @max(4.0, viewport_w - cb.computed_size.x - 4.0);
                            const max_y = @max(4.0, viewport_h - cb.computed_size.y - 4.0);
                            px = std.math.clamp(px, 4.0, max_x);
                            py = std.math.clamp(py, 4.0, max_y);
                        }
                        cb.rect = math.Rect.init(px, py, cb.computed_size.x, cb.computed_size.y);
                        cb.clip_rect = vp_rect;
                    },
                }
            }
        } else {
            b.content_size = math.Vec2.zero;
            b.scroll_offset = math.Vec2.zero;
            if (scroll_lookup.clamp_fn) |cf| {
                if (b.layout.overflow_x == .scroll or b.layout.overflow_y == .scroll) {
                    cf(scroll_lookup.ctx, b.id, math.Vec2.zero, math.Vec2.zero);
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

fn linkChild(boxes: []UiBox, parent: BoxIdx, child: BoxIdx) void {
    boxes[child].parent = parent;
    boxes[child].prev_sibling = boxes[parent].last_child;
    boxes[child].next_sibling = null_box;
    if (boxes[parent].last_child != null_box) {
        boxes[boxes[parent].last_child].next_sibling = child;
    } else {
        boxes[parent].first_child = child;
    }
    boxes[parent].last_child = child;
    boxes[parent].child_count += 1;
}

test "solveLayout distributes grow water-filling with min/max clamping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Row width = 300, gap = 0, pad = 0
    // Child 1: grow weight 1, max 50  -> gets clamped to 50
    // Child 2: grow weight 1          -> gets half of remaining 250 = 125
    // Child 3: grow weight 1          -> gets half of remaining 250 = 125
    var boxes = [_]UiBox{
        .{ .layout = .{ .direction = .row, .width = .{ .fixed = 300 }, .height = .{ .fixed = 40 } } },
        .{ .layout = .{ .width = .{ .grow = .{ .weight = 1.0, .max = 50.0 } }, .height = .{ .fixed = 40 } } },
        .{ .layout = .{ .width = .{ .grow = .{ .weight = 1.0 } }, .height = .{ .fixed = 40 } } },
        .{ .layout = .{ .width = .{ .grow = .{ .weight = 1.0 } }, .height = .{ .fixed = 40 } } },
    };
    linkChild(&boxes, 0, 1);
    linkChild(&boxes, 0, 2);
    linkChild(&boxes, 0, 3);

    var wrapped: std.ArrayList(WrappedLineSpan) = .empty;
    try solveLayout(arena, &boxes, 0, 300, 40, 1.0, 1.0, null, &wrapped, empty_scroll_lookup);

    try std.testing.expectApproxEqAbs(@as(f32, 50.0), boxes[1].rect.w, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 125.0), boxes[2].rect.w, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 125.0), boxes[3].rect.w, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), boxes[2].rect.x, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 175.0), boxes[3].rect.x, 1e-2);
}

test "solveLayout clamps scrolling, clips nested children, and anchors overlays" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ScrollCtx = struct {
        fn get(_: ?*anyopaque, _: UiId) math.Vec2 {
            return math.Vec2.init(0, 9999); // deliberately huge -> must clamp to max_scroll_y
        }
    };

    var boxes = [_]UiBox{
        .{ .layout = .{ .direction = .column, .width = .{ .fixed = 400 }, .height = .{ .fixed = 300 } } },
        // Scroll container: 100px tall holding 200px tall child -> max_scroll_y = 100
        .{ .id = UiId.fromLabel(.none, "scroll"), .layout = .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 100 }, .overflow_y = .scroll } },
        .{ .layout = .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 200 } } },
        // Centered overlay anchored at (0.5, 0.5) with pivot (0.5, 0.5)
        .{ .layout = .{ .position_mode = .overlay_root, .anchor = math.Vec2.init(0.5, 0.5), .pivot = math.Vec2.init(0.5, 0.5), .width = .{ .fixed = 100 }, .height = .{ .fixed = 60 }, .z_layer = style_mod.ZLayer.modal } },
    };
    linkChild(&boxes, 0, 1);
    linkChild(&boxes, 1, 2);
    linkChild(&boxes, 0, 3);

    var wrapped: std.ArrayList(WrappedLineSpan) = .empty;
    try solveLayout(arena, &boxes, 0, 400, 300, 1.0, 1.0, null, &wrapped, .{ .get_fn = ScrollCtx.get });

    try std.testing.expectApproxEqAbs(@as(f32, 100.0), boxes[1].scroll_offset.y, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, -100.0), boxes[2].rect.y, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), boxes[2].clip_rect.h, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 150.0), boxes[3].rect.x, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), boxes[3].rect.y, 1e-2);
    try std.testing.expectEqual(style_mod.ZLayer.modal, boxes[3].effective_z);
}
