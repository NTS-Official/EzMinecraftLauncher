//! Bind UI commands to the existing core. Only the UI thread changes lists and configuration.
const std = @import("std");
const mcl = @import("emcl");
const ui = @import("fluent");
const model = @import("model.zig");
const App = model.App;
const LogRing = model.LogRing;
const JavaDownload = model.JavaDownload;
const TextField = ui.text_field.TextField;
const logging = mcl.logging;
const config_mod = mcl.config;
const java_mod = mcl.java;
const pipeline = mcl.pipeline;
const paths = mcl.paths;
const c = ui.host.c;
const mft = @import("win32").mft;
const system = @import("win32").system;
const l10n = @import("l10n.zig");
const logfmt = @import("logfmt.zig");
const profiles = @import("profiles.zig");
const catalog = @import("catalog.zig");
const external = @import("external.zig");
const clipboard = @import("clipboard.zig");

pub fn nowMs() i64 {
    return std.Io.Clock.awake.now(mcl.io.get()).toMilliseconds();
}

pub fn notify(app: *App, key: l10n.Key, kind: ui.widgets.InfoKind) void {
    app.notice = .{ .key = key, .kind = kind, .start_ms = nowMs() };
    app.dirty = true;
}

pub fn report(app: *App, key: l10n.Key, err: anyerror) void {
    app.logger.log(.err, "ui", "{s}: {s}", .{ @tagName(key), @errorName(err) });
    if (app.modal.kind != .none and app.modal.reveal.to == 1) {
        app.modal.issue = key;
        app.dirty = true;
    } else notify(app, key, .failure);
}

fn setMessageText(state: anytype, message: []const u8) void {
    const n = @min(state.message.len, message.len);
    @memcpy(state.message[0..n], message[0..n]);
    state.message_len = n;
}
fn pushLog(self: *LogRing, level: logging.Level, line: []const u8) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    const index = (self.head + self.count) % LogRing.max_lines;
    // A multi-byte log character can straddle the fixed row boundary.
    var n = @min(line.len, LogRing.line_len);
    while (n > 0 and n < line.len and line[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(self.buf[index][0..n], line[0..n]);
    self.dirty.store(true, .release);
    self.levels[index] = level;
    self.lens[index] = @intCast(n);

    if (self.count < LogRing.max_lines) {
        self.count += 1;
    } else {
        self.head = (self.head + 1) % LogRing.max_lines;
    }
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
    return std.mem.print(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        local.wHour,
        local.wMinute,
        local.wSecond,
    }) catch buf[0..0];
}

pub fn onLogRecord(ctx: *anyopaque, record: logging.Record) void {
    // The ring only exists once the debug page has been opened; until then the
    // file is the record and the ring would be pure overhead.
    const app: *App = @ptrCast(@alignCast(ctx));
    app.log_guard.lock();
    const current = app.log_ring;
    app.log_guard.unlock();
    const ring = current orelse return;

    var stamp_buf: [16]u8 = undefined;
    const clock = localClock(&stamp_buf, record.timestamp_ms);

    var line_buf: [2304]u8 = undefined;
    const line = std.mem.print(&line_buf, "{s} {s:<5} {s} · {s}", .{
        clock,
        record.level.label(),
        record.scope,
        record.message,
    }) catch line_buf[0..0];
    pushLog(ring, record.level, line);
}
pub fn ensureLogRing(self: *App) void {
    if (self.log_ring != null) return;
    const ring = self.allocator.create(LogRing) catch |err| return report(self, .save_failed, err);
    ring.* = .{};
    self.log_guard.lock();
    defer self.log_guard.unlock();
    seedLogRingFromFile(self, ring);
    self.log_ring = ring;
}

fn localizeSeededLine(line: []const u8, buf: []u8) []const u8 {
    const stamp_ms = logfmt.parseStamp(line) orelse return line;
    var clock_buf: [16]u8 = undefined;
    const clock = localClock(&clock_buf, stamp_ms);
    return std.mem.print(buf, "{s}{s}", .{ clock, line[19..] }) catch line;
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
        const stamp = localizeSeededLine(line, &seeded_buf);
        const level: logging.Level = for (std.enums.values(logging.Level)) |value| {
            if (std.mem.find(u8, stamp[0..@min(stamp.len, 24)], value.label()) != null) break value;
        } else .info;
        pushLog(ring, level, stamp);
    }
}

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

fn newerRuntime(_: void, a: java_mod.Runtime, b: java_mod.Runtime) bool {
    if (a.major != b.major) return a.major > b.major;
    return std.mem.lessThan(u8, a.path, b.path);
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

    std.mem.sort(java_mod.Runtime, merged.items, {}, newerRuntime);

    const owned = try merged.toOwnedSlice(app.allocator);
    if (app.runtimes.len > 0) java_mod.freeRuntimes(app.allocator, app.runtimes);
    app.runtimes = owned;
    app.runtimes_loaded = true;
    try detectJava(app);
    // Persist MFT discoveries the same way as a plain rescan: they are
    // "pre-found JREs" for the next start.
    try rememberRuntimes(app, owned);
    return stats;
}

pub fn mftSearchBusy(app: *App) bool {
    app.mft_search.mutex.lock();
    defer app.mft_search.mutex.unlock();
    return app.mft_search.active;
}

pub fn startMftSearch(app: *App) void {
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
    setMessageText(&app.mft_search, l10n.mftStart(app.lang));
    app.mft_search.mutex.unlock();

    app.logger.log(.info, "java-mft", "用户启动 NTFS MFT Java 搜索", .{});
    const thread = std.Thread.spawn(.{}, mftSearchWorkerMain, .{ app, app.lang }) catch |err| {
        app.mft_search.mutex.lock();
        app.mft_search.active = false;
        app.mft_search.finished = true;
        app.mft_search.ok = false;
        setMessageText(&app.mft_search, l10n.text(app.lang, .mft_scan_error));
        app.logger.log(.err, "java-mft", "ThreadFail: {s}", .{@errorName(err)});
        app.mft_search.mutex.unlock();
        app.dirty = true;
        return;
    };
    app.mft_worker = thread;
    app.dirty = true;
}

pub fn requestMftSearchCancel(app: *App) void {
    if (!mftSearchBusy(app)) return;
    app.mft_search.cancel_requested.store(true, .release);
    app.mft_search.mutex.lock();
    setMessageText(&app.mft_search, l10n.text(app.lang, .mft_stop_requested));
    app.mft_search.mutex.unlock();
    app.logger.log(.info, "java-mft", "用户请求停止 NTFS MFT Java 搜索", .{});
    app.dirty = true;
}

fn mftSearchWorkerMain(app: *App, lang: l10n.Lang) void {
    const result = mft.scanWithCancel(app.allocator, &app.mft_search.cancel_requested) catch |err| {
        app.mft_search.mutex.lock();
        defer app.mft_search.mutex.unlock();
        app.mft_search.active = false;
        app.mft_search.finished = true;
        app.mft_search.ok = false;
        setMessageText(&app.mft_search, l10n.text(lang, .mft_scan_error));
        app.logger.log(.err, "java-mft", "Failed: {s}", .{@errorName(err)});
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
        setMessageText(&app.mft_search, l10n.text(lang, .mft_stopped_reading));
    } else {
        setMessageText(&app.mft_search, l10n.text(lang, .mft_done_reading));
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

pub fn pollMftSearch(app: *App) void {
    var result: mft.ScanResult = .{};
    var ok = false;
    var has_result = false;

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

    app.mft_search.mutex.unlock();

    if (app.mft_worker) |thread| {
        thread.join();
        app.mft_worker = null;
    }
    defer mft.deinitResult(app.allocator, &result);

    if (!ok) {
        notify(app, .mft_scan_error, .failure);
        return;
    }

    logMftVolumeOutcomes(app, &result);
    const stats = mergeMftRuntimes(app, &result) catch |err| {
        app.mft_search.mutex.lock();
        setMessageText(&app.mft_search, l10n.text(app.lang, .mft_scan_error));
        app.mft_search.mutex.unlock();
        app.logger.log(.err, "java-mft", "整理搜索结果失败：{s}", .{@errorName(err)});
        app.dirty = true;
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
    setMessageText(&app.mft_search, summary);
    app.mft_search.mutex.unlock();
    app.logger.log(.info, "java-mft", "MFT 搜索{s}：新增 {d} 个 Java，识别 {d}，扫描 {d} 个卷", .{
        if (result.cancelled) "已停止" else "完成",
        stats.added,
        stats.discovered,
        result.volume_count,
    });
    app.dirty = true;
}

pub fn setConfigString(self: *App, field: *[]const u8, value: []const u8) !void {
    if (std.mem.eql(u8, field.*, value)) return;
    const copy = try self.allocator.dupe(u8, value);
    if (field.*.len > 0) self.allocator.free(field.*);
    field.* = copy;
}

pub fn saveConfig(self: *App) void {
    persistConfig(self) catch |err| report(self, .save_failed, err);
}

fn persistConfig(self: *App) !void {
    self.config.settings.theme = switch (self.theme.request) {
        .system => .system,
        .light => .light,
        .dark => .dark,
    };
    // `self.config.properties.language` already holds the request (`.system` included);
    // only `self.lang` is resolved, so there is nothing to write back here.
    try self.config.setActiveRoot(self.allocator, self.dirs.root);
    self.config.settings.log_level = @fromBackingInt(@intCast(@min(self.log_level, 3)));
    try config_mod.save(self.allocator, self.config, self.config_path);
}

pub fn resetMemoryField(self: *App) !void {
    var buf: [32]u8 = undefined;
    const text = try std.mem.print(&buf, "{d}", .{self.config.jvm.mem});
    self.memory.set(text);
}

fn requiredJavaMajor(self: *App) ?u32 {
    const id = self.version.slice();
    if (id.len == 0) return null;

    if (self.java_req_loaded and id.len == self.java_req_id_len and
        std.mem.eql(u8, self.java_req_id[0..id.len], id))
    {
        return self.java_req_major;
    }

    const major = readRequiredJavaMajor(self, id);
    self.java_req_loaded = true;
    self.java_req_id_len = @min(id.len, self.java_req_id.len);
    @memcpy(self.java_req_id[0..self.java_req_id_len], id[0..self.java_req_id_len]);
    self.java_req_major = major;
    return major;
}

fn selectedVersion(app: *App, arena: std.mem.Allocator, id: []const u8) !mcl.version.Version {
    if (model.selected(app)) |inst| {
        if (inst.external_mode == .full and std.mem.eql(u8, inst.version_id, id)) {
            const store = app.store orelse return error.NoInstanceStore;
            const dirs = try paths.GameDirs.init(arena, try inst.minecraftDir(arena, store.root));
            return pipeline.readVersion(arena, &dirs, id);
        }
    }
    return pipeline.readVersion(arena, &app.dirs, id);
}

fn readRequiredJavaMajor(self: *App, id: []const u8) ?u32 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();

    const parsed = selectedVersion(self, arena_state.allocator(), id) catch |err| {
        self.logger.log(.warn, "java", "{s}: {s}", .{ id, @errorName(err) });
        return null;
    };
    return parsed.java_major;
}

pub fn preferredVersionId(self: *App) []const u8 {
    for (self.version_ids.items) |id| if (mcl.version_manifest.isVanillaRelease(id)) return id;
    return if (self.version_ids.items.len > 0) self.version_ids.items[0] else "";
}

fn reloadRuntimes(self: *App) !void {
    const gpa = self.allocator;
    var merged: std.ArrayListUnmanaged(java_mod.Runtime) = .empty;
    defer {
        for (merged.items) |runtime| gpa.free(runtime.path);
        merged.deinit(gpa);
    }
    const scanned = try java_mod.scanWithManaged(gpa, self.launcher_dir);
    defer java_mod.freeRuntimes(gpa, scanned);
    for (scanned) |runtime| _ = try appendUniqueRuntime(gpa, &merged, runtime);
    for (self.config.jvm.paths) |path| {
        const detected = try java_mod.fromPath(gpa, path);
        defer detected.deinit(gpa);
        if (detected.major == 0) continue;
        _ = try appendUniqueRuntime(gpa, &merged, .{ .path = detected.path, .major = detected.major });
    }
    std.mem.sort(java_mod.Runtime, merged.items, {}, newerRuntime);
    const owned = try merged.toOwnedSlice(gpa);
    if (self.runtimes.len > 0) java_mod.freeRuntimes(gpa, self.runtimes);
    self.runtimes = owned;
    self.runtimes_loaded = true;
    try rememberRuntimes(self, self.runtimes);
    self.logger.log(.info, "java", "检测到 {d} 个 Java 运行时", .{self.runtimes.len});
}

/// Keep previously discovered runtimes, including MFT results, in the next session.
fn rememberRuntimes(self: *App, runtimes: []const java_mod.Runtime) !void {
    const gpa = self.allocator;
    const paths_list = try gpa.alloc([]const u8, runtimes.len);
    errdefer gpa.free(paths_list);
    var copied: usize = 0;
    errdefer for (paths_list[0..copied]) |path| gpa.free(path);
    for (runtimes, paths_list) |runtime, *path| {
        path.* = try gpa.dupe(u8, runtime.path);
        copied += 1;
    }
    for (self.config.jvm.paths) |existing| gpa.free(existing);
    if (self.config.jvm.paths.len > 0) gpa.free(self.config.jvm.paths);
    self.config.jvm.paths = paths_list;
}

/// Remembers the user's pick and refreshes the summary line.
pub fn selectRuntime(self: *App, index: usize) void {
    if (index >= self.runtimes.len) return;
    const runtime = self.runtimes[index];
    setConfigString(self, &self.config.jvm.selected, runtime.path) catch |err| return report(self, .save_failed, err);
    self.config.jvm.auto = false;
    saveConfig(self);
    applyRuntime(self, runtime) catch |err| report(self, .java_unavailable, err);
}

/// Refresh the summary shared by the Java picker and inherited instances.
fn applyRuntime(self: *App, runtime: java_mod.Runtime) !void {
    // Version first: the path is what gets elided, so the important part must
    // survive truncation.
    const required = self.java_req_major orelse 0;
    var java_buf: [192]u8 = undefined;
    const line = if (required > 0 and !java_mod.isCompatible(runtime.major, required))
        l10n.javaBehind(&java_buf, self.lang, runtime.major, self.version.slice(), required, runtime.path)
    else
        l10n.javaLine(&java_buf, runtime.major, runtime.path);
    if (self.java_major == runtime.major and std.mem.eql(u8, self.java_line, line)) return;
    try setConfigString(self, &self.java_line, line);
    self.java_major = runtime.major;
    self.logger.log(.info, "java", "使用 Java {d}: {s}", .{ runtime.major, runtime.path });
}

/// Only refresh the list on demand. Switching instances reuses it, including MFT picks.
pub fn detectJava(self: *App) !void {
    const path = self.config.jvm.selected;
    if (path.len > 0) {
        const selected = try java_mod.fromPath(self.allocator, path);
        defer selected.deinit(self.allocator);
        if (selected.major != 0) return applyRuntime(self, .{ .path = path, .major = selected.major });
    } else if (self.config.jvm.auto) {
        if (!self.runtimes_loaded and self.version.slice().len > 0) try reloadRuntimes(self);
        if (java_mod.bestIndex(self.runtimes, self.java_req_major)) |index| {
            return applyRuntime(self, self.runtimes[index]);
        }
    }
    self.java_major = 0;
    try setConfigString(self, &self.java_line, l10n.text(self.lang, .java_unavailable));
}

pub fn ensureRuntimes(self: *App) void {
    if (!self.runtimes_loaded) refreshJava(self) catch |err| report(self, .java_unavailable, err);
}

pub fn refreshJava(self: *App) !void {
    try reloadRuntimes(self);
    try detectJava(self);
}

/// Resolve the exact clicked profile before handing the component to the worker.
pub fn startJavaDownload(self: *App, id: []const u8) !void {
    if (self.java_worker != null) return error.Busy;
    var scratch = std.heap.ArenaAllocator.init(self.allocator);
    defer scratch.deinit();
    const version = try selectedVersion(self, scratch.allocator(), id);
    const component = try self.allocator.dupe(u8, version.java_component orelse return error.UnknownRuntimeComponent);
    errdefer self.allocator.free(component);
    self.java_download = .{ .active = true, .component = component };
    errdefer self.java_download = .{};
    self.logger.log(.info, "java", "开始下载运行时 {s}", .{component});

    const thread = try std.Thread.spawn(.{}, javaWorkerMain, .{JavaWorkerArgs{
        .lang = self.lang,
        .app = self,
        .component = component,
    }});

    self.java_fraction = 0;
    self.java_worker = thread;
    self.dirty = true;
}

pub fn pollJavaDownload(self: *App) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_len: usize = 0;
    var ok = false;
    {
        self.java_download.mutex.lock();
        defer self.java_download.mutex.unlock();
        const job = &self.java_download;
        if (job.active) {
            const fraction = model.javaFraction(job) orelse 0;
            if (fraction != self.java_fraction) {
                self.java_fraction = fraction;
                self.dirty = true;
            }
            return;
        }
        if (!job.finished or job.consumed) return;
        self.java_download.consumed = true;

        ok = self.java_download.ok;
        path_len = self.java_download.java_path_len;
        @memcpy(path_buf[0..path_len], self.java_download.java_path[0..path_len]);
    }

    if (self.java_worker) |thread| thread.join();
    self.java_worker = null;
    if (!ok) {
        notify(self, .install_failed, .failure);
        self.dirty = true;
        return;
    }

    self.logger.log(.info, "java", "Java 运行时已安装: {s}", .{path_buf[0..path_len]});
    refreshJava(self) catch |err| return report(self, .java_unavailable, err);
    notify(self, .java_install_done, .success);
    saveConfig(self);
    self.dirty = true;
}

const JavaWorkerArgs = struct {
    lang: l10n.Lang,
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
        setMessageText(&self.java_download, l10n.text(args.lang, .install_failed));
        self.logger.log(.err, "java", "javaManifestFail: {s}", .{@errorName(err)});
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
        .should_cancel = javaDownloadCancelled,
        .ctx = &self.java_download,
    }) catch |err| {
        self.java_download.mutex.lock();
        defer self.java_download.mutex.unlock();
        self.java_download.active = false;
        self.java_download.finished = true;
        self.java_download.ok = false;
        setMessageText(&self.java_download, l10n.text(args.lang, .install_failed));
        if (err != error.Cancelled) self.logger.log(.err, "java", "javaDownloadFail: {s}", .{@errorName(err)});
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
    setMessageText(&self.java_download, l10n.text(args.lang, .java_install_done));
}

fn javaDownloadCancelled(ctx: *anyopaque) bool {
    const state: *const JavaDownload = @ptrCast(@alignCast(ctx));
    return state.cancel_requested.load(.acquire);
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
pub fn reloadVersions(self: *App) void {
    const ids = mcl.version_manifest.listInstalled(self.allocator, &self.dirs) catch |err| return report(self, .need_version, err);
    for (self.version_ids.items) |id| self.allocator.free(id);
    self.version_ids.deinit(self.allocator);
    self.version_ids = ids;
    self.java_req_loaded = false;

    self.dirty = true;
}

pub fn terminateGame(self: *App) void {
    self.progress.mutex.lock();
    defer self.progress.mutex.unlock();
    const pid = self.progress.game_pid;
    if (pid == 0 or pid != self.game_pid) return;

    // PROCESS_TERMINATE; no inherit.
    const handle = c.OpenProcess(0x0001, 0, pid);
    if (handle == null) {
        self.logger.log(.err, "launch", "无法结束游戏进程 {d}（已退出或权限不足）", .{pid});
        return notify(self, .stop_failed, .failure);
    }
    defer _ = c.CloseHandle(handle);

    if (c.TerminateProcess(handle, 1) == 0) {
        self.logger.log(.err, "launch", "结束游戏进程 {d} 失败", .{pid});
        return notify(self, .stop_failed, .failure);
    }
    self.stopped = true;
    self.logger.log(.warn, "launch", "已结束游戏进程 {d}", .{pid});
    self.dirty = true;
}

fn reportCrashFiles(self: *App) void {
    const game_dir = self.launch_game_dir orelse self.dirs.root;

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

fn setDetailText(self: *App, text: []const u8) void {
    const n = @min(text.len, self.detail_buf.len);
    @memcpy(self.detail_buf[0..n], text[0..n]);
    self.detail_len = n;
}

const WorkerArgs = struct {
    app: *App,
    username: []const u8,
    version_id: []const u8,
    /// Borrowed until the UI joins the worker and checks for crash reports.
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
    mirror_base: []const u8 = "",
    forward_log: bool = false,
    resolution: ?[2]u16 = null,
    /// Stop before spawning java: the "校验并修复" path runs the whole
    /// preparation (check, repair, assets, natives) and reports instead.
    verify: bool = false,

    fn deinit(self: WorkerArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.mirror_base);
        allocator.free(self.username);
        allocator.free(self.version_id);
        if (self.java_path) |path| allocator.free(path);
        if (self.jvm_args.len > 0) allocator.free(self.jvm_args);
    }
};

fn workerMain(args: WorkerArgs, launch_dirs: paths.GameDirs) void {
    var dirs = launch_dirs;
    defer dirs.deinit();
    const self = args.app;
    defer args.deinit(self.allocator);

    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();

    const options = pipeline.Options{
        .launcher_dir = self.launcher_dir,
        .version_id = args.version_id,
        .username = args.username,
        .game_dir = args.game_dir,
        .java_path = args.java_path,
        .extra_jvm_args = args.jvm_args,
        .memory_mb = args.memory_mb,
        .check_assets = args.check_assets,
        .auto_complete = args.auto_complete,
        .concurrent_threads = args.concurrent_threads,
        .mirror = .{ .mirrors = if (args.mirror_base.len != 0) &.{args.mirror_base} else &.{} },
        .forward_log = args.forward_log,
        .resolution = args.resolution,
    };
    const failure: ?anyerror = task: {
        const arena = arena_state.allocator();
        if (args.verify) {
            _ = pipeline.verify(arena, self.allocator, &dirs, options, &self.progress) catch |err| break :task err;
            break :task null;
        }
        var outcome = pipeline.run(arena, self.allocator, &dirs, options, &self.progress) catch |err| break :task err;
        defer outcome.deinit(self.allocator);
        self.logger.log(.info, "launch", "Java: {s} ({d})", .{ outcome.java.path, outcome.java.major });
        break :task null;
    };
    if (failure) |err| self.logger.log(.err, "launch", "{s}: {s}", .{ args.version_id, @errorName(err) });
    self.progress.mutex.lock();
    defer self.progress.mutex.unlock();
    self.progress.finished = true;
    self.progress.ok = failure == null;
    if (failure) |err| {
        self.progress.stage = .failed;
        self.progress.publish(.{ .failed = .init(@errorName(err)) });
    }
}

/// Selection changes also rebind the editor, including the inherited memory value.
pub fn bindInstance(app: *App, index: usize) void {
    app.selected_instance = index;
    app.java_req_loaded = false;
    refreshInstanceFields(app);
    app.instance_java_major = null;
    defer {
        app.java_req_major = requiredJavaMajor(app);
        if (app.runtimes_loaded or app.java_line.len > 0) detectJava(app) catch |err| report(app, .java_unavailable, err);
        app.dirty = true;
    }
    const instance = model.selected(app) orelse {
        app.version.set(preferredVersionId(app));
        return;
    };
    if (instance.java_path.len != 0) {
        app.instance_java_major = for (app.runtimes) |rt| {
            if (std.ascii.eqlIgnoreCase(instance.java_path, rt.path)) break rt.major;
        } else java_mod.probeVersion(app.allocator, instance.java_path) orelse 0;
    }
    app.version.set(instance.version_id);
}

/// Refresh editable text without changing selection or probing Java.
pub fn refreshInstanceFields(app: *App) void {
    app.dirty = true;
    const instance = model.selected(app) orelse {
        app.instance_name.set("");
        app.instance_jvm.set("");
        app.instance_memory.set("");
        return;
    };
    app.instance_name.set(instance.name);
    app.instance_jvm.set(instance.jvm_args);
    var buf: [16]u8 = undefined;
    const memory = if (instance.memory_mb == 0) app.config.jvm.mem else instance.memory_mb;
    app.instance_memory.set(std.mem.print(&buf, "{d}", .{memory}) catch return);
}

pub fn reloadInstances(app: *App) !void {
    const store = app.store orelse return error.NoInstanceStore;
    const next = try store.list(app.allocator);
    mcl.instances.Store.freeList(app.allocator, app.instances);
    app.instances = next;
    const selected = for (next, 0..) |item, i| {
        if (std.mem.eql(u8, item.id, app.config.launcher.selected_instance)) break i;
    } else 0;
    bindInstance(app, selected);
}

pub fn selectInstance(app: *App, index: usize) !void {
    if (index >= app.instances.len) return error.InvalidSelection;
    const previous = app.config.launcher.selected_instance;
    const id = try app.allocator.dupe(u8, app.instances[index].id);
    app.config.launcher.selected_instance = id;
    errdefer {
        app.config.launcher.selected_instance = previous;
        app.allocator.free(id);
    }
    try persistConfig(app);
    if (previous.len > 0) app.allocator.free(previous);
    bindInstance(app, index);
}

pub fn createInstance(app: *App, name: []const u8, version: []const u8) !void {
    if (name.len == 0 or version.len == 0) return error.EmptyName;
    const store = app.store orelse return error.NoInstanceStore;
    var created = try store.create(app.allocator, name, version);
    defer created.deinit(app.allocator);
    try setConfigString(app, &app.config.launcher.selected_instance, created.id);
    try reloadInstances(app);
    saveConfig(app);
}

pub fn duplicateInstance(app: *App) !void {
    const store = app.store orelse return error.NoInstanceStore;
    const inst = model.selected(app) orelse return error.NoInstance;
    var buf: [384]u8 = undefined;
    var copy = try store.duplicate(app.allocator, inst.id, l10n.instanceCopy(&buf, app.lang, inst.name));
    defer copy.deinit(app.allocator);
    try setConfigString(app, &app.config.launcher.selected_instance, copy.id);
    try reloadInstances(app);
    saveConfig(app);
}

pub fn deleteInstance(app: *App) !void {
    if (app.running) return error.Busy;
    const store = app.store orelse return error.NoInstanceStore;
    const instance = model.selected(app) orelse return error.NoInstance;
    const id = try app.allocator.dupe(u8, instance.id);
    defer app.allocator.free(id);
    try store.remove(app.allocator, id);
    try reloadInstances(app);
    for (app.instances) |item| if (std.mem.eql(u8, item.id, id)) return error.InstanceNotRemoved;
    try setConfigString(app, &app.config.launcher.selected_instance, if (model.selected(app)) |inst| inst.id else "");
    saveConfig(app);
}

pub fn switchVersion(app: *App, index: usize) !void {
    if (index >= app.version_ids.items.len or app.running) return error.InvalidSelection;
    const instance = model.selected(app) orelse return error.NoInstance;
    const store = app.store orelse return error.NoInstanceStore;
    var candidate = instance.*;
    if (instance.external_mode == .full) {
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const dirs = try paths.GameDirs.init(arena, try instance.minecraftDir(arena, store.root));
        _ = try pipeline.readVersion(arena, &dirs, app.version_ids.items[index]);
    }
    candidate.version_id = try app.allocator.dupe(u8, app.version_ids.items[index]);
    errdefer app.allocator.free(candidate.version_id);
    try store.save(app.allocator, &candidate);
    app.allocator.free(instance.version_id);
    instance.version_id = candidate.version_id;
    bindInstance(app, app.selected_instance);
}

pub fn saveOption(app: *App, change: profiles.Change) !void {
    const inst = model.selected(app) orelse return error.NoInstance;
    const store = app.store orelse return error.NoInstanceStore;
    defer bindInstance(app, app.selected_instance);
    try profiles.saveOption(app.allocator, &store, inst, change);
}

pub fn resetOption(app: *App) void {
    const inst = model.selected(app) orelse return;
    saveOption(app, switch (app.option) {
        .name => .{ .name = inst.version_id },
        .java => .{ .java = "" },
        .memory => .{ .memory = 0 },
        .assets => .{ .assets = app.config.launch.check_resources },
        .jvm => .{ .jvm = "" },
        .resolution => .{ .resolution = null },
    }) catch |err| report(app, .save_failed, err);
}

pub fn broadcast(app: *App, option: model.Option) !void {
    if (app.running_install or app.modal.selected.len != app.instances.len) return error.Busy;
    const source = model.selected(app) orelse return error.NoInstance;
    const store = app.store orelse return error.NoInstanceStore;
    const value: profiles.Change = switch (option) {
        .name => .{ .name = source.name },
        .java => .{ .java = source.java_path },
        .memory => .{ .memory = source.memory_mb },
        .assets => .{ .assets = source.check_assets },
        .jvm => .{ .jvm = source.jvm_args },
        .resolution => .{ .resolution = source.resolution },
    };
    for (app.instances, app.modal.selected, 0..) |*inst, *picked, i| {
        if (!picked.* or i == app.selected_instance) continue;
        try profiles.saveOption(app.allocator, &store, inst, value);
        picked.* = false;
    }
}

pub fn copyOption(app: *App, option: model.Option) !void {
    const inst = model.selected(app) orelse return error.NoInstance;
    var buf: [128]u8 = undefined;
    const value = switch (option) {
        .memory => try std.mem.print(&buf, "{d}", .{if (inst.memory_mb == 0) app.config.jvm.mem else inst.memory_mb}),
        .java => if (inst.java_path.len > 0) inst.java_path else app.config.jvm.selected,
        .jvm => if (inst.jvm_args.len > 0) inst.jvm_args else app.config.jvm.custom_args,
        .assets => if (inst.check_assets) @as([]const u8, "true") else "false",
        .resolution, .name => model.optionValue(app, inst, option, &buf),
    };
    try clipboard.writeText(app.hwnd, app.allocator, value);
}

pub fn exportLogs(app: *App, destination: enum { clipboard, file }) !void {
    const ring = app.log_ring orelse return error.NoLog;
    var text = try std.ArrayList(u8).initCapacity(app.allocator, (LogRing.line_len + 2) * LogRing.max_lines);
    defer text.deinit(app.allocator);
    {
        ring.mutex.lock();
        defer ring.mutex.unlock();
        for (0..ring.count) |i| {
            text.appendSliceAssumeCapacity(model.logLine(ring, (ring.head + i) % LogRing.max_lines));
            text.appendSliceAssumeCapacity("\r\n");
        }
    }
    switch (destination) {
        .clipboard => try clipboard.writeText(app.hwnd, app.allocator, text.items),
        .file => {
            const io = mcl.io.get();
            const path = try app.allocator.print("{s}\\console-{d}.txt", .{ app.launcher_dir, std.Io.Clock.real.now(io).toMilliseconds() });
            defer app.allocator.free(path);
            const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, text.items);
        },
    }
}

pub fn exportDiagnostics(app: *App) !void {
    const out = try std.fs.path.join(app.allocator, &.{ app.launcher_dir, "diagnostics.txt" });
    defer app.allocator.free(out);
    const log = try std.fs.path.join(app.allocator, &.{ app.launcher_dir, "launcher.log" });
    defer app.allocator.free(log);
    try logging.exportDiagnostics(app.allocator, out, app.config_path, log);
}

pub fn openFolder(app: *App, folder: model.Folder) !void {
    if (folder == .data) {
        if (!system.openPath(app.launcher_dir)) return error.OpenFailed;
        return;
    }
    const store = app.store orelse return error.NoInstanceStore;
    const inst = model.selected(app) orelse return error.NoInstance;
    const root = try inst.minecraftDir(app.allocator, store.root);
    defer app.allocator.free(root);
    const path = switch (folder) {
        .instance => root,
        .mods, .saves => try std.fs.path.join(app.allocator, &.{ root, @tagName(folder) }),
        .data => unreachable,
    };
    defer if (folder != .instance) app.allocator.free(path);
    if (folder != .instance) try mcl.io_fs.cwd().makePath(path);
    if (!system.openPath(path)) return error.OpenFailed;
}

pub fn commitField(app: *App, focus: model.Focus) void {
    const field = model.field(app, focus) orelse return;
    if (app.focus == focus and std.mem.eql(u8, field.slice(), app.before_edit.slice())) return;
    const value = std.mem.trim(u8, field.slice(), " \t");
    switch (focus) {
        .none, .dialog_name => return,
        .parallel_downloads => {
            var buf: [12]u8 = undefined;
            const count = std.fmt.parseInt(u32, value, 10) catch app.config.settings.downloading_concurrent_threads;
            app.config.settings.downloading_concurrent_threads = @min(count, config_mod.max_concurrent_threads);
            field.set(std.mem.print(&buf, "{d}", .{app.config.settings.downloading_concurrent_threads}) catch unreachable);
        },
        .mirror_base => {
            if (!config_mod.validMirror(value)) {
                field.set(app.config.settings.mirror_base);
                return notify(app, .mirror_error, .warning);
            }
            setConfigString(app, &app.config.settings.mirror_base, value) catch |err| return report(app, .save_failed, err);
            field.set(app.config.settings.mirror_base);
        },
        .game_root => {
            if (std.mem.eql(u8, value, app.dirs.root)) return;
            if (app.running or value.len == 0) {
                field.set(app.dirs.root);
                return notify(app, if (app.running) .processing else .open_failed, .warning);
            }
            const dirs = paths.GameDirs.init(app.allocator, value) catch |err| return report(app, .open_failed, err);
            app.dirs.deinit();
            app.dirs = dirs;
            reloadVersions(app);
            bindInstance(app, app.selected_instance);
        },
        .memory => {
            if (field.toInt()) |mb| app.config.jvm.mem = @intCast(std.math.clamp(mb, config_mod.min_memory_mb, config_mod.max_memory_mb));
            resetMemoryField(app) catch |err| return report(app, .save_failed, err);
            bindInstance(app, app.selected_instance);
        },
        .jvm_args => setConfigString(app, &app.config.jvm.custom_args, value) catch |err| return report(app, .save_failed, err),
        .instance_name, .instance_jvm, .instance_memory => {
            const instance = model.selected(app) orelse return;
            const change: profiles.Change = switch (focus) {
                .instance_name => if (value.len == 0 or std.mem.eql(u8, value, instance.name) or (instance.name.len > TextField.capacity and std.mem.startsWith(u8, instance.name, value) and app.focus != .instance_name)) return field.set(instance.name) else .{ .name = value },
                .instance_jvm => if (std.mem.eql(u8, value, instance.jvm_args)) return else .{ .jvm = value },
                .instance_memory => blk: {
                    const mb = std.math.clamp(field.toInt() orelse return bindInstance(app, app.selected_instance), 512, 65536);
                    if (mb == (if (instance.memory_mb == 0) app.config.jvm.mem else instance.memory_mb)) return bindInstance(app, app.selected_instance);
                    break :blk .{ .memory = mb };
                },
                else => unreachable, // Only instance text fields enter this branch.
            };
            return saveOption(app, change) catch |err| report(app, .save_failed, err);
        },
    }
    saveConfig(app);
}
pub const Request = union(enum) { play, verify, local_play: usize, local_verify: usize };

/// A local core action always names its own row, never the selected instance's version.
pub fn startLaunch(app: *App, request: Request) !void {
    if (app.running) return error.Busy;
    const gpa = app.allocator;
    const instance = switch (request) {
        .play, .verify => model.selected(app) orelse return error.NoInstance,
        .local_play, .local_verify => null,
    };
    const id = switch (request) {
        .play, .verify => (instance orelse return error.NoInstance).version_id,
        .local_play, .local_verify => |i| if (i < app.version_ids.items.len) app.version_ids.items[i] else return error.NoVersion,
    };
    const verify = request == .verify or request == .local_verify;
    const username = app.config.auth.selected_offline_username;
    if (!verify and username.len == 0) return error.NoAccount;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const full = if (instance) |inst| inst.external_mode == .full else false;
    const game_dir = if (instance) |inst| blk: {
        if (inst.external_path == null) break :blk null;
        const store = app.store orelse return error.NoInstanceStore;
        break :blk inst.minecraftDir(scratch.allocator(), store.root) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.InvalidExternalPath => return error.MissingExternalFolder,
            else => return err,
        };
    } else null;
    const root = if (full) game_dir orelse return error.InvalidExternalPath else app.dirs.root;
    var dirs = try paths.GameDirs.init(gpa, root);
    errdefer dirs.deinit();
    const version = try pipeline.readVersion(scratch.allocator(), &dirs, id);
    if (full and (verify or app.config.launch.auto_completion) and !try external.confirmRepair(app, root)) {
        dirs.deinit();
        return;
    }
    var args = WorkerArgs{
        .app = app,
        .username = try gpa.dupe(u8, if (username.len == 0) config_mod.Config.default_username else username),
        .version_id = "",
        .check_assets = verify or if (instance) |inst| inst.check_assets else app.config.launch.check_resources,
        .auto_complete = app.config.launch.auto_completion,
        .concurrent_threads = app.config.settings.downloading_concurrent_threads,
        .verify = verify,
        .memory_mb = app.config.jvm.mem,
    };
    errdefer args.deinit(gpa);
    errdefer if (args.game_dir) |dir| gpa.free(dir);
    args.mirror_base = try gpa.dupe(u8, app.config.settings.mirror_base);
    args.forward_log = app.config.settings.forward_log;
    if (args.forward_log and !verify) ensureLogRing(app);
    args.version_id = try gpa.dupe(u8, id);
    var extra = app.config.jvm.custom_args;
    var java = app.config.jvm.selected;
    if (instance) |inst| {
        const store = app.store orelse return error.NoInstanceStore;
        args.game_dir = if (game_dir) |path| try gpa.dupe(u8, path) else try inst.minecraftDir(gpa, store.root);
        args.resolution = inst.resolution;
        if (inst.memory_mb > 0) args.memory_mb = inst.memory_mb;
        if (inst.java_path.len > 0) java = inst.java_path;
        if (inst.jvm_args.len > 0) extra = inst.jvm_args;
    }
    var major: u32 = 0;
    if (!verify) {
        if (extra.len > 0) args.jvm_args = try gpa.dupe(u8, extra);
        if (java.len == 0) {
            if (!app.config.jvm.auto) return error.NoJava;
            if (!app.runtimes_loaded) try refreshJava(app);
            const index = java_mod.bestIndex(app.runtimes, version.java_major) orelse return error.NoCompatibleJava;
            java = app.runtimes[index].path;
            major = app.runtimes[index].major;
        } else {
            major = java_mod.probeVersion(gpa, java) orelse return error.NoJava;
            if (!java_mod.isCompatible(major, version.java_major)) return error.NoJava;
        }
        args.java_path = try gpa.dupe(u8, java);
    }
    resetProgress(app);
    app.verifying = verify;
    app.launch_name.set(if (instance) |inst| inst.name else id);
    app.launch_version.set(id);
    app.launch_memory = args.memory_mb orelse app.config.jvm.mem;
    app.launch_java_major = major;
    app.worker = try std.Thread.spawn(.{}, workerMain, .{ args, dirs });
    app.launch_game_dir = args.game_dir;
    app.running = true;
    if (!verify and args.resolution != null and !pipeline.supportsResolution(version.main_class)) notify(app, .legacy_size, .info);
    app.logger.log(.info, "launch", "{s} {s}", .{ @tagName(request), id });
}

fn resetProgress(app: *App) void {
    app.progress.mutex.lock();
    app.progress.reset();
    app.progress.mutex.unlock();
    app.last_stage = .idle;
    app.last_event_serial = 0;
    app.launch_progress.set(std.math.nan(f32));
    app.batch_total = 0;
    app.detail_len = 0;
    app.game_pid = 0;
    app.stopped = false;
    app.stage = .{};
    app.notice = null;
    app.dirty = true;
}

pub fn fetchVersions(app: *App) void {
    if (app.running_install or catalog.busy(&app.catalog)) return;
    app.manifest_requested = true;
    catalog.refresh(&app.catalog, app.allocator) catch |err| {
        app.latest_requested = false;
        report(app, .catalog_error, err);
    };
    app.dirty = true;
}

/// The only owner of the entry strings is the catalog. No refresh/collection is
/// allowed while this worker is using the borrowed entry. Shutdown joins it first.
pub fn install(app: *App, entry: mcl.version_manifest.Entry, name: []const u8) !void {
    if (app.running or catalog.busy(&app.catalog)) return error.Busy;
    if (entry.id.len > TextField.capacity or name.len == 0) return error.InvalidSelection;
    resetProgress(app);
    app.installing = .{ .name = TextField.init(name), .id = TextField.init(entry.id) };
    errdefer app.installing = null;
    app.launch_name.set(name);
    app.launch_version.set(entry.id);
    app.launch_memory = app.config.jvm.mem;
    app.launch_java_major = app.java_major;
    app.verifying = false;
    app.worker = try std.Thread.spawn(.{}, installWorker, .{ app, entry });
    app.running = true;
    app.running_install = true;
}

fn installWorker(app: *App, entry: mcl.version_manifest.Entry) void {
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const outcome = mcl.installer.install(scratch.allocator(), app.allocator, &app.dirs, entry.url, entry.sha1, &app.progress);
    const ok = if (outcome) |value| std.mem.eql(u8, value.version_id, entry.id) else |err| blk: {
        app.logger.log(.err, "versions", "{s}: {s}", .{ entry.id, @errorName(err) });
        break :blk false;
    };
    app.progress.mutex.lock();
    defer app.progress.mutex.unlock();
    app.progress.ok = ok and !app.progress.isCancelled();
    app.progress.stage = if (app.progress.ok) .done else .failed;
    app.progress.finished = true;
}

pub fn collectWorker(app: *App) void {
    if (!app.running) return;
    app.progress.mutex.lock();
    const stage = app.progress.stage;
    const finished = app.progress.finished;
    const ok = app.progress.ok;
    const done = app.progress.done;
    const total = app.progress.total;
    const event = app.progress.event;
    const serial = app.progress.event_serial;
    const pid = app.progress.game_pid;
    const exit_code = app.progress.exit_code;
    app.progress.mutex.unlock();
    const fraction = if (total > 0) @min(1, @as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total))) else std.math.nan(f32);
    const prior = app.launch_progress.to;
    const changed = !(std.math.isNan(fraction) and std.math.isNan(prior)) and fraction != prior;
    const batch_changed = stage != app.last_stage or total != app.batch_total;
    if (!finished and !batch_changed and serial == app.last_event_serial and !changed and pid == app.game_pid) return;
    app.game_pid = pid;
    app.batch_total = total;
    // A new batch has an unrelated denominator. Never animate backwards from its predecessor.
    if (batch_changed or !std.math.isFinite(fraction) or fraction < prior or finished) {
        app.launch_progress.set(fraction);
    } else if (changed) {
        model.transition(app, &app.launch_progress, nowMs(), fraction, ui.anim.fast_ms);
    }
    app.dirty = true;
    if (stage != app.last_stage and stage != .idle) {
        app.last_stage = stage;
        app.logger.log(.info, "stage", "{s}", .{l10n.stageText(app.lang, stage)});
    }
    if (serial != app.last_event_serial) {
        app.last_event_serial = serial;
        if (event) |value| {
            var buf: [256]u8 = undefined;
            if (value != .failed and !(app.running_install and value == .reading_version)) setDetailText(app, l10n.eventText(&buf, app.lang, &value));
        }
    } else if (total > 0 and !finished and (stage == .assets or stage == .downloading)) {
        var buf: [128]u8 = undefined;
        const mb = 1024.0 * 1024.0;
        setDetailText(app, l10n.bytesProgress(&buf, app.lang, @as(f64, @floatFromInt(done)) / mb, @as(f64, @floatFromInt(total)) / mb, @intFromFloat(fraction * 100)));
    }
    if (!finished) return;
    if (app.worker) |thread| thread.join();
    app.worker = null;
    app.running = false;
    app.game_pid = 0;
    defer if (app.launch_game_dir) |dir| {
        app.allocator.free(dir);
        app.launch_game_dir = null;
    };
    if (app.stopped) return;
    if (!ok and app.progress.isCancelled()) {
        app.running_install = false;
        app.installing = null;
        return notify(app, .cancelled, .info);
    }
    if (app.installing) |*pending| {
        defer app.installing = null;
        app.running_install = false;
        if (!ok) return notify(app, .install_failed, .warning);
        reloadVersions(app);
        createInstance(app, pending.name.slice(), pending.id.slice()) catch |err| return report(app, .save_failed, err);
        return notify(app, .installed, .success);
    }
    if (!ok) return notify(app, if (app.verifying) .verify_failed else .start_failed, .failure);
    if (app.verifying) return notify(app, .verify_done, .success);
    if (exit_code > 0) {
        app.logger.log(.warn, "launch", "游戏以退出码 {d} 结束", .{exit_code});
        reportCrashFiles(app);
        notify(app, .start_failed, .warning);
    }
}
