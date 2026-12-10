//! Persistent launcher configuration.
//!
//! The file lives in the per-user launcher data directory
//! (`%LOCALAPPDATA%\EzMinecraftLauncher\config.json`, or beside a portable build) and is written atomically
//! (temporary file + rename) so a crash mid-write cannot corrupt it. Unknown
//! fields are ignored on read to stay forward compatible, and every string
//! field is owned by the allocator passed to `load`, released by `deinit`.

const std = @import("std");
const jsonz = @import("jsonz");
const paths = @import("paths.zig");
const io_fs = @import("../base/io_fs.zig");

/// Bumped whenever the on-disk meaning of a field changes; `migrate` is the
/// single place that knows how to move older files forward.
pub const schema_version: u32 = 1;

pub const Theme = enum { system, light, dark };
pub const Language = enum { system, zh_cn, en_us };
pub const LogLevel = enum { debug, info, warn, err };

pub const min_memory_mb: u32 = 512;
pub const max_memory_mb: u32 = 65536;

pub const Config = struct {
    schema: u32 = schema_version,
    theme: Theme = .system,
    language: Language = .system,

    /// Game data directory (`.minecraft`). Empty means "use the default".
    game_root: []const u8 = "",
    /// Last used offline username.
    username: []const u8 = "Player",
    /// Instance id selected in the sidebar, empty when none.
    selected_instance: []const u8 = "",
    /// Explicit java executable override; empty means auto-detect.
    java_path: []const u8 = "",
    memory_mb: u32 = 2048,
    /// Extra JVM arguments, space separated (quoted values are kept verbatim).
    jvm_args: []const u8 = "",
    check_assets: bool = true,
    log_level: LogLevel = .info,

    pub const default_username = "Player";

    /// Free every owned string. Safe on a zeroed/`defaults`-built value.
    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.game_root);
        allocator.free(self.username);
        allocator.free(self.selected_instance);
        allocator.free(self.java_path);
        allocator.free(self.jvm_args);
        self.* = undefined;
    }

    /// Defaults with every owned string allocated from `allocator`.
    pub fn defaults(allocator: std.mem.Allocator) !Config {
        const game_root = paths.defaultRoot(allocator) catch |err| switch (err) {
            error.NoAppData => try allocator.dupe(u8, ""),
            else => return err,
        };
        errdefer allocator.free(game_root);

        return .{
            .game_root = game_root,
            .username = try allocator.dupe(u8, default_username),
            .selected_instance = try allocator.dupe(u8, ""),
            .java_path = try allocator.dupe(u8, ""),
            .jvm_args = try allocator.dupe(u8, ""),
        };
    }

    /// Clamp/repair values that came from disk. Never fails: a bad value is
    /// replaced by its default instead of aborting the launcher.
    pub fn sanitize(self: *Config) void {
        self.memory_mb = @max(min_memory_mb, @min(self.memory_mb, max_memory_mb));
        if (self.schema == 0) self.schema = schema_version;
    }
};

pub const LoadError = error{
    OutOfMemory,
    InvalidConfig,
};

/// Path of the config file inside `dir`.
pub fn configPath(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dir, "config.json" });
}

/// Load the config at `path`, falling back to defaults when it does not exist.
pub fn load(allocator: std.mem.Allocator, path: []const u8) !Config {
    const file = io_fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const defaults = try Config.defaults(allocator);
            return defaults;
        },
        else => return err,
    };
    defer file.close();

    const raw = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(raw);

    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) {
        return try Config.defaults(allocator);
    }

    var parsed = jsonz.typed.parse(
        Config,
        allocator,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return LoadError.InvalidConfig,
    };
    defer parsed.deinit();

    var config = parsed.value;
    config.game_root = try allocator.dupe(u8, config.game_root);
    errdefer allocator.free(config.game_root);
    config.username = try allocator.dupe(u8, config.username);
    errdefer allocator.free(config.username);
    config.selected_instance = try allocator.dupe(u8, config.selected_instance);
    errdefer allocator.free(config.selected_instance);
    config.java_path = try allocator.dupe(u8, config.java_path);
    errdefer allocator.free(config.java_path);
    config.jvm_args = try allocator.dupe(u8, config.jvm_args);
    errdefer allocator.free(config.jvm_args);

    if (config.username.len == 0) {
        allocator.free(config.username);
        config.username = try allocator.dupe(u8, Config.default_username);
    }
    if (config.game_root.len == 0) {
        allocator.free(config.game_root);
        config.game_root = paths.defaultRoot(allocator) catch try allocator.dupe(u8, "");
    }
    config.sanitize();
    return config;
}

/// Write `config` to `path` atomically: a full temporary file is synced to
/// disk before it replaces the real one, so readers never observe a partial
/// document.
pub fn save(allocator: std.mem.Allocator, config: Config, path: []const u8) !void {
    const json = try jsonz.typed.toSlice(allocator, config, .{ .pretty = true, .indent = 2 });
    defer allocator.free(json);

    if (std.fs.path.dirname(path)) |dir| {
        try io_fs.cwd().makePath(dir);
    }

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    {
        const file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
        defer file.close();
        try file.writeAll(json);
        try file.writeAll("\n");
        try file.sync();
    }

    io_fs.cwd().rename(tmp_path, path) catch |err| switch (err) {
        error.AccessDenied => {
            // Windows refuses to replace an existing file with rename in some
            // configurations; delete it first and retry once.
            io_fs.cwd().deleteFile(path) catch {};
            try io_fs.cwd().rename(tmp_path, path);
        },
        else => return err,
    };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn tempConfigPath(allocator: std.mem.Allocator, dir: io_fs.Dir) ![]u8 {
    const real = try dir.realpathAlloc(allocator, ".");
    defer allocator.free(real);
    return std.fs.path.join(allocator, &.{ real, "config.json" });
}

test "defaults allocate every owned string" {
    const a = testing.allocator;
    var config = try Config.defaults(a);
    defer config.deinit(a);

    try testing.expectEqualStrings(Config.default_username, config.username);
    try testing.expectEqualStrings("", config.jvm_args);
    try testing.expect(config.memory_mb >= min_memory_mb);
}

test "save then load round-trips values" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir_path);
    const path = try std.fs.path.join(a, &.{ dir_path, "config.json" });
    defer a.free(path);

    var original = try Config.defaults(a);
    defer original.deinit(a);
    a.free(original.username);
    original.username = try a.dupe(u8, "TestUser");
    a.free(original.jvm_args);
    original.jvm_args = try a.dupe(u8, "-XX:+UseG1GC");
    original.memory_mb = 4096;
    original.theme = .dark;
    original.language = .en_us;
    original.check_assets = false;

    try save(a, original, path);

    var loaded = try load(a, path);
    defer loaded.deinit(a);

    try testing.expectEqualStrings("TestUser", loaded.username);
    try testing.expectEqualStrings("-XX:+UseG1GC", loaded.jvm_args);
    try testing.expectEqual(@as(u32, 4096), loaded.memory_mb);
    try testing.expectEqual(Theme.dark, loaded.theme);
    try testing.expectEqual(Language.en_us, loaded.language);
    try testing.expect(!loaded.check_assets);
}

test "missing file yields defaults" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings(Config.default_username, config.username);
}

test "unknown fields are ignored" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{
        .sub_path = "config.json",
        .data =
        \\{"username":"Steve","future_field":123,"nested":{"a":[1,2,3]}}
        ,
    });

    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings("Steve", config.username);
}

test "corrupt file is reported, not silently accepted" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "config.json", .data = "{ not json" });
    try testing.expectError(LoadError.InvalidConfig, load(a, path));
}

test "empty file yields defaults" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "config.json", .data = "  \r\n\t " });
    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings(Config.default_username, config.username);
}

test "sanitize clamps memory and repairs schema" {
    var config = Config{
        .schema = 0,
        .game_root = "",
        .username = "",
        .selected_instance = "",
        .java_path = "",
        .jvm_args = "",
        .memory_mb = 1,
    };
    config.sanitize();
    try testing.expectEqual(min_memory_mb, config.memory_mb);
    try testing.expectEqual(schema_version, config.schema);

    config.memory_mb = 1_000_000;
    config.sanitize();
    try testing.expectEqual(max_memory_mb, config.memory_mb);
}
