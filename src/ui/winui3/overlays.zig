//! ComboBox, MenuFlyout and modal commands. An overlay owns input until dismissed.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const model = @import("model.zig");
const ctl = @import("components.zig");
const l10n = @import("l10n.zig");
const binding = @import("bindings.zig");
const profiles = @import("profiles.zig");
const catalog = @import("catalog.zig");
const system = @import("win32").system;
const App = model.App;
const Hit = model.Hit;
const Page = model.Page;
const Rect = ui.draw.Rect;
const anim = ui.anim;
const nowMs = binding.nowMs;
const notify = binding.notify;
const report = binding.report;
const text = l10n.text;
const resolutions = [_][2]u16{ .{ 854, 480 }, .{ 1280, 720 }, .{ 1600, 900 }, .{ 1920, 1080 }, .{ 2560, 1440 }, .{ 3840, 2160 } };
const clipboard = @import("clipboard.zig");
const languages = [_]mcl.config.Language{ .system, .zh_cn, .en_us };
const keys = struct {
    const language = [_]l10n.Key{ .lang_system, .lang_zh, .lang_en };
    const theme = [_]l10n.Key{ .theme_system, .theme_light, .theme_dark };
    const behavior = [_]l10n.Key{ .keep_window, .minimize_tray, .hide_window };
    const nav_style = [_]l10n.Key{ .nav_style_left, .nav_style_top };
    const log_level = model.levels;
    const overflow = [_]l10n.Key{ .copy_instance, .btn_set_default, .import_settings, .export_settings, .delete_instance };
    const external = overflow[0..4].* ++ [_]l10n.Key{ .relink_instance, .unlink_instance };
    const option_menu = [_]l10n.Key{ .copy_option, .reset_option };
};

fn overflowKeys(app: *const App) []const l10n.Key {
    const inst = model.selected(app) orelse return &keys.overflow;
    return if (inst.external_path != null) &keys.external else &keys.overflow;
}

pub fn focus(app: *App, field: model.Focus) void {
    const changed = app.focus != field;
    app.focus = field;
    app.caret_on = true;
    app.caret_at_ms = nowMs();
    if (!changed) return;
    app.pending_high_surrogate = null;
    if (model.field(app, field)) |value| app.before_edit.set(value.slice());
    app.focus_tween.set(0);
    if (field != .none) model.transition(app, &app.focus_tween, app.caret_at_ms, 1, anim.fast_ms);
}

pub fn count(app: *const App) usize {
    return switch (app.flyout) {
        .none => 0,
        .nav_more => blk: {
            var n: usize = 0;
            for (app.menu) |item| if (item.role == .primary and item.rect == null) {
                n += 1;
            };
            break :blk n;
        },
        .instance, .target => app.instances.len + 1,
        .account => app.config.auth.offline_usernames.len + 1,
        .java, .instance_java => app.runtimes.len + 1,
        .version => app.version_ids.items.len + 1,
        .overflow => overflowKeys(app).len,
        .resolution => resolutions.len + 2,
        inline else => |key| @field(keys, @tagName(key)).len,
    };
}

fn indexOf(items: []const []const u8, value: []const u8) ?usize {
    for (items, 0..) |item, i| if (std.mem.eql(u8, item, value)) return i;
    return null;
}

fn selectedIndex(app: *const App) ?usize {
    return switch (app.flyout) {
        .nav_style => @backingInt(app.config.settings.nav_style),
        .theme => @backingInt(app.theme.request),
        .language => switch (app.config.properties.language) {
            .system => 0,
            .zh_cn, .zh_tw, .zh_cn_gpt => 1,
            .en_us => 2,
        },
        .account => indexOf(app.config.auth.offline_usernames, app.config.auth.selected_offline_username),
        .instance, .target => if (app.instances.len > 0) app.selected_instance else null,
        .java, .instance_java => blk: {
            const path = if (app.flyout == .java) app.config.jvm.selected else (model.selected(app) orelse return null).java_path;
            if (path.len == 0) break :blk 0;
            for (app.runtimes, 0..) |rt, i| if (std.ascii.eqlIgnoreCase(path, rt.path)) break :blk i + 1;
            break :blk null;
        },
        .version => indexOf(app.version_ids.items, app.version.slice()),
        .log_level => app.log_level,
        .behavior => @backingInt(app.config.settings.after_launch),
        .resolution => blk: {
            const size = (model.selected(app) orelse return null).resolution orelse break :blk 0;
            for (resolutions, 1..) |preset, i| if (std.meta.eql(size, preset)) break :blk i;
            break :blk resolutions.len + 1;
        },
        .none, .nav_more, .overflow, .option_menu => null,
    };
}

fn optionText(app: *App, i: usize) []const u8 {
    return switch (app.flyout) {
        .nav_more => app.menu[ui.navigation.overflowIndex(&app.menu, i) orelse return ""].label,
        .instance, .target => if (i < app.instances.len) app.instances[i].name else text(app.lang, .add_version),
        .account => if (i < app.config.auth.offline_usernames.len) app.config.auth.offline_usernames[i] else text(app.lang, .manage_accounts),
        .version => if (i < app.version_ids.items.len) app.version_ids.items[i] else text(app.lang, .add_version),
        .overflow => text(app.lang, overflowKeys(app)[i]),
        .resolution => blk: {
            if (i == 0) break :blk text(app.lang, .badge_default);
            if (i > resolutions.len) break :blk text(app.lang, .custom_resolution);
            const size = resolutions[i - 1];
            break :blk std.mem.print(&app.java_line_buf, "{d} × {d}", .{ size[0], size[1] }) catch "";
        },
        .java, .instance_java => blk: {
            if (i == 0) break :blk text(app.lang, if (app.flyout == .java) .auto_detect else .follow_global);
            const rt = app.runtimes[i - 1];
            var offset = rt.path.len -| 64;
            while (offset < rt.path.len and rt.path[offset] & 0xc0 == 0x80) offset += 1;
            break :blk std.mem.print(&app.java_line_buf, "Java {d} · {s}{s}", .{ rt.major, if (offset > 0) @as([]const u8, "…") else "", rt.path[offset..] }) catch rt.path;
        },
        .none => "",
        inline else => |key| text(app.lang, @field(keys, @tagName(key))[i]),
    };
}

pub fn openMenu(app: *App, kind: model.Flyout, anchor: Rect) void {
    if (app.modal.kind != .none) return;
    if (kind == .instance_java or kind == .java) binding.ensureRuntimes(app);
    app.flyout = kind;
    app.flyout_anchor = anchor;
    app.flyout_anchor.w = @max(anchor.w, app.scale * switch (kind) {
        .java, .instance_java => @as(f32, 392),
        .overflow => 246,
        .resolution, .option_menu, .account, .target, .instance, .version, .nav_more => 210,
        else => 154,
    });
    app.flyout_cursor = selectedIndex(app) orelse 0;
    app.flyout_first = 0;
    app.flyout_tween.set(0);
    model.transition(app, &app.flyout_tween, nowMs(), 1, anim.fast_ms);
    app.hot = null;
    focus(app, .none);
    ui.feedback.request(&app.sounds, .show);
    app.dirty = true;
}
pub fn closeMenu(app: *App) void {
    if (app.flyout == .none or app.flyout_tween.to == 0) return;
    model.transition(app, &app.flyout_tween, nowMs(), 0, anim.fast_ms);
    app.hot = null;
    ui.feedback.request(&app.sounds, .hide);
    app.dirty = true;
}

pub fn paintMenu(app: *App, bounds: Rect) void {
    if (app.flyout == .none) return;
    const r = &app.renderer;
    const u = app.scale;
    const active = app.flyout_tween.to == 1;
    const reveal = app.flyout_tween.value(app.frame_ms);
    const n = count(app);
    const menu = ui.flyout.arrange(.{ .bounds = bounds, .anchor = app.flyout_anchor, .scale = u, .count = n, .first = app.flyout_first, .reveal = app.flyout_cursor, .progress = if (active) reveal else 1 }) orelse {
        app.flyout = .none;
        return;
    };
    app.flyout_first = menu.first;
    ctl.pushHit(app, bounds, if (active) .dismiss else .pane);
    const alpha = if (active) model.phase(app.flyout_tween.start_ms, app.frame_ms, anim.faster_ms, app.motion_mode) else reveal;
    ui.draw.pushAlpha(r, alpha);
    defer ui.draw.popAlpha(r);
    ui.flyout.paintSurface(r, &app.theme, menu);
    const selected = selectedIndex(app);
    for (menu.first..menu.end) |i| {
        const hit: Hit = .{ .flyout_option = i };
        const icon = switch (app.flyout) {
            .nav_more => app.menu[ui.navigation.overflowIndex(&app.menu, i) orelse continue].icon,
            .instance, .target, .version, .account => if (i + 1 == n) @as([]const u8, "\u{e710}") else "",
            else => "",
        };
        var buf: [512]u8 = undefined;
        const label = ui.widgets.elide(r, optionText(app, i), menu.rect.w - (if (icon.len == 0) 32 * u else 60 * u), 14 * u, .ui, &buf);
        const row = ui.flyout.paintOption(r, &app.theme, menu, i, .{ .label = label, .selected = selected == i, .icon = icon, .hovered = model.sameHit(app.hot, hit), .focused = app.keyboard != null and app.flyout_cursor == i });
        if (active) ctl.pushHit(app, row, hit);
    }
}

pub fn refreshTheme(app: *App) void {
    app.theme.refresh();
    if (!app.follow_accent) app.theme = ui.theme.resolve(app.theme.request, app.theme.mode, ui.tokens.Accent.fromBase(ui.tokens.default_accent));
    system.setDarkTitleBar(app.hwnd, app.theme.isDark());
    app.dirty = true;
}

/// Some options are routes; the window owns navigation history.
pub fn choose(app: *App, i: usize) ?Page {
    if (i >= count(app) or app.flyout_tween.to == 0) return null;
    closeMenu(app);
    switch (app.flyout) {
        .none => {},
        .nav_more => return model.nav_pages[ui.navigation.overflowIndex(&app.menu, i) orelse return null],
        .nav_style => {
            app.config.settings.nav_style = if (i == 0) .left else .top;
            app.flyout = .none;
            binding.saveConfig(app);
        },
        .theme => {
            app.theme.request = std.enums.values(ui.theme.Request)[i];
            refreshTheme(app);
            binding.saveConfig(app);
        },
        .language => {
            app.config.properties.language = languages[i];
            app.lang = resolveLang(languages[i]);
            binding.saveConfig(app);
        },
        .instance, .target => {
            if (i == app.instances.len) return .versions;
            if (app.running and app.page == .home) return null;
            binding.selectInstance(app, i) catch |err| report(app, .save_failed, err);
        },
        .account => {
            if (i == app.config.auth.offline_usernames.len) return .accounts;
            profiles.saveAccount(app.allocator, &app.config, app.config_path, .{ .select = i }) catch |err| {
                report(app, .save_failed, err);
                return null;
            };
        },
        .java => {
            if (i == 0) {
                binding.setConfigString(app, &app.config.jvm.selected, "") catch |err| {
                    report(app, .save_failed, err);
                    return null;
                };
                app.config.jvm.auto = true;
                binding.refreshJava(app) catch |err| report(app, .java_unavailable, err);
                binding.saveConfig(app);
            } else binding.selectRuntime(app, i - 1);
        },
        .instance_java => binding.saveOption(app, .{ .java = if (i == 0) "" else app.runtimes[i - 1].path }) catch |err| report(app, .save_failed, err),
        .overflow => switch (overflowKeys(app)[i]) {
            .copy_instance => if (app.running) notify(app, .processing, .info) else binding.duplicateInstance(app) catch |err| report(app, .save_failed, err),
            .btn_set_default => {
                binding.selectInstance(app, app.selected_instance) catch |err| {
                    report(app, .save_failed, err);
                    return null;
                };
                notify(app, .configured, .success);
            },
            .import_settings => openDialog(app, .import_settings),
            .export_settings => openDialog(app, .export_settings),
            .relink_instance => if (app.running or app.running_install) notify(app, .processing, .info) else @import("external.zig").relink(app),
            .delete_instance, .unlink_instance => if (app.running) notify(app, .processing, .info) else openDialog(app, .delete_instance),
            else => unreachable, // overflowKeys only contains the commands above.
        },
        .option_menu => if (i == 0) openDialog(app, .{ .broadcast = app.option }) else binding.resetOption(app),
        .behavior => {
            app.config.settings.after_launch = @fromBackingInt(@intCast(i));
            binding.saveConfig(app);
        },
        .log_level => {
            app.log_level = @intCast(i);
            app.logger.setMinLevel(std.enums.values(mcl.logging.Level)[i]);
            binding.saveConfig(app);
        },
        .resolution => if (i > resolutions.len) openDialog(app, .custom_resolution) else binding.saveOption(app, .{ .resolution = if (i == 0) null else resolutions[i - 1] }) catch |err| report(app, .save_failed, err),
        .version => {
            if (i == app.version_ids.items.len) return .versions;
            binding.switchVersion(app, i) catch |err| report(app, .save_failed, err);
        },
    }
    return null;
}

pub fn resolveLang(request: mcl.config.Language) l10n.Lang {
    return switch (request) {
        .system => switch (system.userLanguage()) {
            .zh_cn => .zh_cn,
            .en_us => .en_us,
        },
        .zh_cn, .zh_tw, .zh_cn_gpt => .zh_cn,
        .en_us => .en_us,
    };
}
fn readSettings(app: *App) !profiles.Exchange {
    const inst = model.selected(app) orelse return error.NoInstance;
    const input = try clipboard.readText(app.allocator, profiles.exchange_limit, .document);
    defer app.allocator.free(input);
    return profiles.decodeSettings(app.allocator, inst, input);
}

pub fn openDialog(app: *App, kind: model.Dialog) void {
    if (app.modal.kind != .none) return;
    var buf: [32]u8 = undefined;
    const name = switch (kind) {
        .custom_resolution => if ((model.selected(app) orelse return).resolution) |size| std.mem.print(&buf, "{d} x {d}", .{ size[0], size[1] }) catch return else "",
        .import_settings, .export_settings => "",
        .none => return,
        .add_account, .delete_instance, .delete_account, .broadcast => "",
        .rename_account => |i| if (i < app.config.auth.offline_usernames.len) app.config.auth.offline_usernames[i] else return,
        .runtime => |*id| id.slice(),
        .create => |i| if (i < app.version_ids.items.len) app.version_ids.items[i] else return,
        .install => |i| blk: {
            const rows = catalog.rows(&app.catalog, app.filter);
            if (i >= rows.len or catalog.busy(&app.catalog)) return notify(app, .processing, .info);
            break :blk rows[i].id;
        },
    };
    const sharing = kind == .import_settings or kind == .export_settings;
    if (app.running_install and (sharing or kind == .broadcast or kind == .create or kind == .delete_instance or kind == .custom_resolution)) return notify(app, .processing, .info);
    if (sharing and model.selected(app) == null) return;
    const unlinked = kind == .delete_instance and (model.selected(app) orelse return).external_path != null;
    const exchange: profiles.Exchange = if (kind == .import_settings) readSettings(app) catch |err| return report(app, .exchange_invalid, err) else .{};
    if (exchange.len == 0) return notify(app, .exchange_same, .info);
    const n = if (sharing) exchange.len else if (kind == .broadcast) app.instances.len else 0;
    const targets = app.allocator.alloc(bool, n) catch |err| return report(app, .save_failed, err);
    for (targets, 0..) |*picked, i| picked.* = sharing and !profiles.sensitive(exchange.options[i]);
    app.modal = .{ .kind = kind, .previous = app.keyboard, .selected = targets, .unlinked = unlinked, .exchange = exchange };
    app.dialog_name.set(name);
    app.flyout = .none;
    app.hot = null;
    app.pressed = null;
    app.hits.clearRetainingCapacity();
    const edit = kind == .custom_resolution or kind == .create or kind == .add_account or kind == .rename_account or kind == .install;
    app.keyboard = if (edit) .{ .field = .dialog_name } else .dialog_close;
    focus(app, if (edit) .dialog_name else .none);
    model.transition(app, &app.modal.reveal, nowMs(), 1, anim.normal_ms);
    ui.feedback.request(&app.sounds, .show);
    app.dirty = true;
}

pub fn closeDialog(app: *App) void {
    if (app.modal.kind == .none or app.modal.reveal.to == 0) return;
    app.hot = null;
    app.keyboard = null;
    focus(app, .none);
    app.hits.clearRetainingCapacity();
    model.transition(app, &app.modal.reveal, nowMs(), 0, anim.fast_ms);
    ui.feedback.request(&app.sounds, .hide);
    app.dirty = true;
}

pub fn releaseDialog(app: *App) void {
    app.keyboard = app.modal.previous;
    app.allocator.free(app.modal.selected);
    app.modal = .{};
    app.dirty = true;
}

fn saveDialog(app: *App) !void {
    const name = std.mem.trim(u8, app.dialog_name.slice(), " \t");
    const kind = app.modal.kind;
    const edit: profiles.AccountEdit = switch (kind) {
        .none => return,
        .add_account => .{ .add = name },
        .rename_account => |i| .{ .rename = .{ .index = i, .name = name } },
        .delete_account => |i| .{ .remove = i },
        .create => |i| {
            if (i >= app.version_ids.items.len) return error.NoVersion;
            return binding.createInstance(app, name, app.version_ids.items[i]);
        },
        .install => |i| {
            const rows = catalog.rows(&app.catalog, app.filter);
            if (i >= rows.len) return error.NoVersion;
            if (name.len == 0) return error.EmptyName;
            return binding.install(app, rows[i], name);
        },
        .runtime => return binding.startJavaDownload(app, name),
        .custom_resolution => return binding.saveOption(app, .{ .resolution = try profiles.parseResolution(name) }),
        .export_settings => {
            const inst = model.selected(app) orelse return error.NoInstance;
            const json = try profiles.encodeSettings(app.allocator, inst, app.modal.selected);
            defer app.allocator.free(json);
            return clipboard.writeText(app.hwnd, app.allocator, json);
        },
        .import_settings => {
            const inst = model.selected(app) orelse return error.NoInstance;
            const store = app.store orelse return error.NoInstanceStore;
            try profiles.saveSettings(app.allocator, &store, inst, .{ .exchange = &app.modal.exchange, .selected = app.modal.selected });
            for (app.modal.selected, 0..) |picked, i| {
                if (picked and app.modal.exchange.options[i] == .java) app.instance_java_major = null;
            }
            binding.refreshInstanceFields(app);
            return;
        },
        .delete_instance => return binding.deleteInstance(app),
        .broadcast => |option| return binding.broadcast(app, option),
    };
    try profiles.saveAccount(app.allocator, &app.config, app.config_path, edit);
}

pub fn accept(app: *App) ?Page {
    if (app.modal.reveal.to == 0) return null;
    const kind = app.modal.kind;
    if ((kind == .broadcast or kind == .import_settings or kind == .export_settings) and model.selectedCount(&app.modal) == 0) return null;
    if (app.modal.exchange.review and app.modal.exchange.review_lines == 0) return null;
    app.modal.issue = null;
    saveDialog(app) catch |err| {
        report(app, switch (err) {
            error.EmptyName, error.EmptyUsername => .invalid_name,
            error.DuplicateUsername => .duplicate_name,
            error.InvalidResolution => .invalid_resolution,
            error.ConfirmationRequired => {
                app.modal.exchange.review = true;
                app.modal.first = 0;
                app.hits.clearRetainingCapacity();
                app.keyboard = .dialog_close;
                app.dirty = true;
                return null;
            },
            error.Busy => .processing,
            error.NoVersion => .need_version,
            else => if (kind == .export_settings) .copy_failed else if (kind == .runtime) .java_unavailable else if (kind == .broadcast) .partial_save else .save_failed,
        }, err);
        return null;
    };
    closeDialog(app);
    if (kind == .broadcast or kind == .import_settings) notify(app, .applied, .success);
    if (kind == .export_settings) notify(app, .copied, .success);
    if (kind == .create) return .instances;
    return null;
}

pub fn selectTargets(app: *App, filter: model.Filter) void {
    const instance = model.selected(app) orelse return;
    if (app.modal.kind != .broadcast or app.modal.selected.len != app.instances.len) return;
    app.modal.issue = null;
    const clear = app.modal.filter == filter;
    app.modal.filter = if (clear) null else filter;
    for (app.instances, app.modal.selected, 0..) |target, *picked, i| {
        picked.* = !clear and i != app.selected_instance and (filter == .all or std.mem.eql(u8, instance.version_id, target.version_id));
    }
}
