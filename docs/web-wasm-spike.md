# Web / WASM Exploratory Spike (`0.0.6-dev`)

This document records the Milestone `0.6.0` exploratory spike for running Gamique in web browsers via WebAssembly and WebGPU.

## 1. Architecture Options Evaluated

1. **Pure `wasm32-freestanding` + WebGPU JS/WGSL Host (`zig build wasm-spike`)**
   - Layer-0 engine modules (`gamique_core`, `gamique_math`, `gamique_ecs`) compile directly to `wasm32-freestanding` with **zero libc** and **zero Emscripten SDK** dependency.
   - `JobSystem.initSingleThreaded(gpa)` runs `parallelFor` and `World.parallelForEach1/2/3` synchronously on the single browser thread without spawning pthreads.
   - Verified artifact: `zig-out/bin/gamique_wasm_spike.wasm` paired with `examples/wasm_spike/index.html`.
2. **Emscripten (`wasm32-emscripten`) + `WebGpuDevice` (`-Drhi=webgpu`)**
   - `modules/rhi/src/webgpu_c_api.zig` and `modules/rhi/src/backend_webgpu.zig` provide a hand-curated zero-`@cImport` WebGPU C-ABI exploratory stub (`WebGpuDevice`) matching `Sdl3Device` / `NullDevice` compile and descriptor/handle validation parity (live `wgpu` adapter/device/queue creation and bind-group execution remain prerequisites listed in Section 3).
   - `modules/platform/src/web.zig` provides `WebWindow` (HTML5 canvas surface + DPR scaling) and `MainLoopRunner(State)` adapting Gamique's user-owned frame loop onto `emscripten_set_main_loop_arg`.
   - `modules/rhi/src/types.zig` adds `ShaderFormat.wgsl`, `ShaderFormatMask.wgsl`, and `ShaderDesc.wgsl` / `ComputePipelineDesc.wgsl`.
   - Verified in CI via `check_webgpu_backend` compile check inside `zig build test`.

## 2. What Works Today

- `gamique_core` (`FrameArena`, `TrackingAllocator`, `AllocatorRegistry`, `HandlePool`, `Profiler`, `FrameHistory`, `JobSystem` single-threaded path) compiles cleanly on `wasm32-freestanding`.
- `gamique_math` (SIMD `Vec2/3/4`, `Quat`, `Mat4`, `Aabb`, `Color`) compiles cleanly on `wasm32-freestanding`.
- `gamique_ecs` (`World`, `ComponentStore`, `View2/3`, `parallelForEach1/2/3`) compiles cleanly on `wasm32-freestanding`.
- `WebGpuDevice` + `WebWindow` compile cleanly against `gamique_rhi` and `gamique_platform` under `-Drhi=webgpu`, and `WebGpuDevice` descriptor/handle/pass validation contracts are exercised via `test_webgpu_bridge`.

## 3. Prerequisites to Promote Web/WASM to Tier-1 Support

1. **WGSL Shader Cross-Compilation**: Extend `zig build shaders` (`SDL_shadercross` / `naga`) to emit `.wgsl` alongside `.spv`, `.dxil`, `.msl`, and `.json`, plus `WGSL` fields in `shaders/root.zig` and `tools/shader_reflect.zig`.
2. **WebGPU Bind Group Layout Cache**: Complete `WebGpuDevice.createGraphicsPipeline` / `createComputePipeline` bind group layout generation & uniform ring buffer management matching `SDL_GPU` push-uniform semantics (`pushVertexUniform` / `pushFragmentUniform`).
3. **Emscripten SDK Integration & Web Audio**: Wire `emscripten` sysroot (`emsdk`) into `build.zig` for `wasm32-emscripten` linking (`SDL3` Emscripten port or `emdawnwebgpu` + WebAudio backend).
4. **SharedArrayBuffer / Web Workers** *(optional)*: Enable `JobSystem` worker threads when COOP/COEP headers and WASM atomics (`+atomics,+bulk-memory`) are present.
