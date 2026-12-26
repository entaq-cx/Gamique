# Gamique

**Gamique** is a modern, fully modular **2D & 3D game engine** written in **Zig (`0.17.1`)** and powered by **SDL3 (`3.4.x` + `SDL_GPU`)**.

Gamique is designed around three core principles:

1. **Unified 2D & 3D Modern Rendering** — Both 2D and 3D run on a single modern GPU pipeline (`SDL_GPU` abstracting Vulkan, Direct3D 12, and Metal) behind a swappable RHI (`gamique_rhi`) and declarative `RenderGraph` passes, combining HDR 3D PBR + IBL + Clustered+ + CSM shadows + GPU compute culling/indirect draws + post-processing with batched 2D sprites, tilemaps, lighting, MSDF text, and debug overlays in a single command buffer.
2. **Intuitive API Built for Easy Optimization** — Start cleanly with a concise high-level API, then drop directly into explicit allocators (`FrameArena`, `TrackingAllocator`), generational SoA pools, Render Graph passes, or raw GPU command buffers whenever you need maximum performance.
3. **Strict Modularity & Pre-1.0 Discipline** — Every subsystem is an independent Zig module in a strict Dependency DAG. Because Zig itself is still pre-1.0, **Gamique will not release `1.0.0` until Zig reaches `1.0.0`**, and isolates Zig `std` churn behind a single portability layer (`gamique_core/compat.zig`).

---

## Status

- **Current Version**: `0.0.10-dev` (Milestone `0.10` — Gamique Engine Editor)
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

On Windows with GitHub CLI (`gh`) installed, you can download `SDL 3.4.22`, `SDL3_shadercross`, `DXC`, `Box2D v3.2.0`, `Jolt Physics v5.7.0`, and optional Tracy (`-IncludeTracy`) automatically into `third_party/`:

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
zig build run-06-live
zig build run-07-scene
zig build run-07-live
zig build run-08-ui
zig build run-09-demo
zig build run-09-live
zig build run-10-demo
zig build run-editor
```

Optional runtime controls for `sandbox_06_live`:
- `F3`: Toggle live frame-time graph & per-subsystem allocator budget HUD (`PerfHud`)
- `F4`: Toggle compact / full HUD layout
- `P`: Toggle parallel (`JobSystem`) vs serial ECS update
- `J`: Submit a burst of stealable jobs
- `Escape`: Quit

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
| `-Drhi=<backend>` | `sdl3` (default for apps) / `webgpu` / `null` (default for `test`) | Comptime-selected RHI backend (`Sdl3Device`, exploratory `WebGpuDevice` — requires WGSL shaders via an external SPIR-V-to-WGSL step, since `zig build shaders` emits `.spv`/`.dxil`/`.msl`/`.json` only — or `NullDevice`) |
| `-Daudio=<backend>` | `sdl3` / `null` (default: matches `-Drhi`) | Comptime-selected `SDL_AudioStream` or headless `NullAudioBackend` |
| `-Dphysics2d=<mode>` | `auto` (default) / `builtin` / `box2d` | Selects Box2D v3.2.0 when `third_party/box2d-*` is present, else pure-Zig `BuiltinWorld` |
| `-Dphysics3d=<mode>` | `auto` (default) / `builtin` / `jolt` | Selects Jolt Physics v5.7.0 when `third_party/JoltPhysics-*` is present, else pure-Zig `BuiltinWorld` |
| `-Dprofile=<bool>` | `true` (Debug) / `false` (Release) | Enables built-in zero-overhead CPU profiling zones & frame stats |
| `-Dtracy=<bool>` | `false` (default) / `true` | Enables optional Tracy C-API profiler bridge (`public/tracy/TracyC.h`) |
| `-Dsdl3-prefix=<path>` | auto-detects `third_party/SDL3-*` or system prefix | Custom SDL3 prefix containing `include/`, `lib/`, and `bin/` |
| `-Dwebgpu-prefix=<path>` | auto-detects `third_party/wgpu-*` or `third_party/dawn-*` | Custom WebGPU native prefix (`wgpu-native` / Dawn) containing `include/` and `lib/` |
| `-Dwebgpu-lib=<name>` | `wgpu_native` | WebGPU library name to link when `-Dwebgpu-prefix` is set |
| `-Dshadercross=<path>` | auto-detects `third_party/SDL3_shadercross/...` or `PATH` | Path to `shadercross` CLI executable |
| `-Dbox2d-prefix=<path>` | auto-detects `third_party/box2d-*` | Custom Box2D v3 source root |
| `-Djolt-prefix=<path>` | auto-detects `third_party/JoltPhysics-*` | Custom Jolt Physics source root |
| `-Dtracy-prefix=<path>` | auto-detects `third_party/tracy-*` | Custom Tracy profiler source root |

---

## Documentation

- [Architecture Overview](docs/architecture.md) — Module DAG, 3-layer API design, Render Graph, and shader pipeline
- [Roadmap (`0.0.x` → `0.1` → `1.0`)](docs/roadmap.md) — Milestones from foundation through complete-game systems, UI, Editor, `0.1.0`, and `1.0.0`
- [UI Framework Architecture (`gamique_ui`)](docs/ui-architecture.md) — Ground-up hybrid immediate-declarative + retained-state UI framework powering both in-game UI and the Editor
- [Engine Editor Architecture (`gamique_editor`)](docs/editor-architecture.md) — Docking workspace layout, multi-window tear-off, reflection inspector, gizmos, PIE, and Zig hot-reload
- [Versioning & Release Policy](docs/versioning-policy.md) — Why `0.1.0` waits for playable-game readiness and `1.0.0` waits for Zig `1.0.0` + 2D & 3D showcases
- [Optimization Guide](docs/optimization-guide.md) — How to profile, budget allocators, batch draws, and drop to bare metal
- [Web / WASM Spike](docs/web-wasm-spike.md) — Exploratory `wasm32-freestanding` + `WebGpuDevice` architecture and roadmap notes

---

## Module Overview

| Module | Dependencies | Role |
| :--- | :--- | :--- |
| `gamique_core` (`modules/core`) | `std` | Zig `std` compat shim, `FrameArena`, `TrackingAllocator`, `AllocatorRegistry`, `HandlePool`, `JobSystem`, `Profiler`/`FrameHistory`, Tracy bridge, logging |
| `gamique_math` (`modules/math`) | `std` | SIMD `Vec2/3/4`, `Quat`, column-major RH `[0, 1]` `Mat4`, transforms, `Aabb`, `Frustum`, `Color` |
| `gamique_ecs` (`modules/ecs`) | `core` | Optional sparse-set SoA `World` with FNV-1a `typeId`, generational `Entity`, zero-alloc views, explicit `Schedule`, `EventQueue`/`EventBus` |
| `gamique_reflect` (`modules/reflect`) | `math` | Comptime `@typeInfo` metadata, stable FNV-1a `TypeHash`, runtime `TypeRegistry`, structural diffing, text formatting/parsing |
| `gamique_sdl3` (`modules/sdl3`) | `core` | Hand-curated zero-`@cImport` `extern "c"` bindings for SDL `3.4.x` + `SDL_GPU` |
| `gamique_platform` (`modules/platform`) | `core`, `sdl3` | Window lifecycle, snapshot `InputState` (text/IME, drop, gamepads), OS cursors/clipboard/dialogs/hit-test, `FrameClock` (SDL3, Web & Mock) |
| `gamique_input` (`modules/input`) | `core`, `math`, `platform` | Priority-stacked `InputMappingContext`, `Action`, triggers (`pressed`/`released`/`hold`/`tap`/`chord`), modifiers, persistent keybinds |
| `gamique_ui` (`modules/ui`) | `core`, `math`, `platform`, `rhi`, `render2d` | Hybrid immediate-declarative + retained-state UI framework, 4-stage Flexbox solver, SDF rounded-rect/curve renderer, TTF/fallback/MSDF font engine, Tier-1 widgets, `UiCanvas` |
| `gamique_rhi` (`modules/rhi`) | `core`, `math`, `platform`, `sdl3` | Swappable GPU RHI (`sdl3_gpu`, `webgpu` & `null`) with multi-window swapchains & async GPU readback |
| `gamique_graph` (`modules/render_graph`) | `core`, `math`, `rhi`, `platform` *(tests)* | Frame-arena declarative Render Graph with pass DAG validation, transient pooling & aliasing |
| `gamique_postprocess` (`modules/postprocess`) | `core` *(tests)*, `math`, `rhi`, `graph`, `platform` *(tests)* | HDR Bloom (Karis + Dual Kawase), ACES/AgX tonemapping, and FXAA stack |
| `gamique_debug_draw` (`modules/debug_draw`) | `math`, `rhi`, `platform` *(tests)* | Shared 2D & 3D immediate-mode debug lines, boxes, spheres, grids, and frustums |
| `gamique_render2d` (`modules/render2d`) | `core`, `math`, `rhi`, `platform` *(tests)* | Atlas packing, 100k+ sprite mega-batcher, chunked tilemaps, 2D lights/shadows, MSDF text, HD-2D cameras |
| `gamique_render3d` (`modules/render3d`) | `core`, `math`, `rhi`, `graph`, `platform` *(tests)* | glTF 2.0/GLB + skinning, metallic-roughness PBR + IBL, Clustered Forward+ lighting, CSM + Shadow Atlas, GPU compute culling & indirect draws |
| `gamique_anim` (`modules/anim`) | `core`, `math`, `reflect`, `render2d`, `render3d` | 3D skeletal `AnimationGraph`, 1D/2D blend spaces, bone masks, additive layers, root motion, 2-bone & FABRIK IK, 2D sprite/cutout anim, reflected `Timeline` |
| `gamique_particles` (`modules/particles`) | `core`, `math`, `rhi`, `graph`, `platform` *(tests)* | CPU/JobSystem + GPU compute particles (`particle_emit/sim/render`), curl noise, LUTs, flipbooks, soft depth-fade, `RibbonTrail` |
| `gamique_nav` (`modules/nav`) | `core`, `math`, `render2d`, `render3d` | 2D Tilemap A*/JPS/FlowField, 3D voxel heightfield NavMesh, obstacle carving, off-mesh links, SSFA funnel, ORCA crowd avoidance |
| `gamique_assets` (`modules/assets`) | `core` | Threaded streaming `AssetServer`, `AssetDatabase` (`.gmeta` UUIDs), `Vfs` + LZ4 `.gpak` archives, HDR/KTX2/JPEG/PNG/Font loaders, hot-reload hooks |
| `gamique_audio` (`modules/audio`) | `core`, `math`, `sdl3` | Lock-free SPSC DSP mixer over `SDL_AudioStream`, WAV/FLAC/Ogg Vorbis decoders, streaming WAV, bus effects, 2D/3D spatialization |
| `gamique_physics2d` (`modules/physics2d`) | `core`, `math` | Modular Box2D v3.2.0 C-ABI bridge (multi-threaded bodies, joints, raycasts, events) & pure-Zig fallback |
| `gamique_physics3d` (`modules/physics3d`) | `core`, `math` | Modular Jolt Physics v5.7.0 C-ABI bridge (rigid bodies, `CharacterVirtual`, queries) & pure-Zig fallback |
| `gamique_scene` (`modules/scene`) | `core`, `math`, `ecs`, `reflect`, `render2d`, `render3d`, `audio`, `physics2d`, `physics3d` | Intrusive hierarchy, parallel `TransformPropagator`, core scene components, nested `.gprefab`s + overrides, `.gscene`/`.gbin`/`SaveGameArchive`, ECS sync, 2D/3D camera controllers |
| `gamique_app` (`modules/app`) | core..render3d | Optional Layer-3 `App` runner with user-owned main loop, `PerfHud`, `JobSystem`, `AllocatorRegistry` & shader hot-reload |
| `gamique_shaders` (`shaders/root.zig`) | `rhi`, `postprocess`, `debug_draw`, `render2d`, `render3d`, `particles`, `ui`, `gamique_shader_reflection` | Embedded cross-platform bytecode bundles with comptime reflection validation (incl. `editor_bundle`) |
| `gamique_editor` (`modules/editor`) | Layer 0–2 runtime modules | Layer-4 Engine Editor (docking, undo/redo, reflection inspector, gizmos, GPU picking/outline, PIE, hot-reload, profiler/DAG inspector, 5 document editors) — strictly stripped from shipping builds |
| `gamique_shader_reflection` (`tools/shader_reflect.zig`) | `rhi` | Build-time JSON reflection parser generating comptime-verified shader descriptors |
| `gamique` (`src/gamique.zig`) | all runtime modules above (excluding `gamique_editor`) | Umbrella convenience facade |
