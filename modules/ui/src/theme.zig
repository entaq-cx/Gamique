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
    bg_header: math.Color,
    bg_panel: math.Color,
    bg_elevated: math.Color,
    bg_input: math.Color,
    bg_row_alt: math.Color,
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
    pie_accent: math.Color,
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
    font_size_body: f32 = 13.0,
    font_size_heading: f32 = 14.0,
    font_size_small: f32 = 11.5,
    font_size_mono: f32 = 12.5,

    // Metrics
    row_height: f32 = 24.0,
    panel_padding: f32 = 8.0,
    item_gap: f32 = 6.0,
    corner_sm: f32 = 4.0,
    corner_md: f32 = 6.0,
    corner_lg: f32 = 8.0,
    border_width: f32 = 1.0,
    scrollbar_width: f32 = 7.0,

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
            .bg_canvas = math.Color.fromRgba8(15, 17, 21, 255),
            .bg_header = math.Color.fromRgba8(20, 23, 28, 255),
            .bg_panel = math.Color.fromRgba8(24, 27, 33, 255),
            .bg_elevated = math.Color.fromRgba8(34, 38, 47, 255),
            .bg_input = math.Color.fromRgba8(17, 20, 25, 255),
            .bg_row_alt = math.Color.fromRgba8(28, 32, 39, 255),
            .bg_hover = math.Color.fromRgba8(44, 50, 62, 255),
            .bg_active = math.Color.fromRgba8(52, 60, 74, 255),
            .bg_selected = math.Color.fromRgba8(42, 92, 168, 255),
            .border_subtle = math.Color.fromRgba8(43, 48, 59, 255),
            .border_strong = math.Color.fromRgba8(66, 75, 92, 255),
            .shadow_color = math.Color.fromRgba8(0, 0, 0, 155),
            .modal_backdrop = math.Color.fromRgba8(5, 7, 10, 172),
            .accent = math.Color.fromRgba8(59, 130, 246, 255),
            .accent_hover = math.Color.fromRgba8(90, 155, 252, 255),
            .accent_muted = math.Color.fromRgba8(34, 62, 108, 255),
            .pie_accent = math.Color.fromRgba8(34, 197, 94, 255),
            .danger = math.Color.fromRgba8(226, 76, 84, 255),
            .warning = math.Color.fromRgba8(240, 178, 56, 255),
            .success = math.Color.fromRgba8(52, 196, 118, 255),
            .info = math.Color.fromRgba8(84, 176, 238, 255),
            .axis_x = math.Color.fromRgba8(216, 72, 74, 255),
            .axis_y = math.Color.fromRgba8(78, 184, 96, 255),
            .axis_z = math.Color.fromRgba8(68, 132, 232, 255),
            .axis_w = math.Color.fromRgba8(224, 164, 56, 255),
            .focus_ring = math.Color.fromRgba8(116, 180, 255, 255),
            .text_primary = math.Color.fromRgba8(236, 240, 246, 255),
            .text_secondary = math.Color.fromRgba8(154, 164, 180, 255),
            .text_disabled = math.Color.fromRgba8(92, 100, 116, 255),
            .text_on_accent = math.Color.fromRgba8(255, 255, 255, 255),
        };
    }

    pub fn slateLight() Theme {
        return .{
            .preset = .slate_light,
            .bg_canvas = math.Color.fromRgba8(226, 231, 238, 255),
            .bg_header = math.Color.fromRgba8(236, 240, 246, 255),
            .bg_panel = math.Color.fromRgba8(246, 248, 252, 255),
            .bg_elevated = math.Color.fromRgba8(255, 255, 255, 255),
            .bg_input = math.Color.fromRgba8(255, 255, 255, 255),
            .bg_row_alt = math.Color.fromRgba8(239, 243, 249, 255),
            .bg_hover = math.Color.fromRgba8(219, 226, 237, 255),
            .bg_active = math.Color.fromRgba8(202, 212, 228, 255),
            .bg_selected = math.Color.fromRgba8(48, 112, 216, 255),
            .border_subtle = math.Color.fromRgba8(204, 212, 224, 255),
            .border_strong = math.Color.fromRgba8(156, 168, 188, 255),
            .shadow_color = math.Color.fromRgba8(20, 30, 48, 65),
            .modal_backdrop = math.Color.fromRgba8(20, 28, 40, 110),
            .accent = math.Color.fromRgba8(37, 99, 235, 255),
            .accent_hover = math.Color.fromRgba8(59, 122, 246, 255),
            .accent_muted = math.Color.fromRgba8(204, 222, 250, 255),
            .pie_accent = math.Color.fromRgba8(22, 163, 74, 255),
            .danger = math.Color.fromRgba8(212, 52, 60, 255),
            .warning = math.Color.fromRgba8(208, 132, 18, 255),
            .success = math.Color.fromRgba8(24, 152, 82, 255),
            .info = math.Color.fromRgba8(34, 128, 206, 255),
            .axis_x = math.Color.fromRgba8(206, 52, 54, 255),
            .axis_y = math.Color.fromRgba8(44, 152, 60, 255),
            .axis_z = math.Color.fromRgba8(44, 102, 212, 255),
            .axis_w = math.Color.fromRgba8(204, 132, 26, 255),
            .focus_ring = math.Color.fromRgba8(37, 99, 235, 255),
            .text_primary = math.Color.fromRgba8(22, 28, 40, 255),
            .text_secondary = math.Color.fromRgba8(84, 96, 116, 255),
            .text_disabled = math.Color.fromRgba8(148, 158, 174, 255),
            .text_on_accent = math.Color.fromRgba8(255, 255, 255, 255),
        };
    }

    pub fn highContrast() Theme {
        return .{
            .preset = .high_contrast,
            .bg_canvas = math.Color.fromRgba8(0, 0, 0, 255),
            .bg_header = math.Color.fromRgba8(8, 8, 12, 255),
            .bg_panel = math.Color.fromRgba8(10, 10, 14, 255),
            .bg_elevated = math.Color.fromRgba8(24, 24, 30, 255),
            .bg_input = math.Color.fromRgba8(0, 0, 0, 255),
            .bg_row_alt = math.Color.fromRgba8(18, 18, 24, 255),
            .bg_hover = math.Color.fromRgba8(42, 50, 70, 255),
            .bg_active = math.Color.fromRgba8(64, 78, 112, 255),
            .bg_selected = math.Color.fromRgba8(0, 128, 255, 255),
            .border_subtle = math.Color.fromRgba8(190, 200, 218, 255),
            .border_strong = math.Color.fromRgba8(255, 255, 255, 255),
            .shadow_color = math.Color.fromRgba8(0, 0, 0, 220),
            .modal_backdrop = math.Color.fromRgba8(0, 0, 0, 200),
            .accent = math.Color.fromRgba8(255, 214, 0, 255),
            .accent_hover = math.Color.fromRgba8(255, 236, 92, 255),
            .accent_muted = math.Color.fromRgba8(84, 72, 0, 255),
            .pie_accent = math.Color.fromRgba8(64, 255, 128, 255),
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
