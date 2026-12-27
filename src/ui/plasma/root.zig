//! KDE Plasma / Tokamak launcher preview and standalone shader demo.
const linux = @import("linux");

pub fn preview(check: bool) !void {
    const samples = [_]linux.Sample{
        .{ .y = -0.90, .rgb = .{ 35, 38, 41 } },
        .{ .y = -0.32, .rgb = .{ 24, 104, 163 } },
        .{ .y = -0.14, .rgb = .{ 55, 168, 227 } },
        .{ .y = 0.19, .rgb = .{ 90, 232, 205 } },
    };
    try linux.preview(@embedFile("preview.frag"), if (check) &samples else null);
}

const std = @import("std");
const gl = linux.gl;
const m = @import("model.zig");
const c = @import("controls.zig");
const theme = @import("theme.zig");
const pages = @import("pages.zig");
const d = linux.draw;
const win = linux.host;

pub fn render(init: std.process.Init, u: *c.Ui, w: *win.Window, pref: theme.Preferences, fw: i32, fh: i32) !void {
    const s = u.s;
    const dark = switch (s.theme) {
        .light => false,
        .dark => true,
        .system => pref.dark,
    };
    const colors = [_]u32{ pref.accent, 0x147c66, 0x7751c7, 0xbe542c };
    u.p = theme.palette(dark, colors[s.accent]);
    u.size = pref.size;
    if (u.b.target == 0) win.update(w, .{
        .width = @intFromFloat(u.w),
        .height = @intFromFloat(u.h),
        .toolbar = pages.toolbar_height,
        .status = pages.status_height,
    }, u.p.card);
    try d.begin(init.gpa, u.b, fw, fh, u.w, u.h, u.mx, u.my);
    pages.compose(u, w.blur);
    d.flush(u.b);
    if (gl.glGetError() != gl.GL_NO_ERROR) return error.DrawFailed;
}
fn animating(u: *const c.Ui) bool {
    const s = u.s;
    return s.slide.x != 0 or s.popup.v != 0 or (s.overlay != .none and s.popup.x == 0) or
        u.fade < 1 or (s.job != .idle and s.job != .running);
}
pub fn run(init: std.process.Init, check: bool) !void {
    var q: win.Input = .{};
    var w = try win.create(&q, check);
    defer win.destroy(w);
    var pref = theme.load(init);
    var batch = try d.init(init.gpa, theme.family(&pref));
    defer d.deinit(init.gpa, &batch);
    var s = m.init();
    var u: c.Ui = .{ .s = &s, .b = &batch };
    if (check) return @import("check.zig").verify(init, &u, &w, pref);
    var last = std.Io.Timestamp.now(init.io, .awake);
    while (gl.glfwWindowShouldClose(w.handle) == 0) {
        const stamp = std.Io.Timestamp.now(init.io, .awake);
        const dt = d.num(last.durationTo(stamp).toMicroseconds()) / 1e6;
        last = stamp;
        // Wayland frame callbacks can wake GLFW while the scene is unchanged.
        // Sample motion before ticking so the last, settled frame is presented.
        const desktop_changed = win.refreshEffects(&w);
        const dirty = desktop_changed or q.refresh or q.count != 0 or q.mx != u.mx or q.my != u.my or animating(&u);
        q.refresh = false;
        const seconds = s.running_seconds;
        m.tick(&s, dt, pref.speed);
        for (q.events[0..q.count]) |e| {
            if (e == .focus and e.focus) {
                const next = theme.load(init);
                if (!std.mem.eql(u8, theme.family(&next), theme.family(&pref))) try d.changeFont(init.gpa, &batch, theme.family(&next));
                pref = next;
            }
            c.handle(&u, w.handle, e);
        }
        q.count = 0;
        u.mx = q.mx;
        u.my = q.my;
        if (!s.motion or pref.speed == 0) m.tick(&s, 0, pref.speed);
        c.hover(&u, dt, pref.speed);
        var width: i32 = 0;
        var height: i32 = 0;
        var fw: i32 = 0;
        var fh: i32 = 0;
        gl.glfwGetWindowSize(w.handle, &width, &height);
        gl.glfwGetFramebufferSize(w.handle, &fw, &fh);
        const resized = batch.fw != fw or batch.fh != fh or u.w != d.num(width) or u.h != d.num(height);
        const clock_changed = s.page == .debug and seconds != s.running_seconds;
        if ((dirty or resized or clock_changed) and fw > 0 and fh > 0 and width > 0 and height > 0) {
            u.w = d.num(width);
            u.h = d.num(height);
            try render(init, &u, &w, pref, fw, fh);
            gl.glfwSwapBuffers(w.handle);
            // Wayland EGL can present the previous buffer on the first swap
            // at a new size. Present once more before waiting for user input.
            if (resized and win.isWayland()) q.refresh = true;
        }

        if (gl.glfwWindowShouldClose(w.handle) != 0) break;
        if (q.refresh) {
            gl.glfwPollEvents();
        } else if (animating(&u)) {
            const spent = d.num(stamp.durationTo(std.Io.Timestamp.now(init.io, .awake)).toMicroseconds()) / 1e6;
            if (spent < 0.016) gl.glfwWaitEventsTimeout(0.016 - spent) else gl.glfwPollEvents();
        } else if (s.job == .running and s.page == .debug) gl.glfwWaitEventsTimeout(1) else gl.glfwWaitEvents();
        try linux.checkWindowError();
    }
}
