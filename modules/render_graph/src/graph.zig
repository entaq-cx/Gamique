//! Declarative per-frame `RenderGraph` allocated from `FrameArena`.
//!
//! - Schedules all buffer/texture uploads into a single early `CopyPass`.
//! - Topologically orders graphics passes by declared resource `reads` / `writes`
//!   (and implicit attachment writes) and rejects cyclic dependencies cleanly.
//! - Computes per-frame transient resource lifetimes `[first_use, last_use]` for
//!   physical texture pooling and same-frame memory aliasing.
//! - Automatically wraps every pass in CPU `Profiler` zones and GPU debug groups.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const rhi = @import("gamique_rhi");
const pool_mod = @import("transient_pool.zig");

pub const ResourceId = u16;

pub const builtin_resources = struct {
    pub const swapchain: ResourceId = 0;
    pub const default_depth: ResourceId = 1;
    pub const first_custom: ResourceId = 2;
};

pub const TargetRef = union(enum) {
    swapchain,
    default_depth,
    external: rhi.TextureHandle,
    transient: ResourceId,
};

pub const GraphColorAttachment = struct {
    target: TargetRef = .swapchain,
    resolve_target: ?TargetRef = null,
    load_op: rhi.LoadOp = .clear,
    store_op: rhi.StoreOp = .store,
    clear_color: math.Color = math.Color.slate_dark,
    layer: u32 = 0,
    mip_level: u32 = 0,
    resolve_mip_level: u32 = 0,
    cycle: bool = false,
    cycle_resolve_texture: bool = false,
};

pub const GraphDepthAttachment = struct {
    target: TargetRef = .default_depth,
    load_op: rhi.LoadOp = .clear,
    store_op: rhi.StoreOp = .dont_care,
    stencil_load_op: rhi.LoadOp = .dont_care,
    stencil_store_op: rhi.StoreOp = .dont_care,
    clear_depth: f32 = 1.0,
    clear_stencil: u8 = 0,
    layer: u8 = 0,
    mip_level: u8 = 0,
    cycle: ?bool = null,
};

pub const UploadFn = *const fn (copy_pass: *rhi.CopyPass, user_ctx: ?*anyopaque) anyerror!void;
pub const RenderFn = *const fn (render_pass: *rhi.RenderPass, user_ctx: ?*anyopaque) anyerror!void;
pub const GraphRenderFn = *const fn (graph: *const RenderGraph, render_pass: *rhi.RenderPass, user_ctx: ?*anyopaque) anyerror!void;
pub const ComputeFn = *const fn (compute_pass: *rhi.ComputePass, user_ctx: ?*anyopaque) anyerror!void;
pub const GraphComputeFn = *const fn (graph: *const RenderGraph, compute_pass: *rhi.ComputePass, user_ctx: ?*anyopaque) anyerror!void;

pub const GraphStorageTextureBinding = struct {
    target: TargetRef,
    mip_level: u32 = 0,
    layer: u32 = 0,
    cycle: bool = false,
};

pub const ComputePassDesc = struct {
    name: []const u8,
    reads: []const ResourceId = &.{},
    writes: []const ResourceId = &.{},
    storage_textures: []const GraphStorageTextureBinding = &.{},
    storage_buffers: []const rhi.StorageBufferRWBinding = &.{},
    ctx: ?*anyopaque = null,
    execute: ?ComputeFn = null,
    execute_with_graph: ?GraphComputeFn = null,
};

pub const UploadTask = struct {
    name: []const u8,
    ctx: ?*anyopaque = null,
    execute: UploadFn,
};

pub const GraphicsPassDesc = struct {
    name: []const u8,
    /// Legacy direct RHI pass descriptor (used if `color_targets` and `depth_target` are empty).
    pass_desc: ?rhi.RenderPassDesc = null,
    /// Graph-managed color targets (supports transient HDR targets and MSAA resolve).
    color_targets: []const GraphColorAttachment = &.{},
    /// Graph-managed depth/stencil target.
    depth_target: ?GraphDepthAttachment = null,
    reads: []const ResourceId = &.{},
    writes: []const ResourceId = &.{},
    ctx: ?*anyopaque = null,
    execute: ?RenderFn = null,
    execute_with_graph: ?GraphRenderFn = null,
};

pub const CompileError = error{
    CyclicDependency,
    OutOfMemory,
};

pub const PassKind = enum(u8) {
    graphics = 0,
    compute = 1,
};

pub const PassDebugInfo = struct {
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    kind: PassKind = .graphics,
    exec_index: u16 = 0,
    read_count: u16 = 0,
    write_count: u16 = 0,

    pub inline fn name(self: *const PassDebugInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const TransientDebugInfo = struct {
    id: ResourceId = 0,
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    format: rhi.TextureFormat = .rgba8_unorm,
    sample_count: rhi.SampleCount = .x1,
    sampleable: bool = false,
    color_target: bool = false,
    depth_target: bool = false,
    first_use: u16 = 0,
    last_use: u16 = 0,
    used: bool = false,
    /// Intentionally left `.invalid` in `captureSnapshot` so ephemeral
    /// `TransientTexturePool` handles are never sampled by a later UI pass.
    resolved_handle: rhi.TextureHandle = .invalid,

    pub inline fn name(self: *const TransientDebugInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Persistent copy of a compiled frame's `RenderGraph` DAG and transient aliasing stats
/// that remains valid after `FrameArena.reset()` for inspection by `gamique_editor`.
pub const RenderGraphSnapshot = struct {
    passes: []PassDebugInfo = &.{},
    transients: []TransientDebugInfo = &.{},
    aliasing: pool_mod.AliasingStats = .{},

    pub fn deinit(self: *RenderGraphSnapshot, gpa: Allocator) void {
        if (self.passes.len > 0) gpa.free(self.passes);
        if (self.transients.len > 0) gpa.free(self.transients);
        self.* = .{};
    }
};

const TransientRecord = struct {
    id: ResourceId,
    name: []const u8,
    desc: pool_mod.TransientTextureDesc,
    first_use: u16 = std.math.maxInt(u16),
    last_use: u16 = 0,
    used: bool = false,
    resolved_handle: rhi.TextureHandle = .invalid,
};

const PassNode = union(enum) {
    graphics: GraphicsPassDesc,
    compute: ComputePassDesc,
};

pub const RenderGraph = struct {
    arena: Allocator,
    next_resource_id: ResourceId = builtin_resources.first_custom,
    uploads: std.ArrayList(UploadTask) = .empty,
    passes: std.ArrayList(PassNode) = .empty,
    transients: std.ArrayList(TransientRecord) = .empty,
    execution_order: std.ArrayList(u16) = .empty,
    compiled: bool = false,

    pub fn init(frame_arena: Allocator) RenderGraph {
        return .{ .arena = frame_arena };
    }

    /// Declares a named virtual resource for pass dependency edges.
    pub fn declareResource(self: *RenderGraph) ResourceId {
        const id = self.next_resource_id;
        self.next_resource_id += 1;
        return id;
    }

    /// Declares a frame-scoped transient GPU texture backed by `TransientTexturePool`.
    pub fn createTransientTexture(
        self: *RenderGraph,
        name: []const u8,
        desc: pool_mod.TransientTextureDesc,
    ) !ResourceId {
        const id = self.declareResource();
        try self.transients.append(self.arena, .{
            .id = id,
            .name = name,
            .desc = desc,
        });
        return id;
    }

    /// Resolves a transient `ResourceId` to its physical `rhi.TextureHandle` during pass execution.
    pub fn resolveTexture(self: *const RenderGraph, id: ResourceId) ?rhi.TextureHandle {
        for (self.transients.items) |rec| {
            if (rec.id == id and rec.resolved_handle.isValid()) {
                return rec.resolved_handle;
            }
        }
        return null;
    }

    pub fn addUpload(self: *RenderGraph, task: UploadTask) !void {
        try self.uploads.append(self.arena, task);
    }

    pub fn addGraphicsPass(self: *RenderGraph, desc: GraphicsPassDesc) !u16 {
        var copy = desc;
        if (desc.color_targets.len > 0) {
            copy.color_targets = try self.arena.dupe(GraphColorAttachment, desc.color_targets);
        }
        if (desc.reads.len > 0) {
            copy.reads = try self.arena.dupe(ResourceId, desc.reads);
        }
        if (desc.writes.len > 0) {
            copy.writes = try self.arena.dupe(ResourceId, desc.writes);
        }
        const idx: u16 = @intCast(self.passes.items.len);
        try self.passes.append(self.arena, .{ .graphics = copy });
        self.compiled = false;
        return idx;
    }

    pub fn addComputePass(self: *RenderGraph, desc: ComputePassDesc) !u16 {
        var copy = desc;
        if (desc.reads.len > 0) {
            copy.reads = try self.arena.dupe(ResourceId, desc.reads);
        }
        if (desc.writes.len > 0) {
            copy.writes = try self.arena.dupe(ResourceId, desc.writes);
        }
        if (desc.storage_textures.len > 0) {
            copy.storage_textures = try self.arena.dupe(GraphStorageTextureBinding, desc.storage_textures);
        }
        if (desc.storage_buffers.len > 0) {
            copy.storage_buffers = try self.arena.dupe(rhi.StorageBufferRWBinding, desc.storage_buffers);
        }
        const idx: u16 = @intCast(self.passes.items.len);
        try self.passes.append(self.arena, .{ .compute = copy });
        self.compiled = false;
        return idx;
    }

    fn targetToResourceId(ref: TargetRef) ?ResourceId {
        return switch (ref) {
            .swapchain => builtin_resources.swapchain,
            .default_depth => builtin_resources.default_depth,
            .transient => |id| id,
            .external => null,
        };
    }

    fn passWritesResource(node: PassNode, res: ResourceId) bool {
        switch (node) {
            .compute => |cpass| {
                for (cpass.writes) |w| {
                    if (w == res) return true;
                }
                for (cpass.storage_textures) |st| {
                    if (targetToResourceId(st.target)) |id| {
                        if (id == res) return true;
                    }
                }
                return false;
            },
            .graphics => |pass| {
                for (pass.writes) |w| {
                    if (w == res) return true;
                }
                for (pass.color_targets) |ct| {
                    if (targetToResourceId(ct.target)) |id| {
                        if (id == res) return true;
                    }
                    if (ct.resolve_target) |rt| {
                        if (targetToResourceId(rt)) |id| {
                            if (id == res) return true;
                        }
                    }
                }
                if (pass.depth_target) |dt| {
                    if (targetToResourceId(dt.target)) |id| {
                        if (id == res) return true;
                    }
                }
                if (pass.color_targets.len == 0 and pass.depth_target == null) {
                    if (pass.pass_desc) |pd| {
                        if (pd.depth_attachment) |da| {
                            if (da.use_default_depth and res == builtin_resources.default_depth) {
                                return true;
                            }
                        }
                        if (res == builtin_resources.swapchain) {
                            for (pd.color_attachments) |ca| {
                                if (ca.target == .swapchain) return true;
                                if (ca.resolve_target) |rt| {
                                    if (rt == .swapchain) return true;
                                }
                            }
                        }
                        return false;
                    }
                    if (pass.writes.len == 0 and res == builtin_resources.swapchain) {
                        return true;
                    }
                }
                return false;
            },
        }
    }

    const ResourceAccess = enum {
        read_only,
        write_only,
        read_write,
    };

    const ResourceTouch = struct {
        pass_idx: u16,
        access: ResourceAccess,
    };

    fn passReadsResource(node: PassNode, res: ResourceId) bool {
        switch (node) {
            .compute => |cpass| {
                for (cpass.reads) |r| {
                    if (r == res) return true;
                }
                return false;
            },
            .graphics => |pass| {
                for (pass.reads) |r| {
                    if (r == res) return true;
                }
                return false;
            },
        }
    }

    fn passLoadsResource(node: PassNode, res: ResourceId) bool {
        const pass = switch (node) {
            .compute => return false,
            .graphics => |g| g,
        };
        for (pass.color_targets) |ct| {
            if (ct.load_op == .load) {
                if (targetToResourceId(ct.target)) |id| {
                    if (id == res) return true;
                }
            }
        }
        if (pass.depth_target) |dt| {
            if (dt.load_op == .load or dt.stencil_load_op == .load) {
                if (targetToResourceId(dt.target)) |id| {
                    if (id == res) return true;
                }
            }
        }
        if (pass.color_targets.len == 0 and pass.depth_target == null) {
            if (pass.pass_desc) |pd| {
                for (pd.color_attachments) |ca| {
                    if (ca.load_op == .load and ca.target == .swapchain and res == builtin_resources.swapchain) {
                        return true;
                    }
                }
                if (pd.depth_attachment) |da| {
                    if ((da.load_op == .load or da.stencil_load_op == .load) and da.use_default_depth and res == builtin_resources.default_depth) {
                        return true;
                    }
                }
            }
        }
        return false;
    }

    fn addUniqueEdge(
        arena: Allocator,
        adj: []std.ArrayList(u16),
        in_degree: []u16,
        from: u16,
        to: u16,
    ) CompileError!void {
        if (from == to) return;
        if (std.mem.indexOfScalar(u16, adj[from].items, to) != null) return;
        try adj[from].append(arena, to);
        in_degree[to] += 1;
    }

    fn markTransientUse(self: *RenderGraph, id: ResourceId, exec_idx: u16) void {
        for (self.transients.items) |*rec| {
            if (rec.id == id) {
                rec.used = true;
                if (exec_idx < rec.first_use) rec.first_use = exec_idx;
                if (exec_idx > rec.last_use) rec.last_use = exec_idx;
                return;
            }
        }
    }

    /// Validates resource dependency edges, computes deterministic topological pass order,
    /// and computes exact `[first_use, last_use]` lifetimes for transient textures.
    pub fn compile(self: *RenderGraph) CompileError!void {
        const n = self.passes.items.len;
        self.execution_order.clearRetainingCapacity();
        for (self.transients.items) |*rec| {
            rec.first_use = std.math.maxInt(u16);
            rec.last_use = 0;
            rec.used = false;
            rec.resolved_handle = .invalid;
        }

        if (n == 0) {
            self.compiled = true;
            return;
        }

        const in_degree = try self.arena.alloc(u16, n);
        @memset(in_degree, 0);

        const adj = try self.arena.alloc(std.ArrayList(u16), n);
        @memset(adj, .empty);

        var touches: std.ArrayList(ResourceTouch) = .empty;
        var readers: std.ArrayList(u16) = .empty;

        var r_id: ResourceId = 0;
        while (r_id < self.next_resource_id) : (r_id += 1) {
            touches.clearRetainingCapacity();

            for (self.passes.items, 0..) |pass, idx| {
                const writes = passWritesResource(pass, r_id);
                const reads = passReadsResource(pass, r_id) or passLoadsResource(pass, r_id);
                if (!writes and !reads) continue;

                const access: ResourceAccess = if (writes and reads)
                    .read_write
                else if (writes)
                    .write_only
                else
                    .read_only;

                try touches.append(self.arena, .{
                    .pass_idx = @intCast(idx),
                    .access = access,
                });
            }

            if (touches.items.len <= 1) continue;

            // If the first pass touching R reads it (pure consumer or in-place RMW),
            // promote the first out-of-order producer to the front of R's timeline:
            // - Prefer the first pure producer (`write_only`) so an early RMW pass runs
            //   after its producer without generating a false WAW cycle.
            // - Otherwise, if the first touch is `read_only`, promote the first `read_write` pass.
            if (touches.items[0].access != .write_only) {
                var promote_idx: ?usize = null;
                for (touches.items[1..], 1..) |t, i| {
                    if (t.access == .write_only) {
                        promote_idx = i;
                        break;
                    }
                }
                if (promote_idx == null and touches.items[0].access == .read_only) {
                    for (touches.items[1..], 1..) |t, i| {
                        if (t.access == .read_write) {
                            promote_idx = i;
                            break;
                        }
                    }
                }
                if (promote_idx) |pi| {
                    const producer = touches.items[pi];
                    var j = pi;
                    while (j > 0) : (j -= 1) {
                        touches.items[j] = touches.items[j - 1];
                    }
                    touches.items[0] = producer;
                }
            }

            readers.clearRetainingCapacity();
            var last_writer: ?u16 = null;
            for (touches.items) |entry| {
                switch (entry.access) {
                    .read_only => {
                        if (last_writer) |w| {
                            try addUniqueEdge(self.arena, adj, in_degree, w, entry.pass_idx);
                        }
                        try readers.append(self.arena, entry.pass_idx);
                    },
                    .write_only, .read_write => {
                        for (readers.items) |r| {
                            try addUniqueEdge(self.arena, adj, in_degree, r, entry.pass_idx);
                        }
                        readers.clearRetainingCapacity();
                        if (last_writer) |w| {
                            try addUniqueEdge(self.arena, adj, in_degree, w, entry.pass_idx);
                        }
                        last_writer = entry.pass_idx;
                    },
                }
            }
        }

        // Kahn's topological sort (tie-broken by lowest declaration index via min-heap for determinism).
        const MinHeap = struct {
            fn push(heap: *std.ArrayList(u16), arena: Allocator, val: u16) !void {
                try heap.append(arena, val);
                var idx = heap.items.len - 1;
                while (idx > 0) {
                    const parent = (idx - 1) / 2;
                    if (heap.items[parent] <= heap.items[idx]) break;
                    std.mem.swap(u16, &heap.items[parent], &heap.items[idx]);
                    idx = parent;
                }
            }

            fn pop(heap: *std.ArrayList(u16)) u16 {
                const top = heap.items[0];
                const last = heap.pop().?;
                if (heap.items.len > 0) {
                    heap.items[0] = last;
                    var idx: usize = 0;
                    while (true) {
                        const left = idx * 2 + 1;
                        if (left >= heap.items.len) break;
                        const right = left + 1;
                        var smallest = left;
                        if (right < heap.items.len and heap.items[right] < heap.items[left]) {
                            smallest = right;
                        }
                        if (heap.items[idx] <= heap.items[smallest]) break;
                        std.mem.swap(u16, &heap.items[idx], &heap.items[smallest]);
                        idx = smallest;
                    }
                }
                return top;
            }
        };

        var ready_heap: std.ArrayList(u16) = .empty;
        for (0..n) |i| {
            if (in_degree[i] == 0) {
                try MinHeap.push(&ready_heap, self.arena, @intCast(i));
            }
        }

        while (ready_heap.items.len > 0) {
            const u = MinHeap.pop(&ready_heap);
            try self.execution_order.append(self.arena, u);
            for (adj[u].items) |v| {
                in_degree[v] -= 1;
                if (in_degree[v] == 0) {
                    try MinHeap.push(&ready_heap, self.arena, v);
                }
            }
        }

        if (self.execution_order.items.len != n) {
            return CompileError.CyclicDependency;
        }

        // Compute transient resource lifetimes in topological execution order.
        for (self.execution_order.items, 0..) |pass_idx, exec_i| {
            const exec_u16: u16 = @intCast(exec_i);
            switch (self.passes.items[pass_idx]) {
                .graphics => |pass| {
                    for (pass.reads) |r| self.markTransientUse(r, exec_u16);
                    for (pass.writes) |w| self.markTransientUse(w, exec_u16);
                    for (pass.color_targets) |ct| {
                        if (ct.target == .transient) self.markTransientUse(ct.target.transient, exec_u16);
                        if (ct.resolve_target) |rt| {
                            if (rt == .transient) self.markTransientUse(rt.transient, exec_u16);
                        }
                    }
                    if (pass.depth_target) |dt| {
                        if (dt.target == .transient) self.markTransientUse(dt.target.transient, exec_u16);
                    }
                },
                .compute => |cpass| {
                    for (cpass.reads) |r| self.markTransientUse(r, exec_u16);
                    for (cpass.writes) |w| self.markTransientUse(w, exec_u16);
                    for (cpass.storage_textures) |st| {
                        if (st.target == .transient) self.markTransientUse(st.target.transient, exec_u16);
                    }
                },
            }
        }

        self.compiled = true;
    }

    fn resolveAttachmentTarget(self: *const RenderGraph, ref: TargetRef) !rhi.ColorAttachmentTarget {
        return switch (ref) {
            .swapchain => .swapchain,
            .default_depth => return error.InvalidRenderTarget,
            .external => |h| .{ .texture = h },
            .transient => |id| .{ .texture = self.resolveTexture(id) orelse return error.UnresolvedTransientResource },
        };
    }

    fn executePass(
        self: *const RenderGraph,
        device: *rhi.Device,
        cmd: *rhi.CommandBuffer,
        node: PassNode,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !void {
        switch (node) {
            .compute => |cpass| {
                var st_buf: [8]rhi.StorageTextureRWBinding = undefined;
                if (cpass.storage_textures.len > st_buf.len) return rhi.Error.PassFailed;
                for (cpass.storage_textures, 0..) |st, i| {
                    const tex_handle: rhi.TextureHandle = switch (st.target) {
                        .external => |h| h,
                        .transient => |id| self.resolveTexture(id) orelse return error.UnresolvedTransientResource,
                        .swapchain, .default_depth => return error.InvalidRenderTarget,
                    };
                    st_buf[i] = .{
                        .texture = tex_handle,
                        .mip_level = st.mip_level,
                        .layer = st.layer,
                        .cycle = st.cycle,
                    };
                }

                var dbg_name: [64]u8 = undefined;
                const dbg_len = @min(cpass.name.len, dbg_name.len - 1);
                @memcpy(dbg_name[0..dbg_len], cpass.name[0..dbg_len]);
                dbg_name[dbg_len] = 0;
                device.pushDebugGroup(cmd, dbg_name[0..dbg_len :0]);
                defer device.popDebugGroup(cmd);

                var cp = try device.beginComputePass(cmd, .{
                    .storage_textures = st_buf[0..cpass.storage_textures.len],
                    .storage_buffers = cpass.storage_buffers,
                    .label = cpass.name,
                });
                defer cp.end();

                if (profiler != null and io != null and (core.profiler.enabled or core.tracy.enabled)) {
                    const zone = profiler.?.beginZoneDynamicSrc(io.?, cpass.name, @src());
                    defer zone.end(io.?);
                    if (cpass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &cp, cpass.ctx);
                    } else if (cpass.execute) |fn_plain| {
                        try fn_plain(&cp, cpass.ctx);
                    }
                } else if (comptime core.tracy.enabled) {
                    const tz = core.tracy.beginZoneDynamic(cpass.name, @src(), 0);
                    defer core.tracy.endZone(tz);
                    if (cpass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &cp, cpass.ctx);
                    } else if (cpass.execute) |fn_plain| {
                        try fn_plain(&cp, cpass.ctx);
                    }
                } else {
                    if (cpass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &cp, cpass.ctx);
                    } else if (cpass.execute) |fn_plain| {
                        try fn_plain(&cp, cpass.ctx);
                    }
                }
            },
            .graphics => |pass| {
                var color_buf: [rhi.max_color_targets]rhi.ColorAttachment = undefined;
                var depth_buf: rhi.DepthAttachment = .{};

                const resolved_desc: rhi.RenderPassDesc = if (pass.color_targets.len > 0 or pass.depth_target != null) blk: {
                    if (pass.color_targets.len > color_buf.len) return rhi.Error.PassFailed;
                    const count = pass.color_targets.len;
                    for (0..count) |i| {
                        const ct = pass.color_targets[i];
                        color_buf[i] = .{
                            .target = try self.resolveAttachmentTarget(ct.target),
                            .resolve_target = if (ct.resolve_target) |rt| try self.resolveAttachmentTarget(rt) else null,
                            .load_op = ct.load_op,
                            .store_op = ct.store_op,
                            .clear_color = ct.clear_color,
                            .layer = ct.layer,
                            .mip_level = ct.mip_level,
                            .resolve_mip_level = ct.resolve_mip_level,
                            .cycle = ct.cycle,
                            .cycle_resolve_texture = ct.cycle_resolve_texture,
                        };
                    }

                    const depth_opt: ?rhi.DepthAttachment = if (pass.depth_target) |dt| dblk: {
                        switch (dt.target) {
                            .default_depth => {
                                depth_buf = .{
                                    .use_default_depth = true,
                                    .load_op = dt.load_op,
                                    .store_op = dt.store_op,
                                    .stencil_load_op = dt.stencil_load_op,
                                    .stencil_store_op = dt.stencil_store_op,
                                    .clear_depth = dt.clear_depth,
                                    .clear_stencil = dt.clear_stencil,
                                    .layer = dt.layer,
                                    .mip_level = dt.mip_level,
                                    .cycle = dt.cycle,
                                };
                            },
                            .external => |h| {
                                depth_buf = .{
                                    .use_default_depth = false,
                                    .texture = h,
                                    .load_op = dt.load_op,
                                    .store_op = dt.store_op,
                                    .stencil_load_op = dt.stencil_load_op,
                                    .stencil_store_op = dt.stencil_store_op,
                                    .clear_depth = dt.clear_depth,
                                    .clear_stencil = dt.clear_stencil,
                                    .layer = dt.layer,
                                    .mip_level = dt.mip_level,
                                    .cycle = dt.cycle,
                                };
                            },
                            .transient => |id| {
                                depth_buf = .{
                                    .use_default_depth = false,
                                    .texture = self.resolveTexture(id) orelse return error.UnresolvedTransientResource,
                                    .load_op = dt.load_op,
                                    .store_op = dt.store_op,
                                    .stencil_load_op = dt.stencil_load_op,
                                    .stencil_store_op = dt.stencil_store_op,
                                    .clear_depth = dt.clear_depth,
                                    .clear_stencil = dt.clear_stencil,
                                    .layer = dt.layer,
                                    .mip_level = dt.mip_level,
                                    .cycle = dt.cycle,
                                };
                            },
                            .swapchain => return error.InvalidRenderTarget,
                        }
                        break :dblk depth_buf;
                    } else null;

                    break :blk .{
                        .color_attachments = color_buf[0..count],
                        .depth_attachment = depth_opt,
                        .label = pass.name,
                    };
                } else pass.pass_desc orelse return error.MissingPassDescriptor;

                var dbg_name: [64]u8 = undefined;
                const dbg_len = @min(pass.name.len, dbg_name.len - 1);
                @memcpy(dbg_name[0..dbg_len], pass.name[0..dbg_len]);
                dbg_name[dbg_len] = 0;
                device.pushDebugGroup(cmd, dbg_name[0..dbg_len :0]);
                defer device.popDebugGroup(cmd);

                var rp = try device.beginRenderPass(cmd, resolved_desc);
                defer rp.end();

                if (profiler != null and io != null and (core.profiler.enabled or core.tracy.enabled)) {
                    const zone = profiler.?.beginZoneDynamicSrc(io.?, pass.name, @src());
                    defer zone.end(io.?);
                    if (pass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &rp, pass.ctx);
                    } else if (pass.execute) |fn_plain| {
                        try fn_plain(&rp, pass.ctx);
                    }
                } else if (comptime core.tracy.enabled) {
                    const tz = core.tracy.beginZoneDynamic(pass.name, @src(), 0);
                    defer core.tracy.endZone(tz);
                    if (pass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &rp, pass.ctx);
                    } else if (pass.execute) |fn_plain| {
                        try fn_plain(&rp, pass.ctx);
                    }
                } else {
                    if (pass.execute_with_graph) |fn_graph| {
                        try fn_graph(self, &rp, pass.ctx);
                    } else if (pass.execute) |fn_plain| {
                        try fn_plain(&rp, pass.ctx);
                    }
                }
            },
        }
    }

    /// Executes the compiled graph using a `TransientTexturePool` for physical target
    /// allocation and same-frame memory aliasing.
    pub fn executeWithPool(
        self: *RenderGraph,
        device: *rhi.Device,
        cmd: *rhi.CommandBuffer,
        pool: *pool_mod.TransientTexturePool,
        frame_index: u64,
        profiler: ?*core.Profiler,
        io: ?core.Io,
    ) !pool_mod.AliasingStats {
        if (!self.compiled) try self.compile();

        pool.beginFrame(frame_index);
        errdefer pool.endFrame(device);
        for (self.transients.items) |*rec| {
            if (rec.used) {
                rec.resolved_handle = try pool.acquire(device, rec.desc, .{
                    .first_use = rec.first_use,
                    .last_use = rec.last_use,
                });
            }
        }

        if (self.uploads.items.len > 0) {
            var copy_pass = try device.beginCopyPass(cmd);
            defer copy_pass.end();

            for (self.uploads.items) |u| {
                if (profiler != null and io != null and (core.profiler.enabled or core.tracy.enabled)) {
                    const zone = profiler.?.beginZoneDynamicSrc(io.?, u.name, @src());
                    defer zone.end(io.?);
                    try u.execute(&copy_pass, u.ctx);
                } else if (comptime core.tracy.enabled) {
                    const tz = core.tracy.beginZoneDynamic(u.name, @src(), 0);
                    defer core.tracy.endZone(tz);
                    try u.execute(&copy_pass, u.ctx);
                } else {
                    try u.execute(&copy_pass, u.ctx);
                }
            }
        }

        for (self.execution_order.items) |pass_idx| {
            try self.executePass(device, cmd, self.passes.items[pass_idx], profiler, io);
        }

        pool.endFrame(device);
        return pool.stats();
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
                if (profiler != null and io != null and (core.profiler.enabled or core.tracy.enabled)) {
                    const zone = profiler.?.beginZoneDynamicSrc(io.?, u.name, @src());
                    defer zone.end(io.?);
                    try u.execute(&copy_pass, u.ctx);
                } else if (comptime core.tracy.enabled) {
                    const tz = core.tracy.beginZoneDynamic(u.name, @src(), 0);
                    defer core.tracy.endZone(tz);
                    try u.execute(&copy_pass, u.ctx);
                } else {
                    try u.execute(&copy_pass, u.ctx);
                }
            }
        }

        for (self.execution_order.items) |pass_idx| {
            try self.executePass(device, cmd, self.passes.items[pass_idx], profiler, io);
        }
    }

    /// Captures a GPA-owned debug snapshot of the compiled pass order, transient
    /// resource lifetimes, and aliasing stats for editor inspection.
    pub fn captureSnapshot(
        self: *const RenderGraph,
        gpa: Allocator,
        aliasing: pool_mod.AliasingStats,
    ) !RenderGraphSnapshot {
        const order = self.execution_order.items;
        const passes = try gpa.alloc(PassDebugInfo, order.len);
        errdefer gpa.free(passes);

        for (order, 0..) |pass_idx, exec_i| {
            const node = self.passes.items[pass_idx];
            var info: PassDebugInfo = .{
                .exec_index = @intCast(exec_i),
            };
            switch (node) {
                .graphics => |gp| {
                    info.kind = .graphics;
                    const n = @min(gp.name.len, info.name_buf.len);
                    if (n > 0) @memcpy(info.name_buf[0..n], gp.name[0..n]);
                    info.name_len = @intCast(n);
                    info.read_count = @intCast(gp.reads.len);
                    info.write_count = @intCast(gp.writes.len + gp.color_targets.len + @intFromBool(gp.depth_target != null));
                },
                .compute => |cp| {
                    info.kind = .compute;
                    const n = @min(cp.name.len, info.name_buf.len);
                    if (n > 0) @memcpy(info.name_buf[0..n], cp.name[0..n]);
                    info.name_len = @intCast(n);
                    info.read_count = @intCast(cp.reads.len);
                    info.write_count = @intCast(cp.writes.len + cp.storage_textures.len + cp.storage_buffers.len);
                },
            }
            passes[exec_i] = info;
        }

        const transients = try gpa.alloc(TransientDebugInfo, self.transients.items.len);
        for (self.transients.items, 0..) |rec, i| {
            var ti: TransientDebugInfo = .{
                .id = rec.id,
                .width = rec.desc.width,
                .height = rec.desc.height,
                .format = rec.desc.format,
                .sample_count = rec.desc.sample_count,
                .sampleable = rec.desc.usage.sampler,
                .color_target = rec.desc.usage.color_target,
                .depth_target = rec.desc.usage.depth_stencil_target,
                .first_use = rec.first_use,
                .last_use = rec.last_use,
                .used = rec.used,
                .resolved_handle = .invalid,
            };
            const n = @min(rec.name.len, ti.name_buf.len);
            if (n > 0) @memcpy(ti.name_buf[0..n], rec.name[0..n]);
            ti.name_len = @intCast(n);
            transients[i] = ti;
        }

        return .{
            .passes = passes,
            .transients = transients,
            .aliasing = aliasing,
        };
    }
};

test "RenderGraph orders producer before consumer and detects cycles" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    var graph = RenderGraph.init(arena_state.allocator());
    const shadow_map = graph.declareResource();
    const dummy_tex: rhi.TextureHandle = .{ .index = 1, .generation = 1 };
    const dummy_att = [_]rhi.ColorAttachment{.{ .target = .{ .texture = dummy_tex } }};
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

test "RenderGraph.captureSnapshot preserves pass DAG and transient lifetimes" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    var graph = RenderGraph.init(arena_state.allocator());
    const t0 = try graph.createTransientTexture("hdr_color", .{
        .width = 640,
        .height = 360,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;
    _ = try graph.addGraphicsPass(.{
        .name = "scene_pbr",
        .color_targets = &.{.{ .target = .{ .transient = t0 } }},
        .execute = noop,
    });
    _ = try graph.addGraphicsPass(.{
        .name = "tonemap",
        .reads = &.{t0},
        .color_targets = &.{.{ .target = .swapchain }},
        .execute = noop,
    });
    try graph.compile();

    var snap = try graph.captureSnapshot(std.testing.allocator, .{
        .virtual_textures = 1,
        .physical_textures_used = 1,
        .aliased_count = 0,
    });
    defer snap.deinit(std.testing.allocator);

    arena_state.reset();
    try std.testing.expectEqual(@as(usize, 2), snap.passes.len);
    try std.testing.expectEqualStrings("scene_pbr", snap.passes[0].name());
    try std.testing.expectEqualStrings("tonemap", snap.passes[1].name());
    try std.testing.expectEqual(@as(usize, 1), snap.transients.len);
    try std.testing.expectEqualStrings("hdr_color", snap.transients[0].name());
    try std.testing.expectEqual(@as(u16, 0), snap.transients[0].first_use);
    try std.testing.expectEqual(@as(u16, 1), snap.transients[0].last_use);
}

test "RenderGraph aliases disjoint transient targets and executes MSAA resolve" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 800, .height = 600 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pool = pool_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);

    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    var graph = RenderGraph.init(arena_state.allocator());
    const hdr_msaa = try graph.createTransientTexture("hdr_msaa", .{
        .width = 800,
        .height = 600,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
        .sample_count = .x4,
    });
    const hdr_resolved = try graph.createTransientTexture("hdr_resolved", .{
        .width = 800,
        .height = 600,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const temp_a = try graph.createTransientTexture("temp_a", .{
        .width = 400,
        .height = 300,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const temp_b = try graph.createTransientTexture("temp_b", .{
        .width = 400,
        .height = 300,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    });
    const depth_ds = try graph.createTransientTexture("depth_ds", .{
        .width = 800,
        .height = 600,
        .format = dev.depthStencilFormat(),
        .usage = .{ .depth_stencil_target = true },
        .sample_count = .x4,
    });

    const noop_graph = struct {
        fn run(_: *const RenderGraph, _: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    _ = try graph.addGraphicsPass(.{
        .name = "scene_msaa",
        .color_targets = &.{.{
            .target = .{ .transient = hdr_msaa },
            .resolve_target = .{ .transient = hdr_resolved },
            .store_op = .resolve,
        }},
        .depth_target = .{
            .target = .{ .transient = depth_ds },
            .stencil_load_op = .clear,
        },
        .execute_with_graph = noop_graph,
    });
    _ = try graph.addGraphicsPass(.{
        .name = "post_a",
        .reads = &.{hdr_resolved},
        .color_targets = &.{.{ .target = .{ .transient = temp_a } }},
        .execute_with_graph = noop_graph,
    });
    _ = try graph.addGraphicsPass(.{
        .name = "post_b",
        .reads = &.{hdr_resolved},
        .color_targets = &.{.{ .target = .{ .transient = temp_b } }},
        .execute_with_graph = noop_graph,
    });
    _ = try graph.addGraphicsPass(.{
        .name = "present",
        .reads = &.{temp_b},
        .color_targets = &.{.{ .target = .swapchain }},
        .execute_with_graph = noop_graph,
    });

    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    const stats = try graph.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);

    try std.testing.expectEqual(@as(u32, 5), stats.virtual_textures);
    try std.testing.expectEqual(@as(u32, 4), stats.physical_textures_used);
    try std.testing.expectEqual(@as(u32, 1), stats.aliased_count);
    try std.testing.expect(graph.resolveTexture(temp_a).?.eql(graph.resolveTexture(temp_b).?));
}

test "RenderGraph schedules out-of-order in-place read+write passes after producer without false cycle" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    const dummy_tex: rhi.TextureHandle = .{ .index = 1, .generation = 1 };
    const dummy_att = [_]rhi.ColorAttachment{.{ .target = .{ .texture = dummy_tex } }};
    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    // 1. Explicit RMW pass (reads + writes R) declared BEFORE pure producer (writes R) -> [1, 0].
    {
        arena_state.reset();
        var g = RenderGraph.init(arena_state.allocator());
        const res = g.declareResource();
        _ = try g.addGraphicsPass(.{
            .name = "overlay_rmw",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res},
            .writes = &.{res},
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "producer",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .writes = &.{res},
            .execute = noop,
        });
        try g.compile();
        try std.testing.expectEqualSlices(u16, &.{ 1, 0 }, g.execution_order.items);
    }

    // 2. Multiple RMW passes declared before pure producer -> [2, 0, 1] preserving RMW order.
    {
        arena_state.reset();
        var g = RenderGraph.init(arena_state.allocator());
        const res = g.declareResource();
        _ = try g.addGraphicsPass(.{
            .name = "rmw_1",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res},
            .writes = &.{res},
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "rmw_2",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res},
            .writes = &.{res},
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "producer",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .writes = &.{res},
            .execute = noop,
        });
        try g.compile();
        try std.testing.expectEqualSlices(u16, &.{ 2, 0, 1 }, g.execution_order.items);
    }

    // 3. Implicit load_op = .load color target declared before load_op = .clear producer -> [1, 0].
    {
        arena_state.reset();
        var g = RenderGraph.init(arena_state.allocator());
        const rt = try g.createTransientTexture("hdr_rt", .{
            .width = 128,
            .height = 128,
            .format = .rgba16_float,
            .usage = .{ .color_target = true, .sampler = true },
        });
        _ = try g.addGraphicsPass(.{
            .name = "additive_overlay",
            .color_targets = &.{.{ .target = .{ .transient = rt }, .load_op = .load, .store_op = .store }},
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "base_scene",
            .color_targets = &.{.{ .target = .{ .transient = rt }, .load_op = .clear, .store_op = .store }},
            .execute = noop,
        });
        try g.compile();
        try std.testing.expectEqualSlices(u16, &.{ 1, 0 }, g.execution_order.items);
    }

    // 4. Two in-place RMW passes with no pure producer preserve declaration order [0, 1].
    {
        arena_state.reset();
        var g = RenderGraph.init(arena_state.allocator());
        const res = g.declareResource();
        _ = try g.addGraphicsPass(.{
            .name = "rmw_a",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res},
            .writes = &.{res},
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "rmw_b",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res},
            .writes = &.{res},
            .execute = noop,
        });
        try g.compile();
        try std.testing.expectEqualSlices(u16, &.{ 0, 1 }, g.execution_order.items);
    }

    // 5. Genuine cross-resource cycle involving an RMW pass must still fail with CyclicDependency.
    {
        arena_state.reset();
        var g = RenderGraph.init(arena_state.allocator());
        const res_a = g.declareResource();
        const res_b = g.declareResource();
        _ = try g.addGraphicsPass(.{
            .name = "p0_rmw_a_writes_b",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res_a},
            .writes = &.{ res_a, res_b },
            .execute = noop,
        });
        _ = try g.addGraphicsPass(.{
            .name = "p1_writes_a_reads_b",
            .pass_desc = .{ .color_attachments = &dummy_att },
            .reads = &.{res_b},
            .writes = &.{res_a},
            .execute = noop,
        });
        try std.testing.expectError(CompileError.CyclicDependency, g.compile());
    }
}

test "RenderGraph topological sort tie-breaks by lowest declaration index via min-heap" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    const dummy_tex: rhi.TextureHandle = .{ .index = 1, .generation = 1 };
    const dummy_att = [_]rhi.ColorAttachment{.{ .target = .{ .texture = dummy_tex } }};
    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    // Pass 0 reads res_a (depends on Pass 1).
    // Pass 1 writes res_a (in_degree 0).
    // Pass 2 is independent (in_degree 0), writing res_b.
    // Ready set starts as {1, 2}. Popping 1 unlocks 0 -> ready set {0, 2}.
    // Min-heap MUST pick 0 before 2 -> [1, 0, 2] (FIFO would produce [1, 2, 0]).
    var g = RenderGraph.init(arena_state.allocator());
    const res_a = g.declareResource();
    const res_b = g.declareResource();

    _ = try g.addGraphicsPass(.{
        .name = "consumer_0",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .reads = &.{res_a},
        .execute = noop,
    });
    _ = try g.addGraphicsPass(.{
        .name = "producer_1",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .writes = &.{res_a},
        .execute = noop,
    });
    _ = try g.addGraphicsPass(.{
        .name = "independent_2",
        .pass_desc = .{ .color_attachments = &dummy_att },
        .writes = &.{res_b},
        .execute = noop,
    });

    try g.compile();
    try std.testing.expectEqualSlices(u16, &.{ 1, 0, 2 }, g.execution_order.items);
}

test "RenderGraph schedules compute passes before dependent graphics passes and aliases transient storage textures" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pool = pool_mod.TransientTexturePool.init(std.testing.allocator);
    defer pool.deinit(&dev);

    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    var g = RenderGraph.init(arena_state.allocator());
    const indirect_res = g.declareResource();
    const storage_tex_a = try g.createTransientTexture("cs_tex_a", .{
        .width = 128,
        .height = 128,
        .format = .rgba16_float,
        .usage = .{ .sampler = true, .compute_storage_write = true },
    });
    const storage_tex_b = try g.createTransientTexture("cs_tex_b", .{
        .width = 128,
        .height = 128,
        .format = .rgba16_float,
        .usage = .{ .sampler = true, .compute_storage_write = true },
    });

    const OrderTrack = struct {
        steps: [3]u8 = @splat(0),
        len: usize = 0,
        fn push(self: *@This(), id: u8) void {
            self.steps[self.len] = id;
            self.len += 1;
        }
    };
    var tracker: OrderTrack = .{};

    // Register graphics consumer BEFORE compute producer to verify topological reordering!
    _ = try g.addGraphicsPass(.{
        .name = "gfx_consumer",
        .reads = &.{ indirect_res, storage_tex_a },
        .color_targets = &.{.{ .target = .swapchain }},
        .ctx = &tracker,
        .execute = struct {
            fn run(_: *rhi.RenderPass, raw: ?*anyopaque) !void {
                const tr: *OrderTrack = @ptrCast(@alignCast(raw.?));
                tr.push(1);
            }
        }.run,
    });
    _ = try g.addComputePass(.{
        .name = "cs_producer_a",
        .writes = &.{indirect_res},
        .storage_textures = &.{.{ .target = .{ .transient = storage_tex_a }, .cycle = true }},
        .ctx = &tracker,
        .execute = struct {
            fn run(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
                const tr: *OrderTrack = @ptrCast(@alignCast(raw.?));
                tr.push(0);
                cp.dispatch(2, 1, 1);
            }
        }.run,
    });
    // Disjoint compute pass writing storage_tex_b after gfx_consumer -> aliases storage_tex_a!
    _ = try g.addComputePass(.{
        .name = "cs_producer_b",
        .reads = &.{indirect_res},
        .storage_textures = &.{.{ .target = .{ .transient = storage_tex_b }, .cycle = true }},
        .ctx = &tracker,
        .execute = struct {
            fn run(cp: *rhi.ComputePass, raw: ?*anyopaque) !void {
                const tr: *OrderTrack = @ptrCast(@alignCast(raw.?));
                tr.push(2);
                cp.dispatch(1, 1, 1);
            }
        }.run,
    });

    var cmd = try dev.beginCommandBuffer();
    _ = try dev.acquireSwapchain(&cmd, &win);
    const stats = try g.executeWithPool(&dev, &cmd, &pool, 1, null, null);
    try dev.submit(&cmd);

    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, &tracker.steps);
    try std.testing.expectEqual(@as(u32, 2), stats.virtual_textures);
    try std.testing.expectEqual(@as(u32, 1), stats.physical_textures_used);
    try std.testing.expectEqual(@as(u32, 1), stats.aliased_count);
    try std.testing.expect(g.resolveTexture(storage_tex_a).?.eql(g.resolveTexture(storage_tex_b).?));
    try std.testing.expectEqual(@as(u32, 2), dev.frameCounters().compute_passes);
    try std.testing.expectEqual(@as(u32, 2), dev.frameCounters().compute_dispatches);
}

test "RenderGraph tracks legacy pass_desc default_depth and offscreen writes without false swapchain writes" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    var g = RenderGraph.init(arena_state.allocator());
    const dummy_tex: rhi.TextureHandle = .{ .index = 1, .generation = 1 };
    const offscreen_att = [_]rhi.ColorAttachment{.{ .target = .{ .texture = dummy_tex } }};
    const swap_att = [_]rhi.ColorAttachment{.{ .target = .swapchain }};

    // Pass 0 loads default_depth (and has no explicit reads/writes) -> must run AFTER Pass 2 (clears default_depth).
    _ = try g.addGraphicsPass(.{
        .name = "legacy_depth_reader",
        .pass_desc = .{
            .color_attachments = &swap_att,
            .depth_attachment = .{ .use_default_depth = true, .load_op = .load, .store_op = .dont_care },
        },
        .execute = noop,
    });
    // Pass 1 is an offscreen pass with writes.len == 0 -> must NOT implicitly write swapchain (no WAW edge with Pass 0).
    _ = try g.addGraphicsPass(.{
        .name = "legacy_offscreen",
        .pass_desc = .{ .color_attachments = &offscreen_att },
        .execute = noop,
    });
    // Pass 2 clears default_depth to an offscreen color target -> runs before Pass 0.
    _ = try g.addGraphicsPass(.{
        .name = "legacy_depth_writer",
        .pass_desc = .{
            .color_attachments = &offscreen_att,
            .depth_attachment = .{ .use_default_depth = true, .load_op = .clear, .store_op = .store },
        },
        .execute = noop,
    });

    try std.testing.expect(!RenderGraph.passWritesResource(g.passes.items[1], builtin_resources.swapchain));
    try std.testing.expect(RenderGraph.passWritesResource(g.passes.items[2], builtin_resources.default_depth));

    try g.compile();
    // Ready set starts as {1, 2} (Pass 0 blocked on Pass 2). Min-heap pops 1, then 2, then 0!
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 0 }, g.execution_order.items);
}

test "RenderGraph tracks legacy pass_desc swapchain writes even when explicit writes are present" {
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();

    const noop = struct {
        fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {}
    }.run;

    var g = RenderGraph.init(arena_state.allocator());
    const aux_res = g.declareResource();
    const dummy_tex: rhi.TextureHandle = .{ .index = 1, .generation = 1 };
    const swap_load_att = [_]rhi.ColorAttachment{.{ .target = .swapchain, .load_op = .load, .store_op = .store }};
    const swap_clear_att = [_]rhi.ColorAttachment{.{ .target = .swapchain, .load_op = .clear, .store_op = .store }};
    const swap_resolve_att = [_]rhi.ColorAttachment{.{
        .target = .{ .texture = dummy_tex },
        .resolve_target = .swapchain,
        .load_op = .clear,
        .store_op = .resolve,
    }};

    // Pass 0 loads the swapchain (declared first) -> must run AFTER Pass 1 (clears swapchain + writes aux_res).
    _ = try g.addGraphicsPass(.{
        .name = "swap_overlay",
        .pass_desc = .{ .color_attachments = &swap_load_att },
        .execute = noop,
    });
    _ = try g.addGraphicsPass(.{
        .name = "swap_clear_with_aux_write",
        .pass_desc = .{ .color_attachments = &swap_clear_att },
        .writes = &.{aux_res},
        .execute = noop,
    });
    _ = try g.addGraphicsPass(.{
        .name = "swap_resolve_with_aux_write",
        .pass_desc = .{ .color_attachments = &swap_resolve_att },
        .writes = &.{aux_res},
        .execute = noop,
    });

    try std.testing.expect(RenderGraph.passWritesResource(g.passes.items[1], builtin_resources.swapchain));
    try std.testing.expect(RenderGraph.passWritesResource(g.passes.items[2], builtin_resources.swapchain));

    // Also verify compile ordering with just [overlay (0), clear+aux (1)] -> [1, 0].
    arena_state.reset();
    var g2 = RenderGraph.init(arena_state.allocator());
    const aux2 = g2.declareResource();
    _ = try g2.addGraphicsPass(.{
        .name = "swap_overlay",
        .pass_desc = .{ .color_attachments = &swap_load_att },
        .execute = noop,
    });
    _ = try g2.addGraphicsPass(.{
        .name = "swap_clear_with_aux_write",
        .pass_desc = .{ .color_attachments = &swap_clear_att },
        .writes = &.{aux2},
        .execute = noop,
    });
    try g2.compile();
    try std.testing.expectEqualSlices(u16, &.{ 1, 0 }, g2.execution_order.items);
}

test "RenderGraph.executeWithPool calls pool.endFrame even when a pass fails mid-frame" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 320, .height = 240 });
    defer win.deinit();
    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pool = pool_mod.TransientTexturePool.init(std.testing.allocator);
    pool.max_idle_frames = 2;
    defer pool.deinit(&dev);

    // Seed an idle transient entry from frame 1.
    pool.beginFrame(1);
    _ = try pool.acquire(&dev, .{
        .width = 64,
        .height = 64,
        .format = .rgba8_unorm,
        .usage = .{ .color_target = true, .sampler = true },
    }, .{ .first_use = 0, .last_use = 0 });
    pool.endFrame(&dev);
    try std.testing.expectEqual(@as(usize, 1), pool.entries.items.len);

    // Execute a failing graph at frame 10 with a brand-new transient target.
    var arena_state = core.FrameArena.init(std.testing.allocator);
    defer arena_state.deinit();
    var g = RenderGraph.init(arena_state.allocator());
    const rt = try g.createTransientTexture("rt", .{
        .width = 320,
        .height = 240,
        .format = .rgba16_float,
        .usage = .{ .color_target = true },
    });
    _ = try g.addGraphicsPass(.{
        .name = "failing_pass",
        .color_targets = &.{.{ .target = .{ .transient = rt } }},
        .execute = struct {
            fn run(_: *rhi.RenderPass, _: ?*anyopaque) !void {
                return error.PassBoom;
            }
        }.run,
    });

    var cmd = try dev.beginCommandBuffer();
    defer dev.cancel(&cmd);
    try std.testing.expectError(error.PassBoom, g.executeWithPool(&dev, &cmd, &pool, 10, null, null));

    // endFrame must have evicted the idle frame-1 entry and reset used_this_frame on the surviving entry.
    try std.testing.expectEqual(@as(u32, 1), pool.stats().pool_reclaimed_textures);
    try std.testing.expectEqual(@as(u32, 1), pool.stats().pool_total_textures);
    try std.testing.expectEqual(@as(usize, 1), pool.entries.items.len);
    try std.testing.expect(!pool.entries.items[0].used_this_frame);
    try std.testing.expectEqual(@as(u8, 0), pool.entries.items[0].frame_lifetime_count);
}
