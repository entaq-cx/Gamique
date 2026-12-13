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

    /// Registers an in-memory asset immediately as `.ready` without touching the filesystem.
    pub fn loadFromMemory(self: *AssetServer, comptime T: type, virtual_path: []const u8, value: T) !AssetHandle(T) {
        const type_id = handle_mod.assetTypeId(T);
        const destroy_fn = if (self.loaders.get(type_id)) |vt| vt.destroyFn else struct {
            fn destroy(gpa: Allocator, ptr: *anyopaque) void {
                const typed: *T = @ptrCast(@alignCast(ptr));
                if (@hasDecl(T, "deinit")) {
                    typed.deinit(gpa);
                }
                gpa.destroy(typed);
            }
        }.destroy;

        if (self.path_map.get(.{ .type_id = type_id, .path = virtual_path })) |existing_id| {
            if (self.slots.get(existing_id)) |slot| {
                slot.ref_count += 1;
                return AssetHandle(T).fromRaw(existing_id);
            }
        }

        const owned_path = try self.gpa.dupe(u8, virtual_path);
        errdefer self.gpa.free(owned_path);

        const boxed = try self.gpa.create(T);
        boxed.* = value;
        errdefer self.gpa.destroy(boxed);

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
        try self.dep_graph.addDependency(self.gpa, asset_id, dep_id);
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
        self.dep_graph.removeNode(self.gpa, id);
        self.watcher.unwatch(id);
        if (self.slots.remove(self.gpa, id)) |removed| {
            if (removed.payload) |p| {
                if (removed.destroyFn) |dfn| dfn(self.gpa, p);
            }
            self.gpa.free(removed.path);
        }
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
        defer {
            for (local_done.items) |*d| d.deinit(self.gpa);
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
        const slot = self.slots.get(done.id) orelse return; // Asset was released while loading.

        if (done.err) |err| {
            slot.last_error = err;
            self.total_load_failures += 1;
            if (done.is_reload and slot.payload != null) {
                // Preserve previous valid asset on hot-reload error!
                slot.state = .ready;
                self.emitHook(.{
                    .kind = .failed,
                    .id = done.id,
                    .type_id = slot.type_id,
                    .path = slot.path,
                    .version = slot.version,
                    .err_name = @errorName(err),
                });
            } else {
                slot.state = .failed;
            }
            return;
        }

        // Wire discovered dependency paths (loading missing BytesAssets if needed).
        if (done.discovered_deps.len > 0) {
            var dep_ids: std.ArrayList(AssetId) = .empty;
            defer dep_ids.deinit(self.gpa);
            for (done.discovered_deps) |dep_path| {
                const dep_id = self.ensurePathDependency(dep_path) catch continue;
                try dep_ids.append(self.gpa, dep_id);
            }
            self.dep_graph.setDependencies(self.gpa, done.id, dep_ids.items) catch |err| {
                slot.last_error = err;
                slot.state = .failed;
                return;
            };
        }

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
            const dependents = try self.dep_graph.collectTransitiveDependents(self.gpa, done.id);
            defer self.gpa.free(dependents);
            if (dependents.len > 0) {
                const ordered = try self.dep_graph.topologicalOrder(self.gpa, dependents);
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
            }
        }
    }

    fn ensurePathDependency(self: *AssetServer, dep_path: []const u8) !AssetId {
        // Match existing loaded asset of any type by path first.
        for (self.slots.slots.items) |slot| {
            if (slot.occupied and std.mem.eql(u8, slot.value.path, dep_path)) {
                return slot.value.id;
            }
        }
        const h = try self.load(loader_mod.BytesAsset, dep_path);
        return h.id;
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
            if (st.loading_count == 0 and st.pending_jobs == 0 and st.completed_jobs == 0 and st.waiting_deps_count == 0) {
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
        out.loading_count += self.shared.in_flight;
        self.shared.mutex.unlock(self.io);
        return out;
    }
};
