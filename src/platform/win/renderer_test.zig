const std = @import("std");
const c = @import("win32.zig").c;
const draw = @import("renderer.zig");
const gpu = @import("gpu.zig");

const width = 93;
const height = 64;
const canvas: draw.Rect = .{ .x = 0, .y = 0, .w = width, .h = height };
const Pixel = [4]u8;
const Frame = [height][width]Pixel;
const texture_desc: c.D3D11_TEXTURE2D_DESC = .{
    .Width = width,
    .Height = height,
    .MipLevels = 1,
    .ArraySize = 1,
    .Format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
    .SampleDesc = .{ .Count = 1 },
    .Usage = c.D3D11_USAGE_DEFAULT,
    .BindFlags = c.D3D11_BIND_RENDER_TARGET,
};
pub const Surface = struct {
    desc: c.D3D11_TEXTURE2D_DESC,
    device: *c.ID3D11Device,
    context: *c.ID3D11DeviceContext,
    image: *c.ID3D11Texture2D,
};

fn createTexture(device: *c.ID3D11Device, desc: *const c.D3D11_TEXTURE2D_DESC) !*c.ID3D11Texture2D {
    var out: ?*c.ID3D11Texture2D = null;
    try gpu.check(device.lpVtbl[0].CreateTexture2D.?(device, desc, null, &out));
    return out orelse error.NoTestTexture;
}

pub fn initSurface(w: u32, h: u32) !Surface {
    var desc = texture_desc;
    desc.Width = w;
    desc.Height = h;
    var device: ?*c.ID3D11Device = null;
    var context: ?*c.ID3D11DeviceContext = null;
    const hr = c.D3D11CreateDevice(
        null,
        c.D3D_DRIVER_TYPE_WARP,
        null,
        c.D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        null,
        0,
        c.D3D11_SDK_VERSION,
        &device,
        null,
        &context,
    );
    errdefer if (device) |ptr| gpu.release(ptr);
    errdefer if (context) |ptr| gpu.release(ptr);
    try gpu.check(hr);
    const dev = device orelse return error.NoWarpDevice;
    const ctx = context orelse return error.NoWarpContext;
    return .{ .device = dev, .context = ctx, .image = try createTexture(dev, &desc), .desc = desc };
}

fn initWarpSurface() !Surface {
    return initSurface(width, height);
}

pub fn deinitSurface(surface: Surface) void {
    gpu.release(surface.image);
    gpu.release(surface.context);
    gpu.release(surface.device);
}

pub fn readSurface(surface: Surface, pixels: [][4]u8) !void {
    const w: usize = surface.desc.Width;
    const h: usize = surface.desc.Height;
    if (pixels.len != w * h) return error.InvalidPixelBuffer;
    var desc = surface.desc;
    desc.Usage = c.D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = c.D3D11_CPU_ACCESS_READ;
    const staging = try createTexture(surface.device, &desc);
    defer gpu.release(staging);

    const ctx = surface.context;
    const api = ctx.lpVtbl[0];
    gpu.unbind(ctx);
    api.CopyResource.?(ctx, @ptrCast(staging), @ptrCast(surface.image));
    var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
    // Map in blocking mode waits for the copy before exposing the pixels.
    try gpu.check(api.Map.?(ctx, @ptrCast(staging), 0, c.D3D11_MAP_READ, 0, &mapped));
    defer api.Unmap.?(ctx, @ptrCast(staging), 0);
    const src: [*]const u8 = @ptrCast(mapped.pData orelse return error.NoReadbackData);
    const row_bytes = w * @sizeOf(Pixel);
    if (mapped.RowPitch < row_bytes) return error.InvalidPixelRowPitch;

    for (0..h) |y| {
        const offset = y * @as(usize, mapped.RowPitch);
        @memcpy(std.mem.sliceAsBytes(pixels[y * w ..][0..w]), src[offset..][0..row_bytes]);
    }
}

fn readPixels(surface: Surface) !Frame {
    var frame: Frame = undefined;
    try readSurface(surface, @as([*]Pixel, @ptrCast(&frame))[0 .. width * height]);
    return frame;
}

const Sample = struct { label: []const u8, x: usize, y: usize, rgba: Pixel };
const channel_tolerance = 2;

fn expectPixels(frame: *const Frame, samples: []const Sample) !void {
    for (samples) |sample| {
        const bgra = frame[sample.y][sample.x];
        const rgba: Pixel = .{ bgra[2], bgra[1], bgra[0], bgra[3] };
        for (rgba, sample.rgba) |actual, expected| {
            if (@abs(@as(i16, actual) - expected) <= channel_tolerance) continue;
            std.debug.print("{s} at ({d}, {d}): RGBA {any}, expected {any} +/- {d}\n", .{
                sample.label, sample.x, sample.y, rgba, sample.rgba, channel_tolerance,
            });
            return error.UnexpectedPixel;
        }
    }
}

test "WARP geometry clips fractional edges, rounds corners and interpolates gradients" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    try draw.begin(&r, draw.Color.hex(0x000000));

    draw.pushClip(&r, .{ .x = 8.5, .y = 8, .w = 16, .h = 16 });
    draw.fillRect(&r, .{ .x = 4, .y = 4, .w = 26, .h = 26 }, draw.Color.hex(0x00ff00));
    draw.popClip(&r);
    draw.fillRound(&r, .{ .x = 30, .y = 8, .w = 16, .h = 16 }, 7, draw.Color.hex(0xffffff));
    draw.fillVerticalGradient(&r, .{ .x = 52, .y = 8, .w = 20, .h = 16 }, draw.Color.hex(0xff0000), draw.Color.hex(0x0000ff));
    try draw.end(&r);

    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "outside clip", .x = 7, .y = 12, .rgba = .{ 0, 0, 0, 255 } },
        .{ .label = "half-pixel clip edge", .x = 8, .y = 12, .rgba = .{ 0, 128, 0, 255 } },
        .{ .label = "inside clip", .x = 12, .y = 12, .rgba = .{ 0, 255, 0, 255 } },
        .{ .label = "rounded corner", .x = 30, .y = 8, .rgba = .{ 0, 0, 0, 255 } },
        .{ .label = "rounded interior after clip pop", .x = 38, .y = 16, .rgba = .{ 255, 255, 255, 255 } },
        .{ .label = "gradient near top", .x = 62, .y = 9, .rgba = .{ 231, 0, 24, 255 } },
        .{ .label = "gradient near bottom", .x = 62, .y = 22, .rgba = .{ 24, 0, 231, 255 } },
    });
}

test "WARP opacity applies once to the composite of overlapping translucent shapes" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    try draw.begin(&r, draw.Color.hex(0x00ff00));

    draw.pushClip(&r, .{ .x = 5, .y = 4, .w = 65, .h = 32 });
    draw.pushOpacity(&r, 0.5);
    draw.fillRect(&r, .{ .x = 8, .y = 8, .w = 32, .h = 24 }, draw.Color.hex(0xff0000).withAlpha(0.5));
    draw.fillRect(&r, .{ .x = 24, .y = 8, .w = 32, .h = 24 }, draw.Color.hex(0x0000ff).withAlpha(0.5));
    draw.popOpacity(&r);
    draw.popClip(&r);
    try draw.end(&r);

    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "red alone", .x = 12, .y = 16, .rgba = .{ 64, 191, 0, 255 } },
        // The group contains premultiplied (1/4, 0, 1/2) with opacity 3/4 before it is halved.
        .{ .label = "red behind blue in group", .x = 32, .y = 16, .rgba = .{ 32, 159, 64, 255 } },
        .{ .label = "blue alone", .x = 48, .y = 16, .rgba = .{ 0, 191, 64, 255 } },
        .{ .label = "untouched backdrop", .x = 64, .y = 16, .rgba = .{ 0, 255, 0, 255 } },
    });
}

test "WARP DirectWrite renders the horizontal stroke of the Han glyph 一" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    try draw.begin(&r, draw.Color.hex(0x000000));
    draw.text(&r, "一", .{ .x = 12, .y = 8, .w = 56, .h = 44 }, .{
        .size = 32,
        .alignment = .center,
        .color = draw.Color.hex(0xffffff),
    });
    try draw.end(&r);

    const frame = try readPixels(surface);
    var lo_x: usize = width;
    var lo_y: usize = height;
    var hi_x: usize = 0;
    var hi_y: usize = 0;
    var ink: usize = 0;
    for (&frame, 0..) |*row, y| {
        for (row, 0..) |pixel, x| {
            if (pixel[2] < 48) continue;
            lo_x = @min(lo_x, x);
            lo_y = @min(lo_y, y);
            hi_x = @max(hi_x, x);
            hi_y = @max(hi_y, y);
            ink += 1;
        }
    }
    // The single stroke is wide and short; a missing-glyph box must fail too.
    const ink_w = (hi_x + 1) -| lo_x;
    const ink_h = (hi_y + 1) -| lo_y;
    if (ink < 16 or ink_w < 16 or ink_h > 10) {
        std.debug.print("expected a wide, short stroke for 一; got {d} lit pixels in {d}x{d} at ({d}, {d})\n", .{
            ink, ink_w, ink_h, lo_x, lo_y,
        });
        return error.UnexpectedHanGlyph;
    }
}

test "WARP draws a premultiplied logo and a rotated non-square quad" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    try draw.begin(&r, draw.Color.hex(0x000000).withAlpha(0));
    const pixels: [64 * 64]Pixel = @splat(.{ 0, 128, 255, 128 });
    draw.drawLogo(&r, .{ .x = 4, .y = 4, .w = 32, .h = 32 }, 7, std.mem.asBytes(&pixels));
    draw.rotateAround(&r, 60, 32, 90);
    draw.fillRect(&r, .{ .x = 44, .y = 30, .w = 32, .h = 4 }, draw.Color.hex(0xffffff));
    draw.resetTransform(&r);
    try draw.end(&r);
    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "logo texel", .x = 20, .y = 20, .rgba = .{ 128, 64, 0, 128 } },
        .{ .label = "rotated interior", .x = 60, .y = 21, .rgba = .{ 255, 255, 255, 255 } },
        .{ .label = "original horizontal axis", .x = 48, .y = 32, .rgba = .{ 0, 0, 0, 0 } },
    });
}

test "WARP atlas eviction preserves previously queued glyphs" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const left: draw.Rect = .{ .x = 1, .y = 2, .w = 44, .h = 60 };
    const style: draw.TextOpts = .{ .size = 28, .color = draw.Color.hex(0xffffff) };
    try draw.begin(&r, draw.Color.hex(0x000000));
    draw.text(&r, "A", left, style);
    try draw.end(&r);
    const reference = try readPixels(surface);
    try draw.begin(&r, draw.Color.hex(0x000000));
    draw.text(&r, "A", left, style);
    // More than four pages of unique large rasters after a queued draw using page one.
    for (320..340) |size| draw.text(&r, "W", .{ .x = 48, .y = -100, .w = 440, .h = 440 }, .{ .size = @floatFromInt(size) });
    try draw.end(&r);
    const frame = try readPixels(surface);
    for (&reference, &frame) |*expected, *actual| try std.testing.expectEqualSlices(Pixel, expected[0..44], actual[0..44]);
}

test "WARP top-left corner and one-pixel inset stroke stay aligned across DPI scales" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        try draw.begin(&r, draw.Color.hex(0x000000));
        const panel: draw.Rect = .{ .x = 4 * scale, .y = 4 * scale, .w = 40 * scale, .h = 24 * scale };
        draw.fillRoundTopLeft(&r, panel, 6 * scale, draw.Color.hex(0xffffff));
        draw.strokeRound(&r, panel.inset(3 * scale), 2 * scale, draw.Color.hex(0x0000ff), 1);
        try draw.end(&r);
        const frame = try readPixels(surface);
        const start: usize = @intFromFloat(panel.x);
        const right: usize = @intFromFloat(panel.right());
        const border: usize = @intFromFloat(@round(7 * scale));
        try expectPixels(&frame, &.{
            .{ .label = "round top left", .x = start, .y = start, .rgba = .{ 0, 0, 0, 255 } },
            .{ .label = "square top right", .x = right - 1, .y = start, .rgba = .{ 255, 255, 255, 255 } },
            .{ .label = "stroke", .x = 29, .y = border, .rgba = .{ 0, 0, 255, 255 } },
            .{ .label = "stroke interior", .x = 29, .y = border + 1, .rgba = .{ 255, 255, 255, 255 } },
        });
    }
}

test "WARP solid and logo draws respect the rounded parent and fractional child clip" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const panel: draw.Rect = .{ .x = 8, .y = 8, .w = 40, .h = 32 };
    const child: draw.Rect = .{ .x = 10.5, .y = 0, .w = 44, .h = 48 };
    const white = draw.Color.hex(0xffffff);
    const logo: [64 * 64]Pixel = @splat(@splat(255));

    for ([_]enum { solid, texture }{ .solid, .texture }) |source| {
        try draw.begin(&r, white.withAlpha(0));
        draw.pushClipTopLeft(&r, panel, 12);
        draw.pushClip(&r, child);
        switch (source) {
            .solid => draw.fillRect(&r, canvas, white),
            .texture => draw.drawLogo(&r, canvas, 0, std.mem.asBytes(&logo)),
        }
        draw.popClip(&r);
        draw.popClip(&r);
        draw.fillRect(&r, .{ .x = 5, .y = 5, .w = 3, .h = 3 }, white);
        try draw.end(&r);
        const frame = try readPixels(surface);
        try expectPixels(&frame, &.{
            .{ .label = "corner cutout", .x = 10, .y = 9, .rgba = @splat(0) },
            .{ .label = "antialiased arc", .x = 11, .y = 11, .rgba = @splat(122) },
            .{ .label = "fractional child edge", .x = 10, .y = 25, .rgba = @splat(128) },
            .{ .label = "square upper right", .x = 47, .y = 8, .rgba = @splat(255) },
            .{ .label = "outside the right edge", .x = 48, .y = 8, .rgba = @splat(0) },
            .{ .label = "drawing after both clips pop", .x = 6, .y = 6, .rgba = @splat(255) },
        });
    }
}

test "WARP glyph coverage keeps the rounded parent when text clips to its own rect" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const white = draw.Color.hex(0xffffff);
    const panel: draw.Rect = .{ .x = 8, .y = 16, .w = 40, .h = 32 };
    const text_box: draw.Rect = .{ .x = 0, .y = 0, .w = 64, .h = 60 };
    const opts: draw.TextOpts = .{ .size = 48, .color = white, .vcenter = false };

    try draw.begin(&r, white.withAlpha(0));
    draw.text(&r, "██", text_box, opts);
    try draw.end(&r);
    const reference = try readPixels(surface);
    try std.testing.expect(reference[17][9][3] > 128 and reference[19][11][3] > 128 and reference[20][24][3] > 128);

    try draw.begin(&r, white.withAlpha(0));
    draw.pushClipTopLeft(&r, panel, 12);
    draw.text(&r, "██", text_box, opts);
    draw.popClip(&r);
    try draw.end(&r);
    const frame = try readPixels(surface);
    const arc_alpha: u8 = @intCast((@as(u16, reference[19][11][3]) * 122 + 127) / 255);
    try expectPixels(&frame, &.{
        .{ .label = "glyph ink removed by corner", .x = 9, .y = 17, .rgba = @splat(0) },
        .{ .label = "glyph ink on arc", .x = 11, .y = 19, .rgba = @splat(arc_alpha) },
        .{ .label = "glyph ink inside", .x = 24, .y = 20, .rgba = reference[20][24] },
    });
}

test "WARP opacity applies the inherited arc once and keeps child clips" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const panel: draw.Rect = .{ .x = 8, .y = 8, .w = 40, .h = 32 };
    const red = draw.Color.hex(0xff0000);
    const blue = draw.Color.hex(0x0000ff);
    try draw.begin(&r, blue.withAlpha(0));
    draw.pushClipTopLeft(&r, panel, 12);
    draw.pushOpacity(&r, 0.5);
    draw.pushClip(&r, .{ .x = 0, .y = 0, .w = 34.5, .h = 64 });
    draw.pushClipTopLeft(&r, panel, 12);
    draw.fillRect(&r, canvas, red);
    draw.fillRect(&r, canvas, blue);
    draw.popClip(&r);
    draw.popClip(&r);
    draw.pushClipTopLeft(&r, .{ .x = 35, .y = 8, .w = 30, .h = 32 }, 8);
    draw.fillRect(&r, canvas, red);
    draw.popClip(&r);
    draw.popOpacity(&r);
    draw.popClip(&r);
    try draw.end(&r);
    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "parent corner stays transparent", .x = 8, .y = 8, .rgba = @splat(0) },
        .{ .label = "overlap does not brighten the arc", .x = 11, .y = 11, .rgba = .{ 0, 0, 61, 61 } },
        .{ .label = "interior is half opaque blue", .x = 18, .y = 18, .rgba = .{ 0, 0, 128, 128 } },
        .{ .label = "fractional child edge blends each draw inside the layer", .x = 34, .y = 18, .rgba = .{ 32, 0, 64, 96 } },
        .{ .label = "child arc removes the top left of red", .x = 35, .y = 8, .rgba = @splat(0) },
        .{ .label = "red inside both rounded clips", .x = 44, .y = 9, .rgba = .{ 128, 0, 0, 128 } },
        .{ .label = "parent still clips the child on the right", .x = 48, .y = 9, .rgba = @splat(0) },
    });
}

test "WARP overlapping rounded clips keep both arcs in the same target" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const white = draw.Color.hex(0xffffff);
    try draw.begin(&r, white.withAlpha(0));
    draw.pushClipTopLeft(&r, .{ .x = 8, .y = 16, .w = 40, .h = 34 }, 16);
    draw.pushClipTopLeft(&r, .{ .x = 14, .y = 10, .w = 40, .h = 34 }, 16);
    draw.fillRect(&r, canvas, white);
    draw.popClip(&r);
    draw.popClip(&r);
    try draw.end(&r);
    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "parent arc", .x = 19, .y = 16, .rgba = @splat(92) },
        .{ .label = "child arc", .x = 14, .y = 21, .rgba = @splat(92) },
        .{ .label = "inside both", .x = 20, .y = 23, .rgba = @splat(255) },
    });
}

test "WARP top-left inset stroke follows both straight edges and the arc without closing the outline" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const panel: draw.Rect = .{ .x = 8, .y = 8, .w = 36, .h = 30 };
    const white = draw.Color.hex(0xffffff);
    try draw.begin(&r, white.withAlpha(0));
    draw.strokeTopLeft(&r, panel, 12, white, 1.5);
    draw.fillRoundTopLeft(&r, .{ .x = 52, .y = panel.y, .w = panel.w, .h = panel.h }, 12, white);
    try draw.end(&r);
    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "top edge", .x = 26, .y = 8, .rgba = @splat(255) },
        .{ .label = "fractional top width", .x = 26, .y = 9, .rgba = @splat(128) },
        .{ .label = "left edge", .x = 8, .y = 26, .rgba = @splat(255) },
        .{ .label = "fractional left width", .x = 9, .y = 26, .rgba = @splat(128) },
        .{ .label = "outer arc coverage", .x = 11, .y = 11, .rgba = @splat(122) },
        .{ .label = "fill uses the same outer arc", .x = 55, .y = 11, .rgba = @splat(122) },
        .{ .label = "inner arc coverage", .x = 12, .y = 12, .rgba = @splat(155) },
        .{ .label = "inside the arc band", .x = 13, .y = 13, .rgba = @splat(0) },
        .{ .label = "cutout", .x = 8, .y = 8, .rgba = @splat(0) },
        .{ .label = "top edge ends at the right", .x = 43, .y = 8, .rgba = @splat(255) },
        .{ .label = "no right edge", .x = 43, .y = 22, .rgba = @splat(0) },
        .{ .label = "left edge ends at the bottom", .x = 8, .y = 37, .rgba = @splat(255) },
        .{ .label = "no bottom edge", .x = 24, .y = 37, .rgba = @splat(0) },
    });
}

test "WARP nested alpha scales each primitive before blending and restores its parent" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const red = draw.Color.hex(0xff0000);
    const blue = draw.Color.hex(0x0000ff);
    const white = draw.Color.hex(0xffffff);
    const rect: draw.Rect = .{ .x = 8, .y = 8, .w = 28, .h = 20 };
    const pixels: [64 * 64]Pixel = @splat(.{ 0, 128, 255, 128 });
    try draw.begin(&r, white.withAlpha(0));

    draw.pushAlpha(&r, 0.5);
    draw.fillRect(&r, rect, red.withAlpha(0.5));
    draw.pushAlpha(&r, 0.5);
    draw.fillRound(&r, .{ .x = 24, .y = 8, .w = 26, .h = 20 }, 4, blue);
    draw.drawLogo(&r, .{ .x = 56, .y = 8, .w = 20, .h = 20 }, 2, std.mem.asBytes(&pixels));
    draw.popAlpha(&r);
    draw.line(&r, .{ .x = 8, .y = 33 }, .{ .x = 36, .y = 33 }, white, 2);
    draw.pushOpacity(&r, 0.5);
    draw.fillRect(&r, .{ .x = 40, .y = 36, .w = 20, .h = 12 }, red);
    draw.popOpacity(&r);
    draw.popAlpha(&r);
    draw.fillRect(&r, .{ .x = 8, .y = 40, .w = 20, .h = 12 }, white);
    try draw.end(&r);

    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "color alpha times scope", .x = 12, .y = 16, .rgba = .{ 64, 0, 0, 64 } },
        .{ .label = "two separately blended draws", .x = 28, .y = 16, .rgba = .{ 48, 0, 64, 112 } },
        .{ .label = "nested scope", .x = 44, .y = 16, .rgba = .{ 0, 0, 64, 64 } },
        .{ .label = "premultiplied logo", .x = 64, .y = 16, .rgba = .{ 32, 16, 0, 32 } },
        .{ .label = "parent alpha restored", .x = 20, .y = 32, .rgba = @splat(128) },
        .{ .label = "layer composites without multiplying scope again", .x = 48, .y = 40, .rgba = .{ 64, 0, 0, 64 } },
        .{ .label = "default alpha restored", .x = 12, .y = 44, .rgba = @splat(255) },
    });
}

test "WARP alpha multiplies DirectWrite text and icon coverage" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const white = draw.Color.hex(0xffffff);
    const label: draw.Rect = .{ .x = 0, .y = 0, .w = 46, .h = height };
    const icon: draw.Rect = .{ .x = 46, .y = 0, .w = width - 46, .h = height };
    const tint = white.withAlpha(0.8);
    const text_opts: draw.TextOpts = .{ .size = 32, .color = tint };
    const icon_opts: draw.TextOpts = .{ .size = 32, .color = tint, .family = .icon };
    var frames: [2]Frame = undefined;
    for (&frames, [_]f32{ 1, 0.25 }) |*frame, alpha| {
        try draw.begin(&r, white.withAlpha(0));
        draw.pushAlpha(&r, alpha);
        draw.text(&r, "一", label, text_opts);
        draw.text(&r, "\u{e8b7}", icon, icon_opts);
        draw.popAlpha(&r);
        try draw.end(&r);
        frame.* = try readPixels(surface);
    }

    var ink: [2]usize = @splat(0);
    for (&frames[0], &frames[1]) |*reference, *faded| {
        for (reference, faded, 0..) |source, pixel, x| {
            if (source[3] > 128) ink[@intFromBool(x >= 46)] += 1;
            const expected: u8 = @intCast((@as(u16, source[3]) + 2) / 4);
            for (pixel) |channel| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expected)), @as(f32, @floatFromInt(channel)), 1);
        }
    }
    try std.testing.expect(ink[0] > 0);
    try std.testing.expect(ink[1] > 0);
}

test "WARP glow falls off to transparency within its elliptical bounds" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const white = draw.Color.hex(0xffffff);
    try draw.begin(&r, white.withAlpha(0));
    draw.pushClip(&r, .{ .x = 0, .y = 0, .w = 61.5, .h = height });
    draw.pushAlpha(&r, 0.5);
    draw.fillGlow(&r, .{ .x = 16, .y = 16, .w = 61, .h = 31 }, white.withAlpha(0.8));
    draw.popAlpha(&r);
    draw.popClip(&r);
    try draw.end(&r);

    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{
        .{ .label = "center", .x = 46, .y = 31, .rgba = @splat(102) },
        .{ .label = "halfway along long radius", .x = 31, .y = 31, .rgba = @splat(52) },
        .{ .label = "halfway along short radius", .x = 46, .y = 39, .rgba = @splat(49) },
        .{ .label = "fractional clip halves glow coverage", .x = 61, .y = 31, .rgba = @splat(26) },
        .{ .label = "faint before the edge", .x = 22, .y = 31, .rgba = @splat(12) },
        .{ .label = "transparent near the edge", .x = 16, .y = 31, .rgba = @splat(0) },
        .{ .label = "inside rect but outside ellipse", .x = 20, .y = 44, .rgba = @splat(0) },
        .{ .label = "outside rect", .x = 15, .y = 31, .rgba = @splat(0) },
    });
}

test "WARP alpha scopes must balance within a frame" {
    const surface = try initWarpSurface();
    defer deinitSurface(surface);
    var r = try draw.initOffscreen(surface.device, surface.context, surface.image, canvas);
    defer draw.deinit(&r);
    const clear = draw.Color.hex(0).withAlpha(0);

    try draw.begin(&r, clear);
    draw.popAlpha(&r);
    try std.testing.expectError(error.UnbalancedAlpha, draw.end(&r));
    try draw.begin(&r, clear);
    draw.pushAlpha(&r, 0);
    try std.testing.expectError(error.UnbalancedAlpha, draw.end(&r));
    try draw.begin(&r, clear);
    draw.fillRect(&r, canvas, draw.Color.hex(0xffffff));
    try draw.end(&r);
    const frame = try readPixels(surface);
    try expectPixels(&frame, &.{.{ .label = "next frame clears alpha", .x = 0, .y = 0, .rgba = @splat(255) }});
}
