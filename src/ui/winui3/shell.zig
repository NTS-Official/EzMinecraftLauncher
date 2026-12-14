//! Windows launcher pages hosted by the standalone Fluent controls.
//!
//! The shell owns the window, the theme, the config, the logger and the launch
//! worker. Pages only describe their own layout through `pushHit`, so input
//! routing stays in one place: `hitTest` walks the rects recorded by the last
//! paint, and `activate` runs the matching command.

const std = @import("std");
const ui = @import("fluent");
const draw = ui.draw;
const nav = ui.navigation;
const title_bar = ui.title_bar;
const frame = ui.frame;
const feedback = ui.feedback;
const layouts = @import("layout.zig");
const host = ui.host;
const system = @import("win32").system;
const mft = @import("win32").mft;
const c = host.c;
const tokens = ui.tokens;
const theme_mod = ui.theme;
const widgets = ui.widgets;
const anim = ui.anim;
const l10n = @import("l10n.zig");
const mcl = @import("emcl");

const config_mod = mcl.config;
const logging = mcl.logging;
const paths = mcl.paths;
const pipeline = mcl.pipeline;
const java_mod = mcl.java;

const Color = draw.Color;
const Rect = draw.Rect;
const Theme = theme_mod.Theme;

/// App icon as a raw 64x64 BGRA8 image (straight alpha), generated from
/// resources/icon.png; drawn in the title bar with the rounded-corner tile.
const app_logo_bgra = @embedFile("assets/app_logo_64.bgra");

pub const Page = enum {
    home,
    versions,
    instances,
    logs,
    settings,

    fn title(self: Page, lang: l10n.Lang) []const u8 {
        return switch (self) {
            .home => l10n.text(lang, .nav_home),
            .versions => l10n.text(lang, .nav_versions),
            .instances => l10n.text(lang, .nav_instances),
            .settings => l10n.text(lang, .nav_settings),
            .logs => l10n.text(lang, .nav_logs),
        };
    }

    fn subtitle(self: Page, lang: l10n.Lang) []const u8 {
        return switch (self) {
            .home => l10n.text(lang, .subtitle_home),
            .versions => l10n.text(lang, .subtitle_versions),
            .instances => l10n.text(lang, .subtitle_instances),
            .settings => l10n.text(lang, .subtitle_settings),
            .logs => l10n.text(lang, .subtitle_logs),
        };
    }

    fn icon(self: Page) []const u8 {
        return switch (self) {
            // Segoe Fluent Icons: Home, Library, Folder, Settings, Page.
            .home => "\u{E80F}",
            .versions => "\u{E8B7}",
            .instances => "\u{E8F1}",
            .settings => "\u{E713}",
            .logs => "\u{E7C3}",
        };
    }
};

/// `config.properties.language` stores what the user picked; `.system`
/// follows the UI language Windows itself runs in. `zh_tw` and `zh_cn_gpt`
/// reuse the zh_cn strings until dedicated translations exist.
fn resolveLang(request: config_mod.Language) l10n.Lang {
    return switch (request) {
        .system => switch (system.userLanguage()) {
            .zh_cn => .zh_cn,
            .en_us => .en_us,
        },
        .zh_cn, .zh_tw, .zh_cn_gpt => .zh_cn,
        .en_us => .en_us,
    };
}

const nav_pages = std.enums.values(Page);
/// WinUI NavigationView pins settings to the pane footer, outside the scrollable list.
const footer_page: Page = .settings;

/// Every interactive element of the current frame. Rebuilt by each paint.
const Hit = union(enum) {
    back,
    hamburger,
    cap_min,
    cap_max,
    cap_close,
    nav: Page,
    nav_more,
    nav_style,
    element_sound,
    dismiss_pane,
    pane,
    scroll_bar: ScrollTarget,
    launch,
    cancel,
    username,
    version,
    game_root,
    memory,
    theme: theme_mod.Request,
    language: config_mod.Language,
    check_assets,
    export_diag,
    refind_java,
    java_mft_search,
    java_download,
    java_pick,
    log_level: u8,
    instance: usize,
    instance_launch,
    instance_verify,
    instance_duplicate,
    instance_default,
    instance_new,
    instance_delete,
    instance_memory_dec,
    instance_memory_inc,
    instance_java_pick,
    instance_check,
    instance_name,
    instance_jvm,
    instance_folder,
    jvm_args,
    log_clear,
    log_autoscroll,
    memory_dec,
    memory_inc,
    version_row: usize,
    version_folder,
    version_verify,
    version_launch,
    version_new_instance,
    version_remote_install,
    /// A row inside the open ComboBox flyout (index into its option list).
    flyout_option: usize,
    /// Anywhere outside the flyout: light dismiss, as in WinUI.
    dismiss,
};

const HitRect = ui.input.Target(Hit);

const Focus = union(enum) {
    none,
    username,
    game_root,
    memory,
    instance_name,
    instance_jvm,
    jvm_args,
};

/// Which ComboBox flyout (if any) is open.
const Flyout = union(enum) {
    none,
    nav_style,
    nav_more,
    /// Home: 游戏版本 picker.
    version,
    /// Settings: 全局 Java runtime picker.
    java,
    /// Instance: 本实例 Java runtime picker.
    instance_java,
};

// ------------------------------------------------------------------ text field

const TextField = ui.text_field.TextField;
const logfmt = @import("logfmt.zig");

// --------------------------------------------------------------------- log ring

const LogRing = struct {
    const max_lines = 400;
    const line_len = 256;

    mutex: mcl.io.Mutex = .{},
    buf: [max_lines][line_len]u8 = undefined,
    lens: [max_lines]u16 = @splat(0),
    head: usize = 0,
    count: usize = 0,

    fn push(self: *LogRing, line: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const index = (self.head + self.count) % max_lines;
        // A multi-byte log character can straddle the fixed row boundary.
        var n = @min(line.len, line_len);
        while (n > 0 and n < line.len and line[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.buf[index][0..n], line[0..n]);
        self.lens[index] = @intCast(n);

        if (self.count < max_lines) {
            self.count += 1;
        } else {
            self.head = (self.head + 1) % max_lines;
        }
    }

    fn get(self: *const LogRing, index: usize) []const u8 {
        if (index >= self.count) return "";
        const slot = (self.head + index) % max_lines;
        return self.buf[slot][0..self.lens[slot]];
    }
};

/// Wall-clock milliseconds. Zig 0.17 removed `std.time.milliTimestamp()`; the
/// replacement is a clock reading through the installed `std.Io`.
fn nowMs() i64 {
    return std.Io.Clock.real.now(mcl.io.get()).toMilliseconds();
}

/// Formats a UTC millisecond timestamp as local `HH:MM:SS`. The log file stays
/// in UTC (so two machines can be compared), but on screen a line written at
/// 14:48 UTC has to read 22:48 for someone in UTC+8.
fn localClock(buf: []u8, timestamp_ms: i64) []const u8 {
    const epoch_seconds = std.time.epoch.EpochSeconds{
        .secs = @intCast(@divFloor(timestamp_ms, 1000)),
    };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();

    var utc = c.SYSTEMTIME{
        .wYear = @intCast(year_day.year),
        .wMonth = month_day.month.numeric(),
        .wDayOfWeek = 0,
        .wDay = month_day.day_index + 1,
        .wHour = day_seconds.getHoursIntoDay(),
        .wMinute = day_seconds.getMinutesIntoHour(),
        .wSecond = day_seconds.getSecondsIntoMinute(),
        .wMilliseconds = @intCast(@mod(timestamp_ms, 1000)),
    };
    var local = utc;
    if (c.SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0) local = utc;
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        local.wHour,
        local.wMinute,
        local.wSecond,
    }) catch buf[0..0];
}

fn onLogRecord(ctx: *anyopaque, record: logging.Record) void {
    // The ring only exists once the 日志 page has been opened; until then the
    // file is the record and the ring would be pure overhead.
    const app: *App = @ptrCast(@alignCast(ctx));
    const ring = app.log_ring orelse return;

    var stamp_buf: [16]u8 = undefined;
    const clock = localClock(&stamp_buf, record.timestamp_ms);
    _ = &stamp_buf;

    var line_buf: [LogRing.line_len]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{s} {s:<5} {s} · {s}", .{
        clock,
        record.level.label(),
        record.scope,
        record.message,
    }) catch line_buf[0..0];
    ring.push(line);
}

// ------------------------------------------------------------------------- app

pub const Options = struct {
    version: []const u8 = "",
    username: []const u8 = "",
    root: ?[]const u8 = null,
};

/// Progress of a Mojang runtime download. The worker thread writes it under the
/// mutex; the UI only ever reads a snapshot, so a slow install never stalls a frame.
pub const JavaDownload = struct {
    mutex: mcl.io.Mutex = .{},
    active: bool = false,
    finished: bool = false,
    /// Set by the UI once it has reported the result into the log.
    consumed: bool = false,
    ok: bool = false,
    component: []const u8 = "",
    done_files: usize = 0,
    total_files: usize = 0,
    done_bytes: u64 = 0,
    total_bytes: u64 = 0,
    java_path: [std.fs.max_path_bytes]u8 = undefined,
    java_path_len: usize = 0,
    message: [192]u8 = undefined,
    message_len: usize = 0,

    pub fn setMessage(self: *JavaDownload, comptime fmt: []const u8, args: anytype) void {
        const formatted = std.fmt.bufPrint(&self.message, fmt, args) catch return;
        self.message_len = formatted.len;
    }

    /// Same as `setMessage`, for text that was already localized at runtime.
    pub fn setMessageText(self: *JavaDownload, text_value: []const u8) void {
        const len = @min(text_value.len, self.message.len);
        @memcpy(self.message[0..len], text_value[0..len]);
        self.message_len = len;
    }

    pub fn text(self: *const JavaDownload) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn javaPath(self: *const JavaDownload) []const u8 {
        return self.java_path[0..self.java_path_len];
    }

    pub fn fraction(self: *const JavaDownload) ?f32 {
        if (self.total_bytes == 0) return null;
        return @min(@as(f32, @floatFromInt(self.done_bytes)) / @as(f32, @floatFromInt(self.total_bytes)), 1.0);
    }
};

/// Status line of the remote version install on the 版本 page. The worker
/// thread writes it under the mutex; the download itself reports through the
/// launch pipeline's `progress`, which `pollWorker` already renders.
pub const RemoteInstall = struct {
    mutex: mcl.io.Mutex = .{},
    message: [192]u8 = undefined,
    message_len: usize = 0,

    /// Same as `setMessage`, for text that was already localized at runtime.
    pub fn setMessageText(self: *RemoteInstall, text_value: []const u8) void {
        const len = @min(text_value.len, self.message.len);
        @memcpy(self.message[0..len], text_value[0..len]);
        self.message_len = len;
    }

    pub fn text(self: *const RemoteInstall) []const u8 {
        return self.message[0..self.message_len];
    }
};

/// Separate status/result channel so an opt-in MFT scan never replaces the
/// routine Java-discovery line used on the Home and Instances pages.
pub const MftSearch = struct {
    mutex: mcl.io.Mutex = .{},
    cancel_requested: std.atomic.Value(bool) = .init(false),
    active: bool = false,
    finished: bool = false,
    consumed: bool = false,
    ok: bool = false,
    has_result: bool = false,
    result: mft.ScanResult = .{},
    message: [192]u8 = undefined,
    message_len: usize = 0,

    pub fn setMessage(self: *MftSearch, comptime fmt: []const u8, args: anytype) void {
        const formatted = std.fmt.bufPrint(&self.message, fmt, args) catch return;
        self.message_len = formatted.len;
    }

    /// Same as `setMessage`, for text that was already localized at runtime.
    pub fn setMessageText(self: *MftSearch, text_value: []const u8) void {
        const len = @min(text_value.len, self.message.len);
        @memcpy(self.message[0..len], text_value[0..len]);
        self.message_len = len;
    }

    pub fn text(self: *const MftSearch) []const u8 {
        return self.message[0..self.message_len];
    }
};

const MftMergeStats = struct {
    discovered: usize = 0,
    added: usize = 0,
};

fn appendUniqueRuntime(
    allocator: std.mem.Allocator,
    runtimes: *std.ArrayListUnmanaged(java_mod.Runtime),
    candidate: java_mod.Runtime,
) !bool {
    for (runtimes.items) |existing| {
        if (try java_mod.sameInstallation(allocator, existing.path, candidate.path)) return false;
    }

    const owned_path = try allocator.dupe(u8, candidate.path);
    errdefer allocator.free(owned_path);
    try runtimes.append(allocator, .{ .path = owned_path, .major = candidate.major });
    return true;
}

fn mergeMftRuntimes(app: *App, result: *const mft.ScanResult) !MftMergeStats {
    var merged: std.ArrayListUnmanaged(java_mod.Runtime) = .empty;
    errdefer {
        for (merged.items) |runtime| app.allocator.free(runtime.path);
        merged.deinit(app.allocator);
    }

    for (app.runtimes) |runtime| {
        _ = try appendUniqueRuntime(app.allocator, &merged, runtime);
    }

    var stats: MftMergeStats = .{};
    for (result.candidates[0..result.candidate_count]) |candidate| {
        const detected = try java_mod.fromPath(app.allocator, candidate.path);
        defer detected.deinit(app.allocator);
        if (detected.major == 0) continue;
        stats.discovered += 1;
        const runtime: java_mod.Runtime = .{ .path = detected.path, .major = detected.major };
        if (try appendUniqueRuntime(app.allocator, &merged, runtime)) stats.added += 1;
    }

    std.mem.sort(java_mod.Runtime, merged.items, {}, struct {
        fn lessThan(_: void, a: java_mod.Runtime, b: java_mod.Runtime) bool {
            if (a.major != b.major) return a.major > b.major;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);

    const owned = try merged.toOwnedSlice(app.allocator);
    if (app.runtimes.len > 0) java_mod.freeRuntimes(app.allocator, app.runtimes);
    app.runtimes = owned;
    app.runtimes_loaded = true;
    app.runtime_index = if (owned.len == 0) 0 else @min(app.runtime_index, owned.len - 1);
    // Persist MFT discoveries the same way as a plain rescan: they are
    // "pre-found JREs" for the next start.
    app.rememberRuntimes(owned);
    return stats;
}

fn mftSearchBusy(app: *App) bool {
    app.mft_search.mutex.lock();
    defer app.mft_search.mutex.unlock();
    return app.mft_search.active;
}

fn mftCaption(app: *App, buf: []u8) []const u8 {
    app.mft_search.mutex.lock();
    defer app.mft_search.mutex.unlock();
    if (app.mft_search.active) {
        return if (app.mft_search.cancel_requested.load(.acquire))
            l10n.text(app.lang, .mft_stopping_batch)
        else
            l10n.text(app.lang, .mft_scanning);
    }
    if (app.mft_search.message_len == 0) return l10n.text(app.lang, .mft_idle_hint);
    return l10n.mftCaption(buf, app.lang, app.mft_search.text());
}

fn startMftSearch(app: *App) void {
    app.mft_search.mutex.lock();
    if (app.mft_search.active or app.mft_worker != null) {
        app.mft_search.mutex.unlock();
        return;
    }
    app.mft_search.cancel_requested.store(false, .release);
    app.mft_search.active = true;
    app.mft_search.finished = false;
    app.mft_search.consumed = false;
    app.mft_search.ok = false;
    app.mft_search.setMessageText(l10n.mftStart(app.lang));
    app.mft_search.mutex.unlock();

    app.logger.log(.info, "java-mft", "用户启动 NTFS MFT Java 搜索", .{});
    const thread = std.Thread.spawn(.{}, mftSearchWorkerMain, .{app}) catch |err| {
        app.mft_search.mutex.lock();
        app.mft_search.active = false;
        app.mft_search.finished = true;
        app.mft_search.ok = false;
        var mft_buf: [192]u8 = undefined;
        app.mft_search.setMessageText(l10n.mftThreadFail(&mft_buf, app.lang, @errorName(err)));
        app.mft_search.mutex.unlock();
        app.invalidate();
        return;
    };
    app.mft_worker = thread;
    app.invalidate();
}

fn requestMftSearchCancel(app: *App) void {
    if (!mftSearchBusy(app)) return;
    app.mft_search.cancel_requested.store(true, .release);
    app.mft_search.mutex.lock();
    app.mft_search.setMessageText(l10n.text(app.lang, .mft_stop_requested));
    app.mft_search.mutex.unlock();
    app.logger.log(.info, "java-mft", "用户请求停止 NTFS MFT Java 搜索", .{});
    app.invalidate();
}

fn mftSearchWorkerMain(app: *App) void {
    const result = mft.scanWithCancel(app.allocator, &app.mft_search.cancel_requested) catch |err| {
        app.mft_search.mutex.lock();
        defer app.mft_search.mutex.unlock();
        app.mft_search.active = false;
        app.mft_search.finished = true;
        app.mft_search.ok = false;
        var mft_buf: [192]u8 = undefined;
        app.mft_search.setMessageText(l10n.mftFailed(&mft_buf, app.lang, @errorName(err)));
        return;
    };

    app.mft_search.mutex.lock();
    defer app.mft_search.mutex.unlock();
    app.mft_search.result = result;
    app.mft_search.has_result = true;
    app.mft_search.active = false;
    app.mft_search.finished = true;
    app.mft_search.ok = true;
    if (result.cancelled) {
        app.mft_search.setMessageText(l10n.text(app.lang, .mft_stopped_reading));
    } else {
        app.mft_search.setMessageText(l10n.text(app.lang, .mft_done_reading));
    }
}

fn logMftVolumeOutcomes(app: *App, result: *const mft.ScanResult) void {
    if (result.drive_query_error != 0) {
        app.logger.log(.err, "java-mft", "获取逻辑磁盘列表失败：Win32 {d}", .{result.drive_query_error});
    }
    for (result.volumes[0..result.volume_count]) |outcome| {
        switch (outcome.status) {
            .complete => app.logger.log(.info, "java-mft", "卷 {c}: 扫描完成；未解析候选 {d}", .{ outcome.drive_letter, outcome.unresolved_candidates }),
            .partial, .candidate_limit_reached => app.logger.log(.warn, "java-mft", "卷 {c}: 部分扫描（{s}），未解析候选 {d}", .{ outcome.drive_letter, @tagName(outcome.status), outcome.unresolved_candidates }),
            .access_denied, .io_error, .malformed_data, .unsupported_record_version, .unavailable => app.logger.log(.warn, "java-mft", "卷 {c}: {s}，Win32 {d}", .{ outcome.drive_letter, @tagName(outcome.status), outcome.win32_error }),
            .unsupported_volume, .journal_unavailable => app.logger.log(.info, "java-mft", "卷 {c}: {s}", .{ outcome.drive_letter, @tagName(outcome.status) }),
            .cancelled => app.logger.log(.info, "java-mft", "卷 {c}: 已停止枚举", .{outcome.drive_letter}),
            .not_scanned => {},
        }
    }
}

fn pollMftSearch(app: *App) void {
    var result: mft.ScanResult = .{};
    var ok = false;
    var has_result = false;
    var message: [192]u8 = undefined;
    var message_len: usize = 0;

    app.mft_search.mutex.lock();
    if (!app.mft_search.finished or app.mft_search.consumed) {
        app.mft_search.mutex.unlock();
        return;
    }
    app.mft_search.consumed = true;
    ok = app.mft_search.ok;
    has_result = app.mft_search.has_result;
    if (has_result) {
        result = app.mft_search.result;
        app.mft_search.result = .{};
        app.mft_search.has_result = false;
    }
    message_len = app.mft_search.message_len;
    @memcpy(message[0..message_len], app.mft_search.message[0..message_len]);
    app.mft_search.mutex.unlock();

    if (app.mft_worker) |thread| {
        thread.join();
        app.mft_worker = null;
    }
    defer mft.deinitResult(app.allocator, &result);

    if (!ok) {
        app.logger.log(.err, "java-mft", "{s}", .{message[0..message_len]});
        app.invalidate();
        return;
    }

    logMftVolumeOutcomes(app, &result);
    const stats = mergeMftRuntimes(app, &result) catch |err| {
        app.mft_search.mutex.lock();
        var mft_buf: [192]u8 = undefined;
        app.mft_search.setMessageText(l10n.mftProbeFailed(&mft_buf, app.lang, @errorName(err)));
        app.mft_search.mutex.unlock();
        app.logger.log(.err, "java-mft", "整理搜索结果失败：{s}", .{@errorName(err)});
        app.invalidate();
        return;
    };

    const completion = if (result.cancelled) l10n.text(app.lang, .mft_stopped) else l10n.text(app.lang, .mft_done);
    var summary_buf: [256]u8 = undefined;
    const summary = l10n.mftSummary(
        &summary_buf,
        app.lang,
        completion,
        stats.added,
        stats.discovered,
        result.candidate_count,
        result.volume_count,
        if (result.candidate_limit_reached) l10n.text(app.lang, .mft_limit_note) else "",
    );
    app.mft_search.mutex.lock();
    app.mft_search.setMessageText(summary);
    app.mft_search.mutex.unlock();
    app.logger.log(.info, "java-mft", "MFT 搜索{s}：新增 {d} 个 Java，识别 {d}，扫描 {d} 个卷", .{
        if (result.cancelled) "已停止" else "完成",
        stats.added,
        stats.discovered,
        result.volume_count,
    });
    app.invalidate();
}

var g_app: ?*App = null;

fn logSoundFailure(app: *App, failure: ?feedback.Failure) void {
    if (failure) |f| app.logger.log(.warn, "sound", "控件音效 {s}: {s}", .{ @tagName(f.cue), @errorName(f.reason) });
}

fn focusStep(app: *App, step: ui.input.Step) void {
    const target = ui.input.traverse(Hit, app.hits.items, app.keyboard, step) orelse return;
    if (app.focus != .none) app.commitField(app.focus);
    app.keyboard = target.hit;
    app.setFocus(switch (target.hit) {
        inline .username, .game_root, .memory, .instance_name, .instance_jvm, .jvm_args => |_, tag| @unionInit(Focus, @tagName(tag), {}),
        else => .none,
    });
    if (app.focusedField()) |field| field.caret = field.len;
    if (target.clip) |clip| {
        const scroll = &app.scrolls[@backingInt(app.page)];
        const start = scroll.offset + (target.rect.y - clip.rect.y) / app.scale;
        scroll.offset = frame.reveal(scroll.*, start, target.rect.h / app.scale);
    }
    feedback.request(&app.sounds, .focus);
    app.invalidate();
}

const ScrollTarget = enum { page, list };
const ScrollRegion = struct {
    rail: frame.Rail = .{},
    bar: ?frame.Bar = null,
    viewport: ?Rect = null,
};
const ScrollDrag = struct { target: ScrollTarget, grab: frame.Grab };

fn paintScrollBar(app: *App, target: ScrollTarget, track: Rect, view: frame.Scroll) void {
    const region = &app.regions[@backingInt(target)];
    const bar = frame.scrollBar(track, view, .{ .scale = app.scale, .expansion = region.rail.expand.value(nowMs()) }) orelse return;
    widgets.scrollbar(&app.renderer, &app.theme, bar);
    if (app.hit_suppressed) return;
    region.viewport = if (app.hit_clip) |clip| draw.intersection(track, clip) else track;
    region.bar = bar;
    app.pushHit(bar.zone, .{ .scroll_bar = target });
}

/// Page offsets use DIPs. Row lists use absolute indices; logs are anchored to the newest entry.
fn setScrollOffset(app: *App, target: ScrollTarget, offset: f32) void {
    const region = &app.regions[@backingInt(target)];
    const bar = region.bar orelse return;
    const clamped = std.math.clamp(offset, 0, bar.view.limit);
    switch (target) {
        .page => app.scrolls[@backingInt(app.page)].offset = clamped,
        .list => switch (app.page) {
            .versions, .instances => app.first_rows[@backingInt(app.page)] = @intFromFloat(@round(clamped)),
            .logs => {
                app.log_scroll = @intFromFloat(@round(bar.view.limit - clamped));
                app.log_autoscroll = app.log_scroll == 0;
                app.autoscroll_tween.set(if (app.log_autoscroll) 1 else 0);
            },
            .home, .settings => return,
        },
    }
    _ = frame.advanceRail(&region.rail, .scroll, nowMs(), app.motion_mode);
    app.hot = null;
    app.invalidate();
}

fn scrollBy(app: *App, target: ScrollTarget, distance: f32) bool {
    const region = &app.regions[@backingInt(target)];
    const bar = region.bar orelse return false;
    const pos = switch (target) {
        .page => app.scrolls[@backingInt(app.page)].offset,
        .list => if (app.page == .logs) bar.view.limit - @as(f32, @floatFromInt(app.log_scroll)) else @as(f32, @floatFromInt(app.first_rows[@backingInt(app.page)])),
    };
    const wanted = std.math.clamp(pos + distance, 0, bar.view.limit);
    if (pos == wanted) return false;
    setScrollOffset(app, target, wanted);
    return true;
}

fn releaseScrollDrag(app: *App) void {
    if (app.scroll_drag == null) return;
    app.scroll_drag = null;
    if (c.GetCapture() == app.hwnd) _ = c.ReleaseCapture();
    app.invalidate();
}

fn flyoutKey(app: *App, vk: usize) void {
    if (app.flyout_tween.to == 0) return;
    const count = app.flyoutCount();
    if (count == 0 or vk == c.VK_ESCAPE or vk == c.VK_TAB) {
        app.closeFlyout();
        app.invalidate();
        return;
    }
    const cursor = app.flyout_cursor orelse app.flyout_first;
    const next = switch (vk) {
        c.VK_RETURN, c.VK_SPACE => return app.commitFlyout(cursor),
        c.VK_UP => cursor -| 1,
        c.VK_DOWN => @min(count - 1, cursor + 1),
        c.VK_HOME => 0,
        c.VK_END => count - 1,
        else => return,
    };
    if (app.keyboard == null) app.keyboard = switch (app.flyout) {
        .nav_style => .nav_style,
        .nav_more => .nav_more,
        .version => .version,
        .java => .java_pick,
        .instance_java => .instance_java_pick,
        .none => return,
    };
    if (next != cursor) feedback.request(&app.sounds, .focus);
    app.flyout_cursor = next;
    app.invalidate();
}

const Choice = struct { key: l10n.Key, hit: Hit };
const ChoiceRow = struct { label: l10n.Key, label_width: f32, rect: Rect, selected: Hit };

fn paintChoices(app: *App, row: ChoiceRow, entries: anytype) void {
    const u = app.scale;
    const area = row.rect;
    const label: Rect = .{ .x = area.x, .y = area.y, .w = row.label_width, .h = area.h };
    app.formLabel(&app.renderer, label, l10n.text(app.lang, row.label), u);
    var choices: [entries.len]widgets.RadioChoice = undefined;
    for (&choices, entries) |*choice, entry| {
        choice.* = .{ .label = l10n.text(app.lang, entry.key), .selected = App.sameHit(row.selected, entry.hit), .state = .{
            .hovered = App.sameHit(app.hot, entry.hit),
            .pressed = App.sameHit(app.pressed, entry.hit),
        } };
    }
    widgets.radioRow(&app.renderer, &app.theme, .{ .x = label.right(), .y = area.y, .w = area.w - label.w, .h = area.h }, &choices, u);
    for (choices, entries) |choice, entry| app.pushHit(choice.rect, entry.hit);
}

fn captionButton(hit: ?Hit) ?title_bar.Button {
    return switch (hit orelse return null) {
        .back => .back,
        .hamburger => .hamburger,
        .cap_min => .minimize,
        .cap_max => .maximize,
        .cap_close => .close,
        else => null,
    };
}

fn menuIndex(hit: ?Hit) ?usize {
    return switch (hit orelse return null) {
        .nav => |page| @backingInt(page),
        else => null,
    };
}

/// Maps application destinations and commands to the shared controls. No control owns a Page.
fn paintShell(app: *App, size: App.Size, now: i64) void {
    const u = app.scale;
    const r = &app.renderer;
    const style: nav.Style = switch (app.config.settings.nav_style) {
        .left => .left,
        .top => .top,
    };
    const bar = title_bar.paint(r, &app.theme, &app.title_state, .{
        .title = "EzMinecraftLauncher",
        .logo = app_logo_bgra,
        .width = size.w,
        .scale = u,
        .back = app.history.items.len > 0,
        .hamburger = style == .left,
        .active = app.active,
        .maximized = app.maximized,
        .motion = app.motion_mode,
        .now_ms = now,
        .hot = captionButton(app.hot),
        .pressed = captionButton(app.pressed),
    });
    for (bar.targets[0..bar.count]) |target| app.pushHit(target.rect, switch (target.button) {
        .back => .back,
        .hamburger => .hamburger,
        .minimize => .cap_min,
        .maximize => .cap_max,
        .close => .cap_close,
    });
    if (app.menu_scale != u or app.menu_lang != app.lang) {
        for (nav_pages, &app.menu) |page, *item| {
            item.* = .{ .label = page.title(app.lang), .icon = page.icon(), .role = if (page == footer_page) .footer else .primary };
        }
        app.menu_lang = app.lang;
        app.menu_scale = u;
        nav.measure(r, &app.menu, u);
    }
    app.menu[@backingInt(footer_page)].spin = anim.icon.gear.fraction(app.gear, now, app.motion_mode);
    const top = @round(title_bar.height * u);
    const bounds = Rect{ .x = 0, .y = top, .w = size.w, .h = @max(0, size.h - top) };
    const layout = nav.arrange(&app.navigation, .{
        .bounds = bounds,
        .scale = u,
        .style = style,
        .selected = @backingInt(app.page),
        .now_ms = now,
        .motion = app.motion_mode,
    }, &app.menu);
    paintPageFrame(app, layout.surface, now);
    var buf: [64]u8 = undefined;
    nav.paint(r, &app.theme, &app.navigation, .{
        .items = &app.menu,
        .layout = layout,
        .now_ms = now,
        .hovered = menuIndex(app.hot),
        .pressed = menuIndex(app.pressed),
        .focused = menuIndex(app.keyboard),
        .more = .{ .hovered = App.sameHit(app.hot, .nav_more), .pressed = App.sameHit(app.pressed, .nav_more), .focused = App.sameHit(app.keyboard, .nav_more) },
        .footer_note = l10n.footerInstalled(&buf, app.lang, app.version_ids.items.len),
    });
    if (!app.flyoutOpen() and app.pressed == null) {
        const target: ?nav.Hint = if (app.hover_tip) |hit| switch (hit) {
            .nav => |page| .{ .item = @backingInt(page) },
            .nav_more => .{ .more = l10n.text(app.lang, .nav_more) },
            else => null,
        } else null;
        if (target) |key| {
            if (nav.hint(layout, &app.menu, key)) |tip| ui.flyout.paintTip(r, &app.theme, tip, bounds, u);
        }
    }
    if (nav.isOverlayOpen(&app.navigation) or layout.overlay) {
        app.pushHit(bounds, .dismiss_pane);
        app.pushHit(layout.pane, .pane);
    }
    app.more_rect = layout.more;
    if (layout.overlay and !nav.isOverlayOpen(&app.navigation)) return;
    for (nav_pages, &app.menu) |page, item| {
        if (page == footer_page) {
            if (layout.more) |rect| app.pushHit(rect, .nav_more);
        }
        const rect = item.rect orelse continue;
        app.pushHit(rect, .{ .nav = page });
    }
}

fn paintPageFrame(app: *App, surface: frame.Surface, now: i64) void {
    const u = app.scale;
    const r = &app.renderer;
    const p = &app.theme.palette;
    const visible = surface.inner.rect;
    if (visible.w <= 0 or visible.h <= 0) return;
    frame.begin(r, &app.theme, surface);
    defer frame.end(r);
    const motion = frame.sample(app.transition, now, app.motion_mode);
    if (motion.phase == .settled) {
        app.transition = null;
        app.transition_from = null;
    }
    if (motion.alpha <= 0.002) return;
    const fading = motion.alpha < 1;
    if (fading) draw.pushOpacity(r, motion.alpha);
    defer if (fading) draw.popOpacity(r);
    const outgoing = motion.phase == .outgoing;
    const page = if (outgoing) app.transition_from orelse return else app.page;
    const padding = if (visible.w < 600 * u) 16 * u else 24 * u;
    var content = visible.inset(padding);
    content.y += motion.offset * u;
    if (content.w <= 0 or content.h <= 56 * u) return;
    const title = Rect{ .x = content.x, .y = content.y + 4 * u, .w = content.w * 0.5, .h = 44 * u };
    widgets.label(r, &app.theme, title, page.title(app.lang), tokens.typography.title, theme_mod.color(p.text_primary), u, .left);
    if (content.w >= 440 * u) {
        const sub = Rect{ .x = title.right(), .y = title.y, .w = title.w, .h = title.h };
        widgets.label(r, &app.theme, sub, page.subtitle(app.lang), tokens.typography.body, theme_mod.color(p.text_tertiary), u, .right);
    }
    var body = Rect{ .x = content.x, .y = content.y + 56 * u, .w = content.w, .h = content.h - 56 * u };
    const extent = switch (page) {
        .home => 376 * u,
        .versions, .instances => layouts.masterDetail(body, u).extent,
        .settings => layouts.settings(body, u).extent,
        .logs => 180 * u,
    };
    const scroll = &app.scrolls[@backingInt(page)];
    scroll.* = frame.scroll(scroll.offset, body.h / u, extent / u);
    const viewport = Rect{ .x = visible.x, .y = body.y - 2 * u, .w = visible.w, .h = body.h + 4 * u };
    const clip = draw.intersection(viewport, visible);
    body.y -= scroll.offset * u;
    body.h = @max(body.h, extent);
    {
        app.hit_suppressed = outgoing;
        app.hit_clip = clip;
        defer {
            app.hit_suppressed = false;
            app.hit_clip = null;
        }
        draw.pushClip(r, clip);
        defer draw.popClip(r);
        app.paintPage(page, u, body);
    }
    const track = Rect{ .x = viewport.right() - 16 * u, .y = viewport.y, .w = 14 * u, .h = viewport.h };
    if (outgoing) {
        if (frame.scrollBar(track, scroll.*, .{ .scale = u })) |bar| widgets.scrollbar(r, &app.theme, bar);
    } else paintScrollBar(app, .page, track, scroll.*);
}

/// Mutate history only for a real navigation, never for a layout/style change.
fn navigate(app: *App, page: Page, direction: frame.Direction) void {
    const now = nowMs();
    const previous = app.page;
    releaseScrollDrag(app);
    if (page == footer_page) app.gear = .{ .spinning = now };
    if (nav.isOverlayOpen(&app.navigation)) nav.toggle(&app.navigation, now, app.motion_mode);
    app.setFocus(.none);
    app.invalidate();
    if (page == previous) return;
    if (direction == .forward) {
        if (app.history.items.len >= 64) _ = app.history.orderedRemove(0);
        app.history.append(app.allocator, previous) catch |err| {
            app.logger.log(.err, "ui", "无法保存导航历史: {s}", .{@errorName(err)});
            return;
        };
    }
    app.page = page;
    app.transition_from = previous;
    app.transition = .{ .direction = direction, .start_ms = now };
    if (app.keyboard != null) app.keyboard = .{ .nav = page };
    switch (page) {
        .settings => app.ensureRuntimes(),
        .instances => app.ensureInstances(),
        .logs => app.ensureLogRing(),
        .home, .versions => {},
    }
}

pub const App = struct {
    allocator: std.mem.Allocator,
    dirs: paths.GameDirs,
    config: config_mod.Config,
    config_path: []const u8 = "",
    launcher_dir: []const u8 = "",
    logger: logging.Logger,
    theme: Theme,
    page: Page = .home,
    hwnd: c.HWND = null,
    /// Resolved UI language: `config.language` with `.system` mapped through
    /// the platform's user default UI language at startup.
    lang: l10n.Lang = .zh_cn,

    title_state: title_bar.State = .{},
    navigation: nav.State = .{},
    menu: [nav_pages.len]nav.Item = undefined,
    menu_scale: f32 = 0,
    menu_lang: ?l10n.Lang = null,
    more_rect: ?Rect = null,
    nav_style_rect: Rect = undefined,
    sounds: feedback.State = .{},
    keyboard: ?Hit = null,
    hit_clip: ?Rect = null,
    scrolls: [nav_pages.len]frame.Scroll = @splat(.{}),
    flyout_cursor: ?usize = null,
    flyout_first: usize = 0,
    /// Window is the foreground window: the top border and title follow.
    active: bool = true,
    maximized: bool = false,
    /// Page history for the back button: every non-back navigation pushes.
    history: std.ArrayListUnmanaged(Page) = .empty,

    // interaction
    hits: std.ArrayListUnmanaged(HitRect) = .empty,
    hot: ?Hit = null,
    hover_tip: ?Hit = null,
    pressed: ?Hit = null,
    focus: Focus = .none,
    caret_on: bool = true,
    caret_at_ms: i64 = 0,
    /// High half of a surrogate pair seen in WM_CHAR, waiting for its low half.
    pending_high_surrogate: ?u16 = null,

    // motion: each animated value rides its own tween; a settled tween costs
    // nothing, so only active ones keep the frame loop invalidating.
    motion_was_running: bool = false,
    gear: anim.icon.gear.State = .idle,
    transition_from: ?Page = null,
    transition: ?frame.Transition = null,
    /// Set while the outgoing page is re-painted; keeps its hit rects out of
    /// the input map during the 150ms hand-over.
    hit_suppressed: bool = false,
    /// Reduced-motion mode: tracks jump to their end value after their delay.
    motion_mode: anim.Mode = .full,
    /// Pointer position in client pixels; WinUI's ScrollBar expands only while
    /// the pointer is over its 12px rail and after a 400ms hover delay.
    pointer: draw.Point = .{ .x = -1, .y = -1 },
    regions: [std.enums.values(ScrollTarget).len]ScrollRegion = @splat(.{}),
    scroll_drag: ?ScrollDrag = null,
    first_rows: [nav_pages.len]usize = @splat(0),
    /// Focus underline growth on the focused field.
    focus_tween: anim.Tween = .{ .from = 0, .to = 0 },
    /// 自动滚动 toggle knob.
    autoscroll_tween: anim.Tween = .{ .from = 1, .to = 1 },
    toggle_size_tween: anim.Tween = .{ .from = 0, .to = 0 },

    // fields
    username: TextField,
    version: TextField,
    game_root: TextField,
    memory: TextField,
    instance_name: TextField,
    instance_jvm: TextField,
    jvm_args: TextField,

    // data
    version_ids: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Instances live on disk; the list is reloaded after every mutation.
    instances: []mcl.instances.Instance = &.{},
    store: ?mcl.instances.Store = null,
    selected_instance: usize = 0,
    /// Selected row on the 版本 page (an index into `version_ids`).
    version_index: usize = 0,
    java_line: []const u8 = "",
    java_major: u32 = 0,
    /// Every Java runtime found on this machine, so the user can pick one.
    runtimes: []java_mod.Runtime = &.{},
    runtime_index: usize = 0,
    /// Mojang runtime download; written by a worker thread, read by the UI.
    java_download: JavaDownload = .{},
    java_worker: ?std.Thread = null,
    /// User-triggered, read-only MFT enumeration; separate from auto-discovery.
    mft_search: MftSearch = .{},
    mft_worker: ?std.Thread = null,
    /// Remote version install on the 版本 page; reuses the launch `progress`
    /// while `running` is true, so `pollWorker` renders its stages unchanged.
    remote_install: RemoteInstall = .{},

    // logging
    /// Allocated on the first visit to the 日志 page: the ring is 100 KiB of
    /// line buffers that an idle launcher never needs, and the same lines are
    /// already on disk.
    log_ring: ?*LogRing = null,
    minimized: bool = false,
    runtimes_loaded: bool = false,
    instances_loaded: bool = false,
    java_req_id: [64]u8 = undefined,
    java_req_id_len: usize = 0,
    java_req_major: ?u32 = null,
    java_req_loaded: bool = false,
    log_scroll: usize = 0,
    log_autoscroll: bool = true,
    log_level: u8 = 1,

    // launch worker
    progress: pipeline.Progress = .{},
    worker: ?std.Thread = null,
    running: bool = false,
    /// True while `running` is a remote version install rather than a launch.
    running_install: bool = false,
    game_pid: u32 = 0,
    /// Index of the instance the current launch came from (maxInt when the
    /// first launch ran without an instance).
    running_instance: usize = std.math.maxInt(usize),
    last_stage: pipeline.Stage = .idle,
    last_event_serial: u32 = 0,
    detail_buf: [512]u8 = undefined,
    detail_len: usize = 0,

    /// Owned window + D3D11/DirectComposition surface. The renderer paints into
    /// its swapchain, so the two live and die together.
    composition: host.Composition = undefined,
    renderer: draw.Renderer = undefined,
    has_renderer: bool = false,
    recovering_device: bool = false,
    dirty: bool = true,
    scale: f32 = 1,
    mica: bool = false,
    memory_label_buf: [24]u8 = undefined,
    java_line_buf: [96]u8 = undefined,

    // ComboBox flyout: which dropdown is open, its animation, and the anchor
    // rects recorded by the last paint (the flyout hangs off them).
    flyout: Flyout = .none,
    flyout_tween: anim.Tween = .{ .from = 0, .to = 0 },
    flyout_anchor: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    version_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    java_pick_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    instance_java_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    const design_width: f32 = (nav.Dimensions{}).expanded_at;
    const design_height: f32 = 680;
    // ------------------------------------------------------------------- lifecycle

    fn launcherDir(allocator: std.mem.Allocator) ![]u8 {
        return mcl.paths.launcherDataDirForSelf(allocator);
    }

    fn createSurface(self: *App) !void {
        const size = self.clientSize();
        self.composition = try host.Composition.init(self.hwnd, @intFromFloat(size.w), @intFromFloat(size.h));
        errdefer self.composition.deinit();
        self.renderer = try draw.init(&self.composition);
        self.has_renderer = true;
    }

    fn releaseSurface(self: *App) void {
        if (!self.has_renderer) return;
        self.has_renderer = false;
        draw.deinit(&self.renderer);
        self.composition.deinit();
    }

    fn recoverSurface(self: *App, err: anyerror) void {
        self.logger.log(.err, "app", "D3D11 绘制失败: {s}", .{@errorName(err)});
        // Retry one lost device, not an endless series of failed Presents.
        if (err != error.DeviceLost or self.recovering_device) {
            c.PostQuitMessage(1);
            return;
        }
        self.recovering_device = true;
        self.releaseSurface();
        self.createSurface() catch |init_error| {
            self.logger.log(.err, "app", "重建设备失败: {s}", .{@errorName(init_error)});
            c.PostQuitMessage(1);
            return;
        };
        self.invalidate();
    }

    fn syncSurfaceSize(self: *App) void {
        if (!self.has_renderer or self.minimized) return;
        const size = self.clientSize();
        const w: u32 = @intFromFloat(size.w);
        const h: u32 = @intFromFloat(size.h);
        if (w == self.composition.width and h == self.composition.height) return;
        draw.beforeResize(&self.renderer);
        self.composition.resize(w, h) catch |err| return self.recoverSurface(err);
        draw.afterResize(&self.renderer, &self.composition) catch |err| self.recoverSurface(err);
    }

    // ------------------------------------------------------------------ motion

    fn setFocus(self: *App, focus: Focus) void {
        const changed = !std.meta.eql(self.focus, focus);
        self.focus = focus;
        const now = nowMs();
        self.caret_at_ms = now;
        self.caret_on = true;
        if (!changed) return;
        self.focus_tween = .{ .from = 0, .to = 0 };
        if (focus != .none) self.focus_tween.begin(now, 0, 1, self.motionMs(anim.fast_ms), .fast_out_slow_in);
    }

    fn textBoxState(self: *const App, comptime field: Focus) widgets.TextBoxState {
        const focused = std.meta.eql(self.focus, field);
        return .{
            .focused = focused,
            .focus_p = if (focused) self.focus_tween.value(nowMs()) else 0,
            .hovered = sameHit(self.hot, @unionInit(Hit, @tagName(field), {})),
            .caret_visible = focused and self.active and self.caret_on,
            .text_right = if (field == .memory) 56 * self.scale else 0,
        };
    }

    /// Motion durations collapse to a single frame when Windows is asked to
    /// minimise animation; sampling already snaps via motion_mode.
    fn motionMs(self: *const App, ms: i64) i64 {
        return if (self.motion_mode == .reduced) 0 else ms;
    }

    /// Opening a flyout transfers keyboard input from its source control.
    fn openFlyout(self: *App, flyout: Flyout, anchor: Rect) void {
        const now_ms = nowMs();
        self.closeFlyout();
        self.flyout = flyout;
        self.flyout_anchor = anchor;
        self.flyout_first = 0;
        self.flyout_cursor = self.flyoutSelectedIndex() orelse 0;
        self.setFocus(.none);
        feedback.request(&self.sounds, .show);
        self.invalidate();
        self.flyout_tween.begin(now_ms, 0, 1, self.motionMs(anim.popup.open_track.duration_ms), .fast_out_slow_in);
    }

    fn closeFlyout(self: *App) void {
        if (self.flyout == .none or self.flyout_tween.to == 0) return;
        feedback.request(&self.sounds, .hide);
        self.flyout_tween.begin(nowMs(), self.flyout_tween.value(nowMs()), 0, self.motionMs(anim.popup.close_track.duration_ms), .fast_out_slow_in);
    }

    fn flyoutOpen(self: *const App) bool {
        return self.flyout != .none and self.flyout_tween.to != 0;
    }

    fn flyoutAnimating(self: *const App, now_ms: i64) bool {
        if (self.flyout == .none) return false;
        return !self.flyout_tween.settled(now_ms);
    }

    /// How many options the open flyout shows.
    fn flyoutCount(self: *const App) usize {
        return switch (self.flyout) {
            .nav_style => 2,
            .nav_more => blk: {
                var n: usize = 0;
                for (self.menu) |item| {
                    if (item.role == .primary and item.rect == null) n += 1;
                }
                break :blk n;
            },
            .version => self.version_ids.items.len,
            .java => @as(usize, 1) + self.runtimes.len,
            .instance_java => @as(usize, 1) + self.runtimes.len,
            .none => 0,
        };
    }

    /// Index of the currently-selected option, or none when nothing matches.
    fn flyoutSelectedIndex(self: *App) ?usize {
        return switch (self.flyout) {
            .nav_style => if (self.config.settings.nav_style == .left) 0 else 1,
            .nav_more => null,
            .version => blk: {
                const text = self.version.slice();
                for (self.version_ids.items, 0..) |id, i| {
                    if (std.mem.eql(u8, id, text)) break :blk i;
                }
                break :blk null;
            },
            .java => self.runtime_index,
            .instance_java => self.instanceJavaListIndex(),
            .none => null,
        };
    }

    /// Which instance-java picker index matches the instance's custom path,
    /// or null when it follows the global selection.
    fn instanceJavaListIndex(self: *App) ?usize {
        const inst = self.selectedInstance() orelse return null;
        if (inst.java_path.len == 0) return 0;
        for (self.runtimes, 0..) |rt, i| {
            if (std.mem.eql(u8, rt.path, inst.java_path)) return i + 1;
        }
        return null;
    }

    /// Text for one flyout row, bound to a stable static buffer per call site.
    fn flyoutOptionText(self: *App, index: usize) []const u8 {
        switch (self.flyout) {
            .nav_style => return l10n.text(self.lang, if (index == 0) .nav_style_left else .nav_style_top),
            .nav_more => if (nav.overflowIndex(&self.menu, index)) |i| return self.menu[i].label,
            .version => {
                if (index < self.version_ids.items.len) return self.version_ids.items[index];
            },
            .java, .instance_java => {
                if (index == 0) return l10n.text(self.lang, .follow_global);
                const i = index - 1;
                if (i < self.runtimes.len) return self.runtimeShortLabel(i);
            },
            .none => {},
        }
        return "";
    }

    /// Short runtime label: display version + drive tail of the path.
    fn runtimeShortLabel(self: *App, index: usize) []const u8 {
        if (index >= self.runtimes.len) return "";
        const rt = self.runtimes[index];
        const tail_len: usize = 40;
        const path = rt.path;
        const start = if (path.len > tail_len) path.len - tail_len else 0;
        const line = std.fmt.bufPrint(&self.java_line_buf, "Java {d} · …{s}", .{ rt.major, path[start..] }) catch return "";
        return line;
    }

    /// ToggleSwitch knob size: 12 DIP at rest, 14 on hover, 17x14 pressed, over
    /// 83ms (the knob translation itself is a zero-duration jump in WinUI).
    fn toggleExpand(self: *const App, now: i64) f32 {
        return self.toggle_size_tween.value(now);
    }

    fn tickToggle(self: *App, now: i64) void {
        const active = sameHit(self.hot, .log_autoscroll) or sameHit(self.pressed, .log_autoscroll) or
            sameHit(self.hot, .element_sound) or sameHit(self.pressed, .element_sound);
        const wanted: f32 = if (active) 1.0 else 0.0;
        if (wanted != self.toggle_size_tween.to) {
            self.toggle_size_tween.begin(now, self.toggle_size_tween.value(now), wanted, self.motionMs(anim.faster_ms), .fast_out_slow_in);
        }
    }

    /// Frameless since the custom top bar: the whole window rect is client area,
    /// so the outer size is the design size directly.
    fn resizeToDesignSize(hwnd: c.HWND) void {
        const dpi = draw.windowDpi(hwnd);
        const scale: f32 = @as(f32, @floatFromInt(dpi)) / 96.0;

        var width: c_int = @intFromFloat(App.design_width * scale);
        var height: c_int = @intFromFloat(App.design_height * scale);

        var window_rect: c.RECT = undefined;
        var work: c.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        if (c.GetWindowRect(hwnd, &window_rect) != 0) {
            work.right = window_rect.right;
            work.bottom = window_rect.bottom;
        }
        if (c.SystemParametersInfoW(c.SPI_GETWORKAREA, 0, &work, 0) != 0) {
            width = @min(width, work.right - work.left);
            height = @min(height, work.bottom - work.top);
        }

        const x = @divTrunc((work.right - work.left) - width, 2) + work.left;
        const y = @divTrunc((work.bottom - work.top) - height, 2) + work.top;

        _ = c.SetWindowPos(
            hwnd,
            null,
            x,
            y,
            width,
            height,
            c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_FRAMECHANGED,
        );
    }

    fn shutdown(self: *App) void {
        if (self.mft_worker) |thread| {
            self.mft_search.cancel_requested.store(true, .release);
            thread.join();
            self.mft_worker = null;
        }
        if (self.mft_search.has_result) {
            mft.deinitResult(self.allocator, &self.mft_search.result);
            self.mft_search.has_result = false;
        }
        self.saveConfig();
        freeAppResources(self);
    }

    fn freeAppResources(self: *App) void {
        logging.global = null;
        self.history.deinit(self.allocator);
        self.logger.deinit();
        self.releaseSurface();
        mcl.instances.Store.freeList(self.allocator, self.instances);
        if (self.runtimes.len > 0) java_mod.freeRuntimes(self.allocator, self.runtimes);
        if (self.java_line.len > 0) self.allocator.free(self.java_line);
        if (self.store) |*store| store.deinit();
        for (self.version_ids.items) |id| self.allocator.free(id);
        self.version_ids.deinit(self.allocator);
        self.hits.deinit(self.allocator);
        if (self.log_ring) |ring| self.allocator.destroy(ring);
        self.progress.deinit(self.allocator);
        self.dirs.deinit();
        self.config.deinit(self.allocator);
        self.allocator.free(self.config_path);
        self.allocator.free(self.launcher_dir);
    }

    fn setConfigString(self: *App, field: *[]const u8, value: []const u8) void {
        if (std.mem.eql(u8, field.*, value)) return;
        const copy = self.allocator.dupe(u8, value) catch return;
        if (field.*.len > 0) self.allocator.free(field.*);
        field.* = copy;
    }

    /// Adds a name to `[auth].offline_usernames` (schema: unique string array,
    /// "storage for the offline accounts"). Already-present names stay put.
    fn upsertOfflineUsername(self: *App, name: []const u8) void {
        if (name.len == 0) return;
        for (self.config.auth.offline_usernames) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        const copy = self.allocator.dupe(u8, name) catch return;
        const grown = self.allocator.alloc([]const u8, self.config.auth.offline_usernames.len + 1) catch {
            self.allocator.free(copy);
            return;
        };
        @memcpy(grown[0..self.config.auth.offline_usernames.len], self.config.auth.offline_usernames);
        grown[grown.len - 1] = copy;
        if (self.config.auth.offline_usernames.len > 0) {
            self.allocator.free(self.config.auth.offline_usernames);
        }
        self.config.auth.offline_usernames = grown;
    }

    fn saveConfig(self: *App) void {
        self.setConfigString(&self.config.auth.selected_offline_username, self.username.slice());
        self.upsertOfflineUsername(self.username.slice());
        self.config.settings.theme = switch (self.theme.request) {
            .system => .system,
            .light => .light,
            .dark => .dark,
        };
        // `self.config.properties.language` already holds the request (`.system` included);
        // only `self.lang` is resolved, so there is nothing to write back here.
        self.config.setActiveRoot(self.allocator, self.dirs.root) catch |err| {
            self.logger.log(.warn, "config", "游戏目录写入失败: {s}", .{@errorName(err)});
        };
        if (self.memory.toInt()) |value| {
            self.config.jvm.mem = std.math.cast(u16, value) orelse config_mod.max_memory_mb;
        }
        self.config.settings.log_level = @fromBackingInt(@intCast(@min(self.log_level, 3)));
        // Only trust the list once it has been loaded; otherwise this would write
        // an empty selection over the stored one.
        if (self.instances_loaded) {
            if (self.selectedInstance()) |inst| {
                self.setConfigString(&self.config.launcher.selected_instance, inst.id);
            }
        }
        config_mod.save(self.allocator, self.config, self.config_path) catch |err| {
            self.logger.log(.warn, "config", "保存配置失败: {s}", .{@errorName(err)});
        };
    }

    fn resetMemoryField(self: *App) !void {
        var buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}", .{self.config.jvm.mem});
        self.memory.set(text);
    }

    /// Major version the currently typed version id asks for, if the JSON can be
    /// parsed. Used to pick the right runtime instead of "whatever comes first".
    /// `javaVersion.majorVersion` of the version in the version field. Parsing the
    /// version JSON is a ~200 KiB read plus a full parse, and paint paths ask for
    /// this several times per frame, so the answer is cached until the field
    /// changes.
    fn requiredJavaMajor(self: *App) ?u32 {
        const id = self.version.slice();
        if (id.len == 0) return null;

        if (self.java_req_loaded and id.len == self.java_req_id_len and
            std.mem.eql(u8, self.java_req_id[0..id.len], id))
        {
            return self.java_req_major;
        }

        const major = self.readRequiredJavaMajor(id);
        self.java_req_loaded = true;
        self.java_req_id_len = @min(id.len, self.java_req_id.len);
        @memcpy(self.java_req_id[0..self.java_req_id_len], id[0..self.java_req_id_len]);
        self.java_req_major = major;
        return major;
    }

    fn readRequiredJavaMajor(self: *App, id: []const u8) ?u32 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();

        const path = self.dirs.versionJson(id) catch return null;
        defer self.dirs.allocator.free(path);

        const raw = mcl.io_fs.cwd().readFileAlloc(arena_state.allocator(), path, 8 * 1024 * 1024) catch return null;
        const parsed = mcl.version.parse(arena_state.allocator(), raw) catch return null;
        return parsed.java_major;
    }

    fn memoryLabel(self: *App) []const u8 {
        const value = self.memory.toInt() orelse self.config.jvm.mem;
        return std.fmt.bufPrint(&self.memory_label_buf, "{d} MB", .{value}) catch "2048 MB";
    }

    /// New instances default to a release build when one is installed; snapshots
    /// are still selectable, but they usually lack a client jar and make a poor
    /// first impression.
    fn preferredVersionId(self: *App) []const u8 {
        for (self.version_ids.items) |id| {
            if (std.mem.indexOf(u8, id, "snapshot") == null and
                std.mem.indexOf(u8, id, "pre") == null and
                std.mem.indexOf(u8, id, "Fabric") == null)
            {
                return id;
            }
        }
        return if (self.version_ids.items.len > 0) self.version_ids.items[0] else "";
    }

    fn selectedInstance(self: *App) ?*mcl.instances.Instance {
        if (self.instances.len == 0) return null;
        return &self.instances[@min(self.selected_instance, self.instances.len - 1)];
    }

    /// Opens the selected instance's isolated game directory in Explorer.
    fn openInstanceFolder(self: *App) void {
        self.ensureInstances();
        const inst = self.selectedInstance() orelse return;
        const dir = inst.minecraftDir(self.allocator, self.store.?.root) catch return;
        defer self.allocator.free(dir);
        if (system.openPath(dir)) {
            self.logger.log(.info, "instances", "打开实例目录 {s}", .{dir});
        } else {
            self.logger.log(.warn, "instances", "无法打开实例目录 {s}", .{dir});
        }
    }

    /// Opens the selected version directory in Explorer.
    fn openVersionFolder(self: *App) void {
        if (self.version_ids.items.len == 0) return;
        const id = self.version_ids.items[@min(self.version_index, self.version_ids.items.len - 1)];
        const dir = self.dirs.versionDir(id) catch return;
        defer self.dirs.allocator.free(dir);
        if (system.openPath(dir)) {
            self.logger.log(.info, "versions", "打开版本目录 {s}", .{dir});
        } else {
            self.logger.log(.warn, "versions", "无法打开版本目录 {s}", .{dir});
        }
    }

    /// Re-reads `instances/` and keeps the selection on the configured instance.
    /// Called at startup and after every create/delete.
    fn reloadInstances(self: *App) void {
        mcl.instances.Store.freeList(self.allocator, self.instances);
        self.instances = &.{};

        const store = if (self.store) |*s| s else return;

        self.instances = store.list(self.allocator) catch |err| {
            self.logger.log(.warn, "instances", "读取实例失败: {s}", .{@errorName(err)});
            return;
        };

        // First run: seed one instance for the newest installed version so the
        // 主页 launch button works out of the box.
        if (self.instances.len == 0 and self.version_ids.items.len > 0) {
            const seed_version = self.preferredVersionId();
            var created = store.create(self.allocator, l10n.text(self.lang, .default_instance_name), seed_version) catch |err| {
                self.logger.log(.warn, "instances", "创建默认实例失败: {s}", .{@errorName(err)});
                return;
            };
            created.deinit(self.allocator);
            self.instances = store.list(self.allocator) catch |err| {
                self.logger.log(.warn, "instances", "读取实例失败: {s}", .{@errorName(err)});
                return;
            };
            self.logger.log(.info, "instances", "已创建默认实例（{s}）", .{seed_version});
        }

        self.selected_instance = 0;
        if (self.config.launcher.selected_instance.len > 0) {
            for (self.instances, 0..) |inst, index| {
                if (std.mem.eql(u8, inst.id, self.config.launcher.selected_instance)) {
                    self.selected_instance = index;
                    break;
                }
            }
        }
        if (self.selectedInstance()) |inst| {
            self.version.set(inst.version_id);
            self.instance_name.set(inst.name);
            self.instance_jvm.set(inst.jvm_args);
            self.setConfigString(&self.config.launcher.selected_instance, inst.id);
        }
    }

    /// Renames the selected instance to whatever its name field now holds.
    fn renameSelectedInstance(self: *App) void {
        const store = if (self.store) |*s| s else return;
        const inst = self.selectedInstance() orelse return;
        const name = std.mem.trim(u8, self.instance_name.slice(), " \t");
        if (name.len == 0 or std.mem.eql(u8, name, inst.name)) {
            self.instance_name.set(inst.name);
            self.invalidate();
            return;
        }
        self.allocator.free(inst.name);
        inst.name = self.allocator.dupe(u8, name) catch {
            inst.name = self.allocator.dupe(u8, l10n.text(self.lang, .default_instance_fallback)) catch return;
            return;
        };
        store.save(self.allocator, inst) catch |err| {
            self.logger.log(.err, "instances", "重命名失败: {s}", .{@errorName(err)});
            var detail_buf: [512]u8 = undefined;
            self.setDetailText(l10n.detailRenameFailed(&detail_buf, self.lang, @errorName(err)));
            return;
        };
        self.logger.log(.info, "instances", "实例 {s} 改名为 {s}", .{ inst.id, inst.name });
        self.invalidate();
    }

    /// 实例级 JVM 参数：空字符串表示沿用全局设置。
    fn saveSelectedJvmArgs(self: *App) void {
        const store = if (self.store) |*s| s else return;
        const inst = self.selectedInstance() orelse return;
        const args = std.mem.trim(u8, self.instance_jvm.slice(), " \t");
        if (std.mem.eql(u8, args, inst.jvm_args)) return;
        const replacement = self.allocator.dupe(u8, args) catch return;
        self.allocator.free(inst.jvm_args);
        inst.jvm_args = replacement;
        store.save(self.allocator, inst) catch |err| {
            self.logger.log(.err, "instances", "保存 JVM 参数失败: {s}", .{@errorName(err)});
            return;
        };
        self.logger.log(.info, "instances", "实例 {s} 的 JVM 参数：{s}", .{ inst.id, if (args.len == 0) "（沿用全局）" else args });
        self.invalidate();
    }

    /// Creates an instance for the version currently typed on 主页.
    fn createInstance(self: *App) void {
        self.ensureInstances();
        const store = if (self.store) |*s| s else return;
        const version_id = self.version.slice();
        if (version_id.len == 0) {
            self.setDetailText(l10n.text(self.lang, .detail_need_version));
            return;
        }
        var created = store.create(self.allocator, version_id, version_id) catch |err| {
            self.logger.log(.err, "instances", "创建实例失败: {s}", .{@errorName(err)});
            var detail_buf: [512]u8 = undefined;
            self.setDetailText(l10n.detailCreateFailed(&detail_buf, self.lang, @errorName(err)));
            return;
        };
        defer created.deinit(self.allocator);
        self.logger.log(.info, "instances", "已创建实例 {s}（{s}）", .{ created.id, version_id });
        self.setConfigString(&self.config.launcher.selected_instance, created.id);
        const id = self.allocator.dupe(u8, created.id) catch "";
        defer if (id.len > 0) self.allocator.free(id);
        self.reloadInstances();
        self.saveConfig();
        self.invalidate();
    }

    // ---- lazily loaded page state -------------------------------------------
    //
    // Only the home page is built up front: every other page pulls its data the
    // first time it is opened, so an idle window holds just the config, the
    // version list and one Java probe.

    /// The 日志 page owns a 400-line ring (100 KiB of line buffers). A launcher
    /// that never shows that page should not pay for it, so the ring is created on
    /// first paint and seeded from the log file — opening the page late still shows
    /// the startup lines instead of an empty box.
    fn ensureLogRing(self: *App) void {
        if (self.log_ring != null) return;
        const ring = self.allocator.create(LogRing) catch return;
        ring.* = .{};
        self.log_ring = ring;
        self.seedLogRingFromFile(ring);
    }

    /// Rewrites a log line taken from the file (`YYYY-MM-DD HH:MM:SS.mmm LEVEL …`,
    /// written in UTC) so the clock reads local time. Lines that do not start with
    /// such a timestamp are returned untouched.
    fn localizeSeededLine(line: []const u8, buf: []u8) []const u8 {
        const stamp_ms = logfmt.parseStamp(line) orelse return line;
        var clock_buf: [16]u8 = undefined;
        const clock = localClock(&clock_buf, stamp_ms);
        return std.fmt.bufPrint(buf, "{s}{s}", .{ clock, line[19..] }) catch line;
    }

    fn seedLogRingFromFile(self: *App, ring: *LogRing) void {
        const path = std.fs.path.join(self.allocator, &.{ self.launcher_dir, "launcher.log" }) catch return;
        defer self.allocator.free(path);

        const file = mcl.io_fs.cwd().openFile(path, .{}) catch return;
        defer file.close();
        const size = file.getEndPos() catch return;
        const max_tail: u64 = 64 * 1024;
        const start = if (size > max_tail) size - max_tail else 0;
        file.seekTo(start) catch return;
        const data = file.readToEndAlloc(self.allocator, max_tail) catch return;
        defer self.allocator.free(data);

        var first = start != 0;
        var iterator = std.mem.splitScalar(u8, data, '\n');
        while (iterator.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (first) {
                first = false;
                continue;
            }
            if (line.len == 0) continue;
            var seeded_buf: [LogRing.line_len]u8 = undefined;
            ring.push(localizeSeededLine(line, &seeded_buf));
        }
    }

    fn logCount(self: *App) usize {
        const ring = self.log_ring orelse return 0;
        return ring.count;
    }

    fn logLine(self: *App, index: usize) []const u8 {
        const ring = self.log_ring orelse return "";
        return ring.get(index);
    }

    /// Instance metadata is one JSON file per instance; load it when a page or a
    /// launch actually needs it.
    fn ensureInstances(self: *App) void {
        if (self.instances_loaded) return;
        self.instances_loaded = true;
        self.reloadInstances();
    }

    fn saveSelectedInstance(self: *App) void {
        const store = if (self.store) |*s| s else return;
        const inst = self.selectedInstance() orelse return;
        store.save(self.allocator, inst) catch |err| {
            self.logger.log(.err, "instances", "保存实例 {s} 失败: {s}", .{ inst.id, @errorName(err) });
        };
        self.invalidate();
    }

    /// 内存: 0 means "inherit the global value"; stepping pins it for this instance.
    fn instanceMemoryStep(self: *App, delta: i32) void {
        const inst = self.selectedInstance() orelse return;
        const current: i32 = @intCast(if (inst.memory_mb > 0) inst.memory_mb else self.config.jvm.mem);
        const next: u32 = @intCast(std.math.clamp(current + delta * 512, 512, 65536));
        inst.memory_mb = next;
        self.logger.log(.info, "instances", "{s} 内存设为 {d} MB", .{ inst.id, next });
        self.saveSelectedInstance();
    }

    fn instanceToggleCheck(self: *App) void {
        const inst = self.selectedInstance() orelse return;
        inst.check_assets = !inst.check_assets;
        self.logger.log(.info, "instances", "{s} 资源校验: {s}", .{ inst.id, if (inst.check_assets) "开" else "关" });
        self.saveSelectedInstance();
    }

    fn deleteSelectedInstance(self: *App) void {
        self.ensureInstances();
        const store = if (self.store) |*s| s else return;
        const inst = self.selectedInstance() orelse return;
        const id_copy = self.allocator.dupe(u8, inst.id) catch return;
        defer self.allocator.free(id_copy);
        store.remove(self.allocator, id_copy) catch |err| {
            self.logger.log(.err, "instances", "删除实例失败: {s}", .{@errorName(err)});
            var detail_buf: [512]u8 = undefined;
            self.setDetailText(l10n.detailDeleteFailed(&detail_buf, self.lang, @errorName(err)));
            return;
        };
        self.logger.log(.info, "instances", "已删除实例 {s}", .{id_copy});
        self.setConfigString(&self.config.launcher.selected_instance, "");
        self.reloadInstances();
        self.saveConfig();
        self.invalidate();
    }

    /// Clones the selected instance, game directory included, and selects the copy.
    ///
    /// This is the cheap way to try a mod configuration: the original keeps running
    /// untouched, the copy carries the same saves and the same JVM overrides.
    fn duplicateSelectedInstance(self: *App) void {
        self.ensureInstances();
        const store = if (self.store) |*s| s else return;
        const inst = self.selectedInstance() orelse return;

        var name_buf: [192]u8 = undefined;
        const name = self.allocator.dupe(u8, l10n.instanceCopy(&name_buf, self.lang, inst.name)) catch return;
        defer self.allocator.free(name);

        var copy = store.duplicate(self.allocator, inst.id, name) catch |err| {
            self.logger.log(.err, "instances", "复制实例失败: {s}", .{@errorName(err)});
            var detail_buf: [512]u8 = undefined;
            self.setDetailText(l10n.detailDuplicateFailed(&detail_buf, self.lang, @errorName(err)));
            return;
        };
        defer copy.deinit(self.allocator);

        const new_id = self.allocator.dupe(u8, copy.id) catch return;
        defer self.allocator.free(new_id);

        self.logger.log(.info, "instances", "已复制实例 {s} → {s}", .{ inst.id, new_id });
        self.setConfigString(&self.config.launcher.selected_instance, new_id);
        self.reloadInstances();
        self.saveConfig();
        self.invalidate();
    }

    /// Re-scans every Java runtime installed on this machine. `[jvm].paths`
    /// seeds the list first (previously found runtimes, schema "storage for
    /// pre-found JREs"); the full environment scan runs on top of it.
    fn reloadRuntimes(self: *App) void {
        if (self.runtimes.len > 0) {
            java_mod.freeRuntimes(self.allocator, self.runtimes);
            self.runtimes = &.{};
        }

        var merged: std.ArrayListUnmanaged(java_mod.Runtime) = .empty;
        defer {
            for (merged.items) |runtime| self.allocator.free(runtime.path);
            merged.deinit(self.allocator);
        }

        for (self.config.jvm.paths) |path| {
            const detected = java_mod.fromPath(self.allocator, path) catch continue;
            defer detected.deinit(self.allocator);
            if (detected.major == 0) continue;
            _ = appendUniqueRuntime(self.allocator, &merged, .{
                .path = detected.path,
                .major = detected.major,
            }) catch continue;
        }
        const scanned: []java_mod.Runtime = java_mod.scan(self.allocator) catch &.{};
        defer if (scanned.len > 0) java_mod.freeRuntimes(self.allocator, scanned);
        for (scanned) |runtime| {
            _ = appendUniqueRuntime(self.allocator, &merged, runtime) catch continue;
        }

        std.mem.sort(java_mod.Runtime, merged.items, {}, struct {
            fn lessThan(_: void, a: java_mod.Runtime, b: java_mod.Runtime) bool {
                if (a.major != b.major) return a.major > b.major;
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);

        self.runtimes = merged.toOwnedSlice(self.allocator) catch &.{};
        self.runtime_index = 0;
        if (self.config.jvm.selected.len > 0) {
            for (self.runtimes, 0..) |runtime, index| {
                if (std.ascii.eqlIgnoreCase(runtime.path, self.config.jvm.selected)) {
                    self.runtime_index = index;
                    break;
                }
            }
        }
        self.rememberRuntimes(self.runtimes);
        self.logger.log(.info, "java", "检测到 {d} 个 Java 运行时", .{self.runtimes.len});
    }

    /// Writes the currently known runtime exe paths back into `[jvm].paths`
    /// (deduplicated, schema `array.unq_str`), so the next start seeds the
    /// picker from disk instead of rescanning first.
    fn rememberRuntimes(self: *App, runtimes: []const java_mod.Runtime) void {
        var paths_list: std.ArrayListUnmanaged([]const u8) = .empty;
        defer paths_list.deinit(self.allocator);
        for (runtimes) |runtime| {
            var duplicate = false;
            for (paths_list.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing, runtime.path)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            const copy = self.allocator.dupe(u8, runtime.path) catch continue;
            paths_list.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                continue;
            };
        }

        for (self.config.jvm.paths) |existing| self.allocator.free(existing);
        if (self.config.jvm.paths.len > 0) self.allocator.free(self.config.jvm.paths);
        self.config.jvm.paths = paths_list.toOwnedSlice(self.allocator) catch &.{};
    }

    /// Remembers the user's pick and refreshes the summary line.
    fn selectRuntime(self: *App, index: usize) void {
        if (index >= self.runtimes.len) return;
        const runtime = self.runtimes[index];
        self.runtime_index = index;
        self.setConfigString(&self.config.jvm.selected, runtime.path);
        self.saveConfig();
        self.applyRuntime(runtime);
    }

    /// Handles one option pick in the settings Java flyout.
    fn pickGlobalJava(self: *App, index: usize) void {
        if (index >= self.runtimes.len) return;
        self.selectRuntime(index);
        self.invalidate();
    }

    /// Handles one option pick in the instance Java flyout: index 0 follows
    /// the global pick, anything else pins that runtime.
    fn pickInstanceJava(self: *App, index: usize) void {
        const inst = self.selectedInstance() orelse return;
        if (index == 0) {
            if (inst.java_path.len > 0) self.allocator.free(inst.java_path);
            inst.java_path = "";
            self.logger.log(.info, "instances", "{s} 的 Java 跟随全局", .{inst.id});
            self.saveSelectedInstance();
            self.invalidate();
            return;
        }
        const i = index - 1;
        if (i >= self.runtimes.len) return;
        const runtime = self.runtimes[i];
        if (inst.java_path.len > 0) self.allocator.free(inst.java_path);
        inst.java_path = self.allocator.dupe(u8, runtime.path) catch "";
        self.logger.log(.info, "instances", "{s} 的 Java 固定为 Java {d}", .{ inst.id, runtime.major });
        self.saveSelectedInstance();
        self.invalidate();
    }

    fn applyRuntime(self: *App, runtime: java_mod.Runtime) void {
        if (self.java_line.len > 0) self.allocator.free(self.java_line);
        self.java_major = runtime.major;

        // Version first: the path is what gets elided, so the important part must
        // survive truncation.
        const required = self.requiredJavaMajor() orelse 0;
        var java_buf: [192]u8 = undefined;
        const line = if (required > 0 and runtime.major < required)
            l10n.javaBehind(&java_buf, self.lang, runtime.major, self.version.slice(), required, runtime.path)
        else
            l10n.javaLine(&java_buf, runtime.major, runtime.path);
        self.java_line = self.allocator.dupe(u8, line) catch "";
        self.logger.log(.info, "java", "使用 Java {d}: {s}", .{ runtime.major, runtime.path });
    }

    /// Startup path: prefer the remembered `[jvm].selected` (no machine-wide
    /// probe needed), then one probe of the best candidate. Enumerating every
    /// runtime spawns a `java -version` per JDK on the machine, which is only
    /// worth doing when the user actually looks at the settings page.
    fn detectJava(self: *App) !void {
        if (self.java_line.len > 0) self.allocator.free(self.java_line);
        if (self.config.jvm.selected.len > 0) {
            const selected = java_mod.fromPath(self.allocator, self.config.jvm.selected) catch null;
            if (selected) |detected| {
                defer detected.deinit(self.allocator);
                if (detected.major > 0) {
                    self.applyRuntime(.{ .path = detected.path, .major = detected.major });
                    return;
                }
            }
        }
        var java = java_mod.find(self.allocator, self.requiredJavaMajor()) catch |err| {
            var java_buf: [192]u8 = undefined;
            self.java_line = try self.allocator.dupe(u8, l10n.javaMissing(&java_buf, self.lang, @errorName(err)));
            self.java_major = 0;
            return;
        };
        defer java.deinit(self.allocator);
        self.applyRuntime(.{ .path = java.path, .major = java.major });
    }

    /// The settings page needs the whole list, so it is built on first entry.
    fn ensureRuntimes(self: *App) void {
        if (self.runtimes_loaded) return;
        self.runtimes_loaded = true;
        self.reloadRuntimes();
        if (self.runtimes.len > 0) self.applyRuntime(self.runtimes[self.runtime_index]);
    }

    fn refreshJava(self: *App) !void {
        self.runtimes_loaded = true;
        self.reloadRuntimes();
        if (self.runtimes.len > 0) {
            self.applyRuntime(self.runtimes[self.runtime_index]);
            return;
        }

        // Nothing enumerable on disk: fall back to PATH / JAVA_HOME / MCL_JAVA.
        if (self.java_line.len > 0) self.allocator.free(self.java_line);
        var java = java_mod.find(self.allocator, self.requiredJavaMajor()) catch |err| {
            var java_buf: [192]u8 = undefined;
            self.java_line = try self.allocator.dupe(u8, l10n.javaMissing(&java_buf, self.lang, @errorName(err)));
            self.java_major = 0;
            return;
        };
        defer java.deinit(self.allocator);
        self.applyRuntime(.{ .path = java.path, .major = java.major });
    }

    // ----------------------------------------------------------------------- java download

    /// The runtime component this version asks for, straight out of its JSON
    /// (`javaVersion.component`). Returned string is owned by the caller.
    fn versionComponent(self: *App) ?[]u8 {
        const id = self.version.slice();
        if (id.len == 0) return null;
        const json_path = self.dirs.versionJson(id) catch return null;
        defer self.dirs.allocator.free(json_path);
        const json = mcl.io_fs.cwd().readFileAlloc(self.allocator, json_path, 8 * 1024 * 1024) catch return null;
        defer self.allocator.free(json);
        const component = mcl.runtime.componentOf(json) orelse return null;
        return self.allocator.dupe(u8, component) catch null;
    }

    fn javaDownloadBusy(self: *App) bool {
        self.java_download.mutex.lock();
        defer self.java_download.mutex.unlock();
        return self.java_download.active;
    }

    /// Whether the current pick can actually run the selected version. Drives the
    /// "下载 Java" affordance: it only appears when nothing on disk is new enough.
    fn javaSatisfied(self: *App) bool {
        const required = self.requiredJavaMajor() orelse return true;
        if (self.java_major >= required) return true;
        if (self.runtimes.len == 0) return false;
        const index = @min(self.runtime_index, self.runtimes.len - 1);
        return self.runtimes[index].major >= required;
    }

    /// Text for the Java card's second line: either the pick or the download progress.
    fn javaCaption(self: *App, buf: []u8) []const u8 {
        self.java_download.mutex.lock();
        defer self.java_download.mutex.unlock();
        if (self.java_download.active) {
            const percent: u32 = if (self.java_download.total_bytes == 0) 0 else @intCast(
                @min(self.java_download.done_bytes * 100 / self.java_download.total_bytes, 100),
            );
            return l10n.javaProgress(
                buf,
                self.lang,
                self.java_download.component,
                percent,
                self.java_download.done_files,
                self.java_download.total_files,
            );
        }
        return self.java_line;
    }

    fn startJavaDownload(self: *App) void {
        if (self.javaDownloadBusy()) return;
        const component = self.versionComponent() orelse {
            self.logger.log(.warn, "java", "无法从 {s} 的 JSON 读取 javaVersion.component", .{self.version.slice()});
            return;
        };

        {
            self.java_download.mutex.lock();
            defer self.java_download.mutex.unlock();
            self.java_download = .{
                .active = true,
                .component = component,
            };
        }
        self.logger.log(.info, "java", "开始下载运行时 {s}", .{component});

        const thread = std.Thread.spawn(.{}, javaWorkerMain, .{JavaWorkerArgs{
            .app = self,
            .component = component,
        }}) catch |err| {
            self.allocator.free(component);
            self.java_download.mutex.lock();
            self.java_download.active = false;
            self.java_download.mutex.unlock();
            self.logger.log(.err, "java", "无法启动下载线程: {s}", .{@errorName(err)});
            return;
        };
        thread.detach();
        self.java_worker = thread;
        self.invalidate();
    }

    fn pollJavaDownload(self: *App) void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var path_len: usize = 0;
        var ok = false;
        {
            self.java_download.mutex.lock();
            defer self.java_download.mutex.unlock();
            if (!self.java_download.finished or self.java_download.consumed) return;
            self.java_download.consumed = true;
            self.java_worker = null;
            ok = self.java_download.ok;
            path_len = self.java_download.java_path_len;
            @memcpy(path_buf[0..path_len], self.java_download.java_path[0..path_len]);
        }

        if (!ok) {
            self.logger.log(.err, "java", "Java 运行时下载失败", .{});
            self.invalidate();
            return;
        }

        self.logger.log(.info, "java", "Java 运行时已安装: {s}", .{path_buf[0..path_len]});
        self.setConfigString(&self.config.jvm.selected, path_buf[0..path_len]);
        self.reloadRuntimes();
        self.applyRuntime(self.runtimes[self.runtime_index]);
        self.saveConfig();
        self.invalidate();
    }

    const JavaWorkerArgs = struct {
        app: *App,
        component: []u8,
    };

    fn javaWorkerMain(args: JavaWorkerArgs) void {
        const self = args.app;
        const allocator = self.allocator;
        defer allocator.free(args.component);

        var plan = mcl.runtime.fetchPlan(allocator, args.component, .{}) catch |err| {
            self.java_download.mutex.lock();
            defer self.java_download.mutex.unlock();
            self.java_download.active = false;
            self.java_download.finished = true;
            self.java_download.ok = false;
            var java_err_buf: [192]u8 = undefined;
            self.java_download.setMessageText(l10n.javaManifestFail(&java_err_buf, self.lang, @errorName(err)));
            return;
        };
        defer plan.deinit();

        {
            self.java_download.mutex.lock();
            self.java_download.total_files = plan.files.len;
            self.java_download.total_bytes = plan.totalBytes();
            self.java_download.mutex.unlock();
        }

        const result = mcl.runtime.install(allocator, self.launcher_dir, &plan, .{
            .progress = onJavaInstallProgress,
            .ctx = &self.java_download,
        }) catch |err| {
            self.java_download.mutex.lock();
            defer self.java_download.mutex.unlock();
            self.java_download.active = false;
            self.java_download.finished = true;
            self.java_download.ok = false;
            var java_err_buf: [192]u8 = undefined;
            self.java_download.setMessageText(l10n.javaDownloadFail(&java_err_buf, self.lang, @errorName(err)));
            return;
        };
        defer result.deinit(allocator);

        self.java_download.mutex.lock();
        defer self.java_download.mutex.unlock();
        self.java_download.active = false;
        self.java_download.finished = true;
        self.java_download.ok = true;
        const path = result.java_path;
        self.java_download.java_path_len = @min(path.len, self.java_download.java_path.len);
        @memcpy(self.java_download.java_path[0..self.java_download.java_path_len], path[0..self.java_download.java_path_len]);
        self.java_download.setMessageText(l10n.text(self.lang, .java_install_done));
    }

    fn onJavaInstallProgress(ctx: *anyopaque, done_files: usize, total_files: usize, done_bytes: u64, total_bytes: u64) void {
        const state: *JavaDownload = @ptrCast(@alignCast(ctx));
        state.mutex.lock();
        defer state.mutex.unlock();
        state.done_files = done_files;
        state.total_files = total_files;
        state.done_bytes = done_bytes;
        state.total_bytes = total_bytes;
    }

    // -------------------------------------------------------------- remote install

    /// Installs the catalog's newest release in a worker thread. The install
    /// itself drives `self.progress` — the same channel a launch uses — so the
    /// stages and download bytes appear through `pollWorker` unchanged.
    fn startRemoteInstall(self: *App) void {
        if (self.running) return;

        self.remote_install.mutex.lock();
        self.remote_install.setMessageText(l10n.text(self.lang, .remote_fetching));
        self.remote_install.mutex.unlock();

        self.progress.mutex.lock();
        self.progress.reset();
        self.progress.mutex.unlock();

        self.running = true;
        self.running_install = true;
        self.last_stage = .idle;
        self.last_event_serial = 0;

        const thread = std.Thread.spawn(.{}, remoteInstallWorker, .{self}) catch |err| {
            self.running = false;
            self.running_install = false;
            self.remote_install.mutex.lock();
            defer self.remote_install.mutex.unlock();
            var fail_buf: [128]u8 = undefined;
            self.remote_install.setMessageText(l10n.remoteFailed(&fail_buf, self.lang, @errorName(err)));
            self.logger.log(.err, "versions", "无法创建安装线程: {s}", .{@errorName(err)});
            return;
        };
        thread.detach();
        self.invalidate();
    }

    fn remoteInstallWorker(self: *App) void {
        const allocator = self.allocator;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const url = mcl.installer.default_manifest_url;
        const catalog = mcl.installer.listRemoteVersions(allocator, arena, url, &.{}) catch |err| {
            self.finishRemoteInstall(arena, false, @errorName(err));
            return;
        };

        // The button promises the newest release; resolve it to a catalog row.
        const latest = catalog.latest_release orelse {
            self.finishRemoteInstall(arena, false, "NoLatestRelease");
            return;
        };
        const entry = mcl.version_manifest.findEntry(catalog, latest) orelse {
            self.finishRemoteInstall(arena, false, "VersionNotInCatalog");
            return;
        };

        const outcome = mcl.installer.install(arena, allocator, &self.dirs, entry.url, entry.sha1, &self.progress) catch |err| {
            self.finishRemoteInstall(arena, false, @errorName(err));
            return;
        };

        self.remote_install.mutex.lock();
        defer self.remote_install.mutex.unlock();
        var done_buf: [160]u8 = undefined;
        self.remote_install.setMessageText(l10n.remoteDone(&done_buf, self.lang, outcome.version_id, outcome.prepared.downloaded));

        self.progress.mutex.lock();
        self.progress.stage = .done;
        self.progress.ok = true;
        self.progress.finished = true;
        self.progress.mutex.unlock();
    }

    /// Marks the shared progress as finished — success or not — and leaves the
    /// rendered words to `pollWorker`'s finish branch, which logs and refreshes
    /// the installed list on the main thread.
    fn finishRemoteInstall(self: *App, arena: std.mem.Allocator, ok: bool, err_name: []const u8) void {
        if (!ok) {
            self.remote_install.mutex.lock();
            var fail_buf: [160]u8 = undefined;
            self.remote_install.setMessageText(l10n.remoteFailed(&fail_buf, self.lang, err_name));
            self.remote_install.mutex.unlock();
        }
        _ = arena;

        self.progress.mutex.lock();
        self.progress.ok = ok;
        self.progress.finished = true;
        self.progress.mutex.unlock();
    }

    /// Re-scans the versions directory after an install; the old ids are owned
    /// by the list and freed together with it.
    fn reloadVersions(self: *App) void {
        const ids = self.dirs.listVersions(self.allocator, "26.") catch return;
        for (self.version_ids.items) |id| self.allocator.free(id);
        self.version_ids.deinit(self.allocator);
        self.version_ids = ids;
        if (self.version_ids.items.len > 0 and self.version_index >= self.version_ids.items.len) {
            self.version_index = self.version_ids.items.len - 1;
        }
        self.invalidate();
    }

    // ----------------------------------------------------------------------- frame

    fn tick(self: *App) u32 {
        self.pollWorker();
        self.pollJavaDownload();
        pollMftSearch(self);

        const now = nowMs();
        if (self.active and self.focus != .none and now - self.caret_at_ms >= caret_period_ms) {
            self.caret_at_ms = now;
            self.caret_on = !self.caret_on;
            self.invalidate();
        }

        // Drop the flyout once its fade-out has finished.
        if (self.flyout != .none and self.flyout_tween.settled(now) and self.flyout_tween.to == 0) {
            self.flyout = .none;
            self.invalidate();
        }

        if (self.sounds.pending != null) {
            if (feedback.flush(&self.sounds, mcl.io.get(), if (self.config.settings.element_sound) .enabled else .muted)) |failure| {
                logSoundFailure(self, failure);
            } else |err| self.logger.log(.warn, "sound", "无法启动控件音效: {s}", .{@errorName(err)});
        }
        // ScrollBar hover/idle expansion.
        const under_pointer = self.hitTest(self.pointer.x, self.pointer.y);
        for (&self.regions, std.enums.values(ScrollTarget)) |*region, target| {
            const dragging = if (self.scroll_drag) |drag| drag.target == target else false;
            const hovering = sameHit(under_pointer, .{ .scroll_bar = target });
            const event: frame.RailEvent = if (dragging) .drag else if (hovering) .hover else .away;
            if (frame.advanceRail(&region.rail, event, now, self.motion_mode)) self.invalidate();
        }
        self.tickToggle(now);

        // Motion: keep repainting while any tween is in flight — and paint
        // one more frame when the last tween lands, so the resting state is
        // the settled one, not the last mid-flight frame (a gear or pill
        // that stops a degree short looks "crooked").
        const running = !self.minimized and self.anyTweenRunning(now);
        if (running or (self.motion_was_running and !running)) self.invalidate();
        self.motion_was_running = running;

        if (self.log_autoscroll) self.log_scroll = 0;

        if (self.dirty) {
            self.dirty = false;
            _ = c.InvalidateRect(self.hwnd, null, 0);
        }
        // An invalidated window wakes MsgWait immediately. Present(1) paces motion.
        if (running) return 0;
        var timeout: i64 = if (self.running or self.java_worker != null or self.mft_worker != null) 16 else std.math.maxInt(u32);
        if (!self.minimized) {
            if (self.active and self.focus != .none) timeout = @min(timeout, self.caret_at_ms + caret_period_ms - now);
            for (self.regions) |region| {
                if (frame.railDeadline(region.rail, now)) |deadline| timeout = @min(timeout, deadline - now);
            }
        }
        return @intCast(@max(0, timeout));
    }

    const caret_period_ms = 530;

    fn anyTweenRunning(self: *const App, now: i64) bool {
        if (nav.animating(&self.navigation, now) or title_bar.animating(&self.title_state, now)) return true;
        if (frame.sample(self.transition, now, self.motion_mode).phase != .settled) return true;
        if (anim.icon.gear.running(self.gear, now, self.motion_mode)) return true;
        for (self.regions) |region| if (!region.rail.expand.settled(now)) return true;
        if (!self.toggle_size_tween.settled(now)) return true;
        if (!self.focus_tween.settled(now)) return true;
        if (!self.autoscroll_tween.settled(now)) return true;
        return self.flyoutAnimating(now);
    }

    fn invalidate(self: *App) void {
        self.dirty = true;
    }

    const Size = struct { w: f32, h: f32 };

    fn clientSize(self: *App) Size {
        var rect: c.RECT = undefined;
        _ = c.GetClientRect(self.hwnd, &rect);
        return .{
            .w = @floatFromInt(@max(rect.right - rect.left, 1)),
            .h = @floatFromInt(@max(rect.bottom - rect.top, 1)),
        };
    }

    fn pushHit(self: *App, rect: Rect, hit: Hit) void {
        if (self.hit_suppressed) return;
        const stop: ui.input.Stop = switch (hit) {
            .nav => |page| if (page == self.page) .selected else .group,
            .nav_more => .group,
            .cap_min, .cap_max, .cap_close, .dismiss, .dismiss_pane, .scroll_bar, .pane, .flyout_option => .skip,
            else => .normal,
        };
        self.hits.append(self.allocator, .{ .rect = rect, .hit = hit, .stop = stop, .clip = if (self.hit_clip) |clip| .{ .rect = clip } else null }) catch |err| {
            self.logger.log(.err, "ui", "无法登记控件: {s}", .{@errorName(err)});
            return;
        };
        if (stop == .normal and sameHit(self.keyboard, hit) and self.focus == .none and !self.flyoutOpen()) {
            widgets.focusRing(&self.renderer, &self.theme, rect, tokens.radii.control * self.scale);
        }
    }

    fn hitTest(self: *App, x: f32, y: f32) ?Hit {
        return ui.input.hitTest(Hit, self.hits.items, .{ .x = x, .y = y });
    }

    fn sameHit(a: ?Hit, b: ?Hit) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return std.meta.eql(left, right);
    }

    // ---------------------------------------------------------------------- paint

    fn paint(self: *App) !void {
        if (self.minimized) return;
        const size = self.clientSize();
        self.scale = @as(f32, @floatFromInt(draw.windowDpi(self.hwnd))) / 96.0;
        if (self.scale <= 0) self.scale = 1;
        const u = self.scale;

        for (&self.regions) |*region| {
            region.bar = null;
            region.viewport = null;
        }
        self.hits.clearRetainingCapacity();

        const r = &self.renderer;

        // With a composition swapchain the back buffer starts transparent, which is
        // what lets DWM's Mica show through. On top of it sits only a very
        // low-opacity scrim — white in light mode, black in dark mode — to nudge
        // contrast while the wallpaper keeps reading through. Without Mica we fall
        // back to the old opaque gradient.
        const overlay = self.theme.micaOverlay();
        try draw.begin(r, if (self.mica) Color{ .r = 0, .g = 0, .b = 0, .a = 0 } else self.theme.backdropTop());
        if (self.mica) {
            draw.fillVerticalGradient(
                r,
                .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
                overlay.top,
                overlay.bottom,
            );
        } else {
            draw.fillVerticalGradient(
                r,
                .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
                self.theme.backdropTop(),
                self.theme.backdropBottom(),
            );
        }

        paintShell(self, size, nowMs());
        self.paintFlyout(u, size.w, size.h);
        try draw.end(r);
        try self.composition.present();
        self.recovering_device = false;
    }

    fn paintPage(self: *App, page: Page, u: f32, body: Rect) void {
        switch (page) {
            .home => self.paintHome(u, body),
            .versions => self.paintVersions(u, body),
            .instances => self.paintInstances(u, body),
            .settings => self.paintSettings(u, body),
            .logs => self.paintLogs(u, body),
        }
    }

    fn cardTitle(self: *App, r: *draw.Renderer, rect: Rect, text: []const u8, u: f32) void {
        widgets.label(
            r,
            &self.theme,
            rect,
            text,
            tokens.typography.body_strong,
            theme_mod.color(self.theme.palette.text_primary),
            u,
            .left,
        );
    }

    /// Single-line text that gets an ellipsis instead of hard clipping — long java
    /// paths and directories are the common case here.
    fn labelElided(
        self: *App,
        r: *draw.Renderer,
        rect: Rect,
        text: []const u8,
        style: tokens.TypeStyle,
        color_value: Color,
        u: f32,
    ) void {
        var buf: [512]u8 = undefined;
        const clipped = widgets.elide(r, text, rect.w, style.size * u, .ui, &buf);
        widgets.label(r, &self.theme, rect, clipped, style, color_value, u, .left);
    }

    /// Same as `labelElided`, but keeps the end of the text, which is what makes a
    /// path recognisable.
    fn labelPathElided(
        self: *App,
        r: *draw.Renderer,
        rect: Rect,
        text: []const u8,
        style: tokens.TypeStyle,
        color_value: Color,
        u: f32,
    ) void {
        var buf: [512]u8 = undefined;
        const clipped = widgets.elideLeft(r, text, rect.w, style.size * u, .ui, &buf);
        widgets.label(r, &self.theme, rect, clipped, style, color_value, u, .left);
    }

    fn formLabel(self: *App, r: *draw.Renderer, rect: Rect, text: []const u8, u: f32) void {
        widgets.label(
            r,
            &self.theme,
            rect,
            text,
            tokens.typography.body,
            theme_mod.color(self.theme.palette.text_secondary),
            u,
            .left,
        );
    }

    // ------------------------------------------------------------------ home page

    fn paintHome(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const gap = 12 * u;
        const card_w = body.w;

        // ---- launch card
        const launch_card = Rect{ .x = body.x, .y = body.y, .w = card_w, .h = 232 * u };
        widgets.card(r, &self.theme, launch_card, u, false);
        const inner = launch_card.inset(20 * u);

        self.cardTitle(r, .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = 22 * u }, l10n.text(self.lang, .card_launch), u);

        const label_w = widgets.labelColumn(r, &.{ l10n.text(self.lang, .label_username), l10n.text(self.lang, .label_version), l10n.text(self.lang, .env_dir), l10n.text(self.lang, .env_memory) }, u);
        const field_h = tokens.sizes.control_height * u;
        var y = inner.y + 32 * u;

        self.formLabel(r, .{ .x = inner.x, .y = y, .w = label_w, .h = field_h }, l10n.text(self.lang, .label_username), u);
        const user_rect = Rect{ .x = inner.x + label_w, .y = y, .w = inner.w - label_w, .h = field_h };
        widgets.textBox(r, &self.theme, user_rect, self.username.slice(), l10n.text(self.lang, .placeholder_username), self.username.caret, self.textBoxState(.username), u);
        self.pushHit(user_rect, .username);
        y += field_h + gap;

        self.formLabel(r, .{ .x = inner.x, .y = y, .w = label_w, .h = field_h }, l10n.text(self.lang, .label_version), u);
        const version_rect = Rect{ .x = inner.x + label_w, .y = y, .w = inner.w - label_w, .h = field_h };
        const version_open = self.flyout == .version;
        widgets.comboBox(r, &self.theme, version_rect, self.version.slice(), l10n.text(self.lang, .placeholder_version), .{
            .hovered = sameHit(self.hot, .version) and !version_open,
            .pressed = version_open,
            .focused = version_open,
        }, if (version_open) self.flyout_tween.value(nowMs()) else 0, u);
        self.pushHit(version_rect, .version);
        self.version_rect = version_rect;
        y += field_h + gap;

        const busy = self.running and !self.progress.finished;
        const game_running = self.game_pid != 0;
        const launch_rect = Rect{ .x = inner.x, .y = y, .w = 120 * u, .h = field_h };
        const launch_disabled = busy or game_running or self.username.slice().len == 0 or self.version.slice().len == 0;
        widgets.button(r, &self.theme, launch_rect, l10n.text(self.lang, .btn_launch), .accent, .{
            .hovered = sameHit(self.hot, .launch),
            .pressed = sameHit(self.pressed, .launch),
            .disabled = launch_disabled,
        }, u);
        if (!launch_disabled) self.pushHit(launch_rect, .launch);

        const cancel_rect = Rect{ .x = launch_rect.right() + 8 * u, .y = y, .w = 96 * u, .h = field_h };
        widgets.button(r, &self.theme, cancel_rect, if (game_running) l10n.text(self.lang, .btn_stop_game) else l10n.text(self.lang, .btn_cancel), .standard, .{
            .hovered = sameHit(self.hot, .cancel),
            .pressed = sameHit(self.pressed, .cancel),
            .disabled = !(busy or game_running),
        }, u);
        if (busy or game_running) self.pushHit(cancel_rect, .cancel);

        const status = self.statusText();
        widgets.label(
            r,
            &self.theme,
            .{ .x = cancel_rect.right() + 12 * u, .y = y, .w = inner.right() - cancel_rect.right() - 12 * u, .h = field_h },
            status,
            tokens.typography.body,
            theme_mod.color(self.statusColor()),
            u,
            .left,
        );

        y += field_h + 12 * u;
        const track = Rect{ .x = inner.x, .y = y, .w = inner.w, .h = tokens.sizes.progress_bar_height * u };
        widgets.progressBar(r, &self.theme, track, self.progressFraction(), u);
        if (self.detail_len > 0) {
            widgets.label(
                r,
                &self.theme,
                .{ .x = inner.x, .y = y + 8 * u, .w = inner.w, .h = 18 * u },
                self.detail_buf[0..self.detail_len],
                tokens.typography.caption,
                theme_mod.color(p.text_tertiary),
                u,
                .left,
            );
        }

        // ---- environment card
        const env_card = Rect{ .x = body.x, .y = launch_card.bottom() + gap, .w = card_w, .h = 132 * u };
        widgets.card(r, &self.theme, env_card, u, false);
        const env = env_card.inset(20 * u);
        self.cardTitle(r, .{ .x = env.x, .y = env.y, .w = env.w, .h = 22 * u }, l10n.text(self.lang, .card_env), u);

        const rows = [_]struct { key: []const u8, value: []const u8 }{
            .{ .key = l10n.text(self.lang, .env_java), .value = self.java_line },
            .{ .key = l10n.text(self.lang, .env_memory), .value = self.memoryLabel() },
            .{ .key = l10n.text(self.lang, .env_dir), .value = self.dirs.root },
        };
        var row_y = env.y + 28 * u;
        for (rows) |row| {
            self.formLabel(r, .{ .x = env.x, .y = row_y, .w = label_w, .h = 22 * u }, row.key, u);
            self.labelPathElided(
                r,
                .{ .x = env.x + label_w, .y = row_y, .w = env.w - label_w, .h = 22 * u },
                row.value,
                tokens.typography.caption,
                theme_mod.color(p.text_secondary),
                u,
            );
            row_y += 24 * u;
        }
    }

    // ------------------------------------------------------------- instances page

    fn paintVersions(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const split = layouts.masterDetail(body, u);
        const count = self.version_ids.items.len;

        const list_card = split.list;
        widgets.card(r, &self.theme, list_card, u, false);
        const list_inner = list_card.inset(12 * u);
        self.cardTitle(r, .{ .x = list_inner.x, .y = list_inner.y, .w = list_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_versions), u);

        const rows_area = Rect{
            .x = list_inner.x,
            .y = list_inner.y + 32 * u,
            .w = list_inner.w,
            .h = list_inner.h - 32 * u,
        };
        const row_h = 44 * u;
        const visible = @max(@as(usize, @intFromFloat(@floor(rows_area.h / row_h))), 1);

        if (count == 0) {
            widgets.label(
                r,
                &self.theme,
                rows_area,
                l10n.text(self.lang, .versions_empty),
                tokens.typography.body,
                theme_mod.color(p.text_tertiary),
                u,
                .left,
            );
        } else {
            if (self.version_index >= count) self.version_index = count - 1;
            const first = &self.first_rows[@backingInt(Page.versions)];
            first.* = @min(first.*, count -| visible);
            for (first.*..@min(count, first.* + visible), 0..) |index, row_index| {
                const id = self.version_ids.items[index];
                const rect = Rect{
                    .x = rows_area.x,
                    .y = rows_area.y + @as(f32, @floatFromInt(row_index)) * row_h,
                    .w = rows_area.w,
                    .h = row_h - 4 * u,
                };
                widgets.listRow(r, &self.theme, rect, .{
                    .selected = index == self.version_index,
                    .hovered = sameHit(self.hot, .{ .version_row = index }),
                }, u);
                widgets.label(
                    r,
                    &self.theme,
                    .{ .x = rect.x + 12 * u, .y = rect.y + 12 * u, .w = rect.w - 24 * u, .h = 20 * u },
                    id,
                    tokens.typography.body_strong,
                    theme_mod.color(if (index == self.version_index) p.text_primary else p.text_secondary),
                    u,
                    .left,
                );
                self.pushHit(rect, .{ .version_row = index });
            }
            paintScrollBar(self, .list, rows_area, frame.rows(first.*, visible, count));
        }

        // ---- detail
        const detail = split.detail;
        widgets.card(r, &self.theme, detail, u, false);
        const inner = detail.inset(20 * u);

        if (count == 0) {
            widgets.label(
                r,
                &self.theme,
                .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = 32 * u },
                l10n.text(self.lang, .versions_none),
                tokens.typography.subtitle,
                theme_mod.color(p.text_primary),
                u,
                .left,
            );
            // No local version yet: the remote install is the way out.
            self.paintRemoteRow(u, inner, inner.bottom() - 40 * u);
            return;
        }

        const id = self.version_ids.items[self.version_index];
        widgets.label(
            r,
            &self.theme,
            .{ .x = inner.x, .y = inner.y - 4 * u, .w = inner.w, .h = 32 * u },
            id,
            tokens.typography.subtitle,
            theme_mod.color(p.text_primary),
            u,
            .left,
        );

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var jar_buf: [std.fs.max_path_bytes]u8 = undefined;
        const json_path = std.fmt.bufPrint(&path_buf, "{s}\\{s}\\{s}.json", .{ self.dirs.versions, id, id }) catch "";
        const jar_path = std.fmt.bufPrint(&jar_buf, "{s}\\{s}\\{s}.jar", .{ self.dirs.versions, id, id }) catch "";

        var size_buf: [64]u8 = undefined;
        const jar_size: []const u8 = if (mcl.io_fs.cwd().statFile(jar_path)) |stat| blk: {
            break :blk std.fmt.bufPrint(&size_buf, "{d:.1} MiB", .{@as(f64, @floatFromInt(stat.size)) / (1024.0 * 1024.0)}) catch "—";
        } else |_| l10n.text(self.lang, .status_undownloaded);

        const rows = [_]struct { label: []const u8, value: []const u8 }{
            .{ .label = l10n.text(self.lang, .prop_dir), .value = json_path },
            .{ .label = l10n.text(self.lang, .prop_client_jar), .value = jar_size },
            .{ .label = "Java", .value = self.java_line },
        };
        var y = inner.y + 40 * u;
        for (rows) |row| {
            widgets.label(
                r,
                &self.theme,
                .{ .x = inner.x, .y = y, .w = 82 * u, .h = 20 * u },
                row.label,
                tokens.typography.caption,
                theme_mod.color(p.text_tertiary),
                u,
                .left,
            );
            self.labelPathElided(
                r,
                .{ .x = inner.x + 88 * u, .y = y, .w = inner.w - 88 * u, .h = 20 * u },
                row.value,
                tokens.typography.caption,
                theme_mod.color(p.text_secondary),
                u,
            );
            y += 28 * u;
        }

        const busy = self.running and !self.progress.finished;
        const button_y = inner.bottom() - 36 * u;
        const version_actions = [_]struct {
            label: []const u8,
            hit: Hit,
            style: widgets.ButtonStyle,
            disabled: bool,
        }{
            .{ .label = l10n.text(self.lang, .btn_launch), .hit = .version_launch, .style = .accent, .disabled = busy },
            .{ .label = l10n.text(self.lang, .btn_verify), .hit = .version_verify, .style = .standard, .disabled = busy },
            .{ .label = l10n.text(self.lang, .btn_new_instance), .hit = .version_new_instance, .style = .standard, .disabled = false },
            .{ .label = l10n.text(self.lang, .btn_open_dir), .hit = .version_folder, .style = .standard, .disabled = false },
        };
        const version_gap = 8 * u;
        const action_w = (inner.w - version_gap * @as(f32, @floatFromInt(version_actions.len - 1))) / @as(f32, @floatFromInt(version_actions.len));
        var action_x = inner.x;
        for (version_actions) |action| {
            const rect = Rect{ .x = action_x, .y = button_y, .w = action_w, .h = 36 * u };
            widgets.button(r, &self.theme, rect, action.label, action.style, .{
                .hovered = sameHit(self.hot, action.hit),
                .disabled = action.disabled,
            }, u);
            if (!action.disabled) self.pushHit(rect, action.hit);
            action_x = rect.right() + version_gap;
        }

        self.paintRemoteRow(u, inner, button_y - 46 * u);
    }

    /// The 远程版本 row: title, live status text, and the install button for
    /// the catalog's newest release. Shown on the 版本 page in both states
    /// (with and without local versions) since it is the only way in when the
    /// local list is empty.
    fn paintRemoteRow(self: *App, u: f32, inner: Rect, y: f32) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const busy = self.running;
        const btn_w = 170 * u;

        self.cardTitle(r, .{ .x = inner.x, .y = y + 2 * u, .w = btn_w + 40 * u, .h = 22 * u }, l10n.text(self.lang, .card_remote), u);

        // Status words: the worker's last message, or the live pipeline stage
        // while the install is running.
        const message = blk: {
            if (self.running_install) {
                self.progress.mutex.lock();
                const stage = self.progress.stage;
                self.progress.mutex.unlock();
                if (stage != .idle) break :blk l10n.stageText(self.lang, stage);
            }
            self.remote_install.mutex.lock();
            defer self.remote_install.mutex.unlock();
            const current = self.remote_install.text();
            if (current.len > 0) break :blk current;
            break :blk l10n.text(self.lang, .remote_idle);
        };

        self.labelPathElided(
            r,
            .{ .x = inner.x, .y = y + 24 * u, .w = inner.w - btn_w - 12 * u, .h = 18 * u },
            message,
            tokens.typography.caption,
            theme_mod.color(p.text_tertiary),
            u,
        );

        const rect = Rect{ .x = inner.right() - btn_w, .y = y, .w = btn_w, .h = 32 * u };
        widgets.button(r, &self.theme, rect, l10n.text(self.lang, .btn_download_latest), .standard, .{
            .hovered = sameHit(self.hot, .version_remote_install),
            .disabled = busy,
        }, u);
        if (!busy) self.pushHit(rect, .version_remote_install);
    }

    fn paintInstances(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const split = layouts.masterDetail(body, u);
        const busy = self.running and !self.progress.finished;

        const list_card = split.list;
        widgets.card(r, &self.theme, list_card, u, false);
        const list_inner = list_card.inset(12 * u);

        const new_w = 64 * u;
        const new_rect = Rect{ .x = list_inner.right() - new_w, .y = list_inner.y + 1 * u, .w = new_w, .h = 26 * u };
        self.cardTitle(r, .{ .x = list_inner.x, .y = list_inner.y, .w = list_inner.w - new_w - 8 * u, .h = 22 * u }, l10n.text(self.lang, .card_instances), u);
        widgets.button(r, &self.theme, new_rect, l10n.text(self.lang, .btn_new), .standard, .{
            .hovered = sameHit(self.hot, .instance_new),
            .disabled = busy or self.version.slice().len == 0,
        }, u);
        if (!busy and self.version.slice().len != 0) self.pushHit(new_rect, .instance_new);

        const rows_area = Rect{
            .x = list_inner.x,
            .y = list_inner.y + 32 * u,
            .w = list_inner.w,
            .h = list_inner.h - 32 * u,
        };
        const row_h = 48 * u;
        const visible = @max(@as(usize, @intFromFloat(@floor(rows_area.h / row_h))), 1);

        if (self.instances.len == 0) {
            widgets.label(
                r,
                &self.theme,
                rows_area,
                l10n.text(self.lang, .instances_empty),
                tokens.typography.body,
                theme_mod.color(p.text_tertiary),
                u,
                .left,
            );
        } else {
            const first = &self.first_rows[@backingInt(Page.instances)];
            first.* = @min(first.*, self.instances.len -| visible);
            for (first.*..@min(self.instances.len, first.* + visible), 0..) |index, row_index| {
                const inst = &self.instances[index];
                const rect = Rect{ .x = rows_area.x, .y = rows_area.y + @as(f32, @floatFromInt(row_index)) * row_h, .w = rows_area.w, .h = row_h - 4 * u };
                widgets.listRow(r, &self.theme, rect, .{
                    .selected = index == self.selected_instance,
                    .hovered = sameHit(self.hot, .{ .instance = index }),
                }, u);

                widgets.label(
                    r,
                    &self.theme,
                    .{ .x = rect.x + 12 * u, .y = rect.y + 7 * u, .w = rect.w - 24 * u, .h = 18 * u },
                    inst.name,
                    tokens.typography.body_strong,
                    theme_mod.color(if (index == self.selected_instance) p.text_primary else p.text_secondary),
                    u,
                    .left,
                );

                var subtitle_buf: [192]u8 = undefined;
                const subtitle = std.fmt.bufPrint(&subtitle_buf, "{s} · {s}", .{
                    inst.version_id,
                    if (std.mem.eql(u8, inst.id, self.config.launcher.selected_instance)) l10n.text(self.lang, .badge_default) else l10n.text(self.lang, .badge_isolated),
                }) catch "";
                widgets.label(
                    r,
                    &self.theme,
                    .{ .x = rect.x + 12 * u, .y = rect.y + 26 * u, .w = rect.w - 24 * u, .h = 16 * u },
                    subtitle,
                    tokens.typography.caption,
                    theme_mod.color(p.text_tertiary),
                    u,
                    .left,
                );
                // The running game gets a status badge on its row.
                if (self.game_pid != 0 and index == self.running_instance) {
                    widgets.badge(
                        r,
                        &self.theme,
                        .{ .x = rect.right() - 64 * u, .y = rect.y + 7 * u, .w = 52 * u, .h = 18 * u },
                        l10n.text(self.lang, .badge_running),
                        .attention,
                        u,
                    );
                }
                self.pushHit(rect, .{ .instance = index });
            }
            paintScrollBar(self, .list, rows_area, frame.rows(first.*, visible, self.instances.len));
        }

        // ---- detail panel
        const detail = split.detail;
        widgets.card(r, &self.theme, detail, u, false);
        const inner = detail.inset(20 * u);

        const inst = self.selectedInstance();
        if (inst != null) {
            // The name doubles as the editable title: renaming is the only edit a
            // user expects to do in place, so it should not cost a dialog.
            const name_rect = Rect{ .x = inner.x, .y = inner.y - 6 * u, .w = @min(inner.w, 380 * u), .h = 34 * u };
            widgets.textBox(r, &self.theme, name_rect, self.instance_name.slice(), l10n.text(self.lang, .placeholder_instance_name), self.instance_name.caret, self.textBoxState(.instance_name), u);
            self.pushHit(name_rect, .instance_name);
        } else {
            widgets.label(
                r,
                &self.theme,
                .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = 32 * u },
                l10n.text(self.lang, .detail_none),
                tokens.typography.subtitle,
                theme_mod.color(p.text_primary),
                u,
                .left,
            );
        }

        var dir_buf: [512]u8 = undefined;
        const version_dir = if (inst) |it| blk: {
            const root = if (self.store) |*s| s.root else "";
            break :blk std.fmt.bufPrint(&dir_buf, "{s}\\{s}\\minecraft", .{ root, it.id }) catch "";
        } else "";
        self.labelPathElided(
            r,
            .{ .x = inner.x, .y = inner.y + 38 * u, .w = inner.w, .h = 20 * u },
            version_dir,
            tokens.typography.caption,
            theme_mod.color(p.text_tertiary),
            u,
        );

        widgets.divider(r, &self.theme, .{ .x = inner.x, .y = inner.y + 66 * u, .w = inner.w, .h = u }, u);

        var memory_buf: [32]u8 = undefined;
        const memory_text = if (inst) |it|
            (if (it.memory_mb > 0)
                (std.fmt.bufPrint(&memory_buf, "{d} MB", .{it.memory_mb}) catch "")
            else
                self.memoryLabel())
        else
            self.memoryLabel();
        const java_text = if (inst) |it| (if (it.java_path.len > 0) it.java_path else l10n.text(self.lang, .follow_global)) else l10n.text(self.lang, .follow_global);
        const check_text = if (inst) |it| (if (it.check_assets) l10n.text(self.lang, .check_on) else l10n.text(self.lang, .check_off)) else l10n.text(self.lang, .check_on);

        var row_y = inner.y + 80 * u;
        const small_h = 22 * u;
        const label_w = widgets.labelColumn(r, &.{ l10n.text(self.lang, .label_version), l10n.text(self.lang, .label_check), l10n.text(self.lang, .env_memory), l10n.text(self.lang, .label_inst_jvm) }, u);

        // 版本 — read-only, the instance is bound to one version id.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = label_w, .h = small_h }, l10n.text(self.lang, .label_version), u);
        self.labelElided(
            r,
            .{ .x = inner.x + label_w, .y = row_y, .w = inner.w - label_w, .h = small_h },
            if (inst) |it| it.version_id else "—",
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
        );
        row_y += 24 * u;

        // Java — "跟随全局" (empty path) or a pinned runtime; the picker is
        // a compact combo box whose flyout lists the detected runtimes.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = label_w, .h = small_h }, "Java", u);
        if (inst != null) {
            const inst_java_open = self.flyout == .instance_java;
            const inst_java_rect = Rect{ .x = inner.x + label_w, .y = row_y - 5 * u, .w = inner.w - label_w, .h = small_h + 10 * u };
            widgets.comboBox(r, &self.theme, inst_java_rect, java_text, l10n.text(self.lang, .follow_global), .{
                .hovered = sameHit(self.hot, .instance_java_pick) and !inst_java_open,
                .pressed = inst_java_open,
                .focused = inst_java_open,
            }, if (inst_java_open) self.flyout_tween.value(nowMs()) else 0, u);
            self.pushHit(inst_java_rect, .instance_java_pick);
            self.instance_java_rect = inst_java_rect;
        } else {
            self.labelPathElided(
                r,
                .{ .x = inner.x + label_w, .y = row_y, .w = inner.w - label_w, .h = small_h },
                java_text,
                tokens.typography.caption,
                theme_mod.color(p.text_tertiary),
                u,
            );
        }
        row_y += 24 * u;

        // 内存 — per-instance override of the global value.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = label_w, .h = small_h }, l10n.text(self.lang, .env_memory), u);
        self.labelElided(
            r,
            .{ .x = inner.x + label_w, .y = row_y, .w = inner.w - label_w - 72 * u, .h = small_h },
            memory_text,
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
        );
        if (inst != null) {
            const dec = Rect{ .x = inner.right() - 68 * u, .y = row_y, .w = 30 * u, .h = small_h };
            widgets.button(r, &self.theme, dec, "−", .subtle, .{
                .hovered = sameHit(self.hot, .instance_memory_dec),
                .disabled = busy,
            }, u);
            if (!busy) self.pushHit(dec, .instance_memory_dec);

            const inc = Rect{ .x = dec.right() + 6 * u, .y = row_y, .w = 30 * u, .h = small_h };
            widgets.button(r, &self.theme, inc, "+", .subtle, .{
                .hovered = sameHit(self.hot, .instance_memory_inc),
                .disabled = busy,
            }, u);
            if (!busy) self.pushHit(inc, .instance_memory_inc);
        }
        row_y += 24 * u;

        // 资源校验 — toggles per instance.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = label_w, .h = small_h }, l10n.text(self.lang, .label_check), u);
        self.labelElided(
            r,
            .{ .x = inner.x + label_w, .y = row_y, .w = inner.w - label_w - 72 * u, .h = small_h },
            check_text,
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
        );
        if (inst != null) {
            const toggle = Rect{ .x = inner.right() - 68 * u, .y = row_y, .w = 66 * u, .h = small_h };
            widgets.button(r, &self.theme, toggle, l10n.text(self.lang, .btn_toggle), .subtle, .{
                .hovered = sameHit(self.hot, .instance_check),
                .disabled = busy,
            }, u);
            if (!busy) self.pushHit(toggle, .instance_check);
        }
        row_y += 28 * u;

        // JVM 参数 — per-instance extra arguments; empty means "use the global set".
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = label_w, .h = 28 * u }, l10n.text(self.lang, .label_inst_jvm), u);
        if (inst != null) {
            const jvm_rect = Rect{ .x = inner.x + label_w, .y = row_y, .w = inner.w - label_w, .h = 28 * u };
            widgets.textBox(r, &self.theme, jvm_rect, self.instance_jvm.slice(), l10n.text(self.lang, .placeholder_inst_jvm), self.instance_jvm.caret, self.textBoxState(.instance_jvm), u);
            self.pushHit(jvm_rect, .instance_jvm);
        }

        // Two rows: the primary actions get a full-width pair, the instance
        // operations share a narrower row underneath. A single row could not hold
        // five Chinese labels inside the card.
        const button_h = tokens.sizes.control_height * u;
        const gap_between = 8 * u;
        const row2_y = inner.bottom() - button_h;
        const row1_y = row2_y - button_h - gap_between;

        const primary = [_]struct {
            label: []const u8,
            hit: Hit,
            style: widgets.ButtonStyle,
            disabled: bool,
        }{
            .{ .label = l10n.text(self.lang, .btn_start_instance), .hit = .instance_launch, .style = .accent, .disabled = busy or inst == null },
            .{ .label = l10n.text(self.lang, .btn_verify), .hit = .instance_verify, .style = .standard, .disabled = busy or inst == null },
        };
        const half_w = (inner.w - gap_between) / 2;
        for (primary, 0..) |action, index| {
            const rect = Rect{
                .x = inner.x + (half_w + gap_between) * @as(f32, @floatFromInt(index)),
                .y = row1_y,
                .w = half_w,
                .h = button_h,
            };
            widgets.button(r, &self.theme, rect, action.label, action.style, .{
                .hovered = sameHit(self.hot, action.hit),
                .disabled = action.disabled,
            }, u);
            if (!action.disabled) self.pushHit(rect, action.hit);
        }

        const secondary = [_]struct {
            label: []const u8,
            hit: Hit,
            disabled: bool,
        }{
            .{ .label = l10n.text(self.lang, .btn_open_dir), .hit = .instance_folder, .disabled = inst == null },
            .{ .label = l10n.text(self.lang, .btn_duplicate), .hit = .instance_duplicate, .disabled = inst == null or busy },
            .{ .label = l10n.text(self.lang, .btn_set_default), .hit = .instance_default, .disabled = inst == null },
            .{ .label = l10n.text(self.lang, .btn_delete), .hit = .instance_delete, .disabled = inst == null or busy },
        };
        const slot_w = (inner.w - gap_between * @as(f32, @floatFromInt(secondary.len - 1))) / @as(f32, @floatFromInt(secondary.len));
        var secondary_x = inner.x;
        for (secondary) |action| {
            const rect = Rect{ .x = secondary_x, .y = row2_y, .w = slot_w, .h = button_h };
            widgets.button(r, &self.theme, rect, action.label, .standard, .{
                .hovered = sameHit(self.hot, action.hit),
                .disabled = action.disabled,
            }, u);
            if (!action.disabled) self.pushHit(rect, action.hit);
            secondary_x = rect.right() + gap_between;
        }
    }

    // -------------------------------------------------------------- settings page

    fn paintSettings(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const cards = layouts.settings(body, u);
        const look = cards.appearance;
        widgets.card(r, &self.theme, look, u, false);
        const look_inner = look.inset(20 * u);
        self.cardTitle(r, .{ .x = look_inner.x, .y = look_inner.y, .w = look_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_look), u);

        // Accent preview stays in the card header.
        var accent_buf: [32]u8 = undefined;
        const accent_text = l10n.accentSwatch(&accent_buf, self.lang, @as(u24, @intCast((@as(u32, self.theme.accent.r) << 16) | (@as(u32, self.theme.accent.g) << 8) | self.theme.accent.b)));
        const accent_width = @ceil(draw.measure(r, accent_text, .{ .size = tokens.typography.caption.size * u, .bold = false, .family = .ui })) + 1;
        const swatch = Rect{ .x = look_inner.right() - accent_width - 28 * u, .y = look_inner.y + 1 * u, .w = 20 * u, .h = 20 * u };
        draw.fillRound(r, swatch, 4 * u, theme_mod.color(p.accent.base));
        widgets.label(
            r,
            &self.theme,
            .{ .x = swatch.right() + 8 * u, .y = swatch.y, .w = accent_width, .h = 20 * u },
            accent_text,
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
            .left,
        );

        const label_width = widgets.labelColumn(r, &.{ l10n.text(self.lang, .label_theme), l10n.text(self.lang, .label_language) }, u);
        paintChoices(self, .{ .label = .label_theme, .label_width = label_width, .selected = .{ .theme = self.theme.request }, .rect = .{ .x = look_inner.x, .y = look_inner.y + 32 * u, .w = look_inner.w, .h = 32 * u } }, [_]Choice{
            .{ .key = .theme_system, .hit = .{ .theme = .system } },
            .{ .key = .theme_light, .hit = .{ .theme = .light } },
            .{ .key = .theme_dark, .hit = .{ .theme = .dark } },
        });
        paintChoices(self, .{ .label = .label_language, .label_width = label_width, .selected = .{ .language = self.config.properties.language }, .rect = .{ .x = look_inner.x, .y = look_inner.y + 72 * u, .w = look_inner.w, .h = 32 * u } }, [_]Choice{
            .{ .key = .lang_system, .hit = .{ .language = .system } },
            .{ .key = .lang_zh, .hit = .{ .language = .zh_cn } },
            .{ .key = .lang_en, .hit = .{ .language = .en_us } },
        });

        const style_row = Rect{ .x = look_inner.x, .y = look_inner.y + 112 * u, .w = look_inner.w, .h = 32 * u };
        const picker_w = @min(156 * u, style_row.w * 0.48);
        const picker = Rect{ .x = style_row.right() - picker_w, .y = style_row.y, .w = picker_w, .h = style_row.h };
        self.formLabel(r, .{ .x = style_row.x, .y = style_row.y, .w = style_row.w - picker.w - 8 * u, .h = style_row.h }, l10n.text(self.lang, .label_nav_style), u);
        const style_open = self.flyout == .nav_style;
        const style_label = l10n.text(self.lang, if (self.config.settings.nav_style == .left) .nav_style_left else .nav_style_top);
        widgets.comboBox(r, &self.theme, picker, style_label, "", .{
            .hovered = sameHit(self.hot, .nav_style),
            .pressed = style_open,
            .focused = style_open,
        }, if (style_open) self.flyout_tween.value(nowMs()) else 0, u);
        self.nav_style_rect = picker;
        self.pushHit(picker, .nav_style);
        const sound_row = Rect{ .x = style_row.x, .y = style_row.y + 40 * u, .w = style_row.w, .h = style_row.h };
        const sound_switch = Rect{ .x = sound_row.right() - 40 * u, .y = sound_row.y, .w = 40 * u, .h = sound_row.h };
        self.formLabel(r, sound_row, l10n.text(self.lang, .label_element_sound), u);
        widgets.toggleSwitch(r, &self.theme, sound_switch, self.config.settings.element_sound, .{
            .hovered = sameHit(self.hot, .element_sound),
            .pressed = sameHit(self.pressed, .element_sound),
        }, self.toggleExpand(nowMs()), u);
        self.pushHit(sound_row, .element_sound);

        // ---- account
        const label_w = widgets.labelColumn(r, &.{ l10n.text(self.lang, .label_username), l10n.text(self.lang, .env_dir), l10n.text(self.lang, .label_memory_mb), l10n.text(self.lang, .label_global_jvm) }, u);
        const account = cards.account;
        widgets.card(r, &self.theme, account, u, false);
        const acc_inner = account.inset(20 * u);
        self.cardTitle(r, .{ .x = acc_inner.x, .y = acc_inner.y, .w = acc_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_account), u);
        self.formLabel(r, .{ .x = acc_inner.x, .y = acc_inner.y + 30 * u, .w = label_w, .h = 32 * u }, l10n.text(self.lang, .label_username), u);
        const user_rect = Rect{ .x = acc_inner.x + label_w, .y = acc_inner.y + 30 * u, .w = acc_inner.w - label_w, .h = 32 * u };
        widgets.textBox(r, &self.theme, user_rect, self.username.slice(), l10n.text(self.lang, .placeholder_username), self.username.caret, self.textBoxState(.username), u);
        self.pushHit(user_rect, .username);

        // ---- game
        const game = cards.game;
        widgets.card(r, &self.theme, game, u, false);
        const game_inner = game.inset(20 * u);
        self.cardTitle(r, .{ .x = game_inner.x, .y = game_inner.y, .w = game_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_game), u);

        self.formLabel(r, .{ .x = game_inner.x, .y = game_inner.y + 30 * u, .w = label_w, .h = 32 * u }, l10n.text(self.lang, .env_dir), u);
        const root_rect = Rect{ .x = game_inner.x + label_w, .y = game_inner.y + 30 * u, .w = game_inner.w - label_w, .h = 32 * u };
        widgets.textBox(r, &self.theme, root_rect, self.game_root.slice(), "…\\.minecraft", self.game_root.caret, self.textBoxState(.game_root), u);
        self.pushHit(root_rect, .game_root);

        self.formLabel(r, .{ .x = game_inner.x, .y = game_inner.y + 74 * u, .w = label_w, .h = 32 * u }, l10n.text(self.lang, .label_memory_mb), u);
        // NumberBox pattern: the text field carries two attached spin buttons.
        const mem_rect = Rect{ .x = game_inner.x + label_w, .y = game_inner.y + 74 * u, .w = 160 * u, .h = 32 * u };
        widgets.textBox(r, &self.theme, mem_rect, self.memory.slice(), "2048", self.memory.caret, self.textBoxState(.memory), u);
        self.pushHit(mem_rect, .memory);

        const dec_rect = Rect{
            .x = mem_rect.right() - 56 * u,
            .y = mem_rect.y + 1 * u,
            .w = 28 * u,
            .h = mem_rect.h - 2 * u,
        };
        widgets.spinButton(r, &self.theme, dec_rect, "\u{e70d}", .{
            .hovered = sameHit(self.hot, .memory_dec),
            .pressed = sameHit(self.pressed, .memory_dec),
        }, u);
        self.pushHit(dec_rect, .memory_dec);

        const inc_rect = Rect{
            .x = dec_rect.right(),
            .y = dec_rect.y,
            .w = dec_rect.w,
            .h = dec_rect.h,
        };
        widgets.spinButton(r, &self.theme, inc_rect, "\u{e70e}", .{
            .hovered = sameHit(self.hot, .memory_inc),
            .pressed = sameHit(self.pressed, .memory_inc),
        }, u);
        self.pushHit(inc_rect, .memory_inc);

        const jvm_rect = Rect{ .x = game_inner.x + label_w, .y = game_inner.y + 158 * u, .w = game_inner.w - label_w, .h = 32 * u };
        self.formLabel(r, .{ .x = game_inner.x, .y = jvm_rect.y, .w = label_w, .h = 32 * u }, l10n.text(self.lang, .label_global_jvm), u);
        widgets.textBox(r, &self.theme, jvm_rect, self.jvm_args.slice(), l10n.text(self.lang, .placeholder_jvm), self.jvm_args.caret, self.textBoxState(.jvm_args), u);
        self.pushHit(jvm_rect, .jvm_args);

        const check_rect = Rect{ .x = game_inner.x + label_w, .y = game_inner.y + 118 * u, .w = game_inner.w - label_w, .h = 28 * u };
        widgets.checkbox(r, &self.theme, check_rect, self.config.launch.check_resources, .{
            .hovered = sameHit(self.hot, .check_assets),
            .pressed = sameHit(self.pressed, .check_assets),
        }, u);
        widgets.label(
            r,
            &self.theme,
            .{ .x = check_rect.x + 28 * u, .y = check_rect.y, .w = check_rect.w - 28 * u, .h = 28 * u },
            l10n.text(self.lang, .check_verify_assets),
            tokens.typography.body,
            theme_mod.color(p.text_secondary),
            u,
            .left,
        );
        self.pushHit(check_rect, .check_assets);

        // ---- java
        const java_card = cards.java;
        widgets.card(r, &self.theme, java_card, u, false);
        const java_inner = java_card.inset(20 * u);
        self.cardTitle(r, .{ .x = java_inner.x, .y = java_inner.y, .w = java_inner.w - 28 * u, .h = 22 * u }, l10n.text(self.lang, .card_java), u);
        // A determinate ring while the Mojang runtime downloads.
        const ring_busy = self.javaDownloadBusy();
        if (ring_busy) {
            const fraction = blk: {
                self.java_download.mutex.lock();
                defer self.java_download.mutex.unlock();
                break :blk self.java_download.fraction() orelse 0.0;
            };
            widgets.progressRing(
                r,
                &self.theme,
                .{ .x = java_inner.right() - 22 * u, .y = java_inner.y, .w = 22 * u, .h = 22 * u },
                fraction,
                u,
            );
        }
        var java_caption_buf: [192]u8 = undefined;
        self.labelPathElided(
            r,
            .{ .x = java_inner.x, .y = java_inner.y + 28 * u, .w = java_inner.w, .h = 40 * u },
            self.javaCaption(&java_caption_buf),
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
        );
        var mft_caption_buf: [192]u8 = undefined;
        self.labelPathElided(
            r,
            .{ .x = java_inner.x, .y = java_inner.y + 70 * u, .w = java_inner.w, .h = 24 * u },
            mftCaption(self, &mft_caption_buf),
            tokens.typography.caption,
            theme_mod.color(p.text_tertiary),
            u,
        );
        const mft_active = mftSearchBusy(self);
        const mft_pending = self.mft_worker != null;
        const mft_stopping = self.mft_search.cancel_requested.load(.acquire);
        const mft_search_rect = Rect{ .x = java_inner.x, .y = java_inner.y + 100 * u, .w = 188 * u, .h = 32 * u };
        const mft_button_label = if (mft_active)
            (if (mft_stopping) l10n.text(self.lang, .btn_stopping) else l10n.text(self.lang, .btn_stop_scan))
        else if (mft_pending)
            l10n.text(self.lang, .btn_collect)
        else
            l10n.text(self.lang, .btn_scan_mft);
        widgets.button(r, &self.theme, mft_search_rect, mft_button_label, .standard, .{
            .hovered = sameHit(self.hot, .java_mft_search),
            .disabled = mft_pending and (!mft_active or mft_stopping),
        }, u);
        if (!mft_pending or (mft_active and !mft_stopping)) self.pushHit(mft_search_rect, .java_mft_search);

        const refind_rect = Rect{ .x = java_inner.right() - 120 * u, .y = java_inner.bottom() - 32 * u, .w = 120 * u, .h = 32 * u };
        widgets.button(r, &self.theme, refind_rect, l10n.text(self.lang, .btn_refind), .standard, .{ .hovered = sameHit(self.hot, .refind_java) }, u);
        self.pushHit(refind_rect, .refind_java);

        // Runtime picker: a WinUI ComboBox whose flyout lists every detected
        // runtime; the choice is persisted as config.java_path.
        const java_open = self.flyout == .java;
        var combo_label: []const u8 = l10n.text(self.lang, .placeholder_no_java);
        if (self.runtime_index < self.runtimes.len) {
            combo_label = self.runtimeShortLabel(self.runtime_index);
        }
        var combo_right = refind_rect.x - 8 * u;
        if (!self.javaSatisfied()) {
            // No detected runtime can run this version: offer Mojang's own runtime.
            const busy = self.javaDownloadBusy();
            var label_buf: [32]u8 = undefined;
            const text = if (busy)
                l10n.text(self.lang, .btn_downloading)
            else
                l10n.downloadJava(&label_buf, self.lang, self.requiredJavaMajor() orelse 0);
            const download_rect = Rect{ .x = refind_rect.x - 8 * u - 116 * u, .y = refind_rect.y, .w = 116 * u, .h = 32 * u };
            widgets.button(r, &self.theme, download_rect, text, .accent, .{
                .hovered = sameHit(self.hot, .java_download),
                .disabled = busy,
            }, u);
            if (!busy) self.pushHit(download_rect, .java_download);
            combo_right = download_rect.x - 8 * u;
        }
        const java_combo_rect = Rect{ .x = java_inner.x, .y = refind_rect.y, .w = combo_right - java_inner.x, .h = 32 * u };
        widgets.comboBox(r, &self.theme, java_combo_rect, combo_label, l10n.text(self.lang, .placeholder_pick_runtime), .{
            .hovered = sameHit(self.hot, .java_pick) and !java_open,
            .pressed = java_open,
            .focused = java_open,
            .disabled = self.runtimes.len == 0,
        }, if (java_open) self.flyout_tween.value(nowMs()) else 0, u);
        if (self.runtimes.len > 0) self.pushHit(java_combo_rect, .java_pick);
        self.java_pick_rect = java_combo_rect;

        // ---- diagnostics
        const diag = cards.diagnostics;
        widgets.card(r, &self.theme, diag, u, false);
        const diag_inner = diag.inset(20 * u);
        self.cardTitle(r, .{ .x = diag_inner.x, .y = diag_inner.y, .w = diag_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_diag), u);

        paintChoices(self, .{ .label = .label_level, .label_width = widgets.labelColumn(r, &.{l10n.text(self.lang, .label_level)}, u), .selected = .{ .log_level = self.log_level }, .rect = .{ .x = diag_inner.x, .y = diag_inner.y + 32 * u, .w = diag_inner.w, .h = 32 * u } }, [_]Choice{
            .{ .key = .level_debug, .hit = .{ .log_level = 0 } },
            .{ .key = .level_info, .hit = .{ .log_level = 1 } },
            .{ .key = .level_warn, .hit = .{ .log_level = 2 } },
            .{ .key = .level_err, .hit = .{ .log_level = 3 } },
        });

        const export_rect = Rect{ .x = diag_inner.x, .y = diag_inner.bottom() - 32 * u, .w = 140 * u, .h = 32 * u };
        widgets.button(r, &self.theme, export_rect, l10n.text(self.lang, .btn_export_diag), .standard, .{ .hovered = sameHit(self.hot, .export_diag) }, u);
        self.pushHit(export_rect, .export_diag);

        self.labelPathElided(
            r,
            .{ .x = export_rect.right() + 12 * u, .y = export_rect.y, .w = diag_inner.right() - export_rect.right() - 12 * u, .h = 32 * u },
            self.launcher_dir,
            tokens.typography.caption,
            theme_mod.color(p.text_tertiary),
            u,
        );
    }

    // ------------------------------------------------------------------- flyout

    /// The ComboBox flyout: a floating surface that fades + slides in over
    /// 250ms (WinUI OverlayOpeningAnimation), closes over 167ms, lists every
    /// option with an accent pill on the selected one, and light-dismisses.
    fn paintFlyout(self: *App, u: f32, width: f32, height: f32) void {
        if (self.flyout == .none) return;
        const r = &self.renderer;
        const alpha = self.flyout_tween.value(nowMs());
        const top = title_bar.height * u;
        const bounds = Rect{ .x = 0, .y = top, .w = width, .h = height - top };
        const layout = ui.flyout.arrange(.{
            .bounds = bounds,
            .anchor = self.flyout_anchor,
            .scale = u,
            .count = self.flyoutCount(),
            .first = self.flyout_first,
            .reveal = self.flyout_cursor,
            .progress = alpha,
        }) orelse {
            self.flyout = .none;
            return;
        };
        self.flyout_first = layout.first;
        if (self.flyout_tween.to == 1) self.pushHit(.{ .x = 0, .y = 0, .w = width, .h = height }, .dismiss);
        if (alpha <= 0.002) return;
        draw.pushClip(r, draw.intersection(bounds, layout.rect.inset(-12 * u)));
        defer draw.popClip(r);
        if (alpha < 1) draw.pushOpacity(r, alpha);
        defer if (alpha < 1) draw.popOpacity(r);
        ui.flyout.paintSurface(r, &self.theme, layout);
        const selected = self.flyoutSelectedIndex();
        for (layout.first..layout.end) |index| {
            const hit: Hit = .{ .flyout_option = index };
            const icon = if (self.flyout == .nav_more) self.menu[nav.overflowIndex(&self.menu, index) orelse continue].icon else "";
            const row = ui.flyout.paintOption(r, &self.theme, layout, index, .{
                .label = self.flyoutOptionText(index),
                .selected = selected == index,
                .icon = icon,
                .hovered = sameHit(self.hot, hit),
                .focused = self.keyboard != null and self.flyout_cursor == index,
            });
            if (self.flyout_tween.to == 1) self.pushHit(draw.intersection(row, bounds), hit);
        }
    }

    /// Applies the option the user just picked, then starts the close fade.
    fn commitFlyout(self: *App, index: usize) void {
        if (self.flyout_tween.to == 0 or index >= self.flyoutCount()) return;
        self.closeFlyout();
        switch (self.flyout) {
            .nav_style => {
                const style: config_mod.NavStyle = if (index == 0) .left else .top;
                if (style != self.config.settings.nav_style) {
                    self.config.settings.nav_style = style;
                    self.flyout = .none;
                    self.hot = null;
                    self.scrolls[@backingInt(Page.settings)].offset = 0;
                    self.saveConfig();
                }
            },
            .nav_more => {
                const i = nav.overflowIndex(&self.menu, index) orelse return;
                self.flyout = .none;
                navigate(self, nav_pages[i], .forward);
            },
            .version => {
                if (index < self.version_ids.items.len) {
                    self.version_index = index;
                    self.version.set(self.version_ids.items[index]);
                }
            },
            .java => self.pickGlobalJava(index),
            .instance_java => self.pickInstanceJava(index),
            .none => {},
        }
        self.invalidate();
    }

    // ------------------------------------------------------------------- logs page

    fn paintLogs(self: *App, u: f32, body: Rect) void {
        self.ensureLogRing();
        const r = &self.renderer;
        const p = &self.theme.palette;

        const card_rect = Rect{ .x = body.x, .y = body.y, .w = body.w, .h = body.h };
        widgets.card(r, &self.theme, card_rect, u, false);
        const inner = card_rect.inset(16 * u);

        // Toolbar
        const bar_h = 32 * u;
        const clear_rect = Rect{ .x = inner.x, .y = inner.y, .w = 88 * u, .h = bar_h };
        widgets.button(r, &self.theme, clear_rect, l10n.text(self.lang, .btn_clear), .standard, .{ .hovered = sameHit(self.hot, .log_clear) }, u);
        self.pushHit(clear_rect, .log_clear);

        const auto_rect = Rect{ .x = clear_rect.right() + 10 * u, .y = inner.y, .w = 130 * u, .h = bar_h };
        widgets.toggleSwitch(r, &self.theme, auto_rect, self.log_autoscroll, .{
            .hovered = sameHit(self.hot, .log_autoscroll),
            .pressed = sameHit(self.pressed, .log_autoscroll),
        }, self.toggleExpand(nowMs()), u);
        widgets.label(
            r,
            &self.theme,
            .{ .x = auto_rect.x + 50 * u, .y = auto_rect.y, .w = 120 * u, .h = bar_h },
            l10n.text(self.lang, .label_autoscroll),
            tokens.typography.body,
            theme_mod.color(p.text_secondary),
            u,
            .left,
        );
        self.pushHit(.{ .x = auto_rect.x, .y = auto_rect.y, .w = 170 * u, .h = bar_h }, .log_autoscroll);

        var count_buf: [64]u8 = undefined;
        const count_text = l10n.logCount(&count_buf, self.lang, self.logCount());
        widgets.label(
            r,
            &self.theme,
            .{ .x = inner.right() - 220 * u, .y = inner.y, .w = 220 * u, .h = bar_h },
            count_text,
            tokens.typography.caption,
            theme_mod.color(p.text_tertiary),
            u,
            .right,
        );

        // Log body
        const log_rect = Rect{
            .x = inner.x,
            .y = inner.y + bar_h + 10 * u,
            .w = inner.w,
            .h = inner.h - bar_h - 10 * u,
        };
        draw.fillRound(r, log_rect, 4 * u, Color.hex(0x000000).withAlpha(if (self.theme.isDark()) 0.25 else 0.04));

        const line_h = 18 * u;
        const visible = @max(@as(usize, @intFromFloat(@floor((log_rect.h - 16 * u) / line_h))), 1);
        const total = self.logCount();
        const max_scroll = if (total > visible) total - visible else 0;
        if (self.log_scroll > max_scroll) self.log_scroll = max_scroll;
        const first = if (total > visible) total - visible - self.log_scroll else 0;

        draw.pushClip(r, log_rect);
        defer draw.popClip(r);

        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const index = first + row;
            if (index >= total) break;
            const line = self.logLine(index);

            var color_value = p.text_secondary;
            if (std.mem.indexOf(u8, line, "ERROR") != null) color_value = p.critical;
            if (std.mem.indexOf(u8, line, "WARN") != null) color_value = p.caution;
            if (std.mem.indexOf(u8, line, "DEBUG") != null) color_value = p.text_tertiary;

            draw.text(r, line, .{
                .x = log_rect.x + 12 * u,
                .y = log_rect.y + 8 * u + @as(f32, @floatFromInt(row)) * line_h,
                .w = log_rect.w - 28 * u,
                .h = line_h,
            }, .{
                .size = 12 * u,
                .color = theme_mod.color(color_value),
                .family = .mono,
                .vcenter = false,
            });
        }

        paintScrollBar(self, .list, log_rect.inset(6 * u), frame.rows(first, visible, total));
    }

    // ------------------------------------------------------------------- launching

    fn statusText(self: *App) []const u8 {
        if (self.running and !self.progress.finished) return l10n.stageText(self.lang, self.progress.stage);
        if (self.progress.finished) {
            return if (self.progress.ok) l10n.text(self.lang, .status_done) else l10n.text(self.lang, .status_failed);
        }
        return l10n.text(self.lang, .status_ready);
    }

    fn statusColor(self: *App) tokens.Rgba {
        const p = &self.theme.palette;
        if (self.running and !self.progress.finished) return p.accent.light1;
        if (self.progress.finished) {
            return if (self.progress.ok) p.success else p.critical;
        }
        return p.text_tertiary;
    }

    fn progressFraction(self: *App) f32 {
        if (self.progress.finished) return if (self.progress.ok) 1 else 0;
        if (self.progress.total == 0) return 0;
        return @as(f32, @floatFromInt(self.progress.done)) / @as(f32, @floatFromInt(self.progress.total));
    }

    fn startLaunch(self: *App) void {
        self.startLaunchMode(.play);
    }

    /// What the Launcher button does: play for real, or run the whole preparation
    /// and stop before java (`校验并修复`).
    const LaunchMode = enum { play, verify };

    fn startLaunchMode(self: *App, mode: LaunchMode) void {
        if (self.running) return;
        self.ensureInstances();

        const username = self.username.slice();
        self.detail_len = 0;

        if (username.len == 0) {
            self.logger.log(.warn, "launch", "用户名为空", .{});
            return;
        }

        // An instance carries its own version, memory, JVM arguments and isolated
        // game directory; the 主页 fields only drive the first launch, before any
        // instance exists.
        const instance = self.selectedInstance();
        self.running_instance = if (instance != null) self.selected_instance else std.math.maxInt(usize);
        const version_id = if (instance) |inst| inst.version_id else self.version.slice();
        if (version_id.len == 0) {
            self.logger.log(.warn, "launch", "版本号为空", .{});
            self.setDetailText(l10n.text(self.lang, .detail_need_version));
            return;
        }

        // Validate before spawning the worker so the error is immediate.
        const json_path = self.dirs.versionJson(version_id) catch null;
        if (json_path) |path| {
            defer self.dirs.allocator.free(path);
            var file = mcl.io_fs.cwd().openFile(path, .{}) catch {
                self.logger.log(.err, "launch", "找不到版本文件: {s}", .{path});
                var detail_buf: [512]u8 = undefined;
                self.setDetailText(l10n.detailVersionNotFound(&detail_buf, self.lang, self.dirs.versions, version_id));
                return;
            };
            file.close();
        }

        var args = WorkerArgs{
            .app = self,
            .username = self.allocator.dupe(u8, username) catch return,
            .version_id = undefined,
            .check_assets = if (instance) |inst| inst.check_assets else self.config.launch.check_resources,
            .auto_complete = self.config.launch.auto_completion,
            .concurrent_threads = self.config.settings.downloading_concurrent_threads,
            .dry_run = mode == .verify,
        };
        args.version_id = self.allocator.dupe(u8, version_id) catch {
            self.allocator.free(args.username);
            return;
        };

        const jvm_source = if (instance) |inst|
            (if (inst.jvm_args.len > 0) inst.jvm_args else self.config.jvm.custom_args)
        else
            self.config.jvm.custom_args;
        if (jvm_source.len > 0) args.jvm_args = self.allocator.dupe(u8, jvm_source) catch "";

        if (instance) |inst| {
            if (self.store) |*store| args.game_dir = inst.minecraftDir(self.allocator, store.root) catch null;
            if (inst.java_path.len > 0) args.java_path = self.allocator.dupe(u8, inst.java_path) catch null;
            if (inst.memory_mb > 0) args.memory_mb = inst.memory_mb;
        }
        if (args.java_path == null and self.config.jvm.selected.len > 0) {
            args.java_path = self.allocator.dupe(u8, self.config.jvm.selected) catch null;
        }
        // `[jvm].auto` = 自动为选定实例挑一个合适的 JRE。关闭时不允许
        // 静默回落到全机搜索：没有显式选择就直接拒绝启动。
        if (args.java_path == null and !self.config.jvm.auto) {
            self.allocator.free(args.username);
            self.allocator.free(args.version_id);
            if (args.game_dir) |dir| self.allocator.free(dir);
            if (args.jvm_args.len > 0) self.allocator.free(args.jvm_args);
            self.logger.log(.warn, "launch", "未选择 Java 运行时（jvm.auto = false）", .{});
            self.setDetailText(l10n.text(self.lang, .detail_need_java));
            return;
        }
        if (args.memory_mb == null) args.memory_mb = self.config.jvm.mem;

        self.progress.mutex.lock();
        self.progress.reset();
        self.progress.mutex.unlock();

        self.logger.log(.info, "launch", "{s} {s}（离线用户 {s}）", .{
            if (mode == .verify) "校验" else "启动",
            version_id,
            username,
        });
        self.running = true;
        self.last_stage = .idle;
        self.last_event_serial = 0;

        const thread = std.Thread.spawn(.{}, workerMain, .{args}) catch |err| {
            args.deinit(self.allocator);
            self.running = false;
            self.logger.log(.err, "launch", "无法创建启动线程: {s}", .{@errorName(err)});
            return;
        };
        thread.detach();
        self.invalidate();
    }

    /// Stop a running game by pid. The worker thread owns the child handle and
    /// reaps it via `child.wait()`, so terminating by pid keeps the termination
    /// path entirely out of the worker and cannot race with it.
    fn terminateGame(self: *App) void {
        const pid = self.game_pid;
        if (pid == 0) return;

        // PROCESS_TERMINATE; no inherit.
        const handle = c.OpenProcess(0x0001, 0, pid);
        if (handle == null) {
            self.logger.log(.err, "launch", "无法结束游戏进程 {d}（已退出或权限不足）", .{pid});
            return;
        }
        defer _ = c.CloseHandle(handle);

        if (c.TerminateProcess(handle, 1) == 0) {
            self.logger.log(.err, "launch", "结束游戏进程 {d} 失败", .{pid});
            return;
        }
        self.logger.log(.warn, "launch", "已结束游戏进程 {d}", .{pid});
        self.invalidate();
    }

    fn pollWorker(self: *App) void {
        if (!self.running) return;

        self.progress.mutex.lock();
        const stage = self.progress.stage;
        const finished = self.progress.finished;
        const ok = self.progress.ok;
        const done = self.progress.done;
        const total = self.progress.total;
        const event = self.progress.event;
        const event_serial = self.progress.event_serial;
        const game_pid = self.progress.game_pid;
        const exit_code = self.progress.exit_code;
        self.progress.mutex.unlock();

        self.game_pid = game_pid;

        if (stage != self.last_stage and stage != .idle) {
            self.last_stage = stage;
            self.logger.log(.info, "stage", "{s}", .{l10n.stageText(self.lang, stage)});
        }

        if (event_serial != self.last_event_serial) {
            self.last_event_serial = event_serial;
            if (event) |value| {
                // The pipeline publishes data; the shell owns the words.
                var event_buf: [192]u8 = undefined;
                self.setDetailText(l10n.eventText(&event_buf, self.lang, &value));
            }
        } else if (total > 0 and !finished) {
            const mib = @as(f64, @floatFromInt(done)) / (1024.0 * 1024.0);
            const total_mib = @as(f64, @floatFromInt(total)) / (1024.0 * 1024.0);
            const percent = if (total == 0) 0 else done * 100 / total;
            var bytes_buf: [96]u8 = undefined;
            self.setDetailText(l10n.bytesProgress(&bytes_buf, self.lang, mib, total_mib, percent));
        }

        if (finished) {
            self.running = false;
            if (self.running_install) {
                self.running_install = false;
                if (ok) {
                    self.logger.log(.info, "versions", "远程版本安装完成", .{});
                    self.reloadVersions();
                } else {
                    self.logger.log(.err, "versions", "远程版本安装失败", .{});
                }
            } else if (ok) {
                self.logger.log(.info, "launch", "启动流程完成", .{});
                // A non-zero exit usually means a crash; the game writes its own
                // report, so point at the folder instead of guessing.
                if (exit_code > 0) {
                    self.logger.log(.warn, "launch", "游戏以退出码 {d} 结束，请查看 crash-reports 目录", .{exit_code});
                    self.reportCrashFiles();
                }
            } else {
                self.logger.log(.err, "launch", "启动流程失败", .{});
            }
        }
        self.invalidate();
    }

    /// Lists the newest file in `<game dir>/crash-reports`, if the game left one.
    fn reportCrashFiles(self: *App) void {
        const game_dir = blk: {
            if (self.selectedInstance()) |inst| {
                if (self.store) |*store| {
                    if (inst.minecraftDir(self.allocator, store.root)) |dir| {
                        break :blk dir;
                    } else |_| {}
                }
            }
            break :blk self.allocator.dupe(u8, self.dirs.root) catch return;
        };
        defer self.allocator.free(game_dir);

        const path = std.fs.path.join(self.allocator, &.{ game_dir, "crash-reports" }) catch return;
        defer self.allocator.free(path);

        var dir = mcl.io_fs.cwd().openDir(path, .{ .iterate = true }) catch {
            self.logger.log(.info, "launch", "没有找到 crash-reports 目录", .{});
            return;
        };
        defer dir.close();

        var newest: ?[]const u8 = null;
        // std.Io.File.Stat.mtime is an Io.Timestamp (nanoseconds), not an int.
        var newest_ns: i96 = 0;
        defer if (newest) |name| self.allocator.free(name);

        var iterator = dir.iterate();
        while (iterator.next() catch null) |entry| {
            if (entry.kind != .file) continue;
            const stat = dir.statFile(entry.name) catch continue;
            const stamp = stat.mtime.nanoseconds;
            if (newest == null or stamp > newest_ns) {
                if (newest) |old| self.allocator.free(old);
                newest = self.allocator.dupe(u8, entry.name) catch null;
                newest_ns = stamp;
            }
        }
        if (newest) |name| self.logger.log(.warn, "launch", "崩溃报告: {s}", .{name});
    }

    fn setDetail(self: *App, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.detail_buf, fmt, args) catch "";
        self.detail_len = text.len;
    }

    /// Detail line from an already formatted (and already localized) string.
    fn setDetailText(self: *App, text: []const u8) void {
        const n = @min(text.len, self.detail_buf.len);
        @memcpy(self.detail_buf[0..n], text[0..n]);
        self.detail_len = n;
    }

    // --------------------------------------------------------------------- input

    fn activate(self: *App, hit: Hit) void {
        switch (hit) {
            .cap_min, .cap_max, .cap_close, .back, .hamburger, .dismiss, .dismiss_pane, .scroll_bar, .pane, .flyout_option, .nav_more, .nav_style, .version, .java_pick, .instance_java_pick, .username, .game_root, .memory, .instance_name, .instance_jvm, .jvm_args => {},
            else => feedback.request(&self.sounds, .invoke),
        }
        switch (hit) {
            .pane, .scroll_bar => return,
            .java_mft_search => {
                if (mftSearchBusy(self)) {
                    requestMftSearchCancel(self);
                } else if (self.mft_worker == null) {
                    startMftSearch(self);
                }
                self.invalidate();
            },
            .back => {
                const last = self.history.pop() orelse return;
                feedback.request(&self.sounds, .go_back);
                navigate(self, last, .back);
            },
            .hamburger, .dismiss_pane => {
                if (hit == .dismiss_pane and !nav.isOverlayOpen(&self.navigation)) return;
                self.setFocus(.none);
                nav.toggle(&self.navigation, nowMs(), self.motion_mode);
                feedback.request(&self.sounds, if (self.navigation.expansion.to == 1) .show else .hide);
                self.invalidate();
            },
            .nav_more => self.openFlyout(.nav_more, self.more_rect orelse return),
            .nav_style => self.openFlyout(.nav_style, self.nav_style_rect),
            .element_sound => {
                self.config.settings.element_sound = !self.config.settings.element_sound;
                self.saveConfig();
                self.invalidate();
            },
            .cap_min => {
                _ = c.ShowWindow(self.hwnd, c.SW_MINIMIZE);
            },
            .cap_max => {
                if (c.IsZoomed(self.hwnd) != 0) {
                    _ = c.ShowWindow(self.hwnd, c.SW_RESTORE);
                } else {
                    _ = c.ShowWindow(self.hwnd, c.SW_MAXIMIZE);
                }
            },
            .cap_close => {
                c.PostQuitMessage(0);
            },
            .nav => |page| navigate(self, page, .forward),
            .launch, .instance_launch => self.startLaunch(),
            .instance_verify => self.startLaunchMode(.verify),
            .cancel => if (self.game_pid != 0) self.terminateGame() else self.progress.requestCancel(),
            inline .username, .game_root, .memory, .instance_name, .instance_jvm, .jvm_args => |_, tag| {
                self.setFocus(@unionInit(Focus, @tagName(tag), {}));
                const field = &@field(self, @tagName(tag));
                field.caret = field.len;
                self.invalidate();
            },
            .version => {
                // The version picker is a ComboBox: clicking it opens the flyout.
                if (self.version_ids.items.len == 0) {
                    self.invalidate();
                    return;
                }
                if (self.flyout == .version) {
                    self.closeFlyout();
                } else {
                    self.setFocus(.none);
                    self.openFlyout(.version, self.version_rect);
                }
                self.invalidate();
            },
            .theme => |request| {
                self.theme.setRequest(request);
                system.setDarkTitleBar(self.hwnd, self.theme.isDark());
                self.saveConfig();
                self.invalidate();
            },
            .language => |request| {
                self.config.properties.language = request;
                self.lang = resolveLang(request);
                self.saveConfig();
                self.invalidate();
            },
            .check_assets => {
                self.config.launch.check_resources = !self.config.launch.check_resources;
                self.saveConfig();
                self.invalidate();
            },
            .export_diag => {
                const out = std.fs.path.join(self.allocator, &.{ self.launcher_dir, "diagnostics.txt" }) catch return;
                defer self.allocator.free(out);
                const log_path = std.fs.path.join(self.allocator, &.{ self.launcher_dir, "launcher.log" }) catch return;
                defer self.allocator.free(log_path);
                logging.exportDiagnostics(self.allocator, out, self.config_path, log_path) catch |err| {
                    self.logger.log(.err, "diag", "导出失败: {s}", .{@errorName(err)});
                    self.invalidate();
                    return;
                };
                self.logger.log(.info, "diag", "诊断包已导出: {s}", .{out});
                self.invalidate();
            },
            .refind_java => {
                self.refreshJava() catch {};
                self.invalidate();
            },
            .java_download => self.startJavaDownload(),
            .java_pick => {
                if (self.flyout == .java) {
                    self.closeFlyout();
                } else {
                    self.openFlyout(.java, self.java_pick_rect);
                }
                self.invalidate();
            },
            .log_level => |level| {
                self.log_level = level;
                self.logger.setMinLevel(@fromBackingInt(@intCast(@min(level, 3))));
                self.saveConfig();
                self.invalidate();
            },
            .version_row => |index| {
                if (index < self.version_ids.items.len) {
                    self.version_index = index;
                    self.version.set(self.version_ids.items[index]);
                    self.invalidate();
                }
            },
            .flyout_option => |index| self.commitFlyout(index),
            .dismiss => {
                self.closeFlyout();
                self.invalidate();
            },
            .version_launch => {
                if (self.version_index < self.version_ids.items.len) {
                    self.version.set(self.version_ids.items[self.version_index]);
                    self.startLaunchMode(.play);
                }
            },
            .version_verify => {
                if (self.version_index < self.version_ids.items.len) {
                    self.version.set(self.version_ids.items[self.version_index]);
                    self.startLaunchMode(.verify);
                }
            },
            .version_new_instance => {
                if (self.version_index < self.version_ids.items.len) {
                    self.version.set(self.version_ids.items[self.version_index]);
                    self.createInstance();
                    navigate(self, .instances, .forward);
                }
            },
            .version_remote_install => self.startRemoteInstall(),
            .instance => |index| {
                if (index < self.instances.len) {
                    self.selected_instance = index;
                    const inst = &self.instances[index];
                    self.version.set(inst.version_id);
                    self.instance_name.set(inst.name);
                    self.instance_jvm.set(inst.jvm_args);
                    self.setConfigString(&self.config.launcher.selected_instance, inst.id);
                    self.saveConfig();
                    self.invalidate();
                }
            },
            .instance_default => {
                if (self.selectedInstance()) |inst| {
                    self.setConfigString(&self.config.launcher.selected_instance, inst.id);
                    self.saveConfig();
                    self.logger.log(.info, "instances", "默认实例: {s}", .{inst.name});
                    self.invalidate();
                }
            },
            .instance_new => self.createInstance(),
            .instance_duplicate => self.duplicateSelectedInstance(),
            .instance_folder => self.openInstanceFolder(),
            .version_folder => self.openVersionFolder(),
            .instance_delete => self.deleteSelectedInstance(),
            .instance_memory_dec => self.instanceMemoryStep(-1),
            .instance_memory_inc => self.instanceMemoryStep(1),
            .instance_java_pick => {
                if (self.flyout == .instance_java) {
                    self.closeFlyout();
                } else {
                    self.openFlyout(.instance_java, self.instance_java_rect);
                }
                self.invalidate();
            },
            .instance_check => self.instanceToggleCheck(),
            .log_clear => {
                if (self.log_ring) |ring| {
                    ring.mutex.lock();
                    ring.head = 0;
                    ring.count = 0;
                    ring.mutex.unlock();
                }
                self.invalidate();
            },
            .log_autoscroll => {
                self.log_autoscroll = !self.log_autoscroll;
                self.autoscroll_tween.begin(nowMs(), self.autoscroll_tween.value(nowMs()), if (self.log_autoscroll) 1 else 0, self.motionMs(anim.faster_ms), .fast_out_slow_in);
                self.invalidate();
            },
            .memory_dec => self.adjustMemory(-512),
            .memory_inc => self.adjustMemory(512),
        }
    }

    fn adjustMemory(self: *App, delta: i32) void {
        const current: i32 = @intCast(self.memory.toInt() orelse self.config.jvm.mem);
        var next = current + delta;
        next = @max(next, @as(i32, @intCast(config_mod.min_memory_mb)));
        next = @min(next, @as(i32, @intCast(config_mod.max_memory_mb)));

        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{@as(u32, @intCast(next))}) catch return;
        self.memory.set(text);
        self.config.jvm.mem = @intCast(next);
        self.saveConfig();
        self.invalidate();
    }

    fn commitField(self: *App, focus: Focus) void {
        switch (focus) {
            .game_root => {
                // Re-point the directories when the user finishes editing the path.
                const new_root = self.game_root.slice();
                if (new_root.len == 0 or std.mem.eql(u8, new_root, self.dirs.root)) return;
                const dirs = paths.GameDirs.init(self.allocator, new_root) catch return;
                self.dirs.deinit();
                self.dirs = dirs;
                self.config.setActiveRoot(self.allocator, self.dirs.root) catch |err| {
                    self.logger.log(.warn, "config", "游戏目录写入失败: {s}", .{@errorName(err)});
                };
                self.saveConfig();
                self.logger.log(.info, "config", "游戏目录改为 {s}", .{self.dirs.root});
            },
            .memory => {
                if (self.memory.toInt()) |value| {
                    self.config.jvm.mem = @intCast(std.math.clamp(value, config_mod.min_memory_mb, config_mod.max_memory_mb));
                }
                self.resetMemoryField() catch {};
                self.saveConfig();
            },
            .username => {
                self.setConfigString(&self.config.auth.selected_offline_username, self.username.slice());
                self.upsertOfflineUsername(self.username.slice());
                self.saveConfig();
            },
            .instance_name => self.renameSelectedInstance(),
            .instance_jvm => self.saveSelectedJvmArgs(),
            .jvm_args => {
                self.setConfigString(&self.config.jvm.custom_args, self.jvm_args.slice());
                self.saveConfig();
            },
            .none => {},
        }
    }

    fn focusedField(self: *App) ?*TextField {
        return switch (self.focus) {
            .username => &self.username,
            .game_root => &self.game_root,
            .memory => &self.memory,
            .instance_name => &self.instance_name,
            .instance_jvm => &self.instance_jvm,
            .jvm_args => &self.jvm_args,
            .none => null,
        };
    }

    fn onKeyDown(self: *App, vk: usize) void {
        const ctrl = (@as(u16, @bitCast(c.GetKeyState(c.VK_CONTROL))) & 0x8000) != 0;
        const shift = (@as(u16, @bitCast(c.GetKeyState(c.VK_SHIFT))) & 0x8000) != 0;
        if (self.flyoutOpen()) return flyoutKey(self, vk);
        if (vk == c.VK_ESCAPE) {
            if (nav.isOverlayOpen(&self.navigation)) self.activate(.dismiss_pane);
            self.keyboard = null;
            self.setFocus(.none);
            self.invalidate();
            return;
        }
        const direction: ui.input.Direction = if (shift) .previous else .next;
        if (vk == c.VK_TAB) return focusStep(self, .{ .direction = direction, .scope = if (nav.isOverlayOpen(&self.navigation)) .group else .tab });
        if (vk == c.VK_F6) {
            if (self.navigation.mode == .minimal and !nav.isOverlayOpen(&self.navigation)) self.activate(.hamburger);
            self.keyboard = .{ .nav = self.page };
            self.setFocus(.none);
            feedback.request(&self.sounds, .focus);
            self.invalidate();
            return;
        }
        if (vk == c.VK_PRIOR or vk == c.VK_NEXT) {
            if (nav.isOverlayOpen(&self.navigation)) return;
            const focused_row = if (self.keyboard) |key| key == .instance or key == .version_row else false;
            const target: ScrollTarget = if (self.page == .logs or focused_row) .list else .page;
            const bar = self.regions[@backingInt(target)].bar orelse return;
            _ = scrollBy(self, target, if (vk == c.VK_PRIOR) -bar.view.visible else bar.view.visible);
            return;
        }
        if (self.keyboard) |key| {
            if (self.focus == .none and (vk == c.VK_RETURN or vk == c.VK_SPACE)) {
                for (self.hits.items) |entry| {
                    if (sameHit(entry.hit, key)) return self.activate(key);
                }
                return;
            }
            if (key == .nav or key == .nav_more) {
                const top = self.navigation.mode == .top;
                if (vk == (if (top) @as(usize, c.VK_LEFT) else c.VK_UP)) return focusStep(self, .{ .scope = .group, .direction = .previous });
                if (vk == (if (top) @as(usize, c.VK_RIGHT) else c.VK_DOWN)) return focusStep(self, .{ .scope = .group });
            }
            if (vk == c.VK_DOWN and (key == .nav_style or key == .version or key == .java_pick or key == .instance_java_pick)) return self.activate(key);
        }
        if (vk == c.VK_RETURN) {
            if (self.focus != .none) self.commitField(self.focus);
            if (self.page == .home and !nav.isOverlayOpen(&self.navigation)) {
                for (self.hits.items) |entry| if (entry.hit == .launch) return self.activate(.launch);
            }
            return;
        }
        if (vk == 0x56 and ctrl) {
            if (self.focusedField()) |field| pasteInto(field) catch {};
            self.invalidate();
            return;
        }

        const field = self.focusedField() orelse return;
        switch (vk) {
            c.VK_BACK => field.backspace(),
            c.VK_DELETE => field.deleteForward(),
            c.VK_LEFT => {
                field.caret = field.prevBoundary();
            },
            c.VK_RIGHT => {
                field.caret = field.nextBoundary();
            },
            c.VK_HOME => field.caret = 0,
            c.VK_END => field.caret = field.len,
            else => return,
        }
        self.invalidate();
    }

    fn pasteInto(field: *TextField) !void {
        const text = readClipboardText() orelse return;
        defer std.heap.page_allocator.free(text);
        for (text) |ch| {
            if (ch >= 32 and ch < 127) field.insert(ch);
        }
    }

    fn readClipboardText() ?[]u8 {
        if (c.OpenClipboard(null) == 0) return null;
        defer _ = c.CloseClipboard();

        const data = c.GetClipboardData(c.CF_UNICODETEXT);
        if (data == null) return null;
        const ptr = c.GlobalLock(data) orelse return null;
        defer _ = c.GlobalUnlock(data);

        const wide: [*:0]const u16 = @ptrCast(@alignCast(ptr));
        return std.unicode.utf16LeToUtf8Alloc(std.heap.page_allocator, std.mem.span(wide)) catch null;
    }

    /// `unit` is one UTF-16 code unit from WM_CHAR, so CJK input (and anything
    /// outside Latin-1, which is most of the world) reaches the buffer as UTF-8.
    /// Surrogate pairs are held until their low half arrives.
    fn onChar(self: *App, unit: u16) void {
        const field = self.focusedField() orelse return;
        field.insertCodeUnit(unit, &self.pending_high_surrogate);
        self.invalidate();
    }

    fn onMouseWheel(self: *App, delta: i16) void {
        if (delta == 0 or nav.isOverlayOpen(&self.navigation)) return;
        if (self.flyoutOpen()) {
            self.flyout_cursor = null;
            self.flyout_first = if (delta > 0) self.flyout_first -| 3 else self.flyout_first + 3;
            self.invalidate();
            return;
        }
        if (self.regions[@backingInt(ScrollTarget.list)].viewport) |viewport| {
            if (self.page == .logs or viewport.contains(self.pointer.x, self.pointer.y)) {
                const rows: f32 = @floatFromInt(@max(1, @divTrunc(@as(i32, @intCast(@abs(delta))), 40)));
                if (scrollBy(self, .list, if (delta > 0) -rows else rows)) return;
            }
        }
        _ = scrollBy(self, .page, -@as(f32, @floatFromInt(delta)) * 0.8);
    }

    // ------------------------------------------------------------------- window

};
fn initApp(self: *App, allocator: std.mem.Allocator, options: Options) !void {
    const launcher_dir = try App.launcherDir(allocator);
    errdefer allocator.free(launcher_dir);

    var logger = try logging.Logger.init(allocator, launcher_dir, .info);
    errdefer logger.deinit();

    const config_path = try config_mod.configPath(allocator, launcher_dir);
    errdefer allocator.free(config_path);
    var loaded = config_mod.load(allocator, config_path) catch |err| blk: {
        std.debug.print("config load failed: {s}\n", .{@errorName(err)});
        break :blk try config_mod.Config.defaults(allocator);
    };

    errdefer loaded.deinit(allocator);

    // settings.log / settings.log_level govern the launcher's own log only.
    logger.setMinLevel(@fromBackingInt(@min(@backingInt(loaded.settings.log_level), 3)));
    logger.disabled = !loaded.settings.log;

    // settings.dpi_awareness applies before the first window or device context
    // exists: an awareness context can only be set once per process.
    system.setProcessDpiAwareness(loaded.settings.dpi_awareness);

    var root_owned: ?[]const u8 = null;
    const root = if (options.root) |r| r else blk: {
        if (loaded.instances.selected.len > 0) break :blk loaded.instances.selected;
        if (loaded.instances.directories.len > 0) break :blk loaded.instances.directories[0];
        root_owned = try paths.defaultRoot(allocator);
        break :blk root_owned.?;
    };
    defer if (root_owned) |r| allocator.free(r);
    const dirs = try paths.GameDirs.init(allocator, root);

    self.* = App{
        .allocator = allocator,
        .dirs = dirs,
        .config = loaded,
        .config_path = config_path,
        .launcher_dir = launcher_dir,
        .logger = logger,
        .theme = Theme.init(switch (loaded.settings.theme) {
            .system => .system,
            .light => .light,
            .dark => .dark,
        }),
        .lang = resolveLang(loaded.properties.language),
        .motion_mode = if (system.prefersReducedMotion()) .reduced else .full,
        .log_level = @backingInt(loaded.settings.log_level),
        .username = TextField.init(if (options.username.len > 0) options.username else loaded.auth.selected_offline_username),
        .version = TextField.init(options.version),
        .game_root = TextField.init(dirs.root),
        .memory = TextField.init("2048"),
        .instance_name = TextField.init(""),
        .instance_jvm = TextField.init(""),
        .jvm_args = TextField.init(loaded.jvm.custom_args),
    };
}

pub fn run(allocator: std.mem.Allocator, options: Options) !void {
    const self = try allocator.create(App);
    errdefer allocator.destroy(self);
    try initApp(self, allocator, options);
    errdefer self.freeAppResources();

    try self.resetMemoryField();

    try self.logger.addListener(.{ .ctx = self, .on_record = onLogRecord });
    logging.global = &self.logger;

    // Installed versions (26.x only: this launcher deliberately scopes itself).
    if (self.dirs.listVersions(allocator, "26.")) |ids| {
        self.version_ids = ids;
    } else |err| {
        std.debug.print("listVersions failed: {s}\n", .{@errorName(err)});
    }
    if (self.version.len == 0 and self.version_ids.items.len > 0) {
        self.version.set(self.preferredVersionId());
    }

    // Instances are the unit of launching: every launch runs inside one, with
    // its own game directory, memory and Java settings.
    if (mcl.instances.Store.init(allocator, self.launcher_dir)) |store| {
        self.store = store;
    } else |err| {
        self.logger.log(.warn, "instances", "初始化实例目录失败: {s}", .{@errorName(err)});
    }
    try self.detectJava();

    // Own the toplevel ourselves: no redirection bitmap means the client area
    // is not a GDI surface, which is the precondition for handing it to
    // DirectComposition. DWM then draws real Mica behind our alpha surface.
    const window = try host.Window.create(
        "EzMinecraftLauncherWindow",
        "EzMinecraftLauncher",
        @intFromFloat(App.design_width),
        @intFromFloat(App.design_height),
    );
    defer window.destroy();
    self.hwnd = window.hwnd;

    // Install the app window proc BEFORE the first WM_NCCALCSIZE: the custom
    // top bar claims the whole window rect as client area, and that decision
    // is only consulted when a frame change (or resize) re-sends the message.
    // Doing it after `resizeToDesignSize` would leave the system caption up.
    host.installWindowProc(&windowProc);
    g_app = self;
    defer g_app = null;

    self.mica = system.applyBackdrop(self.hwnd, .mica);
    system.setCorners(self.hwnd, .round);
    system.setDarkTitleBar(self.hwnd, self.theme.isDark());

    // Create only the final, DPI-sized swapchain. WM_SIZE can arrive synchronously.
    App.resizeToDesignSize(self.hwnd);
    try self.createSurface();
    window.show();
    self.logger.log(.info, "app", "D3D11 {s}，DPI={d} scale={d:.2}", .{
        @tagName(self.composition.driver),
        draw.windowDpi(self.hwnd),
        @as(f32, @floatFromInt(draw.windowDpi(self.hwnd))) / 96.0,
    });

    self.logger.log(.info, "app", "界面已启动，配置目录 {s}", .{self.launcher_dir});
    _ = c.SetFocus(self.hwnd);
    window.requestRedraw();

    while (host.pump()) {
        const timeout = self.tick();
        if (timeout != 0) host.waitForInput(timeout) catch |err| {
            self.logger.log(.err, "app", "等待窗口消息失败: {s}", .{@errorName(err)});
            break;
        };
    }

    logSoundFailure(self, feedback.deinit(&self.sounds, mcl.io.get()));
    if (self.running) {
        self.progress.requestCancel();
    } else if (self.javaDownloadBusy()) {
        // The download worker still owns App fields; leaking the App is the only
        // safe option and matches what a running game already does.
        self.logger.log(.warn, "java", "窗口已关闭，但 Java 下载仍在进行，启动器将留在后台", .{});
    } else {
        self.shutdown();
        allocator.destroy(self);
    }
}

const WorkerArgs = struct {
    app: *App,
    username: []const u8,
    version_id: []const u8,
    /// Isolated game directory of the instance being launched, if any.
    game_dir: ?[]const u8 = null,
    java_path: ?[]const u8 = null,
    jvm_args: []const u8 = "",
    memory_mb: ?u32 = null,
    check_assets: bool = true,
    /// Launch page "auto completion": fetch missing files during launch.
    auto_complete: bool = true,
    /// Fixed download pool size (0 = scheduler default), from
    /// `settings.downloading_concurrent_threads`.
    concurrent_threads: u32 = 0,
    /// Stop before spawning java: the "校验并修复" path runs the whole
    /// preparation (check, repair, assets, natives) and reports instead.
    dry_run: bool = false,

    fn deinit(self: WorkerArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.version_id);
        if (self.game_dir) |dir| allocator.free(dir);
        if (self.java_path) |path| allocator.free(path);
        if (self.jvm_args.len > 0) allocator.free(self.jvm_args);
    }
};

fn workerMain(args: WorkerArgs) void {
    const self = args.app;
    defer args.deinit(self.allocator);

    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();

    const outcome = pipeline.run(arena_state.allocator(), self.allocator, &self.dirs, .{
        .version_id = args.version_id,
        .username = args.username,
        .game_dir = args.game_dir,
        .java_path = args.java_path,
        .extra_jvm_args = args.jvm_args,
        .memory_mb = args.memory_mb,
        .check_assets = args.check_assets,
        .auto_complete = args.auto_complete,
        .concurrent_threads = args.concurrent_threads,
        .dry_run = args.dry_run,
    }, &self.progress) catch |err| {
        const name = @errorName(err);
        self.logger.log(.err, "launch", "启动失败: {s}", .{name});
        self.progress.mutex.lock();
        self.progress.stage = .failed;
        self.progress.publish(.{ .failed = mcl.pipeline.Str.init(name) });
        self.progress.finished = true;
        self.progress.ok = false;
        self.progress.mutex.unlock();
        return;
    };

    self.logger.log(.info, "launch", "Java: {s} ({d})，命令 {d} 字节", .{
        outcome.java.path,
        outcome.java.major,
        self.progress.command_line_buf.items.len,
    });

    self.progress.mutex.lock();
    self.progress.stage = .done;
    self.progress.publish(.{ .launched = mcl.pipeline.Str.init(args.version_id) });
    self.progress.finished = true;
    self.progress.ok = true;
    self.progress.mutex.unlock();
}
fn windowProc(hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.c) c.LRESULT {
    const self = g_app orelse return c.DefWindowProcW(hwnd, msg, wparam, lparam);

    switch (msg) {
        // The custom top bar replaces the system caption: WM_NCCALCSIZE keeps
        // the whole window rect as client area (inset when maximized so the
        // off-screen resize frame does not clip content), and WM_NCHITTEST
        // re-adds the resize borders and the drag region by hand.
        c.WM_GETMINMAXINFO => {
            const limits: *c.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const u = @as(f32, @floatFromInt(draw.windowDpi(hwnd))) / 96;
            limits.ptMinTrackSize = .{ .x = @intFromFloat(400 * u), .y = @intFromFloat(360 * u) };
            return 0;
        },
        c.WM_NCCALCSIZE => {
            if (wparam != 0) {
                if (c.IsZoomed(hwnd) != 0) {
                    const dpi = draw.windowDpi(hwnd);
                    const inset = system.frameExtent(dpi);
                    const rect: *c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                    rect.left += inset;
                    rect.top += inset;
                    rect.right -= inset;
                    rect.bottom -= inset;
                }
                return 0;
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_NCHITTEST => {
            if (c.IsIconic(hwnd) != 0) return c.HTCLIENT;
            const x = lowordSigned(lparam);
            const y = hiwordSigned(lparam);
            var window_rect: c.RECT = undefined;
            if (c.GetWindowRect(hwnd, &window_rect) == 0) return c.HTCLIENT;
            const maximized = c.IsZoomed(hwnd) != 0;
            if (!maximized) {
                const dpi = draw.windowDpi(hwnd);
                const border: c_int = system.frameExtent(dpi);
                const on_left = x < window_rect.left + border;
                const on_right = x >= window_rect.right - border;
                const on_top = y < window_rect.top + border;
                const on_bottom = y >= window_rect.bottom - border;
                if (on_top and on_left) return c.HTTOPLEFT;
                if (on_top and on_right) return c.HTTOPRIGHT;
                if (on_bottom and on_left) return c.HTBOTTOMLEFT;
                if (on_bottom and on_right) return c.HTBOTTOMRIGHT;
                if (on_left) return c.HTLEFT;
                if (on_right) return c.HTRIGHT;
                if (on_top) return c.HTTOP;
                if (on_bottom) return c.HTBOTTOM;
            }

            var pt: c.POINT = .{ .x = x, .y = y };
            _ = c.ScreenToClient(hwnd, &pt);
            const top_h: i32 = @intFromFloat(title_bar.height * self.scale);
            if (pt.y < top_h) {
                // Interactive chrome keeps clicks; everything else drags.
                const hit = self.hitTest(@floatFromInt(pt.x), @floatFromInt(pt.y));
                if (hit == null) return c.HTCAPTION;
            }
            return c.HTCLIENT;
        },
        c.WM_NCLBUTTONDBLCLK => {
            // Double-click the drag region toggles maximize, like a real
            // caption. `HTCAPTION` arrives in wparam.
            if (wparam == c.HTCAPTION) {
                if (c.IsZoomed(hwnd) != 0) {
                    _ = c.ShowWindow(hwnd, c.SW_RESTORE);
                } else {
                    _ = c.ShowWindow(hwnd, c.SW_MAXIMIZE);
                }
                return 0;
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_ACTIVATE => {
            const active = loword(@bitCast(wparam)) != 0;
            if (self.active != active) {
                self.active = active;
                self.invalidate();
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_PAINT => {
            var ps: c.PAINTSTRUCT = undefined;
            _ = c.BeginPaint(hwnd, &ps);
            defer _ = c.EndPaint(hwnd, &ps);
            if (self.has_renderer) self.paint() catch |err| self.recoverSurface(err);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            releaseScrollDrag(self);
            self.hover_tip = null;
            self.flyout = .none;
            self.hot = null;
            self.maximized = c.IsZoomed(hwnd) != 0;
            if (wparam == c.SIZE_MINIMIZED) {
                self.minimized = true;
            } else {
                self.minimized = false;
                self.syncSurfaceSize();
                self.invalidate();
            }
            return 0;
        },
        c.WM_MOUSEMOVE => {
            self.pointer = mousePoint(lparam);
            if (self.scroll_drag) |drag| {
                setScrollOffset(self, drag.target, frame.dragOffset(drag.grab, self.pointer.y));
                return 0;
            }
            const hit = self.hitTest(self.pointer.x, self.pointer.y);
            if (!App.sameHit(hit, self.hot)) {
                self.hot = hit;
                self.hover_tip = null;
                if (hit) |target| {
                    var track = c.TRACKMOUSEEVENT{
                        .cbSize = @sizeOf(c.TRACKMOUSEEVENT),
                        .dwFlags = if (target == .nav or target == .nav_more) c.TME_LEAVE | c.TME_HOVER else c.TME_LEAVE,
                        .hwndTrack = hwnd,
                        .dwHoverTime = c.HOVER_DEFAULT,
                    };
                    if (c.TrackMouseEvent(&track) == 0) self.logger.log(.warn, "ui", "无法跟踪鼠标离开: {d}", .{c.GetLastError()});
                }
                self.invalidate();
            }
            return 0;
        },
        c.WM_MOUSEHOVER => {
            const point = mousePoint(lparam);
            const hit = self.hitTest(point.x, point.y) orelse return 0;
            if ((hit == .nav or hit == .nav_more) and App.sameHit(self.hot, hit) and self.pressed == null) {
                self.hover_tip = hit;
                self.invalidate();
            }
            return 0;
        },
        c.WM_MOUSELEAVE => {
            self.hover_tip = null;
            self.hot = null;
            self.pointer = .{ .x = -1, .y = -1 };
            if (self.scroll_drag == null) self.pressed = null;
            if (self.gear == .pressed) self.gear = .idle;
            self.invalidate();
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            self.hover_tip = null;
            _ = c.SetFocus(hwnd);
            self.keyboard = null;
            self.pointer = mousePoint(lparam);
            if (self.hitTest(self.pointer.x, self.pointer.y)) |hit| {
                if (self.focus != .none and !std.mem.eql(u8, @tagName(self.focus), @tagName(hit))) {
                    self.commitField(self.focus);
                    self.setFocus(.none);
                }
                self.pressed = hit;
                switch (hit) {
                    .nav => |page| {
                        if (page == footer_page) self.gear = .{ .pressed = nowMs() };
                    },
                    .scroll_bar => |target| {
                        self.pressed = null;
                        const bar = self.regions[@backingInt(target)].bar orelse return 0;
                        switch (frame.pressBar(bar, self.pointer.y)) {
                            .page => |offset| setScrollOffset(self, target, offset),
                            .grab => |grab| {
                                _ = c.SetCapture(hwnd);
                                if (c.GetCapture() == hwnd) self.scroll_drag = .{ .target = target, .grab = grab };
                            },
                        }
                    },
                    // Text fields commit on mouse-down; the combo boxes open
                    // their flyout on mouse-down too, like WinUI.
                    .username, .game_root, .memory, .version, .java_pick, .instance_java_pick => self.activate(hit),
                    else => {},
                }
            } else {
                self.pressed = null;
                if (self.focus != .none) self.commitField(self.focus);
                self.setFocus(.none);
                if (self.flyoutOpen()) {
                    self.closeFlyout();
                }
            }
            self.invalidate();
            return 0;
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => {
            releaseScrollDrag(self);
            self.pressed = null;
            if (self.gear == .pressed) self.gear = .idle;
            self.invalidate();
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_LBUTTONUP => {
            self.pointer = mousePoint(lparam);
            if (self.scroll_drag) |drag| {
                setScrollOffset(self, drag.target, frame.dragOffset(drag.grab, self.pointer.y));
                releaseScrollDrag(self);
                return 0;
            }
            const hit = self.hitTest(self.pointer.x, self.pointer.y);
            if (self.pressed) |pressed| {
                if (hit != null and App.sameHit(hit, pressed)) {
                    switch (pressed) {
                        .username, .version, .game_root, .memory, .java_pick, .instance_java_pick => {},
                        else => self.activate(pressed),
                    }
                } else if (self.focus != .none) {
                    self.commitField(self.focus);
                }
            }
            // Released without activating: PressedToNormal snaps the gear back.
            if (self.gear == .pressed) self.gear = .idle;
            self.pressed = null;
            self.invalidate();
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            const signed: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
            var point = c.POINT{ .x = lowordSigned(lparam), .y = hiwordSigned(lparam) };
            if (c.ScreenToClient(hwnd, &point) != 0) self.pointer = .{ .x = @floatFromInt(point.x), .y = @floatFromInt(point.y) };
            self.onMouseWheel(signed);
            return 0;
        },
        c.WM_KEYDOWN => {
            if (self.hover_tip != null) self.invalidate();
            self.hover_tip = null;
            self.onKeyDown(wparam);
            return 0;
        },
        c.WM_SYSKEYDOWN => {
            if (wparam == c.VK_LEFT and (lparam & (1 << 29)) != 0) {
                if (self.flyoutOpen()) self.closeFlyout() else if (nav.isOverlayOpen(&self.navigation)) self.activate(.dismiss_pane) else self.activate(.back);
                return 0;
            }
            // The window has no WS_SYSMENU, so Windows no longer translates
            // Alt+F4 into a close; do it here instead.
            if (wparam == c.VK_F4 and (@as(u16, @bitCast(c.GetAsyncKeyState(c.VK_MENU))) & 0x8000) != 0) {
                _ = c.DestroyWindow(hwnd);
                return 0;
            }
        },
        c.WM_CHAR => {
            self.onChar(@truncate(wparam));
            return 0;
        },
        c.WM_SETFOCUS => {
            self.caret_on = true;
            self.caret_at_ms = nowMs();
            self.invalidate();
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            // "ImmersiveColorSet" fires when the user flips light/dark.
            self.theme.refresh();
            system.setDarkTitleBar(hwnd, self.theme.isDark());
            self.motion_mode = if (system.prefersReducedMotion()) .reduced else .full;
            self.invalidate();
            return 0;
        },
        c.WM_DWMCOLORIZATIONCOLORCHANGED => {
            // The user changed (or toggled auto) the accent colour: re-read the
            // registry palette and repaint so buttons/rings follow along.
            self.theme.refresh();
            self.invalidate();
            return 0;
        },
        c.WM_DPICHANGED => {
            const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            _ = c.SetWindowPos(
                hwnd,
                null,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                c.SWP_NOZORDER | c.SWP_NOACTIVATE,
            );
            self.syncSurfaceSize();
            self.invalidate();
            return 0;
        },
        c.WM_CLOSE => {
            // DefWindowProcW would destroy the window and leave the pump
            // spinning on a dead HWND, so ask the loop to stop instead; `run`
            // owns teardown once `pump` returns.
            c.PostQuitMessage(0);
            return 0;
        },
        c.WM_NCDESTROY => {
            g_app = null;
            c.PostQuitMessage(0);
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn loword(value: c.LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)));
}

fn mousePoint(value: c.LPARAM) draw.Point {
    return .{ .x = @floatFromInt(lowordSigned(value)), .y = @floatFromInt(hiwordSigned(value)) };
}

/// Screen coordinates in `WM_NCHITTEST` are signed and can be negative on a
/// monitor left of / above the primary one, so they must be sign-extended.
fn lowordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value))))));
}

fn hiwordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value)) >> 16))));
}
