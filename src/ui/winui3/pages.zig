//! Layout and painting only. Windows messages, file operations and launch decisions live outside this module.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const model = @import("model.zig");
const l10n = @import("l10n.zig");
const layout = @import("layout.zig");
const ctl = @import("components.zig");
const stage = @import("stage.zig");
const library = @import("library.zig");
const debug_page = @import("debug_page.zig");
const files = @import("files.zig");
const catalog = @import("catalog.zig");
const App = model.App;
const Page = model.Page;
const text = l10n.text;
const draw = ui.draw;
const Rect = draw.Rect;
const box = layout.box;
const row = layout.row;
const right = layout.right;
const left = layout.left;
const font = ui.tokens.typography;
const color = ui.theme.color;
const button = ctl.button;
const label = ctl.label;
const card = ctl.card;

/// Keep actions on the title line except where the translated labels need their own row.
fn header(app: *App, page: Page, area: Rect) f32 {
    if (page == .home or page == .about) return 0;
    const u = app.scale;
    const lang = app.lang;
    const instance = model.selected(app);
    const have = instance != null;
    const wrapped = switch (page) {
        .instances => area.w < 730 * u,
        .logs => area.w < 552 * u,
        .accounts => area.w < 504 * u,
        .versions => area.w < 440 * u,
        else => false,
    };
    const title = row(area, 0, 40 * u);
    const actions = if (wrapped) row(area, 46 * u, 32 * u) else row(area, 4 * u, 32 * u);
    const title_width = if (lang == .zh_cn) 76 * u else switch (page) {
        .instances => 128 * u,
        .logs => 110 * u,
        else => 192 * u,
    };
    label(app, left(title, title_width, title.h), text(lang, model.page_keys[@backingInt(page)]), font.title, .primary, .left);
    switch (page) {
        .instances => {
            const more = right(actions, 36 * u, 32 * u);
            const small = area.w < 400 * u;
            const add = box(more.x - (if (small) 68 * u else 84 * u), more.y, if (small) 62 * u else 78 * u, 32 * u);
            const icon_folder = area.w < 350 * u;
            const folder_width = if (icon_folder) 36 * u else 104 * u;
            const folder = box(add.x - folder_width - 6 * u, more.y, folder_width, 32 * u);
            const play = box(folder.x - 120 * u, more.y, 114 * u, 32 * u);
            const remaining = (if (wrapped) title.right() else play.x - 12 * u) - (title.x + title_width);
            if (instance) |inst| {
                const id_width = draw.measure(&app.renderer, inst.version_id, .{ .size = font.caption.size * u, .bold = false, .family = ui.widgets.familyFor(font.caption) });
                const badge_width = @min(remaining - 96 * u, std.math.clamp(@ceil(id_width) + 18 * u, 64 * u, 144 * u));
                const pick = box(title.x + title_width, title.y + 4 * u, @min(224 * u, remaining - badge_width - 8 * u), 32 * u);
                ctl.combo(app, pick, .instance, inst.name);
                const badge = box(pick.right() + 8 * u, title.y + 8 * u, badge_width, 24 * u);
                draw.fillRound(&app.renderer, badge, 12 * u, color(app.theme.palette.subtle_selected));
                label(app, badge.inset(3 * u), inst.version_id, font.caption, .secondary, .center);
            }
            button(app, play, .{ .icon = model.icons[0], .text = text(lang, .launch_instance), .style = .accent, .hit = if (have and !app.running) .launch else null });
            button(app, folder, .{ .icon = if (icon_folder) model.icons[1] else "", .text = if (icon_folder) "" else text(lang, .btn_open_dir), .hit = if (have) .{ .folder = .instance } else null });
            button(app, add, .{ .text = text(lang, .btn_new), .icon = if (small) "" else "\u{e710}", .hit = if (!app.running) .instance_new else null });
            button(app, more, .{ .icon = "\u{e712}", .style = .subtle, .hit = if (have) .{ .combo = .overflow } else null });
        },
        .versions => {
            const refresh = right(actions, 96 * u, 32 * u);
            button(app, box(refresh.x - 142 * u, refresh.y, 134 * u, 32 * u), .{ .text = text(lang, .import_folder), .hit = if (app.running or app.external.pending != null) null else .import_folder });
            button(app, refresh, .{ .icon = "\u{e72c}", .text = text(lang, .refresh), .hit = if (catalog.busy(&app.catalog) or app.running_install) null else .refresh });
        },
        .accounts => {
            const login = right(actions, 142 * u, 32 * u);
            button(app, box(login.x - 186 * u, login.y, 178 * u, 32 * u), .{ .icon = "\u{e710}", .text = text(lang, .add_offline), .style = .accent, .hit = .add_account });
            button(app, login, .{ .text = text(lang, .ms_unconfigured), .hit = null });
        },
        .logs => {
            const export_rect = right(actions, 174 * u, 32 * u);
            if (instance) |inst| {
                const start = title.x + title_width;
                const available = (if (wrapped) title.right() else export_rect.x - 12 * u) - start;
                var buf: [360]u8 = undefined;
                const value = std.mem.print(&buf, "{s}: {s}", .{ text(lang, .target), inst.name }) catch inst.name;
                ctl.combo(app, box(start, title.y + 4 * u, @min(available, 296 * u), 32 * u), .target, value);
            }
            button(app, export_rect, .{ .text = text(lang, .btn_export_diag), .icon = "\u{e898}", .hit = .export_diag });
        },
        .settings, .about, .home => {},
    }
    const end = actions.bottom() - area.y + 8 * u;
    if (page == .instances or page == .versions) {
        ctl.selectorBar(app, row(area, end, 36 * u), page);
        return end + 50 * u;
    }
    return end + 8 * u;
}

fn unmetJavaRequirement(app: *const App) ?u32 {
    if (app.running) return null;
    const required = app.java_req_major orelse return null;
    if (mcl.java.isCompatible(app.instance_java_major orelse app.java_major, required)) return null;
    return required;
}

fn launch(app: *App, area: Rect) void {
    const u = app.scale;
    const dock = layout.launchDock(area, u);
    const lang = app.lang;
    const inst = model.selected(app);
    const active = app.running;
    const fraction = app.launch_progress.value(app.frame_ms);
    if (inst != null or active) {
        const memory = if (active) app.launch_memory else if (inst) |it| it.memory_mb else 0;
        stage.paint(&app.renderer, &app.theme, &app.stage, .{
            .bounds = dock.stage,
            .scale = u,
            .lang = lang,
            .name = if (active) app.launch_name.slice() else if (inst) |it| it.name else "",
            .version = if (active) app.launch_version.slice() else app.version.slice(),
            .memory_mb = if (memory > 0) memory else app.config.jvm.mem,
            .java_major = if (active) app.launch_java_major else app.instance_java_major orelse app.java_major,
            .stage = if (!active) .idle else if (app.last_stage == .idle) .reading else app.last_stage,
            .detail = if (active) app.detail_buf[0..app.detail_len] else "",
            .fraction = fraction,
            .now_ms = app.frame_ms,
            .motion = app.motion_mode,
        });
    } else {
        draw.fillGlow(&app.renderer, layout.center(dock.stage, dock.stage.w * 0.92, dock.stage.h), color(app.theme.palette.accent_fill).withAlpha(0.09));
        const center = layout.center(dock.stage, dock.stage.w, 90 * u);
        draw.drawLogo(&app.renderer, layout.center(row(center, 0, 44 * u), 44 * u, 44 * u), 8 * u, model.logo);
        label(app, row(center, 54 * u, 36 * u), text(lang, .first_guide), if (area.w < 480 * u) font.subtitle else font.title, .primary, .center);
    }
    draw.fillRect(&app.renderer, dock.divider, color(app.theme.palette.divider));
    ctl.combo(app, dock.instance, .instance, if (inst) |it| it.name else text(lang, .pick_instance));
    const name = app.config.auth.selected_offline_username;
    ctl.combo(app, dock.account, .account, if (name.len > 0) name else text(lang, .pick_account));
    const automatic = if (inst) |it| app.config.jvm.auto and app.config.jvm.selected.len == 0 and it.java_path.len == 0 else false;
    const missing = if (automatic) unmetJavaRequirement(app) else null;
    const downloading_java = missing != null and app.java_worker != null;
    var java_buf: [96]u8 = undefined;
    const action: ctl.Button = if (active)
        .{ .icon = "\u{e71a}", .text = text(lang, if (app.game_pid != 0) .btn_stop_game else .busy_stop), .style = .accent, .hit = .cancel }
    else if (inst == null)
        .{ .icon = model.icons[2], .text = text(lang, .first_download), .style = .accent, .hit = .get_version }
    else if (downloading_java)
        .{ .icon = model.icons[2], .text = text(lang, .btn_downloading), .style = .accent, .hit = null }
    else if (missing) |required|
        .{ .icon = model.icons[2], .text = l10n.downloadJava(&java_buf, lang, required), .style = .accent, .hit = .java_download }
    else
        .{ .icon = model.icons[0], .text = text(lang, .btn_launch), .style = .accent, .hit = .launch };
    button(app, dock.launch, action);
    const progress = if (downloading_java) app.java_fraction else fraction;
    if ((active or downloading_java) and app.game_pid == 0 and std.math.isFinite(progress)) {
        const bar = box(dock.launch.x + 8 * u, dock.launch.bottom() - 5 * u, (dock.launch.w - 16 * u) * progress, 2 * u);
        draw.fillRound(&app.renderer, bar, u, color(app.theme.palette.text_on_accent));
    }
}

fn actionRowHeight(width: f32, u: f32) f32 {
    return if (width < 500 * u) 40 * u else 0;
}

/// On compact cards the version and Java requirement get the full text line.
fn actionCard(app: *App, rect: Rect, spec: ctl.SettingsCard) Rect {
    const u = app.scale;
    const extra = actionRowHeight(rect.w, u);
    if (extra == 0) return card(app, rect, spec);
    var stacked = spec;
    stacked.width = 0;
    _ = card(app, rect, stacked);
    return right(row(rect, rect.h, extra), spec.width, 32 * u);
}

fn manage(app: *App, area: Rect) void {
    const lang = app.lang;
    const inst = model.selected(app) orelse return ctl.empty(app, area, model.icons[1], text(lang, .no_instances), .{ .text = text(lang, .btn_new_instance), .style = .accent, .hit = if (app.running) null else .instance_new });
    const u = app.scale;
    const pitch = 68 * u;
    const h = 64 * u;
    const first = row(area, 0, h);
    if (app.manage.index >= 2) return files.draw(app, area);
    if (app.manage.index == 1) {
        const controls = actionCard(app, first, .{ .icon = "\u{e7fc}", .title = text(lang, .core_version), .subtitle = inst.version_id, .width = 224 * u });
        const change = right(controls, 128 * u, controls.h);
        button(app, left(controls, change.x - controls.x - 6 * u, controls.h), .{ .text = text(lang, .repair), .hit = if (app.running) null else .instance_verify });
        button(app, change, .{ .text = text(lang, .change_version), .hit = if (app.running) null else if (inst.external_mode == .full) .external_version else .{ .combo = .version } });
        return;
    }
    const wide = @min(area.w * 0.52, 312 * u);
    const name = card(app, first, .{ .icon = "\u{e70f}", .title = text(lang, .instance_name), .width = wide, .option = .name });
    ctl.input(app, left(name, name.w - 38 * u, name.h), .instance_name, text(lang, .placeholder_instance_name));
    button(app, right(name, 32 * u, name.h), .{ .icon = "\u{e73e}", .style = .subtle, .hit = .confirm_name });
    var memory_buf: [64]u8 = undefined;
    const ram = card(app, row(area, pitch, h), .{ .icon = "\u{e950}", .title = text(lang, .memory), .width = wide, .option = .memory, .subtitle = std.mem.print(&memory_buf, "{s} MB", .{app.instance_memory.slice()}) catch "" });
    const slider = box(ram.x + 6 * u, ram.y, ram.w - 108 * u, ram.h);
    const mb = app.instance_memory.toInt() orelse 0;
    const fraction = @as(f32, @floatFromInt(mb -| model.RamSlider.step_mb)) / model.RamSlider.span_mb;
    ui.widgets.slider(&app.renderer, &app.theme, slider, fraction, .{ .hovered = model.sameHit(app.hot, .memory_slider), .pressed = app.slider_drag != null }, u);
    ctl.pushHit(app, slider, .memory_slider);
    ctl.input(app, right(ram, 78 * u, ram.h), .instance_memory, "MB");
    var java_buf: [1024]u8 = undefined;
    const major = app.instance_java_major orelse app.java_major;
    const java_path = if (inst.java_path.len != 0) inst.java_path else app.config.jvm.selected;
    const java_line = if (unmetJavaRequirement(app)) |required|
        if (major == 0) l10n.downloadJava(&java_buf, lang, required) else l10n.javaBehind(&java_buf, lang, major, inst.version_id, required, if (java_path.len == 0) "—" else java_path)
    else if (inst.java_path.len == 0)
        app.java_line
    else if (major == 0)
        inst.java_path
    else
        l10n.javaLine(&java_buf, major, inst.java_path);
    const java_row = actionCard(app, row(area, pitch * 2, h), .{ .icon = "\u{e943}", .title = text(lang, .card_java), .subtitle = java_line, .width = 214 * u, .option = .java });
    const detect = right(java_row, 92 * u, java_row.h);
    button(app, left(java_row, detect.x - java_row.x - 6 * u, java_row.h), .{ .text = text(lang, .change_java), .hit = .{ .combo = .instance_java } });
    button(app, detect, .{ .text = text(lang, .auto_detect), .hit = .refind_java });
    const extra = actionRowHeight(area.w, u);
    const check = card(app, row(area, extra + pitch * 3, h), .{ .icon = "\u{e73e}", .title = text(lang, .asset_check), .width = 40 * u, .option = .assets });
    ctl.toggle(app, check, .assets);
    const size = card(app, row(area, extra + pitch * 4, h), .{ .icon = "\u{e7f4}", .title = text(lang, .resolution), .width = @min(wide, 172 * u), .option = .resolution });
    var size_buf: [40]u8 = undefined;
    ctl.combo(app, size, .resolution, model.optionValue(app, inst, .resolution, &size_buf));
    var path_buf: [2048]u8 = undefined;
    const folder = inst.external_path orelse if (app.store) |store| std.mem.print(&path_buf, "{s}\\{s}\\minecraft", .{ store.root, inst.id }) catch inst.id else inst.id;
    const path = card(app, row(area, extra + pitch * 5, h), .{ .icon = model.icons[1], .title = text(lang, if (inst.external_path != null) .external_game else .isolated_folder), .subtitle = folder, .width = 128 * u });
    button(app, path, .{ .text = text(lang, .open_folder), .hit = .{ .folder = .instance } });
}
fn section(app: *App, area: Rect, key: l10n.Key) void {
    label(app, area, text(app.lang, key), font.body_strong, .primary, .left);
}
fn modeText(app: *const App) []const u8 {
    return text(app.lang, if (std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(app.launcher_dir), "data")) .portable else .standard);
}
fn dataFolder(app: *App, area: Rect) void {
    const u = app.scale;
    const slot = card(app, area, .{ .icon = model.icons[1], .title = text(app.lang, .mode_path), .subtitle = if (area.w < 536 * u) modeText(app) else app.launcher_dir, .width = if (area.w < 536 * u) 146 * u else 290 * u });
    if (slot.w > 200 * u) ui.widgets.badge(&app.renderer, &app.theme, left(slot, 128 * u, 24 * u), modeText(app), .neutral, u);
    button(app, right(slot, 146 * u, slot.h), .{ .text = text(app.lang, .open_data), .hit = .{ .folder = .data } });
}
fn settings(app: *App, area: Rect) void {
    const u = app.scale;
    const lang = app.lang;
    const w = @min(area.w * 0.48, 218 * u);
    section(app, row(area, 0, 28 * u), .appearance);
    const theme = card(app, row(area, 34 * u, 64 * u), .{ .icon = "\u{e790}", .title = text(lang, .app_theme), .width = w });
    ctl.combo(app, theme, .theme, text(lang, switch (app.theme.request) {
        .system => .theme_system,
        .light => .theme_light,
        .dark => .theme_dark,
    }));
    const language = card(app, row(area, 102 * u, 64 * u), .{ .icon = "\u{e774}", .title = text(lang, .app_language), .width = w });
    ctl.combo(app, language, .language, text(lang, switch (app.config.properties.language) {
        .system => .lang_system,
        .zh_cn, .zh_tw, .zh_cn_gpt => .lang_zh,
        .en_us => .lang_en,
    }));
    const accent = card(app, row(area, 170 * u, 64 * u), .{ .icon = "\u{e2b1}", .title = text(lang, .app_accent), .subtitle = text(lang, if (app.follow_accent) .theme_system else .accent_local), .width = 84 * u });
    draw.fillRound(&app.renderer, left(accent, 24 * u, 24 * u), 5 * u, color(app.theme.palette.accent_fill));
    ctl.toggle(app, right(accent, 40 * u, accent.h), .accent);
    const nav_style = card(app, row(area, 238 * u, 64 * u), .{ .icon = "\u{e700}", .title = text(lang, .label_nav_style), .width = w });
    ctl.combo(app, nav_style, .nav_style, text(lang, if (app.config.settings.nav_style == .left) .nav_style_left else .nav_style_top));
    section(app, row(area, 320 * u, 28 * u), .launcher_behavior);
    const behavior = card(app, row(area, 354 * u, 64 * u), .{ .icon = "\u{e737}", .title = text(lang, .after_launch), .width = w });
    ctl.combo(app, behavior, .behavior, text(lang, switch (app.config.settings.after_launch) {
        .keep => .keep_window,
        .tray => .minimize_tray,
        .hide => .hide_window,
    }));
    const sound = card(app, row(area, 422 * u, 64 * u), .{ .icon = "\u{e767}", .title = text(lang, .label_element_sound), .width = 40 * u });
    ctl.toggle(app, sound, .sound);
    section(app, row(area, 504 * u, 28 * u), .storage_network);
    dataFolder(app, row(area, 538 * u, 64 * u));
    const parallel = card(app, row(area, 606 * u, 64 * u), .{ .icon = "\u{e896}", .title = text(lang, .parallel_downloads), .subtitle = text(lang, .parallel_note), .width = 80 * u });
    ctl.input(app, parallel, .parallel_downloads, "0");
    const mirror = card(app, row(area, 674 * u, 64 * u), .{ .icon = "\u{e774}", .title = text(lang, .mirror_title), .subtitle = text(lang, .mirror_note), .width = w });
    ctl.input(app, mirror, .mirror_base, "https://");
    const forward = card(app, row(area, 742 * u, 64 * u), .{ .icon = "\u{e8a5}", .title = text(lang, .forward_log), .width = 40 * u });
    ctl.toggle(app, forward, .forward_log);
}
fn about(app: *App, area: Rect) void {
    const u = app.scale;
    const lang = app.lang;
    const logo = box(area.x, area.y + 18 * u, 60 * u, 60 * u);
    draw.drawLogo(&app.renderer, logo, 12 * u, model.logo);
    const banner = box(logo.right() + 18 * u, area.y + 8 * u, area.w - 78 * u, 84 * u);
    label(app, row(banner, 0, 40 * u), "EzMinecraftLauncher", if (area.w < 432 * u) font.subtitle else font.title, .primary, .left);
    const badges = row(banner, 46 * u, 24 * u);
    ui.widgets.badge(&app.renderer, &app.theme, left(badges, 68 * u, badges.h), @import("identity").version, .attention, u);
    label(app, box(badges.x + 82 * u, badges.y, badges.w - 82 * u, badges.h), modeText(app), font.caption, .secondary, .left);
    _ = card(app, row(area, 120 * u, 64 * u), .{ .icon = "\u{e8f1}", .title = text(lang, .about_project), .subtitle = "Apache License 2.0", .width = 0 });
    dataFolder(app, row(area, 188 * u, 64 * u));
    const update = card(app, row(area, 256 * u, 64 * u), .{ .icon = "\u{e72c}", .title = text(lang, .launcher_updates), .subtitle = text(lang, .update_pending), .width = 156 * u });
    button(app, update, .{ .text = text(lang, .check_updates), .hit = null });
}

fn extent(app: *const App, page: Page, width: f32) f32 {
    const u = app.scale;
    return switch (page) {
        .home => 0,
        .instances => if (app.instances.len > 0 and app.manage.index >= 2) files.extent(app, width) else if (app.instances.len > 0 and app.manage.index == 0) 404 * u + actionRowHeight(width, u) else 126 * u,
        .versions, .accounts => library.extent(app, page, width),
        .logs => debug_page.extent(app, width),
        .settings => 806 * u,
        .about => 320 * u,
    };
}

pub fn paint(app: *App, surface: ui.frame.Surface) void {
    const u = app.scale;
    const r = &app.renderer;
    const now = app.frame_ms;
    const visible = surface.inner.rect;
    if (visible.w <= 0 or visible.h <= 0) return;
    ui.frame.begin(r, &app.theme, surface);
    defer ui.frame.end(r);
    const motion = ui.frame.sample(app.transition, now, app.motion_mode);
    if (motion.phase == .settled) {
        app.transition = null;
        app.transition_from = null;
    }
    if (motion.alpha <= 0.002) return;
    draw.pushAlpha(r, motion.alpha);
    defer draw.popAlpha(r);
    const outgoing = motion.phase == .outgoing;
    const page = if (outgoing) app.transition_from orelse return else app.page;
    app.hit_suppressed = outgoing;
    defer app.hit_suppressed = false;
    var area = layout.column(visible, u);
    area.y += motion.offset * u;
    if (area.w < 280 * u or area.h < 120 * u) return;
    var top = header(app, page, area);
    if (app.notice) |notice| {
        ctl.infoBar(app, row(area, top, 40 * u), notice);
        top += 48 * u;
    }
    const clip = row(area, top, @max(0, area.h - top));
    if (clip.h <= 0) return;
    const height = extent(app, page, area.w);
    const scroll = &app.scrolls[@backingInt(page)];
    scroll.* = ui.frame.scroll(scroll.offset, clip.h / u, height / u);
    var body = row(clip, -scroll.offset * u, @max(clip.h, height));
    {
        app.hit_clip = clip;
        defer app.hit_clip = null;
        draw.pushClip(r, clip);
        defer draw.popClip(r);
        const selector: ?model.Selector = switch (page) {
            .instances => app.manage,
            .versions => app.download,
            else => null,
        };
        if (selector) |sel| {
            const direction: f32 = if (sel.index >= sel.from) 1 else -1;
            body.x += direction * 14 * u * (1 - sel.slide.value(now));
            draw.pushAlpha(r, if (sel.slide.settled(now)) 1 else model.phase(sel.slide.start_ms, now, ui.anim.faster_ms, app.motion_mode));
        }
        defer if (selector != null) draw.popAlpha(r);
        switch (page) {
            .home => launch(app, body),
            .instances => manage(app, body),
            .logs => debug_page.paint(app, body),
            .versions, .accounts => library.paint(app, page, body),
            .settings => settings(app, body),
            .about => about(app, body),
        }
    }
    const track = box(visible.right() - 15 * u, clip.y, 14 * u, clip.h);
    ctl.scrollBar(app, .page, track, scroll.*);
}
