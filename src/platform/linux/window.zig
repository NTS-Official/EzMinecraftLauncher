const std = @import("std");
const root = @import("root.zig");
const gl = @import("gl");
const kwin = @import("desktop").kwin;
pub const Event = union(enum) {
    mouse: struct { x: f32, y: f32, down: bool },
    scroll: f32,
    key: struct { code: c_int, mods: c_int },
    char: u21,
    focus: bool,
};
pub const Input = struct {
    events: [256]Event = undefined,
    count: usize = 0,
    refresh: bool = true,
    mx: f32 = -1000,
    my: f32 = -1000,
};
pub const Bars = struct {
    width: i32,
    height: i32,
    toolbar: i32,
    status: i32,
};
const BlurBands = struct {
    width: i32,
    top_height: i32,
    bottom_y: i32,
    bottom_height: i32,
};
pub const Window = struct {
    handle: *gl.GLFWwindow,
    effects: ?*gl.struct_emcl_effects = null,
    blur: bool = false,
    bands: ?BlurBands = null,
    tint: u32 = 0,
};
fn input(w: ?*gl.GLFWwindow) ?*Input {
    return @ptrCast(@alignCast(gl.glfwGetWindowUserPointer(w) orelse return null));
}
fn push(w: ?*gl.GLFWwindow, item: Event) void {
    const q = input(w) orelse return;
    if (q.count == q.events.len) return;
    q.events[q.count] = item;
    q.count += 1;
}
fn mouse(w: ?*gl.GLFWwindow, button: c_int, action: c_int, _: c_int) callconv(.c) void {
    if (button != gl.GLFW_MOUSE_BUTTON_LEFT) return;
    const q = input(w) orelse return;
    push(w, .{ .mouse = .{ .x = q.mx, .y = q.my, .down = action == gl.GLFW_PRESS } });
}
fn move(w: ?*gl.GLFWwindow, x: f64, y: f64) callconv(.c) void {
    const q = input(w) orelse return;
    q.mx = @floatCast(x);
    q.my = @floatCast(y);
}
fn enter(w: ?*gl.GLFWwindow, inside: c_int) callconv(.c) void {
    if (inside == 0) move(w, -1000, -1000);
}
fn scroll(w: ?*gl.GLFWwindow, _: f64, dy: f64) callconv(.c) void {
    push(w, .{ .scroll = @floatCast(dy) });
}
fn key(w: ?*gl.GLFWwindow, code: c_int, _: c_int, action: c_int, mods: c_int) callconv(.c) void {
    if (action != gl.GLFW_RELEASE) push(w, .{ .key = .{ .code = code, .mods = mods } });
}
fn character(w: ?*gl.GLFWwindow, cp: c_uint) callconv(.c) void {
    if (cp <= 0x10ffff) push(w, .{ .char = @intCast(cp) });
}
fn focus(w: ?*gl.GLFWwindow, active: c_int) callconv(.c) void {
    push(w, .{ .focus = active != 0 });
}
fn refresh(w: ?*gl.GLFWwindow) callconv(.c) void {
    const q = input(w) orelse return;
    q.refresh = true;
}
pub fn isWayland() bool {
    return @hasDecl(gl, "glfwGetPlatform") and gl.glfwGetPlatform() == gl.GLFW_PLATFORM_WAYLAND;
}
pub fn create(q: *Input, check: bool) !Window {
    if (gl.glfwInit() != gl.GLFW_TRUE) {
        try root.checkWindowError();
        return error.WindowInitFailed;
    }
    errdefer gl.glfwTerminate();
    gl.glfwWindowHint(gl.GLFW_CONTEXT_VERSION_MAJOR, 3);
    gl.glfwWindowHint(gl.GLFW_CONTEXT_VERSION_MINOR, 3);
    gl.glfwWindowHint(gl.GLFW_OPENGL_PROFILE, gl.GLFW_OPENGL_CORE_PROFILE);
    gl.glfwWindowHint(gl.GLFW_DEPTH_BITS, 0);
    gl.glfwWindowHint(gl.GLFW_STENCIL_BITS, 0);
    if (check) gl.glfwWindowHint(gl.GLFW_VISIBLE, gl.GLFW_FALSE);
    const wayland = kwin and isWayland();
    if (wayland) gl.glfwWindowHint(gl.GLFW_TRANSPARENT_FRAMEBUFFER, gl.GLFW_TRUE);
    const w = gl.glfwCreateWindow(1080, 720, "EzMinecraftLauncher", null, null) orelse {
        try root.checkWindowError();
        return error.WindowCreationFailed;
    };
    errdefer gl.glfwDestroyWindow(w);
    gl.glfwMakeContextCurrent(w);
    // The UI loop paces animations. On Wayland a pending frame callback can
    // otherwise suppress the final swap when the window goes idle.
    gl.glfwSwapInterval(if (check or isWayland()) 0 else 1);
    gl.glfwSetWindowSizeLimits(w, 648, 450, gl.GLFW_DONT_CARE, gl.GLFW_DONT_CARE);
    gl.glfwSetWindowUserPointer(w, q);
    _ = gl.glfwSetCursorPosCallback(w, move);
    _ = gl.glfwSetCursorEnterCallback(w, enter);
    _ = gl.glfwSetMouseButtonCallback(w, mouse);
    _ = gl.glfwSetScrollCallback(w, scroll);
    _ = gl.glfwSetKeyCallback(w, key);
    _ = gl.glfwSetCharCallback(w, character);
    _ = gl.glfwSetWindowFocusCallback(w, focus);
    _ = gl.glfwSetWindowRefreshCallback(w, refresh);
    try root.checkWindowError();
    const effects = if (wayland) gl.emcl_open_effects(w) else null;
    std.log.info("OpenGL {s} / {s}", .{ gl.glGetString(gl.GL_VERSION), gl.glGetString(gl.GL_RENDERER) });
    if (wayland) {
        const protocol = gl.emcl_blur_protocol(effects);
        std.log.info("Wayland blur: {s}, Contrast v2 Frost available: {}, Tokamak surrounding filter requested: {}", .{
            if (protocol != null) std.mem.span(protocol) else "off",
            gl.emcl_has_frost(effects) != 0,
            gl.emcl_has_surrounding_filter(effects) != 0,
        });
    }
    return .{ .handle = w, .effects = effects };
}
// GLFW's fallback decorations are separate subsurfaces. Some KWin versions
// measure from the frame origin, others from the main surface. Cover both
// origins. The opaque body hides the overlap and the compositor clips the rest.
fn blurBands(bars: Bars, left: i32, top: i32) BlurBands {
    return .{
        .width = bars.width + left,
        .top_height = bars.toolbar + top,
        .bottom_y = bars.height - bars.status,
        .bottom_height = bars.status + top,
    };
}
pub fn refreshEffects(w: *Window) bool {
    if (!kwin or w.effects == null) return false;
    if (gl.emcl_refresh_effects(w.effects) != 0) {
        w.bands = null;
        return true;
    }
    return (gl.emcl_blur_protocol(w.effects) != null) != w.blur;
}
pub fn update(w: *Window, bars: Bars, tint: u32) void {
    if (!kwin or w.effects == null) return;
    if (gl.emcl_blur_protocol(w.effects) == null or bars.width <= 0 or bars.height < bars.toolbar + bars.status) {
        w.blur = false;
        w.bands = null;
        return;
    }
    var left: c_int = 0;
    var top: c_int = 0;
    gl.glfwGetWindowFrameSize(w.handle, &left, &top, null, null);
    const bands = blurBands(bars, left, top);
    if (w.bands) |prev| {
        if (w.tint == tint and std.meta.eql(prev, bands)) return;
    }
    w.blur = gl.emcl_set_effects(w.effects, bands.width, bands.top_height, bands.bottom_y, bands.bottom_height, tint) != 0;
    w.bands = if (w.blur) bands else null;
    w.tint = tint;
}
pub fn destroy(w: Window) void {
    if (kwin) gl.emcl_close_effects(w.effects);
    gl.glfwDestroyWindow(w.handle);
    gl.glfwTerminate();
}

test "server decorations leave surface-local bar coordinates unchanged" {
    const bars: Bars = .{ .width = 1080, .height = 720, .toolbar = 62, .status = 34 };
    try std.testing.expectEqual(BlurBands{ .width = 1080, .top_height = 62, .bottom_y = 686, .bottom_height = 34 }, blurBands(bars, 0, 0));
}

test "GLFW subsurfaces do not leave a sharp strip at the bottom or right edge" {
    const bars: Bars = .{ .width = 1528, .height = 932, .toolbar = 62, .status = 34 };
    const bands = blurBands(bars, 4, 24);
    try std.testing.expectEqual(bars.width + 4, bands.width);
    try std.testing.expectEqual(bars.toolbar + 24, bands.top_height);
    try std.testing.expectEqual(bars.height - bars.status, bands.bottom_y);
    try std.testing.expectEqual(bars.height + 24, bands.bottom_y + bands.bottom_height);
    try std.testing.expect(bands.top_height < bands.bottom_y);
}
