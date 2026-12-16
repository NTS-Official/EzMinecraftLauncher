//! Assembling and spawning the java command line.

const std = @import("std");
const args = @import("args.zig");
const core_io = @import("../base/io.zig");

pub const Error = error{
    EmptyClasspath,
    SpawnFailed,
};

pub const Command = struct {
    argv: std.ArrayListUnmanaged([]const u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Command) void {
        for (self.argv.items) |item| self.allocator.free(item);
        self.argv.deinit(self.allocator);
    }

    /// One-line rendering for `--print-command` and for the log pane.
    pub fn render(self: Command, allocator: std.mem.Allocator) ![]const u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(allocator);
        for (self.argv.items, 0..) |item, i| {
            if (i != 0) try out.append(allocator, ' ');
            const needs_quotes = item.len == 0 or std.mem.indexOfAny(u8, item, " \t") != null;
            if (needs_quotes) try out.append(allocator, '"');
            try out.appendSlice(allocator, item);
            if (needs_quotes) try out.append(allocator, '"');
        }
        return out.toOwnedSlice(allocator);
    }
};

/// Joins classpath entries with the platform separator.
pub fn joinClasspath(
    allocator: std.mem.Allocator,
    entries: []const []const u8,
    separator: []const u8,
) ![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    for (entries, 0..) |entry, i| {
        if (i != 0) try out.appendSlice(allocator, separator);
        try out.appendSlice(allocator, entry);
    }
    return out.toOwnedSlice(allocator);
}

/// Builds the full argument vector.
///
/// Order follows Prism's `LaunchProfile`/`MinecraftInstance`:
/// `java`, the version's JVM arguments (which already carry `-cp` and
/// `${classpath}`), the main class, then the game arguments.
pub fn build(
    allocator: std.mem.Allocator,
    java_path: []const u8,
    jvm_args: []const []const u8,
    main_class: []const u8,
    game_args: []const []const u8,
) !Command {
    var command = Command{ .allocator = allocator };
    errdefer command.deinit();

    try command.argv.append(allocator, try allocator.dupe(u8, java_path));
    for (jvm_args) |arg| {
        try command.argv.append(allocator, try allocator.dupe(u8, arg));
    }
    try command.argv.append(allocator, try allocator.dupe(u8, main_class));
    for (game_args) |arg| {
        try command.argv.append(allocator, try allocator.dupe(u8, arg));
    }

    return command;
}

/// Starts the game process and returns immediately.
///
/// CLI launches discard game stdio. Use spawnGame for monitored output.
pub fn spawn(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
) !std.process.Child {
    _ = allocator; // SpawnOptions borrows the argv and cwd slices for the call.
    return spawnGame(argv, cwd, .ignore);
}

pub const Output = enum { ignore, forward };

pub fn spawnGame(argv: []const []const u8, cwd: []const u8, output: Output) !std.process.Child {
    const stream: std.process.SpawnOptions.StdIo = switch (output) {
        .ignore => .ignore,
        .forward => .pipe,
    };
    return std.process.spawn(core_io.get(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = stream,
        .stderr = stream,
        .create_no_window = true,
    });
}

/// `std.process.Child.id` is a Windows process HANDLE, not a pid, so callers
/// must ask the kernel while the child is still running.
pub fn processId(child: *const std.process.Child) u32 {
    if (@import("builtin").target.os.tag != .windows) return 0;
    const handle = child.id orelse return 0;
    return GetProcessId(handle);
}

extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) u32;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "joinClasspath uses the platform separator" {
    const a = std.testing.allocator;
    const entries = [_][]const u8{ "a.jar", "b.jar", "c.jar" };

    const windows = try joinClasspath(a, &entries, ";");
    defer a.free(windows);
    try std.testing.expectEqualStrings("a.jar;b.jar;c.jar", windows);

    const posix = try joinClasspath(a, &entries, ":");
    defer a.free(posix);
    try std.testing.expectEqualStrings("a.jar:b.jar:c.jar", posix);

    const single = try joinClasspath(a, &[_][]const u8{"only.jar"}, ";");
    defer a.free(single);
    try std.testing.expectEqualStrings("only.jar", single);
}

test "build keeps jvm args before the main class and game args after" {
    const a = std.testing.allocator;

    const jvm = [_][]const u8{ "-Xmx2G", "-cp", "a.jar;b.jar" };
    const game = [_][]const u8{ "--username", "Notch" };

    var command = try build(a, "C:\\java\\bin\\javaw.exe", &jvm, "net.minecraft.client.main.Main", &game);
    defer command.deinit();

    try std.testing.expectEqual(@as(usize, 7), command.argv.items.len);
    try std.testing.expectEqualStrings("C:\\java\\bin\\javaw.exe", command.argv.items[0]);
    try std.testing.expectEqualStrings("-Xmx2G", command.argv.items[1]);
    try std.testing.expectEqualStrings("-cp", command.argv.items[2]);
    try std.testing.expectEqualStrings("a.jar;b.jar", command.argv.items[3]);
    try std.testing.expectEqualStrings("net.minecraft.client.main.Main", command.argv.items[4]);
    try std.testing.expectEqualStrings("--username", command.argv.items[5]);
    try std.testing.expectEqualStrings("Notch", command.argv.items[6]);
}

test "render quotes arguments containing spaces" {
    const a = std.testing.allocator;
    const jvm = [_][]const u8{"-Djava.library.path=C:\\my dir\\natives"};
    var command = try build(a, "java", &jvm, "Main", &.{});
    defer command.deinit();

    const text = try command.render(a);
    defer a.free(text);
    try std.testing.expectEqualStrings(
        "java \"-Djava.library.path=C:\\my dir\\natives\" Main",
        text,
    );
}

test "printed commands preserve empty client and XUID arguments" {
    const a = std.testing.allocator;
    var command = try build(a, "java", &.{}, "Main", &.{ "--clientId", "", "--xuid", "" });
    defer command.deinit();
    const rendered = try command.render(a);
    defer a.free(rendered);
    try std.testing.expectEqualStrings("java Main --clientId \"\" --xuid \"\"", rendered);
}

test "args.Variables feeds the classpath separator" {
    var vars = args.Variables{};
    vars.classpath_separator = ";";
    try std.testing.expectEqualStrings(";", vars.lookup("classpath_separator").?);
}
