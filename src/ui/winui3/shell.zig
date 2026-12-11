//! Application shell: a WinUI 3-style NavigationView with four pages
//! (主页 / 实例 / 设置 / 日志), hand-painted with Direct2D.
//!
//! The shell owns the window, the theme, the config, the logger and the launch
//! worker. Pages only describe their own layout through `pushHit`, so input
//! routing stays in one place: `hitTest` walks the rects recorded by the last
//! paint, and `activate` runs the matching command.

const std = @import("std");
const d2d = @import("win32").d2d;
const host = @import("win32").host;
const system = @import("win32").system;
const mft = @import("win32").mft;
const gdi_text = @import("win32").gdi_text;
const c = d2d.c;
const tokens = @import("tokens.zig");
const theme_mod = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const l10n = @import("l10n.zig");
const mcl = @import("emcl");

const config_mod = mcl.config;
const logging = mcl.logging;
const paths = mcl.paths;
const pipeline = mcl.pipeline;
const java_mod = mcl.java;

const Color = d2d.Color;
const Rect = d2d.Rect;
const Theme = theme_mod.Theme;

/// App icon as a raw 64x64 BGRA8 image (opaque), generated from
/// resources/icon.png; drawn in the title bar with the rounded-corner tile.
const app_logo_bgra = @embedFile("assets/app_logo_64.bgra");
const app_logo_width: u32 = 64;
const app_logo_height: u32 = 64;

pub const Page = enum {
    home,
    versions,
    instances,
    settings,
    logs,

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

const nav_pages = [_]Page{ .home, .versions, .instances, .logs };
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

const HitRect = struct {
    rect: Rect,
    hit: Hit,
};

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
    /// Home: 游戏版本 picker.
    version,
    /// Settings: 全局 Java runtime picker.
    java,
    /// Instance: 本实例 Java runtime picker.
    instance_java,
};

// ------------------------------------------------------------------ text field

const TextField = @import("text_field.zig").TextField;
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
        const n = @min(line.len, line_len);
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

    // Window chrome (WinUI Gallery style): a custom top bar replaces the
    // system caption, and the hamburger collapses the nav pane to icons.
    nav_expanded: bool = true,
    /// Window is the foreground window: the top border and title follow.
    active: bool = true,
    maximized: bool = false,
    /// Page history for the back button: every non-back navigation pushes.
    history: std.ArrayListUnmanaged(Page) = .empty,

    // interaction
    hits: std.ArrayListUnmanaged(HitRect) = .empty,
    hot: ?Hit = null,
    pressed: ?Hit = null,
    focus: Focus = .none,
    caret_on: bool = true,
    caret_at_ms: i64 = 0,
    /// High half of a surrogate pair seen in WM_CHAR, waiting for its low half.
    pending_high_surrogate: ?u16 = null,

    // motion: each animated value rides its own tween; a settled tween costs
    // nothing, so only active ones keep the frame loop invalidating.
    /// Nav pane width, 0 = compact (icons) .. 1 = expanded (labels).
    nav_tween: anim.Tween = .{ .from = 1, .to = 1 },
    /// Selection indicator. WinUI keeps two bars per transition: the outgoing
    /// one travels from the old row to the new one while fading, the incoming
    /// one travels the same distance and stays opaque (NavigationView.cpp
    /// PlayIndicatorAnimations). Both read the same 600ms clock.
    indicator_anchor: f32 = 0,
    indicator_from: f32 = 0,
    indicator_to: f32 = 0,
    indicator_start_ms: i64 = 0,
    indicator_active: bool = false,
    indicator_seeded: bool = false,
    motion_was_running: bool = false,
    /// AnimatedSettingsVisualSource: pressing the gear winds it -20 degrees over
    /// 150ms; activating the settings page then spins it from -20 to 360 over
    /// 650ms, after which it hard-resets to 0 (invisible on a 6-toothed ring).
    gear_pressed: bool = false,
    gear_press_start_ms: i64 = 0,
    gear_spin_start_ms: i64 = 0,
    gear_spinning: bool = false,
    /// Press/release animation state of the AnimatedIcon hamburger. WinUI drives
    /// it from visual-state transitions: press squashes the bars over 150ms,
    /// release lets them bounce past the resting length over 316.7ms.
    burger_anim: enum { none, pressing, releasing } = .none,
    burger_start_ms: i64 = 0,
    burger_from: f32 = anim.icon.hamburger.rest_length,
    /// Content entrance on page switches: the outgoing page fades out over
    /// 150ms, the incoming one stays hidden for those 150ms and then fades in
    /// while sliding up 140 DIP (WinUI Frame EntranceNavigationTransitionInfo).
    transition_from: ?Page = null,
    transition_start_ms: i64 = 0,
    transition_back: bool = false,
    transition_active: bool = false,
    /// Set while the outgoing page is re-painted; keeps its hit rects out of
    /// the input map during the 150ms hand-over.
    hit_suppressed: bool = false,
    /// Reduced-motion mode: tracks jump to their end value after their delay.
    motion_mode: anim.Mode = .full,
    /// Pointer position in client pixels; WinUI's ScrollBar expands only while
    /// the pointer is over its 12px rail and after a 400ms hover delay.
    pointer: d2d.Point = .{ .x = -1, .y = -1 },
    scroll_zone: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    scroll_hovered: bool = false,
    scroll_hover_at: i64 = 0,
    scroll_left_at: i64 = 0,
    /// Expanded until this timestamp after a wheel/drag scroll (2s idle).
    scroll_show_until_ms: i64 = 0,
    scroll_expand_tween: anim.Tween = .{ .from = 0, .to = 0 },
    /// Focus underline growth on the focused field.
    focus_tween: anim.Tween = .{ .from = 1, .to = 1 },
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
    has_composition: bool = false,
    renderer: d2d.Renderer = undefined,
    has_renderer: bool = false,
    /// GDI text backend for the hybrid painter (unused in the D2D build).
    hybrid_text: gdi_text.Backend = .{},
    dirty: bool = true,
    scale: f32 = 1,
    mica: bool = false,
    layout_width: f32 = 0,
    layout_height: f32 = 0,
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

    const design_width: f32 = 1000;
    const design_height: f32 = 680;
    const nav_width: f32 = 220;
    /// WinUI NavigationView compact pane: icons only, no labels.
    const compact_nav_width: f32 = 56;
    /// The custom top bar replaces the system caption entirely.
    const titlebar_height: f32 = 48;
    /// WinUI caption buttons are 46 DIP wide and span the top bar's height.
    const caption_button_width: f32 = 46;

    // ------------------------------------------------------------------- lifecycle

    fn launcherDir(allocator: std.mem.Allocator) ![]u8 {
        return mcl.paths.launcherDataDirForSelf(allocator);
    }

    /// Keeps the swapchain buffers in step with the client area. The render target
    /// holds a reference to the old back buffer, so it has to be released while the
    /// buffer still exists.
    fn syncSurfaceSize(self: *App) void {
        if (!self.has_composition) return;
        const size = self.clientSize();
        const w: u32 = @intFromFloat(@max(size.w, 1));
        const h: u32 = @intFromFloat(@max(size.h, 1));
        if (w == self.composition.width and h == self.composition.height) return;

        if (self.has_renderer) self.renderer.beforeResize();
        self.composition.resize(w, h) catch |err| {
            self.logger.log(.warn, "app", "调整交换链失败: {s}", .{@errorName(err)});
            return;
        };
        if (self.has_renderer) self.renderer.afterResize();
    }

    fn navWidth(self: *const App) f32 {
        // Eased like WinUI's NavigationView pane motion: decelerate opening,
        // accelerate closing.
        const p = self.nav_tween.value(nowMs());
        return App.compact_nav_width + (App.nav_width - App.compact_nav_width) * p;
    }

    // ------------------------------------------------------------------ motion

    /// Sets keyboard focus, restarting the focus-underline tween from its
    /// current position (WinUI's focus underline grows in / shrinks out).
    fn setFocus(self: *App, focus: Focus) void {
        const now_ms = nowMs();
        const from = self.focus_tween.value(now_ms);
        const same = std.meta.eql(self.focus, focus);
        self.focus = focus;
        if (same) return;
        if (focus == .none) {
            self.focus_tween.begin(now_ms, from, 0, anim.fast_ms, .fast_out_slow_in);
        } else {
            self.focus_tween.begin(now_ms, from, 1, anim.fast_ms, .fast_out_slow_in);
        }
    }

    /// Motion durations collapse to a single frame when Windows is asked to
    /// minimise animation; sampling already snaps via motion_mode.
    fn motionMs(self: *const App, ms: i64) i64 {
        return if (self.motion_mode == .reduced) 0 else ms;
    }

    /// The flyout slides 8px toward the anchor while fading in, like the
    /// WinUI Overlay/Split open animations.
    fn openFlyout(self: *App, flyout: Flyout, anchor: Rect) void {
        const now_ms = nowMs();
        self.closeFlyout();
        self.flyout = flyout;
        self.flyout_anchor = anchor;
        self.flyout_tween.begin(now_ms, 0, 1, self.motionMs(anim.popup.open_track.duration_ms), .fast_out_slow_in);
    }

    fn closeFlyout(self: *App) void {
        if (self.flyout == .none) return;
        self.flyout_tween.begin(nowMs(), self.flyout_tween.value(nowMs()), 0, self.motionMs(anim.popup.close_track.duration_ms), .fast_out_slow_in);
    }

    fn flyoutOpen(self: *const App) bool {
        return self.flyout != .none;
    }

    fn flyoutAnimating(self: *const App, now_ms: i64) bool {
        if (self.flyout == .none) return false;
        return !self.flyout_tween.settled(now_ms);
    }

    /// How many options the open flyout shows.
    fn flyoutCount(self: *const App) usize {
        return switch (self.flyout) {
            .version => self.version_ids.items.len,
            .java => @as(usize, 1) + self.runtimes.len,
            .instance_java => @as(usize, 1) + self.runtimes.len,
            .none => 0,
        };
    }

    /// Index of the currently-selected option, or none when nothing matches.
    fn flyoutSelectedIndex(self: *App) ?usize {
        return switch (self.flyout) {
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

    /// Kick the content transition for a page switch. `from` is the page that
    /// was showing; its faded-out ghost covers the 150ms before the incoming
    /// page fades in, so the content never blinks to empty.
    fn beginPageTransition(self: *App, from: Page, back: bool) void {
        if (from == self.page) return;
        self.transition_from = from;
        self.transition_start_ms = nowMs();
        self.transition_back = back;
        self.transition_active = true;
    }

    /// Start the selection-indicator transition toward the given page's row.
    ///
    /// WinUI's NavigationView.cpp AnimateSelectionChanged keeps the previous
    /// selection's row centre and animates both visuals between the two rows:
    /// the outgoing bar (opaque, then fading while it contracts) and the
    /// incoming one (staying opaque). Interrupting a flight restarts from the
    /// last committed row, which is what `indicator_anchor` holds.
    fn beginIndicatorSlide(self: *App, page: Page) void {
        const u = self.scale;
        if (u <= 0) return;
        const target_px = self.navPillTargetY(page) orelse return;
        // Keep the anchor in DIPs: the row centre is a layout position, and the
        // animation spec works in DIPs, so a DPI change mid-flight must not
        // shift the bar.
        const target = target_px / u;
        if (!self.indicator_seeded) {
            self.indicator_anchor = target;
            self.indicator_seeded = true;
            self.indicator_active = false;
            return;
        }
        if (@abs(target - self.indicator_anchor) < 0.5) {
            self.indicator_active = false;
            return;
        }
        self.indicator_from = self.indicator_anchor;
        self.indicator_to = target;
        self.indicator_start_ms = nowMs();
        self.indicator_active = true;
        self.indicator_anchor = target;
    }

    /// Y of the nav pill for the page's row: rows start 8px below the top
    /// bar with a 2px pitch, and the pill rides the row's vertical center.
    /// The footer row (设置) is pinned to the pane bottom, so its row is
    /// measured from the current window height.
    fn tickBurger(self: *App, now: i64) void {
        const pressed = sameHit(self.pressed, .hamburger);
        switch (self.burger_anim) {
            .none => {
                if (pressed) {
                    self.burger_from = anim.icon.hamburger.rest_length;
                    self.burger_start_ms = now;
                    self.burger_anim = .pressing;
                }
            },
            .pressing => {
                if (!pressed) {
                    self.burger_from = self.burgerBarLength(now);
                    self.burger_start_ms = now;
                    self.burger_anim = .releasing;
                }
            },
            .releasing => {
                if (pressed) {
                    self.burger_from = self.burgerBarLength(now);
                    self.burger_start_ms = now;
                    self.burger_anim = .pressing;
                } else if (now - self.burger_start_ms >= self.motionMs(anim.icon.hamburger.release_ms)) {
                    self.burger_anim = .none;
                }
            },
        }
    }

    /// Current hamburger bar length in DIP (15 at rest, 7.82 pressed).
    fn burgerBarLength(self: *const App, now: i64) f32 {
        const spec = anim.icon.hamburger;
        const elapsed = now - self.burger_start_ms;
        if (self.motion_mode == .reduced) {
            return switch (self.burger_anim) {
                .none => spec.rest_length,
                .pressing => spec.pressed_length,
                .releasing => spec.rest_length,
            };
        }
        return switch (self.burger_anim) {
            .none => spec.rest_length,
            .pressing => anim.curved(self.burger_from, spec.pressed_length, elapsed, spec.press_ms, anim.curve.hamburger_press),
            .releasing => spec.releaseLength(self.burger_from, elapsed),
        };
    }

    /// Draw the WinUI AnimatedIcon hamburger: three 15x1 bars with round caps,
    /// 5 DIP apart vertically, squashing while pressed.
    fn paintHamburger(self: *App, u: f32, rect: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const state = widgets.NavState{
            .hovered = sameHit(self.hot, .hamburger),
            .pressed = sameHit(self.pressed, .hamburger),
        };
        widgets.buttonIconBackground(r, &self.theme, rect, state, u);

        const now = nowMs();
        const length = self.burgerBarLength(now) * u;
        const bar_h = @max(1 * u, 1);
        const bar_radius = bar_h * 0.5;
        const cx = rect.x + rect.w * 0.5;
        const icon_top = rect.y + (rect.h - 16 * u) * 0.5;
        const fill_color = if (state.pressed)
            p.text_primary.withAlpha(@intFromFloat(@as(f32, @floatFromInt(p.text_primary.a)) * 0.5))
        else
            p.text_primary;
        const rows = [3]f32{ 2, 7, 12 };
        for (rows) |row_y| {
            r.fillRound(
                .{
                    .x = cx - length * 0.5,
                    .y = icon_top + row_y * u - bar_h * 0.5,
                    .w = length,
                    .h = bar_h,
                },
                bar_radius,
                theme_mod.color(fill_color),
            );
        }
    }

    /// Gear angle as a fraction of a full turn at `now` — signed: negative
    /// during the counter-clockwise wind-up. Three beats, like the WinUI
    /// Gallery gear: a short wind-up, a fast forward swing, then a long
    /// glide that spends most of the run on the last quarter turn.
    fn scrollbarExpand(self: *const App, now: i64) f32 {
        return self.scroll_expand_tween.value(now);
    }

    fn tickScrollbar(self: *App, now: i64) void {
        const hovering = self.scroll_zone.w > 0 and self.scroll_zone.contains(self.pointer.x, self.pointer.y);
        if (hovering) {
            if (!self.scroll_hovered) {
                self.scroll_hovered = true;
                self.scroll_hover_at = now;
            }
        } else if (self.scroll_hovered) {
            self.scroll_hovered = false;
            self.scroll_left_at = now;
        }
        const hover_ready = self.scroll_hovered and now - self.scroll_hover_at >= anim.scrollbar.expand_delay_ms;
        const scrolled = now < self.scroll_show_until_ms;
        const leave_expired = !self.scroll_hovered and self.scroll_left_at != 0 and
            now - self.scroll_left_at >= anim.scrollbar.collapse_delay_ms;
        const wanted: f32 = if (hover_ready or scrolled)
            1.0
        else if (leave_expired)
            0.0
        else
            self.scroll_expand_tween.to;
        if (wanted != self.scroll_expand_tween.to) {
            self.scroll_expand_tween.begin(now, self.scroll_expand_tween.value(now), wanted, self.motionMs(anim.fast_ms), .fast_out_slow_in);
        }
    }

    /// Keep the scrollbar expanded for the 2s idle window after a scroll.
    fn showScrollbar(self: *App) void {
        self.scroll_show_until_ms = nowMs() + anim.scrollbar.idle_ms;
    }

    /// ToggleSwitch knob size: 12 DIP at rest, 14 on hover, 17x14 pressed, over
    /// 83ms (the knob translation itself is a zero-duration jump in WinUI).
    fn toggleExpand(self: *const App, now: i64) f32 {
        return self.toggle_size_tween.value(now);
    }

    fn tickToggle(self: *App, now: i64) void {
        const active = sameHit(self.hot, .log_autoscroll) or sameHit(self.pressed, .log_autoscroll);
        const wanted: f32 = if (active) 1.0 else 0.0;
        if (wanted != self.toggle_size_tween.to) {
            self.toggle_size_tween.begin(now, self.toggle_size_tween.value(now), wanted, self.motionMs(anim.faster_ms), .fast_out_slow_in);
        }
    }

    fn gearAngle(self: *const App, now: i64) f32 {
        // AnimatedSettingsVisualSource: -20 degrees over 150ms while pressed,
        // then -20 -> 360 over 650ms on (0,0,0,1) once the item is activated.
        if (self.gear_pressed) {
            if (self.motion_mode == .reduced) return anim.icon.gear.pressed_deg;
            return anim.icon.gear.pressAngle(@max(0, now - self.gear_press_start_ms));
        }
        if (self.gear_spinning) {
            const elapsed = now - self.gear_spin_start_ms;
            if (elapsed >= self.motionMs(anim.icon.gear.spin_ms)) return 0;
            return anim.icon.gear.spinAngle(@max(0, elapsed));
        }
        return 0;
    }

    fn gearSpinFraction(self: *const App, now: i64) f32 {
        return self.gearAngle(now) / 360.0;
    }

    fn beginGearPress(self: *App, now: i64) void {
        self.gear_pressed = true;
        self.gear_press_start_ms = now;
        self.gear_spinning = false;
        self.invalidate();
    }

    fn beginGearSpin(self: *App, now: i64) void {
        self.gear_pressed = false;
        self.gear_press_start_ms = 0;
        if (self.motion_mode == .reduced) {
            self.gear_spinning = false;
            return;
        }
        self.gear_spinning = true;
        self.gear_spin_start_ms = now;
    }

    fn navPillTargetY(self: *const App, page: Page) ?f32 {
        const u = self.scale;
        if (u <= 0) return null;
        const top: f32 = App.titlebar_height * u;
        if (page == footer_page) {
            if (self.layout_height <= 0) return null;
            return self.layout_height - (tokens.sizes.nav_item_height + 8) * u + tokens.sizes.nav_item_height * u * 0.5;
        }
        for (nav_pages, 0..) |nav_page, i| {
            if (nav_page != page) continue;
            return top + 8 * u +
                @as(f32, @floatFromInt(i)) * (tokens.sizes.nav_item_height + 2) * u +
                tokens.sizes.nav_item_height * u * 0.5;
        }
        return null;
    }

    /// Frameless since the custom top bar: the whole window rect is client area,
    /// so the outer size is the design size directly.
    fn resizeToDesignSize(hwnd: c.HWND) void {
        const dpi = d2d.windowDpi(hwnd);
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
        self.hybrid_text.deinit();
        if (self.has_renderer) self.renderer.deinit();
        if (self.has_composition) {
            self.composition.deinit();
            self.has_composition = false;
        }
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

    fn tick(self: *App) void {
        self.pollWorker();
        self.pollJavaDownload();
        pollMftSearch(self);

        const now = nowMs();
        if (now - self.caret_at_ms > 530) {
            self.caret_at_ms = now;
            self.caret_on = !self.caret_on;
            if (self.focus != .none) self.invalidate();
        }

        // Drop the flyout once its fade-out has finished.
        if (self.flyout != .none and self.flyout_tween.settled(now) and self.flyout_tween.to == 0) {
            self.flyout = .none;
            self.invalidate();
        }

        // AnimatedIcon press/release state for the hamburger.
        self.tickBurger(now);
        // ScrollBar hover/idle expansion.
        self.tickScrollbar(now);

        // Motion: keep repainting while any tween is in flight — and paint
        // one more frame when the last tween lands, so the resting state is
        // the settled one, not the last mid-flight frame (a gear or pill
        // that stops a degree short looks "crooked").
        const running = self.anyTweenRunning(now);
        if (running or (self.motion_was_running and !running)) self.invalidate();
        self.motion_was_running = running;

        if (self.log_autoscroll) self.log_scroll = 0;

        if (self.dirty) {
            self.dirty = false;
            _ = c.InvalidateRect(self.hwnd, null, 0);
        }
    }

    fn anyTweenRunning(self: *const App, now: i64) bool {
        if (!self.nav_tween.settled(now)) return true;
        if (self.indicator_active and now - self.indicator_start_ms < self.motionMs(anim.indicator.duration_ms)) return true;
        if (self.transition_active and now - self.transition_start_ms < self.motionMs(anim.page.duration_ms)) return true;
        if (self.burger_anim != .none) return true;
        if (self.gear_pressed and now - self.gear_press_start_ms < self.motionMs(anim.icon.gear.press_ms)) return true;
        if (self.gear_spinning and now - self.gear_spin_start_ms < self.motionMs(anim.icon.gear.spin_ms)) return true;
        if (!self.scroll_expand_tween.settled(now)) return true;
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
        self.hits.append(self.allocator, .{ .rect = rect, .hit = hit }) catch {};
    }

    fn hitTest(self: *App, x: f32, y: f32) ?Hit {
        var index = self.hits.items.len;
        while (index > 0) {
            index -= 1;
            const entry = self.hits.items[index];
            if (entry.rect.contains(x, y)) return entry.hit;
        }
        return null;
    }

    fn sameHit(a: ?Hit, b: ?Hit) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return std.meta.eql(left, right);
    }

    /// `hybrid_painter.SurfaceSinkFn`: uploads the CPU canvas into the
    /// swapchain back buffer right before the composition present.
    fn surfaceSink(context: ?*anyopaque, surface: d2d.DibSurface) void {
        const composition: *host.Composition = @ptrCast(@alignCast(context orelse return));
        composition.blitSurface(surface.pixels, surface.width, surface.height);
    }

    // ---------------------------------------------------------------------- paint

    fn paint(self: *App) void {
        // Nothing to draw into while minimized: the target is released and WM_PAINT
        // would only recreate it.
        if (self.minimized) return;
        const size = self.clientSize();
        self.scale = @as(f32, @floatFromInt(d2d.windowDpi(self.hwnd))) / 96.0;
        if (self.scale <= 0) self.scale = 1;
        const u = self.scale;

        self.layout_width = size.w;
        self.layout_height = size.h;
        self.hits.clearRetainingCapacity();

        const r = &self.renderer;

        // With a composition swapchain the back buffer starts transparent, which is
        // what lets DWM's Mica show through. On top of it sits only a very
        // low-opacity scrim — white in light mode, black in dark mode — to nudge
        // contrast while the wallpaper keeps reading through. Without Mica we fall
        // back to the old opaque gradient.
        const overlay = self.theme.micaOverlay();
        r.begin(if (self.mica) Color{ .r = 0, .g = 0, .b = 0, .a = 0 } else self.theme.backdropTop());
        if (self.mica) {
            r.fillVerticalGradient(
                .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
                overlay.top,
                overlay.bottom,
            );
        } else {
            r.fillVerticalGradient(
                .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
                self.theme.backdropTop(),
                self.theme.backdropBottom(),
            );
        }

        self.paintTopBar(u, size.w);
        self.paintNav(u, size.h);
        self.paintContent(u, size);
        self.paintFlyout(u, size.w, size.h);
        if (r.end()) {
            // Composition has no implicit present: D2D only fills the back buffer.
            if (self.has_composition) {
                // The hybrid painter presents through its surface sink, which
                // uploads the CPU canvas into the swapchain first.
                if (comptime @hasDecl(d2d.Renderer, "present")) {
                    r.present();
                } else {
                    self.composition.present();
                }
            }
        } else {
            // D2D lost the device: drop the target so the next paint rebuilds it.
            r.beforeResize();
            r.afterResize();
        }
    }

    /// The custom caption: hamburger, app identity (drag region), and the three
    /// caption buttons. The window's title lives only here — the system caption
    fn paintTopBar(self: *App, u: f32, width: f32) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const h = App.titlebar_height * u;

        // Hairline top border: the removed system frame leaves nothing here, so
        // the active window gets its own crisp edge (brighter than when inactive).
        r.fillRect(.{ .x = 0, .y = 0, .w = width, .h = 1 }, theme_mod.color(if (self.active) p.divider else p.divider).withAlpha(if (self.active) 1.0 else 0.4));

        // Hamburger toggles the nav pane between labels and icon-only.
        // The back button only exists while the page history has an entry to pop,
        // like WinUI Gallery: at launch it takes no space at all.
        // Both buttons keep an equal 4u margin on every side of the top bar.
        const show_back = self.history.items.len > 0;
        const back = Rect{ .x = 4 * u, .y = (h - 40 * u) / 2, .w = 40 * u, .h = 40 * u };
        if (show_back) {
            const back_hover = sameHit(self.hot, .back);
            const back_pressed = sameHit(self.pressed, .back);
            if (back_pressed) {
                r.fillRound(back, 6 * u, theme_mod.color(p.subtle_pressed));
            } else if (back_hover) {
                r.fillRound(back, 6 * u, theme_mod.color(p.subtle_hover));
            }
            widgets.glyph(r, back, "\u{e72b}", 14 * u, theme_mod.color(p.text_primary));
            self.pushHit(back, .back);
        }

        const burger = Rect{ .x = if (show_back) back.right() + 4 * u else 4 * u, .y = (h - 40 * u) / 2, .w = 40 * u, .h = 40 * u };
        self.paintHamburger(u, burger);
        self.pushHit(burger, .hamburger);

        // App identity: tile + product name, entirely a drag region (no hit).
        const tile = Rect{ .x = burger.right() + 8 * u, .y = (h - 24 * u) / 2, .w = 24 * u, .h = 24 * u };
        r.drawImageRound(tile, 5 * u, app_logo_bgra, app_logo_width, app_logo_height);
        const title = "EzMinecraftLauncher";
        const title_w = r.measure(title, tokens.typography.body_strong.size * u, true, .ui);
        const title_rect = Rect{ .x = tile.right() + 10 * u, .y = 0, .w = title_w + 2, .h = h };
        widgets.label(
            r,
            &self.theme,
            title_rect,
            title,
            tokens.typography.body_strong,
            theme_mod.color(if (self.active) p.text_primary else p.text_tertiary),
            u,
            .left,
        );

        // Caption buttons: minimize, maximize/restore, close.
        const button_w = App.caption_button_width * u;
        const states = [3]widgets.CaptionState{
            .{ .hovered = sameHit(self.hot, .cap_min), .pressed = sameHit(self.pressed, .cap_min) },
            .{ .hovered = sameHit(self.hot, .cap_max), .pressed = sameHit(self.pressed, .cap_max) },
            .{ .hovered = sameHit(self.hot, .cap_close), .pressed = sameHit(self.pressed, .cap_close) },
        };
        const cap_rects = [3]Rect{
            .{ .x = width - button_w * 3, .y = 0, .w = button_w, .h = h },
            .{ .x = width - button_w * 2, .y = 0, .w = button_w, .h = h },
            .{ .x = width - button_w, .y = 0, .w = button_w, .h = h },
        };
        widgets.captionButton(r, &self.theme, cap_rects[0], "\u{e921}", states[0], false, u);
        widgets.captionButton(r, &self.theme, cap_rects[1], if (self.maximized) "\u{e923}" else "\u{e922}", states[1], false, u);
        widgets.captionButton(r, &self.theme, cap_rects[2], "\u{e8bb}", states[2], true, u);
        self.pushHit(cap_rects[0], .cap_min);
        self.pushHit(cap_rects[1], .cap_max);
        self.pushHit(cap_rects[2], .cap_close);
    }

    fn paintNav(self: *App, u: f32, height: f32) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const nav_w = self.navWidth() * u;
        const top = App.titlebar_height * u;
        const now = nowMs();
        const expand_p = self.nav_tween.value(now);

        // WinUI CompactInline: the pane content keeps the open layout and is
        // revealed by a clip rectangle that slides open — labels are cut by the
        // clip, never faded. The icon-only layout takes over only once the pane
        // has reached the compact width.
        const open_layout = self.nav_expanded or expand_p > 0.0;
        const item_w = (if (open_layout) App.nav_width else App.compact_nav_width) * u - 16 * u;

        // The rail sits on a slightly raised surface, like WinUI's NavigationView.
        r.fillRect(.{ .x = 0, .y = top, .w = nav_w, .h = height - top }, Color.hex(0x000000).withAlpha(if (self.theme.isDark()) 0.12 else 0.03));
        r.pushClip(.{ .x = 0, .y = top, .w = nav_w, .h = height - top });

        // Selection indicator, exactly WinUI's two-visual motion: the outgoing
        // bar (fading while it contracts) and the incoming one (opaque) run
        // from the previous row centre to the new one over 600ms. At rest a
        // single bar sits on the selected row.
        if (!self.indicator_seeded) {
            if (self.navPillTargetY(self.page)) |ty| {
                self.indicator_anchor = ty / u;
                self.indicator_seeded = true;
            }
        }
        if (self.indicator_seeded) {
            const width = anim.indicator.width * u;
            const radius = anim.indicator.radius * u;
            const half = anim.indicator.height * 0.5;
            const fill = theme_mod.color(p.accent_fill);
            if (self.indicator_active) {
                const elapsed = now - self.indicator_start_ms;
                if (elapsed >= anim.indicator.duration_ms) {
                    self.indicator_active = false;
                } else {
                    // Anchors are row centres; the spec takes bar tops.
                    const outgoing = anim.indicator.bar(
                        self.indicator_from - half,
                        self.indicator_to - half,
                        true,
                        elapsed,
                    );
                    const incoming = anim.indicator.bar(
                        self.indicator_from - half,
                        self.indicator_to - half,
                        false,
                        elapsed,
                    );
                    if (outgoing.alpha > 0.002) {
                        r.fillRound(
                            .{ .x = 3 * u, .y = outgoing.top * u, .w = width, .h = outgoing.height * u },
                            radius,
                            fill.withAlpha(fill.a * outgoing.alpha),
                        );
                    }
                    if (incoming.alpha > 0.002) {
                        r.fillRound(
                            .{ .x = 3 * u, .y = incoming.top * u, .w = width, .h = incoming.height * u },
                            radius,
                            fill.withAlpha(fill.a * incoming.alpha),
                        );
                    }
                }
            }
            if (!self.indicator_active) {
                r.fillRound(
                    .{
                        .x = 3 * u,
                        .y = (self.indicator_anchor - half) * u,
                        .w = width,
                        .h = anim.indicator.height * u,
                    },
                    radius,
                    fill,
                );
            }
        }

        // Navigation items: labels when expanded, icon-only when collapsed.
        const show_labels = open_layout;
        var y = top + 8 * u;
        for (nav_pages) |page| {
            const visible_w = @max(@min(item_w, nav_w - 16 * u), 0);
            const rect = Rect{ .x = 8 * u, .y = y, .w = item_w, .h = tokens.sizes.nav_item_height * u };
            const selected = self.page == page;
            const state = widgets.NavState{
                .selected = selected,
                .hovered = sameHit(self.hot, .{ .nav = page }),
                .pressed = sameHit(self.pressed, .{ .nav = page }),
                .text_alpha = 1.0,
            };
            widgets.navItem(r, &self.theme, rect, page.icon(), if (show_labels) page.title(self.lang) else "", state, u);
            self.pushHit(.{ .x = rect.x, .y = rect.y, .w = visible_w, .h = rect.h }, .{ .nav = page });
            y += tokens.sizes.nav_item_height * u + 2 * u;
        }

        // Settings is pinned to the pane footer, like WinUI NavigationView.
        const footer_rect = Rect{
            .x = 8 * u,
            .y = height - tokens.sizes.nav_item_height * u - 8 * u,
            .w = item_w,
            .h = tokens.sizes.nav_item_height * u,
        };
        const footer_state = widgets.NavState{
            .selected = self.page == footer_page,
            .hovered = sameHit(self.hot, .{ .nav = footer_page }),
            .pressed = sameHit(self.pressed, .{ .nav = footer_page }),
            .text_alpha = 1.0,
            .icon_spin = self.gearSpinFraction(now),
        };
        widgets.navItem(r, &self.theme, footer_rect, footer_page.icon(), if (show_labels) footer_page.title(self.lang) else "", footer_state, u);
        self.pushHit(.{
            .x = footer_rect.x,
            .y = footer_rect.y,
            .w = @max(@min(footer_rect.w, nav_w - 16 * u), 0),
            .h = footer_rect.h,
        }, .{ .nav = footer_page });

        if (show_labels) {
            // Footer: installed version count, above the settings row.
            var footer_buf: [64]u8 = undefined;
            const footer = l10n.footerInstalled(&footer_buf, self.lang, self.version_ids.items.len);
            widgets.label(
                r,
                &self.theme,
                .{ .x = 16 * u, .y = footer_rect.y - 28 * u, .w = App.nav_width * u - 24 * u, .h = 20 * u },
                footer,
                tokens.typography.caption,
                theme_mod.color(p.text_tertiary),
                u,
                .left,
            );
        }

        r.popClip();
    }

    fn paintContent(self: *App, u: f32, size: Size) void {
        const r = &self.renderer;
        const p = &self.theme.palette;

        const left = self.navWidth() * u;
        const padding = 24 * u;
        const top = App.titlebar_height * u;
        const content = Rect{
            .x = left + padding,
            .y = top + padding,
            .w = size.w - left - padding * 2,
            .h = size.h - top - padding * 2,
        };

        // The content region sits on its own translucent layer above the
        // backdrop (WinUI's NavigationView content), with a rounded top-left
        // corner and a hairline rim along that edge — this is what separates
        // the pane from the page instead of a bare divider line.
        const layer = Rect{ .x = left, .y = top, .w = size.w - left, .h = size.h - top };
        r.fillRoundTopLeft(layer, 8 * u, theme_mod.color(p.layer_fill));
        // Rim: only the top and left edges of the layer, inside the hairline.
        r.line(layer.x, layer.y + 8 * u, layer.x, layer.bottom() - 1, theme_mod.color(p.card_stroke_bottom), 1);
        r.line(layer.x + 8 * u, layer.y, layer.right() - 1, layer.y, theme_mod.color(p.card_stroke_bottom), 1);

        // Header
        const title_h = 44 * u;
        widgets.label(
            r,
            &self.theme,
            .{ .x = content.x, .y = content.y + 4 * u, .w = content.w * 0.5, .h = title_h },
            self.page.title(self.lang),
            tokens.typography.title,
            theme_mod.color(p.text_primary),
            u,
            .left,
        );
        widgets.label(
            r,
            &self.theme,
            .{ .x = content.x + content.w * 0.5, .y = content.y + 4 * u, .w = content.w * 0.5, .h = title_h },
            self.page.subtitle(self.lang),
            tokens.typography.body,
            theme_mod.color(p.text_tertiary),
            u,
            .right,
        );

        // Frame content transition: the outgoing page fades out over 150ms
        // while the incoming page waits hidden, then the incoming page appears
        // and slides the last 140 DIP over 300ms. Only the body moves; the
        // page header is shell chrome here.
        const body = Rect{
            .x = content.x,
            .y = content.y + title_h + 12 * u,
            .w = content.w,
            .h = content.h - title_h - 12 * u,
        };
        if (self.transition_active) {
            const elapsed = nowMs() - self.transition_start_ms;
            const in_transition = if (self.transition_back) anim.page.back_in else anim.page.forward_in;
            const out_transition = if (self.transition_back) anim.page.back_out else anim.page.forward_out;
            const incoming = in_transition.opacity.running(elapsed) or in_transition.translate.running(elapsed);
            const outgoing = out_transition.opacity.running(elapsed) or out_transition.translate.running(elapsed);
            if (outgoing and self.transition_from != null) {
                const alpha = out_transition.opacity.sample(elapsed, self.motion_mode);
                const offset = out_transition.translate.sample(elapsed, self.motion_mode) * u;
                if (alpha > 0.002) {
                    var area = body;
                    area.y += offset;
                    r.pushClip(layer);
                    r.pushOpacity(alpha);
                    self.hit_suppressed = true;
                    self.paintPage(self.transition_from.?, u, area);
                    self.hit_suppressed = false;
                    r.popOpacity();
                    r.popClip();
                }
                return;
            }
            if (incoming) {
                const alpha = in_transition.opacity.sample(elapsed, self.motion_mode);
                const offset = in_transition.translate.sample(elapsed, self.motion_mode) * u;
                if (alpha > 0.002) {
                    var area = body;
                    area.y += offset;
                    r.pushClip(layer);
                    r.pushOpacity(alpha);
                    self.paintPage(self.page, u, area);
                    r.popOpacity();
                    r.popClip();
                }
                return;
            }
            self.transition_active = false;
            self.transition_from = null;
        }

        self.paintPage(self.page, u, body);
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

    fn cardTitle(self: *App, r: *d2d.Renderer, rect: Rect, text: []const u8, u: f32) void {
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
        r: *d2d.Renderer,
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
        r: *d2d.Renderer,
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

    fn formLabel(self: *App, r: *d2d.Renderer, rect: Rect, text: []const u8, u: f32) void {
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

        const label_w = 76 * u;
        const field_h = tokens.sizes.control_height * u;
        var y = inner.y + 32 * u;

        self.formLabel(r, .{ .x = inner.x, .y = y, .w = label_w, .h = field_h }, l10n.text(self.lang, .label_username), u);
        const user_rect = Rect{ .x = inner.x + label_w, .y = y, .w = inner.w - label_w, .h = field_h };
        widgets.textBox(r, &self.theme, user_rect, self.username.slice(), l10n.text(self.lang, .placeholder_username), if (self.focus == .username and self.caret_on) self.username.caret else null, .{
            .focused = self.focus == .username,
            .hovered = sameHit(self.hot, .username),
        }, u);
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
        widgets.button(r, &self.theme, launch_rect, l10n.text(self.lang, .btn_launch), .accent, .{
            .hovered = sameHit(self.hot, .launch),
            .pressed = sameHit(self.pressed, .launch),
            .disabled = busy or game_running or self.username.slice().len == 0 or self.version.slice().len == 0,
        }, u);
        self.pushHit(launch_rect, .launch);

        const cancel_rect = Rect{ .x = launch_rect.right() + 8 * u, .y = y, .w = 96 * u, .h = field_h };
        widgets.button(r, &self.theme, cancel_rect, if (game_running) l10n.text(self.lang, .btn_stop_game) else l10n.text(self.lang, .btn_cancel), .standard, .{
            .hovered = sameHit(self.hot, .cancel),
            .pressed = sameHit(self.pressed, .cancel),
            .disabled = !(busy or game_running),
        }, u);
        self.pushHit(cancel_rect, .cancel);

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
            self.formLabel(r, .{ .x = env.x, .y = row_y, .w = 76 * u, .h = 22 * u }, row.key, u);
            self.labelPathElided(
                r,
                .{ .x = env.x + 76 * u, .y = row_y, .w = env.w - 76 * u, .h = 22 * u },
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
        const gap = 12 * u;
        const list_w = @min(320 * u, body.w * 0.42);
        const count = self.version_ids.items.len;

        const list_card = Rect{ .x = body.x, .y = body.y, .w = list_w, .h = body.h };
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
            var index: usize = 0;
            while (index < count and index < visible) : (index += 1) {
                const id = self.version_ids.items[index];
                const rect = Rect{
                    .x = rows_area.x,
                    .y = rows_area.y + @as(f32, @floatFromInt(index)) * row_h,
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
            self.scroll_zone = Rect{ .x = rows_area.right() - 14 * u, .y = rows_area.y, .w = 14 * u, .h = rows_area.h };
            widgets.scrollbar(r, &self.theme, rows_area, 0, visible, count, u, self.scrollbarExpand(nowMs()));
        }

        // ---- detail
        const detail = Rect{
            .x = list_card.right() + gap,
            .y = body.y,
            .w = body.w - list_w - gap,
            .h = body.h,
        };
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
            self.pushHit(rect, action.hit);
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
        self.pushHit(rect, .version_remote_install);
    }

    fn paintInstances(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const gap = 12 * u;
        const list_w = @min(320 * u, body.w * 0.42);
        const busy = self.running and !self.progress.finished;

        const list_card = Rect{ .x = body.x, .y = body.y, .w = list_w, .h = body.h };
        widgets.card(r, &self.theme, list_card, u, false);
        const list_inner = list_card.inset(12 * u);

        const new_w = 64 * u;
        const new_rect = Rect{ .x = list_inner.right() - new_w, .y = list_inner.y + 1 * u, .w = new_w, .h = 26 * u };
        self.cardTitle(r, .{ .x = list_inner.x, .y = list_inner.y, .w = list_inner.w - new_w - 8 * u, .h = 22 * u }, l10n.text(self.lang, .card_instances), u);
        widgets.button(r, &self.theme, new_rect, l10n.text(self.lang, .btn_new), .standard, .{
            .hovered = sameHit(self.hot, .instance_new),
            .disabled = busy or self.version.slice().len == 0,
        }, u);
        self.pushHit(new_rect, .instance_new);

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
            var index: usize = 0;
            while (index < self.instances.len and index < visible) : (index += 1) {
                const inst = &self.instances[index];
                const rect = Rect{ .x = rows_area.x, .y = rows_area.y + @as(f32, @floatFromInt(index)) * row_h, .w = rows_area.w, .h = row_h - 4 * u };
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
            self.scroll_zone = Rect{ .x = rows_area.right() - 14 * u, .y = rows_area.y, .w = 14 * u, .h = rows_area.h };
            widgets.scrollbar(r, &self.theme, rows_area, 0, visible, self.instances.len, u, self.scrollbarExpand(nowMs()));
        }

        // ---- detail panel
        const detail = Rect{
            .x = list_card.right() + gap,
            .y = body.y,
            .w = body.w - list_w - gap,
            .h = body.h,
        };
        widgets.card(r, &self.theme, detail, u, false);
        const inner = detail.inset(20 * u);

        const inst = self.selectedInstance();
        if (inst != null) {
            // The name doubles as the editable title: renaming is the only edit a
            // user expects to do in place, so it should not cost a dialog.
            const name_rect = Rect{ .x = inner.x, .y = inner.y - 6 * u, .w = @min(inner.w, 380 * u), .h = 34 * u };
            const focused = self.focus == .instance_name;
            widgets.textBox(r, &self.theme, name_rect, self.instance_name.slice(), l10n.text(self.lang, .placeholder_instance_name), if (focused) self.instance_name.caret else null, .{
                .focused = focused,
                .hovered = sameHit(self.hot, .instance_name),
            }, u);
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

        // 版本 — read-only, the instance is bound to one version id.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = 76 * u, .h = small_h }, l10n.text(self.lang, .label_version), u);
        self.labelElided(
            r,
            .{ .x = inner.x + 76 * u, .y = row_y, .w = inner.w - 76 * u, .h = small_h },
            if (inst) |it| it.version_id else "—",
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
        );
        row_y += 24 * u;

        // Java — "跟随全局" (empty path) or a pinned runtime; the picker is
        // a compact combo box whose flyout lists the detected runtimes.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = 76 * u, .h = small_h }, "Java", u);
        if (inst != null) {
            const inst_java_open = self.flyout == .instance_java;
            const inst_java_rect = Rect{ .x = inner.x + 76 * u, .y = row_y - 5 * u, .w = inner.w - 76 * u, .h = small_h + 10 * u };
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
                .{ .x = inner.x + 76 * u, .y = row_y, .w = inner.w - 76 * u, .h = small_h },
                java_text,
                tokens.typography.caption,
                theme_mod.color(p.text_tertiary),
                u,
            );
        }
        row_y += 24 * u;

        // 内存 — per-instance override of the global value.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = 76 * u, .h = small_h }, l10n.text(self.lang, .env_memory), u);
        self.labelElided(
            r,
            .{ .x = inner.x + 76 * u, .y = row_y, .w = inner.w - 76 * u - 72 * u, .h = small_h },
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
            self.pushHit(dec, .instance_memory_dec);

            const inc = Rect{ .x = dec.right() + 6 * u, .y = row_y, .w = 30 * u, .h = small_h };
            widgets.button(r, &self.theme, inc, "+", .subtle, .{
                .hovered = sameHit(self.hot, .instance_memory_inc),
                .disabled = busy,
            }, u);
            self.pushHit(inc, .instance_memory_inc);
        }
        row_y += 24 * u;

        // 资源校验 — toggles per instance.
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = 76 * u, .h = small_h }, l10n.text(self.lang, .label_check), u);
        self.labelElided(
            r,
            .{ .x = inner.x + 76 * u, .y = row_y, .w = inner.w - 76 * u - 72 * u, .h = small_h },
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
            self.pushHit(toggle, .instance_check);
        }
        row_y += 28 * u;

        // JVM 参数 — per-instance extra arguments; empty means "use the global set".
        self.formLabel(r, .{ .x = inner.x, .y = row_y, .w = 76 * u, .h = 28 * u }, l10n.text(self.lang, .label_inst_jvm), u);
        if (inst != null) {
            const jvm_rect = Rect{ .x = inner.x + 76 * u, .y = row_y, .w = inner.w - 76 * u, .h = 28 * u };
            const jvm_focused = self.focus == .instance_jvm;
            widgets.textBox(r, &self.theme, jvm_rect, self.instance_jvm.slice(), l10n.text(self.lang, .placeholder_inst_jvm), if (jvm_focused) self.instance_jvm.caret else null, .{
                .focused = jvm_focused,
                .hovered = sameHit(self.hot, .instance_jvm),
            }, u);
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
            self.pushHit(rect, action.hit);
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
            self.pushHit(rect, action.hit);
            secondary_x = rect.right() + gap_between;
        }
    }

    // -------------------------------------------------------------- settings page

    fn paintSettings(self: *App, u: f32, body: Rect) void {
        const r = &self.renderer;
        const p = &self.theme.palette;
        const gap = 12 * u;

        const left_w = body.w * 0.5 - gap * 0.5;
        const right_x = body.x + left_w + gap;

        // ---- appearance
        const look = Rect{ .x = body.x, .y = body.y, .w = left_w, .h = 156 * u };
        widgets.card(r, &self.theme, look, u, false);
        const look_inner = look.inset(20 * u);
        self.cardTitle(r, .{ .x = look_inner.x, .y = look_inner.y, .w = look_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_look), u);

        // Accent preview lives in the header so the body keeps two control rows.
        const swatch = Rect{ .x = look_inner.right() - 92 * u, .y = look_inner.y + 1 * u, .w = 20 * u, .h = 20 * u };
        r.fillRound(swatch, 4 * u, theme_mod.color(p.accent.base));
        var accent_buf: [32]u8 = undefined;
        const accent_text = l10n.accentSwatch(&accent_buf, self.lang, @as(u24, @intCast((@as(u32, self.theme.accent.r) << 16) | (@as(u32, self.theme.accent.g) << 8) | self.theme.accent.b)));
        widgets.label(
            r,
            &self.theme,
            .{ .x = swatch.right() + 8 * u, .y = swatch.y, .w = 64 * u, .h = 20 * u },
            accent_text,
            tokens.typography.caption,
            theme_mod.color(p.text_secondary),
            u,
            .left,
        );

        self.formLabel(r, .{ .x = look_inner.x, .y = look_inner.y + 32 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_theme), u);
        const theme_requests = [_]struct { request: theme_mod.Request, label: []const u8 }{
            .{ .request = .system, .label = l10n.text(self.lang, .theme_system) },
            .{ .request = .light, .label = l10n.text(self.lang, .theme_light) },
            .{ .request = .dark, .label = l10n.text(self.lang, .theme_dark) },
        };
        var x = look_inner.x + 76 * u;
        const theme_row_w = @max(@min((look_inner.w - 76 * u - 16 * u) / 3, 110 * u), 64 * u);
        for (theme_requests) |entry| {
            const rect = Rect{ .x = x, .y = look_inner.y + 32 * u, .w = theme_row_w, .h = 32 * u };
            widgets.radio(r, &self.theme, rect, self.theme.request == entry.request, .{
                .hovered = sameHit(self.hot, .{ .theme = entry.request }),
                .pressed = sameHit(self.pressed, .{ .theme = entry.request }),
            }, u);
            widgets.label(
                r,
                &self.theme,
                .{ .x = rect.x + 28 * u, .y = rect.y, .w = rect.w - 28 * u, .h = rect.h },
                entry.label,
                tokens.typography.body,
                theme_mod.color(if (self.theme.request == entry.request) p.text_primary else p.text_secondary),
                u,
                .left,
            );
            self.pushHit(rect, .{ .theme = entry.request });
            x += theme_row_w + 8 * u;
        }

        // language
        self.formLabel(r, .{ .x = look_inner.x, .y = look_inner.y + 72 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_language), u);
        const language_requests = [_]struct { request: config_mod.Language, label: []const u8 }{
            .{ .request = .system, .label = l10n.text(self.lang, .lang_system) },
            .{ .request = .zh_cn, .label = l10n.text(self.lang, .lang_zh) },
            .{ .request = .en_us, .label = l10n.text(self.lang, .lang_en) },
        };
        const language_row_w = @max(@min((look_inner.w - 76 * u - 16 * u) / 3, 110 * u), 64 * u);
        var lang_x = look_inner.x + 76 * u;
        for (language_requests) |entry| {
            const rect = Rect{ .x = lang_x, .y = look_inner.y + 72 * u, .w = language_row_w, .h = 32 * u };
            const checked = self.config.properties.language == entry.request;
            widgets.radio(r, &self.theme, rect, checked, .{
                .hovered = sameHit(self.hot, .{ .language = entry.request }),
                .pressed = sameHit(self.pressed, .{ .language = entry.request }),
            }, u);
            widgets.label(
                r,
                &self.theme,
                .{ .x = rect.x + 28 * u, .y = rect.y, .w = rect.w - 28 * u, .h = rect.h },
                entry.label,
                tokens.typography.body,
                theme_mod.color(if (checked) p.text_primary else p.text_secondary),
                u,
                .left,
            );
            self.pushHit(rect, .{ .language = entry.request });
            lang_x += language_row_w + 8 * u;
        }

        // ---- account
        const account = Rect{ .x = body.x, .y = look.bottom() + gap, .w = left_w, .h = 104 * u };
        widgets.card(r, &self.theme, account, u, false);
        const acc_inner = account.inset(20 * u);
        self.cardTitle(r, .{ .x = acc_inner.x, .y = acc_inner.y, .w = acc_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_account), u);
        self.formLabel(r, .{ .x = acc_inner.x, .y = acc_inner.y + 30 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_username), u);
        const user_rect = Rect{ .x = acc_inner.x + 76 * u, .y = acc_inner.y + 30 * u, .w = acc_inner.w - 76 * u, .h = 32 * u };
        widgets.textBox(r, &self.theme, user_rect, self.username.slice(), l10n.text(self.lang, .placeholder_username), if (self.focus == .username and self.caret_on) self.username.caret else null, .{
            .focused = self.focus == .username,
            .hovered = sameHit(self.hot, .username),
        }, u);
        self.pushHit(user_rect, .username);

        // ---- game
        const game = Rect{ .x = body.x, .y = account.bottom() + gap, .w = left_w, .h = 236 * u };
        widgets.card(r, &self.theme, game, u, false);
        const game_inner = game.inset(20 * u);
        self.cardTitle(r, .{ .x = game_inner.x, .y = game_inner.y, .w = game_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_game), u);

        self.formLabel(r, .{ .x = game_inner.x, .y = game_inner.y + 30 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .env_dir), u);
        const root_rect = Rect{ .x = game_inner.x + 76 * u, .y = game_inner.y + 30 * u, .w = game_inner.w - 76 * u, .h = 32 * u };
        widgets.textBox(r, &self.theme, root_rect, self.game_root.slice(), "…\\.minecraft", if (self.focus == .game_root and self.caret_on) self.game_root.caret else null, .{
            .focused = self.focus == .game_root,
            .hovered = sameHit(self.hot, .game_root),
        }, u);
        self.pushHit(root_rect, .game_root);

        self.formLabel(r, .{ .x = game_inner.x, .y = game_inner.y + 74 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_memory_mb), u);
        // NumberBox pattern: the text field carries two attached spin buttons.
        const mem_rect = Rect{ .x = game_inner.x + 76 * u, .y = game_inner.y + 74 * u, .w = 160 * u, .h = 32 * u };
        widgets.textBox(r, &self.theme, mem_rect, self.memory.slice(), "2048", if (self.focus == .memory and self.caret_on) self.memory.caret else null, .{
            .focused = self.focus == .memory,
            .hovered = sameHit(self.hot, .memory),
            .text_right = 56 * u,
        }, u);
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

        const jvm_rect = Rect{ .x = game_inner.x + 76 * u, .y = game_inner.y + 158 * u, .w = game_inner.w - 76 * u, .h = 32 * u };
        self.formLabel(r, .{ .x = game_inner.x, .y = jvm_rect.y, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_global_jvm), u);
        widgets.textBox(r, &self.theme, jvm_rect, self.jvm_args.slice(), l10n.text(self.lang, .placeholder_jvm), if (self.focus == .jvm_args and self.caret_on) self.jvm_args.caret else null, .{
            .focused = self.focus == .jvm_args,
            .hovered = sameHit(self.hot, .jvm_args),
        }, u);
        self.pushHit(jvm_rect, .jvm_args);

        const check_rect = Rect{ .x = game_inner.x + 76 * u, .y = game_inner.y + 118 * u, .w = 260 * u, .h = 28 * u };
        widgets.checkbox(r, &self.theme, check_rect, self.config.launch.check_resources, .{
            .hovered = sameHit(self.hot, .check_assets),
            .pressed = sameHit(self.pressed, .check_assets),
        }, u);
        widgets.label(
            r,
            &self.theme,
            .{ .x = check_rect.x + 28 * u, .y = check_rect.y, .w = 200 * u, .h = 28 * u },
            l10n.text(self.lang, .check_verify_assets),
            tokens.typography.body,
            theme_mod.color(p.text_secondary),
            u,
            .left,
        );
        self.pushHit(check_rect, .check_assets);
        self.pushHit(.{ .x = check_rect.x + 28 * u, .y = check_rect.y, .w = 220 * u, .h = 28 * u }, .check_assets);

        // ---- java
        const java_card = Rect{ .x = right_x, .y = body.y, .w = left_w, .h = 220 * u };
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
        self.pushHit(mft_search_rect, .java_mft_search);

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
            self.pushHit(download_rect, .java_download);
            combo_right = download_rect.x - 8 * u;
        }
        const java_combo_rect = Rect{ .x = java_inner.x, .y = refind_rect.y, .w = combo_right - java_inner.x, .h = 32 * u };
        widgets.comboBox(r, &self.theme, java_combo_rect, combo_label, l10n.text(self.lang, .placeholder_pick_runtime), .{
            .hovered = sameHit(self.hot, .java_pick) and !java_open,
            .pressed = java_open,
            .focused = java_open,
            .disabled = self.runtimes.len == 0,
        }, if (java_open) self.flyout_tween.value(nowMs()) else 0, u);
        self.pushHit(java_combo_rect, .java_pick);
        self.java_pick_rect = java_combo_rect;

        // ---- diagnostics
        const diag = Rect{ .x = right_x, .y = java_card.bottom() + gap, .w = left_w, .h = 172 * u };
        widgets.card(r, &self.theme, diag, u, false);
        const diag_inner = diag.inset(20 * u);
        self.cardTitle(r, .{ .x = diag_inner.x, .y = diag_inner.y, .w = diag_inner.w, .h = 22 * u }, l10n.text(self.lang, .card_diag), u);

        self.formLabel(r, .{ .x = diag_inner.x, .y = diag_inner.y + 32 * u, .w = 76 * u, .h = 32 * u }, l10n.text(self.lang, .label_level), u);
        const levels = [_]struct { index: u8, label: []const u8 }{
            .{ .index = 0, .label = l10n.text(self.lang, .level_debug) },
            .{ .index = 1, .label = l10n.text(self.lang, .level_info) },
            .{ .index = 2, .label = l10n.text(self.lang, .level_warn) },
            .{ .index = 3, .label = l10n.text(self.lang, .level_err) },
        };
        var lx = diag_inner.x + 76 * u;
        const level_row_w = @max(@min((diag_inner.w - 76 * u - 18 * u) / 4, 80 * u), 56 * u);
        for (levels) |entry| {
            const rect = Rect{ .x = lx, .y = diag_inner.y + 32 * u, .w = level_row_w, .h = 32 * u };
            widgets.radio(r, &self.theme, rect, self.log_level == entry.index, .{
                .hovered = sameHit(self.hot, .{ .log_level = entry.index }),
                .pressed = sameHit(self.pressed, .{ .log_level = entry.index }),
            }, u);
            widgets.label(
                r,
                &self.theme,
                .{ .x = rect.x + 28 * u, .y = rect.y, .w = rect.w - 28 * u, .h = rect.h },
                entry.label,
                tokens.typography.body,
                theme_mod.color(if (self.log_level == entry.index) p.text_primary else p.text_secondary),
                u,
                .left,
            );
            self.pushHit(rect, .{ .log_level = entry.index });
            lx += level_row_w + 6 * u;
        }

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
        const kind = self.flyout;
        if (kind == .none) return;

        const r = &self.renderer;
        const p = &self.theme.palette;
        // value() already applies the curve; the open/close choice only
        // decides which of the two Fluent curves is in effect.
        const eased = self.flyout_tween.value(nowMs());
        const alpha = eased;
        const anchor = self.flyout_anchor;
        const row_h = 32 * u;
        const inset = 8 * u;
        const count = self.flyoutCount();
        if (count == 0) {
            self.flyout = .none;
            return;
        }

        // PopupThemeTransition: the sheet starts 50 DIP away from its resting
        // position along the placement edge and slides in while fading; closing
        // reverses it (offset 0/50, 250ms in, 167ms out).
        const total_h = @as(f32, @floatFromInt(count)) * row_h + inset * 2;
        const opens_down = anchor.y + anchor.h + total_h <= height - 8 * u;
        const direction: f32 = if (opens_down) 1.0 else -1.0;
        const slide = anim.popup.offset * u * (1.0 - eased) * direction;

        var surface_w = anchor.w;
        const surface_h = total_h;
        var surface_x = anchor.x;
        var surface_y = anchor.bottom() + 4 * u;
        if (!opens_down) surface_y = anchor.y - 4 * u - surface_h;
        surface_x = @max(@min(surface_x, width - surface_w - 8 * u), 8 * u);
        surface_w = @max(@min(surface_w, width - 16 * u), 120 * u);
        if (surface_y < 8 * u) surface_y = 8 * u;

        // Light dismiss: a full-window hit under the option rows.
        self.pushHit(Rect{ .x = 0, .y = 0, .w = width, .h = height }, .dismiss);

        // Surface: a solid, theme-aware sheet (WinUI flyouts are opaque, and
        // the open/close fade applies to the whole sheet), the translucent
        // layer tint on top, the flyout stroke rim and a soft drop shadow.
        // Every fill's alpha is the fade multiplied by its resting alpha.
        const surface = Rect{ .x = surface_x, .y = surface_y + slide, .w = surface_w, .h = surface_h };
        const layer_base = theme_mod.color(p.layer_fill);
        r.fillRound(surface, 8 * u, Color{ .r = 0, .g = 0, .b = 0, .a = 0.30 * alpha });
        r.fillRound(surface, 8 * u, theme_mod.color(p.window_background).withAlpha(alpha));
        r.fillRound(surface, 8 * u, layer_base.withAlpha(layer_base.a * alpha));
        r.strokeRound(surface, 8 * u, theme_mod.color(p.flyout_stroke).withAlpha(theme_mod.color(p.flyout_stroke).a * alpha), 1);

        // Options: 32u rows, hover pill, accent pill on the selected row.
        const selected = self.flyoutSelectedIndex();
        var option_y = surface.y + inset;
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const row = Rect{ .x = surface.x + 4 * u, .y = option_y, .w = surface.w - 8 * u, .h = row_h };
            const hovered = sameHit(self.hot, .{ .flyout_option = index }) and self.flyout_tween.to == 1;
            if (hovered) {
                const hover = theme_mod.color(p.subtle_hover);
                r.fillRound(row, 4 * u, hover.withAlpha(hover.a * alpha));
            }
            if (selected == index) {
                // WinUI ComboBoxItemPill: a 3x16 accent bar on the leading edge.
                r.fillRound(
                    .{ .x = row.x + 4 * u, .y = row.y + (row_h - 16 * u) / 2, .w = 3 * u, .h = 16 * u },
                    1.5 * u,
                    theme_mod.color(p.accent_fill).withAlpha(alpha),
                );
            }
            widgets.label(
                r,
                &self.theme,
                .{ .x = row.x + 16 * u, .y = row.y, .w = row.w - 20 * u, .h = row_h },
                self.flyoutOptionText(index),
                tokens.typography.body,
                theme_mod.color(p.text_primary).withAlpha(alpha),
                u,
                .left,
            );
            self.pushHit(row, .{ .flyout_option = index });
            option_y += row_h;
        }
    }

    /// Applies the option the user just picked, then starts the close fade.
    fn commitFlyout(self: *App, index: usize) void {
        switch (self.flyout) {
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
        self.closeFlyout();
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
        self.pushHit(auto_rect, .log_autoscroll);
        self.pushHit(.{ .x = auto_rect.x + 50 * u, .y = auto_rect.y, .w = 120 * u, .h = bar_h }, .log_autoscroll);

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
        r.fillRound(log_rect, 4 * u, Color.hex(0x000000).withAlpha(if (self.theme.isDark()) 0.25 else 0.04));

        const line_h = 18 * u;
        const visible = @max(@as(usize, @intFromFloat(@floor((log_rect.h - 16 * u) / line_h))), 1);
        const total = self.logCount();
        const max_scroll = if (total > visible) total - visible else 0;
        if (self.log_scroll > max_scroll) self.log_scroll = max_scroll;
        const first = if (total > visible) total - visible - self.log_scroll else 0;

        r.pushClip(log_rect);
        defer r.popClip();

        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const index = first + row;
            if (index >= total) break;
            const line = self.logLine(index);

            var color_value = p.text_secondary;
            if (std.mem.indexOf(u8, line, "ERROR") != null) color_value = p.critical;
            if (std.mem.indexOf(u8, line, "WARN") != null) color_value = p.caution;
            if (std.mem.indexOf(u8, line, "DEBUG") != null) color_value = p.text_tertiary;

            r.text(line, .{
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

        self.scroll_zone = Rect{ .x = log_rect.right() - 14 * u, .y = log_rect.y, .w = 14 * u, .h = log_rect.h };
        widgets.scrollbar(r, &self.theme, log_rect.inset(6 * u), first, visible, total, u, self.scrollbarExpand(nowMs()));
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
            .java_mft_search => {
                if (mftSearchBusy(self)) {
                    requestMftSearchCancel(self);
                } else if (self.mft_worker == null) {
                    startMftSearch(self);
                }
                self.invalidate();
            },
            .back => {
                const last = self.history.pop() orelse {
                    self.invalidate();
                    return;
                };
                const previous = self.page;
                self.page = last;
                self.setFocus(.none);
                self.beginPageTransition(previous, true);
                self.beginIndicatorSlide(last);
                if (last == footer_page) self.beginGearSpin(nowMs());
                switch (last) {
                    .settings => self.ensureRuntimes(),
                    .instances => self.ensureInstances(),
                    .logs => self.ensureLogRing(),
                    else => {},
                }
                self.invalidate();
            },
            .hamburger => {
                self.nav_expanded = !self.nav_expanded;
                self.setFocus(.none);
                // SplitView pane: opens over 200ms, closes over 100ms, both on
                // the same (0, 0.35, 0.15, 1) spline.
                const track = if (self.nav_expanded) anim.pane.open else anim.pane.close;
                self.nav_tween.begin(
                    nowMs(),
                    self.nav_tween.value(nowMs()),
                    if (self.nav_expanded) 1 else 0,
                    self.motionMs(track.duration_ms),
                    anim.curve.split_view_pane,
                );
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
            .nav => |page| {
                const previous = self.page;
                if (previous != page) {
                    // Back navigation pops instead of pushing, so the stack holds
                    // only real forward transitions. Keep it bounded anyway.
                    if (self.history.items.len >= 64) {
                        std.mem.copyForwards(Page, self.history.items[0 .. self.history.items.len - 1], self.history.items[1..]);
                        self.history.items[self.history.items.len - 1] = previous;
                    } else {
                        self.history.append(self.allocator, previous) catch {};
                    }
                }
                self.page = page;
                self.setFocus(.none);
                self.beginPageTransition(previous, false);
                self.beginIndicatorSlide(page);
                if (page == footer_page) self.beginGearSpin(nowMs());
                switch (page) {
                    .settings => self.ensureRuntimes(),
                    .instances => self.ensureInstances(),
                    .logs => self.ensureLogRing(),
                    else => {},
                }
                self.invalidate();
            },
            .launch, .instance_launch => self.startLaunch(),
            .instance_verify => self.startLaunchMode(.verify),
            .cancel => if (self.game_pid != 0) self.terminateGame() else self.progress.requestCancel(),
            .username => {
                self.focus = .username;
                self.username.caret = self.username.len;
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
            .game_root => {
                self.focus = .game_root;
                self.game_root.caret = self.game_root.len;
                self.invalidate();
            },
            .memory => {
                self.focus = .memory;
                self.memory.caret = self.memory.len;
                self.invalidate();
            },
            .instance_name => {
                self.focus = .instance_name;
                self.instance_name.caret = self.instance_name.len;
                self.invalidate();
            },
            .instance_jvm => {
                self.focus = .instance_jvm;
                self.instance_jvm.caret = self.instance_jvm.len;
                self.invalidate();
            },
            .jvm_args => {
                self.focus = .jvm_args;
                self.jvm_args.caret = self.jvm_args.len;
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
                    self.page = .instances;
                    self.invalidate();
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

    fn cycleFocus(self: *App) void {
        self.setFocus(switch (self.focus) {
            .none => .username,
            .username => .game_root,
            .game_root => .memory,
            .memory => .instance_name,
            .instance_name => .instance_jvm,
            .instance_jvm => .jvm_args,
            .jvm_args => .none,
        });
        if (self.focusedField()) |field| field.caret = field.len;
        self.invalidate();
    }

    fn onKeyDown(self: *App, vk: usize) void {
        const ctrl = (@as(u16, @bitCast(c.GetKeyState(c.VK_CONTROL))) & 0x8000) != 0;

        if (vk == c.VK_TAB) {
            self.cycleFocus();
            return;
        }
        if (vk == c.VK_ESCAPE and self.flyoutOpen()) {
            self.closeFlyout();
            self.invalidate();
            return;
        }
        if (vk == c.VK_RETURN and self.flyoutOpen()) {
            // Enter picks the selected option (or closes on a no-match list).
            self.commitFlyout(self.flyoutSelectedIndex() orelse self.flyoutCount());
            return;
        }
        if (vk == c.VK_RETURN) {
            if (self.focus != .none) self.commitField(self.focus);
            self.startLaunch();
            return;
        }
        if (vk == c.VK_ESCAPE) {
            self.setFocus(.none);
            self.closeFlyout();
            self.invalidate();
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
        if (self.page != .logs) return;
        const lines: usize = 3;
        if (delta > 0) {
            self.log_scroll = @min(self.log_scroll + lines, self.logCount());
            self.log_autoscroll = false;
        } else {
            self.log_scroll = if (self.log_scroll > lines) self.log_scroll - lines else 0;
            if (self.log_scroll == 0) self.log_autoscroll = true;
        }
        self.invalidate();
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

    // The composition target must exist before any paint: it builds the D3D11
    // device, the swapchain and the DComp visual tree.
    self.composition = host.Composition.init(self.hwnd, @intFromFloat(App.design_width), @intFromFloat(App.design_height)) catch |err| {
        self.logger.log(.err, "app", "创建合成窗口失败: {s}", .{@errorName(err)});
        return err;
    };
    self.has_composition = true;

    self.mica = system.applyBackdrop(self.hwnd, .mica);
    system.setCorners(self.hwnd, .round);
    system.setDarkTitleBar(self.hwnd, self.theme.isDark());

    window.show();
    // Size after showing: the client rect drives the swapchain dimensions.
    App.resizeToDesignSize(self.hwnd);
    self.syncSurfaceSize();

    self.renderer = try d2d.Renderer.init(&self.composition);
    self.has_renderer = true;
    // Hybrid painter seams: GDI text rasterization and the CPU-surface upload
    // into the swapchain. The D2D renderer has neither declaration, so these
    // blocks compile away in the D2D build.
    if (comptime @hasDecl(d2d.Renderer, "setTextBackend")) {
        d2d.Renderer.setTextBackend(&self.renderer, .{
            .context = &self.hybrid_text,
            .draw = gdi_text.draw,
            .measure = gdi_text.measure,
        });
    }
    if (comptime @hasDecl(d2d.Renderer, "setSurfaceSink")) {
        d2d.Renderer.setSurfaceSink(&self.renderer, .{
            .context = &self.composition,
            .present = App.surfaceSink,
        });
    }
    // Startup record: which painter the binary carries and the DPI scale its
    // first frame will use. This is the fastest way to tell a hybrid build from
    // the D2D one when two installed binaries are in play.
    self.logger.log(.info, "app", "渲染后端 {s}，DPI={d} scale={d:.2}", .{
        @typeName(d2d.Renderer),
        d2d.windowDpi(self.hwnd),
        @as(f32, @floatFromInt(d2d.windowDpi(self.hwnd))) / 96.0,
    });

    self.logger.log(.info, "app", "界面已启动，配置目录 {s}", .{self.launcher_dir});
    _ = c.SetFocus(self.hwnd);
    window.requestRedraw();

    while (host.pump()) {
        self.tick();
        std.Io.sleep(mcl.io.get(), .fromMilliseconds(4), .awake) catch {};
    }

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
        c.WM_NCCALCSIZE => {
            if (wparam != 0) {
                if (c.IsZoomed(hwnd) != 0) {
                    const dpi = d2d.windowDpi(hwnd);
                    const frame = system.frameExtent(dpi);
                    const rect: *c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                    rect.left += frame;
                    rect.top += frame;
                    rect.right -= frame;
                    rect.bottom -= frame;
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
                const dpi = d2d.windowDpi(hwnd);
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
            const top_h: i32 = @intFromFloat(App.titlebar_height * self.scale);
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
            if (self.has_renderer) {
                self.paint();
                // D2D can lose the target (display mode change, RDP session);
                // the next WM_PAINT rebuilds it.
                if (!self.renderer.hasTarget()) self.invalidate();
            }
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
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
            const x = loword(lparam);
            const y = hiword(lparam);
            self.pointer = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
            const hit = self.hitTest(@floatFromInt(x), @floatFromInt(y));
            if (!App.sameHit(hit, self.hot)) {
                self.hot = hit;
                self.invalidate();
            }
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            _ = c.SetFocus(hwnd);
            const x = loword(lparam);
            const y = hiword(lparam);
            if (self.hitTest(@floatFromInt(x), @floatFromInt(y))) |hit| {
                self.pressed = hit;
                switch (hit) {
                    .nav => |page| if (page == footer_page) self.beginGearPress(nowMs()),
                    // Text fields commit on mouse-down; the combo boxes open
                    // their flyout on mouse-down too, like WinUI.
                    .username, .game_root, .memory, .version, .java_pick, .instance_java_pick => self.activate(hit),
                    else => {},
                }
            } else {
                self.pressed = null;
                self.setFocus(.none);
                if (self.flyoutOpen()) {
                    self.closeFlyout();
                }
            }
            self.invalidate();
            return 0;
        },
        c.WM_LBUTTONUP => {
            const x = loword(lparam);
            const y = hiword(lparam);
            const hit = self.hitTest(@floatFromInt(x), @floatFromInt(y));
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
            if (self.gear_pressed and !self.gear_spinning) self.gear_pressed = false;
            self.pressed = null;
            self.invalidate();
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            const signed: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
            self.showScrollbar();
            self.onMouseWheel(signed);
            return 0;
        },
        c.WM_KEYDOWN => {
            self.onKeyDown(wparam);
            return 0;
        },
        c.WM_SYSKEYDOWN => {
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

fn hiword(value: c.LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)) >> 16);
}

/// Screen coordinates in `WM_NCHITTEST` are signed and can be negative on a
/// monitor left of / above the primary one, so they must be sign-extended.
fn lowordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value))))));
}

fn hiwordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value)) >> 16))));
}
