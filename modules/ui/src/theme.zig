//! Centralized hot-swappable UI theme design tokens and built-in presets.

const std = @import("std");
const math = @import("gamique_math");

pub const ThemePreset = enum(u8) {
    obsidian,
    slate_light,
    high_contrast,
};

pub const Theme = struct {
    version: u32 = 1,
    preset: ThemePreset = .obsidian,

    // Surfaces
    bg_canvas: math.Color,
    bg_panel: math.Color,
    bg_elevated: math.Color,
    bg_input: math.Color,
    bg_hover: math.Color,
    bg_active: math.Color,
    bg_selected: math.Color,
    border_subtle: math.Color,
    border_strong: math.Color,
    shadow_color: math.Color,
    modal_backdrop: math.Color,

    // Accents & semantics
    accent: math.Color,
    accent_hover: math.Color,
    accent_muted: math.Color,
    danger: math.Color,
    warning: math.Color,
    success: math.Color,
    info: math.Color,
    axis_x: math.Color,
    axis_y: math.Color,
    axis_z: math.Color,
    axis_w: math.Color,
    focus_ring: math.Color,

    // Typography
    text_primary: math.Color,
    text_secondary: math.Color,
    text_disabled: math.Color,
    text_on_accent: math.Color,
    font_size_body: f32 = 14.0,
    font_size_heading: f32 = 16.0,
    font_size_small: f32 = 12.0,
    font_size_mono: f32 = 13.0,

    // Metrics
    row_height: f32 = 26.0,
    panel_padding: f32 = 10.0,
    item_gap: f32 = 6.0,
    corner_sm: f32 = 4.0,
    corner_md: f32 = 6.0,
    corner_lg: f32 = 10.0,
    border_width: f32 = 1.0,
    scrollbar_width: f32 = 8.0,

    pub fn fromPreset(preset: ThemePreset) Theme {
        return switch (preset) {
            .obsidian => obsidian(),
            .slate_light => slateLight(),
            .high_contrast => highContrast(),
        };
    }

    pub fn obsidian() Theme {
        return .{
            .preset = .obsidian,
            .bg_canvas = math.Color.fromRgba8(16, 18, 24, 255),
            .bg_panel = math.Color.fromRgba8(24, 27, 35, 255),
            .bg_elevated = math.Color.fromRgba8(33, 37, 48, 255),
            .bg_input = math.Color.fromRgba8(18, 20, 27, 255),
            .bg_hover = math.Color.fromRgba8(44, 50, 64, 255),
            .bg_active = math.Color.fromRgba8(52, 60, 78, 255),
            .bg_selected = math.Color.fromRgba8(50, 95, 168, 255),
            .border_subtle = math.Color.fromRgba8(50, 56, 72, 255),
            .border_strong = math.Color.fromRgba8(78, 88, 112, 255),
            .shadow_color = math.Color.fromRgba8(0, 0, 0, 145),
            .modal_backdrop = math.Color.fromRgba8(6, 8, 12, 165),
            .accent = math.Color.fromRgba8(74, 144, 242, 255),
            .accent_hover = math.Color.fromRgba8(102, 164, 252, 255),
            .accent_muted = math.Color.fromRgba8(42, 74, 122, 255),
            .danger = math.Color.fromRgba8(230, 78, 82, 255),
            .warning = math.Color.fromRgba8(240, 178, 52, 255),
            .success = math.Color.fromRgba8(62, 196, 118, 255),
            .info = math.Color.fromRgba8(84, 178, 238, 255),
            .axis_x = math.Color.fromRgba8(218, 72, 72, 255),
            .axis_y = math.Color.fromRgba8(82, 188, 92, 255),
            .axis_z = math.Color.fromRgba8(72, 134, 228, 255),
            .axis_w = math.Color.fromRgba8(226, 168, 58, 255),
            .focus_ring = math.Color.fromRgba8(116, 182, 255, 255),
            .text_primary = math.Color.fromRgba8(234, 238, 246, 255),
            .text_secondary = math.Color.fromRgba8(162, 171, 188, 255),
            .text_disabled = math.Color.fromRgba8(98, 106, 122, 255),
            .text_on_accent = math.Color.fromRgba8(255, 255, 255, 255),
        };
    }

    pub fn slateLight() Theme {
        return .{
            .preset = .slate_light,
            .bg_canvas = math.Color.fromRgba8(232, 236, 242, 255),
            .bg_panel = math.Color.fromRgba8(244, 246, 250, 255),
            .bg_elevated = math.Color.fromRgba8(255, 255, 255, 255),
            .bg_input = math.Color.fromRgba8(255, 255, 255, 255),
            .bg_hover = math.Color.fromRgba8(220, 227, 238, 255),
            .bg_active = math.Color.fromRgba8(204, 214, 230, 255),
            .bg_selected = math.Color.fromRgba8(58, 122, 218, 255),
            .border_subtle = math.Color.fromRgba8(202, 210, 222, 255),
            .border_strong = math.Color.fromRgba8(152, 164, 184, 255),
            .shadow_color = math.Color.fromRgba8(22, 32, 48, 70),
            .modal_backdrop = math.Color.fromRgba8(24, 30, 42, 110),
            .accent = math.Color.fromRgba8(38, 108, 222, 255),
            .accent_hover = math.Color.fromRgba8(56, 128, 240, 255),
            .accent_muted = math.Color.fromRgba8(198, 218, 248, 255),
            .danger = math.Color.fromRgba8(208, 52, 56, 255),
            .warning = math.Color.fromRgba8(208, 134, 18, 255),
            .success = math.Color.fromRgba8(28, 152, 82, 255),
            .info = math.Color.fromRgba8(36, 132, 206, 255),
            .axis_x = math.Color.fromRgba8(204, 52, 52, 255),
            .axis_y = math.Color.fromRgba8(48, 154, 62, 255),
            .axis_z = math.Color.fromRgba8(46, 106, 210, 255),
            .axis_w = math.Color.fromRgba8(204, 132, 26, 255),
            .focus_ring = math.Color.fromRgba8(34, 108, 232, 255),
            .text_primary = math.Color.fromRgba8(24, 30, 42, 255),
            .text_secondary = math.Color.fromRgba8(84, 94, 112, 255),
            .text_disabled = math.Color.fromRgba8(148, 158, 174, 255),
            .text_on_accent = math.Color.fromRgba8(255, 255, 255, 255),
        };
    }

    pub fn highContrast() Theme {
        return .{
            .preset = .high_contrast,
            .bg_canvas = math.Color.fromRgba8(0, 0, 0, 255),
            .bg_panel = math.Color.fromRgba8(10, 10, 14, 255),
            .bg_elevated = math.Color.fromRgba8(22, 22, 28, 255),
            .bg_input = math.Color.fromRgba8(0, 0, 0, 255),
            .bg_hover = math.Color.fromRgba8(40, 48, 66, 255),
            .bg_active = math.Color.fromRgba8(62, 76, 108, 255),
            .bg_selected = math.Color.fromRgba8(0, 128, 255, 255),
            .border_subtle = math.Color.fromRgba8(200, 210, 225, 255),
            .border_strong = math.Color.fromRgba8(255, 255, 255, 255),
            .shadow_color = math.Color.fromRgba8(0, 0, 0, 220),
            .modal_backdrop = math.Color.fromRgba8(0, 0, 0, 200),
            .accent = math.Color.fromRgba8(255, 214, 0, 255),
            .accent_hover = math.Color.fromRgba8(255, 236, 92, 255),
            .accent_muted = math.Color.fromRgba8(84, 72, 0, 255),
            .danger = math.Color.fromRgba8(255, 72, 72, 255),
            .warning = math.Color.fromRgba8(255, 196, 0, 255),
            .success = math.Color.fromRgba8(64, 255, 128, 255),
            .info = math.Color.fromRgba8(64, 216, 255, 255),
            .axis_x = math.Color.fromRgba8(255, 64, 64, 255),
            .axis_y = math.Color.fromRgba8(64, 255, 86, 255),
            .axis_z = math.Color.fromRgba8(86, 168, 255, 255),
            .axis_w = math.Color.fromRgba8(255, 214, 0, 255),
            .focus_ring = math.Color.fromRgba8(255, 255, 0, 255),
            .text_primary = math.Color.fromRgba8(255, 255, 255, 255),
            .text_secondary = math.Color.fromRgba8(220, 228, 240, 255),
            .text_disabled = math.Color.fromRgba8(140, 148, 162, 255),
            .text_on_accent = math.Color.fromRgba8(0, 0, 0, 255),
            .border_width = 1.5,
        };
    }
};

test "Theme presets construct cleanly with expected contrast" {
    const dark = Theme.obsidian();
    const light = Theme.slateLight();
    const hc = Theme.highContrast();
    try std.testing.expect(dark.bg_canvas.r < light.bg_canvas.r);
    try std.testing.expect(dark.text_primary.r > dark.bg_panel.r);
    try std.testing.expect(light.text_primary.r < light.bg_panel.r);
    try std.testing.expectEqual(ThemePreset.high_contrast, hc.preset);
}
