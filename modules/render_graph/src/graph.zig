//! Declarative per-frame `RenderGraph` allocated from `FrameArena`.
//!
//! - Schedules all buffer/texture uploads into a single early `CopyPass`.
//! - Topologically orders graphics passes by declared resource `reads` / `writes`
//!   and rejects cyclic dependencies cleanly before touching the GPU.
//! - Automatically wraps every pass in a `Profiler` zone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const rhi = @import("gamique_rhi");

pub const ResourceId = u16;

pub const builtin_resources = struct {
    pub const swapchain: ResourceId = 0;
    pub const default_depth: ResourceId = 1;
    pub const first_custom: ResourceId = 2;
};

pub const UploadFn = *const fn (copy_pass: *rhi.CopyPass, user_ctx: ?*anyopaque) anyerror!void;
pub const RenderFn = *const fn (render_pass: *rhi.RenderPass, user_ctx: ?*anyopaque) anyerror!void;

pub const UploadTask = struct {
    name: []const u8,
    ctx: ?*anyopaque = null,
    execute: UploadFn,
};

pub const GraphicsPassDesc = struct {
    name: []const u8,
    pass_desc: rhi.RenderPassDesc,
    reads: []const ResourceId = &.{},
    writes: []const ResourceId = &.{builtin_resources.swapchain},
    ctx: ?*anyopaque = null,
    execute: RenderFn,
};

pub const CompileError = error{
    CyclicDependency,
    OutOfMemory,
};

pub const RenderGraph = struct {
    arena: Allocator,
    next_resource_id: ResourceId = builtin_resources.first_custom,
    uploads: std.ArrayList(UploadTask) = .empty,
    passes: std.ArrayList(GraphicsPassDesc) = .empty,
    execution_order: std.ArrayList(u16) = .empty,
    compiled: bool = false,

    pub fn init(frame_arena: Allocator) RenderGraph {
        return .{ .arena = frame_arena };
    }

    /// Declares a named transient or imported virtual resource for pass dependency edges.
    pub fn declareResource(self: *RenderGraph) ResourceId {
        const id = self.next_resource_id;
        self.next_resource_id += 1;
        return id;
    }

    pub fn addUpload(self: *RenderGraph, task: UploadTask) !void {
        try self.uploads.append(self.arena, task);
    }

    pub fn addGraphicsPass(self: *RenderGraph, desc: GraphicsPassDesc) !u16 {
        const idx: u16 = @intCast(self.passes.items.len);
        try self.passes.append(self.arena, desc);
        self.compiled = false;
        return idx;
    }

    /// Validates resource dependency edges and computes a deterministic topological pass order.
    ///
    /// Dependency semantics:
    /// - If pass A writes resource R and pass B reads R (or also writes R later in declaration order),
    ///   pass A must execute before pass B.
    /// - Explicitly declared read-after-write cycles fail with `error.CyclicDependency`.
    pub fn compile(self: *RenderGraph) CompileError!void {
        const n = self.passes.items.len;
        self.execution_order.clearRetainingCapacity();
        if (n == 0) {
            self.compiled = true;
            return;
        }

        const in_degree = try self.arena.alloc(u16, n);
        @memset(in_degree, 0);

        const adj = try self.arena.alloc(std.ArrayList(u16), n);
        @memset(adj, .empty);

        // Build resource dependency edges (writer -> reader; preserving order for sequential writers).
        for (self.passes.items, 0..) |pass_a, a| {
            for (self.passes.items, 0..) |pass_b, b| {
                if (a == b) continue;

                var a_before_b = false;
                // Producer A writes a resource consumed by B (read-after-write).
                for (pass_a.writes) |w| {
                    for (pass_b.reads) |r| {
                        if (w == r) {
                            a_before_b = true;
                            break;
                        }
                    }
                    if (a_before_b) break;
                }
                // Sequential writers to the same target (e.g., 3D then 2D overlay on swapchain)
                // preserve submission order cleanly.
                if (!a_before_b and a < b) {
                    for (pass_a.writes) |wa| {
                        for (pass_b.writes) |wb| {
                            if (wa == wb) {
                                a_before_b = true;
                                break;
                            }
                        }
                        if (a_before_b) break;
                    }
                }

                if (a_before_b) {
                    try adj[a].append(self.arena, @intCast(b));
                    in_degree[b] += 1;
                }
            }
        }

        // Kahn's topological sort (tie-broken by declaration index for determinism).
        var queue: std.ArrayList(u16) = .empty;
        for (0..n) |i| {
            if (in_degree[i] == 0) {
                try queue.append(self.arena, @intCast(i));
            }
        }

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const u = queue.items[head];
            try self.execution_order.append(self.arena, u);
            for (adj[u].items) |v| {
                in_degree[v] -= 1;
                if (in_degree[v] == 0) {
                    try queue.append(self.arena, v);
                }
            }
        }

        if (self.execution_order.items.len != n) {
            return CompileError.CyclicDependency;
        }
        self.compiled = true;
    }

    pub fn execute(
        self: *RenderGraph,
        device: *rhi.Device,
        cmd: *rhi.CommandBuffer,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !void {
        if (!self.compiled) try self.compile();

        if (self.uploads.items.len > 0) {
            var copy_pass = try device.beginCopyPass(cmd);
            defer copy_pass.end();

            for (self.uploads.items) |u| {
                if (profiler != null and io != null and core.profiler.enabled) {
                    const start = core.compat.now(io.?);
                    try u.execute(&copy_pass, u.ctx);
                    profiler.?.recordSample(u.name, core.compat.elapsedNs(start, core.compat.now(io.?)));
                } else {
                    try u.execute(&copy_pass, u.ctx);
                }
            }
        }

        for (self.execution_order.items) |pass_idx| {
            const pass = self.passes.items[pass_idx];
            var rp = try device.beginRenderPass(cmd, pass.pass_desc);
            defer rp.end();

            if (profiler != null and io != null and core.profiler.enabled) {
                const start = core.compat.now(io.?);
                try pass.execute(&rp, pass.ctx);
                profiler.?.recordSample(pass.name, core.compat.elapsedNs(start, core.compat.now(io.?)));
            } else {
                try pass.execute(&rp, pass.ctx);
            }
        }
    }
};

test "RenderGraph orders producer before consumer and detects cycles" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    var graph = RenderGraph.init(arena_state.allocator());
    const shadow_map = graph.declareResource();
    const dummy_att = [_]rhi.ColorAttachment{.{}};
    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    // Register consumer BEFORE producer to verify topological reordering!
    _ = try graph.addGraphicsPass(.{
        .name = "main_lit",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .reads = &.{shadow_map},
        .writes = &.{builtin_resources.swapchain},
        .execute = noop,
    });
    _ = try graph.addGraphicsPass(.{
        .name = "shadow_pass",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .writes = &.{shadow_map},
        .execute = noop,
    });

    try graph.compile();
    try std.testing.expectEqual(@as(usize, 2), graph.execution_order.items.len);
    // shadow_pass (index 1) must execute before main_lit (index 0)
    try std.testing.expectEqual(@as(u16, 1), graph.execution_order.items[0]);
    try std.testing.expectEqual(@as(u16, 0), graph.execution_order.items[1]);

    // Cycle detection test
    arena_state.reset();
    var cyclic = RenderGraph.init(arena_state.allocator());
    const res_a = cyclic.declareResource();
    const res_b = cyclic.declareResource();
    _ = try cyclic.addGraphicsPass(.{
        .name = "p1",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .reads = &.{res_b},
        .writes = &.{res_a},
        .execute = noop,
    });
    _ = try cyclic.addGraphicsPass(.{
        .name = "p2",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .reads = &.{res_a},
        .writes = &.{res_b},
        .execute = noop,
    });
    try std.testing.expectError(CompileError.CyclicDependency, cyclic.compile());
}
