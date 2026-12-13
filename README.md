# Gamique

**Gamique** is a modern, fully modular **2D & 3D game engine** written in **Zig (`0.17.1`)** and powered by **SDL3 (`3.4.x` + `SDL_GPU`)**.

Gamique is designed around three core principles:

1. **Unified 2D & 3D Modern Rendering** — Both 2D and 3D run on a single modern GPU pipeline (`SDL_GPU` abstracting Vulkan, Direct3D 12, and Metal) behind a swappable RHI (`gamique_rhi`) and declarative `RenderGraph` passes, combining HDR 3D PBR + IBL + Clustered+ + CSM shadows + GPU compute culling/indirect draws + post-processing with batched 2D sprites, tilemaps, lighting, MSDF text, and debug overlays in a single command buffer.
2. **Intuitive API Built for Easy Optimization** — Start cleanly with a concise high-level API, then drop directly into explicit allocators (`FrameArena`, `TrackingAllocator`), generational SoA pools, Render Graph passes, or raw GPU command buffers whenever you need maximum performance.
3. **Strict Modularity & Pre-1.0 Discipline** — Every subsystem is an independent Zig module in a strict Dependency DAG. Because Zig itself is still pre-1.0, **Gamique will not release `1.0.0` until Zig reaches `1.0.0`**, and isolates Zig `std` churn behind a single portability layer (`gamique_core/compat.zig`).

---

## Status

- **Current Version**: `0.0.5-dev` (Milestone `0.5` — Assets, Spatial Audio & Physics)
- **Versioning Gate**: Gamique will reach `0.1.0` when a complete game can be made with it, and `1.0.0` when Zig reaches `1.0.0`.
- **Target Zig Version**: `0.17.1`
- **Target SDL3 Version**: `3.4.x` (tested with `3.4.22`)
- **Primary Platforms**: Desktop (Windows, Linux, macOS)

---

## Quick Start

### 1. Prerequisites

- **Zig `0.17.1`** (`zig version`)
- **SDL3 `3.4.x`** development libraries (only required for live window/GPU targets; headless unit tests and benchmarks run with zero external dependencies!)
- **SDL3_shadercross** (optional; required to recompile `.hlsl` shaders into `.spv` / `.dxil` / `.msl`)

On Windows with GitHub CLI (`gh`) installed, you can download `SDL 3.4.22`, `SDL3_shadercross`, `Box2D v3.2.0`, and `Jolt Physics v5.7.0` automatically into `third_party/`:

```powershell
.\scripts\fetch_deps.ps1
```

### 2. Run Headless Unit Tests (No GPU / SDL3 Required)

```powershell
zig build test
```

### 3. Run the Headless Benchmarks (No GPU / SDL3 Required)

```powershell
zig build bench-ecs -Doptimize=fast
zig build bench-sprites -Doptimize=fast
```

### 4. Compile Shaders (HLSL → SPIR-V / DXIL / MSL + JSON Reflection)

```powershell
zig build shaders
```

### 5. Build & Run the Live SDL3 GPU Sandboxes

```powershell
zig build run-sandbox
zig build run-2d-suite
zig build run-04-pbr
zig build run-05-demo
zig build run-05-live
```

Optional runtime controls for `sandbox_2d_3d`:
- `WASD` / `Arrows`: Move camera
- `Space`: Toggle camera auto-orbit
- `1` / `2` / `3`: Switch tonemapper (`None` / `ACES` / `AgX`)
- `B`: Toggle HDR Bloom
- `M`: Cycle Anti-Aliasing (`None` → `MSAA 4x` → `FXAA` → `MSAA 4x + FXAA`)
- `G`: Toggle 2D/3D immediate-mode debug draw overlay
- `F5`: Trigger shader hot-reload check
- `Escape`: Quit

Optional runtime controls for `sandbox_2d_suite`:
- `WASD` / `Arrows`: Pan 2D camera; `Q` / `E`: Zoom
- `C`: Cycle camera mode (`world_ortho` → `pixel_perfect` → `hd2d`)
- `L`: Toggle 2D normal-mapped dynamic point/spot lighting & shadows
- `G`: Toggle 2D debug draw overlay (visibility polygon, light cones, shadow occluders)
- `T`: Toggle 100,000-sprite mega-batch stress test layer
- `Escape`: Quit

Optional runtime flags for `sandbox_2d_3d` / `sandbox_04_pbr` (PBR controls: `C` GPU cull, `F` shadows, `K` skybox, `L` 128 vs 16 lights):

```powershell
zig build run-04-pbr -- --driver=direct3d12 --validate --frames=60
zig build run-sandbox -- --driver=vulkan --validate
zig build run-sandbox -- --driver=direct3d12 --frames=60
```

If SDL3 is installed in a custom path (instead of `third_party/SDL3-3.4.22/x86_64-w64-mingw32`), pass `-Dsdl3-prefix=<path>`:

```powershell
zig build run-sandbox -Dsdl3-prefix=C:\path\to\SDL3
```

---

## Build Options

| Flag | Values / Default | Purpose |
| :--- | :--- | :--- |
| `-Drhi=<backend>` | `sdl3` (default for apps) / `null` (default for `test`) | Comptime-selected RHI backend (zero hot-loop vtable overhead) |
| `-Daudio=<backend>` | `sdl3` / `null` (default: matches `-Drhi`) | Comptime-selected `SDL_AudioStream` or headless `NullAudioBackend` |
| `-Dphysics2d=<mode>` | `auto` (default) / `builtin` / `box2d` | Selects Box2D v3.2.0 when `third_party/box2d-*` is present, else pure-Zig `BuiltinWorld` |
| `-Dphysics3d=<mode>` | `auto` (default) / `builtin` / `jolt` | Selects Jolt Physics v5.7.0 when `third_party/JoltPhysics-*` is present, else pure-Zig `BuiltinWorld` |
| `-Dprofile=<bool>` | `true` (Debug) / `false` (Release) | Enables built-in zero-overhead CPU profiling zones & frame stats |
| `-Dsdl3-prefix=<path>` | auto-detects `third_party/SDL3-*` | Custom SDL3 prefix containing `include/`, `lib/`, and `bin/` |
| `-Dshadercross=<path>` | auto-detects `third_party/SDL3_shadercross/...` or `PATH` | Path to `shadercross` CLI executable |
| `-Dbox2d-prefix=<path>` | auto-detects `third_party/box2d-*` | Custom Box2D v3 source root |
| `-Djolt-prefix=<path>` | auto-detects `third_party/JoltPhysics-*` | Custom Jolt Physics source root |

---

## Documentation

- [Architecture Overview](docs/architecture.md) — Module DAG, 3-layer API design, Render Graph, and shader pipeline
- [Roadmap (`0.0.x` → `0.1` → `1.0`)](docs/roadmap.md) — Milestones from foundation and render graph to playable-game `0.1.0`, PBR, audio, physics, and `1.0.0`
- [Versioning & Release Policy](docs/versioning-policy.md) — Why `0.1.0` waits for playable-game readiness and `1.0.0` waits for Zig `1.0.0`
- [Optimization Guide](docs/optimization-guide.md) — How to profile, budget allocators, batch draws, and drop to bare metal

---

## Module Overview

| Module | Dependencies | Role |
| :--- | :--- | :--- | :--- |
| `gamique_core` (`modules/core`) | `std` | Zig `std` compat shim, `FrameArena`, `TrackingAllocator`, `HandlePool`, `Profiler`, logging |
| `gamique_math` (`modules/math`) | `std` | SIMD `Vec2/3/4`, `Quat`, column-major RH `[0, 1]` `Mat4`, transforms, `Aabb`, `Frustum`, `Color` |
| `gamique_ecs` (`modules/ecs`) | `core` | Optional sparse-set SoA `World`, generational `Entity`, zero-alloc views, explicit `Schedule` |
| `gamique_sdl3` (`modules/sdl3`) | `core` | Hand-curated zero-`@cImport` `extern "c"` bindings for SDL `3.4.x` + `SDL_GPU` |
| `gamique_platform` (`modules/platform`) | `core`, `sdl3` | Window lifecycle, snapshot `InputState`, fixed-timestep `FrameClock` (SDL3 & Mock backends) |
| `gamique_rhi` (`modules/rhi`) | `core`, `math`, `platform`, `sdl3` | Swappable GPU RHI (`sdl3_gpu` & `null` headless backend for CI) |
| `gamique_graph` (`modules/render_graph`) | `core`, `math`, `rhi`, `platform` *(tests)* | Frame-arena declarative Render Graph with pass DAG validation, transient pooling & aliasing |
| `gamique_postprocess` (`modules/postprocess`) | `core` *(tests)*, `math`, `rhi`, `graph`, `platform` *(tests)* | HDR Bloom (Karis + Dual Kawase), ACES/AgX tonemapping, and FXAA stack |
| `gamique_debug_draw` (`modules/debug_draw`) | `math`, `rhi`, `platform` *(tests)* | Shared 2D & 3D immediate-mode debug lines, boxes, spheres, grids, and frustums |
| `gamique_render2d` (`modules/render2d`) | `core`, `math`, `rhi`, `platform` *(tests)* | Atlas packing, 100k+ sprite mega-batcher, chunked tilemaps, 2D lights/shadows, MSDF text, HD-2D cameras |
| `gamique_render3d` (`modules/render3d`) | `core`, `math`, `rhi`, `graph`, `platform` *(tests)* | glTF 2.0/GLB + skinning, metallic-roughness PBR + IBL, Clustered Forward+ lighting, CSM + Shadow Atlas, GPU compute culling & indirect draws |
| `gamique_assets` (`modules/assets`) | `core` | Threaded streaming `AssetServer`, generational handles, dependency graph, dev hot-reload hooks |
| `gamique_audio` (`modules/audio`) | `core`, `math`, `sdl3` | Lock-free SPSC DSP mixer over `SDL_AudioStream`, streaming WAV, bus effects, 2D/3D spatialization |
| `gamique_physics2d` (`modules/physics2d`) | `core`, `math` | Modular Box2D v3.2.0 C-ABI bridge (multi-threaded bodies, joints, raycasts, events) & pure-Zig fallback |
| `gamique_physics3d` (`modules/physics3d`) | `core`, `math` | Modular Jolt Physics v5.7.0 C-ABI bridge (rigid bodies, `CharacterVirtual`, queries) & pure-Zig fallback |
| `gamique_app` (`modules/app`) | core..render3d | Optional Layer-3 `App` runner with user-owned main loop & shader hot-reload |
| `gamique_shaders` (`shaders/root.zig`) | `postprocess`, `debug_draw`, `render2d`, `render3d`, `gamique_shader_reflection` | Embedded cross-platform bytecode bundles with comptime reflection validation |
| `gamique_shader_reflection` (`tools/shader_reflect.zig`) | `rhi` | Build-time JSON reflection parser generating comptime-verified shader descriptors |
| `gamique` (`src/gamique.zig`) | all above | Umbrella convenience facade |
