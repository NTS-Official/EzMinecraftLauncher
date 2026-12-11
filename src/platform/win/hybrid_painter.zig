//! CPU/GDI-friendly hybrid painter.
//!
//! The surface is a reusable BGRA8 premultiplied DIB-compatible pixel buffer.
//! A caller may install a surface sink for GDI, Direct2D, or another upload
//! path. The painter itself never paints opaque pixels over the whole window;
//! alpha zero remains transparent so the composition host can show Mica.

const std = @import("std");

pub const c = @import("win32.zig").c;
const host = @import("host.zig");

pub fn windowDpi(hwnd: c.HWND) u32 {
    const dpi = c.GetDpiForWindow(hwnd);
    return if (dpi == 0) 96 else dpi;
}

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
        var result = self;
        result.a = alpha;
        return result;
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

    pub fn inset(self: Rect, amount: f32) Rect {
        return .{ .x = self.x + amount, .y = self.y + amount, .w = self.w - 2 * amount, .h = self.h - 2 * amount };
    }
};

pub const Align = enum { left, center, right };
pub const Family = enum { ui, display, mono, icon };

pub const Point = struct {
    x: f32,
    y: f32,
};

pub const TextOpts = struct {
    size: f32 = 13,
    color: Color = Color.hex(0xEDEDED),
    alignment: Align = .left,
    vcenter: bool = true,
    bold: bool = false,
    family: Family = .ui,
    clip: bool = true,
};

pub const PixelFormat = enum { bgra8_premultiplied };

/// The layout expected by CreateDIBSection, UpdateLayeredWindow, and the
/// Direct2D BGRA premultiplied upload path used by the platform layer.
pub const DibSurface = struct {
    width: u32,
    height: u32,
    stride: usize,
    format: PixelFormat,
    pixels: []u32,
};

pub const TextDrawFn = *const fn (
    context: ?*anyopaque,
    surface: DibSurface,
    text_value: []const u8,
    rect: Rect,
    opts: TextOpts,
    transform: Transform,
    /// Painter clip-stack intersection in device space.
    clip: Rect,
) void;

pub const TextMeasureFn = *const fn (
    context: ?*anyopaque,
    text_value: []const u8,
    size: f32,
    bold: bool,
    family: Family,
) f32;

pub const TextBackend = struct {
    context: ?*anyopaque = null,
    draw: ?TextDrawFn = null,
    measure: ?TextMeasureFn = null,
};

pub const SurfaceSinkFn = *const fn (context: ?*anyopaque, surface: DibSurface) void;

pub const SurfaceSink = struct {
    context: ?*anyopaque = null,
    present: ?SurfaceSinkFn = null,
};

pub const Transform = struct {
    m11: f32 = 1,
    m12: f32 = 0,
    m21: f32 = 0,
    m22: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,

    pub const identity: Transform = .{};

    fn apply(self: Transform, point_x: f32, point_y: f32) [2]f32 {
        return .{
            self.m11 * point_x + self.m21 * point_y + self.dx,
            self.m12 * point_x + self.m22 * point_y + self.dy,
        };
    }

    fn inversePoint(self: Transform, point_x: f32, point_y: f32) ?[2]f32 {
        const determinant = self.m11 * self.m22 - self.m12 * self.m21;
        if (@abs(determinant) < 0.00001) return null;
        const translated_x = point_x - self.dx;
        const translated_y = point_y - self.dy;
        return .{
            (self.m22 * translated_x - self.m21 * translated_y) / determinant,
            (-self.m12 * translated_x + self.m11 * translated_y) / determinant,
        };
    }
};

const max_dimension: u32 = 8192;
const max_clip_depth = 16;
const max_opacities = 2;
const max_contours = 4;
const max_contour_points = 1024;
const max_scanline_crossings = 128;
const max_surface_pixels: u64 = @as(u64, max_dimension) * max_dimension;

pub const Renderer = struct {
    composition: *host.Composition,
    surface_pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    in_frame: bool = false,
    clip_stack: [max_clip_depth]Rect = undefined,
    clip_depth: usize = 0,
    transform: Transform = .identity,
    text_backend: TextBackend = .{},
    surface_sink: SurfaceSink = .{},
    /// Full-surface snapshots for group opacity, allocated on first use; the
    /// painter composites them back at the requested alpha on `popOpacity`.
    opacity_buffers: [max_opacities][]u32 = @splat(&.{}),
    opacity_stack: [max_opacities]f32 = undefined,
    opacity_top: usize = 0,

    pub fn init(composition: *host.Composition) !Renderer {
        var renderer = Renderer{ .composition = composition };
        try renderer.resize(composition.width, composition.height);
        return renderer;
    }

    pub fn resize(self: *Renderer, width: u32, height: u32) !void {
        if (width > max_dimension or height > max_dimension) return error.SurfaceTooLarge;
        const pixel_count_u64 = @as(u64, width) * @as(u64, height);
        if (pixel_count_u64 > max_surface_pixels) return error.SurfaceTooLarge;

        const pixel_count: usize = @intCast(pixel_count_u64);
        const new_pixels = try std.heap.c_allocator.alloc(u32, pixel_count);
        if (self.surface_pixels.len != 0) std.heap.c_allocator.free(self.surface_pixels);
        self.surface_pixels = new_pixels;
        self.freeOpacityBuffers();
        self.width = width;
        self.height = height;
        self.clip_depth = 0;
        self.opacity_top = 0;
        self.transform = .identity;
        self.in_frame = false;
        clearSurface(self.surface_pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    }

    pub fn deinit(self: *Renderer) void {
        if (self.surface_pixels.len != 0) std.heap.c_allocator.free(self.surface_pixels);
        self.surface_pixels = &.{};
        self.freeOpacityBuffers();
        self.width = 0;
        self.height = 0;
        self.clip_depth = 0;
        self.in_frame = false;
    }

    pub fn beforeResize(self: *Renderer) void {
        self.in_frame = false;
        self.clip_depth = 0;
    }

    pub fn afterResize(self: *Renderer) void {
        self.resize(self.composition.width, self.composition.height) catch |err| {
            std.log.warn("hybrid painter: 重建 CPU 画布失败: {s}", .{@errorName(err)});
        };
    }

    pub fn hasTarget(self: *Renderer) bool {
        return self.width != 0 and self.height != 0 and self.surface_pixels.len != 0;
    }

    pub fn setTextBackend(self: *Renderer, backend: TextBackend) void {
        self.text_backend = backend;
    }

    pub fn setSurfaceSink(self: *Renderer, sink: SurfaceSink) void {
        self.surface_sink = sink;
    }

    pub fn surface(self: *Renderer) DibSurface {
        return .{
            .width = self.width,
            .height = self.height,
            .stride = @as(usize, self.width) * @sizeOf(u32),
            .format = .bgra8_premultiplied,
            .pixels = self.surface_pixels,
        };
    }

    pub fn begin(self: *Renderer, background: Color) void {
        if (!self.hasTarget()) return;
        clearSurface(self.surface_pixels, background);
        self.clip_depth = 0;
        self.transform = .identity;
        self.in_frame = true;
    }

    pub fn end(self: *Renderer) bool {
        self.in_frame = false;
        return self.hasTarget();
    }

    pub fn present(self: *Renderer) void {
        if (self.surface_sink.present) |sink| sink(self.surface_sink.context, self.surface());
        self.composition.present();
    }

    pub fn fillRect(self: *Renderer, rect: Rect, color: Color) void {
        self.paintShape(rect, color, false, 0, false);
    }

    pub fn fillRound(self: *Renderer, rect: Rect, radius: f32, color: Color) void {
        self.paintShape(rect, color, true, radius, false);
    }

    pub fn fillRoundTopLeft(self: *Renderer, rect: Rect, radius: f32, color: Color) void {
        self.paintShape(rect, color, true, radius, true);
    }

    pub fn strokeRound(self: *Renderer, rect: Rect, radius: f32, color: Color, width: f32) void {
        if (!self.hasTarget() or width <= 0) return;
        const outer = rect;
        const inner = rect.inset(width);
        const outer_radius = @max(radius, 0);
        const inner_radius = @max(radius - width, 0);
        self.paintShapeWithTest(outer, color, true, outer_radius, false, struct {
            fn contains(point_x: f32, point_y: f32, bounds: Rect, round_radius: f32, _: bool) bool {
                return roundedContains(bounds, round_radius, point_x, point_y, false);
            }
        }.contains, inner, inner_radius);
    }

    /// Draws a BGRA8 image (rows top-down, straight alpha) scaled to fill
    /// `rect`, clipped to the rounded rectangle. The CPU painter resamples
    /// bilinearly into the surface DIB; edge coverage matches `fillRound`.
    pub fn drawImageRound(self: *Renderer, rect: Rect, radius: f32, pixels: []const u8, img_w: u32, img_h: u32) void {
        if (!self.hasTarget() or rect.w <= 0 or rect.h <= 0) return;
        if (pixels.len < @as(usize, img_w) * @as(usize, img_h) * 4) return;
        const bounds = transformedBounds(self.transform, rect);
        self.forPixels(@floor(bounds.x), @floor(bounds.y), @ceil(bounds.right()), @ceil(bounds.bottom()), struct {
            fn paint(renderer: *Renderer, x: u32, y: u32, source_rect: Rect, round_radius: f32, data: []const u8, width: u32, height: u32) void {
                const pixel_x = @as(f32, @floatFromInt(x)) + 0.5;
                const pixel_y = @as(f32, @floatFromInt(y)) + 0.5;
                const local = renderer.transform.inversePoint(pixel_x, pixel_y) orelse return;
                if (!roundedContains(source_rect, round_radius, local[0], local[1], false)) return;
                const samp_u = clamp01((local[0] - source_rect.x) / @max(source_rect.w, 0.0001));
                const samp_v = clamp01((local[1] - source_rect.y) / @max(source_rect.h, 0.0001));
                renderer.blendAt(x, y, sampleImageBilinear(data, width, height, samp_u, samp_v));
            }
        }.paint, .{ rect, @max(radius, 0), pixels, img_w, img_h });
    }

    pub fn fillVerticalGradient(self: *Renderer, rect: Rect, top: Color, bottom: Color) void {
        self.paintGradient(rect, top, bottom, false, 0);
    }

    pub fn strokeVerticalGradient(self: *Renderer, rect: Rect, radius: f32, top: Color, bottom: Color, width: f32) void {
        if (!self.hasTarget() or width <= 0) return;
        const outer = rect;
        const inner = rect.inset(width);
        const outer_radius = @max(radius, 0);
        const inner_radius = @max(radius - width, 0);
        self.paintGradientRing(outer, inner, outer_radius, inner_radius, top, bottom);
    }

    pub fn line(self: *Renderer, x1: f32, y1: f32, x2: f32, y2: f32, color: Color, width: f32) void {
        if (!self.hasTarget() or width <= 0) return;
        const start = self.transform.apply(x1, y1);
        const end_point = self.transform.apply(x2, y2);
        const half_width = width * 0.5;
        const min_x = @floor(@min(start[0], end_point[0]) - half_width - 1);
        const max_x = @ceil(@max(start[0], end_point[0]) + half_width + 1);
        const min_y = @floor(@min(start[1], end_point[1]) - half_width - 1);
        const max_y = @ceil(@max(start[1], end_point[1]) + half_width + 1);
        const source_pixel = premultiply(color);
        self.forPixels(min_x, min_y, max_x, max_y, struct {
            fn paint(renderer: *Renderer, x: u32, y: u32, packed_color: u32, sx: f32, sy: f32, ex: f32, ey: f32, radius: f32) void {
                if (distanceToSegment(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, sx, sy, ex, ey) <= radius) {
                    renderer.blendAt(x, y, packed_color);
                }
            }
        }.paint, .{ source_pixel, start[0], start[1], end_point[0], end_point[1], half_width });
    }

    pub fn pushClip(self: *Renderer, rect: Rect) void {
        if (self.clip_depth == max_clip_depth) return;
        const transformed = transformedBounds(self.transform, rect);
        const next = if (self.clip_depth == 0)
            transformed
        else
            intersectRects(self.clip_stack[self.clip_depth - 1], transformed);
        self.clip_stack[self.clip_depth] = next;
        self.clip_depth += 1;
    }

    pub fn popClip(self: *Renderer) void {
        if (self.clip_depth != 0) self.clip_depth -= 1;
    }

    fn freeOpacityBuffers(self: *Renderer) void {
        for (&self.opacity_buffers) |*buffer| {
            if (buffer.len != 0) std.heap.c_allocator.free(buffer.*);
            buffer.* = &.{};
        }
    }

    /// Fades everything drawn until `popOpacity`. The CPU painter snapshots the
    /// surface and composites it back at `alpha`, which is what D2D's group
    /// layer does on the GPU; only ever two levels deep.
    pub fn pushOpacity(self: *Renderer, alpha: f32) void {
        if (!self.hasTarget() or self.opacity_top >= max_opacities) return;
        const level = self.opacity_top;
        self.opacity_top += 1;
        const clamped = clamp01(alpha);
        self.opacity_stack[level] = clamped;
        if (clamped >= 0.999) return;

        var buffer = self.opacity_buffers[level];
        if (buffer.len != self.surface_pixels.len) {
            if (buffer.len != 0) std.heap.c_allocator.free(buffer);
            buffer = std.heap.c_allocator.alloc(u32, self.surface_pixels.len) catch {
                self.opacity_stack[level] = 1.0;
                return;
            };
            self.opacity_buffers[level] = buffer;
        }
        @memcpy(buffer, self.surface_pixels);
    }

    pub fn popOpacity(self: *Renderer) void {
        if (self.opacity_top == 0) return;
        self.opacity_top -= 1;
        const level = self.opacity_top;
        const alpha = self.opacity_stack[level];
        if (alpha >= 0.999) return;
        const buffer = self.opacity_buffers[level];
        if (buffer.len != self.surface_pixels.len) return;
        blendGroup(self.surface_pixels, buffer, alpha);
    }

    /// Even-odd scanline fill for a set of closed polygons. The gear silhouette
    /// is two contours (tooth band + hole), the hamburger bars one each; the
    /// D2D renderer fills the same data through a path geometry.
    pub fn fillContours(self: *Renderer, contours: []const []const Point, color: Color) void {
        if (!self.hasTarget()) return;
        var points: [max_contour_points][2]f32 = undefined;
        var contour_starts: [max_contours]usize = undefined;
        var contour_sizes: [max_contours]usize = undefined;
        if (contours.len > contour_starts.len) return;
        var used: usize = 0;
        for (contours, 0..) |contour, index| {
            if (contour.len < 3) return;
            if (used + contour.len > max_contour_points) return;
            contour_starts[index] = used;
            contour_sizes[index] = contour.len;
            for (contour) |point| {
                points[used] = self.transform.apply(point.x, point.y);
                used += 1;
            }
        }
        if (used == 0) return;

        var min_y = points[0][1];
        var max_y = points[0][1];
        for (points[0..used]) |point| {
            min_y = @min(min_y, point[1]);
            max_y = @max(max_y, point[1]);
        }
        const clip = self.currentClip();
        const start_y = clampIndex(@floor(min_y), self.height);
        const end_y = clampIndex(@ceil(max_y), self.height);
        const source_pixel = premultiply(color);

        var y = start_y;
        while (y < end_y) : (y += 1) {
            const scan_y = @as(f32, @floatFromInt(y)) + 0.5;
            if (scan_y < clip.y or scan_y >= clip.bottom()) continue;
            var crossings: [max_scanline_crossings]f32 = undefined;
            var crossing_count: usize = 0;
            for (contours, 0..) |_, index| {
                const start = contour_starts[index];
                const count = contour_sizes[index];
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const a = points[start + i];
                    const b = points[start + (i + 1) % count];
                    if ((a[1] <= scan_y) == (b[1] <= scan_y)) continue;
                    if (crossing_count == max_scanline_crossings) break;
                    crossings[crossing_count] = a[0] + (scan_y - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
                    crossing_count += 1;
                }
            }
            if (crossing_count < 2) continue;
            sortCrossings(crossings[0..crossing_count]);
            var pair: usize = 0;
            while (pair + 1 < crossing_count) : (pair += 2) {
                const span_start = @max(crossings[pair], clip.x);
                const span_end = @min(crossings[pair + 1], clip.right());
                if (span_end <= span_start) continue;
                const first_x = clampIndex(@ceil(span_start - 0.5), self.width);
                const last_x = clampIndex(@floor(span_end - 0.5) + 1, self.width);
                var x = first_x;
                while (x < last_x) : (x += 1) {
                    self.blendAt(x, y, source_pixel);
                }
            }
        }
    }

    pub fn rotateAround(self: *Renderer, cx: f32, cy: f32, degrees: f32) void {
        const radians = degrees * std.math.pi / 180.0;
        const cosine = @cos(radians);
        const sine = @sin(radians);
        self.transform = .{
            .m11 = cosine,
            .m12 = sine,
            .m21 = -sine,
            .m22 = cosine,
            .dx = cx - cosine * cx + sine * cy,
            .dy = cy - sine * cx - cosine * cy,
        };
    }

    pub fn resetTransform(self: *Renderer) void {
        self.transform = .identity;
    }

    pub fn text(self: *Renderer, text_value: []const u8, rect: Rect, opts: TextOpts) void {
        if (!self.hasTarget() or text_value.len == 0) return;
        if (self.text_backend.draw) |draw| {
            draw(self.text_backend.context, self.surface(), text_value, rect, opts, self.transform, self.currentClip());
        }
    }

    pub fn measure(self: *Renderer, text_value: []const u8, size: f32, bold: bool, family: Family) f32 {
        if (self.text_backend.measure) |measure_fn| {
            return measure_fn(self.text_backend.context, text_value, size, bold, family);
        }
        return approximateTextWidth(text_value, size, bold, family);
    }

    fn paintShape(self: *Renderer, rect: Rect, color: Color, rounded: bool, radius: f32, top_left_only: bool) void {
        self.paintShapeWithTest(rect, color, rounded, radius, top_left_only, struct {
            fn contains(point_x: f32, point_y: f32, bounds: Rect, round_radius: f32, top_left: bool) bool {
                if (!top_left) return roundedContains(bounds, round_radius, point_x, point_y, false);
                return roundedTopLeftContains(bounds, round_radius, point_x, point_y);
            }
        }.contains, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 0);
    }

    fn paintShapeWithTest(
        self: *Renderer,
        rect: Rect,
        color: Color,
        rounded: bool,
        radius: f32,
        top_left_only: bool,
        contains_fn: *const fn (f32, f32, Rect, f32, bool) bool,
        hole: Rect,
        hole_radius: f32,
    ) void {
        if (!self.hasTarget() or rect.w <= 0 or rect.h <= 0) return;
        const bounds = transformedBounds(self.transform, rect);
        const source_pixel = premultiply(color);
        self.forPixels(@floor(bounds.x), @floor(bounds.y), @ceil(bounds.right()), @ceil(bounds.bottom()), struct {
            fn paint(
                renderer: *Renderer,
                x: u32,
                y: u32,
                packed_color: u32,
                source_rect: Rect,
                source_radius: f32,
                source_rounded: bool,
                source_top_left: bool,
                test_fn: *const fn (f32, f32, Rect, f32, bool) bool,
                hole_rect: Rect,
                hole_round_radius: f32,
            ) void {
                const pixel_x = @as(f32, @floatFromInt(x)) + 0.5;
                const pixel_y = @as(f32, @floatFromInt(y)) + 0.5;
                const local = renderer.transform.inversePoint(pixel_x, pixel_y) orelse return;
                if (!source_rounded) {
                    if (!source_rect.contains(local[0], local[1])) return;
                } else if (!test_fn(local[0], local[1], source_rect, source_radius, source_top_left)) return;
                if (hole_rect.w > 0 and hole_rect.h > 0 and roundedContains(hole_rect, hole_round_radius, local[0], local[1], false)) return;
                renderer.blendAt(x, y, packed_color);
            }
        }.paint, .{ source_pixel, rect, radius, rounded, top_left_only, contains_fn, hole, hole_radius });
    }

    fn paintGradient(self: *Renderer, rect: Rect, top: Color, bottom: Color, rounded: bool, radius: f32) void {
        if (!self.hasTarget() or rect.w <= 0 or rect.h <= 0) return;
        const bounds = transformedBounds(self.transform, rect);
        self.forPixels(@floor(bounds.x), @floor(bounds.y), @ceil(bounds.right()), @ceil(bounds.bottom()), struct {
            fn paint(renderer: *Renderer, x: u32, y: u32, source_rect: Rect, top_color: Color, bottom_color: Color, is_rounded: bool, round_radius: f32) void {
                const pixel_x = @as(f32, @floatFromInt(x)) + 0.5;
                const pixel_y = @as(f32, @floatFromInt(y)) + 0.5;
                const local = renderer.transform.inversePoint(pixel_x, pixel_y) orelse return;
                if (is_rounded and !roundedContains(source_rect, round_radius, local[0], local[1], false)) return;
                if (!is_rounded and !source_rect.contains(local[0], local[1])) return;
                const factor = clamp01((local[1] - source_rect.y) / @max(source_rect.h, 0.0001));
                renderer.blendAt(x, y, premultiply(lerpColor(top_color, bottom_color, factor)));
            }
        }.paint, .{ rect, top, bottom, rounded, radius });
    }

    fn paintGradientRing(self: *Renderer, outer: Rect, inner: Rect, outer_radius: f32, inner_radius: f32, top: Color, bottom: Color) void {
        if (!self.hasTarget() or outer.w <= 0 or outer.h <= 0) return;
        const bounds = transformedBounds(self.transform, outer);
        self.forPixels(@floor(bounds.x), @floor(bounds.y), @ceil(bounds.right()), @ceil(bounds.bottom()), struct {
            fn paint(renderer: *Renderer, x: u32, y: u32, outer_rect: Rect, inner_rect: Rect, outer_r: f32, inner_r: f32, top_color: Color, bottom_color: Color) void {
                const pixel_x = @as(f32, @floatFromInt(x)) + 0.5;
                const pixel_y = @as(f32, @floatFromInt(y)) + 0.5;
                const local = renderer.transform.inversePoint(pixel_x, pixel_y) orelse return;
                if (!roundedContains(outer_rect, outer_r, local[0], local[1], false)) return;
                if (inner_rect.w > 0 and inner_rect.h > 0 and roundedContains(inner_rect, inner_r, local[0], local[1], false)) return;
                const factor = clamp01((local[1] - outer_rect.y) / @max(outer_rect.h, 0.0001));
                renderer.blendAt(x, y, premultiply(lerpColor(top_color, bottom_color, factor)));
            }
        }.paint, .{ outer, inner, outer_radius, inner_radius, top, bottom });
    }

    fn forPixels(
        self: *Renderer,
        min_x: f32,
        min_y: f32,
        max_x: f32,
        max_y: f32,
        comptime paint: anytype,
        args: anytype,
    ) void {
        const clip = self.currentClip();
        const start_x = clampIndex(min_x, self.width);
        const start_y = clampIndex(min_y, self.height);
        const end_x = clampIndex(max_x, self.width);
        const end_y = clampIndex(max_y, self.height);
        var y = start_y;
        while (y < end_y) : (y += 1) {
            var x = start_x;
            while (x < end_x) : (x += 1) {
                const pixel_x = @as(f32, @floatFromInt(x)) + 0.5;
                const pixel_y = @as(f32, @floatFromInt(y)) + 0.5;
                if (!clip.contains(pixel_x, pixel_y)) continue;
                @call(.auto, paint, .{ self, x, y } ++ args);
            }
        }
    }

    fn currentClip(self: *const Renderer) Rect {
        if (self.clip_depth != 0) return self.clip_stack[self.clip_depth - 1];
        return .{ .x = 0, .y = 0, .w = @floatFromInt(self.width), .h = @floatFromInt(self.height) };
    }

    fn blendAt(self: *Renderer, x: u32, y: u32, source: u32) void {
        const index = @as(usize, y) * self.width + x;
        self.surface_pixels[index] = blendPremultiplied(self.surface_pixels[index], source);
    }
};

fn clearSurface(pixels: []u32, color: Color) void {
    @memset(pixels, premultiply(color));
}

fn premultiply(color: Color) u32 {
    const alpha = channelByte(color.a);
    const red = premultipliedChannel(color.r, alpha);
    const green = premultipliedChannel(color.g, alpha);
    const blue = premultipliedChannel(color.b, alpha);
    return @as(u32, blue) | (@as(u32, green) << 8) | (@as(u32, red) << 16) | (@as(u32, alpha) << 24);
}

fn blendPremultiplied(destination: u32, source: u32) u32 {
    const source_alpha: u32 = source >> 24;
    if (source_alpha == 0) return destination;
    if (source_alpha == 255) return source;
    const inverse_alpha = 255 - source_alpha;
    const blue = (source & 0xFF) + (((destination & 0xFF) * inverse_alpha + 127) / 255);
    const green = ((source >> 8) & 0xFF) + ((((destination >> 8) & 0xFF) * inverse_alpha + 127) / 255);
    const red = ((source >> 16) & 0xFF) + ((((destination >> 16) & 0xFF) * inverse_alpha + 127) / 255);
    const alpha = source_alpha + (((destination >> 24) * inverse_alpha + 127) / 255);
    return blue | (green << 8) | (red << 16) | (alpha << 24);
}

fn blendGroup(pixels: []u32, snapshot: []const u32, alpha: f32) void {
    const weight: u32 = @intFromFloat(clamp01(alpha) * 255.0 + 0.5);
    if (weight == 0) {
        @memcpy(pixels, snapshot);
        return;
    }
    const rest: u32 = 255 - weight;
    for (pixels, snapshot) |*pixel, background| {
        const current = pixel.*;
        pixel.* = (mixByte(background & 0xFF, current & 0xFF, weight, rest)) |
            (mixByte((background >> 8) & 0xFF, (current >> 8) & 0xFF, weight, rest) << 8) |
            (mixByte((background >> 16) & 0xFF, (current >> 16) & 0xFF, weight, rest) << 16) |
            (mixByte(background >> 24, current >> 24, weight, rest) << 24);
    }
}

fn mixByte(background: u32, current: u32, weight: u32, rest: u32) u32 {
    return (background * rest + current * weight + 127) / 255;
}

fn sortCrossings(values: []f32) void {
    var i: usize = 1;
    while (i < values.len) : (i += 1) {
        const value = values[i];
        var j = i;
        while (j > 0 and values[j - 1] > value) : (j -= 1) {
            values[j] = values[j - 1];
        }
        values[j] = value;
    }
}

fn channelByte(value: f32) u32 {
    return @intFromFloat(clamp01(value) * 255.0 + 0.5);
}

fn premultipliedChannel(value: f32, alpha: u32) u32 {
    return @intFromFloat(clamp01(value) * @as(f32, @floatFromInt(alpha)) + 0.5);
}

fn clamp01(value: f32) f32 {
    return @max(0.0, @min(1.0, value));
}

fn lerpColor(top: Color, bottom: Color, factor: f32) Color {
    return .{
        .r = top.r + (bottom.r - top.r) * factor,
        .g = top.g + (bottom.g - top.g) * factor,
        .b = top.b + (bottom.b - top.b) * factor,
        .a = top.a + (bottom.a - top.a) * factor,
    };
}

fn clampIndex(value: f32, limit: u32) u32 {
    if (value <= 0) return 0;
    if (value >= @as(f32, @floatFromInt(limit))) return limit;
    return @intFromFloat(@max(value, 0));
}

fn intersectRects(first: Rect, second: Rect) Rect {
    const left = @max(first.x, second.x);
    const top = @max(first.y, second.y);
    const right = @min(first.right(), second.right());
    const bottom = @min(first.bottom(), second.bottom());
    return .{ .x = left, .y = top, .w = @max(right - left, 0), .h = @max(bottom - top, 0) };
}

/// Bilinear resample of a BGRA8 image (straight alpha, rows top-down). The
/// image must be opaque (alpha 255): the packed word goes straight to
/// `blendAt`, which expects premultiplied source pixels.
fn sampleImageBilinear(data: []const u8, width: u32, height: u32, u: f32, v: f32) u32 {
    const wf = @as(f32, @floatFromInt(width));
    const hf = @as(f32, @floatFromInt(height));
    const fx = @max(0.0, @min(wf - 1.0, u * wf - 0.5));
    const fy = @max(0.0, @min(hf - 1.0, v * hf - 0.5));
    const x0: u32 = @intFromFloat(fx);
    const y0: u32 = @intFromFloat(fy);
    const x1 = @min(x0 + 1, width - 1);
    const y1 = @min(y0 + 1, height - 1);
    const tx: u32 = @intFromFloat((fx - @floor(fx)) * 255.0 + 0.5);
    const ty: u32 = @intFromFloat((fy - @floor(fy)) * 255.0 + 0.5);
    const w00: u32 = (255 - tx) * (255 - ty);
    const w10: u32 = tx * (255 - ty);
    const w01: u32 = (255 - tx) * ty;
    const w11: u32 = tx * ty;
    var packed_value: u32 = 0;
    var shift: u6 = 0;
    while (shift < 32) : (shift += 8) {
        const s00 = dataRead(data, width, x0, y0, shift);
        const s10 = dataRead(data, width, x1, y0, shift);
        const s01 = dataRead(data, width, x0, y1, shift);
        const s11 = dataRead(data, width, x1, y1, shift);
        const mixed = (s00 * w00 + s10 * w10 + s01 * w01 + s11 * w11 + (255 * 255) / 2) / (255 * 255);
        packed_value |= mixed << @as(u5, @intCast(shift));
    }
    const alpha = (packed_value >> 24) & 0xFF;
    const red = (packed_value >> 16) & 0xFF;
    const green = (packed_value >> 8) & 0xFF;
    const blue = packed_value & 0xFF;
    // The source data is straight alpha; the blend stage expects premultiplied.
    const premul = struct {
        inline fn scale(channel: u32, a: u32) u32 {
            return (channel * a + 127) / 255;
        }
    };
    return premul.scale(blue, alpha) | (premul.scale(green, alpha) << 8) | (premul.scale(red, alpha) << 16) | (alpha << 24);
}

fn dataRead(data: []const u8, width: u32, x: u32, y: u32, shift: u6) u32 {
    return @as(u32, data[(@as(usize, y) * width + x) * 4 + (shift / 8)]);
}

fn transformedBounds(transform: Transform, rect: Rect) Rect {
    const points = [4][2]f32{
        transform.apply(rect.x, rect.y),
        transform.apply(rect.right(), rect.y),
        transform.apply(rect.x, rect.bottom()),
        transform.apply(rect.right(), rect.bottom()),
    };
    var min_x = points[0][0];
    var max_x = points[0][0];
    var min_y = points[0][1];
    var max_y = points[0][1];
    for (points[1..]) |point| {
        min_x = @min(min_x, point[0]);
        max_x = @max(max_x, point[0]);
        min_y = @min(min_y, point[1]);
        max_y = @max(max_y, point[1]);
    }
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

fn roundedContains(rect: Rect, radius: f32, px: f32, py: f32, _: bool) bool {
    if (!rect.contains(px, py)) return false;
    const corner_radius = @min(@max(radius, 0), @min(rect.w, rect.h) * 0.5);
    if (corner_radius == 0) return true;
    if (px >= rect.x + corner_radius and px < rect.right() - corner_radius) return true;
    if (py >= rect.y + corner_radius and py < rect.bottom() - corner_radius) return true;
    const center_x = if (px < rect.x + corner_radius) rect.x + corner_radius else rect.right() - corner_radius;
    const center_y = if (py < rect.y + corner_radius) rect.y + corner_radius else rect.bottom() - corner_radius;
    const delta_x = px - center_x;
    const delta_y = py - center_y;
    return delta_x * delta_x + delta_y * delta_y <= corner_radius * corner_radius;
}

fn roundedTopLeftContains(rect: Rect, radius: f32, px: f32, py: f32) bool {
    if (!rect.contains(px, py)) return false;
    const corner_radius = @min(@max(radius, 0), @min(rect.w, rect.h) * 0.5);
    if (corner_radius == 0 or px >= rect.x + corner_radius or py >= rect.y + corner_radius) return true;
    const delta_x = px - (rect.x + corner_radius);
    const delta_y = py - (rect.y + corner_radius);
    return delta_x * delta_x + delta_y * delta_y <= corner_radius * corner_radius;
}

fn distanceToSegment(px: f32, py: f32, x1: f32, y1: f32, x2: f32, y2: f32) f32 {
    const dx = x2 - x1;
    const dy = y2 - y1;
    const length_squared = dx * dx + dy * dy;
    if (length_squared <= 0.00001) return @sqrt((px - x1) * (px - x1) + (py - y1) * (py - y1));
    const factor = clamp01(((px - x1) * dx + (py - y1) * dy) / length_squared);
    const nearest_x = x1 + factor * dx;
    const nearest_y = y1 + factor * dy;
    return @sqrt((px - nearest_x) * (px - nearest_x) + (py - nearest_y) * (py - nearest_y));
}

fn approximateTextWidth(text_value: []const u8, size: f32, bold: bool, family: Family) f32 {
    if (text_value.len == 0 or size <= 0) return 0;
    var codepoint_count: usize = 0;
    var iterator = std.unicode.Utf8Iterator{ .bytes = text_value, .i = 0 };
    while (iterator.nextCodepoint()) |_| codepoint_count += 1;
    const family_factor: f32 = switch (family) {
        .mono => 0.60,
        .icon => 0.95,
        .display => 0.56,
        .ui => 0.54,
    };
    const weight_factor: f32 = if (bold) 1.02 else 1.0;
    return @as(f32, @floatFromInt(codepoint_count)) * size * family_factor * weight_factor;
}

test "premultiplied source-over keeps alpha and channels coherent" {
    const destination = premultiply(.{ .r = 0.0, .g = 0.0, .b = 1.0, .a = 1.0 });
    const source = premultiply(.{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 0.5 });
    const result = blendPremultiplied(destination, source);
    try std.testing.expectEqual(@as(u32, 255), result >> 24);
    try std.testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt((result >> 16) & 0xFF)), 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(result & 0xFF)), 1.0);
    try std.testing.expectEqual(@as(u32, 0), (result >> 8) & 0xFF);
}

test "vertical gradient reaches both stops" {
    const top = premultiply(.{ .r = 1, .g = 0, .b = 0, .a = 1 });
    const bottom = premultiply(.{ .r = 0, .g = 0, .b = 1, .a = 1 });
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), top);
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), bottom);
    const middle = premultiply(lerpColor(.{ .r = 1, .g = 0, .b = 0, .a = 1 }, .{ .r = 0, .g = 0, .b = 1, .a = 1 }, 0.5));
    try std.testing.expectEqual(@as(u32, 0xFF800080), middle);
}

test "rounded clip rejects the corner and accepts the body" {
    const rect = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(!roundedContains(rect, 4, 0.5, 0.5, false));
    try std.testing.expect(roundedContains(rect, 4, 5, 5, false));
    try std.testing.expect(!roundedTopLeftContains(rect, 4, 0.5, 0.5));
    try std.testing.expect(roundedTopLeftContains(rect, 4, 9.5, 0.5));
}

test "renderer paints into a transparent premultiplied surface" {
    var pixels: [64]u32 = @splat(0);
    var renderer = Renderer{
        .composition = undefined,
        .surface_pixels = &pixels,
        .width = 8,
        .height = 8,
    };
    renderer.begin(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    renderer.fillRect(.{ .x = 1, .y = 1, .w = 3, .h = 2 }, Color.hex(0xFF0000));
    renderer.fillRound(.{ .x = 4, .y = 1, .w = 3, .h = 3 }, 1.5, Color.hex(0x00FF00));
    renderer.fillVerticalGradient(.{ .x = 1, .y = 4, .w = 3, .h = 3 }, Color.hex(0xFFFFFF), Color.hex(0x000000));
    renderer.pushClip(.{ .x = 5, .y = 5, .w = 2, .h = 2 });
    renderer.line(0, 0, 7, 7, Color.hex(0x0000FF), 1);
    renderer.popClip();
    try std.testing.expect(renderer.end());
    try std.testing.expectEqual(@as(u32, 0), pixels[0]);
    try std.testing.expect((pixels[9] >> 24) != 0);
    try std.testing.expect((pixels[33] >> 24) != 0);
}

test "sampleImageBilinear reads all four channels and premultiplies" {
    // 1x1 straight-alpha BGRA: B=200 G=200 R=200 A=128.
    var image: [4]u8 = .{ 200, 200, 200, 128 };
    const pixel = sampleImageBilinear(&image, 1, 1, 0.5, 0.5);
    const alpha = (pixel >> 24) & 0xFF;
    const red = (pixel >> 16) & 0xFF;
    const green = (pixel >> 8) & 0xFF;
    const blue = pixel & 0xFF;
    try std.testing.expectEqual(@as(u32, 128), alpha);
    const expected = (200 * 128 + 127) / 255;
    try std.testing.expectEqual(@as(u32, expected), red);
    try std.testing.expectEqual(@as(u32, expected), green);
    try std.testing.expectEqual(@as(u32, expected), blue);
}
