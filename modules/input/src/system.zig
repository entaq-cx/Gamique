//! `InputSystem` evaluating priority-stacked `InputMappingContext`s, triggers,
//! modifiers, input consumption, and persistent user keybinds.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const math = @import("gamique_math");
const platform = @import("gamique_platform");
const types = @import("types.zig");
const context_mod = @import("context.zig");

pub const InputMappingContext = context_mod.InputMappingContext;

const ActionRuntime = struct {
    id: types.ActionId,
    desc: types.ActionDesc,
    state: types.ActionState = .{},
    prev_actuated: bool = false,
    prev_chord_active: bool = false,
    tap_canceled: bool = false,
    hold_fired: bool = false,
    smooth_state: math.Vec2 = math.Vec2.zero,
    accum: math.Vec2 = math.Vec2.zero,
};

const ClaimCandidate = struct {
    act_idx: usize,
    src_hash: u64,
};

pub const InputSystem = struct {
    gpa: Allocator,
    actions: std.ArrayList(ActionRuntime) = .empty,
    action_indices: std.AutoHashMapUnmanaged(types.ActionId, usize) = .empty,
    contexts: std.ArrayList(InputMappingContext) = .empty,

    // Scratch buffers reused every frame (zero steady-state allocations).
    ctx_order: std.ArrayList(usize) = .empty,
    consumed_sources: std.ArrayList(u64) = .empty,
    frame_claimed_sources: std.ArrayList(u64) = .empty,
    ctx_candidates: std.ArrayList(ClaimCandidate) = .empty,
    binding_smooth_states: std.ArrayList(math.Vec2) = .empty,

    pub fn init(gpa: Allocator) InputSystem {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *InputSystem) void {
        for (self.contexts.items) |*ctx| ctx.deinit(self.gpa);
        self.contexts.deinit(self.gpa);
        self.actions.deinit(self.gpa);
        self.action_indices.deinit(self.gpa);
        self.ctx_order.deinit(self.gpa);
        self.consumed_sources.deinit(self.gpa);
        self.frame_claimed_sources.deinit(self.gpa);
        self.ctx_candidates.deinit(self.gpa);
        self.binding_smooth_states.deinit(self.gpa);
    }

    pub fn registerAction(self: *InputSystem, desc: types.ActionDesc) !types.ActionId {
        const id = types.actionId(desc.name);
        if (self.action_indices.get(id)) |idx| {
            self.actions.items[idx].desc = desc;
            return id;
        }
        const idx = self.actions.items.len;
        try self.actions.append(self.gpa, .{
            .id = id,
            .desc = desc,
            .state = .{ .value = types.ActionValue.zeroFor(desc.value_type) },
        });
        errdefer _ = self.actions.pop();
        try self.action_indices.put(self.gpa, id, idx);
        return id;
    }

    pub fn createContext(self: *InputSystem, name: []const u8, priority: i32) !*InputMappingContext {
        var ctx = InputMappingContext.init(name, priority);
        ctx.alloc = self.gpa;
        try self.contexts.append(self.gpa, ctx);
        return &self.contexts.items[self.contexts.items.len - 1];
    }

    /// Takes ownership of `ctx`, cloning its bindings into `self.gpa` so callers may
    /// construct contexts with any temporary allocator without shutdown mismatch.
    pub fn addContext(self: *InputSystem, ctx: InputMappingContext) !usize {
        var owned = InputMappingContext.init(ctx.name, ctx.priority);
        owned.enabled = ctx.enabled;
        owned.alloc = self.gpa;
        errdefer owned.bindings.deinit(self.gpa);
        try owned.bindings.appendSlice(self.gpa, ctx.bindings.items);

        const idx = self.contexts.items.len;
        try self.contexts.append(self.gpa, owned);

        var moved = ctx;
        moved.deinit(self.gpa);
        return idx;
    }

    pub fn getContextMut(self: *InputSystem, name: []const u8) ?*InputMappingContext {
        for (self.contexts.items) |*ctx| {
            if (std.mem.eql(u8, ctx.name, name)) return ctx;
        }
        return null;
    }

    pub fn setContextEnabled(self: *InputSystem, name: []const u8, enabled: bool) void {
        if (self.getContextMut(name)) |ctx| ctx.enabled = enabled;
    }

    pub fn setContextPriority(self: *InputSystem, name: []const u8, priority: i32) void {
        if (self.getContextMut(name)) |ctx| ctx.priority = priority;
    }

    fn containsHash(slice: []const u64, h: u64) bool {
        for (slice) |item| {
            if (item == h) return true;
        }
        return false;
    }

    fn previewActionValue(act: *const ActionRuntime) types.ActionValue {
        var v = act.accum;
        var smooth_copy = act.smooth_state;
        for (act.desc.modifiers) |maybe_mod| {
            if (maybe_mod) |mod| {
                v = types.applyModifier(mod, v, &smooth_copy);
            }
        }
        return switch (act.desc.value_type) {
            .digital => .{ .digital = v.lengthSq() >= act.desc.actuation_threshold * act.desc.actuation_threshold },
            .axis1d => .{ .axis1d = v.x },
            .axis2d => .{ .axis2d = v },
        };
    }

    fn isChordRequiredActivePreview(
        self: *const InputSystem,
        req_id: types.ActionId,
        next_order_idx: usize,
        input: *const platform.InputState,
    ) bool {
        const req_idx = self.action_indices.get(req_id) orelse return false;
        const req_act = &self.actions.items[req_idx];
        var total = req_act.accum;
        const remaining = if (next_order_idx < self.ctx_order.items.len) self.ctx_order.items[next_order_idx..] else &.{};
        for (remaining) |ci| {
            const c = &self.contexts.items[ci];
            for (c.bindings.items) |cb| {
                if (cb.action_id != req_id) continue;
                const sh = cb.binding.source.keyHash();
                if (containsHash(self.consumed_sources.items, sh)) continue;
                const raw = cb.binding.source.sampleRaw(input);
                if (raw.lengthSq() <= 1e-8) continue;
                var v = math.Vec2.init(raw.x * cb.binding.scale_vec.x, raw.x * cb.binding.scale_vec.y);
                var dummy_smooth = math.Vec2.zero;
                for (cb.binding.modifiers) |maybe_mod| {
                    if (maybe_mod) |mod| {
                        v = types.applyModifier(mod, v, &dummy_smooth);
                    }
                }
                total.x += v.x;
                total.y += v.y;
            }
        }
        var smooth_copy = req_act.smooth_state;
        for (req_act.desc.modifiers) |maybe_mod| {
            if (maybe_mod) |mod| {
                total = types.applyModifier(mod, total, &smooth_copy);
            }
        }
        const preview: types.ActionValue = switch (req_act.desc.value_type) {
            .digital => .{ .digital = total.lengthSq() >= req_act.desc.actuation_threshold * req_act.desc.actuation_threshold },
            .axis1d => .{ .axis1d = total.x },
            .axis2d => .{ .axis2d = total },
        };
        return preview.asBool(req_act.desc.actuation_threshold);
    }

    pub fn update(self: *InputSystem, input: *const platform.InputState, dt: f32) void {
        const clamped_dt = if (std.math.isFinite(dt) and dt > 0.0) dt else 0.0;

        // Reset per-frame accumulators
        for (self.actions.items) |*act| {
            act.accum = math.Vec2.zero;
        }

        // Order enabled contexts by descending priority
        self.ctx_order.clearRetainingCapacity();
        for (self.contexts.items, 0..) |ctx, i| {
            if (ctx.enabled) self.ctx_order.append(self.gpa, i) catch return;
        }
        const contexts_slice = self.contexts.items;
        std.mem.sort(usize, self.ctx_order.items, contexts_slice, struct {
            fn greater(ctxs: []const InputMappingContext, a: usize, b: usize) bool {
                if (ctxs[a].priority != ctxs[b].priority) return ctxs[a].priority > ctxs[b].priority;
                return a < b;
            }
        }.greater);

        // Ensure binding smooth state storage is big enough
        var total_bindings: usize = 0;
        for (self.contexts.items) |ctx| total_bindings += ctx.bindings.items.len;
        if (self.binding_smooth_states.items.len < total_bindings) {
            const old_len = self.binding_smooth_states.items.len;
            self.binding_smooth_states.resize(self.gpa, total_bindings) catch return;
            for (old_len..total_bindings) |k| self.binding_smooth_states.items[k] = math.Vec2.zero;
        }

        // Compute prefix offsets for per-binding smooth state
        self.consumed_sources.clearRetainingCapacity();
        for (self.ctx_order.items, 0..) |ctx_idx, order_i| {
            const ctx = &self.contexts.items[ctx_idx];
            self.frame_claimed_sources.clearRetainingCapacity();
            self.ctx_candidates.clearRetainingCapacity();

            var base_off: usize = 0;
            for (0..ctx_idx) |prev| base_off += self.contexts.items[prev].bindings.items.len;

            for (ctx.bindings.items, 0..) |cb, bi| {
                const act_idx = self.action_indices.get(cb.action_id) orelse continue;
                const act = &self.actions.items[act_idx];
                const src_hash = cb.binding.source.keyHash();
                if (containsHash(self.consumed_sources.items, src_hash)) continue;

                const raw = cb.binding.source.sampleRaw(input);
                const scaled = math.Vec2.init(raw.x * cb.binding.scale_vec.x, raw.x * cb.binding.scale_vec.y);
                var v = scaled;
                for (cb.binding.modifiers) |maybe_mod| {
                    if (maybe_mod) |mod| {
                        v = types.applyModifier(mod, v, &self.binding_smooth_states.items[base_off + bi]);
                    }
                }

                act.accum.x += v.x;
                act.accum.y += v.y;

                if (act.desc.consume_input and v.lengthSq() > 1e-8) {
                    self.ctx_candidates.append(self.gpa, .{ .act_idx = act_idx, .src_hash = src_hash }) catch {};
                }
            }

            // Defer consumption until action-level modifiers, actuation threshold, and
            // chord preconditions have been evaluated for this context.
            for (self.ctx_candidates.items) |cand| {
                const act = &self.actions.items[cand.act_idx];
                const preview = previewActionValue(act);
                if (!preview.asBool(act.desc.actuation_threshold)) continue;
                if (act.desc.trigger == .chord) {
                    if (!self.isChordRequiredActivePreview(act.desc.trigger.chord.required_action, order_i + 1, input)) continue;
                }
                if (!containsHash(self.frame_claimed_sources.items, cand.src_hash)) {
                    self.frame_claimed_sources.append(self.gpa, cand.src_hash) catch {};
                }
            }

            // Sources consumed by this context are blocked for strictly lower-priority contexts.
            for (self.frame_claimed_sources.items) |h| {
                if (!containsHash(self.consumed_sources.items, h)) {
                    self.consumed_sources.append(self.gpa, h) catch {};
                }
            }
        }

        // Apply action-level modifiers & update value snapshots (pass 1)
        for (self.actions.items) |*act| {
            var v = act.accum;
            for (act.desc.modifiers) |maybe_mod| {
                if (maybe_mod) |mod| {
                    v = types.applyModifier(mod, v, &act.smooth_state);
                }
            }
            act.state.value = switch (act.desc.value_type) {
                .digital => .{ .digital = v.lengthSq() >= act.desc.actuation_threshold * act.desc.actuation_threshold },
                .axis1d => .{ .axis1d = v.x },
                .axis2d => .{ .axis2d = v },
            };
        }

        // Evaluate trigger state machines (pass 2 so `.chord` sees updated required_action)
        for (self.actions.items) |*act| {
            const actuated = act.state.value.asBool(act.desc.actuation_threshold);
            const prev = act.prev_actuated;

            var triggered = false;
            var started = false;
            var ongoing = false;
            var completed = false;
            var canceled = false;
            var phase: types.TriggerPhase = .none;

            switch (act.desc.trigger) {
                .down => {
                    if (actuated) {
                        triggered = true;
                        if (!prev) started = true;
                        phase = .triggered;
                        act.state.elapsed_s += clamped_dt;
                        act.state.triggered_elapsed_s += clamped_dt;
                    } else {
                        if (prev) completed = true;
                        phase = if (prev) .completed else .none;
                        act.state.elapsed_s = 0.0;
                        act.state.triggered_elapsed_s = 0.0;
                    }
                },
                .pressed => {
                    if (actuated and !prev) {
                        started = true;
                        triggered = true;
                        phase = .triggered;
                        act.state.elapsed_s = 0.0;
                    } else if (actuated) {
                        ongoing = true;
                        phase = .ongoing;
                        act.state.elapsed_s += clamped_dt;
                    } else {
                        if (prev) completed = true;
                        phase = if (prev) .completed else .none;
                        act.state.elapsed_s = 0.0;
                    }
                },
                .released => {
                    if (actuated) {
                        if (!prev) started = true;
                        ongoing = true;
                        phase = .ongoing;
                        act.state.elapsed_s += clamped_dt;
                    } else if (prev) {
                        triggered = true;
                        completed = true;
                        phase = .triggered;
                        act.state.elapsed_s = 0.0;
                    } else {
                        act.state.elapsed_s = 0.0;
                    }
                },
                .hold => |h| {
                    if (actuated) {
                        if (!prev) {
                            started = true;
                            act.hold_fired = false;
                            act.state.elapsed_s = 0.0;
                        }
                        act.state.elapsed_s += clamped_dt;
                        if (act.state.elapsed_s >= h.duration_s) {
                            if (!h.one_shot or !act.hold_fired) {
                                triggered = true;
                                act.hold_fired = true;
                                phase = .triggered;
                            } else {
                                ongoing = true;
                                phase = .ongoing;
                            }
                            act.state.triggered_elapsed_s += clamped_dt;
                        } else {
                            ongoing = true;
                            phase = .ongoing;
                        }
                    } else {
                        if (prev) {
                            if (act.hold_fired) {
                                completed = true;
                                phase = .completed;
                            } else {
                                canceled = true;
                                phase = .canceled;
                            }
                        }
                        act.hold_fired = false;
                        act.state.elapsed_s = 0.0;
                        act.state.triggered_elapsed_s = 0.0;
                    }
                },
                .tap => |t| {
                    if (actuated) {
                        if (!prev) {
                            started = true;
                            act.tap_canceled = false;
                            act.state.elapsed_s = 0.0;
                        }
                        act.state.elapsed_s += clamped_dt;
                        if (act.state.elapsed_s <= t.max_duration_s) {
                            ongoing = true;
                            phase = .ongoing;
                        } else if (!act.tap_canceled) {
                            canceled = true;
                            act.tap_canceled = true;
                            phase = .canceled;
                        } else {
                            phase = .none;
                        }
                    } else if (prev) {
                        if (!act.tap_canceled and act.state.elapsed_s <= t.max_duration_s) {
                            triggered = true;
                            completed = true;
                            phase = .triggered;
                        }
                        act.tap_canceled = false;
                        act.state.elapsed_s = 0.0;
                    } else {
                        act.tap_canceled = false;
                        act.state.elapsed_s = 0.0;
                    }
                },
                .chord => |ch| {
                    const req_active = if (self.action_indices.get(ch.required_action)) |req_idx|
                        self.actions.items[req_idx].state.value.asBool(self.actions.items[req_idx].desc.actuation_threshold)
                    else
                        false;
                    const chord_active = actuated and req_active;
                    const prev_chord = act.prev_chord_active;
                    if (chord_active) {
                        triggered = true;
                        if (!prev_chord) started = true;
                        phase = .triggered;
                        act.state.elapsed_s += clamped_dt;
                        act.state.triggered_elapsed_s += clamped_dt;
                    } else {
                        if (prev_chord) completed = true;
                        phase = if (prev_chord) .completed else .none;
                        act.state.elapsed_s = 0.0;
                        act.state.triggered_elapsed_s = 0.0;
                    }
                    act.prev_chord_active = chord_active;
                },
            }

            act.state.phase = phase;
            act.state.triggered = triggered;
            act.state.started = started;
            act.state.ongoing = ongoing;
            act.state.completed = completed;
            act.state.canceled = canceled;
            act.prev_actuated = actuated;
        }
    }

    pub fn stateById(self: *const InputSystem, id: types.ActionId) ?types.ActionState {
        const idx = self.action_indices.get(id) orelse return null;
        return self.actions.items[idx].state;
    }

    pub fn state(self: *const InputSystem, name: []const u8) ?types.ActionState {
        return self.stateById(types.actionId(name));
    }

    pub fn isTriggered(self: *const InputSystem, name: []const u8) bool {
        return if (self.state(name)) |st| st.triggered else false;
    }

    pub fn isOngoing(self: *const InputSystem, name: []const u8) bool {
        return if (self.state(name)) |st| st.ongoing else false;
    }

    pub fn valueDigital(self: *const InputSystem, name: []const u8) bool {
        const idx = self.action_indices.get(types.actionId(name)) orelse return false;
        const act = &self.actions.items[idx];
        return act.state.value.asBool(act.desc.actuation_threshold);
    }

    pub fn value1D(self: *const InputSystem, name: []const u8) f32 {
        return if (self.state(name)) |st| st.value.asF32() else 0.0;
    }

    pub fn value2D(self: *const InputSystem, name: []const u8) math.Vec2 {
        return if (self.state(name)) |st| st.value.asVec2() else math.Vec2.zero;
    }

    /// Serializes all context bindings into a deterministic text keybind file.
    pub fn serializeKeybinds(self: *const InputSystem, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var tmp: [256]u8 = undefined;

        for (self.contexts.items) |ctx| {
            var seen_counts: std.AutoHashMapUnmanaged(types.ActionId, usize) = .empty;
            defer seen_counts.deinit(gpa);

            for (ctx.bindings.items) |cb| {
                const act_idx = self.action_indices.get(cb.action_id) orelse continue;
                const act_name = self.actions.items[act_idx].desc.name;
                const entry = try seen_counts.getOrPut(gpa, cb.action_id);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                const bidx = entry.value_ptr.*;
                entry.value_ptr.* += 1;

                var w = std.Io.Writer.fixed(&tmp);
                try w.print("{s}|{s}|{d}|", .{ ctx.name, act_name, bidx });
                try cb.binding.source.format(&w);
                try w.writeByte('\n');
                try out.appendSlice(gpa, w.buffered());
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Applies keybind overrides from `serializeKeybinds` output onto matching contexts/actions.
    pub fn deserializeKeybinds(self: *InputSystem, text: []const u8) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            var parts = std.mem.splitScalar(u8, line, '|');
            const ctx_name = parts.next() orelse continue;
            const act_name = parts.next() orelse continue;
            const idx_str = parts.next() orelse continue;
            const src_str = parts.next() orelse continue;

            const bidx = try std.fmt.parseInt(usize, idx_str, 10);
            const src = try types.InputSource.parse(src_str);
            if (self.getContextMut(ctx_name)) |ctx| {
                _ = ctx.rebind(types.actionId(act_name), bidx, src);
            }
        }
    }

    pub fn saveKeybinds(self: *const InputSystem, io: core.Io, path: []const u8) !void {
        const bytes = try self.serializeKeybinds(self.gpa);
        defer self.gpa.free(bytes);
        try core.compat.writeFileAll(io, path, bytes);
    }

    pub fn loadKeybinds(self: *InputSystem, io: core.Io, path: []const u8) !void {
        const bytes = try core.compat.readFileAlloc(io, self.gpa, path, 1024 * 1024);
        defer self.gpa.free(bytes);
        try self.deserializeKeybinds(bytes);
    }
};
