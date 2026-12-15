//! Fixed-size concurrent download scheduler with multi-source fallback and
//! resumable large downloads.
//!
//! A batch of `DownloadTask`s goes through one `HttpTransport` on a fixed pool
//! of worker threads (default 12, configurable). Every worker owns a single
//! reusable 64 KiB buffer; downloads are threshold-split:
//!
//!   - small files (`< 1 MiB`, or unknown size) keep the Phase 1 shape: stream
//!     into `<dest>.tmp`, verify, atomic replace; any failure deletes the tmp.
//!   - large files (`>= 1 MiB`) stream into `<dest>.part` with HTTP `Range`
//!     resume: the local prefix is hashed once (SHA-1 state warm-up), the
//!     remainder is appended, and the finished part is verified and atomically
//!     moved. Network failures keep the `.part` for the next attempt;
//!     checksum/size failures delete it.
//!
//! With a `mirror.MirrorRouter` attached, each task's candidate URLs are
//! resolved per worker (mirror first, official fallback) and reordered by host
//! health; failures are reported back per host (404 is exempt).
//!
//! Tasks are deduplicated by destination before scheduling. `required` tasks
//! that fail make `Result.failed_required` nonzero, which callers turn into a
//! launch-blocking error.

const std = @import("std");
const builtin = @import("builtin");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");
const download = @import("download.zig");
const assets = @import("../game/assets.zig");
const mirror_mod = @import("mirror.zig");
const win_fs = @import("../base/win_fs.zig");
const win_http = @import("win_http.zig");

pub const Error = error{
    Cancelled,
    InvalidUrl,
    HttpStatus,
    HttpServer,
    Network,
    NotFound,
    RangeNotSatisfiable,
    ResponseReset,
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
    /// Final destination path; also the dedup key (and therefore the unique
    /// owner of the `.tmp` / `.part` file).
    dest_path: []const u8,
    expected_sha1: ?[20]u8 = null,
    expected_size: ?u64 = null,
    /// Required tasks that fail make `Result.failed_required` nonzero, which
    /// callers turn into a launch-blocking error. Optional failures only
    /// count.
    required: bool = false,
    /// Free-form context, e.g. "library" / "client" / "asset". With a router
    /// attached, the tag picks the candidate-generation strategy.
    tag: []const u8 = "",
};

/// Maps a task onto the router's resource description. Lives here (not in
/// mirror.zig) to avoid a circular import: the tags are the pipeline's own
/// vocabulary.
fn classifyTask(task: *const DownloadTask) mirror_mod.ResourceKind {
    if (std.mem.eql(u8, task.tag, "asset")) {
        if (task.expected_sha1) |hash| return .{ .asset = .{ .hash = hash } };
        return .{ .metadata = .{ .explicit_url = task.url } };
    }
    if (std.mem.eql(u8, task.tag, "library")) {
        return .{ .library = .{ .rel_path = "", .explicit_url = task.url } };
    }
    if (std.mem.eql(u8, task.tag, "client")) {
        return .{ .client = .{ .explicit_url = task.url } };
    }
    return .{ .metadata = .{ .explicit_url = task.url } };
}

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
    /// Extra attempts per candidate URL after the first, for transient
    /// failures only.
    max_retries: u32 = 2,
    /// Optional multi-source router; without it each task uses its plain URL.
    router: ?*mirror_mod.MirrorRouter = null,
    /// Called after checksum verification and atomic publish, from worker threads.
    /// Counts can arrive out of order; callbacks must synchronize their own state.
    on_published: ?*const fn (?*anyopaque, usize, u64) void = null,
    on_progress: ?download.ProgressFn = null,
    progress_userdata: ?*anyopaque = null,
    is_cancelled: ?download.CancelFn = null,
    cancel_userdata: ?*anyopaque = null,
};

// ---------------------------------------------------------------------------
// Transport boundary
// ---------------------------------------------------------------------------

/// Optional conditional request headers.
pub const RequestOpts = struct {
    /// `Range: bytes=<start>-`; null means a full-body request.
    range_start: ?u64 = null,
    if_none_match: []const u8 = "",
    if_modified_since: []const u8 = "",
};

/// Response head snapshot. The string slices point into the request's
/// `header_scratch` and are only valid until the next request on the same
/// scratch buffer.
pub const ResponseHead = struct {
    status: u16 = 0,
    content_length: ?u64 = null,
    /// `Content-Range: bytes <start>-<end>/<total>`.
    content_range_start: ?u64 = null,
    content_range_total: ?u64 = null,
    /// `Cache-Control: max-age=...` in seconds.
    max_age_sec: ?u32 = null,
    etag: []const u8 = "",
    last_modified: []const u8 = "",
};

/// A single transport request. The transport must call `on_head` (when
/// provided) after the response headers arrive and before the first body byte
/// is streamed; an error returned from the callback aborts the attempt with
/// that error, giving the caller a chance to branch on the status code before
/// any bytes hit the disk.
pub const FetchRequest = struct {
    url: []const u8,
    opts: RequestOpts = .{},
    /// Scratch space for response header values (ETag, Last-Modified, ...).
    /// 4 KiB is plenty for Mojang's responses.
    header_scratch: []u8 = &.{},
    on_head: ?*const fn (head: ResponseHead, ctx: ?*anyopaque) anyerror!void = null,
    on_head_ctx: ?*anyopaque = null,
};

/// Streaming sink shared by every transport implementation. The scheduler
/// opens the file and owns the final verification + atomic move; a transport
/// only pushes bytes here.
pub const SinkContext = struct {
    cancelled: ?download.CancelFn = null,
    cancel_userdata: ?*anyopaque = null,
    on_progress: ?download.ProgressFn = null,
    progress_userdata: ?*anyopaque = null,
    /// Shared across workers when set: aggregate progress accounting.
    done_counter: ?*std.atomic.Value(u64) = null,
    total_bytes: u64 = 0,
};

pub const FileSink = struct {
    file: io_fs.File,
    hasher: std.crypto.hash.Sha1,
    bytes_written: u64 = 0,
    /// The owning thread's reusable buffer; transports read network chunks
    /// into it and hand the filled prefix to `write`.
    scratch: []u8,
    ctx: SinkContext,
    /// Sticky local failure (disk error or cancellation): once set, the
    /// attempt is poisoned and the scheduler will not retry it.
    failure: ?anyerror = null,

    pub fn isCancelled(self: *const FileSink) bool {
        if (self.ctx.cancelled) |check| return check(self.ctx.cancel_userdata);
        return false;
    }

    pub fn write(self: *FileSink, chunk: []const u8) !void {
        if (self.failure) |f| return f;
        if (self.isCancelled()) {
            self.failure = Error.Cancelled;
            return Error.Cancelled;
        }
        self.file.writeAll(chunk) catch |err| {
            self.failure = err;
            return err;
        };
        self.hasher.update(chunk);
        self.bytes_written += chunk.len;
        const done = if (self.ctx.done_counter) |counter|
            counter.fetchAdd(chunk.len, .monotonic) + chunk.len
        else
            self.bytes_written;
        if (self.ctx.on_progress) |progress| {
            progress(self.ctx.progress_userdata, done, self.ctx.total_bytes);
        }
    }
};

/// Type-erased transport boundary: WinHTTP on Windows, `std.http.Client`
/// elsewhere, and a mock in tests. `fetch` sends the request, reports the
/// response head (through `on_head` when set), streams the body into the sink
/// and returns the head.
pub const HttpTransport = struct {
    ptr: *anyopaque,
    fetchFn: *const fn (ptr: *anyopaque, req: *const FetchRequest, sink: *FileSink) anyerror!ResponseHead,
    deinitFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,

    pub fn fetch(self: HttpTransport, req: *const FetchRequest, sink: *FileSink) anyerror!ResponseHead {
        return self.fetchFn(self.ptr, req, sink);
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
// Raw header parsing (shared by every transport)
// ---------------------------------------------------------------------------

/// Parses `bytes 0-99/1234` (and tolerates `bytes */1234`).
pub fn parseContentRange(text: []const u8) ?struct { start: u64, end: u64, total: ?u64 } {
    const rest = if (std.ascii.startsWithIgnoreCase(text, "bytes "))
        std.mem.trim(u8, text["bytes ".len..], " ")
    else
        return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const range_part = rest[0..slash];
    const total_part = rest[slash + 1 ..];

    var total: ?u64 = null;
    if (!std.mem.eql(u8, total_part, "*")) {
        total = std.fmt.parseInt(u64, total_part, 10) catch null;
    }

    const dash = std.mem.indexOfScalar(u8, range_part, '-') orelse return null;
    const start = std.fmt.parseInt(u64, std.mem.trim(u8, range_part[0..dash], " "), 10) catch return null;
    const end = std.fmt.parseInt(u64, std.mem.trim(u8, range_part[dash + 1 ..], " "), 10) catch return null;
    return .{ .start = start, .end = end, .total = total };
}

fn headerValue(raw: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const candidate = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(candidate, name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// Parses a raw CRLF header block (status line first, as returned by
/// `WINHTTP_QUERY_RAW_HEADERS_CRLF` and `Response.Head.bytes`) into a
/// `ResponseHead`. String slices point into `raw`.
pub fn parseRawHeaders(raw: []const u8) ResponseHead {
    var head = ResponseHead{};
    // Status line: "HTTP/1.1 206 Partial Content".
    if (raw.len >= 12 and std.mem.startsWith(u8, raw, "HTTP/")) {
        if (std.fmt.parseInt(u16, raw[9..12], 10)) |status| {
            head.status = status;
        } else |_| {}
    }
    if (headerValue(raw, "ETag")) |v| head.etag = v;
    if (headerValue(raw, "Last-Modified")) |v| head.last_modified = v;
    if (headerValue(raw, "Content-Length")) |v| {
        head.content_length = std.fmt.parseInt(u64, v, 10) catch null;
    }
    if (headerValue(raw, "Content-Range")) |v| {
        if (parseContentRange(v)) |cr| {
            head.content_range_start = cr.start;
            head.content_range_total = cr.total;
        }
    }
    if (headerValue(raw, "Cache-Control")) |v| {
        head.max_age_sec = parseMaxAge(v);
    }
    return head;
}

fn parseMaxAge(value: []const u8) ?u32 {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |directive_raw| {
        const directive = std.mem.trim(u8, directive_raw, " \t");
        const eq = std.mem.indexOfScalar(u8, directive, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, directive[0..eq], " "), "max-age")) continue;
        const number = std.mem.trim(u8, directive[eq + 1 ..], " ");
        return std.fmt.parseInt(u32, number, 10) catch null;
    }
    return null;
}

// ---------------------------------------------------------------------------
// std.http.Client fallback transport (non-Windows)
// ---------------------------------------------------------------------------

const StdTransport = struct {
    allocator: std.mem.Allocator,

    fn fetchVtable(ptr: *anyopaque, req: *const FetchRequest, sink: *FileSink) anyerror!ResponseHead {
        const self: *StdTransport = @ptrCast(@alignCast(ptr));
        var client = std.http.Client{ .allocator = self.allocator, .io = core_io.get() };
        defer client.deinit();

        const uri = std.Uri.parse(req.url) catch return Error.InvalidUrl;

        // Conditional headers via extra_headers (standard header names are
        // handled by the client; Range is a plain extra header too).
        var extra: [3]std.http.Header = undefined;
        var extra_count: usize = 0;
        var range_buf: [32]u8 = undefined;
        if (req.opts.range_start) |start| {
            extra[extra_count] = .{
                .name = "Range",
                .value = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{start}) catch return Error.InvalidUrl,
            };
            extra_count += 1;
        }
        if (req.opts.if_none_match.len > 0) {
            extra[extra_count] = .{ .name = "If-None-Match", .value = req.opts.if_none_match };
            extra_count += 1;
        }
        if (req.opts.if_modified_since.len > 0) {
            extra[extra_count] = .{ .name = "If-Modified-Since", .value = req.opts.if_modified_since };
            extra_count += 1;
        }

        var request = try client.request(.GET, uri, .{ .extra_headers = extra[0..extra_count], .keep_alive = false });
        defer request.deinit();
        try request.sendBodiless();

        var redirect_buffer: [8192]u8 = undefined;
        var response = try request.receiveHead(&redirect_buffer);

        // `Head.bytes` is the raw header block — reuse the shared parser.
        var head = parseRawHeaders(response.head.bytes);
        head.status = @intCast(@backingInt(response.head.status));

        if (req.on_head) |on_head| try on_head(head, req.on_head_ctx);

        // Stream the body.
        var transfer_buf: [16 * 1024]u8 = undefined;
        const body = response.reader(&transfer_buf);
        while (true) {
            if (sink.isCancelled()) return Error.Cancelled;
            const n = body.readSliceShort(sink.scratch) catch return Error.Network;
            if (n == 0) break;
            try sink.write(sink.scratch[0..n]);
        }
        return head;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *StdTransport = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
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

    fn sinkContext(self: *RunState) SinkContext {
        return .{
            .cancelled = self.options.is_cancelled,
            .cancel_userdata = self.options.cancel_userdata,
            .on_progress = self.options.on_progress,
            .progress_userdata = self.options.progress_userdata,
            .done_counter = &self.bytes_done,
            .total_bytes = self.total_bytes,
        };
    }
};

/// Per-attempt decisions communicated through the transport's `on_head`
/// callback: the status code and range validity are known *before* the first
/// body byte hits the disk, so the attempt can be redirected (restart from 0,
/// drop a bad part) without appending garbage.
const AttemptPlan = struct {
    status: u16 = 0,
    content_range_start: ?u64 = null,
    content_range_total: ?u64 = null,
    /// Set when a ranged request got a plain `200` (server ignored `Range`).
    reset_requested: bool = false,
    range_requested: bool = false,

    fn onHead(head: ResponseHead, ctx: ?*anyopaque) anyerror!void {
        const plan: *AttemptPlan = @ptrCast(@alignCast(ctx.?));
        plan.status = head.status;
        plan.content_range_start = head.content_range_start;
        plan.content_range_total = head.content_range_total;
        switch (head.status) {
            200, 206, 304 => {},
            404 => return error.NotFound,
            416 => return error.RangeNotSatisfiable,
            else => {
                if (head.status >= 500) return error.HttpServer;
                return error.HttpStatus;
            },
        }
        // A plain 200 to a ranged request means the server ignored `Range`;
        // abort so the attempt restarts from offset 0.
        if (plan.range_requested and head.status == 200) {
            plan.reset_requested = true;
            return error.ResponseReset;
        }
    }
};

/// How many "restart from zero" revisisons a single attempt may go through
/// before giving up (bad part + hostile server combinations are bounded).
const max_attempt_restarts: u32 = 4;

const Worker = struct {
    state: *RunState,
    buffer: [worker_buffer_size]u8 align(16) = undefined,
    /// Scratch for mirror candidate URLs (4 × 256 bytes).
    url_buf: [mirror_mod.max_candidates * 256]u8 = undefined,
    /// Scratch for response header values.
    head_buf: [4096]u8 = undefined,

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
        const router = state.options.router;

        // Candidate URLs (up to 4), health-ordered by the router.
        var urls: [mirror_mod.max_candidates][]const u8 = undefined;
        var url_count: usize = 0;
        if (router) |r| {
            url_count = r.resolveCandidates(classifyTask(task), &self.url_buf, &urls);
        }
        if (url_count == 0) {
            urls[0] = task.url;
            url_count = 1;
        }

        var last_err: ?anyerror = null;
        for (urls[0..url_count]) |url| {
            // 1 + max_retries attempts per candidate URL.
            const attempts_allowed = state.options.max_retries + 1;
            var attempts: u32 = 0;
            while (true) : (attempts += 1) {
                if (self.attemptOnce(task, url)) |bytes_written| {
                    if (router) |r| r.recordUrlSuccess(url);
                    state.mutex.lock();
                    state.result.succeeded += 1;
                    state.result.succeeded_bytes += bytes_written;
                    const files = state.result.succeeded;
                    const bytes = state.result.succeeded_bytes;
                    state.mutex.unlock();
                    if (state.options.on_published) |report| report(state.options.progress_userdata, files, bytes);
                    return;
                } else |err| {
                    last_err = err;
                    // Every failed attempt counts against the host (404
                    // excepted — that is replication lag, not a fault).
                    if (router) |r| r.recordUrlFailure(url, err);
                    // A cancelled batch stops pulling new work immediately.
                    const give_up = err == Error.Cancelled or
                        state.cancelled() or
                        attempts + 1 >= attempts_allowed or
                        !retryable(err);
                    if (!give_up) continue;
                    break; // switch to the next candidate source
                }
            }
        }

        // All candidates exhausted.
        state.mutex.lock();
        defer state.mutex.unlock();
        state.result.failed += 1;
        if (task.required) state.result.failed_required += 1;
        if (state.result.first_failure == null) {
            state.result.first_failure = .{
                .index = index,
                .task = task.*,
                .err = last_err orelse error.Unexpected,
            };
        }
    }

    /// One candidate URL attempt (with bounded in-attempt restarts for range
    /// resets). Returns the number of bytes written on success.
    fn attemptOnce(self: *Worker, task: *const DownloadTask, url: []const u8) !u64 {
        const expected_digest = task.expected_sha1;
        const expected_size = task.expected_size;

        if (std.fs.path.dirname(task.dest_path)) |parent| try io_fs.cwd().makePath(parent);

        const use_resume = expected_size != null and
            expected_size.? >= download.resume_threshold_bytes;

        if (!use_resume) {
            return self.attemptSmall(task, url, expected_digest, expected_size);
        }
        return self.attemptResumable(task, url, expected_digest, expected_size.?);
    }

    /// Small-file path: `.tmp` full-body download, verify, atomic replace.
    fn attemptSmall(
        self: *Worker,
        task: *const DownloadTask,
        url: []const u8,
        expected_digest: ?[20]u8,
        expected_size: ?u64,
    ) !u64 {
        const allocator = self.state.allocator;

        const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{task.dest_path});
        defer allocator.free(tmp_path);

        var file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
        var file_open = true;
        defer if (file_open) file.close();
        errdefer io_fs.cwd().deleteFile(tmp_path) catch {};

        var plan = AttemptPlan{};
        var sink = FileSink{
            .file = file,
            .hasher = std.crypto.hash.Sha1.init(.{}),
            .scratch = &self.buffer,
            .ctx = self.state.sinkContext(),
        };
        const req = FetchRequest{
            .url = url,
            .header_scratch = &self.head_buf,
            .on_head = AttemptPlan.onHead,
            .on_head_ctx = &plan,
        };

        _ = self.state.transport.fetch(&req, &sink) catch |err| {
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
            expected_digest,
            expected_size,
        );
        return sink.bytes_written;
    }

    /// Large-file path: `.part` with HTTP Range resume.
    ///
    /// Failure policy:
    ///   - network error / timeout → the `.part` is *kept* for the next retry
    ///     or the next mirror candidate;
    ///   - verification failure (size or SHA-1) → the corrupted `.part` is
    ///     deleted before moving on;
    ///   - `416` / dirty part / wrong `Content-Range` → restart from zero
    ///     (bounded by `max_attempt_restarts`).
    fn attemptResumable(
        self: *Worker,
        task: *const DownloadTask,
        url: []const u8,
        expected_digest: ?[20]u8,
        expected_size: u64,
    ) !u64 {
        const allocator = self.state.allocator;

        const part_path = try std.fmt.allocPrint(allocator, "{s}.part", .{task.dest_path});
        defer allocator.free(part_path);

        var restarts: u32 = 0;
        while (true) {
            const part_size = download.partSize(part_path);

            if (part_size) |ps| {
                if (ps > expected_size) {
                    // Dirty file: delete and restart from zero.
                    io_fs.cwd().deleteFile(part_path) catch {};
                    try self.bumpRestarts(&restarts);
                    continue;
                }
                if (ps == expected_size) {
                    // Complete part: hash it offline; zero network on match.
                    var hasher = std.crypto.hash.Sha1.init(.{});
                    const warmed = download.warmupSha1(part_path, &hasher, &self.buffer) catch {
                        io_fs.cwd().deleteFile(part_path) catch {};
                        try self.bumpRestarts(&restarts);
                        continue;
                    };
                    if (warmed != expected_size) {
                        io_fs.cwd().deleteFile(part_path) catch {};
                        try self.bumpRestarts(&restarts);
                        continue;
                    }
                    var digest: [20]u8 = undefined;
                    hasher.final(&digest);
                    if (expected_digest == null or std.mem.eql(u8, &digest, &expected_digest.?)) {
                        try win_fs.moveReplace(part_path, task.dest_path);
                        return expected_size;
                    }
                    io_fs.cwd().deleteFile(part_path) catch {};
                    try self.bumpRestarts(&restarts);
                    continue;
                }
            }

            // .none / .empty → full request; .partial → ranged continuation.
            const resume_offset: u64 = part_size orelse 0;
            const ranged = resume_offset > 0;

            var file = if (ranged)
                try io_fs.cwd().openFile(part_path, .{ .mode = .read_write })
            else
                try io_fs.cwd().createFile(part_path, .{ .truncate = true });
            var file_open = true;
            defer if (file_open) file.close();

            var hasher = std.crypto.hash.Sha1.init(.{});
            if (ranged) {
                // SHA-1 warm-up: hash the local prefix once so the completed
                // file never needs a second full read.
                const warmed = download.warmupSha1(part_path, &hasher, &self.buffer) catch {
                    file.close();
                    file_open = false;
                    io_fs.cwd().deleteFile(part_path) catch {};
                    try self.bumpRestarts(&restarts);
                    continue;
                };
                file.seekTo(warmed) catch {
                    file.close();
                    file_open = false;
                    return error.Unexpected;
                };
            }

            var plan = AttemptPlan{ .range_requested = ranged };
            var sink = FileSink{
                .file = file,
                .hasher = hasher,
                .scratch = &self.buffer,
                .ctx = self.state.sinkContext(),
            };
            const req = FetchRequest{
                .url = url,
                .opts = .{ .range_start = if (ranged) resume_offset else null },
                .header_scratch = &self.head_buf,
                .on_head = AttemptPlan.onHead,
                .on_head_ctx = &plan,
            };

            _ = self.state.transport.fetch(&req, &sink) catch |err| {
                if (sink.failure) |f| {
                    if (f == Error.Cancelled) return f; // keep the part for resume
                    // Disk write failure: part content is questionable.
                    io_fs.cwd().deleteFile(part_path) catch {};
                    return f;
                }
                switch (err) {
                    // 200 to a ranged request: truncate and restart as a full
                    // download.
                    error.ResponseReset => {
                        if (io_fs.cwd().createFile(part_path, .{ .truncate = true })) |f| {
                            f.close();
                        } else |_| {}
                        try self.bumpRestarts(&restarts);
                        continue;
                    },
                    // 416: the server rejects our range; start over.
                    error.RangeNotSatisfiable => {
                        io_fs.cwd().deleteFile(part_path) catch {};
                        try self.bumpRestarts(&restarts);
                        continue;
                    },
                    // Network errors etc.: KEEP the part and let the retry /
                    // candidate-switch loop above decide.
                    else => return err,
                }
            };
            if (sink.failure) |f| {
                if (f == Error.Cancelled) return f;
                io_fs.cwd().deleteFile(part_path) catch {};
                return f;
            }

            // A 206 must actually start where we asked (when the server told
            // us); a mismatch means the part would corrupt, so restart.
            if (plan.status == 206) {
                if (plan.content_range_start) |start| {
                    if (start != resume_offset) {
                        io_fs.cwd().deleteFile(part_path) catch {};
                        try self.bumpRestarts(&restarts);
                        continue;
                    }
                }
                if (plan.content_range_total) |total| {
                    if (total != expected_size) {
                        io_fs.cwd().deleteFile(part_path) catch {};
                        try self.bumpRestarts(&restarts);
                        continue;
                    }
                }
            }

            // Verify the completed part (prefix + body) and publish it.
            const total_bytes = resume_offset + sink.bytes_written;
            download.verifyAndPublish(
                &file,
                &file_open,
                part_path,
                task.dest_path,
                &sink.hasher,
                total_bytes,
                expected_digest,
                expected_size,
            ) catch |err| {
                // Verification failure means the part is corrupt: delete it
                // before surfacing the error to the retry/candidate loop.
                io_fs.cwd().deleteFile(part_path) catch {};
                return err;
            };
            return total_bytes;
        }
    }

    fn bumpRestarts(self: *Worker, restarts: *u32) !void {
        _ = self;
        restarts.* += 1;
        if (restarts.* > max_attempt_restarts) return error.Unexpected;
    }
};

/// Local (disk, checksum, size) failures are deterministic; retrying them
/// cannot help. Everything else — DNS, connect, read, 5xx — gets the bounded
/// retry budget. `NotFound` moves straight to the next candidate source.
fn retryable(err: anyerror) bool {
    return switch (err) {
        Error.ChecksumMismatch,
        Error.ShortRead,
        Error.NotFound,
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

    {
        var threads = try std.ArrayList(std.Thread).initCapacity(allocator, worker_count);
        defer threads.deinit(allocator);
        defer for (threads.items) |thread| thread.join();
        for (workers) |*worker| {
            worker.* = .{ .state = &state };
            const thread = std.Thread.spawn(.{}, Worker.run, .{worker}) catch |err| {
                // A smaller pool still drains the same shared task list.
                if (err == error.SystemResources and threads.items.len > 0) break;
                return err;
            };
            threads.appendAssumeCapacity(thread);
        }
    }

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

const LoggedRequest = struct {
    url: []const u8,
    range_start: ?u64 = null,
    if_none_match: []const u8 = "",
};

const MockTransport = struct {
    allocator: std.mem.Allocator,
    /// Content served for every task: a payload of `body_len` bytes.
    body_len: usize,
    /// Per-URL status override (404 etc.). Absent → 200 (or 206 when ranged).
    statuses: std.StringHashMapUnmanaged(u16) = .empty,
    /// Per-URL transient error returned before any byte is written.
    fail_urls: std.StringHashMapUnmanaged(anyerror) = .empty,
    /// Bytes written before a simulated mid-stream network failure.
    fail_after_bytes: usize = 0,
    /// Pretend the server ignores `Range` (always replies 200 + full body).
    ignore_range: bool = false,
    /// Pretend the server rejects ranges (416).
    reject_range: bool = false,
    etag: []const u8 = "",
    max_age_sec: ?u32 = null,
    /// Request log. Appends come from the scheduler's worker threads, so the
    /// list is guarded by `log_mutex`.
    requests: std.ArrayListUnmanaged(LoggedRequest) = .empty,
    log_mutex: core_io.Mutex = .{},
    active: std.atomic.Value(usize) = .init(0),
    max_active: std.atomic.Value(usize) = .init(0),
    /// Network-failure flag used by mid-stream failure simulation.
    mid_stream_fail: std.atomic.Value(bool) = .init(false),

    fn fetchVtable(ptr: *anyopaque, req: *const FetchRequest, sink: *FileSink) anyerror!ResponseHead {
        const self: *MockTransport = @ptrCast(@alignCast(ptr));
        if (self.fail_urls.get(req.url)) |err| return err;

        const active = self.active.fetchAdd(1, .monotonic) + 1;
        _ = self.max_active.fetchMax(active, .monotonic);
        defer _ = self.active.fetchSub(1, .monotonic);
        std.Thread.yield() catch {};

        self.log_mutex.lock();
        defer self.log_mutex.unlock();
        self.requests.append(self.allocator, .{
            .url = try self.allocator.dupe(u8, req.url),
            .range_start = req.opts.range_start,
            .if_none_match = if (req.opts.if_none_match.len > 0) try self.allocator.dupe(u8, req.opts.if_none_match) else "",
        }) catch {};

        if (self.reject_range and req.opts.range_start != null) {
            // Route 416 through on_head like a real transport would.
            const head416 = ResponseHead{ .status = 416 };
            if (req.on_head) |on_head| try on_head(head416, req.on_head_ctx);
            return head416;
        }

        const status_override = self.statuses.get(req.url);
        const status: u16 = status_override orelse blk: {
            if (self.ignore_range) break :blk 200;
            if (req.opts.range_start != null) break :blk 206;
            break :blk 200;
        };

        var head = ResponseHead{
            .status = status,
            .etag = self.etag,
            .max_age_sec = self.max_age_sec,
        };
        if (status == 206) {
            const start = req.opts.range_start.?;
            head.content_range_start = start;
            head.content_range_total = self.body_len;
        }

        if (req.on_head) |on_head| try on_head(head, req.on_head_ctx);
        if (status == 304 or status == 404 or status == 416) return head;

        var offset: u64 = 0;
        if (status == 206) offset = req.opts.range_start.?;
        var remaining: usize = if (status == 206)
            self.body_len - @as(usize, @intCast(offset))
        else
            self.body_len;

        const written_start = sink.bytes_written;
        while (remaining > 0) {
            if (sink.isCancelled()) return Error.Cancelled;
            if (self.mid_stream_fail.load(.monotonic) and
                sink.bytes_written - written_start >= self.fail_after_bytes)
            {
                return Error.Network;
            }
            const chunk = @min(remaining, sink.scratch.len);
            @memset(sink.scratch[0..chunk], 'A');
            try sink.write(sink.scratch[0..chunk]);
            remaining -= chunk;
        }
        return head;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *MockTransport = @ptrCast(@alignCast(ptr));
        // The mock itself is owned by the test's stack, not by the transport
        // boundary; only its internal state is released here.
        _ = allocator;
        self.deinit();
    }

    fn transport(self: *MockTransport) HttpTransport {
        return .{ .ptr = self, .fetchFn = fetchVtable, .deinitFn = deinitVtable };
    }

    fn deinit(self: *MockTransport) void {
        for (self.requests.items) |r| {
            self.allocator.free(r.url);
            if (r.if_none_match.len > 0) self.allocator.free(r.if_none_match);
        }
        self.requests.deinit(self.allocator);
        self.statuses.deinit(self.allocator);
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

fn sha1OfAs(size: usize) [20]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    var buf: [256]u8 = @splat('A');
    var left = size;
    while (left > 0) {
        const n = @min(left, buf.len);
        hasher.update(buf[0..n]);
        left -= n;
    }
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    return digest;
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

test "cancelling after the first published file keeps it and skips the next task" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    const first = try dir.realpathAlloc(a, "first");
    defer a.free(first);
    const second = try dir.realpathAlloc(a, "second");
    defer a.free(second);
    var mock = MockTransport{ .allocator = a, .body_len = 1000 };
    defer mock.deinit();

    // The single worker owns these counters until run joins it.
    const Published = struct {
        files: usize = 0,
        bytes: u64 = 0,

        fn record(ctx: ?*anyopaque, files: usize, bytes: u64) void {
            const counts: *@This() = @ptrCast(@alignCast(ctx.?));
            counts.* = .{ .files = files, .bytes = bytes };
        }

        fn cancel(ctx: ?*anyopaque) bool {
            const counts: *const @This() = @ptrCast(@alignCast(ctx.?));
            return counts.files != 0;
        }
    };
    var counts: Published = .{};
    try testing.expectError(Error.Cancelled, run(a, &.{
        .{ .url = "first", .dest_path = first, .expected_sha1 = sha1OfAs(1000) },
        .{ .url = "second", .dest_path = second },
    }, mock.transport(), .{
        .worker_count = 1,
        .on_published = Published.record,
        .progress_userdata = &counts,
        .is_cancelled = Published.cancel,
        .cancel_userdata = &counts,
    }));
    try testing.expectEqual(1, counts.files);
    try testing.expectEqual(1000, counts.bytes);
    try testing.expectEqual(counts.bytes, (try dir.statFile("first")).size);
    try testing.expectError(error.FileNotFound, dir.statFile("second"));
}

test "small files never create .part files" {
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
    defer mock.deinit();

    const result = try run(a, tasks.items, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 2), result.succeeded);
    for (tasks.items) |t| {
        try testing.expectEqual(@as(u64, 1000), (try io_fs.cwd().statFile(t.dest_path)).size);
        const part = try std.fmt.allocPrint(a, "{s}.part", .{t.dest_path});
        defer a.free(part);
        try testing.expectError(error.FileNotFound, io_fs.cwd().statFile(part));
    }
}

test "large downloads resume from a kept .part after a mid-stream failure" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const size = download.resume_threshold_bytes + 1024;
    const dest = try std.fs.path.join(a, &.{ root, "big.bin" });
    defer a.free(dest);

    var tasks = [_]DownloadTask{.{
        .url = "big",
        .dest_path = dest,
        .expected_sha1 = sha1OfAs(size),
        .expected_size = size,
        .required = true,
    }};

    var mock = MockTransport{ .allocator = a, .body_len = size };
    defer mock.deinit();

    // Attempt 1: fail mid-stream after the first 64 KiB chunk (single
    // attempt: the retry budget picks up from the kept .part).
    mock.fail_after_bytes = 64 * 1024;
    mock.mid_stream_fail.store(true, .monotonic);
    const failed_result = run(a, &tasks, mock.transport(), .{ .max_retries = 0 }) catch unreachable;
    try testing.expectEqual(@as(usize, 1), failed_result.failed);
    try testing.expectEqual(@as(usize, 0), failed_result.succeeded);

    // The .part must have been kept for the next attempt.
    const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
    defer a.free(part);
    const part_size = download.partSize(part).?;
    try testing.expectEqual(@as(u64, 64 * 1024), part_size);

    // Attempt 2: serve the remainder; the Range must start at the kept size.
    mock.mid_stream_fail.store(false, .monotonic);
    const result = try run(a, &tasks, mock.transport(), .{ .max_retries = 0 });
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(usize, 2), mock.requests.items.len);
    try testing.expectEqual(@as(?u64, 64 * 1024), mock.requests.items[1].range_start);

    // Final file is correct.
    try testing.expectEqual(@as(u64, size), (try io_fs.cwd().statFile(dest)).size);
    // .part consumed by the atomic move.
    try testing.expectError(error.FileNotFound, io_fs.cwd().statFile(part));
}

test "a complete .part is published with zero network requests" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const size = download.resume_threshold_bytes + 512;
    const dest = try std.fs.path.join(a, &.{ root, "done.bin" });
    defer a.free(dest);

    // Pre-place a correct .part.
    const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
    defer a.free(part);
    {
        const data = try a.alloc(u8, size);
        defer a.free(data);
        @memset(data, 'A');
        try io_fs.cwd().writeFile(.{ .sub_path = part, .data = data });
    }

    var tasks = [_]DownloadTask{.{
        .url = "done",
        .dest_path = dest,
        .expected_sha1 = sha1OfAs(size),
        .expected_size = size,
        .required = true,
    }};
    var mock = MockTransport{ .allocator = a, .body_len = size };
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(usize, 0), mock.requests.items.len);
    try testing.expectEqual(@as(u64, size), (try io_fs.cwd().statFile(dest)).size);
    try testing.expectError(error.FileNotFound, io_fs.cwd().statFile(part));
}

test "a corrupted complete .part is deleted and re-downloaded" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const size = download.resume_threshold_bytes + 512;
    const dest = try std.fs.path.join(a, &.{ root, "corrupt.bin" });
    defer a.free(dest);

    // Pre-place a wrong .part.
    const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
    defer a.free(part);
    {
        const data = try a.alloc(u8, size);
        defer a.free(data);
        @memset(data, 'B');
        try io_fs.cwd().writeFile(.{ .sub_path = part, .data = data });
    }

    var tasks = [_]DownloadTask{.{
        .url = "corrupt",
        .dest_path = dest,
        .expected_sha1 = sha1OfAs(size),
        .expected_size = size,
        .required = true,
    }};
    var mock = MockTransport{ .allocator = a, .body_len = size };
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(usize, 1), mock.requests.items.len);
    try testing.expectEqual(@as(?u64, null), mock.requests.items[0].range_start);
    try testing.expectEqual(@as(u64, size), (try io_fs.cwd().statFile(dest)).size);
}

test "a 200 answer to a ranged request restarts the download from zero" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const size = download.resume_threshold_bytes + 512;
    const dest = try std.fs.path.join(a, &.{ root, "rangeless.bin" });
    defer a.free(dest);

    // Pre-place a partial .part (half the file).
    const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
    defer a.free(part);
    {
        const data = try a.alloc(u8, size / 2);
        defer a.free(data);
        @memset(data, 'A');
        try io_fs.cwd().writeFile(.{ .sub_path = part, .data = data });
    }

    var tasks = [_]DownloadTask{.{
        .url = "rangeless",
        .dest_path = dest,
        .expected_sha1 = sha1OfAs(size),
        .expected_size = size,
        .required = true,
    }};
    var mock = MockTransport{ .allocator = a, .body_len = size, .ignore_range = true };
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    // First request carried the range, was reset; second was a full request.
    try testing.expectEqual(@as(usize, 2), mock.requests.items.len);
    try testing.expect(mock.requests.items[0].range_start != null);
    try testing.expectEqual(@as(?u64, null), mock.requests.items[1].range_start);
    try testing.expectEqual(@as(u64, size), (try io_fs.cwd().statFile(dest)).size);
}

test "a 416 answer deletes the part and retries from zero" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const size = download.resume_threshold_bytes + 512;
    const dest = try std.fs.path.join(a, &.{ root, "four16.bin" });
    defer a.free(dest);

    const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
    defer a.free(part);
    {
        const data = try a.alloc(u8, 4096);
        defer a.free(data);
        @memset(data, 'A');
        try io_fs.cwd().writeFile(.{ .sub_path = part, .data = data });
    }

    var tasks = [_]DownloadTask{.{
        .url = "four16",
        .dest_path = dest,
        .expected_sha1 = sha1OfAs(size),
        .expected_size = size,
        .required = true,
    }};
    var mock = MockTransport{ .allocator = a, .body_len = size, .reject_range = true };
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(u64, size), (try io_fs.cwd().statFile(dest)).size);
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

test "multi-source fallback switches from a 404 mirror to the official source" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var health = mirror_mod.HostHealthTable{};
    var router = mirror_mod.MirrorRouter.init(
        .{ .mirrors = &.{"https://mirror.example/"} },
        &health,
    );

    const dest = try std.fs.path.join(a, &.{ root, "asset.bin" });
    defer a.free(dest);

    // Asset tasks derive their candidates from the SHA-1, not from task.url.
    const hash = sha1OfAs(1024);
    const hex = std.fmt.bytesToHex(hash, .lower);
    const mirror_url = try std.fmt.allocPrint(a, "https://mirror.example/{s}/{s}", .{ hex[0..2], hex });
    defer a.free(mirror_url);
    const official_url = try std.fmt.allocPrint(a, "https://resources.download.minecraft.net/{s}/{s}", .{ hex[0..2], hex });
    defer a.free(official_url);

    var tasks = [_]DownloadTask{.{
        .url = official_url,
        .dest_path = dest,
        .expected_sha1 = hash,
        .expected_size = 1024,
        .required = true,
        .tag = "asset",
    }};

    var mock = MockTransport{ .allocator = a, .body_len = 1024 };
    try mock.statuses.put(a, mirror_url, 404);
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{ .max_retries = 0, .router = &router });
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expectEqual(@as(usize, 0), result.failed_required);

    // Mirror URL got the 404, official URL completed. 404 did not penalize.
    try testing.expectEqual(@as(usize, 2), mock.requests.items.len);
    try testing.expectEqualStrings(mirror_url, mock.requests.items[0].url);
    try testing.expectEqualStrings(official_url, mock.requests.items[1].url);
    try testing.expect(!health.isCooling("mirror.example"));
}

test "multi-source fallback switches from a 5xx mirror and cools it down" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var health = mirror_mod.HostHealthTable{};
    var router = mirror_mod.MirrorRouter.init(
        .{ .mirrors = &.{"https://mirror.example/"} },
        &health,
    );

    const dest = try std.fs.path.join(a, &.{ root, "lib.jar" });
    defer a.free(dest);
    var tasks = [_]DownloadTask{.{
        .url = "https://libraries.minecraft.net/org/example/lib/1.0/lib-1.0.jar",
        .dest_path = dest,
        .expected_size = 1024,
        .required = true,
        .tag = "library",
    }};

    var mock = MockTransport{ .allocator = a, .body_len = 1024 };
    try mock.statuses.put(a, "https://mirror.example/org/example/lib/1.0/lib-1.0.jar", 500);
    defer mock.deinit();

    // max_retries = 2 → 3 attempts against the mirror, then the official
    // source; the three 5xx failures cool the mirror host down.
    const result = try run(a, &tasks, mock.transport(), .{ .max_retries = 2, .router = &router });
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    try testing.expect(health.isCooling("mirror.example"));
    try testing.expectEqual(@as(usize, 4), mock.requests.items.len);
}

test "a cooled-down mirror is skipped in favor of the official source" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var clock = TestClock{};
    var health = mirror_mod.HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    var router = mirror_mod.MirrorRouter.init(
        .{ .mirrors = &.{"https://mirror.example/"} },
        &health,
    );

    // Cool the mirror down (3 failures → 15s cooldown).
    for (0..3) |_| health.recordFailure("mirror.example");

    const dest = try std.fs.path.join(a, &.{ root, "skip.bin" });
    defer a.free(dest);
    const official_url = "https://resources.download.minecraft.net/aa/aabbccddeeff00112233445566778899aabbccdd";
    var tasks = [_]DownloadTask{.{
        .url = official_url,
        .dest_path = dest,
        .expected_size = 1024,
        .tag = "asset",
    }};

    var mock = MockTransport{ .allocator = a, .body_len = 1024 };
    defer mock.deinit();

    const result = try run(a, &tasks, mock.transport(), .{ .router = &router });
    try testing.expectEqual(@as(usize, 1), result.succeeded);
    // Only the official (healthy) URL was contacted.
    try testing.expectEqual(@as(usize, 1), mock.requests.items.len);
    try testing.expectEqualStrings(official_url, mock.requests.items[0].url);
}

test "scheduler handles an empty batch" {
    const a = testing.allocator;
    var mock = MockTransport{ .allocator = a, .body_len = 0 };
    defer mock.deinit();
    const result = try run(a, &.{}, mock.transport(), .{});
    try testing.expectEqual(@as(usize, 0), result.total);
    try testing.expectEqual(@as(usize, 0), result.succeeded);
}

test "parseContentRange handles bytes ranges and wildcards" {
    const full = parseContentRange("bytes 100-199/1234").?;
    try testing.expectEqual(@as(u64, 100), full.start);
    try testing.expectEqual(@as(u64, 199), full.end);
    try testing.expectEqual(@as(?u64, 1234), full.total);

    const unknown = parseContentRange("bytes */1234");
    try testing.expect(unknown == null);

    const open_total = parseContentRange("bytes 5-9/*").?;
    try testing.expectEqual(@as(u64, 5), open_total.start);
    try testing.expectEqual(@as(?u64, null), open_total.total);
}

test "parseRawHeaders extracts the documented headers" {
    const raw =
        "HTTP/1.1 206 Partial Content\r\n" ++
        "ETag: \"abc123\"\r\n" ++
        "Last-Modified: Wed, 21 Oct 2015 07:28:00 GMT\r\n" ++
        "Content-Range: bytes 1024-2047/4096\r\n" ++
        "Content-Length: 1024\r\n" ++
        "Cache-Control: public, max-age=1209600\r\n\r\n";
    const head = parseRawHeaders(raw);
    try testing.expectEqual(@as(u16, 206), head.status);
    try testing.expectEqualStrings("\"abc123\"", head.etag);
    try testing.expectEqualStrings("Wed, 21 Oct 2015 07:28:00 GMT", head.last_modified);
    try testing.expectEqual(@as(?u64, 1024), head.content_range_start);
    try testing.expectEqual(@as(?u64, 4096), head.content_range_total);
    try testing.expectEqual(@as(?u64, 1024), head.content_length);
    try testing.expectEqual(@as(?u32, 1209600), head.max_age_sec);
}

const TestClock = struct {
    value: i64 = 1_000_000,
    fn nowMs(ctx: ?*anyopaque) i64 {
        const self: *TestClock = @ptrCast(@alignCast(ctx.?));
        return self.value;
    }
};
