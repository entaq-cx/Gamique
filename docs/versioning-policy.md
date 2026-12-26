# Versioning & Release Policy

## 1. Two Release Gates (`0.1.0` and `1.0.0`)

Gamique separates **playable-game readiness** from **language stability** with two explicit version gates:

1. **`0.1.0` Gate (Playable-Game Readiness)**:
   - **Gamique will NOT tag `0.1.0` until a complete game can be made with it** (rendering, input, asset loading, audio, and physics/gameplay loop).
   - Early architectural and rendering bring-up milestones prior to full playable-game readiness use **`0.0.x-dev`** version tags (`0.0.1-dev`, `0.0.2-dev`, ...).
2. **`1.0.0` Gate (Zig `1.0.0` + 2D & 3D Showcase Games)**:
   - Gamique is written in **Zig**, a systems language still actively evolving toward `1.0.0`. Recent Zig releases illustrate why committing to premature engine API stability would be dishonest:
     - **Zig `0.16.0`** introduced explicit `std.Io` interfaces and non-global process initialization (`std.process.Init`).
     - **Zig `0.17.0`** removed `@cImport`, renamed standard library namespaces (e.g., `std.builtin` → `std.lang`), and split the build system into configurer and maker processes.
   - **Gamique will NOT tag `1.0.0` until Zig `1.0.0` is officially released and both complete 2D and 3D showcase reference games have been built and exported with Gamique.**

---

## 2. Pre-1.0 Version Format

- **`0.0.X-dev`** — Pre-`0.1` bring-up builds before a complete game can be made with Gamique.
- **`0.1.0`** — First playable-game milestone release, tagged once a complete game can be built end-to-end with Gamique.
- **`0.X.0`** — Post-`0.1` milestone releases while Zig is `< 1.0.0` (may introduce breaking API improvements and/or bump `.minimum_zig_version`).
- **`0.X.Y`** — Bug fixes, performance improvements, and compatibility patches within the same milestone and Zig minor version.

### Zig Compatibility Matrix

| Gamique Version | Roadmap Stage | Minimum Zig Version | Minimum SDL3 Version | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `0.0.1-dev` | Milestone `0.1` (Foundation) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Initial modular foundation, `std.Io`, zero `@cImport` |
| `0.0.2-dev` | Milestone `0.2` (Render Graph & Shaders) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Transient pooling/aliasing, HDR/MSAA, Bloom/Tonemap/FXAA, JSON reflection, hot-reload, GPU timing |
| `0.0.3-dev` | Milestone `0.3` (Modern 2D Suite) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Texture atlas, 100k+ radix mega-batcher, chunked tilemaps, MSDF text, 2D lights/shadows, HD-2D, DebugDraw |
| `0.0.4-dev` | Milestone `0.4` (Modern 3D PBR & GPU-Driven) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Metallic-Roughness PBR, split-sum IBL, Clustered Forward+, 4-cascade CSM + shadow atlas, glTF 2.0 skinning, GPU culling/indirect |
| `0.0.5-dev` | Milestone `0.5` (Assets, Audio & Physics) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Threaded `AssetServer`, lock-free `AudioEngine` over `SDL_AudioStream`, Box2D v3.2.0 & Jolt Physics v5.7.0 bridges |
| `0.0.6-dev` | Milestone `0.6` (Jobs, Profiling & Multi-Platform) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Work-stealing `JobSystem`, Tracy C-API bridge, `PerfHud` + `AllocatorRegistry`, Win/Linux/macOS CI parity, WebGPU/WASM spike |
| `0.0.7-dev` | Milestone `0.7` (Reflection, Scene Graph & Enhanced Input) | `0.17.1` | `3.4.0` (`3.4.22` tested) | `gamique_reflect`, `gamique_scene`, `gamique_input`, ECS `EventQueue`, SDL3 OS/gamepad/text/dialog ABI, multi-window RHI & async GPU readback |
| `0.0.8-dev` | Milestone `0.8` (Unified UI Framework) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Ground-up `gamique_ui` hybrid immediate-declarative + retained-state framework, 4-stage Flexbox solver, SDF rounded-rect/curve shaders, dynamic TTF/OTF & MSDF fonts, Tier-1 widgets, `UiCanvas` |
| `0.0.9-dev` | Milestone `0.9` (Animation, Particles, Navigation & Production Assets) | `0.17.1` | `3.4.0` (`3.4.22` tested) | `gamique_anim` (skeletal graph, IK, timelines), `gamique_particles` (CPU/GPU compute + ribbons), `gamique_nav` (2D JPS/FlowField, 3D NavMesh, ORCA crowd), `gamique_assets` (UUID `.gmeta`, `Vfs`/`.gpak`, HDR/KTX2/JPEG), FLAC/Ogg Vorbis audio, 2D/3D camera controllers |
| `0.0.10-dev` | Milestone `0.10` (Gamique Engine Editor) | `0.17.1` | `3.4.0` (`3.4.22` tested) | Layer-4 `gamique_editor`: `DockManager` + `.zon` layouts, `CommandHistory` + coalescing, `CommandRegistry`, reflection `Inspector` + multi-edit + prefab overrides, 2D/3D Gizmos, GPU `r32_uint` picking + outline shaders, isolated PIE, `GameModuleHost` hot-reload, Asset Browser, Console, Profiler/RenderGraph DAG inspector, 5 built-in Document Editors |

---

## 3. How Modularity Protects Gamique Across Zig Upgrades

Modularity is not just an ergonomic feature—it is our primary defense against language churn:

1. **Single Compatibility Quarantine (`modules/core/src/compat.zig`)**:
   - All Zig standard library APIs prone to churn (`std.Io`, monotonic timers, stream writers, compiler/target metadata, `std.process.Init`) are wrapped once in `gamique_core.compat`.
   - Higher engine modules and game code avoid calling unstable `std` interfaces directly.
2. **Hand-Curated C-ABI Boundaries (`modules/sdl3/src/c_api.zig`)**:
   - External C libraries expose stable C ABIs. By declaring concise, explicit `extern "c"` bindings instead of depending on `@cImport` or lagging third-party Zig wrappers, Gamique compiles cleanly the day a new Zig version releases.
3. **Bottom-Up DAG Upgrades**:
   - When migrating to a new Zig minor release (e.g., `0.17` → `0.18`), each module in the DAG is upgraded and verified in isolation:
     `core` → `math` → `ecs` / `reflect` → `sdl3` → `platform` / `input` → `rhi` → `render_graph` → `render2d` / `render3d` / `ui` / `anim` / `particles` / `nav` / `assets` / `audio` / `physics` → `scene` → `app`.
   - Every breaking migration is documented with concise before/after diffs in release notes.

---

## 4. Path to `1.0.0`

Once Zig `1.0.0` ships:

1. Gamique updates `compat.zig` and `build.zig` to Zig `1.0.0`.
2. Both complete **2D and 3D showcase reference games** are verified end-to-end (authored in `gamique_editor` and exported across desktop targets).
3. Public APIs across all Tier-1 modules undergo a formal stabilization freeze and audit.
4. Gamique `1.0.0` is tagged with strict SemVer (`MAJOR.MINOR.PATCH`) guarantees going forward.
