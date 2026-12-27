const std = @import("std");
const gl = @import("gl");
const fonts = @import("fonts.zig");
const Vec = [4]f32;
const Quad = extern struct { bounds: Vec, crop: Vec, color: Vec, params: Vec, aux: Vec };
comptime {
    std.debug.assert(@sizeOf(Quad) == 80);
}
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}
pub fn inside(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}
pub fn crop(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return rect(x, y, @max(0, @min(a.x + a.w, b.x + b.w) - x), @max(0, @min(a.y + a.h, b.y + b.h) - y));
}
pub fn num(v: anytype) f32 {
    return @floatFromInt(v);
}
pub const Material = enum(u8) { pastel, glaze, well, frost, glyph, line, landscape, veil, logo, rim };
pub const Batch = struct {
    program: u32,
    vao: u32 = 0,
    vbo: u32 = 0,
    textures: [2]u32 = @splat(0),
    fbo: u32 = 0,
    target: u32 = 0,
    fw: i32 = 0,
    fh: i32 = 0,
    scale: f32 = 1,
    clip: Rect = undefined,
    font: fonts.Fonts,
    quads: []Quad,
    len: usize = 0,
    missing: usize = 0,
    text_width: f32 = 0,
};
pub fn init(gpa: std.mem.Allocator, family: [:0]const u8) !Batch {
    const program = try @import("root.zig").linkProgram(@embedFile("ui.vert"), @embedFile("ui.frag"));
    errdefer gl.glDeleteProgram(program);
    const quads = try gpa.alloc(Quad, 8192);
    errdefer gpa.free(quads);
    var b: Batch = .{ .font = try fonts.init(family), .program = program, .quads = quads };
    errdefer fonts.deinit(gpa, &b.font);
    gl.glUseProgram(program);
    gl.glGenVertexArrays(1, &b.vao);
    errdefer gl.glDeleteVertexArrays(1, &b.vao);
    gl.glBindVertexArray(b.vao);
    gl.glGenBuffers(1, &b.vbo);
    errdefer gl.glDeleteBuffers(1, &b.vbo);
    gl.glBindBuffer(gl.GL_ARRAY_BUFFER, b.vbo);
    for (0..5) |i| {
        const index: u32 = @intCast(i);
        gl.glEnableVertexAttribArray(index);
        gl.glVertexAttribPointer(index, 4, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(Quad), @ptrFromInt(i * @sizeOf(Vec)));
        gl.glVertexAttribDivisor(index, 1);
    }
    gl.glGenFramebuffers(1, &b.fbo);
    errdefer gl.glDeleteFramebuffers(1, &b.fbo);
    gl.glGenTextures(2, &b.textures);
    errdefer gl.glDeleteTextures(2, &b.textures);
    for (b.textures, 0..) |tex, i| {
        gl.glActiveTexture(@as(u32, gl.GL_TEXTURE0) + @as(u32, @intCast(i)));
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        inline for (.{ gl.GL_TEXTURE_MAG_FILTER, gl.GL_TEXTURE_MIN_FILTER }) |param| gl.glTexParameteri(gl.GL_TEXTURE_2D, param, gl.GL_LINEAR);
        inline for (.{ gl.GL_TEXTURE_WRAP_S, gl.GL_TEXTURE_WRAP_T }) |param| gl.glTexParameteri(gl.GL_TEXTURE_2D, param, gl.GL_CLAMP_TO_EDGE);
    }
    gl.glActiveTexture(gl.GL_TEXTURE0);
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
    try fonts.reset(gpa, &b.font);
    gl.glUniform1i(gl.glGetUniformLocation(program, "atlas"), 0);
    gl.glUniform1i(gl.glGetUniformLocation(program, "backdrop"), 1);
    gl.glEnable(gl.GL_BLEND);
    gl.glBlendFunc(gl.GL_ONE, gl.GL_ONE_MINUS_SRC_ALPHA);
    return b;
}
pub fn deinit(gpa: std.mem.Allocator, b: *Batch) void {
    gl.glDeleteTextures(2, &b.textures);
    gl.glDeleteFramebuffers(1, &b.fbo);
    gl.glDeleteBuffers(1, &b.vbo);
    gl.glDeleteVertexArrays(1, &b.vao);
    gl.glUseProgram(0);
    gl.glDeleteProgram(b.program);
    fonts.deinit(gpa, &b.font);
    gpa.free(b.quads);
}
pub fn changeFont(gpa: std.mem.Allocator, b: *Batch, family: [:0]const u8) !void {
    const updated = try fonts.init(family);
    fonts.deinit(gpa, &b.font);
    b.font = updated;
    try fonts.reset(gpa, &b.font);
}
pub fn begin(gpa: std.mem.Allocator, b: *Batch, fw: i32, fh: i32, w: f32, h: f32, mx: f32, my: f32) !void {
    if (b.fw != fw or b.fh != fh) {
        b.fw = fw;
        b.fh = fh;
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA8, @divCeil(fw, 2), @divCeil(fh, 2), 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, null);
        gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, b.fbo);
        gl.glFramebufferTexture2D(gl.GL_DRAW_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, b.textures[1], 0);
        const ok = gl.glCheckFramebufferStatus(gl.GL_DRAW_FRAMEBUFFER) == gl.GL_FRAMEBUFFER_COMPLETE;
        gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, b.target);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        if (!ok) return error.NoBackdrop;
    }
    if (b.font.full or b.font.cache.count() > 7000) try fonts.reset(gpa, &b.font);
    b.missing = 0;
    b.scale = num(fw) / w;
    b.clip = rect(0, 0, w, h);
    gl.glViewport(0, 0, fw, fh);
    gl.glUniform2f(gl.glGetUniformLocation(b.program, "viewport"), w, h);
    gl.glUniform2f(gl.glGetUniformLocation(b.program, "pointer"), mx, my);
    gl.glUniform1f(gl.glGetUniformLocation(b.program, "scale"), b.scale);
    gl.glClearColor(0, 0, 0, 0);
    gl.glClear(gl.GL_COLOR_BUFFER_BIT);
}
pub fn flush(b: *Batch) void {
    if (b.len == 0) return;
    gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(b.len * @sizeOf(Quad)), b.quads.ptr, gl.GL_STREAM_DRAW);
    gl.glDrawArraysInstanced(gl.GL_TRIANGLE_STRIP, 0, 4, @intCast(b.len));
    b.len = 0;
}
pub fn snapshot(b: *Batch) void {
    flush(b);
    gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, b.fbo);
    gl.glBlitFramebuffer(0, 0, b.fw, b.fh, 0, 0, @divCeil(b.fw, 2), @divCeil(b.fh, 2), gl.GL_COLOR_BUFFER_BIT, gl.GL_LINEAR);
    gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, b.target);
}
fn vec(r: Rect) Vec {
    return .{ r.x, r.y, r.w, r.h };
}
pub fn shape(b: *Batch, r: Rect, radius: f32, c: u32, alpha: f32, kind: Material, value: f32, aux: Vec) void {
    if (r.w <= 0 or r.h <= 0 or b.clip.w <= 0 or b.clip.h <= 0) return;
    if (b.len == b.quads.len) flush(b);
    b.quads[b.len] = .{
        .bounds = vec(r),
        .crop = vec(b.clip),
        .color = .{ num(c >> 16 & 255) / 255, num(c >> 8 & 255) / 255, num(c & 255) / 255, alpha },
        .params = .{ num(@backingInt(kind)), radius, value, 0 },
        .aux = aux,
    };
    b.len += 1;
}
pub fn box(b: *Batch, r: Rect, radius: f32, c: u32, kind: Material) void {
    shape(b, r, radius, c, 1, kind, 0, @splat(0));
}
pub fn line(b: *Batch, x: f32, y: f32, x2: f32, y2: f32, width: f32, c: u32) void {
    shape(b, rect(@min(x, x2) - width, @min(y, y2) - width, @abs(x2 - x) + width * 2, @abs(y2 - y) + width * 2), width / 2, c, 1, .line, 0, .{ x, y, x2, y2 });
}
pub fn logo(b: *Batch, r: Rect) void {
    shape(b, r, 0, 0, 1, .logo, 0, .{ 0, 0, 0.125, 0.125 });
}
pub const Align = enum { left, center, right, tail };
pub fn text(b: *Batch, r: Rect, str: []const u8, size: f32, c: u32, alignment: Align) void {
    if (str.len == 0 or r.w <= 0 or r.h <= 0) return;
    const old = b.clip;
    b.clip = crop(old, r);
    defer b.clip = old;
    if (b.clip.h == 0 or b.clip.w == 0) return;
    const k = b.scale;
    const px: u32 = @intFromFloat(std.math.clamp(@round(size * k), 7, 128));
    const idx = fonts.shape(&b.font, str, px);
    var count: u32 = 0;
    const info = gl.hb_buffer_get_glyph_infos(b.font.buffer, &count);
    const pos = gl.hb_buffer_get_glyph_positions(b.font.buffer, &count);
    var length: f32 = 0;
    for (pos[0..count]) |v| length += num(v.x_advance) / 64;
    b.text_width = length / k;
    const gap = r.w * k - length;
    const offset = switch (alignment) {
        .left => 0,
        .tail => @min(0, gap),
        .center => @max(0, gap * 0.5),
        .right => gap,
    };
    var x = r.x * k + offset;
    const baseline = @round((r.y + r.h * 0.5) * k + num(px) * 0.36);
    for (info[0..count], pos[0..count]) |id, v| {
        if (x > (r.x + r.w) * k) break;
        if (id.codepoint == 0) b.missing += 1;
        if (fonts.glyph(&b.font, idx, id.codepoint)) |g| {
            const u = @round(x + num(v.x_offset) / 64) + num(g.left);
            const y = baseline - num(g.top) - @round(num(v.y_offset) / 64);
            shape(b, rect(u / k, y / k, num(g.w) / k, num(g.h) / k), 0, c, 1, .glyph, 0, .{ num(g.x) / fonts.side, num(g.y) / fonts.side, num(g.w) / fonts.side, num(g.h) / fonts.side });
        }
        x += num(v.x_advance) / 64;
    }
}
