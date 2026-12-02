//! HTTP fetching and file downloads.
//!
//! Uses `std.http.Client` directly with a streaming `std.Io.Writer` that hands
//! response chunks straight to the `.part` file: bytes are hashed and reported
//! as they arrive, so a multi-megabyte jar never has to sit in memory.

const std = @import("std");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");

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

/// Fetches a JSON document and parses it into `T`. The parse borrows from a
/// temporary buffer, so the result must be used before this returns — which is
/// what `fetchJsonParsed` arranges by parsing into `arena`.
pub fn fetchJsonIntoArena(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    url: []const u8,
) !std.json.Parsed(std.json.Value) {
    const body = try fetchBody(allocator, url, 64 * 1024 * 1024);
    defer allocator.free(body);
    return std.json.parseFromSlice(std.json.Value, arena, body, .{});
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
/// The body is written to `<dest_path>.part` and only renamed into place once
/// the checksum matches, so an interrupted download never leaves a file that
/// looks complete. Returns `error.Cancelled` and removes the partial file when
/// `is_cancelled` reports true.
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

    const part_path = try std.fmt.allocPrint(allocator, "{s}.part", .{dest_path});
    defer allocator.free(part_path);
    if (std.fs.path.dirname(part_path)) |parent| try io_fs.cwd().makePath(parent);

    var file = try io_fs.cwd().createFile(part_path, .{ .truncate = true });
    var file_open = true;
    defer if (file_open) file.close();
    errdefer io_fs.cwd().deleteFile(part_path) catch {};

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

    if (expected_size) |size| {
        if (done != size) return Error.ShortRead;
    }

    if (expected_sha1) |expected| {
        var digest: [20]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(&hex, expected)) return Error.ChecksumMismatch;
    }

    try file.sync();
    file.close();
    file_open = false;

    io_fs.cwd().rename(part_path, dest_path) catch |err| switch (err) {
        error.AccessDenied => {
            io_fs.cwd().deleteFile(dest_path) catch {};
            try io_fs.cwd().rename(part_path, dest_path);
        },
        else => return err,
    };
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
