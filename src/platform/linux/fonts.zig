//! Fontconfig face selection, HarfBuzz shaping and a bounded, lazy R8 atlas.
const std = @import("std");
const gl = @import("gl");
pub const side = 1024;
pub const logo_side = 128;
pub const Glyph = struct { x: usize, y: usize, w: usize, h: usize, left: i32, top: i32 };
const Face = struct { ft: gl.FT_Face, hb: *gl.hb_font_t, size: u32 = 0 };
pub const Fonts = struct {
    lib: gl.FT_Library,
    faces: [2]Face,
    buffer: *gl.hb_buffer_t,
    cache: std.AutoHashMapUnmanaged(u64, Glyph) = .empty,
    x: usize = logo_side + 2,
    y: usize = 1,
    row: usize = logo_side + 2,
    full: bool = false,
};
fn face(lib: gl.FT_Library, family: [:0]const u8, cjk: bool) !Face {
    const pattern = gl.FcPatternCreate() orelse return error.NoPattern;
    defer gl.FcPatternDestroy(pattern);
    _ = gl.FcPatternAddString(pattern, "family", family.ptr);
    if (cjk) {
        const charset = gl.FcCharSetCreate() orelse return error.NoCharset;
        defer gl.FcCharSetDestroy(charset);
        _ = gl.FcCharSetAddChar(charset, '启');
        _ = gl.FcPatternAddCharSet(pattern, "charset", charset);
        _ = gl.FcPatternAddString(pattern, "lang", "zh-cn");
    }
    _ = gl.FcConfigSubstitute(null, pattern, gl.FcMatchPattern);
    gl.FcDefaultSubstitute(pattern);
    var result: gl.FcResult = undefined;
    const font = gl.FcFontMatch(null, pattern, &result) orelse return error.MissingFont;
    defer gl.FcPatternDestroy(font);
    var file: [*c]u8 = null;
    var index: c_int = 0;
    if (gl.FcPatternGetString(font, "file", 0, &file) != gl.FcResultMatch) return error.MissingFont;
    _ = gl.FcPatternGetInteger(font, "index", 0, &index);
    var ft: gl.FT_Face = null;
    if (gl.FT_New_Face(lib, file, index, &ft) != 0) return error.FontLoadFailed;
    errdefer _ = gl.FT_Done_Face(ft);
    const hb = gl.hb_ft_font_create_referenced(ft) orelse return error.NoFont;
    return .{ .ft = ft, .hb = hb };
}
fn release(f: Face) void {
    gl.hb_font_destroy(f.hb);
    _ = gl.FT_Done_Face(f.ft);
}
pub fn init(family: [:0]const u8) !Fonts {
    var lib: gl.FT_Library = null;
    if (gl.FT_Init_FreeType(&lib) != 0) return error.FontInitFailed;
    errdefer _ = gl.FT_Done_FreeType(lib);
    const normal = try face(lib, family, false);
    errdefer release(normal);
    const cjk = try face(lib, "sans-serif", true);
    errdefer release(cjk);
    if (gl.FT_Get_Char_Index(cjk.ft, '启') == 0) std.log.warn("Install Noto Sans CJK SC for Chinese labels", .{});
    return .{ .lib = lib, .faces = .{ normal, cjk }, .buffer = gl.hb_buffer_create() orelse return error.NoBuffer };
}
pub fn deinit(gpa: std.mem.Allocator, f: *Fonts) void {
    f.cache.deinit(gpa);
    gl.hb_buffer_destroy(f.buffer);
    for (f.faces) |item| release(item);
    _ = gl.FT_Done_FreeType(f.lib);
}
pub fn shape(f: *Fonts, text: []const u8, size: u32) usize {
    const idx: usize = for (text) |byte| {
        if (byte >= 128) break 1;
    } else 0;
    const item = &f.faces[idx];
    if (item.size != size) {
        _ = gl.FT_Set_Pixel_Sizes(item.ft, 0, size);
        gl.hb_ft_font_changed(item.hb);
        item.size = size;
    }
    gl.hb_buffer_reset(f.buffer);
    gl.hb_buffer_add_utf8(f.buffer, text.ptr, @intCast(text.len), 0, @intCast(text.len));
    gl.hb_buffer_guess_segment_properties(f.buffer);
    gl.hb_shape(item.hb, f.buffer, null, 0);
    return idx;
}
pub fn glyph(f: *Fonts, idx: usize, id: u32) ?Glyph {
    const item = f.faces[idx];
    const key = (@as(u64, idx) << 63) | (@as(u64, item.size) << 32) | id;
    if (f.cache.get(key)) |g| return g;
    if (f.cache.count() >= 8192) {
        f.full = true;
        return null;
    }
    if (gl.FT_Load_Glyph(item.ft, id, gl.FT_LOAD_RENDER) != 0) return null;
    const slot = item.ft.*.glyph.*;
    const bmp = slot.bitmap;
    if (bmp.width == 0 or bmp.rows == 0 or bmp.pitch <= 0 or bmp.pixel_mode != gl.FT_PIXEL_MODE_GRAY) return null;
    if (f.x + bmp.width + 1 >= side) {
        f.y += f.row + 2;
        f.x = 1;
        f.row = 0;
    }
    if (f.y + bmp.rows + 1 >= side) {
        f.full = true;
        return null;
    }
    const g: Glyph = .{ .x = f.x, .y = f.y, .w = bmp.width, .h = bmp.rows, .left = slot.bitmap_left, .top = slot.bitmap_top };
    gl.glPixelStorei(gl.GL_UNPACK_ROW_LENGTH, bmp.pitch);
    gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, @intCast(f.x), @intCast(f.y), @intCast(g.w), @intCast(g.h), gl.GL_RED, gl.GL_UNSIGNED_BYTE, bmp.buffer);
    gl.glPixelStorei(gl.GL_UNPACK_ROW_LENGTH, 0);
    f.x += g.w + 2;
    f.row = @max(f.row, g.h);
    f.cache.putAssumeCapacity(key, g);
    return g;
}
pub fn reset(gpa: std.mem.Allocator, f: *Fonts) !void {
    f.cache.clearRetainingCapacity();
    try f.cache.ensureTotalCapacity(gpa, 8192);
    f.x = logo_side + 2;
    f.y = 1;
    f.row = logo_side + 2;
    f.full = false;
    gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_R8, side, side, 0, gl.GL_RED, gl.GL_UNSIGNED_BYTE, null);
    try logo();
}
// The bundled SVG uses polygons in a 2048-unit square. Store its orange and
// white masks in the top-left of the atlas; the shader supplies the blue base.
fn logo() !void {
    var pixels: [logo_side * logo_side]u8 = @splat(0);
    var polygons = std.mem.splitSequence(u8, @import("assets").logo, "<polygon points=\"");
    _ = polygons.next();
    var n: usize = 0;
    while (polygons.next()) |part| : (n += 1) {
        if (n == 0) continue;
        const end = std.mem.findScalar(u8, part, '"') orelse return error.InvalidLogo;
        var coords = std.mem.tokenizeAny(u8, part[0..end], " ,\r\n\t");
        var xy: [64][2]f32 = undefined;
        var len: usize = 0;
        while (coords.next()) |x| {
            if (len == xy.len) return error.InvalidLogo;
            const y = coords.next() orelse return error.InvalidLogo;
            xy[len] = .{ try std.fmt.parseFloat(f32, x), try std.fmt.parseFloat(f32, y) };
            len += 1;
        }
        for (0..logo_side) |row| {
            const y: f32 = @floatFromInt(row * 16 + 8);
            var intersections: [64]f32 = undefined;
            var hits: usize = 0;
            for (xy[0..len], 0..) |a, i| {
                const b = xy[(i + 1) % len];
                if ((a[1] > y) == (b[1] > y)) continue;
                intersections[hits] = a[0] + (y - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
                hits += 1;
            }
            for (0..logo_side) |col| {
                var inside = false;
                for (intersections[0..hits]) |x| {
                    if (x > @as(f32, @floatFromInt(col * 16 + 8))) inside = !inside;
                }
                if (inside) pixels[row * logo_side + col] = if (n <= 3) 128 else 255;
            }
        }
    }
    gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, logo_side, logo_side, gl.GL_RED, gl.GL_UNSIGNED_BYTE, &pixels);
}
