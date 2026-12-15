const std = @import("std");

pub const RhiBackend = enum {
    sdl3,
    null,
};

pub const AudioBackend = enum {
    sdl3,
    null,
};

pub const Physics2DBackend = enum {
    builtin,
    box2d,
};

pub const Physics2DOption = enum {
    auto,
    builtin,
    box2d,
};

pub const Physics3DBackend = enum {
    builtin,
    jolt,
};

pub const Physics3DOption = enum {
    auto,
    builtin,
    jolt,
};

const ModuleGraph = struct {
    options: *std.Build.Module,
    core: *std.Build.Module,
    math: *std.Build.Module,
    ecs: *std.Build.Module,
    sdl3: *std.Build.Module,
    platform: *std.Build.Module,
    rhi: *std.Build.Module,
    graph: *std.Build.Module,
    postprocess: *std.Build.Module,
    debug_draw: *std.Build.Module,
    render2d: *std.Build.Module,
    render3d: *std.Build.Module,
    assets: *std.Build.Module,
    audio: *std.Build.Module,
    physics2d: *std.Build.Module,
    physics3d: *std.Build.Module,
    app: *std.Build.Module,
    gamique: *std.Build.Module,
    shaders: *std.Build.Module,
};

fn makeLazyPath(b: *std.Build, p: []const u8) std.Build.LazyPath {
    if (std.fs.path.isAbsolute(p)) {
        return .{ .cwd_relative = p };
    }
    return b.path(p);
}

fn buildModuleGraph(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    rhi_backend: RhiBackend,
    audio_backend: AudioBackend,
    physics2d_backend: Physics2DBackend,
    physics3d_backend: Physics3DBackend,
    enable_profile: bool,
    export_public: bool,
) ModuleGraph {
    const opts = b.addOptions();
    opts.addOption(RhiBackend, "rhi_backend", rhi_backend);
    opts.addOption(AudioBackend, "audio_backend", audio_backend);
    opts.addOption(Physics2DBackend, "physics2d_backend", physics2d_backend);
    opts.addOption(Physics3DBackend, "physics3d_backend", physics3d_backend);
    opts.addOption(bool, "enable_profile", enable_profile);
    const options_mod = opts.createModule();

    const createOrExport = struct {
        fn make(
            builder: *std.Build,
            pub_name: []const u8,
            pub_export: bool,
            cfg: std.Build.Module.CreateOptions,
        ) *std.Build.Module {
            return if (pub_export) builder.addModule(pub_name, cfg) else builder.createModule(cfg);
        }
    }.make;

    // Layer 0 — Pure Zig, zero external dependencies
    const core_mod = createOrExport(b, "gamique_core", export_public, .{
        .root_source_file = b.path("modules/core/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
        },
    });

    const math_mod = createOrExport(b, "gamique_math", export_public, .{
        .root_source_file = b.path("modules/math/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const ecs_mod = createOrExport(b, "gamique_ecs", export_public, .{
        .root_source_file = b.path("modules/ecs/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
        },
    });

    // Layer 1 — Platform & Swappable RHI
    const sdl3_mod = createOrExport(b, "gamique_sdl3", export_public, .{
        .root_source_file = b.path("modules/sdl3/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
        },
    });

    const platform_mod = createOrExport(b, "gamique_platform", export_public, .{
        .root_source_file = b.path("modules/platform/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_sdl3", .module = sdl3_mod },
        },
    });

    const rhi_mod = createOrExport(b, "gamique_rhi", export_public, .{
        .root_source_file = b.path("modules/rhi/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_sdl3", .module = sdl3_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    // Layer 2 — Unified Rendering, Assets, Audio & Physics Subsystems
    const graph_mod = createOrExport(b, "gamique_graph", export_public, .{
        .root_source_file = b.path("modules/render_graph/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    const postprocess_mod = createOrExport(b, "gamique_postprocess", export_public, .{
        .root_source_file = b.path("modules/postprocess/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_graph", .module = graph_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    const debug_draw_mod = createOrExport(b, "gamique_debug_draw", export_public, .{
        .root_source_file = b.path("modules/debug_draw/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    const render2d_mod = createOrExport(b, "gamique_render2d", export_public, .{
        .root_source_file = b.path("modules/render2d/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    const render3d_mod = createOrExport(b, "gamique_render3d", export_public, .{
        .root_source_file = b.path("modules/render3d/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_graph", .module = graph_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
        },
    });

    const assets_mod = createOrExport(b, "gamique_assets", export_public, .{
        .root_source_file = b.path("modules/assets/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
        },
    });

    const audio_mod = createOrExport(b, "gamique_audio", export_public, .{
        .root_source_file = b.path("modules/audio/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_sdl3", .module = sdl3_mod },
        },
    });

    const physics2d_mod = createOrExport(b, "gamique_physics2d", export_public, .{
        .root_source_file = b.path("modules/physics2d/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
        },
    });

    const physics3d_mod = createOrExport(b, "gamique_physics3d", export_public, .{
        .root_source_file = b.path("modules/physics3d/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_options", .module = options_mod },
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
        },
    });

    // Layer 3 — Optional App & Umbrella Facade
    const app_mod = createOrExport(b, "gamique_app", export_public, .{
        .root_source_file = b.path("modules/app/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_ecs", .module = ecs_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_graph", .module = graph_mod },
            .{ .name = "gamique_postprocess", .module = postprocess_mod },
            .{ .name = "gamique_debug_draw", .module = debug_draw_mod },
            .{ .name = "gamique_render2d", .module = render2d_mod },
            .{ .name = "gamique_render3d", .module = render3d_mod },
        },
    });

    const gamique_mod = createOrExport(b, "gamique", export_public, .{
        .root_source_file = b.path("src/gamique.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
            .{ .name = "gamique_math", .module = math_mod },
            .{ .name = "gamique_ecs", .module = ecs_mod },
            .{ .name = "gamique_sdl3", .module = sdl3_mod },
            .{ .name = "gamique_platform", .module = platform_mod },
            .{ .name = "gamique_rhi", .module = rhi_mod },
            .{ .name = "gamique_graph", .module = graph_mod },
            .{ .name = "gamique_postprocess", .module = postprocess_mod },
            .{ .name = "gamique_debug_draw", .module = debug_draw_mod },
            .{ .name = "gamique_render2d", .module = render2d_mod },
            .{ .name = "gamique_render3d", .module = render3d_mod },
            .{ .name = "gamique_assets", .module = assets_mod },
            .{ .name = "gamique_audio", .module = audio_mod },
            .{ .name = "gamique_physics2d", .module = physics2d_mod },
            .{ .name = "gamique_physics3d", .module = physics3d_mod },
            .{ .name = "gamique_app", .module = app_mod },
        },
    });

    // Build-time JSON reflection -> generated `gamique_shader_reflection` module
    const reflect_tool_mod = b.createModule(.{
        .root_source_file = b.path("tools/shader_reflect.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    });
    const reflect_exe = b.addExecutable(.{
        .name = "shader_reflect",
        .root_module = reflect_tool_mod,
    });
    const reflect_run = b.addRunArtifact(reflect_exe);
    const generated_reflect = reflect_run.addOutputFileArg("shader_reflection.zig");
    const reflection_inputs = [_]struct { ident: []const u8, path: []const u8 }{
        .{ .ident = "sprite2d_vert", .path = "shaders/compiled/sprite2d.vert.json" },
        .{ .ident = "sprite2d_frag", .path = "shaders/compiled/sprite2d.frag.json" },
        .{ .ident = "mesh3d_basic_vert", .path = "shaders/compiled/mesh3d_basic.vert.json" },
        .{ .ident = "mesh3d_basic_frag", .path = "shaders/compiled/mesh3d_basic.frag.json" },
        .{ .ident = "fullscreen_vert", .path = "shaders/compiled/fullscreen.vert.json" },
        .{ .ident = "bloom_prefilter_frag", .path = "shaders/compiled/bloom_prefilter.frag.json" },
        .{ .ident = "kawase_down_frag", .path = "shaders/compiled/kawase_down.frag.json" },
        .{ .ident = "kawase_up_frag", .path = "shaders/compiled/kawase_up.frag.json" },
        .{ .ident = "tonemap_frag", .path = "shaders/compiled/tonemap.frag.json" },
        .{ .ident = "fxaa_frag", .path = "shaders/compiled/fxaa.frag.json" },
        .{ .ident = "msdf_text_vert", .path = "shaders/compiled/msdf_text.vert.json" },
        .{ .ident = "msdf_text_frag", .path = "shaders/compiled/msdf_text.frag.json" },
        .{ .ident = "debug_line_vert", .path = "shaders/compiled/debug_line.vert.json" },
        .{ .ident = "debug_line_frag", .path = "shaders/compiled/debug_line.frag.json" },
        .{ .ident = "frustum_cull_comp", .path = "shaders/compiled/frustum_cull.comp.json" },
        .{ .ident = "cluster_cull_comp", .path = "shaders/compiled/cluster_cull.comp.json" },
        .{ .ident = "ibl_brdf_lut_comp", .path = "shaders/compiled/ibl_brdf_lut.comp.json" },
        .{ .ident = "ibl_irradiance_comp", .path = "shaders/compiled/ibl_irradiance.comp.json" },
        .{ .ident = "ibl_prefilter_comp", .path = "shaders/compiled/ibl_prefilter.comp.json" },
        .{ .ident = "pbr_shadow_vert", .path = "shaders/compiled/pbr_shadow.vert.json" },
        .{ .ident = "pbr_shadow_frag", .path = "shaders/compiled/pbr_shadow.frag.json" },
        .{ .ident = "pbr_shadow_mask_vert", .path = "shaders/compiled/pbr_shadow_mask.vert.json" },
        .{ .ident = "pbr_shadow_mask_frag", .path = "shaders/compiled/pbr_shadow_mask.frag.json" },
        .{ .ident = "pbr_mesh_vert", .path = "shaders/compiled/pbr_mesh.vert.json" },
        .{ .ident = "pbr_mesh_frag", .path = "shaders/compiled/pbr_mesh.frag.json" },
        .{ .ident = "skybox_vert", .path = "shaders/compiled/skybox.vert.json" },
        .{ .ident = "skybox_frag", .path = "shaders/compiled/skybox.frag.json" },
    };
    for (reflection_inputs) |ri| {
        reflect_run.addPrefixedFileArg(b.fmt("{s}=", .{ri.ident}), b.path(ri.path));
    }
    const reflect_mod = b.createModule(.{
        .root_source_file = generated_reflect,
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_rhi", .module = rhi_mod },
        },
    });

    const shaders_mod = createOrExport(b, "gamique_shaders", export_public, .{
        .root_source_file = b.path("shaders/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_postprocess", .module = postprocess_mod },
            .{ .name = "gamique_debug_draw", .module = debug_draw_mod },
            .{ .name = "gamique_render2d", .module = render2d_mod },
            .{ .name = "gamique_render3d", .module = render3d_mod },
            .{ .name = "gamique_shader_reflection", .module = reflect_mod },
        },
    });

    return .{
        .options = options_mod,
        .core = core_mod,
        .math = math_mod,
        .ecs = ecs_mod,
        .sdl3 = sdl3_mod,
        .platform = platform_mod,
        .rhi = rhi_mod,
        .graph = graph_mod,
        .postprocess = postprocess_mod,
        .debug_draw = debug_draw_mod,
        .render2d = render2d_mod,
        .render3d = render3d_mod,
        .assets = assets_mod,
        .audio = audio_mod,
        .physics2d = physics2d_mod,
        .physics3d = physics3d_mod,
        .app = app_mod,
        .gamique = gamique_mod,
        .shaders = shaders_mod,
    };
}

fn rootFileExists(b: *std.Build, rel_path: []const u8) bool {
    const f = b.root.openFile(b.graph.io, rel_path, .{}) catch return false;
    f.close(b.graph.io);
    return true;
}

fn anyFileExists(b: *std.Build, p: []const u8) bool {
    const f = if (std.fs.path.isAbsolute(p))
        std.Io.Dir.openFileAbsolute(b.graph.io, p, .{}) catch return false
    else
        b.root.openFile(b.graph.io, p, .{}) catch return false;
    f.close(b.graph.io);
    return true;
}

fn compareVersionedNames(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        const da = std.ascii.isDigit(a[ia]);
        const db = std.ascii.isDigit(b[ib]);
        if (da and db) {
            var ea = ia;
            while (ea < a.len and std.ascii.isDigit(a[ea])) : (ea += 1) {}
            var eb = ib;
            while (eb < b.len and std.ascii.isDigit(b[eb])) : (eb += 1) {}

            var za = ia;
            while (za < ea and a[za] == '0') : (za += 1) {}
            var zb = ib;
            while (zb < eb and b[zb] == '0') : (zb += 1) {}

            const na = a[za..ea];
            const nb = b[zb..eb];
            if (na.len != nb.len) return std.math.order(na.len, nb.len);
            const ord = std.mem.order(u8, na, nb);
            if (ord != .eq) return ord;

            if (ea - ia != eb - ib) return std.math.order(ea - ia, eb - ib);
            ia = ea;
            ib = eb;
        } else {
            if (a[ia] != b[ib]) return std.math.order(a[ia], b[ib]);
            ia += 1;
            ib += 1;
        }
    }
    return std.math.order(a.len, b.len);
}

fn detectThirdPartyDir(
    b: *std.Build,
    dir_prefix: []const u8,
    sentinel_parts: []const []const u8,
) ?[]const u8 {
    var tp_dir = b.root.openDir(b.graph.io, "third_party", .{ .iterate = true }) catch return null;
    defer tp_dir.close(b.graph.io);

    var best_name: ?[]const u8 = null;
    var best_path: ?[]const u8 = null;

    var it = tp_dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, dir_prefix)) continue;

        const dir_name = b.dupe(entry.name);
        const cand = b.pathJoin(&.{ "third_party", dir_name });
        var full_parts: [8][]const u8 = undefined;
        full_parts[0] = cand;
        for (sentinel_parts, 0..) |sp, idx| {
            full_parts[idx + 1] = sp;
        }
        const sentinel = b.pathJoin(full_parts[0 .. sentinel_parts.len + 1]);
        if (rootFileExists(b, sentinel)) {
            if (best_name == null or compareVersionedNames(dir_name, best_name.?) == .gt) {
                best_name = dir_name;
                best_path = cand;
            }
        }
    }
    return best_path;
}

fn detectSdl3Prefix(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    sdl3_prefix_opt: ?[]const u8,
) ?[]const u8 {
    if (sdl3_prefix_opt) |pfx| return pfx;
    if (target.result.os.tag != .windows) return null;

    const arch_subdir: ?[]const u8 = switch (target.result.cpu.arch) {
        .x86_64 => "x86_64-w64-mingw32",
        .x86 => "i686-w64-mingw32",
        .aarch64 => "aarch64-w64-mingw32",
        else => null,
    };

    var tp_dir = b.root.openDir(b.graph.io, "third_party", .{ .iterate = true }) catch return null;
    defer tp_dir.close(b.graph.io);

    var best_dir_name: ?[]const u8 = null;
    var best_prefix: ?[]const u8 = null;

    var it = tp_dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "SDL3-")) continue;

        const dir_name = b.dupe(entry.name);
        var candidate_prefix: ?[]const u8 = null;
        if (arch_subdir) |arch_dir| {
            const arch_pfx = b.pathJoin(&.{ "third_party", dir_name, arch_dir });
            const arch_hdr = b.pathJoin(&.{ arch_pfx, "include", "SDL3", "SDL.h" });
            if (rootFileExists(b, arch_hdr)) {
                candidate_prefix = arch_pfx;
            }
        }
        if (candidate_prefix == null) {
            const flat_pfx = b.pathJoin(&.{ "third_party", dir_name });
            const flat_hdr = b.pathJoin(&.{ flat_pfx, "include", "SDL3", "SDL.h" });
            if (rootFileExists(b, flat_hdr)) {
                candidate_prefix = flat_pfx;
            }
        }
        if (candidate_prefix) |cand| {
            if (best_dir_name == null or compareVersionedNames(dir_name, best_dir_name.?) == .gt) {
                best_dir_name = dir_name;
                best_prefix = cand;
            }
        }
    }
    return best_prefix;
}

fn detectShadercross(b: *std.Build) ?[]const u8 {
    const exe_name = if (b.graph.host.result.os.tag == .windows) "shadercross.exe" else "shadercross";
    const os_token: ?[]const u8 = switch (b.graph.host.result.os.tag) {
        .windows => "windows",
        .linux => "linux",
        .macos => "macos",
        else => null,
    };
    const arch_tokens: []const []const u8 = switch (b.graph.host.result.cpu.arch) {
        .x86_64 => &.{ "x64", "x86_64", "amd64" },
        .aarch64 => &.{ "arm64", "aarch64" },
        .x86 => &.{ "x86", "i686" },
        else => &.{},
    };

    var sc_dir = b.root.openDir(b.graph.io, "third_party/SDL3_shadercross", .{ .iterate = true }) catch return null;
    defer sc_dir.close(b.graph.io);

    var best_score: i32 = -1;
    var best_dir_name: ?[]const u8 = null;
    var best_exe: ?[]const u8 = null;

    var it = sc_dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const dir_name = b.dupe(entry.name);
        const rel_exe = b.pathJoin(&.{ "third_party", "SDL3_shadercross", dir_name, "bin", exe_name });
        if (!rootFileExists(b, rel_exe)) continue;

        var score: i32 = 0;
        if (os_token) |os_tok| {
            if (std.mem.indexOf(u8, dir_name, os_tok) != null) score += 2;
        }
        for (arch_tokens) |arch_tok| {
            if (std.mem.indexOf(u8, dir_name, arch_tok) != null) {
                score += 1;
                break;
            }
        }
        if (score > best_score or (score == best_score and (best_dir_name == null or compareVersionedNames(dir_name, best_dir_name.?) == .gt))) {
            best_score = score;
            best_dir_name = dir_name;
            best_exe = rel_exe;
        }
    }
    return best_exe;
}

fn buildBox2dLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    box2d_prefix: []const u8,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(makeLazyPath(b, b.pathJoin(&.{ box2d_prefix, "include" })));
    mod.addIncludePath(makeLazyPath(b, b.pathJoin(&.{ box2d_prefix, "src" })));

    const c_sources = [_][]const u8{
        "aabb.c",
        "arena_allocator.c",
        "bitset.c",
        "body.c",
        "broad_phase.c",
        "constraint_graph.c",
        "contact.c",
        "contact_solver.c",
        "contact_solver_w4.c",
        "contact_solver_w8.c",
        "core.c",
        "distance.c",
        "distance_joint.c",
        "dynamic_tree.c",
        "geometry.c",
        "hull.c",
        "id_pool.c",
        "island.c",
        "joint.c",
        "manifold.c",
        "math_functions.c",
        "motor_joint.c",
        "mover.c",
        "mover_joint.c",
        "parallel_for.c",
        "physics_world.c",
        "pogo_joint.c",
        "prismatic_joint.c",
        "recording.c",
        "replay.c",
        "revolute_joint.c",
        "scheduler.c",
        "sensor.c",
        "shape.c",
        "simd.c",
        "snapshot.c",
        "solver.c",
        "solver_set.c",
        "table.c",
        "timer.c",
        "types.c",
        "weld_joint.c",
        "wheel_joint.c",
    };

    const flags: []const []const u8 = &.{
        "-std=gnu17",
        "-ffp-contract=off",
        "-fno-sanitize=undefined",
    };

    for (c_sources) |src| {
        mod.addCSourceFile(.{
            .file = makeLazyPath(b, b.pathJoin(&.{ box2d_prefix, "src", src })),
            .flags = flags,
        });
    }

    return b.addLibrary(.{
        .name = "box2d",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildJoltLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    jolt_prefix: []const u8,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    mod.addIncludePath(makeLazyPath(b, jolt_prefix));
    mod.addIncludePath(b.path("modules/physics3d/src"));

    const cpp_sources = [_][]const u8{
        "AABBTree/AABBTreeBuilder.cpp",
        "Compute/ComputeSystem.cpp",
        "Core/Color.cpp",
        "Core/Factory.cpp",
        "Core/IssueReporting.cpp",
        "Core/JobSystemSingleThreaded.cpp",
        "Core/JobSystemThreadPool.cpp",
        "Core/JobSystemWithBarrier.cpp",
        "Core/LinearCurve.cpp",
        "Core/Memory.cpp",
        "Core/Profiler.cpp",
        "Core/RTTI.cpp",
        "Core/Semaphore.cpp",
        "Core/StringTools.cpp",
        "Core/TickCounter.cpp",
        "Geometry/ConvexHullBuilder.cpp",
        "Geometry/ConvexHullBuilder2D.cpp",
        "Geometry/Indexify.cpp",
        "Geometry/OrientedBox.cpp",
        "Math/Vec3.cpp",
        "ObjectStream/SerializableObject.cpp",
        "Physics/Body/Body.cpp",
        "Physics/Body/BodyCreationSettings.cpp",
        "Physics/Body/BodyInterface.cpp",
        "Physics/Body/BodyManager.cpp",
        "Physics/Body/MassProperties.cpp",
        "Physics/Body/MotionProperties.cpp",
        "Physics/Character/Character.cpp",
        "Physics/Character/CharacterBase.cpp",
        "Physics/Character/CharacterVirtual.cpp",
        "Physics/Collision/BroadPhase/BroadPhase.cpp",
        "Physics/Collision/BroadPhase/BroadPhaseBruteForce.cpp",
        "Physics/Collision/BroadPhase/BroadPhaseQuadTree.cpp",
        "Physics/Collision/BroadPhase/QuadTree.cpp",
        "Physics/Collision/CastConvexVsTriangles.cpp",
        "Physics/Collision/CastSphereVsTriangles.cpp",
        "Physics/Collision/CollideConvexVsTriangles.cpp",
        "Physics/Collision/CollideSphereVsTriangles.cpp",
        "Physics/Collision/CollisionDispatch.cpp",
        "Physics/Collision/CollisionGroup.cpp",
        "Physics/Collision/EstimateCollisionResponse.cpp",
        "Physics/Collision/GroupFilter.cpp",
        "Physics/Collision/GroupFilterTable.cpp",
        "Physics/Collision/ManifoldBetweenTwoFaces.cpp",
        "Physics/Collision/NarrowPhaseQuery.cpp",
        "Physics/Collision/NarrowPhaseStats.cpp",
        "Physics/Collision/PhysicsMaterial.cpp",
        "Physics/Collision/PhysicsMaterialSimple.cpp",
        "Physics/Collision/Shape/BoxShape.cpp",
        "Physics/Collision/Shape/CapsuleShape.cpp",
        "Physics/Collision/Shape/CompoundShape.cpp",
        "Physics/Collision/Shape/ConvexHullShape.cpp",
        "Physics/Collision/Shape/ConvexShape.cpp",
        "Physics/Collision/Shape/CylinderShape.cpp",
        "Physics/Collision/Shape/DecoratedShape.cpp",
        "Physics/Collision/Shape/EmptyShape.cpp",
        "Physics/Collision/Shape/HeightFieldShape.cpp",
        "Physics/Collision/Shape/MeshShape.cpp",
        "Physics/Collision/Shape/MutableCompoundShape.cpp",
        "Physics/Collision/Shape/OffsetCenterOfMassShape.cpp",
        "Physics/Collision/Shape/PlaneShape.cpp",
        "Physics/Collision/Shape/RotatedTranslatedShape.cpp",
        "Physics/Collision/Shape/ScaledShape.cpp",
        "Physics/Collision/Shape/Shape.cpp",
        "Physics/Collision/Shape/SphereShape.cpp",
        "Physics/Collision/Shape/StaticCompoundShape.cpp",
        "Physics/Collision/Shape/TaperedCapsuleShape.cpp",
        "Physics/Collision/Shape/TaperedCylinderShape.cpp",
        "Physics/Collision/Shape/TriangleShape.cpp",
        "Physics/Collision/TransformedShape.cpp",
        "Physics/Constraints/ConeConstraint.cpp",
        "Physics/Constraints/Constraint.cpp",
        "Physics/Constraints/ConstraintManager.cpp",
        "Physics/Constraints/ContactConstraintManager.cpp",
        "Physics/Constraints/DistanceConstraint.cpp",
        "Physics/Constraints/FixedConstraint.cpp",
        "Physics/Constraints/GearConstraint.cpp",
        "Physics/Constraints/HingeConstraint.cpp",
        "Physics/Constraints/MotorSettings.cpp",
        "Physics/Constraints/PathConstraint.cpp",
        "Physics/Constraints/PathConstraintPath.cpp",
        "Physics/Constraints/PathConstraintPathHermite.cpp",
        "Physics/Constraints/PointConstraint.cpp",
        "Physics/Constraints/PulleyConstraint.cpp",
        "Physics/Constraints/RackAndPinionConstraint.cpp",
        "Physics/Constraints/SixDOFConstraint.cpp",
        "Physics/Constraints/SliderConstraint.cpp",
        "Physics/Constraints/SpringSettings.cpp",
        "Physics/Constraints/SwingTwistConstraint.cpp",
        "Physics/Constraints/TwoBodyConstraint.cpp",
        "Physics/DeterminismLog.cpp",
        "Physics/Hair/Hair.cpp",
        "Physics/Hair/HairSettings.cpp",
        "Physics/Hair/HairShaders.cpp",
        "Physics/Hair/RegisterHair.cpp",
        "Physics/IslandBuilder.cpp",
        "Physics/LargeIslandSplitter.cpp",
        "Physics/PhysicsScene.cpp",
        "Physics/PhysicsSystem.cpp",
        "Physics/PhysicsUpdateContext.cpp",
        "Physics/Ragdoll/Ragdoll.cpp",
        "Physics/SoftBody/SoftBodyCreationSettings.cpp",
        "Physics/SoftBody/SoftBodyMotionProperties.cpp",
        "Physics/SoftBody/SoftBodyShape.cpp",
        "Physics/SoftBody/SoftBodySharedSettings.cpp",
        "Physics/StateRecorderImpl.cpp",
        "Physics/Vehicle/MotorcycleController.cpp",
        "Physics/Vehicle/TrackedVehicleController.cpp",
        "Physics/Vehicle/VehicleAntiRollBar.cpp",
        "Physics/Vehicle/VehicleCollisionTester.cpp",
        "Physics/Vehicle/VehicleConstraint.cpp",
        "Physics/Vehicle/VehicleController.cpp",
        "Physics/Vehicle/VehicleDifferential.cpp",
        "Physics/Vehicle/VehicleEngine.cpp",
        "Physics/Vehicle/VehicleTrack.cpp",
        "Physics/Vehicle/VehicleTransmission.cpp",
        "Physics/Vehicle/Wheel.cpp",
        "Physics/Vehicle/WheeledVehicleController.cpp",
        "RegisterTypes.cpp",
        "Renderer/DebugRenderer.cpp",
        "Renderer/DebugRendererPlayback.cpp",
        "Renderer/DebugRendererRecorder.cpp",
        "Renderer/DebugRendererSimple.cpp",
        "Skeleton/SkeletalAnimation.cpp",
        "Skeleton/Skeleton.cpp",
        "Skeleton/SkeletonMapper.cpp",
        "Skeleton/SkeletonPose.cpp",
        "TriangleSplitter/TriangleSplitter.cpp",
        "TriangleSplitter/TriangleSplitterBinning.cpp",
        "TriangleSplitter/TriangleSplitterMean.cpp",
    };

    const flags: []const []const u8 = if (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .x86)
        &.{ "-std=c++17", "-msse2", "-mfpmath=sse", "-fno-sanitize=undefined" }
    else
        &.{ "-std=c++17", "-fno-sanitize=undefined" };

    for (cpp_sources) |src| {
        mod.addCSourceFile(.{
            .file = makeLazyPath(b, b.pathJoin(&.{ jolt_prefix, "Jolt", src })),
            .flags = flags,
        });
    }
    mod.addCSourceFile(.{
        .file = b.path("modules/physics3d/src/jolt_c_bridge.cpp"),
        .flags = flags,
    });

    return b.addLibrary(.{
        .name = "jolt_bridge",
        .linkage = .static,
        .root_module = mod,
    });
}

fn linkSdl3(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    run_step: ?*std.Build.Step.Run,
    resolved_prefix: ?[]const u8,
    install_sdl3_dll: ?*std.Build.Step.InstallFile,
) void {
    exe.root_module.link_libc = true;

    if (resolved_prefix) |pfx| {
        const lib_path = b.pathJoin(&.{ pfx, "lib" });
        const bin_path = b.pathJoin(&.{ pfx, "bin" });
        const inc_path = b.pathJoin(&.{ pfx, "include" });
        exe.root_module.addLibraryPath(makeLazyPath(b, lib_path));
        exe.root_module.addLibraryPath(makeLazyPath(b, bin_path));
        exe.root_module.addIncludePath(makeLazyPath(b, inc_path));
    }

    if (run_step) |rs| {
        if (install_sdl3_dll) |dll_step| {
            rs.step.dependOn(&dll_step.step);
        }
    }

    exe.root_module.linkSystemLibrary("SDL3", .{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const rhi_backend = b.option(RhiBackend, "rhi", "RHI backend for app targets: sdl3 or null (default: sdl3)") orelse .sdl3;
    const audio_backend = b.option(AudioBackend, "audio", "Audio backend for app targets: sdl3 or null (default: matches -Drhi)") orelse
        (if (rhi_backend == .sdl3) AudioBackend.sdl3 else AudioBackend.null);
    const physics2d_opt = b.option(Physics2DOption, "physics2d", "2D physics backend: auto, builtin, or box2d (default: auto)") orelse .auto;
    const physics3d_opt = b.option(Physics3DOption, "physics3d", "3D physics backend: auto, builtin, or jolt (default: auto)") orelse .auto;
    const enable_profile = b.option(bool, "profile", "Enable built-in CPU profiling zones (default: true in debug)") orelse (optimize == .debug);
    const sdl3_prefix = b.option([]const u8, "sdl3-prefix", "Path to SDL3 development prefix (containing lib/ and bin/)");
    const shadercross_path = b.option([]const u8, "shadercross", "Path to SDL_shadercross executable");
    const box2d_prefix_opt = b.option([]const u8, "box2d-prefix", "Path to Box2D v3 source root");
    const jolt_prefix_opt = b.option([]const u8, "jolt-prefix", "Path to JoltPhysics source root");

    const resolved_sdl3_prefix = detectSdl3Prefix(b, target, sdl3_prefix);
    const resolved_box2d_prefix = box2d_prefix_opt orelse detectThirdPartyDir(b, "box2d-", &.{ "include", "box2d", "box2d.h" });
    const resolved_jolt_prefix = jolt_prefix_opt orelse detectThirdPartyDir(b, "JoltPhysics-", &.{ "Jolt", "Jolt.h" });

    const has_box2d_sources = if (resolved_box2d_prefix) |pfx|
        anyFileExists(b, b.pathJoin(&.{ pfx, "include", "box2d", "box2d.h" }))
    else
        false;
    const has_jolt_sources = if (resolved_jolt_prefix) |pfx|
        anyFileExists(b, b.pathJoin(&.{ pfx, "Jolt", "Jolt.h" }))
    else
        false;

    const physics2d_backend: Physics2DBackend = switch (physics2d_opt) {
        .auto => if (has_box2d_sources) .box2d else .builtin,
        .builtin => .builtin,
        .box2d => .box2d,
    };
    const physics3d_backend: Physics3DBackend = switch (physics3d_opt) {
        .auto => if (has_jolt_sources) .jolt else .builtin,
        .builtin => .builtin,
        .jolt => .jolt,
    };

    if (physics2d_backend == .box2d and !has_box2d_sources) {
        std.debug.panic(
            "Explicitly requested -Dphysics2d=box2d, but Box2D v3 sources were not found (expected include/box2d/box2d.h under {s}). Run scripts/fetch_deps.ps1, pass -Dbox2d-prefix=<path>, or use -Dphysics2d=builtin.",
            .{resolved_box2d_prefix orelse "third_party/box2d-*"},
        );
    }
    if (physics3d_backend == .jolt and !has_jolt_sources) {
        std.debug.panic(
            "Explicitly requested -Dphysics3d=jolt, but JoltPhysics sources were not found (expected Jolt/Jolt.h under {s}). Run scripts/fetch_deps.ps1, pass -Djolt-prefix=<path>, or use -Dphysics3d=builtin.",
            .{resolved_jolt_prefix orelse "third_party/JoltPhysics-*"},
        );
    }

    const box2d_lib: ?*std.Build.Step.Compile = if (has_box2d_sources)
        buildBox2dLib(b, target, optimize, resolved_box2d_prefix.?)
    else
        null;
    const jolt_lib: ?*std.Build.Step.Compile = if (has_jolt_sources)
        buildJoltLib(b, target, optimize, resolved_jolt_prefix.?)
    else
        null;

    const install_sdl3_dll: ?*std.Build.Step.InstallFile = if ((rhi_backend == .sdl3 or audio_backend == .sdl3) and target.result.os.tag == .windows and resolved_sdl3_prefix != null) blk: {
        const dll_path = b.pathJoin(&.{ resolved_sdl3_prefix.?, "bin", "SDL3.dll" });
        const inst = b.addInstallBinFile(makeLazyPath(b, dll_path), "SDL3.dll");
        b.getInstallStep().dependOn(&inst.step);
        break :blk inst;
    } else null;

    // Primary public module graph (uses configured -Drhi / -Daudio / -Dphysics2d / -Dphysics3d)
    const mods = buildModuleGraph(
        b,
        target,
        optimize,
        rhi_backend,
        audio_backend,
        physics2d_backend,
        physics3d_backend,
        enable_profile,
        true,
    );

    // Headless module graph (always null RHI/audio and builtin physics so `zig build test` never needs GPU/SDL3.dll)
    const test_mods = buildModuleGraph(
        b,
        target,
        optimize,
        .null,
        .null,
        .builtin,
        .builtin,
        enable_profile,
        false,
    );

    // -----------------------------------------------------------------------
    // Step: `zig build shaders` — AOT cross-compile HLSL -> SPIR-V, DXIL, MSL, JSON
    // -----------------------------------------------------------------------
    const shaders_step = b.step("shaders", "Cross-compile HLSL shaders to SPIR-V, DXIL, MSL, and JSON via SDL_shadercross");
    const ShaderSpec = struct {
        src: []const u8,
        stem: []const u8,
        stage: []const u8,
    };
    const shader_specs = [_]ShaderSpec{
        .{ .src = "shaders/src/sprite2d.vert.hlsl", .stem = "sprite2d.vert", .stage = "vertex" },
        .{ .src = "shaders/src/sprite2d.frag.hlsl", .stem = "sprite2d.frag", .stage = "fragment" },
        .{ .src = "shaders/src/mesh3d_basic.vert.hlsl", .stem = "mesh3d_basic.vert", .stage = "vertex" },
        .{ .src = "shaders/src/mesh3d_basic.frag.hlsl", .stem = "mesh3d_basic.frag", .stage = "fragment" },
        .{ .src = "shaders/src/fullscreen.vert.hlsl", .stem = "fullscreen.vert", .stage = "vertex" },
        .{ .src = "shaders/src/bloom_prefilter.frag.hlsl", .stem = "bloom_prefilter.frag", .stage = "fragment" },
        .{ .src = "shaders/src/kawase_down.frag.hlsl", .stem = "kawase_down.frag", .stage = "fragment" },
        .{ .src = "shaders/src/kawase_up.frag.hlsl", .stem = "kawase_up.frag", .stage = "fragment" },
        .{ .src = "shaders/src/tonemap.frag.hlsl", .stem = "tonemap.frag", .stage = "fragment" },
        .{ .src = "shaders/src/fxaa.frag.hlsl", .stem = "fxaa.frag", .stage = "fragment" },
        .{ .src = "shaders/src/msdf_text.vert.hlsl", .stem = "msdf_text.vert", .stage = "vertex" },
        .{ .src = "shaders/src/msdf_text.frag.hlsl", .stem = "msdf_text.frag", .stage = "fragment" },
        .{ .src = "shaders/src/debug_line.vert.hlsl", .stem = "debug_line.vert", .stage = "vertex" },
        .{ .src = "shaders/src/debug_line.frag.hlsl", .stem = "debug_line.frag", .stage = "fragment" },
        .{ .src = "shaders/src/frustum_cull.comp.hlsl", .stem = "frustum_cull.comp", .stage = "compute" },
        .{ .src = "shaders/src/cluster_cull.comp.hlsl", .stem = "cluster_cull.comp", .stage = "compute" },
        .{ .src = "shaders/src/ibl_brdf_lut.comp.hlsl", .stem = "ibl_brdf_lut.comp", .stage = "compute" },
        .{ .src = "shaders/src/ibl_irradiance.comp.hlsl", .stem = "ibl_irradiance.comp", .stage = "compute" },
        .{ .src = "shaders/src/ibl_prefilter.comp.hlsl", .stem = "ibl_prefilter.comp", .stage = "compute" },
        .{ .src = "shaders/src/pbr_shadow.vert.hlsl", .stem = "pbr_shadow.vert", .stage = "vertex" },
        .{ .src = "shaders/src/pbr_shadow.frag.hlsl", .stem = "pbr_shadow.frag", .stage = "fragment" },
        .{ .src = "shaders/src/pbr_shadow_mask.vert.hlsl", .stem = "pbr_shadow_mask.vert", .stage = "vertex" },
        .{ .src = "shaders/src/pbr_shadow_mask.frag.hlsl", .stem = "pbr_shadow_mask.frag", .stage = "fragment" },
        .{ .src = "shaders/src/pbr_mesh.vert.hlsl", .stem = "pbr_mesh.vert", .stage = "vertex" },
        .{ .src = "shaders/src/pbr_mesh.frag.hlsl", .stem = "pbr_mesh.frag", .stage = "fragment" },
        .{ .src = "shaders/src/skybox.vert.hlsl", .stem = "skybox.vert", .stage = "vertex" },
        .{ .src = "shaders/src/skybox.frag.hlsl", .stem = "skybox.frag", .stage = "fragment" },
    };
    const TargetFmt = struct { flag: []const u8, ext: []const u8 };
    const formats = [_]TargetFmt{
        .{ .flag = "SPIRV", .ext = "spv" },
        .{ .flag = "DXIL", .ext = "dxil" },
        .{ .flag = "MSL", .ext = "msl" },
        .{ .flag = "JSON", .ext = "json" },
    };

    const detected_shadercross = if (shadercross_path == null) detectShadercross(b) else null;
    const update_shaders = b.addUpdateSourceFiles();
    for (shader_specs) |spec| {
        for (formats) |fmt_spec| {
            const cmd = if (shadercross_path) |sc|
                if (std.mem.indexOfAny(u8, sc, "/\\") != null)
                    b.addRunFile(makeLazyPath(b, sc))
                else
                    b.addSystemCommand(&.{sc})
            else if (detected_shadercross) |sc|
                b.addRunFile(b.path(sc))
            else
                b.addSystemCommand(&.{"shadercross"});

            cmd.addFileArg(b.path(spec.src));
            cmd.addArgs(&.{ "-s", "HLSL", "-d", fmt_spec.flag, "-t", spec.stage, "-e", "main", "-o" });
            const out_file = cmd.addOutputFileArg(b.fmt("{s}.{s}", .{ spec.stem, fmt_spec.ext }));
            update_shaders.addCopyFileToSource(out_file, b.fmt("shaders/compiled/{s}.{s}", .{ spec.stem, fmt_spec.ext }));
        }
    }
    shaders_step.dependOn(&update_shaders.step);

    // -----------------------------------------------------------------------
    // Step: `zig build test` — Headless unit tests across all engine modules
    // -----------------------------------------------------------------------
    const test_step = b.step("test", "Run unit tests across all Gamique modules");
    const modules_to_test = [_]struct { name: []const u8, mod: *std.Build.Module }{
        .{ .name = "gamique_core", .mod = test_mods.core },
        .{ .name = "gamique_math", .mod = test_mods.math },
        .{ .name = "gamique_ecs", .mod = test_mods.ecs },
        .{ .name = "gamique_sdl3", .mod = test_mods.sdl3 },
        .{ .name = "gamique_platform", .mod = test_mods.platform },
        .{ .name = "gamique_rhi", .mod = test_mods.rhi },
        .{ .name = "gamique_graph", .mod = test_mods.graph },
        .{ .name = "gamique_postprocess", .mod = test_mods.postprocess },
        .{ .name = "gamique_debug_draw", .mod = test_mods.debug_draw },
        .{ .name = "gamique_render2d", .mod = test_mods.render2d },
        .{ .name = "gamique_render3d", .mod = test_mods.render3d },
        .{ .name = "gamique_assets", .mod = test_mods.assets },
        .{ .name = "gamique_audio", .mod = test_mods.audio },
        .{ .name = "gamique_physics2d", .mod = test_mods.physics2d },
        .{ .name = "gamique_physics3d", .mod = test_mods.physics3d },
        .{ .name = "gamique_app", .mod = test_mods.app },
        .{ .name = "gamique_shaders", .mod = test_mods.shaders },
        .{ .name = "gamique", .mod = test_mods.gamique },
    };

    for (modules_to_test) |entry| {
        const unit_tests = b.addTest(.{
            .name = b.fmt("test_{s}", .{entry.name}),
            .root_module = entry.mod,
        });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const reflect_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/shader_reflect.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const reflect_tests = b.addTest(.{
        .name = "test_shader_reflect",
        .root_module = reflect_test_mod,
    });
    const run_reflect_tests = b.addRunArtifact(reflect_tests);
    test_step.dependOn(&run_reflect_tests.step);

    // Headless compile check of SDL3 backend modules (`Sdl3Device`, `SdlWindow`, `Sdl3AudioBackend`)
    const sdl3_check_mods = if (rhi_backend == .sdl3 and audio_backend == .sdl3)
        mods
    else
        buildModuleGraph(b, target, optimize, .sdl3, .sdl3, .builtin, .builtin, enable_profile, false);
    const sdl3_check_files = b.addWriteFiles();
    const sdl3_check_src = sdl3_check_files.add("sdl3_compile_check.zig",
        \\const std = @import("std");
        \\const rhi = @import("gamique_rhi");
        \\const platform = @import("gamique_platform");
        \\const audio = @import("gamique_audio");
        \\
        \\comptime {
        \\    if (rhi.Device != rhi.backend_sdl3.Sdl3Device) @compileError("expected Sdl3Device");
        \\    if (platform.Window != platform.SdlWindow) @compileError("expected SdlWindow");
        \\    if (audio.engine.AudioBackend != audio.backend_sdl3.Sdl3AudioBackend) @compileError("expected Sdl3AudioBackend");
        \\}
        \\
        \\fn touchDecls(comptime T: type, sink: *usize) void {
        \\    inline for (comptime std.meta.declarations(T)) |decl_name| {
        \\        const val = @field(T, decl_name);
        \\        switch (@typeInfo(@TypeOf(val))) {
        \\            .@"fn" => |fn_info| {
        \\                if (!fn_info.is_generic) {
        \\                    sink.* +%= @intFromPtr(&val);
        \\                }
        \\            },
        \\            else => {},
        \\        }
        \\    }
        \\}
        \\
        \\export fn gamique_sdl3_compile_check() usize {
        \\    var sink: usize = 0;
        \\    touchDecls(rhi.backend_sdl3.Sdl3Device, &sink);
        \\    touchDecls(rhi.backend_sdl3.CommandBuffer, &sink);
        \\    touchDecls(rhi.backend_sdl3.CopyPass, &sink);
        \\    touchDecls(rhi.backend_sdl3.RenderPass, &sink);
        \\    touchDecls(rhi.backend_sdl3.ComputePass, &sink);
        \\    touchDecls(platform.SdlWindow, &sink);
        \\    touchDecls(audio.backend_sdl3.Sdl3AudioBackend, &sink);
        \\    return sink;
        \\}
    );
    const sdl3_check_mod = b.createModule(.{
        .root_source_file = sdl3_check_src,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gamique_rhi", .module = sdl3_check_mods.rhi },
            .{ .name = "gamique_platform", .module = sdl3_check_mods.platform },
            .{ .name = "gamique_audio", .module = sdl3_check_mods.audio },
        },
    });
    const sdl3_check_obj = b.addObject(.{
        .name = "check_sdl3_backends",
        .root_module = sdl3_check_mod,
    });
    test_step.dependOn(&sdl3_check_obj.step);

    // Headless compile check of Box2D + Jolt Zig wrapper backends without requiring C libs
    const c_phys_check_mods = if (physics2d_backend == .box2d and physics3d_backend == .jolt)
        mods
    else
        buildModuleGraph(b, target, optimize, .null, .null, .box2d, .jolt, enable_profile, false);
    const c_phys_files = b.addWriteFiles();
    const c_phys_src = c_phys_files.add("physics_c_compile_check.zig",
        \\const std = @import("std");
        \\const p2d = @import("gamique_physics2d");
        \\const p3d = @import("gamique_physics3d");
        \\
        \\comptime {
        \\    if (p2d.World != p2d.backend_box2d.Box2DWorld) @compileError("expected Box2DWorld");
        \\    if (p3d.World != p3d.backend_jolt.JoltWorld) @compileError("expected JoltWorld");
        \\}
        \\
        \\fn touchDecls(comptime T: type, sink: *usize) void {
        \\    inline for (comptime std.meta.declarations(T)) |decl_name| {
        \\        const val = @field(T, decl_name);
        \\        switch (@typeInfo(@TypeOf(val))) {
        \\            .@"fn" => |fn_info| {
        \\                if (!fn_info.is_generic) {
        \\                    sink.* +%= @intFromPtr(&val);
        \\                }
        \\            },
        \\            else => {},
        \\        }
        \\    }
        \\}
        \\
        \\export fn gamique_physics_c_compile_check() usize {
        \\    var sink: usize = 0;
        \\    touchDecls(p2d.backend_box2d.Box2DWorld, &sink);
        \\    touchDecls(p3d.backend_jolt.JoltWorld, &sink);
        \\    return sink;
        \\}
    );
    const c_phys_check_mod = b.createModule(.{
        .root_source_file = c_phys_src,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gamique_physics2d", .module = c_phys_check_mods.physics2d },
            .{ .name = "gamique_physics3d", .module = c_phys_check_mods.physics3d },
        },
    });
    const c_phys_check_obj = b.addObject(.{
        .name = "check_physics_c_backends",
        .root_module = c_phys_check_mod,
    });
    test_step.dependOn(&c_phys_check_obj.step);

    // Automated SDL3 C-header ABI parity test
    const sdl3_abi_mod = b.createModule(.{
        .root_source_file = b.path("modules/sdl3/src/abi_parity_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (resolved_sdl3_prefix) |pfx| {
        sdl3_abi_mod.addIncludePath(makeLazyPath(b, b.pathJoin(&.{ pfx, "include" })));
    }
    sdl3_abi_mod.addCSourceFile(.{
        .file = b.path("modules/sdl3/src/abi_parity.c"),
        .flags = &.{"-std=c11"},
    });
    const sdl3_abi_tests = b.addTest(.{
        .name = "test_sdl3_header_abi",
        .root_module = sdl3_abi_mod,
    });
    const run_sdl3_abi_tests = b.addRunArtifact(sdl3_abi_tests);
    const sdl3_abi_step = b.step("test-sdl3-abi", "Verify gamique_sdl3 c_api.zig enums, flags, and structs against <SDL3/SDL.h>");
    sdl3_abi_step.dependOn(&run_sdl3_abi_tests.step);

    const has_sdl3_headers = blk: {
        const pfx = resolved_sdl3_prefix orelse break :blk false;
        const hdr = b.pathJoin(&.{ pfx, "include", "SDL3", "SDL.h" });
        break :blk anyFileExists(b, hdr);
    };
    if (has_sdl3_headers and target.query.isNative()) {
        test_step.dependOn(&run_sdl3_abi_tests.step);
    }

    // Box2D v3.2.0 ABI parity + live conformance tests (when Box2D sources are present)
    if (box2d_lib) |b2_lib| {
        const b2_abi_mod = b.createModule(.{
            .root_source_file = b.path("modules/physics2d/src/abi_parity_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        b2_abi_mod.addIncludePath(makeLazyPath(b, b.pathJoin(&.{ resolved_box2d_prefix.?, "include" })));
        b2_abi_mod.addCSourceFile(.{
            .file = b.path("modules/physics2d/src/abi_parity.c"),
            .flags = &.{"-std=c11"},
        });
        const b2_abi_tests = b.addTest(.{
            .name = "test_box2d_header_abi",
            .root_module = b2_abi_mod,
        });
        const run_b2_abi = b.addRunArtifact(b2_abi_tests);
        const b2_abi_step = b.step("test-box2d-abi", "Verify box2d_c_api.zig against <box2d/box2d.h>");
        b2_abi_step.dependOn(&run_b2_abi.step);

        const b2_live_mods = buildModuleGraph(b, target, optimize, .null, .null, .box2d, .builtin, enable_profile, false);
        const b2_live_tests = b.addTest(.{
            .name = "test_gamique_physics2d_box2d",
            .root_module = b2_live_mods.physics2d,
        });
        b2_live_tests.root_module.linkLibrary(b2_lib);
        const run_b2_live = b.addRunArtifact(b2_live_tests);

        if (target.query.isNative() and physics2d_opt != .builtin) {
            test_step.dependOn(&run_b2_abi.step);
            test_step.dependOn(&run_b2_live.step);
        }
    }

    // Jolt Physics v5.7.0 ABI parity + live conformance tests (when Jolt sources are present)
    if (jolt_lib) |j_lib| {
        const jolt_abi_mod = b.createModule(.{
            .root_source_file = b.path("modules/physics3d/src/abi_parity_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        jolt_abi_mod.addIncludePath(b.path("modules/physics3d/src"));
        jolt_abi_mod.addCSourceFile(.{
            .file = b.path("modules/physics3d/src/abi_parity.c"),
            .flags = &.{"-std=c11"},
        });
        const jolt_abi_tests = b.addTest(.{
            .name = "test_jolt_header_abi",
            .root_module = jolt_abi_mod,
        });
        const run_jolt_abi = b.addRunArtifact(jolt_abi_tests);
        const jolt_abi_step = b.step("test-jolt-abi", "Verify jolt_c_api.zig against jolt_c_bridge.h");
        jolt_abi_step.dependOn(&run_jolt_abi.step);

        const jolt_live_mods = buildModuleGraph(b, target, optimize, .null, .null, .builtin, .jolt, enable_profile, false);
        const jolt_live_tests = b.addTest(.{
            .name = "test_gamique_physics3d_jolt",
            .root_module = jolt_live_mods.physics3d,
        });
        jolt_live_tests.root_module.linkLibrary(j_lib);
        jolt_live_tests.root_module.link_libcpp = true;
        const run_jolt_live = b.addRunArtifact(jolt_live_tests);

        if (target.query.isNative() and physics3d_opt != .builtin) {
            test_step.dependOn(&run_jolt_abi.step);
            test_step.dependOn(&run_jolt_live.step);
        }
    }

    // -----------------------------------------------------------------------
    // Executable: `headless_ecs_bench` (Zero SDL3 / Zero GPU modular proof!)
    // -----------------------------------------------------------------------
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("examples/headless_ecs_bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = mods.core },
            .{ .name = "gamique_math", .module = mods.math },
            .{ .name = "gamique_ecs", .module = mods.ecs },
        },
    });
    const bench_exe = b.addExecutable(.{
        .name = "headless_ecs_bench",
        .root_module = bench_mod,
    });
    b.installArtifact(bench_exe);

    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench-ecs", "Run headless 100k-entity ECS benchmark (no SDL3 required)");
    bench_step.dependOn(&run_bench.step);

    // -----------------------------------------------------------------------
    // Executable: `sandbox_2d_3d` (Live SDL3 GPU 2D + 3D Unified Sample)
    // -----------------------------------------------------------------------
    const sandbox_mod = b.createModule(.{
        .root_source_file = b.path("examples/sandbox_2d_3d/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique", .module = mods.gamique },
            .{ .name = "gamique_shaders", .module = mods.shaders },
        },
    });
    const sandbox_exe = b.addExecutable(.{
        .name = "sandbox_2d_3d",
        .root_module = sandbox_mod,
    });
    const install_sandbox = b.addInstallArtifact(sandbox_exe, .{});
    b.getInstallStep().dependOn(&install_sandbox.step);

    const run_sandbox = b.addRunArtifact(sandbox_exe);
    run_sandbox.step.dependOn(&install_sandbox.step);
    run_sandbox.addPassthruArgs();
    if (rhi_backend == .sdl3 or audio_backend == .sdl3) {
        linkSdl3(b, sandbox_exe, run_sandbox, resolved_sdl3_prefix, install_sdl3_dll);
    }
    const sandbox_step = b.step("run-sandbox", "Build and launch the unified 2D/3D SDL3 GPU sandbox");
    sandbox_step.dependOn(&run_sandbox.step);

    // -----------------------------------------------------------------------
    // Executable: `sandbox_04_pbr` (Milestone 0.4 PBR + IBL + Clustered+ + CSM + GPU Indirect)
    // -----------------------------------------------------------------------
    const pbr_sandbox_mod = b.createModule(.{
        .root_source_file = b.path("examples/sandbox_04_pbr/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique", .module = mods.gamique },
            .{ .name = "gamique_shaders", .module = mods.shaders },
        },
    });
    const pbr_sandbox_exe = b.addExecutable(.{
        .name = "sandbox_04_pbr",
        .root_module = pbr_sandbox_mod,
    });
    const install_pbr_sandbox = b.addInstallArtifact(pbr_sandbox_exe, .{});
    b.getInstallStep().dependOn(&install_pbr_sandbox.step);

    const run_pbr_sandbox = b.addRunArtifact(pbr_sandbox_exe);
    run_pbr_sandbox.step.dependOn(&install_pbr_sandbox.step);
    run_pbr_sandbox.addPassthruArgs();
    if (rhi_backend == .sdl3 or audio_backend == .sdl3) {
        linkSdl3(b, pbr_sandbox_exe, run_pbr_sandbox, resolved_sdl3_prefix, install_sdl3_dll);
    }
    const pbr_sandbox_step = b.step("run-04-pbr", "Build and launch the Milestone 0.4 PBR & GPU-Driven sandbox");
    pbr_sandbox_step.dependOn(&run_pbr_sandbox.step);

    // -----------------------------------------------------------------------
    // Executable: `sandbox_2d_suite` (Live SDL3 GPU Milestone 0.3 2D Showcase)
    // -----------------------------------------------------------------------
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("examples/sandbox_2d_suite/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique", .module = mods.gamique },
            .{ .name = "gamique_shaders", .module = mods.shaders },
        },
    });
    const suite_exe = b.addExecutable(.{
        .name = "sandbox_2d_suite",
        .root_module = suite_mod,
    });
    const install_suite = b.addInstallArtifact(suite_exe, .{});
    b.getInstallStep().dependOn(&install_suite.step);

    const run_suite = b.addRunArtifact(suite_exe);
    run_suite.step.dependOn(&install_suite.step);
    run_suite.addPassthruArgs();
    if (rhi_backend == .sdl3 or audio_backend == .sdl3) {
        linkSdl3(b, suite_exe, run_suite, resolved_sdl3_prefix, install_sdl3_dll);
    }
    const suite_step = b.step("run-2d-suite", "Build and launch the Milestone 0.3 2D rendering suite showcase");
    suite_step.dependOn(&run_suite.step);

    // -----------------------------------------------------------------------
    // Executable: `bench_sprites_2d` (Headless 100k+ Sprite & Tilemap Bench)
    // -----------------------------------------------------------------------
    const bench_2d_mod = b.createModule(.{
        .root_source_file = b.path("examples/bench_sprites_2d/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = test_mods.core },
            .{ .name = "gamique_math", .module = test_mods.math },
            .{ .name = "gamique_platform", .module = test_mods.platform },
            .{ .name = "gamique_rhi", .module = test_mods.rhi },
            .{ .name = "gamique_render2d", .module = test_mods.render2d },
        },
    });
    const bench_2d_exe = b.addExecutable(.{
        .name = "bench_sprites_2d",
        .root_module = bench_2d_mod,
    });
    b.installArtifact(bench_2d_exe);

    const run_bench_2d = b.addRunArtifact(bench_2d_exe);
    run_bench_2d.addPassthruArgs();
    const bench_2d_step = b.step("bench-sprites", "Run headless 100k+ sprite mega-batching & tilemap benchmark");
    bench_2d_step.dependOn(&run_bench_2d.step);

    // -----------------------------------------------------------------------
    // Executable: `sandbox_05_demo` (Headless Milestone 0.5 Showcase: Assets + Audio + Box2D + Jolt)
    // -----------------------------------------------------------------------
    const demo_05_mods = buildModuleGraph(
        b,
        target,
        optimize,
        .null,
        .null,
        physics2d_backend,
        physics3d_backend,
        enable_profile,
        false,
    );
    const demo_05_mod = b.createModule(.{
        .root_source_file = b.path("examples/sandbox_05_demo/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique_core", .module = demo_05_mods.core },
            .{ .name = "gamique_math", .module = demo_05_mods.math },
            .{ .name = "gamique_assets", .module = demo_05_mods.assets },
            .{ .name = "gamique_audio", .module = demo_05_mods.audio },
            .{ .name = "gamique_physics2d", .module = demo_05_mods.physics2d },
            .{ .name = "gamique_physics3d", .module = demo_05_mods.physics3d },
        },
    });
    const demo_05_exe = b.addExecutable(.{
        .name = "sandbox_05_demo",
        .root_module = demo_05_mod,
    });
    if (physics2d_backend == .box2d) {
        if (box2d_lib) |b2_lib| demo_05_exe.root_module.linkLibrary(b2_lib);
    }
    if (physics3d_backend == .jolt) {
        if (jolt_lib) |j_lib| {
            demo_05_exe.root_module.linkLibrary(j_lib);
            demo_05_exe.root_module.link_libcpp = true;
        }
    }
    b.installArtifact(demo_05_exe);

    const run_demo_05 = b.addRunArtifact(demo_05_exe);
    run_demo_05.addPassthruArgs();
    const demo_05_step = b.step("run-05-demo", "Run Milestone 0.5 headless simulation demo (Assets + Audio + Box2D + Jolt)");
    demo_05_step.dependOn(&run_demo_05.step);

    // -----------------------------------------------------------------------
    // Executable: `sandbox_05_live` (Live SDL3 GPU + Audio + Physics2D + Physics3D + Assets)
    // -----------------------------------------------------------------------
    const live_05_mod = b.createModule(.{
        .root_source_file = b.path("examples/sandbox_05_live/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamique", .module = mods.gamique },
            .{ .name = "gamique_shaders", .module = mods.shaders },
        },
    });
    const live_05_exe = b.addExecutable(.{
        .name = "sandbox_05_live",
        .root_module = live_05_mod,
    });
    if (rhi_backend == .sdl3 or audio_backend == .sdl3) {
        linkSdl3(b, live_05_exe, null, resolved_sdl3_prefix, install_sdl3_dll);
    }
    if (physics2d_backend == .box2d) {
        if (box2d_lib) |b2_lib| live_05_exe.root_module.linkLibrary(b2_lib);
    }
    if (physics3d_backend == .jolt) {
        if (jolt_lib) |j_lib| {
            live_05_exe.root_module.linkLibrary(j_lib);
            live_05_exe.root_module.link_libcpp = true;
        }
    }
    const install_live_05 = b.addInstallArtifact(live_05_exe, .{});
    b.getInstallStep().dependOn(&install_live_05.step);

    const run_live_05 = b.addRunArtifact(live_05_exe);
    run_live_05.step.dependOn(&install_live_05.step);
    if (install_sdl3_dll) |dll_step| {
        if (rhi_backend == .sdl3 or audio_backend == .sdl3) {
            run_live_05.step.dependOn(&dll_step.step);
        }
    }
    run_live_05.addPassthruArgs();
    const live_05_step = b.step("run-05-live", "Build and launch live Milestone 0.5 SDL3 GPU + Spatial Audio + Physics showcase");
    live_05_step.dependOn(&run_live_05.step);
}
