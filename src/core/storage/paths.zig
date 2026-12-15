const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");

pub const Error = error{ NoAppData, NoLocalAppData };

/// Resolved locations inside a Minecraft installation directory.
///
/// Every path is an owned allocation from `allocator`; call `deinit` with the
/// same allocator to release them.
pub const GameDirs = struct {
    allocator: std.mem.Allocator,
    root: []const u8,
    versions: []const u8,
    libraries: []const u8,
    assets: []const u8,
    assets_objects: []const u8,
    assets_indexes: []const u8,
    log_configs: []const u8,

    pub fn init(allocator: std.mem.Allocator, root: []const u8) !GameDirs {
        // Java changes its working directory to the game folder. Relative
        // classpath entries would otherwise resolve against that folder twice.
        const root_copy = if (std.Io.Dir.path.isAbsolute(root)) try allocator.dupe(u8, root) else blk: {
            const cwd = try std.process.currentPathAlloc(core_io.get(), allocator);
            defer allocator.free(cwd);
            break :blk try std.Io.Dir.path.resolveAlloc(allocator, &.{ cwd, root });
        };
        errdefer allocator.free(root_copy);

        const versions = try std.fs.path.join(allocator, &.{ root_copy, "versions" });
        errdefer allocator.free(versions);
        const libraries = try std.fs.path.join(allocator, &.{ root_copy, "libraries" });
        errdefer allocator.free(libraries);
        const assets = try std.fs.path.join(allocator, &.{ root_copy, "assets" });
        errdefer allocator.free(assets);
        const objects = try std.fs.path.join(allocator, &.{ assets, "objects" });
        errdefer allocator.free(objects);
        const indexes = try std.fs.path.join(allocator, &.{ assets, "indexes" });
        errdefer allocator.free(indexes);
        const log_configs = try std.fs.path.join(allocator, &.{ assets, "log_configs" });
        errdefer allocator.free(log_configs);

        return .{
            .allocator = allocator,
            .root = root_copy,
            .versions = versions,
            .libraries = libraries,
            .assets = assets,
            .assets_objects = objects,
            .assets_indexes = indexes,
            .log_configs = log_configs,
        };
    }

    pub fn deinit(self: *GameDirs) void {
        const a = self.allocator;
        a.free(self.root);
        a.free(self.versions);
        a.free(self.libraries);
        a.free(self.assets);
        a.free(self.assets_objects);
        a.free(self.assets_indexes);
        a.free(self.log_configs);
        self.* = undefined;
    }

    /// `<root>/versions/<id>`
    pub fn versionDir(self: *const GameDirs, id: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.versions, id });
    }

    /// `<root>/versions/<id>/<id>.json`
    pub fn versionJson(self: *const GameDirs, id: []const u8) ![]const u8 {
        const dir = try self.versionDir(id);
        defer self.allocator.free(dir);
        const name = try std.fmt.allocPrint(self.allocator, "{s}.json", .{id});
        defer self.allocator.free(name);
        return std.fs.path.join(self.allocator, &.{ dir, name });
    }

    /// `<root>/versions/<id>/<id>.jar`
    pub fn versionJar(self: *const GameDirs, id: []const u8) ![]const u8 {
        const dir = try self.versionDir(id);
        defer self.allocator.free(dir);
        const name = try std.fmt.allocPrint(self.allocator, "{s}.jar", .{id});
        defer self.allocator.free(name);
        return std.fs.path.join(self.allocator, &.{ dir, name });
    }

    /// `<root>/versions/<id>/natives`
    pub fn nativesDir(self: *const GameDirs, id: []const u8) ![]const u8 {
        const dir = try self.versionDir(id);
        defer self.allocator.free(dir);
        return std.fs.path.join(self.allocator, &.{ dir, "natives" });
    }

    /// `<root>/assets/indexes/<index_id>.json`
    pub fn assetIndexJson(self: *const GameDirs, index_id: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(self.allocator, "{s}.json", .{index_id});
        defer self.allocator.free(name);
        return std.fs.path.join(self.allocator, &.{ self.assets_indexes, name });
    }

    /// `<root>/assets/objects/<hash[0..2]>/<hash>`
    pub fn assetObject(self: *const GameDirs, hash: []const u8) ![]const u8 {
        if (hash.len < 2) return error.InvalidHash;
        return std.fs.path.join(self.allocator, &.{ self.assets_objects, hash[0..2], hash });
    }

    /// `<root>/libraries/<relative path>`
    pub fn library(self: *const GameDirs, relative: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.libraries, relative });
    }

    /// Scans `<root>/versions` for installed versions.
    ///
    /// A directory counts as an installed version only when it holds
    /// `<id>/<id>.json`, which is the same test Minecraft and Prism use to
    /// decide a version is launchable. `prefix` is an optional filter such as
    /// `"26."`. A missing `versions` directory yields an empty list rather than
    /// an error: a fresh install simply has nothing to launch.
    ///
    /// The result is sorted newest-id-first. Each element is owned by
    /// `allocator`; free every one of them, then `deinit` the list.
    pub fn listVersions(
        self: *const GameDirs,
        allocator: std.mem.Allocator,
        prefix: ?[]const u8,
    ) !std.ArrayListUnmanaged([]const u8) {
        var ids = std.ArrayListUnmanaged([]const u8).empty;
        errdefer {
            for (ids.items) |id| allocator.free(id);
            ids.deinit(allocator);
        }

        var dir = io_fs.cwd().openDir(self.versions, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return ids,
            else => return err,
        };
        defer dir.close();

        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .directory) continue;
            if (prefix) |p| {
                if (!std.mem.startsWith(u8, entry.name, p)) continue;
            }

            // `<versions>/<id>/<id>.json` must exist for the version to be usable.
            const json_name = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ entry.name, entry.name });
            defer allocator.free(json_name);
            const probe = dir.openFile(json_name, .{}) catch continue;
            probe.close();

            try ids.ensureUnusedCapacity(allocator, 1);
            ids.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
        }

        // Newest first, so the dropdown opens on the most recent release.
        std.mem.sort([]const u8, ids.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .gt;
            }
        }.lessThan);

        return ids;
    }
};

/// Default Minecraft installation root: `%APPDATA%\\.minecraft` on Windows.
/// The caller owns the returned slice.
pub fn defaultRoot(allocator: std.mem.Allocator) ![]const u8 {
    const appdata = core_io.getEnvVarOwned(allocator, "APPDATA") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return Error.NoAppData,
        else => return err,
    };
    defer allocator.free(appdata);
    return std.fs.path.join(allocator, &.{ appdata, ".minecraft" });
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

/// Resolve launcher-owned data: `%LOCALAPPDATA%\\EzMinecraftLauncher` normally,
/// or `<executable directory>\\data` when the executable's filename contains
/// `portable` (case-insensitive). `local_app_data` is unused in portable mode.
pub fn resolveLauncherDataDir(
    allocator: std.mem.Allocator,
    executable_path: []const u8,
    local_app_data: ?[]const u8,
) ![]u8 {
    const executable_name = std.fs.path.basename(executable_path);
    if (containsIgnoreCase(executable_name, "portable")) {
        const executable_dir = std.fs.path.dirname(executable_path) orelse return error.ExecutableDirectoryUnavailable;
        return std.fs.path.join(allocator, &.{ executable_dir, "data" });
    }
    const local = local_app_data orelse return Error.NoLocalAppData;
    return std.fs.path.join(allocator, &.{ local, "EzMinecraftLauncher" });
}

/// Resolve the current executable and the LocalAppData environment value once.
pub fn launcherDataDirForSelf(allocator: std.mem.Allocator) ![]u8 {
    const executable_path = try std.process.executablePathAlloc(core_io.get(), allocator);
    defer allocator.free(executable_path);

    if (containsIgnoreCase(std.fs.path.basename(executable_path), "portable")) {
        return resolveLauncherDataDir(allocator, executable_path, null);
    }

    const local_app_data = core_io.getEnvVarOwned(allocator, "LOCALAPPDATA") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return Error.NoLocalAppData,
        else => return err,
    };
    defer allocator.free(local_app_data);
    return resolveLauncherDataDir(allocator, executable_path, local_app_data);
}

test "defaultRoot prefers APPDATA" {
    const a = std.testing.allocator;
    const root = defaultRoot(a) catch |err| switch (err) {
        // Environment may be stripped in CI, that is a valid outcome too.
        Error.NoAppData => return,
        else => return err,
    };
    defer a.free(root);
    try std.testing.expect(std.fs.path.isAbsolute(root));
    try std.testing.expect(std.mem.endsWith(u8, root, ".minecraft"));
}

test "launcher data defaults to LocalAppData" {
    const allocator = std.testing.allocator;
    const data_dir = try resolveLauncherDataDir(
        allocator,
        "C:\\Apps\\EzMinecraftLauncher.exe",
        "C:\\Users\\Player\\AppData\\Local",
    );
    defer allocator.free(data_dir);
    try std.testing.expectEqualStrings(
        "C:\\Users\\Player\\AppData\\Local\\EzMinecraftLauncher",
        data_dir,
    );
}

test "portable executable stores data beside itself" {
    const allocator = std.testing.allocator;
    const data_dir = try resolveLauncherDataDir(
        allocator,
        "D:\\Tools\\EzMinecraftLauncher-Portable.exe",
        null,
    );
    defer allocator.free(data_dir);
    try std.testing.expectEqualStrings("D:\\Tools\\data", data_dir);
}

test "portable token in a parent directory does not enable portable mode" {
    const allocator = std.testing.allocator;
    const data_dir = try resolveLauncherDataDir(
        allocator,
        "D:\\portable\\EzMinecraftLauncher.exe",
        "C:\\Users\\Player\\AppData\\Local",
    );
    defer allocator.free(data_dir);
    try std.testing.expectEqualStrings(
        "C:\\Users\\Player\\AppData\\Local\\EzMinecraftLauncher",
        data_dir,
    );
}

test "GameDirs derives the standard layout" {
    const a = std.testing.allocator;
    var dirs = try GameDirs.init(a, "C:\\mc");
    defer dirs.deinit();

    const json = try dirs.versionJson("26.3");
    defer a.free(json);
    try std.testing.expectEqualStrings("C:\\mc\\versions\\26.3\\26.3.json", json);

    const natives = try dirs.nativesDir("26.3");
    defer a.free(natives);
    try std.testing.expectEqualStrings("C:\\mc\\versions\\26.3\\natives", natives);

    const obj = try dirs.assetObject("0123456789abcdef");
    defer a.free(obj);
    try std.testing.expectEqualStrings("C:\\mc\\assets\\objects\\01\\0123456789abcdef", obj);
}

test "assetObject rejects short hashes" {
    const a = std.testing.allocator;
    var dirs = try GameDirs.init(a, "C:\\mc");
    defer dirs.deinit();
    try std.testing.expectError(error.InvalidHash, dirs.assetObject("a"));
}

test "listVersions filters by prefix and requires an id-matching json" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Two 26.x versions, one legacy version, one directory without a json.
    // They live under the `versions` subdirectory, as in a real install.
    try io_fs.Dir.fromRaw(tmp.dir).makePath("versions/26.3");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "versions/26.3/26.3.json", .data = "{}" });
    try io_fs.Dir.fromRaw(tmp.dir).makePath("versions/26.1.2");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "versions/26.1.2/26.1.2.json", .data = "{}" });
    try io_fs.Dir.fromRaw(tmp.dir).makePath("versions/1.21.1");
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "versions/1.21.1/1.21.1.json", .data = "{}" });
    try io_fs.Dir.fromRaw(tmp.dir).makePath("versions/broken");

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    var dirs = try GameDirs.init(a, root);
    defer dirs.deinit();

    var ids = try dirs.listVersions(a, "26.");
    defer {
        for (ids.items) |id| a.free(id);
        ids.deinit(a);
    }

    try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    // Sorted newest first.
    try std.testing.expectEqualStrings("26.3", ids.items[0]);
    try std.testing.expectEqualStrings("26.1.2", ids.items[1]);
}

test "listVersions yields an empty list when versions is absent" {
    const a = std.testing.allocator;
    var dirs = try GameDirs.init(a, "Z:\\definitely-missing-mc-root");
    defer dirs.deinit();

    var ids = try dirs.listVersions(a, null);
    defer ids.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), ids.items.len);
}

test "relative game roots produce absolute paths for Java even before installation" {
    const allocator = std.testing.allocator;
    var dirs = try GameDirs.init(allocator, "game with spaces");
    defer dirs.deinit();
    const jar = try dirs.versionJar("1.6.4");
    defer allocator.free(jar);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(jar));
    try std.testing.expect(std.mem.startsWith(u8, jar, dirs.root));
}
