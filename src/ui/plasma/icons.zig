const d = @import("linux").draw;
const Page = @import("model.zig").Page;
pub fn icon(b: *d.Batch, page: Page, x: f32, y: f32, c: u32) void {
    const paths: []const [4]f32 = switch (page) {
        .play => &.{ .{ 5, 3, 18, 11 }, .{ 18, 11, 5, 19 }, .{ 5, 19, 5, 3 } },
        .manage => &.{ .{ 2, 6, 20, 6 }, .{ 2, 16, 20, 16 }, .{ 7, 3, 7, 9 }, .{ 15, 13, 15, 19 } },
        .downloads => &.{ .{ 11, 2, 11, 14 }, .{ 6, 9, 11, 14 }, .{ 16, 9, 11, 14 }, .{ 3, 15, 3, 19 }, .{ 3, 19, 19, 19 }, .{ 19, 19, 19, 15 } },
        .accounts => &.{ .{ 3, 19, 4, 15 }, .{ 4, 15, 8, 13 }, .{ 8, 13, 14, 13 }, .{ 14, 13, 18, 15 }, .{ 18, 15, 19, 19 } },
        .debug => &.{ .{ 3, 5, 9, 11 }, .{ 9, 11, 3, 17 }, .{ 11, 17, 19, 17 } },
        .about => &.{ .{ 11, 10, 11, 16 }, .{ 11, 6, 11, 6.5 } },
        .settings => &.{ .{ 11, 1, 11, 4 }, .{ 11, 18, 11, 21 }, .{ 1, 11, 4, 11 }, .{ 18, 11, 21, 11 }, .{ 4, 4, 6, 6 }, .{ 16, 16, 18, 18 }, .{ 4, 18, 6, 16 }, .{ 16, 6, 18, 4 } },
    };
    for (paths) |v| d.line(b, x + v[0], y + v[1], x + v[2], y + v[3], 1.8, c);
    switch (page) {
        .accounts => d.box(b, d.rect(x + 7, y + 2, 8, 8), 4, c, .rim),
        .about => d.box(b, d.rect(x + 1, y + 1, 20, 20), 10, c, .rim),
        .settings => {
            d.box(b, d.rect(x + 4, y + 4, 14, 14), 7, c, .rim);
            d.box(b, d.rect(x + 8, y + 8, 6, 6), 3, c, .rim);
        },
        .play, .manage, .downloads, .debug => {},
    }
}
