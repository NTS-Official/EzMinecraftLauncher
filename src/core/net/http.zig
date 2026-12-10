//! Minimal HTTPS helpers for the launcher.
//!
//! Everything Mojang serves is plain HTTPS with a public certificate, so a
//! single `std.http.Client` per operation is enough. The certificate bundle is
//! filled from the Windows ROOT store on first use (`Client.open` rescans it
//! when empty), which is why no CA file is shipped with the launcher.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");

pub const default_timeout_ms = 30 * 1000;

pub const Error = error{
    HttpStatus,
    ResponseTooLarge,
    EmptyResponse,
    Sha1Mismatch,
    SizeMismatch,
};

pub const Response = struct {
    body: []u8,
    status: std.http.Status,

    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

/// Fetches `url` and returns the body. Redirects are followed by `fetch`.
/// `max_bytes` guards against a misrouted URL dumping something huge into RAM.
pub fn fetch(allocator: std.mem.Allocator, url: []const u8, max_bytes: usize) !Response {
    var client: std.http.Client = .{ .allocator = allocator, .io = core_io.get() };
    defer client.deinit();

    var body = std.Io.Writer.Allocating.init(allocator);
    defer body.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .keep_alive = false,
    });

    if (result.status != .ok) return Error.HttpStatus;
    const bytes = body.written();
    if (bytes.len == 0) return Error.EmptyResponse;
    if (bytes.len > max_bytes) return Error.ResponseTooLarge;

    return .{ .body = try allocator.dupe(u8, bytes), .status = result.status };
}

/// Downloads `url` into `dest_path`, verifying size and SHA-1 when the caller
/// knows them. The file is written to `<dest_path>.part` first so an aborted
/// download never leaves a half-written jar/runtime file behind.
/// SHA-1 of `bytes` as 40 lowercase hex characters.
///
/// The digest must be hex-encoded before it can be compared with a manifest
/// entry: comparing the 20 raw bytes against a 40-character string never
/// matches, which is exactly how the first runtime install failed.
pub fn sha1Hex(bytes: []const u8) [40]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn downloadFile(
    allocator: std.mem.Allocator,
    url: []const u8,
    dest_path: []const u8,
    expected_sha1: ?[]const u8,
    expected_size: ?u64,
) !void {
    const response = try fetch(allocator, url, 256 * 1024 * 1024);
    defer response.deinit(allocator);

    if (expected_size) |size| {
        if (response.body.len != size) return Error.SizeMismatch;
    }
    if (expected_sha1) |sha1| {
        const hex = sha1Hex(response.body);
        if (!std.ascii.eqlIgnoreCase(&hex, sha1)) return Error.Sha1Mismatch;
    }

    if (std.fs.path.dirname(dest_path)) |parent| try io_fs.cwd().makePath(parent);

    const part_path = try std.fmt.allocPrint(allocator, "{s}.part", .{dest_path});
    defer allocator.free(part_path);

    {
        const file = try io_fs.cwd().createFile(part_path, .{ .truncate = true });
        defer file.close();
        try file.writeAll(response.body);
        try file.sync();
    }
    io_fs.cwd().rename(part_path, dest_path) catch |err| switch (err) {
        error.AccessDenied => {
            io_fs.cwd().deleteFile(dest_path) catch {};
            try io_fs.cwd().rename(part_path, dest_path);
        },
        else => return err,
    };
}

test "sha1 comparison accepts upper and lower case" {
    // The digest of "abc" is a9993e364706816aba3e25717850c26c9cd0d89d.
    const hex = sha1Hex("abc");

    try std.testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &hex);
    try std.testing.expect(std.ascii.eqlIgnoreCase(&hex, "A9993E364706816ABA3E25717850C26C9CD0D89D"));
}

test "sha1 of the empty payload is the well-known digest" {
    try std.testing.expectEqualStrings("da39a3ee5e6b4b0d3255bfef95601890afd80709", &sha1Hex(""));
}
