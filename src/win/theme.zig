//! Native Win32 dark theme modelled on SJMCL's Chakra UI dark palette.
//!
//! Why this exists: capy 0.4.1's win32 `DrawContext` is a stub — `rectangle`,
//! `line` and `text` all discard their arguments — so a custom-drawn UI is not
//! possible, and capy exposes no styling API for its native controls either.
//! Instead we take over painting with plain GDI through window subclassing:
//! the client area is erased with a dark brush, `WM_CTLCOLOR*` gives the static
//! and edit controls dark backgrounds with light text, and the two action
//! buttons get an owner-drawn rounded rect in the accent colour.
//!
//! References are raw `extern` declarations rather than capy's vendored
//! zigwin32, which is not reachable from this module.

const std = @import("std");
const builtin = @import("builtin");

pub const enabled = builtin.os.tag == .windows;

pub const Hwnd = *anyopaque;

const Hbrush = *anyopaque;
const Hgdiobj = *anyopaque;
const Hdc = *anyopaque;
const Hfont = *anyopaque;
const Wparam = usize;
const Lparam = isize;
const Lresult = isize;
const WndProc = *const fn (Hwnd, u32, Wparam, Lparam) callconv(.winapi) Lresult;
const EnumProc = *const fn (Hwnd, Lparam) callconv(.winapi) i32;

const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

extern "user32" fn SetWindowLongPtrW(hwnd: Hwnd, index: i32, value: isize) callconv(.winapi) isize;
extern "user32" fn CallWindowProcW(prev: WndProc, hwnd: Hwnd, msg: u32, wparam: Wparam, lparam: Lparam) callconv(.winapi) Lresult;
extern "user32" fn GetClientRect(hwnd: Hwnd, rect: *RECT) callconv(.winapi) i32;
extern "user32" fn GetDC(hwnd: Hwnd) callconv(.winapi) ?Hdc;
extern "user32" fn ReleaseDC(hwnd: Hwnd, dc: Hdc) callconv(.winapi) i32;
extern "user32" fn InvalidateRect(hwnd: Hwnd, rect: ?*const RECT, erase: i32) callconv(.winapi) i32;
extern "user32" fn SendMessageW(hwnd: Hwnd, msg: u32, wparam: Wparam, lparam: Lparam) callconv(.winapi) Lresult;
extern "user32" fn EnumChildWindows(parent: Hwnd, cb: EnumProc, lparam: Lparam) callconv(.winapi) i32;
extern "user32" fn GetClassNameW(hwnd: Hwnd, buf: [*]u16, len: i32) callconv(.winapi) i32;
extern "user32" fn GetWindowTextW(hwnd: Hwnd, buf: [*]u16, len: i32) callconv(.winapi) i32;
extern "user32" fn GetWindowTextLengthW(hwnd: Hwnd) callconv(.winapi) i32;
extern "user32" fn SetPropW(hwnd: Hwnd, name: [*:0]const u16, data: ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn GetPropW(hwnd: Hwnd, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn IsWindowEnabled(hwnd: Hwnd) callconv(.winapi) i32;
extern "gdi32" fn CreateSolidBrush(colorref: u32) callconv(.winapi) ?Hbrush;
extern "gdi32" fn FillRect(dc: Hdc, rect: *const RECT, brush: Hbrush) callconv(.winapi) i32;
extern "gdi32" fn CreateFontW(
    height: i32,
    width: i32,
    escapement: i32,
    orientation: i32,
    weight: i32,
    italic: i32,
    underline: i32,
    strike_out: i32,
    charset: u32,
    out_precision: u32,
    clip_precision: u32,
    quality: u32,
    pitch_and_family: u32,
    face: [*:0]const u16,
) callconv(.winapi) ?Hfont;
extern "gdi32" fn SelectObject(dc: Hdc, obj: Hgdiobj) callconv(.winapi) Hgdiobj;
extern "gdi32" fn SetTextColor(dc: Hdc, color: u32) callconv(.winapi) u32;
extern "gdi32" fn SetBkColor(dc: Hdc, color: u32) callconv(.winapi) u32;
extern "gdi32" fn SetBkMode(dc: Hdc, mode: i32) callconv(.winapi) i32;
extern "gdi32" fn CreatePen(style: i32, width: i32, color: u32) callconv(.winapi) ?Hgdiobj;
extern "gdi32" fn RoundRect(dc: Hdc, l: i32, t: i32, r: i32, b: i32, w: i32, h: i32) callconv(.winapi) i32;
extern "gdi32" fn GetStockObject(index: i32) callconv(.winapi) Hgdiobj;
extern "gdi32" fn DeleteObject(obj: Hgdiobj) callconv(.winapi) i32;
extern "gdi32" fn DrawTextW(dc: Hdc, text: [*]const u16, len: i32, rect: *RECT, flags: u32) callconv(.winapi) i32;
extern "dwmapi" fn DwmSetWindowAttribute(hwnd: Hwnd, attr: u32, value: *const anyopaque, size: u32) callconv(.winapi) i32;

// Window messages and constants we care about.
const WM_PAINT: u32 = 0x000F;
const WM_ERASEBKGND: u32 = 0x0014;
const WM_SETFONT: u32 = 0x0030;
const WM_CTLCOLOREDIT: u32 = 0x0133;
const WM_CTLCOLORBTN: u32 = 0x0135;
const WM_CTLCOLORDLG: u32 = 0x0136;
const WM_CTLCOLORSTATIC: u32 = 0x0138;
const WM_LBUTTONDOWN: u32 = 0x0201;
const WM_LBUTTONUP: u32 = 0x0202;
const WM_ENABLE: u32 = 0x000A;

const GWLP_WNDPROC: i32 = -4;

const TRANSPARENT: i32 = 1;
const NULL_BRUSH: i32 = 5;

const DT_CENTER: u32 = 0x0001;
const DT_VCENTER: u32 = 0x0004;
const DT_SINGLELINE: u32 = 0x0020;

/// COLORREF is 0x00BBGGRR, so red and blue are swapped relative to CSS.
fn cref(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

/// SJMCL dark palette: `card.module.css` uses `#2E2E2E` for the front card and
/// `rgba(0,0,0,0.83)` over the wallpaper for the back card; the accent is
/// Chakra `blue.500`, and secondary text is `gray.400`.
pub const Palette = struct {
    pub const window_bg = cref(0x1B, 0x1B, 0x1B);
    pub const card_bg = cref(0x2E, 0x2E, 0x2E);
    pub const card_border = cref(0x41, 0x41, 0x41);
    pub const text = cref(0xED, 0xED, 0xED);
    pub const text_dim = cref(0xA0, 0xA4, 0xAE);
    pub const accent = cref(0x31, 0x82, 0xCE);
    pub const accent_hover = cref(0x42, 0x99, 0xE1);
    pub const accent_press = cref(0x2B, 0x6C, 0xB0);
    pub const neutral = cref(0x4A, 0x55, 0x68);
    pub const neutral_hover = cref(0x5A, 0x67, 0x78);
    pub const disabled_bg = cref(0x33, 0x33, 0x33);
    pub const disabled_text = cref(0x70, 0x70, 0x70);
};

/// How a subclassed button is painted.
pub const ButtonStyle = enum { primary, neutral };

/// Per-window bookkeeping. capy stores its own state in GWLP_USERDATA, so the
/// original window proc and our paint style live in window properties instead.
const props = struct {
    const prev_proc = std.unicode.utf8ToUtf16LeStringLiteral("ez_prev_proc");
    const surface = std.unicode.utf8ToUtf16LeStringLiteral("ez_surface");
    const page = std.unicode.utf8ToUtf16LeStringLiteral("ez_page");
    const button = std.unicode.utf8ToUtf16LeStringLiteral("ez_button");
    const pressed = std.unicode.utf8ToUtf16LeStringLiteral("ez_pressed");
};

fn getPrevProc(hwnd: Hwnd) ?WndProc {
    const raw = GetPropW(hwnd, props.prev_proc) orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn setPrevProc(hwnd: Hwnd, proc: WndProc) void {
    _ = SetPropW(hwnd, props.prev_proc, @ptrCast(@constCast(proc)));
}

// ---------------------------------------------------------------------------
// Brushes and fonts are created once and live for the process lifetime.
// ---------------------------------------------------------------------------

var brushes: [6]?Hbrush = .{ null, null, null, null, null, null };

fn brush(which: enum { window, card, control }) Hbrush {
    const index: usize = switch (which) {
        .window => 0,
        .card => 1,
        .control => 2,
    };
    if (brushes[index]) |b| return b;
    const color = switch (which) {
        .window => Palette.window_bg,
        .card => Palette.card_bg,
        .control => Palette.window_bg,
    };
    const created = CreateSolidBrush(color) orelse unreachable;
    brushes[index] = created;
    return created;
}

var body_font: ?Hfont = null;
var title_font: ?Hfont = null;

fn makeFont(height: i32, weight: i32) Hfont {
    // "Microsoft YaHei UI" covers Latin and CJK in one face, which keeps this
    // launcher's Chinese labels from falling back to a mismatched font.
    const face = std.unicode.utf8ToUtf16LeStringLiteral("Microsoft YaHei UI");
    return CreateFontW(
        height,
        0,
        0,
        0,
        weight,
        0,
        0,
        0,
        1, // DEFAULT_CHARSET
        0,
        0,
        5, // CLEARTYPE_QUALITY
        0,
        face,
    ) orelse unreachable;
}

fn bodyFont() Hfont {
    if (body_font) |f| return f;
    const created = makeFont(-13, 400);
    body_font = created;
    return created;
}

fn titleFont() Hfont {
    if (title_font) |f| return f;
    const created = makeFont(-20, 600);
    title_font = created;
    return created;
}

// ---------------------------------------------------------------------------
// Window procs
// ---------------------------------------------------------------------------

fn eraseWith(hwnd: Hwnd, wparam: Wparam, which: @TypeOf(brush(.window))) Lresult {
    const dc: Hdc = @ptrFromInt(wparam);
    var rect: RECT = undefined;
    if (GetClientRect(hwnd, &rect) != 0) {
        _ = FillRect(dc, &rect, brush(which));
    }
    return 1;
}

fn paintCard(hwnd: Hwnd) void {
    const opt_dc = GetDC(hwnd);
    const dc = opt_dc orelse return;
    defer _ = ReleaseDC(hwnd, dc);

    var rect: RECT = undefined;
    if (GetClientRect(hwnd, &rect) == 0) return;

    _ = FillRect(dc, &rect, brush(.card));

    // Rounded 1px border, mirroring SJMCL's card chrome.
    const pen = CreatePen(0, 1, Palette.card_border);
    const prev_pen = SelectObject(dc, pen orelse GetStockObject(NULL_BRUSH));
    const prev_brush = SelectObject(dc, GetStockObject(NULL_BRUSH));
    _ = RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, 16, 16);
    _ = SelectObject(dc, prev_brush);
    _ = SelectObject(dc, prev_pen);
}

fn paintButton(hwnd: Hwnd, style: ButtonStyle) void {
    const opt_dc = GetDC(hwnd);
    const dc = opt_dc orelse return;
    defer _ = ReleaseDC(hwnd, dc);

    var rect: RECT = undefined;
    if (GetClientRect(hwnd, &rect) == 0) return;

    const is_enabled = IsWindowEnabled(hwnd) != 0;
    const is_pressed = GetPropW(hwnd, props.pressed) != null;

    const background = if (!is_enabled)
        Palette.disabled_bg
    else switch (style) {
        .primary => if (is_pressed) Palette.accent_press else Palette.accent,
        .neutral => if (is_pressed) Palette.neutral else Palette.neutral_hover,
    };

    const fill = CreateSolidBrush(background) orelse return;
    const prev_brush = SelectObject(dc, fill);
    const prev_pen = SelectObject(dc, GetStockObject(NULL_BRUSH));
    _ = RoundRect(dc, 0, 0, rect.right, rect.bottom, 14, 14);
    _ = SelectObject(dc, prev_pen);
    _ = SelectObject(dc, prev_brush);
    _ = DeleteObject(fill);

    const text_len = GetWindowTextLengthW(hwnd);
    if (text_len > 0) {
        var buf: [256]u16 = undefined;
        const len = GetWindowTextW(hwnd, &buf, buf.len);
        if (len > 0) {
            const prev_font = SelectObject(dc, bodyFont());
            _ = SetBkMode(dc, TRANSPARENT);
            _ = SetTextColor(dc, if (is_enabled) cref(0xFF, 0xFF, 0xFF) else Palette.disabled_text);
            var text_rect = rect;
            _ = DrawTextW(dc, &buf, len, &text_rect, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
            _ = SelectObject(dc, prev_font);
        }
    }
}

fn containerProc(hwnd: Hwnd, msg: u32, wparam: Wparam, lparam: Lparam) callconv(.winapi) Lresult {
    // Controls ask their *parent* for their background brush, so the answer
    // depends on whether this window is a card or the plain page background.
    const is_card = GetPropW(hwnd, props.surface) != null;
    const is_page = GetPropW(hwnd, props.page) != null;
    const parent_brush: @TypeOf(brush(.window)) = if (is_card) brush(.card) else brush(.window);
    switch (msg) {
        WM_ERASEBKGND => {
            if (is_card) return eraseWith(hwnd, wparam, .card);
            if (is_page) return eraseWith(hwnd, wparam, .window);
            // Plain layout containers are transparent so the page background
            // keeps showing through.
            return 1;
        },
        WM_PAINT => {
            if (is_card) {
                paintCard(hwnd);
                return 0;
            }
            const prev = getPrevProc(hwnd) orelse return 0;
            return CallWindowProcW(prev, hwnd, msg, wparam, lparam);
        },
        WM_CTLCOLORSTATIC => {
            const dc: Hdc = @ptrFromInt(wparam);
            _ = SetBkMode(dc, TRANSPARENT);
            _ = SetTextColor(dc, Palette.text);
            return @intFromPtr(parent_brush);
        },
        WM_CTLCOLOREDIT => {
            // Let capy observe the edit control first (it uses this message to
            // notice text changes), then override the colours.
            if (getPrevProc(hwnd)) |prev| {
                _ = CallWindowProcW(prev, hwnd, msg, wparam, lparam);
            }
            const dc: Hdc = @ptrFromInt(wparam);
            _ = SetBkColor(dc, Palette.card_bg);
            _ = SetTextColor(dc, Palette.text);
            return @intFromPtr(brush(.card));
        },
        else => {},
    }
    const prev = getPrevProc(hwnd) orelse return 0;
    return CallWindowProcW(prev, hwnd, msg, wparam, lparam);
}

fn buttonProc(hwnd: Hwnd, msg: u32, wparam: Wparam, lparam: Lparam) callconv(.winapi) Lresult {
    const style: ButtonStyle = if (GetPropW(hwnd, props.button) != null) .primary else .neutral;
    switch (msg) {
        WM_ERASEBKGND => {
            // The button paints itself in WM_PAINT; erasing here would flicker.
            return 1;
        },
        WM_PAINT => {
            paintButton(hwnd, style);
            return 0;
        },
        WM_LBUTTONDOWN => {
            _ = SetPropW(hwnd, props.pressed, @ptrFromInt(1));
            _ = InvalidateRect(hwnd, null, 0);
        },
        WM_LBUTTONUP, WM_ENABLE => {
            if (msg == WM_LBUTTONUP) _ = SetPropW(hwnd, props.pressed, null);
            _ = InvalidateRect(hwnd, null, 0);
        },
        else => {},
    }
    const prev = getPrevProc(hwnd) orelse return 0;
    return CallWindowProcW(prev, hwnd, msg, wparam, lparam);
}

fn subclass(hwnd: Hwnd, proc: WndProc) void {
    if (getPrevProc(hwnd) != null) return; // already subclassed
    const previous = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, @intFromPtr(proc));
    if (previous != 0) setPrevProc(hwnd, @ptrFromInt(@as(usize, @bitCast(previous))));
}

// ---------------------------------------------------------------------------
// Public entry points
// ---------------------------------------------------------------------------

pub const Options = struct {
    /// Containers that should be painted as cards.
    cards: []const Hwnd = &.{},
    /// Buttons to owner-draw, with their style.
    buttons: []const struct { hwnd: Hwnd, style: ButtonStyle } = &.{},
};

/// Applies the dark theme to `hwnd` and the controls in `options`.
///
/// Call after `window.show()`: capy creates the peer windows there, so the
/// child handles only exist afterwards.
pub fn apply(hwnd: Hwnd, options: Options) void {
    if (!enabled) return;

    // Dark title bar (DWMWA_USE_IMMERSIVE_DARK_MODE). Build 18985+ uses 20,
    // older builds used the undocumented 19, so try both.
    var on: u32 = 1;
    if (DwmSetWindowAttribute(hwnd, 20, @ptrCast(&on), @sizeOf(u32)) != 0) {
        _ = DwmSetWindowAttribute(hwnd, 19, @ptrCast(&on), @sizeOf(u32));
    }

    subclass(hwnd, containerProc);
    _ = SetPropW(hwnd, props.page, @ptrFromInt(1));

    for (options.cards) |card| {
        subclass(card, containerProc);
        _ = SetPropW(card, props.surface, @ptrFromInt(1));
    }

    for (options.buttons) |entry| {
        subclass(entry.hwnd, buttonProc);
        _ = SetPropW(entry.hwnd, props.button, if (entry.style == .primary) @ptrFromInt(1) else null);
    }

    applyFonts(hwnd);
    _ = InvalidateRect(hwnd, null, 1);
}

/// Walks every descendant and gives it the UI font. capy only sets its own
/// caption font at control creation, so this has to happen from the outside.
fn applyFonts(hwnd: Hwnd) void {
    _ = EnumChildWindows(hwnd, &fontCallback, 0);
}

fn fontCallback(child: Hwnd, _: Lparam) callconv(.winapi) i32 {
    var class_buf: [64]u16 = undefined;
    const len = GetClassNameW(child, &class_buf, class_buf.len);
    if (len > 0) {
        const class = class_buf[0..@intCast(len)];
        // Buttons paint their own text; dropping the font avoids the native
        // caption layout fighting the owner-drawn one.
        if (!std.mem.eql(u16, class, std.unicode.utf8ToUtf16LeStringLiteral("Button"))) {
            _ = SendMessageW(child, WM_SETFONT, @intFromPtr(bodyFont()), 1);
        }
    }
    return 1;
}

/// Makes the page title stand out, SJMCL-style.
pub fn setTitleFont(hwnd: Hwnd) void {
    if (!enabled) return;
    _ = SendMessageW(hwnd, WM_SETFONT, @intFromPtr(titleFont()), 1);
    _ = InvalidateRect(hwnd, null, 1);
}
