//! Win32 system integration: light/dark mode, accent colour, Mica backdrop,
//! rounded corners and title-bar theming.
//!
//! All of it is best-effort by design: every function reports failure instead
//! of throwing, because each feature is missing on some Windows build (Mica
//! needs 22H2+, dark title bars need 1809+, accent lookup needs the DWM key).
//! The UI degrades to an opaque background and keeps working.

const std = @import("std");

pub const c = @import("win32.zig").c;

const HRESULT = c_long;
const DWORD = c.DWORD;
const HWND = c.HWND;

pub const Backdrop = enum {
    none,
    /// `DWMSBT_MAINWINDOW` — the standard Mica used by Explorer/Settings.
    mica,
    /// `DWMSBT_TABBEDWINDOW` — slightly darker "Mica Alt".
    mica_alt,
    /// `DWMSBT_TRANSIENTWINDOW` — acrylic used by flyouts.
    acrylic,
};

// Not present in mingw's dwmapi.h, so spell them out.
const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
const DWMWA_USE_IMMERSIVE_DARK_MODE_PRE_20H1 = 19;
const DWMWA_WINDOW_CORNER_PREFERENCE = 33;
const DWMWA_BORDER_COLOR = 34;
const DWMWA_SYSTEMBACKDROP_TYPE = 38;

const DWMWCP_DEFAULT = 0;
const DWMWCP_DONOTROUND = 1;
const DWMWCP_ROUND = 2;
const DWMWCP_ROUNDSMALL = 3;

const DWMSBT_AUTO = 0;
const DWMSBT_NONE = 1;
const DWMSBT_MAINWINDOW = 2;
const DWMSBT_TRANSIENTWINDOW = 3;
const DWMSBT_TABBEDWINDOW = 4;

extern "dwmapi" fn DwmSetWindowAttribute(
    hwnd: HWND,
    attribute: DWORD,
    value: *const anyopaque,
    size: DWORD,
) callconv(.c) HRESULT;

extern "dwmapi" fn DwmExtendFrameIntoClientArea(
    hwnd: HWND,
    margins: *const MARGINS,
) callconv(.c) HRESULT;

extern "dwmapi" fn DwmGetColorizationColor(
    colorization: *DWORD,
    opaque_blend: *c.BOOL,
) callconv(.c) HRESULT;

const MARGINS = extern struct {
    left: c_int,
    right: c_int,
    top: c_int,
    bottom: c_int,
};

const RRF_RT_REG_DWORD: DWORD = 0x00000010;
const RRF_RT_REG_SZ: DWORD = 0x00000002;
const RRF_RT_REG_BINARY: DWORD = 0x00000008;

extern "advapi32" fn RegGetValueW(
    hkey: ?*anyopaque,
    sub_key: ?[*:0]const u16,
    value: ?[*:0]const u16,
    flags: DWORD,
    value_type: ?*DWORD,
    data: ?*anyopaque,
    data_size: ?*DWORD,
) callconv(.c) c.LONG;

const ERROR_SUCCESS: c.LONG = 0;

fn readDword(sub_key: [:0]const u16, value: [:0]const u16) ?DWORD {
    var data: DWORD = 0;
    var size: DWORD = @sizeOf(DWORD);
    const status = RegGetValueW(
        @ptrFromInt(@as(usize, 0x80000001)), // HKEY_CURRENT_USER
        sub_key.ptr,
        value.ptr,
        RRF_RT_REG_DWORD,
        null,
        &data,
        &size,
    );
    if (status != ERROR_SUCCESS) return null;
    return data;
}

/// `AppsUseLightTheme`: 1 means light, 0 means dark.
pub fn isDarkMode() bool {
    const value = readDword(
        std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme"),
    );
    if (value) |light| return light == 0;
    // No key: follow the legacy "dark is the safe default for our design" rule
    // only when the shell itself is dark.
    return systemUsesDarkTaskbar();
}

fn systemUsesDarkTaskbar() bool {
    const value = readDword(
        std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        std.unicode.utf8ToUtf16LeStringLiteral("SystemUsesLightTheme"),
    );
    if (value) |light| return light == 0;
    return true;
}

/// System accent as `0xRRGGBB`, or null when it cannot be determined.
pub fn accentRgb() ?u32 {
    // Explorer stores the Start-menu accent as 0xAABBGGRR.
    if (readDword(
        std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Accent"),
        std.unicode.utf8ToUtf16LeStringLiteral("AccentColorMenu"),
    )) |abgr| {
        const r: u32 = abgr & 0xFF;
        const g: u32 = (abgr >> 8) & 0xFF;
        const b: u32 = (abgr >> 16) & 0xFF;
        return (r << 16) | (g << 8) | b;
    }

    // Fallback: DWM colorization, which is 0xAARRGGBB.
    var colorization: DWORD = 0;
    var opaque_blend: c.BOOL = 0;
    if (DwmGetColorizationColor(&colorization, &opaque_blend) == 0) {
        return colorization & 0xFFFFFF;
    }
    return null;
}

/// The shell-computed seven-step accent luminance ramp as
/// `{ light3, light2, light1, base, dark1, dark2, dark3 }` (`0xRRGGBB`), or
/// null when the palette is unavailable.
///
/// Explorer writes `AccentPalette` (REG_BINARY, 32 bytes = eight R,G,B,0
/// quads) whenever the user picks or changes an accent colour. Indices 0-6
/// match the shades the XAML framework exposes as SystemAccentColorLight3..
/// SystemAccentColorDark3 — verified against UISettings.GetColorValue on a
/// live system (index 7 is the separate Start-menu "start color").
pub fn accentRamp() ?[7]u32 {
    var data: [32]u8 = undefined;
    var size: DWORD = @intCast(data.len);
    const status = RegGetValueW(
        @ptrFromInt(@as(usize, 0x80000001)), // HKEY_CURRENT_USER
        std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Accent").ptr,
        std.unicode.utf8ToUtf16LeStringLiteral("AccentPalette").ptr,
        RRF_RT_REG_BINARY,
        null,
        &data,
        &size,
    );
    if (status != ERROR_SUCCESS or size < 28) return null;
    var ramp: [7]u32 = undefined;
    for (&ramp, 0..) |*shade, i| {
        const o = i * 4;
        shade.* = (@as(u32, data[o]) << 16) | (@as(u32, data[o + 1]) << 8) | @as(u32, data[o + 2]);
    }
    return ramp;
}

/// Set the dark/light title bar. Tries the modern attribute first because
/// builds before 20H1 only understand the legacy one.
pub fn setDarkTitleBar(hwnd: HWND, dark: bool) void {
    var value: c.BOOL = if (dark) 1 else 0;
    const size: DWORD = @sizeOf(c.BOOL);

    if (DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &value, size) != 0) {
        _ = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_PRE_20H1, &value, size);
    }
}

pub const CornerPreference = enum { default, square, round, round_small };

pub fn setCorners(hwnd: HWND, preference: CornerPreference) void {
    var value: c_int = switch (preference) {
        .default => DWMWCP_DEFAULT,
        .square => DWMWCP_DONOTROUND,
        .round => DWMWCP_ROUND,
        .round_small => DWMWCP_ROUNDSMALL,
    };
    _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &value, @sizeOf(c_int));
}

/// Enable the Windows 11 system backdrop. Returns false when the OS refuses
/// (pre-22H2, disabled transparency, remote session), in which case the caller
/// must paint an opaque background.
pub fn applyBackdrop(hwnd: HWND, backdrop: Backdrop) bool {
    if (backdrop == .none) {
        var none_value: c_int = DWMSBT_NONE;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &none_value, @sizeOf(c_int));
        return false;
    }

    // The extended frame tells DWM the whole client area participates in the
    // system backdrop; without it Mica is limited to the caption strip.
    var margins = MARGINS{ .left = -1, .right = -1, .top = -1, .bottom = -1 };
    _ = DwmExtendFrameIntoClientArea(hwnd, &margins);

    var value: c_int = switch (backdrop) {
        .none => DWMSBT_NONE,
        .mica => DWMSBT_MAINWINDOW,
        .mica_alt => DWMSBT_TABBEDWINDOW,
        .acrylic => DWMSBT_TRANSIENTWINDOW,
    };
    const status = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &value, @sizeOf(c_int));
    return status == 0;
}

/// Paint the 1px window border in the theme's colour so the window does not
/// show a bright white outline in dark mode.
pub fn setBorderColor(hwnd: HWND, rgb: u32) void {
    // COLORREF is 0x00BBGGRR.
    const r = (rgb >> 16) & 0xFF;
    const g = (rgb >> 8) & 0xFF;
    const b = rgb & 0xFF;
    const colorref: DWORD = (b << 16) | (g << 8) | r;
    _ = DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &colorref, @sizeOf(DWORD));
}

/// True when the user asked Windows to minimise animation.
pub fn prefersReducedMotion() bool {
    var enabled: c.BOOL = 0;
    // SPI_GETCLIENTAREAANIMATION = 0x1042
    if (c.SystemParametersInfoW(0x1042, 0, &enabled, 0) != 0) return enabled == 0;
    return false;
}

/// The UI language the shell starts with when the user did not pick one. Only
/// the primary language id matters here: every Chinese variant (Simplified,
/// Traditional, Hong Kong) reads the Simplified table for now, and everything
/// else falls back to English.
pub const UserLang = enum { zh_cn, en_us };

pub fn userLanguage() UserLang {
    const langid: u16 = @intCast(c.GetUserDefaultUILanguage());
    // LANG_CHINESE = 0x04 in the low 10 bits of a LANGID.
    return if ((langid & 0x03FF) == 0x04) .zh_cn else .en_us;
}

/// The resize-border thickness in physical pixels at `dpi`: the hidden window
/// frame (SM_CXFRAME) plus the padded border. The frameless window uses it for
/// both WM_NCHITTEST resize zones and the maximized WM_NCCALCSIZE inset.
pub fn frameExtent(dpi: u32) i32 {
    const frame = c.GetSystemMetricsForDpi(c.SM_CXFRAME, dpi);
    const padding = c.GetSystemMetricsForDpi(c.SM_CXPADDEDBORDER, dpi);
    if (frame <= 0) return 8;
    return frame + @max(padding, 0);
}

/// DPI_AWARENESS_CONTEXT handles are negative constants in winuser.h that
/// translate-c does not expand; build the opaque pointers by hand.
const dpi_context_unaware: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
const dpi_context_per_monitor_v2: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -4))));

extern "user32" fn SetProcessDpiAwarenessContext(value: ?*anyopaque) callconv(.c) c_int;
extern "shcore" fn SetProcessDpiAwareness(value: c_int) callconv(.c) HRESULT;

/// PROCESS_PER_MONITOR_DPI_AWARE (shcore.h); used when the user32 context API
/// is missing (Windows 8.1 up to 10 1507).
const PROCESS_PER_MONITOR_DPI_AWARE = 2;

/// Applies the process-wide DPI awareness. `true` selects per-monitor-v2
/// (what the removed manifest declaration used to pin), `false` leaves the
/// process unaware so DWM bitmap-scales the whole window. Must run before the
/// first window or device context is created, and only once per process.
pub fn setProcessDpiAwareness(aware: bool) void {
    const ok = SetProcessDpiAwarenessContext(if (aware) dpi_context_per_monitor_v2 else dpi_context_unaware) != 0;
    if (ok or !aware) return;
    // Windows 8.1–10 1507 has no SetProcessDpiAwarenessContext; shcore is the
    // closest available control (per-monitor or nothing at all).
    _ = SetProcessDpiAwareness(PROCESS_PER_MONITOR_DPI_AWARE);
}

extern "shell32" fn ShellExecuteW(
    hwnd: ?*anyopaque,
    operation: [*:0]const u16,
    file: [*:0]const u16,
    parameters: ?[*:0]const u16,
    directory: ?[*:0]const u16,
    show_cmd: c_int,
) callconv(.winapi) ?*anyopaque;

/// Opens a folder in Explorer (or whatever handles `file://`). Returns false
/// when the path does not fit a UTF-16 buffer or the shell refuses.
pub fn openPath(path: []const u8) bool {
    var wide: [std.fs.max_path_bytes + 1]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], path) catch return false;
    wide[len] = 0;
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    // SW_SHOWNORMAL = 1. The returned HINSTANCE is > 32 on success.
    const result = ShellExecuteW(null, verb, wide[0..len :0], null, null, 1);
    return @intFromPtr(result) > 32;
}

test "openPath rejects a path with invalid UTF-8" {
    try std.testing.expect(!openPath(&[_]u8{ 0xFF, 0xFE }));
}

test "backdrop enum values are distinct" {
    try std.testing.expect(Backdrop.mica != Backdrop.none);
    try std.testing.expect(@backingInt(Backdrop.mica_alt) != @backingInt(Backdrop.mica));
}
