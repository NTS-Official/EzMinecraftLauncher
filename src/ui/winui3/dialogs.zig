//! Window-modal surfaces. The shell owns opening, closing and all actions.
const std = @import("std");
const ui = @import("fluent");
const model = @import("model.zig");
const layout = @import("layout.zig");
const ctl = @import("components.zig");
const l10n = @import("l10n.zig");
const catalog = @import("catalog.zig");
const draw = ui.draw;
const widgets = ui.widgets;
const ty = ui.tokens.typography;
const Rect = draw.Rect;
const App = model.App;

const control_height = ui.tokens.sizes.control_height;
const message_height = 2 * ty.caption.line_height;
const target_pitch = 34;
const chip_height = 28;
const opening_scale: f32 = 1.05;

const Content = struct {
    title: l10n.Key,
    action: l10n.Key,
    placeholder: ?l10n.Key = null,
    caption: ?l10n.Key = null,
    subject: ?[]const u8 = null,
    warning: ?l10n.Key = null,
    available: bool = true,
};

const View = union(enum) {
    content: Content,
    broadcast: model.Option,
};

const Panel = struct {
    surface: Rect,
    title: Rect,
    body: Rect,
    issue: Rect,
    actions: Rect,
    gap: f32,
    scale: f32,
};

/// Paints the modal on the full physical client area. The scrim blocks pointer
/// input until the shell releases the modal, including during its close fade.
pub fn paint(app: *App, bounds: Rect) void {
    if (app.modal.kind == .none) return;
    const previous_clip = app.hit_clip;
    defer app.hit_clip = previous_clip;
    app.hit_clip = bounds;
    // This no-op hit sits below the controls and also masks the draggable title bar.
    ctl.pushHit(app, bounds, .pane);

    const view: View = switch (app.modal.kind) {
        .none => return,
        .add_account => .{ .content = .{ .title = .add_offline, .action = .confirm, .placeholder = .placeholder_username } },
        .rename_account => |index| .{ .content = .{
            .title = .rename,
            .action = .rename,
            .placeholder = .placeholder_username,
            .available = index < app.config.auth.offline_usernames.len,
        } },
        .delete_account, .delete_instance => .{ .content = deleteContent(app) },
        .create => |index| .{ .content = versionContent(.new_instance, .new_instance, if (index < app.version_ids.items.len) app.version_ids.items[index] else null) },
        .install => |index| blk: {
            const remote = catalog.rows(&app.catalog, app.filter);
            break :blk .{ .content = versionContent(.add_version, .download, if (index < remote.len) remote[index].id else null) };
        },
        .runtime => |*id| .{ .content = .{
            .title = .btn_download_java,
            .action = .download,
            .caption = .core_version,
            .subject = id.slice(),
            .available = app.java_worker == null,
        } },
        .broadcast => |option| .{ .broadcast = option },
    };
    const reveal = std.math.clamp(app.modal.reveal.value(app.frame_ms), 0, 1);
    if (reveal <= 0 or bounds.w <= 0 or bounds.h <= 0 or app.scale <= 0) return;

    const r = &app.renderer;
    const dim: f32 = if (app.theme.mode == .dark) 0.58 else 0.36;
    draw.fillRect(r, bounds, draw.Color.hex(0).withAlpha(dim * reveal));
    const count = app.instances.len - @intFromBool(app.selected_instance < app.instances.len);
    const panel = arrangePanel(bounds, app.scale, view, count, app.modal.issue, dialogScale(app.modal.reveal, reveal)) orelse {
        app.modal.visible = 0;
        return;
    };
    const base_scale = app.scale;
    app.scale = panel.scale;
    defer app.scale = base_scale;
    const previous_suppressed = app.hit_suppressed;
    app.hit_clip = draw.intersection(bounds, panel.surface);
    app.hit_suppressed = previous_suppressed or app.modal.reveal.to <= 0;
    defer app.hit_suppressed = previous_suppressed;

    draw.pushClip(r, bounds);
    defer draw.popClip(r);
    draw.pushAlpha(r, reveal);
    defer draw.popAlpha(r);
    ui.flyout.paintSurface(r, &app.theme, .{ .rect = panel.surface, .scale = app.scale, .first = 0, .end = 0 });
    draw.pushClip(r, panel.surface);
    defer draw.popClip(r);
    widgets.divider(r, &app.theme, layout.box(panel.actions.x, panel.actions.y - panel.gap, panel.actions.w, 1), app.scale);
    switch (view) {
        .content => |content| paintContent(app, panel, content),
        .broadcast => |option| paintBroadcast(app, panel, .{ .option = option, .count = count }),
    }
    if (app.modal.issue) |issue| {
        paintMessage(app, panel.issue, l10n.text(app.lang, issue), if (issue == .copied) .accent else .critical);
    }
}

fn deleteContent(app: *App) Content {
    const closing = app.modal.reveal.to <= 0;
    const deleting_instance = app.modal.kind == .delete_instance;
    const live_name: ?[]const u8 = if (closing) null else switch (app.modal.kind) {
        .delete_instance => if (model.selected(app)) |instance| instance.name else null,
        .delete_account => |index| if (index < app.config.auth.offline_usernames.len) app.config.auth.offline_usernames[index] else null,
        else => null,
    };
    // The shell clears dialog_name on open and never edits it for a deletion.
    // Keep a copy there because saving can remove the row before the fade starts.
    if (app.dialog_name.slice().len == 0) {
        if (live_name) |name| app.dialog_name.set(name);
    }
    const saved_name = app.dialog_name.slice();
    const title: l10n.Key = if (deleting_instance) .delete_instance else .delete_account;
    return .{
        .title = title,
        .action = title,
        .subject = if (saved_name.len != 0) saved_name else live_name,
        .warning = if (deleting_instance) .remove_instance_note else null,
        .available = if (closing) saved_name.len != 0 else live_name != null,
    };
}

fn versionContent(title: l10n.Key, action: l10n.Key, version: ?[]const u8) Content {
    return .{
        .title = title,
        .action = action,
        .subject = version,
        .caption = .core_version,
        .placeholder = .placeholder_instance_name,
        .warning = if (version == null) .version_empty else null,
        .available = version != null,
    };
}

fn dialogScale(reveal: ui.anim.Tween, opacity: f32) f32 {
    // If dismissed mid-open, hold the size reached at the start of the fade.
    const progress = if (reveal.to <= 0) reveal.from else opacity;
    return ui.anim.lerp(opening_scale, 1, std.math.clamp(progress, 0, 1));
}

fn arrangePanel(bounds: Rect, u: f32, view: View, target_count: usize, issue: ?l10n.Key, zoom: f32) ?Panel {
    const compact = bounds.w < 480 * u or bounds.h < 420 * u;
    const margin = (if (compact) @as(f32, 12) else 24) * u;
    const pad = (if (compact) @as(f32, 16) else 24) * u;
    const gap = (if (compact) @as(f32, 6) else 8) * u;
    const control = control_height * u;
    const is_broadcast = view == .broadcast;
    const width = @min(bounds.w - 2 * margin, (if (is_broadcast) @as(f32, 560) else 440) * u);
    if (width <= 2 * pad or bounds.h <= 2 * margin) return null;

    const actions = if (width - 2 * pad < 280 * u) 2 * control + gap else control;
    const issue_h = if (issue != null) message_height * u else 0;
    const body_h = switch (view) {
        .content => |form| (if (form.subject != null) ty.body.line_height * u + gap else 0) +
            (if (form.placeholder != null) control + gap else 0) +
            (if (form.warning != null) message_height * u else 0),
        .broadcast => ty.body.line_height * u + gap + chip_height * u + gap +
            (if (target_count == 0) message_height * u else @as(f32, @floatFromInt(@min(target_count, 7))) * target_pitch * u),
    };
    const fixed = 2 * pad + 4 * gap + control + actions + issue_h;
    const height = @min(bounds.h - 2 * margin, fixed + body_h);
    // Keep the same zoom on both axes; only cap it if the panel would cross a client edge.
    const size = @min(zoom, bounds.w / width, bounds.h / height);
    const surface = layout.center(bounds, @min(bounds.w, width * size), @min(bounds.h, height * size));
    const inner = surface.inset(pad * size);
    const action_y = inner.bottom() - actions * size;
    const issue_y = action_y - (2 * gap + issue_h) * size;
    const body_y = inner.y + (control + gap) * size;
    if (issue_y < body_y) return null;
    return .{
        .surface = surface,
        .title = layout.row(inner, 0, control * size),
        .body = layout.box(inner.x, body_y, inner.w, issue_y - body_y),
        .issue = layout.box(inner.x, issue_y, inner.w, issue_h * size),
        .actions = layout.box(inner.x, action_y, inner.w, actions * size),
        .gap = gap * size,
        .scale = u * size,
    };
}

fn paintContent(app: *App, panel: Panel, content: Content) void {
    const u = app.scale;
    const area = panel.body;
    ctl.label(app, panel.title, l10n.text(app.lang, content.title), ty.subtitle, .primary, .left);
    var y: f32 = 0;
    if (content.subject) |subject| {
        const line = layout.row(area, y, ty.body.line_height * u);
        if (content.caption) |key| {
            paintPair(app, line, l10n.text(app.lang, key), subject);
        } else {
            ctl.label(app, line, subject, ty.body_strong, .primary, .left);
        }
        y += line.h + panel.gap;
    }
    if (content.placeholder) |placeholder| {
        const field = layout.row(area, y, control_height * u);
        ctl.input(app, field, .dialog_name, l10n.text(app.lang, placeholder));
        y += field.h + panel.gap;
    }
    if (content.warning) |warning| paintMessage(app, layout.row(area, y, message_height * u), l10n.text(app.lang, warning), .critical);
    paintActions(app, panel, .{
        .{ .text = l10n.text(app.lang, .btn_cancel), .hit = .dialog_close },
        .{
            .text = l10n.text(app.lang, content.action),
            .style = if (content.action == .delete_instance or content.action == .delete_account) .standard else .accent,
            .hit = if (content.available) .dialog_accept else null,
        },
    });
}

const Broadcast = struct { option: model.Option, count: usize };

fn paintBroadcast(app: *App, panel: Panel, view: Broadcast) void {
    const u = app.scale;
    const close = layout.right(panel.title, panel.title.h, panel.title.h);
    ctl.label(app, layout.box(panel.title.x, panel.title.y, close.x - panel.title.x - panel.gap, panel.title.h), l10n.text(app.lang, .share_option), ty.subtitle, .primary, .left);
    ctl.button(app, close, .{ .icon = "\u{e711}", .style = .subtle, .hit = .dialog_close });

    const source = model.selected(app);
    const summary = layout.row(panel.body, 0, ty.body.line_height * u);
    var value_buf: [64]u8 = undefined;
    const value = if (source) |instance| model.optionValue(app, instance, view.option, &value_buf) else "";
    paintPair(app, summary, l10n.text(app.lang, model.optionName(view.option)), value);

    const chips = layout.row(panel.body, summary.h + panel.gap, chip_height * u);
    const filters = [_]struct { filter: model.Filter, key: l10n.Key }{
        .{ .filter = .all, .key = .all_targets },
        .{ .filter = .version, .key = .same_version },
        .{ .filter = .loader, .key = .same_loader },
    };
    const chip_width = @max(0, (chips.w - 2 * panel.gap) / filters.len);
    for (filters, 0..) |filter, i| {
        const x = chips.x + @as(f32, @floatFromInt(i)) * (chip_width + panel.gap);
        ctl.chip(app, layout.box(x, chips.y, chip_width, chips.h), l10n.text(app.lang, filter.key), app.modal.filter == filter.filter, .{ .filter = filter.filter });
    }

    const list_y = chips.bottom() + panel.gap;
    const list = layout.box(panel.body.x, list_y, panel.body.w, panel.body.bottom() - list_y);
    paintTargets(app, list, view);

    const valid_selection = app.modal.selected.len == app.instances.len;
    const count = if (valid_selection) model.selectedCount(&app.modal) - @intFromBool(source != null and app.modal.selected[app.selected_instance]) else 0;
    var count_buf: [24]u8 = undefined;
    const number = std.mem.print(&count_buf, "{d}", .{count}) catch return;
    var text_buf: [256]u8 = undefined;
    const apply = l10n.substitute(&text_buf, l10n.text(app.lang, .apply_count), &.{number});
    paintActions(app, panel, .{
        .{ .text = l10n.text(app.lang, .copy_clipboard), .hit = if (source != null) .dialog_copy else null },
        .{ .text = apply, .style = .accent, .hit = if (source != null and count > 0) .dialog_accept else null },
    });
}

const TargetRows = struct { first: usize, visible: usize };

fn targetRows(height: f32, pitch: f32, total: usize, first: usize) TargetRows {
    const visible = @min(total, @as(usize, @intFromFloat(height / pitch)));
    return .{ .visible = visible, .first = if (visible == 0) 0 else @min(first, total - visible) };
}

fn targetIndex(row: usize, source_index: usize) usize {
    return row + @intFromBool(row >= source_index);
}

fn paintTargets(app: *App, area: Rect, view: Broadcast) void {
    const u = app.scale;
    const pitch = target_pitch * u;
    const rows = targetRows(area.h, pitch, view.count, app.modal.first);
    app.modal.first = rows.first;
    app.modal.visible = rows.visible;
    if (view.count == 0) {
        paintMessage(app, layout.row(area, 0, @min(area.h, message_height * u)), l10n.text(app.lang, if (model.selected(app) != null) .no_targets else .no_instances), .secondary);
        return;
    }
    if (rows.visible == 0) return;

    const track = layout.row(area, 0, @as(f32, @floatFromInt(rows.visible)) * pitch);
    const bar = ui.frame.scrollBar(track, ui.frame.rows(rows.first, rows.visible, view.count), .{ .scale = u });
    const width = area.w - if (bar) |value| value.zone.w else @as(f32, 0);
    const r = &app.renderer;
    const p = &app.theme.palette;
    for (0..rows.visible) |row| {
        const index = targetIndex(rows.first + row, app.selected_instance);
        const instance = &app.instances[index];
        const rect = layout.box(area.x, area.y + @as(f32, @floatFromInt(row)) * pitch, width, pitch - 2 * u);
        const hit: model.Hit = .{ .target_check = index };
        const enabled = app.modal.selected.len == app.instances.len;
        const checked = enabled and app.modal.selected[index];
        const hovered = enabled and model.sameHit(app.hot, hit);
        const pressed = enabled and model.sameHit(app.pressed, hit);
        const fill = if (pressed) p.subtle_pressed else if (hovered) p.subtle_hover else if (checked) p.subtle_selected else p.control_fill;
        draw.fillRound(r, rect, ui.tokens.radii.control * u, ui.theme.color(fill));
        const inner = layout.box(rect.x + 8 * u, rect.y, rect.w - 16 * u, rect.h);
        widgets.checkbox(r, &app.theme, layout.left(inner, 20 * u, inner.h), checked, .{ .hovered = hovered, .pressed = pressed, .disabled = !enabled }, u);
        const value_rect = layout.right(inner, @min(122 * u, inner.w * 0.36), inner.h);
        const name = layout.box(inner.x + 28 * u, inner.y, value_rect.x - inner.x - 34 * u, inner.h);
        var value_buf: [64]u8 = undefined;
        const value = model.optionValue(app, instance, view.option, &value_buf);
        ctl.label(app, name, instance.name, ty.body, .primary, .left);
        ctl.label(app, value_rect, value, ty.caption, .secondary, .right);
        if (enabled) ctl.pushHit(app, rect, hit);
    }
    if (bar) |value| widgets.scrollbar(r, &app.theme, value);
}

fn paintPair(app: *App, line: Rect, caption: []const u8, value: []const u8) void {
    const caption_w = @min(line.w * 0.47, 172 * app.scale);
    ctl.label(app, layout.left(line, caption_w, line.h), caption, ty.caption, .secondary, .left);
    ctl.label(app, layout.right(line, @max(0, line.w - caption_w - 8 * app.scale), line.h), value, ty.body, .primary, .left);
}

fn paintActions(app: *App, panel: Panel, buttons: [2]ctl.Button) void {
    const area = panel.actions;
    const height = control_height * app.scale;
    if (area.h > height * 1.5) {
        ctl.button(app, layout.row(area, 0, height), buttons[0]);
        ctl.button(app, layout.row(area, height + panel.gap, height), buttons[1]);
        return;
    }
    const width = (area.w - panel.gap) / 2;
    ctl.button(app, layout.left(area, width, height), buttons[0]);
    ctl.button(app, layout.right(area, width, height), buttons[1]);
}

fn paintMessage(app: *App, area: Rect, message: []const u8, tone: ctl.Tone) void {
    const line_h = ty.caption.line_height * app.scale;
    if (area.w <= 0 or area.h < line_h) return;
    var buffer: [512]u8 = undefined;
    const fit = widgets.elide(&app.renderer, message, area.w, ty.caption.size * app.scale, .ui, &buffer);
    const first = layout.row(area, 0, line_h);
    const prefix = fit.len -| "…".len;
    if (fit.ptr == message.ptr or prefix == 0 or area.h < 2 * line_h) {
        ctl.label(app, first, message, ty.caption, tone, .left);
        return;
    }
    // Prefer a word boundary for English; CJK can break at the UTF-8 boundary
    // returned by elide even when there are no spaces in the translated text.
    const split = std.mem.findScalarLast(u8, message[0..prefix], ' ') orelse prefix;
    if (split == 0) {
        ctl.label(app, first, message, ty.caption, tone, .left);
        return;
    }
    ctl.label(app, first, message[0..split], ty.caption, tone, .left);
    ctl.label(app, layout.row(area, line_h, line_h), std.mem.trimStart(u8, message[split..], " "), ty.caption, tone, .left);
}

test "a compact broadcast can show targets and both actions with a warning" {
    for ([_]f32{ 1, 1.25, 1.5 }) |u| {
        const bounds = layout.box(13, 29, 400 * u, 360 * u);
        for ([_]f32{ opening_scale, 1.025, 1 }) |zoom| {
            const panel = arrangePanel(bounds, u, .{ .broadcast = .memory }, 12, .partial_save, zoom) orelse return error.DialogDoesNotFit;
            try std.testing.expect(panel.surface.x >= bounds.x and panel.surface.right() <= bounds.right());
            try std.testing.expect(panel.surface.y >= bounds.y and panel.surface.bottom() <= bounds.bottom());
            try std.testing.expect(panel.issue.bottom() < panel.actions.y and panel.actions.bottom() <= panel.surface.bottom());
            try std.testing.expect(panel.body.h > (ty.body.line_height + chip_height + target_pitch) * panel.scale + 2 * panel.gap);
        }
    }
}

test "dialog opens at 105 percent and holds its size throughout a close" {
    var tween: ui.anim.Tween = .{};
    tween.begin(0, 0, 1, 250, .linear);
    try std.testing.expectEqual(@as(f32, 1.05), dialogScale(tween, tween.value(0)));
    try std.testing.expectEqual(@as(f32, 1), dialogScale(tween, tween.value(250)));

    tween.begin(250, 1, 0, 167, .linear);
    try std.testing.expectEqual(@as(f32, 1), dialogScale(tween, tween.value(300)));

    tween.begin(0, 0, 1, 250, .linear);
    const interrupted = tween.value(100);
    const interrupted_size = dialogScale(tween, interrupted);
    tween.begin(100, interrupted, 0, 167, .linear);
    try std.testing.expectEqual(interrupted_size, dialogScale(tween, tween.value(100)));
    try std.testing.expectEqual(interrupted_size, dialogScale(tween, tween.value(200)));
}

test "target rows skip the source without changing the instance indices" {
    const rows = targetRows(102, 34, 6, 99);
    try std.testing.expectEqual(TargetRows{ .first = 3, .visible = 3 }, rows);
    try std.testing.expectEqual(@as(usize, 2), targetIndex(2, 3));
    try std.testing.expectEqual(@as(usize, 4), targetIndex(rows.first, 3));
    try std.testing.expectEqual(@as(usize, 6), targetIndex(rows.first + rows.visible - 1, 3));
}

test "deleting an account keeps the original confirmation name during the fade" {
    var app: App = undefined;
    app.config = .{ .auth = .{ .offline_usernames = &.{ "Alex", "Steve" } } };
    app.dialog_name = .{};
    app.modal = .{ .kind = .{ .delete_account = 0 } };
    app.modal.reveal.set(1);
    try std.testing.expectEqualStrings("Alex", deleteContent(&app).subject orelse return error.MissingSubject);

    app.config.auth.offline_usernames = &.{"Steve"};
    app.modal.reveal.begin(0, 1, 0, 167, .linear);
    try std.testing.expectEqualStrings("Alex", deleteContent(&app).subject orelse return error.MissingSubject);
}

test "broadcast registers visible targets and keeps just the scrim hit on close" {
    const bounds = layout.box(0, 0, 400, 360);
    const gpa = std.testing.allocator;
    const surface = try ui.render_test.initSurface(400, 360);
    defer ui.render_test.deinitSurface(surface);
    const mcl = @import("emcl");
    var instances: [10]mcl.instances.Instance = @splat(.{ .id = "id", .name = "实例 Test", .version_id = "26.3" });
    var picked: [instances.len]bool = @splat(true);
    var app: App = .{
        .allocator = gpa,
        .dirs = undefined, // Dialog painting has no filesystem input.
        .config = .{},
        .logger = .{ .allocator = gpa, .dir = "", .path = "" },
        .theme = ui.theme.resolve(.dark, .dark, ui.tokens.Accent.fromBase(ui.tokens.default_accent)),
        .version = .{},
        .game_root = .{},
        .memory = .{},
        .instance_name = .{},
        .instance_jvm = .{},
        .jvm_args = .{},
        .instances = &instances,
        .selected_instance = 2,
        .renderer = try draw.initOffscreen(surface.device, surface.context, surface.image, bounds),
        .modal = .{ .kind = .{ .broadcast = .memory }, .selected = &picked, .first = 1, .issue = .partial_save },
    };
    defer draw.deinit(&app.renderer);
    defer app.hits.deinit(gpa);
    app.modal.reveal.set(1);
    for ([_]l10n.Lang{ .zh_cn, .en_us }) |lang| {
        app.lang = lang;
        app.hits.clearRetainingCapacity();
        try draw.begin(&app.renderer, draw.Color.hex(0x202020));
        paint(&app, bounds);
        try draw.end(&app.renderer);
        var targets: usize = 0;
        var filters: usize = 0;
        var actions: usize = 0;
        for (app.hits.items) |item| switch (item.hit) {
            .target_check => |index| {
                try std.testing.expectEqual(targetIndex(app.modal.first + targets, app.selected_instance), index);
                try std.testing.expect(index != app.selected_instance);
                targets += 1;
            },
            .filter => filters += 1,
            .dialog_close, .dialog_copy, .dialog_accept => actions += 1,
            .pane => {},
            else => return error.UnexpectedModalHit,
        };
        try std.testing.expect(targets > 0 and targets < instances.len - 1);
        try std.testing.expectEqual(app.modal.visible, targets);
        try std.testing.expectEqual(@as(usize, 3), filters);
        try std.testing.expectEqual(@as(usize, 3), actions);
    }
    app.modal.reveal.begin(app.frame_ms, 1, 0, 167, .linear);
    app.hits.clearRetainingCapacity();
    try draw.begin(&app.renderer, draw.Color.hex(0x202020));
    paint(&app, bounds);
    try draw.end(&app.renderer);
    try std.testing.expectEqual(@as(usize, 1), app.hits.items.len);
    try std.testing.expectEqual(@as(?model.Hit, .pane), ui.input.hitTest(model.Hit, app.hits.items, .{ .x = 1, .y = 1 }));
}
