//! Asset index parsing and completeness checking.
//!
//! Mirrors Prism's `AssetsUtils::loadAssetsIndexJson()` /
//! `AssetsUtils::getAssetsDir()` on the modern path: an index is a map of
//! logical path -> {hash, size}, and every object lives at
//! `assets/objects/<hash[0..2]>/<hash>`.
//!
//! The `virtual` / `map_to_resources` keys are parsed (so we can report them)
//! but reconstruction is out of scope: no 26.x index sets either flag.

const std = @import("std");
const jsonz = @import("jsonz");
const io_fs = @import("io_fs.zig");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
};

pub const Object = struct {
    /// Logical path inside the resource pack, e.g. "minecraft/sounds/..."
    path: []const u8,
    hash: []const u8,
    size: u64,
};

pub const Index = struct {
    objects: []const Object = &.{},
    /// Legacy indexes only; informational for the demo.
    is_virtual: bool = false,
    map_to_resources: bool = false,

    pub fn totalBytes(self: Index) u64 {
        var sum: u64 = 0;
        for (self.objects) |object| sum +|= object.size;
        return sum;
    }
};

fn field(obj: jsonz.dom.Node, key: []const u8) ?jsonz.dom.Node {
    return obj.get(key);
}

fn asBool(obj: jsonz.dom.Node, key: []const u8) bool {
    const value = field(obj, key) orelse return false;
    return value.asBool() orelse false;
}

/// Parses an asset index. All returned memory lives in `arena`.
pub fn parse(arena: std.mem.Allocator, json_bytes: []const u8) !Index {
    var document = try jsonz.dom.parse(arena, json_bytes, .{});
    defer document.deinit();
    const root = document.root();

    const objects_value = field(root, "objects") orelse return Error.MissingField;
    if (!objects_value.isObject()) return Error.NotAnObject;

    var objects = std.ArrayListUnmanaged(Object).empty;
    errdefer {
        for (objects.items) |object| {
            arena.free(object.path);
            arena.free(object.hash);
        }
        objects.deinit(arena);
    }

    var it = objects_value.objectIterator() catch return Error.NotAnObject;
    while (it.next()) |entry| {
        const hash_node = field(entry.value, "hash") orelse return Error.MissingField;
        const hash = hash_node.asString() orelse return Error.MissingField;
        const size_node = field(entry.value, "size") orelse return Error.MissingField;
        const size = if (size_node.asNumber(.u64)) |value|
            value
        else if (size_node.asNumber(.i64)) |value|
            if (value >= 0) @as(u64, @intCast(value)) else return Error.WrongType
        else
            return Error.WrongType;
        if (hash.len < 2) return Error.WrongType;

        const owned_path = try arena.dupe(u8, entry.key);
        errdefer arena.free(owned_path);
        const owned_hash = try arena.dupe(u8, hash);
        errdefer arena.free(owned_hash);
        try objects.append(arena, .{
            .path = owned_path,
            .hash = owned_hash,
            .size = size,
        });
    }

    return .{
        .objects = try objects.toOwnedSlice(arena),
        .is_virtual = asBool(root, "virtual"),
        .map_to_resources = asBool(root, "map_to_resources"),
    };
}

pub const Missing = struct {
    hash: []const u8,
    size: u64,
};

/// Scans the index and returns every object whose file is absent or whose size
/// disagrees with the index (a truncated download is as bad as a missing one).
/// Caller owns the returned list.
pub fn collectMissing(
    allocator: std.mem.Allocator,
    index: Index,
    objects_dir: io_fs.Dir,
) !std.ArrayListUnmanaged(Missing) {
    var missing = std.ArrayListUnmanaged(Missing).empty;
    errdefer missing.deinit(allocator);

    for (index.objects) |object| {
        const relative = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ object.hash[0..2], object.hash });
        defer allocator.free(relative);

        const stat = objects_dir.statFile(relative) catch |err| switch (err) {
            error.FileNotFound => {
                try missing.append(allocator, .{ .hash = object.hash, .size = object.size });
                continue;
            },
            else => return err,
        };
        if (stat.size != object.size) {
            try missing.append(allocator, .{ .hash = object.hash, .size = object.size });
        }
    }

    return missing;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample_index =
    \\{
    \\  "objects": {
    \\    "minecraft/sounds/a.ogg": { "hash": "aabbccdd", "size": 10 },
    \\    "minecraft/sounds/b.ogg": { "hash": "eeff0011", "size": 20 }
    \\  }
    \\}
;

test "parse reads object paths, hashes and sizes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const index = try parse(arena_state.allocator(), sample_index);
    try std.testing.expectEqual(@as(usize, 2), index.objects.len);
    try std.testing.expectEqual(@as(u64, 30), index.totalBytes());
    try std.testing.expect(!index.is_virtual);
    try std.testing.expect(!index.map_to_resources);
}

test "parse reports virtual and map_to_resources flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const json =
        \\{ "virtual": true, "map_to_resources": true,
        \\  "objects": { "a": { "hash": "00112233", "size": 1 } } }
    ;
    const index = try parse(arena_state.allocator(), json);
    try std.testing.expect(index.is_virtual);
    try std.testing.expect(index.map_to_resources);
}

test "parse rejects a missing objects map" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(Error.MissingField, parse(arena_state.allocator(), "{}"));
    try std.testing.expectError(Error.NotAnObject, parse(arena_state.allocator(), "{\"objects\": []}"));
}

test "collectMissing finds absent and wrong-sized objects" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Present with the right size.
    try io_fs.Dir.fromRaw(tmp.dir).makePath("aa");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "aa/aabbccdd", .data = "0123456789" });
    // Present but truncated.
    try io_fs.Dir.fromRaw(tmp.dir).makePath("ee");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "ee/eeff0011", .data = "012" });

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), sample_index);

    var missing = try collectMissing(a, index, io_fs.Dir.fromRaw(tmp.dir));
    defer missing.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), missing.items.len);
    try std.testing.expectEqualStrings("eeff0011", missing.items[0].hash);
    try std.testing.expectEqual(@as(u64, 20), missing.items[0].size);
}

test "collectMissing lists everything when the directory is empty" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), sample_index);

    var missing = try collectMissing(a, index, io_fs.Dir.fromRaw(tmp.dir));
    defer missing.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), missing.items.len);
}

test "an empty index totals zero bytes and has nothing missing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const index = try parse(arena_state.allocator(), "{\"objects\": {}}");

    try std.testing.expectEqual(@as(usize, 0), index.objects.len);
    try std.testing.expectEqual(@as(u64, 0), index.totalBytes());

    var missing = try collectMissing(a, index, io_fs.Dir.fromRaw(tmp.dir));
    defer missing.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
}
