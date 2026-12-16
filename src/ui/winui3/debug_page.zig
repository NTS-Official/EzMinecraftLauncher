//! Debug page body. The shell owns workers, clipboard actions and scrolling input.
const std = @import("std");
const ui = @import("fluent");
const model = @import("model.zig");
const ctl = @import("components.zig");
const layout = @import("layout.zig");
const l10n = @import("l10n.zig");
const diagnostics = @import("emcl").pipeline.diagnostics;
const logging = @import("emcl").logging;
const draw = ui.draw;
const widgets = ui.widgets;
const font = ui.tokens.typography;
const App = model.App;
const Rect = draw.Rect;
const text = l10n.text;
const box = layout.box;
const row = layout.row;
const right = layout.right;

const gap = 8;
const setting_height = 56;
const setting_pitch = setting_height + gap;
const control_height = ui.tokens.sizes.control_height;
const log_rows: usize = 12;
const log_line_height = 18;
const log_inset = 8;
const log_well_y = 116;
const log_rows_height = @as(f32, @floatFromInt(log_rows)) * log_line_height;
const log_well_height = log_rows_height + 2 * log_inset;
const log_card_height = log_well_y + log_well_height + 12;
const java_card_height = 112;
const default_fields = [_]struct { focus: model.Focus, title: l10n.Key, placeholder: ?l10n.Key = null }{
    .{ .focus = .game_root, .title = .game_path },
    .{ .focus = .memory, .title = .label_memory_mb },
    .{ .focus = .jvm_args, .title = .label_global_jvm, .placeholder = .placeholder_jvm },
};
const default_fields_height = @as(f32, @floatFromInt(default_fields.len)) * setting_pitch;

const Sections = struct {
    instance_jvm: ?Rect,
    forwarding: Rect,
    log_level: Rect,
    log: Rect,
    dumps: Rect,
    mft: Rect,
    defaults: Rect,
    defaults_body: ?Rect,
    height: f32,
};

fn sections(app: *const App, area: Rect) Sections {
    const u = app.scale;
    const settings = setting_height * u;
    const space = gap * u;
    const pitch = setting_pitch * u;
    const have_instance = model.selected(app) != null;
    const forwarding = row(area, if (have_instance) pitch else 0, settings);
    const level = row(area, forwarding.bottom() - area.y + space, settings);
    const log = row(area, level.bottom() - area.y + space, log_card_height * u);
    const dumps = row(area, log.bottom() - area.y + space, 218 * u);
    const mft = row(area, dumps.bottom() - area.y + space, 118 * u);
    const defaults = row(area, mft.bottom() - area.y + space, settings);
    const open_height = (default_fields_height + setting_pitch + java_card_height) * u;
    return .{
        .instance_jvm = if (have_instance) row(area, 0, settings) else null,
        .forwarding = forwarding,
        .log_level = level,
        .log = log,
        .dumps = dumps,
        .mft = mft,
        .defaults = defaults,
        .defaults_body = if (app.defaults_open) row(area, defaults.bottom() - area.y + space, open_height) else null,
        .height = defaults.bottom() - area.y + if (app.defaults_open) space + open_height else 0,
    };
}

/// Physical content height below the page header for the supplied physical width.
pub fn extent(app: *const model.App, width: f32) f32 {
    return sections(app, box(0, 0, width, 0)).height;
}

/// The area is already translated by the outer scroll offset.
pub fn paint(app: *model.App, area: ui.draw.Rect) void {
    const section = sections(app, area);
    const lang = app.lang;
    const u = app.scale;
    if (section.instance_jvm) |rect| {
        const slot = ctl.card(app, rect, .{
            .icon = "\u{e943}",
            .title = text(lang, .args),
            .width = @min(360 * u, rect.w * 0.46),
            .option = .jvm,
        });
        ctl.input(app, slot, .instance_jvm, text(lang, .placeholder_inst_jvm));
    }
    const forwarding = ctl.card(app, section.forwarding, .{
        .icon = "\u{e8bd}",
        .title = text(lang, .forward_log),
        .subtitle = text(app.lang, .diag_next_launch),
        .width = 40 * u,
    });
    ctl.toggle(app, forwarding, .forward_log);

    const level = ctl.card(app, section.log_level, .{
        .icon = "\u{e756}",
        .title = text(lang, .log_level),
        .width = @min(180 * u, section.log_level.w * 0.40),
    });
    ctl.combo(app, level, .log_level, text(lang, model.levels[@min(@as(usize, app.log_level), model.levels.len - 1)]));

    paintLogs(app, section.log);
    paintDumps(app, section.dumps);
    paintMft(app, section.mft);
    ctl.expander(app, section.defaults, text(lang, .launch_defaults));
    if (section.defaults_body) |body| paintDefaults(app, body);
}

const LogLine = struct {
    level: logging.Level,
    len: usize,
    bytes: [model.LogRing.line_len]u8,
};

const VisibleLogs = struct {
    scroll: usize = 0,
    first: usize = 0,
    total: usize = 0,
    lines: [log_rows]LogLine = undefined,
    displayed: layout.Visible = .{ .first = 0, .end = 0 },
};

fn readVisibleLogs(app: *App, displayed: layout.Visible) VisibleLogs {
    var out: VisibleLogs = .{};
    app.log_guard.lock();
    defer app.log_guard.unlock();
    const ring = app.log_ring orelse return out;
    ring.mutex.lock();
    defer ring.mutex.unlock();
    // Older to newer, even when the ring wraps. The scan reads only levels;
    // the limited visible window is the only text borrowed and copied here.
    var matches: [model.LogRing.max_lines]usize = undefined;
    for (0..ring.count) |i| {
        const slot = (ring.head + i) % model.LogRing.max_lines;
        if (app.log_filter) |filter| if (ring.levels[slot] != filter) continue;
        matches[out.total] = slot;
        out.total += 1;
    }
    const max_scroll = out.total -| log_rows;
    out.scroll = if (app.log_autoscroll) 0 else @min(app.log_scroll, max_scroll);
    out.first = max_scroll - out.scroll;
    const len = out.total - out.first;
    out.displayed = .{ .first = @min(displayed.first, len), .end = @min(displayed.end, len) };
    for (out.displayed.first..out.displayed.end) |i| {
        const slot = matches[out.first + i];
        const line = model.logLine(ring, slot);
        const single = line[0 .. std.mem.findAny(u8, line, "\r\n") orelse line.len];
        const dst = &out.lines[i];
        dst.level = ring.levels[slot];
        dst.len = single.len;
        @memcpy(dst.bytes[0..single.len], single);
    }
    return out;
}

fn paintLogToolbar(app: *App, inner: Rect) void {
    const u = app.scale;
    const toolbar = row(inner, 30 * u, control_height * u);
    const save = right(toolbar, @min(control_height * u, toolbar.w / 5), toolbar.h);
    const spacing = @min(gap * u, toolbar.w / 32);
    const budget = @max(0, toolbar.w - save.w - 40 * u - 3 * spacing);
    const copy_w = @min(108 * u, budget * 0.56);
    const copy = box(save.x - spacing - copy_w, toolbar.y, copy_w, toolbar.h);
    const clear_w = @min(82 * u, budget - copy_w);
    const clear = box(copy.x - spacing - clear_w, toolbar.y, clear_w, toolbar.h);
    const auto = layout.left(toolbar, @min(156 * u, clear.x - toolbar.x - spacing), toolbar.h);
    if (auto.w >= 118 * u) ctl.label(app, layout.left(auto, auto.w - 47 * u, auto.h), text(app.lang, .label_autoscroll), font.caption, .secondary, .left);
    ctl.toggle(app, auto, .autoscroll);
    ctl.button(app, save, .{ .icon = "\u{e74e}", .hit = .log_export });
    ctl.button(app, clear, .{ .text = text(app.lang, .btn_clear), .hit = .log_clear });
    ctl.button(app, copy, .{ .text = text(app.lang, .copy_all), .hit = .log_copy });

    const chip_gap = 6 * u;
    const level_count: f32 = @floatFromInt(model.levels.len);
    const chip_w = @min(80 * u, (inner.w - chip_gap * level_count) / (level_count + 1));
    for (0..model.levels.len + 1) |i| {
        const filter: ?logging.Level = if (i == 0) null else @fromBackingInt(@as(u8, @intCast(i - 1)));
        const key = if (i == 0) .all_levels else model.levels[i - 1];
        const chip = box(inner.x + (chip_w + chip_gap) * @as(f32, @floatFromInt(i)), inner.y + 73 * u, chip_w, 24 * u);
        ctl.chip(app, chip, text(app.lang, key), app.log_filter == filter, .{ .log_filter = filter });
    }
}

fn paintLogs(app: *App, area: Rect) void {
    const u = app.scale;
    const p = &app.theme.palette;
    const inner = area.inset(12 * u);
    const well = row(inner, (log_well_y - 12) * u, log_well_height * u);
    const line_area = box(well.x + 10 * u, well.y + log_inset * u, well.w - 26 * u, log_rows_height * u);
    const viewport = draw.intersection(well, app.hit_clip orelse well);
    const clipped = draw.intersection(line_area, viewport);
    const displayed: layout.Visible = if (clipped.w > 0 and clipped.h > 0)
        layout.visibleRows(clipped, line_area.y, log_line_height * u, log_rows)
    else
        .{ .first = 0, .end = 0 };
    const logs = readVisibleLogs(app, displayed);
    if (!app.hit_suppressed) {
        app.log_scroll = logs.scroll;
        app.regions[@backingInt(model.ScrollTarget.list)].viewport = if (viewport.w > 0 and viewport.h > 0) viewport else null;
        app.regions[@backingInt(model.ScrollTarget.list)].bar = null;
    }

    widgets.card(&app.renderer, &app.theme, area, u, false);
    const header = row(inner, 0, 24 * u);
    const count_w = @min(176 * u, header.w / 2);
    ctl.label(app, layout.left(header, header.w - count_w, header.h), text(app.lang, .live_log), font.body_strong, .primary, .left);
    var buf: [96]u8 = undefined;
    ctl.label(app, right(header, count_w, header.h), l10n.logCount(&buf, app.lang, logs.total), font.caption, .secondary, .right);
    paintLogToolbar(app, inner);
    if (viewport.w <= 0 or viewport.h <= 0) return;

    draw.pushClip(&app.renderer, viewport);
    defer draw.popClip(&app.renderer);
    const radius = ui.tokens.radii.control * u;
    draw.fillRound(&app.renderer, well, radius, draw.Color.hex(0).withAlpha(if (app.theme.isDark()) 0.24 else 0.042));
    draw.strokeVerticalGradient(&app.renderer, well, radius, ui.theme.color(p.recess_stroke_top), ui.theme.color(p.recess_stroke_bottom), u);
    if (logs.total == 0) {
        ctl.label(app, line_area, text(app.lang, .no_logs), font.body, .secondary, .center);
    }
    for (logs.displayed.first..logs.displayed.end) |i| {
        const line = &logs.lines[i];
        const tone = switch (line.level) {
            .debug => p.text_tertiary,
            .info => p.text_secondary,
            .warn => p.caution,
            .err => p.critical,
        };
        const rect = row(line_area, @as(f32, @floatFromInt(i)) * log_line_height * u, log_line_height * u);
        draw.text(&app.renderer, line.bytes[0..line.len], rect, .{ .family = .mono, .size = 12 * u, .color = ui.theme.color(tone) });
    }
    ctl.scrollBar(app, .list, well.inset(4 * u), ui.frame.rows(logs.first, log_rows, logs.total));
}

pub fn start(app: *App, kind: diagnostics.Kind) void {
    if (app.diagnostic.worker != null) return;
    diagnostics.start(&app.diagnostic, &app.progress, app.launcher_dir, kind) catch |err| {
        app.diagnostic.status = if (err == error.GameUnavailable) .stopped else .failed;
        app.logger.log(.err, "diagnostics", "{s}", .{@errorName(err)});
    };
    app.dirty = true;
}

pub fn collect(app: *App) void {
    if (diagnostics.collect(&app.diagnostic)) {
        if (app.diagnostic.status == .saved) app.logger.log(.info, "diagnostics", "{s}/diagnostics/{s}", .{ app.launcher_dir, std.mem.sliceTo(&app.diagnostic.status.saved, 0) });
        app.dirty = true;
    }
    if (app.diagnostic.status == .confirm and app.game_pid == 0) app.diagnostic.status = .idle;
}

pub fn shutdown(app: *App) void {
    diagnostics.shutdown(&app.diagnostic);
}

fn paintDumps(app: *App, area: Rect) void {
    const u = app.scale;
    const status = &app.diagnostic.status;
    const available = app.game_pid != 0 and app.diagnostic.worker == null;
    widgets.card(&app.renderer, &app.theme, area, u, false);
    const inner = area.inset(12 * u);
    ctl.label(app, row(inner, 0, 24 * u), text(app.lang, .diagnostics), font.body_strong, .primary, .left);
    for ([_]l10n.Key{ .thread_dump, .heap_dump, .process_snapshot }, [_]diagnostics.Kind{ .threads, .heap, .resources }, 0..) |key, kind, i| {
        const action = row(inner, (30 + @as(f32, @floatFromInt(i)) * 36) * u, control_height * u);
        const button = right(action, @min(104 * u, action.w * 0.35), action.h);
        const title = text(app.lang, key);
        ctl.label(app, layout.left(action, action.w - button.w - 8 * u, action.h), title, font.caption, .primary, .left);
        const caption = if (kind == .heap and status.* == .confirm) text(app.lang, .diag_confirm_dump) else text(app.lang, .generate);
        ctl.button(app, button, .{ .text = caption, .hit = if (available) .{ .diagnostic = kind } else null });
    }
    var buf: [256]u8 = undefined;
    const line: []const u8 = switch (status.*) {
        .idle, .stopped => if (available) text(app.lang, .diag_game_only) else text(app.lang, .diag_start_game),
        .working => text(app.lang, .diag_reading),
        .confirm => text(app.lang, .diag_warning),
        .saved => |*name| std.mem.print(&buf, "{s} diagnostics/{s}", .{ text(app.lang, .diag_saved), std.mem.sliceTo(name, 0) }) catch return,
        .no_tool => text(app.lang, .diag_no_tool),
        .unsupported => text(app.lang, .diag_unsupported),
        .space => text(app.lang, .diag_space),
        .failed => text(app.lang, .diag_failed),
    };
    ctl.label(app, row(inner, 142 * u, 24 * u), line, font.caption, .secondary, .left);
    if (status.* == .confirm) {
        const space = status.confirm;
        const details = std.mem.print(&buf, "{s} {d} MiB · {s} {d} MiB", .{ text(app.lang, .diag_reserve), @divCeil(space.required, 1048576), text(app.lang, .diag_free), space.available / 1048576 }) catch return;
        ctl.label(app, row(inner, 168 * u, 24 * u), details, font.caption, .secondary, .left);
    }
}

const MftStatus = struct {
    phase: enum { idle, scanning, stopping, collecting },
    bytes: @FieldType(model.MftSearch, "message") = undefined,
    len: usize = 0,
};

fn readMft(app: *App) MftStatus {
    const search = &app.mft_search;
    search.mutex.lock();
    defer search.mutex.unlock();
    var status: MftStatus = .{
        .phase = if (search.active)
            (if (search.cancel_requested.load(.acquire)) .stopping else .scanning)
        else if (app.mft_worker != null)
            .collecting
        else
            .idle,
        .len = search.message_len,
    };
    @memcpy(status.bytes[0..status.len], search.message[0..status.len]);
    return status;
}

fn paintMft(app: *App, area: Rect) void {
    const u = app.scale;
    const status = readMft(app);
    const fallback: l10n.Key = switch (status.phase) {
        .idle => .mft_idle_hint,
        .scanning => .mft_scanning,
        .stopping => .mft_stopping_batch,
        .collecting => .btn_collect,
    };
    const message = if (status.len == 0 or status.phase == .stopping) text(app.lang, fallback) else status.bytes[0..status.len];
    const caption: l10n.Key = switch (status.phase) {
        .idle => .btn_scan_mft,
        .scanning => .btn_stop_scan,
        .stopping => .btn_stopping,
        .collecting => .btn_collect,
    };
    const hit: ?model.Hit = switch (status.phase) {
        .idle, .scanning => .java_mft_search,
        .stopping, .collecting => null,
    };
    widgets.card(&app.renderer, &app.theme, area, u, false);
    const inner = area.inset(12 * u);
    ctl.label(app, row(inner, 0, 24 * u), text(app.lang, .java_scan), font.body_strong, .primary, .left);
    ctl.label(app, row(inner, 28 * u, 20 * u), message, font.caption, .secondary, .left);
    ctl.button(app, box(inner.x, inner.y + 59 * u, @min(192 * u, inner.w), control_height * u), .{ .text = text(app.lang, caption), .hit = hit });
}

fn paintDefaults(app: *App, area: Rect) void {
    const u = app.scale;
    const field_w = @min(392 * u, area.w * 0.55);
    const pitch = setting_pitch * u;
    for (default_fields, 0..) |field, i| {
        const rect = row(area, @as(f32, @floatFromInt(i)) * pitch, setting_height * u);
        const slot = ctl.card(app, rect, .{ .icon = "", .title = text(app.lang, field.title), .width = field_w });
        ctl.input(app, slot, field.focus, if (field.placeholder) |key| text(app.lang, key) else "");
    }
    const verify = ctl.card(app, row(area, default_fields_height * u, setting_height * u), .{
        .icon = "\u{e73e}",
        .title = text(app.lang, .check_verify_assets),
        .width = 40 * u,
    });
    ctl.toggle(app, verify, .global_assets);
    paintJava(app, row(area, (default_fields_height + setting_pitch) * u, java_card_height * u));
}

const JavaStatus = struct {
    active: bool = false,
    fraction: ?f32 = null,
    done_files: usize = 0,
    total_files: usize = 0,
    component: [128]u8 = undefined,
    component_len: usize = 0,
    message: @FieldType(model.JavaDownload, "message") = undefined,
    message_len: usize = 0,
};

fn readJava(app: *App) JavaStatus {
    const job = &app.java_download;
    job.mutex.lock();
    defer job.mutex.unlock();
    var status: JavaStatus = .{ .active = job.active };
    if (job.active) {
        status.fraction = model.javaFraction(job);
        status.done_files = job.done_files;
        status.total_files = job.total_files;
        // Component IDs are ASCII; the worker owns this slice until completion.
        status.component_len = @min(status.component.len, job.component.len);
        @memcpy(status.component[0..status.component_len], job.component[0..status.component_len]);
    } else if (job.finished and !job.consumed) {
        status.message_len = job.message_len;
        @memcpy(status.message[0..status.message_len], job.message[0..status.message_len]);
    }
    return status;
}

fn paintJava(app: *App, area: Rect) void {
    const u = app.scale;
    const lang = app.lang;
    const status = readJava(app);
    widgets.card(&app.renderer, &app.theme, area, u, false);
    const inner = area.inset(12 * u);
    ctl.label(app, row(inner, 0, 20 * u), text(lang, .card_java), font.body_strong, .primary, .left);
    const controls = row(inner, 24 * u, control_height * u);
    const download = right(controls, @min(136 * u, controls.w * 0.45), controls.h);
    const combo = layout.left(controls, controls.w - download.w - gap * u, controls.h);
    const selected = app.config.jvm.selected;
    var label: [1024]u8 = undefined;
    const caption = if (selected.len == 0) text(lang, .auto_detect) else if (app.java_major == 0) selected else l10n.javaLine(&label, app.java_major, selected);
    ctl.combo(app, combo, .java, caption);
    const busy = status.active or app.java_worker != null;
    var button_text: [96]u8 = undefined;
    const download_text = if (app.java_req_major) |major| l10n.downloadJava(&button_text, lang, major) else text(lang, .btn_download_java);
    ctl.button(app, download, .{
        .text = if (busy) text(lang, .btn_downloading) else download_text,
        .hit = if (busy or app.version.slice().len == 0) null else .java_download,
    });

    var buf: [192]u8 = undefined;
    const message = if (status.active) blk: {
        const fraction = status.fraction orelse break :blk text(lang, .btn_downloading);
        const percent: u32 = if (fraction == 1) 100 else @min(99, @as(u32, @intFromFloat(fraction * 100)));
        break :blk l10n.javaProgress(&buf, lang, status.component[0..status.component_len], percent, status.done_files, status.total_files);
    } else if (status.message_len > 0) status.message[0..status.message_len] else app.java_line;
    ctl.label(app, row(inner, 59 * u, 20 * u), message, font.caption, .secondary, .left);
    if (status.fraction) |fraction| {
        widgets.progressBar(&app.renderer, &app.theme, row(inner, 83 * u, 4 * u), fraction, u);
    }
}
