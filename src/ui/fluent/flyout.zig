//! Anchored list flyout. The host supplies text for visible rows only.
const std = @import("std");
const draw = @import("win32").renderer;
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const Rect = draw.Rect;

pub const View = struct {
    bounds: Rect,
    anchor: Rect,
    scale: f32,
    count: usize,
    first: usize = 0,
    reveal: ?usize = null,
    progress: f32 = 1,
};
pub const Layout = struct {
    rect: Rect,
    scale: f32,
    first: usize,
    end: usize,
};
pub const Option = struct {
    label: []const u8,
    selected: bool = false,
    hovered: bool = false,
    focused: bool = false,
    icon: []const u8 = "",
};

/// Keeps the selected row in view and the list inside the current window when space is limited.
pub fn arrange(view: View) ?Layout {
    const u = view.scale;
    const bounds = view.bounds.inset(8 * u);
    const row_h = tokens.sizes.control_height * u;
    const padding = 16 * u;
    if (view.count == 0 or bounds.w <= 0 or u <= 0 or bounds.h < row_h + padding) return null;
    const anchor = view.anchor;
    const below = bounds.bottom() - anchor.bottom() - 4 * u;
    const above = anchor.y - bounds.y - 4 * u;
    const required = @as(f32, @floatFromInt(view.count)) * row_h + padding;
    const down = below >= required or below >= above;
    const space = std.math.clamp(@max(above, below), row_h + padding, bounds.h);
    const visible = @min(view.count, @max(1, @as(usize, @intFromFloat((space - padding) / row_h))));
    var first = @min(view.first, view.count - visible);
    if (view.reveal) |cursor| {
        const row = @min(cursor, view.count - 1);
        first = std.math.clamp(first, (row + 1) -| visible, row);
    }
    const h = @as(f32, @floatFromInt(visible)) * row_h + padding;
    const w = @min(bounds.w, @max(anchor.w, 128 * u));
    const y = if (down) anchor.bottom() + 4 * u else anchor.y - 4 * u - h;
    const slide = anim.popup.offset * u * (1 - std.math.clamp(view.progress, 0, 1));
    return .{ .first = first, .end = first + visible, .scale = u, .rect = .{
        .x = std.math.clamp(anchor.x, bounds.x, bounds.right() - w),
        .y = std.math.clamp(y + (if (down) slide else -slide), bounds.y, bounds.bottom() - h),
        .w = w,
        .h = h,
    } };
}

pub const Tip = struct {
    anchor: Rect,
    text: []const u8,
    side: enum { right, below },
};

/// Single-line ToolTip: 12 DIP Caption, one-DIP edge and 9,6,9,8 padding.
pub fn tipRect(tip: Tip, bounds: Rect, width: f32, u: f32) ?Rect {
    const area = bounds.inset(4 * u);
    const w = @min(320 * u, area.w, width + 20 * u);
    const h = (tokens.typography.caption.line_height + 16) * u;
    if (w <= 20 * u or h > area.h or tip.text.len == 0) return null;
    const a = tip.anchor;
    const right = tip.side == .right and a.right() + 8 * u + w <= area.right();
    const x = if (right) a.right() + 8 * u else a.x + (a.w - w) / 2;
    const y = if (right) a.y + (a.h - h) / 2 else if (a.bottom() + 8 * u + h <= area.bottom()) a.bottom() + 8 * u else a.y - 8 * u - h;
    return .{ .x = std.math.clamp(x, area.x, area.right() - w), .y = std.math.clamp(y, area.y, area.bottom() - h), .w = w, .h = h };
}

pub fn paintTip(r: *draw.Renderer, th: *const theme.Theme, tip: Tip, bounds: Rect, u: f32) void {
    const caption = tokens.typography.caption;
    const width = @ceil(draw.measure(r, tip.text, .{ .family = .ui, .size = caption.size * u, .bold = false }));
    const rect = tipRect(tip, bounds, width, u) orelse return;
    paintPopup(r, th, rect, u, tokens.radii.control * u);
    const line = Rect{ .x = rect.x + 10 * u, .y = rect.y + 7 * u, .w = rect.w - 20 * u, .h = caption.line_height * u };
    widgets.label(r, th, line, tip.text, caption, theme.color(th.palette.text_primary), u, .left);
}

pub fn paintSurface(r: *draw.Renderer, th: *const theme.Theme, layout: Layout) void {
    paintPopup(r, th, layout.rect, layout.scale, tokens.radii.overlay * layout.scale);
}

fn paintPopup(r: *draw.Renderer, th: *const theme.Theme, rect: Rect, u: f32, radius: f32) void {
    const p = &th.palette;
    var shadow = rect;
    shadow.y += 3 * u;
    const shadow_color = theme.color(p.shadow);
    for (1..7) |i| {
        const spread = @as(f32, @floatFromInt(i)) * u;
        draw.fillRound(r, shadow.inset(-spread), radius + spread, shadow_color.withAlpha(shadow_color.a / 6));
    }
    draw.fillRound(r, rect, radius, theme.color(p.flyout_background));
    draw.strokeRound(r, rect, radius, theme.color(p.flyout_stroke), 1);
}

/// Index is absolute, within layout.first..layout.end. Returns the row's input bounds.
pub fn paintOption(r: *draw.Renderer, th: *const theme.Theme, layout: Layout, index: usize, option: Option) Rect {
    const u = layout.scale;
    const p = &th.palette;
    const h = tokens.sizes.control_height * u;
    const y = layout.rect.y + 8 * u + @as(f32, @floatFromInt(index - layout.first)) * h;
    const row = Rect{ .x = layout.rect.x + 4 * u, .y = y, .w = layout.rect.w - 8 * u, .h = h };
    const radius = tokens.radii.control * u;
    if (option.hovered or option.selected) draw.fillRound(r, row, radius, theme.color(if (option.hovered) p.subtle_hover else p.subtle_selected));
    if (option.selected) {
        const bar = Rect{ .x = row.x + 4 * u, .y = y + (h - anim.indicator.height * u) / 2, .w = anim.indicator.width * u, .h = anim.indicator.height * u };
        draw.fillRound(r, bar, bar.w / 2, theme.color(p.accent_fill));
    }
    const foreground = theme.color(p.text_primary);
    var x = row.x + 16 * u;
    if (option.icon.len != 0) {
        widgets.glyph(r, .{ .x = x, .y = y, .w = 16 * u, .h = h }, option.icon, 16 * u, foreground);
        x += 28 * u;
    }
    widgets.label(r, th, .{ .x = x, .y = y, .w = @max(0, row.right() - x - 4 * u), .h = h }, option.label, tokens.typography.body, foreground, u, .left);
    if (option.focused) widgets.focusRing(r, th, row, radius);
    return row;
}

test "an overflowing menu opens above its anchor and reveals the last option" {
    const menu = arrange(.{ .bounds = .{ .x = 0, .y = 48, .w = 400, .h = 350 }, .anchor = .{ .x = 350, .y = 330, .w = 40, .h = 40 }, .scale = 1, .count = 40, .reveal = 39 }).?;
    try std.testing.expect(menu.first > 0 and menu.end == 40);
    try std.testing.expect(menu.rect.y >= 56 and menu.rect.bottom() < 330 and menu.rect.right() <= 392);
}

test "a tooltip at a bottom or right edge stays in the client area" {
    const bounds = Rect{ .x = 0, .y = 0, .w = 400, .h = 320 };
    const tip = Tip{ .anchor = .{ .x = 352, .y = 270, .w = 40, .h = 40 }, .text = "Settings", .side = .right };
    const rect = tipRect(tip, bounds, 44, 1).?;
    try std.testing.expect(rect.right() <= 396 and rect.bottom() < tip.anchor.y);
    try std.testing.expectEqual(@as(f32, 64), rect.w);
    try std.testing.expectEqual(@as(f32, 32), rect.h);
}

test "a sliding menu stays inside the available bounds" {
    const bounds: Rect = .{ .x = 0, .y = 48, .w = 400, .h = 350 };
    const menu = arrange(.{ .bounds = bounds, .anchor = .{ .x = 350, .y = 330, .w = 40, .h = 40 }, .scale = 1, .count = 40, .progress = 0 }).?;
    try std.testing.expect(menu.rect.y >= bounds.y + 8);
}
