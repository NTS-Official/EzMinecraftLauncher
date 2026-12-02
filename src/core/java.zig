//! Locating a Java runtime.
//!
//! Prism ships and manages its own JREs; a demo launcher instead has to find
//! something usable on the machine. 26.x declares `javaVersion.majorVersion`,
//! so the job is: enumerate plausible `javaw.exe`s, ask each one its version,
//! and pick the cheapest runtime that satisfies the requirement (preferring a
//! newer one only when nothing matches).

const std = @import("std");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");

pub const Error = error{
    NoJavaFound,
    VersionProbeFailed,
};

pub const Java = struct {
    /// Absolute path to the executable, preferring `javaw.exe` on Windows.
    path: []const u8,
    /// Major version as reported by `java -version`, e.g. 21 or 8.
    major: u32,
    /// False when `major` is below what the version JSON requires; the caller
    /// can still launch, but should warn.
    meets_requirement: bool = true,

    pub fn deinit(self: Java, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Parses the first `"1.8.0_400"` / `"21.0.2"` / `"25-ea"` style token out of a
/// `java -version` banner. Handles the pre-9 `1.x` scheme by returning `x`.
pub fn parseVersionMajor(banner: []const u8) ?u32 {
    const start = std.mem.indexOfScalar(u8, banner, '"') orelse return null;
    const rest = banner[start + 1 ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    const version = rest[0..end];
    if (version.len == 0) return null;

    var i: usize = 0;
    while (i < version.len and std.ascii.isDigit(version[i])) i += 1;
    if (i == 0) return null;
    const first = std.fmt.parseInt(u32, version[0..i], 10) catch return null;
    if (first != 1) return first;

    // "1.8.0_400" -> 8
    var j = i;
    if (j < version.len and version[j] == '.') j += 1;
    const digit_start = j;
    while (j < version.len and std.ascii.isDigit(version[j])) j += 1;
    if (j == digit_start) return 1;
    return std.fmt.parseInt(u32, version[digit_start..j], 10) catch 1;
}

/// Asks one executable for its version. Public so an explicit user-configured
/// path can be described the same way a discovered one is.
pub fn probeVersion(allocator: std.mem.Allocator, exe_path: []const u8) ?u32 {
    return probe(allocator, exe_path);
}

/// Wraps a user-chosen executable, probing its major version when possible.
pub fn fromPath(allocator: std.mem.Allocator, exe_path: []const u8) !Java {
    const owned = try allocator.dupe(u8, exe_path);
    errdefer allocator.free(owned);
    const major = probe(allocator, exe_path) orelse 0;
    return .{ .path = owned, .major = major, .meets_requirement = major != 0 };
}

fn probe(allocator: std.mem.Allocator, exe_path: []const u8) ?u32 {
    var argv = [_][]const u8{ exe_path, "-version" };
    const result = std.process.run(allocator, core_io.get(), .{
        .argv = &argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .create_no_window = true,
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // The version banner goes to stderr on every JDK.
    if (parseVersionMajor(result.stderr)) |major| return major;
    return parseVersionMajor(result.stdout);
}

const Candidate = struct {
    path: []const u8,
    major: u32,
};

fn addCandidate(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(Candidate),
    exe_path: []const u8,
) !void {
    if (list.items.len >= 32) return;
    for (list.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.path, exe_path)) return;
    }
    const major = probe(allocator, exe_path) orelse return;
    const owned = try allocator.dupe(u8, exe_path);
    errdefer allocator.free(owned);
    try list.append(allocator, .{ .path = owned, .major = major });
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

fn scanParent(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(Candidate), parent: []const u8) !void {
    var dir = io_fs.openDirAbsolute(parent, .{ .iterate = true }) catch return;
    defer dir.close();

    var it = dir.iterate();
    while (it.next() catch return) |entry| {
        if (entry.kind != .directory) continue;
        const child = std.fs.path.join(allocator, &.{ parent, entry.name }) catch continue;
        defer allocator.free(child);
        try scanJavaHome(allocator, list, child);
    }
}

/// Enumerates every plausible runtime once: `MCL_JAVA`, `JAVA_HOME`, `PATH`,
/// then the usual Windows install roots. Probes each candidate with
/// `java -version`, which is why this is only done for `scan`/`find`.
fn collectCandidates(allocator: std.mem.Allocator, candidates: *std.ArrayListUnmanaged(Candidate)) !void {
    // 1. Explicit override.
    if (core_io.getEnvVarOwned(allocator, "MCL_JAVA")) |override| {
        defer allocator.free(override);
        try addCandidate(allocator, candidates, override);
    } else |_| {}

    // 2. JAVA_HOME.
    if (core_io.getEnvVarOwned(allocator, "JAVA_HOME")) |home| {
        defer allocator.free(home);
        try scanJavaHome(allocator, candidates, home);
    } else |_| {}

    // 3. PATH.
    if (core_io.getEnvVarOwned(allocator, "PATH")) |path_var| {
        defer allocator.free(path_var);
        var it = std.mem.splitScalar(u8, path_var, ';');
        while (it.next()) |dir_path| {
            if (dir_path.len == 0) continue;
            try tryExeName(allocator, candidates, dir_path, "javaw.exe");
            try tryExeName(allocator, candidates, dir_path, "java.exe");
        }
    } else |_| {}

    // 4. Well-known install roots.
    const roots = [_][]const u8{
        "C:\\Program Files\\Eclipse Adoptium",
        "C:\\Program Files\\Java",
        "C:\\Program Files\\BellSoft",
        "C:\\Program Files\\GraalVM\\JDKs",
        "C:\\Program Files\\Microsoft",
        "C:\\Program Files\\Zulu",
        "C:\\Program Files (x86)\\Java",
    };
    for (roots) |root| try scanParent(allocator, candidates, root);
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

/// Every runtime found on the machine, newest first. Never fails because a
/// probe failed — an empty slice just means "nothing installed".
pub fn scan(allocator: std.mem.Allocator) ![]Runtime {
    var candidates = std.ArrayListUnmanaged(Candidate).empty;
    defer {
        for (candidates.items) |candidate| allocator.free(candidate.path);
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
        const dir = std.fs.path.dirname(candidate.path) orelse candidate.path;
        var duplicate = false;
        for (unique.items) |existing| {
            const existing_dir = std.fs.path.dirname(existing.path) orelse existing.path;
            if (std.ascii.eqlIgnoreCase(existing_dir, dir)) {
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
/// Search order: `MCL_JAVA`, `JAVA_HOME`, `PATH`, then the usual Windows
/// install roots. The caller owns the result's `path`.
pub fn find(allocator: std.mem.Allocator, required_major: ?u32) !Java {
    var candidates = std.ArrayListUnmanaged(Candidate).empty;
    defer {
        for (candidates.items) |candidate| allocator.free(candidate.path);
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

test "parseVersionMajor understands modern and legacy banners" {
    try std.testing.expectEqual(@as(u32, 21), parseVersionMajor(
        "openjdk version \"21.0.2\" 2024-01-16 LTS",
    ).?);
    try std.testing.expectEqual(@as(u32, 8), parseVersionMajor(
        "java version \"1.8.0_400\"",
    ).?);
    try std.testing.expectEqual(@as(u32, 25), parseVersionMajor(
        "openjdk version \"25-ea\" 2025-09-16",
    ).?);
    try std.testing.expectEqual(@as(u32, 17), parseVersionMajor(
        "openjdk version \"17\" 2021-09-14",
    ).?);
    try std.testing.expect(parseVersionMajor("no quotes here") == null);
    try std.testing.expect(parseVersionMajor("") == null);
}

test "find returns a runtime whose major is parsed correctly" {
    const a = std.testing.allocator;
    const java = find(a, 8) catch |err| switch (err) {
        Error.NoJavaFound => return, // CI may not have a JDK
        else => return err,
    };
    defer java.deinit(a);

    try std.testing.expect(java.major >= 8);
    try std.testing.expect(java.meets_requirement);
    try std.testing.expect(std.fs.path.isAbsolute(java.path));
    try std.testing.expect(std.mem.endsWith(u8, java.path, "java.exe") or
        std.mem.endsWith(u8, java.path, "javaw.exe"));
}
