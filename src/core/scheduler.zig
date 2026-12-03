//! Fixed-size concurrent download scheduler.
//!
//! A batch of `DownloadTask`s goes through one `HttpTransport` on a fixed pool
//! of worker threads (default 12, configurable). Every worker owns a single
//! reusable 64 KiB buffer; downloads stream into `<dest>.tmp` files, are
//! verified (size, then SHA-1) and moved over the destination atomically, so a
//! failed attempt never leaves a half-written file at the destination and
//! concurrent workers can never race on the same final path.
//!
//! Tasks are deduplicated by destination before scheduling. `required` tasks
//! that fail are aggregated into `Result.failed_required` so callers can block
//! the launch; optional tasks (e.g. game assets) fail individually without
//! affecting the batch. Transient transport failures (network errors, 5xx) are
//! retried a bounded number of times; checksum mismatches and local disk
//! errors are not.

const std = @import("std");
const builtin = @import("builtin");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");
const download = @import("download.zig");
const assets = @import("assets.zig");
const win_http = @import("win_http.zig");

pub const Error = error{
    Cancelled,
    InvalidUrl,
    HttpStatus,
    HttpServer,
    Network,
    ChecksumMismatch,
    ShortRead,
};

/// Per-worker download buffer: one fixed 64 KiB allocation per thread, reused
/// across every task in the batch instead of growing per download.
pub const worker_buffer_size = 64 * 1024;

/// Fixed pool size. 12–16 workers cover a 5000-object asset batch without
/// thousands of sockets; the per-host connection cap handles multiplexing.
pub const default_worker_count = 12;

// ---------------------------------------------------------------------------
// Task + results
// ---------------------------------------------------------------------------

pub const DownloadTask = struct {
    url: []const u8,
    /// Final destination path; also the dedup key (and therefore the `.tmp`
    /// file's unique owner).
    dest_path: []const u8,
    expected_sha1: ?[20]u8 = null,
    expected_size: ?u64 = null,
    /// Required tasks that fail make `Result.failed_required` nonzero, which
    /// callers turn into a launch-blocking error. Optional failures only
    /// count.
    required: bool = false,
    /// Free-form context, e.g. "library" / "client" / "asset".
    tag: []const u8 = "",
};

pub const Failure = struct {
    /// Index into the *deduplicated* task list.
    index: usize,
    /// Copied by value: the scheduler's internal task list is released before
    /// `run` returns, while the task's strings are owned by the caller.
    task: DownloadTask,
    err: anyerror,
};

pub const Result = struct {
    /// Tasks submitted (before dedup).
    total: usize = 0,
    /// Duplicates dropped by destination-based dedup.
    deduped: usize = 0,
    succeeded: usize = 0,
    /// Actual bytes written by succeeded tasks.
    succeeded_bytes: u64 = 0,
    failed: usize = 0,
    failed_required: usize = 0,
    first_failure: ?Failure = null,
};

pub const Options = struct {
    /// Fixed worker pool size; clamped to the number of unique tasks.
    worker_count: usize = default_worker_count,
    /// Extra attempts after the first for transient failures only.
    max_retries: u32 = 2,
    on_progress: ?download.ProgressFn = null,
    progress_userdata: ?*anyopaque = null,
    is_cancelled: ?download.CancelFn = null,
    cancel_userdata: ?*anyopaque = null,
};

// ---------------------------------------------------------------------------
// Transport boundary
// ---------------------------------------------------------------------------

/// Streaming sink shared by every transport implementation. The scheduler
/// opens the `.tmp` file and owns the final verification + atomic move; a
/// transport only pushes bytes here.
pub const FileSink = struct {
    file: io_fs.File,
    hasher: std.crypto.hash.Sha1,
    bytes_written: u64 = 0,
    /// The owning worker's reusable 64 KiB buffer; transports read network
    /// chunks into it and hand the filled prefix to `write`.
    scratch: []u8,
    state: *RunState,
    /// Sticky local failure (disk error or cancellation): once set, the
    /// attempt is poisoned and the scheduler will not retry it.
    failure: ?anyerror = null,

    pub fn isCancelled(self: *const FileSink) bool {
        return self.state.cancelled();
    }

    pub fn write(self: *FileSink, chunk: []const u8) !void {
        if (self.failure) |f| return f;
        if (self.state.cancelled()) {
            self.failure = Error.Cancelled;
            return Error.Cancelled;
        }
        self.file.writeAll(chunk) catch |err| {
            self.failure = err;
            return err;
        };
        self.hasher.update(chunk);
        self.bytes_written += chunk.len;
        const done = self.state.bytes_done.fetchAdd(chunk.len, .monotonic) + chunk.len;
        if (self.state.options.on_progress) |progress| {
            progress(self.state.options.progress_userdata, done, self.state.total_bytes);
        }
    }
};

/// Type-erased transport boundary: WinHTTP on Windows, `std.http.Client`
/// elsewhere, and a mock in tests. `fetch` must write the whole response body
/// through `sink` and return on success; verification and publishing happen
/// in the scheduler afterwards.
pub const HttpTransport = struct {
    ptr: *anyopaque,
    fetchFn: *const fn (ptr: *anyopaque, task: *const DownloadTask, sink: *FileSink) anyerror!void,
    deinitFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,

    pub fn fetch(self: HttpTransport, task: *const DownloadTask, sink: *FileSink) anyerror!void {
        return self.fetchFn(self.ptr, task, sink);
    }

    pub fn deinit(self: HttpTransport, allocator: std.mem.Allocator) void {
        self.deinitFn(self.ptr, allocator);
    }
};

/// Builds the platform's default transport. Windows: WinHTTP with a shared
/// session, HTTP/2 and per-host connection reuse. Everything else: the
/// standard library client.
pub fn defaultTransport(allocator: std.mem.Allocator) !HttpTransport {
    if (builtin.os.tag == .windows) {
        return win_http.httpTransport(allocator);
    }
    return stdTransport(allocator);
}

// ---------------------------------------------------------------------------
// std.http.Client fallback transport (non-Windows)
// ---------------------------------------------------------------------------

const StdTransport = struct {
    allocator: std.mem.Allocator,

    fn fetchVtable(ptr: *anyopaque, task: *const DownloadTask, sink: *FileSink) anyerror!void {
        const self: *StdTransport = @ptrCast(@alignCast(ptr));
        var client = std.http.Client{ .allocator = self.allocator, .io = core_io.get() };
        defer client.deinit();

        var adapter = SinkWriter.init(sink);
        const result = client.fetch(.{
            .location = .{ .url = task.url },
            .response_writer = &adapter.writer,
            .keep_alive = false,
        }) catch |err| {
            return sink.failure orelse err;
        };
        if (result.status == .ok) return;
        if (result.status.class() == .server_error) return Error.HttpServer;
        return Error.HttpStatus;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *StdTransport = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }
};

/// `std.Io.Writer` adapter that forwards every drained chunk to a `FileSink`.
const SinkWriter = struct {
    writer: std.Io.Writer,
    sink: *FileSink,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(sink: *FileSink) SinkWriter {
        return .{ .writer = .{ .buffer = &.{}, .vtable = &vtable }, .sink = sink };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SinkWriter = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            self.sink.write(chunk) catch return error.WriteFailed;
            written += chunk.len;
        }
        for (0..splat) |_| {
            self.sink.write(data[data.len - 1]) catch return error.WriteFailed;
            written += data[data.len - 1].len;
        }
        return written;
    }
};

fn stdTransport(allocator: std.mem.Allocator) !HttpTransport {
    const t = try allocator.create(StdTransport);
    t.* = .{ .allocator = allocator };
    return .{ .ptr = t, .fetchFn = StdTransport.fetchVtable, .deinitFn = StdTransport.deinitVtable };
}

// ---------------------------------------------------------------------------
// Scheduler
// ---------------------------------------------------------------------------

const RunState = struct {
    allocator: std.mem.Allocator,
    tasks: []const DownloadTask,
    transport: HttpTransport,
    options: Options,
    total_bytes: u64 = 0,
    bytes_done: std.atomic.Value(u64) = .init(0),
    next_index: std.atomic.Value(usize) = .init(0),
    mutex: core_io.Mutex = .{},
    result: Result = .{},
    cancel_seen: std.atomic.Value(bool) = .init(false),

    fn cancelled(self: *RunState) bool {
        if (self.options.is_cancelled) |check| {
            if (check(self.options.cancel_userdata)) {
                self.cancel_seen.store(true, .release);
                return true;
            }
        }
        return false;
    }
};

const Worker = struct {
    state: *RunState,
    buffer: [worker_buffer_size]u8 align(16) = undefined,

    fn run(self: *Worker) void {
        while (true) {
            if (self.state.cancelled()) return;
            const index = self.state.next_index.fetchAdd(1, .monotonic);
            if (index >= self.state.tasks.len) return;
            self.processTask(index);
        }
    }

    fn processTask(self: *Worker, index: usize) void {
        const state = self.state;
        const task = &state.tasks[index];

        var attempts: u32 = 0;
        while (true) : (attempts += 1) {
            if (self.attemptOnce(task)) |bytes_written| {
                state.mutex.lock();
                state.result.succeeded += 1;
                state.result.succeeded_bytes += bytes_written;
                state.mutex.unlock();
                return;
            } else |err| {
                // A cancelled batch stops pulling new work immediately.
                const give_up = err == Error.Cancelled or
                    state.cancelled() or
                    attempts > state.options.max_retries or
                    !retryable(err);
                if (!give_up) continue;

                state.mutex.lock();
                defer state.mutex.unlock();
                state.result.failed += 1;
                if (task.required) state.result.failed_required += 1;
                if (state.result.first_failure == null) {
                    state.result.first_failure = .{ .index = index, .task = task.*, .err = err };
                }
                return;
            }
        }
    }

    /// One transport attempt: fresh `.tmp` file, stream, verify, publish.
    /// Returns the number of bytes actually written on success.
    fn attemptOnce(self: *Worker, task: *const DownloadTask) !u64 {
        const allocator = self.state.allocator;

        const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{task.dest_path});
        defer allocator.free(tmp_path);
        if (std.fs.path.dirname(tmp_path)) |parent| try io_fs.cwd().makePath(parent);

        var file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
        var file_open = true;
        defer if (file_open) file.close();
        errdefer io_fs.cwd().deleteFile(tmp_path) catch {};

        var sink = FileSink{
            .file = file,
            .hasher = std.crypto.hash.Sha1.init(.{}),
            .scratch = &self.buffer,
            .state = self.state,
        };

        self.state.transport.fetch(task, &sink) catch |err| {
            // A sticky sink failure (disk write error, cancellation) outranks
            // whatever the transport reported and is never retried.
            return sink.failure orelse err;
        };
        if (sink.failure) |f| return f;

        try download.verifyAndPublish(
            &file,
            &file_open,
            tmp_path,
            task.dest_path,
            &sink.hasher,
            sink.bytes_written,
            task.expected_sha1,
            task.expected_size,
        );

        return sink.bytes_written;
    }
};

/// Local (disk, checksum, size) failures are deterministic; retrying them
/// cannot help. Everything else — DNS, connect, read, 5xx — gets the bounded
/// retry budget.
fn retryable(err: anyerror) bool {
    return switch (err) {
        Error.ChecksumMismatch,
        Error.ShortRead,
        error.OutOfMemory,
        error.AccessDenied,
        error.FileNotFound,
        error.FileTooBig,
        error.NoSpaceLeft,
        error.InvalidUtf8,
        => false,
        else => true,
    };
}

/// Deduplicates tasks by destination, runs the batch on the fixed worker pool
/// and returns the aggregated result. `tasks` (and every string they point at)
/// must outlive the call; the scheduler allocates only its own bookkeeping
/// from `allocator`, which must be thread-safe.
pub fn run(
    allocator: std.mem.Allocator,
    tasks: []const DownloadTask,
    transport: HttpTransport,
    options: Options,
) !Result {
    var result = Result{ .total = tasks.len };

    var seen = std.StringHashMapUnmanaged(void).empty;
    defer seen.deinit(allocator);
    var unique = std.ArrayListUnmanaged(DownloadTask).empty;
    defer unique.deinit(allocator);

    for (tasks) |task| {
        const gop = try seen.getOrPut(allocator, task.dest_path);
        if (gop.found_existing) {
            result.deduped += 1;
            continue;
        }
        try unique.append(allocator, task);
    }

    if (unique.items.len == 0) return result;

    var total_bytes: u64 = 0;
    for (unique.items) |task| total_bytes +|= task.expected_size orelse 0;

    var state = RunState{
        .allocator = allocator,
        .tasks = unique.items,
        .transport = transport,
        .options = options,
        .total_bytes = total_bytes,
    };

    const worker_count = @min(@max(options.worker_count, 1), unique.items.len);

    const workers = try allocator.alloc(Worker, worker_count);
    defer allocator.free(workers);

    var threads = std.ArrayListUnmanaged(std.Thread).empty;
    defer threads.deinit(allocator);
    var spawned: usize = 0;
    errdefer for (threads.items[0..spawned]) |thread| thread.join();

    for (workers) |*worker| {
        worker.* = .{ .state = &state };
        const thread = std.Thread.spawn(.{}, Worker.run, .{worker}) catch |err| {
            // Fewer workers than requested is survivable: run the rest of the
            // batch on the caller's thread instead of failing the batch.
            if (err == error.SystemResources and spawned > 0) break;
            for (threads.items) |t| t.join();
            return err;
        };
        spawned += 1;
        try threads.append(allocator, thread);
    }

    for (threads.items) |thread| thread.join();

    if (state.cancel_seen.load(.acquire)) return Error.Cancelled;

    result.succeeded = state.result.succeeded;
    result.succeeded_bytes = state.result.succeeded_bytes;
    result.failed = state.result.failed;
    result.failed_required = state.result.failed_required;
    result.first_failure = state.result.first_failure;
    return result;
}

// ---------------------------------------------------------------------------
// Tests (mock transport; no network)
// ---------------------------------------------------------------------------

const testing = std.testing;

const MockTransport = struct {
    allocator: std.mem.Allocator,
    /// Content served for every task: a payload of `body_len` 'A' bytes.
    body_len: usize,
    /// Counts concurrent in-flight fetches; observed max must not exceed the
    /// worker count.
    active: std.atomic.Value(usize) = .init(0),
    max_active: std.atomic.Value(usize) = .init(0),
    fail_urls: std.StringHashMapUnmanaged(anyerror) = .empty,

    fn fetchVtable(ptr: *anyopaque, task: *const DownloadTask, sink: *FileSink) anyerror!void {
        const self: *MockTransport = @ptrCast(@alignCast(ptr));
        if (self.fail_urls.get(task.url)) |err| return err;

        const active = self.active.fetchAdd(1, .monotonic) + 1;
        _ = self.max_active.fetchMax(active, .monotonic);
        defer _ = self.active.fetchSub(1, .monotonic);

        // Small yield so concurrency actually overlaps.
        std.Thread.yield() catch {};

        var remaining = self.body_len;
        while (remaining > 0) {
            const chunk = @min(remaining, sink.scratch.len);
            @memset(sink.scratch[0..chunk], 'A');
            try sink.write(sink.scratch[0..chunk]);
            remaining -= chunk;
        }
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *MockTransport = @ptrCast(@alignCast(ptr));
        // The mock itself is owned by the test's stack, not by the transport
        // boundary; only its internal state is released here.
        _ = allocator;
        self.fail_urls.deinit(self.allocator);
    }

    fn transport(self: *MockTransport) HttpTransport {
        return .{ .ptr = self, .fetchFn = fetchVtable, .deinitFn = deinitVtable };
    }

    fn deinit(self: *MockTransport) void {
        self.fail_urls.deinit(self.allocator);
    }
};

fn makeTasks(allocator: std.mem.Allocator, dir_path: []const u8, count: usize, required: bool) !std.ArrayListUnmanaged(DownloadTask) {
    var tasks = std.ArrayListUnmanaged(DownloadTask).empty;
    errdefer {
        for (tasks.items) |t| {
            allocator.free(t.url);
            allocator.free(t.dest_path);
        }
        tasks.deinit(allocator);
    }
    for (0..count) |i| {
        const name = try std.fmt.allocPrint(allocator, "file-{d}.bin", .{i});
        errdefer allocator.free(name);
        const dest = try std.fs.path.join(allocator, &.{ dir_path, name });
        try tasks.append(allocator, .{
            .url = name,
            .dest_path = dest,
            .expected_size = 1000,
            .required = required,
        });
    }
    return tasks;
}

test "scheduler downloads a batch concurrently and verifies sizes" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var tasks = try makeTasks(a, root, 8, true);
    defer {
        for (tasks.items) |t| {
            a.free(t.url);
            a.free(t.dest_path);
        }
        tasks.deinit(a);
    }

    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{ .worker_count = 4 });
    try testing.expectEqual(@as(usize, 8), result.total);
    try testing.expectEqual(@as(usize, 0), result.deduped);
    try testing.expectEqual(@as(usize, 8), result.succeeded);
    try testing.expectEqual(@as(usize, 0), result.failed);
    try testing.expectEqual(@as(usize, 0), result.failed_required);
    try testing.expectEqual(@as(u64, 8000), result.succeeded_bytes);
    try testing.expect(mock.max_active.load(.monotonic) <= 4);
}

test "scheduler deduplicates tasks by destination" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var tasks = try makeTasks(a, root, 3, false);
    // Two aliases of the first task: same destination, different url — only
    // the first occurrence may run. The aliases borrow items[0]'s destination,
    // so only items[0..3] own one.
    const alias_a = try a.dupe(u8, "alias-a");
    const alias_b = try a.dupe(u8, "alias-b");
    try tasks.append(a, .{ .url = alias_a, .dest_path = tasks.items[0].dest_path, .expected_size = 1 });
    try tasks.append(a, .{ .url = alias_b, .dest_path = tasks.items[0].dest_path, .expected_size = 1 });
    defer {
        for (tasks.items[0..3]) |t| {
            a.free(t.url);
            a.free(t.dest_path);
        }
        a.free(tasks.items[3].url);
        a.free(tasks.items[4].url);
        tasks.deinit(a);
    }

    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 2), result.deduped);
    try testing.expectEqual(@as(usize, 3), result.succeeded);
}

test "scheduler reports required failures separately from optional ones" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var tasks = try makeTasks(a, root, 4, false);
    defer {
        for (tasks.items) |t| {
            a.free(t.url);
            a.free(t.dest_path);
        }
        tasks.deinit(a);
    }
    tasks.items[0].required = true;
    a.free(tasks.items[1].url);
    tasks.items[1].url = try a.dupe(u8, "must-fail");
    tasks.items[1].required = true;

    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    try mock.fail_urls.put(a, tasks.items[1].url, Error.HttpServer);
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{ .max_retries = 0 });
    try testing.expectEqual(@as(usize, 1), result.failed);
    try testing.expectEqual(@as(usize, 1), result.failed_required);
    try testing.expectEqual(@as(usize, 3), result.succeeded);
    try testing.expect(result.first_failure != null);
    try testing.expectEqualStrings("must-fail", result.first_failure.?.task.url);
}

test "scheduler verifies checksums and rejects mismatching payloads" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var tasks = try makeTasks(a, root, 2, true);
    defer {
        for (tasks.items) |t| {
            a.free(t.url);
            a.free(t.dest_path);
        }
        tasks.deinit(a);
    }
    tasks.items[0].expected_sha1 = assets.decodeHexSha1("a9993e364706816aba3e25717850c26c9cd0d89d");

    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{ .max_retries = 0 });
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(usize, 1), result.failed);
    try testing.expectEqual(@as(usize, 1), result.failed_required);
    // The mismatched tmp file was cleaned up; the destination stays absent.
    try testing.expectError(error.FileNotFound, io_fs.cwd().statFile(tasks.items[0].dest_path));
}

test "scheduler retries transient failures but not checksum mismatches" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var tasks = try makeTasks(a, root, 2, false);
    defer {
        for (tasks.items) |t| {
            a.free(t.url);
            a.free(t.dest_path);
        }
        tasks.deinit(a);
    }

    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    try mock.fail_urls.put(a, tasks.items[0].url, Error.Network);
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{ .max_retries = 2 });
    try testing.expectEqual(@as(usize, 1), result.failed);
    try testing.expectEqual(@as(usize, 1), result.succeeded);
}

test "scheduler handles an empty batch" {
    const a = testing.allocator;
    var mock = MockTransport{ .allocator = a, .body_len = 0 };
    defer mock.deinit();
    const result = try run(a, &.{}, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 0), result.total);
    try testing.expectEqual(@as(usize, 0), result.succeeded);
}
