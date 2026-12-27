//! Pure pixel-sampling helpers shared by the Linux preview and its tests.
const std = @import("std");

pub const Sample = struct {
    y: f32,
    rgb: [3]u8,
};

/// Convert a normalized center-line coordinate into an OpenGL framebuffer row.
pub fn pixelRow(width: c_int, height: c_int, y: f32) c_int {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    const scale: f32 = @floatFromInt(@min(width, height));
    return @intFromFloat((@as(f32, @floatFromInt(height)) + y * scale) * 0.5);
}

test "normalized center-line samples map to framebuffer rows" {
    try std.testing.expectEqual(@as(c_int, 25), pixelRow(800, 500, -0.90));
    try std.testing.expectEqual(@as(c_int, 170), pixelRow(800, 500, -0.32));
    try std.testing.expectEqual(@as(c_int, 215), pixelRow(800, 500, -0.14));
    try std.testing.expectEqual(@as(c_int, 297), pixelRow(800, 500, 0.19));
}

test "portrait samples scale by width and stay centered on odd framebuffers" {
    try std.testing.expectEqual(@as(c_int, 116), pixelRow(361, 557, -0.90));
    try std.testing.expectEqual(@as(c_int, 220), pixelRow(361, 557, -0.32));
    try std.testing.expectEqual(@as(c_int, 253), pixelRow(361, 557, -0.14));
    try std.testing.expectEqual(@as(c_int, 312), pixelRow(361, 557, 0.19));
}
