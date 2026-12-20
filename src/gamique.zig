//! `gamique` — Umbrella facade re-exporting all modular Gamique subsystems.
//!
//! Consumers may import the whole umbrella (`@import("gamique")`) or import
//! individual modules directly (`@import("gamique_math")`, `@import("gamique_ecs")`,
//! `@import("gamique_rhi")`, etc.) for minimal compile times and headless targets.

pub const core = @import("gamique_core");
pub const math = @import("gamique_math");
pub const ecs = @import("gamique_ecs");
pub const reflect = @import("gamique_reflect");
pub const sdl3 = @import("gamique_sdl3");
pub const platform = @import("gamique_platform");
pub const input = @import("gamique_input");
pub const rhi = @import("gamique_rhi");
pub const graph = @import("gamique_graph");
pub const postprocess = @import("gamique_postprocess");
pub const debug_draw = @import("gamique_debug_draw");
pub const render2d = @import("gamique_render2d");
pub const render3d = @import("gamique_render3d");
pub const anim = @import("gamique_anim");
pub const particles = @import("gamique_particles");
pub const nav = @import("gamique_nav");
pub const ui = @import("gamique_ui");
pub const assets = @import("gamique_assets");
pub const audio = @import("gamique_audio");
pub const physics2d = @import("gamique_physics2d");
pub const physics3d = @import("gamique_physics3d");
pub const scene = @import("gamique_scene");
pub const app = @import("gamique_app");

pub const App = app.App;
pub const AppConfig = app.AppConfig;
pub const FrameContext = app.FrameContext;
pub const Key = platform.Key;
pub const MouseButton = platform.MouseButton;
pub const Color = math.Color;
pub const Vec2 = math.Vec2;
pub const Vec3 = math.Vec3;
pub const Vec4 = math.Vec4;
pub const Quat = math.Quat;
pub const Mat4 = math.Mat4;
pub const Transform2D = math.Transform2D;
pub const Transform3D = math.Transform3D;

test "gamique umbrella re-exports all engine modules and core types" {
    const std = @import("std");
    _ = core;
    _ = math;
    _ = ecs;
    _ = reflect;
    _ = sdl3;
    _ = platform;
    _ = input;
    _ = rhi;
    _ = graph;
    _ = postprocess;
    _ = debug_draw;
    _ = render2d;
    _ = render3d;
    _ = anim;
    _ = particles;
    _ = nav;
    _ = ui;
    _ = assets;
    _ = audio;
    _ = physics2d;
    _ = physics3d;
    _ = scene;
    _ = app;

    try std.testing.expect(App == app.App);
    try std.testing.expect(AppConfig == app.AppConfig);
    try std.testing.expect(FrameContext == app.FrameContext);
    try std.testing.expect(Key == platform.Key);
    try std.testing.expect(MouseButton == platform.MouseButton);
    try std.testing.expect(Color == math.Color);
    try std.testing.expect(Vec2 == math.Vec2);
    try std.testing.expect(Vec3 == math.Vec3);
    try std.testing.expect(Vec4 == math.Vec4);
    try std.testing.expect(Quat == math.Quat);
    try std.testing.expect(Mat4 == math.Mat4);
    try std.testing.expect(Transform2D == math.Transform2D);
    try std.testing.expect(Transform3D == math.Transform3D);
}
