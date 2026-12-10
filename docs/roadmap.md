# Gamique Roadmap (`0.1` → `1.0`)

Gamique's roadmap delivers usable, testable increments at every milestone while intentionally keeping the engine pre-1.0 until **Zig `1.0.0`** ships.

---

## Milestone `0.1.0` — Foundation *(Current)*

- **Toolchain & Build**: Modular Zig `0.17.1` `build.zig` / `build.zig.zon` with independent module graphs, comptime backend selection (`-Drhi=sdl3|null`), profiling toggle (`-Dprofile`), and `zig build shaders` AOT pipeline.
- **Layer 0 (`core`, `math`, `ecs`)**:
  - Zig `0.17` portability shim (`compat.zig`), `FrameArena`, `TrackingAllocator`, generational `HandlePool`, zero-cost `Profiler` zones, `FrameStats`, structured logging.
  - SIMD `Vec2/3/4`, `Quat`, RH `[0, 1]` `Mat4`, `Transform2D/3D`, `Rect`, `Aabb`, `Frustum`, linear/sRGB `Color`.
  - Optional sparse-set SoA `World`, generational `Entity`, multi-component views, explicit `Schedule`.
- **Layer 1 (`sdl3`, `platform`, `rhi`)**:
  - Hand-curated zero-`@cImport` SDL `3.4.x` + `SDL_GPU` C-ABI bindings & error-checked wrappers.
  - Window lifecycle, snapshot `InputState`, fixed-timestep `FrameClock`, and headless `MockPlatform`.
  - Swappable `gamique_rhi` with `Sdl3Device` (Vulkan/D3D12/Metal) and `NullDevice` (headless CI).
- **Layer 2 & 3 (`render_graph`, `render2d`, `render3d`, `app`)**:
  - Frame-scoped declarative `RenderGraph` with DAG validation and pass execution.
  - GPU 2D sprite/quad batcher with automatic layer/texture sorting & instanced draw merging.
  - 3D camera, `VertexPBR`, procedural mesh generators (cube, plane, UV sphere), frustum-culled draw lists.
  - Optional `App` facade, HLSL shaders (`sprite2d`, `mesh3d_basic`), `sandbox_2d_3d`, and `headless_ecs_bench`.

---

## Milestone `0.2.0` — Production Render Graph & Shader Pipeline

- Transient render target pooling and automatic memory aliasing inside `gamique_graph`.
- Explicit depth/stencil targets, MSAA resolve, and offscreen HDR color targets.
- Post-processing stack (ACES / AgX tonemapping, bloom threshold + Kawase blur, FXAA/SMAA).
- Build-time HLSL reflection parser (`shadercross -d JSON`) generating compile-time verified Zig uniform/binding descriptors.
- Debug shader hot-reloading and GPU timestamp queries integrated into `FrameStats`.

---

## Milestone `0.3.0` — Modern 2D Rendering Suite

- Texture atlas packing & UV sub-rect management.
- High-throughput instanced sprite mega-batching (100k+ sprites/frame) and tilemap chunk culling.
- **MSDF (Multi-Channel Signed Distance Field)** crisp scalable text layout & rendering.
- 2D normal-mapped dynamic point/spot lights, 2D ray/shadow casters, and pixel-perfect + HD-2D camera modes.
- Immediate-mode debug draw overlay (lines, circles, boxes, wireframe frustums) shared across 2D and 3D.

---

## Milestone `0.4.0` — Modern 3D PBR & GPU-Driven Rendering

- glTF 2.0 / GLB scene, mesh, PBR material, texture, and skeletal animation loader.
- Physically Based Rendering (metallic-roughness) + Image-Based Lighting (irradiance, prefiltered env map, BRDF LUT).
- Clustered / Forward+ lighting supporting hundreds of dynamic lights cleanly.
- Cascaded Shadow Maps (CSM) for directional lights + atlas shadows for spot/point lights.
- Compute-shader frustum culling and GPU-driven indirect drawing (`SDL_DrawGPUIndexedPrimitivesIndirect`).

---

## Milestone `0.5.0` — Assets, Spatial Audio & Physics

- **`gamique_assets`**: Background threaded streaming, generation-safe asset handles, dependency graphs, and hot-reload hooks in dev builds.
- **`gamique_audio`**: Lock-free DSP mixer built over `SDL_AudioStream`, supporting streaming music, SFX voices, bus effects, and 2D/3D spatial panning & attenuation.
- **`gamique_physics2d`**: Modular C-ABI bridge to **Box2D v3** (SIMD-accelerated multi-threaded 2D rigid bodies, joints, raycasts).
- **`gamique_physics3d`**: Modular C-ABI bridge to **Jolt Physics** (3D rigid bodies, character controllers, broadphase queries).

---

## Milestone `0.6.0` — Job System, Deep Profiling & Multi-Platform Polish

- Work-stealing multi-threaded job scheduler integrated with `gamique_ecs` parallel slices and asset streaming.
- Optional Tracy profiler bridge plugged into `gamique_core/profiler.zig` with zero API change to game code.
- Live in-engine frame-time graph & per-subsystem allocator budget HUD (optional debug overlay).
- Full CI parity across Windows (D3D12/Vulkan), Linux (Vulkan), and macOS (Metal).
- Exploratory spike for Web/WASM (`SDL3` Emscripten / WebGPU RHI backend).

---

## Milestone `1.0.0` — Stable Release *(Gated on Zig `1.0.0`)*

- **Hard Prerequisite**: Zig `1.0.0` officially released and adopted across all Gamique modules.
- Frozen public APIs across all core and rendering modules with strict SemVer guarantees.
- Complete API reference, migration guides, performance cookbook, and showcase 2D & 3D reference games.
