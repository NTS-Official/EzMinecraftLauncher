//! UI-thread R8 glyph cache. Rasters are uploaded once; the CPU keeps only locations.
const std = @import("std");
const c = @import("win32.zig").c;
const gpu = @import("gpu.zig");
const dwrite = @import("dwrite.zig");
const allocator = std.heap.page_allocator;
const extent = 512;
const page_limit = 4;
const entries_per_page = 1024;

const Key = struct {
    face: *c.IDWriteFontFace,
    em_bits: u32,
    index: u16,
    phase: u8,
    sideways: bool,
};
const Slot = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    left: i32,
    top: i32,
};
const Shelf = struct { x: u32 = 0, y: u32 = 0, height: u32 = 0 };
const Page = struct {
    texture: ?gpu.Texture = null,
    entries: std.AutoHashMapUnmanaged(Key, ?Slot) = .empty,
    shelf: Shelf = .{},
    last_used: u64 = 0,
};

pub const Atlas = struct {
    pages: [page_limit]Page = @splat(.{}),
    clock: u64 = 0,
    upload: std.ArrayList(u8) = .empty,
};

pub const Sprite = struct { view: *c.ID3D11ShaderResourceView, box: gpu.Float4, uv: gpu.Float4 };

fn clearPage(page: *Page) void {
    var keys = page.entries.keyIterator();
    while (keys.next()) |key| gpu.release(key.face);
    page.entries.clearRetainingCapacity();
    page.shelf = .{};
}

pub fn deinit(atlas: *Atlas) void {
    for (&atlas.pages) |*page| {
        clearPage(page);
        page.entries.deinit(allocator);
        if (page.texture) |tex| gpu.releaseTexture(tex);
    }
    atlas.upload.deinit(allocator);
    atlas.* = .{};
}

// Include a transparent texel on each side so rotated icons do not bleed into neighbours.
fn place(shelf: *Shelf, mask: dwrite.Mask) ?Slot {
    const w = mask.width + 2;
    const h = mask.height + 2;
    if (w > extent or h > extent) return null;
    var cursor = shelf.*;
    if (cursor.x + w > extent) cursor = .{ .y = cursor.y + cursor.height };
    if (cursor.y + h > extent) return null;
    const slot: Slot = .{ .x = @intCast(cursor.x + 1), .y = @intCast(cursor.y + 1), .width = @intCast(mask.width), .height = @intCast(mask.height), .left = mask.left, .top = mask.top };
    shelf.* = .{ .x = cursor.x + w, .y = cursor.y, .height = @max(cursor.height, h) };
    return slot;
}

const Allocation = struct { page: *Page, slot: ?Slot };
fn reserve(atlas: *Atlas, pipeline: *gpu.Pipeline, mask: ?dwrite.Mask) !Allocation {
    if (mask) |m| if (m.width > extent - 2 or m.height > extent - 2) return error.GlyphTooLarge;
    var cold = &atlas.pages[0];
    for (&atlas.pages) |*page| {
        if (page.last_used < cold.last_used) cold = page;
        if (page.entries.count() >= entries_per_page) continue;
        const slot: ?Slot = if (mask) |m| place(&page.shelf, m) orelse continue else null;
        return .{ .page = page, .slot = slot };
    }
    // The immediate context executes draws before the subsequent texture overwrite.
    try gpu.flush(pipeline);
    clearPage(cold);
    return .{ .page = cold, .slot = if (mask) |m| place(&cold.shelf, m) orelse return error.GlyphTooLarge else null };
}

fn uploadMask(atlas: *Atlas, pipeline: *gpu.Pipeline, allocation: Allocation, mask: dwrite.Mask) !void {
    const page = allocation.page;
    const slot = allocation.slot orelse return error.NoAtlasSlot;
    if (page.texture == null) page.texture = try gpu.createTexture(pipeline.device, .{
        .Width = extent,
        .Height = extent,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = c.DXGI_FORMAT_R8_UNORM,
        .SampleDesc = .{ .Count = 1 },
        .BindFlags = c.D3D11_BIND_SHADER_RESOURCE,
    }, null);
    const pitch = mask.width + 2;
    try atlas.upload.resize(allocator, pitch * (mask.height + 2));
    const pixels = atlas.upload.items;
    @memset(pixels, 0);
    for (0..mask.height) |row| {
        const dst = (row + 1) * pitch + 1;
        const src = row * mask.width;
        @memcpy(pixels[dst..][0..mask.width], mask.pixels[src..][0..mask.width]);
    }
    const box: c.D3D11_BOX = .{ .left = slot.x - 1, .top = slot.y - 1, .right = slot.x + slot.width + 1, .bottom = slot.y + slot.height + 1, .back = 1 };
    const ctx = pipeline.context;
    ctx.lpVtbl[0].UpdateSubresource.?(ctx, @ptrCast(page.texture.?.image), 0, &box, pixels.ptr, pitch, 0);
}

fn lookup(atlas: *Atlas, pipeline: *gpu.Pipeline, text: *dwrite.Text, glyph: dwrite.Glyph, key: Key) !Allocation {
    for (&atlas.pages) |*page| {
        if (page.entries.get(key)) |slot| return .{ .page = page, .slot = slot };
    }
    const mask = try dwrite.rasterize(text, glyph);
    const allocation = try reserve(atlas, pipeline, mask);
    if (mask) |m| try uploadMask(atlas, pipeline, allocation, m);
    try allocation.page.entries.putNoClobber(allocator, key, allocation.slot);
    _ = key.face.lpVtbl[0].AddRef.?(key.face);
    return allocation;
}

const Origin = struct { pixel: f32, phase: u8 };
fn quantize(x: f32) Origin {
    const rounded = @round(x * 4) * 0.25;
    const pixel = @floor(rounded);
    return .{ .pixel = pixel, .phase = @intFromFloat((rounded - pixel) * 4) };
}

pub fn sprite(atlas: *Atlas, pipeline: *gpu.Pipeline, text: *dwrite.Text, glyph: dwrite.Glyph) !?Sprite {
    const x = quantize(glyph.x);
    const y = quantize(glyph.y);
    const key: Key = .{ .face = glyph.face, .em_bits = @bitCast(glyph.size), .index = glyph.index, .phase = x.phase + 4 * y.phase, .sideways = glyph.sideways };
    var fractional = glyph;
    fractional.x = @as(f32, @floatFromInt(x.phase)) * 0.25;
    fractional.y = @as(f32, @floatFromInt(y.phase)) * 0.25;
    const allocation = try lookup(atlas, pipeline, text, fractional, key);
    atlas.clock += 1;
    allocation.page.last_used = atlas.clock;
    const slot = allocation.slot orelse return null;
    const w: f32 = @floatFromInt(slot.width);
    const h: f32 = @floatFromInt(slot.height);
    const texture = allocation.page.texture orelse return error.NoAtlasTexture;
    return .{
        .view = texture.view,
        .box = .{ x.pixel + @as(f32, @floatFromInt(slot.left)), y.pixel + @as(f32, @floatFromInt(slot.top)), w, h },
        .uv = .{ @as(f32, @floatFromInt(slot.x)) / extent, @as(f32, @floatFromInt(slot.y)) / extent, w / extent, h / extent },
    };
}

test "glyph placement reserves padding and does not advance a full page" {
    var shelf: Shelf = .{};
    const mask: dwrite.Mask = .{ .width = 510, .height = 254, .left = 0, .top = 0, .pixels = &.{} };
    try std.testing.expectEqual(1, place(&shelf, mask).?.x);
    try std.testing.expectEqual(257, place(&shelf, mask).?.y);
    const full = shelf;
    try std.testing.expect(place(&shelf, mask) == null);
    try std.testing.expectEqual(full, shelf);
}

test "quarter-pixel glyph origins carry across zero and whole pixels" {
    try std.testing.expectEqual(Origin{ .pixel = -1, .phase = 3 }, quantize(-0.26));
    try std.testing.expectEqual(Origin{ .pixel = 6, .phase = 0 }, quantize(5.96));
}
