//! HTTP fetching and file downloads.
//!
//! Uses `std.http.Client` directly rather than `capy.http`: the capy wrapper
//! allocates a fixed 64 KiB header buffer internally and offers only a
//! polling `isReady()`/`read()` pair, which does not compose with the worker
//! thread this launcher drives the download from.

const std = @import("std");

pub const Error = error{
    Cancelled,
    HttpStatus,
    ChecksumMismatch,
    ShortRead,
    UnexpectedEof,
};

pub const ProgressFn = *const fn (userdata: ?*anyopaque, done: u64, total: u64) void;

pub const CancelFn = *const fn (userdata: ?*anyopaque) bool;

/// Downloads `url` and returns the body. Caller owns the returned slice.
pub fn fetchBody(
    allocator: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
) ![]const u8 {
    var client = std.http.Client{ .allocator = allocator };
    defer client.deinit();

    var body = std.ArrayList(u8).init(allocator);
    defer body.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_storage = .{ .dynamic = &body },
        .max_append_size = max_bytes,
    });
    if (result.status != .ok) return Error.HttpStatus;

    return allocator.dupe(u8, body.items);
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
    const file = std.fs.cwd().openFile(path, .{}) catch |err| switch (err) {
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
    var client = std.http.Client{ .allocator = allocator };
    defer client.deinit();

    const part_path = try std.fmt.allocPrint(allocator, "{s}.part", .{dest_path});
    defer allocator.free(part_path);

    // std.http open/send wants a URI; accept both absolute URLs and plain ones.
    const uri = try std.Uri.parse(url);

    var header_buffer: [16 * 1024]u8 = undefined;
    var request = try client.open(.GET, uri, .{
        .server_header_buffer = &header_buffer,
        .keep_alive = false,
    });
    defer request.deinit();

    try request.send();
    try request.finish();
    try request.wait();

    if (request.response.status != .ok) return Error.HttpStatus;

    if (std.fs.path.dirname(part_path)) |parent| {
        try std.fs.cwd().makePath(parent);
    }

    const file = try std.fs.cwd().createFile(part_path, .{ .truncate = true });
    defer file.close();
    errdefer std.fs.cwd().deleteFile(part_path) catch {};

    var hasher = std.crypto.hash.Sha1.init(.{});
    var done: u64 = 0;
    var buffer: [64 * 1024]u8 = undefined;
    var reader = request.reader();

    while (true) {
        if (is_cancelled) |cancel| {
            if (cancel(cancel_userdata)) return Error.Cancelled;
        }

        const n = try reader.read(&buffer);
        if (n == 0) break;
        try file.writeAll(buffer[0..n]);
        hasher.update(buffer[0..n]);
        done += n;

        if (on_progress) |progress| progress(on_progress_userdata, done, expected_size orelse 0);
    }

    if (expected_size) |size| {
        if (done != size) return Error.ShortRead;
    }

    if (expected_sha1) |expected| {
        var digest: [20]u8 = undefined;
        hasher.final(&digest);
        var hex: [40]u8 = undefined;
        hexToString(&digest, &hex);
        if (!std.ascii.eqlIgnoreCase(&hex, expected)) return Error.ChecksumMismatch;
    }

    std.fs.cwd().rename(part_path, dest_path) catch |err| switch (err) {
        error.AccessDenied, error.PathAlreadyExists => {
            // Windows refuses to rename over an existing file.
            std.fs.cwd().deleteFile(dest_path) catch {};
            try std.fs.cwd().rename(part_path, dest_path);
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
    try tmp.dir.writeFile(.{ .sub_path = "present.bin", .data = "12345" });

    const path = try tmp.dir.realpathAlloc(a, "present.bin");
    defer a.free(path);

    try std.testing.expect(try fileHasSize(a, path, 5));
    try std.testing.expect(!try fileHasSize(a, path, 6));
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
