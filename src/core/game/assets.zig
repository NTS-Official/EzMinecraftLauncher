//! Streaming asset indexes retain one compact entry per logical name. Downloads
//! are distinct by SHA-1, but legacy mirrors must materialize every alias.

const std = @import("std");
const builtin = @import("builtin");
const core_io = @import("../base/io.zig");
const io_fs = @import("../base/io_fs.zig");
const win_fs = @import("../base/win_fs.zig");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
    OutOfMemory,
    ConflictingAssetSize,
    AssetSizeMismatch,
    InvalidAssetPath,
    InvalidPathedIndex,
};

/// One content-addressed asset: 24 bytes, no strings attached.
pub const AssetEntry = struct {
    /// Raw SHA-1 of the file content, as decoded from the index's 40 hex
    /// characters.
    hash: [20]u8,
    size: u32,

    /// The hash as 40 lowercase hex characters; `buf` must be exactly 40 long.
    pub fn hexHash(self: AssetEntry, buf: *[40]u8) []const u8 {
        const hex = "0123456789abcdef";
        for (self.hash, 0..) |byte, i| {
            buf[i * 2] = hex[byte >> 4];
            buf[i * 2 + 1] = hex[byte & 0x0f];
        }
        return buf[0..40];
    }

    /// `"xx/<40 hex>"` — the object's location relative to `assets/objects`,
    /// using `/` separators so the same string doubles as the tail of the
    /// download URL. `buf` must be at least 43 long.
    pub fn relPath(self: AssetEntry, buf: *[43]u8) []const u8 {
        _ = self.hexHash(buf[3..43]);
        const hex_first = self.hash[0];
        buf[0] = "0123456789abcdef"[hex_first >> 4];
        buf[1] = "0123456789abcdef"[hex_first & 0x0f];
        buf[2] = '/';
        return buf[0..43];
    }
};

comptime {
    // The whole point of the compact layout: 20 hash bytes + 4 size bytes,
    // no padding, nothing else.
    std.debug.assert(@sizeOf(AssetEntry) == 24);
}

pub const Index = struct {
    objects: []const AssetEntry = &.{},
    /// Independent layout flags; neither is implied by the other.
    is_virtual: bool = false,
    map_to_resources: bool = false,

    /// Logical bytes, including aliases. Sum collectMissing for download progress.
    pub fn totalBytes(self: Index) u64 {
        var sum: u64 = 0;
        for (self.objects) |object| sum +|= object.size;
        return sum;
    }
};

/// Decodes a 40-character hex SHA-1 string into its 20 raw bytes.
pub fn decodeHexSha1(text: []const u8) ?[20]u8 {
    if (text.len != 40) return null;
    var out: [20]u8 = undefined;
    for (0..20) |i| {
        const hi = hexNibble(text[i * 2]) orelse return null;
        const lo = hexNibble(text[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Streaming parse
// ---------------------------------------------------------------------------

const ParseError = std.json.Scanner.NextError || std.json.Scanner.AllocError || Error;

fn indexError(err: ParseError) Error {
    return switch (err) {
        error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => Error.WrongType,
        else => |e| e,
    };
}

fn readBool(scanner: *std.json.Scanner) ParseError!bool {
    switch (try scanner.peekNextTokenType()) {
        .true, .false => return try scanner.next() == .true,
        else => {
            try scanner.skipValue();
            return false;
        },
    }
}

/// Keys borrow the input unless the scanner had to unescape them.
fn readKey(arena: std.mem.Allocator, scanner: *std.json.Scanner) ParseError!?[]const u8 {
    return switch (try scanner.nextAllocMax(arena, .alloc_if_needed, 65536)) {
        .object_end => null,
        .string, .allocated_string => |s| s,
        else => Error.WrongType,
    };
}

/// Keep duplicate hashes here: old clients still need every logical path.
fn parseObjects(
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    objects: *std.ArrayList(AssetEntry),
    paths: ?*std.ArrayList([]const u8),
) ParseError!void {
    if (try scanner.next() != .object_begin) return Error.NotAnObject;
    while (try readKey(arena, scanner)) |key| {
        if (try scanner.peekNextTokenType() != .object_begin) {
            try scanner.skipValue();
            continue;
        }
        _ = try scanner.next();
        const entry = try parseEntry(arena, scanner) orelse continue;
        try objects.append(arena, entry);
        if (paths) |store| try store.append(arena, try arena.dupe(u8, key));
    }
}

/// Consume the whole entry even if one of its fields is malformed, so the
/// next accepted entry stays aligned with its path.
fn parseEntry(arena: std.mem.Allocator, scanner: *std.json.Scanner) ParseError!?AssetEntry {
    var hash: ?[20]u8 = null;
    var size: ?u32 = null;
    while (try readKey(arena, scanner)) |key| {
        const kind = try scanner.peekNextTokenType();
        if (kind == .string and std.mem.eql(u8, key, "hash")) {
            hash = switch (try scanner.nextAllocMax(arena, .alloc_if_needed, 4096)) {
                .string, .allocated_string => |s| decodeHexSha1(s),
                else => return Error.WrongType,
            };
        } else if (kind == .number and std.mem.eql(u8, key, "size")) {
            size = switch (try scanner.nextAllocMax(arena, .alloc_if_needed, 64)) {
                .number, .allocated_number => |s| std.fmt.parseInt(u32, s, 10) catch null,
                else => return Error.WrongType,
            };
        } else {
            try scanner.skipValue();
        }
    }
    return .{ .hash = hash orelse return null, .size = size orelse return null };
}

/// Parses an asset index. All returned memory lives in `arena`; nothing from
/// the JSON DOM survives — logical path keys are discarded, and each object
/// shrinks to a 24-byte `AssetEntry`.
pub fn parse(arena: std.mem.Allocator, json_bytes: []const u8) !Index {
    const result = parseInternal(arena, json_bytes, .discard) catch |err| return indexError(err);
    return result.index;
}

/// A parsed index plus the logical path of every entry, for legacy virtual
/// reconstruction. `paths.len == index.objects.len` always.
pub const PathedIndex = struct {
    index: Index,
    paths: []const []const u8,
};

/// Like `parse`, but copies the logical paths into the arena for legacy mirrors.
pub fn parseWithPathedObjects(arena: std.mem.Allocator, json_bytes: []const u8) !PathedIndex {
    return parseInternal(arena, json_bytes, .retain) catch |err| return indexError(err);
}

fn parseInternal(arena: std.mem.Allocator, json_bytes: []const u8, path_mode: enum { discard, retain }) ParseError!PathedIndex {
    var scanner = std.json.Scanner.initCompleteInput(arena, json_bytes);
    defer scanner.deinit();

    if (try scanner.next() != .object_begin) return Error.NotAnObject;

    var is_virtual = false;
    var map_to_resources = false;
    var have_objects = false;
    // Official indexes average about 100 bytes per entry. Avoid leaving a
    // chain of progressively larger arrays in the caller's arena.
    const estimate = @min(json_bytes.len / 96, 16 * 1024);
    var objects = try std.ArrayList(AssetEntry).initCapacity(arena, estimate);
    errdefer objects.deinit(arena);
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(arena);
    if (path_mode == .retain) try paths.ensureTotalCapacityPrecise(arena, estimate);

    while (try readKey(arena, &scanner)) |key| {
        if (std.mem.eql(u8, key, "objects")) {
            if (have_objects) return Error.WrongType;
            have_objects = true;
            try parseObjects(arena, &scanner, &objects, if (path_mode == .retain) &paths else null);
        } else if (std.mem.eql(u8, key, "virtual")) {
            is_virtual = try readBool(&scanner);
        } else if (std.mem.eql(u8, key, "map_to_resources")) {
            map_to_resources = try readBool(&scanner);
        } else {
            try scanner.skipValue();
        }
    }

    if (try scanner.next() != .end_of_document) return Error.WrongType;

    if (!have_objects) return Error.MissingField;

    const entries = try objects.toOwnedSlice(arena);
    errdefer arena.free(entries);
    return .{
        .index = .{
            .objects = entries,
            .is_virtual = is_virtual,
            .map_to_resources = map_to_resources,
        },
        .paths = try paths.toOwnedSlice(arena),
    };
}

// ---------------------------------------------------------------------------
// Legacy virtual / map_to_resources reconstruction
// ---------------------------------------------------------------------------

pub const ReconstructResult = struct {
    /// Files copied into `virtual_dir`.
    virtual: usize = 0,
    /// Files copied into `resources_dir` (`map_to_resources` only).
    resources: usize = 0,
    /// Matching files across both enabled trees, counted per destination.
    up_to_date: usize = 0,
};

/// Mirror each safe logical name into the enabled trees. A null resources
/// directory opts out of that tree. Matching sizes are trusted; a missing or
/// truncated source fails the copy without replacing the previous destination.
pub fn reconstructLegacy(
    _: std.mem.Allocator,
    pathed: PathedIndex,
    objects_root: []const u8,
    virtual_dir: []const u8,
    resources_dir: ?[]const u8,
) !ReconstructResult {
    if (pathed.paths.len != pathed.index.objects.len) return Error.InvalidPathedIndex;
    if (pathed.paths.len == 0) return .{};
    var result: ReconstructResult = .{};
    const targets = [_]struct { path: ?[]const u8, copies: *usize }{
        .{ .path = if (pathed.index.is_virtual) virtual_dir else null, .copies = &result.virtual },
        .{ .path = if (pathed.index.map_to_resources) resources_dir else null, .copies = &result.resources },
    };
    const io = core_io.get();
    for (targets) |target| {
        const path = target.path orelse continue;
        const objects = try openAssetDir(io, .cwd(), objects_root, .objects);
        defer objects.close(io);
        const mirror = try openAssetDir(io, .cwd(), path, .mirror);
        defer mirror.close(io);
        for (pathed.index.objects, pathed.paths) |entry, name| {
            if (!isSafeLogicalPath(name)) continue;
            switch (try copyLegacyAsset(io, objects, mirror, name, entry)) {
                .copied => target.copies.* += 1,
                .current => result.up_to_date += 1,
            }
        }
    }
    return result;
}

/// The index uses '/' on every host. Reject aliases that Windows normalizes
/// to a different name, a parent directory, an alternate stream or a device.
fn isSafeLogicalPath(path: []const u8) bool {
    for (path) |c| switch (c) {
        0...31, '\\', ':', '<', '>', '"', '|', '?', '*' => return false,
        else => {},
    };
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
        const stem = std.mem.trimEnd(u8, part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len], " ");
        for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
            if (std.ascii.eqlIgnoreCase(stem, device)) return false;
        }
        if (stem.len < 4) continue;
        if (!std.ascii.eqlIgnoreCase(stem[0..3], "COM") and !std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) continue;
        if (stem.len == 4 and std.ascii.isDigit(stem[3])) return false;
        for ([_][]const u8{ "¹", "²", "³" }) |digit| {
            if (std.mem.eql(u8, stem[3..], digit)) return false;
        }
    }
    return true;
}

fn openAssetDir(io: std.Io, parent: std.Io.Dir, name: []const u8, tree: enum { objects, mirror }) !std.Io.Dir {
    const options: std.Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    const dir = switch (tree) {
        .objects => try parent.openDir(io, name, options),
        .mirror => try parent.createDirPathOpen(io, name, .{ .open_options = options }),
    };
    errdefer dir.close(io);
    // Windows can return the junction itself when following is disabled.
    if (builtin.target.os.tag == .windows and (try dir.stat(io)).kind != .directory) return Error.InvalidAssetPath;
    return dir;
}

fn copyLegacyAsset(io: std.Io, objects: std.Io.Dir, mirror: std.Io.Dir, name: []const u8, entry: AssetEntry) !enum { copied, current } {
    // Resolve untrusted components one handle at a time so an intermediate
    // symlink cannot redirect a write outside the selected mirror.
    var parent: ?std.Io.Dir = null;
    defer if (parent) |dir| dir.close(io);
    var leaf = name;
    while (std.mem.cutScalar(u8, leaf, '/')) |split| {
        const next = try openAssetDir(io, parent orelse mirror, split[0], .mirror);
        if (parent) |dir| dir.close(io);
        parent = next;
        leaf = split[1];
    }
    const dest = parent orelse mirror;
    if (dest.statFile(io, leaf, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind != .file) return Error.InvalidAssetPath;
        if (stat.size == entry.size) return .current;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var buf: [40]u8 = undefined;
    const hash = entry.hexHash(&buf);
    const bucket = try openAssetDir(io, objects, hash[0..2], .objects);
    defer bucket.close(io);
    const source = try bucket.openFile(io, hash, .{ .follow_symlinks = false });
    defer source.close(io);
    const stat = try source.stat(io);
    if (stat.kind != .file) return Error.InvalidAssetPath;
    if (stat.size != entry.size) return Error.AssetSizeMismatch;

    var temp = try dest.createFileAtomic(io, leaf, .{ .replace = true });
    defer temp.deinit(io);
    var reader: std.Io.File.Reader = .initSize(source, io, &.{}, stat.size);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = temp.file.writer(io, &buffer);
    const copied = writer.interface.sendFileAll(&reader, .limited(entry.size)) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.ReadFailed,
        error.WriteFailed => return writer.err orelse error.WriteFailed,
    };
    if (copied != entry.size) return Error.AssetSizeMismatch;
    try writer.flush();
    try temp.replace(io);
    return .copied;
}

// ---------------------------------------------------------------------------
// Bucket scan
// ---------------------------------------------------------------------------

pub const Missing = AssetEntry;

/// Caller owns one entry per absent or wrong-sized SHA-1, in first-seen
/// order. Reject conflicting sizes before starting any downloads. Each
/// referenced bucket is scanned once, with scratch space reused between scans.
pub fn collectMissing(
    allocator: std.mem.Allocator,
    index: Index,
    objects_root: []const u8,
) ![]const AssetEntry {
    const Expected = struct { size: u32, present: bool = false };
    var expected: std.array_hash_map.Auto([20]u8, Expected) = .empty;
    defer expected.deinit(allocator);
    try expected.ensureTotalCapacity(allocator, index.objects.len);
    var referenced: [256]bool = @splat(false);
    for (index.objects) |entry| {
        const slot = expected.getOrPutAssumeCapacity(entry.hash);
        if (slot.found_existing) {
            if (slot.value_ptr.size != entry.size) return Error.ConflictingAssetSize;
            continue;
        }
        slot.value_ptr.* = .{ .size = entry.size };
        referenced[entry.hash[0]] = true;
    }

    var disk: win_fs.DiskMap = .empty;
    defer disk.deinit(allocator);
    var absent = expected.count();
    var bucket_buf: [2048]u8 = undefined;
    for (referenced, 0..) |used, bucket| {
        if (!used) continue;
        disk.clearRetainingCapacity();
        const path = std.mem.print(&bucket_buf, "{s}/{x:0>2}", .{ objects_root, bucket }) catch return error.NameTooLong;
        const scan = if (builtin.target.os.tag == .windows) win_fs.scanHexBucket else scanHexBucketPortable;
        scan(allocator, path, &disk) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        var files = disk.iterator();
        while (files.next()) |file| {
            const hash = file.key_ptr.*;
            if (hash[0] != bucket) continue;
            const want = expected.getPtr(hash) orelse continue;
            if (want.size != file.value_ptr.*) continue;
            want.present = true;
            absent -= 1;
        }
    }

    const missing = try allocator.alloc(AssetEntry, absent);
    var n: usize = 0;
    for (expected.keys(), expected.values()) |hash, want| {
        if (want.present) continue;
        missing[n] = .{ .hash = hash, .size = want.size };
        n += 1;
    }
    return missing;
}

fn scanHexBucketPortable(allocator: std.mem.Allocator, path: []const u8, disk: *win_fs.DiskMap) !void {
    const io = core_io.get();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const hash = win_fs.hexNameToHash(u8, entry.name) orelse continue;
        // The actual object path is lowercase on case-sensitive filesystems.
        if (!std.mem.eql(u8, entry.name, &std.fmt.bytesToHex(hash, .lower))) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind == .file) try win_fs.recordEntry(allocator, disk, hash, stat.size);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const sample_index =
    \\{
    \\  "objects": {
    \\    "minecraft/sounds/a.ogg": { "hash": "aabbccddeeff00112233445566778899aabbccdd", "size": 10 },
    \\    "minecraft/sounds/b.ogg": { "hash": "eeff00112233445566778899aabbccddeeff0011", "size": 20 }
    \\  }
    \\}
;

test "AssetEntry is exactly 24 bytes with no padding" {
    try testing.expectEqual(@as(usize, 24), @sizeOf(AssetEntry));
}

test "hexHash and relPath format without heap allocation" {
    const entry = AssetEntry{
        .hash = decodeHexSha1("aabbccddeeff00112233445566778899aabbccdd").?,
        .size = 7,
    };

    var hex_buf: [40]u8 = undefined;
    try testing.expectEqualStrings("aabbccddeeff00112233445566778899aabbccdd", entry.hexHash(&hex_buf));

    var rel_buf: [43]u8 = undefined;
    try testing.expectEqualStrings("aa/aabbccddeeff00112233445566778899aabbccdd", entry.relPath(&rel_buf));
}

test "decodeHexSha1 accepts 40 hex characters only" {
    try testing.expect(decodeHexSha1("aabbccddeeff00112233445566778899aabbccdd") != null);
    try testing.expect(decodeHexSha1("AABBCCDDEEFF00112233445566778899AABBCCDD") != null);
    try testing.expect(decodeHexSha1("aabbccdd") == null); // too short
    try testing.expect(decodeHexSha1("aabbccddeeff00112233445566778899aabbcczz") == null); // not hex
    try testing.expect(decodeHexSha1("aabbccddeeff00112233445566778899aabbccdg") == null); // 'g' is not hex
}

test "parse reads object hashes and sizes, discarding path keys" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const index = try parse(arena_state.allocator(), sample_index);
    try testing.expectEqual(@as(usize, 2), index.objects.len);
    try testing.expectEqual(@as(u64, 30), index.totalBytes());
    try testing.expect(!index.is_virtual);
    try testing.expect(!index.map_to_resources);
    try testing.expectEqualStrings(
        "aabbccddeeff00112233445566778899aabbccdd",
        &std.fmt.bytesToHex(index.objects[0].hash, .lower),
    );
}

test "parse tolerates keys in any order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const json =
        \\{
        \\  "objects": { "a": { "hash": "00112233445566778899aabbccddeeff00112233", "size": 1 } },
        \\  "virtual": true,
        \\  "map_to_resources": true
        \\}
    ;
    const index = try parse(arena_state.allocator(), json);
    try testing.expect(index.is_virtual);
    try testing.expect(index.map_to_resources);
    try testing.expectEqual(@as(usize, 1), index.objects.len);
}

test "parse reports virtual and map_to_resources flags before objects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const json =
        \\{ "virtual": true, "map_to_resources": true,
        \\  "objects": { "a": { "size": 1, "hash": "00112233445566778899aabbccddeeff00112233" } } }
    ;
    const index = try parse(arena_state.allocator(), json);
    try testing.expect(index.is_virtual);
    try testing.expect(index.map_to_resources);
    try testing.expectEqual(@as(u32, 1), index.objects[0].size);
}

test "parse rejects a missing or malformed objects map" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(Error.MissingField, parse(arena, "{}"));
    try testing.expectError(Error.NotAnObject, parse(arena, "{\"objects\": []}"));
    try testing.expectError(Error.NotAnObject, parse(arena, "[]"));
    try testing.expectError(Error.WrongType, parse(arena, "{\"objects\":{},\"objects\":{}}"));
    try testing.expectError(Error.WrongType, parse(arena, "{\"objects\":{}"));
}

test "parse skips malformed entries but keeps valid ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json =
        \\{ "objects": {
        \\    "bad/short-hash":  { "hash": "aabb", "size": 5 },
        \\    "bad/not-hex":     { "hash": "zzbbccddeeff00112233445566778899aabbccdd", "size": 5 },
        \\    "bad/size-overflow": { "hash": "11223344556677889900aabbccddeeff00112233", "size": 4294967296 },
        \\    "bad/size-not-number": { "hash": "223344556677889900aabbccddeeff00112233", "size": "big" },
        \\    "bad/not-object":  "surprise",
        \\    "bad/missing-size": { "hash": "33445566778899aabbccddeeff00112233445566" },
        \\    "good/entry":      { "hash": "00112233445566778899aabbccddeeff00112233", "size": 9 },
        \\    "unknown-key":     { "whatever": true, "hash": "112233445566778899aabbccddeeff0011223344", "size": 3 }
        \\  } }
    ;
    const index = try parse(arena, json);
    try testing.expectEqual(@as(usize, 2), index.objects.len);
    try testing.expectEqualStrings("00112233445566778899aabbccddeeff00112233", &std.fmt.bytesToHex(index.objects[0].hash, .lower));
    try testing.expectEqual(@as(u32, 9), index.objects[0].size);
    try testing.expectEqualStrings("112233445566778899aabbccddeeff0011223344", &std.fmt.bytesToHex(index.objects[1].hash, .lower));
}

test "parse ignores unknown top-level fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const json =
        \\{ "language": "en", "credits": [], "objects": { "a": { "hash": "00112233445566778899aabbccddeeff00112233", "size": 1 } }, "extra": { "nested": { "deep": [1, 2, {}] } } }
    ;
    const index = try parse(arena_state.allocator(), json);
    try testing.expectEqual(@as(usize, 1), index.objects.len);
}

test "collectMissing finds absent and wrong-sized objects" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Present with the right size.
    try io_fs.Dir.fromRaw(tmp.dir).makePath("aa");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{
        .sub_path = "aa/aabbccddeeff00112233445566778899aabbccdd",
        .data = "0123456789",
    });
    // Present but truncated.
    try io_fs.Dir.fromRaw(tmp.dir).makePath("ee");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{
        .sub_path = "ee/eeff00112233445566778899aabbccddeeff0011",
        .data = "012",
    });

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), sample_index);

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const missing = try collectMissing(a, index, root);
    defer a.free(missing);

    try testing.expectEqual(@as(usize, 1), missing.len);
    try testing.expectEqualStrings(
        "eeff00112233445566778899aabbccddeeff0011",
        &std.fmt.bytesToHex(missing[0].hash, .lower),
    );
    try testing.expectEqual(@as(u32, 20), missing[0].size);
}

test "collectMissing lists everything when the directory is empty" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), sample_index);

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const missing = try collectMissing(a, index, root);
    defer a.free(missing);
    try testing.expectEqual(@as(usize, 2), missing.len);
}

test "collectMissing ignores tmp files and stray names, accepts full hits" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    const hash_hex = "00112233445566778899aabbccddeeff00112233";
    const json = try a.print(
        "{{ \"objects\": {{ \"a\": {{ \"hash\": \"{s}\", \"size\": 5 }} }} }}",
        .{hash_hex},
    );
    defer a.free(json);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), json);

    try dir.makePath("00");
    // Correct object...
    try dir.writeFile(.{ .sub_path = "00/" ++ hash_hex, .data = "12345" });
    // ...plus noise that must not be picked up.
    try dir.writeFile(.{ .sub_path = "00/" ++ hash_hex ++ ".tmp", .data = "garbage" });
    try dir.writeFile(.{ .sub_path = "00/not-hex-name", .data = "x" });
    try dir.writeFile(.{ .sub_path = "00/short", .data = "x" });
    try dir.makePath("00/nested-dir");

    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);

    const missing = try collectMissing(a, index, root);
    defer a.free(missing);
    try testing.expectEqual(@as(usize, 0), missing.len);
}

test "parseWithPathedObjects keeps parallel logical path arrays" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json =
        \\{ "virtual": true, "objects": {
        \\    "sounds/a.ogg":    { "hash": "aabbccddeeff00112233445566778899aabbccdd", "size": 10 },
        \\    "bad/dropped":     { "hash": "aabb", "size": 1 },
        \\    "music/b":         { "hash": "eeff00112233445566778899aabbccddeeff0011", "size": 20 }
        \\  } }
    ;
    const pathed = try parseWithPathedObjects(arena, json);
    try testing.expectEqual(@as(usize, 2), pathed.index.objects.len);
    try testing.expectEqual(@as(usize, 2), pathed.paths.len);
    try testing.expectEqualStrings("sounds/a.ogg", pathed.paths[0]);
    try testing.expectEqualStrings("music/b", pathed.paths[1]);
}

test "reconstructLegacy rebuilds the virtual layout and skips up-to-date copies" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    const json =
        \\{ "virtual": true, "map_to_resources": true, "objects": {
        \\    "sounds/keep.ogg": { "hash": "00112233445566778899aabbccddeeff00112233", "size": 5 },
        \\    "sounds/new.ogg":  { "hash": "11223344556677889900aabbccddeeff00112233", "size": 3 }
        \\  } }
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pathed = try parseWithPathedObjects(arena, json);

    // The two objects live in their buckets...
    try dir.makePath("00");
    try dir.writeFile(.{ .sub_path = "00/00112233445566778899aabbccddeeff00112233", .data = "12345" });
    try dir.makePath("11");
    try dir.writeFile(.{ .sub_path = "11/11223344556677889900aabbccddeeff00112233", .data = "abc" });
    // ...and one virtual destination already exists with the right size.
    try dir.makePath("virtual/sounds");
    try dir.writeFile(.{ .sub_path = "virtual/sounds/keep.ogg", .data = "12345" });

    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);

    const virtual = try arena.print("{s}/virtual", .{root});
    const resources = try arena.print("{s}/resources", .{root});
    const result = try reconstructLegacy(arena, pathed, root, virtual, resources);

    // new.ogg was copied; keep.ogg was already correct.
    try testing.expectEqual(@as(usize, 1), result.virtual);
    try testing.expectEqual(@as(usize, 1), result.up_to_date);
    try testing.expectEqual(@as(usize, 2), result.resources);
    const again = try reconstructLegacy(arena, pathed, root, virtual, resources);
    try testing.expectEqual(ReconstructResult{ .up_to_date = 4 }, again);

    const copied = try dir.readFileAlloc(a, "virtual/sounds/new.ogg", 16);
    defer a.free(copied);
    try testing.expectEqualStrings("abc", copied);

    const res = try dir.readFileAlloc(a, "resources/sounds/keep.ogg", 16);
    defer a.free(res);
    try testing.expectEqualStrings("12345", res);
}

test "reconstructLegacy refuses escaping logical paths" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    const json =
        \\{ "virtual": true, "objects": {
        \\    "\u002e\u002e/escape":  { "hash": "00112233445566778899aabbccddeeff00112233", "size": 5 },
        \\    "C:/abs":     { "hash": "11223344556677889900aabbccddeeff00112233", "size": 3 },
        \\    "/rooted":    { "hash": "22334455667788990011aabbccddeeff00112233", "size": 3 }
        \\  } }
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pathed = try parseWithPathedObjects(arena, json);

    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);

    try dir.makePath("00");
    try dir.writeFile(.{ .sub_path = "00/00112233445566778899aabbccddeeff00112233", .data = "12345" });
    const result = try reconstructLegacy(arena, pathed, root, try arena.print("{s}/virtual", .{root}), null);
    try testing.expectError(error.FileNotFound, dir.statFile("escape"));
    try testing.expectEqual(@as(usize, 0), result.virtual);
}

test "an empty index totals zero bytes and has nothing missing" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), "{\"objects\": {}}");

    try testing.expectEqual(@as(usize, 0), index.objects.len);
    try testing.expectEqual(@as(u64, 0), index.totalBytes());

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const missing = try collectMissing(a, index, root);
    defer a.free(missing);
    try testing.expectEqual(@as(usize, 0), missing.len);
}

test "pre-1.6 maps every alias only to resources and repairs truncated files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try dir.realpathAlloc(arena, ".");
    const virtual = try arena.print("{s}/virtual", .{root});
    const resources = try arena.print("{s}/resources", .{root});
    const pathed = try parseWithPathedObjects(arena,
        \\{"objects":{
        \\  "newsound/wood click.ogg":{"hash":"00112233445566778899aabbccddeeff00112233","size":3},
        \\  "sound3/wood click.ogg":{"hash":"00112233445566778899AABBCCDDEEFF00112233","size":3}
        \\},"map_to_resources":true}
    );
    try dir.makePath("00");
    try dir.writeFile(.{ .sub_path = "00/00112233445566778899aabbccddeeff00112233", .data = "abc" });
    try dir.makePath("resources/newsound");
    try dir.writeFile(.{ .sub_path = "resources/newsound/wood click.ogg", .data = "a" });
    const first = try reconstructLegacy(arena, pathed, root, virtual, resources);
    try testing.expectEqual(0, first.virtual);
    try testing.expectError(error.FileNotFound, dir.statFile("virtual"));
    try testing.expectEqual(2, first.resources);
    for (pathed.paths) |path| {
        const file = try arena.print("resources/{s}", .{path});
        try testing.expectEqualStrings("abc", try dir.readFileAlloc(arena, file, 16));
    }
    const again = try reconstructLegacy(arena, pathed, root, virtual, resources);
    try testing.expectEqual(0, again.resources);
    try testing.expectEqual(2, again.up_to_date);
}

test "virtual reconstruction never replaces a mirror with a truncated object" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try dir.realpathAlloc(arena, ".");
    const virtual = try arena.print("{s}/virtual", .{root});
    const resources = try arena.print("{s}/resources", .{root});
    const pathed = try parseWithPathedObjects(arena,
        \\{"virtual":true,"objects":{"a":{"hash":"00112233445566778899aabbccddeeff00112233","size":3}}}
    );
    const object = "00/00112233445566778899aabbccddeeff00112233";
    try dir.makePath("00");
    try dir.writeFile(.{ .sub_path = object, .data = "a" });
    try dir.makePath("virtual");
    try dir.writeFile(.{ .sub_path = "virtual/a", .data = "keep" });
    try testing.expectError(error.AssetSizeMismatch, reconstructLegacy(arena, pathed, root, virtual, resources));
    try testing.expectEqualStrings("keep", try dir.readFileAlloc(arena, "virtual/a", 16));
    try dir.writeFile(.{ .sub_path = object, .data = "abc" });
    const repaired = try reconstructLegacy(arena, pathed, root, virtual, resources);
    try testing.expectEqual(1, repaired.virtual);
    try testing.expectEqualStrings("abc", try dir.readFileAlloc(arena, "virtual/a", 16));
    try testing.expectError(error.FileNotFound, dir.statFile("resources"));
}

test "logical names reject invalid path components and device names" {
    for ([_][]const u8{ "", "a/", "./a", "a//b", "a/../b", "a\\b", "a/.. /b", "a/b.", "a:b", "x\x00y", "NUL.txt", "a/cOm1", "LPT2 .txt", "bad?" }) |name| {
        try testing.expect(!isSafeLogicalPath(name));
    }
    try testing.expect(isSafeLogicalPath("newsound/random/wood click.ogg"));
}

test "collectMissing deduplicates absent and truncated hashes in first-seen order" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);
    const one: AssetEntry = .{ .hash = @splat(0xee), .size = 3 };
    const two: AssetEntry = .{ .hash = @splat(0xaa), .size = 0 };
    try dir.makePath("ee");
    try dir.writeFile(.{ .sub_path = "ee/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", .data = "a" });
    // A matching file under another referenced hash prefix is still missing.
    try dir.writeFile(.{ .sub_path = "ee/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .data = "" });
    const missing = try collectMissing(a, .{ .objects = &.{ one, two, one, two } }, root);
    defer a.free(missing);
    try testing.expectEqualSlices(AssetEntry, &.{ one, two }, missing);
    const conflict: AssetEntry = .{ .hash = one.hash, .size = 1 };
    try testing.expectError(error.ConflictingAssetSize, collectMissing(a, .{ .objects = &.{ one, conflict } }, root));
}

test "modern layouts skip reconstruction without opening any directories" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const pathed = try parseWithPathedObjects(arena, sample_index);
    try testing.expectEqual(ReconstructResult{}, try reconstructLegacy(arena, pathed, "", "", null));
}

test "large index keeps all entries but reports each missing hash once" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(arena, ".");
    const count = 6000;
    var json: std.Io.Writer.Allocating = .init(arena);
    try json.writer.writeAll("{\"objects\":{");
    for (0..count) |i| {
        if (i != 0) try json.writer.writeByte(',');
        try json.writer.print("\"minecraft/sounds/{d}.ogg\":{{\"hash\":\"{x:0>40}\",\"size\":{d}}}", .{ i, i / 2, i / 2 });
    }
    try json.writer.writeAll("}}");
    const index = try parse(arena, json.written());
    try testing.expectEqual(count, index.objects.len);
    const missing = try collectMissing(testing.allocator, index, root);
    defer testing.allocator.free(missing);
    try testing.expectEqual(count / 2, missing.len);
    for (missing, 0..) |entry, i| try testing.expectEqual(i, entry.size);
}
