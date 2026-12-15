//! Runtime theme: resolves "follow the system" into a concrete light/dark
//! palette plus the user's accent colour, and converts token colours into the
//! renderer's colour type.

const std = @import("std");
const tokens = @import("tokens.zig");
const draw = @import("win32").renderer;
const system = @import("win32").system;

pub const Mode = tokens.ThemeMode;

/// The theme the user selects on the settings page.
pub const Request = enum { system, light, dark };

pub const Theme = struct {
    request: Request = .system,
    mode: Mode = .dark,
    /// Base accent colour (the middle shade of the ramp).
    accent: tokens.Rgba = tokens.default_accent,
    /// All seven shell shades; falls back to fixed-step blends.
    accent_shades: tokens.Accent = undefined,
    palette: tokens.Palette = undefined,

    pub fn init(request: Request) Theme {
        var self = Theme{ .request = request };
        self.refresh();
        return self;
    }

    /// Re-read the system theme and accent. Call it on
    /// WM_SETTINGCHANGE.
    pub fn refresh(self: *Theme) void {
        const system_mode: Mode = if (self.request == .system and system.isDarkMode()) .dark else .light;
        const shades = if (system.accentRamp()) |ramp| blk: {
            var rgba: [7]tokens.Rgba = undefined;
            for (ramp, 0..) |rgb, i| rgba[i] = tokens.Rgba.fromHex(rgb);
            break :blk tokens.Accent.fromShades(rgba);
        } else tokens.Accent.fromBase(if (system.accentRgb()) |rgb| tokens.Rgba.fromHex(rgb) else tokens.default_accent);
        self.* = resolve(self.request, system_mode, shades);
    }

    pub fn setRequest(self: *Theme, request: Request) void {
        if (self.request == request) return;
        self.request = request;
        self.refresh();
    }

    pub fn isDark(self: *const Theme) bool {
        return self.mode == .dark;
    }

    /// Base window fill. Mica would replace this; without a composition
    /// swapchain we paint a Mica-like vertical gradient instead.
    pub fn backdropTop(self: *const Theme) draw.Color {
        return color(if (self.isDark())
            self.palette.window_background.scaled(1.06)
        else
            self.palette.window_background.scaled(1.02));
    }

    pub fn backdropBottom(self: *const Theme) draw.Color {
        return color(if (self.isDark())
            self.palette.window_background.scaled(0.88)
        else
            self.palette.window_background.scaled(0.95));
    }

    /// Very-low-opacity scrim laid over DWM Mica: white in light mode, black
    /// in dark mode. Returns the top and bottom stops of the vertical wash.
    pub fn micaOverlay(self: *const Theme) struct { top: draw.Color, bottom: draw.Color } {
        return .{
            .top = color(self.palette.mica_overlay_top),
            .bottom = color(self.palette.mica_overlay_bottom),
        };
    }
};

/// Resolves a theme from a supplied system appearance, without reading Windows settings.
pub fn resolve(request: Request, system_mode: Mode, shades: tokens.Accent) Theme {
    const mode: Mode = switch (request) {
        .system => system_mode,
        .light => .light,
        .dark => .dark,
    };
    return .{ .request = request, .mode = mode, .accent = shades.base, .accent_shades = shades, .palette = tokens.palette(mode, shades) };
}

/// Token colour -> renderer colour. Tokens are 8-bit sRGB with alpha; the renderer
/// wants premultiplied-friendly floats where alpha is separate.
pub fn color(value: tokens.Rgba) draw.Color {
    return .{
        .r = @as(f32, @floatFromInt(value.r)) / 255.0,
        .g = @as(f32, @floatFromInt(value.g)) / 255.0,
        .b = @as(f32, @floatFromInt(value.b)) / 255.0,
        .a = @as(f32, @floatFromInt(value.a)) / 255.0,
    };
}

/// Same colour at a different opacity (used for disabled states).
pub fn colorAlpha(value: tokens.Rgba, alpha: u8) draw.Color {
    return color(value.withAlpha(alpha));
}

test "request maps onto the resolved mode" {
    var theme = Theme{ .request = .dark };
    theme.refresh();
    try std.testing.expectEqual(Mode.dark, theme.mode);

    theme.setRequest(.light);
    try std.testing.expectEqual(Mode.light, theme.mode);
    try std.testing.expect(theme.palette.window_background.luminance() > 0.8);
}

test "accent always comes back as an opaque colour" {
    const theme = Theme.init(.system);
    try std.testing.expectEqual(@as(u8, 255), theme.accent.a);
    try std.testing.expectEqual(@as(u8, 255), theme.palette.accent.base.a);
}

test "backdrop gradient is subtle in both modes" {
    var theme = Theme.init(.dark);
    const top = theme.backdropTop();
    const bottom = theme.backdropBottom();
    try std.testing.expect(top.r > bottom.r);
    theme.setRequest(.light);
    const light_top = theme.backdropTop();
    try std.testing.expect(light_top.r > 0.8);
}

test "supplied accent resolves against the requested theme without using Windows settings" {
    const shades = tokens.Accent.fromBase(tokens.Rgba.fromHex(0xA53AA0));
    const dark = resolve(.system, .dark, shades);
    const light = resolve(.light, .dark, shades);
    try std.testing.expectEqual(Mode.light, light.mode);
    try std.testing.expectEqual(shades.base, light.accent);
    try std.testing.expectEqual(shades.light2, dark.palette.accent_fill);
    try std.testing.expectEqual(shades.dark1, light.palette.accent_fill);
}
