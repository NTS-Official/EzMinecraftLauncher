//! `${...}` substitution for JVM and game argument lists.
//!
//! Prism applies the same pass in two places
//! (`MinecraftInstance::getVariables()` builds the map, then every argument
//! goes through `replaceTokensIn()`), so a single `Variables` struct that both
//! the command builder and the UI can fill in covers it.

const std = @import("std");

pub const Error = error{
    UnknownVariable,
};

pub const Variables = struct {
    auth_player_name: []const u8 = "",
    auth_uuid: []const u8 = "",
    auth_access_token: []const u8 = "0",
    auth_session: []const u8 = "",
    auth_xuid: []const u8 = "",
    user_type: []const u8 = "legacy",
    user_properties: []const u8 = "{}",
    clientid: []const u8 = "",

    version_name: []const u8 = "",
    version_type: []const u8 = "release",
    profile_name: []const u8 = "",

    game_directory: []const u8 = "",
    assets_root: []const u8 = "",
    assets_index_name: []const u8 = "",
    game_assets: []const u8 = "",
    library_directory: []const u8 = "",
    natives_directory: []const u8 = "",
    classpath: []const u8 = "",
    classpath_separator: []const u8 = ";",

    launcher_name: []const u8 = "EzMinecraftLauncher",
    launcher_version: []const u8 = "0.1.0",

    /// Looks up a variable by the name used inside `${...}`.
    pub fn lookup(self: Variables, key: []const u8) ?[]const u8 {
        inline for (@typeInfo(Variables).@"struct".field_names) |name| {
            if (std.mem.eql(u8, key, name)) return @field(self, name);
        }
        return null;
    }
};

/// Expands every `${key}` in `input`.
///
/// Unknown keys are left verbatim (this matches Mojang's own JSON, where an
/// unsubstituted placeholder is a loud error rather than a silent blank) and
/// reported through `unknown` when the caller passes it.
pub fn expand(
    allocator: std.mem.Allocator,
    input: []const u8,
    vars: Variables,
    unknown: ?*std.ArrayList([]const u8),
) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const rest = input[i..];
        const start = std.mem.find(u8, rest, "${") orelse {
            try out.appendSlice(allocator, rest);
            break;
        };
        try out.appendSlice(allocator, rest[0..start]);

        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, '}') orelse {
            // Unterminated placeholder: keep the remainder verbatim.
            try out.appendSlice(allocator, rest[start..]);
            break;
        };
        const key = after[0..end];

        if (vars.lookup(key)) |value| {
            try out.appendSlice(allocator, value);
        } else {
            if (unknown) |list| {
                try list.ensureUnusedCapacity(allocator, 1);
                list.appendAssumeCapacity(try allocator.dupe(u8, key));
            }
            try out.appendSlice(allocator, rest[start .. start + 2 + end + 1]);
        }

        i += start + 2 + end + 1;
    }

    return out.toOwnedSlice(allocator);
}

/// Expands a list of arguments, returning a newly allocated list of owned
/// strings. Call `freeAll` with the same allocator to release it.
pub fn expandAll(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    vars: Variables,
    unknown: ?*std.ArrayList([]const u8),
) !std.ArrayList([]const u8) {
    var out = try std.ArrayList([]const u8).initCapacity(allocator, args.len);
    errdefer freeAll(allocator, &out);
    for (args) |arg| {
        out.appendAssumeCapacity(try expand(allocator, arg, vars, unknown));
    }
    return out;
}

pub fn freeAll(allocator: std.mem.Allocator, args: *std.ArrayList([]const u8)) void {
    for (args.items) |arg| allocator.free(arg);
    args.deinit(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "expand substitutes known variables" {
    const a = std.testing.allocator;
    var vars = Variables{};
    vars.auth_player_name = "Notch";
    vars.version_name = "26.3";
    vars.natives_directory = "C:\\mc\\versions\\26.3\\natives";

    const out = try expand(a, "-Djava.library.path=${natives_directory}", vars, null);
    defer a.free(out);
    try std.testing.expectEqualStrings(
        "-Djava.library.path=C:\\mc\\versions\\26.3\\natives",
        out,
    );

    const out2 = try expand(a, "${auth_player_name}-${version_name}", vars, null);
    defer a.free(out2);
    try std.testing.expectEqualStrings("Notch-26.3", out2);

    const out3 = try expand(a, "--username", vars, null);
    defer a.free(out3);
    try std.testing.expectEqualStrings("--username", out3);
}

test "expand leaves unknown placeholders verbatim and reports them" {
    const a = std.testing.allocator;
    var unknown = std.ArrayList([]const u8).empty;
    defer {
        for (unknown.items) |k| a.free(k);
        unknown.deinit(a);
    }

    const out = try expand(a, "--wid ${mystery_var}", .{}, &unknown);
    defer a.free(out);
    try std.testing.expectEqualStrings("--wid ${mystery_var}", out);
    try std.testing.expectEqual(@as(usize, 1), unknown.items.len);
    try std.testing.expectEqualStrings("mystery_var", unknown.items[0]);
}

test "expand handles unterminated and duplicate placeholders" {
    const a = std.testing.allocator;
    var vars = Variables{};
    vars.assets_index_name = "34";

    const broken = try expand(a, "abc${oops", vars, null);
    defer a.free(broken);
    try std.testing.expectEqualStrings("abc${oops", broken);

    const twice = try expand(a, "${assets_index_name}/${assets_index_name}", vars, null);
    defer a.free(twice);
    try std.testing.expectEqualStrings("34/34", twice);
}

test "expandAll expands every argument" {
    const a = std.testing.allocator;
    var vars = Variables{};
    vars.auth_player_name = "Steve";
    vars.game_directory = "C:\\mc";

    const input = [_][]const u8{
        "--username",
        "${auth_player_name}",
        "--gameDir",
        "${game_directory}",
    };
    var out = try expandAll(a, &input, vars, null);
    defer freeAll(a, &out);

    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("Steve", out.items[1]);
    try std.testing.expectEqualStrings("C:\\mc", out.items[3]);
}

test "classpath separator is a semicolon on Windows" {
    const vars = Variables{};
    try std.testing.expectEqualStrings(";", vars.classpath_separator);
    try std.testing.expect(vars.lookup("classpath_separator") != null);
    try std.testing.expect(vars.lookup("nonexistent") == null);
}

fn expandWithUnknown(allocator: std.mem.Allocator) !void {
    var unknown: std.ArrayList([]const u8) = .empty;
    defer freeAll(allocator, &unknown);
    var expanded = try expandAll(allocator, &.{ "${auth_session}", "${path}" }, .{ .auth_session = "session" }, &unknown);
    defer freeAll(allocator, &expanded);
    try std.testing.expectEqualStrings("session", expanded.items[0]);
    try std.testing.expectEqualStrings("${path}", expanded.items[1]);
    try std.testing.expectEqualStrings("path", unknown.items[0]);
}

test "partial argument expansion releases owned strings on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, expandWithUnknown, .{});
}
