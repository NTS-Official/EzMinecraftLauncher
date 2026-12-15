//! NavigationView. Items are in reading order, with any footer actions at the end.
//! Each frame writes visible hit rectangles back into the caller's item slice.
const std = @import("std");
const draw = @import("win32").renderer;
const anim = @import("anim.zig");
const frame = @import("frame.zig");
const flyout = @import("flyout.zig");
const tokens = @import("tokens.zig");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const Rect = draw.Rect;
const separator_gap: f32 = 8;

pub const Style = enum { left, top };
pub const Mode = enum { expanded, compact, minimal, top };
pub const Dimensions = struct {
    compact_at: f32 = 641,
    expanded_at: f32 = 1008,
    open_width: f32 = tokens.sizes.nav_rail_width,
};
pub const Item = struct {
    label: []const u8,
    icon: []const u8 = "",
    role: enum { primary, footer } = .primary,
    spin: f32 = 0,
    label_width: f32 = 0,
    rect: ?Rect = null,
    /// Adds a divider and space directly above this row in the left pane.
    separator_before: bool = false,
};
pub const State = struct {
    mode: ?Mode = null,
    expansion: anim.Tween = .{},
    selected: ?usize = null,
    previous: ?usize = null,
    changed_ms: i64 = 0,
};
pub const View = struct {
    bounds: Rect,
    scale: f32,
    style: Style,
    dimensions: Dimensions = .{},
    selected: ?usize = null,
    now_ms: i64,
    motion: anim.Mode = .full,
};
pub const Layout = struct {
    mode: Mode,
    scale: f32,
    pane: Rect,
    surface: frame.Surface,
    overlay: bool,
    show_labels: bool,
    more: ?Rect = null,
    overflow_count: usize = 0,
    footer_note: ?Rect = null,
};
pub const Visuals = struct {
    layout: Layout,
    items: []const Item,
    now_ms: i64,
    hovered: ?usize = null,
    pressed: ?usize = null,
    focused: ?usize = null,
    more: widgets.Interact = .{},
    footer_note: []const u8 = "",
};

pub fn displayMode(view: View) Mode {
    if (view.style == .top) return .top;
    const width = view.bounds.w / view.scale;
    if (width >= view.dimensions.expanded_at) return .expanded;
    return if (width < view.dimensions.compact_at) .minimal else .compact;
}

pub fn isOverlayOpen(state: *const State) bool {
    return (state.mode == .compact or state.mode == .minimal) and state.expansion.to == 1;
}

/// Reverses from the current pane position, never the previous endpoint.
pub fn toggle(state: *State, now: i64, motion: anim.Mode) void {
    if (state.mode == .top or state.mode == null) return;
    const opening = state.expansion.to == 0;
    const target: f32 = if (opening) 1 else 0;
    if (motion == .reduced) return state.expansion.set(target);
    const track = if (opening) anim.pane.open else anim.pane.close;
    state.expansion.begin(now, state.expansion.value(now), target, track.duration_ms, anim.curve.split_view_pane);
}

pub fn animating(state: *const State, now: i64) bool {
    return !state.expansion.settled(now) or (state.previous != null and now - state.changed_ms < anim.indicator.duration_ms);
}

/// Only horizontal items need measured text. Call after changing the scale, font or labels.
pub fn measure(r: *draw.Renderer, items: []Item, scale: f32) void {
    for (items) |*item| {
        item.label_width = @ceil(draw.measure(r, item.label, .{ .size = tokens.typography.body.size * scale, .bold = false, .family = .ui }));
    }
}

/// Updates adaptive pane and selection state, then lays out all items in physical pixels.
/// A null item rectangle denotes an overflow entry. Only the index is retained across frames.
pub fn arrange(state: *State, view: View, items: []Item) Layout {
    const mode = displayMode(view);
    const u = view.scale;
    const bounds = view.bounds;
    const changed_mode = state.mode != mode;
    if (changed_mode) {
        state.mode = mode;
        state.expansion.set(if (mode == .expanded) 1 else 0);
    }
    if (state.selected != view.selected) {
        state.previous = state.selected;
        state.selected = view.selected;
        state.changed_ms = view.now_ms;
    }
    if (view.motion == .reduced) state.expansion.set(state.expansion.to);
    if (changed_mode or view.motion == .reduced or view.now_ms - state.changed_ms >= anim.indicator.duration_ms) state.previous = null;
    const progress = state.expansion.value(view.now_ms);
    const top = mode == .top;
    const compact: f32 = if (mode == .minimal or top) 0 else tokens.sizes.nav_rail_collapsed_width * u;
    const pane_width = @min(bounds.w, @round(anim.lerp(compact, view.dimensions.open_width * u, progress)));
    const left = if (mode == .expanded) pane_width else @min(bounds.w, compact);
    const above = if (top) @min(bounds.h, @round(48 * u)) else 0;
    const pane = Rect{ .x = bounds.x, .y = bounds.y, .w = if (top) bounds.w else pane_width, .h = if (top) above else bounds.h };
    const content = Rect{ .x = bounds.x + left, .y = bounds.y + above, .w = bounds.w - left, .h = bounds.h - above };
    var layout: Layout = .{
        .mode = mode,
        .scale = u,
        .pane = pane,
        .overlay = !top and pane_width > left,
        .show_labels = top or progress > 0,
        .surface = frame.surface(content, if (left > 0) .top_left else .top, u),
    };
    for (items) |*item| item.rect = null;
    if (pane.w <= 0 or pane.h <= 0 or items.len == 0) return layout;
    var primary_count = items.len;
    while (primary_count > 0 and items[primary_count - 1].role == .footer) primary_count -= 1;
    const primary = items[0..primary_count];
    const has_footer = primary_count < items.len;
    const pitch = (tokens.sizes.nav_item_height + 4) * u;
    const inset = 4 * u;
    const gap = inset * 2;
    var footer_cursor = if (top) pane.right() else pane.bottom() - 3 * u;
    var i_footer = items.len;
    while (i_footer > primary_count) {
        i_footer -= 1;
        const item = &items[i_footer];
        footer_cursor -= if (top) 48 * u else pitch;
        const rect: Rect = if (top)
            .{ .x = footer_cursor, .y = pane.y + inset, .w = 40 * u, .h = 40 * u }
        else
            .{ .x = pane.x + inset, .y = footer_cursor, .w = @max(0, pane.w - gap), .h = pitch - inset };
        item.rect = draw.intersection(pane, rect);
        if (!top and item.separator_before) footer_cursor -= separator_gap * u;
    }
    const start = if (top) pane.x + gap else pane.y + 5 * u;
    const finish = (if (has_footer) footer_cursor else if (top) pane.right() else pane.bottom()) - inset;
    const available = @max(0, finish - start);
    var total: f32 = 0;
    for (primary) |item| total += advance(item, mode, u);
    const needs_more = total > available;
    // Move a suffix to overflow; the selected item stays in the primary row.
    const capacity = @max(0, available - (if (needs_more) (if (top) 48 * u else pitch) else 0));
    const selected = view.selected orelse primary.len;
    var reserved = if (selected < primary.len) @min(capacity, advance(primary[selected], mode, u)) else 0;
    var cursor = start;
    for (primary, 0..) |*item, i| {
        const extent = if (i == selected) reserved else advance(item.*, mode, u);
        if (i == selected) reserved = 0;
        if ((i != selected and layout.overflow_count != 0) or extent < (if (top) 48 * u else pitch + (if (item.separator_before) separator_gap * u else 0)) or cursor + extent + reserved > start + capacity + 0.001) {
            layout.overflow_count += 1;
            continue;
        }
        item.rect = if (top) .{
            .x = cursor,
            .y = pane.y + 2 * u,
            .w = extent - gap,
            .h = @max(0, pane.h - inset),
        } else .{
            .x = pane.x + inset,
            .y = cursor + (if (item.separator_before) separator_gap * u else 0),
            .w = @max(0, pane.w - gap),
            .h = pitch - inset,
        };
        cursor += extent;
    }
    if (layout.overflow_count > 0 and finish > cursor) {
        layout.more = if (top) .{
            .x = cursor,
            .y = pane.y + inset,
            .w = @max(0, @min(40 * u, finish - cursor)),
            .h = 40 * u,
        } else .{
            .x = pane.x + inset,
            .y = cursor,
            .w = @max(0, pane.w - gap),
            .h = @max(0, @min(pitch - inset, finish - cursor)),
        };
    } else if (layout.overflow_count == 0 and !top and layout.show_labels and has_footer and finish - cursor >= 28 * u) {
        layout.footer_note = .{ .x = pane.x + 16 * u, .y = finish - 24 * u, .w = @max(0, pane.w - 24 * u), .h = 20 * u };
    }
    return layout;
}

fn advance(item: Item, mode: Mode, scale: f32) f32 {
    if (mode != .top) return (tokens.sizes.nav_item_height + 4 + (if (item.separator_before) separator_gap else 0)) * scale;
    const padding: f32 = if (item.icon.len == 0) 32 else 56;
    return @max(48 * scale, item.label_width + padding * scale);
}

pub fn overflowIndex(items: []const Item, row: usize) ?usize {
    var n: usize = 0;
    for (items, 0..) |item, index| {
        if (item.rect != null or item.role == .footer) continue;
        if (n == row) return index;
        n += 1;
    }
    return null;
}

pub const Hint = union(enum) { item: usize, more: []const u8 };

/// A label is needed only when NavigationView displays the icon alone.
pub fn hint(layout: Layout, items: []const Item, target: Hint) ?flyout.Tip {
    const top = layout.mode == .top;
    const side: @FieldType(flyout.Tip, "side") = if (top) .below else .right;
    switch (target) {
        .more => |label| return .{ .anchor = layout.more orelse return null, .text = label, .side = side },
        .item => |index| {
            if (index >= items.len) return null;
            const item = items[index];
            if (layout.show_labels and !(top and item.role == .footer)) return null;
            return .{ .anchor = item.rect orelse return null, .text = item.label, .side = side };
        },
    }
}

/// The indicator always uses the current row position, including during resize and DPI changes.
pub fn indicator(layout: Layout, items: []const Item, index: ?usize) ?Rect {
    const i = index orelse return null;
    if (i >= items.len) return null;
    const rect = items[i].rect orelse return null;
    const u = layout.scale;
    const length = anim.indicator.height * u;
    const width = anim.indicator.width * u;
    if (layout.mode == .top) {
        // The top settings template has an animated gear instead of a SelectionIndicator.
        if (items[i].role == .footer) return null;
        return .{ .x = rect.x + (rect.w - length) / 2, .y = rect.bottom() - 4 * u - width, .w = length, .h = width };
    }
    return .{ .x = rect.x, .y = rect.y + (rect.h - length) / 2, .w = width, .h = length };
}

pub fn paint(r: *draw.Renderer, th: *const theme.Theme, state: *const State, visuals: Visuals) void {
    const layout = visuals.layout;
    const u = layout.scale;
    const pane = layout.pane;
    if (pane.w <= 0 or pane.h <= 0) return;
    const top = layout.mode == .top;
    if (layout.overlay) {
        for (1..7) |i| {
            const step: f32 = @floatFromInt(i);
            draw.fillRect(r, .{ .x = pane.right() + (step - 1) * u, .y = pane.y, .w = u, .h = pane.h }, draw.Color.hex(0).withAlpha(0.018 * (7 - step)));
        }
        draw.fillRect(r, pane, theme.color(th.palette.window_background).withAlpha(1));
        draw.fillRect(r, pane, theme.color(th.palette.layer_fill));
    }
    draw.pushClip(r, pane);
    defer draw.popClip(r);
    if (layout.footer_note) |rect| widgets.label(r, th, rect, visuals.footer_note, tokens.typography.caption, theme.color(th.palette.text_tertiary), u, .left);
    for (visuals.items, 0..) |item, i| {
        const rect = item.rect orelse continue;
        if (!top and item.separator_before) {
            const y = @round(rect.y - (separator_gap + 4) * u / 2);
            draw.fillRect(r, .{ .x = rect.x + 4 * u, .y = y, .w = @max(0, rect.w - 8 * u), .h = 1 }, theme.color(th.palette.divider));
        }
        const is_footer = item.role == .footer;
        const label = if (layout.show_labels and !(top and is_footer)) item.label else "";
        widgets.navItem(r, th, rect, item.icon, label, .{
            .placement = if (top) .top else .left,
            .hovered = visuals.hovered == i,
            .pressed = visuals.pressed == i,
            .selected = state.selected == i and !(top and is_footer),
            .focused = visuals.focused == i,
            .icon_spin = item.spin,
        }, u);
    }
    if (layout.more) |rect| widgets.navItem(r, th, rect, "\u{e712}", "", .{ .hovered = visuals.more.hovered, .pressed = visuals.more.pressed, .focused = visuals.more.focused }, u);
    const dest = indicator(layout, visuals.items, state.selected) orelse return;
    const tint = theme.color(th.palette.accent_fill);
    const radius = anim.indicator.radius * u;
    const origin = indicator(layout, visuals.items, state.previous) orelse return draw.fillRound(r, dest, radius, tint);
    const from = if (top) origin.x else origin.y;
    const to = if (top) dest.x else dest.y;
    for ([_]bool{ true, false }) |outgoing| {
        const bar = anim.indicator.bar(from / u, to / u, outgoing, visuals.now_ms - state.changed_ms);
        if (bar.alpha < 0.002) continue;
        const moving: Rect = if (top) .{ .x = bar.top * u, .y = dest.y, .w = bar.height * u, .h = dest.h } else .{ .x = dest.x, .y = bar.top * u, .w = dest.w, .h = bar.height * u };
        draw.fillRound(r, moving, radius, tint.withAlpha(tint.a * bar.alpha));
    }
}

test "Auto thresholds in DIPs keep the compact overlay off the content layout" {
    const expect = std.testing.expect;
    var state: State = .{};
    var items = [_]Item{.{ .label = "Files" }};
    var v = View{ .bounds = .{ .x = 0, .y = 72, .w = 1512, .h = 800 }, .scale = 1.5, .style = .left, .selected = 0, .now_ms = 0 };
    const wide = arrange(&state, v, &items);
    try expect(wide.mode == .expanded and wide.surface.bounds.x == 300);
    v.bounds.w = 641 * 1.5;
    const compact = arrange(&state, v, &items);
    try expect(compact.mode == .compact and compact.surface.bounds.x == 72);
    try expect(hint(compact, &items, .{ .item = 0 }) != null);
    toggle(&state, 0, .full);
    v.now_ms = 200;
    const open = arrange(&state, v, &items);
    try expect(hint(open, &items, .{ .item = 0 }) == null);
    try expect(open.overlay and open.pane.w == 300 and open.surface.bounds.x == 72);
    v.bounds.w -= 1;
    const narrow = arrange(&state, v, &items);
    try expect(narrow.mode == .minimal and narrow.pane.w == 0 and items[0].rect == null);
    toggle(&state, 200, .reduced);
    try expect(arrange(&state, v, &items).overlay);
    try expect(!animating(&state, 200));
}

test "top overflow keeps selected primary and trailing button visible" {
    var items = [_]Item{
        .{ .label = "One", .label_width = 90 },   .{ .label = "Two", .label_width = 90 },
        .{ .label = "Three", .label_width = 90 }, .{ .label = "Settings", .role = .footer },
    };
    var state: State = .{};
    var view = View{ .bounds = .{ .x = 0, .y = 48, .w = 320, .h = 500 }, .scale = 1, .style = .top, .selected = 2, .now_ms = 0 };
    const small = arrange(&state, view, &items);
    try std.testing.expectEqual(@as(usize, 2), small.overflow_count);
    try std.testing.expectEqual(@as(usize, 1), overflowIndex(&items, 1).?);
    try std.testing.expect(items[2].rect.?.right() <= small.more.?.x);
    try std.testing.expect(small.more.?.right() < items[3].rect.?.x);
    try std.testing.expect(small.surface.bounds.y == 96 and small.surface.edge == .top);
    try std.testing.expect(hint(small, &items, .{ .item = 2 }) == null);
    try std.testing.expectEqualStrings("Settings", hint(small, &items, .{ .item = 3 }).?.text);
    try std.testing.expectEqualStrings("More", hint(small, &items, .{ .more = "More" }).?.text);
    const bar = indicator(small, &items, 2).?;
    try std.testing.expect(bar.w == 16 and bar.h == 3 and bar.y == 87);
    view.bounds.w = 800;
    try std.testing.expect(arrange(&state, view, &items).more == null);
}

test "the selected footer follows a resize and a mode change cancels the old axis" {
    var state: State = .{};
    var items = [_]Item{ .{ .label = "One" }, .{ .label = "Settings", .role = .footer } };
    var view = View{ .bounds = .{ .x = 0, .y = 48, .w = 1200, .h = 500 }, .scale = 1, .style = .left, .selected = 0, .now_ms = 0 };
    _ = arrange(&state, view, &items);
    view.selected = 1;
    const panel = arrange(&state, view, &items);
    const before = indicator(panel, &items, 1).?;
    try std.testing.expect(animating(&state, 10));
    view.bounds.h += 120;
    const resized = arrange(&state, view, &items);
    try std.testing.expectEqual(before.y + 120, indicator(resized, &items, 1).?.y);
    view.style = .top;
    _ = arrange(&state, view, &items);
    try std.testing.expect(!animating(&state, 10));
}

test "a long selected label yields to overflow and the pinned footer, not the other way round" {
    var state: State = .{};
    var items = [_]Item{
        .{ .label = "One", .label_width = 20 },
        .{ .label = "An unbreakable label", .label_width = 500 },
        .{ .label = "Two", .label_width = 20 },
        .{ .label = "Preferences", .role = .footer },
    };
    const layout = arrange(&state, .{ .bounds = .{ .x = 10, .y = 0, .w = 400, .h = 500 }, .scale = 1, .style = .top, .selected = 1, .now_ms = 0 }, &items);
    try std.testing.expectEqual(@as(usize, 2), layout.overflow_count);
    try std.testing.expectEqual(@as(usize, 2), overflowIndex(&items, 1).?);
    try std.testing.expect(items[1].rect.?.right() < layout.more.?.x);
    try std.testing.expect(layout.more.?.right() <= items[3].rect.?.x);
}

test "a trailing footer group is bottom anchored in reading order" {
    var state: State = .{};
    var items = [_]Item{
        .{ .label = "Home" },
        .{ .label = "About", .role = .footer },
        .{ .label = "Settings", .role = .footer },
    };
    var view: View = .{ .bounds = .{ .x = 10, .y = 72, .w = 1512, .h = 600 }, .scale = 1.5, .style = .left, .selected = 1, .now_ms = 0 };
    const layout = arrange(&state, view, &items);
    try std.testing.expectEqual(@as(f32, 300), layout.pane.w);
    const about = items[1].rect.?;
    const settings = items[2].rect.?;
    try std.testing.expectEqual(@as(f32, 54), about.h);
    try std.testing.expectEqual(@as(f32, 60), settings.y - about.y);
    try std.testing.expect(layout.footer_note.?.bottom() <= about.y);
    const bar = indicator(layout, &items, 1).?;
    try std.testing.expectEqual(@as(f32, 4.5), bar.w);
    try std.testing.expectEqual(@as(f32, 24), bar.h);
    view.bounds.h -= 100;
    _ = arrange(&state, view, &items);
    try std.testing.expectEqual(about.y - 100, items[1].rect.?.y);
}

test "a left separator reserves space without changing row height or top layout" {
    var state: State = .{};
    var items = [_]Item{
        .{ .label = "Home" },
        .{ .label = "Debug", .separator_before = true },
        .{ .label = "About", .role = .footer },
        .{ .label = "Settings", .role = .footer },
    };
    var view: View = .{ .bounds = .{ .x = 0, .y = 48, .w = 1200, .h = 500 }, .scale = 1, .style = .left, .now_ms = 0 };
    _ = arrange(&state, view, &items);
    try std.testing.expectEqual(@as(f32, 36), items[1].rect.?.h);
    try std.testing.expectEqual(@as(f32, 12), items[1].rect.?.y - items[0].rect.?.bottom());
    view.style = .top;
    const top = arrange(&state, view, &items);
    try std.testing.expectEqual(@as(f32, 8), items[1].rect.?.x - items[0].rect.?.right());
    try std.testing.expectEqual(top.pane.right() - 48, items[3].rect.?.x);
    try std.testing.expect(items[2].rect.?.right() < items[3].rect.?.x);
}
