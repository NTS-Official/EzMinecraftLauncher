//! Modern (1.13+) Minecraft version JSON parsing.
//!
//! Mirrors the semantics of Prism Launcher's `launcher/minecraft/Rule.cpp`,
//! `RuntimeContext.h`, `GradleSpecifier.h` and `Library.cpp`, restricted to
//! what 26.x actually ships:
//!   - only `os.name` rules (values seen: linux / osx / windows)
//!   - no `natives` classifier maps, no `extract` blocks
//!   - natives are ordinary artifacts whose name carries a `natives-<x>`
//!     classifier
//!
//! Slices returned by `parse` point into the arena the caller passes in, so
//! there is no separate deinit: free the arena and everything goes away.

const std = @import("std");
const builtin = @import("builtin");
const jsonz = @import("jsonz");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
    InvalidRule,
};

pub const Os = enum { windows, linux, osx, unknown };

pub const Arch = enum { x86_64, aarch64, x86, unknown };

pub const Target = struct {
    os: Os,
    arch: Arch,

    pub fn current() Target {
        return .{ .os = currentOs(), .arch = currentArch() };
    }

    /// Prism's `RuntimeContext::getClassifier()`, e.g. "windows-x86_64".
    pub fn classifier(self: Target) []const u8 {
        return switch (self.os) {
            .windows => switch (self.arch) {
                .aarch64 => "windows-arm64",
                else => "windows-x86_64",
            },
            .linux => switch (self.arch) {
                .aarch64 => "linux-arm64",
                else => "linux-x86_64",
            },
            .osx => switch (self.arch) {
                .aarch64 => "osx-arm64",
                else => "osx-x86_64",
            },
            .unknown => "unknown",
        };
    }

    /// The classifier suffix 26.x uses for this platform's native jars,
    /// e.g. "natives-windows" or "natives-windows-arm64".
    pub fn nativeClassifier(self: Target) []const u8 {
        return switch (self.os) {
            .windows => switch (self.arch) {
                .aarch64 => "natives-windows-arm64",
                else => "natives-windows",
            },
            .linux => switch (self.arch) {
                .aarch64 => "natives-linux-arm64",
                else => "natives-linux",
            },
            .osx => switch (self.arch) {
                .aarch64 => "natives-macos-arm64",
                else => "natives-macos",
            },
            .unknown => "natives-unknown",
        };
    }
};

pub fn currentOs() Os {
    return switch (builtin.os.tag) {
        .windows => .windows,
        .linux => .linux,
        .macos => .osx,
        else => .unknown,
    };
}

pub fn currentArch() Arch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .x86 => .x86,
        else => .unknown,
    };
}

/// "windows" / "linux" / "osx", as spelled in version JSON.
pub fn osName(os: Os) []const u8 {
    return switch (os) {
        .windows => "windows",
        .linux => "linux",
        .osx => "osx",
        .unknown => "unknown",
    };
}

// ---------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------

pub const Rule = struct {
    allow: bool,
    os_name: ?[]const u8 = null,
    os_version: ?[]const u8 = null,
    /// A rule mentioning `features` cannot be evaluated here (feature support
    /// is out of scope), so the entry carrying it is dropped entirely.
    has_features: bool = false,
};

/// Prism's `Rule::apply`: returns null when the rule defers (does not match
/// the current OS), otherwise the rule's action.
pub fn ruleResult(rule: Rule, target: Target) ?bool {
    if (rule.os_name) |name| {
        if (!std.mem.eql(u8, name, osName(target.os))) return null;
    }
    return rule.allow;
}

/// Prism's `Library::isActive` rule part: no rules means allow; otherwise the
/// last non-deferring rule wins and it must be an allow.
pub fn rulesAllow(rules: []const Rule, target: Target) bool {
    if (rules.len == 0) return true;
    var result = false; // Prism starts from Rule::Disallow
    for (rules) |rule| {
        if (ruleResult(rule, target)) |value| result = value;
    }
    return result;
}

pub fn rulesHaveFeatures(rules: []const Rule) bool {
    for (rules) |rule| {
        if (rule.has_features) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Gradle coordinates
// ---------------------------------------------------------------------------

pub const Gradle = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8 = null,
    extension: ?[]const u8 = null,

    /// `artifact-version[-classifier].extension`
    pub fn fileName(self: Gradle, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayListUnmanaged(u8).empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, self.artifact);
        try buf.append(allocator, '-');
        try buf.appendSlice(allocator, self.version);
        if (self.classifier) |c| {
            try buf.append(allocator, '-');
            try buf.appendSlice(allocator, c);
        }
        try buf.append(allocator, '.');
        try buf.appendSlice(allocator, self.extension orelse "jar");
        return buf.toOwnedSlice(allocator);
    }

    /// `group/artifact/version/fileName`, the on-disk layout under libraries/.
    /// Separators are platform-native, like Prism's `FS::PathCombine`.
    pub fn toPath(self: Gradle, allocator: std.mem.Allocator) ![]const u8 {
        const name = try self.fileName(allocator);
        defer allocator.free(name);

        var group_dir = std.ArrayListUnmanaged(u8).empty;
        defer group_dir.deinit(allocator);
        for (self.group) |ch| {
            try group_dir.append(allocator, if (ch == '.') std.fs.path.sep else ch);
        }

        return std.fs.path.join(allocator, &.{
            group_dir.items,
            self.artifact,
            self.version,
            name,
        });
    }
};

/// Parses `group:artifact:version[:classifier][@extension]` exactly like
/// Prism's `GradleSpecifier`. Returns slices into `name`.
pub fn parseGradle(name: []const u8) !Gradle {
    var rest = name;
    var extension: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        extension = rest[at + 1 ..];
        rest = rest[0..at];
        if (extension.?.len == 0) extension = null;
    }

    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, rest, ':');
    while (it.next()) |part| {
        if (count == parts.len) return Error.InvalidRule;
        parts[count] = part;
        count += 1;
    }
    if (count < 3) return Error.InvalidRule;

    return .{
        .group = parts[0],
        .artifact = parts[1],
        .version = parts[2],
        .classifier = if (count >= 4 and parts[3].len > 0) parts[3] else null,
        .extension = extension,
    };
}

// ---------------------------------------------------------------------------
// Libraries
// ---------------------------------------------------------------------------

pub const Library = struct {
    name: []const u8,
    gradle: Gradle,
    rules: []const Rule = &.{},
    /// `downloads.artifact.path`, when Mojang provides it. Preferred over the
    /// derived gradle path because it is authoritative.
    path_hint: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
    /// True when the entry carries a legacy `natives` map, i.e. the natives live
    /// in a separate classifier artifact that has to be unzipped into the
    /// natives folder before java starts (Prism's `Library::isNative()`).
    /// 26.x has no such maps: its `natives-windows` artifacts are ordinary
    /// classpath jars whose DLLs LWJGL extracts itself.
    has_natives_map: bool = false,

    pub fn isActive(self: Library, target: Target) bool {
        if (!rulesAllow(self.rules, target)) return false;
        if (self.nativeClassifier()) |classifier| {
            // 26.x ships x86_64 and arm64 natives with identical rules, so the
            // classifier suffix is the only way to tell them apart.
            if (!std.mem.eql(u8, classifier, target.nativeClassifier())) return false;
        }
        return true;
    }

    /// The `natives-<x>` classifier when this artifact is a natives bundle.
    pub fn nativeClassifier(self: Library) ?[]const u8 {
        const classifier = self.gradle.classifier orelse return null;
        if (!std.mem.startsWith(u8, classifier, "natives-")) return null;
        return classifier;
    }

    /// Path relative to `libraries/`. Caller owns the result.
    pub fn relativePath(self: Library, allocator: std.mem.Allocator) ![]const u8 {
        if (self.path_hint) |hint| return allocator.dupe(u8, hint);
        return self.gradle.toPath(allocator);
    }

    /// The name to place on the classpath. Caller owns the result.
    pub fn fileName(self: Library, allocator: std.mem.Allocator) ![]const u8 {
        if (self.path_hint) |hint| {
            return allocator.dupe(u8, std.fs.path.basename(hint));
        }
        return self.gradle.fileName(allocator);
    }
};

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

pub const ArgEntry = struct {
    /// One or more argument strings; a single JSON string is a one-element list.
    values: []const []const u8,
    rules: []const Rule = &.{},
};

/// Expands argument entries: entries whose rules reference `features` are
/// dropped, the rest are kept when their rules allow the target.
pub fn collectArgs(
    allocator: std.mem.Allocator,
    entries: []const ArgEntry,
    target: Target,
) !std.ArrayListUnmanaged([]const u8) {
    var out = std.ArrayListUnmanaged([]const u8).empty;
    errdefer out.deinit(allocator);
    for (entries) |entry| {
        if (rulesHaveFeatures(entry.rules)) continue;
        if (!rulesAllow(entry.rules, target)) continue;
        for (entry.values) |value| try out.append(allocator, value);
    }
    return out;
}

// ---------------------------------------------------------------------------
// Version
// ---------------------------------------------------------------------------

pub const Version = struct {
    id: []const u8,
    type_: []const u8,
    main_class: []const u8,
    assets: []const u8,
    asset_index_id: []const u8,
    asset_index_url: ?[]const u8 = null,
    /// SHA-1 of the index JSON itself, as published by Mojang; used to detect
    /// and repair a stale/corrupted local `assets/indexes/<id>.json`.
    asset_index_sha1: ?[]const u8 = null,
    asset_index_size: ?u64 = null,
    client_url: ?[]const u8 = null,
    client_sha1: ?[]const u8 = null,
    client_size: ?u64 = null,
    java_major: ?u32 = null,
    libraries: []const Library = &.{},
    jvm_args: []const ArgEntry = &.{},
    game_args: []const ArgEntry = &.{},
    log_arg: ?[]const u8 = null,
    log_url: ?[]const u8 = null,
    log_sha1: ?[]const u8 = null,
    log_file_id: ?[]const u8 = null,

    /// Active libraries in JSON order (the main jar is added separately, last).
    pub fn activeLibraries(
        self: Version,
        allocator: std.mem.Allocator,
        target: Target,
    ) !std.ArrayListUnmanaged(*const Library) {
        var out = std.ArrayListUnmanaged(*const Library).empty;
        errdefer out.deinit(allocator);
        for (self.libraries) |*lib| {
            if (lib.isActive(target)) try out.append(allocator, lib);
        }
        return out;
    }
};

fn field(obj: jsonz.dom.Node, key: []const u8) ?jsonz.dom.Node {
    return obj.get(key);
}

fn str(obj: jsonz.dom.Node, key: []const u8) ?[]const u8 {
    const value = field(obj, key) orelse return null;
    return value.asString();
}

fn uint(obj: jsonz.dom.Node, key: []const u8) ?u64 {
    const value = field(obj, key) orelse return null;
    return value.asNumber(.u64);
}

fn parseRules(arena: std.mem.Allocator, value: jsonz.dom.Node) ![]const Rule {
    var array = value.arrayIterator() catch return Error.WrongType;
    var rules = std.ArrayListUnmanaged(Rule).empty;
    while (array.next()) |item| {
        const action = str(item, "action") orelse return Error.InvalidRule;
        const allow = if (std.mem.eql(u8, action, "allow"))
            true
        else if (std.mem.eql(u8, action, "disallow"))
            false
        else
            return Error.InvalidRule;

        var rule = Rule{ .allow = allow };
        if (field(item, "os")) |os_obj| {
            rule.os_name = str(os_obj, "name");
            rule.os_version = str(os_obj, "version");
        }
        if (field(item, "features") != null) rule.has_features = true;
        try rules.append(arena, rule);
    }
    return rules.toOwnedSlice(arena);
}

fn parseArgs(
    arena: std.mem.Allocator,
    value: jsonz.dom.Node,
) ![]const ArgEntry {
    var array = value.arrayIterator() catch return Error.WrongType;
    var entries = std.ArrayListUnmanaged(ArgEntry).empty;
    while (array.next()) |item| {
        if (item.asString()) |string_value| {
            const vals = try arena.alloc([]const u8, 1);
            vals[0] = string_value;
            try entries.append(arena, .{ .values = vals });
            continue;
        }
        if (!item.isObject()) return Error.WrongType;

        const value_field = field(item, "value") orelse return Error.MissingField;
        var vals = std.ArrayListUnmanaged([]const u8).empty;
        if (value_field.asString()) |string_value| {
            try vals.append(arena, string_value);
        } else {
            var values = value_field.arrayIterator() catch return Error.WrongType;
            while (values.next()) |entry| {
                const string_value = entry.asString() orelse return Error.WrongType;
                try vals.append(arena, string_value);
            }
        }
        var rules: []const Rule = &.{};
        if (field(item, "rules")) |rule_node| rules = try parseRules(arena, rule_node);
        try entries.append(arena, .{
            .values = try vals.toOwnedSlice(arena),
            .rules = rules,
        });
    }
    return entries.toOwnedSlice(arena);
}

fn parseLibraries(arena: std.mem.Allocator, value: jsonz.dom.Node) ![]const Library {
    var array = value.arrayIterator() catch return Error.WrongType;
    var libs = std.ArrayListUnmanaged(Library).empty;
    while (array.next()) |item| {
        const name = str(item, "name") orelse return Error.MissingField;
        const gradle = parseGradle(name) catch continue;

        var lib = Library{ .name = name, .gradle = gradle };
        if (field(item, "rules")) |rules| lib.rules = try parseRules(arena, rules);
        if (field(item, "natives")) |natives_map| {
            lib.has_natives_map = natives_map.isObject() and (natives_map.len() catch 0) != 0;
        }
        if (field(item, "downloads")) |downloads| {
            if (field(downloads, "artifact")) |artifact| {
                lib.path_hint = str(artifact, "path");
                lib.url = str(artifact, "url");
                lib.sha1 = str(artifact, "sha1");
                lib.size = uint(artifact, "size");
            }
        }
        try libs.append(arena, lib);
    }
    return libs.toOwnedSlice(arena);
}

/// Parses a version JSON document. All returned memory lives in `arena`.
pub fn parse(arena: std.mem.Allocator, json_bytes: []const u8) !Version {
    const document = try jsonz.dom.parse(arena, json_bytes, .{});
    // The returned slices borrow strings from this document. It lives inside
    // the caller's arena, so do not deinit it before that arena is released.
    const root = document.root();

    const id = str(root, "id") orelse return Error.MissingField;
    const main_class = str(root, "mainClass") orelse return Error.MissingField;

    var version = Version{
        .id = id,
        .type_ = str(root, "type") orelse "release",
        .main_class = main_class,
        .assets = str(root, "assets") orelse "",
        .asset_index_id = "",
    };

    if (field(root, "assetIndex")) |index| {
        version.asset_index_id = str(index, "id") orelse version.assets;
        version.asset_index_url = str(index, "url");
        version.asset_index_sha1 = str(index, "sha1");
        version.asset_index_size = uint(index, "size");
    } else {
        version.asset_index_id = version.assets;
    }

    if (field(root, "downloads")) |downloads| {
        if (field(downloads, "client")) |client| {
            version.client_url = str(client, "url");
            version.client_sha1 = str(client, "sha1");
            version.client_size = uint(client, "size");
        }
    }

    if (field(root, "javaVersion")) |java| {
        if (uint(java, "majorVersion")) |major| version.java_major = @intCast(major);
    }

    if (field(root, "libraries")) |libs| version.libraries = try parseLibraries(arena, libs);

    if (field(root, "arguments")) |arguments| {
        if (field(arguments, "jvm")) |jvm| version.jvm_args = try parseArgs(arena, jvm);
        if (field(arguments, "game")) |game| version.game_args = try parseArgs(arena, game);
    }

    if (field(root, "logging")) |logging| {
        if (field(logging, "client")) |client| {
            version.log_arg = str(client, "argument");
            if (field(client, "file")) |file| {
                version.log_file_id = str(file, "id");
                version.log_url = str(file, "url");
                version.log_sha1 = str(file, "sha1");
            }
        }
    }

    return version;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample_json =
    \\{
    \\  "id": "26.3",
    \\  "type": "release",
    \\  "mainClass": "net.minecraft.client.main.Main",
    \\  "assets": "34",
    \\  "assetIndex": {
    \\    "id": "34",
    \\    "sha1": "0c8f43b2",
    \\    "size": 1234,
    \\    "totalSize": 484894038,
    \\    "url": "https://piston-meta.mojang.com/v1/packages/x/34.json"
    \\  },
    \\  "downloads": {
    \\    "client": {
    \\      "sha1": "abc123",
    \\      "size": 41483720,
    \\      "url": "https://piston-data.mojang.com/v1/objects/abc123/client.jar"
    \\    }
    \\  },
    \\  "javaVersion": { "component": "java-runtime-epsilon", "majorVersion": 25 },
    \\  "libraries": [
    \\    { "name": "com.example:plain:1.0" },
    \\    {
    \\      "name": "com.example:winonly:1.0",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }]
    \\    },
    \\    {
    \\      "name": "org.lwjgl:lwjgl:3.4.3:natives-windows",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }],
    \\      "downloads": {
    \\        "artifact": {
    \\          "path": "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
    \\          "sha1": "deadbeef",
    \\          "size": 100,
    \\          "url": "https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar"
    \\        }
    \\      }
    \\    },
    \\    {
    \\      "name": "org.lwjgl:lwjgl:3.4.3:natives-windows-arm64",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }]
    \\    }
    \\  ],
    \\  "arguments": {
    \\    "jvm": [
    \\      { "rules": [{ "action": "allow", "os": { "name": "osx" } }], "value": "-XstartOnFirstThread" },
    \\      "-Djava.library.path=${natives_directory}",
    \\      "-cp",
    \\      "${classpath}"
    \\    ],
    \\    "game": [
    \\      "--username",
    \\      "${auth_player_name}",
    \\      { "rules": [{ "action": "allow", "features": { "is_demo_user": true } }], "value": "--demo" }
    \\    ]
    \\  },
    \\  "logging": {
    \\    "client": {
    \\      "argument": "-Dlog4j.configurationFile=${path}",
    \\      "file": {
    \\        "id": "client-1.21.2.xml",
    \\        "sha1": "39384bd1",
    \\        "size": 1073,
    \\        "url": "https://piston-data.mojang.com/v1/objects/39384bd1/client-1.21.2.xml"
    \\      },
    \\      "type": "log4j2-xml"
    \\    }
    \\  }
    \\}
;

test "parse extracts the top-level version fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const version = try parse(arena_state.allocator(), sample_json);
    try std.testing.expectEqualStrings("26.3", version.id);
    try std.testing.expectEqualStrings("release", version.type_);
    try std.testing.expectEqualStrings("net.minecraft.client.main.Main", version.main_class);
    try std.testing.expectEqualStrings("34", version.assets);
    try std.testing.expectEqualStrings("34", version.asset_index_id);
    try std.testing.expectEqualStrings("0c8f43b2", version.asset_index_sha1.?);
    try std.testing.expectEqual(@as(u64, 1234), version.asset_index_size.?);
    try std.testing.expectEqual(@as(u32, 25), version.java_major.?);
    try std.testing.expectEqual(@as(u64, 41483720), version.client_size.?);
    try std.testing.expectEqual(@as(usize, 4), version.libraries.len);
    try std.testing.expectEqualStrings("client-1.21.2.xml", version.log_file_id.?);
}

test "gradle specifier parses and formats like Prism" {
    const a = std.testing.allocator;

    const plain = try parseGradle("org.lwjgl:lwjgl:3.4.3");
    try std.testing.expectEqualStrings("org.lwjgl", plain.group);
    try std.testing.expectEqualStrings("lwjgl", plain.artifact);
    try std.testing.expectEqualStrings("3.4.3", plain.version);
    try std.testing.expect(plain.classifier == null);

    const name = try plain.fileName(a);
    defer a.free(name);
    try std.testing.expectEqualStrings("lwjgl-3.4.3.jar", name);

    const path = try plain.toPath(a);
    defer a.free(path);
    try std.testing.expectEqualStrings(
        "org\\lwjgl\\lwjgl\\3.4.3\\lwjgl-3.4.3.jar",
        path,
    );

    const natives = try parseGradle("org.lwjgl:lwjgl:3.4.3:natives-windows");
    try std.testing.expectEqualStrings("natives-windows", natives.classifier.?);
    const natives_name = try natives.fileName(a);
    defer a.free(natives_name);
    try std.testing.expectEqualStrings("lwjgl-3.4.3-natives-windows.jar", natives_name);

    const zipped = try parseGradle("com.example:thing:1.0@zip");
    try std.testing.expectEqualStrings("zip", zipped.extension.?);
    const zip_name = try zipped.fileName(a);
    defer a.free(zip_name);
    try std.testing.expectEqualStrings("thing-1.0.zip", zip_name);

    try std.testing.expectError(Error.InvalidRule, parseGradle("only:two"));
}

test "rules follow Prism's last-non-deferring-wins semantics" {
    const windows = Target{ .os = .windows, .arch = .x86_64 };
    const linux = Target{ .os = .linux, .arch = .x86_64 };

    // No rules at all is an implicit allow.
    try std.testing.expect(rulesAllow(&.{}, windows));

    const allow_windows = [_]Rule{.{ .allow = true, .os_name = "windows" }};
    try std.testing.expect(rulesAllow(&allow_windows, windows));
    try std.testing.expect(!rulesAllow(&allow_windows, linux));

    const disallow_osx = [_]Rule{.{ .allow = false, .os_name = "osx" }};
    // On Windows the rule defers, leaving the initial "disallow" in place.
    try std.testing.expect(!rulesAllow(&disallow_osx, windows));

    // A later allow overrides an earlier disallow.
    const override = [_]Rule{
        .{ .allow = false },
        .{ .allow = true, .os_name = "windows" },
    };
    try std.testing.expect(rulesAllow(&override, windows));

    const features_only = [_]Rule{.{ .allow = true, .has_features = true }};
    try std.testing.expect(rulesHaveFeatures(&features_only));
}

test "natives are selected by classifier suffix, not rules alone" {
    const windows = Target{ .os = .windows, .arch = .x86_64 };
    const arm = Target{ .os = .windows, .arch = .aarch64 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    // Every library here allows "os.name == windows", so rule evaluation alone
    // cannot distinguish the two natives bundles.
    try std.testing.expect(version.libraries[2].isActive(windows));
    try std.testing.expect(!version.libraries[3].isActive(windows));
    try std.testing.expect(version.libraries[3].isActive(arm));
    try std.testing.expect(!version.libraries[2].isActive(arm));

    try std.testing.expectEqualStrings("natives-windows", version.libraries[2].nativeClassifier().?);
    try std.testing.expect(version.libraries[0].nativeClassifier() == null);
}

test "legacy natives maps are told apart from 26.x classifier artifacts" {
    const a = std.testing.allocator;
    const json =
        \\{
        \\  "id": "legacy",
        \\  "mainClass": "net.minecraft.client.main.Main",
        \\  "libraries": [
        \\    {
        \\      "name": "org.lwjgl.lwjgl:lwjgl:2.9.4",
        \\      "natives": { "windows": "natives-windows", "osx": "natives-osx" }
        \\    },
        \\    { "name": "org.lwjgl:lwjgl:3.4.3:natives-windows" },
        \\    { "name": "org.lwjgl:lwjgl:3.4.3", "natives": {} }
        \\  ]
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), json);

    try std.testing.expectEqual(@as(usize, 3), version.libraries.len);
    // The first one must be unzipped into the natives folder...
    try std.testing.expect(version.libraries[0].has_natives_map);
    // ...while 26.x's `:natives-windows` artifact is just a classpath jar, and
    // an empty map counts as no map at all.
    try std.testing.expect(!version.libraries[1].has_natives_map);
    try std.testing.expect(!version.libraries[2].has_natives_map);
}

test "argument expansion drops feature-gated and non-matching entries" {
    const a = std.testing.allocator;
    const windows = Target{ .os = .windows, .arch = .x86_64 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    var jvm = try collectArgs(a, version.jvm_args, windows);
    defer jvm.deinit(a);
    // -XstartOnFirstThread is osx-only, so three entries survive.
    try std.testing.expectEqual(@as(usize, 3), jvm.items.len);
    try std.testing.expectEqualStrings("-Djava.library.path=${natives_directory}", jvm.items[0]);

    var game = try collectArgs(a, version.game_args, windows);
    defer game.deinit(a);
    // The --demo entry is feature-gated and must be dropped.
    try std.testing.expectEqual(@as(usize, 2), game.items.len);
    try std.testing.expectEqualStrings("--username", game.items[0]);
    try std.testing.expectEqualStrings("${auth_player_name}", game.items[1]);
}

test "library relative path prefers the JSON path hint" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    const hinted = try version.libraries[2].relativePath(a);
    defer a.free(hinted);
    try std.testing.expectEqualStrings(
        "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
        hinted,
    );
    const derived = try version.libraries[1].relativePath(a);
    defer a.free(derived);
    try std.testing.expectEqualStrings("com\\example\\winonly\\1.0\\winonly-1.0.jar", derived);
}
