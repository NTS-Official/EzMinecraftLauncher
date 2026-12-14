//! Launcher page arrangements. All common surface, scrolling and item metrics live in fluent.
const std = @import("std");
const Rect = @import("fluent").draw.Rect;

pub const Settings = struct { appearance: Rect, account: Rect, game: Rect, java: Rect, diagnostics: Rect, extent: f32 };

pub fn settings(body: Rect, scale: f32) Settings {
    const gap = 12 * scale;
    const single = body.w < 748 * scale;
    const width = if (single) body.w else (body.w - gap) / 2;
    const heights = [_]f32{ 232, 104, 236, 220, 172 };
    var cards: [heights.len]Rect = undefined;
    var x = body.x;
    var y = body.y;
    for (heights, &cards, 0..) |height, *card, i| {
        if (!single and i == 3) {
            x += width + gap;
            y = body.y;
        }
        card.* = .{ .x = x, .y = y, .w = width, .h = height * scale };
        y = card.bottom() + gap;
    }
    return .{ .appearance = cards[0], .account = cards[1], .game = cards[2], .java = cards[3], .diagnostics = cards[4], .extent = @max(cards[2].bottom(), cards[4].bottom()) - body.y };
}

pub const MasterDetail = struct { list: Rect, detail: Rect, extent: f32 };

pub fn masterDetail(body: Rect, scale: f32) MasterDetail {
    const gap = 12 * scale;
    const stacked = body.w < 610 * scale;
    const list_w = if (stacked) body.w else @min(320 * scale, body.w * 0.42);
    const list_h = if (stacked) 196 * scale else @max(body.h, 372 * scale);
    const list = Rect{ .x = body.x, .y = body.y, .w = list_w, .h = list_h };
    const detail = if (stacked) Rect{
        .x = body.x,
        .y = list.bottom() + gap,
        .w = body.w,
        .h = @max(372 * scale, body.h - gap - list_h),
    } else Rect{ .x = list.right() + gap, .y = body.y, .w = body.w - list_w - gap, .h = list_h };
    return .{ .list = list, .detail = detail, .extent = detail.bottom() - body.y };
}

test "narrow layouts reserve enough scroll extent to reach every card" {
    const narrow = Rect{ .x = 16, .y = 96, .w = 360, .h = 400 };
    const cards = settings(narrow, 1);
    try std.testing.expect(cards.java.y > cards.game.bottom());
    try std.testing.expectEqual(cards.diagnostics.bottom(), narrow.y + cards.extent);
    const split = masterDetail(narrow, 1);
    try std.testing.expect(split.list.bottom() < split.detail.y);
    try std.testing.expectEqual(split.detail.bottom(), narrow.y + split.extent);
}
