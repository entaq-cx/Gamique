//! GPU `r32_uint` entity-ID picking (single-click & marquee), async readback
//! via `CopyPass.downloadTexture`, CPU ray picking fallback, selection mask
//! rasterization pass, and fullscreen selection silhouette outline pass.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const ecs = @import("gamique_ecs");
const render3d = @import("gamique_render3d");
const scene = @import("gamique_scene");
const shaders = @import("gamique_shaders");
const gizmos = @import("gizmos.zig");
const selection_mod = @import("selection.zig");

pub const EditorShaderBundle = shaders.EditorShaderBundle;

pub const PickVertUniform = extern struct {
    mvp: math.Mat4,
};

pub const PickFragUniform = extern struct {
    entity_id: u32,
    flags: u32 = 0,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

pub const MaskFragUniform = extern struct {
    mask_params: [4]f32, // x = mask weight in [0, 1]
};

pub const OutlineUniform = extern struct {
    inv_res_params: [4]f32, // xy = 1/size, z = thickness_px, w = opacity
    primary_color: [4]f32,
    secondary_color: [4]f32,
};

pub const PickDrawItem = struct {
    entity: ecs.Entity,
    model: math.Mat4,
    vertex_buffer: rhi.BufferHandle,
    index_buffer: rhi.BufferHandle,
    index_count: u32,
};

pub const PickRequest = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 1,
    h: u32 = 1,
    additive: bool = false,
    toggle: bool = false,
    active: bool = false,
};

const PendingPick = struct {
    handle: rhi.ReadbackHandle = .invalid,
    w: u32 = 0,
    h: u32 = 0,
    additive: bool = false,
    toggle: bool = false,
    gen_snapshot: []u32 = &.{},
};

pub const PickingPipeline = struct {
    gpa: Allocator,
    width: u32 = 0,
    height: u32 = 0,
    pick_format: rhi.TextureFormat = .r32_uint,
    supports_gpu_pick: bool = false,
    pick_tex: rhi.TextureHandle = .invalid,
    pick_depth: rhi.TextureHandle = .invalid,
    mask_tex: rhi.TextureHandle = .invalid,
    nearest_sampler: rhi.SamplerHandle = .invalid,

    pick_vs: rhi.ShaderHandle = .invalid,
    pick_fs: rhi.ShaderHandle = .invalid,
    pick_pipe: rhi.PipelineHandle = .invalid,

    mask_fs: rhi.ShaderHandle = .invalid,
    mask_pipe: rhi.PipelineHandle = .invalid,

    outline_vs: rhi.ShaderHandle = .invalid,
    outline_fs: rhi.ShaderHandle = .invalid,
    outline_pipe: rhi.PipelineHandle = .invalid,
    outline_target_fmt: rhi.TextureFormat = .bgra8_unorm,

    pending: ?PendingPick = null,
    primary_color: math.Color = math.Color.rgba(1.0, 0.56, 0.14, 1.0), // orange
    secondary_color: math.Color = math.Color.rgba(0.18, 0.78, 1.0, 0.9), // cyan
    thickness_px: f32 = 2.0,

    pub const pick_vertex_attributes = shaders.editor_pick_vertex_attributes;

    pub fn init(
        gpa: Allocator,
        device: *rhi.Device,
        shader_bundle: ?EditorShaderBundle,
        outline_target_fmt: rhi.TextureFormat,
    ) !PickingPipeline {
        var self: PickingPipeline = .{
            .gpa = gpa,
            .outline_target_fmt = outline_target_fmt,
            .pick_format = .r32_uint,
            .supports_gpu_pick = device.supportsTextureFormat(.r32_uint, .{ .color_target = true }),
        };
        errdefer self.deinit(device);

        self.nearest_sampler = try device.createSampler(.{
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
        });

        if (shader_bundle) |bundle| {
            try self.setShaders(device, bundle);
        }
        return self;
    }

    pub fn deinit(self: *PickingPipeline, device: *rhi.Device) void {
        self.cancelPending(device);
        self.destroyTargets(device);
        if (self.pick_pipe.isValid()) device.destroyGraphicsPipeline(self.pick_pipe);
        if (self.mask_pipe.isValid()) device.destroyGraphicsPipeline(self.mask_pipe);
        if (self.outline_pipe.isValid()) device.destroyGraphicsPipeline(self.outline_pipe);
        if (self.pick_vs.isValid()) device.destroyShader(self.pick_vs);
        if (self.pick_fs.isValid()) device.destroyShader(self.pick_fs);
        if (self.mask_fs.isValid()) device.destroyShader(self.mask_fs);
        if (self.outline_vs.isValid()) device.destroyShader(self.outline_vs);
        if (self.outline_fs.isValid()) device.destroyShader(self.outline_fs);
        if (self.nearest_sampler.isValid()) device.destroySampler(self.nearest_sampler);
        self.* = .{ .gpa = self.gpa };
    }

    pub fn cancelPending(self: *PickingPipeline, device: *rhi.Device) void {
        if (self.pending) |p| {
            self.pending = null;
            device.destroyReadback(p.handle);
            if (p.gen_snapshot.len > 0) self.gpa.free(p.gen_snapshot);
        }
    }

    fn destroyTargets(self: *PickingPipeline, device: *rhi.Device) void {
        if (self.pick_tex.isValid()) {
            device.destroyTexture(self.pick_tex);
            self.pick_tex = .invalid;
        }
        if (self.pick_depth.isValid()) {
            device.destroyTexture(self.pick_depth);
            self.pick_depth = .invalid;
        }
        if (self.mask_tex.isValid()) {
            device.destroyTexture(self.mask_tex);
            self.mask_tex = .invalid;
        }
        self.width = 0;
        self.height = 0;
    }

    pub fn ensureTargets(self: *PickingPipeline, device: *rhi.Device, w_in: u32, h_in: u32) !void {
        const w = @max(w_in, 1);
        const h = @max(h_in, 1);
        const pick_ready = !self.supports_gpu_pick or self.pick_tex.isValid();
        if (self.width == w and self.height == h and pick_ready and self.pick_depth.isValid() and self.mask_tex.isValid()) {
            return;
        }

        device.waitIdle();
        self.cancelPending(device);
        self.destroyTargets(device);

        var new_pick_tex: rhi.TextureHandle = .invalid;
        errdefer if (new_pick_tex.isValid()) device.destroyTexture(new_pick_tex);
        if (self.supports_gpu_pick) {
            new_pick_tex = try device.createTexture(.{
                .width = w,
                .height = h,
                .format = .r32_uint,
                .usage = .{ .color_target = true },
                .label = "editor.pick_id",
            });
        }

        const new_depth = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = .d32_float,
            .usage = .{ .depth_stencil_target = true },
            .label = "editor.pick_depth",
        });
        errdefer device.destroyTexture(new_depth);

        const new_mask = try device.createTexture(.{
            .width = w,
            .height = h,
            .format = .r8_unorm,
            .usage = .{ .color_target = true, .sampler = true },
            .label = "editor.selection_mask",
        });

        self.pick_tex = new_pick_tex;
        self.pick_depth = new_depth;
        self.mask_tex = new_mask;
        self.width = w;
        self.height = h;
    }

    pub fn setShaders(self: *PickingPipeline, device: *rhi.Device, bundle: EditorShaderBundle) !void {
        const pvs = try device.createShader(bundle.pick_vert);
        errdefer device.destroyShader(pvs);
        const pfs = try device.createShader(bundle.pick_frag);
        errdefer device.destroyShader(pfs);
        const ovs = try device.createShader(bundle.outline_vert);
        errdefer device.destroyShader(ovs);
        const ofs = try device.createShader(bundle.outline_frag);
        errdefer device.destroyShader(ofs);

        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(render3d.VertexPBR), .input_rate = .vertex },
        };

        var p_pipe: rhi.PipelineHandle = .invalid;
        errdefer if (p_pipe.isValid()) device.destroyGraphicsPipeline(p_pipe);
        if (self.supports_gpu_pick) {
            p_pipe = try device.createGraphicsPipeline(.{
                .vertex_shader = pvs,
                .fragment_shader = pfs,
                .vertex_buffers = &vb_layouts,
                .vertex_attributes = &pick_vertex_attributes,
                .color_targets = &.{.{ .format = .r32_uint, .blend_mode = .opaque_solid }},
                .depth_format = .d32_float,
                .depth_test = true,
                .depth_write = true,
                .depth_compare = .less,
                .cull_mode = .back,
                .front_face = .ccw,
                .label = "editor.pick_pipeline",
            });
        }

        var mfs: rhi.ShaderHandle = .invalid;
        errdefer if (mfs.isValid()) device.destroyShader(mfs);
        var m_pipe: rhi.PipelineHandle = .invalid;
        errdefer if (m_pipe.isValid()) device.destroyGraphicsPipeline(m_pipe);
        if (bundle.mask_frag) |mf_desc| {
            mfs = try device.createShader(mf_desc);
            m_pipe = try device.createGraphicsPipeline(.{
                .vertex_shader = pvs,
                .fragment_shader = mfs,
                .vertex_buffers = &vb_layouts,
                .vertex_attributes = &pick_vertex_attributes,
                .color_targets = &.{.{ .format = .r8_unorm, .blend_mode = .opaque_solid }},
                .depth_format = .d32_float,
                .depth_test = true,
                .depth_write = true,
                .depth_compare = .less,
                .cull_mode = .back,
                .front_face = .ccw,
                .label = "editor.mask_pipeline",
            });
        }

        const o_pipe = try device.createGraphicsPipeline(.{
            .vertex_shader = ovs,
            .fragment_shader = ofs,
            .color_targets = &.{.{ .format = self.outline_target_fmt, .blend_mode = .alpha_blend }},
            .depth_test = false,
            .depth_write = false,
            .cull_mode = .none,
            .label = "editor.outline_pipeline",
        });

        device.waitIdle();
        if (self.pick_pipe.isValid()) device.destroyGraphicsPipeline(self.pick_pipe);
        if (self.mask_pipe.isValid()) device.destroyGraphicsPipeline(self.mask_pipe);
        if (self.outline_pipe.isValid()) device.destroyGraphicsPipeline(self.outline_pipe);
        if (self.pick_vs.isValid()) device.destroyShader(self.pick_vs);
        if (self.pick_fs.isValid()) device.destroyShader(self.pick_fs);
        if (self.mask_fs.isValid()) device.destroyShader(self.mask_fs);
        if (self.outline_vs.isValid()) device.destroyShader(self.outline_vs);
        if (self.outline_fs.isValid()) device.destroyShader(self.outline_fs);

        self.pick_vs = pvs;
        self.pick_fs = pfs;
        self.mask_fs = mfs;
        self.outline_vs = ovs;
        self.outline_fs = ofs;
        self.pick_pipe = p_pipe;
        self.mask_pipe = m_pipe;
        self.outline_pipe = o_pipe;
    }

    pub fn drawPickPass(
        self: *const PickingPipeline,
        rp: *rhi.RenderPass,
        view_proj: math.Mat4,
        items: []const PickDrawItem,
    ) void {
        if (!self.supports_gpu_pick or !self.pick_pipe.isValid() or items.len == 0) return;
        rp.bindPipeline(self.pick_pipe);
        rp.setViewport(.{
            .width = @floatFromInt(@max(self.width, 1)),
            .height = @floatFromInt(@max(self.height, 1)),
        });
        for (items) |item| {
            if (!item.entity.isValid() or item.index_count == 0) continue;
            const vu: PickVertUniform = .{ .mvp = view_proj.mul(item.model) };
            const fu: PickFragUniform = .{ .entity_id = item.entity.index +% 1 };
            rp.bindVertexBuffers(0, &.{.{ .buffer = item.vertex_buffer, .offset = 0 }});
            rp.bindIndexBuffer(.{ .buffer = item.index_buffer, .offset = 0 }, .u32);
            rp.pushVertexUniform(0, std.mem.asBytes(&vu));
            rp.pushFragmentUniform(0, std.mem.asBytes(&fu));
            rp.drawIndexed(item.index_count, 1, 0, 0, 0);
        }
    }

    pub fn drawSelectionMaskPass(
        self: *const PickingPipeline,
        rp: *rhi.RenderPass,
        view_proj: math.Mat4,
        items: []const PickDrawItem,
        selection: *const selection_mod.SelectionManager,
    ) void {
        if (!self.mask_pipe.isValid() or items.len == 0 or selection.isEmpty()) return;
        rp.bindPipeline(self.mask_pipe);
        rp.setViewport(.{
            .width = @floatFromInt(@max(self.width, 1)),
            .height = @floatFromInt(@max(self.height, 1)),
        });
        for (items) |item| {
            if (!selection.isSelected(item.entity) or item.index_count == 0) continue;
            const weight: f32 = if (selection.isPrimary(item.entity)) 1.0 else 0.5;
            const vu: PickVertUniform = .{ .mvp = view_proj.mul(item.model) };
            const fu: MaskFragUniform = .{ .mask_params = .{ weight, 0.0, 0.0, 0.0 } };
            rp.bindVertexBuffers(0, &.{.{ .buffer = item.vertex_buffer, .offset = 0 }});
            rp.bindIndexBuffer(.{ .buffer = item.index_buffer, .offset = 0 }, .u32);
            rp.pushVertexUniform(0, std.mem.asBytes(&vu));
            rp.pushFragmentUniform(0, std.mem.asBytes(&fu));
            rp.drawIndexed(item.index_count, 1, 0, 0, 0);
        }
    }

    pub fn requestReadback(
        self: *PickingPipeline,
        device: *rhi.Device,
        cp: *rhi.CopyPass,
        req: PickRequest,
        world: ?*const ecs.World,
    ) !void {
        if (!self.supports_gpu_pick or !self.pick_tex.isValid() or self.width == 0 or self.height == 0) return;
        self.cancelPending(device);

        const cx = @min(req.x, self.width - 1);
        const cy = @min(req.y, self.height - 1);
        const cw = @max(1, @min(req.w, self.width - cx));
        const ch = @max(1, @min(req.h, self.height - cy));

        var gen_snap: []u32 = &.{};
        errdefer if (gen_snap.len > 0) self.gpa.free(gen_snap);
        if (world) |w| {
            if (w.generations.items.len > 0) {
                gen_snap = try self.gpa.dupe(u32, w.generations.items);
            }
        }

        const rh = try cp.downloadTexture(self.pick_tex, .{
            .x = cx,
            .y = cy,
            .width = cw,
            .height = ch,
        });
        self.pending = .{
            .handle = rh,
            .w = cw,
            .h = ch,
            .additive = req.additive,
            .toggle = req.toggle,
            .gen_snapshot = gen_snap,
        };
    }

    /// Polls any pending GPU pick readback and updates `selection` when ready.
    /// Always clears and destroys the pending readback on completion or error.
    pub fn pollReadback(
        self: *PickingPipeline,
        device: *rhi.Device,
        world: *const ecs.World,
        selection: *selection_mod.SelectionManager,
        block_wait: bool,
    ) !bool {
        const pend = self.pending orelse return false;
        if (block_wait) {
            device.waitReadback(pend.handle) catch |err| {
                self.cancelPending(device);
                return err;
            };
        } else {
            const st = device.pollReadback(pend.handle);
            if (st == .pending) return false;
            if (st != .ready) {
                self.cancelPending(device);
                return false;
            }
        }

        // Take ownership immediately so any allocation/readback error never leaves `self.pending` stuck.
        self.pending = null;
        defer {
            device.destroyReadback(pend.handle);
            if (pend.gen_snapshot.len > 0) self.gpa.free(pend.gen_snapshot);
        }

        const total_px = try std.math.mul(usize, pend.w, pend.h);
        const byte_len = try std.math.mul(usize, total_px, 4);
        const buf = try self.gpa.alloc(u8, byte_len);
        defer self.gpa.free(buf);
        const written = try device.readbackData(pend.handle, buf);

        const px_count = written.len / 4;
        if (px_count == 0) return false;

        if (px_count == 1) {
            const raw_id = std.mem.readInt(u32, buf[0..4], .little);
            if (raw_id == 0) {
                if (!pend.additive and !pend.toggle) selection.clearEntities();
            } else {
                const ent = resolveEntityByIndex(world, raw_id - 1, pend.gen_snapshot) orelse return true;
                if (pend.toggle) {
                    try selection.toggleEntity(ent);
                } else if (pend.additive) {
                    try selection.addEntity(ent);
                } else {
                    try selection.selectSingle(ent);
                }
            }
            return true;
        }

        // Marquee box selection: collect unique non-zero live entity IDs matching generation snapshot.
        var unique: std.ArrayList(ecs.Entity) = .empty;
        defer unique.deinit(self.gpa);
        for (0..px_count) |i| {
            const raw_id = std.mem.readInt(u32, buf[i * 4 ..][0..4], .little);
            if (raw_id == 0) continue;
            const ent = resolveEntityByIndex(world, raw_id - 1, pend.gen_snapshot) orelse continue;
            var dup = false;
            for (unique.items) |u| {
                if (u.eql(ent)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try unique.append(self.gpa, ent);
        }
        if (pend.toggle) {
            for (unique.items) |ent| try selection.toggleEntity(ent);
        } else if (pend.additive) {
            for (unique.items) |ent| try selection.addEntity(ent);
        } else {
            try selection.setEntities(unique.items);
        }
        return true;
    }

    pub fn drawOutlineComposite(self: *const PickingPipeline, rp: *rhi.RenderPass) void {
        if (!self.outline_pipe.isValid() or !self.mask_tex.isValid() or !self.nearest_sampler.isValid()) return;
        rp.bindPipeline(self.outline_pipe);
        rp.bindFragmentSamplers(0, &.{.{ .texture = self.mask_tex, .sampler = self.nearest_sampler }});
        const uni: OutlineUniform = .{
            .inv_res_params = .{
                1.0 / @as(f32, @floatFromInt(@max(self.width, 1))),
                1.0 / @as(f32, @floatFromInt(@max(self.height, 1))),
                self.thickness_px,
                1.0,
            },
            .primary_color = .{ self.primary_color.r, self.primary_color.g, self.primary_color.b, self.primary_color.a },
            .secondary_color = .{ self.secondary_color.r, self.secondary_color.g, self.secondary_color.b, self.secondary_color.a },
        };
        rp.pushFragmentUniform(0, std.mem.asBytes(&uni));
        rp.draw(3, 1, 0, 0);
    }
};

fn resolveEntityByIndex(world: *const ecs.World, index: u32, gen_snapshot: []const u32) ?ecs.Entity {
    if (index >= world.generations.items.len) return null;
    if (!world.alive.items[index]) return null;
    const live_gen = world.generations.items[index];
    if (gen_snapshot.len > 0) {
        if (index >= gen_snapshot.len or gen_snapshot[index] != live_gen) return null;
    }
    return .{ .index = index, .generation = live_gen };
}

/// Immediate CPU ray-vs-bounding-sphere picking fallback (also used by headless tests & gizmo surface snap).
pub fn pickCpuRay(world: *const ecs.World, ray: gizmos.Ray) ?ecs.Entity {
    var best_ent: ?ecs.Entity = null;
    var best_t: f32 = std.math.inf(f32);

    if (world.storeConst(math.Transform3D)) |ts| {
        const ents = ts.entities();
        const vals = ts.valuesConst();
        for (ents, vals) |e, tx| {
            if (!world.isAlive(e)) continue;
            var pos = tx.position;
            var sc = tx.scale;
            if (world.storeConst(scene.GlobalTransform3D)) |gs| {
                if (gs.getConst(e)) |gt| {
                    pos = gt.world_pos;
                    sc = gt.world_scale;
                }
            }
            const rad = @max(0.5, @max(@abs(sc.x), @max(@abs(sc.y), @abs(sc.z))) * 0.75);
            const oc = ray.origin.sub(pos);
            const b = oc.dot(ray.dir);
            const c = oc.dot(oc) - rad * rad;
            const disc = b * b - c;
            if (disc < 0.0) continue;
            const t = -b - @sqrt(disc);
            if (t >= 0.0 and t < best_t) {
                best_t = t;
                best_ent = e;
            }
        }
    }
    return best_ent;
}

test "PickingPipeline GPU r32_uint readback validates generations, supports marquee toggle, and falls back on CPU ray" {
    const platform = @import("gamique_platform");
    const gpa = std.testing.allocator;

    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(gpa, &win, .{});
    defer dev.deinit();

    var w = ecs.World.init(gpa);
    defer w.deinit();
    const e1 = try w.spawn();
    try w.set(e1, math.Transform3D{ .position = math.Vec3.init(0, 0, -5) });
    const e2 = try w.spawn();
    try w.set(e2, math.Transform3D{ .position = math.Vec3.init(4, 0, -5) });

    // CPU ray hit check
    const hit_e1 = pickCpuRay(&w, .{ .origin = math.Vec3.init(0, 0, 0), .dir = math.Vec3.init(0, 0, -1) });
    try std.testing.expect(hit_e1 != null and hit_e1.?.eql(e1));
    const miss = pickCpuRay(&w, .{ .origin = math.Vec3.init(0, 10, 0), .dir = math.Vec3.init(0, 0, -1) });
    try std.testing.expect(miss == null);

    // GPU r32_uint readback marquee selection & toggle check
    var pipe = try PickingPipeline.init(gpa, &dev, null, dev.swapchainFormat());
    defer pipe.deinit(&dev);
    try pipe.ensureTargets(&dev, 4, 4);

    var pixels: [16]u32 = @splat(0);
    pixels[0] = e1.index + 1;
    pixels[1] = e2.index + 1;

    var sel = selection_mod.SelectionManager.init(gpa);
    defer sel.deinit();

    var cmd = try dev.beginCommandBuffer();
    var cp = try dev.beginCopyPass(&cmd);
    try cp.uploadTexture(pipe.pick_tex, .{ .width = 4, .height = 4 }, std.mem.sliceAsBytes(&pixels));
    try pipe.requestReadback(&dev, &cp, .{ .x = 0, .y = 0, .w = 2, .h = 1 }, &w);
    cp.end();
    try dev.submit(&cmd);

    try std.testing.expect(try pipe.pollReadback(&dev, &w, &sel, true));
    try std.testing.expectEqual(@as(usize, 2), sel.count());
    try std.testing.expect(sel.isSelected(e1));
    try std.testing.expect(sel.isSelected(e2));

    // Marquee toggle removes already-selected entities
    var cmd2 = try dev.beginCommandBuffer();
    var cp2 = try dev.beginCopyPass(&cmd2);
    try pipe.requestReadback(&dev, &cp2, .{ .x = 0, .y = 0, .w = 2, .h = 1, .toggle = true }, &w);
    cp2.end();
    try dev.submit(&cmd2);
    try std.testing.expect(try pipe.pollReadback(&dev, &w, &sel, true));
    try std.testing.expectEqual(@as(usize, 0), sel.count());

    // Slot reuse between requestReadback and pollReadback must be rejected by gen_snapshot
    var cmd3 = try dev.beginCommandBuffer();
    var cp3 = try dev.beginCopyPass(&cmd3);
    try pipe.requestReadback(&dev, &cp3, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, &w);
    cp3.end();
    try dev.submit(&cmd3);
    _ = w.despawn(e1);
    const e1_reused = try w.spawn();
    try std.testing.expectEqual(e1.index, e1_reused.index);
    try std.testing.expect(try pipe.pollReadback(&dev, &w, &sel, true));
    try std.testing.expectEqual(@as(usize, 0), sel.count());
}
