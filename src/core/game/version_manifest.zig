//! Remote version catalog (the Mojang version manifest) and one-shot version
//! installation.
//!
//! `fetchCatalog` downloads `https://piston-meta.mojang.com/mc/game/version_manifest_v2.json`
//! (or any URL the caller picks — a mirror serves the same shape) and parses
//! it into a flat entry list. The DOM lives in the caller's arena and is not
//! retained: `Catalog` keeps only `id`/`type`/`url`/`sha1`/`releaseTime`
//! strings, each individually arena-owned.
//!
//! `installVersion` downloads one version JSON, checks its published SHA-1,
//! extracts the `id` and writes it to `<root>/versions/<id>/<id>.json`. The
//! client jar and asset index are deliberately *not* downloaded here: they are
//! ordinary entries of the launch pipeline's download batch, so an install is
//! just "make the version JSON exist" and the first launch fills the rest.

const std = @import("std");
const jsonz = @import("jsonz");
const download = @import("../net/download.zig");
const paths_mod = @import("../storage/paths.zig");
const win_fs = @import("../base/win_fs.zig");
const io_fs = @import("../base/io_fs.zig");
const assets_mod = @import("assets.zig");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
    InvalidVersionId,
    ChecksumMismatch,
};

pub const Kind = enum {
    release,
    snapshot,
    old_beta,
    old_alpha,
    other,

    /// The `type` string as spelled in the manifest.
    pub fn fromString(s: []const u8) Kind {
        if (std.mem.eql(u8, s, "release")) return .release;
        if (std.mem.eql(u8, s, "snapshot")) return .snapshot;
        if (std.mem.eql(u8, s, "old_beta")) return .old_beta;
        if (std.mem.eql(u8, s, "old_alpha")) return .old_alpha;
        return .other;
    }

    /// Human-facing label; the UI localizes around these keys.
    pub fn key(self: Kind) []const u8 {
        return switch (self) {
            .release => "release",
            .snapshot => "snapshot",
            .old_beta => "old_beta",
            .old_alpha => "old_alpha",
            .other => "other",
        };
    }
};

/// One entry of the remote catalog. All strings are arena-owned.
pub const Entry = struct {
    id: []const u8,
    kind: Kind,
    /// Version JSON URL on the remote repository.
    url: []const u8,
    /// SHA-1 of the version JSON, as published by the v2 manifest (older
    /// manifests have none).
    sha1: ?[]const u8 = null,
    /// `releaseTime`, e.g. "2024-08-08T11:28:46+00:00" — for display only.
    release_time: []const u8 = "",
};

// Numeric components keep 1.10 ahead of 1.9 and 1.21.11 ahead of 1.21.9.
const Series = struct {
    numbers: [3]u32 = @splat(0),
    channel: enum { snapshot, pre, rc, release } = .release,
    build: u32 = 0,
};

fn component(digits: []const u8) ?u32 {
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

fn series(id: []const u8) ?Series {
    if (id.len > 64) return null;
    var sections = std.mem.splitScalar(u8, id, '-');
    var numbers = std.mem.splitScalar(u8, sections.first(), '.');
    var result = Series{};
    result.numbers[0] = component(numbers.first()) orelse return null;
    if (result.numbers[0] != 1 and result.numbers[0] != 26) return null;
    result.numbers[1] = component(numbers.next() orelse return null) orelse return null;
    if (numbers.next()) |patch| result.numbers[2] = component(patch) orelse return null;
    if (numbers.next() != null) return null;
    const label = sections.next() orelse return result;
    if (result.numbers[0] != 26) return null;
    result.channel = std.meta.stringToEnum(@TypeOf(result.channel), label) orelse return null;
    if (result.channel == .release) return null;
    result.build = component(sections.next() orelse return null) orelse return null;
    if (sections.next() != null) return null;
    return result;
}

/// Local and remote pickers share the same release and 26.x preview formats.
pub fn isVanillaEntry(entry: Entry) bool {
    const parsed = series(entry.id) orelse return false;
    return entry.kind == (if (parsed.channel == .release) Kind.release else Kind.snapshot);
}

pub fn isVanillaRelease(id: []const u8) bool {
    return (series(id) orelse return false).channel == .release;
}

fn newer(_: void, lhs: []const u8, rhs: []const u8) bool {
    const a = series(lhs).?;
    const b = series(rhs).?;
    for (a.numbers, b.numbers) |x, y| if (x != y) return x > y;
    if (a.channel != b.channel) return @backingInt(a.channel) > @backingInt(b.channel);
    if (a.build != b.build) return a.build > b.build;
    return std.mem.order(u8, lhs, rhs) == .gt;
}

/// Scans matching JSON files without parsing every profile at startup. Caller
/// owns the list and each ID. Directory and allocation errors propagate.
pub fn listInstalled(allocator: std.mem.Allocator, dirs: *const paths_mod.GameDirs) !std.ArrayListUnmanaged([]const u8) {
    var ids = try dirs.listVersions(allocator, null);
    var kept: usize = 0;
    for (ids.items) |id| {
        if (series(id) == null) {
            allocator.free(id);
            continue;
        }
        ids.items[kept] = id;
        kept += 1;
    }
    ids.shrinkRetainingCapacity(kept);
    std.mem.sort([]const u8, ids.items, {}, newer);
    return ids;
}

pub const Catalog = struct {
    /// The ids under `latest`, for "open on newest" defaults.
    latest_release: ?[]const u8 = null,
    latest_snapshot: ?[]const u8 = null,
    entries: []const Entry,
};

/// Parses a manifest body into a `Catalog`. The returned strings live in
/// `arena`; no DOM is retained.
pub fn parseCatalog(arena: std.mem.Allocator, bytes: []const u8) !Catalog {
    const document = try jsonz.dom.parse(arena, bytes, .{});
    const root = document.root();
    if (!root.isObject()) return Error.NotAnObject;

    var catalog = Catalog{ .entries = &.{} };

    if (root.get("latest")) |latest| {
        if (latest.isObject()) {
            catalog.latest_release = str(latest, "release");
            catalog.latest_snapshot = str(latest, "snapshot");
        }
    }

    var entries = std.ArrayListUnmanaged(Entry).empty;
    errdefer entries.deinit(arena);
    if (root.get("versions")) |versions| {
        if (versions.isArray()) {
            var it = try versions.arrayIterator();
            while (it.next()) |item| {
                if (!item.isObject()) continue; // tolerate junk rows
                const id = str(item, "id") orelse continue;
                const url = str(item, "url") orelse continue;
                try entries.append(arena, .{
                    .id = id,
                    .kind = Kind.fromString(str(item, "type") orelse "other"),
                    .url = url,
                    .sha1 = str(item, "sha1"),
                    .release_time = str(item, "releaseTime") orelse "",
                });
            }
        }
        // A missing or malformed `versions` array yields an empty catalog:
        // the caller can still notice `entries.len == 0` and show it.
    }
    catalog.entries = try entries.toOwnedSlice(arena);
    return catalog;
}

/// Downloads and parses the remote catalog. Body bytes are freed immediately
/// after parsing — only arena-owned strings survive.
pub fn fetchCatalog(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    url: []const u8,
) !Catalog {
    const body = try download.fetchBody(allocator, url, 16 * 1024 * 1024);
    defer allocator.free(body);
    return parseCatalog(arena, body);
}

/// Appends the ids of `catalog` entries whose kind is in `kinds` to `ids`
/// (caller-owned list). UI filters and renders from this.
pub fn collectIds(
    arena: std.mem.Allocator,
    catalog: Catalog,
    kinds: []const Kind,
) !std.ArrayListUnmanaged([]const u8) {
    var ids = std.ArrayListUnmanaged([]const u8).empty;
    errdefer ids.deinit(arena);
    for (catalog.entries) |entry| {
        for (kinds) |kind| {
            if (entry.kind == kind) {
                try ids.append(arena, entry.id);
                break;
            }
        }
    }
    return ids;
}

/// The manifest entry for `id`, or null when absent.
pub fn findEntry(catalog: Catalog, id: []const u8) ?Entry {
    for (catalog.entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

/// Verifies `body` against a manifest-published hex SHA-1 (null = no check).
pub fn verifyBody(body: []const u8, expected_hex: ?[]const u8) !void {
    const expected = assets_mod.decodeHexSha1(expected_hex orelse return) orelse
        return Error.ChecksumMismatch;
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(body, &digest, .{});
    if (!std.mem.eql(u8, &digest, &expected)) return Error.ChecksumMismatch;
}

pub const InstallResult = struct {
    /// The installed version id, taken from the JSON itself (may differ in
    /// case from the manifest id). Owned by `allocator` — the caller frees it.
    id: []const u8,
    /// True when the version JSON names an `inheritsFrom` parent the local
    /// install must also have; the caller surfaces this like Prism does.
    /// Owned by `allocator` — the caller frees it.
    inherits_from: ?[]const u8 = null,
};

/// Downloads one version JSON and writes it to
/// `<root>/versions/<id>/<id>.json`, atomically replacing any previous copy.
///
/// The id comes from the downloaded JSON (`id` field), never from the URL or
/// the manifest row: Mojang occasionally renames rows, and the on-disk layout
/// must agree with the launcher's own version listing, which keys on the JSON.
/// Path-safe ids only — the id is used to build directories.
///
/// Returns `InstallResult` whose strings the caller owns and frees with
/// `allocator`.
pub fn installVersion(
    allocator: std.mem.Allocator,
    dirs: *const paths_mod.GameDirs,
    url: []const u8,
    expected_sha1: ?[]const u8,
) !InstallResult {
    const body = try download.fetchBody(allocator, url, 16 * 1024 * 1024);
    defer allocator.free(body);
    return installVersionFromBody(allocator, dirs, body, expected_sha1);
}

/// Same as `installVersion` with the body already downloaded (the testable
/// half: everything except the HTTP call).
pub fn installVersionFromBody(
    allocator: std.mem.Allocator,
    dirs: *const paths_mod.GameDirs,
    body: []const u8,
    expected_sha1: ?[]const u8,
) !InstallResult {
    try verifyBody(body, expected_sha1);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document = try jsonz.dom.parse(arena, body, .{});
    const root = document.root();
    if (!root.isObject()) return Error.NotAnObject;
    const id = str(root, "id") orelse return Error.MissingField;
    if (!isSafeVersionId(id)) return Error.InvalidVersionId;

    const dest = try dirs.versionJson(id);
    defer dirs.allocator.free(dest);

    // Atomic publish: write beside the destination, then move over it, so a
    // crash never leaves a half-written version JSON that listVersions would
    // happily list.
    if (std.fs.path.dirname(dest)) |parent| try io_fs.cwd().makePath(parent);
    const tmp = try allocator.print("{s}.tmp", .{dest});
    defer allocator.free(tmp);
    {
        var file = try io_fs.cwd().createFile(tmp, .{ .truncate = true });
        defer file.close();
        try file.writeAll(body);
    }
    try win_fs.moveReplace(tmp, dest);

    // `id`/`inheritsFrom` point into this function's private arena, which is
    // gone by the time we return — hand the caller owned copies.
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const inherits_copy: ?[]const u8 = if (str(root, "inheritsFrom")) |parent|
        try allocator.dupe(u8, parent)
    else
        null;

    return .{ .id = id_copy, .inherits_from = inherits_copy };
}

/// Version ids become directory names; refuse anything that could escape.
/// Real ids are short, ASCII, and contain no separators.
pub fn isSafeVersionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    if (id[id.len - 1] == '.' or id[id.len - 1] == ' ') return false;
    for (id) |ch| {
        switch (ch) {
            '/', '\\', ':', '*', '?', '"', '<', '>', '|' => return false,
            else => {},
        }
        if (ch < 0x20) return false;
    }
    // Traversal via dots is not possible without separators, but keep the
    // obvious degenerate names out anyway.
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return true;
}

fn str(obj: jsonz.dom.Node, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return value.asString();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const catalog_fixture =
    \\{
    \\  "latest": { "release": "1.21.1", "snapshot": "24w36a" },
    \\  "versions": [
    \\    { "id": "24w36a", "type": "snapshot", "url": "https://example.org/24w36a.json",
    \\      "time": "2024-09-05T10:00:00+00:00", "releaseTime": "2024-09-05T10:00:00+00:00",
    \\      "sha1": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "complianceLevel": 1 },
    \\    { "id": "1.21.1", "type": "release", "url": "https://example.org/1.21.1.json",
    \\      "time": "2024-08-08T11:28:46+00:00", "releaseTime": "2024-08-08T11:28:46+00:00",
    \\      "sha1": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "complianceLevel": 1 },
    \\    { "id": "b1.7.3", "type": "old_beta", "url": "https://example.org/b1.7.3.json",
    \\      "time": "2011-07-08T00:00:00+00:00", "releaseTime": "2011-07-08T00:00:00+00:00" },
    \\    { "id": "junk", "type": 7 },
    \\    42
    \\  ]
    \\}
;

test "parseCatalog keeps release/snapshot/old_beta entries and skips junk rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const catalog = try parseCatalog(arena_state.allocator(), catalog_fixture);
    try std.testing.expectEqual(@as(usize, 3), catalog.entries.len);
    try std.testing.expectEqualStrings("1.21.1", catalog.latest_release.?);
    try std.testing.expectEqualStrings("24w36a", catalog.latest_snapshot.?);

    try std.testing.expectEqual(Kind.release, catalog.entries[1].kind);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", catalog.entries[1].sha1.?);
    try std.testing.expectEqual(Kind.old_beta, catalog.entries[2].kind);
    try std.testing.expect(catalog.entries[2].sha1 == null);
}

test "collectIds filters by kind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const catalog = try parseCatalog(arena, catalog_fixture);
    var ids = try collectIds(arena, catalog, &.{.release});
    defer ids.deinit(arena);
    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqualStrings("1.21.1", ids.items[0]);
}

test "findEntry matches by id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const catalog = try parseCatalog(arena_state.allocator(), catalog_fixture);
    const entry = findEntry(catalog, "b1.7.3") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Kind.old_beta, entry.kind);
    try std.testing.expect(findEntry(catalog, "missing") == null);
}

test "isSafeVersionId rejects separators and degenerate names" {
    try std.testing.expect(isSafeVersionId("1.21.1"));
    try std.testing.expect(isSafeVersionId("24w36a"));
    try std.testing.expect(isSafeVersionId("1.6.1-pre-20130628_2357"));
    try std.testing.expect(!isSafeVersionId("../escape"));
    try std.testing.expect(!isSafeVersionId("a/b"));
    try std.testing.expect(!isSafeVersionId("a\\b"));
    try std.testing.expect(!isSafeVersionId("a:b"));
    try std.testing.expect(!isSafeVersionId("."));
    try std.testing.expect(!isSafeVersionId(".."));
    try std.testing.expect(!isSafeVersionId(""));
    try std.testing.expect(!isSafeVersionId("a\x01b"));
    var long_id: [65]u8 = @splat('x');
    try std.testing.expect(!isSafeVersionId(&long_id));
}

test "installVersionFromBody writes the version json atomically and honours sha1" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);

    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);
    var dirs = try paths_mod.GameDirs.init(a, root);
    defer dirs.deinit();

    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("{\"id\":\"1.21.1\",\"type\":\"release\",\"mainClass\":\"Main\"}", &sha1, .{});
    const hex = std.fmt.bytesToHex(sha1, .lower);

    const result = try installVersionFromBody(a, &dirs, "{\"id\":\"1.21.1\",\"type\":\"release\",\"mainClass\":\"Main\"}", &hex);
    defer a.free(result.id);
    defer if (result.inherits_from) |parent| a.free(parent);
    try std.testing.expectEqualStrings("1.21.1", result.id);
    try std.testing.expect(result.inherits_from == null);

    const written = try dir.readFileAlloc(a, "versions/1.21.1/1.21.1.json", 256);
    defer a.free(written);
    try std.testing.expectEqualStrings("{\"id\":\"1.21.1\",\"type\":\"release\",\"mainClass\":\"Main\"}", written);
    try std.testing.expectError(error.FileNotFound, dir.statFile("versions/1.21.1/1.21.1.json.tmp"));

    // A checksum mismatch leaves the previous file in place.
    try std.testing.expectError(Error.ChecksumMismatch, installVersionFromBody(
        a,
        &dirs,
        "{\"id\":\"1.21.1\",\"type\":\"release\",\"mainClass\":\"Main\"}",
        "cccccccccccccccccccccccccccccccccccccccc",
    ));
    const still_there = try dir.readFileAlloc(a, "versions/1.21.1/1.21.1.json", 256);
    defer a.free(still_there);
    try std.testing.expectEqualStrings("{\"id\":\"1.21.1\",\"type\":\"release\",\"mainClass\":\"Main\"}", still_there);
}

test "installVersionFromBody rejects path-unsafe ids and missing fields" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);
    var dirs = try paths_mod.GameDirs.init(a, root);
    defer dirs.deinit();

    try std.testing.expectError(Error.InvalidVersionId, installVersionFromBody(
        a,
        &dirs,
        "{\"id\":\"../escape\",\"type\":\"release\",\"mainClass\":\"M\"}",
        null,
    ));
    try std.testing.expectError(Error.MissingField, installVersionFromBody(
        a,
        &dirs,
        "{\"type\":\"release\",\"mainClass\":\"M\"}",
        null,
    ));
    try std.testing.expectError(Error.NotAnObject, installVersionFromBody(a, &dirs, "[]", null));
}

test "vanilla releases and preview IDs must agree with the catalog channel" {
    for ([_][]const u8{ "1.0", "1.7.10", "1.21.11", "26.4" }) |id| {
        try std.testing.expect(isVanillaEntry(.{ .id = id, .kind = .release, .url = "" }));
    }
    try std.testing.expect(isVanillaEntry(.{ .id = "26.4.1-rc-2", .kind = .snapshot, .url = "" }));
    for ([_][]const u8{ "1.", "26.x", "1.8.9-Forge", "1.21.4-fabric", "1.21./..", "1.16.5.", "1.1 ", "1.0.1.2", "1.21.999999999999", "26.3-pre-2", "26.2-snapshot-2" }) |id| {
        try std.testing.expect(!isVanillaEntry(.{ .id = id, .kind = .release, .url = "" }));
    }
}

test "installed picker keeps both release families in numeric order" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    const root = try dir.realpathAlloc(a, ".");
    defer a.free(root);
    var dirs = try paths_mod.GameDirs.init(a, root);
    defer dirs.deinit();
    const expected = [_][]const u8{ "26.4", "26.4-rc-1", "26.4-snapshot-10", "26.4-snapshot-2", "1.21.11", "1.21.9", "1.10", "1.9", "1.0" };
    for (expected ++ [_][]const u8{ "1.10-Fabric", "other" }) |id| {
        const path = try dirs.versionJson(id);
        defer a.free(path);
        try io_fs.cwd().makePath(std.fs.path.dirname(path).?);
        try io_fs.cwd().writeFile(.{ .sub_path = path, .data = "{}" });
    }
    var ids = try listInstalled(a, &dirs);
    defer {
        for (ids.items) |id| a.free(id);
        ids.deinit(a);
    }
    try std.testing.expectEqual(expected.len, ids.items.len);
    for (expected, ids.items) |wanted, found| try std.testing.expectEqualStrings(wanted, found);
}
