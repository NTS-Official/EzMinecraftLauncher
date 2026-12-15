//! WinUI 3 / Fluent design tokens.
//!
//! Everything here is *data*: pure std, no win32, no renderer. The UI reads
//! tokens instead of hard-coding colours or metrics, which is what makes theme
//! switching (light/dark, system accent) a single look-up instead of a rewrite
//! of every paint function.
//!
//! Values follow the Windows 11 WinUI 3 resource dictionaries: the token names
//! (`TextFillColorPrimary`, `CardBackgroundFillColorDefault`, `ControlCorner-
//! Radius`, …) are kept so a future real-WinUI host can map them 1:1.
//!
//! Reference: WinUI 3 / WinUI 2 "XAML theme resources" and the Fluent type
//! ramp used by Windows 11 Settings and Explorer.

const std = @import("std");

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn fromHex(hex: u32) Rgba {
        return .{
            .r = @truncate(hex >> 16),
            .g = @truncate(hex >> 8),
            .b = @truncate(hex),
            .a = 255,
        };
    }

    pub fn withAlpha(self: Rgba, alpha: u8) Rgba {
        var copy = self;
        copy.a = alpha;
        return copy;
    }

    /// Interpolates straight sRGB channels, including opacity.
    pub fn mix(from: Rgba, to: Rgba, fraction: f32) Rgba {
        const t = std.math.clamp(fraction, 0, 1);
        const first: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u8), .{ from.r, from.g, from.b, from.a }));
        const last: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u8), .{ to.r, to.g, to.b, to.a }));
        const channels: @Vector(4, u8) = @intFromFloat(@round(first + (last - first) * @as(@Vector(4, f32), @splat(t))));
        return .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] };
    }

    /// Straight alpha blend of `self` over `background` (both opaque-safe).
    pub fn over(self: Rgba, background: Rgba) Rgba {
        if (self.a == 255 or background.a == 0) return self;
        if (self.a == 0) return background;

        const sa: f32 = @as(f32, @floatFromInt(self.a)) / 255.0;
        const ba: f32 = @as(f32, @floatFromInt(background.a)) / 255.0;
        const out_a: f32 = sa + ba * (1.0 - sa);
        if (out_a <= 0.0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };

        const composite = struct {
            fn channel(fg: u8, bg: u8, sa_: f32, ba_: f32, out_a_: f32) u8 {
                const f: f32 = @floatFromInt(fg);
                const b: f32 = @floatFromInt(bg);
                const value = (f * sa_ + b * ba_ * (1.0 - sa_)) / out_a_;
                return @intFromFloat(@round(std.math.clamp(value, 0.0, 255.0)));
            }
        };
        return .{
            .r = composite.channel(self.r, background.r, sa, ba, out_a),
            .g = composite.channel(self.g, background.g, sa, ba, out_a),
            .b = composite.channel(self.b, background.b, sa, ba, out_a),
            .a = @intFromFloat(@round(out_a * 255.0)),
        };
    }

    /// Perceived luminance in [0, 1] (ITU-R BT.601 weights).
    pub fn luminance(self: Rgba) f32 {
        const r: f32 = @as(f32, @floatFromInt(self.r)) / 255.0;
        const g: f32 = @as(f32, @floatFromInt(self.g)) / 255.0;
        const b: f32 = @as(f32, @floatFromInt(self.b)) / 255.0;
        return 0.299 * r + 0.587 * g + 0.114 * b;
    }

    pub fn scaled(self: Rgba, factor: f32) Rgba {
        const clamp = struct {
            fn c(v: f32) u8 {
                return @intFromFloat(@round(std.math.clamp(v, 0.0, 255.0)));
            }
        };
        return .{
            .r = clamp.c(@as(f32, @floatFromInt(self.r)) * factor),
            .g = clamp.c(@as(f32, @floatFromInt(self.g)) * factor),
            .b = clamp.c(@as(f32, @floatFromInt(self.b)) * factor),
            .a = self.a,
        };
    }
};

pub const ThemeMode = enum { light, dark };

/// The seven-step accent luminance ramp Windows shell computes and WinUI 3
/// exposes as SystemAccentColorLight3..SystemAccentColorDark3.
pub const Accent = struct {
    base: Rgba,
    light1: Rgba,
    light2: Rgba,
    light3: Rgba,
    dark1: Rgba,
    dark2: Rgba,
    dark3: Rgba,

    /// Build from the shell ramp (`system.accentRamp` order:
    /// light3, light2, light1, base, dark1, dark2, dark3).
    pub fn fromShades(ramp: [7]Rgba) Accent {
        return .{
            .light3 = ramp[0],
            .light2 = ramp[1],
            .light1 = ramp[2],
            .base = ramp[3],
            .dark1 = ramp[4],
            .dark2 = ramp[5],
            .dark3 = ramp[6],
        };
    }

    /// Fallback when the shell ramp is unavailable: blend toward white/black
    /// in fixed steps, keeping the ramp strictly ordered.
    pub fn fromBase(rgb: Rgba) Accent {
        const white = Rgba{ .r = 255, .g = 255, .b = 255 };
        const black = Rgba{ .r = 0, .g = 0, .b = 0 };
        return .{
            .base = rgb,
            .light1 = Rgba.mix(rgb, white.withAlpha(rgb.a), 0.10),
            .light2 = Rgba.mix(rgb, white.withAlpha(rgb.a), 0.20),
            .light3 = Rgba.mix(rgb, white.withAlpha(rgb.a), 0.30),
            .dark1 = Rgba.mix(rgb, black.withAlpha(rgb.a), 0.10),
            .dark2 = Rgba.mix(rgb, black.withAlpha(rgb.a), 0.20),
            .dark3 = Rgba.mix(rgb, black.withAlpha(rgb.a), 0.30),
        };
    }
};

/// WinUI 3 theme resources shared by all controls.
pub const Palette = struct {
    // Text
    text_primary: Rgba,
    text_secondary: Rgba,
    text_tertiary: Rgba,
    text_disabled: Rgba,
    text_on_accent: Rgba,
    /// `TextOnAccentFillColorSecondary`: the check glyph while pressing an
    /// accent-filled box (half-transparent black over light shades, tinted
    /// white over dark shades).
    text_on_accent_secondary: Rgba,
    /// `TextOnAccentFillColorDisabled`.
    text_on_accent_disabled: Rgba,

    // Surfaces
    /// Fallback opaque window colour (used when Mica is unavailable).
    window_background: Rgba,
    /// `CardBackgroundFillColorDefault`
    card_background: Rgba,
    card_background_hover: Rgba,
    /// `CardStrokeColorDefault` (flat fallback for the glass-edge stroke)
    card_stroke: Rgba,
    /// Glass-edge stroke for *raised* surfaces (cards, buttons): the top rim
    /// catches the top light and is bright, the other rims fall to `*_bottom`.
    card_stroke_top: Rgba,
    card_stroke_bottom: Rgba,
    /// Glass-edge stroke for *recessed* surfaces (text boxes, wells): inverted
    /// against the raised stroke because the light lands on the inner bottom
    /// edge of a recess instead of its top.
    recess_stroke_top: Rgba,
    recess_stroke_bottom: Rgba,

    /// Very-low-opacity scrim painted over DWM Mica. White in light mode,
    /// black in dark mode — it nudges contrast without turning the backdrop
    /// into a solid colour.
    mica_overlay_top: Rgba,
    mica_overlay_bottom: Rgba,

    // Controls
    control_fill: Rgba,
    control_fill_hover: Rgba,
    control_fill_pressed: Rgba,
    control_fill_disabled: Rgba,
    input_fill_focused: Rgba = Rgba.fromHex(0x1F1F1F),
    control_stroke: Rgba,
    input_underline: Rgba = Rgba.fromHex(0xFFFFFF).withAlpha(0x8A),
    control_stroke_focus: Rgba,
    /// `ControlStrongStrokeColorDefault`: the crisp border of unchecked
    /// CheckBox/RadioButton boxes (hover keeps it, pressed dims to `disabled`).
    control_strong_stroke: Rgba,
    control_strong_stroke_disabled: Rgba,
    /// `ControlAltFillColor*`: the near-transparent unchecked fill of
    /// CheckBox/RadioButton (rest / hover / pressed / disabled).
    control_alt_fill_secondary: Rgba,
    control_alt_fill_tertiary: Rgba,
    control_alt_fill_quarternary: Rgba,
    control_alt_fill_disabled: Rgba,
    /// `ControlStrongFillColorDefault`: the Slider track fill.
    control_strong_fill: Rgba,
    control_strong_fill_disabled: Rgba,
    /// `SurfaceStrokeColorFlyout`: the rim of flyouts and popup menus.
    flyout_stroke: Rgba,
    flyout_background: Rgba = Rgba.fromHex(0x2C2C2C),
    /// `AccentFillColorDefault`: the shell shade WinUI uses as the primary
    /// button fill — Light2 in dark mode, Dark1 in light mode.
    accent_fill: Rgba,
    /// `AccentFillColorDisabled`.
    accent_fill_disabled: Rgba,
    /// Neutral specular rim retains the accent hue.
    accent_stroke_top: Rgba,
    accent_stroke_bottom: Rgba,

    /// Subtle fills for list rows, nav items and hover states.
    subtle_hover: Rgba,
    subtle_pressed: Rgba,
    subtle_selected: Rgba,

    /// LayerFillColorDefault: the content region of a NavigationView sits on
    /// this translucent layer above the backdrop, under its own rounded corner.
    layer_fill: Rgba,

    divider: Rgba,
    shadow: Rgba,

    // Semantic status colours
    success: Rgba,
    caution: Rgba,
    critical: Rgba,
    attention: Rgba,

    /// Focus visual: WinUI draws a two-pixel ring (outer light, inner dark).
    focus_outer: Rgba,
    focus_inner: Rgba,

    accent: Accent,
};

pub const accent_hover_alpha: u8 = 0xE6;
pub const accent_pressed_alpha: u8 = 0xCC;

pub fn palette(mode: ThemeMode, accent: Accent) Palette {
    return switch (mode) {
        .dark => .{
            .text_primary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .text_secondary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xC5 },
            .text_tertiary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x87 },
            .text_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x5D },
            // TextOnAccentFillColorPrimary is theme-dependent in WinUI: a
            // dark theme fills accent buttons with a *light* shade, so the
            // glyph on them is black.
            .text_on_accent = Rgba{ .r = 0, .g = 0, .b = 0, .a = 255 },
            .text_on_accent_secondary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x80 },
            .text_on_accent_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x87 },

            .window_background = Rgba.fromHex(0x202020),
            .card_background = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x0D },
            .card_background_hover = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x17 },
            .card_stroke = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x19 },
            // Top rim lit by the window's top light, bottom rim receding.
            .card_stroke_top = Rgba.fromHex(0xFFFFFF).withAlpha(0x18),
            .card_stroke_bottom = Rgba.fromHex(0xFFFFFF).withAlpha(0x0F),
            // Recesses invert it: the inner bottom edge catches light.
            .recess_stroke_top = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x66 },
            .recess_stroke_bottom = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x2A },
            // Black scrim over Mica: barely-there, just enough for contrast.
            .mica_overlay_top = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x26 },
            .mica_overlay_bottom = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x19 },

            .control_fill = Rgba.fromHex(0xFFFFFF).withAlpha(0x10),
            .control_fill_hover = Rgba.fromHex(0xFFFFFF).withAlpha(0x15),
            .control_fill_pressed = Rgba.fromHex(0xFFFFFF).withAlpha(0x08),
            .control_fill_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x0B },
            .control_stroke = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x18 },
            .control_stroke_focus = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xFF },
            .control_strong_stroke = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x8B },
            .control_strong_stroke_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x28 },
            .control_alt_fill_secondary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x19 },
            .control_alt_fill_tertiary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x0B },
            .control_alt_fill_quarternary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x12 },
            .control_alt_fill_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x00 },
            .control_strong_fill = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x8B },
            .control_strong_fill_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x3F },
            .flyout_stroke = Rgba.fromHex(0xFFFFFF).withAlpha(0x14),
            .accent_fill = accent.light2,
            .accent_fill_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x28 },
            .accent_stroke_top = Rgba.fromHex(0xFFFFFF).withAlpha(0x28),
            .accent_stroke_bottom = Rgba.fromHex(0x000000).withAlpha(0x29),

            .subtle_hover = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x0F },
            .subtle_pressed = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x0A },
            .subtle_selected = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x12 },

            .layer_fill = Rgba{ .r = 0x3A, .g = 0x3A, .b = 0x3A, .a = 0x4C },

            .divider = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x15 },
            .shadow = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x40 },

            .success = Rgba.fromHex(0x6CCB5F),
            .caution = Rgba.fromHex(0xFCE100),
            .critical = Rgba.fromHex(0xFF99A4),
            // AccentTextFillColorPrimary: links and highlighted text follow
            // the user's accent instead of a fixed blue.
            .attention = accent.light3,

            .focus_outer = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xFF },
            .focus_inner = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0xFF },
            .accent = accent,
        },
        .light => .{
            .text_primary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0xE4 },
            .text_secondary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x9E },
            .text_tertiary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x72 },
            .text_disabled = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x5D },
            .text_on_accent = Rgba{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .text_on_accent_secondary = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xB3 },
            .text_on_accent_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xFF },

            .window_background = Rgba.fromHex(0xF3F3F3),
            .card_background = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xB3 },
            .card_background_hover = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xCC },
            .card_stroke = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x0F },
            .card_stroke_top = Rgba.fromHex(0x000000).withAlpha(0x0F),
            .card_stroke_bottom = Rgba.fromHex(0x000000).withAlpha(0x29),
            .recess_stroke_top = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x2A },
            .recess_stroke_bottom = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xB3 },
            // White scrim over Mica: nudges the backdrop brighter so black
            // text keeps its contrast against a dark wallpaper sample.
            .mica_overlay_top = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x59 },
            .mica_overlay_bottom = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x40 },

            .control_fill = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xB3 },
            .control_fill_hover = Rgba{ .r = 249, .g = 249, .b = 249, .a = 0xB3 },
            .control_fill_pressed = Rgba{ .r = 240, .g = 240, .b = 240, .a = 0xB3 },
            .control_fill_disabled = Rgba{ .r = 249, .g = 249, .b = 249, .a = 0x4D },
            .input_fill_focused = Rgba.fromHex(0xFFFFFF),
            .input_underline = Rgba.fromHex(0x000000).withAlpha(0x72),
            .control_stroke = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x10 },
            .control_stroke_focus = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0xFF },
            .control_strong_stroke = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x72 },
            .control_strong_stroke_disabled = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x37 },
            .control_alt_fill_secondary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x06 },
            .control_alt_fill_tertiary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x0F },
            .control_alt_fill_quarternary = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x18 },
            .control_alt_fill_disabled = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x00 },
            .control_strong_fill = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x72 },
            .control_strong_fill_disabled = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x51 },
            .flyout_stroke = Rgba.fromHex(0x000000).withAlpha(0x14),
            .flyout_background = Rgba.fromHex(0xFCFCFC),
            .accent_fill = accent.dark1,
            .accent_fill_disabled = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x37 },
            .accent_stroke_top = Rgba.fromHex(0xFFFFFF).withAlpha(0x28),
            .accent_stroke_bottom = Rgba.fromHex(0x000000).withAlpha(0x29),

            .subtle_hover = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x09 },
            .subtle_pressed = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x06 },
            .subtle_selected = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x0D },

            .layer_fill = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0x80 },

            .divider = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x14 },
            .shadow = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0x1A },

            .success = Rgba.fromHex(0x0F7B0F),
            .caution = Rgba.fromHex(0x9D5D00),
            .critical = Rgba.fromHex(0xC42B1C),
            .attention = accent.dark2,

            .focus_outer = Rgba{ .r = 0, .g = 0, .b = 0, .a = 0xFF },
            .focus_inner = Rgba{ .r = 255, .g = 255, .b = 255, .a = 0xFF },
            .accent = accent,
        },
    };
}

/// Default Windows 11 accent (blue) used when the system value is unavailable.
pub const default_accent = Rgba.fromHex(0x0078D4);

// ------------------------------------------------------------------- type ramp

pub const Weight = enum { regular, semibold, bold };

pub const TypeStyle = struct {
    size: f32,
    line_height: f32,
    weight: Weight = .regular,
};

/// WinUI 3 type ramp (Windows 11 sizes in effective pixels).
pub const typography = struct {
    pub const caption = TypeStyle{ .size = 12, .line_height = 16 };
    pub const body = TypeStyle{ .size = 14, .line_height = 20 };
    pub const body_strong = TypeStyle{ .size = 14, .line_height = 20, .weight = .semibold };
    pub const body_large = TypeStyle{ .size = 18, .line_height = 24 };
    pub const subtitle = TypeStyle{ .size = 20, .line_height = 28, .weight = .semibold };
    pub const title = TypeStyle{ .size = 28, .line_height = 36, .weight = .semibold };
    pub const title_large = TypeStyle{ .size = 40, .line_height = 52, .weight = .semibold };
    pub const display = TypeStyle{ .size = 68, .line_height = 92, .weight = .semibold };
};

pub const Fonts = struct {
    /// Segoe UI Variable with the Windows 10/11 fallbacks.
    pub const ui = "Segoe UI Variable Text";
    pub const ui_fallback = "Segoe UI";
    pub const small = "Segoe UI Variable Small";
    pub const display = "Segoe UI Variable Display";
    pub const mono = "Cascadia Mono";
    pub const mono_fallback = "Consolas";
    pub const icon = "Segoe Fluent Icons";
};

// ---------------------------------------------------------------------- metrics

pub const radii = struct {
    /// `ControlCornerRadius`
    pub const control: f32 = 4;
    /// `OverlayCornerRadius` (flyouts, dialogs, cards)
    pub const overlay: f32 = 8;
    pub const card: f32 = 8;
    pub const pill: f32 = 999;
};

pub const spacing = struct {
    pub const xxs: f32 = 2;
    pub const xs: f32 = 4;
    pub const s: f32 = 8;
    pub const m: f32 = 12;
    pub const l: f32 = 16;
    pub const xl: f32 = 24;
    pub const xxl: f32 = 32;
};

pub const sizes = struct {
    /// Standard WinUI control height at 100% scale.
    pub const control_height: f32 = 32;
    pub const button_min_width: f32 = 88;
    pub const nav_item_height: f32 = 36;
    pub const nav_rail_width: f32 = 200;
    pub const nav_rail_collapsed_width: f32 = 48;
    pub const progress_bar_height: f32 = 4;
    pub const scrollbar_width: f32 = 12;
};

/// Width of a device pixel in DIPs. The D3D11 draw API receives physical bounds
/// and places a one-pixel stroke entirely inside their rounded outer edges.
pub fn physicalPixel(dpi: u32) f32 {
    std.debug.assert(dpi > 0);
    return 96.0 / @as(f32, @floatFromInt(dpi));
}

pub const motion = struct {
    pub const faster_ms: u32 = 83;
    pub const fast_ms: u32 = 167;
    pub const normal_ms: u32 = 250;
    pub const slow_ms: u32 = 300;
    /// WinUI "FastOutSlowIn" control point used for hovers and reveals.
    pub const ease_out: f32 = 0.25;
};

// ------------------------------------------------------------------------ tests

const testing = std.testing;

test "Rgba hex and blend" {
    const c = Rgba.fromHex(0x3182CE);
    try testing.expectEqual(@as(u8, 0x31), c.r);
    try testing.expectEqual(@as(u8, 0x82), c.g);
    try testing.expectEqual(@as(u8, 0xCE), c.b);
    try testing.expectEqual(@as(u8, 255), c.a);

    const translucent = c.withAlpha(0x80);
    try testing.expectEqual(@as(u8, 0x80), translucent.a);

    const over_white = translucent.over(Rgba{ .r = 255, .g = 255, .b = 255 });
    try testing.expect(over_white.r > c.r);
    try testing.expectEqual(@as(u8, 255), over_white.a);

    const fully_opaque = c.over(Rgba{ .r = 0, .g = 0, .b = 0 });
    try testing.expectEqual(c.r, fully_opaque.r);
}

test "accent ramp orders the seven shades" {
    const accent = Accent.fromBase(Rgba.fromHex(0x0078D4));
    // Compare luminance: a saturated blue already has r == 0, so the red
    // channel alone cannot express "darker".
    try testing.expect(accent.light1.luminance() > accent.base.luminance());
    try testing.expect(accent.dark1.luminance() < accent.base.luminance());
    try testing.expect(accent.light3.luminance() > accent.light2.luminance());
    try testing.expect(accent.dark3.luminance() < accent.dark2.luminance());

    // A shell ramp maps index-for-index onto the shade order.
    var ramp: [7]Rgba = undefined;
    for (&ramp, 0..) |*shade, i| {
        shade.* = Rgba.fromHex(@intCast(i * 0x111111 + 0x101010));
    }
    const from_shell = Accent.fromShades(ramp);
    try testing.expectEqual(ramp[3], from_shell.base);
    try testing.expectEqual(ramp[0], from_shell.light3);
    try testing.expectEqual(ramp[6], from_shell.dark3);
}

test "accent fill follows the theme, text on it inverts" {
    const accent = Accent.fromBase(default_accent);
    const dark = palette(.dark, accent);
    const light = palette(.light, accent);

    // Dark theme fills accent controls with the light shade, light theme
    // with the dark one (AccentFillColorDefault).
    try testing.expect(dark.accent_fill.luminance() > accent.base.luminance());
    try testing.expect(light.accent_fill.luminance() < accent.base.luminance());
    // ...so the glyph on them inverts with the theme (TextOnAccent...).
    try testing.expectEqual(@as(u8, 0), dark.text_on_accent.r);
    try testing.expectEqual(@as(u8, 255), light.text_on_accent.r);
}

test "light and dark palettes disagree where it matters" {
    const light = palette(.light, Accent.fromBase(default_accent));
    const dark = palette(.dark, Accent.fromBase(default_accent));

    try testing.expect(light.window_background.luminance() > 0.8);
    try testing.expect(dark.window_background.luminance() < 0.2);
    try testing.expect(light.text_primary.luminance() < 0.1);
    try testing.expect(dark.text_primary.luminance() > 0.9);
    // Accent is identical in both themes: Windows keeps the user's colour.
    try testing.expectEqual(dark.accent.base.r, light.accent.base.r);
}

test "cards are translucent layers, not opaque fills" {
    inline for (.{ ThemeMode.light, ThemeMode.dark }) |mode| {
        const p = palette(mode, Accent.fromBase(default_accent));
        try testing.expect(p.card_background.a < 255);
        try testing.expect(p.card_stroke.a < 255);
        try testing.expect(p.mica_overlay_top.a < 255);
        try testing.expect(p.mica_overlay_bottom.a < 255);
    }
}

test "glass-edge strokes are translucent and directional" {
    inline for (.{ ThemeMode.light, ThemeMode.dark }) |mode| {
        const p = palette(mode, Accent.fromBase(default_accent));
        // Raised surfaces: the lit top rim is brighter than the bottom rim.
        const top = p.card_stroke_top.over(p.window_background);
        const bottom = p.card_stroke_bottom.over(p.window_background);
        try testing.expect(top.luminance() > bottom.luminance());
        // Recesses invert the highlight direction.
        try testing.expect(p.recess_stroke_bottom.luminance() > p.recess_stroke_top.luminance());
        try testing.expect(p.card_stroke_top.a < 255);
        try testing.expect(p.recess_stroke_bottom.a < 255);
    }
}

test "type ramp matches the Windows 11 sizes" {
    try testing.expectEqual(@as(f32, 12), typography.caption.size);
    try testing.expectEqual(@as(f32, 14), typography.body.size);
    try testing.expectEqual(@as(f32, 20), typography.subtitle.size);
    try testing.expectEqual(@as(f32, 28), typography.title.size);
    try testing.expectEqual(Weight.semibold, typography.title.weight);
}

test "check box brushes match the WinUI dictionary" {
    const dark = palette(.dark, Accent.fromBase(default_accent));
    const light = palette(.light, Accent.fromBase(default_accent));

    // ControlAltFillColorSecondary: black 9.8% dark, black 2.4% light.
    try testing.expectEqual(@as(u8, 0x19), dark.control_alt_fill_secondary.a);
    try testing.expectEqual(@as(u8, 0x00), dark.control_alt_fill_secondary.r);
    try testing.expectEqual(@as(u8, 0x06), light.control_alt_fill_secondary.a);
    // ControlStrongStrokeColorDefault: white 55% dark, black 45% light.
    try testing.expectEqual(@as(u8, 0x8B), dark.control_strong_stroke.a);
    try testing.expectEqual(@as(u8, 0x72), light.control_strong_stroke.a);
    // TextOnAccentFillColorSecondary: black 50% dark, white 70% light.
    try testing.expectEqual(@as(u8, 0x80), dark.text_on_accent_secondary.a);
    try testing.expectEqual(@as(u8, 0xB3), light.text_on_accent_secondary.a);
    try testing.expectEqual(Rgba.fromHex(0xFFFFFF).withAlpha(20), dark.flyout_stroke);
    try testing.expectEqual(Rgba.fromHex(0).withAlpha(20), light.flyout_stroke);
}
