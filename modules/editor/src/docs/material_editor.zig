//! Live PBR Material Document Editor (`.gmat`) wrapping `render3d.PbrMaterial`
//! with validated deterministic text serialization, preview mesh selector,
//! IBL presets, file load/save, and `CommandHistory` undo/redo wiring.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const render3d = @import("gamique_render3d");
const scene = @import("gamique_scene");
const ui = @import("gamique_ui");
const commands = @import("../commands.zig");

pub const PreviewMeshKind = enum(u8) {
    sphere = 0,
    cube = 1,
    plane = 2,
};

pub const IblEnvPreset = enum(u8) {
    studio = 0,
    sunset = 1,
    overcast = 2,
    night = 3,
};

pub const MaterialAsset = struct {
    name: scene.NameStr = scene.NameStr.fromSlice("NewMaterial"),
    material: render3d.PbrMaterial = .{},
    base_color_path: scene.PathStr = scene.PathStr.empty,
    normal_path: scene.PathStr = scene.PathStr.empty,
    metallic_roughness_path: scene.PathStr = scene.PathStr.empty,

    pub fn serializeText(self: *const MaterialAsset, gpa: Allocator) ![]u8 {
        const m = self.material;
        return std.fmt.allocPrint(
            gpa,
            \\GMAT 1
            \\name={s}
            \\base_color={d:.4},{d:.4},{d:.4},{d:.4}
            \\metallic={d:.4}
            \\roughness={d:.4}
            \\occlusion={d:.4}
            \\normal_scale={d:.4}
            \\emissive={d:.4},{d:.4},{d:.4}
            \\alpha_mode={s}
            \\alpha_cutoff={d:.4}
            \\double_sided={s}
            \\base_color_path={s}
            \\normal_path={s}
            \\metallic_roughness_path={s}
            \\
        ,
            .{
                self.name.slice(),
                m.base_color_factor.r,
                m.base_color_factor.g,
                m.base_color_factor.b,
                m.base_color_factor.a,
                m.metallic_factor,
                m.roughness_factor,
                m.occlusion_strength,
                m.normal_scale,
                m.emissive_factor.x,
                m.emissive_factor.y,
                m.emissive_factor.z,
                @tagName(m.alpha_mode),
                m.alpha_cutoff,
                if (m.double_sided) "true" else "false",
                self.base_color_path.slice(),
                self.normal_path.slice(),
                self.metallic_roughness_path.slice(),
            },
        );
    }

    pub fn deserializeText(text: []const u8) !MaterialAsset {
        var out: MaterialAsset = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        const hdr = std.mem.trim(u8, lines.next() orelse return error.InvalidMaterialFile, " \t\r");
        if (!std.mem.eql(u8, hdr, "GMAT 1")) return error.InvalidMaterialFile;

        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const k = std.mem.trim(u8, line[0..eq], " \t");
            const v = std.mem.trim(u8, line[eq + 1 ..], " \t");

            if (std.mem.eql(u8, k, "name")) {
                out.name = scene.NameStr.fromSlice(v);
            } else if (std.mem.eql(u8, k, "base_color")) {
                var vals: [4]f32 = .{ 1, 1, 1, 1 };
                try parseCsvFloatsStrict(v, &vals);
                out.material.base_color_factor = math.Color.rgba(
                    std.math.clamp(vals[0], 0.0, 100.0),
                    std.math.clamp(vals[1], 0.0, 100.0),
                    std.math.clamp(vals[2], 0.0, 100.0),
                    std.math.clamp(vals[3], 0.0, 1.0),
                );
            } else if (std.mem.eql(u8, k, "metallic")) {
                out.material.metallic_factor = std.math.clamp(try parseFiniteFloat(v), 0.0, 1.0);
            } else if (std.mem.eql(u8, k, "roughness")) {
                out.material.roughness_factor = std.math.clamp(try parseFiniteFloat(v), 0.04, 1.0);
            } else if (std.mem.eql(u8, k, "occlusion")) {
                out.material.occlusion_strength = std.math.clamp(try parseFiniteFloat(v), 0.0, 1.0);
            } else if (std.mem.eql(u8, k, "normal_scale")) {
                out.material.normal_scale = std.math.clamp(try parseFiniteFloat(v), 0.0, 4.0);
            } else if (std.mem.eql(u8, k, "emissive")) {
                var vals: [3]f32 = .{ 0, 0, 0 };
                try parseCsvFloatsStrict(v, &vals);
                out.material.emissive_factor = math.Vec3.init(
                    std.math.clamp(vals[0], 0.0, 1000.0),
                    std.math.clamp(vals[1], 0.0, 1000.0),
                    std.math.clamp(vals[2], 0.0, 1000.0),
                );
            } else if (std.mem.eql(u8, k, "alpha_mode")) {
                if (std.mem.eql(u8, v, "mask")) {
                    out.material.alpha_mode = .mask;
                } else if (std.mem.eql(u8, v, "blend")) {
                    out.material.alpha_mode = .blend;
                } else if (std.mem.eql(u8, v, "opaque_mode") or std.mem.eql(u8, v, "opaque")) {
                    out.material.alpha_mode = .opaque_mode;
                } else {
                    return error.InvalidMaterialFile;
                }
            } else if (std.mem.eql(u8, k, "alpha_cutoff")) {
                out.material.alpha_cutoff = std.math.clamp(try parseFiniteFloat(v), 0.0, 1.0);
            } else if (std.mem.eql(u8, k, "double_sided")) {
                if (std.mem.eql(u8, v, "true")) {
                    out.material.double_sided = true;
                } else if (std.mem.eql(u8, v, "false")) {
                    out.material.double_sided = false;
                } else {
                    return error.InvalidMaterialFile;
                }
            } else if (std.mem.eql(u8, k, "base_color_path")) {
                out.base_color_path = scene.PathStr.fromSlice(v);
            } else if (std.mem.eql(u8, k, "normal_path")) {
                out.normal_path = scene.PathStr.fromSlice(v);
            } else if (std.mem.eql(u8, k, "metallic_roughness_path")) {
                out.metallic_roughness_path = scene.PathStr.fromSlice(v);
            }
        }
        return out;
    }
};

fn parseFiniteFloat(s: []const u8) !f32 {
    const v = std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t")) catch return error.InvalidMaterialFile;
    if (!std.math.isFinite(v)) return error.InvalidMaterialFile;
    return v;
}

fn parseCsvFloatsStrict(s: []const u8, out: []f32) !void {
    var it = std.mem.splitScalar(u8, s, ',');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= out.len) break;
        out[i] = try parseFiniteFloat(tok);
    }
    if (i < out.len) return error.InvalidMaterialFile;
}

pub const MaterialEditorState = struct {
    asset: MaterialAsset = .{},
    doc_path: scene.PathStr = scene.PathStr.empty,
    preview_mesh: PreviewMeshKind = .sphere,
    ibl_preset: IblEnvPreset = .studio,
    mesh_idx: usize = 0,
    ibl_idx: usize = 0,
    alpha_idx: usize = 0,
    dirty: bool = false,

    pub fn syncUiIndices(self: *MaterialEditorState) void {
        self.alpha_idx = switch (self.asset.material.alpha_mode) {
            .opaque_mode => 0,
            .mask => 1,
            .blend => 2,
        };
        self.mesh_idx = @backingInt(self.preview_mesh);
        self.ibl_idx = @backingInt(self.ibl_preset);
    }

    pub fn loadAsset(self: *MaterialEditorState, asset: MaterialAsset, path: []const u8) void {
        self.asset = asset;
        self.doc_path = scene.PathStr.fromSlice(path);
        self.dirty = false;
        self.syncUiIndices();
    }

    pub fn loadFromFile(self: *MaterialEditorState, io: core.Io, gpa: Allocator, path: []const u8) !void {
        const bytes = try core.compat.readFileAlloc(io, gpa, path, 1024 * 1024);
        defer gpa.free(bytes);
        const parsed = try MaterialAsset.deserializeText(bytes);
        self.loadAsset(parsed, path);
    }

    pub fn saveToFile(self: *MaterialEditorState, io: core.Io, gpa: Allocator, path: []const u8) !void {
        const txt = try self.asset.serializeText(gpa);
        defer gpa.free(txt);
        if (std.fs.path.dirname(path)) |dir| {
            try core.compat.makePath(io, dir);
        }
        try core.compat.writeFileAll(io, path, txt);
        self.doc_path = scene.PathStr.fromSlice(path);
        self.dirty = false;
    }

    fn applySnapshot(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MaterialEditorState = @ptrCast(@alignCast(raw));
        if (bytes.len != @sizeOf(MaterialAsset)) return error.InvalidSnapshot;
        @memcpy(std.mem.asBytes(&self.asset), bytes);
        self.syncUiIndices();
        self.dirty = true;
    }

    pub fn draw(self: *MaterialEditorState, ui_ctx: *ui.UiContext) !void {
        try self.drawWithHistory(ui_ctx, null, null, 0);
    }

    pub fn drawWithHistory(
        self: *MaterialEditorState,
        ui_ctx: *ui.UiContext,
        history: ?*commands.CommandHistory,
        io: ?core.Io,
        timestamp_ns: u64,
    ) !void {
        self.syncUiIndices();
        const before = self.asset;
        var changed = false;

        _ = try ui_ctx.beginRow(6.0);
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "PreviewMesh", &.{ "Sphere", "Cube", "Plane" }, &self.mesh_idx, .{ .fixed = 100.0 })) {
            self.preview_mesh = @fromBackingInt(@as(u8, @intCast(@min(self.mesh_idx, 2))));
        }
        if (try ui.widgets.dropdownWithWidth(ui_ctx, "IBL Env", &.{ "Studio", "Sunset", "Overcast", "Night" }, &self.ibl_idx, .{ .fixed = 100.0 })) {
            self.ibl_preset = @fromBackingInt(@as(u8, @intCast(@min(self.ibl_idx, 3))));
        }
        if (!self.doc_path.isEmpty()) {
            if ((try ui.widgets.button(ui_ctx, "Save", .{ .primary = self.dirty })).clicked) {
                if (io) |valid_io| {
                    self.saveToFile(valid_io, ui_ctx.gpa, self.doc_path.slice()) catch {};
                }
            }
        }
        ui_ctx.endRow();

        try ui.widgets.beginScrollArea(ui_ctx, "mat_ed_scroll", .{ .grow = .{} }, .{ .grow = .{} });
        defer ui.widgets.endScrollArea(ui_ctx);

        try ui.widgets.label(ui_ctx, "PBR Metallic-Roughness Parameters", .{ .variant = .heading });
        if (try ui.widgets.colorPicker(ui_ctx, "Base Color", &self.asset.material.base_color_factor)) changed = true;
        if (try ui.widgets.sliderFloat(ui_ctx, "Metallic", &self.asset.material.metallic_factor, 0.0, 1.0)) changed = true;
        if (try ui.widgets.sliderFloat(ui_ctx, "Roughness", &self.asset.material.roughness_factor, 0.04, 1.0)) changed = true;
        if (try ui.widgets.sliderFloat(ui_ctx, "Occlusion", &self.asset.material.occlusion_strength, 0.0, 1.0)) changed = true;
        if (try ui.widgets.sliderFloat(ui_ctx, "Normal Scale", &self.asset.material.normal_scale, 0.0, 4.0)) changed = true;
        if (try ui.widgets.vec3Input(ui_ctx, "Emissive", &self.asset.material.emissive_factor, 0.1)) changed = true;
        if (try ui.widgets.dropdown(ui_ctx, "Alpha Mode", &.{ "Opaque", "Mask", "Blend" }, &self.alpha_idx)) {
            self.asset.material.alpha_mode = switch (self.alpha_idx) {
                1 => .mask,
                2 => .blend,
                else => .opaque_mode,
            };
            changed = true;
        }
        if ((try ui.widgets.checkbox(ui_ctx, "Double Sided", &self.asset.material.double_sided)).clicked) changed = true;

        if (changed) {
            self.dirty = true;
            if (history) |h| {
                const key = @intFromPtr(self) ^ 0x4D41_5445_4400_0001;
                const cmd = try commands.DocSnapshotCommand.create(
                    h.gpa,
                    self,
                    applySnapshot,
                    std.mem.asBytes(&before),
                    std.mem.asBytes(&self.asset),
                    "Edit Material",
                    key,
                    timestamp_ns,
                );
                try h.pushCommitted(cmd);
            }
        }
    }
};
