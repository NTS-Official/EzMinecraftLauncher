const std = @import("std");
const mcl = @import("emcl");

pub const AccountEdit = union(enum) {
    add: []const u8,
    rename: struct { index: usize, name: []const u8 },
    remove: usize,
    select: usize,
};

/// Edits allocator-owned names in memory. Account indices refer to the current list.
/// Adding leaves the selection alone; deleting the selected account picks the first
/// remaining valid name, or clears the selection. On error both fields are unchanged.
pub fn editAccount(gpa: std.mem.Allocator, auth: *mcl.config.Auth, edit: AccountEdit) !void {
    const names = auth.offline_usernames;
    const selected = auth.selected_offline_username;
    switch (edit) {
        .add => |name| {
            if (blankUsername(name)) return error.EmptyUsername;
            if (hasUsername(names, name)) return error.DuplicateUsername;

            const grown = try gpa.alloc([]const u8, names.len + 1);
            errdefer gpa.free(grown);
            @memcpy(grown[0..names.len], names);
            grown[names.len] = try gpa.dupe(u8, name);
            gpa.free(names);
            auth.offline_usernames = grown;
        },
        .rename => |rename| {
            if (rename.index >= names.len) return error.InvalidAccountIndex;
            if (blankUsername(rename.name)) return error.EmptyUsername;
            const old = names[rename.index];
            if (std.mem.eql(u8, old, rename.name)) return;
            if (hasUsername(names, rename.name) or std.mem.eql(u8, selected, rename.name))
                return error.DuplicateUsername;

            const renamed = try gpa.dupe([]const u8, names);
            errdefer gpa.free(renamed);
            renamed[rename.index] = try gpa.dupe(u8, rename.name);
            errdefer gpa.free(renamed[rename.index]);
            if (std.mem.eql(u8, old, selected) and !hasUsername(renamed, old)) {
                try setSelected(gpa, auth, renamed[rename.index]);
            }
            gpa.free(old);
            gpa.free(names);
            auth.offline_usernames = renamed;
        },
        .remove => |index| {
            if (index >= names.len) return error.InvalidAccountIndex;
            const remaining = try gpa.alloc([]const u8, names.len - 1);
            errdefer gpa.free(remaining);
            @memcpy(remaining[0..index], names[0..index]);
            @memcpy(remaining[index..], names[index + 1 ..]);
            const removed = names[index];
            if (std.mem.eql(u8, removed, selected) and !hasUsername(remaining, selected)) {
                const next = for (remaining) |name| {
                    if (!blankUsername(name)) break name;
                } else "";
                try setSelected(gpa, auth, next);
            }
            gpa.free(removed);
            gpa.free(names);
            auth.offline_usernames = remaining;
        },
        .select => |index| {
            if (index >= names.len) return error.InvalidAccountIndex;
            if (blankUsername(names[index])) return error.EmptyUsername;
            try setSelected(gpa, auth, names[index]);
        },
    }
}

/// Appends a legacy selection that is absent from the list. Call before exposing
/// list indices. Empty selections and already-listed names are left alone.
pub fn includeSelected(gpa: std.mem.Allocator, auth: *mcl.config.Auth) !void {
    const selected = auth.selected_offline_username;
    if (blankUsername(selected) or hasUsername(auth.offline_usernames, selected)) return;
    try editAccount(gpa, auth, .{ .add = selected });
}

fn blankUsername(name: []const u8) bool {
    return std.mem.trim(u8, name, &std.ascii.whitespace).len == 0;
}

fn hasUsername(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    return false;
}

fn setSelected(gpa: std.mem.Allocator, auth: *mcl.config.Auth, name: []const u8) !void {
    if (std.mem.eql(u8, auth.selected_offline_username, name)) return;
    const owned = try gpa.dupe(u8, name);
    gpa.free(auth.selected_offline_username);
    auth.selected_offline_username = owned;
}

pub const Option = enum { name, memory, java, assets, resolution, jvm };
pub const Change = union(Option) {
    name: []const u8,
    memory: u32,
    java: []const u8,
    assets: bool,
    resolution: usize,
    jvm: []const u8,
};

/// Saves one option for one instance. The caller owns the instance strings with
/// gpa; replacement strings are copied before saving, including aliased inputs.
/// A save error leaves the in-memory instance untouched.
pub fn saveOption(gpa: std.mem.Allocator, store: *const mcl.instances.Store, instance: *mcl.instances.Instance, change: Change) !void {
    switch (change) {
        .resolution => return error.Unsupported,
        inline else => |value, option| {
            const field = comptime switch (option) {
                .name => "name",
                .memory => "memory_mb",
                .java => "java_path",
                .assets => "check_assets",
                .jvm => "jvm_args",
                .resolution => @compileError("resolution has no instance field"),
            };
            const owns_string = @TypeOf(value) == []const u8;
            var next = instance.*;
            @field(next, field) = if (owns_string) try gpa.dupe(u8, value) else value;
            errdefer if (owns_string) gpa.free(@field(next, field));
            try store.save(gpa, &next);
            if (owns_string) gpa.free(@field(instance.*, field));
            @field(instance.*, field) = @field(next, field);
        },
    }
}

const testing = std.testing;

test "account edits keep the selection through unrelated changes and selected renames" {
    const gpa = testing.allocator;
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    const auth = &config.auth;

    try editAccount(gpa, auth, .{ .add = "Alex" });
    try editAccount(gpa, auth, .{ .select = 0 });
    try editAccount(gpa, auth, .{ .add = "Steve" });
    try editAccount(gpa, auth, .{ .rename = .{ .index = 1, .name = "Sam" } });
    try editAccount(gpa, auth, .{ .remove = 1 });
    try testing.expectEqualStrings("Alex", auth.selected_offline_username);

    try editAccount(gpa, auth, .{ .rename = .{ .index = 0, .name = auth.offline_usernames[0][1..] } });
    try testing.expectEqualStrings("lex", auth.selected_offline_username);
    try testing.expectEqualStrings("lex", auth.offline_usernames[0]);
}

test "removing the selected account falls back and removing the last clears selection" {
    const gpa = testing.allocator;
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    const auth = &config.auth;

    try editAccount(gpa, auth, .{ .add = "Alex" });
    try editAccount(gpa, auth, .{ .add = "Steve" });
    try editAccount(gpa, auth, .{ .select = 1 });
    try editAccount(gpa, auth, .{ .remove = 1 });
    try testing.expectEqualStrings("Alex", auth.selected_offline_username);
    try editAccount(gpa, auth, .{ .remove = 0 });
    try testing.expectEqual(@as(usize, 0), auth.offline_usernames.len);
    try testing.expectEqualStrings("", auth.selected_offline_username);
}

test "legacy selection remains selected and is included exactly once" {
    const gpa = testing.allocator;
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    const auth = &config.auth;
    auth.selected_offline_username = try gpa.dupe(u8, "Legacy");

    try editAccount(gpa, auth, .{ .add = "Alex" });
    try testing.expectError(error.DuplicateUsername, editAccount(gpa, auth, .{ .rename = .{ .index = 0, .name = "Legacy" } }));
    try includeSelected(gpa, auth);
    try includeSelected(gpa, auth);
    try testing.expectEqual(@as(usize, 2), auth.offline_usernames.len);
    try testing.expectEqualStrings("Legacy", auth.offline_usernames[1]);
    try testing.expectEqualStrings("Legacy", auth.selected_offline_username);
}

test "invalid account edits leave the list and selection untouched" {
    const gpa = testing.allocator;
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    const auth = &config.auth;
    try editAccount(gpa, auth, .{ .add = "Alex" });
    try editAccount(gpa, auth, .{ .select = 0 });
    try editAccount(gpa, auth, .{ .add = "Steve" });

    try testing.expectError(error.EmptyUsername, editAccount(gpa, auth, .{ .add = " \t" }));
    try testing.expectError(error.EmptyUsername, editAccount(gpa, auth, .{ .rename = .{ .index = 0, .name = "" } }));
    try testing.expectError(error.DuplicateUsername, editAccount(gpa, auth, .{ .add = "Steve" }));
    try testing.expectError(error.DuplicateUsername, editAccount(gpa, auth, .{ .rename = .{ .index = 0, .name = "Steve" } }));
    try testing.expectError(error.InvalidAccountIndex, editAccount(gpa, auth, .{ .select = 2 }));
    try testing.expectError(error.InvalidAccountIndex, editAccount(gpa, auth, .{ .remove = 2 }));
    try testing.expectError(error.InvalidAccountIndex, editAccount(gpa, auth, .{ .rename = .{ .index = 2, .name = "Sam" } }));
    try testing.expectEqual(@as(usize, 2), auth.offline_usernames.len);
    try testing.expectEqualStrings("Alex", auth.offline_usernames[0]);
    try testing.expectEqualStrings("Alex", auth.selected_offline_username);
}

test "an allocation failure while changing selection preserves both account fields" {
    const gpa = testing.allocator;
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    const auth = &config.auth;
    try editAccount(gpa, auth, .{ .add = "Alex" });
    try editAccount(gpa, auth, .{ .add = "Steve" });
    try editAccount(gpa, auth, .{ .select = 0 });

    var rename_allocator = testing.FailingAllocator.init(gpa, .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, editAccount(rename_allocator.allocator(), auth, .{ .rename = .{ .index = 0, .name = "Sam" } }));
    var remove_allocator = testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, editAccount(remove_allocator.allocator(), auth, .{ .remove = 0 }));
    try testing.expectEqual(@as(usize, 2), auth.offline_usernames.len);
    try testing.expectEqualStrings("Alex", auth.offline_usernames[0]);
    try testing.expectEqualStrings("Alex", auth.selected_offline_username);
}

test "each saved option changes only its target field after reload" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &path_buf);
    var store = try mcl.instances.Store.init(gpa, path_buf[0..len]);
    defer store.deinit();
    var instance = try store.create(gpa, "Original", "26.3");
    defer instance.deinit(gpa);

    const changes: []const Change = &.{
        .{ .name = instance.name[1..] }, .{ .memory = 4096 }, .{ .java = "custom-java" },
        .{ .assets = false },            .{ .jvm = "-ea" },   .{ .java = "" },
    };
    var expected = instance;
    for (changes) |change| {
        switch (change) {
            .name => expected.name = "riginal",
            .memory => |value| expected.memory_mb = value,
            .java => |value| expected.java_path = value,
            .assets => |value| expected.check_assets = value,
            .jvm => |value| expected.jvm_args = value,
            .resolution => return error.UnexpectedResolution,
        }
        try saveOption(gpa, &store, &instance, change);
        var loaded = try store.load(gpa, instance.id);
        defer loaded.deinit(gpa);
        try testing.expectEqualDeep(expected, instance);
        try testing.expectEqualDeep(expected, loaded);
    }
}

test "a rejected resolution or disk write leaves the instance unchanged" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &path_buf);
    var store = try mcl.instances.Store.init(gpa, path_buf[0..len]);
    defer store.deinit();
    var instance = try store.create(gpa, "Original", "26.3");
    defer instance.deinit(gpa);
    try testing.expectError(error.Unsupported, saveOption(gpa, &store, &instance, .{ .resolution = 1 }));

    // A directory at the temporary file's path blocks the write before replacement.
    const blocking = try std.Io.Dir.path.join(gpa, &.{ store.root, instance.id, "instance.json.tmp" });
    defer gpa.free(blocking);
    try std.Io.Dir.cwd().createDir(testing.io, blocking, .default_dir);
    if (saveOption(gpa, &store, &instance, .{ .name = "Changed" })) |_| {
        return error.ExpectedSaveFailure;
    } else |err| switch (err) {
        error.AccessDenied, error.IsDir => {},
        else => return err,
    }
    var loaded = try store.load(gpa, instance.id);
    defer loaded.deinit(gpa);
    try testing.expectEqualStrings("Original", instance.name);
    try testing.expectEqualDeep(instance, loaded);
}

/// Publish the new account list only after the existing launcher.toml writer succeeds.
/// Other sections are borrowed and never copied or freed by this edit.
pub fn saveAccount(gpa: std.mem.Allocator, config: *mcl.config.Config, path: []const u8, edit: AccountEdit) !void {
    var staged: mcl.config.Config = .{};
    defer staged.deinit(gpa);
    const previous = config.auth;
    const names = try gpa.alloc([]const u8, previous.offline_usernames.len);
    @memset(names, "");
    staged.auth.offline_usernames = names;
    for (names, previous.offline_usernames) |*dst, name| dst.* = try gpa.dupe(u8, name);
    staged.auth.selected_offline_username = try gpa.dupe(u8, previous.selected_offline_username);
    staged.auth.mode = previous.mode;
    staged.auth.dont_bother_me_pls = previous.dont_bother_me_pls;
    try editAccount(gpa, &staged.auth, edit);
    var candidate = config.*;
    candidate.auth = staged.auth;
    try mcl.config.save(gpa, candidate, path);
    std.mem.swap(mcl.config.Auth, &config.auth, &staged.auth);
}

test "editing an account survives a TOML reload and a failed save retains the previous selection" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const path = try mcl.config.configPath(gpa, buf[0..n]);
    defer gpa.free(path);
    var config: mcl.config.Config = .{};
    defer config.deinit(gpa);
    try saveAccount(gpa, &config, path, .{ .add = "Alex" });
    try saveAccount(gpa, &config, path, .{ .select = 0 });
    try saveAccount(gpa, &config, path, .{ .rename = .{ .index = 0, .name = "TestUser" } });
    var restored = try mcl.config.load(gpa, path);
    defer restored.deinit(gpa);
    try testing.expectEqualDeep(config.auth, restored.auth);
    const bad_path = try mcl.config.configPath(gpa, path); // A regular file cannot be the parent directory.
    defer gpa.free(bad_path);
    if (saveAccount(gpa, &config, bad_path, .{ .remove = 0 })) return error.ExpectedWriteFailure else |err| try testing.expect(err != error.OutOfMemory);
    try testing.expectEqualDeep(restored.auth, config.auth);
}
