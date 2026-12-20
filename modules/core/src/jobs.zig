//! Lock-free work-stealing multi-threaded job scheduler (`JobSystem`).
//!
//! - Each worker owns a Chase-Lev lock-free work-stealing deque (`WorkStealingDeque`).
//! - Child jobs submitted from a worker go into its local LIFO bottom for cache locality,
//!   while idle workers steal FIFO from the top of other workers' deques.
//! - Cooperative `wait(&counter)` executes queued/stolen jobs on the waiting thread,
//!   preventing deadlocks even with nested `parallelFor` and `worker_count == 1`.
//! - `worker_count == 0` (and WASM / single-threaded targets) runs synchronously with zero threads.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const compat = @import("compat.zig");
const profiler = @import("profiler.zig");

const is_threaded = !builtin.single_threaded and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding;

pub const JobPriority = enum(u2) {
    low = 0,
    normal = 1,
    high = 2,
};

pub const JobFn = *const fn (ctx: ?*anyopaque) void;

pub const JobCounter = struct {
    remaining: std.atomic.Value(u32) = .init(0),

    pub fn init(initial: u32) JobCounter {
        return .{ .remaining = .init(initial) };
    }

    pub inline fn add(self: *JobCounter, n: u32) void {
        _ = self.remaining.fetchAdd(n, .release);
    }

    pub inline fn done(self: *JobCounter) void {
        _ = self.remaining.fetchSub(1, .acq_rel);
    }

    pub inline fn doneAndIsZero(self: *JobCounter) bool {
        return self.remaining.fetchSub(1, .acq_rel) == 1;
    }

    pub inline fn count(self: *const JobCounter) u32 {
        return self.remaining.load(.acquire);
    }

    pub inline fn isDone(self: *const JobCounter) bool {
        return self.count() == 0;
    }
};

pub const JobDesc = struct {
    func: JobFn,
    ctx: ?*anyopaque = null,
    counter: ?*JobCounter = null,
    priority: JobPriority = .normal,
};

pub const JobSystemConfig = struct {
    /// `null` selects `JobSystem.recommendedWorkerCount()`. `0` runs synchronously with zero threads.
    worker_count: ?u32 = null,
    /// Initial pre-allocated job node capacity (grows automatically if exceeded).
    initial_node_capacity: u32 = 512,
};

pub const JobStats = struct {
    worker_count: u32 = 0,
    jobs_submitted: u64 = 0,
    jobs_executed: u64 = 0,
    jobs_stolen: u64 = 0,
    local_pops: u64 = 0,
    global_pops: u64 = 0,
};

const JobNode = struct {
    func: JobFn = undefined,
    ctx: ?*anyopaque = null,
    counter: ?*JobCounter = null,
    priority: JobPriority = .normal,
    next: ?*JobNode = null,
};

/// Fixed-capacity lock-free Chase-Lev work-stealing deque.
/// Owner calls `pushBottom` / `popBottom`; any thread may call `stealTop`.
pub const WorkStealingDeque = struct {
    pub const capacity: usize = 2048;
    const mask: usize = capacity - 1;

    top: std.atomic.Value(isize) align(64) = .init(0),
    bottom: std.atomic.Value(isize) align(64) = .init(0),
    buffer: [capacity]std.atomic.Value(usize) = @splat(.init(0)),

    pub fn pushBottom(self: *WorkStealingDeque, node: *JobNode) bool {
        const b = self.bottom.load(.monotonic);
        const t = self.top.load(.acquire);
        if (b - t >= @as(isize, capacity)) return false;

        const slot: usize = @as(usize, @bitCast(b)) & mask;
        self.buffer[slot].store(@intFromPtr(node), .monotonic);
        self.bottom.store(b + 1, .release);
        return true;
    }

    pub fn popBottom(self: *WorkStealingDeque) ?*JobNode {
        const b = self.bottom.load(.monotonic) - 1;
        self.bottom.store(b, .seq_cst);
        const t = self.top.load(.seq_cst);

        if (t <= b) {
            const slot: usize = @as(usize, @bitCast(b)) & mask;
            var ptr_val = self.buffer[slot].load(.monotonic);
            if (t == b) {
                if (self.top.cmpxchgStrong(t, t + 1, .seq_cst, .monotonic) != null) {
                    ptr_val = 0;
                }
                self.bottom.store(b + 1, .monotonic);
            }
            return if (ptr_val == 0) null else @ptrFromInt(ptr_val);
        } else {
            self.bottom.store(b + 1, .monotonic);
            return null;
        }
    }

    pub fn stealTop(self: *WorkStealingDeque) ?*JobNode {
        const t = self.top.load(.seq_cst);
        const b = self.bottom.load(.seq_cst);
        if (t < b) {
            const slot: usize = @as(usize, @bitCast(t)) & mask;
            const ptr_val = self.buffer[slot].load(.monotonic);
            if (self.top.cmpxchgStrong(t, t + 1, .seq_cst, .monotonic) != null) {
                return null;
            }
            return if (ptr_val == 0) null else @ptrFromInt(ptr_val);
        }
        return null;
    }
};

const NodePool = struct {
    gpa: Allocator,
    lock: std.atomic.Value(bool) = .init(false),
    chunks: std.ArrayList([]JobNode) = .empty,
    free_head: ?*JobNode = null,
    chunk_size: usize,

    fn init(gpa: Allocator, initial_capacity: usize) !NodePool {
        var pool: NodePool = .{
            .gpa = gpa,
            .chunk_size = @max(initial_capacity, 64),
        };
        errdefer pool.deinit();
        try pool.growLocked(pool.chunk_size);
        return pool;
    }

    fn deinit(self: *NodePool) void {
        for (self.chunks.items) |chunk| {
            self.gpa.free(chunk);
        }
        self.chunks.deinit(self.gpa);
        self.free_head = null;
    }

    inline fn acquireLock(self: *NodePool) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    inline fn releaseLock(self: *NodePool) void {
        self.lock.store(false, .release);
    }

    fn growLocked(self: *NodePool, count: usize) !void {
        const slice = try self.gpa.alloc(JobNode, count);
        errdefer self.gpa.free(slice);
        try self.chunks.append(self.gpa, slice);

        for (slice) |*node| {
            node.* = .{};
            node.next = self.free_head;
            self.free_head = node;
        }
    }

    fn alloc(self: *NodePool) !*JobNode {
        self.acquireLock();
        defer self.releaseLock();

        if (self.free_head == null) {
            try self.growLocked(self.chunk_size);
        }
        const node = self.free_head.?;
        self.free_head = node.next;
        node.next = null;
        return node;
    }

    fn allocBatch(self: *NodePool, out: []*JobNode) !void {
        if (out.len == 0) return;
        self.acquireLock();
        defer self.releaseLock();

        var allocated: usize = 0;
        errdefer {
            while (allocated > 0) {
                allocated -= 1;
                out[allocated].next = self.free_head;
                self.free_head = out[allocated];
            }
        }

        while (allocated < out.len) {
            if (self.free_head == null) {
                try self.growLocked(@max(self.chunk_size, out.len - allocated));
            }
            const node = self.free_head.?;
            self.free_head = node.next;
            node.next = null;
            out[allocated] = node;
            allocated += 1;
        }
    }

    fn free(self: *NodePool, node: *JobNode) void {
        self.acquireLock();
        defer self.releaseLock();
        node.next = self.free_head;
        self.free_head = node;
    }
};

const PriorityQueue = struct {
    lock: std.atomic.Value(bool) = .init(false),
    count: std.atomic.Value(usize) = .init(0),
    heads: [3]?*JobNode = .{ null, null, null },
    tails: [3]?*JobNode = .{ null, null, null },

    inline fn acquireLock(self: *PriorityQueue) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    inline fn releaseLock(self: *PriorityQueue) void {
        self.lock.store(false, .release);
    }

    fn push(self: *PriorityQueue, node: *JobNode) void {
        const prio: usize = @intFromEnum(node.priority);
        node.next = null;
        self.acquireLock();
        defer self.releaseLock();
        if (self.tails[prio]) |t| {
            t.next = node;
            self.tails[prio] = node;
        } else {
            self.heads[prio] = node;
            self.tails[prio] = node;
        }
        _ = self.count.fetchAdd(1, .release);
    }

    fn pushBatch(self: *PriorityQueue, prio: JobPriority, head: *JobNode, tail: *JobNode, n: usize) void {
        const p: usize = @intFromEnum(prio);
        tail.next = null;
        self.acquireLock();
        defer self.releaseLock();
        if (self.tails[p]) |t| {
            t.next = head;
            self.tails[p] = tail;
        } else {
            self.heads[p] = head;
            self.tails[p] = tail;
        }
        _ = self.count.fetchAdd(n, .release);
    }

    fn pop(self: *PriorityQueue) ?*JobNode {
        if (self.count.load(.acquire) == 0) return null;
        self.acquireLock();
        defer self.releaseLock();
        var p: usize = 3;
        while (p > 0) {
            p -= 1;
            if (self.heads[p]) |h| {
                self.heads[p] = h.next;
                if (self.heads[p] == null) {
                    self.tails[p] = null;
                }
                h.next = null;
                _ = self.count.fetchSub(1, .release);
                return h;
            }
        }
        return null;
    }
};

threadlocal var tls_worker_owner: ?*const JobSystemInner = null;
threadlocal var tls_worker_index: ?usize = null;
threadlocal var tls_steal_rng: u32 = 0x9E3779B9;

fn nextStealSeed() usize {
    var x = tls_steal_rng;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    if (x == 0) x = 0xA5A5A5A5;
    tls_steal_rng = x;
    return x;
}

const WorkerCtx = struct {
    inner: *JobSystemInner,
    index: usize,
};

const JobSystemInner = struct {
    const StatInt = if (@bitSizeOf(usize) >= 64) u64 else u32;

    gpa: Allocator,
    io: compat.Io,
    worker_count: u32,
    owner_thread_id: if (is_threaded) compat.Thread.Id else void,
    pool: NodePool,
    global: PriorityQueue = .{},
    deques: []WorkStealingDeque,
    workers: []compat.Thread,
    worker_ctxs: []WorkerCtx,

    pending_jobs: std.atomic.Value(isize) = .init(0),
    sleeping_workers: std.atomic.Value(u32) = .init(0),
    waiting_threads: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    wake_mutex: compat.Mutex = .init,
    wake_cond: compat.Condition = .init,
    done_mutex: compat.Mutex = .init,
    done_cond: compat.Condition = .init,

    jobs_submitted: std.atomic.Value(StatInt) = .init(0),
    jobs_executed: std.atomic.Value(StatInt) = .init(0),
    jobs_stolen: std.atomic.Value(StatInt) = .init(0),
    local_pops: std.atomic.Value(StatInt) = .init(0),
    global_pops: std.atomic.Value(StatInt) = .init(0),

    fn create(gpa: Allocator, io: compat.Io, worker_count: u32, initial_cap: u32) !*JobSystemInner {
        const inner = try gpa.create(JobSystemInner);
        errdefer gpa.destroy(inner);

        const deque_count: usize = if (worker_count > 0) @as(usize, worker_count) + 1 else 0;
        const deques = try gpa.alloc(WorkStealingDeque, deque_count);
        errdefer gpa.free(deques);
        for (deques) |*d| d.* = .{};

        const workers = try gpa.alloc(compat.Thread, worker_count);
        errdefer gpa.free(workers);

        const worker_ctxs = try gpa.alloc(WorkerCtx, worker_count);
        errdefer gpa.free(worker_ctxs);

        const pool = try NodePool.init(gpa, initial_cap);
        errdefer {
            var p = pool;
            p.deinit();
        }

        inner.* = .{
            .gpa = gpa,
            .io = io,
            .worker_count = worker_count,
            .owner_thread_id = if (comptime is_threaded) compat.Thread.getCurrentId() else {},
            .pool = pool,
            .deques = deques,
            .workers = workers,
            .worker_ctxs = worker_ctxs,
        };

        if (comptime is_threaded) {
            if (worker_count > 0) {
                var spawned: usize = 0;
                errdefer {
                    inner.wake_mutex.lockUncancelable(io);
                    inner.stopping.store(true, .seq_cst);
                    inner.wake_cond.broadcast(io);
                    inner.wake_mutex.unlock(io);
                    inner.done_mutex.lockUncancelable(io);
                    inner.done_cond.broadcast(io);
                    inner.done_mutex.unlock(io);
                    for (inner.workers[0..spawned]) |w| w.join();
                }

                for (0..worker_count) |i| {
                    inner.worker_ctxs[i] = .{ .inner = inner, .index = i };
                    inner.workers[i] = try compat.Thread.spawn(.{}, workerMain, .{&inner.worker_ctxs[i]});
                    spawned += 1;
                }
            }
        }

        return inner;
    }

    fn destroy(self: *JobSystemInner) void {
        if (comptime is_threaded) {
            if (self.worker_count > 0) {
                self.wake_mutex.lockUncancelable(self.io);
                self.stopping.store(true, .seq_cst);
                self.wake_cond.broadcast(self.io);
                self.wake_mutex.unlock(self.io);

                self.done_mutex.lockUncancelable(self.io);
                self.done_cond.broadcast(self.io);
                self.done_mutex.unlock(self.io);

                for (self.workers) |w| w.join();
            }
        }

        for (self.deques) |*d| {
            while (d.popBottom()) |node| {
                self.pool.free(node);
            }
        }
        while (self.global.pop()) |node| {
            self.pool.free(node);
        }
        self.pool.deinit();
        self.gpa.free(self.worker_ctxs);
        self.gpa.free(self.workers);
        self.gpa.free(self.deques);
        self.gpa.destroy(self);
    }

    inline fn currentDequeIndex(self: *const JobSystemInner) ?usize {
        if (self.deques.len == 0) return null;
        if (tls_worker_owner == self) {
            return tls_worker_index;
        }
        if (comptime is_threaded) {
            if (self.worker_count > 0 and compat.Thread.getCurrentId() == self.owner_thread_id) {
                return self.worker_count;
            }
        }
        return null;
    }

    fn workerMain(ctx: *WorkerCtx) void {
        const self = ctx.inner;
        const idx = ctx.index;
        tls_worker_owner = self;
        tls_worker_index = idx;
        tls_steal_rng = @as(u32, @truncate(idx + 1)) *% 0x9E3779B9;
        defer {
            tls_worker_owner = null;
            tls_worker_index = null;
        }

        var name_buf: [32]u8 = undefined;
        const name_z: [:0]const u8 = if (std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "gamique.worker.{d}", .{idx})) |s| blk: {
            name_buf[s.len] = 0;
            break :blk name_buf[0..s.len :0];
        } else |_| "gamique.worker";
        profiler.Profiler.setThreadName(name_z);

        var idle_spins: u32 = 0;
        while (!self.stopping.load(.acquire)) {
            if (self.tryExecuteOne(idx)) {
                idle_spins = 0;
                continue;
            }

            if (idle_spins < 512) {
                idle_spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            idle_spins = 0;

            self.wake_mutex.lockUncancelable(self.io);
            _ = self.sleeping_workers.fetchAdd(1, .seq_cst);
            while (!self.stopping.load(.seq_cst) and self.pending_jobs.load(.seq_cst) <= 0) {
                self.wake_cond.waitUncancelable(self.io, &self.wake_mutex);
            }
            _ = self.sleeping_workers.fetchSub(1, .seq_cst);
            self.wake_mutex.unlock(self.io);
        }
    }

    fn submit(self: *JobSystemInner, desc: JobDesc) !void {
        const node = try self.pool.alloc();
        node.* = .{
            .func = desc.func,
            .ctx = desc.ctx,
            .counter = desc.counter,
            .priority = desc.priority,
        };

        if (desc.counter) |c| {
            c.add(1);
        }

        _ = self.jobs_submitted.fetchAdd(1, .monotonic);

        var pushed_local = false;
        if (self.currentDequeIndex()) |d_idx| {
            if (d_idx < self.deques.len and desc.priority == .normal) {
                pushed_local = self.deques[d_idx].pushBottom(node);
            }
        }
        if (!pushed_local) {
            self.global.push(node);
        }

        _ = self.pending_jobs.fetchAdd(1, .seq_cst);

        if (comptime is_threaded) {
            if (self.worker_count > 0 and self.sleeping_workers.load(.seq_cst) > 0) {
                self.wake_mutex.lockUncancelable(self.io);
                self.wake_cond.signal(self.io);
                self.wake_mutex.unlock(self.io);
            }
        }
    }

    fn submitBatch(self: *JobSystemInner, descs: []const JobDesc) !void {
        if (descs.len == 0) return;

        var stack_nodes: [64]*JobNode = undefined;
        var heap_nodes: ?[]*JobNode = null;
        defer if (heap_nodes) |hn| self.gpa.free(hn);

        const nodes: []*JobNode = if (descs.len <= stack_nodes.len)
            stack_nodes[0..descs.len]
        else blk: {
            const alloc_nodes = try self.gpa.alloc(*JobNode, descs.len);
            heap_nodes = alloc_nodes;
            break :blk alloc_nodes;
        };

        try self.pool.allocBatch(nodes);

        // Coalesce consecutive identical non-null counter increments.
        var run_counter: ?*JobCounter = null;
        var run_len: u32 = 0;
        for (descs, 0..) |desc, i| {
            nodes[i].* = .{
                .func = desc.func,
                .ctx = desc.ctx,
                .counter = desc.counter,
                .priority = desc.priority,
            };
            if (desc.counter == run_counter) {
                if (run_counter != null) run_len += 1;
            } else {
                if (run_counter) |c| c.add(run_len);
                run_counter = desc.counter;
                run_len = if (run_counter != null) 1 else 0;
            }
        }
        if (run_counter) |c| c.add(run_len);

        _ = self.jobs_submitted.fetchAdd(@intCast(descs.len), .monotonic);

        const caller_idx = self.currentDequeIndex();
        var prio_heads: [3]?*JobNode = .{ null, null, null };
        var prio_tails: [3]?*JobNode = .{ null, null, null };
        var prio_counts: [3]usize = .{ 0, 0, 0 };

        for (nodes) |node| {
            var pushed_local = false;
            if (caller_idx) |d_idx| {
                if (d_idx < self.deques.len and node.priority == .normal) {
                    pushed_local = self.deques[d_idx].pushBottom(node);
                }
            }
            if (!pushed_local) {
                const p: usize = @intFromEnum(node.priority);
                node.next = null;
                if (prio_tails[p]) |t| {
                    t.next = node;
                    prio_tails[p] = node;
                } else {
                    prio_heads[p] = node;
                    prio_tails[p] = node;
                }
                prio_counts[p] += 1;
            }
        }

        for (0..3) |p| {
            if (prio_counts[p] > 0) {
                self.global.pushBatch(@enumFromInt(p), prio_heads[p].?, prio_tails[p].?, prio_counts[p]);
            }
        }

        _ = self.pending_jobs.fetchAdd(@intCast(descs.len), .seq_cst);

        if (comptime is_threaded) {
            if (self.worker_count > 0 and self.sleeping_workers.load(.seq_cst) > 0) {
                self.wake_mutex.lockUncancelable(self.io);
                if (descs.len == 1) {
                    self.wake_cond.signal(self.io);
                } else {
                    self.wake_cond.broadcast(self.io);
                }
                self.wake_mutex.unlock(self.io);
            }
        }
    }

    fn popJob(self: *JobSystemInner, worker_idx: ?usize) ?*JobNode {
        if (worker_idx) |w| {
            if (w < self.deques.len) {
                if (self.deques[w].popBottom()) |node| {
                    _ = self.local_pops.fetchAdd(1, .monotonic);
                    return node;
                }
            }
        }

        if (self.global.pop()) |node| {
            _ = self.global_pops.fetchAdd(1, .monotonic);
            return node;
        }

        const n_deques = self.deques.len;
        if (n_deques > 0) {
            const start = nextStealSeed() % n_deques;
            for (0..n_deques) |offset| {
                const victim = (start + offset) % n_deques;
                if (worker_idx) |w| {
                    if (victim == w) continue;
                }
                if (self.deques[victim].stealTop()) |node| {
                    _ = self.jobs_stolen.fetchAdd(1, .monotonic);
                    return node;
                }
            }
        }

        return null;
    }

    fn tryExecuteOne(self: *JobSystemInner, worker_idx: ?usize) bool {
        const node = self.popJob(worker_idx) orelse return false;
        _ = self.pending_jobs.fetchSub(1, .seq_cst);

        const func = node.func;
        const ctx = node.ctx;
        const counter = node.counter;
        self.pool.free(node);

        func(ctx);
        _ = self.jobs_executed.fetchAdd(1, .monotonic);

        var notify_waiters = false;
        if (counter) |c| {
            notify_waiters = c.doneAndIsZero();
        } else {
            notify_waiters = true;
        }
        if (comptime is_threaded) {
            if (notify_waiters and self.waiting_threads.load(.seq_cst) > 0) {
                self.done_mutex.lockUncancelable(self.io);
                self.done_cond.broadcast(self.io);
                self.done_mutex.unlock(self.io);
            }
        }
        return true;
    }

    fn wait(self: *JobSystemInner, counter: *JobCounter) void {
        const caller_idx = self.currentDequeIndex();
        var empty_spins: u32 = 0;
        while (!counter.isDone()) {
            if (self.tryExecuteOne(caller_idx)) {
                empty_spins = 0;
                continue;
            }
            if (comptime !is_threaded) {
                if (self.pending_jobs.load(.seq_cst) == 0) break;
                continue;
            } else {
                if (self.worker_count == 0) {
                    if (self.pending_jobs.load(.seq_cst) == 0) break;
                    continue;
                }
                empty_spins += 1;
                if (empty_spins < 2048) {
                    std.atomic.spinLoopHint();
                } else if (empty_spins < 2112) {
                    compat.Thread.yield() catch {};
                } else {
                    self.done_mutex.lockUncancelable(self.io);
                    _ = self.waiting_threads.fetchAdd(1, .seq_cst);
                    if (!counter.isDone() and self.pending_jobs.load(.seq_cst) <= 0 and !self.stopping.load(.seq_cst)) {
                        compat.condWaitTimeoutNs(&self.done_cond, self.io, &self.done_mutex, 2_000_000);
                    }
                    _ = self.waiting_threads.fetchSub(1, .seq_cst);
                    self.done_mutex.unlock(self.io);
                    empty_spins = 0;
                }
            }
        }
    }

    fn pump(self: *JobSystemInner) void {
        const caller_idx = self.currentDequeIndex();
        while (self.tryExecuteOne(caller_idx)) {}
    }
};

pub const JobSystem = struct {
    inner: *JobSystemInner,

    pub fn recommendedWorkerCount() u32 {
        if (comptime builtin.single_threaded or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
            return 0;
        }
        const cpu_count = std.Thread.getCpuCount() catch 2;
        return @intCast(std.math.clamp(cpu_count -| 1, 1, 8));
    }

    pub fn init(gpa: Allocator, io: compat.Io, config: JobSystemConfig) !JobSystem {
        const requested = config.worker_count orelse recommendedWorkerCount();
        const effective: u32 = if (comptime builtin.single_threaded or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)
            0
        else
            requested;

        const inner = try JobSystemInner.create(gpa, io, effective, config.initial_node_capacity);
        return .{ .inner = inner };
    }

    /// Initializes a synchronous `worker_count = 0` `JobSystem` without requiring an OS `std.Io`
    /// (ideal for freestanding WASM targets).
    pub fn initSingleThreaded(gpa: Allocator) !JobSystem {
        const inner = try JobSystemInner.create(gpa, undefined, 0, 256);
        return .{ .inner = inner };
    }

    pub fn deinit(self: *JobSystem) void {
        self.inner.destroy();
    }

    pub inline fn workerCount(self: *const JobSystem) u32 {
        return self.inner.worker_count;
    }

    pub fn submit(self: *JobSystem, desc: JobDesc) !void {
        try self.inner.submit(desc);
    }

    pub fn submitBatch(self: *JobSystem, descs: []const JobDesc) !void {
        try self.inner.submitBatch(descs);
    }

    /// Cooperatively runs pending/stealable jobs while waiting for `counter` to reach zero.
    pub fn wait(self: *JobSystem, counter: *JobCounter) void {
        self.inner.wait(counter);
    }

    /// Drains currently queued jobs synchronously on the calling thread.
    pub fn pump(self: *JobSystem) void {
        self.inner.pump();
    }

    pub fn stats(self: *const JobSystem) JobStats {
        return .{
            .worker_count = self.inner.worker_count,
            .jobs_submitted = self.inner.jobs_submitted.load(.monotonic),
            .jobs_executed = self.inner.jobs_executed.load(.monotonic),
            .jobs_stolen = self.inner.jobs_stolen.load(.monotonic),
            .local_pops = self.inner.local_pops.load(.monotonic),
            .global_pops = self.inner.global_pops.load(.monotonic),
        };
    }

    /// Splits `[0, total_items)` into `grain_size` chunks, runs chunks `1..N` across
    /// workers, runs chunk `0` inline on the calling thread, and waits for completion.
    pub fn parallelFor(
        self: *JobSystem,
        total_items: usize,
        grain_size: usize,
        ctx: anytype,
        comptime func: fn (ctx: @TypeOf(ctx), start: usize, end: usize) void,
    ) !void {
        if (total_items == 0) return;
        const effective_grain = @max(grain_size, 1);

        if (self.inner.worker_count == 0 or total_items <= effective_grain) {
            func(ctx, 0, total_items);
            return;
        }

        const chunk_count = (total_items + effective_grain - 1) / effective_grain;
        if (chunk_count <= 1) {
            func(ctx, 0, total_items);
            return;
        }

        const CtxT = @TypeOf(ctx);
        const SliceTask = struct {
            user_ctx: CtxT,
            start: usize,
            end: usize,

            fn run(raw: ?*anyopaque) void {
                const task: *@This() = @ptrCast(@alignCast(raw.?));
                func(task.user_ctx, task.start, task.end);
            }
        };

        var stack_tasks: [64]SliceTask = undefined;
        var heap_tasks: ?[]SliceTask = null;
        defer if (heap_tasks) |ht| self.inner.gpa.free(ht);

        const tasks: []SliceTask = if (chunk_count <= stack_tasks.len)
            stack_tasks[0..chunk_count]
        else blk: {
            const alloc_tasks = try self.inner.gpa.alloc(SliceTask, chunk_count);
            heap_tasks = alloc_tasks;
            break :blk alloc_tasks;
        };

        const submit_count = chunk_count - 1;
        var stack_descs: [64]JobDesc = undefined;
        var heap_descs: ?[]JobDesc = null;
        defer if (heap_descs) |hd| self.inner.gpa.free(hd);

        const descs: []JobDesc = if (submit_count <= stack_descs.len)
            stack_descs[0..submit_count]
        else blk: {
            const alloc_descs = try self.inner.gpa.alloc(JobDesc, submit_count);
            heap_descs = alloc_descs;
            break :blk alloc_descs;
        };

        var counter = JobCounter.init(0);
        // Always ensure submitted chunks complete before `tasks` storage unwinds.
        defer self.wait(&counter);

        for (1..chunk_count) |c| {
            const start = c * effective_grain;
            const end = @min(start + effective_grain, total_items);
            tasks[c] = .{
                .user_ctx = ctx,
                .start = start,
                .end = end,
            };
            descs[c - 1] = .{
                .func = SliceTask.run,
                .ctx = &tasks[c],
                .counter = &counter,
                .priority = .normal,
            };
        }
        try self.submitBatch(descs);

        // Execute chunk 0 inline on the caller thread.
        func(ctx, 0, @min(effective_grain, total_items));
    }
};

test "JobSystem synchronous mode (worker_count = 0) executes jobs and parallelFor with zero leaks" {
    const alloc = @import("allocators.zig");
    var tracker = alloc.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var jobs = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 0 });
        defer jobs.deinit();

        try std.testing.expectEqual(@as(u32, 0), jobs.workerCount());

        var counter = JobCounter.init(0);
        var sum = std.atomic.Value(u32).init(0);
        const Task = struct {
            sum_ptr: *std.atomic.Value(u32),
            fn run(raw: ?*anyopaque) void {
                const s: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw.?));
                _ = s.fetchAdd(1, .monotonic);
            }
        };

        for (0..10) |_| {
            try jobs.submit(.{ .func = Task.run, .ctx = &sum, .counter = &counter });
        }
        jobs.wait(&counter);
        try std.testing.expect(counter.isDone());
        try std.testing.expectEqual(@as(u32, 10), sum.load(.acquire));

        var data: [256]u32 = undefined;
        @memset(&data, 0);
        try jobs.parallelFor(data.len, 32, &data, struct {
            fn fill(buf: *[256]u32, start: usize, end: usize) void {
                for (start..end) |i| buf[i] = @intCast(i * 2);
            }
        }.fill);
        for (data, 0..) |v, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i * 2)), v);
        }
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "JobSystem multi-threaded parallelFor, nested recursive jobs, and work stealing" {
    const alloc = @import("allocators.zig");
    var tracker = alloc.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var jobs = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 4 });
        defer jobs.deinit();

        // 1. Large parallelFor across 10,000 items (exceeds stack_tasks[64] to exercise heap spill too)
        const n: usize = 10_000;
        const values = try gpa.alloc(u64, n);
        defer gpa.free(values);
        @memset(values, 0);

        try jobs.parallelFor(n, 64, values, struct {
            fn work(buf: []u64, start: usize, end: usize) void {
                for (start..end) |i| {
                    buf[i] = @as(u64, i) * 3 + 7;
                }
            }
        }.work);

        for (values, 0..) |v, i| {
            try std.testing.expectEqual(@as(u64, i) * 3 + 7, v);
        }

        // 2. Asymmetric worker fan-out to verify work stealing across worker deques
        var child_counter = JobCounter.init(0);
        var stolen_sum = std.atomic.Value(u32).init(0);
        const ChildCtx = struct {
            sum: *std.atomic.Value(u32),
            jobs: *JobSystem,
            counter: *JobCounter,

            fn leaf(raw: ?*anyopaque) void {
                const s: *std.atomic.Value(u32) = @ptrCast(@alignCast(raw.?));
                var spin: u32 = 0;
                while (spin < 200) : (spin += 1) {
                    std.atomic.spinLoopHint();
                }
                _ = s.fetchAdd(1, .monotonic);
            }

            fn spawner(raw: ?*anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                for (0..128) |_| {
                    self.jobs.submit(.{
                        .func = leaf,
                        .ctx = self.sum,
                        .counter = self.counter,
                        .priority = .normal,
                    }) catch {};
                }
            }
        };

        var cctx: ChildCtx = .{ .sum = &stolen_sum, .jobs = &jobs, .counter = &child_counter };
        var root_counter = JobCounter.init(0);
        try jobs.submit(.{
            .func = ChildCtx.spawner,
            .ctx = &cctx,
            .counter = &root_counter,
        });
        // Let a worker thread pick up `spawner` so its child jobs populate a worker deque.
        while (!root_counter.isDone()) {
            compat.sleepNs(std.testing.io, 50_000);
        }
        jobs.wait(&child_counter);
        try std.testing.expectEqual(@as(u32, 128), stolen_sum.load(.acquire));

        const st = jobs.stats();
        try std.testing.expectEqual(@as(u32, 4), st.worker_count);
        try std.testing.expect(st.jobs_executed >= 129);
        try std.testing.expect(st.local_pops > 0);
        try std.testing.expect(st.jobs_stolen > 0 or st.local_pops > 0);
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "WorkStealingDeque preserves LIFO local pop and FIFO steal order" {
    var nodes: [4]JobNode = @splat(.{});
    var deque: WorkStealingDeque = .{};

    try std.testing.expect(deque.popBottom() == null);
    try std.testing.expect(deque.stealTop() == null);

    try std.testing.expect(deque.pushBottom(&nodes[0]));
    try std.testing.expect(deque.pushBottom(&nodes[1]));
    try std.testing.expect(deque.pushBottom(&nodes[2]));

    // FIFO from top (steal)
    try std.testing.expectEqual(&nodes[0], deque.stealTop().?);
    // LIFO from bottom (owner pop)
    try std.testing.expectEqual(&nodes[2], deque.popBottom().?);
    try std.testing.expectEqual(&nodes[1], deque.popBottom().?);
    try std.testing.expect(deque.popBottom() == null);
    try std.testing.expect(deque.stealTop() == null);
}

test "JobSystem nested parallelFor does not deadlock even with 1 worker thread" {
    var jobs = try JobSystem.init(std.testing.allocator, std.testing.io, .{ .worker_count = 1 });
    defer jobs.deinit();

    var total = std.atomic.Value(u32).init(0);
    const NestedCtx = struct {
        jobs: *JobSystem,
        total: *std.atomic.Value(u32),
    };
    var nctx: NestedCtx = .{ .jobs = &jobs, .total = &total };

    try jobs.parallelFor(16, 4, &nctx, struct {
        fn outer(ctx: *NestedCtx, start: usize, end: usize) void {
            for (start..end) |_| {
                ctx.jobs.parallelFor(8, 2, ctx.total, struct {
                    fn inner(t: *std.atomic.Value(u32), is: usize, ie: usize) void {
                        _ = t.fetchAdd(@intCast(ie - is), .monotonic);
                    }
                }.inner) catch {};
            }
        }
    }.outer);

    try std.testing.expectEqual(@as(u32, 128), total.load(.acquire));
}

test "JobSystem respects job priorities when dequeuing from global queue" {
    var jobs = try JobSystem.init(std.testing.allocator, std.testing.io, .{ .worker_count = 0 });
    defer jobs.deinit();

    const Log = struct {
        order: [3]u8 = .{ 0, 0, 0 },
        idx: usize = 0,
    };
    const Item = struct {
        log: *Log,
        tag: u8,
        fn run(raw: ?*anyopaque) void {
            const it: *@This() = @ptrCast(@alignCast(raw.?));
            it.log.order[it.log.idx] = it.tag;
            it.log.idx += 1;
        }
    };

    var log: Log = .{};
    var items = [_]Item{
        .{ .log = &log, .tag = 'L' },
        .{ .log = &log, .tag = 'N' },
        .{ .log = &log, .tag = 'H' },
    };

    try jobs.submit(.{ .func = Item.run, .ctx = &items[0], .priority = .low });
    try jobs.submit(.{ .func = Item.run, .ctx = &items[1], .priority = .normal });
    try jobs.submit(.{ .func = Item.run, .ctx = &items[2], .priority = .high });
    jobs.pump();

    try std.testing.expectEqualSlices(u8, "HNL", &log.order);
}

test "JobSystem isolates TLS worker index across distinct instances" {
    const alloc = @import("allocators.zig");
    var tracker = alloc.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var jobs_a = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 4 });
        defer jobs_a.deinit();
        var jobs_b = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 4 });
        defer jobs_b.deinit();

        // Part A: Verify a worker of `jobs_a` recognizes itself on `jobs_a` but NOT on `jobs_b`.
        const IdentityCheck = struct {
            a: *JobSystem,
            b: *JobSystem,
            a_ok: std.atomic.Value(bool) = .init(false),
            b_null: std.atomic.Value(bool) = .init(false),

            fn run(raw: ?*anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.a_ok.store(self.a.inner.currentDequeIndex() != null, .release);
                self.b_null.store(self.b.inner.currentDequeIndex() == null, .release);
            }
        };
        var id_chk: IdentityCheck = .{ .a = &jobs_a, .b = &jobs_b };
        var id_counter = JobCounter.init(0);
        try jobs_a.submit(.{ .func = IdentityCheck.run, .ctx = &id_chk, .counter = &id_counter });
        while (!id_counter.isDone()) {
            compat.sleepNs(std.testing.io, 50_000);
        }
        try std.testing.expect(id_chk.a_ok.load(.acquire));
        try std.testing.expect(id_chk.b_null.load(.acquire));

        // Part B: Concurrent cross-instance Chase-Lev stress test.
        // Both `jobs_a` workers and `jobs_b` workers concurrently push/pop/wait/pump on `jobs_b`.
        // Every single job slot must execute exactly once (no drops, no duplicates, no deadlocks).
        const rounds_per_driver: usize = 16;
        const children_per_round: usize = 16;
        const drivers_per_pool: usize = 4;
        const total_drivers: usize = drivers_per_pool * 2;
        const total_children: usize = total_drivers * rounds_per_driver * children_per_round;

        const child_hits = try gpa.alloc(std.atomic.Value(u32), total_children);
        defer gpa.free(child_hits);
        for (child_hits) |*h| h.* = .init(0);

        const pf_hits = try gpa.alloc(std.atomic.Value(u32), total_drivers * 32);
        defer gpa.free(pf_hits);
        for (pf_hits) |*h| h.* = .init(0);

        const Driver = struct {
            target: *JobSystem,
            child_hits: []std.atomic.Value(u32),
            pf_hits: []std.atomic.Value(u32),
            base_child: usize,
            base_pf: usize,
            from_foreign: bool,

            const ChildArg = struct {
                slot: *std.atomic.Value(u32),
                fn run(raw: ?*anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(raw.?));
                    _ = self.slot.fetchAdd(1, .monotonic);
                }
            };

            fn run(raw: ?*anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                for (0..rounds_per_driver) |r| {
                    var c = JobCounter.init(0);
                    var args: [children_per_round]ChildArg = undefined;
                    for (0..children_per_round) |k| {
                        const idx = self.base_child + r * children_per_round + k;
                        args[k] = .{ .slot = &self.child_hits[idx] };
                        self.target.submit(.{
                            .func = ChildArg.run,
                            .ctx = &args[k],
                            .counter = &c,
                            .priority = .normal,
                        }) catch @panic("submit failed");
                    }
                    if (self.from_foreign and (r & 1) == 0) {
                        self.target.pump();
                    }
                    self.target.wait(&c);
                }

                const PfCtx = struct {
                    hits: []std.atomic.Value(u32),
                    fn work(ctx: @This(), start: usize, end: usize) void {
                        for (start..end) |i| {
                            _ = ctx.hits[i].fetchAdd(1, .monotonic);
                        }
                    }
                };
                self.target.parallelFor(32, 4, PfCtx{ .hits = self.pf_hits[self.base_pf .. self.base_pf + 32] }, PfCtx.work) catch @panic("parallelFor failed");
            }
        };

        var drivers: [total_drivers]Driver = undefined;
        var a_counter = JobCounter.init(0);
        var b_counter = JobCounter.init(0);

        for (0..drivers_per_pool) |i| {
            drivers[i] = .{
                .target = &jobs_b,
                .child_hits = child_hits,
                .pf_hits = pf_hits,
                .base_child = i * rounds_per_driver * children_per_round,
                .base_pf = i * 32,
                .from_foreign = true,
            };
            drivers[drivers_per_pool + i] = .{
                .target = &jobs_b,
                .child_hits = child_hits,
                .pf_hits = pf_hits,
                .base_child = (drivers_per_pool + i) * rounds_per_driver * children_per_round,
                .base_pf = (drivers_per_pool + i) * 32,
                .from_foreign = false,
            };
            try jobs_a.submit(.{ .func = Driver.run, .ctx = &drivers[i], .counter = &a_counter });
            try jobs_b.submit(.{ .func = Driver.run, .ctx = &drivers[drivers_per_pool + i], .counter = &b_counter });
        }

        jobs_a.wait(&a_counter);
        jobs_b.wait(&b_counter);

        for (child_hits) |h| {
            try std.testing.expectEqual(@as(u32, 1), h.load(.acquire));
        }
        for (pf_hits) |h| {
            try std.testing.expectEqual(@as(u32, 1), h.load(.acquire));
        }
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "JobSystem main-thread parallelFor uses owner deque and work-stealing" {
    const alloc = @import("allocators.zig");
    var tracker = alloc.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var jobs = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 4 });
        defer jobs.deinit();

        try std.testing.expectEqual(@as(?usize, 4), jobs.inner.currentDequeIndex());

        const n: usize = 8192;
        const buf = try gpa.alloc(u64, n);
        defer gpa.free(buf);
        @memset(buf, 0);

        for (0..16) |_| {
            try jobs.parallelFor(n, 64, buf, struct {
                fn work(slice: []u64, start: usize, end: usize) void {
                    for (start..end) |i| {
                        var v: u64 = @intCast(i);
                        for (0..8) |_| {
                            v = v *% 6364136223846793005 +% 1;
                        }
                        slice[i] = v;
                    }
                }
            }.work);
        }

        const st = jobs.stats();
        try std.testing.expect(st.jobs_stolen > 0 or st.local_pops > 0);
        try std.testing.expect(st.jobs_executed > 0);
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}

test "JobSystem submitBatch handles mixed priorities and >64 heap spill" {
    const alloc = @import("allocators.zig");
    var tracker = alloc.TrackingAllocator.init(std.testing.allocator);
    const gpa = tracker.allocator();

    {
        var jobs = try JobSystem.init(gpa, std.testing.io, .{ .worker_count = 0 });
        defer jobs.deinit();

        var descs: [96]JobDesc = undefined;
        var sum = std.atomic.Value(u32).init(0);
        var counter = JobCounter.init(0);

        const Item = struct {
            sum: *std.atomic.Value(u32),
            val: u32,
            fn run(raw: ?*anyopaque) void {
                const it: *@This() = @ptrCast(@alignCast(raw.?));
                _ = it.sum.fetchAdd(it.val, .monotonic);
            }
        };
        var items: [96]Item = undefined;
        const prios = [_]JobPriority{ .low, .normal, .high };
        var expected: u32 = 0;
        for (0..descs.len) |i| {
            items[i] = .{ .sum = &sum, .val = @intCast(i + 1) };
            expected += @intCast(i + 1);
            descs[i] = .{
                .func = Item.run,
                .ctx = &items[i],
                .counter = &counter,
                .priority = prios[i % 3],
            };
        }

        try jobs.submitBatch(&descs);
        try std.testing.expectEqual(@as(u32, 96), counter.count());
        jobs.wait(&counter);
        try std.testing.expect(counter.isDone());
        try std.testing.expectEqual(expected, sum.load(.acquire));

        // Priority ordering check with submitBatch
        const OrderLog = struct {
            order: [3]u8 = .{ 0, 0, 0 },
            idx: usize = 0,
        };
        const OrderItem = struct {
            log: *OrderLog,
            tag: u8,
            fn run(raw: ?*anyopaque) void {
                const it: *@This() = @ptrCast(@alignCast(raw.?));
                it.log.order[it.log.idx] = it.tag;
                it.log.idx += 1;
            }
        };
        var olog: OrderLog = .{};
        var oitems = [_]OrderItem{
            .{ .log = &olog, .tag = 'L' },
            .{ .log = &olog, .tag = 'N' },
            .{ .log = &olog, .tag = 'H' },
        };
        const odescs = [_]JobDesc{
            .{ .func = OrderItem.run, .ctx = &oitems[0], .priority = .low },
            .{ .func = OrderItem.run, .ctx = &oitems[1], .priority = .normal },
            .{ .func = OrderItem.run, .ctx = &oitems[2], .priority = .high },
        };
        try jobs.submitBatch(&odescs);
        jobs.pump();
        try std.testing.expectEqualSlices(u8, "HNL", &olog.order);
    }

    try std.testing.expectEqual(@as(usize, 0), tracker.snapshot().live_bytes);
}
