//! `gamique_render2d` — Unified GPU-instanced 2D rendering suite.
//!
//! Includes:
//! - Texture atlas packing & UV sub-rect management (`atlas`)
//! - 100k+ sprite O(N) mega-batcher (`batcher`)
//! - Chunked viewport-culled tilemaps & shadow occluders (`tilemap`)
//! - 2D normal-mapped dynamic point/spot lights & raycasters (`lighting2d`)
//! - Multi-Channel Signed Distance Field (MSDF) scalable text (`msdf_text`)
//! - Screen-pixel, world-ortho, pixel-perfect, and HD-2D cameras (`camera2d`)

const std = @import("std");

pub const camera2d = @import("camera2d.zig");
pub const atlas = @import("atlas.zig");
pub const lighting2d = @import("lighting2d.zig");
pub const batcher = @import("batcher.zig");
pub const tilemap = @import("tilemap.zig");
pub const msdf_text = @import("msdf_text.zig");

pub const Camera2D = camera2d.Camera2D;

pub const PixelRect = atlas.PixelRect;
pub const UvRect = atlas.UvRect;
pub const RegionId = atlas.RegionId;
pub const AtlasRegion = atlas.AtlasRegion;
pub const AtlasPacker = atlas.AtlasPacker;
pub const AtlasConfig = atlas.AtlasConfig;
pub const TextureAtlas = atlas.TextureAtlas;

pub const LightKind = lighting2d.LightKind;
pub const Light2D = lighting2d.Light2D;
pub const ShadowSegment = lighting2d.ShadowSegment;
pub const RayHit = lighting2d.RayHit;
pub const Lighting2DUniform = lighting2d.Lighting2DUniform;
pub const Lighting2D = lighting2d.Lighting2D;

pub const QuadVertex = batcher.QuadVertex;
pub const SpriteInstance = batcher.SpriteInstance;
pub const Uniform2D = batcher.Uniform2D;
pub const SamplerMode = batcher.SamplerMode;
pub const BlendMode2D = batcher.BlendMode2D;
pub const QuadDesc = batcher.QuadDesc;
pub const SpriteDesc = batcher.SpriteDesc;
pub const DrawBatch = batcher.DrawBatch;
pub const ShaderBundle = batcher.ShaderBundle;
pub const Render2D = batcher.Render2D;

pub const TileFlags = tilemap.TileFlags;
pub const Tile = tilemap.Tile;
pub const TileChunk = tilemap.TileChunk;
pub const TilemapConfig = tilemap.TilemapConfig;
pub const TilemapCullStats = tilemap.TilemapCullStats;
pub const Tilemap = tilemap.Tilemap;

pub const GlyphMetrics = msdf_text.GlyphMetrics;
pub const FontMetrics = msdf_text.FontMetrics;
pub const GlyphInstance = msdf_text.GlyphInstance;
pub const MsdfUniformFrag = msdf_text.MsdfUniformFrag;
pub const MsdfShaderBundle = msdf_text.MsdfShaderBundle;
pub const TextAlign = msdf_text.TextAlign;
pub const TextSpace = msdf_text.TextSpace;
pub const TextStyle = msdf_text.TextStyle;
pub const TextMetrics = msdf_text.TextMetrics;
pub const MsdfFont = msdf_text.MsdfFont;
pub const MsdfTextRenderer = msdf_text.MsdfTextRenderer;

test {
    _ = camera2d;
    _ = atlas;
    _ = lighting2d;
    _ = batcher;
    _ = tilemap;
    _ = msdf_text;
}
