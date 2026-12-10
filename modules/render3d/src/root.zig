//! `gamique_render3d` — Modern 3D camera, PBR vertex format, procedural meshes, and culled renderer.

const std = @import("std");

pub const camera3d = @import("camera3d.zig");
pub const mesh = @import("mesh.zig");
pub const renderer = @import("renderer.zig");

pub const Camera3D = camera3d.Camera3D;
pub const VertexPBR = mesh.VertexPBR;
pub const MeshData = mesh.MeshData;
pub const generateCube = mesh.generateCube;
pub const generatePlane = mesh.generatePlane;
pub const generateUvSphere = mesh.generateUvSphere;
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
}
