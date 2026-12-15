//! D3D11 drawing in physical client pixels. All renderer state belongs to the UI thread.
const std = @import("std");
const c = @import("win32.zig").c;
const host = @import("host.zig");
const types = @import("paint_types.zig");
const gpu = @import("gpu.zig");
const atlas = @import("atlas.zig");
const dwrite = @import("dwrite.zig");
pub const Color = types.Color;
pub const Rect = types.Rect;
pub const Point = types.Point;
pub const Family = types.Family;
pub const Align = types.Align;
pub const TextOpts = types.TextOpts;
pub const FontStyle = types.FontStyle;
/// Rectangular intersection, including fractional coordinates, for layout and hit testing.
pub const intersection = types.intersection;

const Layer = struct { texture: gpu.Texture, target: gpu.Target };
const Opacity = struct { alpha: f32, depth: usize };
const Clip = struct { bounds: Rect, corner_count: usize = 0 };
const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
const max_clips = gpu.max_corners + 1;
const max_alphas = 16;

pub const Renderer = struct {
    pipeline: gpu.Pipeline,
    fonts: dwrite.Text,
    glyphs: atlas.Atlas = .{},
    logo: ?gpu.Texture = null,
    target: ?gpu.Target,
    layer: ?Layer = null,
    layer_used: bool = false,
    opacity: ?Opacity = null,
    alphas: [max_alphas + 1]f32 = @splat(1),
    alpha_depth: usize = 0,
    rotation: gpu.Float4 = gpu.identity,
    clips: [max_clips]Clip = undefined,
    corners: [gpu.max_corners]gpu.Float4 = undefined,
    depth: usize = 0,
    // Drawing callbacks cannot return errors through the widget tree. Fail the whole
    // frame at end(), without presenting partially rendered content.
    failure: ?anyerror = null,
};

pub fn windowDpi(hwnd: c.HWND) u32 {
    const dpi = c.GetDpiForWindow(hwnd);
    return if (dpi == 0) 96 else dpi;
}

fn backBuffer(surface: *const host.Composition) !*c.ID3D11Texture2D {
    var buffer: ?*anyopaque = null;
    const swapchain = surface.swapchain;
    try gpu.check(swapchain.lpVtbl[0].GetBuffer.?(swapchain, 0, &c.IID_ID3D11Texture2D, &buffer));
    return @ptrCast(@alignCast(buffer orelse return error.NoBackBuffer));
}

fn surfaceRect(surface: *const host.Composition) Rect {
    return .{ .x = 0, .y = 0, .w = @floatFromInt(surface.width), .h = @floatFromInt(surface.height) };
}

/// Borrows the surface device and context until deinit. Owns an RTV, not a CPU copy.
pub fn init(surface: *const host.Composition) !Renderer {
    const image = try backBuffer(surface);
    defer gpu.release(image);
    return initOffscreen(surface.d3d_device, surface.d3d_context, image, surfaceRect(surface));
}

pub fn initOffscreen(device: *c.ID3D11Device, context: *c.ID3D11DeviceContext, image: *c.ID3D11Texture2D, rect: Rect) !Renderer {
    var pipeline = try gpu.init(device, context);
    errdefer gpu.deinit(&pipeline);
    const target = try gpu.createTarget(device, image, rect);
    errdefer gpu.release(target.view);
    return .{ .pipeline = pipeline, .target = target, .fonts = try dwrite.init() };
}

fn releaseLayer(r: *Renderer) void {
    if (r.layer) |layer| {
        gpu.release(layer.target.view);
        gpu.releaseTexture(layer.texture);
        r.layer = null;
    }
}

pub fn deinit(r: *Renderer) void {
    beforeResize(r);
    if (r.logo) |logo| gpu.releaseTexture(logo);
    atlas.deinit(&r.glyphs);
    dwrite.deinit(&r.fonts);
    gpu.deinit(&r.pipeline);
    r.* = undefined;
}

pub fn beforeResize(r: *Renderer) void {
    gpu.unbind(r.pipeline.context);
    releaseLayer(r);
    if (r.target) |target| gpu.release(target.view);
    r.target = null;
}

pub fn afterResize(r: *Renderer, surface: *const host.Composition) !void {
    std.debug.assert(r.target == null);
    const image = try backBuffer(surface);
    defer gpu.release(image);
    r.target = try gpu.createTarget(surface.d3d_device, image, surfaceRect(surface));
}

pub fn begin(r: *Renderer, background: Color) !void {
    const target = r.target orelse return error.NoBackBuffer;
    r.failure = null;
    r.clips[0] = .{ .bounds = target.rect };
    r.depth = 0;
    r.rotation = gpu.identity;
    r.opacity = null;
    r.alpha_depth = 0;
    r.layer_used = false;
    gpu.begin(&r.pipeline, target, background);
}

/// Drain all commands or report the first failed draw. Present only on success.
pub fn end(r: *Renderer) !void {
    if (r.failure) |err| return err;
    if (r.depth != 0 or r.opacity != null) return error.UnbalancedLayer;
    if (r.alpha_depth != 0) return error.UnbalancedAlpha;
    try gpu.flush(&r.pipeline);
    if (!r.layer_used) releaseLayer(r);
}

/// Multiplies the alpha of each subsequent primitive without changing render targets.
/// Up to 16 scopes can nest; NaN or a stack error fails the frame at end().
pub fn pushAlpha(r: *Renderer, alpha: f32) void {
    if (r.failure != null) return;
    if (r.alpha_depth == max_alphas) {
        r.failure = error.AlphaOverflow;
        return;
    }
    if (std.math.isNan(alpha)) {
        r.failure = error.InvalidAlpha;
        return;
    }
    const combined = r.alphas[r.alpha_depth] * std.math.clamp(alpha, 0, 1);
    r.alpha_depth += 1;
    r.alphas[r.alpha_depth] = combined;
}

/// Restores the alpha of the enclosing scope.
pub fn popAlpha(r: *Renderer) void {
    if (r.failure != null) return;
    if (r.alpha_depth == 0) {
        r.failure = error.UnbalancedAlpha;
        return;
    }
    r.alpha_depth -= 1;
}

pub fn pushClip(r: *Renderer, rect: Rect) void {
    if (r.failure != null) return;
    if (r.depth + 1 >= max_clips) {
        r.failure = error.ClipOverflow;
        return;
    }
    const parent = activeClip(r);
    r.clips[r.depth + 1] = .{ .bounds = intersection(parent.bounds, rect), .corner_count = parent.corner_count };
    r.depth += 1;
}

/// Intersects the clip with a rectangle rounded only at its top-left, in client pixels.
pub fn pushClipTopLeft(r: *Renderer, rect: Rect, radius: f32) void {
    pushClip(r, rect);
    if (r.failure != null) return;
    const clamped = types.topLeftRadius(rect, radius);
    if (clamped == 0) return;
    const clip = &r.clips[r.depth];
    const corner: gpu.Float4 = .{ rect.x + clamped, rect.y + clamped, clamped, 0 };
    for (r.corners[0..clip.corner_count]) |active| {
        if (std.meta.eql(active, corner)) return;
    }
    r.corners[clip.corner_count] = corner;
    clip.corner_count += 1;
}

pub fn popClip(r: *Renderer) void {
    if (r.failure != null) return;
    const floor = if (r.opacity) |opacity| opacity.depth else 0;
    if (r.depth == floor) {
        r.failure = error.UnbalancedClip;
        return;
    }
    r.depth -= 1;
}

fn activeClip(r: *const Renderer) Clip {
    var clip = r.clips[r.depth];
    // The inherited bounds are applied to the flattened layer, not to each draw.
    if (r.opacity) |opacity| {
        // beginLayer installs the target before marking opacity active.
        if (r.depth == opacity.depth) clip.bounds = r.layer.?.target.rect;
    }
    return clip;
}

fn activeCorners(r: *const Renderer) []const gpu.Float4 {
    const start = if (r.opacity) |opacity| r.clips[opacity.depth].corner_count else 0;
    return r.corners[start..r.clips[r.depth].corner_count];
}

fn edges(rect: Rect) gpu.Float4 {
    return .{ rect.x, rect.y, rect.right(), rect.bottom() };
}
fn box(rect: Rect) gpu.Float4 {
    return .{ rect.x, rect.y, rect.w, rect.h };
}
fn channels(r: *const Renderer, color: Color) gpu.Float4 {
    return .{ color.r, color.g, color.b, color.a * r.alphas[r.alpha_depth] };
}

fn beginLayer(r: *Renderer, alpha: f32) !void {
    if (r.opacity != null) return error.NestedPageLayer;
    try gpu.flush(&r.pipeline);
    const clip = r.clips[r.depth].bounds;
    const x = @floor(clip.x);
    const y = @floor(clip.y);
    const rect: Rect = .{ .x = x, .y = y, .w = @max(1, @ceil(clip.right()) - x), .h = @max(1, @ceil(clip.bottom()) - y) };
    if (r.layer) |layer| {
        if (layer.target.rect.w != rect.w or layer.target.rect.h != rect.h) releaseLayer(r);
    }
    if (r.layer == null) {
        const texture = try gpu.createTexture(r.pipeline.device, .{
            .Width = @intFromFloat(rect.w),
            .Height = @intFromFloat(rect.h),
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
            .SampleDesc = .{ .Count = 1 },
            .BindFlags = c.D3D11_BIND_SHADER_RESOURCE | c.D3D11_BIND_RENDER_TARGET,
        }, null);
        errdefer gpu.releaseTexture(texture);
        r.layer = .{ .texture = texture, .target = try gpu.createTarget(r.pipeline.device, texture.image, rect) };
    }
    r.layer.?.target.rect = rect;
    r.layer_used = true;
    r.opacity = .{ .alpha = std.math.clamp(alpha, 0, 1), .depth = r.depth };
    gpu.bind(&r.pipeline, r.layer.?.target, transparent);
}

pub fn pushOpacity(r: *Renderer, alpha: f32) void {
    if (r.failure != null) return;
    beginLayer(r, alpha) catch |err| {
        r.failure = err;
    };
}

fn compositeLayer(r: *Renderer) !void {
    const opacity = r.opacity orelse return error.UnbalancedLayer;
    if (r.depth != opacity.depth) return error.UnbalancedClip;
    const layer = r.layer orelse return error.UnbalancedLayer;
    const target = r.target orelse return error.NoBackBuffer;
    try gpu.flush(&r.pipeline);
    gpu.bind(&r.pipeline, target, null);
    r.opacity = null;
    // Apply inherited clip coverage once, after the layer's draws have blended.
    // Each draw already captured its alpha scope; the composite only uses its own opacity.
    try gpu.queue(&r.pipeline, .{ .kind = .texture, .view = layer.texture.view }, .{
        .box = box(layer.target.rect),
        .shape = @splat(0),
        .top = .{ 1, 1, 1, opacity.alpha },
        .bounds = edges(r.clips[r.depth].bounds),
    }, activeCorners(r));
}

pub fn popOpacity(r: *Renderer) void {
    if (r.failure != null) return;
    compositeLayer(r) catch |err| {
        r.failure = err;
    };
}

const Shape = struct {
    coverage: enum { rounded, glow } = .rounded,
    radius: f32 = 0,
    top_left: ?f32 = null,
    stroke: f32 = 0, // Negative selects only the top-left inset band in ui.hlsl.
    top: Color,
    bottom: ?Color = null,
    rotation: ?gpu.Float4 = null,
};

fn geometry(r: *Renderer, rect: Rect, shape: Shape) void {
    if (r.failure != null or rect.w <= 0 or rect.h <= 0) return;
    const clip = activeClip(r).bounds;
    if (clip.w <= 0 or clip.h <= 0) return;
    const radius = switch (shape.coverage) {
        .rounded => @max(0, shape.radius),
        .glow => -1, // The geometry shader uses a negative radius to select the radial falloff.
    };
    gpu.queue(&r.pipeline, .{}, .{
        .box = box(rect),
        .shape = .{ shape.top_left orelse radius, radius, shape.stroke, 1 },
        .top = channels(r, shape.top),
        .bottom = channels(r, shape.bottom orelse shape.top),
        .bounds = edges(clip),
        .rotation = shape.rotation orelse r.rotation,
    }, activeCorners(r)) catch |err| {
        r.failure = err;
    };
}

pub fn fillRect(r: *Renderer, rect: Rect, color: Color) void {
    geometry(r, rect, .{ .top = color });
}
pub fn fillRound(r: *Renderer, rect: Rect, radius: f32, color: Color) void {
    geometry(r, rect, .{ .top = color, .radius = radius });
}
/// Fades from color at the ellipse center to transparent at its edge.
pub fn fillGlow(r: *Renderer, rect: Rect, color: Color) void {
    geometry(r, rect, .{ .coverage = .glow, .top = color });
}
pub fn fillRoundTopLeft(r: *Renderer, rect: Rect, radius: f32, color: Color) void {
    geometry(r, rect, .{ .top = color, .top_left = types.topLeftRadius(rect, radius) });
}
/// Draws only the top edge, top-left arc and left edge, inset by width in physical pixels.
pub fn strokeTopLeft(r: *Renderer, rect: Rect, radius: f32, color: Color, width: f32) void {
    if (!(width > 0)) return;
    geometry(r, rect, .{ .top = color, .top_left = types.topLeftRadius(rect, radius), .stroke = -width });
}
pub fn fillVerticalGradient(r: *Renderer, rect: Rect, top: Color, bottom: Color) void {
    geometry(r, rect, .{ .top = top, .bottom = bottom });
}
pub fn strokeRound(r: *Renderer, rect: Rect, radius: f32, color: Color, width: f32) void {
    strokeVerticalGradient(r, rect, radius, color, color, width);
}
pub fn strokeVerticalGradient(r: *Renderer, rect: Rect, radius: f32, top: Color, bottom: Color, width: f32) void {
    const x = @round(rect.x);
    const y = @round(rect.y);
    const stroke = @max(1, @round(width));
    const outer: Rect = .{ .x = x, .y = y, .w = @round(rect.right()) - x, .h = @round(rect.bottom()) - y };
    geometry(r, outer, .{ .top = top, .bottom = bottom, .radius = if (radius > 0) @round(radius) + stroke / 2 else 0, .stroke = stroke });
}

pub fn line(r: *Renderer, from: Point, to: Point, color: Color, width: f32) void {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const length = @sqrt(dx * dx + dy * dy);
    if (length == 0) return;
    geometry(r, .{ .x = from.x, .y = from.y - width / 2, .w = length, .h = width }, .{
        .top = color,
        .rotation = .{ dx / length, dy / length, from.x, from.y },
    });
}

pub fn rotateAround(r: *Renderer, cx: f32, cy: f32, degrees: f32) void {
    const angle = std.math.degreesToRadians(degrees);
    r.rotation = .{ @cos(angle), @sin(angle), cx, cy };
}
pub fn resetTransform(r: *Renderer) void {
    r.rotation = gpu.identity;
}

fn uploadLogo(device: *c.ID3D11Device, pixels: *const [64 * 64 * 4]u8) !gpu.Texture {
    var premultiplied: [64 * 64 * 4]u8 = undefined;
    for (0..64 * 64) |i| {
        const offset = i * 4;
        const alpha = pixels[offset + 3];
        inline for (0..3) |channel| premultiplied[offset + channel] = @intCast((@as(u16, pixels[offset + channel]) * alpha + 127) / 255);
        premultiplied[offset + 3] = alpha;
    }
    return gpu.createTexture(device, .{
        .Width = 64,
        .Height = 64,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
        .SampleDesc = .{ .Count = 1 },
        .BindFlags = c.D3D11_BIND_SHADER_RESOURCE,
        .Usage = c.D3D11_USAGE_IMMUTABLE,
    }, &.{ .pSysMem = &premultiplied, .SysMemPitch = 64 * 4 });
}

pub fn drawLogo(r: *Renderer, rect: Rect, radius: f32, pixels: *const [64 * 64 * 4]u8) void {
    if (r.failure != null or rect.w <= 0 or rect.h <= 0) return;
    const clip = activeClip(r).bounds;
    if (clip.w <= 0 or clip.h <= 0) return;
    const logo = r.logo orelse uploadLogo(r.pipeline.device, pixels) catch |err| {
        r.failure = err;
        return;
    };
    r.logo = logo;
    gpu.queue(&r.pipeline, .{ .kind = .texture, .view = logo.view }, .{
        .box = box(rect),
        .shape = .{ radius, radius, 0, 1 },
        .top = channels(r, Color.hex(0xffffff)),
        .bounds = edges(clip),
        .rotation = r.rotation,
    }, activeCorners(r)) catch |err| {
        r.failure = err;
    };
}

const Run = struct { renderer: *Renderer, bounds: gpu.Float4, tint: gpu.Float4 };
fn emitGlyph(run: Run, glyph: dwrite.Glyph) !void {
    const r = run.renderer;
    const sprite = try atlas.sprite(&r.glyphs, &r.pipeline, &r.fonts, glyph) orelse return;
    try gpu.queue(&r.pipeline, .{ .kind = .glyph, .view = sprite.view }, .{
        .box = sprite.box,
        .shape = @splat(0),
        .top = run.tint,
        .bounds = run.bounds,
        .uv = sprite.uv,
        .rotation = r.rotation,
    }, activeCorners(r));
}

// Paths and log rows can contain broken or excessively long external text. Never
// abort the entire frame for one such label. Keep measure and draw identical.
fn displayText(str: []const u8) []const u8 {
    const limit = dwrite.max_text_units;
    if (str.len <= limit) return if (std.unicode.utf8ValidateSlice(str)) str else "\u{fffd}";
    const view = std.unicode.Utf8View.init(str) catch return "\u{fffd}";
    var iter = view.iterator();
    var units: usize = 0;
    var prefix_len: usize = 0;
    while (iter.nextCodepoint()) |cp| {
        units += if (cp > 0xffff) @as(usize, 2) else 1;
        if (units > limit) break;
        prefix_len = iter.i;
    }
    return str[0..prefix_len];
}

pub fn text(r: *Renderer, str: []const u8, rect: Rect, opts: TextOpts) void {
    if (r.failure != null or rect.w <= 0 or rect.h <= 0 or opts.color.a <= 0) return;
    const parent = activeClip(r).bounds;
    const clip = if (opts.clip) intersection(parent, rect) else parent;
    if (clip.w <= 0 or clip.h <= 0) return;
    const run: Run = .{ .renderer = r, .bounds = edges(clip), .tint = channels(r, opts.color) };
    dwrite.draw(&r.fonts, displayText(str), rect, opts, run, emitGlyph) catch |err| {
        r.failure = err;
    };
}

pub fn measure(r: *Renderer, str: []const u8, style: FontStyle) f32 {
    if (r.failure != null) return 0;
    return dwrite.measure(&r.fonts, displayText(str), style) catch |err| {
        r.failure = err;
        return 0;
    };
}

test "display text never splits a surrogate pair or forwards malformed log bytes" {
    var row: [dwrite.max_text_units + 3]u8 = @splat('x');
    @memcpy(row[dwrite.max_text_units - 1 ..], "😀");
    try std.testing.expectEqual(dwrite.max_text_units - 1, displayText(&row).len);
    try std.testing.expectEqualStrings("\u{fffd}", displayText("bad\xff"));
}
