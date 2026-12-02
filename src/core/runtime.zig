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
const io_fs = @import("io_fs.zig");
const http = @import("http.zig");

pub const all_manifest_url = "https://launchermeta.mojang.com/v1/products/java-runtime/2ec0cc96c44e5a76b9c8b7c39df7210883d12871/all.json";

/// The JREs are a few hundred megabytes; refuse anything absurd rather than
/// letting a bad URL exhaust memory.
const max_manifest_bytes = 8 * 1024 * 1024;

pub const Error = error{
    UnknownComponent,
    UnknownPlatform,
    EmptyManifest,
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
        return switch (@import("builtin").cpu.arch) {
            .aarch64 => .windows_arm64,
            .x86 => .windows_x86,
            else => .windows_x64,
        };
    }
};

/// Resolves the component manifest URL for `component` on `platform` from the
/// per-flavour index.
pub fn manifestUrlFor(
    allocator: std.mem.Allocator,
    index_json: []const u8,
    component: []const u8,
    platform: Platform,
) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, index_json, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const platform_value = root.get(platform.key()) orelse return Error.UnknownPlatform;
    const component_value = platform_value.object.get(component) orelse return Error.UnknownComponent;

    // Components list the builds newest-first; the first entry is current.
    const builds = component_value.array.items;
    if (builds.len == 0) return Error.UnknownComponent;

    const manifest = builds[0].object.get("manifest") orelse return Error.UnknownComponent;
    const url = manifest.object.get("url") orelse return Error.UnknownComponent;
    return allocator.dupe(u8, url.string);
}

/// Parses the manifest of one runtime into an install plan. Directories and
/// symlinks are skipped: the Windows manifests only contain regular files.
pub fn parseManifest(
    allocator: std.mem.Allocator,
    component: []const u8,
    version_name: []const u8,
    manifest_json: []const u8,
) !Plan {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, manifest_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return Error.OutOfMemory,
        else => return Error.EmptyManifest,
    };
    defer parsed.deinit();

    const files_value = parsed.value.object.get("files") orelse return Error.EmptyManifest;
    var files: std.ArrayListUnmanaged(FileEntry) = .empty;

    var iterator = files_value.object.iterator();
    while (iterator.next()) |kv| {
        const entry = kv.value_ptr.*;
        if (entry != .object) continue;

        const kind = entry.object.get("type") orelse continue;
        if (!std.mem.eql(u8, kind.string, "file")) continue;

        const downloads = entry.object.get("downloads") orelse continue;
        const raw = downloads.object.get("raw") orelse continue;

        const url_value = raw.object.get("url") orelse continue;
        const sha1_value = raw.object.get("sha1") orelse continue;
        if (url_value != .string or sha1_value != .string) continue;

        var size: u64 = 0;
        if (raw.object.get("size")) |size_value| {
            size = switch (size_value) {
                .integer => |value| @intCast(@max(value, 0)),
                else => 0,
            };
        }

        var executable = false;
        if (entry.object.get("executable")) |flag| {
            executable = flag == .bool and flag.bool;
        }

        try files.append(a, .{
            .path = try a.dupe(u8, kv.key_ptr.*),
            .url = try a.dupe(u8, url_value.string),
            .sha1 = try a.dupe(u8, sha1_value.string),
            .size = size,
            .executable = executable,
        });
    }

    if (files.items.len == 0) return Error.EmptyManifest;

    return .{
        .component = try a.dupe(u8, component),
        .version_name = try a.dupe(u8, version_name),
        .files = try files.toOwnedSlice(a),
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
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, index_json, .{});
    defer parsed.deinit();

    const platform_value = parsed.value.object.get(platform.key()) orelse return Error.UnknownPlatform;
    const component_value = platform_value.object.get(component) orelse return Error.UnknownComponent;
    const builds = component_value.array.items;
    if (builds.len == 0) return Error.UnknownComponent;

    const version = builds[0].object.get("version") orelse return Error.UnknownComponent;
    const name = version.object.get("name") orelse return Error.UnknownComponent;
    return allocator.dupe(u8, name.string);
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

    const version_name = try versionNameFor(allocator, index_body, component, options.platform);
    defer allocator.free(version_name);

    const manifest_url = try manifestUrlFor(allocator, index_body, component, options.platform);
    defer allocator.free(manifest_url);

    const manifest_body = if (options.manifest_json) |body|
        try allocator.dupe(u8, body)
    else blk: {
        const response = try http.fetch(allocator, manifest_url, max_manifest_bytes);
        break :blk response.body;
    };
    defer allocator.free(manifest_body);

    return parseManifest(allocator, component, version_name, manifest_body);
}

pub const ProgressFn = *const fn (ctx: *anyopaque, done_files: usize, total_files: usize, done_bytes: u64, total_bytes: u64) void;

pub const InstallOptions = struct {
    progress: ?ProgressFn = null,
    ctx: ?*anyopaque = null,
    /// Called after every file so a UI thread can redraw.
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

/// Downloads every file of `plan` under `<launcher_dir>/runtimes/<component>/`.
/// Paths in the manifest are relative to that directory, exactly like the
/// official launcher lays them out (`bin/javaw.exe`, `lib/...`, `release`).
/// True when `dest` already exists with exactly `size` bytes.
///
/// The launcher writes nothing else into `runtimes/<component>`, so a file of
/// the right size is assumed intact. That is what makes a second install (or a
/// re-run after an interrupted one) cheap: 2 s instead of 4.5 min for the
/// 411-file Java runtime.
pub fn fileHasSize(dest: []const u8, size: u64) bool {
    const stat = io_fs.cwd().statFile(dest) catch return false;
    return stat.kind == .file and stat.size == size;
}
pub fn install(
    allocator: std.mem.Allocator,
    launcher_dir: []const u8,
    plan: *const Plan,
    options: InstallOptions,
) !InstallResult {
    const runtime_dir = try std.fs.path.join(allocator, &.{ launcher_dir, "runtimes", plan.component });
    errdefer allocator.free(runtime_dir);

    try io_fs.cwd().makePath(runtime_dir);

    const total_bytes = plan.totalBytes();
    var done_bytes: u64 = 0;
    var done_files: usize = 0;

    if (options.progress) |report| {
        report(options.ctx orelse undefined, 0, plan.files.len, 0, total_bytes);
    }

    for (plan.files) |entry| {
        if (options.should_cancel) |cancel| {
            if (cancel(options.ctx orelse undefined)) return error.Cancelled;
        }

        const relative = try normalizeSeparators(allocator, entry.path);
        defer allocator.free(relative);

        const dest = try std.fs.path.join(allocator, &.{ runtime_dir, relative });
        defer allocator.free(dest);

        if (!fileHasSize(dest, entry.size)) {
            try http.downloadFile(allocator, entry.url, dest, entry.sha1, entry.size);
        }

        done_bytes += entry.size;
        done_files += 1;
        if (options.progress) |report| {
            report(options.ctx orelse undefined, done_files, plan.files.len, done_bytes, total_bytes);
        }
    }

    const java_path = try std.fs.path.join(allocator, &.{ runtime_dir, "bin", "javaw.exe" });
    errdefer allocator.free(java_path);

    return .{
        .runtime_dir = runtime_dir,
        .java_path = java_path,
        .files = done_files,
        .bytes = done_bytes,
    };
}

fn normalizeSeparators(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const copy = try allocator.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '/', std.fs.path.sep);
    return copy;
}

/// Reads `javaVersion.component` out of a version JSON without a full parse.
pub fn componentOf(version_json: []const u8) ?[]const u8 {
    const key = "\"javaVersion\"";
    const at = std.mem.indexOf(u8, version_json, key) orelse return null;
    const tail = version_json[at..];
    const component_key = "\"component\"";
    const component_at = std.mem.indexOf(u8, tail, component_key) orelse return null;
    const rest = tail[component_at + component_key.len ..];

    const quote = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    const value_start = quote + 1;
    const value_end = std.mem.indexOfScalarPos(u8, rest, value_start, '"') orelse return null;
    if (value_end <= value_start) return null;
    return rest[value_start..value_end];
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
    \\   "downloads":{"raw":{"sha1":"aaaa","size":3,"url":"https://example.invalid/javaw.exe"}}},
    \\ "lib/modules":{"type":"directory"},
    \\ "release":{"type":"file",
    \\   "downloads":{"raw":{"sha1":"bbbb","size":5,"url":"https://example.invalid/release"}}},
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

test "componentOf digs the component out of a version json" {
    const json =
        \\{"id":"26.3","javaVersion":{"component":"java-runtime-epsilon","majorVersion":25},
        \\ "mainClass":"net.minecraft.client.main.Main"}
    ;
    try std.testing.expectEqualStrings("java-runtime-epsilon", componentOf(json).?);
    try std.testing.expect(componentOf("{\"id\":\"26.3\"}") == null);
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