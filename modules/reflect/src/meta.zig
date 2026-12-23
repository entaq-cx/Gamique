//! Comptime reflection metadata generation using Zig 0.17.1 `@typeInfo`.

const std = @import("std");
const math = @import("gamique_math");
const hash = @import("hash.zig");

pub const TypeHash = hash.TypeHash;

/// Zero-allocation fixed-capacity UTF-8 string value type supported natively by reflection.
pub fn FixedString(comptime cap: usize) type {
    comptime {
        if (cap == 0 or cap > std.math.maxInt(u16)) {
            @compileError("FixedString capacity must be in 1..65535");
        }
    }
    return extern struct {
        const Self = @This();
        pub const reflect_fixed_string: bool = true;
        pub const capacity: usize = cap;

        buf: [cap]u8 = @splat(0),
        len: u16 = 0,

        pub const empty: Self = .{};

        pub fn fromSlice(text: []const u8) Self {
            var self: Self = .{};
            self.set(text);
            return self;
        }

        pub fn set(self: *Self, text: []const u8) void {
            const n = @min(text.len, cap);
            self.buf = @splat(0);
            if (n > 0) @memcpy(self.buf[0..n], text[0..n]);
            self.len = @intCast(n);
        }

        pub inline fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub inline fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn eql(a: Self, b: Self) bool {
            return a.len == b.len and std.mem.eql(u8, a.slice(), b.slice());
        }
    };
}

pub const SemanticKind = enum(u8) {
    none = 0,
    asset_ref = 1,
    entity_ref = 2,
    color = 3,
    euler_degrees = 4,
    radians = 5,
    normalized = 6,
    percent = 7,
    bitmask = 8,
    uuid = 9,
    file_path = 10,
    multiline_text = 11,
};

pub const Range = struct {
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    step: f64 = 0.0,
};

pub const FieldMeta = struct {
    tooltip: []const u8 = "",
    category: []const u8 = "",
    range: ?Range = null,
    semantic: SemanticKind = .none,
    asset_type_name: []const u8 = "",
    read_only: bool = false,
    transient: bool = false,
    hidden: bool = false,
    display_name: []const u8 = "",
};

pub const FieldKind = enum(u8) {
    bool,
    int,
    float,
    @"enum",
    @"struct",
    @"union",
    array,
    slice,
    optional,
    vec2,
    vec3,
    vec4,
    quat,
    color,
    transform2d,
    transform3d,
    fixed_string,
    opaque_bytes,
};

pub const EnumVariantDesc = struct {
    name: []const u8,
    value: i64,
};

pub const OptionalOps = struct {
    is_some_fn: *const fn (opt_bytes: [*]const u8) bool,
    get_payload_fn: *const fn (opt_bytes: [*]const u8, out_child: [*]u8) bool,
    set_none_fn: *const fn (opt_bytes: [*]u8) void,
    set_some_fn: *const fn (opt_bytes: [*]u8, child_bytes: [*]const u8) void,
    validate_raw_fn: *const fn (opt_bytes: [*]const u8) bool,
};

pub const FieldDesc = struct {
    name: []const u8,
    offset: usize,
    size: usize,
    alignment: usize,
    type_hash: TypeHash,
    type_name: []const u8,
    kind: FieldKind,
    meta: FieldMeta = .{},
    is_signed: bool = false,
    int_bits: u16 = 0,
    array_len: usize = 0,
    elem_type_hash: TypeHash = .invalid,
    elem_size: usize = 0,
    elem_kind: FieldKind = .opaque_bytes,
    elem_desc: ?*const FieldDesc = null,
    optional_ops: ?*const OptionalOps = null,
    fixed_string_cap: usize = 0,
    enum_variants: []const EnumVariantDesc = &.{},
    enum_is_exhaustive: bool = true,
    default_bytes: ?[]const u8 = null,
};

pub const TypeDesc = struct {
    hash: TypeHash,
    name: []const u8,
    version: u32 = 1,
    category: []const u8 = "",
    size: usize,
    alignment: usize,
    kind: FieldKind,
    fields: []const FieldDesc = &.{},
    enum_variants: []const EnumVariantDesc = &.{},
    enum_is_exhaustive: bool = true,
    default_fn: *const fn ([*]u8) void,
    copy_fn: *const fn ([*]u8, [*]const u8) void,
    eql_fn: *const fn ([*]const u8, [*]const u8) bool,
};

pub fn classifyKind(comptime T: type) FieldKind {
    if (T == math.Vec2) return .vec2;
    if (T == math.Vec3) return .vec3;
    if (T == math.Vec4) return .vec4;
    if (T == math.Quat) return .quat;
    if (T == math.Color) return .color;
    if (T == math.Transform2D) return .transform2d;
    if (T == math.Transform3D) return .transform3d;

    return switch (@typeInfo(T)) {
        .bool => .bool,
        .int => .int,
        .float => .float,
        .@"enum" => .@"enum",
        .@"struct" => if (@hasDecl(T, "reflect_fixed_string") and T.reflect_fixed_string)
            .fixed_string
        else
            .@"struct",
        .@"union" => .@"union",
        .array => .array,
        .pointer => |ptr| if (ptr.size == .slice) .slice else .opaque_bytes,
        .optional => .optional,
        else => .opaque_bytes,
    };
}

fn enumVariants(comptime E: type) []const EnumVariantDesc {
    const info = @typeInfo(E).@"enum";
    const out = comptime blk: {
        var arr: [info.field_names.len]EnumVariantDesc = undefined;
        for (info.field_names, info.field_values, 0..) |fname, fval, i| {
            arr[i] = .{
                .name = fname,
                .value = if (@bitSizeOf(info.tag_type) == 0) 0 else @intCast(fval),
            };
        }
        break :blk arr;
    };
    return &out;
}

fn makeOptionalOps(comptime OptT: type) OptionalOps {
    const Child = @typeInfo(OptT).optional.child;

    const has_separate_tag = (@sizeOf(OptT) > @sizeOf(Child) and @sizeOf(OptT) > 0);
    const Thunks = struct {
        fn layoutOffsets() struct { payload_off: usize, tag_off: usize } {
            var zero_c: Child = undefined;
            initDefaultClean(Child, &zero_c);
            var some_opt: OptT = zero_c;
            const payload_off = @intFromPtr(&some_opt.?) - @intFromPtr(&some_opt);
            const tag_off: usize = if (payload_off == 0) @sizeOf(Child) else 0;
            return .{ .payload_off = payload_off, .tag_off = tag_off };
        }
        fn isSome(opt_bytes: [*]const u8) bool {
            if (@sizeOf(OptT) == 0) return false;
            if (has_separate_tag) {
                return opt_bytes[layoutOffsets().tag_off] != 0;
            }
            var opt: OptT = undefined;
            @memcpy(std.mem.asBytes(&opt), opt_bytes[0..@sizeOf(OptT)]);
            return opt != null;
        }
        fn getPayload(opt_bytes: [*]const u8, out_child: [*]u8) bool {
            if (@sizeOf(OptT) == 0) return false;
            if (has_separate_tag) {
                const lo = layoutOffsets();
                if (opt_bytes[lo.tag_off] == 0) return false;
                if (@sizeOf(Child) > 0) {
                    @memcpy(out_child[0..@sizeOf(Child)], opt_bytes[lo.payload_off .. lo.payload_off + @sizeOf(Child)]);
                }
                return true;
            }
            var opt: OptT = undefined;
            @memcpy(std.mem.asBytes(&opt), opt_bytes[0..@sizeOf(OptT)]);
            if (opt) |val| {
                if (@sizeOf(Child) > 0) {
                    @memcpy(out_child[0..@sizeOf(Child)], std.mem.asBytes(&val));
                }
                return true;
            }
            return false;
        }
        fn setNone(opt_bytes: [*]u8) void {
            if (@sizeOf(OptT) == 0) return;
            if (has_separate_tag) {
                @memset(opt_bytes[0..@sizeOf(OptT)], 0);
                return;
            }
            const opt: OptT = null;
            @memcpy(opt_bytes[0..@sizeOf(OptT)], std.mem.asBytes(&opt));
        }
        fn setSome(opt_bytes: [*]u8, child_bytes: [*]const u8) void {
            if (@sizeOf(OptT) == 0) return;
            if (has_separate_tag) {
                const lo = layoutOffsets();
                @memset(opt_bytes[0..@sizeOf(OptT)], 0);
                if (@sizeOf(Child) > 0) {
                    @memcpy(opt_bytes[lo.payload_off .. lo.payload_off + @sizeOf(Child)], child_bytes[0..@sizeOf(Child)]);
                }
                opt_bytes[lo.tag_off] = 1;
                return;
            }
            var child: Child = undefined;
            if (@sizeOf(Child) > 0) {
                @memcpy(std.mem.asBytes(&child), child_bytes[0..@sizeOf(Child)]);
            }
            const opt: OptT = child;
            @memcpy(opt_bytes[0..@sizeOf(OptT)], std.mem.asBytes(&opt));
        }
        fn validateRaw(opt_bytes: [*]const u8) bool {
            if (@sizeOf(OptT) == 0) return true;
            if (Child == bool and @sizeOf(OptT) == 1) {
                return opt_bytes[0] <= 2;
            }
            if (has_separate_tag) {
                return opt_bytes[layoutOffsets().tag_off] <= 1;
            }
            return true;
        }
    };

    return .{
        .is_some_fn = Thunks.isSome,
        .get_payload_fn = Thunks.getPayload,
        .set_none_fn = Thunks.setNone,
        .set_some_fn = Thunks.setSome,
        .validate_raw_fn = Thunks.validateRaw,
    };
}

fn describeValueField(
    comptime F: type,
    comptime fname: []const u8,
    comptime offset: usize,
    comptime meta_val: FieldMeta,
    comptime default_bytes: ?[]const u8,
) FieldDesc {
    const kind = classifyKind(F);
    var desc: FieldDesc = .{
        .name = fname,
        .offset = offset,
        .size = @sizeOf(F),
        .alignment = @alignOf(F),
        .type_hash = hash.typeHash(F),
        .type_name = hash.canonicalTypeName(F),
        .kind = kind,
        .meta = meta_val,
        .default_bytes = default_bytes,
    };

    switch (@typeInfo(F)) {
        .int => |ii| {
            desc.is_signed = ii.signedness == .signed;
            desc.int_bits = ii.bits;
        },
        .@"enum" => |ei| {
            const ti = @typeInfo(ei.tag_type).int;
            desc.is_signed = ti.signedness == .signed;
            desc.int_bits = ti.bits;
            desc.enum_variants = enumVariants(F);
            desc.enum_is_exhaustive = ei.mode == .exhaustive;
        },
        .array => |ai| {
            desc.array_len = ai.len;
            desc.elem_type_hash = hash.typeHash(ai.child);
            desc.elem_size = @sizeOf(ai.child);
            desc.elem_kind = classifyKind(ai.child);
            const elem_store = comptime struct {
                const val: FieldDesc = describeValueField(ai.child, "", 0, .{}, null);
            };
            desc.elem_desc = &elem_store.val;
        },
        .pointer => |pi| {
            if (pi.size == .slice) {
                desc.elem_type_hash = hash.typeHash(pi.child);
                desc.elem_size = @sizeOf(pi.child);
                desc.elem_kind = classifyKind(pi.child);
                const elem_store = comptime struct {
                    const val: FieldDesc = describeValueField(pi.child, "", 0, .{}, null);
                };
                desc.elem_desc = &elem_store.val;
            }
        },
        .optional => |oi| {
            desc.elem_type_hash = hash.typeHash(oi.child);
            desc.elem_size = @sizeOf(oi.child);
            desc.elem_kind = classifyKind(oi.child);
            const elem_store = comptime struct {
                const val: FieldDesc = describeValueField(oi.child, "", 0, .{}, null);
            };
            desc.elem_desc = &elem_store.val;
            const ops_store = comptime struct {
                const ops: OptionalOps = makeOptionalOps(F);
            };
            desc.optional_ops = &ops_store.ops;
        },
        else => {},
    }

    if (kind == .fixed_string) {
        desc.fixed_string_cap = F.capacity;
    }

    return desc;
}

fn extractFieldMeta(comptime Container: type, comptime field_name: [:0]const u8) FieldMeta {
    if (@hasDecl(Container, "reflect_meta")) {
        const meta_val = Container.reflect_meta;
        const MetaT = @TypeOf(meta_val);
        if (@typeInfo(MetaT) == .@"struct" and @hasField(MetaT, field_name)) {
            return @field(meta_val, field_name);
        }
    }
    return .{};
}

fn buildFieldDesc(comptime Container: type, comptime index: usize) FieldDesc {
    const sinfo = @typeInfo(Container).@"struct";
    const fname = sinfo.field_names[index];
    const F = sinfo.field_types[index];
    const attrs = sinfo.field_attrs[index];
    const meta = extractFieldMeta(Container, fname);

    const def_bytes: ?[]const u8 = if (comptime attrs.defaultValue(F)) |dv| blk: {
        const stored = comptime struct {
            const val: F = dv;
        };
        if (@sizeOf(F) > 0) {
            break :blk std.mem.asBytes(&stored.val);
        }
        break :blk null;
    } else null;

    return describeValueField(F, fname, @offsetOf(Container, fname), meta, def_bytes);
}

/// Padding-safe field-wise equality for reflected value types.
pub fn valuesEqual(comptime T: type, a: *const T, b: *const T) bool {
    if (@sizeOf(T) == 0) return true;
    const info = @typeInfo(T);
    switch (info) {
        .bool, .int, .@"enum" => return a.* == b.*,
        .float => {
            if (std.math.isNan(a.*) and std.math.isNan(b.*)) return true;
            return a.* == b.*;
        },
        .@"struct" => |si| {
            if (si.layout == .@"packed") {
                return a.* == b.*;
            }
            if (@hasDecl(T, "reflect_fixed_string") and T.reflect_fixed_string) {
                return a.eql(b.*);
            }
            if (T == math.Vec2) return a.x == b.x and a.y == b.y;
            if (T == math.Vec3) return a.x == b.x and a.y == b.y and a.z == b.z;
            if (T == math.Vec4) return a.x == b.x and a.y == b.y and a.z == b.z and a.w == b.w;
            if (T == math.Quat) return a.x == b.x and a.y == b.y and a.z == b.z and a.w == b.w;
            if (T == math.Color) return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
            inline for (si.field_names, si.field_types, si.field_attrs) |fname, F, fattrs| {
                if (fattrs.@"comptime") continue;
                if (!valuesEqual(F, &@field(a.*, fname), &@field(b.*, fname))) return false;
            }
            return true;
        },
        .array => |ai| {
            for (0..ai.len) |i| {
                if (!valuesEqual(ai.child, &a.*[i], &b.*[i])) return false;
            }
            return true;
        },
        .optional => |oi| {
            if (a.* == null and b.* == null) return true;
            if (a.* == null or b.* == null) return false;
            return valuesEqual(oi.child, &a.*.?, &b.*.?);
        },
        .@"union" => |ui| {
            if (ui.tag_type) |Tag| {
                const ta: Tag = std.meta.activeTag(a.*);
                const tb: Tag = std.meta.activeTag(b.*);
                if (ta != tb) return false;
                inline for (ui.field_names, ui.field_types) |fname, F| {
                    if (ta == @field(Tag, fname)) {
                        return valuesEqual(F, &@field(a.*, fname), &@field(b.*, fname));
                    }
                }
                return true;
            }
            return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
        },
        else => return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b)),
    }
}

fn assignClean(comptime T: type, dst: *T, val: T) void {
    if (@sizeOf(T) == 0) return;
    @memset(std.mem.asBytes(dst), 0);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |si| {
            if (si.layout == .@"packed") {
                dst.* = val;
                return;
            }
            inline for (si.field_names, si.field_types, si.field_attrs) |fname, F, fattrs| {
                if (fattrs.@"comptime") continue;
                assignClean(F, &@field(dst.*, fname), @field(val, fname));
            }
        },
        .array => |ai| {
            if (@typeInfo(ai.child) == .int or @typeInfo(ai.child) == .float or @typeInfo(ai.child) == .bool or @typeInfo(ai.child) == .@"enum") {
                dst.* = val;
            } else {
                for (0..ai.len) |i| {
                    assignClean(ai.child, &dst.*[i], val[i]);
                }
            }
        },
        .optional => |oi| {
            const ops = comptime makeOptionalOps(T);
            if (val) |inner| {
                var clean_inner: oi.child = undefined;
                assignClean(oi.child, &clean_inner, inner);
                ops.set_some_fn(@ptrCast(dst), std.mem.asBytes(&clean_inner).ptr);
            } else {
                ops.set_none_fn(@ptrCast(dst));
            }
        },
        else => dst.* = val,
    }
}

fn initDefaultClean(comptime T: type, dst: *T) void {
    if (@sizeOf(T) == 0) return;
    @memset(std.mem.asBytes(dst), 0);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |si| {
            if (si.layout == .@"packed") {
                dst.* = @bitCast(@as(si.backing_integer.?, 0));
                return;
            }
            inline for (si.field_names, si.field_types, si.field_attrs) |fname, F, fattrs| {
                if (fattrs.@"comptime") continue;
                if (comptime fattrs.defaultValue(F)) |dv| {
                    assignClean(F, &@field(dst.*, fname), dv);
                } else {
                    initDefaultClean(F, &@field(dst.*, fname));
                }
            }
        },
        .bool => dst.* = false,
        .int => dst.* = 0,
        .float => dst.* = 0.0,
        .@"enum" => |ei| dst.* = @fromBackingInt(ei.field_values[0]),
        .optional => {
            const ops = comptime makeOptionalOps(T);
            ops.set_none_fn(@ptrCast(dst));
        },
        .array => |ai| {
            for (dst) |*elem| initDefaultClean(ai.child, elem);
        },
        else => dst.* = std.mem.zeroes(T),
    }
}

pub fn describeType(comptime T: type) TypeDesc {
    const kind = classifyKind(T);
    const info = @typeInfo(T);

    const version: u32 = if ((info == .@"struct" or info == .@"enum" or info == .@"union") and @hasDecl(T, "reflect_version"))
        T.reflect_version
    else
        1;
    const category: []const u8 = if ((info == .@"struct" or info == .@"enum" or info == .@"union") and @hasDecl(T, "reflect_category"))
        T.reflect_category
    else
        "";

    const fields_slice: []const FieldDesc = if (info == .@"struct" and info.@"struct".layout != .@"packed") blk: {
        const si = info.@"struct";
        const count = comptime c: {
            var n: usize = 0;
            for (si.field_attrs) |fa| {
                if (!fa.@"comptime") n += 1;
            }
            break :c n;
        };
        const arr = comptime a: {
            var out: [count]FieldDesc = undefined;
            var dst: usize = 0;
            for (0..si.field_names.len) |i| {
                if (si.field_attrs[i].@"comptime") continue;
                out[dst] = buildFieldDesc(T, i);
                dst += 1;
            }
            break :a out;
        };
        break :blk &arr;
    } else &.{};

    const enum_slice: []const EnumVariantDesc = if (info == .@"enum") enumVariants(T) else &.{};
    const enum_exhaustive: bool = if (info == .@"enum") info.@"enum".mode == .exhaustive else true;

    const Thunks = struct {
        fn defaultFn(dst: [*]u8) void {
            if (@sizeOf(T) == 0) return;
            var val: T = undefined;
            initDefaultClean(T, &val);
            @memcpy(dst[0..@sizeOf(T)], std.mem.asBytes(&val));
        }
        fn copyFn(dst: [*]u8, src: [*]const u8) void {
            if (@sizeOf(T) == 0) return;
            @memcpy(dst[0..@sizeOf(T)], src[0..@sizeOf(T)]);
        }
        fn eqlFn(a_ptr: [*]const u8, b_ptr: [*]const u8) bool {
            if (@sizeOf(T) == 0) return true;
            var a: T = undefined;
            var b: T = undefined;
            @memcpy(std.mem.asBytes(&a), a_ptr[0..@sizeOf(T)]);
            @memcpy(std.mem.asBytes(&b), b_ptr[0..@sizeOf(T)]);
            return valuesEqual(T, &a, &b);
        }
    };

    return .{
        .hash = hash.typeHash(T),
        .name = hash.canonicalTypeName(T),
        .version = version,
        .category = category,
        .size = @sizeOf(T),
        .alignment = @alignOf(T),
        .kind = kind,
        .fields = fields_slice,
        .enum_variants = enum_slice,
        .enum_is_exhaustive = enum_exhaustive,
        .default_fn = Thunks.defaultFn,
        .copy_fn = Thunks.copyFn,
        .eql_fn = Thunks.eqlFn,
    };
}

test "describeType extracts fields, metadata, ranges, defaults, and padding-safe equality" {
    const Sample = struct {
        pub const reflect_name: []const u8 = "gamique.test.Sample";
        pub const reflect_version: u32 = 3;
        pub const reflect_category: []const u8 = "Gameplay";
        pub const reflect_meta = .{
            .speed = FieldMeta{
                .tooltip = "Movement speed in m/s",
                .category = "Motion",
                .range = .{ .min = 0.0, .max = 50.0, .step = 0.5 },
            },
            .target = FieldMeta{
                .semantic = .entity_ref,
            },
            .runtime_cache = FieldMeta{
                .transient = true,
            },
        };

        enabled: bool = true,
        speed: f32 = 7.5,
        target: u64 = 0,
        label: FixedString(32) = FixedString(32).empty,
        runtime_cache: u32 = 99,
    };

    const desc = comptime describeType(Sample);
    try std.testing.expectEqualStrings("gamique.test.Sample", desc.name);
    try std.testing.expectEqual(@as(u32, 3), desc.version);
    try std.testing.expectEqualStrings("Gameplay", desc.category);
    try std.testing.expectEqual(@as(usize, 5), desc.fields.len);
    try std.testing.expectEqualStrings("Movement speed in m/s", desc.fields[1].meta.tooltip);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), desc.fields[1].meta.range.?.max, 1e-6);
    try std.testing.expectEqual(SemanticKind.entity_ref, desc.fields[2].meta.semantic);
    try std.testing.expectEqual(FieldKind.fixed_string, desc.fields[3].kind);
    try std.testing.expectEqual(@as(usize, 32), desc.fields[3].fixed_string_cap);
    try std.testing.expect(desc.fields[4].meta.transient);

    var a: Sample = .{};
    var b: Sample = .{};
    // Scribble padding bytes differently; eql_fn must still treat a and b as equal.
    @memset(std.mem.asBytes(&a), 0xAA);
    @memset(std.mem.asBytes(&b), 0x55);
    desc.default_fn(@ptrCast(&a));
    desc.default_fn(@ptrCast(&b));
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), a.speed, 1e-6);
    try std.testing.expect(desc.eql_fn(@ptrCast(&a), @ptrCast(&b)));
    b.speed = 9.0;
    try std.testing.expect(!desc.eql_fn(@ptrCast(&a), @ptrCast(&b)));
}
