//! Persistent launcher configuration in `launcher.toml`.
//!
//! The file lives in the per-user launcher data directory
//! (`%LOCALAPPDATA%\EzMinecraftLauncher\launcher.toml`, or beside a portable
//! build) and is written atomically (temporary file + rename) so a crash
//! mid-write cannot corrupt it. The document mirrors
//! `resources/schemas/launcher.schema.toml`: the six schema groups
//! `[properties]`, `[settings]`, `[auth]`, `[jvm]`, `[launch]` and
//! `[instances]`, plus a `[launcher]` group for values the schema does not
//! cover yet (the selected instance id). Reads go through the external
//! `toml` parser into grouped structs (unknown keys are ignored to stay
//! forward compatible); writes are emitted directly so string lists survive
//! verbatim. Every string field is owned by the allocator passed to `load`,
//! released by `deinit`. Pre-1.0 documents are not migrated: stale keys from
//! older layouts are ignored and missing groups fall back to defaults.

const std = @import("std");
const builtin = @import("builtin");
const toml = @import("toml");
const paths = @import("paths.zig");
const io_fs = @import("../base/io_fs.zig");

/// Bumped whenever the on-disk meaning of a field changes; `sanitize` is the
/// single place that repairs older values on load. Documents written before
/// the current version are not migrated — old keys are simply ignored.
pub const schema_version: u32 = 2;

pub const Theme = enum { system, light, dark };
pub const NavStyle = enum { left, top };
/// Schema `properties.language` allows `zh_cn`, `zh_tw`, `en_us`,
/// `zh_cn_gpt`; `system` is this launcher's extension meaning "follow the
/// platform UI language". `zh_tw` and `zh_cn_gpt` reuse the zh_cn strings
/// until dedicated translations exist.
pub const Language = enum { system, zh_cn, zh_tw, en_us, zh_cn_gpt };
/// Log verbosity. Tags mirror the schema's uppercase `log_level` values
/// (`DEBUG`, `INFO`, `WARN`, `ERROR`) so the toml strings map directly.
pub const LogLevel = enum { DEBUG, INFO, WARN, ERROR };
pub const AuthMode = enum { offline, microsoft, third_party };

/// Schema type `u4`: an integer clamped to 0..63 on load.
pub const max_concurrent_threads = 63;

pub const min_memory_mb = 512;
/// Schema type `u16` caps the memory pool at 65535 MiB.
pub const max_memory_mb = 65535;

pub const Properties = struct {
    language: Language = .system,
    schema_version: u4 = schema_version,
};

pub const AfterLaunch = enum { keep, tray, hide };

/// Empty selects official downloads. Mirror bases cannot contain credentials or parameters.
pub fn validMirror(base: []const u8) bool {
    if (base.len == 0) return true;
    if (base.len > 256 or !std.mem.startsWith(u8, base, "https://")) return false;
    for (base) |byte| if (byte <= 32 or byte >= 127 or byte == '\\') return false;
    const uri = std.Uri.parse(base) catch return false;
    const host = uri.host orelse return false;
    return !host.isEmpty() and uri.user == null and uri.password == null and uri.query == null and uri.fragment == null;
}

pub const Settings = struct {
    after_launch: AfterLaunch = .keep,
    follow_accent: bool = true,
    forward_log: bool = false,
    mirror_base: []const u8 = "",
    theme: Theme = .system,
    nav_style: NavStyle = .left,
    element_sound: bool = false,
    dpi_awareness: bool = true,
    /// Master switch for the launcher's own `launcher.log`; never touches
    /// the game's logs.
    log: bool = true,
    /// Verbosity of the launcher's own log.
    log_level: LogLevel = .INFO,
    auto_update: bool = false,
    auto_checkupdate: bool = true,
    downloading_concurrent_threads: u32 = 0,
    use_discrete_settings: bool = false,
};

pub const Auth = struct {
    mode: AuthMode = .offline,
    /// Disables the Prism-style "this account is not genuine" pre-check on
    /// launch. The check itself is not implemented yet; the switch is kept
    /// so the flag survives until it lands.
    dont_bother_me_pls: bool = true,
    /// Offline profile names offered on the login page.
    offline_usernames: []const []const u8 = &.{},
    /// Last used offline username.
    selected_offline_username: []const u8 = "",
};

pub const Jvm = struct {
    auto: bool = true,
    use_discrete_settings: bool = true,
    /// Java heap cap in MiB (schema `mem`).
    mem: u16 = 2048,
    /// Candidate java executables, probed in order.
    paths: []const []const u8 = &.{},
    /// Explicit java executable override; empty means auto-detect.
    selected: []const u8 = "",
    /// Extra JVM arguments, space separated (quoted values are kept verbatim).
    custom_args: []const u8 = "",
};

/// Values the schema does not cover yet; kept last so the schema groups read first.
pub const Launcher = struct {
    /// Instance id selected in the sidebar, empty when none.
    selected_instance: []const u8 = "",
};

pub const Launch = struct {
    /// Global default for the per-launch resource check; an instance's own
    /// `instance.json` `check_assets` wins over this.
    check_resources: bool = true,
    /// When false, launching refuses to download anything: missing libraries
    /// or a missing client jar fail the launch instead of being fetched.
    auto_completion: bool = true,
};

pub const Instances = struct {
    /// Managed game directories (`versions/`, `assets/`, `libraries/`...).
    /// The first entry is the primary root; the built-in `instances/` store
    /// always works regardless of this list.
    directories: []const []const u8 = &.{},
    /// Active game directory; empty means the first entry of `directories`.
    selected: []const u8 = "",
    /// Parse the directories on startup to discover versions and instances.
    auto_parse: bool = true,
};

pub const Config = struct {
    properties: Properties = .{},
    settings: Settings = .{},
    auth: Auth = .{},
    jvm: Jvm = .{},
    launch: Launch = .{},
    instances: Instances = .{},
    launcher: Launcher = .{},

    /// Make `root` the active game directory: select it in `[instances]` and
    /// keep it a member of `directories` (appended when missing). The list
    /// may be reallocated; the caller saves afterwards.
    pub fn setActiveRoot(self: *Config, allocator: std.mem.Allocator, root: []const u8) !void {
        if (!std.mem.eql(u8, self.instances.selected, root)) {
            allocator.free(self.instances.selected);
            self.instances.selected = try allocator.dupe(u8, root);
        }
        for (self.instances.directories) |dir| {
            if (std.mem.eql(u8, dir, root)) return;
        }
        const old = self.instances.directories;
        const grown = try allocator.alloc([]const u8, old.len + 1);
        @memcpy(grown[0..old.len], old);
        grown[old.len] = try allocator.dupe(u8, root);
        self.instances.directories = grown;
        allocator.free(old);
    }

    pub const default_username = "Player";

    /// Free every owned string. Safe on a zeroed/`defaults`-built value.
    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.settings.mirror_base);
        freeList(allocator, self.auth.offline_usernames);
        allocator.free(self.auth.selected_offline_username);
        freeList(allocator, self.jvm.paths);
        allocator.free(self.jvm.selected);
        allocator.free(self.jvm.custom_args);
        freeList(allocator, self.instances.directories);
        allocator.free(self.instances.selected);
        allocator.free(self.launcher.selected_instance);
        self.* = undefined;
    }

    /// Defaults with every owned string allocated from `allocator`.
    pub fn defaults(allocator: std.mem.Allocator) !Config {
        const game_root = paths.defaultRoot(allocator) catch |err| switch (err) {
            error.NoAppData => try allocator.dupe(u8, ""),
            else => return err,
        };
        errdefer allocator.free(game_root);

        const directories = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(directories);
        directories[0] = game_root;

        return .{
            .auth = .{ .selected_offline_username = try allocator.dupe(u8, default_username) },
            .jvm = .{
                .selected = try allocator.dupe(u8, ""),
                .custom_args = try allocator.dupe(u8, ""),
            },
            .instances = .{
                .directories = directories,
                .selected = try allocator.dupe(u8, ""),
            },
            .launcher = .{ .selected_instance = try allocator.dupe(u8, "") },
        };
    }

    /// Clamp/repair values that came from disk. Never fails: a bad value is
    /// replaced by its schema bound instead of aborting the launcher.
    pub fn sanitize(self: *Config, allocator: std.mem.Allocator) void {
        self.jvm.mem = @max(min_memory_mb, @min(self.jvm.mem, max_memory_mb));
        self.settings.downloading_concurrent_threads = @min(self.settings.downloading_concurrent_threads, max_concurrent_threads);
        if (self.properties.schema_version == 0) self.properties.schema_version = schema_version;
        // A selected directory that is not in the list means "primary root".
        if (self.instances.selected.len > 0) {
            var found = false;
            for (self.instances.directories) |dir| {
                if (std.mem.eql(u8, dir, self.instances.selected)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                allocator.free(self.instances.selected);
                self.instances.selected = "";
            }
        }
    }
};

pub const LoadError = error{
    OutOfMemory,
    InvalidConfig,
};

/// First-startup document, embedded verbatim from the examples: release
/// builds seed `resources/examples/launcher_release.toml`, debug builds the
/// debug variant (the schema banner lines stay on disk until the first save).
/// The build system copies the examples into the `config_template` module
/// because `@embedFile` cannot reach outside the module root.
const templates = @import("config_template");
const release_template = templates.release;
const debug_template = templates.debug;

fn startupTemplate() []const u8 {
    return switch (builtin.optimize) {
        .debug => debug_template,
        .safe, .fast, .small => release_template,
    };
}

/// Writes the startup template to `path` (parent directory included). Not
/// atomic — a torn first-write is repaired by the next `save`.
fn seedTemplate(path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        try io_fs.cwd().makePath(dir);
    }
    const file = try io_fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(startupTemplate());
    try file.sync();
}

/// Path of the config file inside `dir`.
pub fn configPath(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dir, "launcher.toml" });
}

/// Load the config at `path`. A missing or empty file seeds the embedded
/// example document for this build mode and parses it.
pub fn load(allocator: std.mem.Allocator, path: []const u8) !Config {
    const file = io_fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            seedTemplate(path) catch {};
            return parseInto(allocator, startupTemplate());
        },
        else => return err,
    };
    defer file.close();

    const raw = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(raw);

    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) {
        return parseInto(allocator, startupTemplate());
    }

    return parseInto(allocator, raw);
}

/// Parse a `launcher.toml` document. All strings are duplicated out of the
/// parser arena, so the returned config outlives it.
pub fn parseInto(allocator: std.mem.Allocator, text: []const u8) !Config {
    var parser = toml.Parser(Config).init(allocator);
    defer parser.deinit();

    var parsed = parser.parseString(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return LoadError.InvalidConfig,
    };
    defer parsed.deinit();

    var config = Config{
        .properties = parsed.value.properties,
        .settings = parsed.value.settings,
    };
    const mirror = parsed.value.settings.mirror_base;
    config.settings.mirror_base = if (validMirror(mirror)) try allocator.dupe(u8, mirror) else "";
    errdefer config.deinit(allocator);

    config.auth = .{
        .mode = parsed.value.auth.mode,
        .dont_bother_me_pls = parsed.value.auth.dont_bother_me_pls,
        .offline_usernames = try dupeList(allocator, parsed.value.auth.offline_usernames),
        .selected_offline_username = try allocator.dupe(u8, parsed.value.auth.selected_offline_username),
    };
    config.jvm = .{
        .auto = parsed.value.jvm.auto,
        .use_discrete_settings = parsed.value.jvm.use_discrete_settings,
        .mem = parsed.value.jvm.mem,
        .paths = try dupeList(allocator, parsed.value.jvm.paths),
        .selected = try allocator.dupe(u8, parsed.value.jvm.selected),
        .custom_args = try allocator.dupe(u8, parsed.value.jvm.custom_args),
    };
    config.launch = .{
        .check_resources = parsed.value.launch.check_resources,
        .auto_completion = parsed.value.launch.auto_completion,
    };
    config.instances = .{
        .directories = try dupeList(allocator, parsed.value.instances.directories),
        .selected = try allocator.dupe(u8, parsed.value.instances.selected),
        .auto_parse = parsed.value.instances.auto_parse,
    };
    config.launcher = .{
        .selected_instance = try allocator.dupe(u8, parsed.value.launcher.selected_instance),
    };

    if (config.auth.selected_offline_username.len == 0) {
        allocator.free(config.auth.selected_offline_username);
        config.auth.selected_offline_username = try allocator.dupe(u8, Config.default_username);
    }

    // No directory at all (fresh or older document without the group):
    // platform root.
    if (config.instances.directories.len == 0) {
        const fallback = try allocator.alloc([]const u8, 1);
        fallback[0] = paths.defaultRoot(allocator) catch try allocator.dupe(u8, "");
        config.instances.directories = fallback;
    }

    // The in-memory document carries the current version; the next save
    // writes that value.
    config.properties.schema_version = schema_version;

    config.sanitize(allocator);
    return config;
}

/// Write `config` to `path` atomically: a full temporary file is synced to
/// disk before it replaces the real one, so readers never observe a partial
/// document.
pub fn save(allocator: std.mem.Allocator, config: Config, path: []const u8) !void {
    var text = std.Io.Writer.Allocating.init(allocator);
    defer text.deinit();
    try emit(&text.writer, config);

    if (std.fs.path.dirname(path)) |dir| {
        try io_fs.cwd().makePath(dir);
    }

    const tmp_path = try allocator.print("{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    {
        const file = try io_fs.cwd().createFile(tmp_path, .{ .truncate = true });
        defer file.close();
        try file.writeAll(text.written());
        try file.sync();
    }

    io_fs.cwd().rename(tmp_path, path) catch |err| switch (err) {
        error.AccessDenied => {
            // Windows refuses to replace an existing file with rename in some
            // configurations; delete it first and retry once.
            io_fs.cwd().deleteFile(path) catch {};
            try io_fs.cwd().rename(tmp_path, path);
        },
        else => return err,
    };
}

fn freeList(allocator: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

fn dupeList(allocator: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    // Legacy TOML templates put an empty sentinel in account, Java and directory lists.
    var copy: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (copy.items) |item| allocator.free(item);
        copy.deinit(allocator);
    }
    try copy.ensureTotalCapacity(allocator, items.len);
    for (items) |item| {
        if (std.mem.trim(u8, item, &std.ascii.whitespace).len == 0) continue;
        copy.appendAssumeCapacity(try allocator.dupe(u8, item));
    }
    return copy.toOwnedSlice(allocator);
}

// ------------------------------------------------------------ toml emitter

fn writeHeader(writer: *std.Io.Writer, name: []const u8) !void {
    try writer.print("\n[{s}]\n", .{name});
}

fn writeTomlString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (ch < 0x20 or ch == 0x7f) {
                    try writer.print("\\u{X:0>4}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeTomlList(writer: *std.Io.Writer, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try writer.writeAll(", ");
        try writeTomlString(writer, item);
    }
    try writer.writeByte(']');
}

/// Emit the document in schema group order. Field order inside each group
/// follows `resources/schemas/launcher.schema.toml`'s `[elements]`.
fn emit(writer: *std.Io.Writer, config: Config) !void {
    try writeHeader(writer, "properties");
    try writer.print("language = ", .{});
    try writeTomlString(writer, @tagName(config.properties.language));
    try writer.print("\nschema_version = {d}\n", .{config.properties.schema_version});

    try writeHeader(writer, "settings");
    try writer.print("theme = ", .{});
    try writeTomlString(writer, @tagName(config.settings.theme));
    try writer.print("\nnav_style = ", .{});
    try writeTomlString(writer, @tagName(config.settings.nav_style));
    try writer.print("\nafter_launch = ", .{});
    try writeTomlString(writer, @tagName(config.settings.after_launch));
    try writer.print("\nfollow_accent = {}\nforward_log = {}\nmirror_base = ", .{ config.settings.follow_accent, config.settings.forward_log });
    try writeTomlString(writer, config.settings.mirror_base);
    try writer.print("\nelement_sound = {}\ndpi_awareness = {}\nlog = {}\nlog_level = ", .{
        config.settings.element_sound,
        config.settings.dpi_awareness,
        config.settings.log,
    });
    try writeTomlString(writer, @tagName(config.settings.log_level));
    try writer.print("\nauto_update = {}\nauto_checkupdate = {}\ndownloading_concurrent_threads = {d}\nuse_discrete_settings = {}\n", .{
        config.settings.auto_update,
        config.settings.auto_checkupdate,
        config.settings.downloading_concurrent_threads,
        config.settings.use_discrete_settings,
    });

    try writeHeader(writer, "auth");
    try writer.print("mode = ", .{});
    try writeTomlString(writer, @tagName(config.auth.mode));
    try writer.print("\ndont_bother_me_pls = {}\noffline_usernames = ", .{config.auth.dont_bother_me_pls});
    try writeTomlList(writer, config.auth.offline_usernames);
    try writer.print("\nselected_offline_username = ", .{});
    try writeTomlString(writer, config.auth.selected_offline_username);
    try writer.writeAll("\n");

    try writeHeader(writer, "jvm");
    try writer.print("auto = {}\nuse_discrete_settings = {}\nmem = {d}\npaths = ", .{
        config.jvm.auto,
        config.jvm.use_discrete_settings,
        config.jvm.mem,
    });
    try writeTomlList(writer, config.jvm.paths);
    try writer.print("\nselected = ", .{});
    try writeTomlString(writer, config.jvm.selected);
    try writer.print("\ncustom_args = ", .{});
    try writeTomlString(writer, config.jvm.custom_args);
    try writer.writeAll("\n");

    try writeHeader(writer, "launch");
    try writer.print("check_resources = {}\nauto_completion = {}\n", .{
        config.launch.check_resources,
        config.launch.auto_completion,
    });

    try writeHeader(writer, "instances");
    try writer.print("directories = ", .{});
    try writeTomlList(writer, config.instances.directories);
    try writer.print("\nauto_parse = {}\nselected = ", .{config.instances.auto_parse});
    try writeTomlString(writer, config.instances.selected);
    try writer.writeAll("\n");

    try writeHeader(writer, "launcher");
    try writer.print("selected_instance = ", .{});
    try writeTomlString(writer, config.launcher.selected_instance);
    try writer.writeAll("\n");
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn tempConfigPath(allocator: std.mem.Allocator, dir: io_fs.Dir) ![]u8 {
    const real = try dir.realpathAlloc(allocator, ".");
    defer allocator.free(real);
    return std.fs.path.join(allocator, &.{ real, "launcher.toml" });
}

test "legacy render modes are ignored and omitted when saved" {
    const a = testing.allocator;
    const documents = [_][]const u8{
        "[settings]\nrender_mode = \"hybrid\"\ntheme = \"dark\"\nlog = false\n[jvm]\nmem = 4096\n",
        "[settings]\nrender_mode = \"gdi\"\ntheme = \"dark\"\nlog = false\n[jvm]\nmem = 4096\n",
    };
    for (documents) |document| {
        var config = try parseInto(a, document);
        defer config.deinit(a);
        try testing.expectEqual(Theme.dark, config.settings.theme);
        try testing.expect(!config.settings.log);
        try testing.expectEqual(@as(@TypeOf(config.jvm.mem), 4096), config.jvm.mem);

        var text = std.Io.Writer.Allocating.init(a);
        defer text.deinit();
        try emit(&text.writer, config);
        try testing.expect(std.mem.find(u8, text.written(), "render_mode") == null);
        var reloaded = try parseInto(a, text.written());
        defer reloaded.deinit(a);
        try testing.expectEqual(Theme.dark, reloaded.settings.theme);
        try testing.expect(!reloaded.settings.log);
        try testing.expectEqual(@as(@TypeOf(reloaded.jvm.mem), 4096), reloaded.jvm.mem);
    }
}

test "navigation and sound settings default for older configurations" {
    var config = try parseInto(testing.allocator, "[settings]\ntheme = \"dark\"\n");
    defer config.deinit(testing.allocator);
    try testing.expectEqual(NavStyle.left, config.settings.nav_style);
    try testing.expect(!config.settings.element_sound);

    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    try emit(&output.writer, config);
    var reloaded = try parseInto(testing.allocator, output.written());
    defer reloaded.deinit(testing.allocator);
    try testing.expectEqual(NavStyle.left, reloaded.settings.nav_style);
    try testing.expect(!reloaded.settings.element_sound);
}

test "defaults allocate every owned string" {
    const a = testing.allocator;
    var config = try Config.defaults(a);
    defer config.deinit(a);

    try testing.expectEqualStrings(Config.default_username, config.auth.selected_offline_username);
    try testing.expectEqualStrings("", config.jvm.custom_args);
    try testing.expect(config.jvm.mem >= min_memory_mb);
}

test "save then load round-trips values" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir_path);
    const path = try std.fs.path.join(a, &.{ dir_path, "launcher.toml" });
    defer a.free(path);

    var original = try Config.defaults(a);
    defer original.deinit(a);
    a.free(original.auth.selected_offline_username);
    original.auth.selected_offline_username = try a.dupe(u8, "TestUser");
    a.free(original.jvm.custom_args);
    original.jvm.custom_args = try a.dupe(u8, "-XX:+UseG1GC");
    original.jvm.paths = try dupeList(a, &.{ "C:\\jdk\\bin\\java.exe", "D:\\jdk 21\\bin\\java.exe" });
    original.auth.offline_usernames = try dupeList(a, &.{ "TestUser", "Second" });
    original.jvm.mem = 4096;
    original.settings.theme = .dark;
    original.settings.nav_style = .top;
    original.settings.element_sound = true;
    original.settings.follow_accent = false;
    original.settings.forward_log = true;
    original.settings.after_launch = .tray;
    original.settings.mirror_base = try std.testing.allocator.dupe(u8, "https://example.org/game/");
    original.settings.dpi_awareness = false;
    original.settings.log = false;
    original.settings.log_level = .ERROR;
    original.settings.downloading_concurrent_threads = 8;
    original.jvm.use_discrete_settings = false;
    original.properties.language = .en_us;
    original.launch.check_resources = false;
    original.launch.auto_completion = false;
    original.instances.auto_parse = false;

    try save(a, original, path);

    var loaded = try load(a, path);
    defer loaded.deinit(a);

    try testing.expectEqualStrings("TestUser", loaded.auth.selected_offline_username);
    try testing.expectEqualStrings("-XX:+UseG1GC", loaded.jvm.custom_args);
    try testing.expectEqual(@as(u32, 4096), loaded.jvm.mem);
    try testing.expectEqual(Theme.dark, loaded.settings.theme);
    try testing.expectEqual(NavStyle.top, loaded.settings.nav_style);
    try testing.expect(loaded.settings.element_sound);
    try testing.expect(!loaded.settings.follow_accent and loaded.settings.forward_log);
    try testing.expectEqual(AfterLaunch.tray, loaded.settings.after_launch);
    try testing.expectEqualStrings("https://example.org/game/", loaded.settings.mirror_base);
    try testing.expect(!loaded.settings.dpi_awareness);
    try testing.expectEqual(Language.en_us, loaded.properties.language);
    try testing.expect(!loaded.settings.log);
    try testing.expectEqual(LogLevel.ERROR, loaded.settings.log_level);
    try testing.expectEqual(@as(u32, 8), loaded.settings.downloading_concurrent_threads);
    try testing.expect(!loaded.jvm.use_discrete_settings);
    try testing.expect(!loaded.launch.check_resources);
    try testing.expect(!loaded.launch.auto_completion);
    try testing.expect(!loaded.instances.auto_parse);
    try testing.expectEqual(schema_version, loaded.properties.schema_version);
    try testing.expectEqual(@as(usize, 2), loaded.jvm.paths.len);
    try testing.expectEqualStrings("D:\\jdk 21\\bin\\java.exe", loaded.jvm.paths[1]);
    try testing.expectEqual(@as(usize, 2), loaded.auth.offline_usernames.len);
    try testing.expectEqualStrings("Second", loaded.auth.offline_usernames[1]);
}

test "missing file yields defaults" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings(Config.default_username, config.auth.selected_offline_username);
}

test "unknown keys and groups are ignored" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{
        .sub_path = "launcher.toml",
        .data =
        \\future_field = 1
        \\
        \\[auth]
        \\selected_offline_username = "Steve"
        \\
        \\[future_group]
        \\nested = "value"
        \\
        ,
    });

    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings("Steve", config.auth.selected_offline_username);
}

test "corrupt file is reported, not silently accepted" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "launcher.toml", .data = "[unclosed" });
    try testing.expectError(LoadError.InvalidConfig, load(a, path));
}

test "empty file seeds the startup template" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tempConfigPath(a, io_fs.Dir.fromRaw(tmp.dir));
    defer a.free(path);

    try io_fs.Dir.fromRaw(tmp.dir).writeFile(.{ .sub_path = "launcher.toml", .data = "  \r\n\t " });
    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings("zh_cn", @tagName(config.properties.language));
    try testing.expectEqual(schema_version, config.properties.schema_version);
}

test "first run seeds the embedded example document" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(a, ".");
    defer a.free(dir_path);
    const path = try std.fs.path.join(a, &.{ dir_path, "launcher.toml" });
    defer a.free(path);

    var config = try load(a, path);
    defer config.deinit(a);
    try testing.expectEqualStrings("zh_cn", @tagName(config.properties.language));
    try testing.expectEqual(schema_version, config.properties.schema_version);
    try testing.expect(config.instances.directories.len > 0);

    // The example bytes landed on disk verbatim, banner comments included.
    const seeded = try io_fs.cwd().readFileAlloc(a, path, 64 * 1024);
    defer a.free(seeded);
    try testing.expect(std.mem.indexOf(u8, seeded, "schema_version = 0") != null);
}

test "sanitize clamps memory, thread cap and repairs schema" {
    const a = testing.allocator;
    var config = Config{};
    config.jvm.mem = 1;
    config.settings.downloading_concurrent_threads = 1000;
    config.properties.schema_version = 0;
    config.sanitize(a);
    try testing.expectEqual(min_memory_mb, config.jvm.mem);
    try testing.expectEqual(max_concurrent_threads, config.settings.downloading_concurrent_threads);
    try testing.expectEqual(schema_version, config.properties.schema_version);

    config.jvm.mem = std.math.maxInt(u16);
    config.sanitize(a);
    try testing.expectEqual(max_memory_mb, config.jvm.mem);
}

test "round-trip keeps defaults for absent groups" {
    const a = testing.allocator;
    var config = try parseInto(a,
        \\[properties]
        \\language = "zh_cn"
        \\
    );
    defer config.deinit(a);
    try testing.expectEqual(Language.zh_cn, config.properties.language);
    try testing.expectEqual(Theme.system, config.settings.theme);
    try testing.expectEqualStrings(Config.default_username, config.auth.selected_offline_username);
    try testing.expectEqual(@as(u32, 2048), config.jvm.mem);
    try testing.expect(config.launch.check_resources);
    try testing.expect(config.launch.auto_completion);
    try testing.expect(config.instances.auto_parse);
    try testing.expect(config.instances.directories.len > 0);
    try testing.expectEqualStrings("", config.instances.selected);
}

test "v1 document loads without migration; moved keys fall back to defaults" {
    const a = testing.allocator;
    var config = try parseInto(a,
        \\[properties]
        \\language = "zh_cn"
        \\schema_version = 1
        \\
        \\[launcher]
        \\game_root = "C:\\games\\mc"
        \\check_assets = false
        \\
    );
    defer config.deinit(a);

    // The legacy `[launcher]` keys are ignored; directories fall back to the
    // platform root and the document is marked current on load.
    try testing.expectEqual(@as(usize, 1), config.instances.directories.len);
    try testing.expect(config.launch.check_resources);
    try testing.expect(config.launch.auto_completion);
    try testing.expectEqual(schema_version, config.properties.schema_version);
}

test "selected directory outside the list falls back to the primary root" {
    const a = testing.allocator;
    var config = try parseInto(a,
        \\[instances]
        \\directories = ["D:\\mc-a", "D:\\mc-b"]
        \\selected = "D:\\mc-missing"
        \\
    );
    defer config.deinit(a);

    try testing.expectEqualStrings("", config.instances.selected);
}

test "download mirror rejects ambiguous, insecure and credential-bearing bases" {
    for ([_][]const u8{ "http://example.org", "https://", "https://x@y", "https://x/?q", "https://x/#frag", "https://a b" }) |url| try std.testing.expect(!validMirror(url));
    try std.testing.expect(validMirror(""));
}

test "legacy empty account placeholders never become selectable rows" {
    var config = try parseInto(testing.allocator, "[auth]\noffline_usernames = [\"\", \"Alex\", \" \"]\n");
    defer config.deinit(testing.allocator);
    try testing.expectEqual(1, config.auth.offline_usernames.len);
    try testing.expectEqualStrings("Alex", config.auth.offline_usernames[0]);
}
