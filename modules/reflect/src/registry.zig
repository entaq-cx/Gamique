//! Runtime `TypeRegistry`, structural diffing for Undo/Redo & Prefabs, and
//! deterministic text value formatting/parsing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("gamique_math");
const hash = @import("hash.zig");
const meta = @import("meta.zig");

pub const TypeHash = hash.TypeHash;
pub const TypeDesc = meta.TypeDesc;
pub const FieldDesc = meta.FieldDesc;
pub const FieldKind = meta.FieldKind;

pub const FieldDiff = struct {
    field_name: []const u8,
    offset: usize,
    old_bytes: []u8,
    new_bytes: []u8,

    pub fn deinit(self: *FieldDiff, gpa: Allocator) void {
        gpa.free(self.old_bytes);
        gpa.free(self.new_bytes);
    }
};

pub fn freeDiffs(gpa: Allocator, diffs: []FieldDiff) void {
    for (diffs) |*d| d.deinit(gpa);
    gpa.free(diffs);
}

pub const TypeRegistry = struct {
    gpa: Allocator,
    by_hash: std.AutoHashMapUnmanaged(TypeHash, TypeDesc) = .empty,
    by_name: std.StringHashMapUnmanaged(TypeHash) = .empty,
    /// Maps dynamic `TypeHash` entries to their owning module generation tag (`> 0`).
    /// Host/built-in entries are absent (owner tag `0`).
    type_owners: std.AutoHashMapUnmanaged(TypeHash, u32) = .empty,
    /// Host-owned heap copies of dynamic POD type names so `TypeDesc.name` never
    /// dangles into an unloaded DLL's `.rdata` segment.
    owned_names: std.AutoHashMapUnmanaged(TypeHash, []u8) = .empty,
    current_owner_tag: u32 = 0,

    fn podDefaultFn(_: [*]u8) void {}
    fn podCopyFn(_: [*]u8, _: [*]const u8) void {}
    fn podEqlFn(_: [*]const u8, _: [*]const u8) bool {
        return false;
    }

    pub fn init(gpa: Allocator) TypeRegistry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *TypeRegistry) void {
        var it = self.owned_names.valueIterator();
        while (it.next()) |name_ptr| {
            self.gpa.free(name_ptr.*);
        }
        self.owned_names.deinit(self.gpa);
        self.type_owners.deinit(self.gpa);
        self.by_hash.deinit(self.gpa);
        self.by_name.deinit(self.gpa);
    }

    fn isHostOwned(self: *const TypeRegistry, th: TypeHash) bool {
        return self.by_hash.contains(th) and (self.type_owners.get(th) orelse 0) == 0;
    }

    pub fn ownerOf(self: *const TypeRegistry, th: TypeHash) u32 {
        return self.type_owners.get(th) orelse 0;
    }

    pub fn count(self: *const TypeRegistry) usize {
        return self.by_hash.count();
    }

    pub fn contains(self: *const TypeRegistry, th: TypeHash) bool {
        return self.by_hash.contains(th);
    }

    pub fn find(self: *const TypeRegistry, th: TypeHash) ?*const TypeDesc {
        return self.by_hash.getPtr(th);
    }

    pub fn findByName(self: *const TypeRegistry, name: []const u8) ?*const TypeDesc {
        const th = self.by_name.get(name) orelse return null;
        return self.by_hash.getPtr(th);
    }

    fn putWithOwner(self: *TypeRegistry, desc: TypeDesc, owner_tag: u32, new_owned_name: ?[]u8) !void {
        const prev_desc = self.by_hash.get(desc.hash);
        const prev_owner = self.type_owners.get(desc.hash);

        try self.by_hash.ensureUnusedCapacity(self.gpa, 1);
        try self.by_name.ensureUnusedCapacity(self.gpa, 1);
        if (owner_tag != 0) try self.type_owners.ensureUnusedCapacity(self.gpa, 1);
        if (new_owned_name != null) try self.owned_names.ensureUnusedCapacity(self.gpa, 1);

        // If replacing an existing entry whose name changed, drop the old name mapping
        // before freeing any previously owned name buffer.
        if (prev_desc) |old_d| {
            if (!std.mem.eql(u8, old_d.name, desc.name)) {
                if (self.by_name.get(old_d.name)) |mapped| {
                    if (mapped.eql(desc.hash)) _ = self.by_name.remove(old_d.name);
                }
            }
        }
        if (self.owned_names.fetchRemove(desc.hash)) |old_name_kv| {
            self.gpa.free(old_name_kv.value);
        }

        _ = prev_owner;
        self.by_hash.putAssumeCapacity(desc.hash, desc);
        self.by_name.putAssumeCapacity(desc.name, desc.hash);
        if (owner_tag != 0) {
            self.type_owners.putAssumeCapacity(desc.hash, owner_tag);
        } else {
            _ = self.type_owners.remove(desc.hash);
        }
        if (new_owned_name) |owned| {
            self.owned_names.putAssumeCapacity(desc.hash, owned);
        }
    }

    /// Registers `T` and recursively registers any struct/enum/optional/array field types.
    pub fn register(self: *TypeRegistry, comptime T: type) !TypeHash {
        const desc = comptime meta.describeType(T);
        if (self.current_owner_tag != 0 and self.isHostOwned(desc.hash)) {
            return desc.hash;
        }
        try self.putWithOwner(desc, self.current_owner_tag, null);

        const info = @typeInfo(T);
        if (info == .@"struct" and info.@"struct".layout != .@"packed") {
            const si = info.@"struct";
            if (!(@hasDecl(T, "reflect_fixed_string") and T.reflect_fixed_string)) {
                inline for (si.field_types, si.field_attrs) |F, fa| {
                    if (fa.@"comptime") continue;
                    try self.registerNestedType(F);
                }
            }
        }
        return desc.hash;
    }

    fn registerNestedType(self: *TypeRegistry, comptime F: type) !void {
        if (F == math.Vec2 or F == math.Vec3 or F == math.Vec4 or F == math.Quat or F == math.Color or F == math.Transform2D or F == math.Transform3D) {
            const th = hash.typeHash(F);
            if (!self.by_hash.contains(th)) {
                const desc = comptime meta.describeType(F);
                try self.putWithOwner(desc, self.current_owner_tag, null);
            }
            return;
        }
        switch (@typeInfo(F)) {
            .@"struct" => |si| {
                if (si.layout == .@"packed") return;
                const th = hash.typeHash(F);
                if (!self.by_hash.contains(th)) {
                    _ = try self.register(F);
                }
            },
            .@"enum" => {
                const th = hash.typeHash(F);
                if (!self.by_hash.contains(th)) {
                    const desc = comptime meta.describeType(F);
                    try self.putWithOwner(desc, self.current_owner_tag, null);
                }
            },
            .array => |ai| try self.registerNestedType(ai.child),
            .optional => |oi| try self.registerNestedType(oi.child),
            else => {},
        }
    }

    /// Registers a runtime-provided `TypeDesc` under an explicit module owner tag.
    /// When `owner_tag != 0`, host-owned built-in types (`owner_tag == 0`) are never overwritten.
    pub fn registerDynamicWithOwner(self: *TypeRegistry, desc: TypeDesc, owner_tag: u32) !TypeHash {
        if (!desc.hash.isValid()) return error.InvalidTypeHash;
        if (owner_tag != 0 and self.isHostOwned(desc.hash)) return desc.hash;
        try self.putWithOwner(desc, owner_tag, null);
        return desc.hash;
    }

    /// Registers a runtime-provided `TypeDesc` (e.g., from a hot-reloadable game DLL).
    pub fn registerDynamic(self: *TypeRegistry, desc: TypeDesc) !TypeHash {
        return self.registerDynamicWithOwner(desc, self.current_owner_tag);
    }

    /// Registers a POD type descriptor whose name and callbacks live strictly in host memory.
    /// Safe across C-ABI DLL unload boundaries with zero dangling pointers into the module.
    pub fn registerOwnedPod(
        self: *TypeRegistry,
        th: TypeHash,
        name: []const u8,
        size: usize,
        alignment: usize,
        kind: FieldKind,
        owner_tag: u32,
    ) !TypeHash {
        if (!th.isValid()) return error.InvalidTypeHash;
        if (name.len == 0) return error.InvalidTypeName;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidAlignment;
        if (owner_tag != 0 and self.isHostOwned(th)) return th;

        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);

        const desc: TypeDesc = .{
            .hash = th,
            .name = owned_name,
            .version = 1,
            .size = size,
            .alignment = alignment,
            .kind = kind,
            .default_fn = podDefaultFn,
            .copy_fn = podCopyFn,
            .eql_fn = podEqlFn,
        };
        try self.putWithOwner(desc, owner_tag, owned_name);
        return th;
    }

    pub fn unregister(self: *TypeRegistry, th: TypeHash) bool {
        if (self.by_hash.fetchRemove(th)) |kv| {
            if (self.by_name.get(kv.value.name)) |mapped| {
                if (mapped.eql(th)) _ = self.by_name.remove(kv.value.name);
            }
            _ = self.type_owners.remove(th);
            if (self.owned_names.fetchRemove(th)) |name_kv| {
                self.gpa.free(name_kv.value);
            }
            return true;
        }
        return false;
    }

    /// Removes all dynamic types registered under `owner_tag` (`owner_tag == 0` is a no-op).
    pub fn unregisterByOwner(self: *TypeRegistry, owner_tag: u32) usize {
        if (owner_tag == 0) return 0;
        var removed: usize = 0;
        var batch: [64]TypeHash = undefined;
        while (true) {
            var n: usize = 0;
            var it = self.type_owners.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == owner_tag) {
                    batch[n] = entry.key_ptr.*;
                    n += 1;
                    if (n == batch.len) break;
                }
            }
            if (n == 0) break;
            for (batch[0..n]) |h| {
                if (self.unregister(h)) removed += 1;
            }
        }
        return removed;
    }

    /// Returns all registered descriptors sorted deterministically by `(name, hash)`.
    pub fn listSorted(self: *const TypeRegistry, gpa: Allocator) ![]*const TypeDesc {
        const list = try gpa.alloc(*const TypeDesc, self.by_hash.count());
        var i: usize = 0;
        var it = self.by_hash.valueIterator();
        while (it.next()) |ptr| {
            list[i] = ptr;
            i += 1;
        }
        std.mem.sort(*const TypeDesc, list, {}, struct {
            fn lessThan(_: void, a: *const TypeDesc, b: *const TypeDesc) bool {
                const ord = std.mem.order(u8, a.name, b.name);
                if (ord != .eq) return ord == .lt;
                return a.hash.toU64() < b.hash.toU64();
            }
        }.lessThan);
        return list;
    }

    pub fn findField(desc: *const TypeDesc, field_name: []const u8) ?*const FieldDesc {
        for (desc.fields) |*f| {
            if (std.mem.eql(u8, f.name, field_name)) return f;
        }
        return null;
    }

    pub inline fn getFieldBytes(instance_ptr: [*]const u8, field: *const FieldDesc) []const u8 {
        return instance_ptr[field.offset .. field.offset + field.size];
    }

    pub fn setFieldBytes(instance_ptr: [*]u8, field: *const FieldDesc, bytes: []const u8) !void {
        if (bytes.len != field.size) return error.FieldSizeMismatch;
        if (field.size == 0) return;
        @memcpy(instance_ptr[field.offset .. field.offset + field.size], bytes);
    }

    /// Computes field-level diffs between two instances of `desc`, skipping `transient` fields.
    /// Uses registered `TypeDesc.eql_fn` for field-wise comparison so struct padding is ignored.
    pub fn diffValues(
        self: *const TypeRegistry,
        desc: *const TypeDesc,
        old_ptr: [*]const u8,
        new_ptr: [*]const u8,
        gpa: Allocator,
    ) ![]FieldDiff {
        var diffs: std.ArrayList(FieldDiff) = .empty;
        errdefer {
            for (diffs.items) |*d| d.deinit(gpa);
            diffs.deinit(gpa);
        }

        for (desc.fields) |*f| {
            if (f.meta.transient) continue;
            const ob = getFieldBytes(old_ptr, f);
            const nb = getFieldBytes(new_ptr, f);
            const equal = self.fieldBytesEqual(f, ob, nb);
            if (!equal) {
                const old_copy = try gpa.dupe(u8, ob);
                errdefer gpa.free(old_copy);
                const new_copy = try gpa.dupe(u8, nb);
                errdefer gpa.free(new_copy);
                try diffs.append(gpa, .{
                    .field_name = f.name,
                    .offset = f.offset,
                    .old_bytes = old_copy,
                    .new_bytes = new_copy,
                });
            }
        }
        return diffs.toOwnedSlice(gpa);
    }

    pub fn fieldBytesEqual(
        self: *const TypeRegistry,
        field: *const FieldDesc,
        a: []const u8,
        b: []const u8,
    ) bool {
        if (a.len != b.len) return false;
        if (a.len == 0) return true;
        switch (field.kind) {
            .bool => return (a[0] != 0) == (b[0] != 0),
            .int => return std.mem.eql(u8, a, b),
            .float => {
                if (a.len == 4) {
                    var fa: f32 = undefined;
                    var fb: f32 = undefined;
                    @memcpy(std.mem.asBytes(&fa), a);
                    @memcpy(std.mem.asBytes(&fb), b);
                    return floatEq(f32, fa, fb);
                } else if (a.len == 8) {
                    var fa: f64 = undefined;
                    var fb: f64 = undefined;
                    @memcpy(std.mem.asBytes(&fa), a);
                    @memcpy(std.mem.asBytes(&fb), b);
                    return floatEq(f64, fa, fb);
                }
                return std.mem.eql(u8, a, b);
            },
            .vec2, .vec3, .vec4, .quat, .color, .transform2d, .transform3d => {
                if (a.len % 4 != 0) return std.mem.eql(u8, a, b);
                var off: usize = 0;
                while (off < a.len) : (off += 4) {
                    var fa: f32 = undefined;
                    var fb: f32 = undefined;
                    @memcpy(std.mem.asBytes(&fa), a[off .. off + 4]);
                    @memcpy(std.mem.asBytes(&fb), b[off .. off + 4]);
                    if (!floatEq(f32, fa, fb)) return false;
                }
                return true;
            },
            .@"enum" => return std.mem.eql(u8, a, b),
            .fixed_string => {
                const len_off = std.mem.alignForward(usize, field.fixed_string_cap, 2);
                if (a.len >= len_off + 2) {
                    const la = std.mem.readInt(u16, a[len_off..][0..2], .little);
                    const lb = std.mem.readInt(u16, b[len_off..][0..2], .little);
                    return la == lb and la <= field.fixed_string_cap and std.mem.eql(u8, a[0..la], b[0..lb]);
                }
                return std.mem.eql(u8, a, b);
            },
            .array => {
                const elem_desc = self.resolveElemFieldDesc(field);
                for (0..field.array_len) |i| {
                    const start = i * field.elem_size;
                    const end = start + field.elem_size;
                    if (!self.fieldBytesEqual(&elem_desc, a[start..end], b[start..end])) return false;
                }
                return true;
            },
            .optional => {
                if (field.optional_ops) |ops| {
                    if (field.elem_desc) |elem| {
                        const a_some = ops.is_some_fn(a.ptr);
                        const b_some = ops.is_some_fn(b.ptr);
                        if (!a_some and !b_some) return true;
                        if (a_some != b_some) return false;
                        if (elem.size == 0) return true;
                        if (elem.size <= 4096) {
                            var abuf: [4096]u8 = @splat(0);
                            var bbuf: [4096]u8 = @splat(0);
                            _ = ops.get_payload_fn(a.ptr, &abuf);
                            _ = ops.get_payload_fn(b.ptr, &bbuf);
                            return self.fieldBytesEqual(elem, abuf[0..elem.size], bbuf[0..elem.size]);
                        }
                    }
                }
                return std.mem.eql(u8, a, b);
            },
            .@"struct" => {
                if (self.find(field.type_hash)) |sub_desc| {
                    if (sub_desc.fields.len > 0) {
                        for (sub_desc.fields) |*sf| {
                            if (sf.meta.transient) continue;
                            const sa = a[sf.offset .. sf.offset + sf.size];
                            const sb = b[sf.offset .. sf.offset + sf.size];
                            if (!self.fieldBytesEqual(sf, sa, sb)) return false;
                        }
                        return true;
                    }
                    return sub_desc.eql_fn(a.ptr, b.ptr);
                }
                return std.mem.eql(u8, a, b);
            },
            else => return std.mem.eql(u8, a, b),
        }
    }

    pub fn validateAndSanitizeBytes(self: *const TypeRegistry, desc: *const TypeDesc, bytes: []u8) anyerror!void {
        if (bytes.len != desc.size) return error.FieldSizeMismatch;
        for (desc.fields) |*f| {
            try self.validateAndSanitizeField(f, bytes[f.offset .. f.offset + f.size]);
        }
    }

    pub fn validateAndSanitizeField(self: *const TypeRegistry, field: *const FieldDesc, bytes: []u8) anyerror!void {
        if (bytes.len != field.size) return error.FieldSizeMismatch;
        if (field.meta.transient) {
            if (field.default_bytes) |db| {
                if (db.len == bytes.len) {
                    @memcpy(bytes, db);
                    return;
                }
            }
            @memset(bytes, 0);
            return;
        }
        if (bytes.len == 0) return;

        switch (field.kind) {
            .bool => {
                if (bytes[0] > 1) return error.InvalidBinaryData;
            },
            .@"enum" => {
                if (field.enum_is_exhaustive and field.enum_variants.len > 0) {
                    if (field.is_signed) {
                        const raw = readSignedInt(bytes);
                        var valid = false;
                        for (field.enum_variants) |ev| {
                            if (ev.value == raw) {
                                valid = true;
                                break;
                            }
                        }
                        if (!valid) return error.InvalidBinaryData;
                    } else {
                        const raw = readUnsignedInt(bytes);
                        var valid = false;
                        for (field.enum_variants) |ev| {
                            if (ev.value >= 0 and @as(u64, @intCast(ev.value)) == raw) {
                                valid = true;
                                break;
                            }
                        }
                        if (!valid) return error.InvalidBinaryData;
                    }
                }
            },
            .fixed_string => {
                const cap = field.fixed_string_cap;
                const len_off = std.mem.alignForward(usize, cap, 2);
                if (bytes.len < len_off + 2) return error.InvalidBinaryData;
                const slen = std.mem.readInt(u16, bytes[len_off..][0..2], .little);
                if (slen > cap) return error.InvalidBinaryData;
                if (slen < cap) @memset(bytes[slen..cap], 0);
                if (len_off > cap) @memset(bytes[cap..len_off], 0);
            },
            .array => {
                const elem_desc = self.resolveElemFieldDesc(field);
                for (0..field.array_len) |i| {
                    const start = i * field.elem_size;
                    try self.validateAndSanitizeField(&elem_desc, bytes[start .. start + field.elem_size]);
                }
            },
            .optional => {
                if (field.optional_ops) |ops| {
                    if (field.elem_desc) |elem| {
                        if (!ops.validate_raw_fn(bytes.ptr)) return error.InvalidBinaryData;
                        if (ops.is_some_fn(bytes.ptr)) {
                            if (elem.size == 0) {
                                var dummy: [1]u8 = .{0};
                                ops.set_some_fn(bytes.ptr, &dummy);
                            } else if (elem.size <= 4096) {
                                var child_buf: [4096]u8 = @splat(0);
                                _ = ops.get_payload_fn(bytes.ptr, &child_buf);
                                try self.validateAndSanitizeField(elem, child_buf[0..elem.size]);
                                ops.set_some_fn(bytes.ptr, child_buf[0..elem.size].ptr);
                            }
                        } else {
                            ops.set_none_fn(bytes.ptr);
                        }
                    }
                }
            },
            .@"struct" => {
                if (self.find(field.type_hash)) |sub_desc| {
                    try self.validateAndSanitizeBytes(sub_desc, bytes);
                }
            },
            else => {},
        }
    }

    pub fn applyDiffs(desc: *const TypeDesc, dst_ptr: [*]u8, diffs: []const FieldDiff, reverse: bool) !void {
        for (diffs) |d| {
            const f = findField(desc, d.field_name) orelse return error.UnknownField;
            const src = if (reverse) d.old_bytes else d.new_bytes;
            try setFieldBytes(dst_ptr, f, src);
        }
    }

    /// Formats a reflected field value into deterministic human-readable text.
    pub fn formatFieldValue(
        self: *const TypeRegistry,
        writer: *std.Io.Writer,
        field: *const FieldDesc,
        bytes: []const u8,
    ) anyerror!void {
        if (bytes.len != field.size) return error.FieldSizeMismatch;
        switch (field.kind) {
            .bool => try writer.writeAll(if (bytes[0] != 0) "true" else "false"),
            .int => {
                if (field.is_signed) {
                    const v: i64 = readSignedInt(bytes);
                    try writer.print("{d}", .{v});
                } else {
                    const v: u64 = readUnsignedInt(bytes);
                    try writer.print("{d}", .{v});
                }
            },
            .float => {
                if (field.size == 4) {
                    var v: f32 = undefined;
                    @memcpy(std.mem.asBytes(&v), bytes);
                    try writer.print("{d}", .{v});
                } else if (field.size == 8) {
                    var v: f64 = undefined;
                    @memcpy(std.mem.asBytes(&v), bytes);
                    try writer.print("{d}", .{v});
                } else {
                    try writer.writeAll("0");
                }
            },
            .@"enum" => {
                if (field.size == 0) {
                    if (field.enum_variants.len > 0) {
                        try writer.writeAll(field.enum_variants[0].name);
                    } else {
                        try writer.writeByte('0');
                    }
                    return;
                }
                if (field.is_signed) {
                    const raw = readSignedInt(bytes);
                    for (field.enum_variants) |ev| {
                        if (ev.value == raw) {
                            try writer.writeAll(ev.name);
                            return;
                        }
                    }
                    try writer.print("{d}", .{raw});
                } else {
                    const raw = readUnsignedInt(bytes);
                    for (field.enum_variants) |ev| {
                        if (ev.value >= 0 and @as(u64, @intCast(ev.value)) == raw) {
                            try writer.writeAll(ev.name);
                            return;
                        }
                    }
                    try writer.print("{d}", .{raw});
                }
            },
            .vec2 => {
                var v: math.Vec2 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                try writer.print("({d}, {d})", .{ v.x, v.y });
            },
            .vec3 => {
                var v: math.Vec3 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                try writer.print("({d}, {d}, {d})", .{ v.x, v.y, v.z });
            },
            .vec4 => {
                var v: math.Vec4 = undefined;
                @memcpy(std.mem.asBytes(&v), bytes);
                try writer.print("({d}, {d}, {d}, {d})", .{ v.x, v.y, v.z, v.w });
            },
            .quat => {
                var q: math.Quat = undefined;
                @memcpy(std.mem.asBytes(&q), bytes);
                try writer.print("({d}, {d}, {d}, {d})", .{ q.x, q.y, q.z, q.w });
            },
            .color => {
                var c: math.Color = undefined;
                @memcpy(std.mem.asBytes(&c), bytes);
                try writer.print("({d}, {d}, {d}, {d})", .{ c.r, c.g, c.b, c.a });
            },
            .transform2d => {
                var t: math.Transform2D = undefined;
                @memcpy(std.mem.asBytes(&t), bytes);
                try writer.print("({d}, {d}; {d}; {d}, {d})", .{ t.position.x, t.position.y, t.rotation, t.scale.x, t.scale.y });
            },
            .transform3d => {
                var t: math.Transform3D = undefined;
                @memcpy(std.mem.asBytes(&t), bytes);
                try writer.print("({d}, {d}, {d}; {d}, {d}, {d}, {d}; {d}, {d}, {d})", .{
                    t.position.x, t.position.y, t.position.z,
                    t.rotation.x, t.rotation.y, t.rotation.z,
                    t.rotation.w, t.scale.x,    t.scale.y,
                    t.scale.z,
                });
            },
            .fixed_string => {
                const cap = field.fixed_string_cap;
                const len_off = std.mem.alignForward(usize, cap, 2);
                const slen: usize = @min(cap, std.mem.readInt(u16, bytes[len_off..][0..2], .little));
                try writeEscapedString(writer, bytes[0..slen]);
            },
            .@"struct" => {
                const sub = self.find(field.type_hash) orelse {
                    try writeHexBytes(writer, bytes);
                    return;
                };
                try writer.writeByte('{');
                var first = true;
                for (sub.fields) |*sf| {
                    if (sf.meta.transient) continue;
                    if (!first) try writer.writeAll(", ");
                    first = false;
                    try writer.print("{s}=", .{sf.name});
                    try self.formatFieldValue(writer, sf, bytes[sf.offset .. sf.offset + sf.size]);
                }
                try writer.writeByte('}');
            },
            .array => {
                try writer.writeByte('[');
                const elem_desc = self.resolveElemFieldDesc(field);
                for (0..field.array_len) |i| {
                    if (i > 0) try writer.writeAll(", ");
                    const start = i * field.elem_size;
                    try self.formatFieldValue(writer, &elem_desc, bytes[start .. start + field.elem_size]);
                }
                try writer.writeByte(']');
            },
            .optional => {
                if (field.optional_ops) |ops| {
                    if (field.elem_desc) |elem| {
                        if (!ops.is_some_fn(bytes.ptr)) {
                            try writer.writeAll("null");
                            return;
                        }
                        if (elem.size == 0) {
                            try self.formatFieldValue(writer, elem, &.{});
                            return;
                        }
                        if (elem.size <= 4096) {
                            var child_buf: [4096]u8 = @splat(0);
                            _ = ops.get_payload_fn(bytes.ptr, &child_buf);
                            try self.formatFieldValue(writer, elem, child_buf[0..elem.size]);
                            return;
                        }
                    }
                }
                try writeHexBytes(writer, bytes);
            },
            else => try writeHexBytes(writer, bytes),
        }
    }

    /// Parses text emitted by `formatFieldValue` back into `out_bytes`.
    pub fn parseFieldValue(
        self: *const TypeRegistry,
        raw_text: []const u8,
        field: *const FieldDesc,
        out_bytes: []u8,
    ) anyerror!void {
        if (out_bytes.len != field.size) return error.FieldSizeMismatch;
        const text = std.mem.trim(u8, raw_text, " \t\r\n");

        switch (field.kind) {
            .bool => {
                if (std.mem.eql(u8, text, "true")) {
                    out_bytes[0] = 1;
                } else if (std.mem.eql(u8, text, "false")) {
                    out_bytes[0] = 0;
                } else return error.InvalidBoolValue;
            },
            .int => {
                if (field.is_signed) {
                    const v = try std.fmt.parseInt(i64, text, 10);
                    try writeSignedInt(out_bytes, field.int_bits, v);
                } else {
                    const v = try std.fmt.parseInt(u64, text, 10);
                    try writeUnsignedInt(out_bytes, field.int_bits, v);
                }
            },
            .float => {
                if (field.size == 4) {
                    const v = try std.fmt.parseFloat(f32, text);
                    @memcpy(out_bytes, std.mem.asBytes(&v));
                } else if (field.size == 8) {
                    const v = try std.fmt.parseFloat(f64, text);
                    @memcpy(out_bytes, std.mem.asBytes(&v));
                } else return error.UnsupportedFieldType;
            },
            .@"enum" => {
                if (field.size == 0) {
                    for (field.enum_variants) |ev| {
                        if (std.mem.eql(u8, ev.name, text)) return;
                    }
                    if (std.mem.eql(u8, text, "0")) {
                        if (!field.enum_is_exhaustive) return;
                        for (field.enum_variants) |ev| {
                            if (ev.value == 0) return;
                        }
                    }
                    return error.InvalidEnumValue;
                }
                for (field.enum_variants) |ev| {
                    if (std.mem.eql(u8, ev.name, text)) {
                        if (field.is_signed) {
                            try writeSignedInt(out_bytes, field.int_bits, ev.value);
                        } else {
                            if (ev.value < 0) return error.IntegerOverflow;
                            try writeUnsignedInt(out_bytes, field.int_bits, @intCast(ev.value));
                        }
                        return;
                    }
                }
                if (field.is_signed) {
                    const raw = try std.fmt.parseInt(i64, text, 10);
                    if (field.enum_is_exhaustive) {
                        var valid = false;
                        for (field.enum_variants) |ev| {
                            if (ev.value == raw) {
                                valid = true;
                                break;
                            }
                        }
                        if (!valid) return error.InvalidEnumValue;
                    }
                    try writeSignedInt(out_bytes, field.int_bits, raw);
                } else {
                    const raw = try std.fmt.parseInt(u64, text, 10);
                    if (field.enum_is_exhaustive) {
                        var valid = false;
                        for (field.enum_variants) |ev| {
                            if (ev.value >= 0 and @as(u64, @intCast(ev.value)) == raw) {
                                valid = true;
                                break;
                            }
                        }
                        if (!valid) return error.InvalidEnumValue;
                    }
                    try writeUnsignedInt(out_bytes, field.int_bits, raw);
                }
            },
            .vec2 => {
                var vals: [2]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const v = math.Vec2.init(vals[0], vals[1]);
                @memcpy(out_bytes, std.mem.asBytes(&v));
            },
            .vec3 => {
                var vals: [3]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const v = math.Vec3.init(vals[0], vals[1], vals[2]);
                @memcpy(out_bytes, std.mem.asBytes(&v));
            },
            .vec4 => {
                var vals: [4]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const v = math.Vec4.init(vals[0], vals[1], vals[2], vals[3]);
                @memcpy(out_bytes, std.mem.asBytes(&v));
            },
            .quat => {
                var vals: [4]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const q = math.Quat.init(vals[0], vals[1], vals[2], vals[3]);
                @memcpy(out_bytes, std.mem.asBytes(&q));
            },
            .color => {
                var vals: [4]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const c = math.Color.rgba(vals[0], vals[1], vals[2], vals[3]);
                @memcpy(out_bytes, std.mem.asBytes(&c));
            },
            .transform2d => {
                var vals: [5]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const t: math.Transform2D = .{
                    .position = math.Vec2.init(vals[0], vals[1]),
                    .rotation = vals[2],
                    .scale = math.Vec2.init(vals[3], vals[4]),
                };
                @memcpy(out_bytes, std.mem.asBytes(&t));
            },
            .transform3d => {
                var vals: [10]f32 = undefined;
                try parseFloatTuple(text, &vals);
                const t: math.Transform3D = .{
                    .position = math.Vec3.init(vals[0], vals[1], vals[2]),
                    .rotation = math.Quat.init(vals[3], vals[4], vals[5], vals[6]),
                    .scale = math.Vec3.init(vals[7], vals[8], vals[9]),
                };
                @memcpy(out_bytes, std.mem.asBytes(&t));
            },
            .fixed_string => {
                const cap = field.fixed_string_cap;
                const len_off = std.mem.alignForward(usize, cap, 2);
                @memset(out_bytes, 0);
                const unescaped_len = try parseEscapedString(text, out_bytes[0..cap]);
                std.mem.writeInt(u16, out_bytes[len_off..][0..2], @intCast(unescaped_len), .little);
            },
            .@"struct" => {
                const sub = self.find(field.type_hash) orelse {
                    try parseHexBytes(text, out_bytes);
                    return;
                };
                if (text.len < 2 or text[0] != '{' or text[text.len - 1] != '}') return error.InvalidStructValue;
                sub.default_fn(out_bytes.ptr);
                const inner = std.mem.trim(u8, text[1 .. text.len - 1], " \t");
                if (inner.len == 0) return;

                var cursor: usize = 0;
                while (cursor < inner.len) {
                    const entry = nextDelimitedItem(inner, &cursor, ',');
                    const trimmed = std.mem.trim(u8, entry, " \t");
                    if (trimmed.len == 0) continue;
                    const eq_pos = std.mem.indexOfScalar(u8, trimmed, '=') orelse return error.InvalidStructValue;
                    const key = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
                    const val = std.mem.trim(u8, trimmed[eq_pos + 1 ..], " \t");
                    if (findField(sub, key)) |sf| {
                        try self.parseFieldValue(val, sf, out_bytes[sf.offset .. sf.offset + sf.size]);
                    }
                }
            },
            .array => {
                if (text.len < 2 or text[0] != '[' or text[text.len - 1] != ']') return error.InvalidArrayValue;
                const inner = std.mem.trim(u8, text[1 .. text.len - 1], " \t");
                if (field.array_len == 0) return;
                if (inner.len == 0) return error.InvalidArrayValue;
                var cursor: usize = 0;
                const elem_desc = self.resolveElemFieldDesc(field);
                for (0..field.array_len) |i| {
                    const item = nextDelimitedItem(inner, &cursor, ',');
                    if (std.mem.trim(u8, item, " \t").len == 0) return error.InvalidArrayValue;
                    const start = i * field.elem_size;
                    try self.parseFieldValue(item, &elem_desc, out_bytes[start .. start + field.elem_size]);
                }
            },
            .optional => {
                if (field.optional_ops) |ops| {
                    if (field.elem_desc) |elem| {
                        if (std.mem.eql(u8, text, "null")) {
                            ops.set_none_fn(out_bytes.ptr);
                            return;
                        }
                        if (elem.size == 0) {
                            var dummy: [1]u8 = .{0};
                            try self.parseFieldValue(text, elem, &.{});
                            ops.set_some_fn(out_bytes.ptr, &dummy);
                            return;
                        }
                        if (elem.size <= 4096) {
                            var child_buf: [4096]u8 = @splat(0);
                            try self.parseFieldValue(text, elem, child_buf[0..elem.size]);
                            ops.set_some_fn(out_bytes.ptr, &child_buf);
                            return;
                        }
                    }
                }
                try parseHexBytes(text, out_bytes);
            },
            else => try parseHexBytes(text, out_bytes),
        }
    }

    fn resolveElemFieldDesc(self: *const TypeRegistry, field: *const FieldDesc) FieldDesc {
        if (field.elem_desc) |ed| {
            var copy = ed.*;
            if (copy.enum_variants.len == 0) {
                if (self.find(copy.type_hash)) |sub| {
                    copy.enum_variants = sub.enum_variants;
                }
            }
            return copy;
        }
        const sub = self.find(field.elem_type_hash);
        return .{
            .name = "",
            .offset = 0,
            .size = field.elem_size,
            .alignment = 1,
            .type_hash = field.elem_type_hash,
            .type_name = if (sub) |s| s.name else "",
            .kind = field.elem_kind,
            .is_signed = false,
            .int_bits = @intCast(field.elem_size * 8),
            .enum_variants = if (sub) |s| s.enum_variants else &.{},
        };
    }
};

fn floatEq(comptime F: type, a: F, b: F) bool {
    if (std.math.isNan(a) and std.math.isNan(b)) return true;
    return a == b;
}

fn readUnsignedInt(bytes: []const u8) u64 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], .little),
        4 => std.mem.readInt(u32, bytes[0..4], .little),
        8 => std.mem.readInt(u64, bytes[0..8], .little),
        else => 0,
    };
}

fn readSignedInt(bytes: []const u8) i64 {
    return switch (bytes.len) {
        1 => @as(i8, @bitCast(bytes[0])),
        2 => std.mem.readInt(i16, bytes[0..2], .little),
        4 => std.mem.readInt(i32, bytes[0..4], .little),
        8 => std.mem.readInt(i64, bytes[0..8], .little),
        else => 0,
    };
}

fn writeUnsignedInt(bytes: []u8, bits: u16, v: u64) !void {
    if (bits > 0 and bits < 64) {
        const max_val: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        if (v > max_val) return error.IntegerOverflow;
    }
    switch (bytes.len) {
        0 => if (v != 0) return error.IntegerOverflow,
        1 => bytes[0] = std.math.cast(u8, v) orelse return error.IntegerOverflow,
        2 => std.mem.writeInt(u16, bytes[0..2], std.math.cast(u16, v) orelse return error.IntegerOverflow, .little),
        4 => std.mem.writeInt(u32, bytes[0..4], std.math.cast(u32, v) orelse return error.IntegerOverflow, .little),
        8 => std.mem.writeInt(u64, bytes[0..8], v, .little),
        else => return error.UnsupportedFieldType,
    }
}

fn writeSignedInt(bytes: []u8, bits: u16, v: i64) !void {
    if (bits > 0 and bits < 64) {
        const min_val: i64 = -(@as(i64, 1) << @intCast(bits - 1));
        const max_val: i64 = (@as(i64, 1) << @intCast(bits - 1)) - 1;
        if (v < min_val or v > max_val) return error.IntegerOverflow;
    }
    switch (bytes.len) {
        0 => if (v != 0) return error.IntegerOverflow,
        1 => bytes[0] = @bitCast(std.math.cast(i8, v) orelse return error.IntegerOverflow),
        2 => std.mem.writeInt(i16, bytes[0..2], std.math.cast(i16, v) orelse return error.IntegerOverflow, .little),
        4 => std.mem.writeInt(i32, bytes[0..4], std.math.cast(i32, v) orelse return error.IntegerOverflow, .little),
        8 => std.mem.writeInt(i64, bytes[0..8], v, .little),
        else => return error.UnsupportedFieldType,
    }
}

fn parseFloatTuple(text: []const u8, out: []f32) !void {
    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return error.InvalidTupleValue;
    const inner = text[1 .. text.len - 1];
    var idx: usize = 0;
    var start: usize = 0;
    while (start <= inner.len and idx < out.len) {
        var end = start;
        while (end < inner.len and inner[end] != ',' and inner[end] != ';') : (end += 1) {}
        const tok = std.mem.trim(u8, inner[start..end], " \t");
        out[idx] = try std.fmt.parseFloat(f32, tok);
        idx += 1;
        start = end + 1;
    }
    if (idx != out.len) return error.InvalidTupleValue;
}

fn writeEscapedString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(ch),
        }
    }
    try writer.writeByte('"');
}

fn parseEscapedString(text: []const u8, out: []u8) !usize {
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return error.InvalidStringValue;
    const inner = text[1 .. text.len - 1];
    var r: usize = 0;
    var w: usize = 0;
    while (r < inner.len) {
        var ch = inner[r];
        r += 1;
        if (ch == '\\' and r < inner.len) {
            ch = switch (inner[r]) {
                '"' => '"',
                '\\' => '\\',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => inner[r],
            };
            r += 1;
        }
        if (w < out.len) {
            out[w] = ch;
            w += 1;
        }
    }
    return w;
}

fn writeHexBytes(writer: *std.Io.Writer, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    try writer.writeAll("0x");
    for (bytes) |b| {
        try writer.writeByte(digits[b >> 4]);
        try writer.writeByte(digits[b & 0x0F]);
    }
}

fn parseHexBytes(text: []const u8, out: []u8) !void {
    if (!std.mem.startsWith(u8, text, "0x")) return error.InvalidHexValue;
    const hex = text[2..];
    if (hex.len != out.len * 2) return error.FieldSizeMismatch;
    for (0..out.len) |i| {
        out[i] = try std.fmt.parseInt(u8, hex[i * 2 .. i * 2 + 2], 16);
    }
}

fn nextDelimitedItem(s: []const u8, cursor: *usize, delim: u8) []const u8 {
    const start = cursor.*;
    var depth_brace: usize = 0;
    var depth_bracket: usize = 0;
    var depth_paren: usize = 0;
    var in_quotes = false;
    var escaped = false;

    var i = start;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (in_quotes) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_quotes = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_quotes = true,
            '{' => depth_brace += 1,
            '}' => if (depth_brace > 0) {
                depth_brace -= 1;
            },
            '[' => depth_bracket += 1,
            ']' => if (depth_bracket > 0) {
                depth_bracket -= 1;
            },
            '(' => depth_paren += 1,
            ')' => if (depth_paren > 0) {
                depth_paren -= 1;
            },
            else => {
                if (ch == delim and depth_brace == 0 and depth_bracket == 0 and depth_paren == 0) {
                    cursor.* = i + 1;
                    return s[start..i];
                }
            },
        }
    }
    cursor.* = s.len;
    return s[start..s.len];
}

test "TypeRegistry registers types, computes diffs skipping transient, and round-trips text values" {
    const Mode = enum(u8) { idle = 0, run = 1, jump = 2 };
    const Stats = struct {
        pub const reflect_name: []const u8 = "gamique.test.Stats";
        pub const reflect_meta = .{
            .runtime_seq = meta.FieldMeta{ .transient = true },
        };

        mode: Mode = .idle,
        hp: i32 = 100,
        speed: f32 = 5.5,
        pos: math.Vec3 = math.Vec3.init(1, 2, 3),
        tint: math.Color = math.Color.rgba(1, 0.5, 0.25, 1),
        name: meta.FixedString(24) = meta.FixedString(24).empty,
        scores: [3]u32 = .{ 10, 20, 30 },
        runtime_seq: u32 = 0,
    };

    var reg = TypeRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const th = try reg.register(Stats);
    const desc = reg.find(th).?;
    try std.testing.expect(reg.findByName("gamique.test.Stats") != null);
    try std.testing.expectEqual(@as(usize, 8), desc.fields.len);

    // Text round-trip every non-transient field
    var src: Stats = .{
        .mode = .jump,
        .hp = -42,
        .speed = 12.25,
        .pos = math.Vec3.init(4.5, -2.0, 9.0),
        .tint = math.Color.rgba(0.2, 0.4, 0.6, 0.8),
        .name = meta.FixedString(24).fromSlice("Hero \"One\""),
        .scores = .{ 7, 8, 9 },
        .runtime_seq = 123,
    };
    var dst: Stats = .{};

    var buf: [256]u8 = undefined;
    for (desc.fields) |*f| {
        if (f.meta.transient) continue;
        var w = std.Io.Writer.fixed(&buf);
        try reg.formatFieldValue(&w, f, TypeRegistry.getFieldBytes(@ptrCast(&src), f));
        const formatted = w.buffered();
        try reg.parseFieldValue(formatted, f, @as([*]u8, @ptrCast(&dst))[f.offset .. f.offset + f.size]);
    }
    try std.testing.expectEqual(Mode.jump, dst.mode);
    try std.testing.expectEqual(@as(i32, -42), dst.hp);
    try std.testing.expectApproxEqAbs(@as(f32, 12.25), dst.speed, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.5), dst.pos.x, 1e-6);
    try std.testing.expectEqualStrings("Hero \"One\"", dst.name.slice());
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 9 }, &dst.scores);

    // Diffing skips transient runtime_seq
    var modified = src;
    modified.hp = 99;
    modified.runtime_seq = 999;
    const diffs = try reg.diffValues(desc, @ptrCast(&src), @ptrCast(&modified), std.testing.allocator);
    defer freeDiffs(std.testing.allocator, diffs);
    try std.testing.expectEqual(@as(usize, 1), diffs.len);
    try std.testing.expectEqualStrings("hp", diffs[0].field_name);

    try TypeRegistry.applyDiffs(desc, @ptrCast(&src), diffs, false);
    try std.testing.expectEqual(@as(i32, 99), src.hp);
    try TypeRegistry.applyDiffs(desc, @ptrCast(&src), diffs, true);
    try std.testing.expectEqual(@as(i32, -42), src.hp);

    // Dynamic unregister
    try std.testing.expect(reg.unregister(th));
    try std.testing.expect(!reg.contains(th));
}

test "TypeRegistry handles signed/FixedString/nested arrays, signed/u32/0-byte enums, optionals, overflow errors, zeroed padding, and validation" {
    const SignedEnum = enum(i8) { neg = -2, zero = 0, pos = 3 };
    const HighBitEnum = enum(u32) { low = 1, high = 0x8000_0005 };
    const UnitEnum = enum { only };
    const PaddedInner = struct {
        pub const reflect_name: []const u8 = "gamique.test.PaddedInner";
        flag: bool = true,
        val: f32 = 1.5,
    };
    const Complex = struct {
        pub const reflect_name: []const u8 = "gamique.test.Complex";
        pub const reflect_meta = .{
            .transient_id = meta.FieldMeta{ .transient = true },
        };

        small: i16 = 0,
        byte_u: u8 = 0,
        s_enum: SignedEnum = .zero,
        u_enum: HighBitEnum = .low,
        z_enum: UnitEnum = .only,
        neg_arr: [3]i32 = .{ -10, 0, 25 },
        str_arr: [2]meta.FixedString(16) = .{
            meta.FixedString(16).fromSlice("alpha"),
            meta.FixedString(16).fromSlice("beta, \"q\""),
        },
        nested_arr: [2][2]i16 = .{ .{ -1, 2 }, .{ -3, 4 } },
        opt_int: ?i32 = null,
        opt_str: ?meta.FixedString(16) = null,
        opt_bool: ?bool = null,
        inner: PaddedInner = .{},
        f_val: f32 = 0.0,
        transient_id: u32 = 42,
    };

    var reg = TypeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const th = try reg.register(Complex);
    const desc = reg.find(th).?;

    // 1. default_fn zeroes all padding bytes deterministically.
    var raw_a: [@sizeOf(Complex)]u8 = undefined;
    var raw_b: [@sizeOf(Complex)]u8 = undefined;
    @memset(&raw_a, 0xAA);
    @memset(&raw_b, 0x55);
    desc.default_fn(&raw_a);
    desc.default_fn(&raw_b);
    try std.testing.expectEqualSlices(u8, &raw_a, &raw_b);

    // 2. Round-trip every field including signed/FixedString/nested arrays, signed/u32/0-byte enums, and optionals.
    var src: Complex = .{
        .small = -1234,
        .byte_u = 250,
        .s_enum = .neg,
        .u_enum = .high,
        .z_enum = .only,
        .neg_arr = .{ -99, -1, 42 },
        .str_arr = .{
            meta.FixedString(16).fromSlice("first"),
            meta.FixedString(16).fromSlice("sec, \"ond\""),
        },
        .nested_arr = .{ .{ -5, 6 }, .{ 7, -8 } },
        .opt_int = -7,
        .opt_str = meta.FixedString(16).fromSlice("opt_hi"),
        .opt_bool = true,
        .inner = .{ .flag = false, .val = -2.5 },
        .f_val = -0.0,
        .transient_id = 999,
    };
    var dst: Complex = .{};
    var buf: [512]u8 = undefined;
    for (desc.fields) |*f| {
        if (f.meta.transient) continue;
        var w = std.Io.Writer.fixed(&buf);
        try reg.formatFieldValue(&w, f, TypeRegistry.getFieldBytes(@ptrCast(&src), f));
        try reg.parseFieldValue(w.buffered(), f, @as([*]u8, @ptrCast(&dst))[f.offset .. f.offset + f.size]);
    }
    try std.testing.expectEqual(@as(i16, -1234), dst.small);
    try std.testing.expectEqual(@as(u8, 250), dst.byte_u);
    try std.testing.expectEqual(SignedEnum.neg, dst.s_enum);
    try std.testing.expectEqual(HighBitEnum.high, dst.u_enum);
    try std.testing.expectEqual(UnitEnum.only, dst.z_enum);
    try std.testing.expectEqualSlices(i32, &.{ -99, -1, 42 }, &dst.neg_arr);
    try std.testing.expectEqualStrings("first", dst.str_arr[0].slice());
    try std.testing.expectEqualStrings("sec, \"ond\"", dst.str_arr[1].slice());
    try std.testing.expectEqualSlices(i16, &.{ -5, 6 }, &dst.nested_arr[0]);
    try std.testing.expectEqualSlices(i16, &.{ 7, -8 }, &dst.nested_arr[1]);
    try std.testing.expectEqual(@as(?i32, -7), dst.opt_int);
    try std.testing.expectEqualStrings("opt_hi", dst.opt_str.?.slice());
    try std.testing.expectEqual(@as(?bool, true), dst.opt_bool);
    try std.testing.expectEqual(false, dst.inner.flag);
    try std.testing.expectApproxEqAbs(@as(f32, -2.5), dst.inner.val, 1e-6);

    // Optional null round-trip
    src.opt_int = null;
    src.opt_str = null;
    src.opt_bool = null;
    for ([_][]const u8{ "opt_int", "opt_str", "opt_bool" }) |fname| {
        const f = TypeRegistry.findField(desc, fname).?;
        var w = std.Io.Writer.fixed(&buf);
        try reg.formatFieldValue(&w, f, TypeRegistry.getFieldBytes(@ptrCast(&src), f));
        try std.testing.expectEqualStrings("null", w.buffered());
        try reg.parseFieldValue(w.buffered(), f, @as([*]u8, @ptrCast(&dst))[f.offset .. f.offset + f.size]);
    }
    try std.testing.expect(dst.opt_int == null);
    try std.testing.expect(dst.opt_str == null);
    try std.testing.expect(dst.opt_bool == null);

    // 3. Out-of-range integers return IntegerOverflow instead of panicking or truncating.
    const f_small = TypeRegistry.findField(desc, "small").?;
    const f_byte = TypeRegistry.findField(desc, "byte_u").?;
    try std.testing.expectError(error.IntegerOverflow, reg.parseFieldValue("40000", f_small, @as([*]u8, @ptrCast(&dst))[f_small.offset .. f_small.offset + f_small.size]));
    try std.testing.expectError(error.IntegerOverflow, reg.parseFieldValue("-40000", f_small, @as([*]u8, @ptrCast(&dst))[f_small.offset .. f_small.offset + f_small.size]));
    try std.testing.expectError(error.IntegerOverflow, reg.parseFieldValue("300", f_byte, @as([*]u8, @ptrCast(&dst))[f_byte.offset .. f_byte.offset + f_byte.size]));

    // 4. Semantic fieldBytesEqual ignores -0.0 vs +0.0, NaN vs NaN, dirty padding, dirty null optional payload, and FixedString tail.
    var eq_a: Complex = .{ .f_val = -0.0, .opt_int = null, .inner = .{ .flag = true, .val = 3.0 } };
    var eq_b: Complex = .{ .f_val = 0.0, .opt_int = null, .inner = .{ .flag = true, .val = 3.0 } };
    const inner_f = TypeRegistry.findField(desc, "inner").?;
    const opt_f = TypeRegistry.findField(desc, "opt_int").?;
    // Scribble padding byte inside inner (PaddedInner is auto-layout: val is f32 at offset 0, flag is bool at offset 4, padding is offset 5..8).
    @as([*]u8, @ptrCast(&eq_a.inner))[5] = 0xAA;
    @as([*]u8, @ptrCast(&eq_b.inner))[5] = 0x55;
    // Scribble inactive bytes of null optional differently.
    @as([*]u8, @ptrCast(&eq_a.opt_int))[0] = 0x11;
    @as([*]u8, @ptrCast(&eq_b.opt_int))[0] = 0x22;
    const eq_diffs = try reg.diffValues(desc, @ptrCast(&eq_a), @ptrCast(&eq_b), std.testing.allocator);
    defer freeDiffs(std.testing.allocator, eq_diffs);
    try std.testing.expectEqual(@as(usize, 0), eq_diffs.len);
    try std.testing.expect(reg.fieldBytesEqual(inner_f, TypeRegistry.getFieldBytes(@ptrCast(&eq_a), inner_f), TypeRegistry.getFieldBytes(@ptrCast(&eq_b), inner_f)));
    try std.testing.expect(reg.fieldBytesEqual(opt_f, TypeRegistry.getFieldBytes(@ptrCast(&eq_a), opt_f), TypeRegistry.getFieldBytes(@ptrCast(&eq_b), opt_f)));

    eq_a.f_val = std.math.nan(f32);
    eq_b.f_val = std.math.nan(f32);
    const nan_diffs = try reg.diffValues(desc, @ptrCast(&eq_a), @ptrCast(&eq_b), std.testing.allocator);
    defer freeDiffs(std.testing.allocator, nan_diffs);
    try std.testing.expectEqual(@as(usize, 0), nan_diffs.len);

    // 5. validateAndSanitizeBytes resets transient fields and rejects invalid bool / enum / FixedString.len.
    var san: Complex = .{ .transient_id = 7777 };
    try reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&san));
    try std.testing.expectEqual(@as(u32, 42), san.transient_id);

    var bad_bool = san;
    @as([*]u8, @ptrCast(&bad_bool.inner.flag))[0] = 2;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&bad_bool)));

    var bad_enum = san;
    @as([*]u8, @ptrCast(&bad_enum.s_enum))[0] = 99;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&bad_enum)));

    var bad_str = san;
    bad_str.str_arr[0].len = 100;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&bad_str)));

    var bad_opt_bool = san;
    bad_opt_bool.opt_bool = false;
    const b_payload_off = @intFromPtr(&bad_opt_bool.opt_bool.?) - @intFromPtr(&bad_opt_bool.opt_bool);
    const b_tag_off: usize = if (b_payload_off == 0) @sizeOf(bool) else 0;
    @as([*]u8, @ptrCast(&bad_opt_bool.opt_bool))[b_tag_off] = 2;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&bad_opt_bool)));

    var bad_opt_int = san;
    bad_opt_int.opt_int = 123;
    const payload_off = @intFromPtr(&bad_opt_int.opt_int.?) - @intFromPtr(&bad_opt_int.opt_int);
    const tag_off: usize = if (payload_off == 0) @sizeOf(i32) else 0;
    @as([*]u8, @ptrCast(&bad_opt_int.opt_int))[tag_off] = 2;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(desc, std.mem.asBytes(&bad_opt_int)));
}

test "parseFieldValue validates exhaustive numeric enum fallback while allowing non-exhaustive" {
    const Exh = enum(u8) { a = 1, b = 3 };
    const Open = enum(u8) { a = 1, _ };
    const S = struct {
        exh: Exh = .a,
        open: Open = .a,
    };
    var reg = TypeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const desc = comptime meta.describeType(S);
    var s: S = .{};

    const f_exh = TypeRegistry.findField(&desc, "exh").?;
    const exh_bytes = std.mem.asBytes(&s)[f_exh.offset .. f_exh.offset + f_exh.size];
    try reg.parseFieldValue("3", f_exh, exh_bytes);
    try std.testing.expectEqual(Exh.b, s.exh);
    try std.testing.expectError(error.InvalidEnumValue, reg.parseFieldValue("99", f_exh, exh_bytes));

    const f_open = TypeRegistry.findField(&desc, "open").?;
    const open_bytes = std.mem.asBytes(&s)[f_open.offset .. f_open.offset + f_open.size];
    try reg.parseFieldValue("42", f_open, open_bytes);
    try std.testing.expectEqual(@as(u8, 42), @intFromEnum(s.open));
}

test "TypeRegistry owner tags isolate dynamic types and protect host built-ins" {
    const gpa = std.testing.allocator;
    var reg = TypeRegistry.init(gpa);
    defer reg.deinit();

    const host_hash = try reg.register(math.Vec3);
    const dyn_a = hash.typeHashFromName("game.DynA");
    const dyn_b = hash.typeHashFromName("game.DynB");

    var name_buf = [_]u8{ 'D', 'y', 'n', 'A' };
    _ = try reg.registerOwnedPod(dyn_a, &name_buf, 16, 4, .@"struct", 1);
    // Poison caller buffer to confirm host owns an independent copy.
    @memset(&name_buf, 'X');
    try std.testing.expectEqualStrings("DynA", reg.find(dyn_a).?.name);
    try std.testing.expectEqualStrings("DynA", reg.findByName("DynA").?.name);

    _ = try reg.registerOwnedPod(dyn_b, "DynB", 8, 4, .@"struct", 1);
    // Attempting to overwrite a host-owned type with owner_tag != 0 is ignored.
    _ = try reg.registerOwnedPod(host_hash, "EvilVec3", 1, 1, .int, 1);
    try std.testing.expectEqual(@sizeOf(math.Vec3), reg.find(host_hash).?.size);
    try std.testing.expectEqual(@as(u32, 0), reg.ownerOf(host_hash));

    // Re-register DynA under generation 2 and purge generation 1.
    _ = try reg.registerOwnedPod(dyn_a, "DynA_v2", 32, 8, .@"struct", 2);
    try std.testing.expect(reg.findByName("DynA") == null);
    try std.testing.expectEqualStrings("DynA_v2", reg.find(dyn_a).?.name);
    try std.testing.expectEqual(@as(usize, 1), reg.unregisterByOwner(1));
    try std.testing.expect(reg.find(dyn_b) == null);
    try std.testing.expect(reg.find(dyn_a) != null);
    try std.testing.expect(reg.find(host_hash) != null);

    try std.testing.expectEqual(@as(usize, 1), reg.unregisterByOwner(2));
    try std.testing.expect(reg.find(dyn_a) == null);
    try std.testing.expect(reg.find(host_hash) != null);
}

test "validateAndSanitizeField accepts non-exhaustive unsigned and signed enums" {
    const Exh = enum(u8) { a = 1, b = 3 };
    const OpenU = enum(u8) { a = 1, _ };
    const OpenI = enum(i16) { neg = -2, _ };
    const S = struct {
        exh: Exh = .a,
        open_u: OpenU = .a,
        open_i: OpenI = .neg,
    };
    var reg = TypeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const desc = comptime meta.describeType(S);
    var s: S = .{
        .exh = .b,
        .open_u = @fromBackingInt(42),
        .open_i = @fromBackingInt(-123),
    };
    try reg.validateAndSanitizeBytes(&desc, std.mem.asBytes(&s));

    // Exhaustive enum with invalid tag must still be rejected.
    var bad = s;
    @as([*]u8, @ptrCast(&bad.exh))[0] = 99;
    try std.testing.expectError(error.InvalidBinaryData, reg.validateAndSanitizeBytes(&desc, std.mem.asBytes(&bad)));
}
