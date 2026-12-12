//! `gamique` — Umbrella facade re-exporting all modular Gamique subsystems.
//!
//! Consumers may import the whole umbrella (`@import("gamique")`) or import
//! individual modules directly (`@import("gamique_math")`, `@import("gamique_ecs")`,
//! `@import("gamique_rhi")`, etc.) for minimal compile times and headless targets.

pub const core = @import("gamique_core");
pub const math = @import("gamique_math");
pub const ecs = @import("gamique_ecs");
pub const sdl3 = @import("gamique_sdl3");
pub const platform = @import("gamique_platform");
pub const rhi = @import("gamique_rhi");
pub const graph = @import("gamique_graph");
pub const postprocess = @import("gamique_postprocess");
pub const debug_draw = @import("gamique_debug_draw");
pub const render2d = @import("gamique_render2d");
pub const render3d = @import("gamique_render3d");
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
