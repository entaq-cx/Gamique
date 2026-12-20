//! Exploratory Web/WASM Spike (`wasm32-freestanding`).
//!
//! Proves Gamique's Layer-0 modules (`gamique_core`, `gamique_math`, `gamique_ecs`,
//! including `JobSystem.initSingleThreaded`) compile cleanly to `wasm32-freestanding`
//! with zero libc/OS dependencies and drive a live WebGPU instanced particle simulation
//! via `examples/wasm_spike/index.html`.

const std = @import("std");
const core = @import("gamique_core");
const math = @import("gamique_math");
const ecs = @import("gamique_ecs");

const Position = struct { v: math.Vec2 };
const Velocity = struct { v: math.Vec2, hue: f32 };

pub const QuadInstance = extern struct {
    x: f32,
    y: f32,
    size: f32,
    hue: f32,
};

comptime {
    std.debug.assert(@sizeOf(QuadInstance) == 16);
}

const SpikeState = struct {
    gpa: std.mem.Allocator,
    world: ecs.World,
    jobs: core.JobSystem,
    instances: []QuadInstance,
    count: u32,
    elapsed: f32 = 0.0,
};

var g_state: ?SpikeState = null;

fn initState(gpa: std.mem.Allocator, requested_count: u32) !SpikeState {
    const count = @max(requested_count, 1);
    if (count > std.math.maxInt(u32) / @sizeOf(QuadInstance)) {
        return error.OutOfMemory;
    }

    var jobs = try core.JobSystem.initSingleThreaded(gpa);
    errdefer jobs.deinit();

    var world = ecs.World.init(gpa);
    errdefer world.deinit();

    const instances = try gpa.alloc(QuadInstance, count);
    errdefer gpa.free(instances);

    for (0..count) |i| {
        const e = try world.spawn();
        const fi: f32 = @floatFromInt(i);
        const angle = fi * 0.6180339887 * std.math.tau;
        const radius = 0.1 + 0.75 * (@as(f32, @floatFromInt(i % 256)) / 256.0);
        const pos = math.Vec2.init(@cos(angle) * radius, @sin(angle) * radius);
        const speed = 0.25 + 0.45 * (@as(f32, @floatFromInt((i * 13) % 100)) / 100.0);
        const vel = math.Vec2.init(-@sin(angle) * speed, @cos(angle) * speed);
        const hue = @mod(fi * 0.0037, 1.0);

        try world.set(e, Position{ .v = pos });
        try world.set(e, Velocity{ .v = vel, .hue = hue });
    }

    return .{
        .gpa = gpa,
        .world = world,
        .jobs = jobs,
        .instances = instances,
        .count = count,
    };
}

export fn gamique_wasm_init(requested_count: u32) u32 {
    if (g_state != null) gamique_wasm_deinit();

    const gpa = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;
    g_state = initState(gpa, requested_count) catch return 0;
    return 1;
}

export fn gamique_wasm_step(dt_raw: f32) void {
    const st = &(g_state orelse return);
    const dt = std.math.clamp(dt_raw, 0.0001, 0.05);
    st.elapsed += dt;

    const StepCtx = struct { dt: f32 };
    st.world.parallelForEach2(Position, Velocity, &st.jobs, 128, StepCtx{ .dt = dt }, struct {
        fn run(ctx: StepCtx, _: ecs.Entity, p: *Position, v: *Velocity) void {
            p.v = p.v.add(v.v.scale(ctx.dt));
            if (p.v.x > 0.96 or p.v.x < -0.96) {
                v.v.x = -v.v.x;
                p.v.x = std.math.clamp(p.v.x, -0.96, 0.96);
            }
            if (p.v.y > 0.96 or p.v.y < -0.96) {
                v.v.y = -v.v.y;
                p.v.y = std.math.clamp(p.v.y, -0.96, 0.96);
            }
        }
    }.run) catch return;

    const pos_store = st.world.store(Position) orelse return;
    const vel_store = st.world.store(Velocity) orelse return;
    const ents = pos_store.entities();
    const positions = pos_store.valuesConst();

    const n = @min(ents.len, st.instances.len);
    for (0..n) |i| {
        const vel = vel_store.getConst(ents[i]);
        st.instances[i] = .{
            .x = positions[i].v.x,
            .y = positions[i].v.y,
            .size = 0.016,
            .hue = if (vel) |vv| vv.hue else 0.5,
        };
    }
}

export fn gamique_wasm_entity_count() u32 {
    const st = g_state orelse return 0;
    return st.count;
}

export fn gamique_wasm_instance_ptr() [*]const QuadInstance {
    const st = g_state orelse return @ptrFromInt(16);
    return st.instances.ptr;
}

export fn gamique_wasm_instance_byte_len() u32 {
    const st = g_state orelse return 0;
    return st.count * @sizeOf(QuadInstance);
}

export fn gamique_wasm_deinit() void {
    if (g_state) |*st| {
        st.gpa.free(st.instances);
        st.world.deinit();
        st.jobs.deinit();
        g_state = null;
    }
}

test "wasm_spike initState cleans up all allocations on partial OOM and rejects overflow count" {
    const alloc_fn = struct {
        fn check(gpa: std.mem.Allocator) !void {
            var st = try initState(gpa, 16);
            defer {
                st.gpa.free(st.instances);
                st.world.deinit();
                st.jobs.deinit();
            }
            try std.testing.expectEqual(@as(u32, 16), st.count);
        }
    }.check;

    try std.testing.checkAllAllocationFailures(std.testing.allocator, alloc_fn, .{});
    try std.testing.expectError(
        error.OutOfMemory,
        initState(std.testing.allocator, std.math.maxInt(u32)),
    );
}
