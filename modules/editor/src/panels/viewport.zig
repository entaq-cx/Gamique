//! Tabbed Scene & Game Viewports embedding offscreen `RenderGraph` targets,
//! 2D/3D/HD-2D camera modes, shading debug views, unified flycam/orbit controls,
//! parent-aware `GlobalTransform3D` gizmo interaction, and GPU/CPU picking.

const std = @import("std");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const rhi = @import("gamique_rhi");
const ecs = @import("gamique_ecs");
const render3d = @import("gamique_render3d");
const debug_draw = @import("gamique_debug_draw");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const gizmos = @import("../gizmos.zig");
const picking = @import("../picking.zig");
const selection_mod = @import("../selection.zig");
const commands = @import("../commands.zig");
const reflect = @import("gamique_reflect");

pub const ViewportCameraMode = enum(u8) {
    perspective = 0,
    top = 1,
    front = 2,
    right = 3,
    ortho_2d = 4,
    pixel_perfect = 5,
    hd2d = 6,
};

pub const ViewportShadingMode = enum(u8) {
    lit_pbr = 0,
    unlit = 1,
    wireframe = 2,
    normals = 3,
    metallic_roughness = 4,
    shadow_cascades = 5,
    cluster_heatmap = 6,
    lighting_2d = 7,
};

pub const GameAspectPreset = enum(u8) {
    free = 0,
    r16_9 = 1,
    r16_10 = 2,
    r21_9 = 3,
    p1280x720 = 4,
    p1920x1080 = 5,

    pub fn ratio(self: GameAspectPreset) ?f32 {
        return switch (self) {
            .free => null,
            .r16_9, .p1280x720, .p1920x1080 => 16.0 / 9.0,
            .r16_10 => 16.0 / 10.0,
            .r21_9 => 21.0 / 9.0,
        };
    }
};

/// Single unified camera forward direction from `(yaw, pitch)`.
/// Used consistently across flycam, orbit, and `frameEntity`.
pub fn cameraForward(yaw: f32, pitch: f32) math.Vec3 {
    return math.Vec3.init(
        @cos(pitch) * @sin(yaw),
        @sin(pitch),
        -@cos(pitch) * @cos(yaw),
    ).normalize();
}

/// Returns the entity's world-space transform (preferring `GlobalTransform3D` when present).
pub fn entityWorldTransform(world: *const ecs.World, entity: ecs.Entity) ?math.Transform3D {
    if (!world.isAlive(entity)) return null;
    if (world.storeConst(scene.GlobalTransform3D)) |gs| {
        if (gs.getConst(entity)) |gt| {
            return .{
                .position = gt.world_pos,
                .rotation = gt.world_rot,
                .scale = gt.world_scale,
            };
        }
    }
    if (world.storeConst(math.Transform3D)) |ts| {
        if (ts.getConst(entity)) |t| return t.*;
    }
    return null;
}

/// Converts a desired world-space transform back into local `Transform3D` space
/// relative to the entity's parent `GlobalTransform3D` (if any).
pub fn worldToLocalTransform(world: *const ecs.World, entity: ecs.Entity, desired_world: math.Transform3D) math.Transform3D {
    const pgt = scene.hierarchy.findAncestorGlobalTransform3D(world, entity) orelse return desired_world;
    const inv_rot = pgt.world_rot.conjugate();
    const diff = desired_world.position.sub(pgt.world_pos);
    const unrot = inv_rot.rotateVec3(diff);
    const local_pos = math.Vec3.init(
        if (@abs(pgt.world_scale.x) > 1e-6) unrot.x / pgt.world_scale.x else unrot.x,
        if (@abs(pgt.world_scale.y) > 1e-6) unrot.y / pgt.world_scale.y else unrot.y,
        if (@abs(pgt.world_scale.z) > 1e-6) unrot.z / pgt.world_scale.z else unrot.z,
    );
    const local_rot = inv_rot.mul(desired_world.rotation).normalize();
    const local_scale = math.Vec3.init(
        if (@abs(pgt.world_scale.x) > 1e-6) desired_world.scale.x / pgt.world_scale.x else desired_world.scale.x,
        if (@abs(pgt.world_scale.y) > 1e-6) desired_world.scale.y / pgt.world_scale.y else desired_world.scale.y,
        if (@abs(pgt.world_scale.z) > 1e-6) desired_world.scale.z / pgt.world_scale.z else desired_world.scale.z,
    );
    return .{
        .position = local_pos,
        .rotation = local_rot,
        .scale = local_scale,
    };
}

/// Finds the first alive active `CameraComponent` entity in `world`, falling back to `fallback`.
pub fn findGameCamera(world: *const ecs.World, fallback: render3d.Camera3D) render3d.Camera3D {
    if (world.storeConst(scene.CameraComponent)) |cams| {
        for (cams.entities()) |e| {
            if (!world.isAlive(e)) continue;
            const cc = cams.getConst(e) orelse continue;
            if (!cc.active) continue;
            const wtx = entityWorldTransform(world, e) orelse math.Transform3D.identity;
            const fwd = wtx.rotation.rotateVec3(math.Vec3.init(0, 0, -1)).normalize();
            const near_z = @max(cc.near, 0.01);
            const far_z = @max(near_z + 0.1, cc.far);
            return .{
                .position = wtx.position,
                .target = wtx.position.add(fwd.scale(5.0)),
                .up = wtx.rotation.rotateVec3(math.Vec3.up),
                .projection = if (cc.projection == .orthographic) .orthographic else .perspective,
                .fov_y_degrees = std.math.clamp(cc.fov_deg, 5.0, 170.0),
                .ortho_half_height = 5.0 / @max(cc.ortho_zoom, 0.01),
                .near = near_z,
                .far = far_z,
            };
        }
    }
    return fallback;
}

pub const ViewportState = struct {
    camera: render3d.Camera3D = .{
        .position = math.Vec3.init(5.0, 4.0, 8.0),
        .target = math.Vec3.zero,
    },
    yaw: f32 = -0.56,
    pitch: f32 = -0.35,
    cam_distance: f32 = 10.0,
    fly_speed: f32 = 6.0,

    camera_mode: ViewportCameraMode = .perspective,
    shading_mode: ViewportShadingMode = .lit_pbr,
    aspect_preset: GameAspectPreset = .free,
    show_grid: bool = true,
    show_gizmos: bool = true,
    show_icons: bool = true,
    show_colliders: bool = false,
    show_navmesh: bool = false,
    show_outline: bool = true,
    game_muted: bool = false,
    show_perf_hud: bool = true,

    // Offscreen render targets owned by Scene & Game viewports
    color_tex: rhi.TextureHandle = .invalid,
    depth_tex: rhi.TextureHandle = .invalid,
    target_w: u32 = 0,
    target_h: u32 = 0,
    last_rect: math.Rect = .{},

    game_color_tex: rhi.TextureHandle = .invalid,
    game_depth_tex: rhi.TextureHandle = .invalid,
    game_target_w: u32 = 0,
    game_target_h: u32 = 0,
    game_last_rect: math.Rect = .{},

    // Pending GPU picking request queued on viewport click
    pending_pick: picking.PickRequest = .{},
    use_gpu_picking: bool = true,
    drag_session_id: u64 = 1,

    cam_mode_idx: usize = 0,
    shading_idx: usize = 0,
    aspect_idx: usize = 0,

    pub fn deinit(self: *ViewportState, device: *rhi.Device) void {
        self.destroyTargets(device);
    }

    pub fn destroyTargets(self: *ViewportState, device: *rhi.Device) void {
        if (self.color_tex.isValid()) {
            device.destroyTexture(self.color_tex);
            self.color_tex = .invalid;
        }
        if (self.depth_tex.isValid()) {
            device.destroyTexture(self.depth_tex);
            self.depth_tex = .invalid;
        }
        if (self.game_color_tex.isValid()) {
            device.destroyTexture(self.game_color_tex);
            self.game_color_tex = .invalid;
        }
        if (self.game_depth_tex.isValid()) {
            device.destroyTexture(self.game_depth_tex);
            self.game_depth_tex = .invalid;
        }
        self.target_w = 0;
        self.target_h = 0;
        self.game_target_w = 0;
        self.game_target_h = 0;
    }

    pub fn ensureTargets(self: *ViewportState, device: *rhi.Device, w_in: u32, h_in: u32) !void {
        const w = @max(w_in, 16);
        const h = @max(h_in, 16);
        if (self.target_w == w and self.target_h == h and self.color_tex.isValid() and self.depth_tex.isValid()) return;

        device.waitIdle();
        if (self.color_tex.isValid()) {
            device.destroyTexture(self.color_tex);
            self.color_tex = .invalid;
        }
        if (self.depth_tex.isValid()) {
            device.destroyTexture(self.depth_tex);
            self.depth_tex = .invalid;
        }
        self.target_w = 0;
        self.target_h = 0;

        const new_color = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = device.swapchainFormat(),
            .usage = .{ .color_target = true, .sampler = true },
            .label = "editor.viewport_color",
        });
        errdefer device.destroyTexture(new_color);

        const new_depth = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true },
            .label = "editor.viewport_depth",
        });

        self.color_tex = new_color;
        self.depth_tex = new_depth;
        self.target_w = w;
        self.target_h = h;
    }

    pub fn ensureGameTargets(self: *ViewportState, device: *rhi.Device, w_in: u32, h_in: u32) !void {
        const w = @max(w_in, 16);
        const h = @max(h_in, 16);
        if (self.game_target_w == w and self.game_target_h == h and self.game_color_tex.isValid() and self.game_depth_tex.isValid()) return;

        device.waitIdle();
        if (self.game_color_tex.isValid()) {
            device.destroyTexture(self.game_color_tex);
            self.game_color_tex = .invalid;
        }
        if (self.game_depth_tex.isValid()) {
            device.destroyTexture(self.game_depth_tex);
            self.game_depth_tex = .invalid;
        }
        self.game_target_w = 0;
        self.game_target_h = 0;

        const new_color = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = device.swapchainFormat(),
            .usage = .{ .color_target = true, .sampler = true },
            .label = "editor.game_viewport_color",
        });
        errdefer device.destroyTexture(new_color);

        const new_depth = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true },
            .label = "editor.game_viewport_depth",
        });

        self.game_color_tex = new_color;
        self.game_depth_tex = new_depth;
        self.game_target_w = w;
        self.game_target_h = h;
    }

    pub fn setCameraMode(self: *ViewportState, mode: ViewportCameraMode) void {
        self.camera_mode = mode;
        self.cam_mode_idx = @intFromEnum(mode);
        switch (mode) {
            .perspective => {
                self.camera.projection = .perspective;
                self.camera.fov_y_degrees = 60.0;
            },
            .top => {
                self.camera.projection = .orthographic;
                self.camera.position = self.camera.target.add(math.Vec3.init(0, 20, 0.01));
                self.camera.up = math.Vec3.up;
            },
            .front => {
                self.camera.projection = .orthographic;
                self.camera.position = self.camera.target.add(math.Vec3.init(0, 0, 20));
            },
            .right => {
                self.camera.projection = .orthographic;
                self.camera.position = self.camera.target.add(math.Vec3.init(20, 0, 0));
            },
            .ortho_2d, .pixel_perfect => {
                self.camera.projection = .orthographic;
                self.camera.position = math.Vec3.init(0, 0, 20);
                self.camera.target = math.Vec3.zero;
            },
            .hd2d => {
                self.camera.projection = .perspective;
                self.camera.fov_y_degrees = 38.0;
                self.camera.position = math.Vec3.init(0, 8, 12);
                self.camera.target = math.Vec3.zero;
            },
        }
    }

    pub fn frameEntity(self: *ViewportState, world: *const ecs.World, entity: ecs.Entity) void {
        const wtx = entityWorldTransform(world, entity) orelse return;
        const fwd = cameraForward(self.yaw, self.pitch);
        self.camera.target = wtx.position;
        self.cam_distance = @max(self.cam_distance, 3.0);
        self.camera.position = wtx.position.sub(fwd.scale(self.cam_distance));
    }

    pub fn updateCameraControls(
        self: *ViewportState,
        input: *const platform.InputState,
        world: *const ecs.World,
        selection: *const selection_mod.SelectionManager,
        hovered: bool,
        allow_keyboard: bool,
        dt: f32,
    ) void {
        if (!hovered) return;

        // Focus selected entity (`F`) only when no text input or modal is active
        if (allow_keyboard and input.isKeyJustPressed(.f) and selection.primary_entity.isValid()) {
            self.frameEntity(world, selection.primary_entity);
        }

        // Scroll zoom (never crosses past `camera.target`)
        if (@abs(input.scroll_y) > 0.01) {
            self.cam_distance = std.math.clamp(self.cam_distance * (1.0 - input.scroll_y * 0.1), 1.0, 200.0);
            const fwd = cameraForward(self.yaw, self.pitch);
            self.camera.position = self.camera.target.sub(fwd.scale(self.cam_distance));
        }

        // RMB flycam
        if (input.isMouseDown(.right)) {
            self.yaw -= input.mouse_dx * 0.005;
            self.pitch = std.math.clamp(self.pitch - input.mouse_dy * 0.005, -1.45, 1.45);
            const fwd = cameraForward(self.yaw, self.pitch);
            const right = fwd.cross(math.Vec3.up).normalize();
            if (allow_keyboard) {
                var move = math.Vec3.zero;
                if (input.isKeyDown(.w)) move = move.add(fwd);
                if (input.isKeyDown(.s)) move = move.sub(fwd);
                if (input.isKeyDown(.d)) move = move.add(right);
                if (input.isKeyDown(.a)) move = move.sub(right);
                if (input.isKeyDown(.e)) move = move.add(math.Vec3.up);
                if (input.isKeyDown(.q)) move = move.sub(math.Vec3.up);
                if (move.lengthSq() > 1e-6) {
                    const spd = self.fly_speed * (if (input.isKeyDown(.lshift)) @as(f32, 2.5) else @as(f32, 1.0));
                    self.camera.position = self.camera.position.add(move.normalize().scale(spd * dt));
                }
            }
            self.camera.target = self.camera.position.add(fwd.scale(self.cam_distance));
        }

        // Alt + LMB orbit (uses exact same `cameraForward` sign convention)
        if (input.isKeyDown(.lalt) and input.isMouseDown(.left)) {
            self.yaw -= input.mouse_dx * 0.007;
            self.pitch = std.math.clamp(self.pitch - input.mouse_dy * 0.007, -1.45, 1.45);
            const fwd = cameraForward(self.yaw, self.pitch);
            self.camera.position = self.camera.target.sub(fwd.scale(self.cam_distance));
        }

        // MMB pan
        if (input.isMouseDown(.middle)) {
            const right = self.camera.right();
            const up = self.camera.upDir();
            const pan_scale = self.cam_distance * 0.002;
            const delta = right.scale(-input.mouse_dx * pan_scale).add(up.scale(input.mouse_dy * pan_scale));
            self.camera.position = self.camera.position.add(delta);
            self.camera.target = self.camera.target.add(delta);
        }
    }

    pub fn drawSceneViewport(
        self: *ViewportState,
        ui_ctx: *ui.UiContext,
        world: *ecs.World,
        comp_reg: *const scene.ComponentRegistry,
        selection: *selection_mod.SelectionManager,
        history: *commands.CommandHistory,
        gizmo: *gizmos.GizmoState,
        timestamp_ns: u64,
    ) !void {
        // Viewport overlay toolbar (compact, clipped UE5/Unity style)
        const t = &ui_ctx.theme;
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .height = .{ .fixed = 28.0 },
                .padding = ui.Edges.xy(4.0, 2.0),
                .gap = 4.0,
                .cross_align = .center,
            },
            .paint = .{
                .bg_color = t.bg_header,
                .border_color = t.border_subtle,
                .border_width = 1.0,
                .corner_radius = .{ t.corner_sm, t.corner_sm, 0.0, 0.0 },
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "CamMode", &.{ "Persp", "Top", "Front", "Right", "2D Ortho", "Pixel", "HD-2D" }, &self.cam_mode_idx, .{ .fixed = 90.0 })) {
            self.setCameraMode(@fromBackingInt(@as(u8, @intCast(@min(self.cam_mode_idx, 6)))));
        }
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "Shading", &.{ "Lit PBR", "Unlit", "Wireframe", "Normals", "Metal/Rough", "CSM", "Clusters", "2D Light" }, &self.shading_idx, .{ .fixed = 98.0 })) {
            self.shading_mode = @fromBackingInt(@as(u8, @intCast(@min(self.shading_idx, 7))));
        }
        try ui.widgets.separator(ui_ctx, false);
        _ = try ui.widgets.toggleButton(ui_ctx, "Grid", &self.show_grid);
        _ = try ui.widgets.toggleButton(ui_ctx, "Gizmos", &self.show_gizmos);
        _ = try ui.widgets.toggleButton(ui_ctx, "Colliders", &self.show_colliders);
        _ = try ui.widgets.toggleButton(ui_ctx, "Outline", &self.show_outline);
        try ui_ctx.spacer();
        const cam_spd = try ui_ctx.fmtText("{d:.1}x", .{self.fly_speed});
        try ui.widgets.label(ui_ctx, cam_spd, .{ .variant = .small, .color = t.text_secondary });
        if ((try ui.widgets.button(ui_ctx, "Frame", .{ .height = 22.0 })).clicked and selection.primary_entity.isValid()) {
            self.frameEntity(world, selection.primary_entity);
        }
        ui_ctx.closeBox();

        // Embedded live offscreen RenderGraph texture with subtle floating HUD badge
        const vp_id = ui_ctx.makeId("scene_vp_img");
        const vp_wrap = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .column,
                .width = .{ .grow = .{} },
                .height = .{ .grow = .{ .min = 120.0 } },
            },
            .flags = .{ .clip_children = true },
        });
        const inter = try ui.widgets.viewportImage(
            ui_ctx,
            "scene_vp_img",
            self.color_tex,
            .{ .grow = .{} },
            .{ .grow = .{ .min = 120.0 } },
            0.0,
        );
        const mode_names = [_][]const u8{ "Perspective", "Top", "Front", "Right", "2D Ortho", "Pixel", "HD-2D" };
        const shade_names = [_][]const u8{ "Lit PBR", "Unlit", "Wireframe", "Normals", "Metal/Rough", "CSM", "Clusters", "2D Light" };
        const tool_names = [_][]const u8{ "Select", "Move", "Rotate", "Scale", "Rect" };
        const hud_pill = try ui_ctx.fmtText("{s}  |  {s}  |  {s}", .{
            mode_names[@min(self.cam_mode_idx, mode_names.len - 1)],
            shade_names[@min(self.shading_idx, shade_names.len - 1)],
            tool_names[@min(@intFromEnum(gizmo.tool), tool_names.len - 1)],
        });
        _ = try ui_ctx.leafBox(.{
            .layout = .{
                .position_mode = .absolute_parent,
                .offset = math.Vec2.init(8.0, 8.0),
                .width = .{ .fit_content = .{ .max = 320.0 } },
                .height = .{ .fixed = 20.0 },
                .padding = ui.Edges.xy(8.0, 2.0),
                .z_layer = ui.ZLayer.base + 1,
            },
            .paint = .{
                .bg_color = math.Color.rgba(t.bg_canvas.r, t.bg_canvas.g, t.bg_canvas.b, 0.72),
                .border_color = math.Color.rgba(t.border_strong.r, t.border_strong.g, t.border_strong.b, 0.5),
                .border_width = 1.0,
                .corner_radius = ui.style.radiiUniform(10.0),
            },
            .text = .{
                .text = hud_pill,
                .color = t.text_primary,
                .font_size = t.font_size_small,
                .overflow = .ellipsis,
            },
            .flags = .{ .draw_background = true, .draw_border = true, .draw_text = true, .pass_through = true, .clip_children = true },
        });
        ui_ctx.closeBox();
        _ = vp_wrap;
        if (ui_ctx.retained.getConst(vp_id)) |rs| {
            self.last_rect = rs.last_rect;
        }

        const allow_kb = !ui_ctx.router.text_focus_active and ui_ctx.router.active_modal_z < ui.ZLayer.modal;
        self.updateCameraControls(ui_ctx.input, world, selection, inter.hovered, allow_kb, ui_ctx.dt);

        if (self.last_rect.w > 16.0 and self.last_rect.h > 16.0) {
            if (gizmo.active_axis != .none) {
                if (ui_ctx.input.isMouseDown(.left) and selection.primary_entity.eql(gizmo.drag_entity) and world.isAlive(gizmo.drag_entity)) {
                    const force_snap = ui_ctx.input.isKeyDown(.lctrl) or ui_ctx.input.isKeyDown(.rctrl);
                    const updated_world = gizmo.updateDrag(self.camera, self.last_rect, ui_ctx.router.mouse_pos, force_snap);
                    const updated_local = worldToLocalTransform(world, gizmo.drag_entity, updated_world);
                    const th = reflect.typeHash(math.Transform3D);
                    if (world.get(math.Transform3D, gizmo.drag_entity)) |cur_tx| {
                        var old_copy = cur_tx.*;
                        var new_copy = updated_local;
                        var target: commands.CommandTarget = .{ .world = world, .comp_reg = comp_reg };
                        const cmd = try commands.SetComponentBytesCommand.create(
                            history.gpa,
                            gizmo.drag_entity,
                            th,
                            std.mem.asBytes(&old_copy),
                            std.mem.asBytes(&new_copy),
                            "Transform Gizmo",
                            gizmo.drag_merge_key,
                            timestamp_ns,
                        );
                        history.execute(cmd, &target) catch {};
                    }
                } else {
                    gizmo.endDrag();
                }
            } else if (inter.hovered and ui_ctx.router.active_modal_z < ui.ZLayer.modal) {
                if (selection.primary_entity.isValid()) {
                    if (entityWorldTransform(world, selection.primary_entity)) |wtx| {
                        gizmo.hover_axis = gizmo.hitTestTransformGizmo(self.camera, self.last_rect, ui_ctx.router.mouse_pos, wtx);
                    }
                }
                if (ui_ctx.router.mouse_pressed_left and !ui_ctx.input.isKeyDown(.lalt)) {
                    if (gizmo.hover_axis != .none and selection.primary_entity.isValid()) {
                        if (entityWorldTransform(world, selection.primary_entity)) |wtx| {
                            self.drag_session_id +%= 1;
                            if (self.drag_session_id == 0) self.drag_session_id = 1;
                            const merge_key = (@as(u64, selection.primary_entity.index) << 32) ^ self.drag_session_id;
                            gizmo.beginDrag(
                                selection.primary_entity,
                                gizmo.hover_axis,
                                self.camera,
                                self.last_rect,
                                ui_ctx.router.mouse_pos,
                                wtx,
                                merge_key,
                            );
                        }
                    } else if (self.use_gpu_picking and self.target_w > 0 and self.target_h > 0) {
                        const nx = std.math.clamp((ui_ctx.router.mouse_pos.x - self.last_rect.x) / self.last_rect.w, 0.0, 1.0);
                        const ny = std.math.clamp((ui_ctx.router.mouse_pos.y - self.last_rect.y) / self.last_rect.h, 0.0, 1.0);
                        const px: u32 = @min(self.target_w - 1, @as(u32, @intFromFloat(nx * @as(f32, @floatFromInt(self.target_w)))));
                        const py: u32 = @min(self.target_h - 1, @as(u32, @intFromFloat(ny * @as(f32, @floatFromInt(self.target_h)))));
                        self.pending_pick = .{
                            .x = px,
                            .y = py,
                            .w = 1,
                            .h = 1,
                            .additive = ui_ctx.input.isKeyDown(.lshift),
                            .toggle = ui_ctx.input.isKeyDown(.lctrl),
                            .active = true,
                        };
                    } else {
                        const ray = gizmos.screenToWorldRay(self.camera, self.last_rect, ui_ctx.router.mouse_pos);
                        if (picking.pickCpuRay(world, ray)) |hit_e| {
                            if (ui_ctx.input.isKeyDown(.lshift)) {
                                try selection.addEntity(hit_e);
                            } else if (ui_ctx.input.isKeyDown(.lctrl)) {
                                try selection.toggleEntity(hit_e);
                            } else {
                                try selection.selectSingle(hit_e);
                            }
                        } else if (!ui_ctx.input.isKeyDown(.lshift)) {
                            selection.clearEntities();
                        }
                    }
                }
            }
        }
    }

    pub fn drawGameViewport(self: *ViewportState, ui_ctx: *ui.UiContext, last_frame_ms: f64) !void {
        const t = &ui_ctx.theme;
        _ = try ui_ctx.openBox(.{
            .layout = .{
                .direction = .row,
                .width = .{ .grow = .{} },
                .height = .{ .fixed = 28.0 },
                .padding = ui.Edges.xy(4.0, 2.0),
                .gap = 5.0,
                .cross_align = .center,
            },
            .paint = .{
                .bg_color = t.bg_header,
                .border_color = t.border_subtle,
                .border_width = 1.0,
                .corner_radius = .{ t.corner_sm, t.corner_sm, 0.0, 0.0 },
            },
            .flags = .{ .draw_background = true, .draw_border = true, .clip_children = true },
        });
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "Aspect", &.{ "Free", "16:9", "16:10", "21:9", "1280x720", "1920x1080" }, &self.aspect_idx, .{ .fixed = 96.0 })) {
            self.aspect_preset = @fromBackingInt(@as(u8, @intCast(@min(self.aspect_idx, 5))));
        }
        _ = try ui.widgets.toggleButton(ui_ctx, "Mute", &self.game_muted);
        _ = try ui.widgets.toggleButton(ui_ctx, "PerfHUD", &self.show_perf_hud);
        try ui_ctx.spacer();
        if (self.show_perf_hud) {
            const fps = if (last_frame_ms > 0.01) 1000.0 / last_frame_ms else 0.0;
            const hud = try ui_ctx.fmtText("{d:.0} FPS  ({d:.2} ms)", .{ fps, last_frame_ms });
            try ui.widgets.badge(ui_ctx, hud, t.bg_elevated, t.text_secondary);
        }
        ui_ctx.closeBox();

        const vp_tex = if (self.game_color_tex.isValid()) self.game_color_tex else self.color_tex;
        const vp_id = ui_ctx.makeId("game_vp_img");
        const size_spec_w: ui.SizeSpec = .{ .grow = .{} };
        const size_spec_h: ui.SizeSpec = .{ .grow = .{ .min = 120.0 } };
        if (self.aspect_preset.ratio()) |target_aspect| {
            const avail_w = @max(self.game_last_rect.w, 320.0);
            const fitted_h = @max(120.0, avail_w / target_aspect);
            _ = try ui.widgets.viewportImage(
                ui_ctx,
                "game_vp_img",
                vp_tex,
                size_spec_w,
                .{ .fixed = fitted_h },
                0.0,
            );
        } else {
            _ = try ui.widgets.viewportImage(
                ui_ctx,
                "game_vp_img",
                vp_tex,
                size_spec_w,
                size_spec_h,
                0.0,
            );
        }
        if (ui_ctx.retained.getConst(vp_id)) |rs| {
            self.game_last_rect = rs.last_rect;
        }
    }

    pub fn emitOverlays(
        self: *const ViewportState,
        dd: *debug_draw.DebugDraw,
        world: *const ecs.World,
        selection: *const selection_mod.SelectionManager,
        gizmo: *const gizmos.GizmoState,
    ) void {
        if (self.show_grid) {
            dd.grid3D(math.Vec3.zero, 10, 1.0, math.Color.rgba(0.28, 0.30, 0.36, 0.65));
        }
        if (self.show_gizmos and selection.primary_entity.isValid() and world.isAlive(selection.primary_entity)) {
            if (entityWorldTransform(world, selection.primary_entity)) |wtx| {
                gizmo.drawTransformGizmo(dd, self.camera, @max(self.last_rect.h, 300.0), wtx);
            }
        }
        if (self.show_colliders or self.show_gizmos) {
            gizmos.drawComponentGizmos(dd, world, selection.entitySlice());
        }
    }
};

test "ViewportState cameraForward is unified and worldToLocalTransform inverts parent transform" {
    const gpa = std.testing.allocator;
    var vp: ViewportState = .{ .yaw = -0.56, .pitch = -0.35, .cam_distance = 10.0 };

    var w = ecs.World.init(gpa);
    defer w.deinit();
    const parent = try w.spawn();
    const child = try w.spawn();
    try w.set(parent, math.Transform3D{
        .position = math.Vec3.init(5.0, 2.0, -3.0),
        .rotation = math.Quat.fromAxisAngle(math.Vec3.unit_y, math.radians(90.0)),
        .scale = math.Vec3.init(2.0, 2.0, 2.0),
    });
    try w.set(child, math.Transform3D{ .position = math.Vec3.init(1.0, 0.0, 0.0) });
    try scene.setParent(&w, child, parent);

    var prop = scene.TransformPropagator.init(gpa);
    defer prop.deinit();
    try prop.propagate(&w, null);

    // Frame child: camera must sit behind target along `-cameraForward` (never flipping sign).
    const child_world = entityWorldTransform(&w, child).?;
    vp.frameEntity(&w, child);
    const expected_dir = cameraForward(vp.yaw, vp.pitch);
    const actual_dir = vp.camera.target.sub(vp.camera.position).normalize();
    try std.testing.expectApproxEqAbs(expected_dir.x, actual_dir.x, 1e-4);
    try std.testing.expectApproxEqAbs(expected_dir.y, actual_dir.y, 1e-4);
    try std.testing.expectApproxEqAbs(expected_dir.z, actual_dir.z, 1e-4);

    // Converting world transform back to local recovers exact local transform.
    const roundtrip_local = worldToLocalTransform(&w, child, child_world);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), roundtrip_local.position.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), roundtrip_local.position.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), roundtrip_local.position.z, 1e-4);
}

test "findGameCamera skips inactive cameras and maps CameraComponent fields" {
    const gpa = std.testing.allocator;
    var w = ecs.World.init(gpa);
    defer w.deinit();

    const fallback: render3d.Camera3D = .{ .position = math.Vec3.init(1.0, 2.0, 3.0), .near = 0.2, .far = 100.0 };
    const inactive = try w.spawn();
    try w.set(inactive, scene.CameraComponent{ .active = false, .fov_deg = 90.0 });
    const fb_cam = findGameCamera(&w, fallback);
    try std.testing.expectApproxEqAbs(fallback.position.x, fb_cam.position.x, 1e-5);

    const active = try w.spawn();
    try w.set(active, math.Transform3D{ .position = math.Vec3.init(4.0, 5.0, 6.0) });
    try w.set(active, scene.CameraComponent{
        .active = true,
        .projection = .orthographic,
        .ortho_zoom = 2.0,
        .near = 0.5,
        .far = 250.0,
    });
    const cam = findGameCamera(&w, fallback);
    try std.testing.expectEqual(render3d.Camera3D.Projection.orthographic, cam.projection);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), cam.ortho_half_height, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cam.near, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), cam.far, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), cam.position.x, 1e-4);
}
