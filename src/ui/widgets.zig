//! Hand-painted WinUI 3 control visuals.
//!
//! Each function draws one control into a rectangle that the caller has already
//! laid out (and already scaled by the window DPI). Geometry is data-driven so
//! the same widget can live in a card, a flyout or a list without restyling.
//!
//! Naming and states follow WinUI: `Button` (accent / standard / subtle),
//! `TextBox` (rest / hover / focused / disabled), `NavigationViewItem`,
//! `ProgressBar`, `ToggleSwitch`, `InfoBar`, `Card`.

const std = @import("std");
const d2d = @import("win32").d2d;
const tokens = @import("tokens.zig");
const theme_mod = @import("theme.zig");

const Theme = theme_mod.Theme;
const Color = d2d.Color;
const Rect = d2d.Rect;

pub const Interact = struct {
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,
    disabled: bool = false,
};

pub const ButtonStyle = enum { accent, standard, subtle };

fn px(value: f32, u: f32) f32 {
    return value * u;
}

// ------------------------------------------------------------------- primitives

pub fn card(r: *d2d.Renderer, th: *const Theme, rect: Rect, u: f32, hovered: bool) void {
    const p = &th.palette;
    const fill = if (hovered) p.card_background_hover else p.card_background;
    const radius = px(tokens.radii.card, u);
    r.fillRound(rect, radius, theme_mod.color(fill));
    // Glass edge: a lit top rim falling to a dark bottom rim, one gradient
    // over the whole stroke so the corners blend like moulded glass.
    r.strokeVerticalGradient(rect, radius, theme_mod.color(p.card_stroke_top), theme_mod.color(p.card_stroke_bottom), 1);
}

pub fn divider(r: *d2d.Renderer, th: *const Theme, rect: Rect, u: f32) void {
    r.fillRect(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = px(1, u) }, theme_mod.color(th.palette.divider));
}

/// Text helper: applies the token type ramp and the right optical size.
pub fn label(
    r: *d2d.Renderer,
    th: *const Theme,
    rect: Rect,
    text: []const u8,
    style: tokens.TypeStyle,
    color_value: Color,
    u: f32,
    alignment: d2d.Align,
) void {
    _ = th;
    r.text(text, rect, .{
        .size = style.size * u,
        .color = color_value,
        .alignment = alignment,
        .bold = style.weight != .regular,
        .family = if (style.size >= 24) .display else .ui,
        .vcenter = true,
    });
}

pub fn glyph(r: *d2d.Renderer, rect: Rect, codepoint: []const u8, size: f32, color_value: Color) void {
    r.text(codepoint, rect, .{
        .size = size,
        .color = color_value,
        .alignment = .center,
        .family = .icon,
        .vcenter = true,
    });
}

// ----------------------------------------------------------------------- button

pub fn button(
    r: *d2d.Renderer,
    th: *const Theme,
    rect: Rect,
    text: []const u8,
    style: ButtonStyle,
    state: Interact,
    u: f32,
) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    var fill: Color = undefined;
    var stroke: ?Color = null;
    // Raised controls get the gradient rim instead of a flat stroke.
    var gradient_stroke: ?struct { top: Color, bottom: Color } = null;
    var text_color: Color = theme_mod.color(p.text_primary);

    switch (style) {
        .accent => {
            // AccentFillColorDefault: the shell's Light2 (dark theme) or Dark1
            // (light theme) shade; Secondary/Tertiary are the same colour at
            // 0.9/0.8 opacity.
            const base = p.accent_fill;
            const value = if (state.disabled)
                p.accent_fill_disabled
            else if (state.pressed)
                base.withAlpha(0xCC)
            else if (state.hovered)
                base.withAlpha(0xE6)
            else
                base;

            fill = theme_mod.color(value);
            text_color = theme_mod.color(if (state.disabled)
                p.text_disabled
            else
                p.text_on_accent);
            // Pure accent fill + a gradient rim: bright accent-light at the
            // top, darker accent-dark at the bottom, like backlit glass.
            gradient_stroke = .{ .top = theme_mod.color(p.accent_stroke_top), .bottom = theme_mod.color(p.accent_stroke_bottom) };
        },
        .standard => {
            fill = theme_mod.color(if (state.disabled)
                p.control_fill_disabled
            else if (state.pressed)
                p.control_fill_pressed
            else if (state.hovered)
                p.control_fill_hover
            else
                p.control_fill);
            stroke = theme_mod.color(p.control_stroke);
            // Standard buttons are raised: same top-light rim as cards, just
            // a touch quieter than the accent rim.
            gradient_stroke = .{
                .top = theme_mod.color(p.card_stroke_top),
                .bottom = theme_mod.color(p.card_stroke_bottom),
            };
            if (state.disabled) text_color = theme_mod.color(p.text_disabled);
        },
        .subtle => {
            fill = theme_mod.color(if (state.pressed)
                p.subtle_pressed
            else if (state.hovered)
                p.subtle_hover
            else
                p.text_primary.withAlpha(0));
            if (state.disabled) text_color = theme_mod.color(p.text_disabled);
        },
    }

    r.fillRound(rect, radius, fill);
    if (gradient_stroke) |g| {
        r.strokeVerticalGradient(rect, radius, g.top, g.bottom, 1);
    } else if (stroke) |s| {
        r.strokeRound(rect, radius, s, 1);
    }

    if (state.focused) focusRing(r, th, rect, radius);

    label(
        r,
        th,
        rect,
        text,
        tokens.typography.body,
        text_color,
        u,
        .center,
    );
}

/// WinUI focus visual: a two-pixel ring just inside the control. The ring is
/// drawn in physical pixels, so it stays crisp at any DPI.
pub fn focusRing(r: *d2d.Renderer, th: *const Theme, rect: Rect, radius: f32) void {
    const p = &th.palette;
    r.strokeRound(rect.inset(1), radius, theme_mod.color(p.focus_outer), 2);
    r.strokeRound(rect.inset(2.5), radius, theme_mod.color(p.focus_inner), 1);
}

// --------------------------------------------------------------------- text box

pub const TextBoxState = struct {
    focused: bool = false,
    hovered: bool = false,
    disabled: bool = false,
};

pub fn textBox(
    r: *d2d.Renderer,
    th: *const Theme,
    rect: Rect,
    text: []const u8,
    placeholder: []const u8,
    caret: ?usize,
    state: TextBoxState,
    u: f32,
) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    const fill = if (state.disabled)
        p.control_fill_disabled
    else if (state.focused)
        p.control_fill_pressed
    else if (state.hovered)
        p.control_fill_hover
    else
        p.control_fill;

    r.fillRound(rect, radius, theme_mod.color(fill));

    // A text box is a recess: the highlight direction inverts against raised
    // controls because the light lands on the inner bottom edge of the well.
    // Focus keeps the rim and adds the 2px accent underline, as in WinUI.
    r.strokeVerticalGradient(
        rect,
        radius,
        theme_mod.color(p.recess_stroke_top),
        theme_mod.color(p.recess_stroke_bottom),
        1,
    );
    if (state.focused) {
        const underline = Rect{
            .x = rect.x + px(1, u),
            .y = rect.bottom() - px(1.5, u),
            .w = rect.w - px(2, u),
            .h = px(1.5, u),
        };
        r.fillRound(underline, px(1, u), theme_mod.color(p.accent_fill));
    }

    const text_rect = Rect{
        .x = rect.x + px(10, u),
        .y = rect.y,
        .w = rect.w - px(20, u),
        .h = rect.h,
    };
    const size = tokens.typography.body.size * u;

    if (text.len == 0) {
        label(r, th, text_rect, placeholder, tokens.typography.body, theme_mod.color(p.text_tertiary), u, .left);
    } else {
        // Scroll the visible slice so the caret stays in view.
        const caret_index = caret orelse text.len;
        const before = text[0..@min(caret_index, text.len)];
        const caret_width = r.measure(before, size, false, .ui);
        // Only scroll while the box owns the caret; a resting field shows the
        // start of its value like WinUI does.
        const overflow = if (state.focused)
            @max(caret_width - text_rect.w + px(2, u), 0)
        else
            0;

        r.pushClip(text_rect);
        defer r.popClip();
        label(
            r,
            th,
            .{ .x = text_rect.x - overflow, .y = text_rect.y, .w = text_rect.w + overflow, .h = text_rect.h },
            text,
            tokens.typography.body,
            if (state.disabled) theme_mod.color(p.text_disabled) else theme_mod.color(p.text_primary),
            u,
            .left,
        );

        if (state.focused) {
            const caret_x = text_rect.x - overflow + caret_width;
            r.fillRect(
                .{ .x = caret_x, .y = rect.y + px(7, u), .w = px(1, u), .h = rect.h - px(14, u) },
                theme_mod.color(p.text_primary),
            );
        }
    }
}

// ------------------------------------------------------------ navigation item

pub const NavState = struct {
    selected: bool = false,
    hovered: bool = false,
    pressed: bool = false,
};

pub fn navItem(
    r: *d2d.Renderer,
    th: *const Theme,
    rect: Rect,
    icon: []const u8,
    text: []const u8,
    state: NavState,
    u: f32,
) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    if (state.selected or state.hovered or state.pressed) {
        const fill = if (state.pressed)
            p.subtle_pressed
        else if (state.hovered and !state.selected)
            p.subtle_hover
        else if (state.selected)
            p.subtle_selected
        else
            p.text_primary.withAlpha(0);
        r.fillRound(rect, radius, theme_mod.color(fill));
    }

    // The selection indicator: a 3px accent bar hugging the left edge.
    if (state.selected) {
        const bar = Rect{
            .x = rect.x + px(1, u),
            .y = rect.y + rect.h * 0.5 - px(8, u),
            .w = px(3, u),
            .h = px(16, u),
        };
        r.fillRound(bar, px(1.5, u), theme_mod.color(p.accent_fill));
    }

    const icon_rect = Rect{
        .x = if (text.len == 0) rect.x + (rect.w - px(18, u)) / 2 else rect.x + px(12, u),
        .y = rect.y,
        .w = px(18, u),
        .h = rect.h,
    };
    glyph(r, icon_rect, icon, px(16, u), theme_mod.color(p.text_primary));

    label(
        r,
        th,
        .{
            .x = rect.x + px(38, u),
            .y = rect.y,
            .w = rect.w - px(48, u),
            .h = rect.h,
        },
        text,
        tokens.typography.body,
        theme_mod.color(if (state.selected) p.text_primary else p.text_secondary),
        u,
        .left,
    );
}

/// The hamburger (and any other icon-only flat button in the top bar): a
/// 40x40 square whose fill lights up on hover, like WinUI's pane toggle.
pub fn buttonIcon(r: *d2d.Renderer, th: *const Theme, rect: Rect, codepoint: []const u8, state: NavState, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);
    if (state.pressed) {
        r.fillRound(rect, radius, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered and !state.selected) {
        r.fillRound(rect, radius, theme_mod.color(p.subtle_hover));
    }
    glyph(r, rect, codepoint, 14 * u, theme_mod.color(p.text_primary));
}

// ------------------------------------------------------- title bar / captions

pub const CaptionState = struct {
    hovered: bool = false,
    pressed: bool = false,
};

/// A WinUI caption button (minimize / maximize / close): glyph on a
/// transparent fill that lights up on hover. The close button is the only
/// dangerous one — its hover/pressed fills are the standard red.
pub fn captionButton(
    r: *d2d.Renderer,
    th: *const Theme,
    rect: Rect,
    codepoint: []const u8,
    state: CaptionState,
    danger: bool,
    u: f32,
) void {
    const p = &th.palette;
    if (danger and state.hovered) {
        r.fillRect(rect, Color.hex(0xC42B1C));
    } else if (danger and state.pressed) {
        r.fillRect(rect, Color.hex(0xC42B1C).withAlpha(0.7));
    } else if (state.pressed) {
        r.fillRect(rect, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered) {
        r.fillRect(rect, theme_mod.color(p.subtle_hover));
    }

    const glyph_color = if (danger and (state.hovered or state.pressed))
        Color.hex(0xFFFFFF)
    else
        theme_mod.color(p.text_primary);
    glyph(r, rect, codepoint, 10 * u, glyph_color);
}

// --------------------------------------------------------------- progress bar

pub fn progressBar(r: *d2d.Renderer, th: *const Theme, rect: Rect, fraction: f32, u: f32) void {
    const p = &th.palette;
    const ratio = std.math.clamp(fraction, 0.0, 1.0);
    const radius = rect.h * 0.5;

    r.fillRound(rect, radius, theme_mod.color(p.control_fill_pressed));
    if (ratio > 0) {
        r.fillRound(
            .{ .x = rect.x, .y = rect.y, .w = @max(rect.w * ratio, px(2, u)), .h = rect.h },
            radius,
            theme_mod.color(p.accent_fill),
        );
    }
}

// -------------------------------------------------------------- toggle switch

pub fn toggleSwitch(r: *d2d.Renderer, th: *const Theme, rect: Rect, on: bool, state: Interact, u: f32) void {
    const p = &th.palette;
    // WinUI ToggleSwitch: 40x20 track with a 14px knob.
    const track = Rect{
        .x = rect.x,
        .y = rect.y + rect.h * 0.5 - px(10, u),
        .w = px(40, u),
        .h = px(20, u),
    };
    const radius = track.h * 0.5;

    const track_color = if (state.disabled)
        p.control_fill_disabled
    else if (on)
        (if (state.hovered) p.accent_fill.withAlpha(0xE6) else p.accent_fill)
    else if (state.pressed)
        p.control_fill_pressed
    else if (state.hovered)
        p.control_fill_hover
    else
        p.control_fill;

    r.fillRound(track, radius, theme_mod.color(track_color));
    if (!on) r.strokeRound(track, radius, theme_mod.color(p.control_stroke), 1);

    const knob_color = if (state.disabled)
        theme_mod.color(p.text_disabled)
    else if (on)
        (if (th.isDark()) Color.hex(0x000000) else Color.hex(0xFFFFFF))
    else
        theme_mod.color(p.text_secondary);

    const knob_d = px(if (on) 14 else 12, u);
    const knob_x = if (on) track.right() - knob_d - px(3, u) else track.x + px(3, u);
    r.fillRound(
        .{ .x = knob_x, .y = track.y + (track.h - knob_d) * 0.5, .w = knob_d, .h = knob_d },
        knob_d * 0.5,
        knob_color,
    );

    if (state.focused) focusRing(r, th, track, radius);
}

// -------------------------------------------------------------------- info bar

pub const InfoKind = enum { info, success, warning, failure };

pub fn infoBar(r: *d2d.Renderer, th: *const Theme, rect: Rect, kind: InfoKind, text: []const u8, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    const kind_color = switch (kind) {
        .info => p.attention,
        .success => p.success,
        .warning => p.caution,
        .failure => p.critical,
    };

    r.fillRound(rect, radius, theme_mod.color(kind_color.withAlpha(if (th.isDark()) 0x1A else 0x14)));
    r.strokeRound(rect, radius, theme_mod.color(kind_color.withAlpha(0x40)), 1);

    // 3px severity stripe on the leading edge.
    r.fillRound(
        .{ .x = rect.x + px(1, u), .y = rect.y + px(6, u), .w = px(3, u), .h = rect.h - px(12, u) },
        px(1.5, u),
        theme_mod.color(kind_color),
    );

    label(
        r,
        th,
        .{ .x = rect.x + px(14, u), .y = rect.y, .w = rect.w - px(24, u), .h = rect.h },
        text,
        tokens.typography.body,
        theme_mod.color(p.text_primary),
        u,
        .left,
    );
}

// ------------------------------------------------------------------ list row

pub fn listRow(r: *d2d.Renderer, th: *const Theme, rect: Rect, state: NavState, u: f32) void {
    const p = &th.palette;
    if (!(state.selected or state.hovered or state.pressed)) return;
    const fill = if (state.pressed)
        p.subtle_pressed
    else if (state.selected)
        p.subtle_selected
    else
        p.subtle_hover;
    r.fillRound(rect, px(tokens.radii.control, u), theme_mod.color(fill));
}

// ------------------------------------------------------------------ scrollbar

pub fn scrollbar(
    r: *d2d.Renderer,
    th: *const Theme,
    track: Rect,
    first_visible: usize,
    visible: usize,
    total: usize,
    u: f32,
) void {
    if (total <= visible or visible == 0) return;
    const p = &th.palette;
    const width = px(3, u);
    const x = track.right() - width;
    const thumb_h = @max((@as(f32, @floatFromInt(visible)) / @as(f32, @floatFromInt(total))) * track.h, px(24, u));
    const max_scroll = @as(f32, @floatFromInt(total - visible));
    const offset = (@as(f32, @floatFromInt(first_visible)) / max_scroll) * (track.h - thumb_h);

    r.fillRound(.{ .x = x, .y = track.y + offset, .w = width, .h = thumb_h }, width * 0.5, theme_mod.color(p.text_tertiary.withAlpha(0x80)));
}

// ------------------------------------------------------------------- eliding

/// Counts UTF-8 code points without allocating. This treats malformed bytes as
/// standalone units so truncation still never splits a continuation sequence.
fn codePointCount(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if ((byte & 0xC0) != 0x80) count += 1;
    }
    return count;
}

/// Returns the byte offset after `count` UTF-8 code points (0 => start).
fn byteOffsetAtCodePoint(text: []const u8, count: usize) usize {
    if (count == 0) return 0;
    var seen: usize = 0;
    for (text, 0..) |byte, index| {
        if ((byte & 0xC0) == 0x80) continue;
        seen += 1;
        if (seen == count) {
            var end = index + 1;
            while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
            return end;
        }
    }
    return text.len;
}

/// Truncate `text` with a trailing ellipsis so it fits `max_width`. Returns a
/// slice of `buf` (or `text` itself when it already fits). D2D has no ellipsis
/// mode in this header, so the measurement is done by hand.
/// Like `elide`, but keeps the tail of the text. Windows paths share a long
/// uninteresting prefix (`C:\Users\<name>\AppData\Roaming\...`), so the part
/// that identifies the file has to survive the truncation.
pub fn elideLeft(
    r: *d2d.Renderer,
    text: []const u8,
    max_width: f32,
    size: f32,
    family: d2d.Family,
    buf: []u8,
) []const u8 {
    if (text.len == 0) return text;
    if (r.measure(text, size, false, family) <= max_width) return text;

    const ellipsis = "\u{2026}";
    if (buf.len < ellipsis.len) return buf[0..0];
    const ellipsis_width = r.measure(ellipsis, size, false, family);
    const points = codePointCount(text);

    var low: usize = 0;
    var high: usize = points;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        const start = byteOffsetAtCodePoint(text, points - mid);
        if (r.measure(text[start..], size, false, family) + ellipsis_width <= max_width) {
            low = mid;
        } else {
            high = mid - 1;
        }
    }

    var start = byteOffsetAtCodePoint(text, points - low);
    const max_suffix_bytes = buf.len - ellipsis.len;
    while (text.len - start > max_suffix_bytes and start < text.len) {
        const remaining_points = codePointCount(text[start..]);
        start = byteOffsetAtCodePoint(text, points - remaining_points + 1);
    }
    const len = text.len - start;
    @memcpy(buf[0..ellipsis.len], ellipsis);
    @memcpy(buf[ellipsis.len..][0..len], text[start..]);
    return buf[0 .. ellipsis.len + len];
}

pub fn elide(
    r: *d2d.Renderer,
    text: []const u8,
    max_width: f32,
    size: f32,
    family: d2d.Family,
    buf: []u8,
) []const u8 {
    if (text.len == 0) return text;
    if (r.measure(text, size, false, family) <= max_width) return text;

    const ellipsis = "\u{2026}";
    if (buf.len < ellipsis.len) return buf[0..0];
    const ellipsis_width = r.measure(ellipsis, size, false, family);
    const points = codePointCount(text);

    var low: usize = 0;
    var high: usize = points;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        const end = byteOffsetAtCodePoint(text, mid);
        if (r.measure(text[0..end], size, false, family) + ellipsis_width <= max_width) {
            low = mid;
        } else {
            high = mid - 1;
        }
    }

    var prefix_points = low;
    const max_prefix_bytes = buf.len - ellipsis.len;
    while (byteOffsetAtCodePoint(text, prefix_points) > max_prefix_bytes and prefix_points > 0) {
        prefix_points -= 1;
    }
    const len = byteOffsetAtCodePoint(text, prefix_points);
    @memcpy(buf[0..len], text[0..len]);
    @memcpy(buf[len..][0..ellipsis.len], ellipsis);
    return buf[0 .. len + ellipsis.len];
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "pixel scale helper is linear" {
    try testing.expectEqual(@as(f32, 8), px(4, 2));
    try testing.expectEqual(@as(f32, 6), px(4, 1.5));
}

test "progress bar clamps its ratio" {
    // Not drawing, just the maths the widget relies on.
    try testing.expectEqual(@as(f32, 0), std.math.clamp(-1.0, 0.0, 1.0));
    try testing.expectEqual(@as(f32, 1), std.math.clamp(2.0, 0.0, 1.0));
}

test "elision boundaries never split UTF-8 code points" {
    const text = "a中😀b";
    try testing.expectEqual(@as(usize, 4), codePointCount(text));
    try testing.expectEqual(@as(usize, 0), byteOffsetAtCodePoint(text, 0));
    try testing.expectEqual(@as(usize, 1), byteOffsetAtCodePoint(text, 1));
    try testing.expectEqual(@as(usize, 4), byteOffsetAtCodePoint(text, 2));
    try testing.expectEqual(@as(usize, 8), byteOffsetAtCodePoint(text, 3));
    try testing.expectEqual(@as(usize, 9), byteOffsetAtCodePoint(text, 4));
}
