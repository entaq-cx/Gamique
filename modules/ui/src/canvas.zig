//! Tier-2 In-Game `UiCanvas` & 3D Diegetic `WorldSpaceCanvas`.
//!
//! Keeps `gamique_ui` independent of `gamique_render3d` by accepting `math.Mat4`
//! view-projection matrices (or any camera struct exposing `viewProj(aspect)`).

const std = @import("std");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const style_mod = @import("style.zig");
const context_mod = @import("context.zig");

pub const ScaleMode = union(enum) {
    constant_pixel,
    scale_with_screen_size: struct {
        ref_width: f32 = 1280.0,
        ref_height: f32 = 720.0,
        /// 0.0 = match width, 1.0 = match height, 0.5 = balanced log interpolation.
        match_axis: f32 = 0.5,
    },
    pixel_perfect_integer: struct {
        ref_width: f32 = 320.0,
        ref_height: f32 = 180.0,
    },
};

pub const InputConsumption = struct {
    wants_pointer: bool = false,
    wants_keyboard: bool = false,
    wants_gamepad: bool = false,

    pub inline fn any(self: InputConsumption) bool {
        return self.wants_pointer or self.wants_keyboard or self.wants_gamepad;
    }
};

pub const CanvasMetrics = struct {
    scale: f32,
    logical_width: f32,
    logical_height: f32,
    safe_rect: math.Rect,
};

pub const UiCanvas = struct {
    scale_mode: ScaleMode = .{ .scale_with_screen_size = .{} },
    safe_area: style_mod.Edges = .{},
    last_metrics: CanvasMetrics = .{
        .scale = 1.0,
        .logical_width = 1280.0,
        .logical_height = 720.0,
        .safe_rect = math.Rect.init(0, 0, 1280, 720),
    },
    input_consumption: InputConsumption = .{},
    prev_dpi_override: ?f32 = null,
    prev_pixel_scale_x: f32 = 1.0,
    prev_pixel_scale_y: f32 = 1.0,
    has_prev_scale: bool = false,

    pub fn computeMetrics(self: *const UiCanvas, viewport_w: u32, viewport_h: u32, window_pixel_scale: f32) CanvasMetrics {
        const vw: f32 = @floatFromInt(@max(viewport_w, 1));
        const vh: f32 = @floatFromInt(@max(viewport_h, 1));
        const win_s = if (window_pixel_scale > 0.001) window_pixel_scale else 1.0;

        const raw_scale: f32 = switch (self.scale_mode) {
            .constant_pixel => win_s,
            .scale_with_screen_size => |cfg| blk: {
                const sx = vw / @max(cfg.ref_width, 1.0);
                const sy = vh / @max(cfg.ref_height, 1.0);
                const m = std.math.clamp(cfg.match_axis, 0.0, 1.0);
                const log_scale = @log(sx) * (1.0 - m) + @log(sy) * m;
                break :blk @exp(log_scale);
            },
            .pixel_perfect_integer => |cfg| blk: {
                const sx = vw / @max(cfg.ref_width, 1.0);
                const sy = vh / @max(cfg.ref_height, 1.0);
                break :blk @max(@floor(@min(sx, sy)), 1.0);
            },
        };
        const scale = std.math.clamp(if (std.math.isFinite(raw_scale)) raw_scale else 1.0, 0.1, 16.0);

        const lw = vw / scale;
        const lh = vh / scale;
        const safe = math.Rect.init(
            self.safe_area.left,
            self.safe_area.top,
            @max(0.0, lw - self.safe_area.horizontal()),
            @max(0.0, lh - self.safe_area.vertical()),
        );
        return .{
            .scale = scale,
            .logical_width = lw,
            .logical_height = lh,
            .safe_rect = safe,
        };
    }

    /// Opens a safe-area-inset root container inside `ui_ctx` scaled according to `scale_mode`.
    pub fn begin(
        self: *UiCanvas,
        ui_ctx: *context_mod.UiContext,
        viewport_w: u32,
        viewport_h: u32,
        window_pixel_scale: f32,
    ) !CanvasMetrics {
        self.last_metrics = self.computeMetrics(viewport_w, viewport_h, window_pixel_scale);
        self.prev_dpi_override = ui_ctx.dpi_scale_override;
        self.prev_pixel_scale_x = ui_ctx.pixel_scale_x;
        self.prev_pixel_scale_y = ui_ctx.pixel_scale_y;
        self.has_prev_scale = true;
        ui_ctx.applyFrameScale(self.last_metrics.scale);
        _ = try ui_ctx.openBox(.{
            .id = ui_ctx.makeId("ui_canvas_safe"),
            .layout = .{
                .direction = .column,
                .position_mode = .overlay_root,
                .width = .{ .fixed = self.last_metrics.safe_rect.w },
                .height = .{ .fixed = self.last_metrics.safe_rect.h },
                .offset = math.Vec2.init(self.last_metrics.safe_rect.x, self.last_metrics.safe_rect.y),
            },
            .flags = .{ .pass_through = true },
        });
        return self.last_metrics;
    }

    pub fn end(self: *UiCanvas, ui_ctx: *context_mod.UiContext) void {
        ui_ctx.closeBox();
        self.input_consumption = queryInputConsumption(ui_ctx);
        ui_ctx.dpi_scale_override = self.prev_dpi_override;
        self.prev_dpi_override = null;
        if (self.has_prev_scale) {
            ui_ctx.restoreFrameScaleXY(self.prev_pixel_scale_x, self.prev_pixel_scale_y);
            self.has_prev_scale = false;
        }
    }

    pub fn queryInputConsumption(ui_ctx: *const context_mod.UiContext) InputConsumption {
        return .{
            .wants_pointer = ui_ctx.wantsPointer(),
            .wants_keyboard = ui_ctx.wantsKeyboard(),
            .wants_gamepad = ui_ctx.wantsGamepad(),
        };
    }
};

pub const CanvasHit = struct {
    distance: f32,
    uv: math.Vec2,
    local_pos: math.Vec2, // in [0..pixel_resolution]
    world_pos: math.Vec3,
};

/// 3D world-space diegetic UI quad supporting ray-plane pointer hit-testing.
pub const WorldSpaceCanvas = struct {
    position: math.Vec3 = math.Vec3.zero,
    rotation: math.Quat = math.Quat.identity,
    world_size: math.Vec2 = math.Vec2.init(2.0, 1.0),
    pixel_resolution: math.Vec2 = math.Vec2.init(640.0, 320.0),
    double_sided: bool = false,

    pub fn modelMatrix(self: *const WorldSpaceCanvas) math.Mat4 {
        return math.Mat4.translation(self.position)
            .mul(math.Mat4.fromQuat(self.rotation))
            .mul(math.Mat4.scaling(math.Vec3.init(self.world_size.x, self.world_size.y, 1.0)));
    }

    /// Returns world-space quad corners: TL, TR, BR, BL.
    pub fn worldCorners(self: *const WorldSpaceCanvas) [4]math.Vec3 {
        const m = self.modelMatrix();
        const local = [4]math.Vec3{
            math.Vec3.init(-0.5, 0.5, 0.0),
            math.Vec3.init(0.5, 0.5, 0.0),
            math.Vec3.init(0.5, -0.5, 0.0),
            math.Vec3.init(-0.5, -0.5, 0.0),
        };
        var out: [4]math.Vec3 = undefined;
        for (local, 0..) |p, i| {
            out[i] = m.mulVec4(p.extend(1.0)).xyz();
        }
        return out;
    }

    /// Projects the 4 canvas corners into logical screen space `[0..viewport]`.
    pub fn projectToScreen(self: *const WorldSpaceCanvas, view_proj: math.Mat4, viewport_w: f32, viewport_h: f32) ?[4]math.Vec2 {
        const wc = self.worldCorners();
        var out: [4]math.Vec2 = undefined;
        for (wc, 0..) |p, i| {
            const clip = view_proj.mulVec4(p.extend(1.0));
            if (clip.w <= 1e-4) return null;
            const ndc_x = clip.x / clip.w;
            const ndc_y = clip.y / clip.w;
            out[i] = math.Vec2.init(
                (ndc_x * 0.5 + 0.5) * viewport_w,
                (0.5 - ndc_y * 0.5) * viewport_h,
            );
        }
        return out;
    }

    pub fn raycastPointer(self: *const WorldSpaceCanvas, ray_origin: math.Vec3, ray_dir: math.Vec3) ?CanvasHit {
        const right = self.rotation.rotateVec3(math.Vec3.unit_x);
        const up = self.rotation.rotateVec3(math.Vec3.unit_y);
        const normal = self.rotation.rotateVec3(math.Vec3.unit_z);

        const denom = ray_dir.dot(normal);
        if (@abs(denom) < 1e-5) return null;
        if (!self.double_sided and denom >= 0.0) return null;

        const t = self.position.sub(ray_origin).dot(normal) / denom;
        if (t < 0.0) return null;

        const hit_world = ray_origin.add(ray_dir.scale(t));
        const rel = hit_world.sub(self.position);
        const half_w = self.world_size.x * 0.5;
        const half_h = self.world_size.y * 0.5;
        const lx = rel.dot(right);
        const ly = rel.dot(up);
        if (@abs(lx) > half_w or @abs(ly) > half_h) return null;

        const u = (lx + half_w) / @max(self.world_size.x, 1e-4);
        const v = (half_h - ly) / @max(self.world_size.y, 1e-4);
        return .{
            .distance = t,
            .uv = math.Vec2.init(u, v),
            .local_pos = math.Vec2.init(u * self.pixel_resolution.x, v * self.pixel_resolution.y),
            .world_pos = hit_world,
        };
    }

    /// Unprojects a screen-space pointer through `view_proj` and raycasts against this quad.
    pub fn screenPointToCanvas(
        self: *const WorldSpaceCanvas,
        screen_pos: math.Vec2,
        viewport_w: f32,
        viewport_h: f32,
        view_proj: math.Mat4,
    ) ?CanvasHit {
        const inv_vp = view_proj.inverse() orelse return null;
        const ndc_x = (screen_pos.x / @max(viewport_w, 1.0)) * 2.0 - 1.0;
        const ndc_y = 1.0 - (screen_pos.y / @max(viewport_h, 1.0)) * 2.0;

        const near_h = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 0.0, 1.0));
        const far_h = inv_vp.mulVec4(math.Vec4.init(ndc_x, ndc_y, 1.0, 1.0));
        if (@abs(near_h.w) < 1e-6 or @abs(far_h.w) < 1e-6) return null;

        const p_near = near_h.xyz().scale(1.0 / near_h.w);
        const p_far = far_h.xyz().scale(1.0 / far_h.w);
        const dir = p_far.sub(p_near).normalize();
        return self.raycastPointer(p_near, dir);
    }

    /// Produces a synthetic `InputState` with mouse position mapped into canvas coordinates.
    pub fn makeSyntheticInput(base: *const platform.InputState, hit: ?CanvasHit) platform.InputState {
        var syn = base.*;
        if (hit) |h| {
            syn.mouse_x = h.local_pos.x;
            syn.mouse_y = h.local_pos.y;
        } else {
            syn.mouse_x = -10000.0;
            syn.mouse_y = -10000.0;
        }
        return syn;
    }
};

test "UiCanvas computes constant, scaled, and integer pixel-perfect metrics with safe area" {
    var canvas: UiCanvas = .{
        .scale_mode = .{ .scale_with_screen_size = .{ .ref_width = 1280, .ref_height = 720, .match_axis = 0.0 } },
        .safe_area = style_mod.Edges.all(16.0),
    };
    const m1 = canvas.computeMetrics(2560, 1440, 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), m1.scale, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1280.0), m1.logical_width, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 1248.0), m1.safe_rect.w, 1e-2);

    canvas.scale_mode = .{ .pixel_perfect_integer = .{ .ref_width = 320, .ref_height = 180 } };
    const m2 = canvas.computeMetrics(1000, 600, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), m2.scale, 1e-3);

    canvas.scale_mode = .constant_pixel;
    const m3 = canvas.computeMetrics(1920, 1080, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), m3.scale, 1e-3);

    // Extreme scale capped at 16.0 to match UiContext.applyFrameScale.
    canvas.scale_mode = .{ .scale_with_screen_size = .{ .ref_width = 10, .ref_height = 10, .match_axis = 0.0 } };
    const m_cap = canvas.computeMetrics(3840, 2160, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), m_cap.scale, 1e-3);
}

test "WorldSpaceCanvas raycasts center and unprojects screen coordinates accurately" {
    const wc: WorldSpaceCanvas = .{
        .position = math.Vec3.init(0.0, 0.0, 0.0),
        .rotation = math.Quat.identity,
        .world_size = math.Vec2.init(4.0, 2.0),
        .pixel_resolution = math.Vec2.init(800.0, 400.0),
    };

    const hit = wc.raycastPointer(math.Vec3.init(0, 0, 5), math.Vec3.init(0, 0, -1));
    try std.testing.expect(hit != null);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), hit.?.distance, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), hit.?.local_pos.x, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), hit.?.local_pos.y, 1e-2);

    // Miss outside quad bounds
    try std.testing.expect(wc.raycastPointer(math.Vec3.init(10, 0, 5), math.Vec3.init(0, 0, -1)) == null);

    // Unproject screen center
    const view = math.Mat4.lookAtRH(math.Vec3.init(0, 0, 5), math.Vec3.zero, math.Vec3.up);
    const proj = math.Mat4.perspectiveRH_ZO(std.math.degreesToRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const vp = proj.mul(view);
    const screen_hit = wc.screenPointToCanvas(math.Vec2.init(640.0, 360.0), 1280.0, 720.0, vp);
    try std.testing.expect(screen_hit != null);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), screen_hit.?.local_pos.x, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), screen_hit.?.local_pos.y, 1.0);
}

test "UiCanvas.begin/end restores frame scale and rescalePointer tracks double-click/cursor/popup" {
    const core = @import("gamique_core");
    const rhi = @import("gamique_rhi");
    const gpa = std.testing.allocator;

    var win = try platform.MockWindow.init(.{ .width = 1280, .height = 720 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();
    var ui_ctx = try context_mod.UiContext.init(gpa, &dev, .{ .font_atlas_width = 256, .font_atlas_height = 256 });
    defer ui_ctx.deinit(&dev);
    var frame_arena = core.FrameArena.init(gpa);
    defer frame_arena.deinit();

    var canvas: UiCanvas = .{
        .scale_mode = .{ .scale_with_screen_size = .{ .ref_width = 640, .ref_height = 360, .match_axis = 0.0 } },
    };

    var inp: platform.InputState = .{};
    // Seed a popup clickable button at scaled logical rect (10..90, 10..50) -> pixel (20..180, 20..100)
    const btn_id = ui_ctx.makeId("scaled_btn");
    try ui_ctx.router.prev_hits.append(gpa, .{
        .id = btn_id,
        .rect = math.Rect.init(10, 10, 80, 40),
        .clip_rect = math.Rect.init(0, 0, 640, 360),
        .z_layer = 0,
        .order = 1,
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .is_popup = true },
    });

    inp.onMouseMove(100.0, 60.0, 0.0, 0.0);
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);

    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ui_ctx.pixel_scale_x, 1e-4);
    const m = try canvas.begin(&ui_ctx, 1280, 720, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), m.scale, 1e-3);
    try std.testing.expectEqual(btn_id, ui_ctx.router.hot_id);
    try std.testing.expectEqual(@as(u8, 1), ui_ctx.router.click_streak);
    try std.testing.expectEqual(platform.CursorShape.pointer, ui_ctx.router.requested_cursor);
    try std.testing.expect(!ui_ctx.router.dismiss_popups_requested);
    canvas.end(&ui_ctx);
    // Frame scale restored after `canvas.end`.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ui_ctx.pixel_scale_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ui_ctx.pixel_scale_y, 1e-4);
    try ui_ctx.endFrame(&win);

    // Second click within 0.35s must register double-click streak == 2 under rescaled coords.
    frame_arena.reset();
    inp.beginFrame();
    inp.onMouseButton(@backingInt(platform.MouseButton.left), false);
    inp.beginFrame();
    inp.onMouseButton(@backingInt(platform.MouseButton.left), true);
    try ui_ctx.router.prev_hits.append(gpa, .{
        .id = btn_id,
        .rect = math.Rect.init(10, 10, 80, 40),
        .clip_rect = math.Rect.init(0, 0, 640, 360),
        .z_layer = 0,
        .order = 1,
        .cursor_shape = .pointer,
        .flags = .{ .clickable = true, .is_popup = true },
    });
    try ui_ctx.beginFrame(frame_arena.allocator(), &win, &inp, 0.1);
    _ = try canvas.begin(&ui_ctx, 1280, 720, 1.0);
    try std.testing.expectEqual(@as(u8, 2), ui_ctx.router.click_streak);
    canvas.end(&ui_ctx);
    try ui_ctx.endFrame(&win);
}
