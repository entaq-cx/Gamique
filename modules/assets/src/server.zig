//! Multi-threaded streaming `AssetServer` with generational handles,
//! reference counting, dependency graph resolution, and dev hot-reload hooks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const handle_mod = @import("handle.zig");
const dep_graph_mod = @import("dep_graph.zig");
const loader_mod = @import("loader.zig");
const hot_reload_mod = @import("hot_reload.zig");

pub const AssetId = handle_mod.AssetId;
pub const AssetTypeId = handle_mod.AssetTypeId;
pub const AssetHandle = handle_mod.AssetHandle;
pub const AssetState = handle_mod.AssetState;
pub const LoadPriority = handle_mod.LoadPriority;
pub const DependencyGraph = dep_graph_mod.DependencyGraph;
pub const LoadContext = loader_mod.LoadContext;
pub const LoaderVTable = loader_mod.LoaderVTable;
pub const TypedLoader = loader_mod.TypedLoader;
pub const HotReloadEvent = hot_reload_mod.HotReloadEvent;
pub const HotReloadHook = hot_reload_mod.HotReloadHook;
pub const AssetWatcher = hot_reload_mod.AssetWatcher;

pub const AssetServerConfig = struct {
    /// Number of background worker threads (0 runs jobs synchronously during `update`).
    worker_count: u32 = 2,
    enable_hot_reload: bool = false,
    hot_reload_poll_interval_s: f64 = 0.25,
    max_file_bytes: usize = 64 * 1024 * 1024,
    /// Maximum completed jobs committed per `update()` call (0 = unlimited).
    max_commits_per_update: u32 = 0,
};

pub const AssetStats = struct {
    total_slots: usize = 0,
    ready_count: usize = 0,
    loading_count: usize = 0,
    waiting_deps_count: usize = 0,
    failed_count: usize = 0,
    pending_jobs: usize = 0,
    completed_jobs: usize = 0,
    total_loads_committed: u64 = 0,
    total_reloads_committed: u64 = 0,
    total_load_failures: u64 = 0,
    in_flight_jobs: usize = 0,
};

const AssetKey = struct {
    type_id: AssetTypeId,
    path: []const u8,
};

const AssetKeyContext = struct {
    pub fn hash(_: @This(), k: AssetKey) u64 {
        var h = std.hash.Wyhash.init(k.type_id);
        h.update(k.path);
        return h.final();
    }

    pub fn eql(_: @This(), a: AssetKey, b: AssetKey) bool {
        return a.type_id == b.type_id and std.mem.eql(u8, a.path, b.path);
    }
};

const AssetSlot = struct {
    id: AssetId,
    type_id: AssetTypeId,
    path: []u8,
    state: AssetState,
    ref_count: u32,
    version: u32,
    priority: LoadPriority,
    is_memory_asset: bool,
    has_discovered_deps: bool = false,
    manual_deps: std.ArrayList(AssetId) = .empty,
    payload: ?*anyopaque,
    destroyFn: ?*const fn (gpa: Allocator, ptr: *anyopaque) void,
    last_error: ?anyerror = null,
};

const QueuedJob = struct {
    id: AssetId,
    type_id: AssetTypeId,
    path: []u8, // owned by SharedQueue / transferred to CompletedJob
    priority: LoadPriority,
    seq: u64,
    loader: LoaderVTable,
    is_reload: bool,
};

const CompletedJob = struct {
    id: AssetId,
    type_id: AssetTypeId,
    path: []u8,
    loader: LoaderVTable,
    is_reload: bool,
    payload: ?*anyopaque = null,
    discovered_deps: [][]u8 = &.{},
    err: ?anyerror = null,

    fn deinit(self: *CompletedJob, gpa: Allocator) void {
        if (self.payload) |p| {
            self.loader.destroyFn(gpa, p);
            self.payload = null;
        }
        for (self.discovered_deps) |d| gpa.free(d);
        if (self.discovered_deps.len > 0) gpa.free(self.discovered_deps);
        self.discovered_deps = &.{};
        gpa.free(self.path);
    }
};

/// Heap-allocated shared synchronization block so moving `AssetServer` by value
/// never invalidates worker thread pointers.
const SharedQueue = struct {
    gpa: Allocator,
    io: core.Io,
    max_file_bytes: usize,
    mutex: core.compat.Mutex = .init,
    cond: core.compat.Condition = .init,
    pending: std.ArrayList(QueuedJob) = .empty,
    completed: std.ArrayList(CompletedJob) = .empty,
    in_flight: u32 = 0,
    next_seq: u64 = 1,
    stopping: bool = false,

    fn init(gpa: Allocator, io: core.Io, max_file_bytes: usize) !*SharedQueue {
        const sq = try gpa.create(SharedQueue);
        sq.* = .{
            .gpa = gpa,
            .io = io,
            .max_file_bytes = max_file_bytes,
        };
        return sq;
    }

    fn deinit(self: *SharedQueue) void {
        for (self.pending.items) |job| {
            self.gpa.free(job.path);
        }
        self.pending.deinit(self.gpa);
        for (self.completed.items) |*done| {
            done.deinit(self.gpa);
        }
        self.completed.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn enqueue(self: *SharedQueue, job: QueuedJob) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.pending.append(self.gpa, job);
        self.cond.signal(self.io);
    }

    fn boostPriority(self: *SharedQueue, id: AssetId, priority: LoadPriority) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |*job| {
            if (job.id.eql(id) and @intFromEnum(priority) > @intFromEnum(job.priority)) {
                job.priority = priority;
            }
        }
    }

    fn popHighestPriorityLocked(self: *SharedQueue) ?QueuedJob {
        if (self.pending.items.len == 0) return null;
        var best_idx: usize = 0;
        var best = self.pending.items[0];
        for (self.pending.items[1..], 1..) |item, i| {
            const p_item = @intFromEnum(item.priority);
            const p_best = @intFromEnum(best.priority);
            if (p_item > p_best or (p_item == p_best and item.seq < best.seq)) {
                best_idx = i;
                best = item;
            }
        }
        return self.pending.swapRemove(best_idx);
    }

    fn runJob(self: *SharedQueue, job: QueuedJob) CompletedJob {
        var result: CompletedJob = .{
            .id = job.id,
            .type_id = job.type_id,
            .path = job.path,
            .loader = job.loader,
            .is_reload = job.is_reload,
        };

        const raw_bytes = core.compat.readFileAlloc(self.io, self.gpa, job.path, self.max_file_bytes) catch |err| {
            result.err = err;
            return result;
        };
        defer self.gpa.free(raw_bytes);

        var deps: std.ArrayList([]u8) = .empty;
        errdefer {
            for (deps.items) |d| self.gpa.free(d);
            deps.deinit(self.gpa);
        }

        var load_ctx: LoadContext = .{
            .gpa = self.gpa,
            .io = self.io,
            .path = job.path,
            .raw_bytes = raw_bytes,
            .discovered_deps = &deps,
        };

        const ptr = job.loader.loadFn(job.loader.ctx, &load_ctx) catch |err| {
            for (deps.items) |d| self.gpa.free(d);
            deps.deinit(self.gpa);
            result.err = err;
            return result;
        };

        result.payload = ptr;
        result.discovered_deps = deps.toOwnedSlice(self.gpa) catch {
            job.loader.destroyFn(self.gpa, ptr);
            for (deps.items) |d| self.gpa.free(d);
            deps.deinit(self.gpa);
            result.payload = null;
            result.err = error.OutOfMemory;
            return result;
        };
        return result;
    }

    fn workerMain(self: *SharedQueue) void {
        while (true) {
            var job: QueuedJob = undefined;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                while (self.pending.items.len == 0 and !self.stopping) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                if (self.stopping) return;
                job = self.popHighestPriorityLocked() orelse continue;
                self.in_flight += 1;
            }

            var done = self.runJob(job);

            self.mutex.lockUncancelable(self.io);
            self.in_flight -= 1;
            self.completed.append(self.gpa, done) catch {
                done.deinit(self.gpa);
            };
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }
};

pub const AssetServer = struct {
    gpa: Allocator,
    io: core.Io,
    config: AssetServerConfig,
    shared: *SharedQueue,
    workers: []core.compat.Thread,

    slots: core.HandlePool(handle_mod.AssetTag, AssetSlot) = .{},
    path_map: std.HashMapUnmanaged(AssetKey, AssetId, AssetKeyContext, std.hash_map.default_max_load_percentage) = .{},
    loaders: std.AutoHashMapUnmanaged(AssetTypeId, LoaderVTable) = .{},
    dep_graph: DependencyGraph = .{},
    watcher: AssetWatcher = .{},
    hooks: std.ArrayList(HotReloadHook) = .empty,

    total_loads_committed: u64 = 0,
    total_reloads_committed: u64 = 0,
    total_load_failures: u64 = 0,

    pub fn init(gpa: Allocator, io: core.Io, config: AssetServerConfig) !AssetServer {
        const shared = try SharedQueue.init(gpa, io, config.max_file_bytes);
        errdefer shared.deinit();

        const workers = try gpa.alloc(core.compat.Thread, config.worker_count);
        errdefer gpa.free(workers);

        var spawned: usize = 0;
        errdefer {
            shared.mutex.lockUncancelable(io);
            shared.stopping = true;
            shared.cond.broadcast(io);
            shared.mutex.unlock(io);
            for (workers[0..spawned]) |w| w.join();
        }

        for (workers) |*w| {
            w.* = try core.compat.Thread.spawn(.{}, SharedQueue.workerMain, .{shared});
            spawned += 1;
        }

        var server: AssetServer = .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .shared = shared,
            .workers = workers,
            .watcher = .{ .poll_interval_s = config.hot_reload_poll_interval_s },
        };
        errdefer server.deinit();

        // Register built-in loaders so BytesAsset, TextAsset, ManifestAsset work out-of-the-box.
        try server.registerLoader(loader_mod.BytesAsset.loader());
        try server.registerLoader(loader_mod.TextAsset.loader());
        try server.registerLoader(loader_mod.ManifestAsset.loader());

        return server;
    }

    pub fn deinit(self: *AssetServer) void {
        self.shared.mutex.lockUncancelable(self.io);
        self.shared.stopping = true;
        self.shared.cond.broadcast(self.io);
        self.shared.mutex.unlock(self.io);

        for (self.workers) |w| w.join();
        self.gpa.free(self.workers);

        // Destroy all remaining live asset payloads and paths.
        for (self.slots.slots.items) |*slot| {
            if (slot.occupied) {
                if (slot.value.payload) |p| {
                    if (slot.value.destroyFn) |dfn| dfn(self.gpa, p);
                }
                slot.value.manual_deps.deinit(self.gpa);
                self.gpa.free(slot.value.path);
            }
        }
        self.slots.deinit(self.gpa);
        self.path_map.deinit(self.gpa);
        self.loaders.deinit(self.gpa);
        self.dep_graph.deinit(self.gpa);
        self.watcher.deinit(self.gpa);
        self.hooks.deinit(self.gpa);
        self.shared.deinit();
    }

    pub fn registerLoader(self: *AssetServer, vtable: LoaderVTable) !void {
        try self.loaders.put(self.gpa, vtable.type_id, vtable);
    }

    pub fn registerTypedLoader(
        self: *AssetServer,
        comptime T: type,
        extensions: []const []const u8,
        ctx: ?*anyopaque,
        comptime loadFn: fn (ctx: ?*anyopaque, load_ctx: *LoadContext) anyerror!T,
        comptime deinitFn: fn (gpa: Allocator, value: *T) void,
    ) !void {
        try self.registerLoader(TypedLoader(T).make(extensions, ctx, loadFn, deinitFn));
    }

    pub fn addHotReloadHook(self: *AssetServer, hook: HotReloadHook) !void {
        for (self.hooks.items) |h| {
            if (h.eql(hook)) return;
        }
        try self.hooks.append(self.gpa, hook);
    }

    pub fn removeHotReloadHook(self: *AssetServer, hook: HotReloadHook) void {
        for (self.hooks.items, 0..) |h, i| {
            if (h.eql(hook)) {
                _ = self.hooks.orderedRemove(i);
                return;
            }
        }
    }

    pub fn load(self: *AssetServer, comptime T: type, path: []const u8) !AssetHandle(T) {
        return self.loadWithPriority(T, path, .normal);
    }

    pub fn loadWithPriority(
        self: *AssetServer,
        comptime T: type,
        path: []const u8,
        priority: LoadPriority,
    ) !AssetHandle(T) {
        const type_id = handle_mod.assetTypeId(T);
        const vtable = self.loaders.get(type_id) orelse return error.LoaderNotRegistered;

        if (self.path_map.get(.{ .type_id = type_id, .path = path })) |existing_id| {
            if (self.slots.get(existing_id)) |slot| {
                slot.ref_count += 1;
                if (@intFromEnum(priority) > @intFromEnum(slot.priority)) {
                    slot.priority = priority;
                    self.shared.boostPriority(existing_id, priority);
                }
                return AssetHandle(T).fromRaw(existing_id);
            }
        }

        const owned_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned_path);

        const job_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(job_path);

        const id = try self.slots.insert(self.gpa, .{
            .id = .invalid,
            .type_id = type_id,
            .path = owned_path,
            .state = .queued,
            .ref_count = 1,
            .version = 0,
            .priority = priority,
            .is_memory_asset = false,
            .payload = null,
            .destroyFn = vtable.destroyFn,
        });
        errdefer _ = self.slots.remove(self.gpa, id);

        self.slots.get(id).?.id = id;
        try self.path_map.put(self.gpa, .{ .type_id = type_id, .path = owned_path }, id);
        errdefer _ = self.path_map.remove(.{ .type_id = type_id, .path = owned_path });

        if (self.config.enable_hot_reload) {
            try self.watcher.watch(self.gpa, self.io, id, owned_path);
        }
        errdefer if (self.config.enable_hot_reload) self.watcher.unwatch(id);

        const seq = self.shared.next_seq;
        self.shared.next_seq +%= 1;
        try self.shared.enqueue(.{
            .id = id,
            .type_id = type_id,
            .path = job_path,
            .priority = priority,
            .seq = seq,
            .loader = vtable,
            .is_reload = false,
        });

        return AssetHandle(T).fromRaw(id);
    }

    fn deinitTypedInPlace(comptime T: type, gpa: Allocator, value: *T) void {
        if (@hasDecl(T, "deinit")) {
            const deinit_fn = @field(T, "deinit");
            const param_types = @typeInfo(@TypeOf(deinit_fn)).@"fn".param_types;
            if (param_types.len == 2) {
                if (param_types[0] == Allocator) {
                    deinit_fn(gpa, value);
                } else {
                    deinit_fn(value, gpa);
                }
            } else if (param_types.len == 1) {
                deinit_fn(value);
            }
        }
    }

    fn deinitMemoryValue(self: *AssetServer, comptime T: type, value: *T) void {
        const type_id = handle_mod.assetTypeId(T);
        if (self.loaders.get(type_id)) |vt| {
            if (vt.deinitInPlaceFn) |din| {
                din(self.gpa, @ptrCast(value));
                return;
            }
        }
        deinitTypedInPlace(T, self.gpa, value);
    }

    /// Registers an in-memory asset immediately as `.ready` without touching the filesystem.
    /// Ownership of `value` is transferred unconditionally to `AssetServer` (including on
    /// duplicate `virtual_path` or allocation failure).
    pub fn loadFromMemory(self: *AssetServer, comptime T: type, virtual_path: []const u8, value: T) !AssetHandle(T) {
        var owned_val = value;
        var transferred = false;
        errdefer if (!transferred) self.deinitMemoryValue(T, &owned_val);

        const type_id = handle_mod.assetTypeId(T);
        const destroy_fn = if (self.loaders.get(type_id)) |vt| vt.destroyFn else struct {
            fn destroy(gpa: Allocator, ptr: *anyopaque) void {
                const typed: *T = @ptrCast(@alignCast(ptr));
                deinitTypedInPlace(T, gpa, typed);
                gpa.destroy(typed);
            }
        }.destroy;

        if (self.path_map.get(.{ .type_id = type_id, .path = virtual_path })) |existing_id| {
            if (self.slots.get(existing_id)) |slot| {
                self.deinitMemoryValue(T, &owned_val);
                transferred = true;
                slot.ref_count += 1;
                return AssetHandle(T).fromRaw(existing_id);
            }
        }

        const owned_path = try self.gpa.dupe(u8, virtual_path);
        errdefer self.gpa.free(owned_path);

        const boxed = try self.gpa.create(T);
        boxed.* = owned_val;
        transferred = true;
        errdefer destroy_fn(self.gpa, @ptrCast(boxed));

        const id = try self.slots.insert(self.gpa, .{
            .id = .invalid,
            .type_id = type_id,
            .path = owned_path,
            .state = .ready,
            .ref_count = 1,
            .version = 1,
            .priority = .immediate,
            .is_memory_asset = true,
            .payload = @ptrCast(boxed),
            .destroyFn = destroy_fn,
        });
        errdefer _ = self.slots.remove(self.gpa, id);

        self.slots.get(id).?.id = id;
        try self.path_map.put(self.gpa, .{ .type_id = type_id, .path = owned_path }, id);
        self.total_loads_committed += 1;
        return AssetHandle(T).fromRaw(id);
    }

    pub fn addDependency(self: *AssetServer, asset_id: AssetId, dep_id: AssetId) !void {
        const asset_slot = self.slots.get(asset_id) orelse return error.InvalidHandle;
        const dep_slot = self.slots.get(dep_id) orelse return error.InvalidHandle;

        var in_manual = false;
        for (asset_slot.manual_deps.items) |existing| {
            if (existing.eql(dep_id)) {
                in_manual = true;
                break;
            }
        }
        var added_manual = false;
        if (!in_manual) {
            try asset_slot.manual_deps.append(self.gpa, dep_id);
            added_manual = true;
        }
        errdefer if (added_manual) {
            if (self.slots.get(asset_id)) |s| {
                _ = s.manual_deps.pop();
            }
        };

        for (self.dep_graph.dependenciesOf(asset_id)) |existing| {
            if (existing.eql(dep_id)) return;
        }
        try self.dep_graph.addDependency(self.gpa, asset_id, dep_id);
        dep_slot.ref_count += 1;
        if (asset_slot.state == .ready and dep_slot.state != .ready) {
            asset_slot.state = .waiting_deps;
        }
    }

    pub fn retain(self: *AssetServer, id: AssetId) bool {
        const slot = self.slots.get(id) orelse return false;
        slot.ref_count += 1;
        return true;
    }

    /// Decrements reference count and releases the asset when it reaches zero.
    pub fn release(self: *AssetServer, id: AssetId) void {
        const slot = self.slots.get(id) orelse return;
        if (slot.ref_count > 1) {
            slot.ref_count -= 1;
            return;
        }
        _ = self.path_map.remove(.{ .type_id = slot.type_id, .path = slot.path });
        self.watcher.unwatch(id);
        var removed = self.slots.remove(self.gpa, id) orelse return;
        removed.manual_deps.deinit(self.gpa);

        while (self.dep_graph.dependenciesOf(id).len > 0) {
            const dep_id = self.dep_graph.dependenciesOf(id)[0];
            self.dep_graph.removeDependency(id, dep_id);
            self.release(dep_id);
        }
        self.dep_graph.removeNode(self.gpa, id);

        if (removed.payload) |p| {
            if (removed.destroyFn) |dfn| dfn(self.gpa, p);
        }
        self.gpa.free(removed.path);
    }

    pub fn get(self: *const AssetServer, comptime T: type, handle: AssetHandle(T)) ?*const T {
        const slot = self.slots.getConst(handle.id) orelse return null;
        if (slot.type_id != handle_mod.assetTypeId(T)) return null;
        if (slot.state != .ready and slot.state != .reloading) return null;
        const p = slot.payload orelse return null;
        return @ptrCast(@alignCast(p));
    }

    pub fn getMut(self: *AssetServer, comptime T: type, handle: AssetHandle(T)) ?*T {
        const slot = self.slots.get(handle.id) orelse return null;
        if (slot.type_id != handle_mod.assetTypeId(T)) return null;
        if (slot.state != .ready and slot.state != .reloading) return null;
        const p = slot.payload orelse return null;
        return @ptrCast(@alignCast(p));
    }

    pub fn state(self: *const AssetServer, id: AssetId) AssetState {
        const slot = self.slots.getConst(id) orelse return .unloaded;
        return slot.state;
    }

    pub fn version(self: *const AssetServer, id: AssetId) u32 {
        const slot = self.slots.getConst(id) orelse return 0;
        return slot.version;
    }

    pub fn isReady(self: *const AssetServer, id: AssetId) bool {
        return self.state(id) == .ready;
    }

    pub fn lastError(self: *const AssetServer, id: AssetId) ?anyerror {
        const slot = self.slots.getConst(id) orelse return null;
        return slot.last_error;
    }

    pub fn forceReload(self: *AssetServer, id: AssetId) !void {
        const slot = self.slots.get(id) orelse return error.InvalidHandle;
        if (slot.is_memory_asset) return error.CannotReloadMemoryAsset;
        const vtable = self.loaders.get(slot.type_id) orelse return error.LoaderNotRegistered;

        const job_path = try self.gpa.dupe(u8, slot.path);
        errdefer self.gpa.free(job_path);

        if (slot.payload != null) {
            slot.state = .reloading;
        } else {
            slot.state = .queued;
        }

        const seq = self.shared.next_seq;
        self.shared.next_seq +%= 1;
        try self.shared.enqueue(.{
            .id = id,
            .type_id = slot.type_id,
            .path = job_path,
            .priority = .high,
            .seq = seq,
            .loader = vtable,
            .is_reload = true,
        });
    }

    /// Pumps synchronous jobs (if `worker_count == 0`), commits finished background
    /// loads, updates dependency readiness, and polls file watchers for hot reload.
    pub fn update(self: *AssetServer, dt_seconds: f64) !void {
        if (self.workers.len == 0) {
            try self.pumpSyncQueue();
        }

        var local_done: std.ArrayList(CompletedJob) = .empty;
        var committed: usize = 0;
        defer {
            for (local_done.items[0..committed]) |*d| d.deinit(self.gpa);
            if (committed < local_done.items.len) {
                const rem = local_done.items[committed..];
                self.shared.mutex.lockUncancelable(self.io);
                const requeue_res = self.shared.completed.insertSlice(self.gpa, 0, rem);
                self.shared.mutex.unlock(self.io);
                if (requeue_res) |_| {} else |_| {
                    for (rem) |*d| {
                        if (self.slots.get(d.id)) |slot| {
                            slot.last_error = error.OutOfMemory;
                            self.total_load_failures += 1;
                            if (d.is_reload and slot.payload != null) {
                                slot.state = .ready;
                            } else {
                                slot.state = .failed;
                            }
                        }
                        d.deinit(self.gpa);
                    }
                }
            }
            local_done.deinit(self.gpa);
        }

        {
            self.shared.mutex.lockUncancelable(self.io);
            defer self.shared.mutex.unlock(self.io);
            const limit: usize = if (self.config.max_commits_per_update == 0)
                self.shared.completed.items.len
            else
                @min(@as(usize, self.config.max_commits_per_update), self.shared.completed.items.len);

            if (limit > 0) {
                try local_done.appendSlice(self.gpa, self.shared.completed.items[0..limit]);
                const remaining = self.shared.completed.items.len - limit;
                if (remaining > 0) {
                    std.mem.copyForwards(
                        CompletedJob,
                        self.shared.completed.items[0..remaining],
                        self.shared.completed.items[limit..],
                    );
                }
                self.shared.completed.items.len = remaining;
            }
        }

        for (local_done.items) |*done| {
            try self.commitCompletedJob(done);
            committed += 1;
        }

        try self.promoteWaitingAssets();

        if (self.config.enable_hot_reload and self.watcher.tick(dt_seconds)) {
            const changed = try self.watcher.pollChanged(self.gpa, self.io);
            defer self.gpa.free(changed);
            for (changed) |cid| {
                self.forceReload(cid) catch |err| {
                    core.log.assets.warn("hot-reload queue failed for asset {d}: {t}", .{ cid.index, err });
                };
            }
        }
    }

    fn pumpSyncQueue(self: *AssetServer) !void {
        while (true) {
            var next_job: ?QueuedJob = null;
            {
                self.shared.mutex.lockUncancelable(self.io);
                defer self.shared.mutex.unlock(self.io);
                next_job = self.shared.popHighestPriorityLocked();
            }
            const job = next_job orelse break;
            var done = self.shared.runJob(job);
            self.shared.mutex.lockUncancelable(self.io);
            self.shared.completed.append(self.gpa, done) catch {
                done.deinit(self.gpa);
            };
            self.shared.mutex.unlock(self.io);
        }
    }

    fn commitCompletedJob(self: *AssetServer, done: *CompletedJob) !void {
        const init_slot = self.slots.get(done.id) orelse return; // Asset was released while loading.

        if (done.err) |err| {
            init_slot.last_error = err;
            self.total_load_failures += 1;
            if (done.is_reload and init_slot.payload != null) {
                // Preserve previous valid asset on hot-reload error!
                init_slot.state = .ready;
                self.emitHook(.{
                    .kind = .failed,
                    .id = done.id,
                    .type_id = init_slot.type_id,
                    .path = init_slot.path,
                    .version = init_slot.version,
                    .err_name = @errorName(err),
                });
            } else {
                init_slot.state = .failed;
            }
            return;
        }

        const had_discovered_deps = init_slot.has_discovered_deps;

        // Wire discovered dependency paths (loading missing BytesAssets if needed).
        if (done.discovered_deps.len > 0 or had_discovered_deps) {
            var dep_ids: std.ArrayList(AssetId) = .empty;
            defer dep_ids.deinit(self.gpa);
            var newly_loaded: std.ArrayList(AssetId) = .empty;
            defer newly_loaded.deinit(self.gpa);
            errdefer {
                for (newly_loaded.items) |nid| self.release(nid);
            }

            for (done.discovered_deps) |dep_path| {
                const res = self.ensurePathDependency(dep_path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (res.newly_loaded) {
                    newly_loaded.append(self.gpa, res.id) catch |err| {
                        self.release(res.id);
                        return err;
                    };
                }
                var dup = false;
                for (dep_ids.items) |existing| {
                    if (existing.eql(res.id)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    try dep_ids.append(self.gpa, res.id);
                }
            }

            // Preserve manual dependencies registered via addDependency().
            if (self.slots.get(done.id)) |cur_slot| {
                for (cur_slot.manual_deps.items) |m_id| {
                    if (self.slots.get(m_id) == null) continue;
                    var dup = false;
                    for (dep_ids.items) |existing| {
                        if (existing.eql(m_id)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        try dep_ids.append(self.gpa, m_id);
                    }
                }
            }

            const old_deps = try self.gpa.dupe(AssetId, self.dep_graph.dependenciesOf(done.id));
            defer self.gpa.free(old_deps);

            if (self.dep_graph.setDependencies(self.gpa, done.id, dep_ids.items)) |_| {
                if (self.slots.get(done.id)) |s| {
                    s.has_discovered_deps = (done.discovered_deps.len > 0);
                }
                for (self.dep_graph.dependenciesOf(done.id)) |dep_id| {
                    _ = self.retain(dep_id);
                }
                for (newly_loaded.items) |nid| self.release(nid);
                for (old_deps) |oid| self.release(oid);
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                for (newly_loaded.items) |nid| self.release(nid);
                const err_slot = self.slots.get(done.id) orelse return;
                err_slot.last_error = err;
                self.total_load_failures += 1;
                if (done.is_reload and err_slot.payload != null) {
                    err_slot.state = .ready;
                    self.emitHook(.{
                        .kind = .failed,
                        .id = done.id,
                        .type_id = err_slot.type_id,
                        .path = err_slot.path,
                        .version = err_slot.version,
                        .err_name = @errorName(err),
                    });
                } else {
                    err_slot.state = .failed;
                }
                return;
            }
        }

        const slot = self.slots.get(done.id) orelse return;
        const new_payload = done.payload orelse return;
        done.payload = null; // Transfer ownership to slot.

        if (slot.payload) |old_payload| {
            if (slot.destroyFn) |dfn| dfn(self.gpa, old_payload);
        }
        slot.payload = new_payload;
        slot.destroyFn = done.loader.destroyFn;
        slot.last_error = null;
        slot.version += 1;

        if (done.is_reload or slot.version > 1) {
            self.total_reloads_committed += 1;
        } else {
            self.total_loads_committed += 1;
        }

        if (self.areDependenciesReady(done.id)) {
            slot.state = .ready;
        } else {
            slot.state = .waiting_deps;
        }

        if (done.is_reload) {
            self.emitHook(.{
                .kind = .reloaded,
                .id = done.id,
                .type_id = slot.type_id,
                .path = slot.path,
                .version = slot.version,
            });
            // Notify transitive dependents in topological order.
            if (self.dep_graph.collectTransitiveDependents(self.gpa, done.id)) |dependents| {
                defer self.gpa.free(dependents);
                if (dependents.len > 0) {
                    if (self.dep_graph.topologicalOrder(self.gpa, dependents)) |ordered| {
                        defer self.gpa.free(ordered);
                        for (ordered) |dep_id| {
                            if (self.slots.get(dep_id)) |dep_slot| {
                                self.emitHook(.{
                                    .kind = .reloaded,
                                    .id = dep_id,
                                    .type_id = dep_slot.type_id,
                                    .path = dep_slot.path,
                                    .version = dep_slot.version,
                                });
                            }
                        }
                    } else |err| {
                        core.log.assets.warn("hot-reload topological sort failed: {t}", .{err});
                    }
                }
            } else |err| {
                core.log.assets.warn("hot-reload dependent collection failed: {t}", .{err});
            }
        }
    }

    const PathDepResult = struct {
        id: AssetId,
        newly_loaded: bool,
    };

    fn ensurePathDependency(self: *AssetServer, dep_path: []const u8) !PathDepResult {
        // Match existing loaded asset of any type by path first.
        for (self.slots.slots.items) |slot| {
            if (slot.occupied and std.mem.eql(u8, slot.value.path, dep_path)) {
                return .{ .id = slot.value.id, .newly_loaded = false };
            }
        }
        const h = try self.load(loader_mod.BytesAsset, dep_path);
        return .{ .id = h.id, .newly_loaded = true };
    }

    fn areDependenciesReady(self: *const AssetServer, id: AssetId) bool {
        for (self.dep_graph.dependenciesOf(id)) |dep_id| {
            if (self.state(dep_id) != .ready) return false;
        }
        return true;
    }

    fn promoteWaitingAssets(self: *AssetServer) !void {
        var progress = true;
        while (progress) {
            progress = false;
            for (self.slots.slots.items) |*slot| {
                if (!slot.occupied) continue;
                if (slot.value.state == .waiting_deps) {
                    if (self.areDependenciesReady(slot.value.id)) {
                        slot.value.state = .ready;
                        progress = true;
                    } else {
                        for (self.dep_graph.dependenciesOf(slot.value.id)) |dep_id| {
                            if (self.state(dep_id) == .failed) {
                                slot.value.state = .failed;
                                slot.value.last_error = error.DependencyFailed;
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    fn emitHook(self: *const AssetServer, event: HotReloadEvent) void {
        for (self.hooks.items) |hook| {
            hook.callback(event, hook.ctx);
        }
    }

    /// Blocks until `id` reaches `.ready` or `.failed` (or `timeout_ns` expires).
    pub fn waitUntilReady(self: *AssetServer, id: AssetId, timeout_ns: u64) !AssetState {
        const start = core.compat.now(self.io);
        while (true) {
            try self.update(0.0);
            const st = self.state(id);
            if (st == .ready or st == .failed or st == .unloaded) return st;
            if (core.compat.elapsedNs(start, core.compat.now(self.io)) >= timeout_ns) {
                return error.Timeout;
            }
            core.compat.sleepNs(self.io, 1_000_000);
        }
    }

    /// Blocks until all currently queued/loading assets finish (or `timeout_ns` expires).
    pub fn waitAll(self: *AssetServer, timeout_ns: u64) !void {
        const start = core.compat.now(self.io);
        while (true) {
            try self.update(0.0);
            const st = self.stats();
            if (st.loading_count == 0 and st.in_flight_jobs == 0 and st.pending_jobs == 0 and st.completed_jobs == 0 and st.waiting_deps_count == 0) {
                return;
            }
            if (core.compat.elapsedNs(start, core.compat.now(self.io)) >= timeout_ns) {
                return error.Timeout;
            }
            core.compat.sleepNs(self.io, 1_000_000);
        }
    }

    pub fn stats(self: *AssetServer) AssetStats {
        var out: AssetStats = .{
            .total_loads_committed = self.total_loads_committed,
            .total_reloads_committed = self.total_reloads_committed,
            .total_load_failures = self.total_load_failures,
        };
        for (self.slots.slots.items) |slot| {
            if (!slot.occupied) continue;
            out.total_slots += 1;
            switch (slot.value.state) {
                .ready => out.ready_count += 1,
                .queued, .loading, .reloading => out.loading_count += 1,
                .waiting_deps => out.waiting_deps_count += 1,
                .failed => out.failed_count += 1,
                .unloaded => {},
            }
        }
        self.shared.mutex.lockUncancelable(self.io);
        out.pending_jobs = self.shared.pending.items.len;
        out.completed_jobs = self.shared.completed.items.len;
        out.in_flight_jobs = self.shared.in_flight;
        self.shared.mutex.unlock(self.io);
        return out;
    }
};

test "AssetServer.loadWithPriority boosts pending job priority and stats does not double-count in_flight" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path_low = ".zig-cache/tmp_prio_low.txt";
    const path_mid = ".zig-cache/tmp_prio_mid.txt";
    defer std.Io.Dir.cwd().deleteFile(io, path_low) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_mid) catch {};

    try core.compat.writeFileAll(io, path_low, "low-boosted");
    try core.compat.writeFileAll(io, path_mid, "mid");

    var srv = try AssetServer.init(std.testing.allocator, io, .{ .worker_count = 0 });
    defer srv.deinit();

    const h_low = try srv.loadWithPriority(loader_mod.TextAsset, path_low, .low);
    const h_mid = try srv.loadWithPriority(loader_mod.TextAsset, path_mid, .normal);

    // Boosting h_low to .high updates the pending queue priority, not just slot.priority.
    const h_low_boost = try srv.loadWithPriority(loader_mod.TextAsset, path_low, .high);
    try std.testing.expect(h_low.eql(h_low_boost));

    srv.shared.mutex.lockUncancelable(io);
    const popped_first = srv.shared.popHighestPriorityLocked().?;
    srv.shared.mutex.unlock(io);
    defer srv.gpa.free(popped_first.path);
    try std.testing.expect(popped_first.id.eql(h_low.raw()));
    try std.testing.expectEqual(LoadPriority.high, popped_first.priority);

    // Simulate 1 in-flight job without inflating loading_count past total_slots.
    srv.shared.mutex.lockUncancelable(io);
    srv.shared.in_flight = 1;
    srv.shared.mutex.unlock(io);
    const st = srv.stats();
    try std.testing.expectEqual(@as(usize, 2), st.loading_count);
    try std.testing.expectEqual(@as(usize, 1), st.in_flight_jobs);
    srv.shared.mutex.lockUncancelable(io);
    srv.shared.in_flight = 0;
    srv.shared.mutex.unlock(io);

    srv.release(h_low_boost.raw());
    srv.release(h_low.raw());
    srv.release(h_mid.raw());
}

test "AssetServer.update preserves remaining completed jobs if commitCompletedJob fails mid-batch" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path_a = ".zig-cache/tmp_batch_a.manifest";
    const path_b = ".zig-cache/tmp_batch_b.txt";
    const dep_x = ".zig-cache/tmp_batch_dep.bin";
    defer std.Io.Dir.cwd().deleteFile(io, path_a) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path_b) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, dep_x) catch {};

    try core.compat.writeFileAll(io, dep_x, "dep");
    try core.compat.writeFileAll(io, path_a, "k=v\ndep=.zig-cache/tmp_batch_dep.bin\n");
    try core.compat.writeFileAll(io, path_b, "hello-b");

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const fgpa = failing.allocator();

    var srv = try AssetServer.init(fgpa, io, .{ .worker_count = 0 });
    defer srv.deinit();

    const ha = try srv.load(loader_mod.ManifestAsset, path_a);
    const hb = try srv.load(loader_mod.TextAsset, path_b);

    // Pump jobs into `shared.completed` first without committing.
    try srv.pumpSyncQueue();

    // Inject OOM during update()'s first commitCompletedJob (inside ha's discovered_deps handling).
    failing.fail_index = failing.alloc_index + 2;
    const upd_res = srv.update(0.0);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectError(error.OutOfMemory, upd_res);

    // Neither ha nor hb was dropped; waitAll completes both cleanly!
    try srv.waitAll(2_000_000_000);
    try std.testing.expect(srv.isReady(ha.raw()));
    try std.testing.expect(srv.isReady(hb.raw()));
    try std.testing.expectEqualStrings("hello-b", srv.get(loader_mod.TextAsset, hb).?.text);

    srv.release(ha.raw());
    srv.release(hb.raw());
}
