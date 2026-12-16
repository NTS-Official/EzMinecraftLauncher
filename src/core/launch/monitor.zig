//! The launch worker owns the pipes. A slow log sink may drop lines, never stall Java.
const std = @import("std");
const logging = @import("../base/logging.zig");
const win = std.os.windows;
const Child = std.process.Child;
const Io = std.Io;
const Line = struct { level: logging.Level, len: usize = 0, bytes: [1024]u8 = undefined };
const Queue = Io.Queue(Line);
pub const Completion = enum { exited, detached, failed };

extern "kernel32" fn WaitForSingleObject(win.HANDLE, u32) callconv(.winapi) u32;
extern "kernel32" fn PeekNamedPipe(win.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) i32;

pub fn exited(handle: win.HANDLE, wait_ms: u32) !bool {
    return switch (WaitForSingleObject(handle, wait_ms)) {
        0 => true,
        258 => false,
        else => error.ProcessWaitFailed,
    };
}

/// A single reader per pipe makes the peeked byte count safe to consume.
pub fn readAvailable(io: Io, file: Io.File, buffer: []u8) !usize {
    var available: u32 = 0;
    if (PeekNamedPipe(file.handle, null, 0, null, &available, null) == 0) {
        if (win.GetLastError() == .BROKEN_PIPE) return error.EndOfStream;
        return error.PipeUnavailable;
    }
    if (available == 0) return 0;
    return file.readStreaming(io, &.{buffer[0..@min(buffer.len, available)]});
}

fn writeLogs(io: Io, queue: *Queue, logger: *logging.Logger) void {
    var batch: [16]Line = undefined;
    while (queue.getUncancelable(io, &batch, 1)) |count| {
        for (batch[0..count]) |*line| logging.forwardGame(logger, line.level, line.bytes[0..line.len]);
    } else |_| return; // Queue closed after the last drain.
}

const Forwarder = struct {
    queue: ?*Queue,
    dropped: usize = 0,
};

fn flushLine(io: Io, sink: *Forwarder, line: *Line) void {
    defer line.len = 0;
    if (line.len == 0) return;
    const queue = sink.queue orelse return;
    if (line.len == line.bytes.len) {
        // Keep the last UTF-8 character whole when a long record hits the cap.
        var last = line.len - 1;
        while (last > 0 and line.bytes[last] & 0xc0 == 0x80) last -= 1;
        const width = std.unicode.utf8ByteSequenceLength(line.bytes[last]) catch 1;
        if (last + width > line.len) line.len = last;
    }
    const n = queue.putUncancelable(io, &.{line.*}, 0) catch return; // shutdown
    if (n == 0) sink.dropped += 1;
}

fn drain(io: Io, sink: *Forwarder, file: *?Io.File, line: *Line) usize {
    const stream = file.* orelse return 0;
    var buf: [16384]u8 = undefined;
    const n = readAvailable(io, stream, &buf) catch |err| {
        stream.close(io);
        file.* = null;
        if (err != error.EndOfStream) sink.dropped += 1;
        return 0;
    };
    if (sink.queue != null) for (buf[0..n]) |c| {
        if (c == '\n' or c == '\r') {
            flushLine(io, sink, line);
        } else if (line.len < line.bytes.len) {
            line.bytes[line.len] = c;
            line.len += 1;
        }
    };
    return n;
}

pub fn watch(io: Io, child: *Child, cancel: *const std.atomic.Value(bool), destination: ?*logging.Logger) Completion {
    const handle = child.id orelse return .failed;
    if (child.stdout == null and child.stderr == null) {
        while (!cancel.load(.acquire)) {
            if (exited(handle, 100) catch return .failed) return .exited;
        }
        return .detached;
    }
    var storage: [128]Line = undefined;
    var queue = Queue.init(&storage);
    const logger = destination;
    const writer: ?std.Thread = if (logger) |dest| std.Thread.spawn(.{}, writeLogs, .{ io, &queue, dest }) catch null else null;
    var sink = Forwarder{ .queue = if (writer != null) &queue else null };
    var out = Line{ .level = .info };
    var err = Line{ .level = .warn };
    defer {
        flushLine(io, &sink, &out);
        flushLine(io, &sink, &err);
        queue.close(io);
        if (writer) |thread| thread.join();
        if (logger) |dest| {
            if (writer == null) dest.log(.err, "game", "Log writer unavailable", .{});
            if (sink.dropped != 0) dest.log(.warn, "game", "Dropped {d} log records", .{sink.dropped});
        }
    }
    while (!cancel.load(.acquire)) {
        const bytes = drain(io, &sink, &child.stdout, &out) + drain(io, &sink, &child.stderr, &err);
        const delay: u32 = if (bytes != 0) 0 else 10;
        if (exited(handle, delay) catch return .failed) {
            // A descendant may have inherited the write end. Never wait for EOF.
            for (0..64) |_| {
                if (drain(io, &sink, &child.stdout, &out) + drain(io, &sink, &child.stderr, &err) == 0) break;
            }
            return .exited;
        }
    }
    return .detached;
}

pub fn detach(child: *Child) void {
    const handle = child.id orelse return;
    win.CloseHandle(handle);
    win.CloseHandle(child.thread_handle);
    if (child.stdout) |file| win.CloseHandle(file.handle);
    if (child.stderr) |file| win.CloseHandle(file.handle);
    child.id = null;
    child.stdout = null;
    child.stderr = null;
}

test "both pipes drain beyond capacity and exit without waiting for EOF" {
    if (@import("builtin").target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "cmd.exe", "/d", "/c", "for /L %i in (1,1,4096) do @(echo stdout%i & echo stderr%i 1>&2)" }, .stdout = .pipe, .stderr = .pipe, .create_no_window = true });
    defer child.kill(io);
    const cancel = std.atomic.Value(bool).init(false);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const dir = try @import("../base/io_fs.zig").Dir.fromRaw(tmp.dir).realpathAlloc(gpa, ".");
    defer gpa.free(dir);
    var logger = try logging.Logger.init(gpa, dir, .warn);
    defer logger.deinit();
    try std.testing.expectEqual(Completion.exited, watch(io, &child, &cancel, &logger));
    const bytes = try tmp.dir.readFileAlloc(io, "launcher.log", gpa, .limited(2 * 1024 * 1024));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "[game] stdout") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "[game] stderr") != null);
    try std.testing.expectEqual(@as(u8, 0), (try child.wait(io)).exited);
}

test "shutdown joins the watcher and leaves its child running" {
    if (@import("builtin").target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "cmd.exe", "/d", "/c", "set /p done=" }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .create_no_window = true });
    defer child.kill(io);
    const input = child.stdin orelse return error.NoInput;
    child.stdin = null;
    defer input.close(io);
    const game = try @import("process_stats.zig").retain(child.id orelse return error.NoChild);
    defer win.CloseHandle(game);
    var cancel = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(context: Io, process: *Child, signal: *const std.atomic.Value(bool)) void {
            if (watch(context, process, signal, null) == .detached) detach(process);
        }
    }.run, .{ io, &child, &cancel });
    cancel.store(true, .release);
    worker.join();
    try std.testing.expect(child.id == null);
    try std.testing.expect(!try exited(game, 0));
    try input.writeStreamingAll(io, "done\r\n");
    try std.testing.expect(try exited(game, 5000));
}
