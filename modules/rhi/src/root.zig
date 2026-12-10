//! `gamique_rhi` — Swappable, zero-vtable-overhead Render Hardware Interface.
//!
//! Selects `Sdl3Device` (Vulkan / D3D12 / Metal via SDL_GPU) or `NullDevice`
//! (headless verification) at comptime via `-Drhi=sdl3|null`.

const std = @import("std");
const build_options = @import("gamique_options");

pub const types = @import("types.zig");
pub const backend_null = @import("backend_null.zig");
pub const backend_sdl3 = @import("backend_sdl3.zig");

pub const BufferHandle = types.BufferHandle;
pub const TextureHandle = types.TextureHandle;
pub const ShaderHandle = types.ShaderHandle;
pub const PipelineHandle = types.PipelineHandle;
pub const ComputePipelineHandle = types.ComputePipelineHandle;
pub const SamplerHandle = types.SamplerHandle;

pub const PresentMode = types.PresentMode;
pub const DeviceConfig = types.DeviceConfig;
pub const ShaderStage = types.ShaderStage;
pub const ShaderFormat = types.ShaderFormat;
pub const ShaderDesc = types.ShaderDesc;
pub const BufferUsage = types.BufferUsage;
pub const BufferDesc = types.BufferDesc;
pub const TextureFormat = types.TextureFormat;
pub const TextureUsage = types.TextureUsage;
pub const TextureDesc = types.TextureDesc;
pub const IndexType = types.IndexType;
pub const PrimitiveTopology = types.PrimitiveTopology;
pub const VertexFormat = types.VertexFormat;
pub const VertexInputRate = types.VertexInputRate;
pub const VertexBufferLayout = types.VertexBufferLayout;
pub const VertexAttribute = types.VertexAttribute;
pub const CullMode = types.CullMode;
pub const FrontFace = types.FrontFace;
pub const CompareOp = types.CompareOp;
pub const BlendMode = types.BlendMode;
pub const GraphicsPipelineDesc = types.GraphicsPipelineDesc;
pub const LoadOp = types.LoadOp;
pub const StoreOp = types.StoreOp;
pub const ColorAttachmentTarget = types.ColorAttachmentTarget;
pub const ColorAttachment = types.ColorAttachment;
pub const DepthAttachment = types.DepthAttachment;
pub const RenderPassDesc = types.RenderPassDesc;
pub const Viewport = types.Viewport;
pub const Scissor = types.Scissor;
pub const BufferBinding = types.BufferBinding;
pub const DrawCounters = types.DrawCounters;
pub const Error = types.Error;

const ActiveBackend = switch (build_options.rhi_backend) {
    .sdl3 => backend_sdl3,
    .null => backend_null,
};

pub const Device = switch (build_options.rhi_backend) {
    .sdl3 => backend_sdl3.Sdl3Device,
    .null => backend_null.NullDevice,
};

pub const SwapchainFrame = ActiveBackend.SwapchainFrame;
pub const CommandBuffer = ActiveBackend.CommandBuffer;
pub const CopyPass = ActiveBackend.CopyPass;
pub const RenderPass = ActiveBackend.RenderPass;

test {
    _ = types;
    _ = backend_null;
}
