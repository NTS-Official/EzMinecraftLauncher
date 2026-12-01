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

pub const Error = error{
    MissingJar,
};

pub const ExtractResult = struct {
    jars: usize = 0,
    files: usize = 0,
};

/// Empties `natives_dir` and unpacks each jar in `jar_paths` into it.
///
/// A stale natives folder is worse than a missing one — a mixture of two
/// versions' DLLs produces confusing `UnsatisfiedLinkError`s — so the folder is
/// always recreated, matching `ExtractNatives::finalize()`.
pub fn wipeAndExtract(
    allocator: std.mem.Allocator,
    natives_dir: []const u8,
    jar_paths: []const []const u8,
) !ExtractResult {
    // `deleteTree` tolerates a missing directory on Windows; anything else that
    // goes wrong shows up as a failure to `makePath` right after.
    std.fs.cwd().deleteTree(natives_dir) catch {};
    try std.fs.cwd().makePath(natives_dir);

    var dir = try std.fs.cwd().openDir(natives_dir, .{ .iterate = true });
    defer dir.close();

    var result = ExtractResult{};
    for (jar_paths) |jar_path| {
        const file = std.fs.cwd().openFile(jar_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return Error.MissingJar,
            else => return err,
        };
        defer file.close();

        _ = try extractOverwriting(dir, file);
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
fn extractOverwriting(dest: std.fs.Dir, file: std.fs.File) !void {
    const stream = file.seekableStream();

    var iterator = try std.zip.Iterator(@TypeOf(stream)).init(stream);
    var filename_buf: [std.fs.max_path_bytes]u8 = undefined;

    while (try iterator.next()) |entry| {
        const name = try readEntryName(stream, entry, &filename_buf);
        // `allow_backslashes = true` below normalizes the separator, so the
        // delete has to look at the same normalized name.
        std.mem.replaceScalar(u8, name, '\\', '/');

        if (name.len == 0 or name[name.len - 1] != '/') {
            dest.deleteFile(name) catch {};
            // `Entry.extract` creates the parent directories itself, but it
            // cannot create a directory whose *name* collides with a stale
            // file left by an earlier jar.
            if (std.fs.path.dirname(name)) |dirname| try dest.makePath(dirname);
        }

        const crc = try entry.extract(stream, .{ .allow_backslashes = true }, &filename_buf, dest);
        if (crc != entry.crc32) return error.ZipCrcMismatch;
    }
}

/// Reads an entry's filename out of the central directory without extracting
/// anything. Mirrors the first steps of `std.zip` `Entry.extract`.
fn readEntryName(
    stream: anytype,
    entry: anytype,
    buf: []u8,
) ![]u8 {
    if (buf.len < entry.filename_len) return error.ZipInsufficientBuffer;
    const name = buf[0..entry.filename_len];
    try stream.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
    const len = try stream.context.reader().readAll(name);
    if (len != name.len) return error.ZipBadFileOffset;
    return name;
}

/// Lists the `.jar` files directly inside `dir_path`, sorted, ignoring
/// anything else. Caller owns every returned name.
pub fn listJars(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
) !std.ArrayListUnmanaged([]const u8) {
    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var names = std.ArrayListUnmanaged([]const u8){};
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jar")) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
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
    var out = std.ArrayListUnmanaged(u8){};
    defer out.deinit(std.testing.allocator);

    const Central = struct {
        name: []const u8,
        crc: u32,
        size: u32,
        offset: u32,
    };
    var central = std.ArrayListUnmanaged(Central){};
    defer central.deinit(std.testing.allocator);

    for (entries) |entry| {
        const crc = std.hash.Crc32.hash(entry.content);
        const offset: u32 = @intCast(out.items.len);

        try out.writer(std.testing.allocator).writeInt(u32, 0x04034b50, .little);
        try out.writer(std.testing.allocator).writeInt(u16, 20, .little); // version needed
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // flags
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // method: store
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // mod time
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // mod date
        try out.writer(std.testing.allocator).writeInt(u32, crc, .little);
        try out.writer(std.testing.allocator).writeInt(u32, @intCast(entry.content.len), .little);
        try out.writer(std.testing.allocator).writeInt(u32, @intCast(entry.content.len), .little);
        try out.writer(std.testing.allocator).writeInt(u16, @intCast(entry.name.len), .little);
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // extra len
        try out.appendSlice(std.testing.allocator, entry.name);
        try out.appendSlice(std.testing.allocator, entry.content);

        try central.append(std.testing.allocator, .{
            .name = entry.name,
            .crc = crc,
            .size = @intCast(entry.content.len),
            .offset = offset,
        });
    }

    const central_offset: u32 = @intCast(out.items.len);
    for (central.items) |entry| {
        try out.writer(std.testing.allocator).writeInt(u32, 0x02014b50, .little);
        try out.writer(std.testing.allocator).writeInt(u16, 20, .little); // made by
        try out.writer(std.testing.allocator).writeInt(u16, 20, .little); // version needed
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // flags
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // method
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // time
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // date
        try out.writer(std.testing.allocator).writeInt(u32, entry.crc, .little);
        try out.writer(std.testing.allocator).writeInt(u32, entry.size, .little);
        try out.writer(std.testing.allocator).writeInt(u32, entry.size, .little);
        try out.writer(std.testing.allocator).writeInt(u16, @intCast(entry.name.len), .little);
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // extra
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // comment
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // disk
        try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // internal attrs
        try out.writer(std.testing.allocator).writeInt(u32, 0, .little); // external attrs
        try out.writer(std.testing.allocator).writeInt(u32, entry.offset, .little);
        try out.appendSlice(std.testing.allocator, entry.name);
    }
    const central_size: u32 = @intCast(out.items.len - central_offset);

    try out.writer(std.testing.allocator).writeInt(u32, 0x06054b50, .little);
    try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // disk
    try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // central dir disk
    try out.writer(std.testing.allocator).writeInt(u16, @intCast(central.items.len), .little);
    try out.writer(std.testing.allocator).writeInt(u16, @intCast(central.items.len), .little);
    try out.writer(std.testing.allocator).writeInt(u32, central_size, .little);
    try out.writer(std.testing.allocator).writeInt(u32, central_offset, .little);
    try out.writer(std.testing.allocator).writeInt(u16, 0, .little); // comment len

    const file = try std.fs.createFileAbsolute(path, .{});
    defer file.close();
    try file.writeAll(out.items);
}

test "wipeAndExtract unpacks archive-relative paths and wipes stale files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(root);

    const natives = try std.fs.path.join(a, &.{ root, "natives" });
    defer a.free(natives);

    // A leftover from a previous version must not survive.
    try std.fs.cwd().makePath(natives);
    const stale = try std.fs.path.join(a, &.{ natives, "stale.dll" });
    defer a.free(stale);
    try std.fs.cwd().writeFile(.{ .sub_path = stale, .data = "old" });

    const jar = try std.fs.path.join(a, &.{ root, "fixture.jar" });
    defer a.free(jar);
    try writeFixtureJar(jar, &.{
        .{ .name = "META-INF/MANIFEST.MF", .content = "Manifest-Version: 1.0\n" },
        .{ .name = "lwjgl.dll", .content = "not really a dll" },
    });

    const jars = [_][]const u8{jar};
    const result = try wipeAndExtract(a, natives, &jars);
    try std.testing.expectEqual(@as(usize, 1), result.jars);
    try std.testing.expectEqual(@as(usize, 2), result.files);

    var dir = try std.fs.cwd().openDir(natives, .{});
    defer dir.close();

    const dll = try dir.readFileAlloc(a, "lwjgl.dll", 1024);
    defer a.free(dll);
    try std.testing.expectEqualStrings("not really a dll", dll);

    const manifest = try dir.readFileAlloc(a, "META-INF/MANIFEST.MF", 1024);
    defer a.free(manifest);
    try std.testing.expectEqualStrings("Manifest-Version: 1.0\n", manifest);

    try std.testing.expectError(error.FileNotFound, dir.access("stale.dll", .{}));
}

test "wipeAndExtract reports a missing jar" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(root);
    const natives = try std.fs.path.join(a, &.{ root, "natives" });
    defer a.free(natives);

    const jars = [_][]const u8{"does-not-exist.jar"};
    try std.testing.expectError(Error.MissingJar, wipeAndExtract(a, natives, &jars));
}

test "listJars filters and sorts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{ .sub_path = "b.jar", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "a.jar", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "notes.txt", .data = "" });

    const dir_path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(dir_path);

    var names = try listJars(a, dir_path);    defer {
        for (names.items) |name| a.free(name);
        names.deinit(a);
    }

    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("a.jar", names.items[0]);
    try std.testing.expectEqualStrings("b.jar", names.items[1]);
}
