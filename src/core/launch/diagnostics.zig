//! One request at a time. The UI owns Task; only the joined worker writes pending.
const std = @import("std");
const Io = std.Io;
const win = std.os.windows;
const stats = @import("process_stats.zig");
const monitor = @import("monitor.zig");
const Progress = @import("pipeline.zig").Progress;
const core_io = @import("../base/io.zig");
const path = Io.Dir.path;
const logging = @import("../base/logging.zig");

pub const Kind = enum { threads, heap, resources };
pub const Status = union(enum) {
    idle,
    working,
    confirm: struct { available: u64, required: u64 },
    saved: [96]u8,
    stopped,
    no_tool,
    unsupported,
    space,
    failed,
};
pub const Task = struct {
    worker: ?std.Thread = null,
    status: Status = .idle,
    serial: u64 = 0,
    pending: Status = .idle,
    finished: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
};
const Request = struct {
    handle: win.HANDLE,
    pid: u32,
    root: []const u8,
    action: enum { threads, check_heap, dump_heap, resources },
    cancel: *const std.atomic.Value(bool),
};

/// The launcher directory stays valid until shutdown joins the worker.
pub fn start(task: *Task, progress: *Progress, root: []const u8, kind: Kind) !void {
    if (task.worker != null) return error.Busy;
    progress.mutex.lock();
    defer progress.mutex.unlock();
    const handle = try stats.retain(progress.game_handle orelse return error.GameUnavailable);
    errdefer win.CloseHandle(handle);
    const req = Request{
        .handle = handle,
        .pid = progress.game_pid,
        .root = root,
        .action = switch (kind) {
            .threads => .threads,
            .resources => .resources,
            .heap => if (task.status == .confirm and task.serial == progress.game_serial) .dump_heap else .check_heap,
        },
        .cancel = &task.cancel,
    };
    task.serial = progress.game_serial;
    task.finished.store(false, .release);
    task.cancel.store(false, .release);
    task.worker = try std.Thread.spawn(.{}, exportWorker, .{ task, req });
    task.status = .working;
}

pub fn collect(task: *Task) bool {
    const worker = task.worker orelse return false;
    if (!task.finished.load(.acquire)) return false;
    worker.join();
    task.worker = null;
    task.status = task.pending;
    return true;
}

pub fn shutdown(task: *Task) void {
    const worker = task.worker orelse return;
    task.cancel.store(true, .release);
    worker.join();
    task.worker = null;
}

fn exportWorker(task: *Task, req: Request) void {
    defer task.finished.store(true, .release);
    defer win.CloseHandle(req.handle);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    task.pending = exportReport(arena.allocator(), core_io.get(), req) catch |err| blk: {
        if (logging.global) |logger| logger.log(.err, "diagnostics", "{t} pid={d}: {s}", .{ req.action, req.pid, @errorName(err) });
        break :blk switch (err) {
            error.GameUnavailable, error.Canceled => .stopped,
            error.NoJcmd => .no_tool,
            error.UnsupportedCommand => .unsupported,
            error.UnknownFreeSpace, error.InsufficientSpace, error.UnknownHeapLimit => .space,
            else => .failed,
        };
    };
}

fn checkGame(req: Request) !void {
    if (req.cancel.load(.acquire)) return error.Canceled;
    if (req.pid == 0 or try monitor.exited(req.handle, 0)) return error.GameUnavailable;
}

fn findJcmd(arena: std.mem.Allocator, io: Io, handle: win.HANDLE) ![]const u8 {
    const bin = path.dirname(try stats.javaPath(arena, handle)) orelse return error.NoJcmd;
    const local = try path.join(arena, &.{ bin, "jcmd.exe" });
    Io.Dir.cwd().access(io, local, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        // JDK 8 often starts its bundled jre/bin/javaw.exe.
        const home = path.dirname(bin) orelse return error.NoJcmd;
        if (!std.ascii.eqlIgnoreCase(path.basename(home), "jre")) return error.NoJcmd;
        const jdk = path.dirname(home) orelse return error.NoJcmd;
        const parent = try path.join(arena, &.{ jdk, "bin", "jcmd.exe" });
        Io.Dir.cwd().access(io, parent, .{}) catch return error.NoJcmd;
        return parent;
    };
    return local;
}

const Tool = struct { req: Request, exe: []const u8, pid: []const u8 };
fn runJcmd(arena: std.mem.Allocator, io: Io, tool: Tool, command: []const u8) ![]const u8 {
    try checkGame(tool.req);
    var child = try std.process.spawn(io, .{ .argv = &.{ tool.exe, tool.pid, command }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore, .create_no_window = true });
    defer child.kill(io); // Only the diagnostic helper, never the game.
    const handle = child.id orelse return error.ToolFailed;
    const stdout = child.stdout orelse return error.ToolFailed;
    const timeout: i64 = if (std.mem.startsWith(u8, command, "GC.heap_dump")) 300000 else 30000;
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + timeout;
    var output: std.ArrayList(u8) = .empty;
    var buffer: [16384]u8 = undefined;
    var complete = false;
    while (true) {
        try checkGame(tool.req);
        if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.ToolTimeout;
        const n = monitor.readAvailable(io, stdout, &buffer) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (n == 0 and complete) break;
        if (output.items.len + n > 32 * 1024 * 1024) return error.ReportTooLarge;
        try output.appendSlice(arena, buffer[0..n]);
        complete = try monitor.exited(handle, if (n == 0) 20 else 0);
    }
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0 or output.items.len == 0) return error.ToolFailed;
    return output.items;
}

fn supports(help: []const u8, command: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, help, "\r\n");
    while (lines.next()) |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), command)) return true;
    return false;
}

fn heapSpace(flags: []const u8, available: u64) !Status {
    const key = "-XX:MaxHeapSize=";
    var fields = std.mem.tokenizeAny(u8, flags, " \r\n\t");
    while (fields.next()) |field| {
        if (!std.mem.startsWith(u8, field, key)) continue;
        const limit = std.fmt.parseInt(u64, field[key.len..], 10) catch return error.UnknownHeapLimit;
        if (limit == 0) return error.UnknownHeapLimit;
        const required = limit +| @max(limit / 4, 256 * 1024 * 1024);
        if (available < required) return error.InsufficientSpace;
        return .{ .confirm = .{ .available = available, .required = required } };
    }
    return error.UnknownHeapLimit;
}

fn exportReport(arena: std.mem.Allocator, io: Io, req: Request) !Status {
    try checkGame(req);
    const cwd = Io.Dir.cwd();
    const dir = try path.join(arena, &.{ req.root, "diagnostics" });
    try cwd.createDirPath(io, dir);
    const absolute = try cwd.realPathFileAlloc(io, dir, arena);
    const heap = req.action == .check_heap or req.action == .dump_heap;
    var name: [96]u8 = @splat(0);
    const filename = try std.mem.print(&name, "{s}-{d}-{d}.{s}", .{ if (heap) "heap" else @tagName(req.action), req.pid, Io.Clock.real.now(io).toMilliseconds(), if (heap) "hprof" else "txt" });
    const dest = try path.join(arena, &.{ absolute, filename });
    const content = if (req.action == .resources) try stats.report(arena, req.handle, req.pid) else blk: {
        const tool = Tool{ .req = req, .exe = try findJcmd(arena, io, req.handle), .pid = try arena.print("{d}", .{req.pid}) };
        const help = try runJcmd(arena, io, tool, "help");
        if (!supports(help, if (heap) "GC.heap_dump" else "Thread.print")) return error.UnsupportedCommand;
        if (!heap) {
            const threads = try runJcmd(arena, io, tool, "Thread.print");
            if (std.mem.find(u8, threads, "Full thread dump") == null) return error.ToolFailed;
            break :blk threads;
        }
        if (!supports(help, "VM.flags")) return error.UnsupportedCommand;
        const flags = try runJcmd(arena, io, tool, "VM.flags");
        const space = try heapSpace(flags, try stats.spaceAvailable(arena, absolute));
        if (req.action == .check_heap) return space;
        const message = try runJcmd(arena, io, tool, try arena.print("GC.heap_dump \"{s}\"", .{dest}));
        if (std.mem.find(u8, message, "Heap dump file created") == null or (try cwd.statFile(io, dest, .{})).size == 0) return error.ToolFailed;
        return .{ .saved = name };
    };
    try checkGame(req);
    const file = try cwd.createFile(io, dest, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    return .{ .saved = name };
}

test "jcmd help matches whole commands and heap guard fails closed" {
    try std.testing.expect(supports("123:\r\n Thread.print\r\n", "Thread.print"));
    try std.testing.expect(!supports("Thread.print_extra", "Thread.print"));
    try std.testing.expectError(error.UnknownHeapLimit, heapSpace("", 0));
    try std.testing.expectError(error.InsufficientSpace, heapSpace("-XX:MaxHeapSize=1024", 1024));
    try std.testing.expect((try heapSpace("-XX:MaxHeapSize=1024", 1024 * 1024 * 1024)) == .confirm);
}

test "opt-in diagnostics for a dedicated empty test JVM" {
    if (@import("builtin").target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const java = core_io.getEnvVarOwned(arena, "EMCL_DIAGNOSTICS_TEST_JAVA") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../base/io_fs.zig").Dir.fromRaw(tmp.dir).realpathAlloc(arena, ".");
    try tmp.dir.writeFile(io, .{ .sub_path = "Empty.java", .data =
        \\class Empty { public static void main(String[] args) throws Exception {
        \\    System.out.println("ready"); System.in.read();
        \\} }
    });
    const javac = try path.join(arena, &.{ path.dirname(java) orelse return error.InvalidPath, "javac.exe" });
    const compile = try std.process.run(arena, io, .{ .argv = &.{ javac, "Empty.java" }, .cwd = .{ .path = root } });
    try std.testing.expect(compile.term == .exited and compile.term.exited == 0);
    var child = try std.process.spawn(io, .{ .argv = &.{ java, "-Xms8m", "-Xmx32m", "-cp", ".", "Empty" }, .cwd = .{ .path = root }, .create_no_window = true, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    var ready: [32]u8 = undefined;
    const stdout = child.stdout orelse return error.NoChild;
    try std.testing.expect(std.mem.startsWith(u8, ready[0..try stdout.readStreaming(io, &.{&ready})], "ready"));
    const cancel = std.atomic.Value(bool).init(false);
    var req = Request{ .handle = child.id orelse return error.NoChild, .pid = @import("launch.zig").processId(&child), .root = try path.join(arena, &.{ root, "test output" }), .action = .resources, .cancel = &cancel };
    const Action = @FieldType(Request, "action");
    for ([_]Action{ .resources, .threads, .check_heap, .dump_heap }) |action| {
        req.action = action;
        const result = try exportReport(arena, io, req);
        if (action == .check_heap) {
            try std.testing.expect(result == .confirm);
            continue;
        }
        try std.testing.expect(result == .saved);
        const output = try path.join(arena, &.{ req.root, "diagnostics", std.mem.sliceTo(&result.saved, 0) });
        const file = try Io.Dir.cwd().openFile(io, output, .{});
        defer file.close(io);
        var prefix: [1024]u8 = undefined;
        const bytes = prefix[0..try file.readPositionalAll(io, &prefix, 0)];
        try std.testing.expect((try file.stat(io)).size > 0);
        switch (action) {
            .resources => {
                for ([_][]const u8{ "cpu_ms=", "uptime_ms=", "working_set_bytes=", "private_bytes=", "threads=", "handles=" }) |key| try std.testing.expect(std.mem.find(u8, bytes, key) != null);
            },
            .threads => try std.testing.expect(std.mem.find(u8, bytes, "Full thread dump") != null),
            .dump_heap => try std.testing.expect(std.mem.startsWith(u8, bytes, "JAVA PROFILE")),
            .check_heap => unreachable,
        }
    }
}
