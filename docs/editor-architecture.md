# Gamique Engine Editor Architecture & Layout (`gamique_editor`)

> **Status**: Implemented — Core Framework (`0.0.10-dev` / Milestone `0.10.0`; see Implementation Status table below for `0.11.0+` follow-up items)  
> **Layer**: Layer 4 — Editor-Only (Strictly stripped from exported/shipping game builds)  
> **Core Foundation**: Built 100% on Gamique's in-house [UI Framework (`gamique_ui`)](ui-architecture.md), `gamique_reflect`, `gamique_scene`, `gamique_assets`, and `gamique_rhi`.

### Implementation Status (`0.0.10-dev` vs Planned `0.11.0+`)

| Area | Implemented in `0.0.10-dev` | Planned / Deferred to `0.11.0+` |
| :--- | :--- | :--- |
| **Docking & Multi-Window** | `DockManager` split tree, `TabStack`, presets (`default_unified`, `studio_2d`, `wide_viewport`, `profiling_rendering`), 5-way hovered-stack docking compass, `Ctrl+Space` collapsible Content Drawer (pin + click-outside auto-hide), `.zon` layout persistence, and programmatic `tearOffTab` API | Live multi-OS-window event/render loop (`pollEventsMulti`, drag-outside-window tear-off & floating window rendering in `sandbox_10_editor`), outer-edge root-split compass indicators (`.root_*` zones are currently programmatic) |
| **Commands & Palette** | `CommandHistory` (undo/redo, monotonic-timestamp drag coalescing, compound transactions, cursor dirty tracking), `CommandRegistry` (`.zon` keymaps), and fuzzy `Ctrl+P` Command Palette | — |
| **Scene Outliner** | Virtualized rows, ancestor-preserving search, drag-drop reparenting, undoable spawning, prefab badges | — |
| **Reflection Inspector** | Scalar/vector/quat (Euler-cached)/color/enum/`.asset_ref` drag-drop drawers, multi-object editing, custom drawers, prefab override highlight + inline Revert/Apply buttons, `.gmeta` Asset Meta inspector | `reflect_meta.category` grouping, per-property reset arrows, searchable `AssetHandle(T)` modal picker, viewport `Entity` eyedropper, `union`/`optional`/slice editors, live asset reimporter trigger behind `Apply & Reimport` |
| **Viewports & Gizmos** | Offscreen `RenderGraph` Scene & Game targets with HiDPI resize, camera modes/navigation, dedicated `editor.viewport_game` pass driven by scene `CameraComponent` (aspect presets, audio mute, perf HUD overlays), screen-size-invariant Translate/Rotate/Scale + 2D Rect (`T`) + snapping + component gizmo overlays | True `PbrRenderer` debug shader views (normals, metallic/roughness, CSM cascades, Clustered+ heatmap, 2D lighting overlays), Gizmo XY/XZ/YZ plane squares & rotation angle-sector fills |
| **Picking & Outline** | `editor_pick`, `editor_mask`, and `editor_outline` passes wired in `sandbox_10_editor`, `r32_uint` async readback with CPU ray-pick fallback | — |
| **PIE & Hot-Reload** | Isolated PIE (`Editing`/`Playing`/`Simulating`/`Paused`/`Step`/`Ejected`/`Stop`), cloned `pie_world` + `pie_prefabs` + physics/audio + isolated PIE undo history + UUID selection remap; `GameModuleHost` C-ABI `GamiqueGameVTable` with `TypeRegisterHost` trampoline, generation-tagged `TypeRegistry` cleanup, synchronous `zig build` + streamed Console diagnostics, shadow copy to `.gamique/hot/game_<gen>.*`, dynamic hot-state buffer | PIE isolated `InputMappingContext` switching & `GameModuleHost` gameplay tick dispatch inside `PieSession`; async `JobSystem` file-watcher auto-rebuild in `GameModuleHost` |
| **Asset Browser, Console & Profiler** | UUID database, type filter pills, wrapping grid, OS file drop handling, incremental 16×16 procedural `ThumbnailBaker`; Console (`LogRingSink`, filters, collapse, case-insensitive search, copy, command bar); Profiler (120-frame histogram, CPU zones, `AllocatorRegistry` budgets, `RenderGraph` DAG + aliasing stats) | Offscreen 128×128 GPU mesh/material thumbnail baking; Console regex search; zoom/pan spike-frame drill-down & safe transient texture copy preview in Profiler |
| **Document Editors & Export** | All 5 editors (`Prefab`, `Material` `.gmat` load/save, `Tilemap`, `Timeline` + linked `CurveEditor`, `UiCanvas`) wired to `CommandHistory` | Interactive 3D/2D/WYSIWYG live viewports inside Document Editors; real `gamique_cli` invocation from `ExportModalState` |

---

## 1. Design Philosophy & Industry Reference Synthesis

Gamique's Editor is designed to feel instantly familiar to developers coming from **Unreal Engine 5** and **Unity**, while leveraging Gamique's Zig compilation speed, unified 2D & 3D pipeline, and explicit performance telemetry:

| Source | UX & Architectural Strengths Adopted |
| :--- | :--- |
| **Unreal Engine 5** | `FTabManager`-style declarative docking (`Split`, `TabStack`, `DocumentArea`), native multi-OS-window tab tear-off, uncluttered dark visual hierarchy, collapsible bottom **Content Drawer** (`Ctrl+Space`), **Play-In-Editor (PIE) / Simulate / Eject** workflow, categorized **Details Panel** with reset-to-default arrows |
| **Unity Editor** | Left **Scene Hierarchy** + right **Component Inspector** pairing, explicit **Scene View** vs **Game View** document tabs with resolution/aspect presets, **Prefab Isolation Stage** with inline override bars and Revert/Apply menus, searchable `+ Add Component` popover, drag-and-drop asset slot wiring |
| **Gamique-Native** | First-class **2D / 3D / HD-2D** switching inside the same viewport, built-in **Tilemap & 2D Shadow-Occluder** painting, native **Profiler + `AllocatorRegistry` Budget + `RenderGraph` Aliasing Inspector**, < 1s cold startup, and zero-overhead static stripping in release game exports |

---

## 2. System Architecture Overview

```mermaid
flowchart TB
    subgraph Shell["Editor Shell (Multi-Window SDL3 + gamique_ui)"]
        DOCK["DockManager (Split Tree, TabStacks, Tear-Off OS Windows)"]
        CMDS["CommandRegistry & Keymap (Command Palette Ctrl+P)"]
        THEME["Editor Theme & Workspace Persistence (.zon)"]
    end

    subgraph Panels["Dockable Tool & Document Panels"]
        OUT["Scene Outliner (VirtualList + Drag Reparent)"]
        VP["Scene & Game Viewports (Offscreen RenderGraph + Gizmos + ID Pick)"]
        INSP["Reflection Inspector (Auto-UI + Multi-Edit + Prefab Overrides)"]
        AB["Asset Browser (UUID Registry + Async GPU Thumbnails)"]
        LOG["Console / Output Log (core.log Sink)"]
        PROF["Profiler, Allocator Budgets & RenderGraph DAG Inspector"]
        DOCS["Document Editors (Prefab, Material, Tilemap, Timeline, UI Canvas)"]
    end

    subgraph Core["Editor Core Services"]
        UNDO["CommandHistory (Transactional Undo/Redo + Drag Coalescing)"]
        SEL["SelectionManager (Entities, Assets, Sub-Objects)"]
        PIE["PIE Session Host (Cloned World + Isolated Physics/Audio)"]
        HOT["GameModuleHost (Zig DLL/SO Build, Unload, Rebind, Reload)"]
        EXP["Project & Export Pipeline (Cook + .gpak + Release Build)"]
    end

    Shell --> Panels
    Panels --> Core
    Core --> ENGINE["Gamique Runtime (reflect, scene, input, ui, rhi, render2d/3d, anim, particles, nav, assets, audio, physics)"]
```

### Strict Shipping Isolation
`gamique_editor` sits at **Layer 4** above `gamique_app`. Game code never imports `gamique_editor`; instead, game code registers components/systems via `gamique_reflect` and optional editor-only attribute metadata (`reflect_meta`). When running `gamique export`, `gamique_editor` is omitted entirely from the build graph.

---

## 3. Workspace Layout Blueprints

### 3.1 Default Unified / 3D Workspace Layout

```text
+=======================================================================================================+
| [G] File  Edit  Assets  Entity  View  Build  Help   |  MyGame - MainLevel.gscene *  | [Default v] -[]x|
+-------------------------------------------------------------------------------------------------------+
| [Select Q][Move W][Rot E][Scale R] | [Local v][Snap: 0.5] | [ > Play ][ || ][ >| ][ [] ] | [Reload]  |
+----------------------+-------------------------------------------------------+------------------------+
| SCENE OUTLINER       | [Scene (3D) x] [Game] [Hero.gprefab] [Mat_Metal]  [+] | INSPECTOR / DETAILS    |
| [Search...      ][+] |-------------------------------------------------------| [Player] [x] Active    |
| v World (MainLevel)  | [Persp v][Lit v][2D|3D][Grid][Gizmos]   [Cam: 1.0x v] | Tag: Player Layer: Def |
|   > DirectionalLight |                                                       |------------------------|
|   > MainCamera       |                                                       | v Transform3D    [o][:]|
|   v Player [Prefab]  |                      [ Y ]                            |   Pos  [X 0.0][Y 1.2]  |
|       WeaponSocket   |                        |     LIVE RENDERGRAPH         |        [Z -3.5]        |
|       CameraBoom     |                        +---[ X ]  VIEWPORT            |   Rot  [0.0][90.0][0.0]|
|   > Terrain_Chunk_0  |                       /           (Offscreen RHI      |   Scl  [1.0][1.0][1.0] |
|   > EnemySpawner     |                    [ Z ]           TextureHandle)     |------------------------|
|                      |                                                       | v MeshRenderer   [o][:]|
|                      |                                                       |   Mesh [Hero.glb    o] |
|                      |                                                       |   Mat  [Mat_Hero    o] |
|                      |                                                       |------------------------|
|                      |                                                       | v CharacterCtrl  [o][:]|
|                      |                                                       |   Speed  [====o--- 6.5]|
|                      |                                                       |   Jump   [==o----- 8.0]|
|                      |                                                       |------------------------|
|                      |                                                       |   [ + Add Component ]  |
+----------------------+-------------------------------------------------------+------------------------+
| [Asset Browser] [Console (0 Err, 2 Warn)] [Profiler & Memory] [RenderGraph]               [_ Pin / v] |
| Folders         | [Search assets... ] [All Types v] [Zoom ---o-]                                      |
| > assets/       | +--------+  +--------+  +--------+  +--------+  +--------+  +--------+              |
|   > scenes/     | | [mesh] |  | [mat]  |  | [tex]  |  | [pref] |  | [wav]  |  | [tile] |              |
|   > models/     | | Hero   |  | Metal  |  | Grass  |  | Enemy  |  | Foot   |  | Level1 |              |
|   > materials/  | +--------+  +--------+  +--------+  +--------+  +--------+  +--------+              |
+-----------------+-------------------------------------------------------------------------------------+
| [Content Drawer Ctrl+Space] | Selected: 1 Entity | Hot-Reload: Ready | 120 FPS (4.2ms CPU / 2.1ms GPU)|
+=======================================================================================================+
```

### 3.2 Built-In Workspace Presets
- **Default (Unified)**: Left Outliner (18%), Center Document Tab Well (60%, top 72%), Right Inspector (22%), Bottom Utility Dock (28%, Asset Browser / Console / Profiler / RenderGraph).
- **2D Studio**: Adds a **Tile Palette & Layer Stack** tab next to Outliner, switches Scene Viewport default to `2D Ortho` / `Pixel-Perfect` with pixel grid snapping and 2D Light/Shadow occluder overlays, and places the **Sprite / Timeline Editor** in the bottom dock.
- **Wide Viewport (UE5 Content Drawer Style)**: Collapses the bottom dock into a slide-up `Ctrl+Space` **Content Drawer** overlay so the Viewport + Outliner + Inspector occupy 100% of vertical height.
- **Profiling & Rendering**: Splits Center between Live Viewport and **Profiler Flame Graph + `AllocatorRegistry` Budgets + `RenderGraph` Pass DAG**.

### 3.3 Global Chrome Anatomy
1. **Custom Titlebar & Menu Bar (30px)**: Borderless window with `SDL_SetWindowHitTest` drag region, Menus (`File`, `Edit`, `Assets`, `Entity`, `View`, `Build`, `Help`), centered active project/scene title with `*` dirty indicator, Workspace Preset dropdown, and OS window controls.
2. **Global Action Toolbar (38px)**:
   - Left: Gizmo tools (`Q` Select, `W` Translate, `E` Rotate, `R` Scale, `T` 2D Rect), Coordinate Space (`Local`/`World`), Pivot (`Pivot`/`Center`), Grid/Angle/Scale Snapping toggles.
   - Center: Transport bar (**Play (PIE)**, **Simulate**, **Pause**, **Step 1 Fixed Tick**, **Eject**, **Stop**).
   - Right: Game Module **Recompile & Hot-Reload** button (with build status LED), **Shader Hot-Reload (`F5`)**, and **Command Palette (`Ctrl+P`)** launcher.
3. **Status Bar (24px)**: Collapsible Content Drawer button, active selection summary, background task progress bar (asset import, shader cross-compile, NavMesh bake), live CPU/GPU frame time, and quick log error/warning counter badges.

---

## 4. `DockManager` & Multi-OS-Window Architecture

Modeled directly after Unreal Engine's `FTabManager` and `FLayout`, implemented in flat pool-indexed Zig without OOP widget inheritance:

### Core Docking Data Model

```zig
pub const DockNodeId = core.Handle(struct {});
pub const TabId = core.Handle(struct {});

pub const TabRole = enum {
    panel,    // Tool panels (Outliner, Inspector, Console, Asset Browser)
    document, // Central editors (Scene, Game, Prefab, Material, Tilemap, UI Canvas)
};

pub const DockNode = union(enum) {
    split: struct {
        orientation: ui.Direction, // .row (left/right) or .column (top/bottom)
        ratio: f32,                // [0.05..0.95]
        first: DockNodeId,
        second: DockNodeId,
    },
    tab_stack: struct {
        role: TabRole,
        tabs: std.ArrayListUnmanaged(TabId),
        active_index: usize = 0,
        closable_tabs: bool = true,
    },
};

pub const TabSpawner = struct {
    type_id: []const u8,       // e.g., "editor.outliner", "editor.viewport.scene"
    display_name: []const u8,
    icon: ui.IconId,
    role: TabRole,
    singleton: bool = true,
    draw_fn: *const fn (ctx: *EditorContext, tab: *TabInstance, ui_ctx: *ui.UiContext) void,
};
```

### Docking Mechanics & Multi-Window Tear-Off
- **Interactive Docking Compass**: Dragging any tab displays a translucent 5-way compass over the hovered `tab_stack` (`Center` merges as a tab; `North`/`South`/`East`/`West` splits the node) plus 4 outer-edge root-split indicators.
- **Native Multi-OS-Window Tear-Off**: Dropping a tab outside any existing editor window spawns a native OS `platform.Window`, claims its swapchain on the shared `rhi.Device` (`device.claimWindow(&win)` from M0.7), creates a new `EditorWindowHost` owning that tab's `DockNodeId` root, and routes events via `SdlWindow.pollEventsMulti`. Dragging the last tab back into another window destroys the floating OS window automatically.
- **Slide-Up Drawer Mode**: Any `TabId` can be pinned to the status bar as a collapsible drawer (`Ctrl+Space`), rendering on `gamique_ui`'s `Floating` Z-layer and auto-hiding when focus leaves unless clicked `Pin`.
- **Layout Serialization**: The full `DockManager` forest (all windows, split ratios, active tabs, and open documents) serializes deterministically to `.gamique/editor_layout.zon` on close and layout switch.

---

## 5. Core Editor Services

### 5.1 Transactional Undo/Redo (`CommandHistory`)
All scene and asset mutations flow through a strict `Command` interface so Undo/Redo is guaranteed consistent:

```zig
pub const CommandVTable = struct {
    execute: *const fn (self: *anyopaque, editor: *EditorContext) anyerror!void,
    undo: *const fn (self: *anyopaque, editor: *EditorContext) anyerror!void,
    merge: ?*const fn (self: *anyopaque, newer: *const anyopaque) bool = null,
    deinit: *const fn (self: *anyopaque, gpa: std.mem.Allocator) void,
    label: *const fn (self: *const anyopaque) []const u8,
};
```

- **Continuous Drag Coalescing**: Interactive slider scrubs, color drags, and 3D gizmo drags tag commands with a `(merge_key, timestamp)`. While dragging across 100+ frames, `CommandHistory` coalesces updates into a single Undo entry storing `(initial_value, final_value)`.
- **Compound Transactions**: Multi-entity transform edits, paste operations, and prefab instantiations group sub-commands into an atomic `CompoundCommand`.
- **Dirty Tracking**: Tracks `saved_revision` vs `current_revision` to drive the titlebar `*` unsaved indicator and close confirmation prompts.

### 5.2 Reflection-Driven Inspector (`gamique_editor/inspector.zig`)
Inspired by Unity's `SerializedObject` + Unreal's Details Panel, powered directly by `gamique_reflect`:

- **Automatic Component UI**: Iterates every component attached to selected entities, looks up its `reflect.TypeInfo` in `TypeRegistry`, groups fields by `reflect_meta.category`, and renders widgets automatically via `PropertyDrawerRegistry`.
- **Built-In Property Drawers**:
  - `f32`/`i32`/`u32`: Scrubbable `DragFloat`/`DragInt` (or slider when `min`/`max` metadata is present).
  - `Vec2`/`Vec3`/`Vec4`: Color-coded axis pills (`X` red, `Y` green, `Z` blue, `W` amber) with proportional link toggle for scale.
  - `Quat`: Presented as intuitive Euler degrees `(Pitch, Yaw, Roll)` with cached drag Euler angles to prevent gimbal-flip pops during scrubbing.
  - `Color`: Linear/sRGB color swatch opening HSV wheel + hex + HDR intensity picker.
  - `AssetHandle(T)`: Thumbnail preview slot supporting Asset Browser drag-drop, click-to-ping, searchable asset picker modal filtered by `T`, and clear button.
  - `Entity`: Outliner drag-drop slot + viewport eyedropper picker.
  - `enum` / `union` / `optional` / slices: Searchable dropdowns, tagged-union variant switchers, optional enable checkboxes, and reorderable element lists.
- **Multi-Object Editing**: Intersects shared components across all selected entities; fields with differing values display a muted `— (Mixed)` state and write cleanly to every selected entity in a single `CompoundCommand` when edited.
- **Prefab Override UX**: Fields overriding their source `.gprefab` display a bold label + left accent bar; right-clicking offers **Revert Property to Prefab** or **Apply Property to Prefab**.
- **Custom Drawers**: Engine or game modules can register specialized drawers for any `TypeHash` (e.g., `CameraComponent` preview thumbnail, `LightComponent` Kelvin temperature swatch, `RigidBody` mass summary).

### 5.3 Selection & Command Palette
- **`SelectionManager`**: Manages primary + multi-selected entities, selected assets, and active sub-object modes (e.g., Tilemap brush vs Entity mode).
- **Command Palette (`Ctrl+P` / `Ctrl+Shift+P`)**: Fuzzy-searchable action launcher unifying Menu actions, Entity creation, Asset opening, Panel toggling, and Workspace switching—all backed by `CommandRegistry` with customizable `.zon` keybindings.

---

## 6. Viewports, Gizmos & Pixel-Exact Picking

### 6.1 Embedded Offscreen `RenderGraph` Viewports
Each visible Scene or Game Viewport owns an offscreen color target (`rgba8_srgb`, resized on layout change) produced by Gamique's full `RenderGraph` (`Render3D`/`PbrRenderer` → `PostProcessStack` → `Render2D` → `DebugDraw` → `GizmoPass`). The viewport panel passes that `rhi.TextureHandle` directly into a `gamique_ui` image box.

- **Viewport Overlay Toolbar**:
  - Camera mode: `Perspective` / `Top` / `Front` / `Right` / `2D Ortho` / `Pixel-Perfect` / `HD-2D`.
  - Shading & Debug Views: `Lit PBR`, `Unlit`, `Wireframe`, `Normals`, `Metallic/Roughness`, `Shadow Cascades (CSM)`, `Clustered+ Light Heatmap`, `2D Lighting & Shadow Polygons`.
  - Toggles: Infinite ground/pixel grid, Component icons (light/camera/audio billboards), Physics2D/3D colliders, NavMesh overlay, Selection Outline, Camera fly speed (`WASD + RMB` flycam, `Alt+LMB` orbit, `MMB` pan, `F` frame selection).
- **Game View Specifics**: Resolution & aspect-ratio simulator (`Free`, `16:9`, `16:10`, `21:9`, `1280x720`, `1920x1080`), audio mute toggle, and `PerfHud` overlay toggle.

### 6.2 2D & 3D Manipulation Gizmos (`gamique_editor/gizmos.zig`)
- **3D Transform Gizmos**: Screen-space constant-size handles (`scale = distance * tan(fov/2) * target_px / viewport_h`):
  - **Translate**: X/Y/Z axis arrows + XY/XZ/YZ plane squares + screen-space center handle.
  - **Rotate**: X/Y/Z shaded arc rings with live angle sector fill + outer screen-space roll ring.
  - **Scale**: X/Y/Z capped handles + center uniform cube.
- **2D Transform & Rect Gizmos**: Bounding-box corner/edge scale handles, rotation nub, pivot handle, and `UiCanvas` anchor pins.
- **Component Gizmos**: Interactive drag handles for Point/Spot light radius & cone angles, Box/Sphere/Capsule collider extents, Camera frustum planes, 2D shadow-occluder polygon vertices, and Audio min/max attenuation spheres.
- **Snapping**: Hold `Ctrl` (or toggle toolbar snap) for grid increment, angle increment (`15°`), scale increment, or surface vertex/raycast snapping.

### 6.3 GPU Entity-ID Picking & Selection Outlines
1. **Pixel-Exact Picking (`shaders/src/editor_pick.vert/frag.hlsl`)**:
   - Triggered on viewport LMB click or marquee release (never wastes GPU time on idle frames).
   - Renders scene 3D meshes and 2D sprites into an `r32_uint` offscreen texture outputting `entity.index + 1` (0 = empty sky).
   - Downloads the 1×1 pixel (or marquee sub-rect) via M0.7's `CopyPass.downloadTexture` and maps hit indices cleanly to `SelectionManager` (`Shift` add, `Ctrl` toggle).
2. **Selection Silhouette Outline**:
   - Renders selected entity geometry into an `r8_unorm` mask texture and runs a lightweight fullscreen outline composite pass in `RenderGraph`, drawing crisp anti-aliased orange (primary) and cyan (secondary/child) silhouettes even when occluded.

---

## 7. Play-In-Editor (PIE) & Native Zig Hot-Reload (`GameModuleHost`)

### 7.1 Isolated PIE Session Lifecycle

```mermaid
stateDiagram-v2
    [*] --> Editing
    Editing --> Playing : "Play (Clone World + Spawn Physics/Audio)"
    Editing --> Simulating : "Simulate (Physics/Systems, Free Editor Cam)"
    Playing --> Paused : "Pause"
    Paused --> Playing : "Resume"
    Paused --> Paused : "Step (1 Fixed Tick)"
    Playing --> Ejected : "Eject (Keep Game Running, Free Editor Cam)"
    Ejected --> Playing : "Possess"
    Playing --> Editing : "Stop (Destroy PIE World, Restore Editor State)"
    Simulating --> Editing : "Stop"
    Paused --> Editing : "Stop"
    Ejected --> Editing : "Stop"
```

- Entering **Play** deep-clones the Editor's `ecs.World` via `gamique_reflect` + `gamique_scene` into an isolated `pie_world` with fresh `Physics2D`/`Physics3D`, `AudioEngine`, and `InputMappingContext` state.
- Any runtime spawns, destroyed enemies, moved physics bodies, or inspector tweaks during Play affect ONLY `pie_world`—clicking **Stop** tears down `pie_world` and instantaneously restores the untouched author-time scene with zero state contamination.

### 7.2 Native Zig Game Module Hot-Reload (`GameModuleHost`)
To deliver Unreal-like native speed without C++ compile latency or scripting-language overhead, user game projects compile into a thin hot-reloadable shared library during development and link **statically** for shipping exports:

```zig
/// C-ABI entry table exported by user game modules when built with `-Dhot-reload=true`.
pub const GamiqueGameVTable = extern struct {
    abi_version: u32,
    register_types: *const fn (host: *TypeRegisterHost) callconv(.c) void,
    init_game: *const fn (ctx: *EngineServices) callconv(.c) ?*anyopaque,
    update: *const fn (state: *anyopaque, ctx: *EngineServices, dt: f32) callconv(.c) void,
    fixed_update: *const fn (state: *anyopaque, ctx: *EngineServices, fixed_dt: f32) callconv(.c) void,
    serialize_hot_state: *const fn (state: *anyopaque, out_buf: *HotStateBuffer) callconv(.c) bool,
    deserialize_hot_state: *const fn (state: *anyopaque, in_ptr: [*]const u8, in_len: usize) callconv(.c) bool,
    deinit_game: *const fn (state: *anyopaque, ctx: *EngineServices) callconv(.c) void,
};
```

**Hot-Reload Sequence**:
1. User edits `.zig` gameplay code and presses **Reload** (or file watcher detects save).
2. `GameModuleHost` spawns `zig build game-module` asynchronously via `JobSystem`, streaming compiler diagnostics directly into the Editor **Console** panel (clickable file:line errors).
3. On success, copies `libgame.{dll,so,dylib}` to `.gamique/hot/game_<gen>.{dll,so,dylib}` (preventing OS file locking on Windows).
4. If PIE is running, calls `serialize_hot_state` + `deinit_game`, unloads the old library, opens the new library, verifies `abi_version`, refreshes `TypeRegistry` component/system descriptors, and calls `init_game` + `deserialize_hot_state`.

---

## 8. Asset Browser, Console & Built-In Profiling Panels

### Asset Browser (`gamique_editor/asset_browser.zig`)
- Backed by M0.9's persistent `AssetUuid` database + `.gmeta` sidecars: renaming or moving files inside the Asset Browser updates paths cleanly while keeping every `.gscene` and `.gprefab` reference intact.
- **Async GPU Thumbnail Baker**: Low-priority `JobSystem` + offscreen 128×128 thumbnail pass renders live previews for `.glb`/`.gltf` meshes, PBR materials, textures, sprites, and `.gprefab`s into a cached thumbnail atlas.
- Supports OS file drag-drop import (`DropEvent`), type filter pills (`Scene`, `Prefab`, `Mesh`, `Material`, `Texture`, `Audio`, `Tilemap`, `Font`), and selecting an asset displays its `.gmeta` importer settings right in the **Inspector** with an `Apply & Reimport` button.

### Console / Output Log (`gamique_editor/console.zig`)
- Hooks directly into `gamique_core.log` ring sink with zero-alloc severity filtering (`Debug`, `Info`, `Warn`, `Error`), duplicate message collapsing (`×42`), search regex, copy-to-clipboard, and an interactive debug command input bar (e.g., `r.wireframe 1`, `stats.reset`, `scene.open main`).

### Profiler, Memory Budgets & `RenderGraph` Inspector (`gamique_editor/profiler_panel.zig`)
Elevates Milestone `0.6`'s `PerfHud` into a full docked engineering suite:
- **Frame Timeline**: Interactive zoom/pan 120-frame bar graph (`p95`/`p99`/`1% low`) clicking any spike frame to inspect its per-zone CPU breakdown (`core.Profiler`) and `JobSystem` worker utilization.
- **Allocator Budgets**: Live `core.AllocatorRegistry` table showing live bytes, peak bytes, allocation counts, and red/amber budget threshold bars per subsystem (`rhi`, `render2d`, `render3d`, `ecs`, `ui`, `editor`, `game`).
- **RenderGraph Visualizer**: Displays the compiled pass DAG order, transient texture lifetimes `[first_use..last_use]`, physical texture aliasing savings (`AliasingStats`), and clickable live texture inspection of intermediate targets (HDR buffer, Bloom mips, Shadow CSM cascades, Pick ID buffer).

---

## 9. Built-In Document Editors

Opened as central **Document Tabs** (double-clicking an asset in the Asset Browser):

| Document Editor | Asset Type | Key Capabilities |
| :--- | :--- | :--- |
| **Prefab Isolation Editor** | `.gprefab` | Isolated preview world, child hierarchy editing, auto-save/propagate toggle, root override rules |
| **Material Editor** | `.gmat` | Live PBR preview viewport (Sphere/Cube/Plane/Custom mesh + IBL env switcher), reflected metallic/roughness/normal/emissive slots, live shader hot-reload |
| **2D Tilemap & Tileset Painter** | `.gtilemap` | Tile palette from `TextureAtlas`, brush/rect/flood-fill/eraser, multi-layer visibility/parallax, 2D collision & shadow-occluder polygon painting |
| **Animation & Curve Editor** | `.ganim` | Dope sheet & cubic Bezier F-curve editor for 2D sprite clips, 3D skeletal notify events, and generic reflected property timelines |
| **UI Canvas Visual Editor** | `.gui` | WYSIWYG authoring for in-game `gamique_ui` screens with anchor presets, responsive aspect-ratio preview, live theme switching, and Gamepad focus order visualization |

---

## 10. Module Layout & Headless Verification Plan

```text
modules/editor/src/
├── root.zig               # Editor entry point, EditorContext & main loop host
├── dock.zig               # DockManager split tree, TabSpawner, compass, multi-window, .zon persistence
├── commands.zig           # CommandHistory (Undo/Redo + coalescing) & CommandRegistry / Keymap
├── selection.zig          # SelectionManager (entities, assets, sub-objects)
├── gizmos.zig             # 2D/3D Transform & Component gizmos + raycast/snap math
├── picking.zig            # GPU r32_uint ID picking pass + silhouette outline pass
├── pie.zig                # PIE world cloning, Simulate/Pause/Step/Eject lifecycle
├── game_host.zig          # Native Zig GameModuleHost (build, copy, load/unload, rebind)
├── exporter.zig           # Project settings & Export modal driving gamique_cli cooker/builder
├── panels/
│   ├── outliner.zig       # Virtualized Scene Outliner + drag-drop reparenting
│   ├── viewport.zig       # Scene & Game Viewports + debug modes + camera controller
│   ├── inspector.zig      # Reflection-driven Inspector + built-in Property Drawers
│   ├── asset_browser.zig  # UUID Asset Browser + async GPU thumbnail baker
│   ├── console.zig        # core.log viewer + command bar
│   └── profiler.zig       # Frame timeline, AllocatorRegistry budgets, RenderGraph DAG inspector
└── docs/
    ├── prefab_editor.zig
    ├── material_editor.zig
    ├── tilemap_editor.zig
    ├── timeline_editor.zig
    └── ui_canvas_editor.zig
```

### Automated Verification Strategy
- **Headless Editor Tests (`zig build test` on `NullDevice` + `MockWindow`)**:
  - `DockManager`: split, merge, tab close, tear-off window lifecycle, and `.zon` round-trip serialization.
  - `CommandHistory`: execute/undo/redo invariants, drag coalescing, compound transactions, and dirty-state tracking.
  - `Inspector`: automated reflection field round-trip across structs, enums, `Vec3`/`Quat`, multi-object mixed values, and prefab override revert/apply.
  - `PIE`: world clone isolation proving mutations during Play leave the author-time world byte-identical after Stop.
  - `Gizmos`: ray-axis and ray-plane drag math + grid/angle snapping unit tests.
  - Zero-leak `TrackingAllocator` assertions across editor startup, scene load, PIE cycle, and shutdown.
