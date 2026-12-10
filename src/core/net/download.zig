//! HTTP fetching and file downloads.
//!
//! Uses `std.http.Client` directly with a streaming `std.Io.Writer` that hands
//! response chunks straight to the `.tmp` file: bytes are hashed and reported
//! as they arrive, so a multi-megabyte jar never has to sit in memory. The
//! temporary file is moved into place atomically (Windows:
//! `MoveFileExW(REPLACE_EXISTING)`, without per-file disk flushes) only after
//! the checksum matches, so an interrupted download never leaves a file that
//! looks complete.

const std = @import("std");
const jsonz = @import("jsonz");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");
const win_fs = @import("../base/win_fs.zig");
const assets_mod = @import("../game/assets.zig");

pub const Error = error{
    Cancelled,
    HttpStatus,
    ChecksumMismatch,
    ShortRead,
    UnexpectedEof,
    ResponseTooLarge,
};

pub const ProgressFn = *const fn (userdata: ?*anyopaque, done: u64, total: u64) void;

pub const CancelFn = *const fn (userdata: ?*anyopaque) bool;

/// Files at or above this size use the resumable `.part` path; everything
/// smaller keeps the cheaper `.tmp` full-body flow.
pub const resume_threshold_bytes: u64 = 1024 * 1024;

/// Size of `path` on disk, or `null` when it does not exist.
pub fn partSize(path: []const u8) ?u64 {
    const stat = io_fs.cwd().statFile(path) catch return null;
    return stat.size;
}

/// Sequentially feeds the file's entire content into `hasher` — the SHA-1
/// "warm-up" for resumable downloads: the local prefix is hashed once, and
/// the resumed network bytes continue into the same state machine, so the
/// finished file never needs a second full read.
///
/// `read_chunk` is the caller's reusable buffer (the worker's 64 KiB). The
/// file is read through a separate handle with its own 4 KiB interface
/// buffer, leaving the caller's write handle position untouched.
pub fn warmupSha1(path: []const u8, hasher: *std.crypto.hash.Sha1, read_chunk: []u8) !u64 {
    var file = try io_fs.cwd().openFile(path, .{});
    defer file.close();

    var io_buf: [4096]u8 = undefined;
    var file_reader = file.reader(&io_buf);
    var total: u64 = 0;
    while (true) {
        const n = file_reader.interface.readSliceShort(read_chunk) catch return error.Unexpected;
        if (n == 0) break;
        hasher.update(read_chunk[0..n]);
        total += n;
    }
    return total;
}

const StreamContext = struct {
    file: io_fs.File,
    hasher: *std.crypto.hash.Sha1,
    done: *u64,
    total: u64,
    on_progress: ?ProgressFn,
    progress_userdata: ?*anyopaque,
    is_cancelled: ?CancelFn,
    cancel_userdata: ?*anyopaque,
    failure: ?anyerror = null,
};

/// An unbuffered writer that streams each HTTP body chunk directly into the
/// temporary file and updates checksum/progress state without buffering the
/// full download in RAM.
const StreamWriter = struct {
    writer: std.Io.Writer,
    context: *StreamContext,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(context: *StreamContext) StreamWriter {
        return .{
            .writer = .{ .buffer = &.{}, .vtable = &vtable },
            .context = context,
        };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *StreamWriter = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| try self.writeChunk(chunk, &written);
        for (0..splat) |_| try self.writeChunk(data[data.len - 1], &written);
        return written;
    }

    fn writeChunk(self: *StreamWriter, chunk: []const u8, written: *usize) std.Io.Writer.Error!void {
        if (self.context.is_cancelled) |cancel| {
            if (cancel(self.context.cancel_userdata)) {
                self.context.failure = Error.Cancelled;
                return error.WriteFailed;
            }
        }
        self.context.file.writeAll(chunk) catch |err| {
            self.context.failure = err;
            return error.WriteFailed;
        };
        self.context.hasher.update(chunk);
        self.context.done.* += chunk.len;
        written.* += chunk.len;
        if (self.context.on_progress) |progress| {
            progress(self.context.progress_userdata, self.context.done.*, self.context.total);
        }
    }
};

/// Downloads `url` and returns the body. Caller owns the returned slice.
pub fn fetchBody(
    allocator: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
) ![]const u8 {
    var client = std.http.Client{ .allocator = allocator, .io = core_io.get() };
    defer client.deinit();

    var body = std.Io.Writer.Allocating.init(allocator);
    defer body.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    });
    if (result.status != .ok) return Error.HttpStatus;
    if (body.written().len > max_bytes) return Error.ResponseTooLarge;

    return allocator.dupe(u8, body.written());
}

/// Fetches and parses a JSON document. The returned document owns its DOM
/// storage through `arena`; caller must call `deinit` before the arena ends.
pub fn fetchJsonIntoArena(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    url: []const u8,
) !jsonz.dom.Document {
    const body = try fetchBody(allocator, url, 64 * 1024 * 1024);
    defer allocator.free(body);
    return jsonz.dom.parse(arena, body, .{});
}

fn hexToString(digest: *const [20]u8, out: *[40]u8) void {
    const hex = "0123456789abcdef";
    for (digest, 0..) |byte, i| {
        out[i * 2] = hex[byte >> 4];
        out[i * 2 + 1] = hex[byte & 0x0f];
    }
}

/// Returns whether `path` exists and has the expected size.
///
/// `std.fs.Dir.openFile` resolves absolute paths against the process root on
/// Windows, so one call covers both absolute and relative paths.
pub fn fileHasSize(allocator: std.mem.Allocator, path: []const u8, size: ?u64) !bool {
    const expected = size orelse return false;
    const file = io_fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close();
    const stat = try file.stat();
    _ = allocator;
    return stat.size == expected;
}

/// Streams `url` into `dest_path`, verifying the SHA-1 when one is supplied.
///
/// The body is written to `<dest_path>.tmp` while being fed to a streaming
/// SHA-1; the file is closed, verified (size, then checksum) and only then
/// moved over the destination atomically — deliberately without a per-file
/// `fsync`/`MOVEFILE_WRITE_THROUGH`, which would serialize a batch of
/// thousands of small asset files. Any failure removes the `.tmp` leftover
/// and leaves an existing destination file untouched. Returns
/// `error.Cancelled` when `is_cancelled` reports true mid-download.
pub fn downloadToFile(
    allocator: std.mem.Allocator,
    url: []const u8,
    dest_path: []const u8,
    expected_sha1: ?[]const u8,
    expected_size: ?u64,
    on_progress: ?ProgressFn,
    on_progress_userdata: ?*anyopaque,
    is_cancelled: ?CancelFn,
    cancel_userdata: ?*anyopaque,
) !void {
    var client = std.http.Client{ .allocator = allocator, .io = core_io.get() };
    defer client.deinit();

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{dest_path});
    defer allocator.free(tmp_path);
    if (std.fs.path.dirname(tmp_path)) |parent| try io_fs.cwd().makePath(parent);

    var file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
    var file_open = true;
    defer if (file_open) file.close();
    errdefer io_fs.cwd().deleteFile(tmp_path) catch {};

    var hasher = std.crypto.hash.Sha1.init(.{});
    var done: u64 = 0;
    var context = StreamContext{
        .file = file,
        .hasher = &hasher,
        .done = &done,
        .total = expected_size orelse 0,
        .on_progress = on_progress,
        .progress_userdata = on_progress_userdata,
        .is_cancelled = is_cancelled,
        .cancel_userdata = cancel_userdata,
    };
    var stream_writer = StreamWriter.init(&context);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &stream_writer.writer,
        .keep_alive = false,
    }) catch |err| {
        if (context.failure) |failure| return failure;
        return err;
    };
    if (result.status != .ok) return Error.HttpStatus;

    const expected_digest: ?[20]u8 = if (expected_sha1) |hex|
        assets_mod.decodeHexSha1(hex) orelse return Error.ChecksumMismatch
    else
        null;

    try verifyAndPublish(
        &file,
        &file_open,
        tmp_path,
        dest_path,
        &hasher,
        done,
        expected_digest,
        expected_size,
    );
}

/// Shared tail of every download: verify the streamed size and SHA-1, close
/// the temporary file (an open handle would make the Windows move fail with a
/// sharing violation) and move it over the destination atomically. Deliberately
/// no `fsync`/`MOVEFILE_WRITE_THROUGH`: atomicity comes from the rename, and
/// per-file flushes would drag a 5000-file asset batch.
pub fn verifyAndPublish(
    file: *io_fs.File,
    file_open: *bool,
    tmp_path: []const u8,
    dest_path: []const u8,
    hasher: *std.crypto.hash.Sha1,
    bytes_written: u64,
    expected_digest: ?[20]u8,
    expected_size: ?u64,
) !void {
    if (expected_size) |size| {
        if (bytes_written != size) {
            // Close before returning so the caller's errdefer can delete the
            // tmp file even on Windows (deletion needs the handle released).
            file.close();
            file_open.* = false;
            return Error.ShortRead;
        }
    }

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    if (expected_digest) |expected| {
        if (!std.mem.eql(u8, &digest, &expected)) {
            file.close();
            file_open.* = false;
            return Error.ChecksumMismatch;
        }
    }

    file.close();
    file_open.* = false;

    try win_fs.moveReplace(tmp_path, dest_path);
}

/// Downloads only when the destination is absent or the wrong size, reporting
/// `total` bytes of progress so a batch can be rendered as one bar.
pub fn ensureFile(
    allocator: std.mem.Allocator,
    url: []const u8,
    dest_path: []const u8,
    expected_sha1: ?[]const u8,
    expected_size: ?u64,
    on_progress: ?ProgressFn,
    on_progress_userdata: ?*anyopaque,
    is_cancelled: ?CancelFn,
    cancel_userdata: ?*anyopaque,
) !void {
    if (try fileHasSize(allocator, dest_path, expected_size)) {
        if (on_progress) |progress| progress(on_progress_userdata, expected_size orelse 0, expected_size orelse 0);
        return;
    }
    try downloadToFile(
        allocator,
        url,
        dest_path,
        expected_sha1,
        expected_size,
        on_progress,
        on_progress_userdata,
        is_cancelled,
        cancel_userdata,
    );
}

test "fileHasSize reports false for missing files" {
    const a = std.testing.allocator;
    try std.testing.expect(!try fileHasSize(a, "definitely-missing-file.bin", 10));
    try std.testing.expect(!try fileHasSize(a, "definitely-missing-file.bin", null));
}

test "fileHasSize compares the on-disk size" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "present.bin", .data = "12345" });

    const path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, "present.bin");
    defer a.free(path);

    try std.testing.expect(try fileHasSize(a, path, 5));
    try std.testing.expect(!try fileHasSize(a, path, 6));
}

test "HTTP body writer streams chunks and hashes exactly once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try io_fs.Dir.fromRaw(tmp.dir).createFile("body.bin", .{ .truncate = true });
    defer file.close();

    var hasher = std.crypto.hash.Sha1.init(.{});
    var done: u64 = 0;
    var context = StreamContext{
        .file = file,
        .hasher = &hasher,
        .done = &done,
        .total = 3,
        .on_progress = null,
        .progress_userdata = null,
        .is_cancelled = null,
        .cancel_userdata = null,
    };
    var stream = StreamWriter.init(&context);
    try stream.writer.writeAll("ab");
    try stream.writer.writeAll("c");
    try std.testing.expectEqual(@as(u64, 3), done);

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &hex);
}

test "sha1 hex formatting matches the standard test vector" {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update("abc");
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    var hex: [40]u8 = undefined;
    hexToString(&digest, &hex);
    try std.testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &hex);
}

// -- atomic finalization (verifyAndPublish) --------------------------------

const finalization = struct {
    /// Runtime SHA-1 of "abc" — computing this at comptime blows the
    /// evaluation branch quota inside the standard library's block function.
    fn digestAbc() [20]u8 {
        var d: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash("abc", &d, .{});
        return d;
    }

    fn writeTmp(tmp: *std.testing.TmpDir, name: []const u8, data: []const u8) !void {
        try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = name, .data = data });
    }
};

test "verifyAndPublish replaces an existing destination on a matching checksum" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    // MoveFileExW resolves relative paths against the process directory, not
    // the tmp handle, so the finalization paths must be absolute here.
    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);
    const tmp_path = try std.fs.path.join(a, &.{ root, "target.bin.tmp" });
    defer a.free(tmp_path);
    const dest_path = try std.fs.path.join(a, &.{ root, "target.bin" });
    defer a.free(dest_path);

    // An old file at the destination that must be replaced wholesale.
    try dir.writeFile(.{ .sub_path = "target.bin", .data = "stale" });
    try finalization.writeTmp(&tmp, "target.bin.tmp", "abc");

    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update("abc");
    var file = try dir.openFile("target.bin.tmp", .{ .mode = .read_write });
    var file_open = true;

    try verifyAndPublish(
        &file,
        &file_open,
        tmp_path,
        dest_path,
        &hasher,
        3,
        finalization.digestAbc(),
        3,
    );

    try std.testing.expect(!file_open);
    // tmp consumed, destination replaced.
    try std.testing.expectError(error.FileNotFound, dir.statFile("target.bin.tmp"));
    const data = try dir.readFileAlloc(a, "target.bin", 64);
    defer a.free(data);
    try std.testing.expectEqualStrings("abc", data);
}

test "verifyAndPublish cleans up the tmp file and spares the destination on a bad checksum" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    try dir.writeFile(.{ .sub_path = "target.bin", .data = "original" });
    try finalization.writeTmp(&tmp, "target.bin.tmp", "xyz");

    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update("xyz");
    var file = try dir.openFile("target.bin.tmp", .{ .mode = .read_write });
    var file_open = true;

    const wrong = finalization.digestAbc();
    try std.testing.expectError(Error.ChecksumMismatch, verifyAndPublish(
        &file,
        &file_open,
        "target.bin.tmp",
        "target.bin",
        &hasher,
        3,
        wrong,
        3,
    ));

    // The verification failed before any rename: destination untouched, tmp
    // handle already released for the caller's errdefer cleanup.
    const data = try dir.readFileAlloc(a, "target.bin", 64);
    defer a.free(data);
    try std.testing.expectEqualStrings("original", data);
    try std.testing.expectEqual(@as(u64, 3), (try dir.statFile("target.bin.tmp")).size);
    try std.testing.expect(!file_open);
}

test "verifyAndPublish rejects a short read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    try finalization.writeTmp(&tmp, "short.bin.tmp", "ab");

    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update("ab");
    var file = try dir.openFile("short.bin.tmp", .{ .mode = .read_write });
    var file_open = true;

    try std.testing.expectError(Error.ShortRead, verifyAndPublish(
        &file,
        &file_open,
        "short.bin.tmp",
        "short.bin",
        &hasher,
        2,
        finalization.digestAbc(),
        3,
    ));
    try std.testing.expect(!file_open);
}
