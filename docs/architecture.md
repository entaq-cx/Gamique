# Gamique Architecture

## 1. Design Philosophy

Many general-purpose game engines make early prototyping easy at the expense of making optimization painful: memory allocations happen behind the scenes, draw calls are buried inside opaque scene graphs, virtual dispatch runs in hot loops, and upgrading subsystems requires fighting a monolith.

Gamique inverts this trade-off using three architectural guarantees:

1. **Strict Modular DAG**: Every subsystem is a standalone Zig module (`std.Build.Module`) with explicit, acyclic dependencies. Any module can be tested, benchmarked, replaced, or omitted at compile time.
2. **Three-Layer Progressive Disclosure**: High-level ergonomic APIs sit transparently on top of explicit engine systems and bare-metal GPU/memory primitives—with zero lock-in.
3. **Explicit Resources, Allocators, and I/O**: Aligning with Zig `0.16+` / `0.17+` (`std.Io`, `std.process.Init`), Gamique uses zero hidden global allocators or invisible background state.

---

## 2. Module Dependency DAG

```text
Layer 0 (Pure Zig, Zero External Dependencies):
  gamique_core
  gamique_math
  gamique_ecs (optional) ──> core
  gamique_reflect ──> math

Layer 1 (Platform & Swappable Hardware Abstraction):
  gamique_sdl3 (hand-curated extern "c" SDL 3.4+ ABI) ──> core
       │
       ├──> gamique_platform (Window, InputState, FrameClock; SDL3, Web, or Mock) ──> core, sdl3
       └──> gamique_rhi      (Device, Buffers, Textures, Pipelines, Commands; SDL_GPU, WebGPU, or Null) ──> core, math, platform, sdl3

Layer 2 (Unified Rendering & Gameplay Subsystems):
  gamique_graph       ──> core, math, rhi, platform (tests)
  gamique_postprocess ──> core (tests), math, rhi, graph, platform (tests)
  gamique_debug_draw  ──> math, rhi, platform (tests)
  gamique_render2d    ──> core, math, rhi, platform (tests)
  gamique_render3d    ──> core, math, rhi, graph, platform (tests)
  gamique_assets      ──> core
  gamique_audio       ──> core, math, sdl3
  gamique_physics2d   ──> core, math (+ static Box2D v3.2.0 C17 or pure-Zig builtin)
  gamique_physics3d   ──> core, math (+ static Jolt Physics v5.7.0 C++17 or pure-Zig builtin)
  gamique_input ──> core, math, platform
  gamique_scene ──> core, math, ecs, reflect, render2d, render3d, audio, physics2d, physics3d
  gamique_ui ──> core, math, platform, rhi, render2d
  gamique_anim        ──> core, math, reflect, render2d, render3d
  gamique_particles   ──> core, math, rhi, graph, platform (tests)
  gamique_nav         ──> core, math, render2d, render3d

Layer 3 (Optional Ergonomic Facade):
  gamique_app     ──> core, math, ecs, platform, rhi, graph, postprocess, debug_draw, render2d, render3d (+ ui/scene planned)
  gamique_shaders ──> rhi, postprocess, debug_draw, render2d, render3d, particles, ui, gamique_shader_reflection
  gamique         ──> umbrella re-export

Layer 4 (Editor-Only — Strictly Stripped from Shipped Game Builds):
  gamique_editor  ──> core, math, ecs, reflect, platform, input, rhi, graph, debug_draw, render2d, render3d, anim, particles, nav, ui, assets, audio, physics2d, physics3d, scene
```

For the detailed designs of Gamique's ground-up unified UI framework and Engine Editor, see [UI Framework Architecture](ui-architecture.md) and [Engine Editor Architecture](editor-architecture.md).

### Headless & Server-Friendly by Construction

Because `gamique_core`, `gamique_math`, and `gamique_ecs` do not import `gamique_sdl3`, dedicated servers, simulation tools, and CI test suites compile and run with **zero SDL3 or GPU dependency**.

Furthermore, `gamique_rhi` supports a comptime `-Drhi=null` backend (`NullDevice`) and `gamique_platform` includes a `MockPlatform`, allowing `gamique_graph`, `gamique_render2d`, and `gamique_render3d` to be unit-tested headlessly in CI without a display or GPU driver.

---

## 3. Three-Layer Progressive API

### Layer 3 — Ergonomic (`gamique_app` + `gamique_ecs`)
Designed for clean onboarding and rapid iteration. **Crucially, the user still owns the main loop**:

```zig
while (app.beginFrame()) |frame| {
    defer app.endFrame(frame);
    // Update gameplay, submit 3D meshes and 2D sprites
}
```

### Layer 2 — Explicit Engine Systems (`gamique_graph`, `gamique_render2d`, `gamique_render3d`)
Drop down to Layer 2 whenever you want direct control over render pass order, custom post-processing targets, manual batch flushing, explicit frustum culling, or custom ECS stage schedules—without discarding Layer 3 for the rest of your game.

### Layer 1 — Bare-Metal Escape Hatch (`gamique_rhi`, `gamique_core`, `gamique_math`)
Need a custom vertex layout, MRT render pass, compute shader dispatch (`ComputePass` + `RenderGraph.addComputePass`), GPU indirect draw (`drawIndirect` / `drawIndexedIndirect`), SIMD particle integration, or custom arena layout? Every higher layer exposes its underlying handles, slices, `FrameArena`, and `rhi.Device` directly (with full `NullDevice` parity).

---

## 4. Unified 2D & 3D Rendering Pipeline

Rather than maintaining two incompatible rendering engines, Gamique treats 2D and 3D as specialized draw-list builders feeding the same `gamique_graph` and `gamique_rhi` (`SDL_GPU` over Vulkan, Direct3D 12, and Metal):

- **Coordinate & Projection Conventions**:
  - 3D uses a **right-handed coordinate system** (`+X` right, `+Y` up, `-Z` forward) with clip-space depth in **`[0, 1]`** (native to Vulkan, D3D12, and Metal).
  - 2D supports screen-space pixel coordinates (`screen_pixels`), world-space orthographic (`world_ortho`), integer-scaled pixel-grid-snapped (`pixel_perfect`), and tilted perspective (`hd2d`) cameras, alongside atlas packing, chunk-culled tilemaps, 2D normal-mapped lights/shadows, and MSDF scalable text.
- **Unified Composition**: A single frame's `RenderGraph` in `App.renderFrame` executes the 3D `Render3D` (`mesh3d_basic`) pass (plus 3D `DebugDraw`) into an HDR MSAA/resolved target with depth/stencil, runs `PostProcessStack` (Bloom, ACES/AgX tonemapping, FXAA) to resolve into the swapchain, and then composites the 2D pass (`Render2D`, `MsdfTextRenderer`, 2D `DebugDraw`) onto the LDR swapchain in the same command buffer. Full metallic-roughness PBR + IBL + Clustered+ + CSM shadows run via Layer-2 `PbrRenderer` inside a custom `RenderGraph`.

---

## 5. Shader Pipeline (`HLSL` → `SDL_shadercross`)

Because `SDL_GPU` consumes native backend bytecode rather than runtime-parsed text:

1. All engine and sample shaders are authored once in **HLSL** under `shaders/src/`.
2. `zig build shaders` runs **`shadercross`** ahead-of-time (AOT) during development/build to emit:
   - `.spv` (SPIR-V for Vulkan)
   - `.dxil` (DXIL for Direct3D 12)
   - `.msl` (Metal Shading Language for macOS/iOS)
   - `.json` (binding/resource reflection metadata)
3. At build time, `tools/shader_reflect.zig` parses every `.json` file (graphics and compute stages) into `gamique_shader_reflection` so `shaders/root.zig` inherits exact uniform/sampler/storage binding counts, threadgroup dimensions, and validates vertex attribute locations at comptime.
4. At runtime, `gamique_rhi` queries `SDL_GetGPUShaderFormats(device)` and automatically loads the matching bytecode format—shipping **zero** heavy shader compiler DLLs (`dxcompiler.dll`, `spirv-cross`) in final game builds (with optional `ShaderHotReloader` support in dev builds).

---

## 6. Zig `0.17` & C Interop Strategy

Zig `0.17.0` removed `@cImport` to decouple the compiler from `libclang`. Instead of relying on third-party Zig wrappers that lag behind compiler releases, Gamique isolates every C/C++ library behind a small, explicit `extern "c"` module (`modules/sdl3/src/c_api.zig` for SDL `3.4.x`, `modules/physics2d/src/box2d_c_api.zig` for Box2D `3.2.0`, `modules/physics3d/src/jolt_c_api.zig` + `jolt_c_bridge.cpp` for Jolt Physics `5.7.0`, `modules/core/src/tracy.zig` for optional Tracy `TracyC`, and `modules/rhi/src/webgpu_c_api.zig` for the exploratory WebGPU backend) verified by automated C-header ABI parity tests.

All volatile Zig `std` interfaces (`std.Io`, clocks, `std.lang`, environment/args) are routed through `modules/core/src/compat.zig`, minimizing the blast radius of every pre-1.0 Zig upgrade.
