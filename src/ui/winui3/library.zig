//! Scrollable content of Downloads and Accounts. The shell owns the viewport,
//! SelectorBar, page header and action dispatch.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const model = @import("model.zig");
const ctl = @import("components.zig");
const layout = @import("layout.zig");
const catalog = @import("catalog.zig");
const l10n = @import("l10n.zig");
const draw = ui.draw;
const Rect = draw.Rect;

const row_height: f32 = 56;
const row_pitch: f32 = 62;
const empty_height: f32 = 144;
const filter_height: f32 = 42;
const activity_height: f32 = 76;

const download_icon = "\u{e896}";
const folder_icon = "\u{e8b7}";
const account_icon = "\u{e77b}";
const refresh_icon = "\u{e72c}";
const cancel_icon = "\u{e711}";

const Card = struct { icon: []const u8, title: []const u8, subtitle: []const u8 = "" };
const Action = struct { button: ctl.Button, width: f32 };

/// The scroll extent is in physical pixels. Narrow rows switch to icons while
/// keeping their height, so changing width does not move the scroll position.
pub fn extent(app: *const model.App, page: model.Page, width: f32) f32 {
    if (width <= 0) return 0;
    const install = if (app.running_install) activity_height else 0;
    const height = switch (page) {
        .versions => install + switch (app.download.index) {
            0 => blk: {
                const count = catalog.rows(&app.catalog, app.filter).len;
                const loading = catalog.busy(&app.catalog);
                const status = if (loading) activity_height else 0;
                break :blk filter_height + status + if (loading and count == 0) 0 else listHeight(count);
            },
            1 => listHeight(app.version_ids.items.len),
            else => 0,
        },
        .accounts => listHeight(app.config.auth.offline_usernames.len),
        else => 0,
    };
    return height * app.scale;
}

fn listHeight(count: usize) f32 {
    if (count == 0) return empty_height;
    return @as(f32, @floatFromInt(count - 1)) * row_pitch + row_height;
}

/// Keep Cancel above both lists, including when a job starts far down the page.
pub fn paint(app: *model.App, page: model.Page, area: Rect) void {
    if (page != .versions and page != .accounts) return;
    const viewport = app.hit_clip orelse return;
    if (!intersects(viewport, area)) return;
    draw.pushClip(&app.renderer, viewport);
    defer draw.popClip(&app.renderer);

    if (page == .accounts) return paintAccounts(app, area);
    if (!app.running_install) return paintDownload(app, area);

    const height = activity_height * app.scale;
    const status = layout.box(area.x, @max(area.y, viewport.y), area.w, height);
    paintInstall(app, status);
    const top = status.bottom();
    if (top >= viewport.bottom()) return;
    const clip = layout.box(viewport.x, top, viewport.w, viewport.bottom() - top);
    // Scrolled buttons behind the status card must also stop receiving input.
    app.hit_clip = clip;
    defer app.hit_clip = viewport;
    draw.pushClip(&app.renderer, clip);
    defer draw.popClip(&app.renderer);
    paintDownload(app, layout.row(area, height, area.h - height));
}

fn paintDownload(app: *model.App, area: Rect) void {
    switch (app.download.index) {
        0 => paintRemote(app, area),
        1 => paintLocal(app, area),
        else => {},
    }
}

fn intersects(a: Rect, b: Rect) bool {
    const clip = draw.intersection(a, b);
    return clip.w > 0 and clip.h > 0;
}

fn visibleCards(app: *const model.App, area: Rect, count: usize) layout.Visible {
    return layout.visibleRows(app.hit_clip.?, area.y, row_pitch * app.scale, count);
}

fn cardRect(area: Rect, u: f32, index: usize) Rect {
    return layout.row(area, @as(f32, @floatFromInt(index)) * row_pitch * u, row_height * u);
}

fn paintCard(app: *model.App, rect: Rect, card: Card, actions: []const Action) void {
    const u = app.scale;
    const gap = 6 * u;
    var wanted = if (actions.len == 0) 0 else @as(f32, @floatFromInt(actions.len - 1)) * gap;
    for (actions) |action| wanted += action.width * u;
    const right = ctl.card(app, rect, .{
        .icon = card.icon,
        .title = card.title,
        .subtitle = card.subtitle,
        .width = @min(wanted, @max(0, rect.w - 76 * u)),
    });
    if (wanted <= 0 or right.w <= 0) return;
    const squeeze = @min(1, right.w / wanted);
    var x = right.x;
    for (actions) |action| {
        const w = action.width * u * squeeze;
        ctl.button(app, layout.box(x, right.y, w, right.h), action.button);
        x += w + gap * squeeze;
    }
}

fn paintRemote(app: *model.App, area: Rect) void {
    const u = app.scale;
    const viewport = app.hit_clip orelse return;
    // Leave room for at least one full row. On shorter viewports the chips scroll too.
    const pinned = viewport.h >= (filter_height + row_height) * u;
    const filter = layout.row(area, if (pinned) viewport.y - area.y else 0, 32 * u);
    const filter_visible = intersects(viewport, filter);
    const gap = 8 * u;
    const w = @min(116 * u, @max(0, (filter.w - gap) * 0.5));
    const kinds = [_]mcl.version_manifest.Kind{ .release, .snapshot };
    const keys = [_]l10n.Key{ .release, .snapshot };
    var kind_label: []const u8 = "";
    for (kinds, keys, 0..) |kind, key, i| {
        const label = l10n.text(app.lang, key);
        const selected = app.filter == kind;
        if (selected) kind_label = label;
        if (!filter_visible) continue;
        const x = filter.x + @as(f32, @floatFromInt(i)) * (w + gap);
        const count = catalog.rows(&app.catalog, kind).len;
        var buf: [96]u8 = undefined;
        const caption = if (count == 0) label else std.mem.print(&buf, "{s} ({d})", .{ label, count }) catch label;
        ctl.chip(app, layout.box(x, filter.y, w, filter.h), caption, selected, .{ .category = kind });
    }

    const inset = if (pinned) filter_height * u else 0;
    const clip = layout.row(viewport, inset, viewport.h - inset);
    app.hit_clip = clip;
    defer app.hit_clip = viewport;
    draw.pushClip(&app.renderer, clip);
    defer draw.popClip(&app.renderer);

    const loading = catalog.busy(&app.catalog);
    const entries = catalog.rows(&app.catalog, app.filter);
    var offset = filter_height * u;
    if (loading) {
        const status = layout.row(area, offset, activity_height * u);
        if (intersects(clip, status)) {
            paintCard(app, layout.row(status, 0, row_height * u), .{
                .icon = refresh_icon,
                .title = l10n.text(app.lang, .remote_fetching),
            }, &.{});
            paintActivityBar(app, status, std.math.nan(f32));
        }
        offset += activity_height * u;
    }
    const list = layout.row(area, offset, area.h - offset);
    if (entries.len == 0) {
        if (!loading) ctl.empty(app, list, download_icon, l10n.text(app.lang, if (app.manifest_requested) .version_empty else .remote_idle), null);
        return;
    }

    const visible = visibleCards(app, list, entries.len);
    const compact = area.w < 350 * u;
    const latest = catalog.latestRelease(&app.catalog);
    for (entries[visible.first..visible.end], visible.first..) |entry, i| {
        const installed = for (app.version_ids.items) |id| {
            if (std.mem.eql(u8, id, entry.id)) break true;
        } else false;
        const newest = if (latest) |release| std.mem.eql(u8, release.id, entry.id) else false;
        const status = if (installed) l10n.text(app.lang, .local_cores) else kind_label;
        var subtitle_buf: [256]u8 = undefined;
        const subtitle = std.mem.print(&subtitle_buf, "{s}{s}{s}{s}", .{
            if (newest) "★ · " else "",
            status,
            if (entry.release_time.len != 0) " · " else "",
            entry.release_time,
        }) catch status;
        paintCard(app, cardRect(list, u, i), .{ .icon = if (installed) "\u{e73e}" else download_icon, .title = entry.id, .subtitle = subtitle }, &.{.{
            .width = if (compact) 34 else 120,
            .button = .{
                .icon = download_icon,
                .text = if (compact) "" else l10n.text(app.lang, .download),
                .hit = if (loading or app.running or app.running_install) null else .{ .install = i },
            },
        }});
    }
}

fn paintLocal(app: *model.App, area: Rect) void {
    const u = app.scale;
    const versions = app.version_ids.items;
    const busy = app.running or app.running_install;
    if (versions.len == 0) {
        const empty_key: l10n.Key = if (app.latest_requested) .remote_fetching else .versions_empty;
        return ctl.empty(app, area, folder_icon, l10n.text(app.lang, empty_key), .{
            .text = l10n.text(app.lang, .btn_download_latest),
            .icon = if (area.w >= 224 * u) download_icon else "",
            .style = .accent,
            .hit = if (busy or app.latest_requested) null else .latest,
        });
    }
    const visible = visibleCards(app, area, versions.len);
    const wide = area.w >= 720 * u;
    const play: struct { width: f32, text: []const u8 } = if (area.w >= 440 * u)
        .{ .width = 136, .text = l10n.text(app.lang, .btn_launch) }
    else if (area.w >= 370 * u)
        .{ .width = 78, .text = l10n.text(app.lang, .nav_play) }
    else
        .{ .width = 34, .text = "" };
    for (versions[visible.first..visible.end], visible.first..) |id, i| {
        const kind: l10n.Key = if (mcl.version_manifest.isVanillaRelease(id)) .release else .snapshot;
        paintCard(app, cardRect(area, u, i), .{
            .icon = folder_icon,
            .title = id,
            .subtitle = l10n.text(app.lang, kind),
        }, &.{
            .{ .width = if (wide) 128 else 34, .button = .{
                .icon = folder_icon,
                .text = if (wide) l10n.text(app.lang, .btn_open_dir) else "",
                .style = .subtle,
                .hit = .{ .version_folder = i },
            } },
            .{ .width = if (wide) 92 else 34, .button = .{
                .icon = "\u{e90f}",
                .text = if (wide) l10n.text(app.lang, .repair) else "",
                .style = .subtle,
                .hit = if (busy) null else .{ .version_verify = i },
            } },
            .{ .width = if (wide) 136 else 34, .button = .{
                .icon = "\u{e710}",
                .text = if (wide) l10n.text(app.lang, .new_from_core) else "",
                .style = .subtle,
                .hit = if (busy) null else .{ .version_new_instance = i },
            } },
            .{ .width = play.width, .button = .{
                .icon = "\u{e768}",
                .text = play.text,
                .style = .accent,
                .hit = if (busy) null else .{ .version_launch = i },
            } },
        });
    }
}

fn paintAccounts(app: *model.App, area: Rect) void {
    const u = app.scale;
    const names = app.config.auth.offline_usernames;
    if (names.len == 0) return ctl.empty(app, area, account_icon, l10n.text(app.lang, .no_accounts), null);
    const visible = visibleCards(app, area, names.len);
    const compact = area.w < 426 * u;
    for (names[visible.first..visible.end], visible.first..) |name, i| {
        const selected = std.mem.eql(u8, name, app.config.auth.selected_offline_username);
        paintCard(app, cardRect(area, u, i), .{ .icon = account_icon, .title = name, .subtitle = l10n.text(app.lang, if (selected) .current_account else .offline) }, &.{
            .{ .width = if (area.w < 480 * u) 34 else 92, .button = .{
                .icon = "\u{e73e}",
                .text = if (area.w < 480 * u) "" else l10n.text(app.lang, .use_account),
                .hit = if (selected) null else .{ .select_account = i },
            } },
            .{ .width = if (compact) 34 else 102, .button = .{
                .icon = "\u{e70f}",
                .text = if (compact) "" else l10n.text(app.lang, .rename),
                .hit = .{ .rename_account = i },
            } },
            .{ .width = if (compact) 34 else 92, .button = .{
                .icon = "\u{e74d}",
                .text = if (compact) "" else l10n.text(app.lang, .btn_delete),
                .style = .subtle,
                .hit = .{ .delete_account = i },
            } },
        });
    }
}

fn paintInstall(app: *model.App, area: Rect) void {
    const u = app.scale;
    const stage = switch (app.last_stage) {
        .idle => l10n.text(app.lang, .btn_downloading),
        .done => l10n.text(app.lang, .installed),
        else => l10n.stageText(app.lang, app.last_stage),
    };
    const detail = app.detail_buf[0..app.detail_len];
    const first_line = detail[0 .. std.mem.findAny(u8, detail, "\r\n") orelse detail.len];
    const compact = area.w < 270 * u;
    paintCard(app, layout.row(area, 0, row_height * u), .{
        .icon = download_icon,
        .title = stage,
        .subtitle = if (std.mem.eql(u8, stage, first_line)) "" else first_line,
    }, &.{.{
        .width = if (compact) 34 else 92,
        .button = .{
            .icon = cancel_icon,
            .text = if (compact) "" else l10n.text(app.lang, .btn_cancel),
            .hit = .cancel,
        },
    }});
    paintActivityBar(app, area, app.launch_progress.value(app.frame_ms));
}

fn paintActivityBar(app: *model.App, area: Rect, fraction: f32) void {
    const u = app.scale;
    const track = layout.box(area.x + 16 * u, area.y + (row_height + 5) * u, area.w - 32 * u, 3 * u);
    if (track.w < 2 * u) return;
    if (std.math.isFinite(fraction)) return ui.widgets.progressBar(&app.renderer, &app.theme, track, fraction, u);

    const r = &app.renderer;
    const radius = track.h * 0.5;
    ui.widgets.progressBar(r, &app.theme, track, 0, u);
    const color = ui.theme.color(app.theme.palette.accent_fill);
    const offsets = if (app.motion_mode == .reduced) [2]f32{ 0.35, -1 } else ui.anim.progress_bar.indicators(app.frame_ms);
    for (offsets, [_]f32{ 0.40, 0.60 }) |offset, len| {
        const start = @max(0, offset);
        const end = @min(1, offset + len);
        if (end <= start) continue;
        const segment = layout.box(track.x + track.w * start, track.y, track.w * (end - start), track.h);
        draw.fillRound(r, segment, @min(radius, segment.w * 0.5), color);
    }
}
