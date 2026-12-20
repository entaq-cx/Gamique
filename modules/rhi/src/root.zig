//! `gamique_rhi` — Swappable, zero-vtable-overhead Render Hardware Interface.
//!
//! Selects `Sdl3Device` (Vulkan / D3D12 / Metal via SDL_GPU) or `NullDevice`
//! (headless verification) at comptime via `-Drhi=sdl3|null`.

const std = @import("std");
const build_options = @import("gamique_options");

pub const types = @import("types.zig");
pub const backend_null = @import("backend_null.zig");
pub const backend_sdl3 = @import("backend_sdl3.zig");
pub const webgpu_c_api = @import("webgpu_c_api.zig");
pub const backend_webgpu = @import("backend_webgpu.zig");
pub const shader_reflection = @import("shader_reflection.zig");
pub const shader_hot_reload = @import("shader_hot_reload.zig");

pub const BufferHandle = types.BufferHandle;
pub const TextureHandle = types.TextureHandle;
pub const ShaderHandle = types.ShaderHandle;
pub const PipelineHandle = types.PipelineHandle;
pub const ComputePipelineHandle = types.ComputePipelineHandle;
pub const SamplerHandle = types.SamplerHandle;
pub const ReadbackHandle = types.ReadbackHandle;
pub const ReadbackStatus = types.ReadbackStatus;
pub const TextureDownloadRegion = types.TextureDownloadRegion;
pub const BufferDownloadRegion = types.BufferDownloadRegion;

pub const PresentMode = types.PresentMode;
pub const DeviceConfig = types.DeviceConfig;
pub const ShaderStage = types.ShaderStage;
pub const ComputePipelineDesc = types.ComputePipelineDesc;
pub const StorageBufferRWBinding = types.StorageBufferRWBinding;
pub const StorageTextureRWBinding = types.StorageTextureRWBinding;
pub const ComputePassDesc = types.ComputePassDesc;
pub const IndirectDrawCommand = types.IndirectDrawCommand;
pub const IndexedIndirectDrawCommand = types.IndexedIndirectDrawCommand;
pub const IndirectDispatchCommand = types.IndirectDispatchCommand;
pub const ShaderFormat = types.ShaderFormat;
pub const ShaderFormatMask = types.ShaderFormatMask;
pub const ShaderDesc = types.ShaderDesc;
pub const BufferUsage = types.BufferUsage;
pub const BufferDesc = types.BufferDesc;
pub const TextureType = types.TextureType;
pub const TextureFormat = types.TextureFormat;
pub const SampleCount = types.SampleCount;
pub const TextureUsage = types.TextureUsage;
pub const TextureDesc = types.TextureDesc;
pub const TextureUploadRegion = types.TextureUploadRegion;
pub const Filter = types.Filter;
pub const MipmapMode = types.MipmapMode;
pub const AddressMode = types.AddressMode;
pub const SamplerDesc = types.SamplerDesc;
pub const TextureSamplerBinding = types.TextureSamplerBinding;
pub const IndexType = types.IndexType;
pub const PrimitiveTopology = types.PrimitiveTopology;
pub const VertexFormat = types.VertexFormat;
pub const VertexInputRate = types.VertexInputRate;
pub const VertexBufferLayout = types.VertexBufferLayout;
pub const VertexAttribute = types.VertexAttribute;
pub const CullMode = types.CullMode;
pub const FrontFace = types.FrontFace;
pub const CompareOp = types.CompareOp;
pub const StencilOp = types.StencilOp;
pub const StencilOpState = types.StencilOpState;
pub const BlendMode = types.BlendMode;
pub const max_color_targets = types.max_color_targets;
pub const max_vertex_buffers = types.max_vertex_buffers;
pub const max_vertex_attributes = types.max_vertex_attributes;
pub const ColorTargetDesc = types.ColorTargetDesc;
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
pub const GpuTimingStats = types.GpuTimingStats;
pub const Error = types.Error;

pub const ShaderReflection = shader_reflection.ShaderReflection;
pub const ComputeShaderReflection = shader_reflection.ComputeShaderReflection;
pub const ParsedReflection = shader_reflection.ParsedReflection;
pub const HotReloadShaderStage = shader_hot_reload.HotReloadShaderStage;
pub const WatchedShader = shader_hot_reload.WatchedShader;
pub const ReloadedShader = shader_hot_reload.ReloadedShader;
pub const ShaderHotReloader = shader_hot_reload.ShaderHotReloader;

const ActiveBackend = switch (build_options.rhi_backend) {
    .sdl3 => backend_sdl3,
    .webgpu => backend_webgpu,
    .null => backend_null,
};

pub const Device = switch (build_options.rhi_backend) {
    .sdl3 => backend_sdl3.Sdl3Device,
    .webgpu => backend_webgpu.WebGpuDevice,
    .null => backend_null.NullDevice,
};

pub const SwapchainFrame = ActiveBackend.SwapchainFrame;
pub const CommandBuffer = ActiveBackend.CommandBuffer;
pub const CopyPass = ActiveBackend.CopyPass;
pub const RenderPass = ActiveBackend.RenderPass;
pub const ComputePass = ActiveBackend.ComputePass;

test {
    _ = types;
    _ = backend_null;
    _ = backend_sdl3;
    _ = backend_webgpu;
    _ = webgpu_c_api;
    _ = shader_reflection;
    _ = shader_hot_reload;
}
