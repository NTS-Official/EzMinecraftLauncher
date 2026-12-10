//! Instance store.
//!
//! A *version* is what Mojang ships; an *instance* is a user-visible game that
//! points at a version. Each instance owns an isolated directory so two
//! instances can run different mods/mods-configs on top of the same jar:
//!
//! ```
//! <launcher_dir>/instances/<id>/instance.json
//! <launcher_dir>/instances/<id>/minecraft/      <- game dir handed to java
//! ```
//!
//! The store is deliberately dumb: no locking, no caching, one JSON file per
//! instance, read on demand. Directory names double as instance ids, so the
//! slug is sanitized to `[a-z0-9-]` and made unique.

const std = @import("std");
const jsonz = @import("jsonz");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");

pub const schema_version: u32 = 1;

pub const Instance = struct {
    schema: u32 = schema_version,
    /// Directory name under `instances/`; also the stable identity.
    id: []const u8,
    /// Display name, free-form.
    name: []const u8,
    /// Minecraft version this instance launches, e.g. `26.3`.
    version_id: []const u8,
    /// Extra JVM arguments, space separated.
    jvm_args: []const u8 = "",
    /// Explicit java executable; empty means "auto-detect".
    java_path: []const u8 = "",
    /// Heap size in MiB; 0 means "use the global default".
    memory_mb: u32 = 0,
    /// Verify assets before launching.
    check_assets: bool = true,
    /// Unix milliseconds, for newest-first ordering.
    created_ms: i64 = 0,

    pub fn deinit(self: *Instance, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.version_id);
        allocator.free(self.jvm_args);
        allocator.free(self.java_path);
        self.* = undefined;
    }

    /// `<store>/<id>/minecraft`, allocated with `allocator`.
    pub fn minecraftDir(self: *const Instance, allocator: std.mem.Allocator, store_root: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ store_root, self.id, "minecraft" });
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    /// `<launcher_dir>/instances`.
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, launcher_dir: []const u8) !Store {
        const root = try std.fs.path.join(allocator, &.{ launcher_dir, "instances" });
        errdefer allocator.free(root);
        try io_fs.cwd().makePath(root);
        return .{ .allocator = allocator, .root = root };
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.root);
        self.* = undefined;
    }

    /// Every readable instance, newest first. Broken entries are skipped
    /// instead of failing the whole listing.
    pub fn list(self: *const Store, allocator: std.mem.Allocator) ![]Instance {
        var result = std.ArrayListUnmanaged(Instance).empty;
        errdefer {
            for (result.items) |*instance| instance.deinit(allocator);
            result.deinit(allocator);
        }

        var dir = io_fs.cwd().openDir(self.root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return result.toOwnedSlice(allocator),
            else => return err,
        };
        defer dir.close();

        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .directory) continue;
            var instance = self.load(allocator, entry.name) catch continue;
            if (std.mem.eql(u8, instance.id, entry.name) and instance.version_id.len > 0) {
                try result.append(allocator, instance);
            } else {
                instance.deinit(allocator);
            }
        }

        std.mem.sort(Instance, result.items, {}, struct {
            fn lessThan(_: void, a: Instance, b: Instance) bool {
                if (a.created_ms != b.created_ms) return a.created_ms > b.created_ms;
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.lessThan);

        return result.toOwnedSlice(allocator);
    }

    pub fn freeList(allocator: std.mem.Allocator, instances: []Instance) void {
        for (instances) |*instance| instance.deinit(allocator);
        allocator.free(instances);
    }

    pub fn jsonPath(self: *const Store, allocator: std.mem.Allocator, id: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.root, id, "instance.json" });
    }

    /// Reads `<root>/<id>/instance.json`. `id` is authoritative: whatever the
    /// file claims, the returned instance uses the directory name.
    pub fn load(self: *const Store, allocator: std.mem.Allocator, id: []const u8) !Instance {
        const path = try self.jsonPath(allocator, id);
        defer allocator.free(path);

        const raw = try io_fs.cwd().readFileAlloc(allocator, path, 1024 * 1024);
        defer allocator.free(raw);

        var parsed = try jsonz.typed.parse(Instance, allocator, raw, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        var instance = Instance{
            .schema = parsed.value.schema,
            .id = try allocator.dupe(u8, id),
            .name = try allocator.dupe(u8, parsed.value.name),
            .version_id = try allocator.dupe(u8, parsed.value.version_id),
            .jvm_args = try allocator.dupe(u8, parsed.value.jvm_args),
            .java_path = try allocator.dupe(u8, parsed.value.java_path),
            .memory_mb = parsed.value.memory_mb,
            .check_assets = parsed.value.check_assets,
            .created_ms = parsed.value.created_ms,
        };
        errdefer instance.deinit(allocator);

        if (instance.name.len == 0) {
            allocator.free(instance.name);
            instance.name = try allocator.dupe(u8, id);
        }
        if (instance.schema == 0) instance.schema = schema_version;
        return instance;
    }

    /// Creates the directory layout and writes `instance.json`.
    pub fn create(
        self: *const Store,
        allocator: std.mem.Allocator,
        name: []const u8,
        version_id: []const u8,
    ) !Instance {
        const id = try self.uniqueId(allocator, name);
        errdefer allocator.free(id);

        const dir_path = try std.fs.path.join(allocator, &.{ self.root, id });
        defer allocator.free(dir_path);
        try io_fs.cwd().makePath(dir_path);

        const game_dir = try std.fs.path.join(allocator, &.{ dir_path, "minecraft" });
        defer allocator.free(game_dir);
        try io_fs.cwd().makePath(game_dir);

        var instance = Instance{
            .id = id,
            .name = try allocator.dupe(u8, if (name.len > 0) name else id),
            .version_id = try allocator.dupe(u8, version_id),
            .jvm_args = try allocator.dupe(u8, ""),
            .java_path = try allocator.dupe(u8, ""),
            .created_ms = std.Io.Clock.real.now(core_io.get()).toMilliseconds(),
        };
        errdefer instance.deinit(allocator);

        try self.save(allocator, &instance);
        return instance;
    }

    /// Writes `instance.json` atomically (`.tmp` + rename).
    pub fn save(self: *const Store, allocator: std.mem.Allocator, instance: *const Instance) !void {
        const dir_path = try std.fs.path.join(allocator, &.{ self.root, instance.id });
        defer allocator.free(dir_path);
        try io_fs.cwd().makePath(dir_path);

        const tmp_path = try std.fs.path.join(allocator, &.{ dir_path, "instance.json.tmp" });
        defer allocator.free(tmp_path);
        const final_path = try std.fs.path.join(allocator, &.{ dir_path, "instance.json" });
        defer allocator.free(final_path);

        const json = try jsonz.typed.toSlice(allocator, instance.*, .{ .pretty = true, .indent = 2 });
        defer allocator.free(json);

        {
            const file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
            defer file.close();
            try file.writeAll(json);
            try file.writeAll("\n");
            try file.sync();
        }

        io_fs.cwd().rename(tmp_path, final_path) catch |err| switch (err) {
            error.AccessDenied => {
                io_fs.cwd().deleteFile(final_path) catch {};
                try io_fs.cwd().rename(tmp_path, final_path);
            },
            else => return err,
        };
    }

    /// Deletes the whole instance directory. Missing is not an error.
    pub fn remove(self: *const Store, allocator: std.mem.Allocator, id: []const u8) !void {
        const dir_path = try std.fs.path.join(allocator, &.{ self.root, id });
        defer allocator.free(dir_path);
        io_fs.cwd().deleteTree(dir_path) catch return;
    }

    /// Clones `id` into a new instance named `name`: the whole game directory
    /// (saves, options, mods, ...) plus the per-instance overrides.
    ///
    /// A copy that silently dropped the JVM arguments or the memory override
    /// would not be a copy, so those travel with the files.
    pub fn duplicate(
        self: *const Store,
        allocator: std.mem.Allocator,
        id: []const u8,
        name: []const u8,
    ) !Instance {
        var source = try self.load(allocator, id);
        defer source.deinit(allocator);

        var created = try self.create(allocator, name, source.version_id);
        errdefer {
            self.remove(allocator, created.id) catch {};
            created.deinit(allocator);
        }

        allocator.free(created.jvm_args);
        created.jvm_args = try allocator.dupe(u8, source.jvm_args);
        allocator.free(created.java_path);
        created.java_path = try allocator.dupe(u8, source.java_path);
        created.memory_mb = source.memory_mb;
        created.check_assets = source.check_assets;
        try self.save(allocator, &created);

        const source_dir = try std.fs.path.join(allocator, &.{ self.root, source.id, "minecraft" });
        defer allocator.free(source_dir);
        const dest_dir = try std.fs.path.join(allocator, &.{ self.root, created.id, "minecraft" });
        defer allocator.free(dest_dir);

        var src = io_fs.cwd().openDir(source_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return created,
            else => return err,
        };
        defer src.close();
        var dst = try io_fs.cwd().openDir(dest_dir, .{ .iterate = true });
        defer dst.close();
        try copyDir(src, dst);

        return created;
    }

    fn uniqueId(self: *const Store, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        const base = try slugify(allocator, name);
        defer allocator.free(base);

        var attempt: u32 = 0;
        while (attempt < 1000) : (attempt += 1) {
            const candidate = if (attempt == 0)
                try allocator.dupe(u8, base)
            else
                try std.fmt.allocPrint(allocator, "{s}-{d}", .{ base, attempt });

            const path = try std.fs.path.join(allocator, &.{ self.root, candidate });
            defer allocator.free(path);

            const exists = blk: {
                var dir = io_fs.cwd().openDir(path, .{}) catch break :blk false;
                dir.close();
                break :blk true;
            };
            if (!exists) return candidate;
            allocator.free(candidate);
        }
        return error.TooManyInstances;
    }
};

/// Recursive copy used by `duplicate`.
///
/// Symlinks and other exotic entries are skipped on purpose: an instance is a
/// self-contained game directory, and following links could drag the whole disk
/// into `instances/`.
fn copyDir(source: io_fs.Dir, dest: io_fs.Dir) !void {
    var iterator = source.iterate();
    while (try iterator.next()) |entry| {
        switch (entry.kind) {
            .file => try source.copyFile(entry.name, dest, entry.name, .{}),
            .directory => {
                var child_source = try source.openDir(entry.name, .{ .iterate = true });
                defer child_source.close();
                dest.makeDir(entry.name) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                var child_dest = try dest.openDir(entry.name, .{ .iterate = true });
                defer child_dest.close();
                try copyDir(child_source, child_dest);
            },
            else => {},
        }
    }
}

/// `"My 1.21 World!"` -> `"my-1-21-world"`. Non-ASCII collapses to `-`, which is
/// why an all-CJK name becomes `"instance"` and gets a numeric suffix.
pub fn slugify(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);

    var last_dash = false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            try out.append(allocator, std.ascii.toLower(byte));
            last_dash = false;
        } else if (!last_dash and out.items.len > 0) {
            try out.append(allocator, '-');
            last_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "instance");
    if (out.items.len > 48) out.shrinkRetainingCapacity(48);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "slugify normalizes names" {
    const allocator = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "My 1.21 World!", "my-1-21-world" },
        .{ "  spaced  out  ", "spaced-out" },
        .{ "UPPER_case", "upper-case" },
        .{ "中文名字", "instance" },
        .{ "a", "a" },
        .{ "!!!", "instance" },
    };
    for (cases) |case| {
        const slug = try slugify(allocator, case[0]);
        defer allocator.free(slug);
        try testing.expectEqualStrings(case[1], slug);
    }
}

test "store create, list, save, remove" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const launcher_dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(launcher_dir);

    var store = try Store.init(allocator, launcher_dir);
    defer store.deinit();

    var first = try store.create(allocator, "Default", "26.3");
    defer first.deinit(allocator);

    var second = try store.create(allocator, "Default", "26.1.2");
    defer second.deinit(allocator);

    // Same display name must not collide on disk.
    try testing.expect(!std.mem.eql(u8, first.id, second.id));
    try testing.expectEqualStrings("default", first.id);
    try testing.expectEqualStrings("default-1", second.id);

    // The isolated game directory exists.
    const game_dir = try first.minecraftDir(allocator, store.root);
    defer allocator.free(game_dir);
    var dir = try io_fs.cwd().openDir(game_dir, .{});
    dir.close();

    // Round-trip a changed value.
    first.memory_mb = 4096;
    try store.save(allocator, &first);

    var loaded = try store.load(allocator, first.id);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(u32, 4096), loaded.memory_mb);
    try testing.expectEqualStrings("26.3", loaded.version_id);

    const instances = try store.list(allocator);
    defer Store.freeList(allocator, instances);
    try testing.expectEqual(@as(usize, 2), instances.len);

    try store.remove(allocator, first.id);
    const after = try store.list(allocator);
    defer Store.freeList(allocator, after);
    try testing.expectEqual(@as(usize, 1), after.len);
}

test "duplicate copies the game directory and the overrides" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const launcher_dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(launcher_dir);

    var store = try Store.init(allocator, launcher_dir);
    defer store.deinit();

    var original = try store.create(allocator, "Original", "26.3");
    defer original.deinit(allocator);

    allocator.free(original.jvm_args);
    original.jvm_args = try allocator.dupe(u8, "-XX:+UseG1GC");
    original.memory_mb = 4096;
    original.check_assets = false;
    try store.save(allocator, &original);

    // A world inside the game directory is what makes a copy worth having.
    const world_dir = try std.fs.path.join(
        allocator,
        &.{ launcher_dir, "instances", original.id, "minecraft", "saves", "world" },
    );
    defer allocator.free(world_dir);
    try io_fs.cwd().makePath(world_dir);
    {
        const level_path = try std.fs.path.join(allocator, &.{ world_dir, "level.dat" });
        defer allocator.free(level_path);
        const level = try io_fs.cwd().createFile(level_path, .{ .truncate = true });
        defer level.close();
        try level.writeAll("level");
    }

    var copy = try store.duplicate(allocator, original.id, "Copied");
    defer copy.deinit(allocator);

    try testing.expect(!std.mem.eql(u8, copy.id, original.id));
    try testing.expectEqualStrings("copied", copy.id);
    try testing.expectEqualStrings("Copied", copy.name);
    try testing.expectEqualStrings("26.3", copy.version_id);
    try testing.expectEqualStrings("-XX:+UseG1GC", copy.jvm_args);
    try testing.expectEqual(@as(u32, 4096), copy.memory_mb);
    try testing.expect(!copy.check_assets);

    const copied_level = try std.fs.path.join(
        allocator,
        &.{ launcher_dir, "instances", copy.id, "minecraft", "saves", "world", "level.dat" },
    );
    defer allocator.free(copied_level);
    const data = try io_fs.cwd().readFileAlloc(allocator, copied_level, 64);
    defer allocator.free(data);
    try testing.expectEqualStrings("level", data);
}

test "store skips broken instance entries" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const launcher_dir = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(launcher_dir);

    var store = try Store.init(allocator, launcher_dir);
    defer store.deinit();

    var good = try store.create(allocator, "Good", "26.4-snapshot-5");
    defer good.deinit(allocator);

    // A directory without instance.json, and one with garbage JSON.
    const broken_dir = try std.fs.path.join(allocator, &.{ store.root, "broken" });
    defer allocator.free(broken_dir);
    try io_fs.cwd().makePath(broken_dir);

    const garbage_dir = try std.fs.path.join(allocator, &.{ store.root, "garbage" });
    defer allocator.free(garbage_dir);
    try io_fs.cwd().makePath(garbage_dir);
    const garbage_json = try std.fs.path.join(allocator, &.{ garbage_dir, "instance.json" });
    defer allocator.free(garbage_json);
    {
        const file = try io_fs.cwd().createFile(garbage_json, .{ .truncate = true });
        defer file.close();
        try file.writeAll("{ not json");
    }

    const instances = try store.list(allocator);
    defer Store.freeList(allocator, instances);
    try testing.expectEqual(@as(usize, 1), instances.len);
    try testing.expectEqualStrings("good", instances[0].id);
}
