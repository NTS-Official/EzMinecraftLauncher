//! Portable title-bar layout and painting. Dimensions in `View` are physical
//! pixels, except `scale`, which converts device-independent pixels to pixels.
const std = @import("std");
const draw = @import("win32").renderer;
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");

pub const Button = enum { back, hamburger, minimize, maximize, close };
pub const height: f32 = 48;

pub const State = struct {
    phase: enum { idle, pressing, releasing, held } = .idle,
    start_ms: i64 = 0,
    from: f32 = anim.icon.hamburger.rest_length,
    motion: anim.Mode = .full,
};

pub const View = struct {
    width: f32,
    scale: f32,
    title: []const u8,
    logo: ?*const [64 * 64 * 4]u8 = null,
    back: bool,
    hamburger: bool,
    active: bool,
    maximized: bool,
    hot: ?Button = null,
    pressed: ?Button = null,
    now_ms: i64,
    motion: anim.Mode,
};

pub const Target = struct { button: Button, rect: draw.Rect };
pub const Layout = struct {
    targets: [5]Target = undefined,
    count: usize = 0,
    logo: ?draw.Rect = null,
    title: draw.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

/// Returns physical-pixel rectangles. Caption buttons take priority on narrow
/// windows; the remaining navigation targets are clipped to available space.
pub fn layout(view: View) Layout {
    const u = @max(0, view.scale);
    const width = @max(0, view.width);
    const h = height * u;
    const cap_w = @min(46 * u, width / 3);
    const cap_x = width - 3 * cap_w;
    var result: Layout = .{};
    var x = @min(2 * u, cap_x);
    const buttons = [_]struct { button: Button, visible: bool }{
        .{ .button = .back, .visible = view.back },
        .{ .button = .hamburger, .visible = view.hamburger },
    };
    for (buttons) |button| {
        if (!button.visible) continue;
        const rect_x = @min(x + 2 * u, cap_x);
        const rect_w = @min(40 * u, cap_x - rect_x);
        if (rect_w > 0 and h > 0) {
            result.targets[result.count] = .{ .button = button.button, .rect = .{ .x = rect_x, .y = 4 * u, .w = rect_w, .h = 40 * u } };
            result.count += 1;
        }
        x = @min(x + 44 * u, cap_x);
    }
    x = @min(x + (if (view.back or view.hamburger) @as(f32, 2) else 14) * u, cap_x);
    if (view.logo != null and cap_x - x >= 16 * u and u > 0) {
        result.logo = .{ .x = x, .y = (h - 16 * u) / 2, .w = 16 * u, .h = 16 * u };
        x = @min(x + 32 * u, cap_x);
    }
    result.title = .{ .x = x, .y = 0, .w = @max(0, cap_x - x), .h = h };
    for ([_]Button{ .minimize, .maximize, .close }, 0..) |button, i| {
        if (cap_w <= 0 or h <= 0) continue;
        result.targets[result.count] = .{ .button = button, .rect = .{ .x = cap_x + @as(f32, @floatFromInt(i)) * cap_w, .y = 0, .w = cap_w, .h = h } };
        result.count += 1;
    }
    return result;
}

fn burgerLength(state: *const State, now_ms: i64) f32 {
    const spec = anim.icon.hamburger;
    const elapsed = now_ms -| state.start_ms;
    return switch (state.phase) {
        .idle => spec.rest_length,
        .held => spec.pressed_length,
        .pressing => anim.curved(state.from, spec.pressed_length, elapsed, spec.press_ms, anim.curve.hamburger_press),
        .releasing => spec.releaseLength(state.from, elapsed),
    };
}

/// True only while the current transition needs further frames.
pub fn animating(state: *const State, now_ms: i64) bool {
    if (state.motion == .reduced) return false;
    const elapsed = now_ms -| state.start_ms;
    return switch (state.phase) {
        .pressing => elapsed < anim.icon.hamburger.press_ms,
        .releasing => elapsed < anim.icon.hamburger.release_ms,
        .idle, .held => false,
    };
}

/// Updates animation state and paints the bar; returned rectangles drive input.
pub fn paint(r: *draw.Renderer, th: *const theme.Theme, state: *State, view: View) Layout {
    const pressed = view.hamburger and view.pressed == .hamburger;
    if (view.motion == .reduced) {
        state.phase = if (pressed) .held else .idle;
    } else {
        const was_pressed = state.phase == .pressing or state.phase == .held;
        if (pressed != was_pressed) {
            state.from = burgerLength(state, view.now_ms);
            state.start_ms = view.now_ms;
            state.phase = if (pressed) .pressing else .releasing;
        } else if (!animating(state, view.now_ms)) {
            state.phase = if (pressed) .held else .idle;
        }
    }
    state.motion = view.motion;
    const result = layout(view);
    const u = @max(0, view.scale);
    const p = &th.palette;
    if (!view.maximized) {
        const edge = theme.color(p.divider);
        draw.fillRect(r, .{ .x = 0, .y = 0, .w = @max(0, view.width), .h = 1 }, if (view.active) edge else edge.withAlpha(edge.a * 0.4));
    }
    for (result.targets[0..result.count]) |target| {
        const hovered = view.hot == target.button;
        const down = view.pressed == target.button;
        switch (target.button) {
            .back => {
                draw.pushClip(r, target.rect);
                widgets.buttonIconBackground(r, th, target.rect, .{ .hovered = hovered, .pressed = down }, u);
                widgets.glyph(r, target.rect, "\u{e72b}", 16 * u, theme.color(if (view.active) p.text_primary else p.text_tertiary));
                draw.popClip(r);
            },
            .hamburger => {
                widgets.buttonIconBackground(r, th, target.rect, .{ .hovered = hovered, .pressed = down }, u);
                const length = burgerLength(state, view.now_ms) * u;
                const bar_h = @max(u, 1);
                const cx = target.rect.x + target.rect.w * 0.5;
                const top = target.rect.y + (target.rect.h - 16 * u) * 0.5;
                const color = theme.color(if (view.active) p.text_primary else p.text_tertiary);
                draw.pushClip(r, target.rect);
                for ([_]f32{ 2, 7, 12 }) |row| {
                    draw.fillRound(r, .{ .x = cx - length * 0.5, .y = top + row * u - bar_h * 0.5, .w = length, .h = bar_h }, bar_h * 0.5, if (down) color.withAlpha(color.a * 0.5) else color);
                }
                draw.popClip(r);
            },
            .minimize, .maximize, .close => {
                const glyph: []const u8 = switch (target.button) {
                    .minimize => "\u{e921}",
                    .maximize => if (view.maximized) "\u{e923}" else "\u{e922}",
                    .close => "\u{e8bb}",
                    .back, .hamburger => unreachable,
                };
                draw.pushClip(r, target.rect);
                widgets.captionButton(r, th, target.rect, glyph, .{ .hovered = hovered, .pressed = down }, target.button == .close, u);
                draw.popClip(r);
            },
        }
    }
    if (result.logo) |rect| if (view.logo) |pixels| draw.drawLogo(r, rect, 0, pixels);
    if (result.title.w > 0) {
        draw.pushClip(r, result.title);
        widgets.label(r, th, result.title, view.title, tokens.typography.caption, theme.color(if (view.active) p.text_primary else p.text_tertiary), u, .left);
        draw.popClip(r);
    }
    return result;
}

test "optional buttons leave no gap" {
    const base: View = .{ .width = 600, .scale = 1, .title = "", .back = false, .hamburger = false, .active = true, .maximized = false, .now_ms = 0, .motion = .full };
    var view = base;
    const empty = layout(view);
    view.back = true;
    const back = layout(view);
    view.back = false;
    view.hamburger = true;
    const burger = layout(view);
    view.back = true;
    const both = layout(view);
    try std.testing.expectEqual(@as(usize, 3), empty.count);
    try std.testing.expectEqual(@as(f32, 16), empty.title.x);
    try std.testing.expectEqual(@as(f32, 48), back.title.x);
    try std.testing.expectEqual(back.title.x, burger.title.x);
    try std.testing.expectEqual(back.title.x + 44, both.title.x);
}

test "narrow layouts keep targets and title within the window" {
    var view: View = .{ .width = 0, .scale = 1.5, .title = "long title", .back = true, .hamburger = true, .active = true, .maximized = false, .now_ms = 0, .motion = .full };
    for ([_]f32{ 0, 1, 30, 100, 207, 300, 600 }) |width| {
        view.width = width;
        const result = layout(view);
        try std.testing.expect(result.title.x >= 0 and result.title.right() <= width);
        for (result.targets[0..result.count]) |target| {
            try std.testing.expect(target.rect.x >= 0 and target.rect.right() <= width + 0.001);
            if (target.button == .back or target.button == .hamburger) try std.testing.expect(target.rect.right() <= width - @min(46 * view.scale * 3, width) + 0.001);
        }
    }
}
