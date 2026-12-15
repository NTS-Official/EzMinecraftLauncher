//! The launcher canvas between the surrounding shell and launch controls.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const l10n = @import("l10n.zig");
const draw = ui.draw;

pub const View = struct {
    bounds: draw.Rect, // Physical client pixels; scale is pixels per DIP.
    scale: f32,
    name: []const u8,
    version: []const u8,
    java_major: u32,
    memory_mb: u32,
    lang: l10n.Lang,
    stage: mcl.pipeline.Stage,
    detail: []const u8, // Localized by the caller.
    /// Current batch's done/total. Pass NaN if the batch has no known total.
    fraction: f32,
    now_ms: i64, // Same monotonic clock as animating.
    motion: ui.anim.Mode,
};

const Step = enum { reading, verifying, downloading, assets, extracting, launching };
const steps = std.enums.values(Step);

/// Owned by the UI thread. Holds no text, renderer resources or timers.
pub const State = struct {
    step: ?Step = null,
    seen: u8 = 0,
    from: f32 = 0,
    start_ms: ?i64 = null,
    reveal_ms: ?i64 = null,
};

const spark_ms = 520;

/// Whether the last painted view needs another frame. New pipeline data,
/// theme and motion changes still need to invalidate the canvas themselves.
pub fn animating(state: *const State, now_ms: i64) bool {
    const start = state.start_ms orelse return false;
    return now_ms -| start < spark_ms;
}

fn waypoint(stage: mcl.pipeline.Stage) ?Step {
    return switch (stage) {
        .idle, .running, .done, .failed => null,
        .reading => .reading,
        .verifying => .verifying,
        .downloading => .downloading,
        .assets => .assets,
        .extracting => .extracting,
        .launching => .launching,
    };
}

fn stepPosition(state: *const State, now_ms: i64) f32 {
    const to: f32 = @floatFromInt(@backingInt(state.step orelse return 0));
    const start = state.start_ms orelse return to;
    const elapsed: f32 = @floatFromInt(std.math.clamp(now_ms -| start, 0, ui.anim.normal_ms));
    const t = elapsed / @as(f32, @floatFromInt(ui.anim.normal_ms));
    return ui.anim.lerp(state.from, to, t * t * (3 - 2 * t));
}

fn observeStage(state: *State, view: View) void {
    const step = waypoint(view.stage) orelse {
        state.* = .{};
        return;
    };
    if (view.motion == .reduced) {
        state.start_ms = null;
        state.reveal_ms = null;
    }
    if (state.step == step) return;

    const index = @backingInt(step);
    const previous = state.step;
    const forward = if (previous) |old| @backingInt(old) < index else false;
    const from: f32 = if (forward) stepPosition(state, view.now_ms) else @floatFromInt(index);
    state.* = .{
        .step = step,
        .seen = (if (forward) state.seen else 0) | (@as(u8, 1) << @as(u3, @intCast(index))),
        .from = from,
        .start_ms = if (view.motion == .full) view.now_ms else null,
        .reveal_ms = if (previous == null and view.motion == .full) view.now_ms else state.reveal_ms,
    };
}

fn batchFraction(view: View) ?f32 {
    // The pipeline may still hold the previous batch's counters during other stages.
    if (view.stage != .downloading and view.stage != .assets) return null;
    return if (std.math.isFinite(view.fraction)) std.math.clamp(view.fraction, 0, 1) else null;
}

const Layout = struct {
    unit: f32,
    title_size: f32,
    halo: draw.Rect,
    title: draw.Rect,
    badges: draw.Rect,
    rail: draw.Rect,
    status: draw.Rect,
    detail: draw.Rect,
};

fn centered(cx: f32, cy: f32, w: f32, h: f32) draw.Rect {
    return .{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h };
}

fn layoutFor(view: View) ?Layout {
    const b = view.bounds;
    for ([_]f32{ b.x, b.y, b.w, b.h, view.scale }) |value| {
        if (!std.math.isFinite(value)) return null;
    }
    if (!(b.w > 0 and b.h > 0 and view.scale > 0)) return null;
    const u = @min(view.scale, b.w / 300, b.h / 150);
    if (u < 0.5) return null; // Too small for readable text and distinct waypoints.
    const cx = b.x + b.w / 2;
    const cy = b.y + b.h / 2;
    const title_size = @min(32 * u, @max(28 * u, b.w * 0.07));
    const title_h = title_size + 11 * u;
    const identity_h = title_h + 26 * u;
    const phase = waypoint(view.stage);
    // Keep the identity in place as the rail and status appear below it.
    const lift = @max(20 * u, title_h / 2 + 78 * u - b.h / 2);
    const top = cy - lift - identity_h / 2;
    const badge_y = top + title_h + 15 * u;
    const rail_y = badge_y + 26 * u;
    const status_y = badge_y + (if (phase != null) @as(f32, 46) else 30) * u;
    const width = b.w - 28 * u;
    return .{
        .unit = u,
        .title_size = title_size,
        .halo = centered(cx, cy - 6 * u, @min(b.w, 650 * u), @min(b.h * 0.85, 248 * u)),
        .title = centered(cx, top + title_h / 2, @min(width, 880 * u), title_h),
        .badges = centered(cx, badge_y, @min(width, 560 * u), 22 * u),
        .rail = centered(cx, rail_y, @min(b.w - 72 * u, 380 * u), 16 * u),
        .status = centered(cx, status_y, @min(width, 440 * u), 18 * u),
        .detail = centered(cx, status_y + 18 * u, @min(width, 520 * u), 16 * u),
    };
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    return text[0..end];
}

fn dot(r: *draw.Renderer, cx: f32, cy: f32, radius: f32, color: draw.Color) void {
    draw.fillRound(r, centered(cx, cy, 2 * radius, 2 * radius), radius, color);
}

fn paintIdentity(r: *draw.Renderer, th: *const ui.theme.Theme, layout: Layout, view: View) void {
    const p = &th.palette;
    var name_buf: [192]u8 = undefined;
    const name = ui.widgets.elide(r, firstLine(view.name), layout.title.w, layout.title_size, .display, &name_buf);
    draw.text(r, name, layout.title, .{
        .size = layout.title_size,
        .bold = true,
        .family = .display,
        .alignment = .center,
        .color = ui.theme.color(p.text_primary),
    });

    var java_buf: [16]u8 = undefined;
    var memory_buf: [16]u8 = undefined;
    // A u32 has at most ten digits; each buffer also fits its prefix or unit.
    const java = if (view.java_major == 0) "Java —" else std.mem.print(&java_buf, "Java {d}", .{view.java_major}) catch unreachable;
    const mem_badge = if (view.memory_mb == 0) "—" else std.mem.print(&memory_buf, "{d} MB", .{view.memory_mb}) catch unreachable;
    const version = if (view.version.len != 0) firstLine(view.version) else "—";

    const u = layout.unit;
    const bounds = layout.badges;
    const gap = 14 * u;
    const pad = 8 * u;
    const style: draw.FontStyle = .{ .size = 12 * u, .bold = false, .family = .small };
    const labels = [_][]const u8{ version, java, mem_badge };
    var widths: [labels.len]f32 = undefined;
    widths[1] = @min(bounds.w * 0.30, draw.measure(r, java, style) + 2 * pad);
    widths[2] = @min(bounds.w * 0.43, draw.measure(r, mem_badge, style) + 2 * pad);
    widths[0] = @min(bounds.w - widths[1] - widths[2] - 2 * gap, draw.measure(r, version, style) + 2 * pad);
    const total = widths[0] + widths[1] + widths[2] + 2 * gap;
    const edge = ui.theme.color(p.text_primary);
    var x = bounds.x + (bounds.w - total) / 2;
    for (labels, widths, 0..) |label, w, i| {
        if (i > 0) dot(r, x - gap / 2, bounds.y + bounds.h / 2, 1 * u, edge.withAlpha(0.33));
        const chip: draw.Rect = .{ .x = x, .y = bounds.y, .w = w, .h = bounds.h };
        draw.fillRound(r, chip, bounds.h / 2, edge.withAlpha(if (th.isDark()) 0.065 else 0.045));
        draw.strokeRound(r, chip, bounds.h / 2, edge.withAlpha(0.11), 1);
        const inner: draw.Rect = .{ .x = chip.x + pad, .y = chip.y, .w = chip.w - 2 * pad, .h = chip.h };
        var buf: [144]u8 = undefined;
        const fitted = ui.widgets.elide(r, label, inner.w, style.size, style.family, &buf);
        draw.text(r, fitted, inner, .{ .size = style.size, .family = style.family, .alignment = .center, .color = ui.theme.color(p.text_secondary) });
        x += w + gap;
    }
}

fn paintRail(r: *draw.Renderer, th: *const ui.theme.Theme, layout: Layout, state: *const State, now_ms: i64) void {
    const u = layout.unit;
    const rail = layout.rail;
    const y = rail.y + rail.h / 2;
    const pitch = rail.w / @as(f32, @floatFromInt(steps.len - 1));
    const position = stepPosition(state, now_ms);
    const head = rail.x + pitch * position;
    const accent = ui.theme.color(th.palette.accent_fill);
    const neutral = ui.theme.colorAlpha(th.palette.text_primary, 45);
    draw.fillRound(r, centered(rail.x + rail.w / 2, y, rail.w, 2 * u), u, neutral);
    if (head > rail.x) draw.fillRound(r, centered((rail.x + head) / 2, y, head - rail.x, 2 * u), u, accent.withAlpha(0.65));

    for (steps, 0..) |step, i| {
        const index: f32 = @floatFromInt(i);
        const mask = @as(u8, 1) << @as(u3, @intCast(@backingInt(step)));
        const seen = (state.seen & mask) != 0 and index <= position;
        const color = if (seen) accent else ui.theme.colorAlpha(th.palette.text_primary, 102);
        dot(r, rail.x + pitch * index, y, 2.1 * u, color);
    }
    draw.fillGlow(r, centered(head, y, 50 * u, 22 * u), accent.withAlpha(if (th.isDark()) 0.30 else 0.23));
    dot(r, head, y, 3.5 * u, accent);
    dot(r, head, y, 1.25 * u, ui.theme.color(th.palette.text_on_accent));

    if (!animating(state, now_ms)) return;
    const start = state.start_ms orelse return;
    const elapsed: f32 = @floatFromInt(@max(0, now_ms -| start));
    const t = elapsed / spark_ms;
    const alpha = (1 - t) * (1 - t);
    draw.pushAlpha(r, alpha);
    defer draw.popAlpha(r);
    for ([_]draw.Point{ .{ .x = -18, .y = -7 }, .{ .x = -13, .y = 5 }, .{ .x = 11, .y = -5 }, .{ .x = 17, .y = 6 }, .{ .x = -24, .y = 2 } }, 0..) |spark, i| {
        const spread = (0.4 + t * 0.6) * u;
        dot(r, head + spark.x * spread, y + spark.y * spread, (if (i % 2 == 0) @as(f32, 0.95) else 0.7) * u, accent.withAlpha(0.68));
    }
}

fn paintStatus(r: *draw.Renderer, th: *const ui.theme.Theme, layout: Layout, view: View) void {
    const u = layout.unit;
    const status = layout.status;
    const y = status.y + status.h / 2;
    const stage_text = l10n.stageText(view.lang, view.stage);
    const fraction = batchFraction(view);
    const terminal_color: ?draw.Color = switch (view.stage) {
        .running, .done => ui.theme.color(th.palette.success),
        .failed => ui.theme.color(th.palette.critical),
        .idle, .reading, .verifying, .downloading, .assets, .extracting, .launching => null,
    };
    const before = if (terminal_color != null) 12 * u else 0;
    const after = if (fraction != null) 74 * u else 0;
    const color = ui.theme.color(th.palette.text_secondary);
    const size = 13 * u;
    var status_buf: [160]u8 = undefined;
    const fitted = ui.widgets.elide(r, stage_text, status.w - before - after, size, .ui, &status_buf);
    const label_w = @min(status.w - before - after, draw.measure(r, fitted, .{ .size = size, .family = .ui, .bold = false }) + u);
    const x = status.x + (status.w - before - after - label_w) / 2;
    if (terminal_color) |marker| dot(r, x + 3 * u, y, 2.25 * u, marker);
    const label: draw.Rect = .{ .x = x + before, .y = status.y, .w = label_w, .h = status.h };
    draw.text(r, fitted, label, .{ .size = size, .color = ui.theme.color(th.palette.text_primary) });
    if (fraction) |value| {
        const track: draw.Rect = centered(label.right() + 23 * u, y, 28 * u, 3 * u);
        draw.fillRound(r, track, 1.5 * u, ui.theme.colorAlpha(th.palette.text_primary, 45));
        if (value > 0) {
            var fill = track;
            fill.w *= value;
            draw.fillRound(r, fill, 1.5 * u, ui.theme.color(th.palette.accent_fill));
        }
        const percent: u8 = if (value == 1) 100 else @min(@as(u8, @intFromFloat(value * 100)), 99);
        var percent_buf: [4]u8 = undefined; // "100%" is the longest value.
        const percent_text = std.mem.print(&percent_buf, "{d}%", .{percent}) catch unreachable;
        const percent_rect: draw.Rect = .{ .x = track.right() + 5 * u, .y = status.y, .w = 32 * u, .h = status.h };
        draw.text(r, percent_text, percent_rect, .{ .size = 12 * u, .family = .small, .color = color });
    }

    const detail = firstLine(view.detail);
    if (detail.len == 0 or std.mem.eql(u8, detail, stage_text)) return;
    var detail_buf: [192]u8 = undefined;
    const short = ui.widgets.elide(r, detail, layout.detail.w, 12 * u, .small, &detail_buf);
    draw.text(r, short, layout.detail, .{ .size = 12 * u, .family = .small, .alignment = .center, .color = color });
}

/// Draws into the renderer's current frame and borrows all View slices for this call only.
pub fn paint(r: *draw.Renderer, th: *const ui.theme.Theme, state: *State, view: View) void {
    const layout = layoutFor(view) orelse {
        state.* = .{};
        return;
    };
    observeStage(state, view);
    draw.pushClip(r, view.bounds);
    defer draw.popClip(r);

    const accent = ui.theme.color(th.palette.accent_fill);
    const halo_alpha: f32 = if (th.isDark()) 0.10 else 0.065;
    draw.fillGlow(r, layout.halo, accent.withAlpha(halo_alpha));
    paintIdentity(r, th, layout, view);
    if (view.stage == .idle) return;
    // Keep the name and badges stationary; reveal the rail once per launch,
    // even when several short stages arrive during the first few frames.
    const alpha = if (state.reveal_ms) |start|
        std.math.clamp(@as(f32, @floatFromInt(view.now_ms -| start)) / @as(f32, @floatFromInt(ui.anim.faster_ms)), 0, 1)
    else
        1;
    draw.pushAlpha(r, alpha);
    defer draw.popAlpha(r);
    if (state.step != null) paintRail(r, th, layout, state, view.now_ms);
    paintStatus(r, th, layout, view);
}

const test_view: View = .{
    .bounds = .{ .x = 31, .y = 17, .w = 360, .h = 165 },
    .scale = 1,
    .name = "Instance",
    .version = "1.21.1",
    .java_major = 21,
    .memory_mb = 4096,
    .lang = .en_us,
    .stage = .idle,
    .detail = "",
    .fraction = 0,
    .now_ms = 0,
    .motion = .full,
};

test "minimum canvas at 100 and 200 percent keeps identity, rail and details visible" {
    var view = test_view;
    view.stage = .assets;
    for ([_]f32{ 1, 2 }) |scale| {
        view.scale = scale;
        view.bounds.w = test_view.bounds.w * scale;
        view.bounds.h = test_view.bounds.h * scale;
        const layout = layoutFor(view) orelse return error.MissingLayout;
        const b = view.bounds;
        for ([_]draw.Rect{ layout.halo, layout.title, layout.badges, layout.rail, layout.status, layout.detail }) |rect| {
            try std.testing.expect(rect.x >= b.x and rect.y >= b.y);
            try std.testing.expect(rect.right() <= b.right() and rect.bottom() <= b.bottom());
        }
        try std.testing.expect(layout.title.bottom() < layout.badges.y);
        try std.testing.expect(layout.badges.bottom() < layout.rail.y);
        try std.testing.expect(layout.rail.bottom() < layout.status.y);
        try std.testing.expect(layout.status.bottom() < layout.detail.y);
    }
}

test "jumping optional stages glides and keeps skipped nodes unvisited" {
    var state: State = .{};
    var view = test_view;
    view.stage = .reading;
    observeStage(&state, view);
    view.stage = .extracting;
    view.now_ms = 20;
    observeStage(&state, view);
    try std.testing.expectEqual(@as(f32, 0), stepPosition(&state, 20));
    try std.testing.expectEqual(@as(f32, 2), stepPosition(&state, 20 + ui.anim.normal_ms / 2));
    try std.testing.expectEqual(@as(u8, 0b010001), state.seen);
    try std.testing.expect(animating(&state, 20 + spark_ms - 1));
    try std.testing.expect(!animating(&state, 20 + spark_ms));
}

test "reduced motion and running stop redraws immediately" {
    var state: State = .{};
    var view = test_view;
    try std.testing.expect(!animating(&state, view.now_ms));
    view.stage = .reading;
    observeStage(&state, view);
    view.stage = .launching;
    observeStage(&state, view);
    view.motion = .reduced;
    observeStage(&state, view);
    try std.testing.expectEqual(@as(f32, 5), stepPosition(&state, view.now_ms));
    try std.testing.expect(!animating(&state, view.now_ms));
    view.motion = .full;
    view.stage = .reading;
    observeStage(&state, view);
    try std.testing.expect(animating(&state, view.now_ms));
    view.stage = .running;
    observeStage(&state, view);
    try std.testing.expect(!animating(&state, view.now_ms));
    try std.testing.expect(state.step == null);
}

test "batch progress distinguishes zero bytes from an unknown total or stale counters" {
    var view = test_view;
    view.stage = .downloading;
    try std.testing.expectEqual(@as(?f32, 0), batchFraction(view));
    view.fraction = std.math.nan(f32);
    try std.testing.expectEqual(@as(?f32, null), batchFraction(view));
    view.stage = .assets;
    view.fraction = 0.625;
    try std.testing.expectEqual(@as(?f32, 0.625), batchFraction(view));
    view.stage = .launching;
    try std.testing.expectEqual(@as(?f32, null), batchFraction(view));
}

test "identity keeps its position when idle becomes running or active" {
    const idle = layoutFor(test_view) orelse return error.MissingLayout;
    var view = test_view;
    for ([_]mcl.pipeline.Stage{ .reading, .running }) |stage| {
        view.stage = stage;
        const layout = layoutFor(view) orelse return error.MissingLayout;
        try std.testing.expectEqual(idle.title, layout.title);
        try std.testing.expectEqual(idle.badges, layout.badges);
    }
}
