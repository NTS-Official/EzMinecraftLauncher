const std = @import("std");
pub const Preferences = struct {
    dark: bool = false,
    accent: u32 = 0x2369c5,
    speed: f32 = 1,
    font: [96:0]u8 = @splat(0),
    size: f32 = 14,
};
fn color(bytes: []const u8) ?u32 {
    var values = std.mem.splitScalar(u8, bytes, ',');
    var rgb: u32 = 0;
    for (0..3) |_| {
        const v = std.fmt.parseInt(u8, values.next() orelse return null, 10) catch return null;
        rgb = (rgb << 8) | v;
    }
    return rgb;
}
fn luma(rgb: u32) u32 {
    return ((rgb >> 16) * 299 + (rgb >> 8 & 255) * 587 + (rgb & 255) * 114) / 1000;
}
pub fn parse(data: []const u8) Preferences {
    var pref: Preferences = .{};
    var section: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    var bg: ?u32 = null;
    var accent: ?u32 = null;
    while (lines.next()) |line| {
        if (line[0] == '[') {
            section = line;
            continue;
        }
        const split = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = line[0..split];
        const v = line[split + 1 ..];
        const eq = std.mem.eql;
        if (eq(u8, section, "[General]")) {
            if (eq(u8, key, "ColorScheme")) pref.dark = std.mem.find(u8, v, "Dark") != null;
            if (eq(u8, key, "AccentColor")) accent = color(v);
            if (eq(u8, key, "font")) {
                var fields = std.mem.splitScalar(u8, v, ',');
                const name = fields.next() orelse continue;
                if (name.len < pref.font.len) @memcpy(pref.font[0..name.len], name);
                const pts = std.fmt.parseFloat(f32, fields.next() orelse continue) catch continue;
                if (std.math.isFinite(pts)) pref.size = std.math.clamp(pts * 4 / 3, 12, 17);
            }
        }
        if (eq(u8, section, "[Colors:Window]") and eq(u8, key, "BackgroundNormal")) bg = color(v);
        if (eq(u8, section, "[Colors:Selection]") and eq(u8, key, "BackgroundNormal")) pref.accent = color(v) orelse pref.accent;
        if (eq(u8, section, "[KDE]") and eq(u8, key, "AnimationDurationFactor")) {
            const speed = std.fmt.parseFloat(f32, v) catch continue;
            if (std.math.isFinite(speed)) pref.speed = std.math.clamp(speed, 0, 10);
        }
    }
    if (bg) |rgb| pref.dark = luma(rgb) < 128;
    if (accent) |rgb| pref.accent = rgb;
    return pref;
}
pub fn load(init: std.process.Init) Preferences {
    var path: [4096]u8 = undefined;
    const file = if (init.environ_map.get("XDG_CONFIG_HOME")) |dir| std.mem.print(&path, "{s}/kdeglobals", .{dir}) catch return .{} else std.mem.print(&path, "{s}/.config/kdeglobals", .{init.environ_map.get("HOME") orelse return .{}}) catch return .{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, file, init.gpa, .limited(1024 * 1024)) catch return .{};
    defer init.gpa.free(bytes);
    return parse(bytes);
}
pub fn family(pref: *const Preferences) [:0]const u8 {
    return if (pref.font[0] == 0) "sans-serif" else std.mem.sliceTo(&pref.font, 0);
}
pub const Palette = struct {
    bg: u32,
    nav: u32,
    card: u32,
    well: u32,
    rule: u32,
    ink: u32,
    muted: u32,
    accent: u32,
    active: u32,
    button: u32,
    danger: u32,
    green: u32,
};
pub fn mix(a: u32, b: u32, t: f32) u32 {
    var result: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        const x: f32 = @floatFromInt(a >> shift & 255);
        const y: f32 = @floatFromInt(b >> shift & 255);
        result |= @as(u32, @intFromFloat(x + (y - x) * std.math.clamp(t, 0, 1))) << shift;
    }
    return result;
}
pub fn palette(dark: bool, chosen: u32) Palette {
    const accent = if (dark and luma(chosen) < 155) mix(chosen, 0xffffff, 0.45) else if (!dark and luma(chosen) > 125) mix(chosen, 0, 0.36) else chosen;
    const base: u32 = if (dark) 0x1b1e25 else 0xf9fafb;
    const card: u32 = if (dark) 0x292e39 else 0xffffff;
    return .{
        .bg = mix(base, accent, 0.025),
        .nav = mix(base, accent, 0.075),
        .card = card,
        .well = mix(base, accent, 0.065),
        .rule = if (dark) 0x404650 else 0xd6dce5,
        .ink = if (dark) 0xf6f8ff else 0x182235,
        .muted = if (dark) 0xb1bbca else 0x566477,
        .accent = accent,
        .active = mix(card, accent, if (dark) 0.24 else 0.14),
        .button = if (luma(accent) > 135) 0x121924 else 0xffffff,
        .danger = if (dark) 0xff918d else 0xaf2738,
        .green = if (dark) 0x65dbab else 0x16764b,
    };
}
test "KDE preference parsing and fallbacks" {
    const p = parse("[General]\nfont=Noto Sans,11,-1\nAccentColor=19,24,99\n[Colors:Window]\nBackgroundNormal=22,23,24\n[KDE]\nAnimationDurationFactor=0");
    try std.testing.expect(p.dark and p.accent == 0x131863 and p.speed == 0);
    try std.testing.expectEqualStrings("Noto Sans", family(&p));
    try std.testing.expect(!parse("").dark);
}
