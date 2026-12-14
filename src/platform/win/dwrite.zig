//! DirectWrite shaping and grayscale masks at one physical pixel per layout unit.
const std = @import("std");
const c = @import("win32.zig").c;
const fonts = @import("font_set.zig");
const types = @import("paint_types.zig");

const max_formats = 24;
const max_layouts = 64;
const max_cached_text_bytes = 192;
pub const max_text_units = 2048;
const max_layout_extent = 16_384;
const max_font_size = 1024;
const max_glyphs = 16_384;
const max_mask_bytes = 1024 * 1024;
const mask_allocator = std.heap.page_allocator;

const Format = struct {
    style: types.FontStyle,
    ptr: *c.IDWriteTextFormat,
};

const Placement = struct {
    w: f32,
    h: f32,
    horizontal: c.DWRITE_TEXT_ALIGNMENT,
    vertical: c.DWRITE_PARAGRAPH_ALIGNMENT,
};

const Layout = struct {
    ptr: *c.IDWriteTextLayout,
    fonts_selected: bool = false,
    width: ?f32 = null,
    placement: ?Placement = null,
};

const CachedLayout = struct {
    style: types.FontStyle,
    bytes: [max_cached_text_bytes]u8 = undefined,
    len: u8,
    last_used: u64,
    layout: Layout,
};

const LayoutLease = union(enum) {
    cached: *Layout,
    transient: Layout,

    fn deinit(lease: *LayoutLease) void {
        switch (lease.*) {
            .cached => {},
            .transient => |layout| releaseLayout(layout),
        }
    }
};

/// Owns the format/layout caches and raster scratch; use on the painting thread.
pub const Text = struct {
    fonts: fonts.Fonts,
    formats: [max_formats]Format = undefined,
    format_count: usize = 0,
    next_format: usize = 0,
    layouts: [max_layouts]CachedLayout = undefined,
    layout_count: usize = 0,
    layout_tick: u64 = 0,
    mask: std.ArrayList(u8) = .empty,
};

pub const Glyph = struct {
    /// Borrowed during the emit call; retain with AddRef if cached.
    face: *c.IDWriteFontFace,
    index: u16,
    size: f32,
    x: f32,
    y: f32,
    sideways: bool,
};

pub const Mask = struct {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
    /// Tightly packed R8, valid until the next rasterize call or deinit.
    pixels: []const u8,
};

pub fn init() !Text {
    return .{ .fonts = try fonts.init() };
}

pub fn deinit(t: *Text) void {
    for (t.layouts[0..t.layout_count]) |*entry| releaseLayout(entry.layout);
    for (t.formats[0..t.format_count]) |entry| _ = entry.ptr.lpVtbl[0].Release.?(entry.ptr);
    t.mask.deinit(mask_allocator);
    fonts.deinit(&t.fonts);
    t.* = undefined;
}

/// Measures the natural width, including trailing whitespace, using the same
/// font selection as draw. Invalid UTF-8 and overlong input are errors.
pub fn measure(t: *Text, str: []const u8, style: types.FontStyle) !f32 {
    if (str.len == 0) return 0;
    var lease = try layoutFor(t, str, style);
    defer lease.deinit();
    const state = switch (lease) {
        .cached => |layout| layout,
        .transient => |*layout| layout,
    };
    if (state.width) |width| return width;

    const layout = state.ptr;
    if (!state.fonts_selected) {
        const result = try walkLayout(layout, .{ .x = 0, .y = 0 }, .{ .factory = t.fonts.factory, .pass = .probe });
        if (result == .missing) try fonts.useSystemFallback(&t.fonts, layout);
        state.fonts_selected = true;
    }
    var metrics: c.DWRITE_TEXT_METRICS = undefined;
    if (layout.lpVtbl[0].GetMetrics.?(layout, &metrics) < 0) return error.GetTextMetricsFailed;
    // With wrapping disabled and no trimming, box size and alignment do not affect this width.
    state.width = metrics.widthIncludingTrailingWhitespace;
    return metrics.widthIncludingTrailingWhitespace;
}

/// Emits each positioned glyph once. The sink owns clipping and color, and
/// may rasterize inside emit. Sink errors stop emission and are returned as-is.
pub fn draw(t: *Text, str: []const u8, rect: types.Rect, opts: types.TextOpts, sink: anytype, comptime emit: anytype) !void {
    if (str.len == 0) return;
    if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
        !(rect.w >= 0 and rect.w <= max_layout_extent and rect.h >= 0 and rect.h <= max_layout_extent)) return error.InvalidTextBounds;
    var lease = try layoutFor(t, str, .{ .size = opts.size, .bold = opts.bold, .family = opts.family });
    defer lease.deinit();
    const state = switch (lease) {
        .cached => |layout| layout,
        .transient => |*layout| layout,
    };
    try setPlacement(state, .{
        .w = rect.w,
        .h = rect.h,
        .horizontal = switch (opts.alignment) {
            .left => c.DWRITE_TEXT_ALIGNMENT_LEADING,
            .center => c.DWRITE_TEXT_ALIGNMENT_CENTER,
            .right => c.DWRITE_TEXT_ALIGNMENT_TRAILING,
        },
        .vertical = if (opts.vcenter) c.DWRITE_PARAGRAPH_ALIGNMENT_CENTER else c.DWRITE_PARAGRAPH_ALIGNMENT_NEAR,
    });

    var scratch: [4096]u8 = undefined;
    var buffer = std.heap.BufferFirstAllocator.init(&scratch, std.heap.page_allocator);
    const gpa = buffer.allocator();
    var capture: Capture = .{};
    defer {
        releaseGlyphFaces(&capture.glyphs);
        capture.glyphs.deinit(gpa);
        capture.origins.deinit(gpa);
    }
    const origin: types.Point = .{ .x = rect.x, .y = rect.y };
    const layout = state.ptr;
    var context: DrawContext = .{
        .factory = t.fonts.factory,
        .pass = if (state.fonts_selected) .{ .selected = &capture } else .{ .fixed = &capture },
        .scratch = gpa,
    };
    if (try walkLayout(layout, origin, context) == .missing) {
        releaseGlyphFaces(&capture.glyphs);
        try fonts.useSystemFallback(&t.fonts, layout);
        context.pass = .{ .selected = &capture };
        _ = try walkLayout(layout, origin, context);
    }
    state.fonts_selected = true;
    for (capture.glyphs.items) |glyph| try emit(sink, glyph);
}

/// Rasterizes from a fractional baseline in [0, 1) on each axis. An inkless
/// glyph returns null. The mask origin is relative to the integer baseline.
pub fn rasterize(t: *Text, glyph: Glyph) !?Mask {
    if (!(glyph.x >= 0 and glyph.x < 1 and glyph.y >= 0 and glyph.y < 1)) return error.InvalidGlyphOrigin;
    if (!(glyph.size > 0 and glyph.size <= max_font_size)) return error.InvalidFontSize;
    const run: c.DWRITE_GLYPH_RUN = .{
        .fontFace = glyph.face,
        .fontEmSize = glyph.size,
        .glyphCount = 1,
        .glyphIndices = &glyph.index,
        .isSideways = @intFromBool(glyph.sideways),
        // Origins from ComputeGlyphOrigins already account for RTL and offsets.
    };
    const factory = t.fonts.factory;
    var result: ?*c.IDWriteGlyphRunAnalysis = null;
    const hr = factory.lpVtbl[0].IDWriteFactory2_CreateGlyphRunAnalysis.?(
        factory,
        &run,
        null,
        c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
        c.DWRITE_MEASURING_MODE_NATURAL,
        c.DWRITE_GRID_FIT_MODE_DEFAULT,
        c.DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE,
        glyph.x,
        glyph.y,
        @ptrCast(&result),
    );
    if (hr < 0) return error.CreateGlyphAnalysisFailed;
    const analysis = result orelse return error.CreateGlyphAnalysisFailed;
    defer _ = analysis.lpVtbl[0].Release.?(analysis);

    // In grayscale mode DirectWrite uses its 1-byte texture even for AA.
    const texture = c.DWRITE_TEXTURE_ALIASED_1x1;
    var bounds: c.RECT = undefined;
    if (analysis.lpVtbl[0].GetAlphaTextureBounds.?(analysis, texture, &bounds) < 0) return error.GetGlyphBoundsFailed;
    const width = @as(i64, bounds.right) - bounds.left;
    const height = @as(i64, bounds.bottom) - bounds.top;
    if (width < 0 or height < 0) return error.InvalidGlyphBounds;
    if (width == 0 or height == 0) return null;
    if (width > max_mask_bytes or height > @divTrunc(max_mask_bytes, width)) return error.GlyphMaskTooLarge;
    try t.mask.resize(mask_allocator, @intCast(width * height));
    const pixels = t.mask.items;
    if (analysis.lpVtbl[0].CreateAlphaTexture.?(analysis, texture, &bounds, pixels.ptr, @intCast(pixels.len)) < 0) return error.RasterizeGlyphFailed;
    return .{ .left = bounds.left, .top = bounds.top, .width = @intCast(width), .height = @intCast(height), .pixels = pixels };
}

fn releaseLayout(layout: Layout) void {
    _ = layout.ptr.lpVtbl[0].Release.?(layout.ptr);
}

fn layoutFor(t: *Text, str: []const u8, style: types.FontStyle) !LayoutLease {
    // Long or rapidly changing text cannot grow the cache or pin large layouts.
    if (str.len > max_cached_text_bytes) return .{ .transient = try createLayout(t, str, style) };

    t.layout_tick +%= 1;
    var oldest: usize = 0;
    for (t.layouts[0..t.layout_count], 0..) |*entry, i| {
        if (std.meta.eql(entry.style, style) and std.mem.eql(u8, entry.bytes[0..entry.len], str)) {
            entry.last_used = t.layout_tick;
            return .{ .cached = &entry.layout };
        }
        if (t.layout_tick -% entry.last_used > t.layout_tick -% t.layouts[oldest].last_used) oldest = i;
    }

    const layout = try createLayout(t, str, style);
    const slot = if (t.layout_count == max_layouts) oldest else t.layout_count;
    if (t.layout_count == max_layouts) {
        releaseLayout(t.layouts[slot].layout);
    } else {
        t.layout_count += 1;
    }
    t.layouts[slot] = .{ .style = style, .len = @intCast(str.len), .last_used = t.layout_tick, .layout = layout };
    @memcpy(t.layouts[slot].bytes[0..str.len], str);
    return .{ .cached = &t.layouts[slot].layout };
}

fn setPlacement(layout: *Layout, placement: Placement) !void {
    if (layout.placement) |old| {
        if (std.meta.eql(old, placement)) return;
    }
    layout.placement = null; // Retry every setter after any partial failure.
    const ptr = layout.ptr;
    const vtable = &ptr.lpVtbl[0];
    if (vtable.SetMaxWidth.?(ptr, placement.w) < 0 or vtable.SetMaxHeight.?(ptr, placement.h) < 0) return error.SetTextBoundsFailed;
    if (vtable.SetTextAlignment.?(ptr, placement.horizontal) < 0 or vtable.SetParagraphAlignment.?(ptr, placement.vertical) < 0) return error.SetTextAlignmentFailed;
    layout.placement = placement;
}

fn createLayout(t: *Text, str: []const u8, style: types.FontStyle) !Layout {
    if (!(style.size > 0 and style.size <= max_font_size)) return error.InvalidFontSize;
    if (str.len > 3 * max_text_units) return error.TextTooLong;
    if (str.len > max_text_units) {
        // The converter requires enough output space. Count only when UTF-8
        // byte length alone cannot guarantee that UTF-16 fits.
        if (!std.unicode.utf8ValidateSlice(str)) return error.InvalidUtf8;
        if ((std.unicode.calcUtf16LeLen(str) catch return error.InvalidUtf8) > max_text_units) return error.TextTooLong;
    }
    var utf16: [max_text_units]u16 = undefined;
    const len = try std.unicode.utf8ToUtf16Le(&utf16, str);
    const format = try cachedFormat(t, style);
    const factory = t.fonts.factory;
    var result: ?*c.IDWriteTextLayout = null;
    if (factory.lpVtbl[0].CreateTextLayout.?(factory, &utf16, @intCast(len), format, 4096, 512, @ptrCast(&result)) < 0) return error.CreateTextLayoutFailed;
    return .{ .ptr = result orelse return error.CreateTextLayoutFailed };
}

fn cachedFormat(t: *Text, style: types.FontStyle) !*c.IDWriteTextFormat {
    for (t.formats[0..t.format_count]) |entry| {
        if (std.meta.eql(entry.style, style)) return entry.ptr;
    }
    const format = try fonts.createFormat(&t.fonts, style);
    errdefer _ = format.lpVtbl[0].Release.?(format);
    if (format.lpVtbl[0].SetWordWrapping.?(format, c.DWRITE_WORD_WRAPPING_NO_WRAP) < 0) return error.SetWordWrappingFailed;
    if (t.format_count == max_formats) {
        const slot = t.next_format;
        const old = t.formats[slot].ptr;
        _ = old.lpVtbl[0].Release.?(old);
        t.formats[slot] = .{ .style = style, .ptr = format };
        t.next_format = (slot + 1) % max_formats;
    } else {
        t.formats[t.format_count] = .{ .style = style, .ptr = format };
        t.format_count += 1;
    }
    return format;
}

// ComputeGlyphOrigins writes pairs of floats through the C ABI.
const GlyphOrigin = extern struct { x: f32, y: f32 };
comptime {
    std.debug.assert(@sizeOf(GlyphOrigin) == 8);
}

const Capture = struct {
    glyphs: std.ArrayList(Glyph) = .empty,
    origins: std.ArrayList(GlyphOrigin) = .empty,
};

const RunError = error{ MissingGlyph, InvalidGlyphRun, GlyphRunTooLong, GetGlyphOriginsFailed, OutOfMemory };
const WalkResult = enum { complete, missing };
const DrawContext = struct {
    factory: *c.IDWriteFactory5,
    pass: union(enum) { probe, fixed: *Capture, selected: *Capture },
    // Borrowed by the synchronous COM callback, never stored in Text.
    scratch: std.mem.Allocator = std.heap.page_allocator,
    failure: ?RunError = null,
};

fn walkLayout(layout: *c.IDWriteTextLayout, origin: types.Point, context: DrawContext) !WalkResult {
    var ctx = context;
    var renderer: Renderer = .{};
    const hr = layout.lpVtbl[0].Draw.?(layout, &ctx, &renderer.iface, origin.x, origin.y);
    if (ctx.failure) |err| return if (err == error.MissingGlyph) .missing else err;
    if (hr < 0) return error.DrawTextLayoutFailed;
    return .complete;
}

fn releaseGlyphFaces(glyphs: *std.ArrayList(Glyph)) void {
    // One COM reference per contiguous face group, including across glyph runs.
    var previous: ?*c.IDWriteFontFace = null;
    for (glyphs.items) |glyph| {
        if (previous == glyph.face) continue;
        _ = glyph.face.lpVtbl[0].Release.?(glyph.face);
        previous = glyph.face;
    }
    glyphs.clearRetainingCapacity();
}

fn collectRun(ctx: *const DrawContext, run: *const c.DWRITE_GLYPH_RUN, origin: types.Point) RunError!void {
    if (run.glyphCount == 0) return;
    if (run.glyphCount > max_glyphs) return error.GlyphRunTooLong;
    if (run.fontFace == null or run.glyphIndices == null or run.glyphAdvances == null) return error.InvalidGlyphRun;
    const indices = run.glyphIndices[0..run.glyphCount];
    const advances = run.glyphAdvances[0..run.glyphCount];
    if (ctx.pass != .selected) {
        for (indices, advances) |index, advance| {
            // DirectWrite can emit zero-width glyph zero for control characters.
            if (index == 0 and advance != 0) return error.MissingGlyph;
        }
    }
    const capture = switch (ctx.pass) {
        .probe => return,
        .fixed, .selected => |capture| capture,
    };
    if (indices.len > max_glyphs - capture.glyphs.items.len) return error.GlyphRunTooLong;
    try capture.origins.resize(ctx.scratch, indices.len);
    try capture.glyphs.ensureUnusedCapacity(ctx.scratch, indices.len);
    const factory = ctx.factory;
    if (factory.lpVtbl[0].ComputeGlyphOrigins_.?(factory, run, .{ .x = origin.x, .y = origin.y }, @ptrCast(capture.origins.items.ptr)) < 0) return error.GetGlyphOriginsFailed;

    const face: *c.IDWriteFontFace = @ptrCast(run.fontFace);
    for (indices, advances, capture.origins.items) |index, advance, point| {
        if (index == 0 and advance == 0) continue;
        const previous_face = if (capture.glyphs.last()) |previous| previous.face else null;
        if (previous_face != face) _ = face.lpVtbl[0].AddRef.?(face);
        capture.glyphs.appendAssumeCapacity(.{
            .face = face,
            .index = index,
            .size = run.fontEmSize,
            .x = point.x,
            .y = point.y,
            .sideways = run.isSideways != 0,
        });
    }
}

const Renderer = extern struct {
    iface: c.IDWriteTextRenderer = .{ .lpVtbl = @constCast(&renderer_vtable) },
    refs: c.ULONG = 1,
};

const iid_unknown: c.GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
const iid_pixel_snapping: c.GUID = .{ .Data1 = 0xeaf3a2da, .Data2 = 0xecf4, .Data3 = 0x4d24, .Data4 = .{ 0xb6, 0x44, 0xb3, 0x4f, 0x68, 0x42, 0x02, 0x4b } };
const iid_renderer: c.GUID = .{ .Data1 = 0xef8a8135, .Data2 = 0x5cc6, .Data3 = 0x45fe, .Data4 = .{ 0x88, 0x25, 0xc5, 0xa0, 0x72, 0x4e, 0xb8, 0x19 } };

const renderer_vtable: c.IDWriteTextRendererVtbl = .{
    .QueryInterface = queryInterface,
    .AddRef = addRendererRef,
    .Release = releaseRendererRef,
    .IsPixelSnappingDisabled = isPixelSnappingDisabled,
    .GetCurrentTransform = getCurrentTransform,
    .GetPixelsPerDip = getPixelsPerDip,
    .DrawGlyphRun = drawGlyphRun,
    .DrawUnderline = drawUnderline,
    .DrawStrikethrough = drawStrikethrough,
    .DrawInlineObject = drawInlineObject,
};

fn queryInterface(this: [*c]c.IDWriteTextRenderer, iid: [*c]const c.GUID, out: [*c]?*anyopaque) callconv(.winapi) c.HRESULT {
    if (out == null) return c.E_POINTER;
    out[0] = null;
    if (iid == null) return c.E_POINTER;
    if (!std.meta.eql(iid[0], iid_unknown) and !std.meta.eql(iid[0], iid_pixel_snapping) and !std.meta.eql(iid[0], iid_renderer)) return c.E_NOINTERFACE;
    out[0] = @ptrCast(this);
    _ = addRendererRef(this);
    return c.S_OK;
}

fn addRendererRef(this: [*c]c.IDWriteTextRenderer) callconv(.winapi) c.ULONG {
    const renderer: *Renderer = @fieldParentPtr("iface", @as(*c.IDWriteTextRenderer, @ptrCast(this)));
    renderer.refs += 1;
    return renderer.refs;
}

fn releaseRendererRef(this: [*c]c.IDWriteTextRenderer) callconv(.winapi) c.ULONG {
    // Draw is synchronous; the caller owns the initial stack reference.
    const renderer: *Renderer = @fieldParentPtr("iface", @as(*c.IDWriteTextRenderer, @ptrCast(this)));
    renderer.refs -= 1;
    return renderer.refs;
}

fn isPixelSnappingDisabled(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, disabled: [*c]c.WINBOOL) callconv(.winapi) c.HRESULT {
    disabled[0] = 1;
    return c.S_OK;
}

fn getCurrentTransform(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, transform: [*c]c.DWRITE_MATRIX) callconv(.winapi) c.HRESULT {
    transform[0] = .{ .m11 = 1, .m12 = 0, .m21 = 0, .m22 = 1, .dx = 0, .dy = 0 };
    return c.S_OK;
}

fn getPixelsPerDip(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, pixels_per_dip: [*c]f32) callconv(.winapi) c.HRESULT {
    pixels_per_dip[0] = 1;
    return c.S_OK;
}

fn drawGlyphRun(_: [*c]c.IDWriteTextRenderer, context: ?*anyopaque, x: f32, y: f32, _: c.DWRITE_MEASURING_MODE, run: [*c]const c.DWRITE_GLYPH_RUN, _: [*c]const c.DWRITE_GLYPH_RUN_DESCRIPTION, _: [*c]c.IUnknown) callconv(.winapi) c.HRESULT {
    const ctx: *DrawContext = @ptrCast(@alignCast(context orelse return c.E_POINTER));
    if (run == null) return c.E_POINTER;
    if (ctx.failure != null) return c.E_FAIL;
    collectRun(ctx, @ptrCast(run), .{ .x = x, .y = y }) catch |err| {
        ctx.failure = err;
        return c.E_FAIL;
    };
    return c.S_OK;
}

// This layout installs neither decorations nor inline objects.
fn drawUnderline(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, _: f32, _: f32, _: [*c]const c.DWRITE_UNDERLINE, _: [*c]c.IUnknown) callconv(.winapi) c.HRESULT {
    return c.E_NOTIMPL;
}

fn drawStrikethrough(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, _: f32, _: f32, _: [*c]const c.DWRITE_STRIKETHROUGH, _: [*c]c.IUnknown) callconv(.winapi) c.HRESULT {
    return c.E_NOTIMPL;
}

fn drawInlineObject(_: [*c]c.IDWriteTextRenderer, _: ?*anyopaque, _: f32, _: f32, _: [*c]c.IDWriteInlineObject, _: c.WINBOOL, _: c.WINBOOL, _: [*c]c.IUnknown) callconv(.winapi) c.HRESULT {
    return c.E_NOTIMPL;
}

test "only an uncovered character requests system fallback; mixed text is emitted once" {
    var text = try init();
    defer deinit(&text);
    const style: types.FontStyle = .{ .size = 21, .bold = false, .family = .ui };
    const width = try measure(&text, "Player", style);
    try std.testing.expect(try measure(&text, "Player  ", style) > width);
    _ = try measure(&text, "\u{e70d}", .{ .size = 20, .bold = false, .family = .icon });
    try std.testing.expect(text.fonts.fallback_with_system == null);
    const rect: types.Rect = .{ .x = 10.25, .y = 0, .w = 180, .h = 44 };
    const CaptureRun = struct {
        count: usize = 0,
        first: f32 = 0,
        last: f32 = 0,
        fn emit(result: *@This(), glyph: Glyph) !void {
            if (glyph.index == 0) return error.MissingGlyph;
            if (result.count == 0) result.first = glyph.x;
            result.last = glyph.x;
            result.count += 1;
        }
    };
    var mixed: CaptureRun = .{};
    try draw(&text, "A😀B", rect, .{ .size = style.size, .alignment = .right }, &mixed, CaptureRun.emit);
    try std.testing.expect(text.fonts.fallback_with_system != null);
    try std.testing.expectEqual(3, mixed.count);
    try std.testing.expectApproxEqAbs(rect.right() - try measure(&text, "A😀B", style), mixed.first, 0.01);
    var rtl: CaptureRun = .{};
    try draw(&text, "אבג", rect, .{ .size = style.size }, &rtl, CaptureRun.emit);
    try std.testing.expect(rtl.first > rtl.last);
}

test "repeated labels survive layout eviction with consistent natural width" {
    var text = try init();
    defer deinit(&text);
    const style: types.FontStyle = .{ .size = 21, .bold = false, .family = .ui };
    const width = try measure(&text, "EzMinecraftLauncher", style);
    for (0..max_layouts + 12) |i| {
        var label: [32]u8 = undefined;
        _ = try measure(&text, try std.mem.print(&label, "label {d}", .{i}), style);
        try std.testing.expectEqual(width, try measure(&text, "EzMinecraftLauncher", style));
    }
    try std.testing.expectEqual(max_layouts, text.layout_count);
}
