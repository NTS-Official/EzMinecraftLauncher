const std = @import("std");
const linux = @import("linux");
const gl = linux.gl;
const d = linux.draw;
const m = @import("model.zig");
const theme = @import("theme.zig");
const assets = @import("assets");
const R = d.Rect;
const rect = d.rect;
const A = m.Action;
const Hit = struct { action: A, area: R, visible: R };
pub const Ui = struct {
    s: *m.State,
    b: *d.Batch,
    p: theme.Palette = undefined,
    w: f32 = 1080,
    h: f32 = 720,
    mx: f32 = -1,
    my: f32 = -1,
    size: f32 = 14,
    hits: [256]Hit = undefined,
    len: usize = 0,
    focus: A = .none,
    press: A = .none,
    hot: A = .none,
    old: A = .none,
    fade: f32 = 1,
    keyboard: bool = false,
    modal: bool = false,
    anchor: R = rect(0, 0, 0, 0),
    limit: f32 = 0,
    menu_limit: f32 = 0,
    area: R = rect(0, 0, 0, 0),
};
pub fn tr(u: *const Ui, zh: []const u8, en: []const u8) []const u8 {
    return if (u.s.english) en else zh;
}
fn resource(comptime bytes: []const u8, comptime key: []const u8) []const u8 {
    @setEvalBranchQuota(500000);
    const prefix = "\"" ++ key ++ "\": \"";
    const start = (std.mem.find(u8, bytes, prefix) orelse @compileError("missing translation " ++ key)) + prefix.len;
    const end = std.mem.findScalarPos(u8, bytes, start, '"') orelse @compileError("invalid translation");
    return bytes[start..end];
}
pub fn l(u: *const Ui, comptime key: []const u8) []const u8 {
    return tr(u, comptime resource(assets.zh, key), comptime resource(assets.en, key));
}
pub fn fmt(buf: []u8, comptime pattern: []const u8, args: anytype) []const u8 {
    return std.mem.print(buf, pattern, args) catch "…";
}
pub fn label(u: *Ui, r: R, t: []const u8, c: u32, alignment: d.Align) void {
    d.text(u.b, r, t, u.size, c, alignment);
}
pub fn inset(r: R, amount: f32) R {
    return rect(r.x + amount, r.y + amount, r.w - 2 * amount, r.h - 2 * amount);
}
pub fn hit(u: *Ui, r: R, a: A) f32 {
    if (a == .none or u.modal != (u.s.overlay != .none)) return 0;
    std.debug.assert(u.len < u.hits.len);
    u.hits[u.len] = .{ .area = r, .visible = d.crop(u.b.clip, r), .action = a };
    u.len += 1;
    if (u.keyboard and std.meta.eql(u.focus, a)) d.box(u.b, inset(r, -2), 10, u.p.accent, .rim);
    if (std.meta.eql(u.press, a)) return 1;
    return if (std.meta.eql(u.hot, a)) u.fade else if (std.meta.eql(u.old, a)) 1 - u.fade else 0;
}
pub const Style = enum { normal, primary, selected, flat, danger };
pub fn button(u: *Ui, r: R, t: []const u8, a: A, style: Style) void {
    const p = u.p;
    const glow = hit(u, r, a);
    const base = switch (style) {
        .primary => p.accent,
        .selected => p.active,
        .normal, .danger => p.card,
        .flat => p.bg,
    };
    const ink = switch (style) {
        .primary => p.button,
        .danger => p.danger,
        .selected => p.accent,
        .normal, .flat => p.ink,
    };
    const pressed = a != .none and std.meta.eql(u.press, a);
    const bounds = if (pressed) inset(r, 1) else r;
    if (a == .none) d.box(u.b, r, 9, p.well, .pastel) else if (style != .flat or glow > 0)
        d.box(u.b, bounds, 9, theme.mix(base, if (style == .primary) p.button else p.accent, glow * 0.12), .glaze);
    label(u, inset(bounds, 3), t, if (a == .none) p.muted else ink, .center);
}
pub fn toggle(u: *Ui, r: R, on: bool, a: A) void {
    const glow = hit(u, r, a);
    const track = rect(r.x + r.w - 51, r.y + r.h / 2 - 12, 46, 24);
    d.box(u.b, track, 12, theme.mix(if (on) u.p.accent else u.p.rule, u.p.ink, glow * 0.1), .well);
    d.box(u.b, rect(track.x + if (on) @as(f32, 25) else 3, track.y + 3, 18, 18), 9, 0xffffff, .glaze);
}
pub fn input(u: *Ui, r: R, id: m.Field, hint: []const u8) void {
    const p = u.p;
    const active = u.s.input == id;
    _ = hit(u, r, .{ .input = id });
    d.box(u.b, r, 8, p.well, .well);
    if (active) d.box(u.b, r, 8, p.accent, .rim);
    const str = m.read(m.field(u.s, id));
    if (active and u.s.mark) d.box(u.b, inset(r, 5), 4, p.active, .pastel);
    const field = rect(r.x + 12, r.y, r.w - 24, r.h);
    label(u, field, if (str.len == 0) hint else str, if (str.len == 0) p.muted else p.ink, if (active and str.len > 0) .tail else .left);
    if (active and !u.s.mark) d.box(u.b, rect(field.x + if (str.len == 0) @as(f32, 0) else @min(u.b.text_width + 1, field.w), r.y + 9, 1.5, r.h - 18), 0, p.accent, .pastel);
}
pub fn combo(u: *Ui, r: R, t: []const u8, o: m.Overlay) void {
    const glow = hit(u, r, .{ .open = o });
    d.box(u.b, r, 8, theme.mix(u.p.well, u.p.active, glow), .well);
    label(u, rect(r.x + 12, r.y, r.w - 39, r.h), t, u.p.ink, .left);
    const x = r.x + r.w - 17;
    const y = r.y + r.h / 2;
    d.line(u.b, x - 4, y - 2, x, y + 2, 1.6, u.p.muted);
    d.line(u.b, x, y + 2, x + 4, y - 2, 1.6, u.p.muted);
}
fn at(u: *const Ui, x: f32, y: f32) A {
    for (u.hits[0..u.len]) |item| if (d.inside(item.visible, x, y)) return item.action;
    return .none;
}
pub fn hover(u: *Ui, dt: f32, speed: f32) void {
    const a = at(u, u.mx, u.my);
    if (!std.meta.eql(a, u.hot)) {
        u.old = u.hot;
        u.hot = a;
        u.fade = 0;
    }
    u.fade = if (!u.s.motion or speed == 0) 1 else @min(1, u.fade + @min(dt, 0.04) * 9 / speed);
}
fn activate(u: *Ui, a: A) void {
    for (u.hits[0..u.len]) |item| if (std.meta.eql(item.action, a)) {
        u.anchor = item.area;
        break;
    };
    const s = u.s;
    const overlay = s.overlay;
    m.dispatch(s, a);
    u.focus = if (s.invalid) .{ .input = .draft } else a;
    if (s.overlay != overlay or a == .page or a == .shortcut or a == .back) {
        u.focus = if (s.input) |id| .{ .input = id } else .none;
        u.len = 0;
    }
}
fn wheel(u: *Ui, delta: f32) void {
    const s = u.s;
    if (s.overlay != .none) s.menu_scroll = std.math.clamp(s.menu_scroll + delta, 0, u.menu_limit) else s.scroll = std.math.clamp(s.scroll + delta, 0, u.limit);
}
fn cycle(u: *Ui, back: bool, edge: bool) void {
    if (u.len == 0) return;
    var next: usize = if (back) u.len - 1 else 0;
    if (!edge) for (u.hits[0..u.len], 0..) |item, i| {
        if (!std.meta.eql(item.action, u.focus)) continue;
        next = if (back) (i + u.len - 1) % u.len else (i + 1) % u.len;
        break;
    };
    const item = u.hits[next];
    u.focus = item.action;
    u.s.input = if (u.focus == .input) u.focus.input else null;
    u.s.mark = false;
    if (item.visible.h < item.area.h) {
        const y = item.area.y;
        wheel(u, if (y < u.area.y) y - u.area.y else y + item.area.h - u.area.y - u.area.h);
    }
}
fn edit(s: *m.State, bytes: []const u8, erase: bool) void {
    const id = s.input orelse return;
    const t = m.field(s, id);
    if (s.mark) t.* = .{} else if (erase) m.backspace(t);
    s.mark = false;
    s.invalid = false;
    m.append(t, bytes);
    if (id != .draft) s.scroll = 0;
}
fn keyDown(u: *Ui, w: *gl.GLFWwindow, k: c_int, mods: c_int) void {
    const s = u.s;
    u.keyboard = true;
    if (k == gl.GLFW_KEY_ESCAPE) {
        if (s.overlay != .none) activate(u, .dismiss) else if (s.input != null) {
            s.input = null;
            u.focus = .none;
        } else if (s.detail) activate(u, .back) else gl.glfwSetWindowShouldClose(w, gl.GLFW_TRUE);
        return;
    }
    if (k == gl.GLFW_KEY_LEFT and mods & gl.GLFW_MOD_ALT != 0) {
        activate(u, .back);
        return;
    }
    if (k == gl.GLFW_KEY_ENTER or k == gl.GLFW_KEY_KP_ENTER or (k == gl.GLFW_KEY_SPACE and s.input == null)) {
        if (s.input == .draft) activate(u, .submit) else if (s.input != null) {
            s.input = null;
            u.focus = .none;
        } else if (u.focus != .none) {
            for (u.hits[0..u.len]) |item| if (std.meta.eql(item.action, u.focus)) {
                activate(u, u.focus);
                break;
            };
        } else if (m.isMenu(s.overlay)) cycle(u, false, true);
        return;
    }
    if (s.input) |id| {
        if (k == gl.GLFW_KEY_BACKSPACE) edit(s, "", true);
        if (mods & gl.GLFW_MOD_CONTROL != 0) {
            const t = m.field(s, id);
            switch (k) {
                gl.GLFW_KEY_A => s.mark = true,
                gl.GLFW_KEY_C, gl.GLFW_KEY_X => {
                    gl.glfwSetClipboardString(w, @ptrCast(&t.data));
                    if (k == gl.GLFW_KEY_X) t.* = .{};
                },
                gl.GLFW_KEY_V => {
                    const bytes = gl.glfwGetClipboardString(w);
                    if (bytes != null) edit(s, std.mem.span(bytes), false);
                },
                else => {},
            }
        }
    }
    switch (k) {
        gl.GLFW_KEY_TAB => cycle(u, mods & gl.GLFW_MOD_SHIFT != 0, false),
        gl.GLFW_KEY_LEFT, gl.GLFW_KEY_UP => cycle(u, true, false),
        gl.GLFW_KEY_RIGHT, gl.GLFW_KEY_DOWN => cycle(u, false, false),
        gl.GLFW_KEY_HOME, gl.GLFW_KEY_END => cycle(u, k == gl.GLFW_KEY_END, true),
        gl.GLFW_KEY_PAGE_UP => wheel(u, -240),
        gl.GLFW_KEY_PAGE_DOWN => wheel(u, 240),
        gl.GLFW_KEY_F6 => if (s.overlay == .none) {
            u.focus = .{ .page = s.page };
            s.input = null;
        },
        else => {},
    }
}
pub fn handle(u: *Ui, w: *gl.GLFWwindow, e: linux.host.Event) void {
    switch (e) {
        .focus => |on| if (!on) {
            u.press = .none;
        },
        .scroll => |dy| wheel(u, -dy * 46),
        .char => |cp| {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch return;
            edit(u.s, buf[0..len], false);
        },
        .key => |k| keyDown(u, w, k.code, k.mods),
        .mouse => |mouse| {
            u.keyboard = false;
            const a = at(u, mouse.x, mouse.y);
            if (mouse.down) {
                u.press = a;
                if (a == .none and m.isMenu(u.s.overlay)) activate(u, .dismiss);
                if (a == .none and u.s.overlay == .none) {
                    u.s.input = null;
                    u.focus = .none;
                }
            } else {
                if (a != .none and std.meta.eql(a, u.press)) activate(u, a);
                u.press = .none;
            }
        },
    }
}
