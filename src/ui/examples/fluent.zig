//! A standalone Fluent consumer; the host owns the window, input and render target.
const std = @import("std");
const ui = @import("fluent");
const nav = ui.navigation;

pub const Model = struct {
    rail: nav.State = .{},
    items: [2]nav.Item = .{ .{ .icon = "\u{e8b7}", .label = "Library" }, .{ .icon = "\u{e7c3}", .label = "Notes" } },
};

/// Called between draw.begin and draw.end. The host sets view.selected from its input.
pub fn paint(r: *ui.draw.Renderer, th: *const ui.theme.Theme, model: *Model, view: nav.View) void {
    if (view.style == .top) nav.measure(r, &model.items, view.scale);
    const layout = nav.arrange(&model.rail, view, &model.items);
    const u = view.scale;
    const page = layout.surface.inner.rect.inset(24 * u);
    ui.frame.begin(r, th, layout.surface);
    const title = ui.draw.Rect{ .x = page.x, .y = page.y, .w = page.w, .h = 40 * u };
    const selected = view.selected orelse 0;
    ui.widgets.label(r, th, title, if (selected == 1) "Notes" else "Library", ui.tokens.typography.title, ui.theme.color(th.palette.text_primary), u, .left);
    if (selected == 1) {
        const editor = ui.draw.Rect{ .x = page.x, .y = page.y + 56 * u, .w = @max(0, page.w - 120 * u), .h = 160 * u };
        ui.widgets.card(r, th, editor, u, false);
        ui.widgets.label(r, th, editor.inset(16 * u), "Write something memorable", ui.tokens.typography.body, ui.theme.color(th.palette.text_secondary), u, .left);
        ui.widgets.button(r, th, .{ .x = page.x, .y = page.y + 232 * u, .w = 100 * u, .h = 32 * u }, "Save note", .accent, .{}, u);
    } else {
        const card_w = @max(0, (page.w - 16 * u) / 2);
        for (0..2) |i| {
            const x = page.x + @as(f32, @floatFromInt(i)) * (card_w + 16 * u);
            const card = ui.draw.Rect{ .x = x, .y = page.y + 56 * u, .w = card_w, .h = 110 * u };
            ui.widgets.card(r, th, card, u, false);
            ui.widgets.label(r, th, card.inset(16 * u), if (i == 0) "Recent items" else "Collections", ui.tokens.typography.body_strong, ui.theme.color(th.palette.text_primary), u, .left);
        }
        ui.widgets.progressBar(r, th, .{ .x = page.x, .y = page.y + 190 * u, .w = @min(page.w, 280 * u), .h = 8 * u }, 0.65, u);
    }
    ui.frame.end(r);
    nav.paint(r, th, &model.rail, .{ .items = &model.items, .layout = layout, .now_ms = view.now_ms });
}

test "two pages render different content through WARP" {
    const width = 640;
    const height = 360;
    const pixels = try std.testing.allocator.alloc([4]u8, width * height * 2);
    defer std.testing.allocator.free(pixels);
    const surface = try ui.render_test.initSurface(width, height);
    defer ui.render_test.deinitSurface(surface);
    const bounds: ui.draw.Rect = .{ .x = 0, .y = 0, .w = width, .h = height };
    var renderer = try ui.draw.initOffscreen(surface.device, surface.context, surface.image, bounds);
    defer ui.draw.deinit(&renderer);
    const accent = ui.tokens.Accent.fromBase(ui.tokens.default_accent);
    const theme: ui.theme.Theme = .{ .mode = .dark, .accent_shades = accent, .palette = ui.tokens.palette(.dark, accent) };
    var model: Model = .{};
    var view: nav.View = .{ .bounds = bounds, .scale = 1, .style = .left, .selected = 0, .now_ms = 0, .motion = .reduced, .dimensions = .{ .compact_at = 0, .expanded_at = 0 } };
    for (0..2) |i| {
        view.selected = i;
        try ui.draw.begin(&renderer, ui.draw.Color.hex(0x202020));
        paint(&renderer, &theme, &model, view);
        try ui.draw.end(&renderer);
        try ui.render_test.readSurface(surface, pixels[i * width * height ..][0 .. width * height]);
        try std.testing.expectEqual(i, model.rail.selected.?);
        try std.testing.expect(model.items[i].rect != null);
    }
    const first = pixels[0 .. width * height];
    const second = pixels[width * height ..];
    var changed: usize = 0;
    for (0..height) |y| for (0..width) |x| {
        if (x > 300 and y > 50 and !std.mem.eql(u8, &first[y * width + x], &second[y * width + x])) changed += 1;
    };
    try std.testing.expect(changed > 3000);
    try std.testing.expectEqualSlices(u8, &first[width * 340 + 630], &second[width * 340 + 630]);
}

test "the host can replace the page tree and navigate without any launcher imports" {
    std.testing.refAllDecls(@This());
    var model: Model = .{};
    var view: nav.View = .{ .bounds = .{ .x = 0, .y = 0, .w = 1100, .h = 720 }, .style = .left, .scale = 1, .now_ms = 0, .selected = 0 };
    const left = nav.arrange(&model.rail, view, &model.items);
    try std.testing.expect(model.items[1].rect.?.contains(22, 60));
    view.style = .top;
    view.selected = 1;
    const top = nav.arrange(&model.rail, view, &model.items);
    try std.testing.expect(top.surface.bounds.w > left.surface.bounds.w);
    try std.testing.expectEqual(@as(usize, 1), model.rail.selected.?);
}
