//! Zero-SQLite binary metadata cache for conditional HTTP GETs.
//!
//! Mutable metadata (version manifests, asset indexes without a published
//! SHA-1) is cached on disk next to a tiny `http_meta.bin` sidecar that
//! records ETag / Last-Modified / freshness per URL. Immutable content never
//! gets an entry: assets and libraries carry their SHA-1 in the manifest, and
//! a sidecar row for them would only bloat the file.
//!
//! Format (explicit little-endian field order, never a raw `@ptrCast` of the
//! struct layout):
//!
//!   header:  "HMC1" | version:u16 | flags:u16 | entry_count:u32 | reserved:u32
//!   entry:   url_hash:u64 | cached_at_sec:i64 | expires_at_sec:i64
//!            | body_sha1:[20]u8 | etag_len:u8 | etag[etag_len]
//!            | lm_len:u8 | last_modified[lm_len]
//!
//! Capacity is capped at 512 entries; the oldest (by `cached_at_sec`) is
//! evicted beyond that, keeping the whole file in the tens-of-KiB range.
//! `load` never fails: a missing, truncated or corrupt file silently becomes
//! an empty cache. `save` is atomic (`<path>.tmp` + `MoveFileExW`).

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const win_fs = @import("../base/win_fs.zig");
const scheduler = @import("scheduler.zig");

pub const magic = [4]u8{ 'H', 'M', 'C', '1' };
pub const version: u16 = 1;
pub const header_size = 16;
pub const max_entries = 512;
pub const max_etag_len = 128;
pub const max_last_modified_len = 64;

/// One cached-URL record.
pub const Entry = struct {
    url_hash: u64 = 0,
    cached_at_sec: i64 = 0,
    /// `0` means "unknown freshness": the next fetch must revalidate.
    expires_at_sec: i64 = 0,
    body_sha1: [20]u8 = @splat(0),
    etag_len: u8 = 0,
    etag: [max_etag_len]u8 = undefined,
    last_modified_len: u8 = 0,
    last_modified: [max_last_modified_len]u8 = undefined,

    pub fn etagSlice(self: *const Entry) []const u8 {
        return self.etag[0..self.etag_len];
    }

    pub fn lastModifiedSlice(self: *const Entry) []const u8 {
        return self.last_modified[0..self.last_modified_len];
    }
};

/// Wyhash over the URL text. Normalization is deliberately minimal: the same
/// URL string the pipeline built always maps to the same slot.
pub fn urlHash(url: []const u8) u64 {
    return std.hash.Wyhash.hash(0x484D4331, url);
}

fn entrySize(entry: *const Entry) usize {
    return 8 + 8 + 8 + 20 + 1 + entry.etag_len + 1 + entry.last_modified_len;
}

fn putLe(comptime T: type, buf: []u8, offset: *usize, value: T) void {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(T, value));
    @memcpy(buf[offset.* .. offset.* + @sizeOf(T)], &bytes);
    offset.* += @sizeOf(T);
}

fn getLe(comptime T: type, buf: []const u8, offset: *usize) ?T {
    if (offset.* + @sizeOf(T) > buf.len) return null;
    const value = std.mem.littleToNative(T, std.mem.bytesToValue(T, buf[offset.* .. offset.* + @sizeOf(T)]));
    offset.* += @sizeOf(T);
    return value;
}

fn putString(buf: []u8, offset: *usize, comptime max_len: usize, text: []const u8) void {
    const n: u8 = @intCast(@min(text.len, max_len));
    buf[offset.*] = n;
    offset.* += 1;
    @memcpy(buf[offset.* .. offset.* + n], text[0..n]);
    offset.* += n;
}

fn getString(buf: []const u8, offset: *usize, comptime max_len: usize, out: *[max_len]u8, out_len: *u8) ?void {
    if (offset.* >= buf.len) return null;
    const n = buf[offset.*];
    offset.* += 1;
    if (n > max_len) return null;
    if (offset.* + n > buf.len) return null;
    @memcpy(out[0..n], buf[offset.* .. offset.* + n]);
    offset.* += n;
    out_len.* = n;
}

pub const Cache = struct {
    allocator: std.mem.Allocator,
    /// Fixed-capacity slab; `entries[0..count]` are live.
    entries: []Entry,
    count: u32 = 0,
    dirty: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Cache {
        const entries = try allocator.alloc(Entry, max_entries);
        return .{ .allocator = allocator, .entries = entries };
    }

    pub fn deinit(self: *Cache) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn find(self: *Cache, url: []const u8) ?*Entry {
        const hash = urlHash(url);
        for (self.entries[0..self.count]) |*entry| {
            if (entry.url_hash == hash) return entry;
        }
        return null;
    }

    /// Replaces the entry for `entry.url_hash` in place, appends when there is
    /// room, or evicts the oldest record (by `cached_at_sec`) when full.
    pub fn upsert(self: *Cache, entry: Entry) void {
        for (self.entries[0..self.count]) |*slot| {
            if (slot.url_hash == entry.url_hash) {
                slot.* = entry;
                self.dirty = true;
                return;
            }
        }
        if (self.count < max_entries) {
            self.entries[self.count] = entry;
            self.count += 1;
            self.dirty = true;
            return;
        }
        var oldest: usize = 0;
        for (1..self.count) |i| {
            if (self.entries[i].cached_at_sec < self.entries[oldest].cached_at_sec) oldest = i;
        }
        self.entries[oldest] = entry;
        self.dirty = true;
    }

    /// Serializes the whole cache. `buf` must be at least
    /// `header_size + sum(entrySize)`.
    pub fn encode(self: *const Cache, buf: []u8) usize {
        var offset: usize = 0;
        @memcpy(buf[0..4], &magic);
        offset = 4;
        putLe(u16, buf, &offset, version);
        putLe(u16, buf, &offset, 0); // flags
        putLe(u32, buf, &offset, self.count);
        putLe(u32, buf, &offset, 0); // reserved
        for (self.entries[0..self.count]) |*entry| {
            putLe(u64, buf, &offset, entry.url_hash);
            putLe(i64, buf, &offset, entry.cached_at_sec);
            putLe(i64, buf, &offset, entry.expires_at_sec);
            @memcpy(buf[offset .. offset + 20], &entry.body_sha1);
            offset += 20;
            putString(buf, &offset, max_etag_len, entry.etagSlice());
            putString(buf, &offset, max_last_modified_len, entry.lastModifiedSlice());
        }
        return offset;
    }

    /// Decodes entries from `data`. Returns `false` on any structural problem
    /// (bad magic/version, truncation); the caller then keeps an empty cache.
    pub fn decode(self: *Cache, data: []const u8) bool {
        self.count = 0;
        if (data.len < header_size) return false;
        if (!std.mem.eql(u8, data[0..4], &magic)) return false;
        var offset: usize = 4;
        const file_version = getLe(u16, data, &offset) orelse return false;
        if (file_version != version) return false;
        _ = getLe(u16, data, &offset) orelse return false; // flags
        const count = getLe(u32, data, &offset) orelse return false;
        _ = getLe(u32, data, &offset) orelse return false; // reserved
        if (count > max_entries) return false;

        var i: u32 = 0;
        while (i < count) : (i += 1) {
            var entry = Entry{};
            entry.url_hash = getLe(u64, data, &offset) orelse return false;
            entry.cached_at_sec = getLe(i64, data, &offset) orelse return false;
            entry.expires_at_sec = getLe(i64, data, &offset) orelse return false;
            if (offset + 20 > data.len) return false;
            @memcpy(&entry.body_sha1, data[offset .. offset + 20]);
            offset += 20;
            getString(data, &offset, max_etag_len, &entry.etag, &entry.etag_len) orelse return false;
            getString(data, &offset, max_last_modified_len, &entry.last_modified, &entry.last_modified_len) orelse return false;
            self.entries[self.count] = entry;
            self.count += 1;
        }
        return true;
    }

    /// Loads the cache from `path`. A missing, truncated or corrupt file is
    /// silently an empty cache — never an error that could block a launch.
    pub fn load(allocator: std.mem.Allocator, path: []const u8) Cache {
        var cache = Cache.init(allocator) catch {
            return .{ .allocator = allocator, .entries = &.{}, .count = 0 };
        };
        const data = io_fs.cwd().readFileAlloc(allocator, path, 4 * 1024 * 1024) catch return cache;
        defer allocator.free(data);
        _ = cache.decode(data);
        return cache;
    }

    /// Atomically writes the cache: `<path>.tmp` → close →
    /// `MoveFileExW(REPLACE_EXISTING)`.
    pub fn save(self: *const Cache, path: []const u8) !void {
        var total: usize = header_size;
        for (self.entries[0..self.count]) |*entry| total += entrySize(entry);

        const buf = try self.allocator.alloc(u8, total);
        defer self.allocator.free(buf);
        const written = self.encode(buf);

        if (std.fs.path.dirname(path)) |parent| try io_fs.cwd().makePath(parent);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path});
        defer self.allocator.free(tmp_path);

        {
            const file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
            defer file.close();
            try file.writeAll(buf[0..written]);
        }
        try win_fs.moveReplace(tmp_path, path);
    }
};

// ---------------------------------------------------------------------------
// Conditional fetch
// ---------------------------------------------------------------------------

pub const FetchOptions = struct {
    force_refresh: bool = false,
};

pub const Outcome = enum {
    /// Served from the local file inside the freshness window (no network).
    cache_hit,
    /// Server answered 304; local file revalidated.
    not_modified,
    /// Full body downloaded (200) and published.
    downloaded,
};

pub const FetchResult = struct {
    outcome: Outcome,
    status: u16 = 0,
};

const MetaPlan = struct {
    fn onHead(head: scheduler.ResponseHead, ctx: ?*anyopaque) anyerror!void {
        _ = ctx;
        switch (head.status) {
            200, 304 => {},
            else => {
                if (head.status >= 500) return scheduler.Error.HttpServer;
                if (head.status == 404) return scheduler.Error.NotFound;
                return scheduler.Error.HttpStatus;
            },
        }
    }
};

fn nonEmptyFile(path: []const u8) bool {
    const stat = io_fs.cwd().statFile(path) catch return false;
    return stat.size > 0;
}

/// Fetches a mutable metadata file with ETag/304 support.
///
///   1. Fresh local copy inside the `max-age` window → `cache_hit`, zero
///      network.
///   2. Otherwise a conditional GET (`If-None-Match` / `If-Modified-Since`
///      from the sidecar entry): a `304` revalidates the local file (unless
///      the user deleted it — then it degrades to a full download), a `200`
///      atomically replaces it and updates the entry.
///
/// The cache is only marked dirty; the caller persists it once (`save`) when
/// done. The fetch itself never reports a stale/corrupt sidecar as an error —
/// unknown entries simply re-download.
pub fn fetchCachedMetadata(
    allocator: std.mem.Allocator,
    transport: scheduler.HttpTransport,
    cache: *Cache,
    url: []const u8,
    dest_path: []const u8,
    opts: FetchOptions,
    now_sec: i64,
) !FetchResult {
    var scratch_buf: [16 * 1024]u8 align(16) = undefined;
    var head_buf: [2048]u8 = undefined;

    if (std.fs.path.dirname(dest_path)) |parent| try io_fs.cwd().makePath(parent);

    const entry: ?*Entry = cache.find(url);

    if (!opts.force_refresh) {
        if (entry) |e| {
            if (e.expires_at_sec != 0 and e.expires_at_sec > now_sec and nonEmptyFile(dest_path)) {
                return .{ .outcome = .cache_hit };
            }
        }
    }

    var conditional = true;
    var attempts: u32 = 0;
    while (attempts < 2) : (attempts += 1) {
        const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{dest_path});
        defer allocator.free(tmp_path);

        var file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
        var file_open = true;
        defer if (file_open) file.close();
        errdefer io_fs.cwd().deleteFile(tmp_path) catch {};

        var req_opts = scheduler.RequestOpts{};
        if (conditional) {
            if (entry) |e| {
                if (e.etag_len > 0) req_opts.if_none_match = e.etagSlice();
                if (e.last_modified_len > 0) req_opts.if_modified_since = e.lastModifiedSlice();
            }
        }

        var sink = scheduler.FileSink{
            .file = file,
            .hasher = std.crypto.hash.Sha1.init(.{}),
            .scratch = &scratch_buf,
            .ctx = .{},
        };
        const req = scheduler.FetchRequest{
            .url = url,
            .opts = req_opts,
            .header_scratch = &head_buf,
            .on_head = MetaPlan.onHead,
            .on_head_ctx = null,
        };

        const head = transport.fetch(&req, &sink) catch |err| {
            io_fs.cwd().deleteFile(tmp_path) catch {};
            return err;
        };
        if (sink.failure) |f| {
            io_fs.cwd().deleteFile(tmp_path) catch {};
            return f;
        }

        switch (head.status) {
            304 => {
                io_fs.cwd().deleteFile(tmp_path) catch {};
                if (conditional and nonEmptyFile(dest_path)) {
                    if (entry) |e| {
                        e.cached_at_sec = now_sec;
                        if (head.max_age_sec) |ma| e.expires_at_sec = now_sec + @as(i64, ma);
                        cache.dirty = true;
                    }
                    return .{ .outcome = .not_modified, .status = 304 };
                }
                // Local file vanished or the server 304'd unconditionally:
                // fall through to a full download.
                conditional = false;
                continue;
            },
            200 => {
                var digest: [20]u8 = undefined;
                sink.hasher.final(&digest);
                try download_verify(allocator, &file, &file_open, tmp_path, dest_path, sink.bytes_written);

                var new_entry = Entry{
                    .url_hash = urlHash(url),
                    .cached_at_sec = now_sec,
                    .expires_at_sec = if (head.max_age_sec) |ma| now_sec + @as(i64, ma) else 0,
                    .body_sha1 = digest,
                };
                setString(&new_entry.etag, &new_entry.etag_len, max_etag_len, head.etag);
                setString(&new_entry.last_modified, &new_entry.last_modified_len, max_last_modified_len, head.last_modified);
                cache.upsert(new_entry);
                cache.dirty = true;
                return .{ .outcome = .downloaded, .status = 200 };
            },
            else => {
                io_fs.cwd().deleteFile(tmp_path) catch {};
                return scheduler.Error.HttpStatus;
            },
        }
    }
    return scheduler.Error.HttpStatus;
}

/// Small local helper: close + atomic replace (same discipline as the
/// scheduler's `verifyAndPublish`, minus checksum expectations — mutable
/// metadata has no published SHA-1 by definition).
fn download_verify(
    allocator: std.mem.Allocator,
    file: *io_fs.File,
    file_open: *bool,
    tmp_path: []const u8,
    dest_path: []const u8,
    bytes_written: u64,
) !void {
    _ = allocator;
    if (bytes_written == 0) return scheduler.Error.ShortRead; // a 200 with no body is a bad answer
    file.close();
    file_open.* = false;
    try win_fs.moveReplace(tmp_path, dest_path);
}

fn setString(out: []u8, out_len: *u8, comptime max_len: usize, text: []const u8) void {
    const n: u8 = @intCast(@min(text.len, @min(max_len, out.len)));
    @memcpy(out[0..n], text[0..n]);
    out_len.* = n;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const meta_testing = struct {
    const body = "hello metadata";

    fn sha1Of(data: []const u8) [20]u8 {
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(data, &digest, .{});
        return digest;
    }
};

const MetaMock = struct {
    allocator: std.mem.Allocator,
    body: []const u8,
    status: u16 = 200,
    etag: []const u8 = "\"v1\"",
    last_modified: []const u8 = "Wed, 21 Oct 2015 07:28:00 GMT",
    max_age_sec: ?u32 = 3600,
    seen_if_none_match: ?[]u8 = null,
    seen_if_modified_since: ?[]u8 = null,
    request_count: usize = 0,

    fn fetchVtable(ptr: *anyopaque, req: *const scheduler.FetchRequest, sink: *scheduler.FileSink) anyerror!scheduler.ResponseHead {
        const self: *MetaMock = @ptrCast(@alignCast(ptr));
        self.request_count += 1;
        if (req.opts.if_none_match.len > 0) self.seen_if_none_match = try self.allocator.dupe(u8, req.opts.if_none_match);
        if (req.opts.if_modified_since.len > 0) self.seen_if_modified_since = try self.allocator.dupe(u8, req.opts.if_modified_since);

        const head = scheduler.ResponseHead{
            .status = self.status,
            .etag = self.etag,
            .last_modified = self.last_modified,
            .max_age_sec = self.max_age_sec,
            .content_length = self.body.len,
        };
        if (req.on_head) |on_head| try on_head(head, req.on_head_ctx);
        if (self.status == 304) return head;

        try sink.write(self.body);
        return head;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *MetaMock = @ptrCast(@alignCast(ptr));
        _ = allocator;
        if (self.seen_if_none_match) |s| self.allocator.free(s);
        if (self.seen_if_modified_since) |s| self.allocator.free(s);
    }

    fn transport(self: *MetaMock) scheduler.HttpTransport {
        return .{ .ptr = self, .fetchFn = fetchVtable, .deinitFn = deinitVtable };
    }

    fn deinit(self: *MetaMock) void {
        if (self.seen_if_none_match) |s| self.allocator.free(s);
        if (self.seen_if_modified_since) |s| self.allocator.free(s);
    }
};

test "entry encode/decode roundtrip" {
    const a = testing.allocator;
    var cache = try Cache.init(a);
    defer cache.deinit();

    var entry = Entry{
        .url_hash = urlHash("https://piston-meta.mojang.com/v1/packages/x/34.json"),
        .cached_at_sec = 1_700_000_000,
        .expires_at_sec = 1_700_014_400,
        .body_sha1 = meta_testing.sha1Of("x"),
    };
    setString(&entry.etag, &entry.etag_len, max_etag_len, "\"abc-123\"");
    setString(&entry.last_modified, &entry.last_modified_len, max_last_modified_len, "Thu, 01 Jan 2026 00:00:00 GMT");
    cache.upsert(entry);

    var buf: [4096]u8 = undefined;
    const written = cache.encode(&buf);

    var restored = try Cache.init(a);
    defer restored.deinit();
    try testing.expect(restored.decode(buf[0..written]));
    try testing.expectEqual(@as(u32, 1), restored.count);

    const got = restored.find("https://piston-meta.mojang.com/v1/packages/x/34.json").?;
    try testing.expectEqual(entry.url_hash, got.url_hash);
    try testing.expectEqual(entry.cached_at_sec, got.cached_at_sec);
    try testing.expectEqual(entry.expires_at_sec, got.expires_at_sec);
    try testing.expectEqualSlices(u8, &entry.body_sha1, &got.body_sha1);
    try testing.expectEqualStrings("\"abc-123\"", got.etagSlice());
    try testing.expectEqualStrings("Thu, 01 Jan 2026 00:00:00 GMT", got.lastModifiedSlice());
}

test "decode rejects bad magic, versions and truncated data" {
    const a = testing.allocator;
    var cache = try Cache.init(a);
    defer cache.deinit();

    try testing.expect(!cache.decode("nope"));
    const zeros = [4]u8{ 0, 0, 0, 0 };
    try testing.expect(!cache.decode(&zeros));
    // Truncated header.
    try testing.expect(!cache.decode(&[_]u8{ 'H', 'M', 'C', '1', 1, 0 }));
    // Header claims 3 entries but the body is missing.
    var truncated: [header_size]u8 = undefined;
    var offset: usize = 0;
    @memcpy(truncated[0..4], &magic);
    offset = 4;
    putLe(u16, &truncated, &offset, version);
    putLe(u16, &truncated, &offset, 0);
    putLe(u32, &truncated, &offset, 3);
    putLe(u32, &truncated, &offset, 0);
    try testing.expect(!cache.decode(&truncated));
    try testing.expectEqual(@as(u32, 0), cache.count);
}

test "upsert replaces, appends and evicts the oldest beyond capacity" {
    const a = testing.allocator;
    var cache = try Cache.init(a);
    defer cache.deinit();

    // Fill to capacity with staggered ages.
    for (0..max_entries) |i| {
        var buf: [64]u8 = undefined;
        const url = std.fmt.bufPrint(&buf, "url-{d}", .{i}) catch unreachable;
        cache.upsert(.{
            .url_hash = urlHash(url),
            .cached_at_sec = @intCast(i),
        });
    }
    try testing.expectEqual(@as(u32, max_entries), cache.count);

    // Replacing an existing URL must not grow the table.
    var replace_buf: [64]u8 = undefined;
    const replace_url = std.fmt.bufPrint(&replace_buf, "url-{d}", .{7}) catch unreachable;
    cache.upsert(.{ .url_hash = urlHash(replace_url), .cached_at_sec = 9_999 });
    try testing.expectEqual(@as(u32, max_entries), cache.count);
    try testing.expectEqual(@as(i64, 9_999), cache.find(replace_url).?.cached_at_sec);

    // One more insert evicts the oldest remaining entry (url-0, age 0 — but
    // url-0 was replaced? No: url-7 was replaced, so url-0 is still oldest).
    cache.upsert(.{ .url_hash = urlHash("brand-new"), .cached_at_sec = 10_000 });
    try testing.expectEqual(@as(u32, max_entries), cache.count);
    var oldest_buf: [64]u8 = undefined;
    const oldest_url = std.fmt.bufPrint(&oldest_buf, "url-{d}", .{0}) catch unreachable;
    try testing.expect(cache.find(oldest_url) == null);
    try testing.expect(cache.find("brand-new") != null);
}

test "save/load roundtrip and atomic overwrite" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "cache", "http_meta.bin" });
    defer a.free(path);

    {
        var cache = try Cache.init(a);
        defer cache.deinit();
        cache.upsert(.{
            .url_hash = urlHash("https://example.com/manifest.json"),
            .cached_at_sec = 42,
            .expires_at_sec = 4200,
            .body_sha1 = meta_testing.sha1Of("payload"),
        });
        cache.upsert(.{
            .url_hash = urlHash("https://example.com/index.json"),
            .cached_at_sec = 7,
        });
        cache.dirty = true;
        try cache.save(path);
    }

    var loaded = Cache.load(a, path);
    defer loaded.deinit();
    try testing.expectEqual(@as(u32, 2), loaded.count);
    try testing.expect(!loaded.dirty);
    const found = loaded.find("https://example.com/manifest.json").?;
    try testing.expectEqual(@as(i64, 42), found.cached_at_sec);
    try testing.expectEqualSlices(u8, &meta_testing.sha1Of("payload"), &found.body_sha1);

    // A second save overwrites the old file atomically.
    loaded.upsert(.{ .url_hash = urlHash("https://example.com/third.json") });
    try loaded.save(path);
    var reloaded = Cache.load(a, path);
    defer reloaded.deinit();
    try testing.expectEqual(@as(u32, 3), reloaded.count);
}

test "load silently returns an empty cache for missing or corrupt files" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const missing_path = try std.fs.path.join(a, &.{ root, "missing", "http_meta.bin" });
    defer a.free(missing_path);
    var missing = Cache.load(a, missing_path);
    defer missing.deinit();
    try testing.expectEqual(@as(u32, 0), missing.count);

    const path = try std.fs.path.join(a, &.{ root, "cache", "http_meta.bin" });
    defer a.free(path);
    try io_fs.cwd().makePath(std.fs.path.dirname(path).?);
    try io_fs.cwd().writeFile(.{ .sub_path = path, .data = "this is not HMC1" });
    var corrupt = Cache.load(a, path);
    defer corrupt.deinit();
    try testing.expectEqual(@as(u32, 0), corrupt.count);
}

test "fetchCachedMetadata: fresh local copy hits with zero network" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const dest = try std.fs.path.join(a, &.{ root, "manifest.json" });
    defer a.free(dest);
    const url = "https://piston-meta.mojang.com/v1/packages/x/34.json";

    var cache = try Cache.init(a);
    defer cache.deinit();
    cache.upsert(.{
        .url_hash = urlHash(url),
        .cached_at_sec = 1000,
        .expires_at_sec = 4600,
    });
    try io_fs.cwd().writeFile(.{ .sub_path = dest, .data = meta_testing.body });

    var mock = MetaMock{ .allocator = a, .body = meta_testing.body };
    defer mock.deinit();

    const result = try fetchCachedMetadata(a, mock.transport(), &cache, url, dest, .{}, 2000);
    try testing.expectEqual(Outcome.cache_hit, result.outcome);
    try testing.expectEqual(@as(usize, 0), mock.request_count);
}

test "fetchCachedMetadata: expired entry revalidates with If-None-Match and gets 304" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const dest = try std.fs.path.join(a, &.{ root, "manifest.json" });
    defer a.free(dest);
    const url = "https://piston-meta.mojang.com/v1/packages/x/34.json";

    var cache = try Cache.init(a);
    defer cache.deinit();
    var entry = Entry{
        .url_hash = urlHash(url),
        .cached_at_sec = 1000,
        .expires_at_sec = 2000, // expired by now_sec = 3000
    };
    setString(&entry.etag, &entry.etag_len, max_etag_len, "\"v1\"");
    setString(&entry.last_modified, &entry.last_modified_len, max_last_modified_len, "Wed, 21 Oct 2015 07:28:00 GMT");
    cache.upsert(entry);
    try io_fs.cwd().writeFile(.{ .sub_path = dest, .data = meta_testing.body });

    var mock = MetaMock{ .allocator = a, .body = meta_testing.body, .status = 304, .max_age_sec = 7200 };
    defer mock.deinit();

    const result = try fetchCachedMetadata(a, mock.transport(), &cache, url, dest, .{}, 3000);
    try testing.expectEqual(Outcome.not_modified, result.outcome);
    try testing.expectEqual(@as(u16, 304), result.status);
    try testing.expectEqualStrings("\"v1\"", mock.seen_if_none_match.?);
    try testing.expectEqualStrings("Wed, 21 Oct 2015 07:28:00 GMT", mock.seen_if_modified_since.?);
    // Freshness was refreshed inside the revalidation window.
    const updated = cache.find(url).?;
    try testing.expectEqual(@as(i64, 3000), updated.cached_at_sec);
    try testing.expectEqual(@as(i64, 3000 + 7200), updated.expires_at_sec);
    try testing.expect(cache.dirty);
    // Local file untouched.
    const local = try io_fs.cwd().readFileAlloc(a, dest, 1024);
    defer a.free(local);
    try testing.expectEqualStrings(meta_testing.body, local);
    // No .tmp leftover.
    const tmp_path = try std.fmt.allocPrint(a, "{s}.tmp", .{dest});
    defer a.free(tmp_path);
    try testing.expectError(error.FileNotFound, io_fs.cwd().statFile(tmp_path));
}

test "fetchCachedMetadata: a 304 with the local file missing degrades to a full download" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const dest = try std.fs.path.join(a, &.{ root, "index.json" });
    defer a.free(dest);
    const url = "https://piston-meta.mojang.com/v1/packages/y/35.json";

    var cache = try Cache.init(a);
    defer cache.deinit();
    var seed_entry = Entry{
        .url_hash = urlHash(url),
        .cached_at_sec = 1000,
        .expires_at_sec = 2000, // expired by now_sec = 3000
    };
    setString(&seed_entry.etag, &seed_entry.etag_len, max_etag_len, "\"v1\"");
    cache.upsert(seed_entry);

    // Mock: 304 on the conditional request, 200 on the unconditional retry.
    const TwoPhaseMock = struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        first: MetaMock,
        second: MetaMock,
        call: usize = 0,

        fn fetchVtable(ptr: *anyopaque, req: *const scheduler.FetchRequest, sink: *scheduler.FileSink) anyerror!scheduler.ResponseHead {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.call += 1;
            if (self.call == 1) return MetaMock.fetchVtable(&self.first, req, sink);
            return MetaMock.fetchVtable(&self.second, req, sink);
        }
        fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            _ = allocator;
            if (self.first.seen_if_none_match) |s| self.allocator.free(s);
            if (self.first.seen_if_modified_since) |s| self.allocator.free(s);
            if (self.second.seen_if_none_match) |s| self.allocator.free(s);
            if (self.second.seen_if_modified_since) |s| self.allocator.free(s);
        }
        fn transport(self: *Self) scheduler.HttpTransport {
            return .{ .ptr = self, .fetchFn = fetchVtable, .deinitFn = deinitVtable };
        }

        fn deinit(self: *Self) void {
            if (self.first.seen_if_none_match) |s| self.allocator.free(s);
            if (self.first.seen_if_modified_since) |s| self.allocator.free(s);
            if (self.second.seen_if_none_match) |s| self.allocator.free(s);
            if (self.second.seen_if_modified_since) |s| self.allocator.free(s);
        }
    };

    const first = MetaMock{ .allocator = a, .body = meta_testing.body, .status = 304, .max_age_sec = null };
    const second = MetaMock{ .allocator = a, .body = meta_testing.body, .status = 200, .max_age_sec = 600 };
    var mock = TwoPhaseMock{ .allocator = a, .first = first, .second = second };
    defer mock.deinit();

    const result = try fetchCachedMetadata(a, mock.transport(), &cache, url, dest, .{}, 3000);
    try testing.expectEqual(Outcome.downloaded, result.outcome);
    try testing.expectEqual(@as(usize, 2), mock.call);
    // First request was conditional, second was not.
    try testing.expect(mock.first.seen_if_none_match != null);
    try testing.expect(mock.second.seen_if_none_match == null);
    // Body landed and the entry was updated with a 200's max-age.
    const local = try io_fs.cwd().readFileAlloc(a, dest, 1024);
    defer a.free(local);
    try testing.expectEqualStrings(meta_testing.body, local);
    const updated = cache.find(url).?;
    try testing.expectEqual(@as(i64, 3000 + 600), updated.expires_at_sec);
    try testing.expectEqualSlices(u8, &meta_testing.sha1Of(meta_testing.body), &updated.body_sha1);
}

test "fetchCachedMetadata: a 200 response atomically updates body and entry" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const dest = try std.fs.path.join(a, &.{ root, "manifest.json" });
    defer a.free(dest);
    const url = "https://piston-meta.mojang.com/v1/packages/z/36.json";

    // A stale old file at the destination must be replaced wholesale.
    try io_fs.cwd().writeFile(.{ .sub_path = dest, .data = "stale" });

    var cache = try Cache.init(a);
    defer cache.deinit();

    var mock = MetaMock{ .allocator = a, .body = meta_testing.body, .max_age_sec = null };
    defer mock.deinit();

    const result = try fetchCachedMetadata(a, mock.transport(), &cache, url, dest, .{ .force_refresh = true }, 5000);
    try testing.expectEqual(Outcome.downloaded, result.outcome);
    const local = try io_fs.cwd().readFileAlloc(a, dest, 1024);
    defer a.free(local);
    try testing.expectEqualStrings(meta_testing.body, local);

    const updated = cache.find(url).?;
    try testing.expectEqual(@as(i64, 0), updated.expires_at_sec); // no max-age → revalidate next time
    try testing.expectEqualSlices(u8, &meta_testing.sha1Of(meta_testing.body), &updated.body_sha1);
    try testing.expectEqualStrings("\"v1\"", updated.etagSlice());
    try testing.expect(cache.dirty);
}
