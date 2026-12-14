//! NavigationView.ContentGrid and Frame. Bounds are in device pixels; motion and scroll distances are in DIP.
const std = @import("std");
const draw = @import("win32").renderer;
const anim = @import("anim.zig");
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");
const Rect = draw.Rect;

pub const Edge = enum { top, top_left };
pub const Clip = struct { rect: Rect, radius: f32 = 0 };
pub const Surface = struct {
    bounds: Rect,
    edge: Edge,
    radius: f32,
    stroke: f32,
    inner: Clip,
};

/// Matches NavigationViewContentGrid: the border consumes space inside the outer bounds.
pub fn surface(bounds: Rect, edge: Edge, scale: f32) Surface {
    const stroke = @max(1, @round(scale));
    const left = if (edge == .top_left) stroke else 0;
    const radius = if (edge == .top_left) @max(0, @min(tokens.radii.overlay * scale, bounds.w / 2, bounds.h / 2)) else 0;
    return .{ .bounds = bounds, .edge = edge, .radius = radius, .stroke = stroke, .inner = .{
        .rect = .{ .x = bounds.x + left, .y = bounds.y + stroke, .w = @max(0, bounds.w - left), .h = @max(0, bounds.h - stroke) },
        .radius = @max(0, radius - stroke),
    } };
}

/// Paints the stationary surface, then clips all page content, including transitions. Pair with end().
pub fn begin(r: *draw.Renderer, th: *const theme.Theme, panel: Surface) void {
    const stroke = theme.color(th.palette.card_stroke);
    const fill = theme.color(th.palette.layer_fill);
    const rect = panel.bounds;
    switch (panel.edge) {
        .top_left => {
            draw.fillRoundTopLeft(r, rect, panel.radius, fill);
            draw.strokeTopLeft(r, rect, panel.radius, stroke, panel.stroke);
            draw.pushClipTopLeft(r, panel.inner.rect, panel.inner.radius);
        },
        .top => {
            draw.fillRect(r, rect, fill);
            draw.fillRect(r, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @min(panel.stroke, rect.h) }, stroke);
            draw.pushClip(r, panel.inner.rect);
        },
    }
}

pub fn end(r: *draw.Renderer) void {
    draw.popClip(r);
}

/// Use the same inner arc for pointer input as for rendering.
pub fn contains(clip: Clip, point: draw.Point) bool {
    if (!clip.rect.contains(point.x, point.y)) return false;
    const dx = @max(0, clip.rect.x + clip.radius - point.x);
    const dy = @max(0, clip.rect.y + clip.radius - point.y);
    return dx * dx + dy * dy <= clip.radius * clip.radius;
}

pub const Direction = enum { forward, back };
pub const Phase = enum { outgoing, incoming, settled };
pub const Transition = struct { direction: Direction, start_ms: i64 };
pub const Sample = struct { phase: Phase = .settled, alpha: f32 = 1, offset: f32 = 0 };

/// One visible page at a time: the outgoing page never accepts input.
pub fn sample(transition: ?Transition, now: i64, motion: anim.Mode) Sample {
    const t = transition orelse return .{};
    const elapsed = @max(0, now - t.start_ms);
    if (motion == .reduced or elapsed >= anim.page.duration_ms) return .{};
    const out = if (t.direction == .back) anim.page.back_out else anim.page.forward_out;
    const outgoing = out.opacity.running(elapsed) or out.translate.running(elapsed);
    const tracks = if (outgoing) out else if (t.direction == .back) anim.page.back_in else anim.page.forward_in;
    return .{ .phase = if (outgoing) .outgoing else .incoming, .alpha = tracks.opacity.sample(elapsed, motion), .offset = tracks.translate.sample(elapsed, motion) };
}

pub const Scroll = struct {
    offset: f32 = 0,
    limit: f32 = 0,
    visible: f32 = 0,
};

/// Keeps offsets stable across DPI changes and clamps after resizing or reflow.
pub fn scroll(offset: f32, visible: f32, extent: f32) Scroll {
    const limit = @max(0, extent - visible);
    return .{ .offset = std.math.clamp(offset, 0, limit), .limit = limit, .visible = visible };
}

pub fn reveal(view: Scroll, start: f32, height: f32) f32 {
    const lower = @max(0, start + height - view.visible);
    return @min(view.limit, std.math.clamp(view.offset, @min(lower, start), start));
}

/// Row lists and continuous pages use the same geometry, in rows and DIPs respectively.
pub fn rows(first: usize, visible: usize, total: usize) Scroll {
    return scroll(@floatFromInt(first), @floatFromInt(visible), @floatFromInt(total));
}

pub const Rail = struct {
    expand: anim.Tween = .{},
    hover: bool = false,
    change_at: i64 = 0,
    show_until: i64 = 0,
};

/// Next hover or idle change. Once settled, the host can sleep until input arrives.
pub fn railDeadline(rail: Rail, now: i64) ?i64 {
    if (rail.change_at > now and (rail.show_until <= now or rail.change_at < rail.show_until)) return rail.change_at;
    return if (rail.show_until > now) rail.show_until else null;
}

pub const RailEvent = enum { away, hover, drag, scroll };

/// Returns true when the visual target changed. Delays never need a per-frame timer.
pub fn advanceRail(rail: *Rail, event: RailEvent, now: i64, motion: anim.Mode) bool {
    const hovering = switch (event) {
        .hover, .drag => true,
        .away => false,
        .scroll => rail.hover,
    };
    if (event == .scroll or event == .drag) rail.show_until = now + anim.scrollbar.idle_ms;
    if (rail.hover != hovering) {
        rail.hover = hovering;
        rail.change_at = now + if (hovering) anim.scrollbar.expand_delay_ms else anim.scrollbar.collapse_delay_ms;
    }
    const target: f32 = if (now < rail.show_until) 1 else if (now < rail.change_at) rail.expand.to else if (hovering) 1 else 0;
    if (target == rail.expand.to and (motion == .full or rail.expand.settled(now))) return false;
    if (motion == .reduced) rail.expand.set(target) else rail.expand.begin(now, rail.expand.value(now), target, anim.fast_ms, .fast_out_slow_in);
    return true;
}

pub const Bar = struct {
    zone: Rect,
    thumb: Rect,
    opacity: f32,
    view: Scroll,
};
pub const BarStyle = struct { scale: f32, expansion: f32 = 0 };

/// Track, thumb and hit area share one layout even at fractional scale.
pub fn scrollBar(track: Rect, view: Scroll, style: BarStyle) ?Bar {
    if (view.limit <= 0 or view.visible <= 0 or track.h <= 0 or track.w <= 0) return null;
    const u = style.scale;
    const e = std.math.clamp(style.expansion, 0, 1);
    const width = @min(track.w, anim.lerp(4, anim.scrollbar.expanded_width, e) * u);
    const inset = @min(track.w - width, anim.lerp(anim.scrollbar.rest_offset, 0, e) * u);
    const min_height = anim.lerp(anim.scrollbar.min_thumb, 24, e) * u;
    const height = @min(track.h, @max(min_height, track.h * view.visible / (view.visible + view.limit)));
    const zone_w = @min(track.w, 14 * u);
    return .{
        .zone = .{ .x = track.right() - zone_w, .y = track.y, .w = zone_w, .h = track.h },
        .thumb = .{ .x = track.right() - width - inset, .y = track.y + (track.h - height) * view.offset / view.limit, .w = width, .h = height },
        .opacity = anim.lerp(0.55, 1, e),
        .view = view,
    };
}

pub const Grab = struct { origin: f32, offset: f32, limit: f32, units_per_pixel: f32 };
pub const BarPress = union(enum) { page: f32, grab: Grab };

/// Click the track to move one viewport. Capture only a press on the thumb itself.
pub fn pressBar(bar: Bar, y: f32) BarPress {
    const v = bar.view;
    if (y < bar.thumb.y) return .{ .page = @max(0, v.offset - v.visible) };
    if (y >= bar.thumb.bottom()) return .{ .page = @min(v.limit, v.offset + v.visible) };
    const travel = bar.zone.h - bar.thumb.h;
    return .{ .grab = .{ .origin = y, .offset = v.offset, .limit = v.limit, .units_per_pixel = if (travel > 0) v.limit / travel else 0 } };
}

pub fn dragOffset(grab: Grab, y: f32) f32 {
    return std.math.clamp(grab.offset + (y - grab.origin) * grab.units_per_pixel, 0, grab.limit);
}

test "page clip excludes the rounded corner, border and pixels outside the panel" {
    const panel = surface(.{ .x = 72, .y = 72, .w = 600, .h = 500 }, .top_left, 1.5);
    try std.testing.expectEqual(@as(f32, 12), panel.radius);
    try std.testing.expectEqual(@as(f32, 2), panel.stroke);
    try std.testing.expect(!contains(panel.inner, .{ .x = 74, .y = 74 }));
    try std.testing.expect(contains(panel.inner, .{ .x = 84, .y = 74 }));
    try std.testing.expect(!contains(panel.inner, .{ .x = 672, .y = 100 }));
    const flat = surface(panel.bounds, .top, 1.5);
    try std.testing.expect(contains(flat.inner, .{ .x = 72, .y = 74 }));
}

test "reduced motion skips both halves of the frame transition" {
    const t = Transition{ .direction = .forward, .start_ms = 40 };
    try std.testing.expectEqual(Phase.outgoing, sample(t, 189, .full).phase);
    try std.testing.expectEqual(Phase.incoming, sample(t, 190, .full).phase);
    try std.testing.expectEqual(Sample{}, sample(t, 490, .full));
    try std.testing.expectEqual(Sample{}, sample(t, 40, .reduced));
}

test "scrolling reveals keyboard focus and reclamps after reflow" {
    const view = scroll(0, 300, 600);
    try std.testing.expectEqual(@as(f32, 100), reveal(view, 364, 36));
    try std.testing.expectEqual(@as(f32, 0), scroll(100, 640, 600).offset);
}

test "scroll thumb keeps its grab point, track clicks page, dragging outside clamps" {
    const area = Rect{ .x = 80, .y = 20, .w = 420, .h = 400 };
    const bar = scrollBar(area, scroll(100, 200, 800), .{ .scale = 1 }) orelse return error.MissingBar;
    try std.testing.expectEqual(@as(f32, 70), bar.thumb.y);
    try std.testing.expectEqual(@as(f32, 100), bar.thumb.h);
    try std.testing.expectEqual(@as(f32, 0), pressBar(bar, 25).page);
    try std.testing.expectEqual(@as(f32, 300), pressBar(bar, 190).page);
    const grab = pressBar(bar, 120).grab;
    try std.testing.expectEqual(@as(f32, 100), dragOffset(grab, 120));
    try std.testing.expectEqual(@as(f32, 0), dragOffset(grab, -40));
    try std.testing.expectEqual(@as(f32, 600), dragOffset(grab, 550));
    try std.testing.expect(scrollBar(area, scroll(10, 200, 150), .{ .scale = 1 }) == null);
}

test "hover wakes the rail once and its idle deadline does not require continuous repaints" {
    var rail: Rail = .{};
    try std.testing.expect(!advanceRail(&rail, .hover, 10, .full));
    try std.testing.expectEqual(@as(?i64, 410), railDeadline(rail, 10));
    try std.testing.expect(advanceRail(&rail, .hover, 410, .full));
    try std.testing.expect(railDeadline(rail, 410) == null);
    try std.testing.expect(!advanceRail(&rail, .away, 500, .full));
    try std.testing.expect(advanceRail(&rail, .away, 1000, .reduced));
    try std.testing.expectEqual(@as(f32, 0), rail.expand.value(1000));
}
