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
const draw = @import("win32").renderer;
const tokens = @import("tokens.zig");
const frame = @import("frame.zig");
const anim = @import("anim.zig");
const theme_mod = @import("theme.zig");

const Theme = theme_mod.Theme;
const Color = draw.Color;
const Rect = draw.Rect;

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

pub fn card(r: *draw.Renderer, th: *const Theme, rect: Rect, u: f32, hovered: bool) void {
    const p = &th.palette;
    const fill = if (hovered) p.card_background_hover else p.card_background;
    const radius = px(tokens.radii.card, u);
    draw.fillRound(r, rect, radius, theme_mod.color(fill));
    // Glass edge: a lit top rim falling to a dark bottom rim, one gradient
    // over the whole stroke so the corners blend like moulded glass.
    draw.strokeVerticalGradient(r, rect, radius, theme_mod.color(p.card_stroke_top), theme_mod.color(p.card_stroke_bottom), 1);
}

pub fn divider(r: *draw.Renderer, th: *const Theme, rect: Rect, u: f32) void {
    draw.fillRect(r, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = px(1, u) }, theme_mod.color(th.palette.divider));
}

/// Text helper: applies the token type ramp and the right optical size.
pub fn label(
    r: *draw.Renderer,
    th: *const Theme,
    rect: Rect,
    text: []const u8,
    style: tokens.TypeStyle,
    color_value: Color,
    u: f32,
    alignment: draw.Align,
) void {
    _ = th;
    draw.text(r, text, rect, .{
        .size = style.size * u,
        .color = color_value,
        .alignment = alignment,
        .bold = style.weight != .regular,
        .family = if (style.size >= 24) .display else .ui,
        .vcenter = true,
    });
}

pub fn glyph(r: *draw.Renderer, rect: Rect, codepoint: []const u8, size: f32, color_value: Color) void {
    draw.text(r, codepoint, rect, .{
        .size = size,
        .color = color_value,
        .alignment = .center,
        .family = .icon,
        .vcenter = true,
    });
}

// ----------------------------------------------------------------------- button

pub fn button(
    r: *draw.Renderer,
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

    draw.fillRound(r, rect, radius, fill);
    if (gradient_stroke) |g| {
        draw.strokeVerticalGradient(r, rect, radius, g.top, g.bottom, 1);
    } else if (stroke) |s| {
        draw.strokeRound(r, rect, radius, s, 1);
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
pub fn focusRing(r: *draw.Renderer, th: *const Theme, rect: Rect, radius: f32) void {
    const p = &th.palette;
    draw.strokeRound(r, rect.inset(1), radius, theme_mod.color(p.focus_outer), 2);
    draw.strokeRound(r, rect.inset(2.5), radius, theme_mod.color(p.focus_inner), 1);
}

// --------------------------------------------------------------------- text box

pub const TextBoxState = struct {
    focused: bool = false,
    hovered: bool = false,
    disabled: bool = false,
    /// Used by the closed ComboBox (pressed = flyout open).
    pressed: bool = false,
    /// Extra effective-pixel inset from the right edge for the text/caret
    /// (NumberBox reserves this strip for its spin buttons).
    text_right: f32 = 0,
    /// Focus underline growth, 0..1 (WinUI's focus underline animation).
    focus_p: f32 = 1,
    caret_visible: bool = false,
};

pub fn textBox(
    r: *draw.Renderer,
    th: *const Theme,
    rect: Rect,
    text: []const u8,
    placeholder: []const u8,
    caret: usize,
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

    draw.fillRound(r, rect, radius, theme_mod.color(fill));

    // A text box is a recess: the highlight direction inverts against raised
    // controls because the light lands on the inner bottom edge of the well.
    // Focus keeps the rim and adds the 2px accent underline, as in WinUI.
    draw.strokeVerticalGradient(
        r,
        rect,
        radius,
        theme_mod.color(p.recess_stroke_top),
        theme_mod.color(p.recess_stroke_bottom),
        1,
    );
    if (state.focused) {
        // WinUI's focus underline grows from the left edge over the focus
        // animation; the shell feeds the eased progress in via `focus_p`.
        const progress = std.math.clamp(state.focus_p, 0.0, 1.0);
        const full = rect.w - px(2, u);
        if (progress > 0) {
            const underline = Rect{
                .x = rect.x + px(1, u),
                .y = rect.bottom() - px(1.5, u),
                .w = @max(full * progress, px(1, u)),
                .h = px(1.5, u),
            };
            draw.fillRound(r, underline, px(1, u), theme_mod.color(p.accent_fill));
        }
    }

    const text_rect = Rect{
        .x = rect.x + px(10, u),
        .y = rect.y,
        .w = rect.w - px(20, u) - state.text_right,
        .h = rect.h,
    };
    const size = tokens.typography.body.size * u;

    if (text_rect.w <= 0) return;
    // Blinking affects only the caret, never the scroll offset of a long value.
    const before = text[0..@min(caret, text.len)];
    const caret_width = if (state.focused) draw.measure(r, before, .{ .size = size, .bold = false, .family = .ui }) else 0;
    const overflow = @max(caret_width - text_rect.w + px(2, u), 0);
    draw.pushClip(r, text_rect);
    defer draw.popClip(r);
    if (text.len == 0) {
        label(r, th, text_rect, placeholder, tokens.typography.body, theme_mod.color(p.text_tertiary), u, .left);
    } else {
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
    }
    if (state.caret_visible) {
        const caret_x = text_rect.x - overflow + caret_width;
        draw.fillRect(
            r,
            .{ .x = caret_x, .y = rect.y + px(7, u), .w = px(1, u), .h = rect.h - px(14, u) },
            theme_mod.color(p.text_primary),
        );
    }
}

// ------------------------------------------------------------ navigation item

pub const NavState = struct {
    selected: bool = false,
    hovered: bool = false,
    pressed: bool = false,
    placement: enum { left, top } = .left,
    icon_spin: f32 = 0,
    focused: bool = false,
};

/// NavigationViewItemPresenter. The rail owns the shared moving indicator.
pub fn navItem(r: *draw.Renderer, th: *const Theme, rect: Rect, icon: []const u8, text: []const u8, state: NavState, u: f32) void {
    const p = &th.palette;
    const radius = tokens.radii.control * u;
    const top = state.placement == .top;
    if (!(top and state.selected) and (state.selected or state.hovered or state.pressed)) {
        const tertiary = if (state.selected) state.hovered and !state.pressed else state.pressed;
        draw.fillRound(r, rect, radius, theme_mod.color(if (tertiary) p.subtle_pressed else p.subtle_hover));
    }
    const foreground = theme_mod.color(if (state.pressed) p.text_secondary else p.text_primary);
    if (icon.len != 0) {
        const center = if (text.len == 0) rect.w * 0.5 else 20 * u;
        const icon_rect = Rect{ .x = rect.x + center - 8 * u, .y = rect.y, .w = 16 * u, .h = rect.h };
        if (@abs(state.icon_spin) > 0.001) {
            draw.rotateAround(r, rect.x + center, rect.y + rect.h * 0.5, 360 * state.icon_spin);
            defer draw.resetTransform(r);
            glyph(r, icon_rect, icon, 16 * u, foreground);
        } else glyph(r, icon_rect, icon, 16 * u, foreground);
    }
    if (text.len != 0) {
        const leading: f32 = if (icon.len == 0) 12 else if (top) 36 else 44;
        const offset = leading * u;
        const w = rect.w - offset - (if (top) @as(f32, 12) else 8) * u;
        if (w > 0) label(r, th, .{ .x = rect.x + offset, .y = rect.y, .w = w, .h = rect.h }, text, tokens.typography.body, foreground, u, .left);
    }
    if (state.focused) focusRing(r, th, rect, radius);
}

/// The hamburger (and any other icon-only flat button in the top bar): a
/// 40x40 square whose fill lights up on hover, like WinUI's pane toggle.
/// Hover/pressed rounded background shared by the icon-only top-bar buttons.
pub fn buttonIconBackground(r: *draw.Renderer, th: *const Theme, rect: Rect, state: NavState, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);
    if (state.pressed) {
        draw.fillRound(r, rect, radius, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered and !state.selected) {
        draw.fillRound(r, rect, radius, theme_mod.color(p.subtle_hover));
    }
}

pub fn buttonIcon(r: *draw.Renderer, th: *const Theme, rect: Rect, codepoint: []const u8, state: NavState, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);
    if (state.pressed) {
        draw.fillRound(r, rect, radius, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered and !state.selected) {
        draw.fillRound(r, rect, radius, theme_mod.color(p.subtle_hover));
    }
    // Pressed icons dim to half opacity, like WinUI's pressed icon state.
    var icon_color = theme_mod.color(p.text_primary);
    if (state.pressed) icon_color = icon_color.withAlpha(icon_color.a * 0.5);
    glyph(r, rect, codepoint, 14 * u, icon_color);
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
    r: *draw.Renderer,
    th: *const Theme,
    rect: Rect,
    codepoint: []const u8,
    state: CaptionState,
    danger: bool,
    u: f32,
) void {
    const p = &th.palette;
    if (danger and state.hovered) {
        draw.fillRect(r, rect, Color.hex(0xC42B1C));
    } else if (danger and state.pressed) {
        draw.fillRect(r, rect, Color.hex(0xC42B1C).withAlpha(0.7));
    } else if (state.pressed) {
        draw.fillRect(r, rect, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered) {
        draw.fillRect(r, rect, theme_mod.color(p.subtle_hover));
    }

    var glyph_color = if (danger and (state.hovered or state.pressed))
        Color.hex(0xFFFFFF)
    else
        theme_mod.color(p.text_primary);
    // Pressed caption glyphs dim to half opacity.
    if (state.pressed) glyph_color = glyph_color.withAlpha(glyph_color.a * 0.5);
    glyph(r, rect, codepoint, 10 * u, glyph_color);
}

// --------------------------------------------------------------- progress bar

pub fn progressBar(r: *draw.Renderer, th: *const Theme, rect: Rect, fraction: f32, u: f32) void {
    const p = &th.palette;
    const ratio = std.math.clamp(fraction, 0.0, 1.0);
    const radius = rect.h * 0.5;

    draw.fillRound(r, rect, radius, theme_mod.color(p.control_fill_pressed));
    if (ratio > 0) {
        draw.fillRound(
            r,
            .{ .x = rect.x, .y = rect.y, .w = @max(rect.w * ratio, px(2, u)), .h = rect.h },
            radius,
            theme_mod.color(p.accent_fill),
        );
    }
}

// -------------------------------------------------------------- toggle switch

/// ToggleSwitch: 40x20 DIP track, 12 DIP knob. WinUI jumps the knob to the
/// other side with a zero-duration animation and only animates its size:
/// 12 -> 14 DIP on hover and 17x14 while pressed, both over 83ms (`expand`).
pub fn toggleSwitch(r: *draw.Renderer, th: *const Theme, rect: Rect, on: bool, state: Interact, expand: f32, u: f32) void {
    const p = &th.palette;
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

    draw.fillRound(r, track, radius, theme_mod.color(track_color));
    if (!on) draw.strokeRound(r, track, radius, theme_mod.color(p.control_stroke), 1);

    const knob_color = if (state.disabled)
        theme_mod.color(p.text_disabled)
    else if (on)
        (if (th.isDark()) Color.hex(0x000000) else Color.hex(0xFFFFFF))
    else
        theme_mod.color(p.text_secondary);

    const rest = px(12, u);
    const e = std.math.clamp(expand, 0.0, 1.0);
    const knob_w = if (state.pressed) anim.lerp(rest, px(17, u), e) else anim.lerp(rest, px(14, u), e);
    const knob_h = if (state.pressed) anim.lerp(rest, px(14, u), e) else knob_w;
    const off_x = track.x + px(3, u);
    const on_x = track.right() - knob_w - px(3, u);
    const knob_x = if (on) on_x else off_x;
    draw.fillRound(
        r,
        .{ .x = knob_x, .y = track.y + (track.h - knob_h) * 0.5, .w = knob_w, .h = knob_h },
        @min(knob_w, knob_h) * 0.5,
        knob_color,
    );

    if (state.focused) focusRing(r, th, track, radius);
}

// ------------------------------------------------------ check box / radio dot

pub const CheckState = struct {
    hovered: bool = false,
    pressed: bool = false,
    disabled: bool = false,
};

/// Shared state colours of the CheckBox and RadioButton boxes: both are
/// 20x20 accent-filled when checked, near-transparent when not.
fn boxState(
    p: *const tokens.Palette,
    checked: bool,
    state: CheckState,
) struct { fill: tokens.Rgba, stroke: tokens.Rgba, glyph: tokens.Rgba } {
    if (state.disabled) {
        if (checked) {
            return .{
                .fill = p.accent_fill_disabled,
                .stroke = p.accent_fill_disabled,
                .glyph = p.text_on_accent_disabled,
            };
        }
        return .{
            .fill = p.control_alt_fill_disabled,
            .stroke = p.control_strong_stroke_disabled,
            .glyph = p.control_alt_fill_disabled,
        };
    }
    if (checked) {
        // AccentFillColorDefault, Secondary (0.9), Tertiary (0.8) for the
        // three rest states; the glyph dims while pressing.
        const fill = if (state.pressed)
            p.accent_fill.withAlpha(0xCC)
        else if (state.hovered)
            p.accent_fill.withAlpha(0xE6)
        else
            p.accent_fill;
        return .{
            .fill = fill,
            .stroke = fill,
            .glyph = if (state.pressed) p.text_on_accent_secondary else p.text_on_accent,
        };
    }
    // Unchecked: ControlAltFillColorSecondary/Tertiary/Quarternary.
    const fill = if (state.pressed)
        p.control_alt_fill_quarternary
    else if (state.hovered)
        p.control_alt_fill_tertiary
    else
        p.control_alt_fill_secondary;
    const stroke = if (state.pressed) p.control_strong_stroke_disabled else p.control_strong_stroke;
    return .{ .fill = fill, .stroke = stroke, .glyph = p.text_on_accent };
}

/// CheckBox box visual: a 20x20 rounded square vertically centred in `rect`.
/// The caller paints the label next to it and owns the hit rectangle.
pub fn checkbox(r: *draw.Renderer, th: *const Theme, rect: Rect, checked: bool, state: CheckState, u: f32) void {
    const p = &th.palette;
    const side = px(20, u);
    const box = Rect{
        .x = rect.x,
        .y = rect.y + (rect.h - side) * 0.5,
        .w = side,
        .h = side,
    };
    const s = boxState(p, checked, state);

    draw.fillRound(r, box, px(tokens.radii.control, u), theme_mod.color(s.fill));
    draw.strokeRound(r, box, px(tokens.radii.control, u), theme_mod.color(s.stroke), 1);
    if (checked) glyph(r, box, "\u{e73e}", px(12, u), theme_mod.color(s.glyph));
}

/// RadioButton visual: a 20x20 circle with a scaling inner dot. The dot grows
/// on hover and shrinks while pressed, like the WinUI animated glyph.
pub fn radio(r: *draw.Renderer, th: *const Theme, rect: Rect, selected: bool, state: CheckState, u: f32) void {
    const p = &th.palette;
    const side = px(20, u);
    const box = Rect{
        .x = rect.x,
        .y = rect.y + (rect.h - side) * 0.5,
        .w = side,
        .h = side,
    };
    const s = boxState(p, selected, state);

    draw.fillRound(r, box, side * 0.5, theme_mod.color(s.fill));
    draw.strokeRound(r, box, side * 0.5, theme_mod.color(s.stroke), 1);

    if (selected and !state.disabled) {
        const dot_d = px(if (state.pressed) 10 else if (state.hovered) 14 else 12, u);
        const dot = Rect{
            .x = box.x + (side - dot_d) * 0.5,
            .y = box.y + (side - dot_d) * 0.5,
            .w = dot_d,
            .h = dot_d,
        };
        draw.fillRound(r, dot, dot_d * 0.5, theme_mod.color(if (state.pressed) p.text_on_accent_secondary else p.text_on_accent));
    }
}

// -------------------------------------------------------------------- combo box

/// Closed ComboBox visual: a standard-height field with the selected text and
/// a chevron at the right. (The popup flyout is painted by the shell with
/// `card` + `flyout_stroke`; this paints only the control itself.)
/// `chev_p` (0..1) is the flyout's open progress: the chevron flips 180° with
/// it, and a pressed control dims its glyphs, like WinUI's pressed states.
pub fn comboBox(r: *draw.Renderer, th: *const Theme, rect: Rect, text: []const u8, placeholder: []const u8, state: TextBoxState, chev_p: f32, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    const fill = if (state.disabled)
        p.control_fill_disabled
    else if (state.pressed)
        p.control_fill_pressed
    else if (state.hovered)
        p.control_fill_hover
    else
        p.control_fill;
    draw.fillRound(r, rect, radius, theme_mod.color(fill));
    // ControlElevationBorderBrush: the same raised rim as standard buttons.
    draw.strokeVerticalGradient(r, rect, radius, theme_mod.color(p.card_stroke_top), theme_mod.color(p.card_stroke_bottom), 1);
    if (state.focused) focusRing(r, th, rect, radius);

    // Drop-down glyph: ComboBoxDropDownGlyphForeground (TextFillColorSecondary).
    // WinUI flips it 180° while the flyout opens; a pressed control dims it.
    const glyph_rect = Rect{ .x = rect.right() - px(30, u), .y = rect.y, .w = px(20, u), .h = rect.h };
    var chev_color = theme_mod.color(if (state.disabled) p.text_disabled else p.text_secondary);
    if (state.pressed) chev_color = chev_color.withAlpha(chev_color.a * 0.5);
    if (chev_p > 0.001) {
        draw.rotateAround(r, glyph_rect.x + glyph_rect.w * 0.5, glyph_rect.y + glyph_rect.h * 0.5, 180.0 * chev_p);
        glyph(r, glyph_rect, "\u{e70d}", px(12, u), chev_color);
        draw.resetTransform(r);
    } else {
        glyph(r, glyph_rect, "\u{e70d}", px(12, u), chev_color);
    }

    var text_color = theme_mod.color(if (state.disabled) p.text_disabled else p.text_primary);
    if (state.pressed) text_color = text_color.withAlpha(text_color.a * 0.5);
    const text_rect = Rect{
        .x = rect.x + px(12, u),
        .y = rect.y,
        .w = rect.w - px(44, u),
        .h = rect.h,
    };
    if (text.len == 0) {
        label(r, th, text_rect, placeholder, tokens.typography.body, theme_mod.color(p.text_tertiary), u, .left);
    } else {
        label(r, th, text_rect, text, tokens.typography.body, text_color, u, .left);
    }
}

// ---------------------------------------------------------------------- slider

/// Slider visual: a 4px track, the accent value portion and an 18px round
/// thumb at the value position. The caller owns the drag hit-test.
pub fn slider(r: *draw.Renderer, th: *const Theme, rect: Rect, fraction: f32, state: CheckState, u: f32) void {
    const p = &th.palette;
    const ratio = std.math.clamp(fraction, 0.0, 1.0);

    const track_h = px(4, u);
    const track = Rect{
        .x = rect.x,
        .y = rect.y + rect.h * 0.5 - track_h * 0.5,
        .w = rect.w,
        .h = track_h,
    };
    const fill = if (state.disabled) p.control_strong_fill_disabled else p.control_strong_fill;
    draw.fillRound(r, track, track_h * 0.5, theme_mod.color(fill));

    const value_fill = if (state.disabled)
        p.accent_fill_disabled
    else if (state.pressed)
        p.accent_fill.withAlpha(0xCC)
    else if (state.hovered)
        p.accent_fill.withAlpha(0xE6)
    else
        p.accent_fill;
    if (ratio > 0) {
        draw.fillRound(r, .{ .x = track.x, .y = track.y, .w = @max(track.w * ratio, track_h), .h = track_h }, track_h * 0.5, theme_mod.color(value_fill));
    }

    // 18px thumb riding the value position.
    const thumb_d = px(18, u);
    const thumb = Rect{
        .x = track.x + track.w * ratio - thumb_d * 0.5,
        .y = rect.y + rect.h * 0.5 - thumb_d * 0.5,
        .w = thumb_d,
        .h = thumb_d,
    };
    draw.fillRound(r, thumb, thumb_d * 0.5, theme_mod.color(value_fill));
    draw.strokeRound(r, thumb, thumb_d * 0.5, theme_mod.color(p.control_stroke), 1);
}

// --------------------------------------------------------------- progress ring

/// ProgressRing visual: an accent arc sweeping `fraction` of the circle. The
/// background track stays transparent, as in WinUI.
pub fn progressRing(r: *draw.Renderer, th: *const Theme, rect: Rect, fraction: f32, u: f32) void {
    const p = &th.palette;
    const side = @min(rect.w, rect.h);
    const stroke_w = px(4, u);
    const box = Rect{ .x = rect.x, .y = rect.y, .w = side, .h = side };
    const cx = box.x + side * 0.5;
    const cy = box.y + side * 0.5;
    const radius = side * 0.5 - stroke_w * 0.5;

    // Thin overlapping segments stand in for a path-geometry arc; the 10%
    // overlap keeps the joints from showing as gaps.
    const steps = 48;
    const sweep = std.math.clamp(fraction, 0.0, 1.0) * 2.0 * std.math.pi - std.math.pi * 0.5;
    const start = -std.math.pi * 0.5;
    const color_value = theme_mod.color(p.accent_fill);
    if (sweep <= start) return;
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        const t0 = start + (sweep - start) * (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps)));
        const t1 = start + (sweep - start) * (@as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(steps)));
        const overlap = (t1 - t0) * 0.10;
        draw.line(
            r,
            .{ .x = cx + std.math.cos(t0) * radius, .y = cy + std.math.sin(t0) * radius },
            .{ .x = cx + std.math.cos(t1 + overlap) * radius, .y = cy + std.math.sin(t1 + overlap) * radius },
            color_value,
            stroke_w,
        );
    }
}

// ---------------------------------------------------------------------- badge

pub const BadgeKind = enum { neutral, success, caution, critical, attention };

/// Badge visual: a small rounded rectangle with a semantic tinted fill and
/// matching text. Height comes from the caller (~24u); radius 3.
pub fn badge(r: *draw.Renderer, th: *const Theme, rect: Rect, text: []const u8, kind: BadgeKind, u: f32) void {
    const p = &th.palette;
    const kind_color = switch (kind) {
        .neutral => p.text_secondary,
        .success => p.success,
        .caution => p.caution,
        .critical => p.critical,
        .attention => p.attention,
    };
    // SystemFillColorAttentionBackground: the semantic colour washed out.
    draw.fillRound(r, rect, px(3, u), theme_mod.color(kind_color.withAlpha(if (th.isDark()) 0x08 else 0x29)));

    var text_rect = rect;
    text_rect.x += px(8, u);
    text_rect.w -= px(16, u);
    label(r, th, text_rect, text, tokens.typography.caption, theme_mod.color(kind_color), u, .center);
}

// ----------------------------------------------------------- number box spins

/// The two spin buttons of a NumberBox, drawn attached to the field's right
/// edge (SubtleFillColorSecondary on hover, Tertiary while pressed).
pub fn spinButton(r: *draw.Renderer, th: *const Theme, rect: Rect, codepoint: []const u8, state: CheckState, u: f32) void {
    const p = &th.palette;
    if (state.pressed) {
        draw.fillRect(r, rect, theme_mod.color(p.subtle_pressed));
    } else if (state.hovered) {
        draw.fillRect(r, rect, theme_mod.color(p.subtle_hover));
    }
    glyph(r, rect, codepoint, px(10, u), theme_mod.color(if (state.disabled) p.text_disabled else p.text_secondary));
}

// -------------------------------------------------------------------- info bar

pub const InfoKind = enum { info, success, warning, failure };

pub fn infoBar(r: *draw.Renderer, th: *const Theme, rect: Rect, kind: InfoKind, text: []const u8, u: f32) void {
    const p = &th.palette;
    const radius = px(tokens.radii.control, u);

    const kind_color = switch (kind) {
        .info => p.attention,
        .success => p.success,
        .warning => p.caution,
        .failure => p.critical,
    };

    draw.fillRound(r, rect, radius, theme_mod.color(kind_color.withAlpha(if (th.isDark()) 0x1A else 0x14)));
    draw.strokeRound(r, rect, radius, theme_mod.color(kind_color.withAlpha(0x40)), 1);

    // 3px severity stripe on the leading edge.
    draw.fillRound(
        r,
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

pub fn listRow(r: *draw.Renderer, th: *const Theme, rect: Rect, state: NavState, u: f32) void {
    const p = &th.palette;
    if (!(state.selected or state.hovered or state.pressed)) return;
    const fill = if (state.pressed)
        p.subtle_pressed
    else if (state.selected)
        p.subtle_selected
    else
        p.subtle_hover;
    draw.fillRound(r, rect, px(tokens.radii.control, u), theme_mod.color(fill));
}

// ------------------------------------------------------------------ scrollbar

/// Draw the thumb computed by frame.scrollBar, which also supplies the pointer target.
pub fn scrollbar(r: *draw.Renderer, th: *const Theme, bar: frame.Bar) void {
    const color = theme_mod.color(th.palette.text_tertiary);
    draw.fillRound(r, bar.thumb, bar.thumb.w * 0.5, color.withAlpha(color.a * bar.opacity));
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
/// slice of `buf` (or `text` itself when it already fits). Width is measured in physical pixels.
/// Like `elide`, but keeps the tail of the text. Windows paths share a long
/// uninteresting prefix (`C:\Users\<name>\AppData\Roaming\...`), so the part
/// that identifies the file has to survive the truncation.
pub fn elideLeft(
    r: *draw.Renderer,
    text: []const u8,
    max_width: f32,
    size: f32,
    family: draw.Family,
    buf: []u8,
) []const u8 {
    if (text.len == 0) return text;
    const style: draw.FontStyle = .{ .size = size, .bold = false, .family = family };
    if (draw.measure(r, text, style) <= max_width) return text;

    const ellipsis = "\u{2026}";
    if (buf.len < ellipsis.len) return buf[0..0];
    const ellipsis_width = draw.measure(r, ellipsis, style);
    const points = codePointCount(text);

    var low: usize = 0;
    var high: usize = points;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        const start = byteOffsetAtCodePoint(text, points - mid);
        if (draw.measure(r, text[start..], style) + ellipsis_width <= max_width) {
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
    r: *draw.Renderer,
    text: []const u8,
    max_width: f32,
    size: f32,
    family: draw.Family,
    buf: []u8,
) []const u8 {
    if (text.len == 0) return text;
    const style: draw.FontStyle = .{ .size = size, .bold = false, .family = family };
    if (draw.measure(r, text, style) <= max_width) return text;

    const ellipsis = "\u{2026}";
    if (buf.len < ellipsis.len) return buf[0..0];
    const ellipsis_width = draw.measure(r, ellipsis, style);
    const points = codePointCount(text);

    var low: usize = 0;
    var high: usize = points;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        const end = byteOffsetAtCodePoint(text, mid);
        if (draw.measure(r, text[0..end], style) + ellipsis_width <= max_width) {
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

/// Label widths are shared by a group of form rows, including all translated labels.
pub fn labelColumn(r: *draw.Renderer, labels: []const []const u8, u: f32) f32 {
    var width: f32 = 0;
    for (labels) |text| width = @max(width, draw.measure(r, text, .{ .size = tokens.typography.body.size * u, .bold = false, .family = .ui }));
    return @ceil(width + 12 * u);
}

pub const RadioChoice = struct {
    label: []const u8,
    selected: bool,
    state: CheckState = .{},
    rect: Rect = undefined,
};

/// Sizes controls to their actual labels instead of splitting a row into equal widths.
/// `rect` on each choice is written for the host's input map.
pub fn radioRow(r: *draw.Renderer, th: *const Theme, row: Rect, choices: []RadioChoice, u: f32) void {
    if (choices.len == 0) return;
    const count: f32 = @floatFromInt(choices.len);
    const pad = 24 * u;
    var ideal: f32 = 0;
    for (choices) |*choice| {
        const width = draw.measure(r, choice.label, .{ .size = tokens.typography.body.size * u, .bold = false, .family = .ui });
        choice.rect = .{ .x = 0, .y = row.y, .w = pad + @ceil(width) + 1, .h = row.h };
        ideal += choice.rect.w;
    }
    const spacing = std.math.clamp((row.w - ideal) / @max(1, count - 1), 0, 24 * u);
    const shrink = @min(1, @max(0, row.w) / ideal);
    var x = row.x;
    for (choices) |*choice| {
        choice.rect.x = x;
        choice.rect.w *= shrink;
        radio(r, th, choice.rect, choice.selected, choice.state, u);
        const text_box = Rect{ .x = x + pad, .y = row.y, .w = @max(0, choice.rect.w - pad), .h = row.h };
        const tint = if (choice.selected) th.palette.text_primary else th.palette.text_secondary;
        label(r, th, text_box, choice.label, tokens.typography.body, theme_mod.color(tint), u, .left);
        x = choice.rect.right() + spacing;
    }
}
