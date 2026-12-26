//! Multi-Channel Signed Distance Field (MSDF) scalable text layout & GPU renderer.
//!
//! Includes:
//! - Built-in procedural geometric ASCII (`32..126`) MSDF/MTSDF atlas generator
//!   (`MsdfFont.initBuiltinAscii`) with zero external asset files required.
//! - Standard `msdf-atlas-gen` JSON + RGBA8 atlas loader (`MsdfFont.loadFromMsdfJson`).
//! - Word-wrapping, alignment (`left`, `center`, `right`), kerning, drop shadow,
//!   and crisp outline rendering (`MsdfTextRenderer`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const atlas_mod = @import("atlas.zig");
const batcher_mod = @import("batcher.zig");

pub const GlyphMetrics = struct {
    codepoint: u21,
    advance: f32,
    /// `[left, bottom, right, top]` in normalized em units (baseline = 0, ascender > 0).
    plane_bounds: [4]f32,
    uv_rect: atlas_mod.UvRect,
};

pub const FontMetrics = struct {
    line_height: f32 = 1.2,
    ascender: f32 = 0.85,
    descender: f32 = -0.2,
    px_range: f32 = 4.0,
    atlas_width: u32 = 512,
    atlas_height: u32 = 256,
};

/// Per-glyph GPU instance payload (64 bytes, 16-byte aligned).
pub const GlyphInstance = extern struct {
    pos_size: [4]f32, // x, y, w, h
    uv_rect: [4]f32, // u0, v0, u1, v1
    color: math.Color,
    outline_color: math.Color,
};

comptime {
    std.debug.assert(@sizeOf(GlyphInstance) == 64);
}

pub const MsdfUniformVert = extern struct {
    view_proj: math.Mat4,
};

pub const MsdfUniformFrag = extern struct {
    /// `(atlas_w, atlas_h, px_range, outline_width_norm)`
    params: [4]f32,
};

pub const MsdfShaderBundle = struct {
    vertex: rhi.ShaderDesc,
    fragment: rhi.ShaderDesc,
};

pub const TextAlign = enum {
    left,
    center,
    right,
};

pub const TextSpace = enum {
    screen,
    world,
};

pub const TextStyle = struct {
    font_size: f32 = 24.0,
    color: math.Color = math.Color.white,
    outline_color: math.Color = math.Color.transparent,
    outline_width: f32 = 0.0,
    shadow_offset: math.Vec2 = math.Vec2.zero,
    shadow_color: math.Color = math.Color.transparent,
    align_mode: TextAlign = .left,
    max_width: ?f32 = null,
    line_height_scale: f32 = 1.0,
    letter_spacing: f32 = 0.0,
    y_down: bool = true,
};

pub const TextMetrics = struct {
    width: f32 = 0.0,
    height: f32 = 0.0,
    line_count: u32 = 0,
    glyph_count: u32 = 0,
};

const KerningKey = struct {
    left: u21,
    right: u21,
};

pub const MsdfFont = struct {
    gpa: Allocator,
    metrics: FontMetrics,
    glyphs: std.AutoHashMapUnmanaged(u21, GlyphMetrics) = .{},
    kerning: std.AutoHashMapUnmanaged(KerningKey, f32) = .{},
    texture: rhi.TextureHandle = .invalid,
    pixels: []u8,
    dirty: bool = false,

    pub fn deinit(self: *MsdfFont, device: *rhi.Device) void {
        if (self.texture.isValid()) {
            device.destroyTexture(self.texture);
            self.texture = .invalid;
        }
        self.glyphs.deinit(self.gpa);
        self.kerning.deinit(self.gpa);
        self.gpa.free(self.pixels);
    }

    pub inline fn getGlyph(self: *const MsdfFont, codepoint: u21) ?GlyphMetrics {
        return self.glyphs.get(codepoint) orelse self.glyphs.get('?');
    }

    pub inline fn getKerning(self: *const MsdfFont, left: u21, right: u21) f32 {
        return self.kerning.get(.{ .left = left, .right = right }) orelse 0.0;
    }

    pub fn uploadIfDirty(self: *MsdfFont, copy_pass: *rhi.CopyPass) !void {
        if (!self.dirty) return;
        try copy_pass.uploadTexture(
            self.texture,
            .{ .width = self.metrics.atlas_width, .height = self.metrics.atlas_height, .cycle = true },
            self.pixels,
        );
        self.dirty = false;
    }

    /// Generates a self-contained crisp geometric sans-serif MSDF atlas for ASCII `32..126`.
    pub fn initBuiltinAscii(gpa: Allocator, device: *rhi.Device) !MsdfFont {
        const atlas_w: u32 = 512;
        const atlas_h: u32 = 256;
        const cell_w: u32 = 28;
        const cell_h: u32 = 28;
        const cols: u32 = atlas_w / cell_w; // 18 cols * 6 rows = 108 slots (>= 95 ASCII)
        const px_range: f32 = 4.0;
        const margin_px: f32 = 4.0;

        const pixels = try gpa.alloc(u8, @as(usize, atlas_w) * @as(usize, atlas_h) * 4);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);

        const tex = try device.createTexture(.{
            .width = atlas_w,
            .height = atlas_h,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "render2d.msdf_builtin_ascii",
        });
        errdefer device.destroyTexture(tex);

        var font: MsdfFont = .{
            .gpa = gpa,
            .metrics = .{
                .line_height = 1.25,
                .ascender = 0.85,
                .descender = -0.2,
                .px_range = px_range,
                .atlas_width = atlas_w,
                .atlas_height = atlas_h,
            },
            .texture = tex,
            .pixels = pixels,
            .dirty = true,
        };
        errdefer font.glyphs.deinit(gpa);

        const inner_w = @as(f32, @floatFromInt(cell_w)) - 2.0 * margin_px;
        const inner_h = @as(f32, @floatFromInt(cell_h)) - 2.0 * margin_px;

        var cp: u21 = 32;
        while (cp <= 126) : (cp += 1) {
            const slot: u32 = @intCast(cp - 32);
            const gx = (slot % cols) * cell_w;
            const gy = (slot / cols) * cell_h;

            const strokes = builtinGlyphStrokes(@intCast(cp));
            const advance = builtinGlyphAdvance(@intCast(cp));

            // Rasterize analytical MSDF channels into cell [gx..gx+cell_w, gy..gy+cell_h]
            for (0..cell_h) |ly| {
                for (0..cell_w) |lx| {
                    const px_center_x = @as(f32, @floatFromInt(lx)) + 0.5;
                    const px_center_y = @as(f32, @floatFromInt(ly)) + 0.5;
                    // Normalized glyph coordinates: x in [0, 1], y in [-0.15, 1.0] (y=0 baseline, y=0.85 cap)
                    const ux = (px_center_x - margin_px) / inner_w;
                    const uy = 1.0 - (px_center_y - margin_px) / inner_h;

                    const sample = evalMsdfStrokes(strokes, ux, uy, inner_w);
                    const dst_idx = (@as(usize, gy + @as(u32, @intCast(ly))) * atlas_w + (gx + @as(u32, @intCast(lx)))) * 4;

                    pixels[dst_idx + 0] = encodeSdfByte(sample.r, px_range);
                    pixels[dst_idx + 1] = encodeSdfByte(sample.g, px_range);
                    pixels[dst_idx + 2] = encodeSdfByte(sample.b, px_range);
                    pixels[dst_idx + 3] = encodeSdfByte(sample.a, px_range);
                }
            }

            const uv = atlas_mod.UvRect.fromPixelRect(
                .{ .x = gx, .y = gy, .w = cell_w, .h = cell_h },
                atlas_w,
                atlas_h,
                false,
            );
            const pad_em_x = (margin_px / inner_w) * 0.65;
            const pad_em_y = (margin_px / inner_h) * 0.85;
            try font.glyphs.put(gpa, cp, .{
                .codepoint = cp,
                .advance = advance,
                .plane_bounds = .{
                    -pad_em_x,
                    -pad_em_y,
                    0.65 + pad_em_x,
                    0.85 + pad_em_y,
                },
                .uv_rect = uv,
            });
        }

        return font;
    }

    fn validateJsonCodepoint(raw: u32) !u21 {
        if (raw > 0x10FFFF) return error.InvalidCodepoint;
        const cp: u21 = @intCast(raw);
        if (cp >= 0xD800 and cp <= 0xDFFF) return error.InvalidCodepoint;
        return cp;
    }

    /// Parses an external `msdf-atlas-gen` JSON descriptor + preloaded RGBA8 pixel buffer.
    pub fn loadFromMsdfJson(
        gpa: Allocator,
        device: *rhi.Device,
        json_bytes: []const u8,
        rgba_pixels: []const u8,
        atlas_width: u32,
        atlas_height: u32,
    ) !MsdfFont {
        if (atlas_width == 0 or atlas_height == 0) return error.InvalidAtlasDimensions;
        const pixel_count = std.math.mul(usize, atlas_width, atlas_height) catch return error.InvalidPixelBuffer;
        const expected_len = std.math.mul(usize, pixel_count, 4) catch return error.InvalidPixelBuffer;
        if (rgba_pixels.len < expected_len) return error.InvalidPixelBuffer;

        const JsonBounds = struct {
            left: f32 = 0.0,
            bottom: f32 = 0.0,
            right: f32 = 0.0,
            top: f32 = 0.0,
        };
        const JsonAtlas = struct {
            distanceRange: f32 = 4.0,
            width: u32 = 0,
            height: u32 = 0,
            yOrigin: []const u8 = "bottom",
        };
        const JsonMetrics = struct {
            lineHeight: f32 = 1.2,
            ascender: f32 = 0.85,
            descender: f32 = -0.2,
        };
        const JsonGlyph = struct {
            unicode: u32,
            advance: f32 = 0.5,
            planeBounds: ?JsonBounds = null,
            atlasBounds: ?JsonBounds = null,
        };
        const JsonKerning = struct {
            unicode1: u32,
            unicode2: u32,
            advance: f32,
        };
        const JsonRoot = struct {
            atlas: JsonAtlas = .{},
            metrics: JsonMetrics = .{},
            glyphs: []const JsonGlyph = &.{},
            kerning: []const JsonKerning = &.{},
        };

        var parsed = try std.json.parseFromSlice(JsonRoot, gpa, json_bytes, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const root = parsed.value;

        if ((root.atlas.width != 0 and root.atlas.width != atlas_width) or
            (root.atlas.height != 0 and root.atlas.height != atlas_height))
        {
            return error.AtlasDimensionMismatch;
        }
        if (!std.math.isFinite(root.atlas.distanceRange) or root.atlas.distanceRange <= 0.0) {
            return error.InvalidFontMetrics;
        }

        // Validate all glyph and kerning codepoints before allocating pixels or GPU textures.
        for (root.glyphs) |g| {
            _ = try validateJsonCodepoint(g.unicode);
        }
        for (root.kerning) |k| {
            _ = try validateJsonCodepoint(k.unicode1);
            _ = try validateJsonCodepoint(k.unicode2);
        }

        const fw: f32 = @floatFromInt(atlas_width);
        const fh: f32 = @floatFromInt(atlas_height);
        const y_bottom = std.mem.eql(u8, root.atlas.yOrigin, "bottom");

        const owned_pixels = try gpa.dupe(u8, rgba_pixels[0..expected_len]);
        errdefer gpa.free(owned_pixels);

        const tex = try device.createTexture(.{
            .width = atlas_width,
            .height = atlas_height,
            .format = .rgba8_unorm,
            .usage = .{ .sampler = true },
            .label = "render2d.msdf_json_atlas",
        });
        errdefer device.destroyTexture(tex);

        var font: MsdfFont = .{
            .gpa = gpa,
            .metrics = .{
                .line_height = root.metrics.lineHeight,
                .ascender = root.metrics.ascender,
                .descender = root.metrics.descender,
                .px_range = root.atlas.distanceRange,
                .atlas_width = atlas_width,
                .atlas_height = atlas_height,
            },
            .texture = tex,
            .pixels = owned_pixels,
            .dirty = true,
        };
        errdefer {
            font.glyphs.deinit(gpa);
            font.kerning.deinit(gpa);
        }

        for (root.glyphs) |g| {
            const cp = try validateJsonCodepoint(g.unicode);
            const pb = g.planeBounds orelse JsonBounds{};
            const ab = g.atlasBounds orelse JsonBounds{};
            const uv: atlas_mod.UvRect = if (y_bottom) .{
                .u0 = ab.left / fw,
                .v0 = 1.0 - (ab.top / fh),
                .u1 = ab.right / fw,
                .v1 = 1.0 - (ab.bottom / fh),
            } else .{
                .u0 = ab.left / fw,
                .v0 = ab.top / fh,
                .u1 = ab.right / fw,
                .v1 = ab.bottom / fh,
            };

            try font.glyphs.put(gpa, cp, .{
                .codepoint = cp,
                .advance = g.advance,
                .plane_bounds = .{ pb.left, pb.bottom, pb.right, pb.top },
                .uv_rect = uv,
            });
        }

        for (root.kerning) |k| {
            const left_cp = try validateJsonCodepoint(k.unicode1);
            const right_cp = try validateJsonCodepoint(k.unicode2);
            try font.kerning.put(gpa, .{
                .left = left_cp,
                .right = right_cp,
            }, k.advance);
        }

        return font;
    }
};

const MsdfBatch = struct {
    texture: rhi.TextureHandle,
    px_range: f32,
    atlas_w: f32,
    atlas_h: f32,
    outline_width: f32,
    space: TextSpace,
    first_instance: u32,
    instance_count: u32,
};

pub const MsdfTextRenderer = struct {
    gpa: Allocator,
    quad_vb: rhi.BufferHandle = .invalid,
    quad_ib: rhi.BufferHandle = .invalid,
    quad_uploaded: bool = false,
    instance_vb: rhi.BufferHandle = .invalid,
    instance_capacity: u32 = 0,
    sampler: rhi.SamplerHandle = .invalid,

    vs: rhi.ShaderHandle = .invalid,
    fs: rhi.ShaderHandle = .invalid,
    pipeline: rhi.PipelineHandle = .invalid,
    target_color_format: rhi.TextureFormat = .bgra8_unorm,
    target_depth_format: ?rhi.TextureFormat = null,
    target_sample_count: rhi.SampleCount = .x1,

    instances: std.ArrayList(GlyphInstance) = .empty,
    batches: std.ArrayList(MsdfBatch) = .empty,
    line_ranges_scratch: std.ArrayList(LineSpan) = .empty,

    const unit_quad_verts = [_]batcher_mod.QuadVertex{
        .{ .pos = .{ 0.0, 0.0 }, .uv = .{ 0.0, 0.0 } },
        .{ .pos = .{ 1.0, 0.0 }, .uv = .{ 1.0, 0.0 } },
        .{ .pos = .{ 1.0, 1.0 }, .uv = .{ 1.0, 1.0 } },
        .{ .pos = .{ 0.0, 1.0 }, .uv = .{ 0.0, 1.0 } },
    };
    const unit_quad_indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    pub const vertex_attributes = [_]rhi.VertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(batcher_mod.QuadVertex, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = .float2, .offset = @offsetOf(batcher_mod.QuadVertex, "uv") },
        .{ .location = 2, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(GlyphInstance, "pos_size") },
        .{ .location = 3, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(GlyphInstance, "uv_rect") },
        .{ .location = 4, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(GlyphInstance, "color") },
        .{ .location = 5, .buffer_slot = 1, .format = .float4, .offset = @offsetOf(GlyphInstance, "outline_color") },
    };

    pub fn init(gpa: Allocator, device: *rhi.Device, shaders: ?MsdfShaderBundle) !MsdfTextRenderer {
        var self: MsdfTextRenderer = .{
            .gpa = gpa,
            .target_color_format = device.swapchainFormat(),
        };
        errdefer self.deinit(device);

        self.quad_vb = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_verts)),
            .usage = .{ .vertex = true },
            .label = "render2d.msdf_quad_vb",
        });
        self.quad_ib = try device.createBuffer(.{
            .size = @sizeOf(@TypeOf(unit_quad_indices)),
            .usage = .{ .index = true },
            .label = "render2d.msdf_quad_ib",
        });
        self.sampler = try device.createSampler(.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .label = "render2d.msdf_linear",
        });

        try self.ensureInstanceCapacity(device, 1024);

        if (shaders) |bundle| {
            try self.setShaders(device, bundle);
        }
        return self;
    }

    pub fn deinit(self: *MsdfTextRenderer, device: *rhi.Device) void {
        if (self.pipeline.isValid()) {
            device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = .invalid;
        }
        if (self.vs.isValid()) {
            device.destroyShader(self.vs);
            self.vs = .invalid;
        }
        if (self.fs.isValid()) {
            device.destroyShader(self.fs);
            self.fs = .invalid;
        }
        if (self.sampler.isValid()) {
            device.destroySampler(self.sampler);
            self.sampler = .invalid;
        }
        if (self.instance_vb.isValid()) {
            device.destroyBuffer(self.instance_vb);
            self.instance_vb = .invalid;
            self.instance_capacity = 0;
        }
        if (self.quad_ib.isValid()) {
            device.destroyBuffer(self.quad_ib);
            self.quad_ib = .invalid;
        }
        if (self.quad_vb.isValid()) {
            device.destroyBuffer(self.quad_vb);
            self.quad_vb = .invalid;
        }

        self.instances.deinit(self.gpa);
        self.batches.deinit(self.gpa);
        self.line_ranges_scratch.deinit(self.gpa);
    }

    pub fn setShaders(self: *MsdfTextRenderer, device: *rhi.Device, bundle: MsdfShaderBundle) !void {
        const new_vs = try device.createShader(bundle.vertex);
        errdefer device.destroyShader(new_vs);

        const new_fs = try device.createShader(bundle.fragment);
        errdefer device.destroyShader(new_fs);

        const new_pipe = try buildPipeline(
            device,
            new_vs,
            new_fs,
            self.target_color_format,
            self.target_depth_format,
            self.target_sample_count,
        );

        device.waitIdle();
        if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
        if (self.vs.isValid()) device.destroyShader(self.vs);
        if (self.fs.isValid()) device.destroyShader(self.fs);

        self.vs = new_vs;
        self.fs = new_fs;
        self.pipeline = new_pipe;
    }

    pub fn configureTarget(
        self: *MsdfTextRenderer,
        device: *rhi.Device,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !void {
        if (color_format == self.target_color_format and
            depth_format == self.target_depth_format and
            sample_count == self.target_sample_count)
        {
            return;
        }
        device.waitIdle();
        if (self.vs.isValid() and self.fs.isValid()) {
            const new_pipe = try buildPipeline(device, self.vs, self.fs, color_format, depth_format, sample_count);
            if (self.pipeline.isValid()) device.destroyGraphicsPipeline(self.pipeline);
            self.pipeline = new_pipe;
        }
        self.target_color_format = color_format;
        self.target_depth_format = depth_format;
        self.target_sample_count = sample_count;
    }

    fn buildPipeline(
        device: *rhi.Device,
        vs: rhi.ShaderHandle,
        fs: rhi.ShaderHandle,
        color_format: rhi.TextureFormat,
        depth_format: ?rhi.TextureFormat,
        sample_count: rhi.SampleCount,
    ) !rhi.PipelineHandle {
        const vb_layouts = [_]rhi.VertexBufferLayout{
            .{ .slot = 0, .stride = @sizeOf(batcher_mod.QuadVertex), .input_rate = .vertex },
            .{ .slot = 1, .stride = @sizeOf(GlyphInstance), .input_rate = .instance },
        };
        return device.createGraphicsPipeline(.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_buffers = &vb_layouts,
            .vertex_attributes = &vertex_attributes,
            .topology = .triangle_list,
            .cull_mode = .none,
            .sample_count = sample_count,
            .depth_test = false,
            .depth_write = false,
            .color_format = color_format,
            .depth_format = depth_format,
            .blend_mode = .alpha_blend,
            .label = "render2d.msdf_text_pipeline",
        });
    }

    fn ensureInstanceCapacity(self: *MsdfTextRenderer, device: *rhi.Device, needed: u32) !void {
        if (needed <= self.instance_capacity) return;
        const doubled = std.math.mul(u32, self.instance_capacity, 2) catch needed;
        const new_cap = @max(needed, @max(doubled, 1024));
        const byte_size = std.math.mul(u32, new_cap, @sizeOf(GlyphInstance)) catch return rhi.Error.ResourceCreationFailed;
        const new_vb = try device.createBuffer(.{
            .size = byte_size,
            .usage = .{ .vertex = true },
            .label = "render2d.msdf_instance_vb",
        });
        if (self.instance_vb.isValid()) device.destroyBuffer(self.instance_vb);
        self.instance_vb = new_vb;
        self.instance_capacity = new_cap;
    }

    pub fn beginFrame(self: *MsdfTextRenderer) void {
        self.instances.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
    }

    pub inline fn queuedCount(self: *const MsdfTextRenderer) usize {
        return self.instances.items.len;
    }

    pub fn measureText(self: *MsdfTextRenderer, font: *const MsdfFont, text: []const u8, style: TextStyle) TextMetrics {
        self.line_ranges_scratch.clearRetainingCapacity();
        layoutLines(self.gpa, font, text, style, &self.line_ranges_scratch) catch return .{};

        var max_w: f32 = 0.0;
        var glyph_count: u32 = 0;
        for (self.line_ranges_scratch.items) |line| {
            max_w = @max(max_w, line.width);
            glyph_count += line.glyph_count;
        }
        const line_h = font.metrics.line_height * style.font_size * style.line_height_scale;
        return .{
            .width = max_w,
            .height = @as(f32, @floatFromInt(self.line_ranges_scratch.items.len)) * line_h,
            .line_count = @intCast(self.line_ranges_scratch.items.len),
            .glyph_count = glyph_count,
        };
    }

    pub fn drawText(
        self: *MsdfTextRenderer,
        font: *const MsdfFont,
        text: []const u8,
        pos: math.Vec2,
        style: TextStyle,
    ) void {
        self.drawTextInSpace(font, text, pos, style, .screen);
    }

    pub fn drawWorldText(
        self: *MsdfTextRenderer,
        font: *const MsdfFont,
        text: []const u8,
        pos: math.Vec2,
        style: TextStyle,
    ) void {
        self.drawTextInSpace(font, text, pos, style, .world);
    }

    fn drawTextInSpace(
        self: *MsdfTextRenderer,
        font: *const MsdfFont,
        text: []const u8,
        pos: math.Vec2,
        style: TextStyle,
        space: TextSpace,
    ) void {
        if (text.len == 0) return;

        self.line_ranges_scratch.clearRetainingCapacity();
        layoutLines(self.gpa, font, text, style, &self.line_ranges_scratch) catch return;

        const has_shadow = style.shadow_color.a > 0.001 and
            (style.shadow_offset.x != 0.0 or style.shadow_offset.y != 0.0);

        if (has_shadow) {
            self.emitTextPass(font, text, pos.add(style.shadow_offset), style, style.shadow_color, math.Color.transparent, 0.0, space);
        }
        self.emitTextPass(font, text, pos, style, style.color, style.outline_color, style.outline_width, space);
    }

    fn emitTextPass(
        self: *MsdfTextRenderer,
        font: *const MsdfFont,
        text: []const u8,
        pos: math.Vec2,
        style: TextStyle,
        color: math.Color,
        outline_color: math.Color,
        outline_width: f32,
        space: TextSpace,
    ) void {
        const start_instance: u32 = @intCast(self.instances.items.len);
        const fs = style.font_size;
        const line_h = font.metrics.line_height * fs * style.line_height_scale;
        const y_sign: f32 = if (style.y_down) 1.0 else -1.0;

        for (self.line_ranges_scratch.items, 0..) |line, line_idx| {
            const align_off: f32 = switch (style.align_mode) {
                .left => 0.0,
                .center => -line.width * 0.5,
                .right => -line.width,
            };
            const base_y = pos.y + y_sign * (@as(f32, @floatFromInt(line_idx)) * line_h + font.metrics.ascender * fs);
            var pen_x = pos.x + align_off;
            var prev_cp: ?u21 = null;

            const slice = text[line.start..line.end];
            var idx: usize = 0;
            while (idx < slice.len) {
                const decoded = nextUtf8Codepoint(slice, idx);
                const cp = decoded.cp;
                idx = decoded.next_idx;

                if (cp == '\r') continue;
                if (cp == '\t') {
                    pen_x += tabAdvance(font, style);
                    prev_cp = null;
                    continue;
                }
                if (prev_cp) |p| {
                    pen_x += font.getKerning(p, cp) * fs;
                }
                const g = font.getGlyph(cp) orelse {
                    prev_cp = cp;
                    continue;
                };

                const pl = g.plane_bounds[0];
                const pb = g.plane_bounds[1];
                const pr = g.plane_bounds[2];
                const pt = g.plane_bounds[3];

                if (pr > pl and pt > pb) {
                    const x0 = pen_x + pl * fs;
                    const x1 = pen_x + pr * fs;
                    const y0 = if (style.y_down) base_y - pt * fs else base_y + pb * fs;
                    const y1 = if (style.y_down) base_y - pb * fs else base_y + pt * fs;
                    // `unit_quad_verts` maps `corner_pos.y = 0` -> `uv_rect.v0` and `corner_pos.y = 1` -> `uv_rect.v1`.
                    // In Y-up (`y_down = false`), `y0` is the visual bottom and `y1` is the visual top, so flip V.
                    const uv_rect = if (style.y_down) g.uv_rect else g.uv_rect.flipY();

                    self.instances.append(self.gpa, .{
                        .pos_size = .{ x0, y0, x1 - x0, y1 - y0 },
                        .uv_rect = uv_rect.toArray(),
                        .color = color,
                        .outline_color = outline_color,
                    }) catch break;
                }

                pen_x += g.advance * fs + style.letter_spacing;
                prev_cp = cp;
            }
        }

        const count: u32 = @intCast(self.instances.items.len - start_instance);
        if (count == 0) return;

        // Merge with previous batch if identical font/outline/space state
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            if (last.texture.eql(font.texture) and
                last.space == space and
                @abs(last.outline_width - outline_width) < 1e-4 and
                @abs(last.px_range - font.metrics.px_range) < 1e-4)
            {
                last.instance_count += count;
                return;
            }
        }

        self.batches.append(self.gpa, .{
            .texture = font.texture,
            .px_range = font.metrics.px_range,
            .atlas_w = @floatFromInt(font.metrics.atlas_width),
            .atlas_h = @floatFromInt(font.metrics.atlas_height),
            .outline_width = outline_width,
            .space = space,
            .first_instance = start_instance,
            .instance_count = count,
        }) catch {};
    }

    pub fn upload(self: *MsdfTextRenderer, device: *rhi.Device, copy_pass: *rhi.CopyPass) !void {
        if (!self.quad_uploaded) {
            try copy_pass.uploadBuffer(self.quad_vb, 0, std.mem.sliceAsBytes(&unit_quad_verts));
            try copy_pass.uploadBuffer(self.quad_ib, 0, std.mem.sliceAsBytes(&unit_quad_indices));
            self.quad_uploaded = true;
        }
        if (self.instances.items.len == 0) return;

        try self.ensureInstanceCapacity(device, @intCast(self.instances.items.len));
        try copy_pass.uploadBufferWithCycle(
            self.instance_vb,
            0,
            std.mem.sliceAsBytes(self.instances.items),
            true,
        );
    }

    pub fn render(
        self: *const MsdfTextRenderer,
        pass: *rhi.RenderPass,
        view_proj: math.Mat4,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        self.renderWithWorld(pass, view_proj, view_proj, viewport_w, viewport_h);
    }

    pub fn renderWithWorld(
        self: *const MsdfTextRenderer,
        pass: *rhi.RenderPass,
        screen_view_proj: math.Mat4,
        world_view_proj: math.Mat4,
        viewport_w: u32,
        viewport_h: u32,
    ) void {
        if (!self.pipeline.isValid() or self.batches.items.len == 0) return;

        pass.bindPipeline(self.pipeline);
        pass.setViewport(.{
            .width = @floatFromInt(viewport_w),
            .height = @floatFromInt(viewport_h),
        });

        const bindings = [_]rhi.BufferBinding{
            .{ .buffer = self.quad_vb, .offset = 0 },
            .{ .buffer = self.instance_vb, .offset = 0 },
        };
        pass.bindVertexBuffers(0, &bindings);
        pass.bindIndexBuffer(.{ .buffer = self.quad_ib, .offset = 0 }, .u16);

        var active_space: ?TextSpace = null;
        for (self.batches.items) |batch| {
            if (active_space == null or active_space.? != batch.space) {
                const vu: MsdfUniformVert = .{
                    .view_proj = switch (batch.space) {
                        .screen => screen_view_proj,
                        .world => world_view_proj,
                    },
                };
                pass.pushVertexUniform(0, std.mem.asBytes(&vu));
                active_space = batch.space;
            }

            const fu: MsdfUniformFrag = .{
                .params = .{
                    batch.atlas_w,
                    batch.atlas_h,
                    batch.px_range,
                    std.math.clamp(batch.outline_width, 0.0, 0.45),
                },
            };
            pass.pushFragmentUniform(0, std.mem.asBytes(&fu));
            pass.bindFragmentSamplers(0, &.{.{ .texture = batch.texture, .sampler = self.sampler }});
            pass.drawIndexed(6, batch.instance_count, 0, 0, batch.first_instance);
        }
    }

    /// Appends MSDF glyph instances for `text` directly into `out_instances` using `gpa`,
    /// returning the number of instances emitted.
    pub fn layoutTextInstances(
        self: *MsdfTextRenderer,
        gpa: Allocator,
        font: *const MsdfFont,
        text: []const u8,
        pos: math.Vec2,
        style: TextStyle,
        out_instances: *std.ArrayList(GlyphInstance),
    ) !u32 {
        if (text.len == 0) return 0;
        self.line_ranges_scratch.clearRetainingCapacity();
        try layoutLines(self.gpa, font, text, style, &self.line_ranges_scratch);
        if (self.line_ranges_scratch.items.len == 0) return 0;

        const start_len = out_instances.items.len;
        const fs = style.font_size;
        const line_h = font.metrics.line_height * fs * style.line_height_scale;
        const y_sign: f32 = if (style.y_down) 1.0 else -1.0;

        for (self.line_ranges_scratch.items, 0..) |line, line_idx| {
            const align_off: f32 = switch (style.align_mode) {
                .left => 0.0,
                .center => -line.width * 0.5,
                .right => -line.width,
            };
            const base_y = pos.y + y_sign * (@as(f32, @floatFromInt(line_idx)) * line_h + font.metrics.ascender * fs);
            var pen_x = pos.x + align_off;
            var prev_cp: ?u21 = null;

            const slice = text[line.start..line.end];
            var idx: usize = 0;
            while (idx < slice.len) {
                const decoded = nextUtf8Codepoint(slice, idx);
                const cp = decoded.cp;
                idx = decoded.next_idx;
                if (cp == '\r') continue;
                if (cp == '\t') {
                    pen_x += tabAdvance(font, style);
                    prev_cp = null;
                    continue;
                }
                if (prev_cp) |p| pen_x += font.getKerning(p, cp) * fs;
                const g = font.getGlyph(cp) orelse {
                    prev_cp = cp;
                    continue;
                };
                const pl = g.plane_bounds[0];
                const pb = g.plane_bounds[1];
                const pr = g.plane_bounds[2];
                const pt = g.plane_bounds[3];
                if (pr > pl and pt > pb) {
                    const x0 = pen_x + pl * fs;
                    const x1 = pen_x + pr * fs;
                    const y0 = if (style.y_down) base_y - pt * fs else base_y + pb * fs;
                    const y1 = if (style.y_down) base_y - pb * fs else base_y + pt * fs;
                    const uv_rect = if (style.y_down) g.uv_rect else g.uv_rect.flipY();
                    try out_instances.append(gpa, .{
                        .pos_size = .{ x0, y0, x1 - x0, y1 - y0 },
                        .uv_rect = uv_rect.toArray(),
                        .color = style.color,
                        .outline_color = style.outline_color,
                    });
                }
                pen_x += g.advance * fs + style.letter_spacing;
                prev_cp = cp;
            }
        }
        return @intCast(out_instances.items.len - start_len);
    }

    pub fn uploadExternalInstances(
        self: *MsdfTextRenderer,
        device: *rhi.Device,
        copy_pass: *rhi.CopyPass,
        instances: []const GlyphInstance,
    ) !void {
        if (!self.quad_uploaded) {
            try copy_pass.uploadBuffer(self.quad_vb, 0, std.mem.sliceAsBytes(&unit_quad_verts));
            try copy_pass.uploadBuffer(self.quad_ib, 0, std.mem.sliceAsBytes(&unit_quad_indices));
            self.quad_uploaded = true;
        }
        if (instances.len == 0) return;
        try self.ensureInstanceCapacity(device, @intCast(instances.len));
        try copy_pass.uploadBufferWithCycle(
            self.instance_vb,
            0,
            std.mem.sliceAsBytes(instances),
            true,
        );
    }

    /// Renders an external MSDF batch without modifying the caller's active scissor rectangle.
    pub fn renderExternalBatch(
        self: *const MsdfTextRenderer,
        pass: *rhi.RenderPass,
        view_proj: math.Mat4,
        texture: rhi.TextureHandle,
        atlas_w: f32,
        atlas_h: f32,
        px_range: f32,
        outline_width: f32,
        first_instance: u32,
        instance_count: u32,
        bind_pipeline: bool,
    ) void {
        if (!self.pipeline.isValid() or instance_count == 0) return;
        if (bind_pipeline) {
            pass.bindPipeline(self.pipeline);
            const bindings = [_]rhi.BufferBinding{
                .{ .buffer = self.quad_vb, .offset = 0 },
                .{ .buffer = self.instance_vb, .offset = 0 },
            };
            pass.bindVertexBuffers(0, &bindings);
            pass.bindIndexBuffer(.{ .buffer = self.quad_ib, .offset = 0 }, .u16);
            const vu: MsdfUniformVert = .{ .view_proj = view_proj };
            pass.pushVertexUniform(0, std.mem.asBytes(&vu));
        }
        const fu: MsdfUniformFrag = .{
            .params = .{
                atlas_w,
                atlas_h,
                px_range,
                std.math.clamp(outline_width, 0.0, 0.45),
            },
        };
        pass.pushFragmentUniform(0, std.mem.asBytes(&fu));
        pass.bindFragmentSamplers(0, &.{.{ .texture = texture, .sampler = self.sampler }});
        pass.drawIndexed(6, instance_count, 0, 0, first_instance);
    }
};

const LineSpan = struct {
    start: usize,
    end: usize,
    width: f32,
    glyph_count: u32,
};

const DecodedCodepoint = struct {
    cp: u21,
    next_idx: usize,
};

/// Decodes a single UTF-8 codepoint starting at `bytes[idx]`, replacing any
/// malformed or truncated sequence with `'?'` and advancing by 1 byte so
/// subsequent valid ASCII/UTF-8 bytes (such as spaces or newlines) are never swallowed.
fn nextUtf8Codepoint(bytes: []const u8, idx: usize) DecodedCodepoint {
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[idx]) catch {
        return .{ .cp = '?', .next_idx = idx + 1 };
    };
    if (seq_len > bytes.len - idx) {
        return .{ .cp = '?', .next_idx = idx + 1 };
    }
    const cp = std.unicode.utf8Decode(bytes[idx .. idx + seq_len]) catch {
        return .{ .cp = '?', .next_idx = idx + 1 };
    };
    return .{ .cp = cp, .next_idx = idx + seq_len };
}

fn tabAdvance(font: *const MsdfFont, style: TextStyle) f32 {
    const space_adv = if (font.glyphs.get(' ')) |g|
        g.advance * style.font_size + style.letter_spacing
    else
        style.font_size * 0.5 + style.letter_spacing;
    return space_adv * 4.0;
}

fn layoutLines(
    gpa: Allocator,
    font: *const MsdfFont,
    text: []const u8,
    style: TextStyle,
    out: *std.ArrayList(LineSpan),
) !void {
    if (text.len == 0) return;
    const fs = style.font_size;
    const max_w = style.max_width orelse std.math.inf(f32);

    var line_start: usize = 0;
    var cur_w: f32 = 0.0;
    var cur_glyphs: u32 = 0;
    var last_space_end: ?usize = null;
    var last_space_next: usize = 0;
    var last_space_w: f32 = 0.0;
    var last_space_glyphs: u32 = 0;
    var prev_cp: ?u21 = null;

    var idx: usize = 0;
    while (idx < text.len) {
        const decoded = nextUtf8Codepoint(text, idx);
        const cp = decoded.cp;
        const next_idx = decoded.next_idx;

        if (cp == '\n') {
            try out.append(gpa, .{
                .start = line_start,
                .end = idx,
                .width = cur_w,
                .glyph_count = cur_glyphs,
            });
            line_start = next_idx;
            cur_w = 0.0;
            cur_glyphs = 0;
            last_space_end = null;
            prev_cp = null;
            idx = next_idx;
            continue;
        }
        if (cp == '\r') {
            idx = next_idx;
            continue;
        }

        const kern = if (cp != '\t') (if (prev_cp) |p| font.getKerning(p, cp) * fs else 0.0) else 0.0;
        const adv = if (cp == '\t')
            tabAdvance(font, style)
        else if (font.getGlyph(cp)) |g|
            g.advance * fs + style.letter_spacing
        else
            0.0;

        if (cp == ' ' or cp == '\t') {
            last_space_end = idx;
            last_space_next = next_idx;
            last_space_w = cur_w;
            last_space_glyphs = cur_glyphs;
        }

        const next_w = cur_w + kern + adv;
        if (next_w > max_w and idx > line_start) {
            if (last_space_end) |sp_end| {
                try out.append(gpa, .{
                    .start = line_start,
                    .end = sp_end,
                    .width = last_space_w,
                    .glyph_count = last_space_glyphs,
                });
                line_start = last_space_next;
                idx = last_space_next;
            } else {
                try out.append(gpa, .{
                    .start = line_start,
                    .end = idx,
                    .width = cur_w,
                    .glyph_count = cur_glyphs,
                });
                line_start = idx;
            }
            cur_w = 0.0;
            cur_glyphs = 0;
            last_space_end = null;
            prev_cp = null;
            continue;
        }

        cur_w = next_w;
        if (cp != '\t') cur_glyphs += 1;
        prev_cp = if (cp == '\t') null else cp;
        idx = next_idx;
    }

    try out.append(gpa, .{
        .start = line_start,
        .end = text.len,
        .width = cur_w,
        .glyph_count = cur_glyphs,
    });
}

// ---------------------------------------------------------------------------
// Analytical Procedural Geometric ASCII MSDF Generator (32..126)
// ---------------------------------------------------------------------------

const Stroke = struct {
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
    radius: f32 = 0.072,
};

fn s(comptime ax: f32, comptime ay: f32, comptime bx: f32, comptime by: f32) Stroke {
    return .{ .ax = ax, .ay = ay, .bx = bx, .by = by, .radius = 0.072 };
}

fn sThin(comptime ax: f32, comptime ay: f32, comptime bx: f32, comptime by: f32) Stroke {
    return .{ .ax = ax, .ay = ay, .bx = bx, .by = by, .radius = 0.056 };
}

const MsdfSample = struct { r: f32, g: f32, b: f32, a: f32 };

fn encodeSdfByte(signed_dist_px: f32, px_range: f32) u8 {
    const norm = std.math.clamp(signed_dist_px / px_range + 0.5, 0.0, 1.0);
    return @intFromFloat(@round(norm * 255.0));
}

fn evalMsdfStrokes(strokes: []const Stroke, ux: f32, uy: f32, px_scale: f32) MsdfSample {
    if (strokes.len == 0) {
        return .{ .r = -10.0, .g = -10.0, .b = -10.0, .a = -10.0 };
    }

    var best_sdf: f32 = -1e9;
    var best_r: f32 = -1e9;
    var best_g: f32 = -1e9;
    var best_b: f32 = -1e9;

    for (strokes) |st| {
        const dx = st.bx - st.ax;
        const dy = st.by - st.ay;
        const seg_len = @sqrt(dx * dx + dy * dy);

        var hu: f32 = undefined;
        var hv: f32 = undefined;
        var horiz_dom: bool = true;

        if (seg_len < 1e-4) {
            const rx = @abs(ux - st.ax);
            const ry = @abs(uy - st.ay);
            hu = st.radius - rx;
            hv = st.radius - ry;
        } else {
            const dir_x = dx / seg_len;
            const dir_y = dy / seg_len;
            const perp_x = -dir_y;
            const perp_y = dir_x;
            const mid_x = (st.ax + st.bx) * 0.5;
            const mid_y = (st.ay + st.by) * 0.5;
            const rel_x = ux - mid_x;
            const rel_y = uy - mid_y;
            const lu = @abs(rel_x * dir_x + rel_y * dir_y);
            const lv = @abs(rel_x * perp_x + rel_y * perp_y);
            const half_l = seg_len * 0.5 + st.radius * 0.85;
            hu = half_l - lu;
            hv = st.radius - lv;
            horiz_dom = @abs(dir_x) >= @abs(dir_y);
        }

        // Exact signed distance to oriented box (positive inside, negative outside)
        const ox = @max(-hu, 0.0);
        const oy = @max(-hv, 0.0);
        const sdf = -@sqrt(ox * ox + oy * oy) + @min(hu, hv) * @as(f32, if (hu > 0.0 and hv > 0.0) 1.0 else 0.0);
        const true_sdf = if (hu > 0.0 and hv > 0.0) @min(hu, hv) else -@sqrt(ox * ox + oy * oy);
        _ = sdf;

        const r_chan = if (horiz_dom) hu else hv;
        const g_chan = if (horiz_dom) hv else hu;
        const b_chan = @min(r_chan, g_chan);

        if (true_sdf > best_sdf) {
            best_sdf = true_sdf;
            best_r = r_chan;
            best_g = g_chan;
            best_b = b_chan;
        }
    }

    return .{
        .r = best_r * px_scale,
        .g = best_g * px_scale,
        .b = best_b * px_scale,
        .a = best_sdf * px_scale,
    };
}

fn builtinGlyphAdvance(ch: u8) f32 {
    return switch (ch) {
        ' ' => 0.42,
        'i', 'l', '!', '|', '.', ',', ':', ';', '\'', '`' => 0.36,
        'I', '1', '(', ')', '[', ']', '{', '}', '/', '\\' => 0.46,
        'm', 'w', 'M', 'W', '@', '%' => 0.72,
        else => 0.58,
    };
}

const fallback_glyph_strokes: []const Stroke = &.{
    s(0.26, 0.86, 0.74, 0.86),
    s(0.74, 0.86, 0.74, 0.14),
    s(0.74, 0.14, 0.26, 0.14),
    s(0.26, 0.14, 0.26, 0.86),
};

fn builtinGlyphStrokesComptime(comptime ch: u8) []const Stroke {
    return switch (ch) {
        ' ' => &.{},
        '!' => &.{ s(0.50, 0.90, 0.50, 0.34), s(0.50, 0.14, 0.50, 0.10) },
        '"' => &.{ sThin(0.36, 0.90, 0.36, 0.70), sThin(0.64, 0.90, 0.64, 0.70) },
        '#' => &.{
            sThin(0.34, 0.88, 0.28, 0.12),
            sThin(0.68, 0.88, 0.62, 0.12),
            sThin(0.14, 0.62, 0.86, 0.62),
            sThin(0.12, 0.38, 0.84, 0.38),
        },
        '$' => &.{
            sThin(0.50, 0.95, 0.50, 0.05),
            s(0.76, 0.80, 0.28, 0.80),
            s(0.24, 0.78, 0.24, 0.54),
            s(0.24, 0.52, 0.76, 0.50),
            s(0.76, 0.48, 0.76, 0.20),
            s(0.74, 0.18, 0.24, 0.18),
        },
        '%' => &.{
            sThin(0.20, 0.12, 0.80, 0.88),
            sThin(0.26, 0.82, 0.26, 0.72),
            sThin(0.74, 0.28, 0.74, 0.18),
        },
        '&' => &.{
            s(0.76, 0.12, 0.28, 0.68),
            s(0.28, 0.68, 0.34, 0.86),
            s(0.34, 0.86, 0.62, 0.86),
            s(0.62, 0.86, 0.64, 0.66),
            s(0.64, 0.66, 0.22, 0.34),
            s(0.22, 0.34, 0.26, 0.14),
            s(0.26, 0.14, 0.66, 0.14),
            s(0.66, 0.14, 0.80, 0.36),
        },
        '\'' => &.{sThin(0.50, 0.90, 0.46, 0.68)},
        '(' => &.{ s(0.64, 0.92, 0.40, 0.66), s(0.40, 0.66, 0.40, 0.34), s(0.40, 0.34, 0.64, 0.08) },
        ')' => &.{ s(0.36, 0.92, 0.60, 0.66), s(0.60, 0.66, 0.60, 0.34), s(0.60, 0.34, 0.36, 0.08) },
        '*' => &.{ sThin(0.50, 0.86, 0.50, 0.44), sThin(0.28, 0.76, 0.72, 0.54), sThin(0.72, 0.76, 0.28, 0.54) },
        '+' => &.{ s(0.50, 0.72, 0.50, 0.24), s(0.22, 0.48, 0.78, 0.48) },
        ',' => &.{sThin(0.52, 0.20, 0.40, 0.02)},
        '-' => &.{s(0.24, 0.48, 0.76, 0.48)},
        '.' => &.{s(0.50, 0.16, 0.50, 0.12)},
        '/' => &.{s(0.22, 0.10, 0.78, 0.90)},
        '0' => &.{
            s(0.26, 0.86, 0.74, 0.86),
            s(0.74, 0.86, 0.74, 0.14),
            s(0.74, 0.14, 0.26, 0.14),
            s(0.26, 0.14, 0.26, 0.86),
            sThin(0.32, 0.24, 0.68, 0.76),
        },
        '1' => &.{ s(0.34, 0.74, 0.54, 0.88), s(0.54, 0.88, 0.54, 0.14), s(0.28, 0.14, 0.76, 0.14) },
        '2' => &.{
            s(0.24, 0.80, 0.34, 0.88),
            s(0.34, 0.88, 0.72, 0.88),
            s(0.72, 0.88, 0.78, 0.66),
            s(0.78, 0.66, 0.22, 0.14),
            s(0.22, 0.14, 0.80, 0.14),
        },
        '3' => &.{
            s(0.24, 0.86, 0.74, 0.86),
            s(0.74, 0.86, 0.74, 0.52),
            s(0.34, 0.50, 0.74, 0.50),
            s(0.74, 0.50, 0.74, 0.14),
            s(0.74, 0.14, 0.24, 0.14),
        },
        '4' => &.{
            s(0.22, 0.88, 0.22, 0.44),
            s(0.22, 0.44, 0.80, 0.44),
            s(0.68, 0.88, 0.68, 0.12),
        },
        '5' => &.{
            s(0.76, 0.86, 0.24, 0.86),
            s(0.24, 0.86, 0.24, 0.52),
            s(0.24, 0.52, 0.74, 0.52),
            s(0.74, 0.52, 0.74, 0.14),
            s(0.74, 0.14, 0.24, 0.14),
        },
        '6' => &.{
            s(0.72, 0.86, 0.26, 0.86),
            s(0.26, 0.86, 0.26, 0.14),
            s(0.26, 0.14, 0.74, 0.14),
            s(0.74, 0.14, 0.74, 0.50),
            s(0.74, 0.50, 0.26, 0.50),
        },
        '7' => &.{ s(0.20, 0.86, 0.80, 0.86), s(0.80, 0.86, 0.36, 0.12) },
        '8' => &.{
            s(0.26, 0.86, 0.74, 0.86),
            s(0.74, 0.86, 0.74, 0.14),
            s(0.74, 0.14, 0.26, 0.14),
            s(0.26, 0.14, 0.26, 0.86),
            s(0.26, 0.50, 0.74, 0.50),
        },
        '9' => &.{
            s(0.26, 0.14, 0.74, 0.14),
            s(0.74, 0.14, 0.74, 0.86),
            s(0.74, 0.86, 0.26, 0.86),
            s(0.26, 0.86, 0.26, 0.50),
            s(0.26, 0.50, 0.74, 0.50),
        },
        ':' => &.{ s(0.50, 0.62, 0.50, 0.58), s(0.50, 0.22, 0.50, 0.18) },
        ';' => &.{ s(0.50, 0.62, 0.50, 0.58), sThin(0.52, 0.20, 0.40, 0.02) },
        '<' => &.{ s(0.74, 0.78, 0.24, 0.48), s(0.24, 0.48, 0.74, 0.18) },
        '=' => &.{ s(0.20, 0.60, 0.80, 0.60), s(0.20, 0.36, 0.80, 0.36) },
        '>' => &.{ s(0.26, 0.78, 0.76, 0.48), s(0.76, 0.48, 0.26, 0.18) },
        '?' => &.{
            s(0.24, 0.78, 0.34, 0.88),
            s(0.34, 0.88, 0.70, 0.88),
            s(0.70, 0.88, 0.74, 0.64),
            s(0.74, 0.64, 0.50, 0.46),
            s(0.50, 0.46, 0.50, 0.34),
            s(0.50, 0.14, 0.50, 0.10),
        },
        '@' => &.{
            sThin(0.84, 0.14, 0.20, 0.14),
            sThin(0.20, 0.14, 0.20, 0.84),
            sThin(0.20, 0.84, 0.84, 0.84),
            sThin(0.84, 0.84, 0.84, 0.36),
            sThin(0.84, 0.36, 0.40, 0.36),
            sThin(0.40, 0.36, 0.40, 0.64),
            sThin(0.40, 0.64, 0.68, 0.64),
            sThin(0.68, 0.64, 0.68, 0.36),
        },
        'A' => &.{ s(0.16, 0.12, 0.50, 0.88), s(0.50, 0.88, 0.84, 0.12), s(0.28, 0.40, 0.72, 0.40) },
        'B' => &.{
            s(0.22, 0.12, 0.22, 0.88),
            s(0.22, 0.88, 0.68, 0.88),
            s(0.68, 0.88, 0.76, 0.68),
            s(0.76, 0.68, 0.66, 0.52),
            s(0.22, 0.52, 0.68, 0.52),
            s(0.68, 0.52, 0.78, 0.32),
            s(0.78, 0.32, 0.68, 0.12),
            s(0.68, 0.12, 0.22, 0.12),
        },
        'C' => &.{ s(0.78, 0.80, 0.64, 0.88), s(0.64, 0.88, 0.30, 0.88), s(0.30, 0.88, 0.22, 0.72), s(0.22, 0.72, 0.22, 0.28), s(0.22, 0.28, 0.30, 0.12), s(0.30, 0.12, 0.64, 0.12), s(0.64, 0.12, 0.78, 0.20) },
        'D' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.22, 0.88, 0.60, 0.88), s(0.60, 0.88, 0.78, 0.68), s(0.78, 0.68, 0.78, 0.32), s(0.78, 0.32, 0.60, 0.12), s(0.60, 0.12, 0.22, 0.12) },
        'E' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.22, 0.88, 0.78, 0.88), s(0.22, 0.50, 0.66, 0.50), s(0.22, 0.12, 0.78, 0.12) },
        'F' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.22, 0.88, 0.78, 0.88), s(0.22, 0.50, 0.66, 0.50) },
        'G' => &.{
            s(0.78, 0.82, 0.28, 0.86),
            s(0.28, 0.86, 0.22, 0.72),
            s(0.22, 0.72, 0.22, 0.26),
            s(0.22, 0.26, 0.30, 0.12),
            s(0.30, 0.12, 0.76, 0.12),
            s(0.76, 0.12, 0.76, 0.48),
            s(0.76, 0.48, 0.52, 0.48),
        },
        'H' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.78, 0.12, 0.78, 0.88), s(0.22, 0.50, 0.78, 0.50) },
        'I' => &.{ s(0.50, 0.12, 0.50, 0.88), s(0.28, 0.88, 0.72, 0.88), s(0.28, 0.12, 0.72, 0.12) },
        'J' => &.{ s(0.72, 0.88, 0.72, 0.24), s(0.72, 0.24, 0.58, 0.12), s(0.58, 0.12, 0.28, 0.12), s(0.28, 0.12, 0.22, 0.28) },
        'K' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.78, 0.88, 0.24, 0.46), s(0.36, 0.56, 0.80, 0.12) },
        'L' => &.{ s(0.22, 0.88, 0.22, 0.12), s(0.22, 0.12, 0.78, 0.12) },
        'M' => &.{ s(0.16, 0.12, 0.16, 0.88), s(0.16, 0.88, 0.50, 0.40), s(0.50, 0.40, 0.84, 0.88), s(0.84, 0.88, 0.84, 0.12) },
        'N' => &.{ s(0.20, 0.12, 0.20, 0.88), s(0.20, 0.88, 0.80, 0.12), s(0.80, 0.12, 0.80, 0.88) },
        'O' => &.{ s(0.26, 0.86, 0.74, 0.86), s(0.74, 0.86, 0.78, 0.72), s(0.78, 0.72, 0.78, 0.28), s(0.78, 0.28, 0.74, 0.14), s(0.74, 0.14, 0.26, 0.14), s(0.26, 0.14, 0.22, 0.28), s(0.22, 0.28, 0.22, 0.72), s(0.22, 0.72, 0.26, 0.86) },
        'P' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.22, 0.88, 0.70, 0.88), s(0.70, 0.88, 0.78, 0.72), s(0.78, 0.72, 0.70, 0.50), s(0.70, 0.50, 0.22, 0.50) },
        'Q' => &.{ s(0.26, 0.86, 0.74, 0.86), s(0.74, 0.86, 0.74, 0.14), s(0.74, 0.14, 0.26, 0.14), s(0.26, 0.14, 0.26, 0.86), s(0.54, 0.34, 0.84, 0.06) },
        'R' => &.{ s(0.22, 0.12, 0.22, 0.88), s(0.22, 0.88, 0.70, 0.88), s(0.70, 0.88, 0.76, 0.68), s(0.76, 0.68, 0.68, 0.50), s(0.68, 0.50, 0.22, 0.50), s(0.52, 0.50, 0.78, 0.12) },
        'S' => &.{ s(0.76, 0.82, 0.28, 0.86), s(0.28, 0.86, 0.22, 0.68), s(0.22, 0.68, 0.28, 0.52), s(0.28, 0.52, 0.74, 0.48), s(0.74, 0.48, 0.78, 0.28), s(0.78, 0.28, 0.72, 0.12), s(0.72, 0.12, 0.22, 0.16) },
        'T' => &.{ s(0.16, 0.88, 0.84, 0.88), s(0.50, 0.88, 0.50, 0.12) },
        'U' => &.{ s(0.22, 0.88, 0.22, 0.24), s(0.22, 0.24, 0.34, 0.12), s(0.34, 0.12, 0.66, 0.12), s(0.66, 0.12, 0.78, 0.24), s(0.78, 0.24, 0.78, 0.88) },
        'V' => &.{ s(0.18, 0.88, 0.50, 0.12), s(0.50, 0.12, 0.82, 0.88) },
        'W' => &.{ s(0.12, 0.88, 0.30, 0.12), s(0.30, 0.12, 0.50, 0.58), s(0.50, 0.58, 0.70, 0.12), s(0.70, 0.12, 0.88, 0.88) },
        'X' => &.{ s(0.20, 0.88, 0.80, 0.12), s(0.80, 0.88, 0.20, 0.12) },
        'Y' => &.{ s(0.18, 0.88, 0.50, 0.48), s(0.82, 0.88, 0.50, 0.48), s(0.50, 0.48, 0.50, 0.12) },
        'Z' => &.{ s(0.20, 0.88, 0.80, 0.88), s(0.80, 0.88, 0.20, 0.12), s(0.20, 0.12, 0.80, 0.12) },
        '[' => &.{ s(0.64, 0.92, 0.42, 0.92), s(0.42, 0.92, 0.42, 0.08), s(0.42, 0.08, 0.64, 0.08) },
        '\\' => &.{s(0.22, 0.90, 0.78, 0.10)},
        ']' => &.{ s(0.36, 0.92, 0.58, 0.92), s(0.58, 0.92, 0.58, 0.08), s(0.58, 0.08, 0.36, 0.08) },
        '^' => &.{ s(0.24, 0.66, 0.50, 0.90), s(0.50, 0.90, 0.76, 0.66) },
        '_' => &.{s(0.14, 0.08, 0.86, 0.08)},
        '`' => &.{sThin(0.42, 0.92, 0.56, 0.76)},
        'a' => &.{ s(0.26, 0.60, 0.72, 0.60), s(0.72, 0.60, 0.74, 0.12), s(0.74, 0.36, 0.26, 0.36), s(0.26, 0.36, 0.26, 0.12), s(0.26, 0.12, 0.74, 0.12) },
        'b' => &.{ s(0.24, 0.90, 0.24, 0.12), s(0.24, 0.60, 0.74, 0.60), s(0.74, 0.60, 0.74, 0.12), s(0.74, 0.12, 0.24, 0.12) },
        'c' => &.{ s(0.74, 0.58, 0.26, 0.58), s(0.26, 0.58, 0.26, 0.12), s(0.26, 0.12, 0.74, 0.12) },
        'd' => &.{ s(0.76, 0.90, 0.76, 0.12), s(0.76, 0.60, 0.26, 0.60), s(0.26, 0.60, 0.26, 0.12), s(0.26, 0.12, 0.76, 0.12) },
        'e' => &.{ s(0.26, 0.38, 0.74, 0.38), s(0.74, 0.38, 0.74, 0.60), s(0.74, 0.60, 0.26, 0.60), s(0.26, 0.60, 0.26, 0.12), s(0.26, 0.12, 0.72, 0.12) },
        'f' => &.{ s(0.72, 0.88, 0.46, 0.88), s(0.46, 0.88, 0.46, 0.12), s(0.24, 0.56, 0.70, 0.56) },
        'g' => &.{ s(0.74, 0.60, 0.26, 0.60), s(0.26, 0.60, 0.26, 0.22), s(0.26, 0.22, 0.74, 0.22), s(0.74, 0.60, 0.74, -0.06), s(0.74, -0.06, 0.28, -0.06) },
        'h' => &.{ s(0.24, 0.90, 0.24, 0.12), s(0.24, 0.58, 0.74, 0.58), s(0.74, 0.58, 0.74, 0.12) },
        'i' => &.{ s(0.50, 0.60, 0.50, 0.12), s(0.50, 0.84, 0.50, 0.80) },
        'j' => &.{ s(0.58, 0.60, 0.58, -0.04), s(0.58, -0.04, 0.32, -0.04), s(0.58, 0.84, 0.58, 0.80) },
        'k' => &.{ s(0.24, 0.90, 0.24, 0.12), s(0.74, 0.60, 0.26, 0.34), s(0.40, 0.42, 0.78, 0.12) },
        'l' => &.{ s(0.48, 0.90, 0.48, 0.14), s(0.48, 0.14, 0.64, 0.14) },
        'm' => &.{ s(0.14, 0.60, 0.14, 0.12), s(0.14, 0.58, 0.50, 0.58), s(0.50, 0.58, 0.50, 0.12), s(0.50, 0.58, 0.86, 0.58), s(0.86, 0.58, 0.86, 0.12) },
        'n' => &.{ s(0.24, 0.60, 0.24, 0.12), s(0.24, 0.58, 0.74, 0.58), s(0.74, 0.58, 0.74, 0.12) },
        'o' => &.{ s(0.26, 0.60, 0.74, 0.60), s(0.74, 0.60, 0.74, 0.12), s(0.74, 0.12, 0.26, 0.12), s(0.26, 0.12, 0.26, 0.60) },
        'p' => &.{ s(0.24, 0.60, 0.24, -0.06), s(0.24, 0.60, 0.74, 0.60), s(0.74, 0.60, 0.74, 0.16), s(0.74, 0.16, 0.24, 0.16) },
        'q' => &.{ s(0.76, 0.60, 0.76, -0.06), s(0.76, 0.60, 0.26, 0.60), s(0.26, 0.60, 0.26, 0.16), s(0.26, 0.16, 0.76, 0.16) },
        'r' => &.{ s(0.28, 0.60, 0.28, 0.12), s(0.28, 0.56, 0.72, 0.56) },
        's' => &.{ s(0.74, 0.58, 0.26, 0.58), s(0.26, 0.58, 0.26, 0.36), s(0.26, 0.36, 0.74, 0.36), s(0.74, 0.36, 0.74, 0.12), s(0.74, 0.12, 0.26, 0.12) },
        't' => &.{ s(0.46, 0.86, 0.46, 0.14), s(0.46, 0.14, 0.70, 0.14), s(0.24, 0.60, 0.70, 0.60) },
        'u' => &.{ s(0.24, 0.60, 0.24, 0.14), s(0.24, 0.14, 0.74, 0.14), s(0.74, 0.14, 0.74, 0.60) },
        'v' => &.{ s(0.20, 0.60, 0.50, 0.12), s(0.50, 0.12, 0.80, 0.60) },
        'w' => &.{ s(0.12, 0.60, 0.30, 0.12), s(0.30, 0.12, 0.50, 0.46), s(0.50, 0.46, 0.70, 0.12), s(0.70, 0.12, 0.88, 0.60) },
        'x' => &.{ s(0.22, 0.60, 0.78, 0.12), s(0.78, 0.60, 0.22, 0.12) },
        'y' => &.{ s(0.22, 0.60, 0.50, 0.16), s(0.78, 0.60, 0.34, -0.08) },
        'z' => &.{ s(0.22, 0.60, 0.78, 0.60), s(0.78, 0.60, 0.22, 0.12), s(0.22, 0.12, 0.78, 0.12) },
        '{' => &.{ s(0.68, 0.92, 0.48, 0.86), s(0.48, 0.86, 0.48, 0.56), s(0.48, 0.56, 0.30, 0.50), s(0.30, 0.50, 0.48, 0.44), s(0.48, 0.44, 0.48, 0.14), s(0.48, 0.14, 0.68, 0.08) },
        '|' => &.{s(0.50, 0.94, 0.50, 0.06)},
        '}' => &.{ s(0.32, 0.92, 0.52, 0.86), s(0.52, 0.86, 0.52, 0.56), s(0.52, 0.56, 0.70, 0.50), s(0.70, 0.50, 0.52, 0.44), s(0.52, 0.44, 0.52, 0.14), s(0.52, 0.14, 0.32, 0.08) },
        '~' => &.{ sThin(0.16, 0.52, 0.38, 0.64), sThin(0.38, 0.64, 0.62, 0.46), sThin(0.62, 0.46, 0.84, 0.58) },
        else => fallback_glyph_strokes,
    };
}

const builtin_ascii_strokes: [95][]const Stroke = blk: {
    @setEvalBranchQuota(10_000);
    var table: [95][]const Stroke = undefined;
    for (0..95) |i| {
        table[i] = builtinGlyphStrokesComptime(@intCast(32 + i));
    }
    break :blk table;
};

fn builtinGlyphStrokes(ch: u8) []const Stroke {
    if (ch >= 32 and ch <= 126) {
        return builtin_ascii_strokes[ch - 32];
    }
    return fallback_glyph_strokes;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "MsdfFont initBuiltinAscii generates sharp-corner MSDF texels with interior > 0.5" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    try std.testing.expectEqual(@as(usize, 95), font.glyphs.count());
    const glyph_a = font.getGlyph('A').?;
    try std.testing.expect(glyph_a.advance > 0.4);

    // Sample pixels inside glyph 'A' cell: must contain both interior (median > 128) and exterior (median < 128)
    const x0: u32 = @intFromFloat(@round(glyph_a.uv_rect.u0 * @as(f32, @floatFromInt(font.metrics.atlas_width))));
    const y0: u32 = @intFromFloat(@round(glyph_a.uv_rect.v0 * @as(f32, @floatFromInt(font.metrics.atlas_height))));
    var interior_count: u32 = 0;
    var exterior_count: u32 = 0;
    for (0..28) |dy| {
        for (0..28) |dx| {
            const idx = (@as(usize, y0 + @as(u32, @intCast(dy))) * font.metrics.atlas_width + (x0 + @as(u32, @intCast(dx)))) * 4;
            const r = font.pixels[idx + 0];
            const g = font.pixels[idx + 1];
            const b = font.pixels[idx + 2];
            const med = @max(@min(r, g), @min(@max(r, g), b));
            if (med > 135) interior_count += 1;
            if (med < 115) exterior_count += 1;
        }
    }
    try std.testing.expect(interior_count > 30);
    try std.testing.expect(exterior_count > 100);
}

fn clobberStackFrame(seed: u8) u8 {
    var scratch: [2048]u8 = undefined;
    @memset(&scratch, seed);
    var acc: u8 = 0;
    for (scratch) |b| acc ^= b;
    return acc;
}

test "builtinGlyphStrokes returns static slices that survive stack clobbering across all ASCII glyphs" {
    const strokes_a = builtinGlyphStrokes('A');
    const strokes_8 = builtinGlyphStrokes('8');
    const strokes_tilde = builtinGlyphStrokes('~');
    const strokes_fallback = builtinGlyphStrokes(0x01);

    // Overwrite stack frames to verify returned slices do not point into expired stack memory.
    const sink = @call(.never_inline, clobberStackFrame, .{0xA5});
    try std.testing.expectEqual(@as(u8, 0), sink);

    try std.testing.expectEqual(@as(usize, 3), strokes_a.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.16), strokes_a[0].ax, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.88), strokes_a[0].by, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.072), strokes_a[0].radius, 1e-6);
    try std.testing.expectEqual(strokes_a.ptr, builtinGlyphStrokes('A').ptr);

    try std.testing.expectEqual(@as(usize, 5), strokes_8.len);
    try std.testing.expectEqual(@as(usize, 3), strokes_tilde.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.056), strokes_tilde[0].radius, 1e-6);
    try std.testing.expectEqual(@as(usize, 4), strokes_fallback.len);
    try std.testing.expectEqual(strokes_fallback.ptr, builtinGlyphStrokes(0xFF).ptr);

    // Every printable ASCII glyph (except space) must have valid finite stroke coordinates.
    var ch: u8 = 32;
    while (ch <= 126) : (ch += 1) {
        const st = builtinGlyphStrokes(ch);
        if (ch == ' ') {
            try std.testing.expectEqual(@as(usize, 0), st.len);
        } else {
            try std.testing.expect(st.len > 0);
            for (st) |seg| {
                try std.testing.expect(std.math.isFinite(seg.ax) and std.math.isFinite(seg.ay));
                try std.testing.expect(std.math.isFinite(seg.bx) and std.math.isFinite(seg.by));
                try std.testing.expect(seg.radius > 0.0 and seg.radius < 0.25);
            }
        }
    }
}

test "MsdfFont initBuiltinAscii rasterizes valid interior and exterior texels for every ASCII glyph" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    var cp: u21 = 32;
    while (cp <= 126) : (cp += 1) {
        const glyph = font.getGlyph(cp).?;
        const x0: u32 = @intFromFloat(@round(glyph.uv_rect.u0 * @as(f32, @floatFromInt(font.metrics.atlas_width))));
        const y0: u32 = @intFromFloat(@round(glyph.uv_rect.v0 * @as(f32, @floatFromInt(font.metrics.atlas_height))));

        var interior_count: u32 = 0;
        var exterior_count: u32 = 0;
        for (0..28) |dy| {
            for (0..28) |dx| {
                const idx = (@as(usize, y0 + @as(u32, @intCast(dy))) * font.metrics.atlas_width + (x0 + @as(u32, @intCast(dx)))) * 4;
                const r = font.pixels[idx + 0];
                const g = font.pixels[idx + 1];
                const b = font.pixels[idx + 2];
                const med = @max(@min(r, g), @min(@max(r, g), b));
                if (med > 135) interior_count += 1;
                if (med < 115) exterior_count += 1;
            }
        }

        if (cp == ' ') {
            try std.testing.expectEqual(@as(u32, 0), interior_count);
            try std.testing.expectEqual(@as(u32, 28 * 28), exterior_count);
        } else {
            try std.testing.expect(interior_count > 0);
            try std.testing.expect(exterior_count > 100);
        }
    }
}

test "MsdfFont loadFromMsdfJson parses glyphs and kerning pairs" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const sample_json =
        \\{
        \\  "atlas": { "type": "msdf", "distanceRange": 4, "width": 64, "height": 64, "yOrigin": "bottom" },
        \\  "metrics": { "lineHeight": 1.25, "ascender": 0.9, "descender": -0.2 },
        \\  "glyphs": [
        \\    { "unicode": 65, "advance": 0.65, "planeBounds": { "left": 0, "bottom": 0, "right": 0.6, "top": 0.7 }, "atlasBounds": { "left": 0, "bottom": 32, "right": 32, "top": 64 } },
        \\    { "unicode": 86, "advance": 0.60 }
        \\  ],
        \\  "kerning": [
        \\    { "unicode1": 65, "unicode2": 86, "advance": -0.06 }
        \\  ]
        \\}
    ;
    const fake_px = try std.testing.allocator.alloc(u8, 64 * 64 * 4);
    defer std.testing.allocator.free(fake_px);
    @memset(fake_px, 128);

    var font = try MsdfFont.loadFromMsdfJson(std.testing.allocator, &dev, sample_json, fake_px, 64, 64);
    defer font.deinit(&dev);

    const ga = font.getGlyph('A').?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), ga.advance, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ga.uv_rect.v0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), ga.uv_rect.v1, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -0.06), font.getKerning('A', 'V'), 1e-5);
}

test "MsdfTextRenderer measures, wraps, aligns, and renders headlessly with zero leaks" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    var text_r = try MsdfTextRenderer.init(std.testing.allocator, &dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "vs" },
        .fragment = .{ .stage = .fragment, .spirv = "fs" },
    });
    defer text_r.deinit(&dev);

    const metrics = text_r.measureText(&font, "Hello Gamique MSDF Text!", .{
        .font_size = 24.0,
        .max_width = 160.0,
    });
    try std.testing.expect(metrics.line_count >= 2);
    try std.testing.expect(metrics.width <= 165.0);

    text_r.beginFrame();
    text_r.drawText(&font, "Line 1\nLine 2", math.Vec2.init(400.0, 100.0), .{
        .font_size = 24.0,
        .align_mode = .center,
        .shadow_offset = math.Vec2.init(2.0, 2.0),
        .shadow_color = math.Color.black,
    });
    try std.testing.expect(text_r.queuedCount() >= 20); // shadow + main pass

    dev.resetFrameCounters();
    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    var cp = try dev.beginCopyPass(&cmd);
    try font.uploadIfDirty(&cp);
    try text_r.upload(&dev, &cp);
    cp.end();

    const atts = [_]rhi.ColorAttachment{.{}};
    var rp = try dev.beginRenderPass(&cmd, .{ .color_attachments = &atts });
    text_r.render(&rp, math.Mat4.orthographicRH_ZO(0, 800, 600, 0, -1, 1), 800, 600);
    rp.end();
    try dev.submit(&cmd);

    // Both shadow and main pass share font & outline_width=0 -> merged into 1 instanced draw call!
    try std.testing.expectEqual(@as(u32, 1), dev.frameCounters().draw_calls);
}

test "MsdfTextRenderer maps glyph top to visual top in both y_down and world Y-up modes" {
    const platform = @import("gamique_platform");
    const Camera2D = @import("camera2d.zig").Camera2D;

    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    // Confirm built-in glyph 'T' has its crossbar near v0 (top rows) and empty sides near v1 (bottom rows).
    const glyph_t = font.getGlyph('T').?;
    try std.testing.expect(glyph_t.uv_rect.v0 < glyph_t.uv_rect.v1);
    const cell_x0: u32 = @intFromFloat(@round(glyph_t.uv_rect.u0 * @as(f32, @floatFromInt(font.metrics.atlas_width))));
    const cell_y0: u32 = @intFromFloat(@round(glyph_t.uv_rect.v0 * @as(f32, @floatFromInt(font.metrics.atlas_height))));
    const sampleMedian = struct {
        fn at(f: *const MsdfFont, x: u32, y: u32) u8 {
            const idx = (@as(usize, y) * f.metrics.atlas_width + x) * 4;
            const r = f.pixels[idx + 0];
            const g = f.pixels[idx + 1];
            const b = f.pixels[idx + 2];
            return @max(@min(r, g), @min(@max(r, g), b));
        }
    }.at;
    // Near top-left of 'T' (uy ~ 0.88 -> ly ~ 6, ux ~ 0.25 -> lx ~ 9) is inside the crossbar;
    // near bottom-left (uy ~ 0.15 -> ly ~ 21, lx ~ 9) is outside the stem.
    try std.testing.expect(sampleMedian(&font, cell_x0 + 9, cell_y0 + 6) > 135);
    try std.testing.expect(sampleMedian(&font, cell_x0 + 9, cell_y0 + 21) < 115);

    var text_r = try MsdfTextRenderer.init(std.testing.allocator, &dev, null);
    defer text_r.deinit(&dev);

    const projectCorner = struct {
        fn eval(inst: GlyphInstance, vtx: batcher_mod.QuadVertex, vp: math.Mat4) struct { ndc_y: f32, uv_y: f32 } {
            const wx = inst.pos_size[0] + vtx.pos[0] * inst.pos_size[2];
            const wy = inst.pos_size[1] + vtx.pos[1] * inst.pos_size[3];
            const clip = vp.mulVec4(math.Vec4.init(wx, wy, 0.0, 1.0));
            const uv_y = inst.uv_rect[1] + (inst.uv_rect[3] - inst.uv_rect[1]) * vtx.uv[1];
            return .{ .ndc_y = clip.y / clip.w, .uv_y = uv_y };
        }
    }.eval;

    // 1. Screen-space text (y_down = true) under top-down screen_pixels projection
    text_r.beginFrame();
    text_r.drawText(&font, "T", math.Vec2.init(100.0, 80.0), .{
        .font_size = 24.0,
        .y_down = true,
    });
    try std.testing.expectEqual(@as(usize, 1), text_r.instances.items.len);
    const screen_inst = text_r.instances.items[0];
    const screen_vp = math.Mat4.orthographicRH_ZO(0.0, 800.0, 600.0, 0.0, -1.0, 1.0);
    const s0 = projectCorner(screen_inst, MsdfTextRenderer.unit_quad_verts[0], screen_vp);
    const s3 = projectCorner(screen_inst, MsdfTextRenderer.unit_quad_verts[3], screen_vp);
    // corner 0 is visually above corner 3 in y_down screen space and must sample glyph top (v0)
    try std.testing.expect(s0.ndc_y > s3.ndc_y);
    try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v0, s0.uv_y, 1e-6);
    try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v1, s3.uv_y, 1e-6);

    // 2. World-space text (y_down = false) with shadow and multiple lines across all Y-up cameras
    text_r.beginFrame();
    text_r.drawWorldText(&font, "T\nL", math.Vec2.init(0.0, 100.0), .{
        .font_size = 24.0,
        .y_down = false,
        .shadow_offset = math.Vec2.init(2.0, -2.0),
        .shadow_color = math.Color.black,
    });
    // 2 shadow glyphs + 2 main glyphs = 4 instances
    try std.testing.expectEqual(@as(usize, 4), text_r.instances.items.len);
    const shadow_t = text_r.instances.items[0];
    const main_t = text_r.instances.items[2];
    const main_l = text_r.instances.items[3];

    // Both shadow and main passes must have flipped V for y_down = false
    try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v1, shadow_t.uv_rect[1], 1e-6);
    try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v0, shadow_t.uv_rect[3], 1e-6);

    const y_up_cameras = [_]Camera2D{
        .{ .mode = .world_ortho, .position = math.Vec2.init(0.0, 80.0), .zoom = 1.0 },
        .{ .mode = .pixel_perfect, .position = math.Vec2.init(0.0, 80.0), .zoom = 1.0 },
        .{ .mode = .hd2d, .position = math.Vec2.init(0.0, 80.0), .hd2d_pitch_degrees = 35.0, .hd2d_distance = 400.0 },
    };
    for (y_up_cameras) |cam| {
        const vp = cam.viewProj(800.0, 600.0);
        const w0 = projectCorner(main_t, MsdfTextRenderer.unit_quad_verts[0], vp);
        const w3 = projectCorner(main_t, MsdfTextRenderer.unit_quad_verts[3], vp);
        // corner 3 is visually above corner 0 in Y-up space and must sample glyph top (v0)
        try std.testing.expect(w3.ndc_y > w0.ndc_y);
        try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v0, w3.uv_y, 1e-6);
        try std.testing.expectApproxEqAbs(glyph_t.uv_rect.v1, w0.uv_y, 1e-6);

        // Line 0 ('T') must appear visually above Line 1 ('L')
        const line1_top = projectCorner(main_l, MsdfTextRenderer.unit_quad_verts[3], vp);
        try std.testing.expect(w3.ndc_y > line1_top.ndc_y);
    }
}

test "MsdfTextRenderer safely decodes invalid UTF-8 without panicking and matches layout metrics" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    var text_r = try MsdfTextRenderer.init(std.testing.allocator, &dev, null);
    defer text_r.deinit(&dev);

    const uv_a = font.getGlyph('A').?.uv_rect.toArray();
    const uv_b = font.getGlyph('B').?.uv_rect.toArray();
    const uv_q = font.getGlyph('?').?.uv_rect.toArray();

    // Truncated 2-byte lead byte before ASCII must emit '?' without swallowing 'B'.
    {
        const s_bad = "A\xC3B";
        const m = text_r.measureText(&font, s_bad, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(u32, 1), m.line_count);
        try std.testing.expectEqual(@as(u32, 3), m.glyph_count);

        text_r.beginFrame();
        text_r.drawText(&font, s_bad, math.Vec2.zero, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(usize, 3), text_r.queuedCount());
        try std.testing.expectEqualSlices(f32, &uv_a, &text_r.instances.items[0].uv_rect);
        try std.testing.expectEqualSlices(f32, &uv_q, &text_r.instances.items[1].uv_rect);
        try std.testing.expectEqualSlices(f32, &uv_b, &text_r.instances.items[2].uv_rect);
    }

    // Truncated 2-byte lead byte before newline must preserve the newline break.
    {
        const s_nl = "A\xC3\nB";
        const m = text_r.measureText(&font, s_nl, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(u32, 2), m.line_count);
        try std.testing.expectEqual(@as(u32, 3), m.glyph_count);

        text_r.beginFrame();
        text_r.drawText(&font, s_nl, math.Vec2.zero, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(usize, 3), text_r.queuedCount());
        try std.testing.expectEqualSlices(f32, &uv_a, &text_r.instances.items[0].uv_rect);
        try std.testing.expectEqualSlices(f32, &uv_q, &text_r.instances.items[1].uv_rect);
        try std.testing.expectEqualSlices(f32, &uv_b, &text_r.instances.items[2].uv_rect);
        try std.testing.expect(text_r.instances.items[2].pos_size[1] > text_r.instances.items[0].pos_size[1]);
    }

    // Valid multi-byte UTF-8 decodes as a single codepoint (not 2 raw bytes).
    {
        const s_utf8 = "Caf\xC3\xA9"; // "Café"
        const m = text_r.measureText(&font, s_utf8, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(u32, 4), m.glyph_count);

        text_r.beginFrame();
        text_r.drawText(&font, s_utf8, math.Vec2.zero, .{ .font_size = 24.0 });
        try std.testing.expectEqual(@as(usize, 4), text_r.queuedCount());
        try std.testing.expectEqualSlices(f32, &uv_q, &text_r.instances.items[3].uv_rect);
    }

    // Comprehensive malformed UTF-8 torture corpus across wrapping, shadows, and Y-up world space.
    const malformed_cases = [_][]const u8{
        "\xFF",
        "\x80\xBFok",
        "\xC0\xAF", // overlong '/'
        "AB\xC3", // truncated 2-byte at EOF
        "X\xE2\x82", // truncated 3-byte at EOF
        "\xF0\x9F\x98", // truncated 4-byte at EOF
        "S\xED\xA0\x80T", // UTF-16 surrogate half
        "O\xF4\x90\x80\x80P", // > U+10FFFF
        "Caf\xC3\xA9 \xFF\xC3\nWorld \xE2\x82\xAC \x80 end",
    };

    for (malformed_cases) |sample| {
        const style: TextStyle = .{
            .font_size = 20.0,
            .max_width = 90.0,
            .align_mode = .center,
            .y_down = false,
            .shadow_offset = math.Vec2.init(1.0, -1.0),
            .shadow_color = math.Color.black,
        };
        const m = text_r.measureText(&font, sample, style);
        text_r.beginFrame();
        text_r.drawWorldText(&font, sample, math.Vec2.init(10.0, 20.0), style);
        // Shadow + main pass emit 2 * glyph_count instances for the built-in ASCII font.
        try std.testing.expectEqual(@as(usize, m.glyph_count) * 2, text_r.queuedCount());
    }
}

test "MsdfTextRenderer preserves valid GPU handles on growth, shader, and pipeline failures" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 360 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const good_bundle: MsdfShaderBundle = .{
        .vertex = .{ .stage = .vertex, .spirv = "msdf_vs" },
        .fragment = .{ .stage = .fragment, .spirv = "msdf_fs" },
    };

    var tr = try MsdfTextRenderer.init(std.testing.allocator, &dev, good_bundle);
    defer tr.deinit(&dev);

    const orig_vb = tr.instance_vb;
    const orig_cap = tr.instance_capacity;
    const orig_vs = tr.vs;
    const orig_fs = tr.fs;
    const orig_pipe = tr.pipeline;

    // Growth failure leaves original buffer valid & intact.
    dev.fail_next_buffer_create = true;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, tr.ensureInstanceCapacity(&dev, orig_cap + 256));
    try std.testing.expect(tr.instance_vb.eql(orig_vb) and dev.buffers.isValid(tr.instance_vb));
    try std.testing.expectEqual(orig_cap, tr.instance_capacity);

    // Shader reload failure leaves original shaders & pipeline valid without leaks.
    try std.testing.expectError(rhi.Error.UnsupportedShaderFormat, tr.setShaders(&dev, .{
        .vertex = .{ .stage = .vertex, .spirv = "v2" },
        .fragment = .{ .stage = .fragment },
    }));
    try std.testing.expect(tr.vs.eql(orig_vs) and dev.shaders.isValid(tr.vs));
    try std.testing.expect(tr.fs.eql(orig_fs) and dev.shaders.isValid(tr.fs));
    try std.testing.expect(tr.pipeline.eql(orig_pipe) and dev.pipelines.isValid(tr.pipeline));
    try std.testing.expectEqual(@as(u32, 2), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 1), dev.pipelines.live_count);

    // Pipeline build failure during setShaders rolls back new shaders cleanly.
    dev.fail_pipeline_create_countdown = 1;
    try std.testing.expectError(rhi.Error.ResourceCreationFailed, tr.setShaders(&dev, good_bundle));
    try std.testing.expect(tr.vs.eql(orig_vs) and dev.shaders.isValid(tr.vs));
    try std.testing.expect(tr.pipeline.eql(orig_pipe) and dev.pipelines.isValid(tr.pipeline));
    try std.testing.expectEqual(@as(u32, 2), dev.shaders.live_count);
    try std.testing.expectEqual(@as(u32, 1), dev.pipelines.live_count);
}

test "MsdfFont loadFromMsdfJson rejects out-of-range codepoints and atlas dimension mismatches" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    const fake_px = try std.testing.allocator.alloc(u8, 64 * 64 * 4);
    defer std.testing.allocator.free(fake_px);
    @memset(fake_px, 128);

    // 1. Codepoint > 0x1FFFFF in glyphs must return InvalidCodepoint (not panic on @intCast).
    const bad_glyph_cp =
        \\{
        \\  "atlas": { "width": 64, "height": 64 },
        \\  "glyphs": [ { "unicode": 2097152, "advance": 0.5 } ]
        \\}
    ;
    try std.testing.expectError(
        error.InvalidCodepoint,
        MsdfFont.loadFromMsdfJson(std.testing.allocator, &dev, bad_glyph_cp, fake_px, 64, 64),
    );

    // 2. Surrogate codepoint in kerning must also return InvalidCodepoint.
    const bad_kern_cp =
        \\{
        \\  "atlas": { "width": 64, "height": 64 },
        \\  "glyphs": [ { "unicode": 65, "advance": 0.5 } ],
        \\  "kerning": [ { "unicode1": 65, "unicode2": 55296, "advance": -0.02 } ]
        \\}
    ;
    try std.testing.expectError(
        error.InvalidCodepoint,
        MsdfFont.loadFromMsdfJson(std.testing.allocator, &dev, bad_kern_cp, fake_px, 64, 64),
    );

    // 3. Mismatched JSON atlas dimensions vs caller atlas_width/atlas_height must fail.
    const dim_mismatch =
        \\{
        \\  "atlas": { "width": 128, "height": 64 },
        \\  "glyphs": [ { "unicode": 65, "advance": 0.5 } ]
        \\}
    ;
    try std.testing.expectError(
        error.AtlasDimensionMismatch,
        MsdfFont.loadFromMsdfJson(std.testing.allocator, &dev, dim_mismatch, fake_px, 64, 64),
    );

    // 4. Zero caller dimensions rejected cleanly.
    try std.testing.expectError(
        error.InvalidAtlasDimensions,
        MsdfFont.loadFromMsdfJson(std.testing.allocator, &dev, "{}", fake_px, 0, 64),
    );

    // No GPU textures leaked from any failed load attempt!
    try std.testing.expectEqual(@as(u32, 0), dev.textures.live_count);
}

test "MsdfTextRenderer expands tabs to 4x space advance consistently in layout and draw" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 360 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var font = try MsdfFont.initBuiltinAscii(std.testing.allocator, &dev);
    defer font.deinit(&dev);

    var text_r = try MsdfTextRenderer.init(std.testing.allocator, &dev, null);
    defer text_r.deinit(&dev);

    const style: TextStyle = .{ .font_size = 24.0 };
    const m_a = text_r.measureText(&font, "A", style);
    const m_b = text_r.measureText(&font, "B", style);
    const m_tab = text_r.measureText(&font, "A\tB", style);
    const tab_adv = tabAdvance(&font, style);

    try std.testing.expectEqual(@as(u32, 2), m_tab.glyph_count);
    try std.testing.expectApproxEqAbs(m_a.width + tab_adv + m_b.width, m_tab.width, 1e-4);

    text_r.beginFrame();
    text_r.drawText(&font, "A\tB", math.Vec2.zero, style);
    try std.testing.expectEqual(@as(usize, 2), text_r.queuedCount());

    const uv_a = font.getGlyph('A').?.uv_rect.toArray();
    const uv_b = font.getGlyph('B').?.uv_rect.toArray();
    try std.testing.expectEqualSlices(f32, &uv_a, &text_r.instances.items[0].uv_rect);
    try std.testing.expectEqualSlices(f32, &uv_b, &text_r.instances.items[1].uv_rect);

    const b_left_expected = m_a.width + tab_adv + font.getGlyph('B').?.plane_bounds[0] * style.font_size;
    try std.testing.expectApproxEqAbs(b_left_expected, text_r.instances.items[1].pos_size[0], 1e-4);

    // Wrapping breaks cleanly on '\t' when max_width is exceeded.
    const wrap_style: TextStyle = .{ .font_size = 24.0, .max_width = m_a.width + tab_adv * 0.5 };
    const m_wrap = text_r.measureText(&font, "A\tB", wrap_style);
    try std.testing.expectEqual(@as(u32, 2), m_wrap.line_count);
    try std.testing.expectEqual(@as(u32, 2), m_wrap.glyph_count);
}
