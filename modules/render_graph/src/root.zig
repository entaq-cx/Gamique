//! `gamique_graph` — Declarative frame-scoped Render Graph with transient texture pooling.

const std = @import("std");

pub const graph = @import("graph.zig");
pub const transient_pool = @import("transient_pool.zig");

pub const ResourceId = graph.ResourceId;
pub const builtin_resources = graph.builtin_resources;
pub const TargetRef = graph.TargetRef;
pub const GraphColorAttachment = graph.GraphColorAttachment;
pub const GraphDepthAttachment = graph.GraphDepthAttachment;
pub const UploadFn = graph.UploadFn;
pub const RenderFn = graph.RenderFn;
pub const GraphRenderFn = graph.GraphRenderFn;
pub const ComputeFn = graph.ComputeFn;
pub const GraphComputeFn = graph.GraphComputeFn;
pub const GraphStorageTextureBinding = graph.GraphStorageTextureBinding;
pub const UploadTask = graph.UploadTask;
pub const GraphicsPassDesc = graph.GraphicsPassDesc;
pub const ComputePassDesc = graph.ComputePassDesc;
pub const CompileError = graph.CompileError;
pub const PassKind = graph.PassKind;
pub const PassDebugInfo = graph.PassDebugInfo;
pub const TransientDebugInfo = graph.TransientDebugInfo;
pub const RenderGraphSnapshot = graph.RenderGraphSnapshot;
pub const RenderGraph = graph.RenderGraph;

pub const TransientTextureDesc = transient_pool.TransientTextureDesc;
pub const Lifetime = transient_pool.Lifetime;
pub const AliasingStats = transient_pool.AliasingStats;
pub const TransientTexturePool = transient_pool.TransientTexturePool;

test {
    _ = graph;
    _ = transient_pool;
}
