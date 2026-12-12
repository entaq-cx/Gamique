const std = @import("std");

pub const RhiBackend = enum {
    sdl3,
    null,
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
    enable_profile: bool,
    export_public: bool,
) ModuleGraph {
    const opts = b.addOptions();
    opts.addOption(RhiBackend, "rhi_backend", rhi_backend);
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
        .imports = &.{
            .{ .name = "gamique_core", .module = core_mod },
        },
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

    // Layer 2 — Unified Rendering & Frame Graph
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
            .{ .name = "gamique_core", .module = core_mod },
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
            .{ .name = "gamique_graph", .module = graph_mod },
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
            .{ .name = "gamique_app", .module = app_mod },
        },
    });

    // Build-time JSON reflection -> generated `gamique_shader_reflection` module
    const reflect_tool_mod = b.createModule(.{
        .root_source_file = b.path("tools/shader_reflect.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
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
        .app = app_mod,
        .gamique = gamique_mod,
        .shaders = shaders_mod,
    };
}

fn linkSdl3(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    run_step: ?*std.Build.Step.Run,
    target: std.Build.ResolvedTarget,
    sdl3_prefix_opt: ?[]const u8,
) void {
    exe.root_module.link_libc = true;

    const default_win_prefix: []const u8 = "third_party/SDL3-3.4.22/x86_64-w64-mingw32";
    const prefix = sdl3_prefix_opt orelse if (target.result.os.tag == .windows) default_win_prefix else null;

    if (prefix) |pfx| {
        const lib_path = b.pathJoin(&.{ pfx, "lib" });
        const bin_path = b.pathJoin(&.{ pfx, "bin" });
        const inc_path = b.pathJoin(&.{ pfx, "include" });
        exe.root_module.addLibraryPath(makeLazyPath(b, lib_path));
        exe.root_module.addLibraryPath(makeLazyPath(b, bin_path));
        exe.root_module.addIncludePath(makeLazyPath(b, inc_path));

        if (target.result.os.tag == .windows) {
            const dll_path = b.pathJoin(&.{ pfx, "bin", "SDL3.dll" });
            const install_dll = b.addInstallBinFile(makeLazyPath(b, dll_path), "SDL3.dll");
            b.getInstallStep().dependOn(&install_dll.step);
            if (run_step) |rs| {
                rs.step.dependOn(&install_dll.step);
            }
        }
    }

    exe.root_module.linkSystemLibrary("SDL3", .{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const rhi_backend = b.option(RhiBackend, "rhi", "RHI backend for app targets: sdl3 or null (default: sdl3)") orelse .sdl3;
    const enable_profile = b.option(bool, "profile", "Enable built-in CPU profiling zones (default: true in debug)") orelse (optimize == .debug);
    const sdl3_prefix = b.option([]const u8, "sdl3-prefix", "Path to SDL3 development prefix (containing lib/ and bin/)");
    const shadercross_path = b.option([]const u8, "shadercross", "Path to SDL_shadercross executable");

    // Primary public module graph (uses configured -Drhi)
    const mods = buildModuleGraph(b, target, optimize, rhi_backend, enable_profile, true);

    // Headless module graph (always -Drhi=null so `zig build test` never needs a GPU or SDL3.dll)
    const test_mods = buildModuleGraph(b, target, optimize, .null, enable_profile, false);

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
    };
    const TargetFmt = struct { flag: []const u8, ext: []const u8 };
    const formats = [_]TargetFmt{
        .{ .flag = "SPIRV", .ext = "spv" },
        .{ .flag = "DXIL", .ext = "dxil" },
        .{ .flag = "MSL", .ext = "msl" },
        .{ .flag = "JSON", .ext = "json" },
    };

    const default_sc = "third_party/SDL3_shadercross/SDL3_shadercross-3.0.0-windows-mingw-x64/bin/shadercross.exe";
    for (shader_specs) |spec| {
        for (formats) |fmt_spec| {
            const cmd = if (shadercross_path) |sc|
                b.addRunFile(makeLazyPath(b, sc))
            else if (b.graph.host.result.os.tag == .windows)
                b.addRunFile(b.path(default_sc))
            else
                b.addSystemCommand(&.{"shadercross"});

            cmd.addFileArg(b.path(spec.src));
            cmd.addArgs(&.{ "-s", "HLSL", "-d", fmt_spec.flag, "-t", spec.stage, "-e", "main", "-o" });
            cmd.addArg(b.fmt("shaders/compiled/{s}.{s}", .{ spec.stem, fmt_spec.ext }));
            shaders_step.dependOn(&cmd.step);
        }
    }

    // -----------------------------------------------------------------------
    // Step: `zig build test` — Headless unit tests across all engine modules
    // -----------------------------------------------------------------------
    const test_step = b.step("test", "Run headless unit tests across all Gamique modules");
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
        .{ .name = "gamique_app", .mod = test_mods.app },
    };

    for (modules_to_test) |entry| {
        const unit_tests = b.addTest(.{
            .name = b.fmt("test_{s}", .{entry.name}),
            .root_module = entry.mod,
        });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    // Automated C-header ABI parity test comparing c_api.zig directly against <SDL3/SDL.h>
    // (compile-time header check only; does not link SDL3.dll or require a GPU).
    const default_win_prefix: []const u8 = "third_party/SDL3-3.4.22/x86_64-w64-mingw32";
    const resolved_sdl3_prefix = sdl3_prefix orelse if (target.result.os.tag == .windows) default_win_prefix else null;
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
        const f = if (std.fs.path.isAbsolute(hdr))
            std.Io.Dir.openFileAbsolute(b.graph.io, hdr, .{}) catch break :blk false
        else
            b.root.openFile(b.graph.io, hdr, .{}) catch break :blk false;
        f.close(b.graph.io);
        break :blk true;
    };
    if (has_sdl3_headers and target.query.isNative()) {
        test_step.dependOn(&run_sdl3_abi_tests.step);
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
    if (rhi_backend == .sdl3) {
        linkSdl3(b, sandbox_exe, run_sandbox, target, sdl3_prefix);
    }
    const sandbox_step = b.step("run-sandbox", "Build and launch the unified 2D/3D SDL3 GPU sandbox");
    sandbox_step.dependOn(&run_sandbox.step);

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
    if (rhi_backend == .sdl3) {
        linkSdl3(b, suite_exe, run_suite, target, sdl3_prefix);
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
}
