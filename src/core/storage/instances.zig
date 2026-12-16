//! Instance store.
//!
//! A *version* is what Mojang ships; an *instance* is a user-visible game that
//! points at a version. By default an instance owns an isolated directory so two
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

pub const ExternalMode = enum { game_only, full };

pub const Instance = struct {
    resolution: ?[2]u16 = null,
    external_path: ?[]const u8 = null,
    external_mode: ExternalMode = .game_only,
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
        if (self.external_path) |path| allocator.free(path);
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.version_id);
        allocator.free(self.jvm_args);
        allocator.free(self.java_path);
        self.* = undefined;
    }

    /// Owned game directory. Never recreate a missing external folder.
    pub fn minecraftDir(self: *const Instance, allocator: std.mem.Allocator, store_root: []const u8) ![]u8 {
        if (self.external_path) |path| return resolveExternal(allocator, store_root, path);
        try validateId(self.id);
        return std.Io.Dir.path.join(allocator, &.{ store_root, self.id, "minecraft" });
    }
};

fn validateId(id: []const u8) !void {
    if (id.len == 0) return error.InvalidInstanceId;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidInstanceId;
}

pub fn validateResolution(size: [2]u16) !void {
    if (size[0] < 320 or size[0] > 16384 or size[1] < 200 or size[1] > 16384) return error.InvalidResolution;
}
fn validate(instance: *const Instance) !void {
    try validateId(instance.id);
    if (instance.resolution) |size| try validateResolution(size);
    if (instance.external_path) |path| {
        try validateExternalPath(path);
    } else if (instance.external_mode == .full) return error.InvalidExternalPath;
}

fn validateExternalPath(path: []const u8) !void {
    if (std.mem.findScalar(u8, path, 0) != null or !std.Io.Dir.path.isAbsolute(path)) return error.InvalidExternalPath;
    if (@import("builtin").target.os.tag == .windows) switch (std.Io.Dir.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute => {},
        else => return error.InvalidExternalPath,
    };
}

fn containsPath(parent: []const u8, child: []const u8) bool {
    if (child.len < parent.len or !std.ascii.eqlIgnoreCase(parent, child[0..parent.len])) return false;
    return child.len == parent.len or parent[parent.len - 1] == std.Io.Dir.path.sep or child[parent.len] == std.Io.Dir.path.sep;
}

/// Resolve links before checking for overlap with launcher-owned instance trees.
pub fn resolveExternal(gpa: std.mem.Allocator, store_root: []const u8, path: []const u8) ![]u8 {
    try validateExternalPath(path);
    var folder = try io_fs.openDirAbsolute(path, .{});
    defer folder.close();
    const resolved = try folder.realpathAlloc(gpa, ".");
    errdefer gpa.free(resolved);
    var store = try io_fs.cwd().openDir(store_root, .{});
    defer store.close();
    const root = try store.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    if (containsPath(root, resolved) or containsPath(resolved, root)) return error.InstanceStoreOverlap;
    return resolved;
}

fn clone(gpa: std.mem.Allocator, value: Instance) !Instance {
    try validate(&value);
    var copy = value;
    copy.id = try gpa.dupe(u8, value.id);
    errdefer gpa.free(copy.id);
    copy.name = try gpa.dupe(u8, value.name);
    errdefer gpa.free(copy.name);
    copy.version_id = try gpa.dupe(u8, value.version_id);
    errdefer gpa.free(copy.version_id);
    copy.jvm_args = try gpa.dupe(u8, value.jvm_args);
    errdefer gpa.free(copy.jvm_args);
    copy.java_path = try gpa.dupe(u8, value.java_path);
    errdefer gpa.free(copy.java_path);
    if (value.external_path) |path| copy.external_path = try gpa.dupe(u8, path);
    return copy;
}

pub const Association = struct {
    path: []const u8,
    mode: ExternalMode,
    version_id: []const u8,
    previous: ?*const Instance = null,
};

/// Save only launcher metadata. A relink keeps the original identity and overrides.
pub fn saveExternal(store: *const Store, gpa: std.mem.Allocator, link: Association) !Instance {
    const path = try resolveExternal(gpa, store.root, link.path);
    defer gpa.free(path);
    if (link.version_id.len == 0) return error.NoVersion;
    const name = std.Io.Dir.path.basename(path);
    const id = if (link.previous == null) try store.uniqueId(gpa, name) else null;
    defer if (id) |owned| gpa.free(owned);
    var candidate = if (link.previous) |previous| blk: {
        if (previous.external_path == null) return error.NotExternal;
        break :blk previous.*;
    } else Instance{ .name = name, .id = id orelse return error.InvalidInstanceId, .version_id = link.version_id, .created_ms = std.Io.Clock.real.now(core_io.get()).toMilliseconds() };
    candidate.external_path = path;
    candidate.external_mode = link.mode;
    candidate.version_id = link.version_id;
    var result = try clone(gpa, candidate);
    errdefer result.deinit(gpa);
    try store.save(gpa, &result);
    return result;
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    /// `<launcher_dir>/instances`.
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, launcher_dir: []const u8) !Store {
        const root = try std.Io.Dir.path.join(allocator, &.{ launcher_dir, "instances" });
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
            var instance = self.load(allocator, entry.name) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue, // Broken entries do not hide healthy profiles.
            };
            errdefer instance.deinit(allocator);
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
        try validateId(id);
        return std.Io.Dir.path.join(allocator, &.{ self.root, id, "instance.json" });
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

        var value = parsed.value;
        value.id = id;
        if (value.name.len == 0) value.name = id;
        if (value.schema == 0) value.schema = schema_version;
        return clone(allocator, value);
    }

    /// Creates the directory layout and writes `instance.json`.
    pub fn create(
        self: *const Store,
        allocator: std.mem.Allocator,
        name: []const u8,
        version_id: []const u8,
    ) !Instance {
        const id = try self.uniqueId(allocator, name);
        defer allocator.free(id);

        const dir_path = try std.Io.Dir.path.join(allocator, &.{ self.root, id });
        defer allocator.free(dir_path);
        try io_fs.cwd().makePath(dir_path);

        const game_dir = try std.Io.Dir.path.join(allocator, &.{ dir_path, "minecraft" });
        defer allocator.free(game_dir);
        try io_fs.cwd().makePath(game_dir);

        var instance = try clone(allocator, .{
            .id = id,
            .name = if (name.len > 0) name else id,
            .version_id = version_id,
            .created_ms = std.Io.Clock.real.now(core_io.get()).toMilliseconds(),
        });
        errdefer instance.deinit(allocator);

        try self.save(allocator, &instance);
        return instance;
    }

    /// Replace metadata atomically without deleting the old profile on failure.
    pub fn save(self: *const Store, allocator: std.mem.Allocator, instance: *const Instance) !void {
        try validate(instance);
        const dir_path = try std.Io.Dir.path.join(allocator, &.{ self.root, instance.id });
        defer allocator.free(dir_path);
        try io_fs.cwd().makePath(dir_path);

        var dir = try io_fs.cwd().openDir(dir_path, .{ .follow_symlinks = false });
        defer dir.close();
        const json = try jsonz.typed.toSlice(allocator, instance.*, .{ .pretty = true, .indent = 2 });
        defer allocator.free(json);
        const io = core_io.get();
        const tmp = "instance.json.tmp";
        const pending = dir.createFile(tmp, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.AccessDenied,
            else => return err,
        };
        errdefer dir.deleteFile(tmp) catch |err| std.log.warn("{s}: temporary file cleanup: {s}", .{ instance.id, @errorName(err) });
        {
            defer pending.close();
            try pending.writeAll(json);
            try pending.writeAll("\n");
            try pending.sync();
        }
        try dir.raw.rename(tmp, dir.raw, "instance.json", io);
    }

    /// External instances own only their metadata, even when the target is offline.
    pub fn remove(self: *const Store, allocator: std.mem.Allocator, id: []const u8) !void {
        var instance = self.load(allocator, id) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer instance.deinit(allocator);
        var root = try io_fs.cwd().openDir(self.root, .{});
        defer root.close();
        if (instance.external_path != null) {
            {
                var metadata = try root.openDir(id, .{ .follow_symlinks = false });
                defer metadata.close();
                try metadata.deleteFile("instance.json");
            }
            root.raw.deleteDir(core_io.get(), id) catch |err| switch (err) {
                error.DirNotEmpty => return, // Preserve unrelated files in the metadata folder.
                else => return err,
            };
            return;
        }
        try root.deleteTree(id);
    }

    /// Always produce an independent managed profile. Copy game files only
    /// when the source is owned by the launcher.
    pub fn duplicate(
        self: *const Store,
        allocator: std.mem.Allocator,
        id: []const u8,
        name: []const u8,
    ) !Instance {
        var source = try self.load(allocator, id);
        defer source.deinit(allocator);

        const new_id = try self.uniqueId(allocator, name);
        defer allocator.free(new_id);
        var candidate = source;
        candidate.id = new_id;
        candidate.external_path = null;
        candidate.external_mode = .game_only;
        candidate.name = if (name.len == 0) new_id else name;
        candidate.created_ms = std.Io.Clock.real.now(core_io.get()).toMilliseconds();
        var created = try clone(allocator, candidate);
        errdefer created.deinit(allocator);
        try self.save(allocator, &created);
        errdefer self.remove(allocator, created.id) catch |err| std.log.warn("copy cleanup {s}: {s}", .{ created.id, @errorName(err) });

        const dest_dir = try created.minecraftDir(allocator, self.root);
        defer allocator.free(dest_dir);
        try io_fs.cwd().makePath(dest_dir);
        if (source.external_path != null) return created;

        const source_dir = try source.minecraftDir(allocator, self.root);
        defer allocator.free(source_dir);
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
                try allocator.print("{s}-{d}", .{ base, attempt });

            errdefer allocator.free(candidate);
            const path = try std.Io.Dir.path.join(allocator, &.{ self.root, candidate });
            defer allocator.free(path);
            var dir = io_fs.cwd().openDir(path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return candidate,
                else => return err,
            };
            dir.close();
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
    const world_dir = try std.Io.Dir.path.join(
        allocator,
        &.{ launcher_dir, "instances", original.id, "minecraft", "saves", "world" },
    );
    defer allocator.free(world_dir);
    try io_fs.cwd().makePath(world_dir);
    {
        const level_path = try std.Io.Dir.path.join(allocator, &.{ world_dir, "level.dat" });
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

    const copied_level = try std.Io.Dir.path.join(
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
    const broken_dir = try std.Io.Dir.path.join(allocator, &.{ store.root, "broken" });
    defer allocator.free(broken_dir);
    try io_fs.cwd().makePath(broken_dir);

    const garbage_dir = try std.Io.Dir.path.join(allocator, &.{ store.root, "garbage" });
    defer allocator.free(garbage_dir);
    try io_fs.cwd().makePath(garbage_dir);
    const garbage_json = try std.Io.Dir.path.join(allocator, &.{ garbage_dir, "instance.json" });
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

test "external relink and removal never own the original directories" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = io_fs.Dir.fromRaw(tmp.dir);
    const root = try base.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    var store = try Store.init(gpa, root);
    defer store.deinit();
    for ([_][]const u8{ "one", "two" }) |name| try base.makeDir(name);
    try base.writeFile(.{ .sub_path = "one/world", .data = "save" });
    const one = try base.realpathAlloc(gpa, "one");
    defer gpa.free(one);
    const two = try base.realpathAlloc(gpa, "two");
    defer gpa.free(two);
    var original = try saveExternal(&store, gpa, .{ .path = one, .mode = .game_only, .version_id = "26.3" });
    defer original.deinit(gpa);
    original.resolution = .{ 1280, 720 };
    try store.save(gpa, &original);
    var copy = try store.duplicate(gpa, original.id, "copy");
    defer copy.deinit(gpa);
    try testing.expectEqual(@as(?[2]u16, .{ 1280, 720 }), copy.resolution);
    const dir = try copy.minecraftDir(gpa, store.root);
    defer gpa.free(dir);
    try testing.expect(copy.external_path == null and copy.external_mode == .game_only);
    try testing.expect(!std.mem.eql(u8, one, dir));
    var independent = try io_fs.openDirAbsolute(dir, .{ .iterate = true });
    defer independent.close();
    var entries = independent.iterate();
    try testing.expect(try entries.next() == null);
    var moved = try saveExternal(&store, gpa, .{ .previous = &original, .path = two, .mode = .full, .version_id = "26.1" });
    defer moved.deinit(gpa);
    try testing.expectEqualStrings(original.id, moved.id);
    try tmp.dir.deleteDir(testing.io, "two");
    var loaded = try store.load(gpa, original.id);
    defer loaded.deinit(gpa);
    try testing.expectEqual(ExternalMode.full, loaded.external_mode);
    try testing.expectError(error.FileNotFound, loaded.minecraftDir(gpa, store.root));
    try store.remove(gpa, original.id);
    try testing.expectError(error.FileNotFound, store.load(gpa, original.id));
    try testing.expectError(error.InstanceStoreOverlap, resolveExternal(gpa, store.root, store.root));
    try testing.expectError(error.InvalidInstanceId, store.remove(gpa, "../one"));
    const world = try base.readFileAlloc(gpa, "one/world", 16);
    defer gpa.free(world);
    try testing.expectEqualStrings("save", world);
}
