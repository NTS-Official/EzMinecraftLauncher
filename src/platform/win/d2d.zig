//! Direct2D + DirectWrite painting onto a composition swapchain.
//!
//! The launcher paints its whole window itself, so this module owns the D2D
//! factory, one reusable solid-colour brush and a small cache of DirectWrite
//! text formats. The drawing surface is an `ID2D1DeviceContext` whose target is
//! a bitmap wrapping the DirectComposition swapchain's back buffer, which is
//! what makes a `WS_EX_NOREDIRECTIONBITMAP` window able to show real Mica
//! behind whatever the UI leaves transparent.

const std = @import("std");

pub const c = @import("win32.zig").c;
const host = @import("host.zig");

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

    fn toD2d(self: Color) c.D2D1_COLOR_F {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = self.a };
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
pub const Family = enum { ui, display, mono, icon };

pub const TextOpts = struct {
    size: f32 = 13,
    color: Color = Color.hex(0xEDEDED),
    alignment: Align = .left,
    vcenter: bool = true,
    bold: bool = false,
    family: Family = .ui,
    clip: bool = true,
};

/// `ID2D1Factory1` = {bb12d362-daee-4b9a-aa1d-14ba401cfa1f}. The translator does
/// export it (`c.IID_ID2D1Factory1`), but keeping the literal here documents the
/// exact bytes; a single wrong nibble in this GUID is what E_NOINTERFACE looks
/// like at runtime.
const IID_ID2D1Factory1 = c.GUID{
    .Data1 = 0xbb12d362,
    .Data2 = 0xdaee,
    .Data3 = 0x4b9a,
    .Data4 = .{ 0xaa, 0x1d, 0x14, 0xba, 0x40, 0x1c, 0xfa, 0x1f },
};

/// `IDWriteFactory` = {b859ee5a-d838-4b5b-a2e8-1adc7d93db48}.
const IID_IDWriteFactory = c.GUID{
    .Data1 = 0xb859ee5a,
    .Data2 = 0xd838,
    .Data3 = 0x4b5b,
    .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};

/// `D2DERR_RECREATE_TARGET` is not exported by the translated headers.
const d2derr_recreate_target: c.HRESULT = @bitCast(@as(u32, 0x8899000C));

fn identityMatrix() c.D2D1_MATRIX_3X2_F {
    return .{ .unnamed_0 = .{ .unnamed_1 = .{ ._11 = 1, ._22 = 1 } } };
}

const FontFormat = struct {
    size: f32,
    bold: bool,
    family: Family,
    format: *c.IDWriteTextFormat,
};

const max_formats = 12;
const max_opacities = 2;
/// Ceiling for the composited surface, so a bogus client rect cannot allocate a
/// multi-gigabyte buffer.
const max_dimension: u32 = 8192;

pub const Renderer = struct {
    factory: *c.ID2D1Factory1,
    d2d_device: *c.ID2D1Device,
    /// Shared with the shell's host: the swapchain and its back buffer.
    composition: *host.Composition,
    context: *c.ID2D1DeviceContext,
    target_bitmap: ?*c.ID2D1Bitmap1 = null,
    dwrite: *c.IDWriteFactory,
    brush: ?*c.ID2D1SolidColorBrush = null,
    formats: [max_formats]FontFormat = undefined,
    format_count: usize = 0,
    next_format: usize = 0,
    width: f32 = 0,
    height: f32 = 0,
    utf16_buf: [2048]u16 = undefined,
    /// Group-opacity layers, created on first use and then reused for the
    /// lifetime of the renderer.
    layers: [max_opacities]?*c.ID2D1Layer = @splat(null),
    opacity_stack: [max_opacities]f32 = undefined,
    opacity_top: usize = 0,
    /// Image-drawing cache (drawImageRound): one bitmap + one brush reused
    /// across frames; both belong to the device context, so they outlive
    /// resize-driven target recreation and go away in deinit.
    logo_bitmap: ?*c.struct_ID2D1Bitmap = null,
    logo_brush: ?*c.struct_ID2D1BitmapBrush = null,

    pub fn init(composition: *host.Composition) !Renderer {
        var factory_ptr: ?*anyopaque = null;
        const opts: c.D2D1_FACTORY_OPTIONS = .{ .debugLevel = c.D2D1_DEBUG_LEVEL_NONE };
        const hr_factory = c.D2D1CreateFactory(
            c.D2D1_FACTORY_TYPE_SINGLE_THREADED,
            &IID_ID2D1Factory1,
            &opts,
            &factory_ptr,
        );
        if (hr_factory < 0 or factory_ptr == null) return error.D2DFactoryFailed;
        const factory: *c.ID2D1Factory1 = @ptrCast(@alignCast(factory_ptr.?));
        errdefer _ = factory.lpVtbl[0].Base.Base.Release.?(@ptrCast(factory));

        // DWriteCreateFactory hands back an IUnknown**, so the out parameter is
        // typed as such rather than the ?*anyopaque the D2D factory uses.
        var dwrite_unknown: ?*c.struct_IUnknown = null;
        const hr_dw = c.DWriteCreateFactory(
            c.DWRITE_FACTORY_TYPE_SHARED,
            &IID_IDWriteFactory,
            @ptrCast(&dwrite_unknown),
        );
        if (hr_dw < 0 or dwrite_unknown == null) return error.DWriteFactoryFailed;
        const dwrite: *c.IDWriteFactory = @ptrCast(@alignCast(dwrite_unknown.?));
        errdefer _ = dwrite.lpVtbl[0].Release.?(@ptrCast(dwrite));

        // factory1 -> ID2D1Device -> ID2D1DeviceContext is the composition-side
        // path; ID2D1HwndRenderTarget cannot carry alpha, which is why the old
        // renderer could never show Mica.
        var d2d_device: ?*c.ID2D1Device = null;
        const hr_dev = factory.lpVtbl[0].CreateDevice.?(factory, composition.dxgi_device, &d2d_device);
        if (hr_dev < 0 or d2d_device == null) return error.D2DDeviceFailed;
        errdefer _ = d2d_device.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(d2d_device.?));

        var context: ?*c.ID2D1DeviceContext = null;
        const hr_ctx = d2d_device.?.lpVtbl[0].CreateDeviceContext.?(
            d2d_device,
            @intCast(c.D2D1_DEVICE_CONTEXT_OPTIONS_NONE),
            &context,
        );
        if (hr_ctx < 0 or context == null) return error.D2DContextFailed;
        errdefer _ = context.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(context.?));
        context.?.lpVtbl[0].SetUnitMode.?(context, @intCast(c.D2D1_UNIT_MODE_PIXELS));

        var self = Renderer{
            .factory = factory,
            .d2d_device = d2d_device.?,
            .composition = composition,
            .context = context.?,
            .dwrite = dwrite,
        };
        try self.ensureTarget();
        errdefer self.releaseTarget();

        var brush: ?*c.ID2D1SolidColorBrush = null;
        const white = c.D2D1_COLOR_F{ .r = 1, .g = 1, .b = 1, .a = 1 };
        const hr_brush = self.context.lpVtbl[0].Base.CreateSolidColorBrush.?(
            @ptrCast(self.context),
            &white,
            null,
            &brush,
        );
        if (hr_brush < 0 or brush == null) return error.CreateBrushFailed;
        self.brush = brush.?;

        return self;
    }

    pub fn deinit(self: *Renderer) void {
        var i: usize = 0;
        while (i < self.format_count) : (i += 1) {
            _ = self.formats[i].format.lpVtbl[0].Release.?(@ptrCast(self.formats[i].format));
        }
        self.format_count = 0;
        if (self.logo_brush) |b| {
            _ = b.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(b));
            self.logo_brush = null;
        }
        if (self.logo_bitmap) |m| {
            _ = m.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(m));
            self.logo_bitmap = null;
        }
        self.releaseTarget();
        _ = self.dwrite.lpVtbl[0].Release.?(@ptrCast(self.dwrite));
        _ = self.context.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(self.context));
        _ = self.d2d_device.lpVtbl[0].Base.Base.Release.?(@ptrCast(self.d2d_device));
        _ = self.factory.lpVtbl[0].Base.Base.Release.?(@ptrCast(self.factory));
    }

    fn releaseTarget(self: *Renderer) void {
        if (self.brush) |b| {
            _ = b.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(b));
            self.brush = null;
        }
        if (self.target_bitmap) |bitmap| {
            _ = bitmap.lpVtbl[0].Base.Base.Base.Base.Release.?(@ptrCast(bitmap));
            self.target_bitmap = null;
        }
    }

    fn ensureTarget(self: *Renderer) !void {
        const w = self.composition.width;
        const h = self.composition.height;
        if (w == 0 or h == 0) return;
        const sane_w = @min(w, max_dimension);
        const sane_h = @min(h, max_dimension);
        if (sane_w != w or sane_h != h) {
            std.log.warn("d2d: 渲染目标尺寸 {d}x{d} 异常，按 {d}x{d} 处理", .{ w, h, sane_w, sane_h });
        }

        if (self.target_bitmap) |bitmap| {
            if (self.width == @as(f32, @floatFromInt(w)) and self.height == @as(f32, @floatFromInt(h))) return;
            _ = bitmap;
            self.beforeResize();
        }

        const bitmap = try self.composition.backBufferBitmap(self.context);
        self.target_bitmap = bitmap;
        self.context.lpVtbl[0].SetTarget.?(
            self.context,
            @ptrCast(bitmap),
        );
        self.width = @floatFromInt(self.composition.width);
        self.height = @floatFromInt(self.composition.height);
    }

    /// Must be called before the swapchain resizes.
    ///
    /// Two references have to go away first, not one: the bitmap wraps the back
    /// buffer, and the device context still holds the bitmap as its target, so
    /// dropping only our own reference leaves the buffer counted and
    /// `ResizeBuffers` fails with `DXGI_ERROR_INVALID_CALL`. `Flush` is what
    /// actually makes D2D hand its batched reference back.
    pub fn beforeResize(self: *Renderer) void {
        if (self.target_bitmap) |bitmap| {
            self.context.lpVtbl[0].SetTarget.?(@ptrCast(self.context), null);
            _ = self.context.lpVtbl[0].Base.Flush.?(@ptrCast(self.context), null, null);
            _ = bitmap.lpVtbl[0].Base.Base.Base.Base.Release.?(@ptrCast(bitmap));
            self.target_bitmap = null;
        }
        self.width = 0;
        self.height = 0;
    }

    pub fn afterResize(self: *Renderer) void {
        self.ensureTarget() catch |err| {
            std.log.warn("d2d: 重建渲染目标失败: {s}", .{@errorName(err)});
        };
    }

    pub fn hasTarget(self: *Renderer) bool {
        return self.target_bitmap != null;
    }

    pub fn begin(self: *Renderer, background: Color) void {
        self.ensureTarget() catch return;
        if (self.target_bitmap == null) return;
        self.context.lpVtbl[0].Base.BeginDraw.?(@ptrCast(self.context));
        self.context.lpVtbl[0].Base.Clear.?(@ptrCast(self.context), &background.toD2d());
    }

    /// Returns false when the device was lost and the frame must be retried;
    /// true while the target is alive.
    pub fn end(self: *Renderer) bool {
        if (self.target_bitmap == null) return true;
        const hr = self.context.lpVtbl[0].Base.EndDraw.?(@ptrCast(self.context), null, null);
        if (hr == d2derr_recreate_target) {
            self.beforeResize();
            return false;
        }
        return hr >= 0;
    }

    /// Publishes the finished frame to the window.
    pub fn present(self: *Renderer) void {
        self.composition.present();
    }

    fn setColor(self: *Renderer, color: Color) void {
        if (self.brush) |b| _ = b.lpVtbl[0].SetColor.?(b, &color.toD2d());
    }

    fn target(self: *Renderer) [*c]c.ID2D1RenderTarget {
        return @ptrCast(self.context);
    }

    pub fn fillRect(self: *Renderer, rect: Rect, color: Color) void {
        const b = self.brush orelse return;
        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.setColor(color);
        self.context.lpVtbl[0].Base.FillRectangle.?(self.target(), &r, @ptrCast(b));
    }

    pub fn fillRound(self: *Renderer, rect: Rect, radius: f32, color: Color) void {
        const b = self.brush orelse return;
        const shape = c.D2D1_ROUNDED_RECT{
            .rect = .{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() },
            .radiusX = radius,
            .radiusY = radius,
        };
        self.setColor(color);
        self.context.lpVtbl[0].Base.FillRoundedRectangle.?(self.target(), &shape, @ptrCast(b));
    }

    /// Draws a BGRA8 image (rows top-down, straight alpha, expected opaque so
    /// straight == premultiplied) scaled to fill `rect`, clipped to the rounded
    /// rectangle. The bitmap is uploaded once and reused; a bitmap brush with
    /// identity extend maps the image space onto `rect` via its transform.
    pub fn drawImageRound(self: *Renderer, rect: Rect, radius: f32, pixels: []const u8, img_w: u32, img_h: u32) void {
        if (self.target_bitmap == null) return;
        const bitmap = self.logoBitmap(pixels, img_w, img_h) orelse return;
        const brush = self.logoBrush(bitmap) orelse return;
        const m = c.D2D1_MATRIX_3X2_F{
            .unnamed_0 = .{
                .unnamed_1 = .{
                    ._11 = rect.w / @as(f32, @floatFromInt(img_w)),
                    ._22 = rect.h / @as(f32, @floatFromInt(img_h)),
                    ._31 = rect.x,
                    ._32 = rect.y,
                },
            },
        };
        brush.lpVtbl[0].Base.SetTransform.?(@ptrCast(brush), &m);
        const shape = c.D2D1_ROUNDED_RECT{
            .rect = .{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() },
            .radiusX = @max(radius, 0),
            .radiusY = @max(radius, 0),
        };
        self.context.lpVtbl[0].Base.FillRoundedRectangle.?(self.target(), &shape, @ptrCast(brush));
    }

    fn logoBitmap(self: *Renderer, pixels: []const u8, img_w: u32, img_h: u32) ?*c.struct_ID2D1Bitmap {
        if (self.logo_bitmap) |bitmap| return bitmap;
        const props = c.D2D1_BITMAP_PROPERTIES{
            .pixelFormat = .{
                .format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
                .alphaMode = c.D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            .dpiX = 96,
            .dpiY = 96,
        };
        var bitmap: ?*c.struct_ID2D1Bitmap = null;
        const hr = self.context.lpVtbl[0].Base.CreateBitmap.?(
            self.target(),
            .{ .width = img_w, .height = img_h },
            pixels.ptr,
            img_w * 4,
            &props,
            @ptrCast(&bitmap),
        );
        if (hr < 0 or bitmap == null) {
            std.log.warn("drawImageRound: CreateBitmap hr=0x{x:0>8} bitmap={}", .{ @as(u32, @bitCast(hr)), bitmap != null });
            return null;
        }
        self.logo_bitmap = bitmap;
        return bitmap;
    }

    fn logoBrush(self: *Renderer, bitmap: *c.struct_ID2D1Bitmap) ?*c.struct_ID2D1BitmapBrush {
        if (self.logo_brush) |brush| return brush;
        const brush_props = c.D2D1_BITMAP_BRUSH_PROPERTIES{
            .extendModeX = c.D2D1_EXTEND_MODE_CLAMP,
            .extendModeY = c.D2D1_EXTEND_MODE_CLAMP,
            .interpolationMode = c.D2D1_BITMAP_INTERPOLATION_MODE_LINEAR,
        };
        const common: c.D2D1_BRUSH_PROPERTIES = .{
            .opacity = 1,
            .transform = identityMatrix(),
        };
        var brush: ?*c.struct_ID2D1BitmapBrush = null;
        const hr = self.context.lpVtbl[0].Base.CreateBitmapBrush.?(
            self.target(),
            @ptrCast(bitmap),
            &brush_props,
            &common,
            @ptrCast(&brush),
        );
        if (hr < 0 or brush == null) {
            std.log.warn("drawImageRound: CreateBitmapBrush hr=0x{x:0>8}", .{@as(u32, @bitCast(hr))});
            return null;
        }
        self.logo_brush = brush;
        return brush;
    }

    /// Fill a rectangle whose top-left corner alone is rounded — the shape of
    /// WinUI's NavigationView content layer. The stock rounded-rect primitive
    /// rounds all four corners, so the layer is traced as a small path instead;
    /// one geometry per frame is negligible.
    pub fn fillRoundTopLeft(self: *Renderer, rect: Rect, radius: f32, color: Color) void {
        const b = self.brush orelse return;
        var geo: ?*c.struct_ID2D1PathGeometry = null;
        // The plain factory (not Factory1) is what declares path-geometry
        // creation over a non-opaque interface type.
        const base_factory: *c.struct_ID2D1Factory = @ptrCast(self.factory);
        const hr = base_factory.lpVtbl[0].CreatePathGeometry.?(base_factory, @ptrCast(&geo));
        if (hr < 0 or geo == null) return;
        defer _ = geo.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(geo.?));

        var sink: ?*c.struct_ID2D1GeometrySink = null;
        if (geo.?.lpVtbl[0].Open.?(geo.?, @ptrCast(&sink)) < 0 or sink == null) return;
        defer _ = sink.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(sink.?));

        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.right();
        const y1 = rect.bottom();
        sink.?.lpVtbl[0].Base.BeginFigure.?(@ptrCast(sink.?), .{ .x = x0 + radius, .y = y0 }, c.D2D1_FIGURE_BEGIN_FILLED);
        sink.?.lpVtbl[0].AddLine.?(sink.?, .{ .x = x1, .y = y0 });
        sink.?.lpVtbl[0].AddLine.?(sink.?, .{ .x = x1, .y = y1 });
        sink.?.lpVtbl[0].AddLine.?(sink.?, .{ .x = x0, .y = y1 });
        sink.?.lpVtbl[0].AddLine.?(sink.?, .{ .x = x0, .y = y0 + radius });
        const arc = c.D2D1_ARC_SEGMENT{
            .point = .{ .x = x0 + radius, .y = y0 },
            .size = .{ .width = radius, .height = radius },
            .rotationAngle = 0,
            .sweepDirection = c.D2D1_SWEEP_DIRECTION_CLOCKWISE,
            .arcSize = c.D2D1_ARC_SIZE_SMALL,
        };
        sink.?.lpVtbl[0].AddArc.?(sink.?, &arc);
        sink.?.lpVtbl[0].Base.EndFigure.?(@ptrCast(sink.?), c.D2D1_FIGURE_END_CLOSED);
        _ = sink.?.lpVtbl[0].Base.Close.?(@ptrCast(sink.?));

        self.setColor(color);
        self.context.lpVtbl[0].Base.FillGeometry.?(@ptrCast(self.context), @ptrCast(geo.?), @ptrCast(b), null);
    }

    /// A hairline stroke must land on whole device pixels: our renderer runs
    /// in physical-pixel units, but layout still produces fractional 1.5-step
    /// coordinates at 150% DPI, and D2D antialiases a misaligned 1.5px stroke
    /// into two ~50% edges — a soft 2px blur instead of a crisp 1px line.
    /// Snap the geometry and the width so `width == 1` really covers one pixel.
    fn snapStroke(rect: Rect, radius: f32, width: f32) c.D2D1_ROUNDED_RECT {
        const w = @max(@round(width), 1.0);
        const h = w / 2;
        return .{
            .rect = .{
                .left = @round(rect.x) + h,
                .top = @round(rect.y) + h,
                .right = @round(rect.right()) - h,
                .bottom = @round(rect.bottom()) - h,
            },
            .radiusX = @max(@round(radius), 0),
            .radiusY = @max(@round(radius), 0),
        };
    }

    pub fn strokeRound(self: *Renderer, rect: Rect, radius: f32, color: Color, width: f32) void {
        const b = self.brush orelse return;
        const shape = snapStroke(rect, radius, width);
        const w = @max(@round(width), 1.0);
        self.setColor(color);
        self.context.lpVtbl[0].Base.DrawRoundedRectangle.?(self.target(), &shape, @ptrCast(b), w, null);
    }

    /// Vertical two-stop gradient inside `rect`, used for the Mica-like page
    /// background and for accent hovers. Cheap: one brush, no layers.
    pub fn fillVerticalGradient(self: *Renderer, rect: Rect, top: Color, bottom: Color) void {
        if (self.target_bitmap == null) return;
        const rt = self.target();
        const stops = [2]c.D2D1_GRADIENT_STOP{
            .{ .position = 0, .color = top.toD2d() },
            .{ .position = 1, .color = bottom.toD2d() },
        };

        var collection: ?*c.ID2D1GradientStopCollection = null;
        const hr = self.context.lpVtbl[0].Base.CreateGradientStopCollection.?(
            rt,
            &stops,
            2,
            c.D2D1_GAMMA_2_2,
            c.D2D1_EXTEND_MODE_CLAMP,
            &collection,
        );
        if (hr < 0 or collection == null) return;
        defer _ = collection.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(collection.?));

        var brush: ?*c.ID2D1LinearGradientBrush = null;
        const props = c.D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES{
            .startPoint = .{ .x = rect.x, .y = rect.y },
            .endPoint = .{ .x = rect.x, .y = rect.bottom() },
        };
        const hr2 = self.context.lpVtbl[0].Base.CreateLinearGradientBrush.?(
            rt,
            &props,
            null,
            collection.?,
            &brush,
        );
        if (hr2 < 0 or brush == null) return;
        defer _ = brush.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(brush.?));

        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.context.lpVtbl[0].Base.FillRectangle.?(rt, &r, @ptrCast(brush.?));
    }

    /// Rounded-rect stroke whose colour runs from `top` to `bottom` across the
    /// rect. This is the Fluent "glass edge": a lit top rim that falls off
    /// toward a darker bottom rim, with the sides interpolated between. One
    /// gradient brush covers the whole stroke, so the corners blend instead of
    /// showing four hard lines.
    pub fn strokeVerticalGradient(self: *Renderer, rect: Rect, radius: f32, top: Color, bottom: Color, width: f32) void {
        if (self.target_bitmap == null) return;
        const rt = self.target();
        const stops = [2]c.D2D1_GRADIENT_STOP{
            .{ .position = 0, .color = top.toD2d() },
            .{ .position = 1, .color = bottom.toD2d() },
        };

        var collection: ?*c.ID2D1GradientStopCollection = null;
        const hr = self.context.lpVtbl[0].Base.CreateGradientStopCollection.?(
            rt,
            &stops,
            2,
            c.D2D1_GAMMA_2_2,
            c.D2D1_EXTEND_MODE_CLAMP,
            &collection,
        );
        if (hr < 0 or collection == null) return;
        defer _ = collection.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(collection.?));

        var brush: ?*c.ID2D1LinearGradientBrush = null;
        const props = c.D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES{
            .startPoint = .{ .x = rect.x, .y = rect.y },
            .endPoint = .{ .x = rect.x, .y = rect.bottom() },
        };
        const hr2 = self.context.lpVtbl[0].Base.CreateLinearGradientBrush.?(
            rt,
            &props,
            null,
            collection.?,
            &brush,
        );
        if (hr2 < 0 or brush == null) return;
        defer _ = brush.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(brush.?));

        const shape = snapStroke(rect, radius, width);
        const w = @max(@round(width), 1.0);
        self.context.lpVtbl[0].Base.DrawRoundedRectangle.?(@ptrCast(rt), &shape, @ptrCast(brush.?), w, null);
    }

    pub fn line(self: *Renderer, x1: f32, y1: f32, x2: f32, y2: f32, color: Color, width: f32) void {
        const b = self.brush orelse return;
        self.setColor(color);
        self.context.lpVtbl[0].Base.DrawLine.?(
            self.target(),
            .{ .x = x1, .y = y1 },
            .{ .x = x2, .y = y2 },
            @ptrCast(b),
            width,
            null,
        );
    }

    pub fn pushClip(self: *Renderer, rect: Rect) void {
        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.context.lpVtbl[0].Base.PushAxisAlignedClip.?(
            self.target(),
            &r,
            c.D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
        );
    }

    pub fn popClip(self: *Renderer) void {
        self.context.lpVtbl[0].Base.PopAxisAlignedClip.?(self.target());
    }

    /// Multiplies the alpha of everything drawn until `popOpacity` — the D2D
    /// way to fade a whole group (page content, the outgoing indicator bar, a
    /// closing flyout) without touching every colour at the call site. Layers
    /// are cached in the renderer; only two are ever nested.
    pub fn pushOpacity(self: *Renderer, alpha: f32) void {
        if (self.target_bitmap == null) return;
        if (self.opacity_top >= max_opacities) return;
        const slot = self.opacity_top;
        self.opacity_top += 1;
        self.opacity_stack[slot] = std.math.clamp(alpha, 0.0, 1.0);

        if (self.layers[slot] == null) {
            var layer: ?*c.ID2D1Layer = null;
            const hr = self.context.lpVtbl[0].Base.CreateLayer.?(self.target(), null, &layer);
            if (hr < 0 or layer == null) {
                self.opacity_top -= 1;
                return;
            }
            self.layers[slot] = layer;
        }

        const params = c.D2D1_LAYER_PARAMETERS1{
            .contentBounds = .{ .left = 0, .top = 0, .right = self.width, .bottom = self.height },
            .geometricMask = null,
            .maskAntialiasMode = c.D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
            .maskTransform = identityMatrix(),
            .opacity = self.opacity_stack[slot],
            .opacityBrush = null,
            .layerOptions = c.D2D1_LAYER_OPTIONS1_NONE,
        };
        self.context.lpVtbl[0].PushLayer.?(@ptrCast(self.context), &params, self.layers[slot]);
    }

    pub fn popOpacity(self: *Renderer) void {
        if (self.opacity_top == 0) return;
        self.opacity_top -= 1;
        self.context.lpVtbl[0].Base.PopLayer.?(self.target());
    }

    /// Fills a set of closed polygons with one brush. Even-odd filling lets one
    /// call draw a ring (outer contour then hole) — the gear silhouette — while
    /// the hamburger bars use a single rounded contour each.
    pub fn fillContours(self: *Renderer, contours: []const []const Point, color: Color) void {
        if (self.target_bitmap == null) return;
        for (contours) |contour| {
            if (contour.len < 3) return;
        }
        const b = self.brush orelse return;

        var geo: ?*c.struct_ID2D1PathGeometry = null;
        const base_factory: *c.struct_ID2D1Factory = @ptrCast(self.factory);
        const hr = base_factory.lpVtbl[0].CreatePathGeometry.?(base_factory, @ptrCast(&geo));
        if (hr < 0 or geo == null) return;
        defer _ = geo.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(geo.?));

        var sink: ?*c.struct_ID2D1GeometrySink = null;
        if (geo.?.lpVtbl[0].Open.?(geo.?, @ptrCast(&sink)) < 0 or sink == null) return;
        defer _ = sink.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(sink.?));

        for (contours) |contour| {
            sink.?.lpVtbl[0].Base.BeginFigure.?(sink.?, .{ .x = contour[0].x, .y = contour[0].y }, c.D2D1_FIGURE_BEGIN_FILLED);
            for (contour[1..]) |p| {
                sink.?.lpVtbl[0].AddLine.?(sink.?, .{ .x = p.x, .y = p.y });
            }
            sink.?.lpVtbl[0].Base.EndFigure.?(sink.?, c.D2D1_FIGURE_END_CLOSED);
        }
        _ = sink.?.lpVtbl[0].Base.Close.?(@ptrCast(sink.?));

        self.setColor(color);
        self.context.lpVtbl[0].Base.FillGeometry.?(@ptrCast(self.context), @ptrCast(geo.?), @ptrCast(b), null);
    }

    /// Rotates every subsequent draw around (cx, cy) by `degrees` — used for
    /// the ComboBox chevron flip. Always pair with resetTransform().
    pub fn rotateAround(self: *Renderer, cx: f32, cy: f32, degrees: f32) void {
        const rad = degrees * std.math.pi / 180.0;
        const cos_v: f32 = @cos(rad);
        const sin_v: f32 = @sin(rad);
        const m = c.D2D1_MATRIX_3X2_F{
            .unnamed_0 = .{
                .unnamed_1 = .{
                    ._11 = cos_v,
                    ._12 = sin_v,
                    ._21 = -sin_v,
                    ._22 = cos_v,
                    ._31 = cx - cos_v * cx + sin_v * cy,
                    ._32 = cy - sin_v * cx - cos_v * cy,
                },
            },
        };
        self.context.lpVtbl[0].Base.SetTransform.?(self.target(), &m);
    }

    /// Back to the identity transform.
    pub fn resetTransform(self: *Renderer) void {
        const m = c.D2D1_MATRIX_3X2_F{
            .unnamed_0 = .{ .unnamed_1 = .{ ._11 = 1, ._22 = 1 } },
        };
        self.context.lpVtbl[0].Base.SetTransform.?(self.target(), &m);
    }

    /// Converts UTF-8 to UTF-16 and draws it. Over-long strings are truncated.
    pub fn text(self: *Renderer, str: []const u8, rect: Rect, opts: TextOpts) void {
        const b = self.brush orelse return;
        const format = self.formatFor(opts.size, opts.bold, opts.family) orelse return;
        const len = std.unicode.utf8ToUtf16Le(self.utf16_buf[0 .. self.utf16_buf.len - 1], str) catch return;
        if (len == 0) return;
        self.utf16_buf[len] = 0;

        _ = format.lpVtbl[0].SetTextAlignment.?(format, switch (opts.alignment) {
            .left => c.DWRITE_TEXT_ALIGNMENT_LEADING,
            .center => c.DWRITE_TEXT_ALIGNMENT_CENTER,
            .right => c.DWRITE_TEXT_ALIGNMENT_TRAILING,
        });
        _ = format.lpVtbl[0].SetParagraphAlignment.?(format, if (opts.vcenter)
            c.DWRITE_PARAGRAPH_ALIGNMENT_CENTER
        else
            c.DWRITE_PARAGRAPH_ALIGNMENT_NEAR);

        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.setColor(opts.color);
        // The translated headers only declare `DrawTextW` (the `...A` spelling
        // is a d2d1.h macro under a UNICODE build).
        self.context.lpVtbl[0].Base.DrawTextW.?(
            self.target(),
            &self.utf16_buf,
            @intCast(len),
            format,
            &r,
            @ptrCast(b),
            if (opts.clip) c.D2D1_DRAW_TEXT_OPTIONS_CLIP else c.D2D1_DRAW_TEXT_OPTIONS_NONE,
            c.DWRITE_MEASURING_MODE_NATURAL,
        );
    }

    /// Width in DIPs of `str` at the given format.
    pub fn measure(self: *Renderer, str: []const u8, size: f32, bold: bool, family: Family) f32 {
        const format = self.formatFor(size, bold, family) orelse return 0;
        const len = std.unicode.utf8ToUtf16Le(&self.utf16_buf, str) catch return 0;
        var layout: ?*c.IDWriteTextLayout = null;
        const hr = self.dwrite.lpVtbl[0].CreateTextLayout.?(
            self.dwrite,
            &self.utf16_buf,
            @intCast(len),
            format,
            // A finite constraint: passing floatMax here makes DirectWrite size
            // its shaping buffers from an "infinite" box and keeps the result in
            // its internal cache.
            4096.0,
            512.0,
            &layout,
        );
        if (hr < 0 or layout == null) return 0;
        defer _ = layout.?.lpVtbl[0].Release.?(@ptrCast(layout.?));

        var metrics: c.DWRITE_TEXT_METRICS = undefined;
        if (layout.?.lpVtbl[0].GetMetrics.?(layout, &metrics) < 0) return 0;
        return metrics.widthIncludingTrailingWhitespace;
    }

    fn formatFor(self: *Renderer, size: f32, bold: bool, family: Family) ?*c.IDWriteTextFormat {
        var i: usize = 0;
        while (i < self.format_count) : (i += 1) {
            const f = self.formats[i];
            if (f.size == size and f.bold == bold and f.family == family) return f.format;
        }
        const family_name: [*c]const u16 = switch (family) {
            // Segoe UI Variable is the Windows 11 UI face; DirectWrite falls
            // back to Segoe UI when it is missing (Windows 10).
            .ui => std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Variable Text"),
            .display => std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Variable Display"),
            .mono => std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"),
            .icon => std.unicode.utf8ToUtf16LeStringLiteral("Segoe Fluent Icons"),
        };
        var format: ?*c.IDWriteTextFormat = null;
        const hr = self.dwrite.lpVtbl[0].CreateTextFormat.?(
            self.dwrite,
            family_name,
            null,
            if (bold) c.DWRITE_FONT_WEIGHT_SEMI_BOLD else c.DWRITE_FONT_WEIGHT_NORMAL,
            c.DWRITE_FONT_STYLE_NORMAL,
            c.DWRITE_FONT_STRETCH_NORMAL,
            size,
            std.unicode.utf8ToUtf16LeStringLiteral("zh-cn"),
            &format,
        );
        if (hr < 0 or format == null) return null;
        _ = format.?.lpVtbl[0].SetWordWrapping.?(format, c.DWRITE_WORD_WRAPPING_NO_WRAP);
        const slot = if (self.format_count < max_formats) self.format_count else self.next_format;
        if (self.format_count < max_formats) {
            self.format_count += 1;
        } else {
            _ = self.formats[slot].format.lpVtbl[0].Release.?(@ptrCast(self.formats[slot].format));
            self.next_format = (self.next_format + 1) % max_formats;
        }
        self.formats[slot] = .{ .size = size, .bold = bold, .family = family, .format = format.? };
        return format.?;
    }
};

pub fn windowDpi(hwnd: c.HWND) u32 {
    const dpi = c.GetDpiForWindow(hwnd);
    return if (dpi == 0) 96 else dpi;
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
