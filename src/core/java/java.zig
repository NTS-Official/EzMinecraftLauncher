//! Locating a Java runtime.
//!
//! Prism ships and manages its own JREs; a demo launcher instead has to find
//! something usable on the machine. 26.x declares `javaVersion.majorVersion`,
//! so the job is: enumerate plausible `javaw.exe`s, read each install's `release`
//! metadata without launching it, and choose a suitable runtime.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");

pub const Error = error{
    NoJavaFound,
    VersionProbeFailed,
};

pub const Java = struct {
    /// Absolute path to the executable, preferring `javaw.exe` on Windows.
    path: []const u8,
    /// Major version read from the install's `release` file, e.g. 21 or 8.
    major: u32,
    /// False when `major` is below what the version JSON requires; the caller
    /// can still launch, but should warn.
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
        if (!std.mem.startsWith(u8, line, "JAVA_VERSION=")) continue;
        var version = std.mem.trim(u8, line["JAVA_VERSION=".len..], " \t\r");
        if (version.len >= 2 and version[0] == '"' and version[version.len - 1] == '"') {
            version = version[1 .. version.len - 1];
        }
        return parseVersionValue(version);
    }
    return null;
}

fn parseVersionValue(version: []const u8) ?u32 {
    if (version.len == 0) return null;
    var digit_end: usize = 0;
    while (digit_end < version.len and std.ascii.isDigit(version[digit_end])) digit_end += 1;
    if (digit_end == 0) return null;
    const first = std.fmt.parseInt(u32, version[0..digit_end], 10) catch return null;
    if (first != 1) return first;
    if (digit_end >= version.len or version[digit_end] != '.') return first;
    const legacy_start = digit_end + 1;
    var legacy_end = legacy_start;
    while (legacy_end < version.len and std.ascii.isDigit(version[legacy_end])) legacy_end += 1;
    if (legacy_end == legacy_start) return null;
    return std.fmt.parseInt(u32, version[legacy_start..legacy_end], 10) catch null;
}

/// Reads the install's release metadata without launching the executable.
pub fn probeVersion(allocator: std.mem.Allocator, exe_path: []const u8) ?u32 {
    const bin_dir = std.fs.path.dirname(exe_path) orelse return null;
    const home = if (std.ascii.eqlIgnoreCase(std.fs.path.basename(bin_dir), "bin"))
        (std.fs.path.dirname(bin_dir) orelse return null)
    else
        bin_dir;
    return readReleaseVersion(allocator, home);
}

fn readReleaseVersion(allocator: std.mem.Allocator, home: []const u8) ?u32 {
    const release_path = std.fs.path.join(allocator, &.{ home, "release" }) catch return null;
    defer allocator.free(release_path);
    const bytes = io_fs.cwd().readFileAlloc(allocator, release_path, 64 * 1024) catch return null;
    defer allocator.free(bytes);
    return parseReleaseVersionMajor(bytes);
}

/// Wraps a user-chosen executable, reading the install's release metadata.
pub fn fromPath(allocator: std.mem.Allocator, exe_path: []const u8) !Java {
    const owned = try allocator.dupe(u8, exe_path);
    errdefer allocator.free(owned);
    const major = probeVersion(allocator, exe_path) orelse 0;
    return .{ .path = owned, .major = major, .meets_requirement = major != 0 };
}

const Candidate = struct {
    path: []const u8,
    identity: []u8,
    major: u32,
};

/// Returns the canonical installation directory for an executable when the
/// filesystem can resolve it; otherwise falls back to a normalized path.
fn installationIdentity(allocator: std.mem.Allocator, exe_path: []const u8) std.mem.Allocator.Error![]u8 {
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(core_io.get(), exe_path, allocator) catch {
        const fallback = try std.fs.path.resolveAlloc(allocator, &.{exe_path});
        defer allocator.free(fallback);
        const fallback_dir = std.fs.path.dirname(fallback) orelse fallback;
        return allocator.dupe(u8, fallback_dir);
    };
    defer allocator.free(resolved);
    const dir = std.fs.path.dirname(resolved) orelse resolved;
    return allocator.dupe(u8, dir);
}

/// Compares physical installation directories (resolving aliases when possible).
pub fn sameInstallation(
    allocator: std.mem.Allocator,
    left_exe_path: []const u8,
    right_exe_path: []const u8,
) std.mem.Allocator.Error!bool {
    const left = try installationIdentity(allocator, left_exe_path);
    defer allocator.free(left);
    const right = try installationIdentity(allocator, right_exe_path);
    defer allocator.free(right);
    return std.ascii.eqlIgnoreCase(left, right);
}

fn addCandidate(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(Candidate),
    exe_path: []const u8,
) !void {
    if (list.items.len >= 32) return;
    const identity = try installationIdentity(allocator, exe_path);
    errdefer allocator.free(identity);
    for (list.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.identity, identity)) {
            allocator.free(identity);
            return;
        }
    }
    const major = probeVersion(allocator, exe_path) orelse {
        allocator.free(identity);
        return;
    };
    const owned = try allocator.dupe(u8, exe_path);
    errdefer allocator.free(owned);
    try list.append(allocator, .{ .path = owned, .identity = identity, .major = major });
}

/// Appends `<dir>/bin/javaw.exe`, `<dir>/bin/java.exe`, and one level of
/// subdirectories (how Adoptium, GraalVM and BellSoft lay out their installs).
fn scanJavaHome(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(Candidate), home: []const u8) !void {
    const exe_names = [_][]const u8{ "javaw.exe", "java.exe" };
    for (exe_names) |name| {
        const candidate = std.fs.path.join(allocator, &.{ home, "bin", name }) catch return;
        defer allocator.free(candidate);
        if (fileExists(candidate)) try addCandidate(allocator, list, candidate);
    }
}

fn fileExists(path: []const u8) bool {
    const file = io_fs.cwd().openFile(path, .{}) catch return false;
    file.close();
    return true;
}

fn tryExeName(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(Candidate),
    dir_path: []const u8,
    name: []const u8,
) !void {
    const candidate = try std.fs.path.join(allocator, &.{ dir_path, name });
    defer allocator.free(candidate);
    if (fileExists(candidate)) try addCandidate(allocator, list, candidate);
}

const MAX_PROGRAM_FILES_ENTRIES: usize = 128;
const MAX_VENDOR_INSTALLS: usize = 32;
const MAX_PATH_ENTRIES: usize = 128;

fn scanChildHomes(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayListUnmanaged(Candidate),
    parent: []const u8,
    max_entries: usize,
) !void {
    var dir = io_fs.openDirAbsolute(parent, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    var entries_seen: usize = 0;
    while (entries_seen < max_entries and candidates.items.len < 32) {
        const entry = (it.next() catch return) orelse break;
        entries_seen += 1;
        if (entry.kind != .directory) continue;
        const child = std.fs.path.join(allocator, &.{ parent, entry.name }) catch continue;
        defer allocator.free(child);
        try scanJavaHome(allocator, candidates, child);
    }
}

/// Searches only the root, direct children, and one install level below each
/// vendor directory; both directory levels are bounded to avoid a drive crawl.
fn scanProgramFilesRoot(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayListUnmanaged(Candidate),
    root: []const u8,
) !void {
    try scanJavaHome(allocator, candidates, root);
    var dir = io_fs.openDirAbsolute(root, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    var entries_seen: usize = 0;
    while (entries_seen < MAX_PROGRAM_FILES_ENTRIES and candidates.items.len < 32) {
        const entry = (it.next() catch return) orelse break;
        entries_seen += 1;
        if (entry.kind != .directory) continue;
        const child = std.fs.path.join(allocator, &.{ root, entry.name }) catch continue;
        defer allocator.free(child);
        try scanJavaHome(allocator, candidates, child);
        try scanChildHomes(allocator, candidates, child, MAX_VENDOR_INSTALLS);
    }
}

/// Enumerates environment-provided locations first, then bounded Program Files
/// roots. No filesystem-wide recursive search occurs during normal discovery.
fn collectCandidates(allocator: std.mem.Allocator, candidates: *std.ArrayListUnmanaged(Candidate)) !void {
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
            try tryExeName(allocator, candidates, dir_path, "javaw.exe");
            try tryExeName(allocator, candidates, dir_path, "java.exe");
        }
    } else |_| {}

    const root_vars = [_][]const u8{ "ProgramFiles", "ProgramFiles(x86)" };
    for (root_vars) |name| {
        if (core_io.getEnvVarOwned(allocator, name)) |root| {
            defer allocator.free(root);
            try scanProgramFilesRoot(allocator, candidates, root);
        } else |_| {}
        if (candidates.items.len >= 32) return;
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

/// Every runtime found in the bounded environment/Program Files search, newest
/// first. An empty slice means no readable Java release metadata was found.
pub fn scan(allocator: std.mem.Allocator) ![]Runtime {
    var candidates = std.ArrayListUnmanaged(Candidate).empty;
    defer {
        for (candidates.items) |candidate| {
            allocator.free(candidate.path);
            allocator.free(candidate.identity);
        }
        candidates.deinit(allocator);
    }
    try collectCandidates(allocator, &candidates);

    // One entry per installation: a JDK ships both java.exe and javaw.exe, and
    // listing both turns the picker into noise. Unprobeable runtimes are dropped
    // because we cannot tell the user what version they are.
    var unique = std.ArrayListUnmanaged(Candidate).empty;
    defer unique.deinit(allocator);
    for (candidates.items) |candidate| {
        if (candidate.major == 0) continue;
        var duplicate = false;
        for (unique.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing.identity, candidate.identity)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try unique.append(allocator, candidate);
    }

    var runtimes = try allocator.alloc(Runtime, unique.items.len);
    errdefer allocator.free(runtimes);

    for (unique.items, 0..) |candidate, index| {
        runtimes[index] = .{ .path = try allocator.dupe(u8, candidate.path), .major = candidate.major };
    }

    std.mem.sort(Runtime, runtimes, {}, struct {
        fn lessThan(_: void, a: Runtime, b: Runtime) bool {
            if (a.major != b.major) return a.major > b.major;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return runtimes;
}

/// Finds a Java runtime, preferring one that satisfies `required_major`.
///
/// Search order: `MCL_JAVA`, `JAVA_HOME`, `PATH`, then environment-provided
/// `ProgramFiles` and `ProgramFiles(x86)` roots. The caller owns `path`.
pub fn find(allocator: std.mem.Allocator, required_major: ?u32) !Java {
    var candidates = std.ArrayListUnmanaged(Candidate).empty;
    defer {
        for (candidates.items) |candidate| {
            allocator.free(candidate.path);
            allocator.free(candidate.identity);
        }
        candidates.deinit(allocator);
    }
    try collectCandidates(allocator, &candidates);

    if (candidates.items.len == 0) return Error.NoJavaFound;

    const wanted = required_major orelse 0;

    // Prefer the smallest runtime that is new enough: an exact-match install is
    // far less likely to break mixin-heavy mods than bleeding-edge JDK.
    var best_ok: ?Candidate = null;
    var best_any: ?Candidate = null;
    for (candidates.items) |candidate| {
        if (candidate.major >= wanted) {
            if (best_ok == null or candidate.major < best_ok.?.major) best_ok = candidate;
        }
        if (best_any == null or candidate.major > best_any.?.major) best_any = candidate;
    }

    const chosen = best_ok orelse best_any.?;
    return .{
        .path = try allocator.dupe(u8, chosen.path),
        .major = chosen.major,
        .meets_requirement = chosen.major >= wanted,
    };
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
    const exe_path = try std.fs.path.join(allocator, &.{ home, "bin", "java.exe" });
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
        const release_path = try std.fs.path.join(allocator, &.{ home, "release" });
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
    const java_path = try std.fs.path.join(allocator, &.{ jdk_home, "bin", "java.exe" });
    defer allocator.free(java_path);
    const javaw_path = try std.fs.path.join(allocator, &.{ jdk_home, "bin", "javaw.exe" });
    defer allocator.free(javaw_path);
    const alias_path = try std.fs.path.join(allocator, &.{ jdk_home, "bin", "..", "bin", "java.exe" });
    defer allocator.free(alias_path);
    const other_java_path = try std.fs.path.join(allocator, &.{ other_home, "bin", "java.exe" });
    defer allocator.free(other_java_path);

    var candidates = std.ArrayListUnmanaged(Candidate).empty;
    defer {
        for (candidates.items) |candidate| {
            allocator.free(candidate.path);
            allocator.free(candidate.identity);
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
