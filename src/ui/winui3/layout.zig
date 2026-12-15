//! All bounds are physical client pixels. DIP constants are scaled only at layout time.
const std = @import("std");
const ui = @import("fluent");
const Rect = ui.draw.Rect;

pub fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = @max(0, w), .h = @max(0, h) };
}
pub fn row(area: Rect, offset: f32, height: f32) Rect {
    return box(area.x, area.y + offset, area.w, height);
}
pub fn right(area: Rect, width: f32, height: f32) Rect {
    return box(area.right() - width, area.y + (area.h - height) * 0.5, width, height);
}
pub fn left(area: Rect, width: f32, height: f32) Rect {
    return box(area.x, area.y + (area.h - height) * 0.5, width, height);
}
pub fn center(area: Rect, width: f32, height: f32) Rect {
    return box(area.x + (area.w - width) * 0.5, area.y + (area.h - height) * 0.5, width, height);
}
pub fn column(visible: Rect, u: f32) Rect {
    const pad = if (visible.w < 600 * u or visible.h < 400 * u) 16 * u else 28 * u;
    const w = @max(0, @min(visible.w - pad * 2, 880 * u));
    return box(@round(visible.x + (visible.w - w) / 2), visible.y + pad, w, visible.h - pad - 16 * u);
}

pub const Dock = struct { stage: Rect, divider: Rect, instance: Rect, account: Rect, launch: Rect };

pub fn launchDock(area: Rect, u: f32) Dock {
    const wrap = area.w < 544 * u;
    const height = if (wrap) 100 * u else 68 * u;
    const divider = box(area.x, @round(area.bottom() - height), area.w, 1);
    const bar = row(area, area.h - height + (if (wrap) 12 * u else 24 * u), 32 * u);
    const launch = right(row(area, area.h - 48 * u, 48 * u), if (wrap) area.w else 184 * u, 48 * u);
    const pickers = if (wrap) area.w else @min(470 * u, area.w - launch.w - 24 * u);
    const instance = left(bar, @round((pickers - 10 * u) * 0.54), bar.h);
    return .{
        .stage = row(area, 0, divider.y - area.y),
        .divider = divider,
        .instance = instance,
        .account = box(instance.right() + 10 * u, bar.y, pickers - instance.w - 10 * u, bar.h),
        .launch = launch,
    };
}

pub const Visible = struct { first: usize, end: usize };
/// Long collections only enter the hit list and DirectWrite cache while on screen.
pub fn visibleRows(clip: Rect, first_y: f32, pitch: f32, count: usize) Visible {
    const first = @min(count, @as(usize, @intFromFloat(@max(0, (clip.y - first_y) / pitch))));
    const end = @min(count, @as(usize, @intFromFloat(@ceil(@max(0, (clip.bottom() - first_y) / pitch)))));
    return .{ .first = first, .end = end };
}

test "virtual list includes both partly visible edges and never exceeds its data" {
    const clip = box(0, 100, 500, 80);
    try std.testing.expectEqual(Visible{ .first = 1, .end = 4 }, visibleRows(clip, 10, 56, 1000));
    try std.testing.expectEqual(Visible{ .first = 2, .end = 2 }, visibleRows(clip, -700, 56, 2));
}

test "dock and single column fit supported windows at 96, 120 and 144 dpi" {
    for ([_]f32{ 1, 1.25, 1.5 }) |u| {
        for ([_]f32{ 400, 641, 1008, 1920, 3840 }) |width| {
            const area = column(.{ .x = 0, .y = 42 * u, .w = width * u, .h = 318 * u }, u);
            try std.testing.expect(area.w <= 880 * u);
            const dock = launchDock(area, u);
            try std.testing.expect(dock.instance.right() < dock.account.x);
            try std.testing.expect(dock.launch.bottom() <= area.bottom());
            try std.testing.expect(dock.account.right() < dock.launch.x or dock.account.bottom() < dock.launch.y);
            try std.testing.expect(dock.stage.bottom() <= dock.divider.y);
            try std.testing.expect(dock.stage.h > 140 * u);
        }
    }
}
