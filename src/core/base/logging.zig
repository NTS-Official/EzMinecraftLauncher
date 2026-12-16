//! Structured logging with file rotation, a live listener hook for the UI and
//! a diagnostics bundle for bug reports.
//!
//! Design notes:
//! * `Logger.log` is thread safe: the launcher worker thread and the UI thread
//!   both log, and a line is written under one mutex so it never interleaves.
//! * Listeners are notified *after* the mutex is released, so a listener may
//!   log again (or take its own lock) without deadlocking.
//! * Rotation happens both at startup (a previous session may have blown the
//!   budget) and after a write that crosses `max_bytes`.

const std = @import("std");
const builtin = @import("builtin");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");

pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
        };
    }

    pub fn parse(text: []const u8) ?Level {
        inline for (@typeInfo(Level).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(text, name)) return @field(Level, name);
        }
        return null;
    }
};

pub const Record = struct {
    level: Level,
    scope: []const u8,
    message: []const u8,
    timestamp_ms: i64,
};

pub const Listener = struct {
    ctx: *anyopaque,
    on_record: *const fn (ctx: *anyopaque, record: Record) void,
};

pub const max_listeners = 8;
pub const default_max_bytes: usize = 2 * 1024 * 1024;
pub const default_keep_files: usize = 5;
const line_capacity = 2048;

/// Game output is explicitly opted in and independent of the launcher severity threshold.
pub fn forwardGame(logger: *Logger, level: Level, message: []const u8) void {
    logger.emit(level, "game", message);
}

pub const Logger = struct {
    allocator: std.mem.Allocator,
    mutex: core_io.Mutex = .{},
    dir: []const u8,
    path: []const u8,
    file: ?io_fs.File = null,
    file_size: u64 = 0,
    min_level: Level = .info,
    /// Master switch for the launcher's own log. When off nothing reaches
    /// the file; listeners still receive records so the UI log page works.
    disabled: bool = false,
    max_bytes: usize = default_max_bytes,
    keep_files: usize = default_keep_files,
    listeners: std.ArrayListUnmanaged(Listener) = .empty,

    /// Create `dir` if needed, rotate oversized logs, then open the log file in
    /// append mode. A failure to open the file is not fatal: logging continues
    /// to the listeners and to stderr.
    pub fn init(allocator: std.mem.Allocator, dir: []const u8, min_level: Level) !Logger {
        const owned_dir = try allocator.dupe(u8, dir);
        errdefer allocator.free(owned_dir);

        try io_fs.cwd().makePath(owned_dir);

        const path = try std.fs.path.join(allocator, &.{ owned_dir, "launcher.log" });
        errdefer allocator.free(path);

        var logger = Logger{
            .allocator = allocator,
            .dir = owned_dir,
            .path = path,
            .min_level = min_level,
        };

        logger.rotateIfNeeded();
        logger.file = io_fs.cwd().openFile(path, .{ .mode = .read_write }) catch blk: {
            break :blk io_fs.cwd().createFile(path, .{ .truncate = false }) catch null;
        };
        const existing_stat = io_fs.cwd().statFile(path) catch null;
        logger.file_size = if (existing_stat) |stat| stat.size else 0;
        if (logger.file) |file| try file.seekTo(logger.file_size);

        return logger;
    }

    pub fn deinit(self: *Logger) void {
        if (self.file) |file| file.close();
        self.file = null;
        self.listeners.deinit(self.allocator);
        self.allocator.free(self.path);
        self.allocator.free(self.dir);
    }

    /// Register a listener; the same context is never added twice.
    pub fn addListener(self: *Logger, listener: Listener) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.listeners.items.len >= max_listeners) return error.TooManyListeners;
        for (self.listeners.items) |existing| {
            if (existing.ctx == listener.ctx) return;
        }
        try self.listeners.append(self.allocator, listener);
    }

    pub fn removeListener(self: *Logger, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.listeners.items.len) {
            if (self.listeners.items[i].ctx == ctx) {
                _ = self.listeners.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn setMinLevel(self: *Logger, level: Level) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.min_level = level;
    }

    pub fn log(
        self: *Logger,
        level: Level,
        scope: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        self.mutex.lock();
        const enabled = @backingInt(level) >= @backingInt(self.min_level);
        self.mutex.unlock();
        if (!enabled) return;

        var message_buf: [line_capacity]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buf, fmt, args) catch blk: {
            // Truncate rather than drop: a cut-off line still shows the cause.
            break :blk message_buf[0 .. line_capacity - 4];
        };

        self.emit(level, scope, message);
    }

    fn emit(self: *Logger, level: Level, scope: []const u8, message: []const u8) void {
        const now = std.Io.Clock.real.now(core_io.get()).toMilliseconds();
        var line_buf: [line_capacity + 128]u8 = undefined;
        const line = formatLine(&line_buf, now, level, scope, message);

        var local: [max_listeners]Listener = undefined;
        var local_len: usize = 0;

        self.mutex.lock();
        {
            if (self.file) |file| {
                if (!self.disabled) {
                    file.writeAll(line) catch |err| {
                        // Losing the file must never take the launcher down.
                        self.file = null;
                        file.close();
                        std.debug.print("logging: file write failed: {s}\n", .{@errorName(err)});
                    };
                    if (self.file != null) self.file_size += @intCast(line.len);
                }
            }

            if (self.max_bytes > 0 and self.file_size > self.max_bytes) self.rotateLocked();

            local_len = @min(self.listeners.items.len, max_listeners);
            @memcpy(local[0..local_len], self.listeners.items[0..local_len]);
        }
        self.mutex.unlock();

        const record = Record{
            .level = level,
            .scope = scope,
            .message = message,
            .timestamp_ms = now,
        };
        for (local[0..local_len]) |listener| {
            listener.on_record(listener.ctx, record);
        }
    }

    pub fn flush(self: *Logger) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.file) |file| file.sync() catch {};
    }

    /// Move `launcher.log` to `launcher.1.log`, shifting older files up.
    fn rotateLocked(self: *Logger) void {
        if (self.file) |file| {
            file.close();
            self.file = null;
        }

        var index = self.keep_files;
        while (index > 1) : (index -= 1) {
            const from = self.pathFor(index - 1);
            defer self.allocator.free(from);
            const to = self.pathFor(index);
            defer self.allocator.free(to);
            io_fs.cwd().rename(from, to) catch |err| {
                if (err != error.FileNotFound) std.debug.print("logging: rotate {s} -> {s} failed: {s}\n", .{ from, to, @errorName(err) });
            };
        }

        const first = self.pathFor(1);
        defer self.allocator.free(first);
        io_fs.cwd().rename(self.path, first) catch |err| {
            std.debug.print("logging: rotate {s} -> {s} failed: {s}\n", .{ self.path, first, @errorName(err) });
        };

        self.file = io_fs.cwd().createFile(self.path, .{ .truncate = true }) catch null;
        self.file_size = 0;
    }

    fn rotateIfNeeded(self: *Logger) void {
        const stat = io_fs.cwd().statFile(self.path) catch return;
        self.file_size = stat.size;
        if (self.max_bytes == 0 or self.file_size <= self.max_bytes) return;
        self.rotateLocked();
    }

    fn pathFor(self: *Logger, index: usize) []u8 {
        const stem = if (std.mem.endsWith(u8, self.path, ".log"))
            self.path[0 .. self.path.len - ".log".len]
        else
            self.path;
        return std.fmt.allocPrint(self.allocator, "{s}.{d}.log", .{ stem, index }) catch
            self.allocator.dupe(u8, self.path) catch unreachable;
    }
};

/// `YYYY-MM-DD HH:MM:SS.mmm LEVEL [scope] message\n`
fn formatLine(
    buf: []u8,
    timestamp_ms: i64,
    level: Level,
    scope: []const u8,
    message: []const u8,
) []const u8 {
    var stamp_buf: [32]u8 = undefined;
    const stamp = formatTimestamp(&stamp_buf, timestamp_ms);

    const scope_text = if (scope.len == 0) "app" else scope;
    return std.fmt.bufPrint(buf, "{s} {s:<5} [{s}] {s}\n", .{
        stamp,
        level.label(),
        scope_text,
        message,
    }) catch blk: {
        break :blk buf[0..@min(message.len, buf.len - 1)];
    };
}

/// UTC timestamp with millisecond precision. Tests pin epoch 0.
pub fn formatTimestamp(buf: []u8, timestamp_ms: i64) []const u8 {
    const clamped: i64 = @max(timestamp_ms, 0);
    const secs: u64 = @intCast(@divFloor(clamped, 1000));
    const millis: u64 = @intCast(@mod(clamped, 1000));

    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const day_seconds = epoch_seconds.getDaySeconds();
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{
        year_day.year,
        @backingInt(month_day.month),
        @as(u16, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        millis,
    }) catch "";
}

// ------------------------------------------------------------ std.log bridge

/// Set by `main` so `std.log.*` calls (ours and the stdlib's) land in the file.
pub var global: ?*Logger = null;

pub fn stdLogFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime fmt: []const u8,
    args: anytype,
) void {
    const mapped: Level = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };
    if (global) |logger| {
        logger.log(mapped, @tagName(scope), fmt, args);
        return;
    }
    std.debug.lockStdErr();
    defer std.debug.unlockStdErr();
    std.debug.print("[{s}] " ++ fmt ++ "\n", .{@tagName(scope)} ++ args);
}

// ---------------------------------------------------------- diagnostics bundle

/// Write a plain-text support bundle: environment, config file and the tail of
/// the current log. Deliberately no network and no secrets: the config file
/// holds no tokens (offline mode only).
pub fn exportDiagnostics(
    allocator: std.mem.Allocator,
    out_path: []const u8,
    config_path: []const u8,
    log_path: []const u8,
) !void {
    const file = try io_fs.cwd().createFile(out_path, .{ .truncate = true });
    defer file.close();

    var writer_buffer: [1024]u8 = undefined;
    var file_writer = file.writer(&writer_buffer);
    const writer = &file_writer.interface;

    try writer.print("EzMinecraftLauncher diagnostics\n", .{});
    try writer.print("generated: {d}\n", .{std.Io.Clock.real.now(core_io.get()).toMilliseconds()});
    try writer.print("os: {s}\n", .{@tagName(builtin.os.tag)});
    if (builtin.os.tag == .windows) {
        try writer.print("windows version range: 0x{x}..0x{x}\n", .{
            @backingInt(builtin.os.version_range.windows.min),
            @backingInt(builtin.os.version_range.windows.max),
        });
    }
    try writer.print("arch: {s}\n", .{@tagName(builtin.cpu.arch)});
    try writer.print("zig: {s}\n", .{builtin.zig_version_string});
    try writer.print("builtin mode: {s}\n\n", .{@tagName(builtin.mode)});

    try writer.print("== config ({s}) ==\n", .{config_path});
    if (io_fs.cwd().openFile(config_path, .{})) |config_file| {
        defer config_file.close();
        const data = try config_file.readToEndAlloc(allocator, 1024 * 1024);
        defer allocator.free(data);
        try writer.writeAll(data);
    } else |err| {
        try writer.print("(unreadable: {s})\n", .{@errorName(err)});
    }

    try writer.print("\n== log tail ({s}) ==\n", .{log_path});
    if (io_fs.cwd().openFile(log_path, .{})) |log_file| {
        defer log_file.close();
        const size = try log_file.getEndPos();
        const tail_len: u64 = @min(size, 128 * 1024);
        const data = try log_file.readRangeAlloc(allocator, size - tail_len, 128 * 1024);
        defer allocator.free(data);
        try writer.writeAll(data);
    } else |err| {
        try writer.print("(unreadable: {s})\n", .{@errorName(err)});
    }

    try file_writer.end();
}

// --------------------------------------------------------------------- tests

const testing = std.testing;

const Collector = struct {
    lines: usize = 0,
    last_level: Level = .debug,
    last_message: [256]u8 = undefined,
    last_len: usize = 0,
    saw_debug: bool = false,

    fn onRecord(ctx: *anyopaque, record: Record) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.lines += 1;
        self.last_level = record.level;
        if (record.level == .debug) self.saw_debug = true;
        const n = @min(record.message.len, self.last_message.len);
        @memcpy(self.last_message[0..n], record.message[0..n]);
        self.last_len = n;
    }
};

test "formatTimestamp pins the unix epoch" {
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01 00:00:00.000", formatTimestamp(&buf, 0));
    try testing.expectEqualStrings("1970-01-01 00:00:01.500", formatTimestamp(&buf, 1500));
    try testing.expectEqualStrings("2026-12-01 10:05:58.123", formatTimestamp(&buf, 1796119558123));
}

test "Level.parse accepts any casing and rejects junk" {
    try testing.expectEqual(Level.warn, Level.parse("WARN").?);
    try testing.expectEqual(Level.debug, Level.parse("debug").?);
    try testing.expectEqual(Level.err, Level.parse("err").?);
    try testing.expect(Level.parse("verbose") == null);
}

test "logger writes lines, filters by level and notifies listeners" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir);

    var logger = try Logger.init(a, dir, .info);
    defer logger.deinit();

    var collector = Collector{};
    try logger.addListener(.{ .ctx = &collector, .on_record = Collector.onRecord });

    logger.log(.debug, "test", "invisible {d}", .{1});
    logger.log(.info, "test", "visible {d}", .{2});
    logger.flush();

    try testing.expectEqual(@as(usize, 1), collector.lines);
    try testing.expect(!collector.saw_debug);
    try testing.expectEqualStrings("visible 2", collector.last_message[0..collector.last_len]);

    const data = try io_fs.cwd().readFileAlloc(a, logger.path, 8192);
    defer a.free(data);
    try testing.expect(std.mem.indexOf(u8, data, "INFO  [test] visible 2") != null);
    try testing.expect(std.mem.indexOf(u8, data, "invisible 1") == null);
}

test "game forwarding reaches listeners even at the release WARN threshold with disk logging off" {
    var logger: Logger = .{ .allocator = testing.allocator, .dir = "", .path = "", .min_level = .warn, .disabled = true };
    defer logger.deinit();
    var collector = Collector{};
    try logger.addListener(.{ .ctx = &collector, .on_record = Collector.onRecord });
    logger.log(.info, "ui", "filtered", .{});
    forwardGame(&logger, .info, "stdout");
    try testing.expectEqual(1, collector.lines);
    try testing.expectEqualStrings("stdout", collector.last_message[0..collector.last_len]);
}

test "rotation keeps the previous file as launcher.1.log" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir);

    var logger = try Logger.init(a, dir, .info);
    defer logger.deinit();
    logger.max_bytes = 200;
    logger.keep_files = 3;

    var i: usize = 0;
    while (i < 40) : (i += 1) logger.log(.info, "rot", "line {d} padding padding", .{i});
    logger.flush();
    const first = logger.pathFor(1);
    defer a.free(first);
    const stat = try io_fs.cwd().statFile(first);
    try testing.expect(stat.size > 0);
}

test "diagnostics bundle contains config and log tail" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir);

    const config_path = try std.fs.path.join(a, &.{ dir, "launcher.toml" });
    defer a.free(config_path);
    try io_fs.cwd().writeFile(.{ .sub_path = config_path, .data = "[auth]\nselected_offline_username = \"Diag\"" });

    var logger = try Logger.init(a, dir, .info);
    defer logger.deinit();
    logger.log(.warn, "diag", "diagnostic marker", .{});
    logger.flush();

    const out_path = try std.fs.path.join(a, &.{ dir, "diag.txt" });
    defer a.free(out_path);
    try exportDiagnostics(a, out_path, config_path, logger.path);

    const data = try io_fs.cwd().readFileAlloc(a, out_path, 256 * 1024);
    defer a.free(data);
    try testing.expect(std.mem.indexOf(u8, data, "\"Diag\"") != null);
    try testing.expect(std.mem.indexOf(u8, data, "diagnostic marker") != null);
}
