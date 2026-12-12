# Gamique Codebase Audit Report

- **Project**: Gamique (`0.0.3-dev`, Milestone 0.3)
- **Toolchain**: Zig `0.17.1` / SDL3 `3.4.22` (vendored headers under `third_party/SDL3-3.4.22`)
- **Audit Scope**: 100% of repository source files (`modules/*`, `src/gamique.zig`, `shaders/*`, `tools/shader_reflect.zig`, `examples/*`, `build.zig`, `build.zig.zon`, `scripts/fetch_deps.ps1`, `README.md`, `docs/*`).

---

## Executive Summary

| Severity | Count | Highlights |
| :--- | :---: | :--- |
| **Critical** | 3 | Use-after-return UB in built-in MSDF glyph generator (fails `zig build test` in `ReleaseSafe`/`ReleaseFast`); 7 off-by-one `SDL_GPUTextureFormat` C-ABI ordinals (sRGB & depth/stencil corruption); use-after-free in `App` shader hot-reload |
| **High** | 13 | World-space MSDF text & Y-up 2D sprites/tiles render upside-down; AgX tonemapper double-gamma washes out midtones; FXAA double-gamma on sRGB swapchains; `HandlePool.clearRetainingCapacity` permanently leaks slots; `Sdl3Device` uploads with `cycle = false` & broken staging growth; `App.renderFrame` command buffer leak on error; HD-2D `visibleBounds` horizon bug; stale 2D cull viewport; `RenderGraph` false cycle on in-place read+write pass; `TextureAtlas` duplicate-name leak; `Render3D.uploadPending` partial-error corruption; `MsdfTextRenderer` UTF-8 panic |
| **Medium** | 10 | `Mat4.inverse` determinant cutoff breaks valid zoomed-out 2D cameras; `Sdl3Device`/`NullDevice` divergences & missing guards; misleading GPU timing + fence slot bugs; HiDPI mouse coordinate mismatch & stuck keys on focus loss; stale GPU handles on grow/reload errors; rotated sprite culling under-bound & state-interning O(M) fallback; shader `NaN`s, non-uniform scale normals, & hidden solid-quad gradient; `Lighting2D` raycast/visibility & shadow-volume bugs; `ShaderHotReloader` & reflection gaps; missing bounds/overflow validation |
| **Low / Misalignment** | 3 | `build.zig.zon` omits `"tools"` (breaks Zig package fetch); duplicate `SDL3.dll` install & test coverage gaps; documentation/API drift (`README.md`, `docs/optimization-guide.md`, `docs/architecture.md`) |

### Verification Baseline

| Command | Result | Notes |
| :--- | :--- | :--- |
| `zig build test` (`Debug`) | Pass (`65/65`) | Masks `msdf_text.zig` stack use-after-return UB |
| `zig build test -Dprofile=false` | Pass (`65/65`) | — |
| `zig build test -Doptimize=safe` | **FAIL (`64/65`)** | `msdf_text.test.MsdfFont initBuiltinAscii generates sharp-corner MSDF texels with interior > 0.5` fails (`TestUnexpectedResult`) |
| `zig build test -Doptimize=ReleaseFast` | **FAIL (`64/65`)** | Same `msdf_text` test fails due to dangling stack slice UB |
| `zig build` / `zig build -Doptimize=fast` / `zig build -Drhi=null` | Pass | Duplicate `SDL3.dll` install step observed in build summary |
| `zig build -Dtarget=x86_64-linux-gnu -Drhi=null` | Pass | Cross-compiles cleanly headlessly |
| `zig build bench-ecs -Doptimize=fast` & `bench-sprites -Doptimize=fast` | Pass | 0 leaked bytes reported |
| `zig cc` ABI check against `third_party/SDL3-3.4.22/.../SDL3/SDL.h` | **7 enum mismatches** | All `GPUTextureFormat` values from `r8g8b8a8_unorm_srgb` through `d32_float_s8_uint` are off by `-1` |

---

## Critical Findings

### C-01: Use-After-Return UB in `MsdfFont.initBuiltinAscii` (`builtinGlyphStrokes`)
- **Location**: `modules/render2d/src/msdf_text.zig:876-882`, `modules/render2d/src/msdf_text.zig:969-1172`
- **Category**: Undefined Behavior / Memory Safety / Release Test Failure
- **Details**:
  `s(...)` and `sThin(...)` are runtime functions, and `builtinGlyphStrokes(ch: u8) []const Stroke` returns slices formed from anonymous array literals of their runtime return values:
  ```zig
  'A' => &.{ s(0.16, 0.12, 0.50, 0.88), s(0.50, 0.88, 0.84, 0.12), s(0.28, 0.40, 0.72, 0.40) },
  ```
  Because the array elements are not comptime-known, Zig allocates each temporary `[N]Stroke` array on `builtinGlyphStrokes`'s stack frame and returns a slice pointing into that expired stack frame.
- **Verification**:
  - `zig build test -Doptimize=safe` and `zig build test -Doptimize=ReleaseFast` both fail on `msdf_text.test.MsdfFont initBuiltinAscii generates sharp-corner MSDF texels with interior > 0.5` (`FAIL (TestUnexpectedResult)`).
  - Isolated reproduction confirms `st.ptr` sits on the returned function's stack frame and is overwritten with garbage values by the very next function call.
- **Impact**: Every optimized build (`ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`) silently rasterizes corrupted or blank built-in MSDF font glyphs (affecting both `sandbox_2d_3d` and `sandbox_2d_suite`), and Debug only appears to work by stack-layout coincidence.
- **Recommended Fix**: Make `s`/`sThin` `comptime` (or evaluate every switch arm with `comptime` array constants / a comptime lookup table) so all `[]const Stroke` slices reside in static read-only memory.

### C-02: Off-by-One `GPUTextureFormat` C-ABI Ordinals for All sRGB & Depth/Stencil Formats
- **Location**: `modules/sdl3/src/c_api.zig:212-218` (propagated into `modules/rhi/src/backend_sdl3.zig:290,881-899,964-999` and `modules/app/src/root.zig:355,407`)
- **Category**: C-ABI Mismatch / GPU Corruption
- **Details**:
  Seven enum ordinals in `c_api.GPUTextureFormat` are shifted by `-1` compared to the official SDL `3.4.22` header (`third_party/SDL3-3.4.22/x86_64-w64-mingw32/include/SDL3/SDL_gpu.h:759-836`), verified directly by compiling against `<SDL3/SDL.h>` with `zig cc`:

  | Zig Enum (`c_api.zig`) | Declared Value | Actual SDL 3.4.22 Value | What SDL_GPU Actually Receives |
  | :--- | :---: | :---: | :--- |
  | `r8g8b8a8_unorm_srgb` | `51` | `52` | `SDL_GPU_TEXTUREFORMAT_R32G32B32A32_INT` (51) |
  | `b8g8r8a8_unorm_srgb` | `52` | `53` | `SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB` (52) |
  | `d16_unorm` | `57` | `58` | `SDL_GPU_TEXTUREFORMAT_BC7_RGBA_UNORM_SRGB` (57) |
  | `d24_unorm` | `58` | `59` | `SDL_GPU_TEXTUREFORMAT_D16_UNORM` (58) |
  | `d32_float` | `59` | `60` | `SDL_GPU_TEXTUREFORMAT_D24_UNORM` (59) |
  | `d24_unorm_s8_uint` | `60` | `61` | `SDL_GPU_TEXTUREFORMAT_D32_FLOAT` (60, **no stencil!**) |
  | `d32_float_s8_uint` | `61` | `62` | `SDL_GPU_TEXTUREFORMAT_D24_UNORM_S8_UINT` (61) |

- **Impact**:
  1. `Sdl3Device.chooseDepthStencilFormat` queries `d24_unorm_s8_uint` (`60` = `D32_FLOAT`), which succeeds on every GPU, creating a stencil-less `D32_FLOAT` texture while `TextureFormat.hasStencil()` returns `true`. `App.renderFrame` (`modules/app/src/root.zig:407`) then passes `stencil_load_op = .clear` on a texture with no stencil aspect, triggering Vulkan/D3D12 validation errors or UB.
  2. `chooseDepthFormat` requests `d32_float` (`59` = `D24_UNORM`, unsupported on many Vulkan GPUs), silently downgrading to `d24_unorm` (`D16_UNORM`) or falling back to `d16_unorm` (`BC7_RGBA_UNORM_SRGB`, invalid as a depth target).
  3. Any sRGB texture or sRGB swapchain format is completely mis-mapped (and `B8G8R8A8_UNORM_SRGB = 53` from SDL hits `else => .bgra8_unorm` in `fromSdlTextureFormat`).
  4. `c_api.zig:3-4` claims every enum is verified against SDL 3.4.22, yet its unit test (`c_api.zig:799-803`) verifies only 3 struct sizes and zero enum ordinals.
- **Recommended Fix**: Increment those 7 ordinals by `+1` (`52, 53, 58, 59, 60, 61, 62`) and add an automated header-parity check in `zig build test` or a build step.

### C-03: Use-After-Free in `App.runHotReloadCheck`
- **Location**: `modules/app/src/root.zig:497-625`
- **Category**: Memory Safety (Use-After-Free) + Potential Memory Leak
- **Details**:
  `runHotReloadCheck` loads reloaded bytecode into temporary `rhi.ReloadedShader` entries stored in `reloaded_list: [16]rhi.ReloadedShader` and schedules `defer r.deinit(gpa)` (lines 501-503), which frees `owned_spirv`, `owned_dxil`, and `owned_msl`. Meanwhile, lines 522-582 copy `reloaded.desc` (whose slices alias those exact owned buffers) into persistent fields `self.bundle_2d`, `self.bundle_msdf`, `self.bundle_debug`, `self.bundle_3d`, and `self.bundle_pp`.
- **Impact**:
  - After a single reload (e.g., pressing `F5` in `sandbox_2d_3d`), all updated `self.bundle_*` structs retain **dangling pointers to freed heap memory**.
  - When a subsequent reload modifies a single stage in a multi-stage bundle (e.g., editing `sprite2d.frag` or `tonemap.frag`), `setShaders()` passes the dangling bytecode pointers for the unchanged sibling stages into `device.createShader(...)` -> use-after-free crash or garbage bytecode submission.
  - Additionally, if >16 watched shaders reload in one cycle (`reloaded_count >= reloaded_list.len`, line 517), the excess `ReloadedShader` allocations are never added to `reloaded_list` and leak.
- **Recommended Fix**: Transfer ownership of reloaded bytecode slices into `self.hot_reload_arena` (or per-stage owned buffers freed only when replaced/on `App.deinit`) before assigning `bundle.* = reloaded.desc`, and avoid fixed-size `[16]` truncation.

---

## High-Severity Findings

### H-01: World-Space MSDF Text (`y_down = false`) Renders Vertically Upside-Down
- **Location**: `modules/render2d/src/msdf_text.zig:383-388,636-648`, `shaders/src/msdf_text.vert.hlsl:25-27`
- **Category**: Rendering Bug
- **Details**:
  `MsdfTextRenderer.unit_quad_verts` maps `corner_pos.y = 0` to `corner_uv.y = 0` (`v0`, top of glyph in atlas) and `corner_pos.y = 1` to `corner_uv.y = 1` (`v1`, bottom of glyph). In `emitTextPass`:
  ```zig
  const y0 = if (style.y_down) base_y - pt * fs else base_y + pb * fs;
  const y1 = if (style.y_down) base_y - pb * fs else base_y + pt * fs;
  .pos_size = .{ x0, y0, x1 - x0, y1 - y0 },
  .uv_rect = g.uv_rect.toArray(),
  ```
  When `style.y_down == false` (+Y up), `y0` is the **bottom** of the glyph and `y1` is the **top**, with `y1 - y0 > 0`. In `msdf_text.vert.hlsl`, `corner_pos.y = 0` places the vertex at `y0` (bottom on screen) with `uv.y = v0` (top of glyph), and `corner_pos.y = 1` places the vertex at `y1` (top on screen) with `uv.y = v1` (bottom of glyph).
- **Impact**: All world-space MSDF text using `y_down = false` (including `"HD-2D / Normal-Mapped Zone"` in `examples/sandbox_2d_suite/main.zig:373-380`) renders upside-down.
- **Recommended Fix**: Pass `if (style.y_down) g.uv_rect.toArray() else g.uv_rect.flipY().toArray()`.

### H-02: Flat 2D Sprites & Tilemaps Render Upside-Down in Y-Up Camera Modes (`world_ortho`, `pixel_perfect`, `hd2d`)
- **Location**: `modules/render2d/src/batcher.zig:160-165,501-525`, `shaders/src/sprite2d.vert.hlsl:37-56`, `examples/sandbox_2d_suite/main.zig:90-137,331-345`
- **Category**: Rendering Bug / Coordinate-System Misalignment
- **Details**:
  In `sprite2d.vert.hlsl`:
  - For upright HD-2D sprites (`is_upright > 0.5`, line 42), `world_z = z_depth + (1.0 - corner_pos.y) * h`, so `corner_pos.y = 0` (`v = v0`, top of image) is placed at the **top**.
  - For flat sprites (`is_upright <= 0.5`, lines 45-53), `corner_pos.y = 0` (`v = v0`, top of image) is placed at `world_xy.y = pos.y`, which is the **top** in `screen_pixels` (+Y down) but the **bottom** in `world_ortho`, `pixel_perfect`, and `hd2d` (+Y up).
- **Impact**: In `sandbox_2d_suite`, the procedural hero character (`fillProceduralCharacter`, head at `v = 0.28`, body at `v = 0.36..0.90`) renders upside-down in `world_ortho` and `pixel_perfect` modes and flips right-side-up when cycling to `hd2d` (`stand_upright = true`). All asymmetric sprites and tilemap tiles in Y-up camera modes are similarly inverted.
- **Recommended Fix**: Either flip `uv` vertically in `Render2D` when the camera is Y-up (for non-upright sprites) or pass a camera Y-orientation flag in `Uniform2D` so `sprite2d.vert.hlsl` keeps `v = 0` at visual top across all camera modes consistently.

### H-03: `tonemapAgX` Omits the `agxEotf` (`pow(val, 2.2)`) Step, Causing Double-Gamma Washout
- **Location**: `shaders/src/tonemap.frag.hlsl:41-61,89-95`
- **Category**: Color-Pipeline / Shader Bug
- **Details**:
  `agxDefaultContrastApprox` outputs display-referred (~gamma 2.2) values rather than linear values. `tonemapAgX` multiplies by `agx_mat_inv` and returns `saturate(val)` without applying `pow(max(val, 0.0), 2.2)` (the AgX EOTF to return to linear space). Downstream, lines 90-91 perform Rec.709 linear-luma saturation in gamma space, and lines 93-95 apply `linearToSrgb(ldr)` a second time (or hardware sRGB encoding runs on sRGB swapchains).
- **Verification**: For linear 18% mid-gray `(0.18, 0.18, 0.18)`:
  - Raw `tonemapAgX(0.18)` = `0.4967` (already gamma ~2.2 encoded).
  - Current `linearToSrgb(tonemapAgX(0.18))` = **`0.7332`** (severe midtone washout).
  - Proper `linearToSrgb(pow(tonemapAgX(0.18), 2.2))` = **`0.5005`**.
- **Impact**: Since `.agx` is the default tonemapper (`PostProcessConfig.tonemap = .agx`), all default HDR scenes render noticeably washed out and desaturated relative to ACES / reference AgX.
- **Recommended Fix**: Apply `val = pow(max(val, 0.0), 2.2);` at the end of `tonemapAgX` before returning linear LDR.

### H-04: FXAA Path Double-Applies sRGB Gamma on sRGB Swapchains
- **Location**: `modules/postprocess/src/stack.zig:339-384` vs `modules/postprocess/src/stack.zig:385-405`
- **Category**: Color-Pipeline Bug
- **Details**:
  When FXAA is disabled, `addPasses` sets `.apply_srgb = !swapchain_fmt.isSrgb()` (line 394). When FXAA is enabled, `tonemap` renders into a non-sRGB `rgba8_unorm` transient (`ldr_tex`) with `.apply_srgb = true` hardcoded (line 356), and `fxaa.frag.hlsl` samples `ldr_tex` and writes those already sRGB-encoded values straight into `.swapchain`. If `swapchain_fmt.isSrgb()` is true, the hardware applies a second sRGB transfer function.
- **Recommended Fix**: Either allocate `ldr_tex` as `.rgba8_srgb` when `swapchain_fmt.isSrgb()` (or decode sRGB->linear at the end of `fxaa.frag.hlsl` when targeting an sRGB swapchain; note FXAA luma detection should operate on sRGB/perceptual values, so decoding only on output when `swapchain_fmt.isSrgb()` preserves FXAA quality).

### H-05: `HandlePool.clearRetainingCapacity()` Permanently Leaks All Existing Slots
- **Location**: `modules/core/src/handle_pool.zig:116-127`
- **Category**: Memory Leak / Data Structure Bug
- **Details**:
  ```zig
  pub fn clearRetainingCapacity(self: *Self) void {
      self.free_list.clearRetainingCapacity();
      for (self.slots.items) |*slot| { ... }
      self.live_count = 0;
  }
  ```
  `free_list` is cleared while `slots.items.len` remains unchanged. Subsequent `insert()` calls see `free_list.pop() == null` and append brand-new slots at the end of `self.slots`. Every pre-clear slot becomes permanently unreachable until `deinit()`.
- **Impact**: Any caller using `clearRetainingCapacity()` in a loop suffers unbounded `slots` memory growth. (Also note `HandlePool.remove` line 112 ignores OOM on `free_list.append` via `catch {}`, losing that slot index on OOM.)
- **Recommended Fix**: Either repopulate `free_list` with `0..slots.items.len` (requiring `gpa` or pre-reserved `free_list` capacity equal to `slots.items.len`), or use an intrusive freelist index stored in unoccupied slots (zero extra allocations for both `remove` and `clearRetainingCapacity`).

### H-06: `Sdl3Device` Dynamic Uploads Hardcode `cycle = false` & Broken Staging Buffer Doubling
- **Location**: `modules/rhi/src/backend_sdl3.zig:46-72,74-117,401-421`
- **Category**: GPU Synchronization Hazard / Performance Bug
- **Details**:
  1. `CopyPass.uploadBuffer` (line 70) and `CopyPass.uploadTexture` (line 115) hardcode `cycle = false` when calling `SDL_UploadToGPUBuffer` / `SDL_UploadToGPUTexture`. Per-frame dynamic vertex/instance buffers (`Render2D.instance_vb`, `MsdfTextRenderer.instance_vb`, `DebugDraw.vb_2d/vb_3d`) are overwritten at `offset = 0` every frame while prior frames submitted via `submitTimed` are still executing on the GPU, violating SDL_GPU's cycling contract (`SDL_gpu.h:349-353`).
  2. In `acquireStagingBuffer`:
     ```zig
     self.staging_buffer = null;
     self.staging_capacity = 0; // <-- zeroed here (line 406)
     }
     const alloc_size = @max(needed_bytes, @max(self.staging_capacity * 2, 256 * 1024)); // <-- always 0! (line 409)
     ```
     Zeroing `self.staging_capacity` before computing `self.staging_capacity * 2` completely kills exponential buffer growth, reallocating the GPU transfer buffer on every incrementally larger upload.
- **Recommended Fix**: Save `const prev_cap = self.staging_capacity;` before releasing/zeroing. Expose `cycle: bool` (or a dedicated full-buffer replace upload API) on `CopyPass.uploadBuffer` / `uploadTexture` and pass `cycle = true` for per-frame dynamic buffer uploads and full-texture re-uploads.

### H-07: `App.renderFrame` Leaks Unsubmitted `CommandBuffer` on Error
- **Location**: `modules/app/src/root.zig:321-495`
- **Category**: Resource Leak / GPU Driver Hang Risk
- **Details**:
  `renderFrame` acquires `cmd` at line 321 (`beginCommandBuffer()`) and only submits it at line 325 or line 494, with no `errdefer` cancellation. If any `try` between lines 323 and 493 fails (`acquireSwapchain`, `configureTarget`, `createTransientTexture`, `addGraphicsPass`, `graph.executeWithPool`), `cmd` is abandoned unsubmitted and uncancelled.
- **Impact**: Leaks an `SDL_GPUCommandBuffer` per failed frame and can exhaust or deadlock SDL_GPU's command buffer / swapchain state.
- **Recommended Fix**: Track `var submitted = false;` and add `errdefer if (!submitted) self.device.cancel(&cmd);` right after `beginCommandBuffer()`, setting `submitted = true;` immediately before calling `submit` / `submitTimed`.

### H-08: `Camera2D` HD-2D `visibleBounds()` Breaks When Horizon Is Visible
- **Location**: `modules/render2d/src/camera2d.zig:137-180,207-224`
- **Category**: Math / Culling Bug
- **Details**:
  `unprojectToZ0` intersects the camera ray `[p0, p1]` with the `z = 0` plane via `const t = -p0.z / dz;` (line 219) without checking `t >= 0.0` (ray heading forward toward `z = 0`). When `hd2d_pitch_degrees` is shallow enough that top screen corners point above the horizon (e.g., `pitch = 15°`, `fov_y = 38°`), `t < 0` yields a behind-camera intersection instead of `null`. Consequently, `visibleBounds` gets `valid_count == 4`, skips the intended horizon fallback (lines 171-179), and computes a wildly wrong bounding box behind the camera.
- **Impact**: Breaks `Tilemap.submitVisible`, `Render2D.cull_to_camera`, and `Lighting2D` culling whenever the horizon enters the HD-2D view frustum.
- **Recommended Fix**: Return `null` from `unprojectToZ0` when `t < 0.0` (or `t > 1.0` if clamping to the far plane).

### H-09: `App.beginFrame()` Computes 2D Cull Bounds Using Stale Previous-Frame Camera
- **Location**: `modules/app/src/root.zig:261-262`
- **Category**: Frame-Ordering / Culling Bug
- **Details**:
  `App.beginFrame()` calls `self.r2d.setCullViewport(self.window.pixel_width, self.window.pixel_height);` before returning `FrameContext` to the user's loop body, where camera panning, zooming, and mode changes occur.
- **Impact**: Whenever `app.r2d.cull_to_camera = true`, `drawQuad()` / `drawSprite()` cull sprites against last frame's camera bounds (causing visible pop-in during fast pans/teleports and wrong culling on frame 1 or mode changes).
- **Recommended Fix**: Either perform camera culling inside `Render2D.prepareBatches` / `upload` (once the frame's final camera is known) or require/provide explicit culling after camera update.

### H-10: `RenderGraph.compile()` Reports False `CyclicDependency` for Out-of-Order In-Place Read+Write Passes
- **Location**: `modules/render_graph/src/graph.zig:249-290`
- **Category**: Graph Scheduling Bug
- **Details**:
  Suppose Pass 0 both reads and writes resource `R` (e.g., an overlay or post pass reading and updating `R`), and Pass 1 is the producer writing `R`, declared after Pass 0:
  - For `(a = 0, b = 1)`: `a < b and a_writes and b_writes` (WAW, line 286) emits edge `0 -> 1`.
  - For `(a = 1, b = 0)`: `a_writes and b_reads` with no writer `< 0` (RAW, lines 256-266) emits edge `1 -> 0`.
  The resulting 2-cycle causes `compile()` to fail with `CompileError.CyclicDependency` even though `[1, 0]` is a valid schedule.
- **Recommended Fix**: Distinguish pure producers (`writes` without `reads`, or `load_op != .load`) from read-modify-write passes (`reads` + `writes`), and do not enforce declaration-order WAW from a consumer/RMW pass to a later pure producer when RAW already orders producer -> consumer.

### H-11: `TextureAtlas.addRegion` Leaks Memory on Duplicate Region Names
- **Location**: `modules/render2d/src/atlas.zig:330-334`
- **Category**: Memory Leak
- **Details**:
  `addRegion` duplicates `name` (`try self.gpa.dupe(u8, n)`) and calls `try self.names.put(self.gpa, owned_name, id)`. If `name` already exists in `self.names`, Zig's `HashMap.put` replaces the entry's key and value without freeing the previous `owned_name` allocation, leaking it. (Additionally, if `names.put` fails on OOM after `regions.append`, the region remains appended unnamed.)
- **Recommended Fix**: Use `fetchPut` and `self.gpa.free(old.key)` when a prior entry existed, or reject duplicate names explicitly.

### H-12: `Render3D.uploadPending` Corrupts Subsequent Uploads After a Partial Error
- **Location**: `modules/render3d/src/renderer.zig:261-273`
- **Category**: Error-Handling / GPU Buffer Corruption
- **Details**:
  Inside `uploadPending`, each `item` runs `defer item.data.deinit(self.gpa)` (freeing CPU vertex/index buffers and setting slices to `&.{}`), while `self.pending_uploads.clearRetainingCapacity()` runs only after the loop finishes. If `uploadBuffer` returns an error on item `k`, items `0..=k` have already been freed yet remain in `self.pending_uploads`. On the next frame, `uploadPending` iterates them again, uploads 0-byte slices, and sets `m.uploaded = true` on uninitialized GPU buffers.
- **Recommended Fix**: Consume/remove each item (or track processed index and shift/truncate in `defer`/`errdefer`) and only deinit `item.data` once both `uploadBuffer` calls succeed.

### H-13: `MsdfTextRenderer.emitTextPass` Panics / Triggers UB on Invalid UTF-8
- **Location**: `modules/render2d/src/msdf_text.zig:618-621` vs `modules/render2d/src/msdf_text.zig:789-791`
- **Category**: Crash / Inconsistency
- **Details**:
  `layoutLines` defensively handles malformed UTF-8 (`utf8ByteSequenceLength(...) catch 1`, `utf8Decode(...) catch '?'`), but `emitTextPass` immediately iterates the same slice using `std.unicode.Utf8View.initUnchecked(slice)`, which asserts valid UTF-8 and panics (Debug/ReleaseSafe) or invokes UB (ReleaseFast) on invalid input.
- **Recommended Fix**: Use the same safe byte-by-byte UTF-8 decoding loop in `emitTextPass` as in `layoutLines`.

---

## Medium-Severity Findings

### M-01: `Mat4.inverse()` Absolute Determinant Cutoff (`1e-10`) Fails on Valid 2D Orthographic Cameras
- **Location**: `modules/math/src/mat.zig:252`, callers `modules/render2d/src/camera2d.zig:188` and `modules/debug_draw/src/debug_draw.zig:418`
- **Details**:
  `if (@abs(det) < 1e-10) return null;` uses an absolute threshold. For an orthographic matrix `orthographicRH_ZO(-half_w, half_w, -half_h, half_h, -100, 100)`, `|det| = 1 / (half_w * half_h * 200)`. On a `1920x1080` viewport at `zoom = 0.1` (`half_w = 9600, half_h = 5400`), `|det| = 9.65e-11 < 1e-10`, causing `inverse()` to return `null` and `Camera2D.screenToWorld` to silently return `self.position`. Small-scale 3D transforms (`scale <= 0.0003`) hit the same cutoff.
- **Recommended Fix**: Use a much smaller threshold (e.g., `1e-30` / `std.math.floatMin(f32)` or a norm-scaled relative threshold) for `f32` singular detection.

### M-02: `Sdl3Device` vs `NullDevice` Behavioral Divergences & Silent Truncations
- **Location**: `modules/rhi/src/backend_sdl3.zig` vs `modules/rhi/src/backend_null.zig`
- **Details**:
  1. **Invalid custom depth texture handle** (`backend_sdl3.zig:765-785` vs `backend_null.zig:266`): `NullDevice` returns `Error.InvalidHandle`, whereas `Sdl3Device` silently drops the depth attachment (`depth_ptr = null`), causing pipeline/render-pass mismatches downstream.
  2. **Depth `cycle` overwrites loaded stencil** (`backend_sdl3.zig:780`): `.cycle = (da.load_op == .clear)` ignores `da.stencil_load_op`. If `load_op == .clear` and `stencil_load_op == .load`, cycling discards the entire depth-stencil texture including stencil. Conversely, `.dont_care` fails to cycle.
  3. **Hardcoded single color target in pipeline creation** (`backend_sdl3.zig:626-629,672-677`): `GraphicsPipelineDesc` / `createGraphicsPipeline` hardcode `num_color_targets = 1`, even though `RenderPassDesc` and `beginRenderPass` support up to 4 color attachments (MRT) and depth-only passes require `num_color_targets = 0`.
  4. **Unchecked `u32` arithmetic & mip-level bounds bug in `uploadBuffer` / `uploadTexture`** (`backend_sdl3.zig:49-50,83-87`): `offset + size`, `region.x + region.width`, `region.y + region.height`, and `region.width * region.height * bpp` can overflow `u32`; `uploadTexture` validates against full `entry.width`/`entry.height` instead of `max(1, width >> mip_level)`.
  5. **Silent truncation & abort on bind** (`backend_sdl3.zig:164-187,602,616,732`): `bindFragmentSamplers` and `bindVertexBuffers` silently truncate slices > 8 and return early without binding anything or logging if any handle is invalid.
  6. **Unused buffer debug labels** (`backend_sdl3.zig:451-472`): `BufferDesc.label` is ignored even though `SDL_SetGPUBufferName` is bound in `c_api.zig:715`.

### M-03: `Sdl3Device` GPU Timing Measures CPU Poll Latency, Waits on Wrong Fence Slot, and Over-Counts `in_flight_frames`
- **Location**: `modules/rhi/src/backend_sdl3.zig:812-870`
- **Details**:
  1. `pollGpuTimings` computes `last_gpu_frame_ns = elapsedNs(entry.submit_ts, now_ts)` on the CPU when `SDL_QueryGPUFence` is polled on a subsequent frame. Under VSync or frame-rate capping, this measures CPU frame-to-frame latency (~16.67 ms) rather than GPU execution time.
  2. When all 8 slots in `in_flight_fences` are full (lines 848-858), `submitTimed` waits on `in_flight_fences[0]` assuming it is the oldest fence; however, slots are assigned first-free (lines 841-845), so slot 0 may hold the **newest** submitted fence.
  3. In that same full-array path, `in_flight_fences[0]` is waited and cleared without decrementing `self.timing_stats.in_flight_frames`, and line 869 then increments it, causing `in_flight_frames` to exceed 8 (`9`).
  4. `pollGpuTimings` scans slots in index order (`0..8`) rather than submission order, so an older fence in a higher slot can overwrite `last_gpu_frame_ns` after a newer fence in a lower slot.
- **Recommended Fix**: Use a FIFO ring buffer `(head, tail, count)` for `in_flight_fences` so slot removal and oldest-wait are exact, fix `in_flight_frames` accounting, and document clearly that fence-based timing measures CPU submit-to-completion wall latency (until hardware GPU timestamp queries are available).

### M-04: HiDPI Mouse Coordinate Mismatch, Stuck Keys on Focus Loss, and `SdlWindow` vs `MockWindow` Divergences
- **Location**: `modules/platform/src/window.zig:54-114,138-145`
- **Details**:
  1. `SdlWindow` requests `WINDOW_HIGH_PIXEL_DENSITY` (`high_dpi = true`) and stores only physical `pixel_width`/`pixel_height`, while `mouse_motion` passes raw SDL logical coordinates (`ev.motion.x`, `ev.motion.y`) into `InputState`. On HiDPI displays (150%/200% Windows scaling or macOS Retina), mouse coordinates are mismatched with `FrameContext.viewport_width/height` and `Camera2D.screenToWorld`.
  2. `SdlWindow.pollEvents` ignores `SDL_EVENT_WINDOW_FOCUS_LOST` (held keys/mouse buttons stay stuck after Alt+Tab) and `SDL_EVENT_WINDOW_MAXIMIZED` / `SHOWN` (a window restored directly from minimized to maximized can leave `self.minimized == true`).
  3. `SdlWindow.pollEvents` resets `result.quit_requested = false` each call even when `self.quit_requested` is already `true`, diverging from `MockWindow.pollEvents` (line 141).
  4. `SdlWindow.deinit` unconditionally calls `SDL_Quit()` (line 67), preventing multi-window usage and tearing down SDL globally if a window is destroyed before another SDL object.

### M-05: Stale GPU Handles Left Behind on Growth / Reload Failure Across Subsystems
- **Location**:
  - `modules/render2d/src/batcher.zig:263-278,360-370`
  - `modules/render2d/src/msdf_text.zig:449-460,510-520`
  - `modules/debug_draw/src/debug_draw.zig:99-107,171-193`
  - `modules/render3d/src/renderer.zig:120-131`
  - `modules/postprocess/src/stack.zig:157-197,199-201`
- **Details**:
  - `ensureInstanceCapacity` / `ensureBuffer2D` / `ensureBuffer3D` destroy the old buffer before `try device.createBuffer(...)` without invalidating the handle or resetting capacity to `0`. On allocation failure, the struct retains a stale buffer handle and old non-zero capacity, so future calls skip reallocation and fail on upload.
  - `setShaders` destroys `vs`/`fs` without resetting them to `.invalid`; if a subsequent `createShader` fails, `vs.isValid()` / `fs.isValid()` remain true for stale handles, causing `configureTarget` to attempt pipeline rebuilds with invalid shaders.
  - `PostProcessStack.isActive()` checks only `tonemap_swapchain_pipe.isValid()`, ignoring `fxaa_pipe` (created after it at line 196).
- **Recommended Fix**: Create the new resource before destroying the old one (or reset handle to `.invalid` and capacity to `0` immediately upon destroy), and verify all required pipelines in `PostProcessStack.isActive()`.

### M-06: `Render2D` Rotated-Sprite Culling Under-Bound, State-Interning Fallback, and `DebugDraw` Gaps
- **Location**: `modules/render2d/src/batcher.zig:395-417,429-444`, `modules/debug_draw/src/debug_draw.zig:109-129,220-223,326-329`
- **Details**:
  1. `Render2D.drawQuad` computes rotated cull padding as `max_dim * 0.42` (line 432). For an elongated sprite (e.g., `100 x 2`) rotated 90° around its center, its Y extent reaches `pos.y - 49` to `pos.y + 51`, exceeding `pad = 42` and falsely culling visible sprites near viewport edges. It also ignores `stand_upright` (+Z elevation) and negative `size`.
  2. `Render2D.internBatchState` (lines 397-415) only inserts into `self.state_map` once `items.len > 16`, never backfilling states `0..15`. Whenever >16 distinct states exist, every lookup of states `0..15` misses the hash map and falls back to an O(M) linear scan. Also `state_id` is masked to 15 bits (`& 0x7FFF`) in `sort_key`, silently wrapping if >32,768 unique states exist.
  3. `DebugDraw` has `target_2d_*` fields (lines 43-45) and `configure3DTarget`, but no `configure2DTarget` method.
  4. `DebugDraw.line2D` / `line3D` perform two separate `ArrayList.append` calls; OOM on the second leaves an odd vertex count, shifting every subsequent line pair in `.line_list`.

### M-07: Shader Bugs (`NaN` Hazards, Non-Uniform Scale Normals, Upright Normal Mapping, Unexpected Solid-Quad Gradient)
- **Location**:
  - `shaders/src/sprite2d.frag.hlsl:78-80,89-98,140`
  - `shaders/src/mesh3d_basic.vert.hlsl:29`
  - `shaders/src/mesh3d_basic.frag.hlsl:18-30`
  - `shaders/src/bloom_prefilter.frag.hlsl:16-32`
- **Details**:
  1. **Unexpected solid-quad gradient** (`sprite2d.frag.hlsl:78-80`): Untextured unlit quads are multiplied by `lerp(1.06, 0.92, input.uv.y)` instead of rendering solid `input.color`, silently shifting colors (even >1.0 at the top) and behaving inconsistently when `lighting.enabled` changes.
  2. **`NaN` generation**: `sprite2d.frag.hlsl:140` (`normalize(to_light)`) produces `NaN` when `light.height == 0` and a fragment coincides with `light.position`; `mesh3d_basic.frag.hlsl:20-21` produces `NaN` when `V == -L` (`L + V == 0`) or `world_pos == camera_pos`; `bloom_prefilter.frag.hlsl:16-19` divides by zero in `karisWeight` if negative HDR values have `luma == -1.0`.
  3. **Upright HD-2D normal mapping** (`sprite2d.frag.hlsl:89-98`): Rotates tangent-space normals in XY and applies an ad-hoc remap `float3(N.x, -0.35 + N.y * 0.5, max(N.z, 0.35))` instead of mapping upright tangent space `(X, Z, -Y)` properly.
  4. **Non-uniform 3D scale normals** (`mesh3d_basic.vert.hlsl:29`): Transforms normals via `(float3x3)model` instead of the inverse-transpose normal matrix, skewing lighting under non-uniform `Transform3D.scale`.
  5. **Baked debug grid** (`mesh3d_basic.frag.hlsl:28-30`): Hardcodes a 4x4 UV grid pattern darkening all 3D surfaces by 12% along UV grid lines.

### M-08: `Lighting2D` Visibility Polygon, Shadow Volume, and Uniform Packing Defects
- **Location**: `modules/render2d/src/lighting2d.zig:131,174-193,223-224,269-281,309-331`
- **Details**:
  1. `computeVisibilityPolygon` casts corner-grazing rays at `ang ± 1e-4` rad, while `raycast` extends segment endpoints by `u in [-1e-4, 1 + 1e-4]`. For long merged tilemap walls where `seg_len * 1e-4 > dist * 1e-4`, the offset ray still hits the extended segment instead of passing past the corner. It also ignores segments whose endpoints lie outside `1.5 * radius` even if the segment crosses inside the light's radius.
  2. `computeShadowVolumes` states in its doc comment (line 309) that it extrudes "back-facing occluder segments", but extrudes every segment without any facing test, and culls by segment midpoint distance (falsely dropping long walls passing close to the light).
  3. `Lighting2D.buildUniform` hardcodes `pad = 300.0` when culling shadow segments regardless of larger light radii, and silently truncates lights (>16) and shadow segments (>32) in insertion order rather than proximity to the camera/lights.

### M-09: `ShaderHotReloader` & `shader_reflection` Edge-Case Bugs
- **Location**: `modules/rhi/src/shader_hot_reload.zig:82-98,127-140,162-206`, `modules/rhi/src/shader_reflection.zig:88-141`
- **Details**:
  1. `ShaderHotReloader.checkEntry` silently ignores JSON reflection read/parse errors (`else |_| {}`, lines 138-139) and emits a `ShaderDesc` with `0` samplers and `0` uniform buffers, causing pipeline/shader failure on transient editor saves or invalid JSON.
  2. If `hlsl_path != null` and `shadercross_exe == null`, editing the `.hlsl` file advances `cur_mtime` and triggers a spurious reload of unchanged old bytecode while incrementing `reload_count`.
  3. `compileHlsl` compiles all 4 formats (`SPIRV`, `DXIL`, `MSL`, `JSON`) on every hot reload; failure on an unused platform format (e.g., DXIL on macOS/Linux) aborts the entire reload.
  4. `shader_reflection.hlslTypeToVertexFormat` maps HLSL `"float4"` exclusively to `.float4`, so `assertVertexLayout` fails at comptime for valid `rhi.VertexFormat.ubyte4_norm` attributes (which reflect as `"float4"` in HLSL). `assertBindings` also omits `storage_textures` and `storage_buffers`.

### M-10: Missing Bounds, Division-by-Zero, and Generation Guards (`Tilemap`, `TextureAtlas`, `MsdfFont`, `ECS`)
- **Location**:
  - `modules/render2d/src/tilemap.zig:134-135,247,256-259`
  - `modules/render2d/src/atlas.zig:361-414`
  - `modules/render2d/src/msdf_text.zig:281-346`
  - `modules/ecs/src/store.zig:78-83`, `modules/ecs/src/world.zig:130-135`
- **Details**:
  1. `Tilemap.extractShadowOccluders` divides by `self.config.tile_size` without guarding `<= 0` (unlike `submitVisible` line 155); `Tilemap.fillRect` uses unchecked `tx + w` / `ty + h`.
  2. Public `TextureAtlas.blitRegionAt` performs no bounds check against atlas dimensions or `rgba_pixels.len`.
  3. `MsdfFont.loadFromMsdfJson` casts `u32` JSON codepoints to `u21` via unchecked `@intCast` (panicking if `> 0x1FFFFF`), and computes UVs from JSON `root.atlas.width/height` without verifying parity with caller `atlas_width/atlas_height`.
  4. `ComponentStore.set` overwrites `dense_entities[existing_idx]` without verifying the handle's generation; `World.set` only guards `self.isAlive(entity)` via `std.debug.assert` (compiled out in `ReleaseFast`, allowing stale/invalid entities to silently overwrite live entities at the same index).

---

## Low-Severity Findings & Misalignments

### L-01: `build.zig.zon` Omits `"tools"` from Package `paths`
- **Location**: `build.zig.zon:6-15` vs `build.zig:224`
- **Details**: `build.zig` unconditionally builds `tools/shader_reflect.zig`, but `build.zig.zon`'s `.paths` omits `"tools"`. Consuming Gamique as a Zig package dependency fails because `tools/shader_reflect.zig` is excluded from the package tarball.

### L-02: Build Script Duplication, Hardcoded Paths, and Test Coverage Gaps
- **Location**: `build.zig:226,303-321,375-390,396-418`, `README.md:102-103`
- **Details**:
  1. `linkSdl3` installs `SDL3.dll` twice to the same path (`zig-out/bin/SDL3.dll`) when called for both `sandbox_2d_3d` and `sandbox_2d_suite`.
  2. `linkSdl3` hardcodes `"third_party/SDL3-3.4.22/x86_64-w64-mingw32"` (does not auto-detect `third_party/SDL3-*` as claimed in `README.md:102`, and ignores target arch such as `i686`/ARM64). Similarly, `zig build shaders` hardcodes `SDL3_shadercross-3.0.0-windows-mingw-x64` on Windows without `PATH` fallback (contrary to `README.md:103`) and passes a raw relative `-o shaders/compiled/...` argument.
  3. `zig build test` does not test `gamique_shaders`, `gamique` (umbrella), or `tools/shader_reflect.zig`, and only compiles `gamique_rhi`/`gamique_platform` under `-Drhi=null` (leaving `backend_sdl3.zig` and `SdlWindow` uncovered by `zig build test`).
  4. `build.zig:226` mixes `.ReleaseFast` with `.debug` (line 332); Zig `0.17.1` standardizes `Optimize` names to `debug`/`safe`/`fast`/`small` (keeping `Release*` as aliases).

### L-03: Documentation, Architecture, and Minor Telemetry/API Misalignments
- **Locations**: `README.md`, `docs/architecture.md`, `docs/optimization-guide.md`, `modules/app/src/root.zig`, `modules/rhi/src/*`, `modules/render_graph/src/graph.zig`, `examples/sandbox_2d_suite/main.zig`
- **Details**:
  1. **Unified 2D HDR Post-Processing & Compute RHI Claims**: `README.md:7` and `docs/architecture.md:76` state 2D and 3D share HDR post-processing and compute shaders. In `App.renderFrame` (`modules/app/src/root.zig:459-484`), 2D (`r2d`, `text`, 2D `debug_draw`) always renders **after** `PostProcessStack` directly onto the LDR swapchain (never receiving bloom, tonemapping, MSAA, or FXAA, and with no depth attachment even in `hd2d` mode). Additionally, `gamique_rhi` has no compute pipeline or compute pass methods (only `ComputePipelineHandle` in `types.zig:19` and unused `c_api.zig` externs).
  2. **Non-Compiling Code Snippets in `docs/optimization-guide.md`**:
     - Lines 16-17: `core.Profiler.zone(@src(), "ai.pathfinding"); defer zone.end();` -> actual API (`modules/core/src/profiler.zig:63,79`) is `profiler.beginZone(io, "name")` and `zone.end(io)`.
     - Line 31: `frame.arena.allocator().alloc(...)` -> `FrameContext.arena` (`modules/app/src/root.zig:55`) is already a `std.mem.Allocator` (should be `frame.arena.alloc(...)`).
     - Line 42: `world.view(Position, Velocity)` -> actual API (`modules/ecs/src/world.zig:150,161`) is `world.view2(...)` / `world.view3(...)`.
  3. **Module DAG Table Drift**:
     - `README.md:125` omits `math` from `gamique_rhi` (used in `modules/rhi/src/types.zig:5`).
     - `README.md:126` & `docs/architecture.md:29` omit `platform` from `gamique_graph` (imported in `build.zig:128` for tests).
     - `build.zig` & docs declare unused module imports: `math -> core`, `debug_draw -> core`, `render2d -> graph`, `render3d -> graph`.
  4. **Minor Behavioral & Telemetry Polish**:
     - Triangle counters in `Sdl3Device` (`backend_sdl3.zig:217,224`) and `NullDevice` (`backend_null.zig:108,114`) always compute `(count / 3) * instance_count`, misreporting triangles for `.line_list` (`DebugDraw`) and `.triangle_strip`.
     - `FrameContext.update_end_ts` (`modules/app/src/root.zig:58,277`) is initialized to `frame_start` and never updated or read; `cpu_render_ns` includes blocking VSync wait inside `acquireSwapchain`.
     - `examples/sandbox_2d_suite/main.zig:387-393` passes `gpa` instead of `frame.arena` to `computeVisibilityPolygon` inside the frame loop, causing per-frame heap allocations/frees contrary to `docs/optimization-guide.md`.
     - `shaders/src/tonemap.frag.hlsl:98` writes perceptual luma to `.a` even when targeting the swapchain directly (whereas `fxaa.frag.hlsl:124` writes `1.0`).
     - `modules/render_graph/src/graph.zig:299` comments that Kahn's topological sort tie-breaks by declaration index, but uses a FIFO queue instead of a min-heap.
     - `modules/platform/src/input.zig` exposes `isKeyJustReleased` but omits `isMouseJustReleased`.

---

## Suggested Fix Priority Order

1. **Immediate (Correctness & Safety)**: Fix **C-01** (`builtinGlyphStrokes` static slices), **C-02** (`c_api.GPUTextureFormat` ordinals + header ABI test), and **C-03** (`App.runHotReloadCheck` bytecode lifetime).
2. **Next (Visual & GPU Reliability)**: Fix **H-01** & **H-02** (2D Y-up UV orientation for sprites, tilemaps, and world MSDF text), **H-03** & **H-04** (AgX EOTF & FXAA sRGB swapchain handling), **H-06** (`Sdl3Device` buffer cycling & staging growth), **H-07** (`App.renderFrame` command buffer `errdefer cancel`), and **H-05** (`HandlePool.clearRetainingCapacity`).
3. **Follow-Up (Robustness & Alignment)**: Fix **H-08..H-13**, **M-01..M-10**, add `"tools"` to `build.zig.zon` (**L-01**), tighten CI tests to run `zig build test` in both `Debug` and `ReleaseSafe`/`ReleaseFast` (**L-02**), and sync docs with the actual API (**L-03**).
