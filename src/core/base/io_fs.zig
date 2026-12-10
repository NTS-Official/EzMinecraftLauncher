//! Small blocking filesystem adapter for core services.
//!
//! Zig 0.17 makes the I/O implementation explicit. Keeping the `std.Io`
//! argument here preserves a compact, platform-neutral filesystem API for the
//! core while the process host supplies the actual I/O implementation.

const std = @import("std");
const core_io = @import("io.zig");

pub const File = struct {
    raw: std.Io.File,

    pub fn close(self: File) void {
        self.raw.close(core_io.get());
    }

    pub fn writeAll(self: File, bytes: []const u8) !void {
        try self.raw.writeStreamingAll(core_io.get(), bytes);
    }

    pub fn sync(self: File) !void {
        try self.raw.sync(core_io.get());
    }

    pub fn stat(self: File) !std.Io.File.Stat {
        return self.raw.stat(core_io.get());
    }

    pub fn reader(self: File, buffer: []u8) std.Io.File.Reader {
        return self.raw.reader(core_io.get(), buffer);
    }

    pub fn writer(self: File, buffer: []u8) std.Io.File.Writer {
        return self.raw.writer(core_io.get(), buffer);
    }

    pub fn getEndPos(self: File) !u64 {
        return (try self.stat()).size;
    }

    pub fn seekTo(self: File, offset: u64) !void {
        var buffer: [0]u8 = .{};
        var file_writer = self.raw.writerStreaming(core_io.get(), &buffer);
        try file_writer.seekTo(offset);
    }

    pub fn readToEndAlloc(self: File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
        return self.readRangeAlloc(allocator, 0, max_bytes);
    }

    pub fn readRangeAlloc(self: File, allocator: std.mem.Allocator, offset: u64, max_bytes: usize) ![]u8 {
        var buffer: [4096]u8 = undefined;
        var file_reader = self.raw.reader(core_io.get(), &buffer);
        try file_reader.seekTo(offset);
        return file_reader.interface.allocRemaining(allocator, .limited(max_bytes));
    }
};

pub const Dir = struct {
    raw: std.Io.Dir,

    pub fn fromRaw(raw: std.Io.Dir) Dir {
        return .{ .raw = raw };
    }

    pub fn close(self: Dir) void {
        self.raw.close(core_io.get());
    }

    pub fn openDir(self: Dir, path: []const u8, options: std.Io.Dir.OpenOptions) !Dir {
        return .{ .raw = try self.raw.openDir(core_io.get(), path, options) };
    }

    pub fn openFile(self: Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) !File {
        return .{ .raw = try self.raw.openFile(core_io.get(), path, options) };
    }

    pub fn createFile(self: Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) !File {
        return .{ .raw = try self.raw.createFile(core_io.get(), path, options) };
    }

    pub fn makePath(self: Dir, path: []const u8) !void {
        try self.raw.createDirPath(core_io.get(), path);
    }

    pub fn makeDir(self: Dir, path: []const u8) !void {
        try self.raw.createDir(core_io.get(), path, .default_dir);
    }

    pub fn writeFile(self: Dir, options: std.Io.Dir.WriteFileOptions) !void {
        try self.raw.writeFile(core_io.get(), options);
    }

    pub fn deleteFile(self: Dir, path: []const u8) !void {
        try self.raw.deleteFile(core_io.get(), path);
    }

    pub fn deleteTree(self: Dir, path: []const u8) !void {
        try self.raw.deleteTree(core_io.get(), path);
    }

    pub fn rename(self: Dir, old_path: []const u8, new_path: []const u8) !void {
        if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
            return std.Io.Dir.renameAbsolute(old_path, new_path, core_io.get());
        }
        return self.raw.rename(old_path, std.Io.Dir.cwd(), new_path, core_io.get());
    }

    pub fn copyFile(self: Dir, old_path: []const u8, dest_dir: Dir, new_path: []const u8, options: std.Io.Dir.CopyFileOptions) !void {
        try self.raw.copyFile(old_path, dest_dir.raw, new_path, core_io.get(), options);
    }

    pub fn statFile(self: Dir, path: []const u8) !std.Io.File.Stat {
        return self.raw.statFile(core_io.get(), path, .{});
    }

    pub fn readFileAlloc(self: Dir, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
        return self.raw.readFileAlloc(core_io.get(), path, allocator, .limited(max_bytes));
    }

    pub fn iterate(self: Dir) Iterator {
        return .{ .raw = self.raw.iterate() };
    }

    pub fn walk(self: Dir, allocator: std.mem.Allocator) !Walker {
        return .{ .raw = try self.raw.walk(allocator) };
    }

    pub fn realpathAlloc(self: Dir, allocator: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.raw.realPath(core_io.get(), &buffer);
        if (sub_path.len == 0 or std.mem.eql(u8, sub_path, ".")) return allocator.dupe(u8, buffer[0..len]);
        return std.fs.path.join(allocator, &.{ buffer[0..len], sub_path });
    }
};

pub const Iterator = struct {
    raw: std.Io.Dir.Iterator,

    pub fn next(self: *Iterator) !?std.Io.Dir.Entry {
        return self.raw.next(core_io.get());
    }
};

pub const Walker = struct {
    raw: std.Io.Dir.Walker,

    pub fn next(self: *Walker) !?std.Io.Dir.Walker.Entry {
        return self.raw.next(core_io.get());
    }

    pub fn deinit(self: *Walker) void {
        self.raw.deinit();
    }
};

pub fn cwd() Dir {
    return .{ .raw = std.Io.Dir.cwd() };
}

pub fn openDirAbsolute(path: []const u8, options: std.Io.Dir.OpenOptions) !Dir {
    return .{ .raw = try std.Io.Dir.openDirAbsolute(core_io.get(), path, options) };
}

pub fn createFileAbsolute(path: []const u8, options: std.Io.Dir.CreateFileOptions) !File {
    return .{ .raw = try std.Io.Dir.createFileAbsolute(core_io.get(), path, options) };
}

test "core filesystem adapter opens, writes, stats and reads a temporary file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = Dir.fromRaw(tmp.dir);
    {
        var file = try dir.createFile("adapter.txt", .{ .truncate = true });
        defer file.close();
        try file.writeAll("adapter");
        try file.sync();
    }

    const data = try dir.readFileAlloc(allocator, "adapter.txt", 64);
    defer allocator.free(data);
    try std.testing.expectEqualStrings("adapter", data);
    try std.testing.expectEqual(@as(u64, 7), (try dir.statFile("adapter.txt")).size);
}

// Keep the adapter's public types tied directly to std.Io, without leaking any
// platform-specific handles to callers.
comptime {
    _ = std.Io.Dir.max_path_bytes;
}
