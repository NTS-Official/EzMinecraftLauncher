//! Fixed-height lists share a wrapping toolbar and row pitch at every DPI.
const std = @import("std");
const Rect = @import("win32").renderer.Rect;

pub const Layout = struct { top: f32, pitch: f32, toolbar: f32, wrapped: bool };

pub fn layout(width: f32, scale: f32) Layout {
    const wrapped = width < 480 * scale;
    const toolbar = if (wrapped) 76 * scale else 38 * scale;
    return .{ .top = toolbar + 32 * scale, .toolbar = toolbar, .pitch = 68 * scale, .wrapped = wrapped };
}

pub fn extent(grid: Layout, count: usize) f32 {
    return grid.top + grid.pitch * @as(f32, @floatFromInt(@max(count, 1)));
}

/// Equal-width actions, never smaller than the wrapped arrangement allows.
pub fn actions(comptime n: usize, area: Rect, gap: f32) [n]Rect {
    const width = (area.w + gap) / @as(f32, n);
    var result: [n]Rect = undefined;
    for (&result, 0..) |*slot, i| slot.* = .{ .x = area.x + width * @as(f32, @floatFromInt(i)), .y = area.y, .w = width - gap, .h = area.h };
    return result;
}

test "wrapped list keeps toolbar actions inside narrow bounds at each scale" {
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |u| {
        const narrow = layout(280 * u, u);
        try std.testing.expect(extent(narrow, 1) > extent(layout(640 * u, u), 1));
        const buttons = actions(3, .{ .x = 0, .y = 0, .w = 280 * u, .h = 32 * u }, 4 * u);
        try std.testing.expectApproxEqAbs(280 * u, buttons[2].right(), 0.01);
        try std.testing.expect(buttons[1].x > buttons[0].right());
    }
}
