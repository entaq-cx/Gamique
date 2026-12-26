# Gamique Optimization Guide

Gamique is engineered so performance work is **transparent, measurable, and incremental**—without rewriting your game or fighting opaque engine internals.

---

## 1. Know Your Budgets Every Frame (`FrameStats`, `PerfHud` & `AllocatorRegistry`)

Before optimizing, measure. Every `gamique_app.App` wires a `TrackingAllocator`, `AllocatorRegistry`, `FrameHistory`, and `FrameStats` collector automatically, and can display the live `PerfHud` overlay (`enable_perf_hud = true`, toggle with `F3` / compact with `F4`):

- **Allocator telemetry & budgets**: Register game subsystems with `app.registerSubsystemAllocator("gameplay", budget_bytes)` and inspect `live_bytes`, `peak_bytes`, and budget utilization per subsystem. A steady-state game loop should produce **0 persistent heap allocations per frame**.
- **GPU telemetry & transient aliasing**: Inspect `draw_calls`, `instances`, `triangles`, `upload_bytes`, `cpu_render_ns`, `swapchain_wait_ns`, `gpuFrameTimeMs()`, `render_passes`, and `transient_virtual_textures` / `transient_physical_textures` / `transient_aliased_textures` right from `app.stats()` to verify Render Graph memory reuse and CPU/GPU frame time.
- **CPU zones & Tracy bridge**: Wrap hot scopes with `gamique_core.Profiler`:

```zig
const zone = app.profiler.beginZoneSrc(io, "ai.pathfinding", @src());
defer zone.end(io);
```

When compiled with `-Dprofile=false` (the default in `-Doptimize=fast` / `ReleaseFast`), every `Profiler.beginZoneSrc` / `Profiler.beginZone` / `zone.end` compiles to **zero instructions**. Use `beginZoneSrc(io, name, @src())` (or `beginZoneDynamicSrc`) when you want exact caller file/line information in Tracy; `beginZone` / `beginZoneDynamic` omit source locations so they do not point into `profiler.zig`. Pass `-Dtracy=true` to forward all zones, frame marks, plots, worker thread names, and named allocations directly to Tracy without changing game code.

- **Parallel ECS & Job System**: Use `app.world.parallelForEach2(...)` or `app.jobs.parallelFor(...)` to fan out entity updates across `App.jobs`'s work-stealing worker pool.

---

## 2. Use `FrameArena` for Per-Frame Scratch Data

Never call a general-purpose allocator (`gpa.alloc`) inside your update or render loop for temporary slices (visible entity lists, sorted draw keys, temporary strings, pathfinding buffers).

Instead, allocate from `frame.arena` (backed by `gamique_core.FrameArena`):

```zig
const visible = try frame.arena.alloc(gq.ecs.Entity, count);
// No individual free needed — FrameArena resets in O(1) with retained capacity at endFrame()!
```

---

## 3. Keep Hot Data Contiguous (SoA & Sparse Sets)

Pointer chasing kills modern CPUs far more than arithmetic.

- **Use Generational Handles, Not Heap Pointers**: GPU resources (`BufferHandle`, `TextureHandle`, `MeshHandle`) and entities (`Entity`) are lightweight 64-bit integer handles indexing tightly packed arrays.
- **Iterate Linearly in `gamique_ecs`**: `ComponentStore(T)` packs active components densely in memory. Iterating `world.view2(Position, Velocity)` (or `world.view3(...)`) walks contiguous memory linearly, maximizing L1/L2 cache hit rates and enabling auto-vectorization.
- **Use SIMD Math (`gamique_math`)**: `Vec4`, `Quat`, and `Mat4` use `@Vector(4, f32)` lanes internally so transforms and matrix multiplies lower cleanly to SSE/AVX/NEON instructions.

---

## 4. Minimize GPU State Changes & Draw Calls

- **2D Mega-Batching & Tilemap Culling (`gamique_render2d`)**: Group sprites into a `TextureAtlas` and preallocate with `reserveSprites()` for 100k+ sprite scenes. `Render2D` interns batch states and runs an O(N) 8-bit LSD radix sort (skipping uniform byte lanes and already-sorted runs) before merging compatible sprites into minimal instanced draws. For large worlds, `Tilemap.submitVisible()` culls `16x16` chunks in O(1).
- **3D Sorting & Culling (`gamique_render3d`)**: Submit meshes with `Aabb` bounds so `Render3D` / `PbrRenderer` cull off-screen meshes against `Camera3D.frustum()` on the CPU and via compute shaders (`frustum_cull.comp`, `cluster_cull.comp`). `Render3D` sorts culled draws by `mesh.index`, while `PbrRenderer` sorts opaque draws by `(double_sided, material.index, first_index)` (and transparent draws back-to-front) before dispatching GPU indirect batches.
- **Explicit Escape Hatch**: If a specialized effect needs custom vertex layouts, MRT targets, compute dispatches, or direct `RenderPass` draws, bypass `Render2D`/`Render3D` for that pass and register custom render or compute passes directly on `gamique_graph.RenderGraph` (`addGraphicsPass` / `addComputePass`) using `gamique_rhi`.

---

## 5. Optimize Build Modes Correctly

| Mode | Command Flag | Use Case |
| :--- | :--- | :--- |
| `debug` | *(default)* | Daily development, bounds/safety checks, leak detection, profiler on |
| `safe` | `-Doptimize=safe` *(alias `ReleaseSafe`)* | Performance testing with full overflow/bounds safety checks intact |
| `fast` | `-Doptimize=fast` *(alias `ReleaseFast`)* | Maximum runtime speed; combine with `-Dprofile=true` to benchmark real hot paths |
| `small` | `-Doptimize=small` *(alias `ReleaseSmall`)* | Minimal binary footprint |
