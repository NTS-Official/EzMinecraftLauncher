const std = @import("std");

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1.0,

    pub fn hex(rgb: u32) Color {
        return .{
            .r = @as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0,
            .g = @as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0,
            .b = @as(f32, @floatFromInt(rgb & 0xFF)) / 255.0,
        };
    }

    pub fn withAlpha(self: Color, alpha: f32) Color {
        var out = self;
        out.a = alpha;
        return out;
    }
};

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.right() and py >= self.y and py < self.bottom();
    }

    pub fn inset(self: Rect, d: f32) Rect {
        return .{ .x = self.x + d, .y = self.y + d, .w = self.w - 2 * d, .h = self.h - 2 * d };
    }
};

pub const Point = struct {
    x: f32,
    y: f32,
};

pub const Align = enum { left, center, right };

/// Which font family a run of text uses. `ui` and `display` are the two
/// Segoe UI Variable optical sizes Windows 11 uses; `mono` is for logs.
pub const Family = enum { ui, display, mono, icon, small };

pub const TextOpts = struct {
    size: f32 = 13,
    color: Color = Color.hex(0xEDEDED),
    alignment: Align = .left,
    vcenter: bool = true,
    bold: bool = false,
    family: Family = .ui,
    clip: bool = true,
};

pub const FontStyle = struct { size: f32, bold: bool, family: Family };

pub fn intersection(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(a.right(), b.right()) - x), .h = @max(0, @min(a.bottom(), b.bottom()) - y) };
}

pub fn topLeftRadius(rect: Rect, radius: f32) f32 {
    return @max(0, @min(radius, @min(rect.w, rect.h) / 2));
}

test "fractional clip intersections cannot extend outside either parent" {
    const a: Rect = .{ .x = 1.5, .y = -1, .w = 10, .h = 12 };
    const b: Rect = .{ .x = 0, .y = 2, .w = 4, .h = 22 };
    try std.testing.expectEqual(Rect{ .x = 1.5, .y = 2, .w = 2.5, .h = 9 }, intersection(a, b));
    try std.testing.expectEqual(@as(f32, 0), intersection(b, .{ .x = 9, .y = 1, .w = 2, .h = 3 }).w);
}

test "colour hex unpacks channels and keeps alpha opaque" {
    const color = Color.hex(0x1F6FEB);
    try std.testing.expectApproxEqAbs(@as(f32, 0x1F) / 255.0, color.r, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0x6F) / 255.0, color.g, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0xEB) / 255.0, color.b, 1e-6);
    try std.testing.expectEqual(@as(f32, 1.0), color.a);
    try std.testing.expectEqual(@as(f32, 0.5), color.withAlpha(0.5).a);
}

test "rect helpers stay consistent" {
    const r = Rect{ .x = 10, .y = 20, .w = 100, .h = 40 };
    try std.testing.expectEqual(@as(f32, 110), r.right());
    try std.testing.expectEqual(@as(f32, 60), r.bottom());
    try std.testing.expect(r.contains(10, 20));
    try std.testing.expect(!r.contains(110, 60));
    const inner = r.inset(4);
    try std.testing.expectEqual(@as(f32, 14), inner.x);
    try std.testing.expectEqual(@as(f32, 92), inner.w);
}
