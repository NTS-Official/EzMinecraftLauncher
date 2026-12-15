//! Discover Java from local release metadata without running candidate executables.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");

pub const Error = error{
    NoJavaFound,
    NoCompatibleJava,
    VersionProbeFailed,
};

pub const Java = struct {
    /// Absolute path to the executable, preferring `javaw.exe` on Windows.
    path: []const u8,
    /// Major version read from the install's `release` file, e.g. 21 or 8.
    major: u32,
    /// Automatic selection only returns compatible installations. A path supplied
    /// explicitly can have unknown metadata; check its major with isCompatible.
    meets_requirement: bool = true,

    pub fn deinit(self: Java, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Reads the `JAVA_VERSION` property from a JDK/JRE `release` file.
/// Handles both modern versions (`21.0.2`, `25-ea`) and legacy `1.x` versions.
pub fn parseReleaseVersionMajor(bytes: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, line[0..eq], " \t"), "JAVA_VERSION")) continue;
        var version = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (version.len >= 2 and version[0] == '"' and version[version.len - 1] == '"') {
            version = version[1 .. version.len - 1];
        }
        return parseVersionValue(version);
    }
    return null;
}

fn parseVersionValue(version: []const u8) ?u32 {
    const value = if (std.mem.startsWith(u8, version, "1.")) version[2..] else version;
    var end: usize = 0;
    while (end < value.len and std.ascii.isDigit(value[end])) end += 1;
    if (end == 0) return null;
    if (end < value.len and (end + 1 == value.len or std.mem.findScalar(u8, ".-+_u", value[end]) == null)) return null;
    const major = std.fmt.parseInt(u32, value[0..end], 10) catch return null;
    return if (major > 0) major else null;
}

/// Managed installs keep this file until every download has been verified.
pub const install_marker = ".emcl-installing";

/// Reads the install's release metadata without launching the executable.
pub fn probeVersion(allocator: std.mem.Allocator, exe_path: []const u8) ?u32 {
    const bin_dir = std.Io.Dir.path.dirname(exe_path) orelse return null;
    const home = if (std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(bin_dir), "bin"))
        (std.Io.Dir.path.dirname(bin_dir) orelse return null)
    else
        bin_dir;
    const marker = std.Io.Dir.path.join(allocator, &.{ home, install_marker }) catch return null;
    defer allocator.free(marker);
    if (fileExists(marker)) return null;
    return readReleaseVersion(allocator, home);
}

fn readReleaseVersion(allocator: std.mem.Allocator, home: []const u8) ?u32 {
    const release_path = std.Io.Dir.path.join(allocator, &.{ home, "release" }) catch return null;
    defer allocator.free(release_path);
    const bytes = io_fs.cwd().readFileAlloc(allocator, release_path, 64 * 1024) catch return null;
    defer allocator.free(bytes);
    return parseReleaseVersionMajor(bytes);
}

/// Wraps a user-chosen executable, reading the install's release metadata.
pub fn fromPath(allocator: std.mem.Allocator, exe_path: []const u8) !Java {
    const owned = try allocator.dupe(u8, exe_path);
    const major = if (fileExists(exe_path)) probeVersion(allocator, exe_path) orelse 0 else 0;
    return .{ .path = owned, .major = major, .meets_requirement = major != 0 };
}

const max_candidates = 32;

fn resolvedExecutable(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(core_io.get(), path, &buffer) catch
        return std.Io.Dir.path.resolveAlloc(allocator, &.{path});
    return allocator.dupe(u8, buffer[0..len]);
}

fn sameBin(left: []const u8, right: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.Io.Dir.path.dirname(left) orelse left, std.Io.Dir.path.dirname(right) orelse right);
}

/// Compares physical installation directories (resolving aliases when possible).
pub fn sameInstallation(
    allocator: std.mem.Allocator,
    left_exe_path: []const u8,
    right_exe_path: []const u8,
) std.mem.Allocator.Error!bool {
    const left = try resolvedExecutable(allocator, left_exe_path);
    defer allocator.free(left);
    const right = try resolvedExecutable(allocator, right_exe_path);
    defer allocator.free(right);
    return sameBin(left, right);
}

fn addCandidate(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Runtime),
    exe_path: []const u8,
) !void {
    if (list.items.len >= max_candidates) return;
    const path = try resolvedExecutable(allocator, exe_path);
    errdefer allocator.free(path);
    for (list.items) |existing| {
        if (sameBin(existing.path, path)) {
            allocator.free(path);
            return;
        }
    }
    const major = probeVersion(allocator, path) orelse {
        allocator.free(path);
        return;
    };
    try list.append(allocator, .{ .path = path, .major = major });
}

fn scanJavaHome(allocator: std.mem.Allocator, list: *std.ArrayList(Runtime), home: []const u8) !void {
    if (list.items.len >= max_candidates) return;
    const bin = try std.Io.Dir.path.join(allocator, &.{ home, "bin" });
    defer allocator.free(bin);
    try scanBin(allocator, list, bin);
}

fn fileExists(path: []const u8) bool {
    const stat = io_fs.cwd().statFile(path) catch return false;
    return stat.kind == .file;
}

fn scanBin(allocator: std.mem.Allocator, list: *std.ArrayList(Runtime), bin: []const u8) !void {
    for ([_][]const u8{ "javaw.exe", "java.exe" }) |name| {
        const candidate = try std.Io.Dir.path.join(allocator, &.{ bin, name });
        defer allocator.free(candidate);
        if (fileExists(candidate)) try addCandidate(allocator, list, candidate);
    }
}

const MAX_PROGRAM_FILES_ENTRIES: usize = 128;
const MAX_VENDOR_INSTALLS: usize = 32;
const MAX_PATH_ENTRIES: usize = 128;

fn scanChildHomes(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(Runtime),
    parent: []const u8,
    max_entries: usize,
) !void {
    var dir = io_fs.cwd().openDir(parent, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    var entries_seen: usize = 0;
    while (entries_seen < max_entries and candidates.items.len < max_candidates) {
        const entry = (it.next() catch return) orelse break;
        entries_seen += 1;
        if (entry.kind != .directory) continue;
        const child = try std.Io.Dir.path.join(allocator, &.{ parent, entry.name });
        defer allocator.free(child);
        try scanJavaHome(allocator, candidates, child);
    }
}

/// Searches only the root, direct children, and one install level below each
/// vendor directory; both directory levels are bounded to avoid a drive crawl.
fn scanProgramFilesRoot(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(Runtime),
    root: []const u8,
) !void {
    try scanJavaHome(allocator, candidates, root);
    var dir = io_fs.openDirAbsolute(root, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    var entries_seen: usize = 0;
    while (entries_seen < MAX_PROGRAM_FILES_ENTRIES and candidates.items.len < max_candidates) {
        const entry = (it.next() catch return) orelse break;
        entries_seen += 1;
        if (entry.kind != .directory) continue;
        const child = try std.Io.Dir.path.join(allocator, &.{ root, entry.name });
        defer allocator.free(child);
        try scanJavaHome(allocator, candidates, child);
        try scanChildHomes(allocator, candidates, child, MAX_VENDOR_INSTALLS);
    }
}

/// Enumerates environment-provided locations first, then bounded Program Files
/// roots. No filesystem-wide recursive search occurs during normal discovery.
fn collectCandidates(allocator: std.mem.Allocator, candidates: *std.ArrayList(Runtime)) !void {
    if (core_io.getEnvVarOwned(allocator, "MCL_JAVA")) |override| {
        defer allocator.free(override);
        if (fileExists(override)) {
            try addCandidate(allocator, candidates, override);
        } else {
            try scanJavaHome(allocator, candidates, override);
        }
    } else |_| {}

    if (core_io.getEnvVarOwned(allocator, "JAVA_HOME")) |home| {
        defer allocator.free(home);
        try scanJavaHome(allocator, candidates, home);
    } else |_| {}

    if (core_io.getEnvVarOwned(allocator, "PATH")) |path_var| {
        defer allocator.free(path_var);
        var it = std.mem.splitScalar(u8, path_var, ';');
        var entries_seen: usize = 0;
        while (entries_seen < MAX_PATH_ENTRIES) {
            const raw_dir = it.next() orelse break;
            entries_seen += 1;
            const dir_path = std.mem.trim(u8, raw_dir, " \t\"");
            if (dir_path.len == 0) continue;
            try scanBin(allocator, candidates, dir_path);
        }
    } else |_| {}

    const root_vars = [_][]const u8{ "ProgramFiles", "ProgramFiles(x86)" };
    for (root_vars) |name| {
        if (core_io.getEnvVarOwned(allocator, name)) |root| {
            defer allocator.free(root);
            try scanProgramFilesRoot(allocator, candidates, root);
        } else |_| {}
        if (candidates.items.len >= max_candidates) return;
    }
}

/// A runtime discovered on this machine, for the "Java 运行时" settings page.
pub const Runtime = struct {
    path: []const u8,
    major: u32,
};

pub fn freeRuntimes(allocator: std.mem.Allocator, runtimes: []Runtime) void {
    for (runtimes) |runtime| allocator.free(runtime.path);
    allocator.free(runtimes);
}

/// Java 8 games need that exact major. Unknown versions are never auto-selected.
pub fn isCompatible(major: u32, required: ?u32) bool {
    if (major == 0) return false;
    const minimum = required orelse return true;
    return if (minimum == 8) major == 8 else major >= minimum;
}

/// Returns the first installation of the smallest compatible major, in any order.
pub fn bestIndex(runtimes: []const Runtime, required: ?u32) ?usize {
    var best: ?usize = null;
    for (runtimes, 0..) |runtime, index| {
        if (!isCompatible(runtime.major, required)) continue;
        if (best) |previous| {
            if (runtime.major >= runtimes[previous].major) continue;
        }
        best = index;
    }
    return best;
}

/// System installations, newest first. Release with freeRuntimes.
pub fn scan(allocator: std.mem.Allocator) ![]Runtime {
    return scanLocations(allocator, null);
}

/// Also searches <launcher_dir>/runtimes/<component> before the bounded system
/// search. Ties keep discovery order. Release with freeRuntimes.
pub fn scanWithManaged(allocator: std.mem.Allocator, launcher_dir: []const u8) ![]Runtime {
    return scanLocations(allocator, launcher_dir);
}

fn scanLocations(allocator: std.mem.Allocator, launcher_dir: ?[]const u8) ![]Runtime {
    var candidates: std.ArrayList(Runtime) = .empty;
    errdefer {
        for (candidates.items) |candidate| allocator.free(candidate.path);
        candidates.deinit(allocator);
    }

    if (launcher_dir) |root| {
        const managed = try std.Io.Dir.path.join(allocator, &.{ root, "runtimes" });
        defer allocator.free(managed);
        try scanChildHomes(allocator, &candidates, managed, MAX_VENDOR_INSTALLS);
    }
    try collectCandidates(allocator, &candidates);

    const runtimes = try candidates.toOwnedSlice(allocator);
    std.mem.sort(Runtime, runtimes, {}, struct {
        fn lessThan(_: void, a: Runtime, b: Runtime) bool {
            return a.major > b.major;
        }
    }.lessThan);
    return runtimes;
}

/// Returns an owned system Java or NoJavaFound / NoCompatibleJava.
pub fn find(allocator: std.mem.Allocator, required_major: ?u32) !Java {
    const runtimes = try scan(allocator);
    defer freeRuntimes(allocator, runtimes);
    return selectJava(allocator, runtimes, required_major);
}

/// Like find, including managed components. Release the result with Java.deinit.
pub fn findWithManaged(allocator: std.mem.Allocator, required: ?u32, launcher_dir: []const u8) !Java {
    const runtimes = try scanWithManaged(allocator, launcher_dir);
    defer freeRuntimes(allocator, runtimes);
    return selectJava(allocator, runtimes, required);
}

fn selectJava(allocator: std.mem.Allocator, runtimes: []const Runtime, required: ?u32) !Java {
    if (runtimes.len == 0) return Error.NoJavaFound;
    const index = bestIndex(runtimes, required) orelse return Error.NoCompatibleJava;
    const chosen = runtimes[index];
    return .{ .path = try allocator.dupe(u8, chosen.path), .major = chosen.major };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parseReleaseVersionMajor handles modern, legacy, and early access versions" {
    try std.testing.expectEqual(@as(u32, 21), parseReleaseVersionMajor(
        "IMPLEMENTOR=\"Eclipse Adoptium\"\nJAVA_VERSION=\"21.0.2\"\n",
    ).?);
    try std.testing.expectEqual(@as(u32, 8), parseReleaseVersionMajor(
        "JAVA_VERSION=\"1.8.0_400\"\n",
    ).?);
    try std.testing.expectEqual(@as(u32, 25), parseReleaseVersionMajor(
        "JAVA_VERSION=\"25-ea\"\n",
    ).?);
    try std.testing.expectEqual(@as(u32, 17), parseReleaseVersionMajor(
        "JAVA_VERSION=17\n",
    ).?);
    try std.testing.expectEqual(@as(?u32, 8), parseReleaseVersionMajor("JAVA_VERSION = \"8u51\"\r\n"));
    try std.testing.expect(parseReleaseVersionMajor("JAVA_VERSION=0") == null);
    try std.testing.expect(parseReleaseVersionMajor("JAVA_VERSION=17oops") == null);
    try std.testing.expect(parseReleaseVersionMajor("IMPLEMENTOR=\"Vendor\"\n") == null);
    try std.testing.expect(parseReleaseVersionMajor("JAVA_VERSION=\"bad\"\n") == null);
}

test "probeVersion reads bounded release metadata without launching java" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    try dir.makePath("jdk/bin");
    {
        var release = try dir.createFile("jdk/release", .{ .truncate = true });
        defer release.close();
        try release.writeAll("JAVA_VERSION=\"22.0.1\"\n");
    }
    {
        var executable = try dir.createFile("jdk/bin/java.exe", .{ .truncate = true });
        defer executable.close();
        try executable.writeAll("not executed");
    }

    const home = try dir.realpathAlloc(allocator, "jdk");
    defer allocator.free(home);
    const exe_path = try std.Io.Dir.path.join(allocator, &.{ home, "bin", "java.exe" });
    defer allocator.free(exe_path);
    try std.testing.expectEqual(@as(?u32, 22), probeVersion(allocator, exe_path));
}

test "candidate collection deduplicates installation aliases but keeps distinct installs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    try dir.makePath("jdk/bin");
    try dir.makePath("other/bin");

    for ([_][]const u8{ "jdk", "other" }) |home| {
        const release_path = try std.Io.Dir.path.join(allocator, &.{ home, "release" });
        defer allocator.free(release_path);
        var release = try dir.createFile(release_path, .{ .truncate = true });
        defer release.close();
        try release.writeAll("JAVA_VERSION=21.0.1\n");
    }

    for ([_][]const u8{ "jdk/bin/java.exe", "jdk/bin/javaw.exe", "other/bin/java.exe" }) |relative_path| {
        var executable = try dir.createFile(relative_path, .{ .truncate = true });
        defer executable.close();
        try executable.writeAll("not executed");
    }

    const jdk_home = try dir.realpathAlloc(allocator, "jdk");
    defer allocator.free(jdk_home);
    const other_home = try dir.realpathAlloc(allocator, "other");
    defer allocator.free(other_home);
    const java_path = try std.Io.Dir.path.join(allocator, &.{ jdk_home, "bin", "java.exe" });
    defer allocator.free(java_path);
    const javaw_path = try std.Io.Dir.path.join(allocator, &.{ jdk_home, "bin", "javaw.exe" });
    defer allocator.free(javaw_path);
    const alias_path = try std.Io.Dir.path.join(allocator, &.{ jdk_home, "bin", "..", "bin", "java.exe" });
    defer allocator.free(alias_path);
    const other_java_path = try std.Io.Dir.path.join(allocator, &.{ other_home, "bin", "java.exe" });
    defer allocator.free(other_java_path);

    var candidates = std.ArrayList(Runtime).empty;
    defer {
        for (candidates.items) |candidate| {
            allocator.free(candidate.path);
        }
        candidates.deinit(allocator);
    }
    try addCandidate(allocator, &candidates, java_path);
    try addCandidate(allocator, &candidates, javaw_path);
    try addCandidate(allocator, &candidates, alias_path);
    try std.testing.expectEqual(@as(usize, 1), candidates.items.len);
    try addCandidate(allocator, &candidates, other_java_path);
    try std.testing.expectEqual(@as(usize, 2), candidates.items.len);
    try std.testing.expect(try sameInstallation(allocator, java_path, alias_path));
    try std.testing.expect(!(try sameInstallation(allocator, java_path, other_java_path)));
}

test "Java 8 requires an exact match and newer requirements choose the smallest compatible major" {
    const runtimes = [_]Runtime{
        .{ .path = "jdk-25", .major = 25 },
        .{ .path = "unknown", .major = 0 },
        .{ .path = "jdk-17", .major = 17 },
        .{ .path = "jdk-21", .major = 21 },
        .{ .path = "jdk-17-other", .major = 17 },
        .{ .path = "jdk-16", .major = 16 },
        .{ .path = "jdk-8", .major = 8 },
    };
    try std.testing.expect(!isCompatible(0, null));
    try std.testing.expect(!isCompatible(7, 8));
    try std.testing.expect(!isCompatible(17, 8));
    try std.testing.expect(isCompatible(21, 17));
    for ([_]?u32{ null, 8, 16, 17, 18, 21, 25, 26 }, [_]?usize{ 6, 6, 5, 2, 3, 3, 0, null }) |required, expected| {
        try std.testing.expectEqual(expected, bestIndex(&runtimes, required));
    }
    try std.testing.expectEqual(null, bestIndex(runtimes[0..6], 8));
    try std.testing.expectEqual(null, bestIndex(&.{}, 17));
    try std.testing.expectError(error.NoJavaFound, selectJava(std.testing.allocator, &.{}, 8));
    try std.testing.expectError(error.NoCompatibleJava, selectJava(std.testing.allocator, runtimes[0..6], 8));
    try std.testing.expectError(error.NoCompatibleJava, selectJava(std.testing.allocator, &runtimes, 26));
}

test "managed scan reads legacy and CRLF releases, skips missing executables and prefers javaw" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    for ([_][]const u8{ "runtimes/jre-legacy/bin", "runtimes/java-runtime-alpha/bin", "runtimes/incomplete" }) |path| try dir.makePath(path);
    for ([_][2][]const u8{
        .{ "runtimes/jre-legacy/release", "JAVA_VERSION=\"1.8.0_51\"\nOS_NAME=\"Windows\"\n" },
        .{ "runtimes/jre-legacy/bin/java.exe", "not executed" },
        .{ "runtimes/jre-legacy/bin/javaw.exe", "not executed" },
        .{ "runtimes/java-runtime-alpha/release", "JAVA_VERSION=\"16.0.1\"\r\n" },
        .{ "runtimes/java-runtime-alpha/bin/java.exe", "not executed" },
        .{ "runtimes/incomplete/release", "JAVA_VERSION=25\n" },
    }) |file| {
        const out = try dir.createFile(file[0], .{});
        defer out.close();
        try out.writeAll(file[1]);
    }
    const root = try dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    const runtimes = try scanWithManaged(allocator, root);
    defer freeRuntimes(allocator, runtimes);
    var count: usize = 0;
    for (runtimes) |runtime| {
        if (!std.mem.startsWith(u8, runtime.path, root)) continue;
        count += 1;
        const name = switch (runtime.major) {
            8 => "javaw.exe",
            16 => "java.exe",
            else => return error.UnexpectedRuntime,
        };
        try std.testing.expectEqualStrings(name, std.Io.Dir.path.basename(runtime.path));
    }
    try std.testing.expectEqual(2, count);
    const chosen = try findWithManaged(allocator, 8, root);
    defer chosen.deinit(allocator);
    try std.testing.expectEqual(8, chosen.major);
    try std.testing.expect(std.mem.startsWith(u8, chosen.path, root));
    try std.testing.expect(chosen.meets_requirement);
}
