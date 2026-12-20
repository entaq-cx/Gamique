//! `gamique_reflect` — Comptime reflection metadata, stable FNV-1a `TypeHash`,
//! runtime `TypeRegistry`, structural diffing, and deterministic text formatting.

const std = @import("std");

pub const hash = @import("hash.zig");
pub const meta = @import("meta.zig");
pub const registry = @import("registry.zig");

pub const TypeHash = hash.TypeHash;
pub const fnv1a64 = hash.fnv1a64;
pub const canonicalTypeName = hash.canonicalTypeName;
pub const typeHash = hash.typeHash;
pub const typeHashFromName = hash.typeHashFromName;

pub const FixedString = meta.FixedString;
pub const SemanticKind = meta.SemanticKind;
pub const Range = meta.Range;
pub const FieldMeta = meta.FieldMeta;
pub const FieldKind = meta.FieldKind;
pub const EnumVariantDesc = meta.EnumVariantDesc;
pub const OptionalOps = meta.OptionalOps;
pub const FieldDesc = meta.FieldDesc;
pub const TypeDesc = meta.TypeDesc;
pub const describeType = meta.describeType;
pub const classifyKind = meta.classifyKind;
pub const valuesEqual = meta.valuesEqual;

pub const FieldDiff = registry.FieldDiff;
pub const freeDiffs = registry.freeDiffs;
pub const TypeRegistry = registry.TypeRegistry;

test {
    _ = hash;
    _ = meta;
    _ = registry;
}
