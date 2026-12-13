# Gamique Roadmap (`0.0.x` → `0.1` → `1.0`)

Gamique's roadmap delivers usable, testable increments at every milestone while enforcing two strict release gates:

- **Gamique will reach version `0.1` (`0.1.0`) only when a complete game can be made with it** (rendering, input, asset loading, audio, and physics/gameplay loop). Pre-`0.1` bring-up builds carry `0.0.x-dev` version numbers (`0.0.5-dev` currently).
- **Gamique will not tag `1.0.0` until Zig `1.0.0` ships.**

The numbered milestones below (`0.1`, `0.2`, ...) track internal development stages toward playable-game readiness (`0.1.0`) and beyond.

---

## Milestone `0.1` — Foundation *(Completed)*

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

## Milestone `0.2` — Production Render Graph & Shader Pipeline *(Completed)*

- **Transient Target Pooling & Aliasing (`gamique_graph`)**: `TransientTexturePool` with per-frame pass-lifetime tracking, automatic same-frame physical texture aliasing for disjoint lifetimes, and idle texture eviction.
- **Explicit Depth/Stencil, MSAA Resolve & HDR Targets (`gamique_rhi`, `gamique_graph`)**: `SampleCount` (`x1/x2/x4/x8`), stencil ops/masks/reference, `StoreOp.resolve` / `resolve_and_store`, `rgba16_float` HDR offscreen targets, and combined depth/stencil formats (`d24_unorm_s8_uint`, `d32_float_s8_uint`).
- **Post-Processing Stack (`gamique_postprocess`)**: Karis-weighted Bloom prefilter + Dual Kawase downsample/upsample chain, ACES & AgX filmic tonemapping, and FXAA anti-aliasing (plus optional MSAA 4x + FXAA).
- **Build-Time HLSL Reflection (`tools/shader_reflect.zig`)**: Parses `shadercross -d JSON` outputs at build time to emit `gamique_shader_reflection` with comptime-verified vertex input layouts and uniform/sampler binding counts.
- **Debug Shader Hot-Reload & GPU Frame Timing**: `ShaderHotReloader` polling bytecode/HLSL mtimes (with optional `shadercross` recompile), RenderDoc/PIX GPU debug groups (`SDL_PushGPUDebugGroup`), and async fence-based `gpu_frame_time_ns` + transient pooling stats integrated into `FrameStats`.

---

## Milestone `0.3` — Modern 2D Rendering Suite *(Completed)*

- **Texture Atlas Packing & UV Sub-Rects (`gamique_render2d/atlas.zig`)**: MaxRects BSSF bin packer, 1px border extrusion, half-texel inset option, `UvRect` transforms (`flipX`, `flipY`, `subRect`), and paired normal-map atlas blitting.
- **100k+ Sprite Mega-Batching & Chunked Tilemap Culling (`batcher.zig`, `tilemap.zig`)**: O(N) 8-bit LSD radix sort with uniform-lane skipping and state interning, plus `16x16` chunked tilemaps with O(1) viewport culling and merged exterior shadow-occluder extraction.
- **MSDF Crisp Scalable Text (`msdf_text.zig`)**: Chlumský median-of-3 MSDF shader, built-in analytical geometric ASCII (`32..126`) MSDF/MTSDF generator, `msdf-atlas-gen` JSON loader, word wrapping, kerning, alignment, drop shadows, and outlines.
- **2D Normal-Mapped Lighting, Ray/Shadow Casters & Cameras (`lighting2d.zig`, `camera2d.zig`)**: Up to 16 dynamic point/spot lights with 32 ray-segment shadow occluders, CPU 2D raycaster & visibility polygon builder, plus `pixel_perfect` and tilted perspective `hd2d` camera modes with upright standing sprites.
- **Shared 2D & 3D Immediate-Mode Debug Draw (`gamique_debug_draw`)**: Lines, boxes, rotated rects, circles, arcs, spheres, grids, axes, polygons, and unprojected wireframe `frustum3D`.

---

## Milestone `0.4.0` — Modern 3D PBR & GPU-Driven Rendering *(Completed)*

- **glTF 2.0 / GLB Scene & Skeletal Animation (`gltf.zig`)**: Pure-Zig GLB & glTF 2.0 loader with embedded PNG decoder/encoder, bufferView/sparse accessors, metallic-roughness PBR materials/textures, skinning (`joints`/`weights`/`inverseBindMatrices`), and `SkeletonPose` (`step`/`linear`/`cubicspline` keyframe evaluation & pose blending).
- **Metallic-Roughness PBR & Split-Sum IBL (`material.zig`, `ibl.zig`, `pbr_renderer.zig`)**: Cook-Torrance GGX/Schlick/Smith BRDF shader (`pbr_mesh.vert/frag`), skybox (`skybox.vert/frag`), and procedural/equirectangular split-sum Image-Based Lighting (irradiance cubemap, prefiltered specular mip-chain, BRDF LUT) with both CPU and GPU compute bakers (`ibl_irradiance.comp`, `ibl_prefilter.comp`, `ibl_brdf_lut.comp`).
- **Clustered Forward+ Lighting (`lights.zig`, `cluster_cull.comp`)**: `16x9x24` (`3,456` clusters) view-space AABB compute light culling supporting up to `512` dynamic directional, point, and spot lights cleanly.
- **Cascaded Shadow Maps & Shadow Atlas (`shadows.zig`, `pbr_shadow.vert/frag`)**: 4-cascade PSSM directional CSM (`texture_2d_array` with texel-grid snapping) plus a `2048x2048` 4x4 tile Shadow Atlas for spot lights and 6-face omnidirectional point light shadows.
- **GPU Compute Frustum Culling & Indirect Drawing (`gpu_cull.zig`, `frustum_cull.comp`, `sandbox_04_pbr`)**: Unified `GeometryPool` vertex/index sub-allocation, compute-shader sphere-vs-frustum culling writing batched `SDL_GPUIndexedIndirectDrawCommand` args, and `drawIndexedIndirect` inside `RenderGraph` compute+graphics passes (`zig build run-04-pbr`).

---

## Milestone `0.5.0` — Assets, Spatial Audio & Physics *(Current)*

- **`gamique_assets`**: Background threaded streaming (`AssetServer`), generation-safe typed `AssetHandle(T)`, cycle-checked `DependencyGraph`, reference counting, and dev hot-reload file watchers & hooks (`HotReloadHook`) with topological dependent propagation.
- **`gamique_audio`**: Lock-free SPSC-queued DSP mixer (`Mixer` + `AudioEngine`) built over `SDL_AudioStream` (plus headless `NullAudioBackend`), supporting chunked streaming WAV playback (`AudioStreamSource`), SFX voices, per-bus effects (`BiquadFilter`, `StereoDelay`, `SoftLimiter`), and 2D/3D equal-power spatial panning, attenuation & Doppler shift.
- **`gamique_physics2d`**: Modular C-ABI bridge to **Box2D v3.2.0** (`-Dphysics2d=box2d|builtin|auto` with automated `<box2d/box2d.h>` ABI parity test, multi-threaded task scheduler, rigid bodies, shapes, distance/revolute/weld/prismatic joints, raycasts, overlaps, contact/sensor events) plus pure-Zig `BuiltinWorld` fallback.
- **`gamique_physics3d`**: Modular C-ABI bridge to **Jolt Physics v5.7.0** (`-Dphysics3d=jolt|builtin|auto` with automated `jolt_c_bridge.h` ABI parity test, rigid bodies, `CharacterVirtual` with step-up & stick-to-floor, narrow-phase raycasts, broadphase AABB/sphere queries) plus pure-Zig `BuiltinWorld` fallback.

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
