//! `gamique_render3d` — Modern 3D camera, PBR materials, glTF/GLB + skeletal animation,
//! Image-Based Lighting, Clustered Forward+ lighting, CSM & Atlas shadows, and GPU-driven indirect rendering.

const std = @import("std");

pub const camera3d = @import("camera3d.zig");
pub const mesh = @import("mesh.zig");
pub const renderer = @import("renderer.zig");
pub const material = @import("material.zig");
pub const gltf = @import("gltf.zig");
pub const ibl = @import("ibl.zig");
pub const lights = @import("lights.zig");
pub const shadows = @import("shadows.zig");
pub const gpu_cull = @import("gpu_cull.zig");
pub const pbr_renderer = @import("pbr_renderer.zig");

pub const Camera3D = camera3d.Camera3D;
pub const VertexPBR = mesh.VertexPBR;
pub const PbrVertex = mesh.PbrVertex;
pub const MeshData = mesh.MeshData;
pub const PbrMeshData = mesh.PbrMeshData;
pub const MeshSlice = mesh.MeshSlice;
pub const GeometryPool = mesh.GeometryPool;
pub const generateCube = mesh.generateCube;
pub const generatePlane = mesh.generatePlane;
pub const generateUvSphere = mesh.generateUvSphere;
pub const generatePbrCube = mesh.generatePbrCube;
pub const generatePbrPlane = mesh.generatePbrPlane;
pub const generatePbrUvSphere = mesh.generatePbrUvSphere;
pub const generatePbrSkinnedColumn = mesh.generatePbrSkinnedColumn;

pub const AlphaMode = material.AlphaMode;
pub const MaterialHandle = material.MaterialHandle;
pub const PbrMaterial = material.PbrMaterial;
pub const GpuMaterialParams = material.GpuMaterialParams;

pub const GltfScene = gltf.GltfScene;
pub const SkeletonPose = gltf.SkeletonPose;

pub const IblEnvironment = ibl.IblEnvironment;
pub const CubemapCpu = ibl.CubemapCpu;

pub const DirectionalLight = lights.DirectionalLight;
pub const PointLight = lights.PointLight;
pub const SpotLight = lights.SpotLight;
pub const ClusteredLightGrid = lights.ClusteredLightGrid;

pub const ShadowConfig = shadows.ShadowConfig;
pub const ShadowSystem = shadows.ShadowSystem;

pub const GpuCuller = gpu_cull.GpuCuller;

pub const PbrShaderBundle = pbr_renderer.PbrShaderBundle;
pub const PbrStats = pbr_renderer.PbrStats;
pub const UploadedGltfScene = pbr_renderer.UploadedGltfScene;
pub const PbrRenderer = pbr_renderer.PbrRenderer;

pub const MeshHandle = renderer.MeshHandle;
pub const VertexUniform3D = renderer.VertexUniform3D;
pub const FragmentUniform3D = renderer.FragmentUniform3D;
pub const DrawMeshDesc = renderer.DrawMeshDesc;
pub const ShaderBundle = renderer.ShaderBundle;
pub const Render3D = renderer.Render3D;

test {
    _ = camera3d;
    _ = mesh;
    _ = renderer;
    _ = material;
    _ = gltf;
    _ = ibl;
    _ = lights;
    _ = shadows;
    _ = gpu_cull;
    _ = pbr_renderer;
}
