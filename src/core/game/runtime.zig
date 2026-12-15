//! Mojang Java runtime (JRE) provisioning.
//!
//! A version JSON pins the runtime it was built against through
//! `javaVersion.component` (for example `java-runtime-epsilon`) and
//! `javaVersion.majorVersion`. Mojang publishes, per platform, a manifest of
//! every runtime they ship:
//!
//!   1. `.../v1/products/java-runtime/<flavour>/all.json` maps
//!      platform -> component -> [ { manifest.url } ].
//!   2. That manifest lists every file of the runtime with its URL, size and
//!      SHA-1, which is all we need to materialise it locally.
//!
//! We mirror Prism's behaviour closely enough for a launcher: download into
//! `<launcher_dir>/runtimes/<component>/`, verify each file, and treat the
//! executable bit as meaningless on Windows.

const std = @import("std");
const jsonz = @import("jsonz");
const io_fs = @import("../base/io_fs.zig");
const http = @import("../net/http.zig");
const download = @import("../net/download.zig");
const scheduler = @import("../net/scheduler.zig");
const Mutex = @import("../base/io.zig").Mutex;
const java = @import("../java/java.zig");
const decodeHexSha1 = @import("assets.zig").decodeHexSha1;

pub const all_manifest_url = "https://launchermeta.mojang.com/v1/products/java-runtime/2ec0cc96c44e5a76b9c8b7c39df7210883d12871/all.json";

/// The JREs are a few hundred megabytes; refuse anything absurd rather than
/// letting a bad URL exhaust memory.
const max_manifest_bytes = 8 * 1024 * 1024;

pub const Error = error{
    UnknownComponent,
    UnknownPlatform,
    EmptyManifest,
    InvalidManifest,
    InvalidRuntimePath,
    IncompleteRuntime,
    OutOfMemory,
};

pub const FileEntry = struct {
    /// Path inside the runtime directory, always with forward slashes.
    path: []const u8,
    url: []const u8,
    sha1: []const u8,
    size: u64,
    executable: bool,
};

pub const Plan = struct {
    component: []const u8,
    version_name: []const u8,
    files: []FileEntry,
    directories: []const []const u8 = &.{},
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn totalBytes(self: *const Plan) u64 {
        var total: u64 = 0;
        for (self.files) |entry| total += entry.size;
        return total;
    }
};

pub const Platform = enum {
    windows_x64,
    windows_arm64,
    windows_x86,

    pub fn key(self: Platform) []const u8 {
        return switch (self) {
            .windows_x64 => "windows-x64",
            .windows_arm64 => "windows-arm64",
            .windows_x86 => "windows-x86",
        };
    }

    /// The platform this launcher runs on. The shell target is x86_64, so
    /// anything else is a build mistake rather than a runtime condition.
    pub fn native() Platform {
        return switch (@import("builtin").target.cpu.arch) {
            .aarch64 => .windows_arm64,
            .x86 => .windows_x86,
            else => .windows_x64,
        };
    }
};

fn firstBuild(root: jsonz.dom.Node, component: []const u8, platform: Platform) Error!jsonz.dom.Node {
    const platform_value = root.get(platform.key()) orelse return Error.UnknownPlatform;
    const component_value = platform_value.get(component) orelse return Error.UnknownComponent;
    var builds = component_value.arrayIterator() catch return Error.UnknownComponent;
    return builds.next() orelse Error.UnknownComponent;
}

/// Resolves the component manifest URL for `component` on `platform` from the
/// per-flavour index.
pub fn manifestUrlFor(
    allocator: std.mem.Allocator,
    index_json: []const u8,
    component: []const u8,
    platform: Platform,
) ![]u8 {
    var document = try jsonz.dom.parse(allocator, index_json, .{});
    defer document.deinit();

    const build = try firstBuild(document.root(), component, platform);
    const manifest = build.get("manifest") orelse return Error.UnknownComponent;
    const url_node = manifest.get("url") orelse return Error.UnknownComponent;
    const url = url_node.asString() orelse return Error.UnknownComponent;
    return allocator.dupe(u8, url);
}

const RawDownload = struct {
    url: []const u8,
    sha1: []const u8,
    size: u64,
};

fn rawDownload(node: jsonz.dom.Node) Error!RawDownload {
    const url = (node.get("url") orelse return Error.InvalidManifest).asString() orelse return Error.InvalidManifest;
    const sha1 = (node.get("sha1") orelse return Error.InvalidManifest).asString() orelse return Error.InvalidManifest;
    const size = (node.get("size") orelse return Error.InvalidManifest).asNumber(.u64) orelse return Error.InvalidManifest;
    if (!std.mem.startsWith(u8, url, "https://") or decodeHexSha1(sha1) == null) return Error.InvalidManifest;
    if (size == 0 and !std.ascii.eqlIgnoreCase(sha1, &http.sha1Hex(""))) return Error.InvalidManifest;
    return .{ .url = url, .sha1 = sha1, .size = size };
}

fn validSegment(name: []const u8) bool {
    if (name.len == 0 or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |c| {
        if (c < 32 or std.mem.findScalar(u8, "<>:\"/\\|?*", c) != null) return false;
    }
    const stem = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    }
    return !(stem.len == 4 and std.ascii.isDigit(stem[3]) and
        (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT")));
}

fn validatePath(path: []const u8) Error!void {
    if (std.ascii.eqlIgnoreCase(path, java.install_marker)) return Error.InvalidRuntimePath;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (!validSegment(segment)) return Error.InvalidRuntimePath;
    }
}

/// Parses Windows files and directories, rejecting malformed raw downloads
/// rather than silently leaving holes in an installation.
pub fn parseManifest(
    allocator: std.mem.Allocator,
    component: []const u8,
    version_name: []const u8,
    manifest_json: []const u8,
) !Plan {
    if (!validSegment(component)) return Error.InvalidRuntimePath;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const document = jsonz.dom.parse(a, manifest_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return Error.OutOfMemory,
        else => return Error.EmptyManifest,
    };

    const files_value = document.root().get("files") orelse return Error.EmptyManifest;
    var files: std.ArrayList(FileEntry) = .empty;
    var directories: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    var iterator = files_value.objectIterator() catch return Error.InvalidManifest;
    while (iterator.next()) |kv| {
        try validatePath(kv.key);
        const entry = kv.value;
        const kind = (entry.get("type") orelse return Error.InvalidManifest).asString() orelse return Error.InvalidManifest;
        if (std.mem.eql(u8, kind, "directory")) {
            try directories.append(a, try a.dupe(u8, kv.key));
            continue;
        }
        if (std.mem.eql(u8, kind, "link")) continue;
        if (!std.mem.eql(u8, kind, "file")) return Error.InvalidManifest;
        const downloads = entry.get("downloads") orelse return Error.InvalidManifest;
        const raw = try rawDownload(downloads.get("raw") orelse return Error.InvalidManifest);
        total = std.math.add(u64, total, raw.size) catch return Error.InvalidManifest;
        try files.append(a, .{
            .path = try a.dupe(u8, kv.key),
            .url = try a.dupe(u8, raw.url),
            .sha1 = try a.dupe(u8, raw.sha1),
            .size = raw.size,
            .executable = if (entry.get("executable")) |flag| flag.asBool() orelse return Error.InvalidManifest else false,
        });
    }

    if (files.items.len == 0) return Error.EmptyManifest;

    return .{
        .component = try a.dupe(u8, component),
        .version_name = try a.dupe(u8, version_name),
        .files = try files.toOwnedSlice(a),
        .directories = try directories.toOwnedSlice(a),
        .arena = arena,
    };
}

/// Parses the index's `version.name` for the chosen component, so the UI can
/// show "25.0.5.1-1" instead of the component id.
pub fn versionNameFor(
    allocator: std.mem.Allocator,
    index_json: []const u8,
    component: []const u8,
    platform: Platform,
) ![]u8 {
    var document = try jsonz.dom.parse(allocator, index_json, .{});
    defer document.deinit();

    const build = try firstBuild(document.root(), component, platform);
    return allocator.dupe(u8, try buildVersionName(build));
}

fn buildVersionName(build: jsonz.dom.Node) Error![]const u8 {
    const version = build.get("version") orelse return Error.UnknownComponent;
    const name_node = version.get("name") orelse return Error.UnknownComponent;
    const name = name_node.asString() orelse return Error.UnknownComponent;
    return name;
}

pub const FetchPlanOptions = struct {
    platform: Platform = Platform.native(),
    /// Overrides the published index, which keeps the tests offline.
    index_json: ?[]const u8 = null,
    manifest_json: ?[]const u8 = null,
};

/// Fetches the index and the component manifest and returns an install plan.
pub fn fetchPlan(allocator: std.mem.Allocator, component: []const u8, options: FetchPlanOptions) !Plan {
    const index_body = if (options.index_json) |body|
        try allocator.dupe(u8, body)
    else blk: {
        const response = try http.fetch(allocator, all_manifest_url, max_manifest_bytes);
        break :blk response.body;
    };
    defer allocator.free(index_body);

    var index = try jsonz.dom.parse(allocator, index_body, .{});
    defer index.deinit();
    const build = try firstBuild(index.root(), component, options.platform);
    const version_name = try buildVersionName(build);
    const manifest = try rawDownload(build.get("manifest") orelse return Error.InvalidManifest);
    if (manifest.size > max_manifest_bytes) return http.Error.ResponseTooLarge;

    const manifest_body = if (options.manifest_json) |body|
        try allocator.dupe(u8, body)
    else
        (try http.fetch(allocator, manifest.url, max_manifest_bytes)).body;
    defer allocator.free(manifest_body);
    if (manifest_body.len != manifest.size) return http.Error.SizeMismatch;
    if (!std.ascii.eqlIgnoreCase(&http.sha1Hex(manifest_body), manifest.sha1)) return http.Error.Sha1Mismatch;

    return parseManifest(allocator, component, version_name, manifest_body);
}

pub const ProgressFn = *const fn (ctx: *anyopaque, done_files: usize, total_files: usize, done_bytes: u64, total_bytes: u64) void;

pub const InstallOptions = struct {
    progress: ?ProgressFn = null,
    ctx: ?*anyopaque = null,
    /// Checked during cache verification and streaming; may run on a worker thread.
    should_cancel: ?*const fn (ctx: *anyopaque) bool = null,
};

pub const InstallResult = struct {
    runtime_dir: []u8,
    java_path: []u8,
    files: usize,
    bytes: u64,

    pub fn deinit(self: InstallResult, allocator: std.mem.Allocator) void {
        allocator.free(self.runtime_dir);
        allocator.free(self.java_path);
    }
};

/// Cheap pre-filter only. Cached files must also match the manifest digest.
pub fn fileHasSize(dest: []const u8, size: u64) bool {
    const stat = io_fs.cwd().statFile(dest) catch return false;
    return stat.kind == .file and stat.size == size;
}

fn cachedFileMatches(dest: []const u8, entry: FileEntry) !bool {
    if (!fileHasSize(dest, entry.size)) return false;
    var hasher = std.crypto.hash.Sha1.init(.{});
    var chunk: [32 * 1024]u8 = undefined;
    if (try download.warmupSha1(dest, &hasher, &chunk) != entry.size) return false;
    const hex = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    return std.ascii.eqlIgnoreCase(&hex, entry.sha1);
}

fn runtimeExecutable(plan: *const Plan) Error![]const u8 {
    if (!validSegment(plan.component)) return Error.InvalidRuntimePath;
    var executable: ?[]const u8 = null;
    var has_release = false;
    for (plan.directories) |path| try validatePath(path);
    for (plan.files) |entry| {
        try validatePath(entry.path);
        if (entry.size == 0) continue;
        if (std.mem.eql(u8, entry.path, "release")) has_release = true;
        if (std.mem.eql(u8, entry.path, "bin/javaw.exe")) executable = "javaw.exe";
        if (executable == null and std.mem.eql(u8, entry.path, "bin/java.exe")) executable = "java.exe";
    }
    if (!has_release) return Error.IncompleteRuntime;
    return executable orelse Error.IncompleteRuntime;
}

const InstallProgress = struct {
    options: InstallOptions,
    total_files: usize,
    total_bytes: u64,
    cached_files: usize = 0,
    cached_bytes: u64 = 0,
    published: usize = 0,
    mutex: Mutex = .{},
};

fn reportPublished(ctx: ?*anyopaque, files: usize, bytes: u64) void {
    const state: *InstallProgress = @ptrCast(@alignCast(ctx orelse return));
    const report = state.options.progress orelse return;
    const target = state.options.ctx orelse return;
    state.mutex.lock();
    defer state.mutex.unlock();
    if (files < state.published) return;
    state.published = files;
    report(target, state.cached_files + files, state.total_files, state.cached_bytes + bytes, state.total_bytes);
}

fn installCancelled(ctx: ?*anyopaque) bool {
    const state: *const InstallProgress = @ptrCast(@alignCast(ctx orelse return false));
    const cancel = state.options.should_cancel orelse return false;
    return cancel(state.options.ctx orelse return false);
}

/// Installs and verifies the files in <launcher_dir>/runtimes/<component>.
/// The caller owns both paths in the returned result.
pub fn install(
    allocator: std.mem.Allocator,
    launcher_dir: []const u8,
    plan: *const Plan,
    options: InstallOptions,
) !InstallResult {
    if ((options.progress != null or options.should_cancel != null) and options.ctx == null) return error.MissingContext;
    const executable = try runtimeExecutable(plan);
    const runtime_dir = try std.Io.Dir.path.join(allocator, &.{ launcher_dir, "runtimes", plan.component });
    errdefer allocator.free(runtime_dir);

    try io_fs.cwd().makePath(runtime_dir);
    for (plan.directories) |path| {
        const dir = try runtimePath(allocator, runtime_dir, path);
        defer allocator.free(dir);
        try io_fs.cwd().makePath(dir);
    }

    var progress = InstallProgress{ .options = options, .total_files = plan.files.len, .total_bytes = plan.totalBytes() };
    reportPublished(&progress, 0, 0);
    var tasks: std.ArrayList(scheduler.DownloadTask) = .empty;
    defer {
        for (tasks.items) |task| allocator.free(task.dest_path);
        tasks.deinit(allocator);
    }
    for (plan.files) |entry| {
        if (installCancelled(&progress)) return error.Cancelled;
        const dest = try runtimePath(allocator, runtime_dir, entry.path);
        errdefer allocator.free(dest);
        if (!try cachedFileMatches(dest, entry)) {
            if (entry.size > 0) {
                try tasks.append(allocator, .{
                    .dest_path = dest,
                    .url = entry.url,
                    .expected_size = entry.size,
                    .expected_sha1 = decodeHexSha1(entry.sha1) orelse return Error.InvalidManifest,
                    .required = true,
                    .tag = "runtime",
                });
                continue;
            }
            // jre-legacy ships an empty lib/security/trusted.libraries.
            if (!std.ascii.eqlIgnoreCase(&http.sha1Hex(""), entry.sha1)) return http.Error.Sha1Mismatch;
            if (std.Io.Dir.path.dirname(dest)) |parent| try io_fs.cwd().makePath(parent);
            const empty = try io_fs.cwd().createFile(dest, .{ .truncate = true });
            empty.close();
        }
        allocator.free(dest);
        progress.cached_files += 1;
        progress.cached_bytes += entry.size;
        reportPublished(&progress, 0, 0);
    }
    // Workers can publish release and javaw.exe long before the other files.
    // Keep interrupted batches out of discovery until a retry completes them.
    const marker = try runtimePath(allocator, runtime_dir, java.install_marker);
    defer allocator.free(marker);
    if (tasks.items.len > 0) {
        (try io_fs.cwd().createFile(marker, .{ .truncate = false })).close();
        const transport = try scheduler.defaultTransport(allocator);
        defer transport.deinit(allocator);
        const batch = try scheduler.run(allocator, tasks.items, transport, .{
            .on_published = reportPublished,
            .progress_userdata = &progress,
            .is_cancelled = installCancelled,
            .cancel_userdata = &progress,
        });
        if (batch.first_failure) |failed| return failed.err;
        if (batch.succeeded != tasks.items.len) return Error.IncompleteRuntime;
    }

    // A retry may find all files already cached, with only the marker left.
    io_fs.cwd().deleteFile(marker) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const java_path = try std.Io.Dir.path.join(allocator, &.{ runtime_dir, "bin", executable });
    errdefer allocator.free(java_path);
    _ = java.probeVersion(allocator, java_path) orelse return java.Error.VersionProbeFailed;

    return .{
        .runtime_dir = runtime_dir,
        .java_path = java_path,
        .files = progress.total_files,
        .bytes = progress.total_bytes,
    };
}

fn runtimePath(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    const copy = try std.Io.Dir.path.join(allocator, &.{ root, path });
    std.mem.replaceScalar(u8, copy[root.len..], '/', std.Io.Dir.path.sep);
    return copy;
}

// ---------------------------------------------------------------------- tests

const sample_index =
    \\{"windows-x64":{"java-runtime-epsilon":[{"availability":{"group":1,"progress":100},
    \\ "manifest":{"sha1":"d441e0e6","size":152710,
    \\ "url":"https://piston-meta.mojang.com/v1/packages/d441e0e6/manifest.json"},
    \\ "version":{"name":"25.0.5.1-1","released":"2026-11-30T11:53:57+00:00"}}],
    \\ "java-runtime-gamma":[]}}
;

const sample_manifest =
    \\{"files":{
    \\ "bin/javaw.exe":{"type":"file","executable":true,
    \\   "downloads":{"raw":{"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d","size":3,"url":"https://example.invalid/javaw.exe"}}},
    \\ "lib/modules":{"type":"directory"},
    \\ "release":{"type":"file",
    \\   "downloads":{"raw":{"sha1":"aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d","size":5,"url":"https://example.invalid/release"}}},
    \\ "bin/java.exe":{"type":"link","target":"javaw.exe"}
    \\ }}
;

test "manifest url is resolved for the requested platform and component" {
    const url = try manifestUrlFor(std.testing.allocator, sample_index, "java-runtime-epsilon", .windows_x64);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("https://piston-meta.mojang.com/v1/packages/d441e0e6/manifest.json", url);
}

test "an unknown component or platform is rejected" {
    // The sample index only carries a windows-x64 section.
    try std.testing.expectError(Error.UnknownPlatform, manifestUrlFor(std.testing.allocator, sample_index, "java-runtime-epsilon", .windows_arm64));
    try std.testing.expectError(Error.UnknownComponent, manifestUrlFor(std.testing.allocator, sample_index, "java-runtime-delta", .windows_x64));
}

test "only regular files with a raw download become part of the plan" {
    var plan = try parseManifest(std.testing.allocator, "java-runtime-epsilon", "25.0.5.1-1", sample_manifest);
    defer plan.deinit();

    try std.testing.expectEqualStrings("java-runtime-epsilon", plan.component);
    try std.testing.expectEqualStrings("25.0.5.1-1", plan.version_name);
    try std.testing.expectEqual(@as(usize, 2), plan.files.len);
    try std.testing.expectEqual(@as(u64, 8), plan.totalBytes());

    var saw_javaw = false;
    for (plan.files) |entry| {
        if (std.mem.eql(u8, entry.path, "bin/javaw.exe")) {
            saw_javaw = true;
            try std.testing.expect(entry.executable);
            try std.testing.expectEqual(@as(u64, 3), entry.size);
        }
    }
    try std.testing.expect(saw_javaw);
}

test "the version name comes from the index" {
    const name = try versionNameFor(std.testing.allocator, sample_index, "java-runtime-epsilon", .windows_x64);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("25.0.5.1-1", name);
}

test "an empty file list is rejected instead of installing nothing" {
    try std.testing.expectError(Error.EmptyManifest, parseManifest(std.testing.allocator, "x", "1", "{\"files\":{}}"));
}

test "fileHasSize only accepts an exact size match" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const file = try io_fs.Dir.fromRaw(tmp.dir).createFile("runtime-file", .{ .truncate = true });
        defer file.close();
        try file.writeAll("1234567");
    }

    const path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(std.testing.allocator, "runtime-file");
    defer std.testing.allocator.free(path);

    try std.testing.expect(fileHasSize(path, 7));
    try std.testing.expect(!fileHasSize(path, 6));
    try std.testing.expect(!fileHasSize(path, 8));

    const missing = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(missing);
    try std.testing.expect(!fileHasSize(missing, 0));
}

test "resuming Java 8 restores the empty trusted.libraries before enabling discovery" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    try dir.makePath("runtimes/jre-legacy/bin");
    const release = "JAVA_VERSION=\"1.8.0_51\"\n";
    for ([_][2][]const u8{ .{ "runtimes/jre-legacy/bin/javaw.exe", "abc" }, .{ "runtimes/jre-legacy/release", release } }) |file| {
        const out = try dir.createFile(file[0], .{});
        defer out.close();
        try out.writeAll(file[1]);
    }
    const manifest = try allocator.print(
        \\{{"files":{{
        \\"bin/javaw.exe":{{"type":"file","downloads":{{"raw":{{"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d","size":3,"url":"https://example.invalid/javaw"}}}}}},
        \\"lib/security/trusted.libraries":{{"type":"file","downloads":{{"raw":{{"sha1":"da39a3ee5e6b4b0d3255bfef95601890afd80709","size":0,"url":"https://example.invalid/empty"}}}}}},
        \\"release":{{"type":"file","downloads":{{"raw":{{"sha1":"{s}","size":{d},"url":"https://example.invalid/release"}}}}}}
        \\}}}}
    , .{ &http.sha1Hex(release), release.len });
    defer allocator.free(manifest);
    var plan = try parseManifest(allocator, "jre-legacy", "8u51-cacert462b08", manifest);
    defer plan.deinit();
    const root = try dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    // A previous download was interrupted after publishing javaw.exe and release.
    (try dir.createFile("runtimes/jre-legacy/" ++ java.install_marker, .{})).close();
    const executable = try dir.realpathAlloc(allocator, "runtimes/jre-legacy/bin/javaw.exe");
    defer allocator.free(executable);
    try std.testing.expectEqual(null, java.probeVersion(allocator, executable));
    const result = try install(allocator, root, &plan, .{});
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(?u32, 8), java.probeVersion(allocator, result.java_path));
    try std.testing.expectEqual(3, result.files);
    try std.testing.expectEqual(0, (try dir.statFile("runtimes/jre-legacy/lib/security/trusted.libraries")).size);
    try std.testing.expectEqualStrings("javaw.exe", std.Io.Dir.path.basename(result.java_path));
}

test "same size is not enough to reuse a cached file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = io_fs.Dir.fromRaw(tmp.dir);
    const path = try dir.realpathAlloc(allocator, "modules");
    defer allocator.free(path);
    const entry: FileEntry = .{ .path = "modules", .url = "https://example.invalid/modules", .sha1 = &http.sha1Hex("abc"), .size = 3, .executable = false };
    for ([_][]const u8{ "abc", "abd" }, [_]bool{ true, false }) |bytes, matches| {
        {
            const file = try dir.createFile("modules", .{ .truncate = true });
            defer file.close();
            try file.writeAll(bytes);
        }
        try std.testing.expectEqual(matches, try cachedFileMatches(path, entry));
    }
}

test "index size and digest are verified before parsing a runtime manifest" {
    const allocator = std.testing.allocator;
    const index = try allocator.print(
        \\{{"windows-x64":{{"java-runtime-epsilon":[{{"version":{{"name":"25"}},
        \\"manifest":{{"url":"https://example.invalid/manifest","sha1":"{s}","size":{d}}}}}]}}}}
    , .{ &http.sha1Hex(sample_manifest), sample_manifest.len });
    defer allocator.free(index);
    var plan = try fetchPlan(allocator, "java-runtime-epsilon", .{ .platform = .windows_x64, .index_json = index, .manifest_json = sample_manifest });
    defer plan.deinit();
    try std.testing.expectEqualStrings("25", plan.version_name);
    try std.testing.expectEqual(1, plan.directories.len);
    try std.testing.expectError(http.Error.SizeMismatch, fetchPlan(allocator, "java-runtime-epsilon", .{ .platform = .windows_x64, .index_json = index, .manifest_json = sample_manifest[1..] }));
    const damaged = " " ++ sample_manifest[1..];
    try std.testing.expectError(http.Error.Sha1Mismatch, fetchPlan(allocator, "java-runtime-epsilon", .{ .platform = .windows_x64, .index_json = index, .manifest_json = damaged }));
}

test "invalid runtime paths and incomplete file descriptors never reach installation" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "..", "../other", "C:/java", "bin\\java.exe", "a/b", "nul.txt", "name." }) |name| {
        try std.testing.expectError(Error.InvalidRuntimePath, parseManifest(allocator, name, "1", sample_manifest));
    }
    for ([_][]const u8{ "../release", "/root", "a//b", "lib/./jvm.dll", "lib/.. /file", "bin/CON", "bin/java.exe:stream", "C:/file" }) |path| {
        const manifest = try allocator.print("{{\"files\":{{\"{s}\":{{\"type\":\"directory\"}}}}}}", .{path});
        defer allocator.free(manifest);
        try std.testing.expectError(Error.InvalidRuntimePath, parseManifest(allocator, "jre-legacy", "8", manifest));
    }
    for ([_][]const u8{
        \\{"files":{"lib/modules":{"type":"file","downloads":{}}}}
        ,
        \\{"files":{"release":{"type":"file","downloads":{"raw":{"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d","size":-1,"url":"https://example.invalid"}}}}}
        ,
        \\{"files":{"release":{"type":"file","downloads":{"raw":{"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d","size":0,"url":"https://example.invalid"}}}}}
        ,
    }) |manifest| {
        try std.testing.expectError(Error.InvalidManifest, parseManifest(allocator, "jre-legacy", "8", manifest));
    }
}
