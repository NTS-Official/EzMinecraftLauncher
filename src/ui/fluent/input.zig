//! One ordered list for pointer hit testing, keyboard traversal and scroll-to-focus.
const std = @import("std");
const draw = @import("win32").renderer;
const frame = @import("frame.zig");

pub const Stop = enum { skip, normal, group, selected };
pub const Scope = enum { tab, group };
pub const Direction = enum { next, previous };

/// Targets keep the original bounds so off-screen controls can be scrolled into view.
pub fn Target(comptime Action: type) type {
    return struct { rect: draw.Rect, hit: Action, clip: ?frame.Clip = null, stop: Stop = .normal };
}

pub fn hitTest(comptime Action: type, list: []const Target(Action), point: draw.Point) ?Action {
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const item = list[i];
        if (!item.rect.contains(point.x, point.y)) continue;
        if (item.clip) |clip| if (!frame.contains(clip, point)) continue;
        return item.hit;
    }
    return null;
}

pub const Step = struct { scope: Scope = .tab, direction: Direction = .next };

/// Tab enters a group at its selected item. Arrow keys stay in that group.
pub fn traverse(comptime Action: type, list: []const Target(Action), current: ?Action, step: Step) ?Target(Action) {
    if (list.len == 0) return null;
    var i: usize = if (step.direction == .next) list.len - 1 else 0;
    if (current) |key| {
        for (list, 0..) |entry, index| {
            if (!std.meta.eql(key, entry.hit)) continue;
            i = index;
            break;
        }
    }
    for (0..list.len) |_| {
        i = if (step.direction == .next) (i + 1) % list.len else (i + list.len - 1) % list.len;
        const item = list[i];
        if (current) |key| if (std.meta.eql(key, item.hit)) continue;
        const eligible = switch (item.stop) {
            .skip => false,
            .normal => step.scope == .tab,
            .group => step.scope == .group,
            .selected => true,
        };
        if (eligible) return item;
    }
    return null;
}

test "clipping blocks pointer hits but not keyboard navigation to scrolled content" {
    const box = draw.Rect{ .x = 10, .y = 10, .w = 60, .h = 60 };
    const list = [_]Target(u8){
        .{ .rect = box, .hit = 1, .stop = .group },
        .{ .rect = box, .hit = 2, .stop = .selected },
        .{ .rect = box, .hit = 3, .clip = .{ .rect = box, .radius = 10 } },
    };
    try std.testing.expectEqual(@as(u8, 2), hitTest(u8, &list, .{ .x = 10, .y = 10 }).?);
    try std.testing.expectEqual(@as(u8, 3), hitTest(u8, &list, .{ .x = 20, .y = 20 }).?);
    try std.testing.expectEqual(@as(u8, 2), traverse(u8, &list, null, .{}).?.hit);
    try std.testing.expectEqual(@as(u8, 1), traverse(u8, &list, 2, .{ .scope = .group }).?.hit);
    try std.testing.expectEqual(@as(u8, 3), traverse(u8, &list, 2, .{}).?.hit);
}
