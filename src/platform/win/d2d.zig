//! Direct2D + DirectWrite wrapper.
//!
//! The launcher paints its whole window itself (capy's win32 draw context is a
//! stub, and GDI cannot give us the translucent card look we want), so this
//! module owns the D2D factory, a per-window HWND render target, one reusable
//! solid-colour brush and a small cache of DirectWrite text formats.

const std = @import("std");

pub const c = @import("win32.zig").c;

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

pub const Align = enum { left, center, right };

/// Which font family a run of text uses. `ui` and `display` are the two
/// Segoe UI Variable optical sizes Windows 11 uses; `mono` is for logs.
pub const Family = enum { ui, display, mono, icon };

/// Surface alpha behaviour. `premultiplied` lets the DWM Mica backdrop show
/// through wherever the frame is cleared to transparent.
pub const AlphaMode = enum { ignore, premultiplied };

pub const TextOpts = struct {
    size: f32 = 13,
    color: Color = Color.hex(0xEDEDED),
    alignment: Align = .left,
    vcenter: bool = true,
    bold: bool = false,
    family: Family = .ui,
    clip: bool = true,
};

const IID_ID2D1Factory = c.GUID{
    .Data1 = 0x06152247,
    .Data2 = 0x6f50,
    .Data3 = 0x465a,
    .Data4 = .{ 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 },
};

const IID_IDWriteFactory = c.GUID{
    .Data1 = 0xb859ee5a,
    .Data2 = 0xd838,
    .Data3 = 0x4b5b,
    .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};

const FontFormat = struct {
    size: f32,
    bold: bool,
    family: Family,
    format: *c.IDWriteTextFormat,
};

const max_formats = 12;
/// Ceiling for the render target, so a bogus client rect cannot allocate a
/// multi-gigabyte surface.
const max_dimension: u32 = 8192;

pub const Renderer = struct {
    factory: *c.ID2D1Factory,
    dwrite: *c.IDWriteFactory,
    rt: ?*c.ID2D1HwndRenderTarget = null,
    brush: ?*c.ID2D1SolidColorBrush = null,
    formats: [max_formats]FontFormat = undefined,
    format_count: usize = 0,
    hwnd: c.HWND = null,
    alpha_mode: AlphaMode = .ignore,
    width: f32 = 0,
    height: f32 = 0,
    utf16_buf: [2048]u16 = undefined,

    pub fn init(hwnd: c.HWND, alpha_mode: AlphaMode) !Renderer {
        var self = Renderer{ .factory = undefined, .dwrite = undefined, .hwnd = hwnd, .alpha_mode = alpha_mode };

        const opts: c.D2D1_FACTORY_OPTIONS = .{ .debugLevel = c.D2D1_DEBUG_LEVEL_NONE };
        var factory: ?*c.ID2D1Factory = null;
        const hr_factory = c.D2D1CreateFactory(
            c.D2D1_FACTORY_TYPE_SINGLE_THREADED,
            &IID_ID2D1Factory,
            &opts,
            @ptrCast(@alignCast(&factory)),
        );
        if (hr_factory < 0 or factory == null) return error.D2DFactoryFailed;
        self.factory = factory.?;

        var dwrite: ?*c.IDWriteFactory = null;
        const hr_dw = c.DWriteCreateFactory(
            c.DWRITE_FACTORY_TYPE_SHARED,
            &IID_IDWriteFactory,
            @ptrCast(@alignCast(&dwrite)),
        );
        if (hr_dw < 0 or dwrite == null) return error.DWriteFactoryFailed;
        self.dwrite = dwrite.?;

        try self.ensureTarget();
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        var i: usize = 0;
        while (i < self.format_count) : (i += 1) {
            _ = self.formats[i].format.lpVtbl[0].Release.?(@ptrCast(self.formats[i].format));
        }
        self.format_count = 0;
        self.releaseTarget();
        _ = self.dwrite.lpVtbl[0].Release.?(@ptrCast(self.dwrite));
        _ = self.factory.lpVtbl[0].Base.Release.?(@ptrCast(self.factory));
    }

    fn releaseTarget(self: *Renderer) void {
        if (self.brush) |b| {
            _ = b.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(b));
            self.brush = null;
        }
        if (self.rt) |rt| {
            _ = rt.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(rt));
            self.rt = null;
        }
    }


    fn ensureTarget(self: *Renderer) !void {
        var rc: c.RECT = undefined;
        if (c.GetClientRect(self.hwnd, &rc) == 0) return error.NoClientRect;
        // A minimized window reports an empty client area; do not build a 1x1
        // target only to throw it away on the next restore.
        if (rc.right - rc.left <= 0 or rc.bottom - rc.top <= 0) {
            self.releaseTarget();
            return;
        }
        // A restore from minimized can hand us a nonsense client rect for a
        // frame or two; a target built from it would allocate (and keep) a huge
        // surface, so clamp to something a real monitor can show.
        const raw_w: u32 = @intCast(rc.right - rc.left);
        const raw_h: u32 = @intCast(rc.bottom - rc.top);
        const sane_w = @min(raw_w, max_dimension);
        const sane_h = @min(raw_h, max_dimension);
        if (sane_w != raw_w or sane_h != raw_h) {
            std.log.warn("d2d: 渲染目标尺寸 {d}x{d} 异常，按 {d}x{d} 处理", .{ raw_w, raw_h, sane_w, sane_h });
        }
        const w: u32 = @max(sane_w, 1);
        const h: u32 = @max(sane_h, 1);

        if (self.rt) |rt| {
            if (self.width == @as(f32, @floatFromInt(w)) and self.height == @as(f32, @floatFromInt(h))) return;
            const size = c.D2D1_SIZE_U{ .width = w, .height = h };
            const hr = rt.lpVtbl[0].Resize.?(rt, &size);
            if (hr >= 0) {
                self.width = @floatFromInt(w);
                self.height = @floatFromInt(h);
                return;
            }
            self.releaseTarget();
        }

        const dpi = windowDpi(self.hwnd);
        const rt_props = c.D2D1_RENDER_TARGET_PROPERTIES{
            .type = c.D2D1_RENDER_TARGET_TYPE_DEFAULT,
            .pixelFormat = .{
                .format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
                .alphaMode = switch (self.alpha_mode) {
                    .ignore => c.D2D1_ALPHA_MODE_IGNORE,
                    .premultiplied => c.D2D1_ALPHA_MODE_PREMULTIPLIED,
                },
            },
            // 96 dpi means one DIP == one device pixel: the UI scales its own
            // metrics by window DPI, so D2D must not scale them a second time.
            .dpiX = 96,
            .dpiY = 96,
            .usage = c.D2D1_RENDER_TARGET_USAGE_NONE,
            .minLevel = c.D2D1_FEATURE_LEVEL_DEFAULT,
        };
        const hwnd_props = c.D2D1_HWND_RENDER_TARGET_PROPERTIES{
            .hwnd = self.hwnd,
            .pixelSize = .{ .width = w, .height = h },
            .presentOptions = c.D2D1_PRESENT_OPTIONS_NONE,
        };
        var rt: ?*c.ID2D1HwndRenderTarget = null;
        const hr = self.factory.lpVtbl[0].CreateHwndRenderTarget.?(
            self.factory,
            &rt_props,
            &hwnd_props,
            @ptrCast(@alignCast(&rt)),
        );
        if (hr < 0 or rt == null) return error.CreateRenderTargetFailed;
        self.rt = rt.?;
        self.width = @floatFromInt(w);
        self.height = @floatFromInt(h);

        var brush: ?*c.ID2D1SolidColorBrush = null;
        const white = c.D2D1_COLOR_F{ .r = 1, .g = 1, .b = 1, .a = 1 };
        const hr_brush = self.rt.?.lpVtbl[0].Base.CreateSolidColorBrush.?(
            self.renderTargetPtr(),
            &white,
            null,
            @ptrCast(@alignCast(&brush)),
        );
        if (hr_brush < 0 or brush == null) return error.CreateBrushFailed;
        self.brush = brush.?;

        // D2D text is laid out in DIPs; make 1 DIP == 1 physical pixel by
        // scaling the whole target by the window DPI.
        _ = dpi;
    }

    fn renderTargetPtr(self: *Renderer) [*c]c.ID2D1RenderTarget {
        return @ptrCast(self.rt.?);
    }

    pub fn begin(self: *Renderer, background: Color) void {
        self.ensureTarget() catch return;
        if (self.rt == null) return;
        const target = self.renderTargetPtr();
        self.rt.?.lpVtbl[0].Base.BeginDraw.?(target);
        self.rt.?.lpVtbl[0].Base.Clear.?(target, &background.toD2d());
    }

    /// Returns false when the device was lost and the frame must be retried.
    /// True while the render target is alive; WM_PAINT uses it to schedule a
    /// rebuild after D2D loses the target (mode change, RDP session, ...).
    pub fn hasTarget(self: *Renderer) bool {
        return self.rt != null;
    }

    pub fn end(self: *Renderer) bool {
        if (self.rt == null) return true;
        const target = self.renderTargetPtr();
        const hr = self.rt.?.lpVtbl[0].Base.EndDraw.?(target, null, null);
        if (hr == c.D2DERR_RECREATE_TARGET) {
            self.releaseTarget();
            return false;
        }
        return hr >= 0;
    }

    fn setColor(self: *Renderer, color: Color) void {
        if (self.brush) |b| _ = b.lpVtbl[0].SetColor.?(b, &color.toD2d());
    }

    pub fn fillRect(self: *Renderer, rect: Rect, color: Color) void {
        const b = self.brush orelse return;
        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.setColor(color);
        self.rt.?.lpVtbl[0].Base.FillRectangle.?(self.renderTargetPtr(), &r, @ptrCast(b));
    }

    pub fn fillRound(self: *Renderer, rect: Rect, radius: f32, color: Color) void {
        const b = self.brush orelse return;
        const shape = c.D2D1_ROUNDED_RECT{
            .rect = .{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() },
            .radiusX = radius,
            .radiusY = radius,
        };
        self.setColor(color);
        self.rt.?.lpVtbl[0].Base.FillRoundedRectangle.?(self.renderTargetPtr(), &shape, @ptrCast(b));
    }

    pub fn strokeRound(self: *Renderer, rect: Rect, radius: f32, color: Color, width: f32) void {
        const b = self.brush orelse return;
        const shape = c.D2D1_ROUNDED_RECT{
            .rect = .{
                .left = rect.x + width / 2,
                .top = rect.y + width / 2,
                .right = rect.right() - width / 2,
                .bottom = rect.bottom() - width / 2,
            },
            .radiusX = radius,
            .radiusY = radius,
        };
        self.setColor(color);
        self.rt.?.lpVtbl[0].Base.DrawRoundedRectangle.?(self.renderTargetPtr(), &shape, @ptrCast(b), width, null);
    }

    /// Vertical two-stop gradient inside `rect`, used for the Mica-like page
    /// background and for accent hovers. Cheap: one brush, no layers.
    pub fn fillVerticalGradient(self: *Renderer, rect: Rect, top: Color, bottom: Color) void {
        if (self.rt == null) return;
        const target = self.renderTargetPtr();
        const stops = [2]c.D2D1_GRADIENT_STOP{
            .{ .position = 0, .color = top.toD2d() },
            .{ .position = 1, .color = bottom.toD2d() },
        };

        var collection: ?*c.ID2D1GradientStopCollection = null;
        const hr = self.rt.?.lpVtbl[0].Base.CreateGradientStopCollection.?(
            target,
            &stops,
            2,
            c.D2D1_GAMMA_2_2,
            c.D2D1_EXTEND_MODE_CLAMP,
            @ptrCast(@alignCast(&collection)),
        );
        if (hr < 0 or collection == null) return;
        defer _ = collection.?.lpVtbl[0].Base.Base.Release.?(@ptrCast(collection.?));

        var brush: ?*c.ID2D1LinearGradientBrush = null;
        const props = c.D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES{
            .startPoint = .{ .x = rect.x, .y = rect.y },
            .endPoint = .{ .x = rect.x, .y = rect.bottom() },
        };
        const hr2 = self.rt.?.lpVtbl[0].Base.CreateLinearGradientBrush.?(
            target,
            &props,
            null,
            collection.?,
            @ptrCast(@alignCast(&brush)),
        );
        if (hr2 < 0 or brush == null) return;
        defer _ = brush.?.lpVtbl[0].Base.Base.Base.Release.?(@ptrCast(brush.?));

        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.rt.?.lpVtbl[0].Base.FillRectangle.?(target, &r, @ptrCast(brush.?));
    }

    pub fn line(self: *Renderer, x1: f32, y1: f32, x2: f32, y2: f32, color: Color, width: f32) void {
        const b = self.brush orelse return;
        self.setColor(color);
        self.rt.?.lpVtbl[0].Base.DrawLine.?(
            self.renderTargetPtr(),
            .{ .x = x1, .y = y1 },
            .{ .x = x2, .y = y2 },
            @ptrCast(b),
            width,
            null,
        );
    }

    pub fn pushClip(self: *Renderer, rect: Rect) void {
        const r = c.D2D1_RECT_F{ .left = rect.x, .top = rect.y, .right = rect.right(), .bottom = rect.bottom() };
        self.rt.?.lpVtbl[0].Base.PushAxisAlignedClip.?(
            self.renderTargetPtr(),
            &r,
            c.D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
        );
    }

    pub fn popClip(self: *Renderer) void {
        self.rt.?.lpVtbl[0].Base.PopAxisAlignedClip.?(self.renderTargetPtr());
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
        self.rt.?.lpVtbl[0].Base.DrawTextA.?(
            self.renderTargetPtr(),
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
            @ptrCast(@alignCast(&layout)),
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
        if (self.format_count == max_formats) return self.formats[0].format;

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
            @ptrCast(@alignCast(&format)),
        );
        if (hr < 0 or format == null) return null;
        _ = format.?.lpVtbl[0].SetWordWrapping.?(format, c.DWRITE_WORD_WRAPPING_NO_WRAP);
        self.formats[self.format_count] = .{ .size = size, .bold = bold, .family = family, .format = format.? };
        self.format_count += 1;
        return format.?;
    }
};

pub fn windowDpi(hwnd: c.HWND) u32 {
    const gdi = struct {
        extern "user32" fn GetDpiForWindow(hwnd: c.HWND) callconv(.winapi) u32;
    };
    const dpi = gdi.GetDpiForWindow(hwnd);
    return if (dpi == 0) 96 else dpi;
}
