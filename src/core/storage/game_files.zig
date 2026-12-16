//! All relative paths use slash-separated, validated components. Never follow links below the game root.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const View = enum { mods, worlds, files };
pub const Kind = enum { enabled, disabled, world, directory, file };
pub const Field = enum { name, size, modified };
pub const Sort = struct { field: Field = .name, direction: std.math.Order = .lt };
pub const Entry = struct {
    name: []const u8,
    kind: Kind,
    size: u64,
    modified: Io.Timestamp,
    inode: Io.File.INode,
};
pub const Location = struct { root: []const u8, view: View, relative: []const u8 = "" };

fn folder(loc: Location) []const u8 {
    return switch (loc.view) {
        .mods => "mods",
        .worlds => "saves",
        .files => loc.relative,
    };
}

fn valid(name: []const u8) bool {
    return name.len != 0 and std.mem.findAny(u8, name, "/\\:\x00") == null and std.mem.findScalar(u8, ". ", name[name.len - 1]) == null;
}

fn subdir(io: Io, parent: Dir, name: []const u8) !Dir {
    if (!valid(name)) return error.InvalidName;
    const stat = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.UnsafeEntry;
    const dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    const opened = try dir.stat(io);
    if (opened.kind != .directory or opened.inode != stat.inode) return error.UnsafeEntry;
    return dir;
}

fn open(io: Io, loc: Location) !Dir {
    var dir = try Dir.cwd().openDir(io, loc.root, .{ .iterate = true });
    errdefer dir.close(io);
    if (folder(loc).len == 0) return dir;
    var parts = std.mem.splitScalar(u8, folder(loc), '/');
    while (parts.next()) |part| {
        const next = try subdir(io, dir, part);
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn modKind(name: []const u8) ?Kind {
    if (std.ascii.endsWithIgnoreCase(name, ".jar.disabled")) return .disabled;
    if (std.ascii.endsWithIgnoreCase(name, ".jar")) return .enabled;
    return null;
}

fn worldExists(io: Io, world: Dir) !bool {
    const level = world.statFile(io, "level.dat", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return level.kind == .file;
}

/// Names and entries belong to the caller's scan arena.
pub fn scan(arena: Allocator, io: Io, loc: Location) ![]Entry {
    const dir = open(io, loc) catch |err| switch (err) {
        error.FileNotFound => if (loc.view != .files) return &.{} else return err,
        else => return err,
    };
    defer dir.close(io);
    var rows: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        try io.checkCancel();
        if (!valid(item.name)) continue;
        const stat = dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        var size = stat.size;
        var modified = stat.mtime;
        const kind: Kind = switch (loc.view) {
            .mods => if (stat.kind == .file) modKind(item.name) orelse continue else continue,
            .files => switch (stat.kind) {
                .directory => .directory,
                .file => .file,
                else => continue,
            },
            .worlds => blk: {
                if (stat.kind != .directory) continue;
                const world = try subdir(io, dir, item.name);
                defer world.close(io);
                if (!try worldExists(io, world)) continue;
                const totals = try walk(io, world, null, 0);
                size = totals.size;
                modified = totals.modified;
                break :blk .world;
            },
        };
        try rows.append(arena, .{ .name = try arena.dupe(u8, item.name), .kind = kind, .size = if (kind == .directory) 0 else size, .modified = modified, .inode = stat.inode });
    }
    return rows.items;
}

fn before(order: Sort, a: Entry, b: Entry) bool {
    const primary = switch (order.field) {
        .name => std.ascii.orderIgnoreCase(a.name, b.name),
        .size => std.math.order(a.size, b.size),
        .modified => std.math.order(a.modified.nanoseconds, b.modified.nanoseconds),
    };
    if (primary != .eq) return primary == order.direction;
    const folded = std.ascii.orderIgnoreCase(a.name, b.name);
    return if (folded == .eq) std.mem.order(u8, a.name, b.name) == .lt else folded == .lt;
}

pub fn sort(rows: []Entry, order: Sort) void {
    std.mem.sort(Entry, rows, order, before);
}

fn verify(io: Io, dir: Dir, row: Entry) !void {
    if (!valid(row.name)) return error.InvalidName;
    const stat = try dir.statFile(io, row.name, .{ .follow_symlinks = false });
    const directory = row.kind == .world or row.kind == .directory;
    if (stat.inode != row.inode or stat.kind != (if (directory) Io.File.Kind.directory else Io.File.Kind.file)) return error.Changed;
    if (!directory and (row.size != stat.size or row.modified.nanoseconds != stat.mtime.nanoseconds)) return error.Changed;
}

/// Revalidate the selected item before asking the shell to highlight it.
pub fn locate(gpa: Allocator, io: Io, loc: Location, row: Entry) ![]u8 {
    const dir = try open(io, loc);
    defer dir.close(io);
    try verify(io, dir, row);
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    return Dir.path.join(gpa, &.{ buf[0..n], row.name });
}

/// Only .jar <-> .jar.disabled, with atomic conflict detection.
pub fn toggle(gpa: Allocator, io: Io, root: []const u8, row: Entry) !void {
    if (modKind(row.name) != row.kind) return error.InvalidMod;
    const dir = try open(io, .{ .root = root, .view = .mods });
    defer dir.close(io);
    const dest = if (row.kind == .enabled) try gpa.print("{s}.disabled", .{row.name}) else try gpa.dupe(u8, row.name[0 .. row.name.len - ".disabled".len]);
    defer gpa.free(dest);
    try verify(io, dir, row);
    try dir.renamePreserve(row.name, dir, dest, io);
}

const Totals = struct { size: u64 = 0, modified: Io.Timestamp };
const Copy = struct { dir: Dir, buffer: []u8, excluded: Io.File.INode };

fn copyFile(io: Io, source: Dir, target: Copy, name: []const u8, stat: Io.File.Stat) !void {
    const input = try source.openFile(io, name, .{ .follow_symlinks = false });
    defer input.close(io);
    const actual = try input.stat(io);
    if (actual.kind != .file or actual.inode != stat.inode) return error.Changed;
    const output = try target.dir.createFile(io, name, .{ .exclusive = true });
    defer output.close(io);
    var copied: u64 = 0;
    while (true) {
        const n = input.readStreaming(io, &.{target.buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        copied += n;
        if (copied > stat.size) return error.Changed;
        try output.writeStreamingAll(io, target.buffer[0..n]);
    }
    if (copied != stat.size or (try input.stat(io)).mtime.nanoseconds != stat.mtime.nanoseconds) return error.Changed;
}

fn walk(io: Io, dir: Dir, copy: ?Copy, depth: usize) !Totals {
    if (depth >= 64) return error.TooDeep;
    var totals: Totals = .{ .modified = (try dir.stat(io)).mtime };
    var iter = dir.iterate();
    while (try iter.next(io)) |item| {
        try io.checkCancel();
        if (!valid(item.name)) return error.InvalidName;
        const stat = try dir.statFile(io, item.name, .{ .follow_symlinks = false });
        var part: Totals = .{ .size = stat.size, .modified = stat.mtime };
        switch (stat.kind) {
            .file => if (copy) |to| try copyFile(io, dir, to, item.name, stat),
            .directory => {
                const child = try subdir(io, dir, item.name);
                defer child.close(io);
                const next: ?Copy = if (copy) |to| blk: {
                    if (stat.inode == to.excluded) return error.UnsafeEntry;
                    try to.dir.createDir(io, item.name, .default_dir);
                    break :blk .{ .dir = try subdir(io, to.dir, item.name), .buffer = to.buffer, .excluded = to.excluded };
                } else null;
                defer if (next) |to| to.dir.close(io);
                part = try walk(io, child, next, depth + 1);
            },
            else => if (copy != null) return error.UnsafeEntry else continue,
        }
        totals.size = try std.math.add(u64, totals.size, part.size);
        if (part.modified.nanoseconds > totals.modified.nanoseconds) totals.modified = part.modified;
    }
    return totals;
}

pub const Backup = struct { root: []const u8, launcher: []const u8, timestamp_ms: i64 };

/// Publish only a complete copy. Existing backups are never replaced.
pub fn backup(gpa: Allocator, io: Io, request: Backup, row: Entry) !void {
    if (row.kind != .world) return error.InvalidWorld;
    const saves = try open(io, .{ .root = request.root, .view = .worlds });
    defer saves.close(io);
    try verify(io, saves, row);
    const world = try subdir(io, saves, row.name);
    defer world.close(io);
    if (!try worldExists(io, world)) return error.InvalidWorld;
    const launcher = try Dir.cwd().openDir(io, request.launcher, .{});
    defer launcher.close(io);
    launcher.createDir(io, "backups", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const backups = try subdir(io, launcher, "backups");
    defer backups.close(io);
    const dest = try gpa.print("{d}-{s}", .{ request.timestamp_ms, row.name });
    defer gpa.free(dest);
    const stage = try gpa.print(".partial-{d}", .{request.timestamp_ms});
    defer gpa.free(stage);
    try backups.createDir(io, stage, .default_dir);
    errdefer backups.deleteTree(io, stage) catch |err| std.log.warn("backup cleanup {s}: {t}", .{ stage, err });
    {
        const temp = try subdir(io, backups, stage);
        defer temp.close(io);
        const buffer = try gpa.alloc(u8, 128 * 1024);
        defer gpa.free(buffer);
        _ = try walk(io, world, .{ .dir = temp, .buffer = buffer, .excluded = (try temp.stat(io)).inode }, 0);
        if (!try worldExists(io, temp)) return error.Changed;
    }
    try backups.renamePreserve(stage, backups, dest, io);
}

const testing = std.testing;

test "mod toggle preserves conflicts and rejects stale entries" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loc: Location = .{ .root = try temp.dir.realPathFileAlloc(io, ".", a), .view = .mods };
    try testing.expectEqual(0, (try scan(a, io, loc)).len);
    try temp.dir.createDirPath(io, "mods/fake.jar");
    try temp.dir.writeFile(io, .{ .sub_path = "mods/a.JAR", .data = "mod" });
    try temp.dir.writeFile(io, .{ .sub_path = "mods/b.disabled", .data = "" });
    const rows = try scan(a, io, loc);
    try testing.expectEqual(1, rows.len);
    const row = rows[0];
    try toggle(testing.allocator, io, loc.root, row);
    const disabled = (try scan(a, io, loc))[0];
    try testing.expectEqual(Kind.disabled, disabled.kind);
    try toggle(testing.allocator, io, loc.root, disabled);
    try temp.dir.writeFile(io, .{ .sub_path = "mods/a.JAR.disabled", .data = "keep" });
    try testing.expectError(error.PathAlreadyExists, toggle(testing.allocator, io, loc.root, row));
    try testing.expectEqualStrings("keep", try temp.dir.readFileAlloc(io, "mods/a.JAR.disabled", a, .limited(16)));
    try temp.dir.writeFile(io, .{ .sub_path = "mods/a.JAR", .data = "changed" });
    try testing.expectError(error.Changed, toggle(testing.allocator, io, loc.root, row));
}

test "world scan requires level.dat and backup publishes a complete non-replacing tree" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    try temp.dir.createDirPath(io, "saves/not-world/level.dat");
    try temp.dir.createDirPath(io, "saves/世界/region");
    try temp.dir.writeFile(io, .{ .sub_path = "saves/世界/level.dat", .data = "abc" });
    try temp.dir.writeFile(io, .{ .sub_path = "saves/世界/region/chunk", .data = "xyz" });
    const rows = try scan(a, io, .{ .root = root, .view = .worlds });
    try testing.expectEqual(1, rows.len);
    try testing.expectEqual(6, rows[0].size);
    const request: Backup = .{ .root = root, .launcher = root, .timestamp_ms = 123 };
    try backup(testing.allocator, io, request, rows[0]);
    try testing.expectError(error.PathAlreadyExists, backup(testing.allocator, io, request, rows[0]));
    try testing.expectEqualStrings("xyz", try temp.dir.readFileAlloc(io, "backups/123-世界/region/chunk", a, .limited(16)));
    try testing.expectError(error.FileNotFound, temp.dir.statFile(io, "backups/.partial-123", .{}));
}

test "navigation stays beneath the root, sorts and locates nested entries" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    try temp.dir.createDirPath(io, "a/b");
    try temp.dir.writeFile(io, .{ .sub_path = "a/b/Z", .data = "1" });
    try temp.dir.writeFile(io, .{ .sub_path = "a/b/a", .data = "12" });
    const loc: Location = .{ .root = root, .view = .files, .relative = "a/b" };
    const rows = try scan(a, io, loc);
    sort(rows, .{ .field = .modified, .direction = .gt });
    try testing.expect(rows[0].modified.nanoseconds >= rows[1].modified.nanoseconds);
    sort(rows, .{});
    try testing.expectEqualStrings("a", rows[0].name);
    sort(rows, .{ .field = .size });
    try testing.expectEqualStrings("Z", rows[0].name);
    try testing.expectEqualStrings(try Dir.path.join(a, &.{ root, "a", "b", "Z" }), try locate(a, io, loc, rows[0]));
    for ([_][]const u8{ "..", "a/..", "a/../b", "a\\b", "C:", "/", "a/. " }) |bad| {
        try testing.expectError(error.InvalidName, scan(a, io, .{ .root = root, .view = .files, .relative = bad }));
    }
}

test "links cannot escape the game directory or be copied into backups" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    try temp.dir.createDirPath(io, "game/saves/demo");
    try temp.dir.createDirPath(io, "outside");
    try temp.dir.writeFile(io, .{ .sub_path = "game/saves/demo/level.dat", .data = "abc" });
    const outside = try Dir.path.join(a, &.{ root, "outside" });
    temp.dir.symLink(io, outside, "game/saves/demo/unsafe", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const game = try Dir.path.join(a, &.{ root, "game" });
    const worlds = try scan(a, io, .{ .root = game, .view = .worlds });
    try testing.expectEqual(1, worlds.len);
    try testing.expectError(error.UnsafeEntry, scan(a, io, .{ .root = game, .view = .files, .relative = "saves/demo/unsafe" }));
    try testing.expectError(error.UnsafeEntry, backup(a, io, .{ .root = game, .launcher = root, .timestamp_ms = 1 }, worlds[0]));
    try testing.expectError(error.FileNotFound, temp.dir.statFile(io, "backups/.partial-1", .{}));
}
