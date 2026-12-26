# Gamique UI Framework Architecture (`gamique_ui`)

> **Status**: Implemented (Milestone `0.8.0`)  
> **Dependencies**: `gamique_core`, `gamique_math`, `gamique_platform`, `gamique_rhi`, `gamique_render2d`

---

## 1. Goals & Design Principles

`gamique_ui` is Gamique's ground-up, pure-Zig UI framework powering **both** in-game interfaces (HUDs, menus, inventories, dialog, world-space diegetic UI) and the **Gamique Engine Editor** (`gamique_editor`).

It adheres to Gamique's core engineering invariants:

1. **Unified Runtime + Editor Core**: One layout solver, one input/focus router, one GPU batching pipeline, and one theme engine serve both shipped games and desktop editor tooling—mirroring Unreal (Slate → UMG) and Unity (UI Toolkit), while keeping editor-only docking/gizmos strictly isolated in Layer 4 (`gamique_editor`).
2. **Zero Steady-State Heap Churn**: Per-frame layout trees live inside `core.FrameArena`; persistent interaction state lives in a compact generational/hash-indexed `RetainedStore` backed by a budgeted `TrackingAllocator`.
3. **High Visual Fidelity in Minimal Draw Calls**: Crisp DPI-independent rounded boxes, inner/outer borders, soft analytical shadows, gradients, 9-slice images, anti-aliased Bezier curves, MSDF/HiDPI text, and live offscreen 2D/3D `rhi.TextureHandle` viewports batch cleanly into a single `RenderGraph` pass.
4. **Headless Deterministic Testability**: Every layout pass, hit-test, scroll clamp, text-editing shortcut, and gamepad focus move executes headlessly on `NullDevice` + `MockWindow` inside `zig build test`.

---

## 2. Industry Reference Synthesis

| Reference | Patterns Adopted | Pitfalls Avoided |
| :--- | :--- | :--- |
| **Unreal Slate** | High-density editor UX, explicit Z-layer/hit-test rigor, granular dirty-panel paint invalidation, multi-OS-window support | Heavy C++ OOP class hierarchies (`SWidget` vtables), macro DSL boilerplate, high per-widget allocation cost |
| **Unity UI Toolkit** | Flexbox layout model, centralized theme/design tokens, reflection-bound inspector fields, unified runtime + editor styling | DOM/XML/CSS runtime parsing overhead, GC churn, dual-source-of-truth retained tree sync bugs |
| **Clay & Ryan Fleury UI** | Flat arena-allocated `Box` tree, linear 4-pass Flexbox solver, renderer-agnostic draw command stream, procedural API with `UiId` state table | Lack of persistent rich text/IME state, virtualized list stability, and optional static-panel draw caching |

---

## 3. Paradigm: Hybrid Immediate-Declarative + Retained State

`gamique_ui` deliberately separates **ephemeral UI structure** from **persistent widget state**:

```mermaid
flowchart TD
    IN["1. Platform Input (Mouse, Keys, UTF-8/IME, Gamepad, Drop)"] --> HIT["2. Hit-Test & Focus Routing (Prev Frame Clipped Rects + Z-Layers)"]
    HIT --> BUILD["3. Declarative Box Tree Build (FrameArena Flat Array + UiId Stack)"]
    BUILD --> LAYOUT["4. 4-Stage Flexbox + Constraint Solver (Fit-W -> Grow/Wrap -> Fit-H -> Place/Scroll)"]
    LAYOUT --> EMIT["5. Draw Command Emission (Dirty-Cache Check + Scissor Stack)"]
    EMIT --> GPU["6. Unified GPU Pass (SDF Rects + Text + Curves + Embedded Textures)"]
    LAYOUT -.->|"Persist Layout Rects & Z-Order"| HIT
```

### Ephemeral Per-Frame `UiBox` Tree (`FrameArena`)
- Every container, label, button, icon, or embedded viewport is a single uniform `UiBox` node stored contiguously in a frame-arena array (`boxes: []UiBox`, referenced by `u32` index `BoxIdx`).
- Tree links (`parent`, `first_child`, `last_child`, `next_sibling`, `prev_sibling`) are flat `u32` indices (`null_box = maxInt(u32)`), giving cache-friendly non-recursive traversals and zero per-widget heap allocations.
- Because the tree is declared procedurally from live engine/ECS state each frame, the UI can never drift out of sync with game or scene data.

### Persistent `RetainedStore` (Keyed by 64-Bit `UiId`)
- Widgets with cross-frame state look up or lazily initialize a compact `RetainedState` entry keyed by `UiId`:
  - **Focus & Capture**: active keyboard/gamepad focus ID, mouse press/drag capture ID, double-click timer/position.
  - **Scroll & Virtualization**: current scroll `(x, y)`, smooth target scroll velocity, visible row window for `VirtualList` (enabling 100,000+ row outliners at O(visible) cost).
  - **Text Editing**: UTF-8 edit buffer, byte cursor/anchor selection, preferred horizontal caret column, blink timer, IME preedit range, and local text undo stack.
  - **Visual & Layout Persistence**: collapsed/expanded toggle, splitter ratio, hover/active smooth animation `t` (`[0..1]`), and previous frame's clipped hit-test rect.
  - **Dirty Paint Cache (Optional per Panel)**: Containers marked `cache_draw_commands` hash their inputs/bounds/theme version; if unchanged, `gamique_ui` replays the cached GPU instance slice without re-measuring or re-tessellating static inspector/outliner panels.
- Entries not touched for `N` frames (e.g., 4 frames) are reclaimed automatically, guaranteeing bounded memory usage.

---

## 4. Core Data Structures & Declarative Zig API

### Hierarchical Identity (`UiId`)
To prevent ID collisions across loops and reusable components, `UiContext` maintains an FNV-1a 64-bit seed stack:

```zig
pub const UiId = enum(u64) {
    none = 0,
    _,

    pub fn hash(seed: UiId, label: []const u8) UiId {
        var h: u64 = if (seed == .none) 0xcbf29ce484222325 else @intFromEnum(seed);
        for (label) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
        return if (h == 0) @enumFromInt(1) else @enumFromInt(h);
    }

    pub fn hashIndex(seed: UiId, index: u64) UiId {
        const bytes = std.mem.asBytes(&index);
        return hash(seed, bytes);
    }
};
```

Labels support Dear ImGui-style `##` disambiguation (`"Delete##entity_42"` renders `"Delete"` while hashing the full string).

### Core Box, Layout & Paint Descriptors

```zig
pub const Edges = struct {
    top: f32 = 0.0,
    right: f32 = 0.0,
    bottom: f32 = 0.0,
    left: f32 = 0.0,

    pub fn all(v: f32) Edges {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }
    pub fn xy(x: f32, y: f32) Edges {
        return .{ .top = y, .right = x, .bottom = y, .left = x };
    }
};

pub const SizeSpec = union(enum) {
    fixed: f32,
    percent: f32,
    fit_content: struct { min: f32 = 0.0, max: f32 = std.math.inf(f32) },
    grow: struct { weight: f32 = 1.0, min: f32 = 0.0, max: f32 = std.math.inf(f32) },
};

pub const Direction = enum(u2) { row, column };
pub const AlignMain = enum(u2) { start, center, end, space_between };
pub const AlignCross = enum(u2) { start, center, end, stretch };
pub const Overflow = enum(u2) { visible, clip, scroll };
pub const PositionMode = enum(u2) { flow, absolute_parent, overlay_root };

pub const LayoutStyle = struct {
    direction: Direction = .column,
    width: SizeSpec = .{ .fit_content = .{} },
    height: SizeSpec = .{ .fit_content = .{} },
    padding: Edges = .{},
    margin: Edges = .{},
    gap: f32 = 0.0,
    main_align: AlignMain = .start,
    cross_align: AlignCross = .stretch,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    position_mode: PositionMode = .flow,
    offset: math.Vec2 = math.Vec2.zero,
    anchor: math.Vec2 = math.Vec2.zero,
    pivot: math.Vec2 = math.Vec2.zero,
    z_layer: i16 = 0, // Base=0, Floating=100, Popup=200, Modal=300, Tooltip=400
};

pub const PaintStyle = struct {
    bg_color: math.Color = math.Color.transparent,
    bg_color_end: ?math.Color = null,
    gradient_angle_rad: f32 = 0.0,
    border_color: math.Color = math.Color.transparent,
    border_width: f32 = 0.0,
    corner_radius: [4]f32 = .{ 0, 0, 0, 0 }, // TL, TR, BR, BL
    shadow_color: math.Color = math.Color.transparent,
    shadow_blur: f32 = 0.0,
    shadow_spread: f32 = 0.0,
    shadow_offset: math.Vec2 = math.Vec2.zero,
    texture: rhi.TextureHandle = .invalid,
    texture_size: math.Vec2 = math.Vec2.zero,
    uv_rect: [4]f32 = .{ 0, 0, 1, 1 },
    nine_slice: ?Edges = null,
    nearest_sampler: bool = false,
    opacity: f32 = 1.0,
};

pub const UiFlags = packed struct(u32) {
    clickable: bool = false,
    draggable: bool = false,
    focusable: bool = false,
    scrollable_x: bool = false,
    scrollable_y: bool = false,
    clip_children: bool = false,
    drop_target: bool = false,
    disabled: bool = false,
    draw_background: bool = false,
    draw_border: bool = false,
    draw_text: bool = false,
    draw_texture: bool = false,
    draw_icon: bool = false,
    cache_draw_commands: bool = false,
    pass_through: bool = false,
    is_popup: bool = false,
    is_modal: bool = false,
    _pad: u15 = 0,
};

pub const Interaction = struct {
    id: UiId = .none,
    hovered: bool = false,
    pressed: bool = false,
    clicked: bool = false,
    double_clicked: bool = false,
    triple_clicked: bool = false,
    right_clicked: bool = false,
    dragging: bool = false,
    drag_delta: math.Vec2 = math.Vec2.zero,
    focused: bool = false,
    focus_activated: bool = false,
    changed: bool = false,
    rect: math.Rect = .{},
};
```

### Ergonomic Scoped Builder Usage

```zig
if (ui.beginPanel("inspector_header", .{
    .direction = .row,
    .width = .{ .grow = .{} },
    .padding = Edges.xy(10, 6),
    .gap = 8,
    .cross_align = .center,
})) {
    defer ui.endPanel();
    ui.label("Transform3D", .{ .variant = .heading });
    ui.spacer();
    if (ui.iconButton("reset_tx", .undo, "Reset Transform").clicked) {
        try editor.resetTransform(selected);
    }
}
```

---

## 5. 4-Stage Linear Flexbox & Constraint Layout Solver

Inspired by Clay's linear multi-pass algorithm, layout runs in **O(N)** time (plus bounded water-filling iterations for clamped `grow` children) without deep recursion:

1. **Topological Order Build**: Record a flat BFS/DFS index order while constructing `UiBox` nodes so bottom-up passes simply iterate in reverse.
2. **Pass 1 — Fit Widths (Bottom-Up Post-Order)**:
   - Leaves resolve `fixed`, text single-line unclipped width, or texture natural width.
   - `.row` containers sum child widths + `(n - 1) * gap + padding.left + padding.right`.
   - `.column` containers take `max(child.width) + padding.left + padding.right`.
   - Clamp each box to `[min, max]`.
3. **Pass 2 — Grow/Percent Widths & Text Wrapping (Top-Down Pre-Order)**:
   - Resolve `.percent` widths against parent inner width.
   - Distribute remaining positive/negative space among `.grow` children proportionally by `weight`, clamping any child that hits `min`/`max` and re-distributing remaining slack (water-filling loop).
   - Wrap multi-line text boxes against their finalized inner width each frame via `FontSystem.wrapText` into `frame_arena` to produce exact line breaks and wrapped height (panel-level `cache_draw_commands` skips re-tessellation on static panels; per-string wrap caching is planned).
4. **Pass 3 — Fit Heights (Bottom-Up Post-Order)**:
   - Compute intrinsic heights using finalized wrapped text heights and aspect ratios.
   - `.column` sums child heights + gaps + padding; `.row` takes max child height + padding.
5. **Pass 4 — Grow/Percent Heights, Positioning & Scissor Clipping (Top-Down Pre-Order)**:
   - Distribute vertical `.grow`/`.percent` space identically to Pass 2.
   - Compute final logical `(x, y, w, h)` applying `main_align`, `cross_align`, scroll offsets (clamped to `[0, max(0, content - viewport)]`), and `.absolute_parent`/`.overlay_root` anchor + pivot transforms (for game HUDs, tooltips, popups, and dropdowns).
   - Intersect every box's clip rect with its parent's clip rect when `clip_children` or `overflow != .visible` is set.
   - Convert logical coordinates to physical pixels via `window.pixelScaleX()/Y()` (snapped to pixel boundaries for 1px crisp borders).

---

## 6. Input Routing, Focus, IME & Gamepad Navigation

### Hit-Testing & Z-Layer Stack
- Hit-testing queries the **previous frame's finalized clipped rects** sorted descending by `(z_layer, tree_post_order)` so overlays, popups, modals, and tooltips naturally block input from panels underneath.
- Active pointer capture (`active_id`) locks mouse motion and drag deltas onto the captured widget (e.g., slider, numeric scrubber, splitter bar, viewport orbit) even when the cursor leaves its rect.
- Clicking outside an open popup (`flags.is_popup`, typically `z_layer >= 200`) dismisses it cleanly unless it is a blocking modal (`flags.is_modal`, typically `z_layer == 300`).

### Text Input, Clipboard & OS Cursors (Platform Contract from M0.7)
- When a `TextInput` box gains focus, `UiContext` automatically calls `platform.startTextInput(rect)` (positioning OS IME candidate windows accurately on Windows/macOS/Linux for CJK and accented text).
- Supports standard desktop editing ergonomics: word-jump (`Ctrl+Left/Right`), selection (`Shift+Arrows`, double-click word, triple-click line, `Ctrl+A`), clipboard (`Ctrl+C/X/V`), and per-field undo (`Ctrl+Z`).
- Each hovered/active widget requests a semantic `CursorShape` (`default`, `pointer`, `text_ibeam`, `resize_ew`, `resize_ns`, `resize_nwse`, `resize_nesw`, `crosshair`, `move`, `not_allowed`); `UiContext` reconciles the highest-priority request once per frame to avoid OS cursor flicker.

### Drag-and-Drop Payload System
- Type-tagged transient payload (`DragDropPayload { tag: []const u8, bytes: []const u8, preview_label: []const u8 }`) rendered on the `Tooltip` Z-layer while dragging.
- Powers Outliner entity reparenting, Asset Browser → Inspector/Viewport dropping, Dock Tab tearing/docking, and in-game inventory slot dragging.
- External OS file drops (`DropEvent` from SDL3) translate transparently into a `"os.file_path"` drag payload.

### Gamepad & Keyboard Focus Graph (In-Game & Accessibility)
- Every widget with `flags.focusable = true` participates in:
  - **Linear Tab Order** (`Tab` / `Shift+Tab`, scoped within active modal or panel).
  - **2D Spatial Directional Navigation** (`D-Pad` / `Left Stick` / `Arrow Keys`): computes candidate score combining directional alignment and center-to-center distance within the active focus scope, rendering a theme-configured animated focus ring.

---

## 7. Unified GPU Rendering Pipeline

All UI primitives render inside a single `RenderGraph` graphics pass (`pass.ui`) adhering to Gamique's AOT HLSL + `SDL_shadercross` register convention (`space1` vertex uniforms, `space2` fragment textures/samplers, `space3` fragment uniforms).

### 7.1 Uber SDF Quad Pipeline (`shaders/src/ui_rect.vert.hlsl`, `ui_rect.frag.hlsl`)

Each UI quad/panel/button/border/shadow/image emits a single instanced payload (144 bytes, 16-byte aligned):

```zig
pub const UiRectInstance = extern struct {
    pos_size: [4]f32,          // physical x, y, w, h
    uv_rect: [4]f32,           // u0, v0, u1, v1 (or 9-slice source rect)
    clip_rect: [4]f32,         // analytic clip x0, y0, x1, y1
    color_top: math.Color,     // linear RGBA
    color_bot: math.Color,     // gradient end color
    border_color: math.Color,  // border or shadow tint
    corner_radii: [4]f32,      // TL, TR, BR, BL in physical px
    params: [4]f32,            // border_width, shadow_blur, mode_flags, opacity
    grad_params: [4]f32,       // cos_angle, sin_angle, shadow_spread, reserved
};
```

- **Analytical Rounded Box SDF**: Evaluates `sdRoundedBox` per fragment with `fwidth`-calibrated 1px anti-aliasing—crisp corners at any zoom/DPI with 2 triangles per widget.
- **Shadow Mode**: Same shader evaluates an analytical rounded-box error-function shadow approximation (`shadow_blur > 0`) behind panels, dropdowns, and floating modals.
- **Texture & Viewport Embed Mode**: Samples `albedo_tex : register(t0, space2)` inside the rounded SDF mask, supporting regular icons, 9-slice buttons, and live offscreen `RenderGraph` textures (Scene Viewport, Game Viewport, Material Preview, Minimap) with zero extra passes.

### 7.2 Text Pipeline (`gamique_ui/font.zig`)
- **Dual-Mode Font Engine**:
  - **HiDPI Dynamic Raster Atlas (Editor & Crisp Small UI Text)**: Rasterizes TTF/OTF glyphs at exact `font_size * pixel_density` into an `r8_unorm` dynamic shelf-packed atlas; on shelf overflow it clears the atlas and increments `eviction_count` to trigger automatic re-emission and paint-cache invalidation (per-glyph LRU eviction is planned), delivering razor-sharp 11px–16px editor labels, monospace console logs, and vector icon fonts (Phosphor/Lucide).
  - **MSDF Font Integration (Scalable Game UI & Zero-Asset Fallback)**: Reuses Gamique's existing `render2d.MsdfFont` + `msdf_text.vert/frag.hlsl` for resolution-independent game titles, outlines, drop shadows, and zero-asset headless/fallback rendering. MSDF runs emit `DrawCmdKind.msdf` commands interleaved by Z-layer with scissor rects in `UiRenderer.render`.
- Supports UTF-8 decoding, kerning tables, font fallback chains (Body → Symbols/Icons → Monospace), and per-glyph baseline metrics.

### 7.3 Anti-Aliased Vector Curves (`shaders/src/ui_curve.vert.hlsl`, `ui_curve.frag.hlsl`)
- Instanced screen-space expanded polyline segments and cubic Bezier curves with SDF edge anti-aliasing and optional dashed/gradient fill—powering Profiler frame/flame graphs, Animation Curve Editors, Audio Waveforms, and post-`0.1.0` Node Graph wires.

### 7.4 Scissor & Draw-Call Batching
- Draw commands sort stably by `(z_layer, submission_order)` and merge consecutive instances sharing `(pipeline, texture, scissor_rect)`.
- `CachedDrawSlice` invalidates on `hash`, `theme_version`, `atlas_eviction_count`, `scale_x/y`, `rect_bounds`, and `clip_rect`.
- Hardware `RenderPass.setScissor` handles rectangular panel/scroll clipping while `clip_rect` + SDF handles rounded-container masking.
- Typical full Editor frame budget: **10–25 draw calls**, **< 0.5 ms CPU layout + emit**, **zero steady-state heap allocations**.

---

## 8. Theme Tokens, Widgets & In-Game `UiCanvas`

### Theme Design Tokens (`gamique_ui/theme.zig`)
Centralized, hot-swappable token struct:
- **Surfaces**: `bg_canvas`, `bg_panel`, `bg_elevated`, `bg_input`, `bg_hover`, `bg_active`, `bg_selected`.
- **Accents & Semantics**: `accent`, `accent_hover`, `accent_muted`, `danger`, `warning`, `success`, `info`, `axis_x` (red), `axis_y` (green), `axis_z` (blue).
- **Typography & Metrics**: `font_body`, `font_mono`, `font_icon`, `text_primary`, `text_secondary`, `text_disabled`, `row_height`, `panel_padding`, `corner_sm/md/lg`, `border_width`.
- Built-in presets: **Gamique Obsidian (Default Dark)**, **Slate Light**, and **High-Contrast**.

### Tier-1 Shared Widget Library (`gamique_ui/widgets/`)
| Category | Widgets |
| :--- | :--- |
| **Basic** | `Label`, `Badge`, `Separator`, `Image`, `ProgressBar`, `Spinner`, `Tooltip` |
| **Buttons & Toggles** | `Button`, `IconButton`, `ToggleButton`, `Checkbox`, `RadioGroup`, `SegmentedControl` |
| **Numeric & Value** | `SliderFloat/Int`, `DragFloat/Int` (infinite relative-mouse scrub + `Shift` precision + click-to-type), `Vec2/3/4Input`, `ColorSwatch`, `ColorPicker` (SV square + Hue/Alpha sliders + hex readout) |
| **Text & Selection** | `TextInput` (single/multiline, IME, undo), `SearchBox`, `Dropdown`/`Combo`, `PopupMenu`, `MenuBar`, `ContextMenu` |
| **Containers & Data** | `ScrollArea`, `VirtualList`, `TreeView`, `Table`/`DataGrid` (resizable sortable columns), `CollapsingHeader`, `TabBar`, `Splitter`, `Modal` |
| **Visualization** | `PlotLines`, `Histogram`, `CurveEditor` (cubic Bezier handles), `GradientEditor` |

### Tier-2 In-Game `UiCanvas` (`gamique_ui/canvas.zig`)
- Integrates into Layer-3 `gamique_app` and `gamique_scene`:
  - **Scaling Modes**: `constant_pixel`, `scale_with_screen_size(ref_w, ref_h, match_axis)`, `pixel_perfect_integer`.
  - **Safe Area Insets**: Margin helpers for ultrawide / TV overscan / future mobile notches.
  - **World-Space Diegetic UI**: Projects a `UiCanvas` onto a 3D quad via `Camera3D` (health bars, in-world terminals) with ray-plane pointer hit-testing.
  - **Input Consuming**: Returns `wants_pointer` / `wants_keyboard` / `wants_gamepad` so gameplay `InputMappingContext` cleanly yields when a game menu or pause screen is open.

---

## 9. Module Structure & Testing Plan

```text
modules/ui/src/
├── root.zig             # Public facade & re-exports
├── id.zig               # UiId FNV-1a hashing & scope stack
├── style.zig            # LayoutStyle, PaintStyle, SizeSpec, Edges, UiFlags
├── theme.zig            # Design tokens & built-in themes
├── context.zig          # UiContext frame lifecycle, box builder, retained store
├── layout.zig           # 4-stage linear Flexbox & constraint solver
├── input.zig            # Hit-testing, Z-layer routing, focus graph, drag-drop, cursor
├── text_edit.zig        # UTF-8 gap/edit buffer, selection, clipboard, IME, local undo
├── font.zig             # Dynamic HiDPI TTF/OTF glyph atlas + MsdfFont bridge
├── renderer.zig         # DrawList batching, dirty cache, RHI SDF/Text/Curve passes
├── canvas.zig           # In-game UiCanvas (scaling modes, safe areas, 3D diegetic)
└── widgets/             # Tier-1 standard widget library
```

### Automated Verification Strategy
- **Headless Unit Tests (`zig build test`)**:
  - Flexbox layout math (grow water-filling, min/max clamping, nested row/col wrapping, scroll clamping, anchor/pivot placement).
  - Hit-testing Z-order priority (modal blocking, popup dismissal, clipped scroll-child rejection).
  - Text editing state machine (UTF-8 multi-byte cursor movement, selection deletion, word jump, undo/redo).
  - Gamepad 2D directional focus navigation across grids and irregular layouts.
  - Zero-leak `TrackingAllocator` and zero-steady-state-allocation assertions across 100 simulated frames on `NullDevice` + `MockWindow`.
- **Live Sandbox (`examples/sandbox_08_ui/`)**: Interactive widget gallery, DPI scale toggle, theme hot-swap, 100,000-row `VirtualList` benchmark, and embedded live 3D viewport preview.
