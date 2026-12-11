//! Asset index parsing and completeness checking.
//!
//! Mirrors Prism's `AssetsUtils::loadAssetsIndexJson()` /
//! `AssetsUtils::getAssetsDir()` on the modern path: an index is a map of
//! logical path -> {hash, size}, and every object lives at
//! `assets/objects/<hash[0..2]>/<hash>`.
//!
//! Designed for the 5000-object modern hot path:
//!   - parsing is a streaming `std.json.Scanner` walk; the logical path keys
//!     are consumed and discarded without ever being copied or stored, so an
//!     index costs 24 bytes per object and nothing else.
//!   - completeness checking is one directory sweep per `00`..`ff` bucket
//!     (a single `FindFirstFileExW` call each on Windows) instead of one
//!     `statFile` per object.
//!
//! The `virtual` / `map_to_resources` keys are parsed (so we can report them)
//! but reconstruction is out of scope: no 26.x index sets either flag.

const std = @import("std");
const builtin = @import("builtin");
const io_fs = @import("../base/io_fs.zig");
const win_fs = @import("../base/win_fs.zig");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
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
    /// Legacy indexes only; informational for the demo.
    is_virtual: bool = false,
    map_to_resources: bool = false,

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

fn readBool(scanner: *std.json.Scanner) Error!bool {
    switch (scanner.peekNextTokenType() catch return Error.WrongType) {
        .true => {
            _ = scanner.next() catch return Error.WrongType;
            return true;
        },
        .false => {
            _ = scanner.next() catch return Error.WrongType;
            return false;
        },
        // Lenient, like the old DOM path: a non-bool counts as false, but the
        // stray value still has to be consumed.
        else => {
            scanner.skipValue() catch return Error.WrongType;
            return false;
        },
    }
}

/// Reads an object key. Returns `null` at `.object_end` (end of the object),
/// the key text otherwise. Unescaped strings are slices into the input buffer;
/// escaped strings are arena-owned (freed by the caller if it cares).
fn readKey(arena: std.mem.Allocator, scanner: *std.json.Scanner) Error![]const u8 {
    const token = scanner.nextAllocMax(arena, .alloc_if_needed, 65536) catch return Error.WrongType;
    return switch (token) {
        .string, .partial_string => |s| s,
        .allocated_string => |s| s,
        else => Error.WrongType,
    };
}

/// Parses the `"objects"` map: `"<logical path>": { "hash": "...", "size": n }`.
/// Logical path keys are consumed and discarded — the modern hot path never
/// needs them, and skipping the copy is what keeps an index at 24 bytes per
/// object instead of kilobytes of path strings.
///
/// When `paths` is non-null (the legacy virtual-reconstruction path) the key of
/// every *accepted* entry is duplicated into it, keeping the parallel arrays
/// `paths.len == objects.len`.
fn parseObjects(
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    objects: *std.ArrayListUnmanaged(AssetEntry),
    paths: ?*std.ArrayListUnmanaged([]const u8),
) Error!void {
    switch (scanner.next() catch return Error.NotAnObject) {
        .object_begin => {},
        else => return Error.NotAnObject,
    }

    while (true) {
        // The key is the object's logical path; usually we never store it.
        const token = scanner.nextAllocMax(arena, .alloc_if_needed, 65536) catch return Error.WrongType;
        const key: []const u8 = switch (token) {
            .object_end => return,
            .string, .partial_string => |s| s,
            .allocated_string => |s| s,
            else => return Error.WrongType,
        };
        switch (scanner.peekNextTokenType() catch return Error.WrongType) {
            .object_begin => {
                _ = scanner.next() catch return Error.WrongType; // consume object_begin
                const accepted = try parseEntry(arena, scanner, objects);
                if (paths) |store| {
                    if (accepted) {
                        const copy = arena.dupe(u8, key) catch return Error.WrongType;
                        store.append(arena, copy) catch return Error.WrongType;
                    }
                }
            },
            // A malformed entry (scalar, array, null) is skipped, not fatal.
            else => {
                scanner.skipValue() catch return Error.WrongType;
            },
        }
    }
}

/// Consumes one object entry's fields (the opening brace is already consumed)
/// up to and including its `.object_end`. Entries whose hash or size is
/// invalid are dropped: a bad index line must not take the whole game's assets
/// down with it.
fn parseEntry(
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    objects: *std.ArrayListUnmanaged(AssetEntry),
) Error!bool {
    var entry = AssetEntry{ .hash = undefined, .size = 0 };
    var hash_known = false;
    var size_known = false;

    while (true) {
        const next_type = scanner.peekNextTokenType() catch return Error.WrongType;
        if (next_type == .object_end) {
            _ = scanner.next() catch return Error.WrongType;
            break;
        }
        const key = try readKey(arena, scanner);
        // peek the value; nothing has been consumed yet, so `skipValue` works
        // uniformly for every non-handled branch below.
        const value_type = scanner.peekNextTokenType() catch return Error.WrongType;
        if (std.mem.eql(u8, key, "hash") and value_type == .string) {
            const token = scanner.nextAllocMax(arena, .alloc_if_needed, 4096) catch return Error.WrongType;
            const text = switch (token) {
                .string, .partial_string => |s| s,
                .allocated_string => |s| s,
                else => unreachable, // peek said .string
            };
            if (decodeHexSha1(text)) |hash| {
                entry.hash = hash;
                hash_known = true;
            } else {
                hash_known = false;
            }
        } else if (std.mem.eql(u8, key, "size") and value_type == .number) {
            const token = scanner.nextAllocMax(arena, .alloc_if_needed, 64) catch return Error.WrongType;
            const text = switch (token) {
                .number, .partial_number => |s| s,
                .allocated_number => |s| s,
                else => unreachable, // peek said .number
            };
            if (std.fmt.parseInt(u64, text, 10)) |value| {
                if (value <= std.math.maxInt(u32)) {
                    entry.size = @intCast(value);
                    size_known = true;
                } else {
                    size_known = false;
                }
            } else |_| {
                size_known = false;
            }
        } else {
            scanner.skipValue() catch return Error.WrongType;
        }
    }

    if (hash_known and size_known) {
        objects.append(arena, entry) catch return Error.WrongType;
        return true;
    }
    return false;
}

/// Parses an asset index. All returned memory lives in `arena`; nothing from
/// the JSON DOM survives — logical path keys are discarded, and each object
/// shrinks to a 24-byte `AssetEntry`.
pub fn parse(arena: std.mem.Allocator, json_bytes: []const u8) !Index {
    const result = try parseInternal(arena, json_bytes, false);
    return result.index;
}

/// A parsed index plus the logical path of every entry, for legacy virtual
/// reconstruction. `paths.len == index.objects.len` always.
pub const PathedIndex = struct {
    index: Index,
    paths: []const []const u8,
};

/// Like `parse`, but keeps each accepted entry's logical path key. Only for
/// pre-1.8 indexes, which are a few hundred entries — modern indexes keep
/// using `parse` so nothing path-sized is ever stored.
pub fn parseWithPathedObjects(arena: std.mem.Allocator, json_bytes: []const u8) !PathedIndex {
    return parseInternal(arena, json_bytes, true);
}

fn parseInternal(arena: std.mem.Allocator, json_bytes: []const u8, keep_paths: bool) !PathedIndex {
    var scanner = std.json.Scanner.initCompleteInput(arena, json_bytes);
    defer scanner.deinit();

    switch (scanner.next() catch return Error.NotAnObject) {
        .object_begin => {},
        else => return Error.NotAnObject,
    }

    var is_virtual = false;
    var map_to_resources = false;
    var have_objects = false;
    var objects = std.ArrayListUnmanaged(AssetEntry).empty;
    errdefer objects.deinit(arena);
    var paths = std.ArrayListUnmanaged([]const u8).empty;
    errdefer paths.deinit(arena);

    // Root-level keys, in any order; unknown keys are skipped safely.
    while (true) {
        const token = scanner.nextAllocMax(arena, .alloc_if_needed, 4096) catch return Error.WrongType;
        const key: []const u8 = switch (token) {
            .object_end => break,
            .string, .partial_string => |s| s,
            .allocated_string => |s| s,
            else => return Error.WrongType,
        };

        if (std.mem.eql(u8, key, "objects")) {
            have_objects = true;
            try parseObjects(arena, &scanner, &objects, if (keep_paths) &paths else null);
        } else if (std.mem.eql(u8, key, "virtual")) {
            is_virtual = try readBool(&scanner);
        } else if (std.mem.eql(u8, key, "map_to_resources")) {
            map_to_resources = try readBool(&scanner);
        } else {
            scanner.skipValue() catch return Error.WrongType;
        }
    }

    switch (scanner.next() catch return Error.WrongType) {
        .end_of_document => {},
        else => return Error.WrongType,
    }

    if (!have_objects) return Error.MissingField;

    return .{
        .index = .{
            .objects = try objects.toOwnedSlice(arena),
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
    /// Files already present with the matching size — no copy needed.
    up_to_date: usize = 0,
};

/// Rebuilds the pre-1.8 layout the game expects on disk, mirroring Prism's
/// `AssetsUtils::reconstructAssets()`:
///   - when the index is `virtual` or `map_to_resources`, every object is
///     copied from `objects/<xx>/<hash>` to `<virtual_dir>/<logical path>`;
///   - additionally, a `map_to_resources` index links the same content into
///     `<resources_dir>/<logical path>` (the game's old `resources/` folder).
///
/// The modern assets dir is untouched. An existing destination file with the
/// right size is left alone, so re-running after an interrupted copy is cheap.
/// Files are overwritten when sizes differ (index wins).
pub fn reconstructLegacy(
    arena: std.mem.Allocator,
    pathed: PathedIndex,
    objects_root: []const u8,
    virtual_dir: []const u8,
    resources_dir: ?[]const u8,
) !ReconstructResult {
    std.debug.assert(pathed.paths.len == pathed.index.objects.len);

    const want_virtual = pathed.index.is_virtual or pathed.index.map_to_resources;
    const want_resources = pathed.index.map_to_resources and resources_dir != null;

    var result = ReconstructResult{};
    var object_buf: [43]u8 = undefined;

    for (pathed.index.objects, pathed.paths) |entry, logical_path| {
        // Logical paths come from the index and are used to build file paths;
        // refuse anything that could escape the destination directory.
        if (!isSafeLogicalPath(logical_path)) continue;

        const src = std.fmt.allocPrint(arena, "{s}/{s}", .{ objects_root, entry.relPath(&object_buf) }) catch return error.OutOfMemory;
        defer arena.free(src);

        if (want_virtual) {
            if (try copyIfSizeDiffers(arena, src, virtual_dir, logical_path, entry.size)) {
                result.virtual += 1;
            } else {
                result.up_to_date += 1;
            }
        }
        if (want_resources) {
            if (try copyIfSizeDiffers(arena, src, resources_dir.?, logical_path, entry.size)) {
                result.resources += 1;
            }
        }
    }
    return result;
}

/// A logical path may contain subdirectories (`minecraft/sounds/...`) but must
/// not be absolute, drive-lettered, or contain `..` components.
fn isSafeLogicalPath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return false;
    // `C:` style prefixes are the only place a colon can appear in a path.
    if (std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// Copies `src` to `<dest_dir>/<file_name>`, creating directories as needed.
/// Returns `true` when a copy happened, `false` when the destination already
/// exists with the expected size.
fn copyIfSizeDiffers(
    arena: std.mem.Allocator,
    src: []const u8,
    dest_dir: []const u8,
    file_name: []const u8,
    expected_size: u32,
) !bool {
    const dest = std.fmt.allocPrint(arena, "{s}/{s}", .{ dest_dir, file_name }) catch return error.OutOfMemory;
    defer arena.free(dest);

    if (io_fs.cwd().statFile(dest)) |stat| {
        if (stat.size == expected_size) return false;
    } else |_| {}

    // Create the destination's directory (covers `minecraft/sounds/...`).
    if (std.fs.path.dirname(dest)) |parent| {
        io_fs.cwd().makePath(parent) catch {};
    }
    try io_fs.cwd().copyFile(src, io_fs.cwd(), dest, .{});
    return true;
}

// ---------------------------------------------------------------------------
// Bucket scan
// ---------------------------------------------------------------------------

pub const Missing = AssetEntry;

/// Scans the index and returns every object whose file is absent or whose size
/// disagrees with the index (a truncated download is as bad as a missing one).
///
/// Instead of one `statFile` per object, the scan walks at most 256 bucket
/// directories (`00`..`ff`, only those the index references) — a single
/// `FindFirstFileExW` sweep per bucket on Windows — and filters the index
/// against the on-disk map with O(1) lookups. The temporary `(hash -> size)`
/// map lives in a scratch arena that is released before returning; the caller
/// owns only the returned slice, allocated from `allocator`.
pub fn collectMissing(
    allocator: std.mem.Allocator,
    index: Index,
    objects_root: []const u8,
) ![]const AssetEntry {
    var missing = std.ArrayListUnmanaged(AssetEntry).empty;
    errdefer missing.deinit(allocator);

    if (index.objects.len == 0) return missing.toOwnedSlice(allocator);

    // Which buckets does the index actually reference?
    var referenced: [256]bool = @splat(false);
    for (index.objects) |entry| {
        referenced[entry.hash[0]] = true;
    }

    // Temporary (hash -> on-disk size) map. It lives in its own scratch arena
    // so the whole thing is released the moment the scan finishes.
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var disk = win_fs.DiskMap.empty;
    try disk.ensureTotalCapacity(scratch, @intCast(index.objects.len));
    defer disk.deinit(scratch);

    if (builtin.os.tag == .windows) {
        var bucket_buf: [2048]u8 = undefined;
        for (0..256) |bucket| {
            if (!referenced[bucket]) continue;
            const path = std.fmt.bufPrint(&bucket_buf, "{s}/{x:0>2}", .{ objects_root, bucket }) catch return error.NameTooLong;
            // A missing bucket simply means every object inside it is missing.
            win_fs.scanHexBucket(scratch, path, &disk) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        }
    } else {
        try scanHexBucketPortable(allocator, objects_root, &referenced, &disk);
    }

    for (index.objects) |entry| {
        const present_size = disk.get(entry.hash) orelse {
            try missing.append(allocator, entry);
            continue;
        };
        if (present_size != entry.size) {
            try missing.append(allocator, entry);
        }
    }

    return missing.toOwnedSlice(allocator);
}

/// Non-Windows fallback: standard-library directory iteration with one
/// `statFile` per candidate file. Slower than the `FindFirstFileExW` sweep but
/// identical in semantics.
fn scanHexBucketPortable(
    allocator: std.mem.Allocator,
    objects_root: []const u8,
    referenced: *const [256]bool,
    disk: *win_fs.DiskMap,
) !void {
    var root = io_fs.cwd().openDir(objects_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer root.close();

    var bucket_buf: [8]u8 = undefined;
    for (0..256) |bucket| {
        if (!referenced[bucket]) continue;
        const bucket_name = std.fmt.bufPrint(&bucket_buf, "{x:0>2}", .{bucket}) catch unreachable;

        var bucket_dir = root.openDir(bucket_name, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer bucket_dir.close();

        var it = bucket_dir.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .file) continue;
            const hash = win_fs.hexNameToHash(u8, entry.name) orelse continue;
            const stat = bucket_dir.statFile(entry.name) catch continue;
            try win_fs.recordEntry(allocator, disk, hash, stat.size);
        }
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
    const json = try std.fmt.allocPrint(
        a,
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

    const result = try reconstructLegacy(
        arena,
        pathed,
        root,
        try std.fmt.allocPrint(arena, "{s}/virtual", .{root}),
        try std.fmt.allocPrint(arena, "{s}/resources", .{root}),
    );

    // new.ogg was copied; keep.ogg was already correct.
    try testing.expectEqual(@as(usize, 1), result.virtual);
    try testing.expectEqual(@as(usize, 1), result.up_to_date);
    try testing.expectEqual(@as(usize, 2), result.resources);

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
        \\    "../escape":  { "hash": "00112233445566778899aabbccddeeff00112233", "size": 5 },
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

    const result = try reconstructLegacy(arena, pathed, root, "virtual", "resources");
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
