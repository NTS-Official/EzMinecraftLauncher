//! GDI text backend for the hybrid CPU painter.
//!
//! `DrawTextW` rasterizes into a scratch 32bpp top-down DIB (white glyphs on a
//! transparent background); its red channel carries the antialiased coverage,
//! which is premultiplied-blended into the CPU surface. The painter's world
//! transform is forwarded to GDI via `SetWorldTransform`, so rotated text (the
//! spinning gear) rasterizes correctly. Measurement uses `GetTextExtentPoint32W`
//! on the widest line, mirroring the D2D layout estimate.

const std = @import("std");

pub const c = @import("win32.zig").c;
const hybrid = @import("hybrid_painter.zig");

const Color = hybrid.Color;
const Rect = hybrid.Rect;
const Family = hybrid.Family;
const TextOpts = hybrid.TextOpts;
const Transform = hybrid.Transform;
const DibSurface = hybrid.DibSurface;

const max_fonts = 24;
const utf16_capacity = 2048;

const FontEntry = struct {
    size: f32,
    bold: bool,
    family: Family,
    font: c.HFONT,
};

/// Scratch state owned by the App; `hybrid_painter.TextBackend` holds a pointer
/// to it as the `context` of the draw/measure function pointers.
pub const Backend = struct {
    mask_dc: c.HDC = null,
    mask_dib: c.HBITMAP = null,
    mask_previous: c.HGDIOBJ = null,
    mask_pixels: ?[*]u32 = null,
    mask_width: u32 = 0,
    mask_height: u32 = 0,
    measure_dc: c.HDC = null,
    fonts: [max_fonts]FontEntry = undefined,
    font_count: usize = 0,
    utf16: [utf16_capacity]u16 = undefined,

    pub fn deinit(self: *Backend) void {
        if (self.mask_previous) |previous| _ = c.SelectObject(self.mask_dc, previous);
        if (self.mask_dib) |dib| _ = c.DeleteObject(dib);
        if (self.mask_dc != null) _ = c.DeleteDC(self.mask_dc);
        if (self.measure_dc != null) _ = c.DeleteDC(self.measure_dc);
        for (self.fonts[0..self.font_count]) |entry| _ = c.DeleteObject(entry.font);
        self.* = .{};
    }

    fn ensureMask(self: *Backend, width: u32, height: u32) bool {
        if (self.mask_dc != null and self.mask_pixels != null and self.mask_width == width and self.mask_height == height) return true;
        self.releaseMask();
        const dc = c.CreateCompatibleDC(null) orelse return false;
        var bitmap_info = std.mem.zeroes(c.BITMAPINFO);
        bitmap_info.bmiHeader.biSize = @sizeOf(c.BITMAPINFOHEADER);
        bitmap_info.bmiHeader.biWidth = @intCast(width);
        bitmap_info.bmiHeader.biHeight = -@as(c.LONG, @intCast(height));
        bitmap_info.bmiHeader.biPlanes = 1;
        bitmap_info.bmiHeader.biBitCount = 32;
        bitmap_info.bmiHeader.biCompression = c.BI_RGB;
        var bits: ?*anyopaque = null;
        const dib = c.CreateDIBSection(dc, &bitmap_info, c.DIB_RGB_COLORS, &bits, null, 0);
        if (dib == null) {
            _ = c.DeleteDC(dc);
            return false;
        }
        const previous = c.SelectObject(dc, dib);
        if (bits == null or previous == null) {
            _ = c.DeleteObject(dib);
            _ = c.DeleteDC(dc);
            return false;
        }
        const pixels: [*]u32 = @ptrCast(@alignCast(bits.?));
        @memset(pixels[0 .. @as(usize, width) * height], 0);
        self.mask_dc = dc;
        self.mask_dib = dib;
        self.mask_previous = previous;
        self.mask_pixels = pixels;
        self.mask_width = width;
        self.mask_height = height;
        return true;
    }

    fn releaseMask(self: *Backend) void {
        if (self.mask_previous) |previous| _ = c.SelectObject(self.mask_dc, previous);
        if (self.mask_dib) |dib| _ = c.DeleteObject(dib);
        if (self.mask_dc != null) _ = c.DeleteDC(self.mask_dc);
        self.mask_dc = null;
        self.mask_dib = null;
        self.mask_previous = null;
        self.mask_pixels = null;
        self.mask_width = 0;
        self.mask_height = 0;
    }

    fn fontFor(self: *Backend, size: f32, bold: bool, family: Family) ?c.HFONT {
        for (self.fonts[0..self.font_count]) |entry| {
            if (entry.size == size and entry.bold == bold and entry.family == family) return entry.font;
        }
        if (self.font_count == max_fonts) return self.fonts[0].font;
        const face: [*:0]const u16 = switch (family) {
            .ui => std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Variable Text"),
            .display => std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Variable Display"),
            .mono => std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"),
            .icon => std.unicode.utf8ToUtf16LeStringLiteral("Segoe Fluent Icons"),
        };
        const font = c.CreateFontW(
            -@as(c_int, @intFromFloat(@max(@round(size), 1))),
            0,
            0,
            0,
            if (bold) c.FW_SEMIBOLD else c.FW_NORMAL,
            0,
            0,
            0,
            c.DEFAULT_CHARSET,
            c.OUT_TT_PRECIS,
            c.CLIP_DEFAULT_PRECIS,
            c.ANTIALIASED_QUALITY,
            c.DEFAULT_PITCH | c.FF_DONTCARE,
            face,
        );
        if (font == null) return null;
        self.fonts[self.font_count] = .{ .size = size, .bold = bold, .family = family, .font = font };
        self.font_count += 1;
        return font;
    }

    fn measureContext(self: *Backend) ?c.HDC {
        if (self.measure_dc != null) return self.measure_dc;
        self.measure_dc = c.CreateCompatibleDC(null);
        return self.measure_dc;
    }
};

/// `hybrid_painter.TextDrawFn`: rasterizes one run into the scratch mask and
/// blends the coverage into the surface. `clip` is the painter's current clip
/// stack intersection in device space.
pub fn draw(
    context: ?*anyopaque,
    surface: DibSurface,
    text_value: []const u8,
    rect: Rect,
    opts: TextOpts,
    transform: Transform,
    clip: Rect,
) void {
    const self: *Backend = @ptrCast(@alignCast(context orelse return));
    if (surface.width == 0 or surface.height == 0 or surface.pixels.len < @as(usize, surface.width) * surface.height) return;
    if (rect.w <= 0 or rect.h <= 0) return;
    const font = self.fontFor(opts.size, opts.bold, opts.family) orelse return;
    const utf16_len = std.unicode.utf8ToUtf16Le(self.utf16[0..self.utf16.len], text_value) catch return;
    if (utf16_len == 0) return;
    if (!self.ensureMask(surface.width, surface.height)) return;

    // Sample region in device space: transformed rect ∩ current clip ∩ surface.
    const bounds = clampBounds(intersectRects(transformBounds(transform, rect), clip), surface.width, surface.height);
    if (bounds.left >= bounds.right or bounds.top >= bounds.bottom) return;
    const mask_pixels = self.mask_pixels.?;
    clearMask(mask_pixels, surface.width, bounds);

    const inverse = invert(transform) orelse return;
    const saved = c.SaveDC(self.mask_dc);
    defer _ = c.RestoreDC(self.mask_dc, saved);
    _ = c.SetGraphicsMode(self.mask_dc, c.GM_ADVANCED);
    _ = c.SetWorldTransform(self.mask_dc, &toGdiTransform(transform));
    _ = c.SelectObject(self.mask_dc, font);
    _ = c.SetBkMode(self.mask_dc, c.TRANSPARENT);
    _ = c.SetTextColor(self.mask_dc, 0x00ffffff);
    var draw_rect = c.RECT{
        .left = @intFromFloat(rect.x),
        .top = @intFromFloat(rect.y),
        .right = @intFromFloat(rect.right()),
        .bottom = @intFromFloat(rect.bottom()),
    };
    var flags: c.UINT = c.DT_NOPREFIX;
    flags |= switch (opts.alignment) {
        .left => c.DT_LEFT,
        .center => c.DT_CENTER,
        .right => c.DT_RIGHT,
    };
    if (!opts.clip) flags |= c.DT_NOCLIP;
    if (opts.vcenter and std.mem.indexOfScalar(u16, self.utf16[0..utf16_len], '\n') == null) {
        flags |= c.DT_SINGLELINE | c.DT_VCENTER;
    } else {
        flags |= c.DT_WORDBREAK;
    }
    _ = c.DrawTextW(self.mask_dc, &self.utf16, @intCast(utf16_len), &draw_rect, flags);

    for (bounds.top..bounds.bottom) |pixel_y| {
        const row = pixel_y * surface.width;
        for (bounds.left..bounds.right) |pixel_x| {
            const local = inversePoint(inverse, @as(f32, @floatFromInt(pixel_x)) + 0.5, @as(f32, @floatFromInt(pixel_y)) + 0.5) orelse continue;
            if (!rect.contains(local[0], local[1])) continue;
            const coverage = @as(f32, @floatFromInt((mask_pixels[row + pixel_x] >> 16) & 0xff)) / 255.0;
            if (coverage <= 0) continue;
            const destination = &surface.pixels[row + pixel_x];
            destination.* = blendCoverage(destination.*, opts.color, coverage);
        }
    }
}

/// `hybrid_painter.TextMeasureFn`: widest line via GetTextExtentPoint32W.
pub fn measure(context: ?*anyopaque, text_value: []const u8, size: f32, bold: bool, family: Family) f32 {
    const self: *Backend = @ptrCast(@alignCast(context orelse return 0));
    const dc = self.measureContext() orelse return 0;
    const font = self.fontFor(size, bold, family) orelse return 0;
    const utf16_len = std.unicode.utf8ToUtf16Le(self.utf16[0..self.utf16.len], text_value) catch return 0;
    if (utf16_len == 0) return 0;
    const saved = c.SaveDC(dc);
    defer _ = c.RestoreDC(dc, saved);
    _ = c.SelectObject(dc, font);
    var maximum: c.LONG = 0;
    var line_start: usize = 0;
    var index: usize = 0;
    while (index <= utf16_len) : (index += 1) {
        if (index != utf16_len and self.utf16[index] != '\n') continue;
        var measured = std.mem.zeroes(c.SIZE);
        if (c.GetTextExtentPoint32W(dc, &self.utf16[line_start], @intCast(index - line_start), &measured) != 0) {
            maximum = @max(maximum, measured.cx);
        }
        line_start = index + 1;
    }
    return @floatFromInt(maximum);
}

/// Premultiplied-over blend of a straight-alpha source weighted by coverage.
fn blendCoverage(destination: u32, color: Color, coverage: f32) u32 {
    const source_alpha = std.math.clamp(color.a * coverage, 0, 1);
    const alpha: u32 = @intFromFloat(source_alpha * 255.0 + 0.5);
    if (alpha == 0) return destination;
    const source_red: u32 = @intFromFloat(std.math.clamp(color.r, 0, 1) * @as(f32, @floatFromInt(alpha)) + 0.5);
    const source_green: u32 = @intFromFloat(std.math.clamp(color.g, 0, 1) * @as(f32, @floatFromInt(alpha)) + 0.5);
    const source_blue: u32 = @intFromFloat(std.math.clamp(color.b, 0, 1) * @as(f32, @floatFromInt(alpha)) + 0.5);
    const source = source_blue | (source_green << 8) | (source_red << 16) | (alpha << 24);
    const inverse_alpha = 255 - alpha;
    const blue = (source & 0xFF) + (((destination & 0xFF) * inverse_alpha + 127) / 255);
    const green = ((source >> 8) & 0xFF) + ((((destination >> 8) & 0xFF) * inverse_alpha + 127) / 255);
    const red = ((source >> 16) & 0xFF) + ((((destination >> 16) & 0xFF) * inverse_alpha + 127) / 255);
    const output_alpha = alpha + (((destination >> 24) * inverse_alpha + 127) / 255);
    return blue | (green << 8) | (red << 16) | (output_alpha << 24);
}

fn transformBounds(matrix: Transform, rect: Rect) Rect {
    const points = [_][2]f32{
        applyPoint(matrix, rect.x, rect.y),
        applyPoint(matrix, rect.right(), rect.y),
        applyPoint(matrix, rect.right(), rect.bottom()),
        applyPoint(matrix, rect.x, rect.bottom()),
    };
    var left = points[0][0];
    var top = points[0][1];
    var right = points[0][0];
    var bottom = points[0][1];
    for (points[1..]) |point| {
        left = @min(left, point[0]);
        top = @min(top, point[1]);
        right = @max(right, point[0]);
        bottom = @max(bottom, point[1]);
    }
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

fn applyPoint(matrix: Transform, point_x: f32, point_y: f32) [2]f32 {
    return .{
        matrix.m11 * point_x + matrix.m21 * point_y + matrix.dx,
        matrix.m12 * point_x + matrix.m22 * point_y + matrix.dy,
    };
}

fn inversePoint(matrix: Transform, point_x: f32, point_y: f32) ?[2]f32 {
    const determinant = matrix.m11 * matrix.m22 - matrix.m12 * matrix.m21;
    if (@abs(determinant) < 0.00001) return null;
    const translated_x = point_x - matrix.dx;
    const translated_y = point_y - matrix.dy;
    return .{
        (matrix.m22 * translated_x - matrix.m21 * translated_y) / determinant,
        (-matrix.m12 * translated_x + matrix.m11 * translated_y) / determinant,
    };
}

fn invert(matrix: Transform) ?Transform {
    const determinant = matrix.m11 * matrix.m22 - matrix.m12 * matrix.m21;
    if (@abs(determinant) < 0.00001) return null;
    const inverse = 1 / determinant;
    return .{
        .m11 = matrix.m22 * inverse,
        .m12 = -matrix.m12 * inverse,
        .m21 = -matrix.m21 * inverse,
        .m22 = matrix.m11 * inverse,
        .dx = (matrix.m21 * matrix.dy - matrix.m22 * matrix.dx) * inverse,
        .dy = (matrix.m12 * matrix.dx - matrix.m11 * matrix.dy) * inverse,
    };
}

fn intersectRects(first: Rect, second: Rect) Rect {
    const left = @max(first.x, second.x);
    const top = @max(first.y, second.y);
    const right = @min(first.right(), second.right());
    const bottom = @min(first.bottom(), second.bottom());
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

const Bounds = struct { left: u32, top: u32, right: u32, bottom: u32 };

fn clampBounds(rect: Rect, width: u32, height: u32) Bounds {
    return .{
        .left = @intCast(@max(@as(i32, @intFromFloat(@floor(rect.x))), 0)),
        .top = @intCast(@max(@as(i32, @intFromFloat(@floor(rect.y))), 0)),
        .right = @intCast(@min(@as(i32, @intFromFloat(@ceil(rect.right()))), @as(i32, @intCast(width)))),
        .bottom = @intCast(@min(@as(i32, @intFromFloat(@ceil(rect.bottom()))), @as(i32, @intCast(height)))),
    };
}

fn clearMask(pixels: [*]u32, width: u32, bounds: Bounds) void {
    for (bounds.top..bounds.bottom) |pixel_y| {
        @memset(pixels[pixel_y * width + bounds.left .. pixel_y * width + bounds.right], 0);
    }
}

fn toGdiTransform(matrix: Transform) c.XFORM {
    return .{
        .eM11 = matrix.m11,
        .eM12 = matrix.m12,
        .eM21 = matrix.m21,
        .eM22 = matrix.m22,
        .eDx = matrix.dx,
        .eDy = matrix.dy,
    };
}

test "coverage blend keeps premultiplied alpha monotonic" {
    const blended = blendCoverage(0, Color.hex(0x204060).withAlpha(0.5), 1);
    try std.testing.expect((blended >> 24) > 120);
    try std.testing.expect(((blended >> 16) & 0xff) > ((blended >> 8) & 0xff));
}

test "matrix inverse restores rotated point" {
    const radians: f32 = std.math.pi / 4.0;
    const matrix = Transform{
        .m11 = @cos(radians),
        .m12 = @sin(radians),
        .m21 = -@sin(radians),
        .m22 = @cos(radians),
        .dx = 20,
        .dy = 30,
    };
    const local = inversePoint(invert(matrix).?, 3, 7);
    const restored = applyPoint(matrix, local.?[0], local.?[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 3), restored[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), restored[1], 0.0001);
}
