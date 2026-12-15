//! Native library extraction.
//!
//! Prism's `ExtractNatives::executeTask()` wipes the instance natives folder
//! and then unpacks every entry of every active native jar at its
//! archive-relative path. 26.x differs from the versions Prism was written for
//! in only one way: the natives arrive as ordinary artifacts carrying a
//! `natives-<platform>` classifier instead of a `natives` map inside a single
//! jar, so the caller passes the jar list explicitly.
//!
//! The `.jnilib` -> `.dylib` rename Prism performs is macOS-only
//! (`applyJnilibHack` is gated on Java >= 8) and is deliberately omitted.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");

pub const Error = error{
    MissingJar,
};

pub const ExtractResult = struct {
    jars: usize = 0,
    files: usize = 0,
};

/// One natives jar plus the `extract.exclude` prefixes (from the library's
/// `extract` block) whose entries must not land in the natives folder.
pub const NativeJar = struct {
    path: []const u8,
    exclude: []const []const u8 = &.{},
};

/// Empties `natives_dir` and unpacks each jar in `jars` into it.
///
/// A stale natives folder is worse than a missing one — a mixture of two
/// versions' DLLs produces confusing `UnsatisfiedLinkError`s — so the folder is
/// always recreated, matching `ExtractNatives::finalize()`.
pub fn wipeAndExtract(
    allocator: std.mem.Allocator,
    natives_dir: []const u8,
    jars: []const NativeJar,
) !ExtractResult {
    // A locked DLL can prevent cleanup even when makePath would succeed.
    try io_fs.cwd().deleteTree(natives_dir);
    try io_fs.cwd().makePath(natives_dir);

    var dir = try io_fs.cwd().openDir(natives_dir, .{ .iterate = true });
    defer dir.close();

    var result = ExtractResult{};
    for (jars) |jar| {
        const file = io_fs.cwd().openFile(jar.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return Error.MissingJar,
            else => return err,
        };
        defer file.close();

        try extractOverwriting(dir, file, jar.exclude);
        result.jars += 1;
    }

    // Count what landed on disk so the UI can report something concrete.
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind == .file) result.files += 1;
    }

    return result;
}

/// Unpacks one jar into `dest`, overwriting any file that is already there.
///
/// `std.zip.extract` cannot be used as-is: it creates every entry with
/// `.exclusive = true`, so the second jar to contribute a given path (every jar
/// carries `META-INF/MANIFEST.MF`) fails with `error.PathAlreadyExists`. Prism's
/// `unzipNatives` simply overwrites, which is the behaviour Minecraft expects,
/// so each entry's name is read from the central directory first, the stale file
/// is removed, and then `Entry.extract` writes it.
fn extractOverwriting(dest: io_fs.Dir, file: io_fs.File, exclude: []const []const u8) !void {
    var stream_buffer: [8192]u8 = undefined;
    var stream = file.reader(&stream_buffer);
    var iterator = try std.zip.Iterator.init(&stream);
    var filename_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    while (try iterator.next()) |entry| {
        const name = try entry.getFilename(&stream, &filename_buf, .{ .allow_backslashes = true });
        // `extract.exclude` prefix filter: any entry starting with one of the
        // listed prefixes (e.g. `META-INF/`) is skipped entirely, matching
        // Prism's `ExtractNatives` behaviour.
        if (isExcluded(name, exclude)) continue;
        // getFilename normalizes separators; drive-qualified names are not
        // archive-relative on Windows. Check before touching an existing file.
        if (std.mem.findAny(u8, name, ":\x00") != null) return error.ZipBadFilename;
        const directory = std.mem.endsWith(u8, name, "/");
        const path = if (directory) name[0 .. name.len - 1] else name;
        if (directory) {
            if (dest.statFile(path)) |stat| {
                if (stat.kind == .file) try dest.deleteFile(path);
            } else |err| switch (err) {
                error.FileNotFound => {}, // Entry.extract creates the directory.
                else => return err,
            }
        } else {
            dest.deleteFile(path) catch |err| switch (err) {
                error.FileNotFound => {}, // First jar contributing this entry.
                else => return err,
            };
        }
        // Zig 0.17's std.zip API writes exclusively; deleting an existing
        // entry first retains Prism's overwrite semantics for shared metadata.
        try entry.extract(&stream, .{ .allow_backslashes = true }, &filename_buf, dest.raw);
    }
}

/// Whether `name` begins with any of the exclusion prefixes.
fn isExcluded(name: []const u8, exclude: []const []const u8) bool {
    for (exclude) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// Lists the `.jar` files directly inside `dir_path`, sorted, ignoring
/// anything else. Caller owns every returned name.
pub fn listJars(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
) !std.ArrayList([]const u8) {
    var dir = try io_fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jar")) continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    return names;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const FixtureEntry = struct {
    name: []const u8,
    content: []const u8,
};

/// Writes a minimal STORE-only zip. Doing this by hand keeps the test hermetic:
/// `std.zip` in Zig 0.14.1 ships no public zip writer, and shelling out to a
/// real Minecraft jar would make the test depend on the machine.
fn writeFixtureJar(path: []const u8, entries: []const FixtureEntry) !void {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    const Central = struct {
        name: []const u8,
        crc: u32,
        size: u32,
        offset: u32,
    };
    var central = std.ArrayList(Central).empty;
    defer central.deinit(std.testing.allocator);

    for (entries) |entry| {
        const crc = std.hash.Crc32.hash(entry.content);
        const offset: u32 = @intCast(out.written().len);

        try out.writer.writeInt(u32, 0x04034b50, .little);
        try out.writer.writeInt(u16, 20, .little); // version needed
        try out.writer.writeInt(u16, 0, .little); // flags
        try out.writer.writeInt(u16, 0, .little); // method: store
        try out.writer.writeInt(u16, 0, .little); // mod time
        try out.writer.writeInt(u16, 0, .little); // mod date
        try out.writer.writeInt(u32, crc, .little);
        try out.writer.writeInt(u32, @intCast(entry.content.len), .little);
        try out.writer.writeInt(u32, @intCast(entry.content.len), .little);
        try out.writer.writeInt(u16, @intCast(entry.name.len), .little);
        try out.writer.writeInt(u16, 0, .little); // extra len
        try out.writer.writeAll(entry.name);
        try out.writer.writeAll(entry.content);

        try central.append(std.testing.allocator, .{
            .name = entry.name,
            .crc = crc,
            .size = @intCast(entry.content.len),
            .offset = offset,
        });
    }

    const central_offset: u32 = @intCast(out.written().len);
    for (central.items) |entry| {
        try out.writer.writeInt(u32, 0x02014b50, .little);
        try out.writer.writeInt(u16, 20, .little); // made by
        try out.writer.writeInt(u16, 20, .little); // version needed
        try out.writer.writeInt(u16, 0, .little); // flags
        try out.writer.writeInt(u16, 0, .little); // method
        try out.writer.writeInt(u16, 0, .little); // time
        try out.writer.writeInt(u16, 0, .little); // date
        try out.writer.writeInt(u32, entry.crc, .little);
        try out.writer.writeInt(u32, entry.size, .little);
        try out.writer.writeInt(u32, entry.size, .little);
        try out.writer.writeInt(u16, @intCast(entry.name.len), .little);
        try out.writer.writeInt(u16, 0, .little); // extra
        try out.writer.writeInt(u16, 0, .little); // comment
        try out.writer.writeInt(u16, 0, .little); // disk
        try out.writer.writeInt(u16, 0, .little); // internal attrs
        try out.writer.writeInt(u32, 0, .little); // external attrs
        try out.writer.writeInt(u32, entry.offset, .little);
        try out.writer.writeAll(entry.name);
    }
    const central_size: u32 = @intCast(out.written().len - central_offset);

    try out.writer.writeInt(u32, 0x06054b50, .little);
    try out.writer.writeInt(u16, 0, .little); // disk
    try out.writer.writeInt(u16, 0, .little); // central dir disk
    try out.writer.writeInt(u16, @intCast(central.items.len), .little);
    try out.writer.writeInt(u16, @intCast(central.items.len), .little);
    try out.writer.writeInt(u32, central_size, .little);
    try out.writer.writeInt(u32, central_offset, .little);
    try out.writer.writeInt(u16, 0, .little); // comment len

    const file = try io_fs.createFileAbsolute(path, .{});
    defer file.close();
    try file.writeAll(out.written());
}

test "wipeAndExtract unpacks archive-relative paths and wipes stale files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);

    const natives = try std.Io.Dir.path.join(a, &.{ root, "natives" });
    defer a.free(natives);

    // A leftover from a previous version must not survive.
    try io_fs.cwd().makePath(natives);
    const stale = try std.Io.Dir.path.join(a, &.{ natives, "stale.dll" });
    defer a.free(stale);
    try io_fs.cwd().writeFile(.{ .sub_path = stale, .data = "old" });

    const jar = try std.Io.Dir.path.join(a, &.{ root, "fixture.jar" });
    defer a.free(jar);
    try writeFixtureJar(jar, &.{
        .{ .name = "META-INF/MANIFEST.MF", .content = "Manifest-Version: 1.0\n" },
        .{ .name = "lwjgl.dll", .content = "not really a dll" },
    });

    const jars = [_]NativeJar{.{ .path = jar }};
    const result = try wipeAndExtract(a, natives, &jars);
    try std.testing.expectEqual(@as(usize, 1), result.jars);
    try std.testing.expectEqual(@as(usize, 2), result.files);

    var dir = try io_fs.cwd().openDir(natives, .{});
    defer dir.close();

    const dll = try dir.readFileAlloc(a, "lwjgl.dll", 1024);
    defer a.free(dll);
    try std.testing.expectEqualStrings("not really a dll", dll);

    const manifest = try dir.readFileAlloc(a, "META-INF/MANIFEST.MF", 1024);
    defer a.free(manifest);
    try std.testing.expectEqualStrings("Manifest-Version: 1.0\n", manifest);

    try std.testing.expectError(error.FileNotFound, dir.statFile("stale.dll"));
}

test "wipeAndExtract reports a missing jar" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);
    const natives = try std.Io.Dir.path.join(a, &.{ root, "natives" });
    defer a.free(natives);

    const jars = [_]NativeJar{.{ .path = "does-not-exist.jar" }};
    try std.testing.expectError(Error.MissingJar, wipeAndExtract(a, natives, &jars));
}

test "wipeAndExtract honours extract.exclude prefixes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);
    const natives = try std.Io.Dir.path.join(a, &.{ root, "natives" });
    defer a.free(natives);

    const jar = try std.Io.Dir.path.join(a, &.{ root, "fixture.jar" });
    defer a.free(jar);
    try writeFixtureJar(jar, &.{
        .{ .name = "META-INF/MANIFEST.MF", .content = "Manifest-Version: 1.0\n" },
        .{ .name = "lwjgl.dll", .content = "keep" },
        .{ .name = "META-INF/other", .content = "drop" },
    });

    const exclude = [_][]const u8{"META-INF/"};
    const jars = [_]NativeJar{.{ .path = jar, .exclude = &exclude }};
    _ = try wipeAndExtract(a, natives, &jars);

    var dir = try io_fs.cwd().openDir(natives, .{});
    defer dir.close();
    try std.testing.expectError(error.FileNotFound, dir.statFile("META-INF"));
    const dll = try dir.readFileAlloc(a, "lwjgl.dll", 64);
    defer a.free(dll);
    try std.testing.expectEqualStrings("keep", dll);
}

test "listJars filters and sorts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "b.jar", .data = "" });
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "a.jar", .data = "" });
    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "notes.txt", .data = "" });

    const dir_path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir_path);

    var names = try listJars(a, dir_path);
    defer {
        for (names.items) |name| a.free(name);
        names.deinit(a);
    }

    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("a.jar", names.items[0]);
    try std.testing.expectEqualStrings("b.jar", names.items[1]);
}

test "native jars overwrite shared entries and normalize excluded directory separators" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(root);
    const dest = try std.Io.Dir.path.join(a, &.{ root, "natives" });
    defer a.free(dest);
    const one = try std.Io.Dir.path.join(a, &.{ root, "one.jar" });
    defer a.free(one);
    const two = try std.Io.Dir.path.join(a, &.{ root, "two.jar" });
    defer a.free(two);
    try writeFixtureJar(one, &.{
        .{ .name = "win/shared.dll", .content = "one" },
        .{ .name = "extra", .content = "replaced by a directory" },
    });
    try writeFixtureJar(two, &.{
        .{ .name = "extra/", .content = "" },
        .{ .name = "win/", .content = "" },
        .{ .name = "win/shared.dll", .content = "two" },
        .{ .name = "META-INF\\MANIFEST.MF", .content = "ignore" },
    });
    const result = try wipeAndExtract(a, dest, &.{ .{ .path = one }, .{ .path = two, .exclude = &.{"META-INF/"} } });
    try std.testing.expectEqual(2, result.jars);
    try std.testing.expectEqual(1, result.files);
    const dll = try io_fs.Dir.fromRaw(tmp.dir).readFileAlloc(a, "natives/win/shared.dll", 16);
    defer a.free(dll);
    try std.testing.expectEqualStrings("two", dll);
}
