//! `gamique_graph` — Declarative frame-scoped Render Graph.

const std = @import("std");

pub const graph = @import("graph.zig");

pub const ResourceId = graph.ResourceId;
pub const builtin_resources = graph.builtin_resources;
pub const UploadFn = graph.UploadFn;
pub const RenderFn = graph.RenderFn;
pub const UploadTask = graph.UploadTask;
pub const GraphicsPassDesc = graph.GraphicsPassDesc;
pub const CompileError = graph.CompileError;
pub const RenderGraph = graph.RenderGraph;

test {
    _ = graph;
}
