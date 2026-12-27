//! Render through the same surface as the interactive UI, including its hit map.
const std = @import("std");
const linux = @import("linux");
const gl = linux.gl;
const d = linux.draw;
const m = @import("model.zig");
const c = @import("controls.zig");
const theme = @import("theme.zig");
const render = @import("root.zig").render;
const Window = linux.host.Window;

fn readback(init: std.process.Init, u: *c.Ui, name: []const u8) !u64 {
    const b = u.b;
    const stride: usize = @intCast(b.fw * 3);
    const h: usize = @intCast(b.fh);
    const pixels = try init.gpa.alloc(u8, stride * h);
    defer init.gpa.free(pixels);
    gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
    gl.glReadPixels(0, 0, b.fw, b.fh, gl.GL_RGB, gl.GL_UNSIGNED_BYTE, pixels.ptr);
    if (gl.glGetError() != gl.GL_NO_ERROR) return error.ReadbackFailed;
    if (b.missing != 0 or b.font.full) {
        std.log.err("{s}: {d} missing glyphs, atlas full {}", .{ name, b.missing, b.font.full });
        return error.GlyphCheckFailed;
    }
    var changes: usize = 0;
    for (0..h) |i| {
        const line = pixels[i * stride ..][0..stride];
        var x: usize = stride / 4;
        while (x + 6 < stride) : (x += 3) {
            if (@abs(@as(i16, line[x]) - line[x + 3]) > 32) changes += 1;
        }
    }
    if (changes < 200) return error.EmptyContent;
    if (init.environ_map.get("EMCL_PREVIEW_SHOTS")) |dir| {
        const path = try init.gpa.print("{s}/{s}.ppm", .{ dir, name });
        defer init.gpa.free(path);
        const file = try std.Io.Dir.cwd().createFile(init.io, path, .{});
        defer file.close(init.io);
        var head: [64]u8 = undefined;
        try file.writeStreamingAll(init.io, try std.mem.print(&head, "P6\n{d} {d}\n255\n", .{ b.fw, b.fh }));
        var i = h;
        while (i > 0) {
            i -= 1;
            try file.writeStreamingAll(init.io, pixels[i * stride ..][0..stride]);
        }
    }
    return std.hash.Wyhash.hash(0, pixels);
}
fn click(u: *c.Ui, w: *Window, a: m.Action) !void {
    for (u.hits[0..u.len]) |hit| {
        if (!std.meta.eql(hit.action, a) or hit.visible.h < 1 or hit.visible.w < 1) continue;
        inline for (.{ true, false }) |down| c.handle(u, w.handle, .{ .mouse = .{ .x = hit.visible.x + hit.visible.w / 2, .y = hit.visible.y + hit.visible.h / 2, .down = down } });
        return;
    }
    std.log.err("No visible target for {s}", .{@tagName(a)});
    return error.NoControl;
}
fn key(u: *c.Ui, w: *Window, code: c_int, mods: c_int) void {
    c.handle(u, w.handle, .{ .key = .{ .code = code, .mods = mods } });
}
fn frame(init: std.process.Init, u: *c.Ui, w: *Window, pref: theme.Preferences) !void {
    m.tick(u.s, 0, 0);
    try render(init, u, w, pref, u.b.fw, u.b.fh);
}
fn checkBarAlpha(fw: i32, fh: i32, blur: bool) !void {
    // Sample the left margin away from controls. OpenGL starts at the bottom.
    const bar: u8 = if (blur) 224 else 255;
    for ([_]i32{ 6, @divTrunc(fh, 2), fh - 7 }, [_]u8{ bar, 255, bar }) |y, expected| {
        var pixel: [4]u8 = undefined;
        gl.glReadPixels(@divTrunc(fw, 128), y, 1, 1, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &pixel);
        if (gl.glGetError() != gl.GL_NO_ERROR) return error.ReadbackFailed;
        if (@abs(@as(i16, pixel[3]) - expected) > 1) return error.UnexpectedWindowAlpha;
    }
}
pub fn verify(init: std.process.Init, u: *c.Ui, w: *Window, pref: theme.Preferences) !void {
    var width: i32 = 0;
    var height: i32 = 0;
    gl.glfwGetFramebufferSize(w.handle, &width, &height);
    if (width <= 0 or height <= 0) return error.NoFramebuffer;
    const s = u.s;
    var hashes: [7]u64 = undefined;
    for (std.meta.tags(m.Page), 0..) |page, i| {
        s.page = page;
        try render(init, u, w, pref, width, height);
        try checkBarAlpha(width, height, w.blur);
        hashes[i] = try readback(init, u, @tagName(page));
        if (std.mem.findScalar(u64, hashes[0..i], hashes[i]) != null) return error.DuplicatePage;
    }
    std.log.info("Verified seven pages at {d}x{d}", .{ width, height });
    // A synchronous timing sample includes submission and GPU completion,
    // excluding swaps, event waits and screenshot serialization.
    s.page = .play;
    var times: [31]i64 = undefined;
    gl.glFinish();
    for (&times, 0..) |*sample, i| {
        const before = std.Io.Timestamp.now(init.io, .awake);
        u.mx = 500 + d.num(i) * 12;
        u.my = 530;
        s.slide.x = 72 * @exp(-d.num(i) / 5);
        try render(init, u, w, pref, width, height);
        gl.glFinish();
        sample.* = before.durationTo(std.Io.Timestamp.now(init.io, .awake)).toMicroseconds();
    }
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    std.log.info("31 animation frames, median {d} us, p95 {d} us", .{ times[15], times[29] });
    u.mx = -1;
    u.my = -1;
    s.slide = .{};
    try frame(init, u, w, pref);
    for (0..u.len) |_| key(u, w, gl.GLFW_KEY_TAB, 0);
    if (u.focus != .launch) return error.FocusOrder;
    s.page = .settings;
    try frame(init, u, w, pref);
    try click(u, w, .{ .theme = .dark });
    try click(u, w, .language);
    try frame(init, u, w, pref);
    try click(u, w, .{ .page = .accounts });
    try frame(init, u, w, pref);
    try click(u, w, .{ .open = .add });
    try frame(init, u, w, pref);
    if (u.len != 3 or s.input != .draft) return error.ModalFocus;
    key(u, w, gl.GLFW_KEY_TAB, 0);
    key(u, w, gl.GLFW_KEY_TAB, gl.GLFW_MOD_SHIFT);
    if (s.input != .draft) return error.ModalFocus;
    for ("Alex") |ch| c.handle(u, w.handle, .{ .char = ch });
    try frame(init, u, w, pref);
    _ = try readback(init, u, "dialog");
    key(u, w, gl.GLFW_KEY_ENTER, 0);
    if (s.users != 2 or s.active != 1) return error.AccountFailed;
    try frame(init, u, w, pref);
    try click(u, w, .{ .page = .downloads });
    try frame(init, u, w, pref);
    try click(u, w, .{ .download = 3 });
    key(u, w, gl.GLFW_KEY_ENTER, 0);
    m.tick(s, 3, 1);
    if (!s.installed[3] or s.selected != 3 or s.page != .play) return error.InstallFailed;
    try frame(init, u, w, pref);
    try click(u, w, .{ .open = .accounts });
    try frame(init, u, w, pref);
    _ = try readback(init, u, "menu");
    key(u, w, gl.GLFW_KEY_DOWN, 0);
    key(u, w, gl.GLFW_KEY_ENTER, 0);
    if (s.active != 0 or s.overlay != .none) return error.MenuFailed;
    try frame(init, u, w, pref);
    try click(u, w, .launch);
    m.tick(s, 3, 1);
    if (s.job != .running) return error.LaunchFailed;
    try frame(init, u, w, pref);
    try click(u, w, .cancel);
    key(u, w, gl.GLFW_KEY_LEFT, gl.GLFW_MOD_ALT);
    if (s.job != .idle or s.page != .downloads) return error.BackFailed;
    try frame(init, u, w, pref);
    try click(u, w, .{ .download = 0 });
    key(u, w, gl.GLFW_KEY_ESCAPE, 0);
    if (s.overlay != .none or gl.glfwWindowShouldClose(w.handle) != 0) return error.EscapeFailed;
    std.log.info("Verified mouse, keyboard, modal focus and simulated tasks", .{});

    var target: u32 = 0;
    var buffer: u32 = 0;
    gl.glGenFramebuffers(1, &target);
    defer gl.glDeleteFramebuffers(1, &target);
    gl.glGenRenderbuffers(1, &buffer);
    defer gl.glDeleteRenderbuffers(1, &buffer);
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, target);
    defer gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
    gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, buffer);
    u.b.target = target;
    defer u.b.target = 0;
    const cases = [_]struct { w: i32, h: i32, scale: i32, name: []const u8 }{
        .{ .w = 648, .h = 450, .scale = 100, .name = "minimum" },
        .{ .w = 1080, .h = 720, .scale = 125, .name = "scale125" },
        .{ .w = 1080, .h = 720, .scale = 150, .name = "scale150" },
        .{ .w = 1080, .h = 720, .scale = 200, .name = "scale200" },
        .{ .w = 1920, .h = 1080, .scale = 100, .name = "wide" },
    };
    for (cases) |size| {
        u.w = d.num(size.w);
        u.h = d.num(size.h);
        const fw = @divExact(size.w * size.scale, 100);
        const fh = @divExact(size.h * size.scale, 100);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_RGBA8, fw, fh);
        gl.glFramebufferRenderbuffer(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_RENDERBUFFER, buffer);
        if (gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER) != gl.GL_FRAMEBUFFER_COMPLETE) return error.InvalidTarget;
        s.page = .play;
        s.detail = false;
        try render(init, u, w, pref, fw, fh);
        try checkBarAlpha(fw, fh, w.blur);
        _ = try readback(init, u, size.name);
        var alternate = w.*;
        alternate.blur = !w.blur;
        try render(init, u, &alternate, pref, fw, fh);
        try checkBarAlpha(fw, fh, alternate.blur);
        if (s.narrow) {
            try click(u, w, .{ .instance = 0 });
            try frame(init, u, w, pref);
            _ = try readback(init, u, "detail");
            try click(u, w, .{ .page = .settings });
            try frame(init, u, w, pref);
            _ = try readback(init, u, "compact-settings");
        }
    }
    s.count = 0;
    try frame(init, u, w, pref);
    _ = try readback(init, u, "empty");
    for (&s.instances, 0..) |*item, i| item.* = .{ .name = m.write("超长实例名称 · Extended world name for layout verification"), .core = i % m.versions.len };
    s.count = s.instances.len;
    try frame(init, u, w, pref);
    c.handle(u, w.handle, .{ .scroll = -400 });
    try frame(init, u, w, pref);
    try click(u, w, .{ .instance = s.count - 1 });
    if (s.selected != 127) return error.ScrollFailed;
    _ = try readback(init, u, "long");
    std.log.info("Verified 648x450 through 1920x1080, 100/125/150/200% scales and 128 instances", .{});
}
