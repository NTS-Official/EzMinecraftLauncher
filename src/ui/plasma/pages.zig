const std = @import("std");
const linux = @import("linux");
const d = linux.draw;
const m = @import("model.zig");
const c = @import("controls.zig");
const theme = @import("theme.zig");
const icon = @import("icons.zig").icon;
const Ui = c.Ui;
const R = d.Rect;
const r = d.rect;
const n = d.num;
const tr = c.tr;
const l = c.l;
const text = c.label;
const btn = c.button;
const fmt = c.fmt;
const read = m.read;

pub const toolbar_height = 62;
pub const status_height = 34;
const bars_height = toolbar_height + status_height;

fn title(u: *Ui, p: m.Page) []const u8 {
    return switch (p) {
        .play => l(u, "nav_play"),
        .manage => l(u, "nav_manage"),
        .downloads => l(u, "nav_get"),
        .accounts => l(u, "nav_accounts"),
        .debug => l(u, "nav_debug"),
        .about => l(u, "nav_about"),
        .settings => l(u, "nav_settings"),
    };
}
fn entry(u: *Ui, e: m.Entry) []const u8 {
    return switch (e) {
        .ready => tr(u, "就绪", "Ready"),
        .start => tr(u, "正在启动", "Launching"),
        .playing => tr(u, "游戏运行中", "Game running"),
        .stop => tr(u, "游戏已停止", "Game stopped"),
        .download => tr(u, "正在下载", "Downloading"),
        .installed => tr(u, "实例已创建", "Instance created"),
        .check => tr(u, "正在校验", "Verifying"),
        .done => tr(u, "校验完成", "Verified"),
        .saved => l(u, "saved"),
        .cancelled => l(u, "cancelled"),
        .backup => tr(u, "已备份世界", "World backed up"),
    };
}
fn art(u: *Ui, bounds: R, index: usize) void {
    const colors = [_]u32{ 0x329b91, 0x397cc4, 0xc46642, 0x7964ba };
    d.shape(u.b, bounds, 9, colors[index % colors.len], 1, .landscape, n(index), @splat(0));
}
fn sidebar(u: *Ui, w: f32) void {
    const p = u.p;
    const full = w > 72;
    d.box(u.b, r(0, toolbar_height, w, u.h - bars_height), 0, p.nav, .pastel);
    d.box(u.b, r(w - 1, toolbar_height, 1, u.h - bars_height), 0, p.rule, .pastel);
    inline for (std.meta.tags(m.Page), 0..) |page, i| {
        const y = if (i < 5) 78 + n(i) * 46 else u.h - 138 + n(i - 5) * 46;
        const bounds = r(9, y, w - 18, 40);
        const highlight = c.hit(u, bounds, .{ .page = page });
        const selected = u.s.page == page;
        if (selected or highlight > 0) d.box(u.b, bounds, 8, theme.mix(if (selected) p.active else p.nav, p.accent, highlight * 0.1), .glaze);
        const ink = if (selected) p.accent else p.ink;
        icon(u.b, page, if (full) 23 else @round((w - 22) / 2), y + 9, ink);
        if (full) text(u, r(59, y, w - 66, 40), title(u, page), ink, .left);
    }
}
fn toolbar(u: *Ui, w: f32, blur: bool) void {
    const s = u.s;
    const p = u.p;
    d.shape(u.b, r(0, 0, u.w, toolbar_height), 0, p.card, if (blur) 0.88 else 1, .frost, 0, @splat(0));
    d.logo(u.b, r(16, 13, 36, 36));
    if (w > 72) d.text(u.b, r(62, 0, w - 64, toolbar_height), "EZ Launcher", 17, p.ink, .left);
    var x = w + 18;
    if (s.depth > 0 or s.detail) {
        const box = r(x, 14, 34, 34);
        btn(u, box, "", .back, .flat);
        d.line(u.b, x + 19, 25, x + 13, 31, 1.8, p.ink);
        d.line(u.b, x + 13, 31, x + 19, 37, 1.8, p.ink);
        x += 42;
    }
    const end = u.w - 18;
    const right = switch (s.page) {
        .play => blk: {
            btn(u, r(end - 144, 13, 144, 36), tr(u, "+  新建实例", "+  New instance"), .{ .shortcut = .downloads }, .primary);
            const width = @min(246, end - 158 - x - 92);
            c.input(u, r(end - 156 - width, 13, width, 36), .search, tr(u, "搜索实例…", "Search instances…"));
            break :blk end - 166 - width;
        },
        .manage, .debug => blk: {
            if (s.count == 0) break :blk end;
            c.combo(u, r(end - 214, 13, 214, 36), read(&s.instances[s.selected].name), .instances);
            break :blk end - 228;
        },
        .downloads => blk: {
            c.input(u, r(end - 222, 13, 222, 36), .version, tr(u, "搜索版本…", "Search versions…"));
            break :blk end - 236;
        },
        .accounts => blk: {
            btn(u, r(end - 152, 13, 152, 36), tr(u, "+  添加账户", "+  Add account"), if (s.users < s.accounts.len) .{ .open = .add } else .none, .primary);
            break :blk end - 166;
        },
        .about, .settings => end,
    };
    d.text(u.b, r(x, 0, right - x, toolbar_height), title(u, s.page), 20, p.ink, .left);
}
fn status(u: *Ui, blur: bool) void {
    const s = u.s;
    const p = u.p;
    const y = u.h - status_height;
    d.shape(u.b, r(0, y, u.w, status_height), 0, p.card, if (blur) 0.88 else 1, .frost, 0, @splat(0));
    d.box(u.b, r(18, y + 13, 8, 8), 4, if (s.job == .idle) p.green else p.accent, .pastel);
    var buf: [320]u8 = undefined;
    if (s.job != .idle) {
        const running = s.job == .running;
        const msg = entry(u, switch (s.job) {
            .running => .playing,
            .launching => .start,
            .checking => .check,
            .downloading => .download,
            .idle => .ready,
        });
        text(u, r(36, y, u.w - 340, status_height), fmt(&buf, "{s} · {s}", .{ msg, read(&s.subject) }), p.ink, .left);
        if (!running) {
            d.box(u.b, r(u.w - 300, y + 14, 180, 6), 3, p.well, .well);
            d.box(u.b, r(u.w - 300, y + 14, s.progress * 180, 6), 3, p.accent, .pastel);
        }
        btn(u, r(u.w - 106, y + 3, 96, 28), if (running) l(u, "btn_stop_game") else l(u, "btn_cancel"), .cancel, .flat);
    } else {
        const msg = entry(u, if (s.logs > 0) s.entries[s.logs - 1] else .ready);
        text(u, r(36, y, u.w - 305, status_height), msg, p.muted, .left);
        const count = if (s.english) fmt(&buf, "Preview   ·   {d} instances", .{s.count}) else fmt(&buf, "交互预览   ·   {d} 个实例", .{s.count});
        text(u, r(u.w - 260, y, 242, status_height), count, p.muted, .right);
    }
}
fn scrolling(u: *Ui, bounds: R, total: f32) void {
    const limit = @max(0, total - bounds.h);
    const menu = u.modal;
    const scroll = if (menu) &u.s.menu_scroll else &u.s.scroll;
    if (menu) u.menu_limit = limit else u.limit = limit;
    u.area = bounds;
    scroll.* = @min(limit, scroll.*);
    u.b.clip = d.crop(u.b.clip, bounds);
    if (limit == 0) return;
    const height = @max(24, bounds.h * bounds.h / total);
    d.box(u.b, r(bounds.x + bounds.w - 5, bounds.y + scroll.* / limit * (bounds.h - height), 4, height), 2, u.p.rule, .pastel);
}
fn empty(u: *Ui, bounds: R) void {
    const x = bounds.x + bounds.w / 2;
    const y = bounds.y + bounds.h / 2;
    art(u, r(x - 40, y - 96, 80, 80), 0);
    d.text(u.b, r(bounds.x, y, bounds.w, 30), l(u, "no_instances"), 20, u.p.ink, .center);
    btn(u, r(x - 118, y + 52, 236, 40), l(u, "first_download"), .{ .shortcut = .downloads }, .primary);
}
fn matches(s: *const m.State, inst: *const m.Instance) bool {
    return m.contains(read(&inst.name), read(&s.search)) or m.contains(m.versions[inst.core], read(&s.search));
}
fn instances(u: *Ui, bounds: R) void {
    const s = u.s;
    const p = u.p;
    d.box(u.b, bounds, 0, p.card, .pastel);
    const old = u.b.clip;
    defer u.b.clip = old;
    var total: usize = 0;
    for (s.instances[0..s.count]) |*item| {
        if (matches(s, item)) total += 1;
    }
    var buf: [72]u8 = undefined;
    text(u, r(bounds.x + 20, 76, bounds.w - 40, 30), fmt(&buf, "{s}   {d}", .{ tr(u, "我的实例", "My instances"), total }), p.muted, .left);
    if (total == 0) {
        text(u, r(bounds.x, 142, bounds.w, 34), tr(u, "没有匹配的实例", "No matches"), p.muted, .center);
        return;
    }
    scrolling(u, r(bounds.x, 114, bounds.w, bounds.h - 56), n(total) * 76 + 4);
    var y: f32 = 118 - s.scroll;
    for (s.instances[0..s.count], 0..) |*item, i| {
        if (!matches(s, item)) continue;
        const row = r(bounds.x + 12, y, bounds.w - 24, 68);
        y += 76;
        const glow = c.hit(u, row, .{ .instance = i });
        if (d.crop(row, u.b.clip).h == 0) continue;
        const chosen = s.selected == i;
        if (chosen or glow > 0) d.box(u.b, row, 8, theme.mix(if (chosen) p.active else p.card, p.accent, glow * 0.09), .glaze);
        art(u, r(row.x + 10, row.y + 12, 44, 44), item.core);
        d.text(u.b, r(row.x + 68, row.y + 8, row.w - 78, 26), read(&item.name), 16, if (chosen) p.accent else p.ink, .left);
        d.text(u.b, r(row.x + 68, row.y + 34, row.w - 78, 24), m.versions[item.core], 13, p.muted, .left);
    }
}
fn info(u: *Ui, x: f32, y: f32, w: f32, key: []const u8, value: []const u8) void {
    text(u, r(x, y, w * 0.46, 32), key, u.p.muted, .left);
    text(u, r(x + w * 0.46, y, w * 0.54, 32), value, u.p.ink, .right);
}
fn play(u: *Ui, bounds: R) void {
    const s = u.s;
    const p = u.p;
    if (s.count == 0) return empty(u, bounds);
    const list = if (s.narrow) bounds.w else std.math.clamp(bounds.w * 0.32, 240, 328);
    if (!s.narrow or !s.detail) instances(u, r(bounds.x, bounds.y, list, bounds.h));
    if (s.narrow and !s.detail) return;
    const start = bounds.x + if (s.narrow) @as(f32, 0) else list;
    const avail = bounds.x + bounds.w - start;
    const w = @min(480, avail - 48);
    const x = start + (avail - w) / 2;
    const item = &s.instances[s.selected];
    const compact = bounds.h < 470;
    const top = bounds.y + @max(8, (bounds.h - 530) / 2);
    const cover = std.math.clamp(bounds.h - 306, 44, 176);
    art(u, r(x, top, w, cover), item.core);
    var y = top + cover + if (compact) @as(f32, 4) else 16;
    d.text(u.b, r(x, y, w, 36), read(&item.name), if (compact) 20 else 25, p.ink, .left);
    y += if (compact) 38 else 52;
    const gap: f32 = if (compact) 32 else 39;
    var buf: [64]u8 = undefined;
    info(u, x, y, w, l(u, "label_version"), m.versions[item.core]);
    info(u, x, y + gap, w, "Java", fmt(&buf, "Java {d}", .{item.java orelse m.javaVersion(item.core)}));
    info(u, x, y + 2 * gap, w, l(u, "memory"), fmt(&buf, "{d} MiB", .{item.memory}));
    y += 3 * gap + 6;
    text(u, r(x, y, w * 0.4, 36), title(u, .accounts), p.muted, .left);
    const combo = r(x + w * 0.42, y, w * 0.58, 36);
    if (s.users > 0) c.combo(u, combo, read(&s.accounts[s.active]), .accounts) else btn(u, combo, tr(u, "添加账户", "Add account"), .{ .shortcut = .accounts }, .normal);
    y += if (compact) 48 else 66;
    btn(u, r(x, y, w * 0.43 - 6, 42), tr(u, "管理实例", "Manage"), .{ .shortcut = .manage }, .normal);
    const active = s.job == .launching or s.job == .running;
    const name = if (s.job == .running) l(u, "btn_stop_game") else if (active) l(u, "btn_cancel") else l(u, "btn_launch");
    btn(u, r(x + w * 0.43 + 6, y, w * 0.57 - 6, 42), name, if (active) .stop else if (s.job == .idle and s.users > 0) .launch else .none, .primary);
}
fn tabs(u: *Ui, bounds: R, items: []const []const u8, selected: usize) void {
    const width = (bounds.w + 6) / n(items.len);
    for (items, 0..) |label, i| btn(u, r(bounds.x + n(i) * width, bounds.y, width - 6, 36), label, .{ .tab = i }, if (i == selected) .selected else .flat);
}
fn formRow(u: *Ui, bounds: R, i: usize, key: []const u8) R {
    const box = r(bounds.x, bounds.y + n(i) * 60 - u.s.scroll, bounds.w, 54);
    d.box(u.b, box, 8, u.p.well, .pastel);
    text(u, r(box.x + 16, box.y, box.w * 0.48 - 16, 54), key, u.p.ink, .left);
    return r(box.x + box.w * 0.49, box.y + 10, box.w * 0.51 - 12, 34);
}
fn manage(u: *Ui, bounds: R) void {
    const s = u.s;
    const item = &s.instances[s.selected];
    tabs(u, bounds, &.{ l(u, "general"), l(u, "components"), l(u, "mods"), l(u, "worlds"), l(u, "files") }, s.tab);
    const a = r(bounds.x, bounds.y + 54, bounds.w, bounds.h - 54);
    scrolling(u, a, if (s.tab == 0) 302 else 180);
    var buf: [72]u8 = undefined;
    switch (s.tab) {
        0 => {
            btn(u, formRow(u, a, 0, l(u, "instance_name")), read(&item.name), .{ .open = .edit }, .normal);
            const mem = formRow(u, a, 1, l(u, "memory"));
            btn(u, r(mem.x, mem.y, 36, 34), "-", if (item.memory > 512) .{ .memory = -512 } else .none, .normal);
            text(u, r(mem.x + 38, mem.y, mem.w - 76, 34), fmt(&buf, "{d} MiB", .{item.memory}), u.p.ink, .center);
            btn(u, r(mem.x + mem.w - 36, mem.y, 36, 34), "+", if (item.memory < 16384) .{ .memory = 512 } else .none, .normal);
            c.combo(u, formRow(u, a, 2, "Java"), if (item.java) |j| fmt(&buf, "Java {d}", .{j}) else l(u, "auto_detect"), .java);
            c.toggle(u, formRow(u, a, 3, l(u, "asset_check")), item.check, .check_files);
            btn(u, formRow(u, a, 4, l(u, "delete_instance")), l(u, "btn_delete"), .{ .open = .erase }, .danger);
        },
        1 => {
            c.combo(u, formRow(u, a, 0, l(u, "core_version")), m.versions[item.core], .cores);
            btn(u, formRow(u, a, 1, tr(u, "游戏资源", "Game assets")), l(u, "btn_verify"), if (s.job == .idle) .verify else .none, .normal);
        },
        2 => {
            c.toggle(u, formRow(u, a, 0, "Sodium.jar"), item.mod, .toggle_mod);
            text(u, formRow(u, a, 1, tr(u, "加载器", "Loader")), tr(u, "原版不加载模组", "Vanilla · inactive"), u.p.muted, .right);
        },
        3 => {
            btn(u, formRow(u, a, 0, "Overworld"), l(u, "files_backup"), .backup, .normal);
            text(u, formRow(u, a, 1, tr(u, "备份数量", "Backups")), fmt(&buf, "{d}", .{item.backups}), u.p.muted, .right);
        },
        4 => {
            text(u, formRow(u, a, 0, "options.txt"), "4 KiB", u.p.muted, .right);
            text(u, formRow(u, a, 1, "logs/latest.log"), "28 KiB", u.p.muted, .right);
            btn(u, formRow(u, a, 2, l(u, "isolated_folder")), l(u, "btn_open_dir"), .none, .normal);
        },
        else => unreachable, // Only the five tab actions above set this index.
    }
}
fn downloads(u: *Ui, bounds: R) void {
    const s = u.s;
    const p = u.p;
    tabs(u, bounds, &.{ tr(u, "远程版本", "Remote versions"), l(u, "local_cores") }, @intFromBool(s.local));
    const filters = [_][]const u8{ tr(u, "全部", "All"), tr(u, "正式版", "Releases"), tr(u, "预览版", "Snapshots") };
    for (filters, 0..) |t, i| {
        const f: m.Filter = @fromBackingInt(@as(u2, @intCast(i)));
        btn(u, r(bounds.x + n(i) * 112, bounds.y + 50, 106, 32), t, .{ .filter = f }, if (s.filter == f) .selected else .flat);
    }
    var indices: [m.versions.len]usize = undefined;
    var count: usize = 0;
    for (m.versions, 0..) |name, i| {
        if (s.local and !s.installed[i]) continue;
        if ((s.filter == .releases and m.snapshot(i)) or (s.filter == .snapshots and !m.snapshot(i))) continue;
        if (!m.contains(name, read(&s.version))) continue;
        indices[count] = i;
        count += 1;
    }
    const area = r(bounds.x, bounds.y + 96, bounds.w, bounds.h - 96);
    scrolling(u, area, n(count) * 64 + 4);
    if (count == 0) text(u, area, tr(u, "没有匹配的版本", "No matching versions"), p.muted, .center);
    for (indices[0..count], 0..) |i, j| {
        const y = area.y + n(j) * 64 + 3 - s.scroll;
        const action = r(area.x + area.w - 166, y + 11, 146, 34);
        const a: m.Action = if (s.job == .idle and s.count < s.instances.len) .{ .download = i } else .none;
        if (y + 56 < area.y or y > area.y + area.h) {
            _ = c.hit(u, action, a);
            continue;
        }
        d.box(u.b, r(area.x + 2, y, area.w - 12, 56), 8, p.card, .pastel);
        art(u, r(area.x + 14, y + 9, 38, 38), i);
        text(u, r(area.x + 66, y, area.w - 382, 56), m.versions[i], p.ink, .left);
        text(u, r(area.x + area.w - 306, y, 124, 56), if (s.installed[i]) tr(u, "已安装", "Installed") else filters[if (m.snapshot(i)) @as(usize, 2) else 1], p.muted, .right);
        btn(u, action, if (s.installed[i]) l(u, "btn_new_instance") else l(u, "download"), a, .normal);
    }
}
fn accounts(u: *Ui, bounds: R) void {
    const s = u.s;
    btn(u, r(bounds.x, bounds.y, 148, 36), l(u, "rename"), if (s.users > 0) .{ .open = .rename } else .none, .normal);
    btn(u, r(bounds.x + 160, bounds.y, 148, 36), l(u, "delete_account"), if (s.users > 0) .{ .open = .remove } else .none, .danger);
    btn(u, r(bounds.x + bounds.w - 170, bounds.y, 166, 36), tr(u, "微软登录", "Microsoft sign-in"), .none, .normal);
    const a = r(bounds.x, bounds.y + 56, bounds.w, bounds.h - 56);
    scrolling(u, a, n(s.users) * 60 + 10);
    if (s.users == 0) text(u, a, tr(u, "添加离线账户后即可启动", "Add an offline account to play"), u.p.muted, .center);
    for (s.accounts[0..s.users], 0..) |*name, i| {
        const box = r(a.x + 4, a.y + 4 + n(i) * 60 - s.scroll, a.w - 14, 52);
        const glow = c.hit(u, box, .{ .account = i });
        if (d.crop(box, u.b.clip).h == 0) continue;
        d.box(u.b, box, 8, theme.mix(if (i == s.active) u.p.active else u.p.card, u.p.accent, glow * 0.1), .pastel);
        icon(u.b, .accounts, box.x + 14, box.y + 15, u.p.accent);
        text(u, r(box.x + 52, box.y, box.w - 192, 52), read(name), u.p.ink, .left);
        text(u, r(box.x + box.w - 135, box.y, 116, 52), if (i == s.active) tr(u, "正在使用", "Selected") else tr(u, "离线", "Offline"), u.p.muted, .right);
    }
}
fn debug(u: *Ui, a: R) void {
    const s = u.s;
    var buf: [128]u8 = undefined;
    const args = read(&s.instances[s.selected].args);
    btn(u, formRow(u, a, 0, l(u, "label_inst_jvm")), if (args.len == 0) tr(u, "编辑参数", "Edit arguments") else args, .{ .open = .jvm }, .normal);
    const summary = if (s.job == .running) fmt(&buf, "{d} s   ·   CPU  12 %   ·   864 MiB   ·   34 threads", .{s.running_seconds}) else tr(u, "游戏未运行", "Game stopped");
    text(u, r(a.x, a.y + 62, a.w, 36), summary, u.p.muted, .left);
    const levels = [_][]const u8{ tr(u, "全部级别", "All levels"), "INFO", "WARN" };
    btn(u, r(a.x, a.y + 108, 148, 34), levels[s.level], .log, .normal);
    btn(u, r(a.x + a.w - 100, a.y + 108, 100, 34), l(u, "btn_clear"), .clear, .normal);
    const log = r(a.x, a.y + 156, a.w, a.h - 156);
    d.box(u.b, log, 8, u.p.well, .well);
    var lines: [32]m.Entry = undefined;
    var count: usize = 0;
    for (s.entries[0..s.logs]) |e| {
        if (s.level == 2 and e != .cancelled) continue;
        if (s.level == 1 and e == .cancelled) continue;
        lines[count] = e;
        count += 1;
    }
    scrolling(u, c.inset(log, 8), n(count) * 28);
    for (lines[0..count], 0..) |e, i| {
        const warn = e == .cancelled;
        text(u, r(log.x + 16, log.y + 8 + n(i) * 28 - s.scroll, log.w - 32, 28), fmt(&buf, "[{s}]   {s}", .{ if (warn) "WARN" else "INFO", entry(u, e) }), if (warn) u.p.danger else u.p.ink, .left);
    }
}
fn settings(u: *Ui, a: R) void {
    const s = u.s;
    scrolling(u, a, 308);
    const t = formRow(u, a, 0, l(u, "label_theme"));
    const names = [_][]const u8{ l(u, "theme_system"), l(u, "theme_light"), l(u, "theme_dark") };
    for (names, std.meta.tags(m.Theme), 0..) |name, mode, i| {
        const w = t.w / 3;
        btn(u, r(t.x + n(i) * w, t.y, w - 4, t.h), name, .{ .theme = mode }, if (s.theme == mode) .selected else .flat);
    }
    btn(u, formRow(u, a, 1, l(u, "label_language")), if (s.english) "English" else "简体中文", .language, .normal);
    btn(u, formRow(u, a, 2, tr(u, "强调色", "Accent color")), if (s.accent == 0) l(u, "theme_system") else tr(u, "切换颜色", "Change color"), .accent, .primary);
    c.toggle(u, formRow(u, a, 3, tr(u, "界面动效", "Animations")), s.motion, .motion);
    c.toggle(u, formRow(u, a, 4, tr(u, "创建后自动选择实例", "Select new instances")), s.auto_select, .auto_select);
}
fn about(u: *Ui, a: R) void {
    const gl = linux.gl;
    const y = a.y + @max(0, (a.h - 320) / 2);
    d.logo(u.b, r(a.x + a.w / 2 - 36, y, 72, 72));
    d.text(u.b, r(a.x, y + 84, a.w, 40), "EzMinecraftLauncher", 24, u.p.ink, .center);
    text(u, r(a.x, y + 127, a.w, 26), "v" ++ @import("identity").version ++ "   ·   Apache License 2.0", u.p.muted, .center);
    text(u, r(a.x, y + 166, a.w, 26), tr(u, "Linux 交互预览 · 数据仅保留在内存中", "Linux preview · In-memory data only"), u.p.accent, .center);
    text(u, r(a.x, y + 201, a.w, 28), std.mem.span(gl.glGetString(gl.GL_RENDERER)), u.p.muted, .center);
    text(u, r(a.x, y + 232, a.w, 28), std.mem.span(gl.glGetString(gl.GL_VERSION)), u.p.muted, .center);
    text(u, r(a.x, y + 264, a.w, 28), "Zig " ++ @import("builtin").zig_version_string ++ "   ·   GLFW   ·   OpenGL", u.p.muted, .center);
}
fn popup(u: *Ui) void {
    const s = u.s;
    const p = u.p;
    u.modal = true;
    const menu = m.isMenu(s.overlay);
    const amount = std.math.clamp(s.popup.x, 0, 1);
    d.snapshot(u.b);
    if (!menu) d.shape(u.b, u.b.clip, 0, 0x101529, amount, .veil, 0, .{ u.w / 2, u.h / 2, 0, 0 });
    const count: usize = switch (s.overlay) {
        .instances => s.count,
        .accounts => s.users,
        .java => 5,
        .cores => std.mem.countScalar(bool, &s.installed, true),
        else => 0,
    };
    const width = if (menu) @max(216, u.anchor.w) else 416;
    const height = if (menu) @min(n(count) * 40 + 16, u.h - 124) else 208;
    const ax = u.anchor.x;
    const ay = u.anchor.y + u.anchor.h + 6;
    const x = if (menu) std.math.clamp(ax, 12, u.w - width - 12) else (u.w - width) / 2;
    const y = if (menu) std.math.clamp(if (ay + height > u.h - 10) u.anchor.y - height - 6 else ay, 10, u.h - height - 10) else (u.h - height) / 2;
    const box = r(x, y, width, height);
    const reveal = height * (0.12 + amount * 0.88);
    const frame = if (menu) r(x, if (y < ay) y + height - reveal else y, width, reveal) else c.inset(box, (1 - amount) * 12);
    d.shape(u.b, frame, 9, p.card, 1, .frost, 1, @splat(0));
    if (menu) {
        u.b.clip = d.crop(u.b.clip, frame);
        const area = c.inset(box, 8);
        scrolling(u, area, n(count) * 40);
        const javas = [_]u8{ 0, 8, 17, 21, 25 };
        var index: usize = 0;
        for (0..if (s.overlay == .cores) m.versions.len else count) |i| {
            if (s.overlay == .cores and !s.installed[i]) continue;
            const line = r(area.x + 3, area.y + 2 + n(index) * 40 - s.menu_scroll, area.w - 10, 36);
            index += 1;
            var buf: [32]u8 = undefined;
            const name = switch (s.overlay) {
                .instances => read(&s.instances[i].name),
                .accounts => read(&s.accounts[i]),
                .cores => m.versions[i],
                .java => if (i == 0) l(u, "auto_detect") else fmt(&buf, "Java {d}", .{javas[i]}),
                else => return,
            };
            const a: m.Action = switch (s.overlay) {
                .instances => .{ .instance = i },
                .accounts => .{ .account = i },
                .cores => .{ .core = i },
                .java => .{ .java = javas[i] },
                else => return,
            };
            if (d.crop(u.b.clip, line).h == 0) {
                _ = c.hit(u, line, a);
                continue;
            }
            const chosen = switch (s.overlay) {
                .instances => i == s.selected,
                .accounts => i == s.active,
                .cores => i == s.instances[s.selected].core,
                .java => (s.instances[s.selected].java orelse 0) == javas[i],
                else => return,
            };
            btn(u, line, name, a, if (chosen) .selected else .flat);
        }
        return;
    }
    const heading = switch (s.overlay) {
        .add => tr(u, "添加离线账户", "Add offline account"),
        .rename => l(u, "rename"),
        .remove => l(u, "delete_account"),
        .edit => l(u, "instance_name"),
        .erase => l(u, "delete_instance"),
        .create => l(u, "btn_new_instance"),
        .jvm => l(u, "label_inst_jvm"),
        .none, .accounts, .cores, .instances, .java => return,
    };
    d.text(u.b, r(x + 24, y + 18, width - 48, 34), heading, 19, p.ink, .left);
    if (m.hasDraft(s.overlay)) {
        c.input(u, r(x + 24, y + 68, width - 48, 38), .draft, if (s.overlay == .jvm) "-XX:+UseG1GC" else tr(u, "名称", "Name"));
        if (s.invalid) text(u, r(x + 24, y + 108, width - 48, 28), tr(u, "名称为空或已被使用", "Missing or duplicate name"), p.danger, .left);
    } else text(u, r(x + 24, y + 66, width - 48, 46), if (s.overlay == .erase) read(&s.instances[s.selected].name) else read(&s.accounts[s.active]), p.ink, .left);
    btn(u, r(x + 142, y + 150, 112, 36), l(u, "btn_cancel"), .dismiss, .normal);
    const remove = s.overlay == .remove or s.overlay == .erase;
    btn(u, r(x + 266, y + 150, 126, 36), if (remove) l(u, "btn_delete") else if (s.overlay == .create and !s.installed[s.pending]) l(u, "download") else tr(u, "确定", "OK"), .submit, if (remove) .danger else .primary);
}
pub fn compose(u: *Ui, blur: bool) void {
    const s = u.s;
    u.len = 0;
    u.modal = false;
    u.limit = 0;
    u.menu_limit = 0;
    const viewport = r(0, 0, u.w, u.h);
    const w: f32 = if (u.w >= 930) 184 else 70;
    s.narrow = u.w < 792;
    if (!s.narrow) s.detail = false;
    const body = r(w, toolbar_height, u.w - w, u.h - bars_height);
    d.box(u.b, r(0, body.y, u.w, body.h), 0, u.p.bg, .pastel);
    sidebar(u, w);
    toolbar(u, w, blur);
    u.b.clip = body;
    const width = @min(824, body.w - 44);
    const a = r(body.x + (body.w - width) / 2 + s.slide.x, 84, width, body.h - 44);
    if (s.count == 0 and (s.page == .manage or s.page == .debug)) empty(u, body) else switch (s.page) {
        .play => play(u, r(body.x + s.slide.x, body.y, body.w, body.h)),
        .manage => manage(u, a),
        .downloads => downloads(u, a),
        .accounts => accounts(u, a),
        .debug => debug(u, a),
        .settings => settings(u, a),
        .about => about(u, a),
    }
    u.b.clip = viewport;
    status(u, blur);
    if (s.overlay != .none) popup(u);
    u.b.clip = viewport;
}
