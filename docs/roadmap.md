# Gamique Roadmap (`0.0.x` → `0.1` → `1.0`)

Gamique's roadmap delivers usable, testable increments at every milestone while enforcing two strict release gates:

- **Gamique will reach version `0.1` (`0.1.0`) only when a complete game can be made with it** (rendering, input, reflection/scenes, asset loading, audio, physics, UI, editor, and export pipeline). Pre-`0.1` bring-up builds carry `0.0.x-dev` version numbers (`0.0.10-dev` currently).
- **Gamique will not tag `1.0.0` until Zig `1.0.0` ships and both complete 2D and 3D showcase reference games are built with it.**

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
- **GPU Compute Frustum Culling & Indirect Drawing (`gpu_cull.zig`, `frustum_cull.comp`, `sandbox_04_pbr`)**: Unified `GeometryPool` vertex/index sub-allocation, compute-shader AABB-vs-frustum culling writing batched `SDL_GPUIndexedIndirectDrawCommand` args, and `drawIndexedIndirect` inside `RenderGraph` compute+graphics passes (`zig build run-04-pbr`).

---

## Milestone `0.5.0` — Assets, Spatial Audio & Physics *(Completed)*

- **`gamique_assets`**: Background threaded streaming (`AssetServer`), generation-safe typed `AssetHandle(T)`, cycle-checked `DependencyGraph`, reference counting, and dev hot-reload file watchers & hooks (`HotReloadHook`) with topological dependent propagation.
- **`gamique_audio`**: Lock-free SPSC-queued DSP mixer (`Mixer` + `AudioEngine`) built over `SDL_AudioStream` (plus headless `NullAudioBackend`), supporting chunked streaming WAV playback (`AudioStreamSource`), SFX voices, per-bus effects (`BiquadFilter`, `StereoDelay`, `SoftLimiter`), and 2D/3D equal-power spatial panning, attenuation & Doppler shift.
- **`gamique_physics2d`**: Modular C-ABI bridge to **Box2D v3.2.0** (`-Dphysics2d=box2d|builtin|auto` with automated `<box2d/box2d.h>` ABI parity test, multi-threaded task scheduler, rigid bodies, shapes, distance/revolute/weld/prismatic joints, raycasts, overlaps, contact/sensor events) plus pure-Zig `BuiltinWorld` fallback.
- **`gamique_physics3d`**: Modular C-ABI bridge to **Jolt Physics v5.7.0** (`-Dphysics3d=jolt|builtin|auto` with automated `jolt_c_bridge.h` ABI parity test, rigid bodies, `CharacterVirtual` with step-up & stick-to-floor, narrow-phase raycasts, broadphase AABB/sphere queries) plus pure-Zig `BuiltinWorld` fallback.

---

## Milestone `0.6.0` — Job System, Deep Profiling & Multi-Platform Polish *(Completed)*

- **Work-Stealing Multi-Threaded Job System (`gamique_core/jobs.zig`, `gamique_ecs`, `gamique_assets`)**: Lock-free Chase-Lev `WorkStealingDeque`, cooperative `wait()`, `parallelFor()`, and synchronous `worker_count == 0` / WASM support, integrated with `World.parallelForEach1/2/3`, `Schedule.runStageWithJobs` parallel system groups, and `AssetServerConfig.job_system`.
- **Optional Tracy Profiler Bridge (`gamique_core/tracy.zig`, `-Dtracy=true`)**: Hand-curated C-ABI `TracyC` bridge plugged transparently into `Profiler` (static/dynamic zones, frame marks, plots, messages, worker thread names), `TrackingAllocator` (named memory tracking), `RenderGraph` passes, and `Schedule` systems with zero API change to game code.
- **Live Frame-Time Graph & Allocator Budget HUD (`gamique_app/perf_hud.zig`, `AllocatorRegistry`, `FrameHistory`)**: 120-frame percentile ring buffer (`p95`/`p99`/`1% low FPS`), fixed-capacity per-subsystem `AllocatorRegistry` budgets, and zero-steady-state-alloc `PerfHud` overlay (`F3` toggle, `F4` compact mode, showcased in `zig build run-06-live`).
- **Multi-Platform CI Parity**: Cross-OS `detectSdl3Prefix()` / `linkSdl3()` in `build.zig`, `scripts/fetch_deps.sh` for Linux/macOS, `zig build check-platforms` cross-compiling Windows/Linux/macOS/WASM32, and `.github/workflows/ci.yml` matrix across Windows (D3D12/Vulkan), Linux (Vulkan), and macOS (Metal).
- **Exploratory Web / WASM Spike (`-Drhi=webgpu`, `zig build wasm-spike`)**: Hand-curated `webgpu_c_api.zig`, `WebGpuDevice` (exploratory stub + compile/validation parity) RHI backend (`WGSL` format support), `WebWindow` + `MainLoopRunner`, live `wasm32-freestanding` ECS + WebGPU HTML5 canvas spike (`examples/wasm_spike/`), and technical report (`docs/web-wasm-spike.md`).

---

## Milestone `0.7.0` — Reflection, Scene Graph, Serialization & Enhanced Input *(Completed)*

- **Comptime Reflection & Type Registry (`gamique_reflect`)**: Pure-Zig `@typeInfo` metadata generation (`FieldDesc`, ranges, tooltips, categories, asset/entity refs, version tags) and stable FNV-1a `TypeHash` runtime registration—replacing process-local pointer-address `typeId(T)` across serialization, editor inspection, Undo/Redo diffs, and hot-reloadable game DLLs.
- **Scene Graph, Transform Hierarchy & Prefabs (`gamique_scene`)**:
  - Intrusive O(1) sibling-list hierarchy (`Parent`, `HierarchyLink`) with parallel depth-sorted `GlobalTransform2D/3D` propagation via `JobSystem`.
  - Core scene components (`Uuid`, `Name`, `TagMask`, `LayerMask`, `Visibility`, `CameraComponent`, `MeshComponent`, `SpriteComponent`, `TilemapComponent`, `LightComponent`, `AudioSourceComponent`, `AudioListenerComponent`, `RigidBody2D/3D`, `Collider2D/3D`) and automatic ECS↔Render/Physics/Audio sync schedules.
  - Nested `.gprefab` instantiation with sparse field-level `PropertyOverride` tracking and live propagation.
  - Git-friendly deterministic text scene/prefab format (`.gscene`, `.gprefab`, `.gproj`), fast cooked binary format (`.gbin`), versioned `SaveGameArchive` with `XxHash64` checksums, and frame-buffered `EventQueue(T)` signals in `gamique_ecs`.
- **Enhanced Input, Gamepads & Desktop OS Integration (`gamique_sdl3`, `gamique_platform`, `gamique_input`)**:
  - SDL3 C-ABI expansion (verified by `abi_parity_test.zig`): UTF-8 text input & IME editing (`SDL_StartTextInput`, `TextInputEvent`, `TextEditingEvent`), clipboard, OS system cursors, relative mouse / capture mode, custom titlebar hit-testing, OS file drag-and-drop, native open/save/folder dialogs, and `SDL_Gamepad` + haptics.
  - Priority-stacked `InputMappingContext` & `InputAction` (digital, axis1D, axis2D) with triggers (`pressed`, `released`, `hold`, `tap`, `chord`), modifiers (`deadzone`, `scale`, `invert`, `smooth`, `swizzle`), and persistent user keybinds.
- **Multi-Window RHI & GPU Readback (`gamique_rhi`)**:
  - Multi-window swapchain claiming on a single `rhi.Device` (`claimWindow`, `releaseWindow`, `acquireSwapchainFor`) to power floating OS editor windows and multi-monitor views.
  - Async GPU texture and buffer downloads (`CopyPass.downloadTexture` / `downloadBuffer` via `GPUTransferBufferUsage.download` + fence polling) for viewport ID-buffer picking and thumbnail capture.

---

## Milestone `0.8.0` — Ground-Up Unified In-House UI Framework (`gamique_ui`) *(Completed)*

See [UI Framework Architecture](ui-architecture.md) for the complete technical design.

- **Hybrid Immediate-Declarative + Retained State Core**: Frame-arena flat `UiBox` tree rebuilt declaratively in Zig with zero steady-state heap allocations, paired with a `UiId`-keyed `RetainedStore` (focus, capture, scroll velocity, UTF-8/IME text editor state, animation interpolation, virtual list windows, and optional dirty-region draw caching).
- **4-Stage Linear Flexbox & Constraint Solver**: Bottom-up intrinsic widths → top-down grow/percent & text line-wrapping → bottom-up intrinsic heights → top-down final rects, scrolling, and clipped scissor hierarchy.
- **Unified GPU UI Renderer**: Instanced analytical SDF rounded-rect shader (`ui_rect.vert/frag.hlsl` supporting per-corner radii, borders, soft drop shadows, gradients, 9-slice, and arbitrary offscreen `rhi.TextureHandle` viewport embeds), anti-aliased polyline/Bezier spline shader (`ui_curve.vert/frag.hlsl`), HiDPI dynamic TrueType/OpenType glyph atlas + existing `MsdfFont` integration, and scissor-aware batching.
- **Theme Tokens, Widget Library & In-Game `UiCanvas`**: Hot-swappable design tokens, full Tier-1 primitive/editor widgets (`DragFloat`, `TextInput`, `VirtualList`, `TreeView`, `Table`, `ColorPicker`, `CurveEditor`, `MenuBar`, `Modal`), plus Tier-2 in-game HUD/Menu `UiCanvas` with DPI scaling modes, safe areas, directional Gamepad/Keyboard focus navigation, and world-space diegetic UI.

---

## Milestone `0.9.0` — Animation, Particles, Navigation & Production Assets *(Completed)*

- **Animation System (`gamique_anim`)**:
  - 3D Skeletal `AnimationGraph` state machine with typed parameters, smooth cross-fades, 1D/2D Blend Spaces, bone masks / additive layering, animation notify events, root-motion extraction, and 2-bone / FABRIK Inverse Kinematics.
  - 2D Sprite-sheet clip animation (`SpriteClip` with variable frame timings and events) and 2D hierarchical bone/cutout tracks.
  - Generic `Timeline` / cubic Bezier `AnimationCurve` system animating any `gamique_reflect` component property.
- **Unified 2D & 3D Particle / VFX System (`gamique_particles`)**:
  - Dual CPU/JobSystem + **GPU Compute Particle Simulator** (`particle_emit.comp`, `particle_sim.comp`, `particle_render.vert/frag`) running inside `RenderGraph` with indirect instanced draws.
  - Modular emitter shapes, gravity/drag/curl-noise fields, color/size-over-lifetime LUTs, texture flipbooks, soft depth-fade, and ribbon/trail renderers.
- **AI Navigation & Pathfinding (`gamique_nav`)**:
  - 2D Tilemap/grid A*, Jump Point Search, and multi-agent Flow Fields integrated directly with `render2d.Tilemap`.
  - 3D voxel-heightfield NavMesh builder, polygon A* + funnel path smoothing, dynamic obstacle carving, off-mesh links, and RVO/ORCA local crowd avoidance.
- **Production Asset Pipeline & Gameplay Utilities (`gamique_assets`, `gamique_audio`, `gamique_scene`)**:
  - Persistent `AssetUuid` database with `.gmeta` import sidecars so moving/renaming files never breaks scene or prefab references.
  - Expanded format coverage: Ogg Vorbis & FLAC audio decoding, JPEG/HDR/KTX2 (BC7/BC5/ASTC) textures, TTF/OTF fonts.
  - Virtual File System (`Vfs`) mounting loose directories in dev (hot-reloadable) and compressed indexed `.gpak` archives in release builds.
  - Reusable 2D & 3D Gameplay Camera controllers (smooth follow, deadzone, bounds, trauma screen shake, FPS/TPS collision spring-arm, camera blend stack).

---

## Milestone `0.10.0` — Gamique Engine Editor (`gamique_editor`) *(Completed)*

See [Engine Editor Architecture](editor-architecture.md) for the complete architecture, workspace layout specification, and detailed `0.0.10-dev` implemented scope vs `0.11.0+` follow-up polish items.

- **Docking Workspace & Multi-OS-Window Shell (`DockManager`)**: Unreal `FTabManager`-inspired binary split tree + tab stacks, interactive docking compass, collapsible `Ctrl+Space` Content Drawer, native floating OS windows via multi-window `rhi.Device`, layout presets, and `.zon` persistence.
- **Core Editor Panels**: Scene Outliner (`VirtualList` + drag-drop reparenting + prefab badges), tabbed Scene & Game Viewports (embedded offscreen `RenderGraph`, 2D/3D/HD-2D toggle, PBR/Cluster/Shadow debug views), Reflection-driven Details/Inspector (multi-object editing, custom drawers, prefab override revert/apply), Asset Browser (UUID search + async GPU thumbnails), Console (`core.log` sink), and embedded Profiler / Allocator Budget / `RenderGraph` DAG Inspector.
- **Interactive Authoring & Undo/Redo**: Transactional `CommandHistory` with continuous drag coalescing, screen-size-invariant 2D/3D Translate/Rotate/Scale & component Gizmos, GPU `r32_uint` ID-buffer click/marquee picking, and selection silhouette outline pass.
- **Play-In-Editor (PIE) & Native Zig Hot-Reload (`GameModuleHost`)**: Isolated cloned PIE world (Play / Pause / Step / Eject / Stop) plus background-compiled hot-reloadable Zig game DLL/SO/dylib swapping with state preservation and static linking in shipping builds.
- **Built-In Document Editors**: Prefab Isolation Stage, live PBR Material Editor, 2D Tilemap & Shadow-Occluder Painter, Animation Timeline / Curve Editor, and WYSIWYG `UiCanvas` Visual Editor.

---

## Milestone `0.11.0` — CLI Tooling, Packaging & `0.1.0` Playable-Game Gate *(Planned)*

- **Project CLI & Export Pipeline (`tools/gamique_cli`)**:
  - `gamique new <name> --template=2d|3d|hd2d` project generator.
  - `gamique cook` offline asset cooker (shaders, compressed textures, `.gscene` → `.gbin`, `.gpak` archive packing).
  - `gamique export --target=windows|linux|macos --optimize=fast`: strips `gamique_editor`, statically links the Zig game module, and bundles runtime binaries/icons—also invokable via one-click export inside `gamique_editor`.
- **Playable-Game Verification (`0.1.0` Release Gate)**:
  - Author, play-test via PIE/hot-reload, and export a complete playable game end-to-end using Gamique + `gamique_editor` with zero memory leaks (`TrackingAllocator`), verified across Windows, Linux, and macOS.
  - Satisfying this gate transitions Gamique from `0.0.x-dev` to **`0.1.0`**.

---

## Post-`0.1.0` Horizon (`0.2.0`+ → Pre-`1.0.0`) *(Planned)*

- **Complete 2D & 3D Showcase Reference Games**: Full-featured, shippable 2D and 3D reference games (covering Tilemaps/2D lighting/Box2D/2D anim/A* and PBR/IBL/CSM/Jolt/Skeletal Anim+IK/NavMesh/GPU particles/Game UI/Save-Load) authored in `gamique_editor`—both required before declaring `1.0.0`.
- **Networking & Multiplayer (`gamique_net`)**: Modular reliable/unreliable UDP transport, entity snapshot delta replication, client-side prediction, and rollback hooks.
- **Optional Scripting Plugins**: First-class optional Layer-2 scripting modules (e.g., Luau or WASM component plugins) bound via `gamique_reflect` without bloating pure-Zig games.
- **Visual Node Graph Editors**: Built on `gamique_ui`'s curve/canvas engine (Shader Graph, Animation Graph, Behavior Tree, Dialogue Graph).
- **Expanded Platforms & Advanced Rendering**: Production Web/WASM target (expanding M0.6's `WebGpuDevice` spike), Mobile (Android/iOS), GTAO/SSAO, Decals, Volumetric Fog, Terrain/Foliage, and Lightmap baking.

---

## Milestone `1.0.0` — Stable Release *(Gated on Zig `1.0.0` + 2D & 3D Showcases)*

- **Hard Prerequisites**:
  - Zig `1.0.0` officially released and adopted across all Gamique modules.
  - **Both complete 2D and 3D showcase reference games** built end-to-end with Gamique and `gamique_editor` and exported cleanly across desktop targets.
- Frozen public APIs across all core, rendering, gameplay, and UI modules with strict SemVer guarantees.
- Complete API reference, migration guides, and performance cookbook.
