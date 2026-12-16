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
    resolution: ?[2]u16,
    jvm: []const u8,
};

const Instance = mcl.instances.Instance;
const all_options = std.enums.values(Option);
const exchange_version = 1;
pub const exchange_limit = 32 * 1024;

fn optionField(comptime option: Option) []const u8 {
    return switch (option) {
        .name => "name",
        .memory => "memory_mb",
        .java => "java_path",
        .assets => "check_assets",
        .resolution => "resolution",
        .jvm => "jvm_args",
    };
}

pub fn parseResolution(text: []const u8) ![2]u16 {
    const separator = std.mem.findAny(u8, text, "xX") orelse std.mem.find(u8, text, "×") orelse return error.InvalidResolution;
    const skip: usize = if (text[separator] == 'x' or text[separator] == 'X') 1 else "×".len;
    var size: [2]u16 = undefined;
    for ([_][]const u8{ text[0..separator], text[separator + skip ..] }, &size) |part, *dimension| {
        const digits = std.mem.trim(u8, part, " \t");
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidResolution;
        dimension.* = std.fmt.parseInt(u16, digits, 10) catch return error.InvalidResolution;
    }
    try mcl.instances.validateResolution(size);
    return size;
}

/// Copy aliased strings before writing. Publish all edits together after one successful save.
pub fn saveOption(gpa: std.mem.Allocator, store: *const mcl.instances.Store, instance: *Instance, change: Change) !void {
    try saveChanges(gpa, store, instance, &.{change});
}

fn saveChanges(gpa: std.mem.Allocator, store: *const mcl.instances.Store, instance: *Instance, changes: []const Change) !void {
    var next = instance.*;
    var owned: [all_options.len][]const u8 = undefined;
    var count: usize = 0;
    errdefer for (owned[0..count]) |s| gpa.free(s);
    var seen: [all_options.len]bool = @splat(false);
    for (changes) |change| switch (change) {
        inline else => |value, option| {
            if (seen[@backingInt(option)]) return error.InvalidSelection;
            seen[@backingInt(option)] = true;
            const field = comptime optionField(option);
            if (option == .resolution) if (value) |size| try mcl.instances.validateResolution(size);
            if (@TypeOf(value) == []const u8) {
                owned[count] = try gpa.dupe(u8, value);
                @field(next, field) = owned[count];
                count += 1;
            } else @field(next, field) = value;
        },
    };
    try store.save(gpa, &next);
    for (changes) |change| switch (change) {
        inline else => |value, option| if (@TypeOf(value) == []const u8) gpa.free(@field(instance.*, optionField(option))),
    };
    instance.* = next;
}

/// The modal owns its preview by value. No slices into clipboard memory survive parsing.
pub const Exchange = struct {
    options: [all_options.len]Option = all_options[0..all_options.len].*,
    len: usize = all_options.len,
    review: bool = false,
    review_lines: usize = 0,
    name: [256]u8 = @splat(0),
    java: [4096]u8 = @splat(0),
    jvm: [256]u8 = @splat(0),
    memory: u32 = 0,
    assets: bool = true,
    resolution: ?[2]u16 = null,
};

pub fn sensitive(option: Option) bool {
    return option == .java or option == .jvm;
}

pub fn preview(exchange: *const Exchange) Instance {
    return .{
        .id = "",
        .version_id = "",
        .name = std.mem.sliceTo(&exchange.name, 0),
        .java_path = std.mem.sliceTo(&exchange.java, 0),
        .jvm_args = std.mem.sliceTo(&exchange.jvm, 0),
        .memory_mb = exchange.memory,
        .check_assets = exchange.assets,
        .resolution = exchange.resolution,
    };
}

/// Only the versioned option vocabulary crosses the clipboard boundary.
pub fn encodeSettings(gpa: std.mem.Allocator, instance: *const Instance, selected: []const bool) ![]u8 {
    if (selected.len != all_options.len or std.mem.findScalar(bool, selected, true) == null) return error.InvalidSelection;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("version");
    try json.write(exchange_version);
    try json.objectField("settings");
    try json.beginObject();
    inline for (all_options, 0..) |option, i| {
        if (selected[i]) {
            try json.objectField(@tagName(option));
            try json.write(@field(instance.*, optionField(option)));
        }
    }
    try json.endObject();
    try json.endObject();
    return out.toOwnedSlice();
}

pub fn decodeSettings(gpa: std.mem.Allocator, instance: *const Instance, input: []const u8) !Exchange {
    if (input.len > exchange_limit) return error.InvalidSettings;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, input, .{});
    defer parsed.deinit();
    if (parsed.value != .object or parsed.value.object.count() != 2) return error.InvalidSettings;
    const version = parsed.value.object.get("version") orelse return error.InvalidSettings;
    if (version != .integer or version.integer != exchange_version) return error.InvalidSettings;
    const settings = parsed.value.object.get("settings") orelse return error.InvalidSettings;
    if (settings != .object or settings.object.count() == 0) return error.InvalidSettings;
    var result: Exchange = .{ .len = 0 };
    var found: usize = 0;
    inline for (all_options) |option| {
        if (settings.object.get(@tagName(option))) |value| {
            found += 1;
            switch (option) {
                .name, .java, .jvm => {
                    const buf = &@field(result, @tagName(option));
                    if (value != .string or value.string.len > buf.len) return error.InvalidSettings;
                    for (value.string) |c| if (std.ascii.isControl(c)) return error.InvalidSettings;
                    if (option == .name and std.mem.trim(u8, value.string, " ").len == 0) return error.InvalidSettings;
                    @memcpy(buf[0..value.string.len], value.string);
                },
                .assets => result.assets = if (value == .bool) value.bool else return error.InvalidSettings,
                .memory => {
                    if (value != .integer) return error.InvalidSettings;
                    const mb = value.integer;
                    if (mb != 0 and (mb < mcl.config.min_memory_mb or mb > 65536)) return error.InvalidSettings;
                    result.memory = @intCast(mb);
                },
                .resolution => if (value != .null) {
                    if (value != .array or value.array.items.len != 2) return error.InvalidResolution;
                    var size: [2]u16 = undefined;
                    for (value.array.items, &size) |v, *d| {
                        if (v != .integer) return error.InvalidResolution;
                        d.* = std.math.cast(u16, v.integer) orelse return error.InvalidResolution;
                    }
                    try mcl.instances.validateResolution(size);
                    result.resolution = size;
                },
            }
            const field = comptime optionField(option);
            const old = @field(instance.*, field);
            const new = @field(preview(&result), field);
            const same = if (@TypeOf(old) == []const u8) std.mem.eql(u8, old, new) else std.meta.eql(old, new);
            if (!same) {
                result.options[result.len] = option;
                result.len += 1;
            }
        }
    }
    if (found != settings.object.count()) return error.InvalidSettings;
    return result;
}

pub const Selection = struct { exchange: *const Exchange, selected: []const bool };

pub fn saveSettings(gpa: std.mem.Allocator, store: *const mcl.instances.Store, instance: *Instance, selection: Selection) !void {
    const exchange = selection.exchange;
    if (exchange.len > exchange.options.len or selection.selected.len != exchange.len) return error.InvalidSelection;
    const proposed = preview(exchange);
    var changes: [all_options.len]Change = undefined;
    var count: usize = 0;
    for (exchange.options[0..exchange.len], selection.selected) |option, picked| {
        if (!picked) continue;
        if (sensitive(option) and !exchange.review) return error.ConfirmationRequired;
        changes[count] = switch (option) {
            inline else => |key| @unionInit(Change, @tagName(key), @field(proposed, optionField(key))),
        };
        count += 1;
    }
    if (count == 0) return error.InvalidSelection;
    try saveChanges(gpa, store, instance, changes[0..count]);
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
        .{ .name = instance.name[1..] },   .{ .memory = 4096 },     .{ .java = "custom-java" },
        .{ .resolution = .{ 1600, 900 } }, .{ .resolution = null }, .{ .assets = false },
        .{ .jvm = "-ea" },                 .{ .java = "" },
    };
    var expected = instance;
    for (changes) |change| {
        switch (change) {
            .name => expected.name = "riginal",
            .memory => |value| expected.memory_mb = value,
            .java => |value| expected.java_path = value,
            .assets => |value| expected.check_assets = value,
            .jvm => |value| expected.jvm_args = value,
            .resolution => |value| expected.resolution = value,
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
    try testing.expectError(error.InvalidResolution, saveOption(gpa, &store, &instance, .{ .resolution = .{ 319, 720 } }));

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

test "custom resolution parses UI separators and rejects out-of-range or malformed dimensions" {
    try testing.expectEqual([2]u16{ 320, 200 }, try parseResolution("320 × 200"));
    try testing.expectEqual([2]u16{ 16384, 16384 }, try parseResolution("16384X16384"));
    try testing.expectEqual([2]u16{ 1600, 900 }, try parseResolution("1600x900"));
    for ([_][]const u8{ "320x199", "319x200", "16385×200", "320x16385", "400x400x400", "320x", "x200", "1_280x720", "+320x200", "999999x720" }) |bad| try testing.expectError(error.InvalidResolution, parseResolution(bad));
}

test "clipboard export only serializes selected options and preview hides identical values" {
    const gpa = testing.allocator;
    const source: Instance = .{ .id = "private-id", .version_id = "26.3", .name = "测试", .external_path = "secret-dir", .java_path = "unused", .memory_mb = 4096 };
    const json = try encodeSettings(gpa, &source, &.{ true, true, false, false, true, false });
    defer gpa.free(json);
    try testing.expectEqualStrings("{\"version\":1,\"settings\":{\"name\":\"测试\",\"memory\":4096,\"resolution\":null}}", json);
    var target = source;
    target.resolution = .{ 1280, 720 };
    const diff = try decodeSettings(gpa, &target, json);
    try testing.expectEqualSlices(Option, &.{.resolution}, diff.options[0..diff.len]);
    try testing.expectEqual(@as(usize, 0), (try decodeSettings(gpa, &source, json)).len);
}

test "clipboard rejects unknown settings, wrong shapes and invalid limits" {
    const inst: Instance = .{ .name = "Test", .id = "test", .version_id = "26.3" };
    for ([_][]const u8{
        "{\"version\":2,\"settings\":{\"name\":\"OK\"}}",
        "{\"version\":1,\"settings\":{\"external_path\":\"C:\"}}",
        "{\"version\":1,\"settings\":{\"name\":\"test\\u0000\"}}",
        "{\"version\":1,\"settings\":{\"memory\":\"1024\"}}",
        "{\"version\":1,\"settings\":{\"memory\":42}}",
        "{\"version\":1,\"settings\":{\"assets\":1}}",
    }) |json| try testing.expectError(error.InvalidSettings, decodeSettings(testing.allocator, &inst, json));
    try testing.expectError(error.InvalidResolution, decodeSettings(testing.allocator, &inst, "{\"version\":1,\"settings\":{\"resolution\":[320,199]}}"));
}

test "selective import requires confirmation before writing any selected launch settings" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var store = try mcl.instances.Store.init(gpa, buf[0..n]);
    defer store.deinit();
    var target = try store.create(gpa, "Original", "26.3");
    defer target.deinit(gpa);
    const source: Instance = .{ .id = "other", .version_id = "26.1", .name = "Changed", .memory_mb = 4096, .java_path = "runtime", .jvm_args = "-ea", .resolution = .{ 1600, 900 }, .check_assets = false };
    const json = try encodeSettings(gpa, &source, &@as([6]bool, @splat(true)));
    defer gpa.free(json);
    var exchange = try decodeSettings(gpa, &target, json);
    const selection: Selection = .{ .exchange = &exchange, .selected = &.{ true, false, true, false, true, true } };
    try testing.expectError(error.ConfirmationRequired, saveSettings(gpa, &store, &target, selection));
    try testing.expectEqualStrings("Original", target.name);
    exchange.review = true;
    try saveSettings(gpa, &store, &target, selection);
    var loaded = try store.load(gpa, target.id);
    defer loaded.deinit(gpa);
    try testing.expectEqualDeep(target, loaded);
    try testing.expectEqualStrings("Changed", target.name);
    try testing.expectEqualStrings("26.3", target.version_id);
    try testing.expectEqualStrings("runtime", target.java_path);
    try testing.expectEqualStrings("-ea", target.jvm_args);
    try testing.expectEqual(source.resolution, target.resolution);
    try testing.expectEqual(@as(u32, 0), target.memory_mb);
    try testing.expect(target.check_assets);
}
