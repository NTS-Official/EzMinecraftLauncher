//! Loader-neutral install/launch plans.
//!
//! A plan is the boundary between "metadata" and "machinery": the planner
//! turns a parsed version document (Mojang JSON shapes, 1.x through 26.x)
//! into a self-contained `LaunchPlan`, and every executor — the file
//! preparation phase, the command assembler, a future installer variant —
//! consumes only plan fields. Nothing downstream looks at Mojang library,
//! rule, or argument semantics again, so a different metadata source (e.g.
//! a loader-specific profile) can produce the same plan and reuse the whole
//! pipeline unchanged.
//!
//! All plan strings live in the arena the caller passes to `planLaunch`;
//! freeing the arena releases the whole plan. There is no deinit.

const std = @import("std");
const assets_mod = @import("../game/assets.zig");
const paths_mod = @import("../storage/paths.zig");
const version_mod = @import("../game/version.zig");

// ---------------------------------------------------------------------------
// Plan data
// ---------------------------------------------------------------------------

/// One classpath library: download coordinates plus its path relative to
/// `libraries/`. `url == null` means the artifact has no known download
/// source. Such a jar must already exist locally.
pub const LibraryPlan = struct {
    rel_path: []const u8,
    url: ?[]const u8 = null,
    sha1: ?[20]u8 = null,
    size: ?u64 = null,
};

/// The client jar download. `null` in the plan means the version declares no
/// client download; the executor still requires the jar to exist locally.
pub const ClientPlan = struct {
    url: []const u8,
    sha1: ?[20]u8 = null,
    size: ?u64 = null,
};

/// The log4j configuration file a version wants installed. `argument` is the
/// raw template (it still contains `${path}` for the executor to substitute).
pub const LogPlan = struct {
    argument: []const u8,
    file_id: []const u8,
    url: []const u8,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
};

/// The asset bundle a launch needs. The planner carries only what the
/// version JSON says; whether the index is `virtual` / `map_to_resources`
/// (and therefore reconstructed into `assets/virtual/<id>/` and
/// `<game>/resources/`) is decided by the executor from the index itself.
/// `legacy_hint` marks the pre-1.6-era index ids so an executor can skip
/// optimistically expecting a modern layout.
pub const AssetPlan = struct {
    index_id: []const u8 = "",
    index_url: ?[]const u8 = null,
    /// Published SHA-1 hex of the index JSON, when Mojang provides one.
    index_sha1: ?[]const u8 = null,
    index_size: ?u64 = null,
    legacy_hint: bool = false,

    /// True when there is an index to verify and download at all.
    pub fn hasIndex(self: AssetPlan) bool {
        return self.index_id.len > 0;
    }
};

/// Loader-neutral description of how natives reach the game.
///
/// The vanilla planner emits `none` (26.x: natives are classpath jars LWJGL
/// unpacks itself) or `extract` (through 1.18.2: bundles unzipped into
/// `${natives_directory}` before java starts). `custom` is never produced by
/// the vanilla planner; it exists so a loader-specific plan (e.g. a future
/// Cleanroom build with its own native staging) can flow through the same
/// executors. Executors switch exhaustively today: an unrecognized `custom`
/// kind is skipped with a log line instead of guessed at.
pub const NativePlan = union(enum) {
    /// No natives handling beyond what the classpath already contains.
    none: void,
    /// Bundles to unzip into the natives directory before launch.
    extract: []const version_mod.NativeArtifact,
    /// Loader-provided plan, carried verbatim.
    custom: Custom,
};

pub const Custom = struct {
    /// Short loader-chosen name, e.g. "cleanroom-natives-v1".
    kind: []const u8,
    /// Library-relative jar paths the plan stages.
    jars: []const []const u8 = &.{},
    /// Executor-defined flags, opaque to the vanilla pipeline.
    flags: []const []const u8 = &.{},
};

/// Everything an install or launch needs, decided once, up front.
pub const LaunchPlan = struct {
    version_id: []const u8,
    version_type: []const u8,
    main_class: []const u8,
    java_major: ?u32 = null,
    java_component: ?[]const u8 = null,

    /// Classpath libraries in launch order; the client jar is appended last
    /// by the executor (Prism's ordering rule).
    classpath: []const LibraryPlan = &.{},
    client: ?ClientPlan = null,

    /// Absolute natives directory (`versions/<id>/natives`), resolved even
    /// for versions that extract nothing — the version's own jvm args
    /// reference `${natives_directory}` regardless.
    natives_dir: []const u8 = "",

    native_plan: NativePlan = .none,

    /// Rules-filtered, unexpanded argument templates in launch order.
    jvm_args: []const []const u8 = &.{},
    game_args: []const []const u8 = &.{},

    log: ?LogPlan = null,

    assets: AssetPlan = .{},

    /// The directory the game runs in; legacy `map_to_resources` indexes
    /// reconstruct into `<game_dir>/resources/`.
    game_dir: []const u8,
};

// ---------------------------------------------------------------------------
// Planner
// ---------------------------------------------------------------------------

/// Index ids whose indexes are known to be pre-1.6-era (virtual layouts).
/// Modern versions name their indexes after the asset version instead.
fn isLegacyIndexId(id: []const u8) bool {
    return std.mem.eql(u8, id, "legacy") or std.mem.eql(u8, id, "pre-1.6");
}

/// Builds the launch plan for a parsed version document.
///
/// `game_dir` is where the game will run (legacy reconstruction target);
/// `dirs` supplies the launcher-owned tree (libraries/, versions/<id>/natives).
pub fn planLaunch(
    arena: std.mem.Allocator,
    dirs: *const paths_mod.GameDirs,
    version: version_mod.Version,
    version_id: []const u8,
    game_dir: []const u8,
    target: version_mod.Target,
) !LaunchPlan {
    var plan = LaunchPlan{
        .version_id = try arena.dupe(u8, version_id),
        .version_type = try arena.dupe(u8, version.type_),
        .main_class = try arena.dupe(u8, version.main_class),
        .java_major = version.java_major,
        .java_component = if (version.java_component) |component| try arena.dupe(u8, component) else null,
        .game_dir = try arena.dupe(u8, game_dir),
    };

    // ---- classpath ---------------------------------------------------------
    var classpath = std.ArrayList(LibraryPlan).empty;
    errdefer classpath.deinit(arena);
    // Some releases repeat an artifact on a second row with a natives map.
    // Filter only the classpath here; native resolution still needs both rows.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    for (version.libraries) |lib| {
        if (!lib.has_artifact or !lib.isActive(target)) continue;
        const rel_path = try lib.relativePath(arena);
        if ((try seen.getOrPut(arena, rel_path)).found_existing) continue;
        try classpath.append(arena, .{
            .rel_path = rel_path,
            .url = if (try lib.artifactUrl(arena)) |url| try arena.dupe(u8, url) else null,
            .sha1 = if (lib.sha1) |s| assets_mod.decodeHexSha1(s) else null,
            .size = lib.size,
        });
    }
    plan.classpath = try classpath.toOwnedSlice(arena);

    // ---- client ------------------------------------------------------------
    if (version.client_url) |url| {
        plan.client = .{
            .url = try arena.dupe(u8, url),
            .sha1 = if (version.client_sha1) |s| assets_mod.decodeHexSha1(s) else null,
            .size = version.client_size,
        };
    }

    // ---- natives -----------------------------------------------------------
    var native_bundles = try version.nativeArtifacts(arena, target);
    plan.native_plan = if (native_bundles.items.len > 0)
        .{ .extract = try native_bundles.toOwnedSlice(arena) }
    else
        .none;
    const natives_dir_owned = try dirs.nativesDir(version_id);
    defer dirs.allocator.free(natives_dir_owned);
    plan.natives_dir = try arena.dupe(u8, natives_dir_owned);

    // ---- arguments ---------------------------------------------------------
    var jvm = try version_mod.collectArgs(arena, version.jvm_args, target);
    plan.jvm_args = try jvm.toOwnedSlice(arena);
    var game = try version_mod.collectArgs(arena, version.game_args, target);
    plan.game_args = try game.toOwnedSlice(arena);

    // ---- log config --------------------------------------------------------
    if (version.log_url) |url| {
        plan.log = .{
            .argument = try arena.dupe(u8, version.log_arg orelse ""),
            .file_id = try arena.dupe(u8, version.log_file_id orelse "client.xml"),
            .url = try arena.dupe(u8, url),
            .sha1 = version.log_sha1,
            .size = version.log_size,
        };
    }

    // ---- assets ------------------------------------------------------------
    plan.assets = .{
        .index_id = try arena.dupe(u8, version.asset_index_id),
        .index_url = if (version.asset_index_url) |u| try arena.dupe(u8, u) else null,
        .index_sha1 = version.asset_index_sha1,
        .index_size = version.asset_index_size,
        .legacy_hint = isLegacyIndexId(version.asset_index_id),
    };

    return plan;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const modern_json =
    \\{
    \\  "id": "26.3",
    \\  "type": "release",
    \\  "mainClass": "net.minecraft.client.main.Main",
    \\  "assets": "34",
    \\  "assetIndex": {
    \\    "id": "34", "sha1": "0c8f43b2", "size": 1234,
    \\    "url": "https://piston-meta.mojang.com/v1/packages/x/34.json"
    \\  },
    \\  "downloads": {
    \\    "client": {
    \\      "sha1": "abc123", "size": 41483720,
    \\      "url": "https://piston-data.mojang.com/v1/objects/abc123/client.jar"
    \\    }
    \\  },
    \\  "javaVersion": { "component": "java-runtime-epsilon", "majorVersion": 25 },
    \\  "libraries": [
    \\    { "name": "com.example:plain:1.0" },
    \\    {
    \\      "name": "com.example:hidden:1.0",
    \\      "rules": [{ "action": "allow", "os": { "name": "osx" } }]
    \\    },
    \\    {
    \\      "name": "org.lwjgl:lwjgl:3.4.3:natives-windows",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }],
    \\      "downloads": {
    \\        "artifact": {
    \\          "path": "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
    \\          "sha1": "deadbeef", "size": 100,
    \\          "url": "https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar"
    \\        }
    \\      }
    \\    }
    \\  ],
    \\  "arguments": {
    \\    "jvm": [
    \\      { "rules": [{ "action": "allow", "os": { "name": "osx" } }], "value": "-XstartOnFirstThread" },
    \\      "-Djava.library.path=${natives_directory}",
    \\      "-cp"
    \\    ],
    \\    "game": ["--username", "${auth_player_name}"]
    \\  },
    \\  "logging": {
    \\    "client": {
    \\      "argument": "-Dlog4j.configurationFile=${path}",
    \\      "file": {
    \\        "id": "client-1.21.2.xml", "sha1": "39384bd1", "size": 1073,
    \\        "url": "https://piston-data.mojang.com/v1/objects/39384bd1/client-1.21.2.xml"
    \\      }
    \\    }
    \\  }
    \\}
;

const legacy_json =
    \\{
    \\  "id": "1.7.10",
    \\  "type": "release",
    \\  "mainClass": "net.minecraft.client.main.Main",
    \\  "assets": "legacy",
    \\  "minecraftArguments": "--username ${auth_player_name} --version 1.7.10",
    \\  "libraries": [
    \\    {
    \\      "name": "org.lwjgl.lwjgl:lwjgl:2.9.4-nightly",
    \\      "natives": { "windows": "natives-windows-${arch}" },
    \\      "extract": { "exclude": [ "META-INF/" ] },
    \\      "downloads": {
    \\        "classifiers": {
    \\          "natives-windows-64": {
    \\            "url": "https://libraries.minecraft.net/lwjgl-64.jar",
    \\            "path": "org/lwjgl/lwjgl/2.9.4-nightly/lwjgl-2.9.4-nightly-natives-windows-64.jar",
    \\            "sha1": "cafe", "size": 77
    \\          }
    \\        }
    \\      }
    \\    }
    \\  ]
    \\}
;

fn arenaState() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

test "planning a modern version produces a classpath+classpath-natives plan" {
    var state = arenaState();
    defer state.deinit();
    const arena = state.allocator();

    var dirs_state = try paths_mod.GameDirs.init(std.testing.allocator, "C:\\mc");
    defer dirs_state.deinit();

    const version = try version_mod.parse(arena, modern_json);
    const plan = try planLaunch(arena, &dirs_state, version, "26.3", "C:\\game", .{ .os = .windows, .arch = .x86_64 });

    // The osx-only library is filtered out; the natives classifier jar stays
    // on the classpath (26.x semantics).
    try std.testing.expectEqual(@as(usize, 2), plan.classpath.len);
    try std.testing.expectEqualStrings("com\\example\\plain\\1.0\\plain-1.0.jar", plan.classpath[0].rel_path);
    try std.testing.expectEqualStrings(
        "https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
        plan.classpath[1].url.?,
    );
    try std.testing.expectEqual(@as(?[20]u8, null), plan.classpath[0].sha1);

    // Client + log config + assets metadata carried as data.
    try std.testing.expectEqualStrings("https://piston-data.mojang.com/v1/objects/abc123/client.jar", plan.client.?.url);
    try std.testing.expectEqual(@as(u64, 41483720), plan.client.?.size.?);
    try std.testing.expectEqualStrings("-Dlog4j.configurationFile=${path}", plan.log.?.argument);
    try std.testing.expectEqualStrings("34", plan.assets.index_id);
    try std.testing.expect(!plan.assets.legacy_hint);

    // 26.x: no extract bundles, rules already applied to the arg templates.
    try std.testing.expect(plan.native_plan == .none);
    try std.testing.expectEqual(@as(usize, 2), plan.jvm_args.len);
    try std.testing.expectEqualStrings("--username", plan.game_args[0]);
    try std.testing.expectEqual(@as(u32, 25), plan.java_major.?);
    try std.testing.expectEqualStrings("java-runtime-epsilon", plan.java_component.?);
    try std.testing.expectEqual(@as(u64, 1073), plan.log.?.size.?);

    try std.testing.expectEqualStrings("net.minecraft.client.main.Main", plan.main_class);
    try std.testing.expectEqualStrings("C:\\game", plan.game_dir);
}

test "planning a legacy version yields extract bundles and legacy asset hint" {
    var state = arenaState();
    defer state.deinit();
    const arena = state.allocator();

    var dirs_state = try paths_mod.GameDirs.init(std.testing.allocator, "C:\\mc");
    defer dirs_state.deinit();

    const version = try version_mod.parse(arena, legacy_json);
    const plan = try planLaunch(arena, &dirs_state, version, "1.7.10", "C:\\game", .{ .os = .windows, .arch = .x86_64 });

    try std.testing.expectEqual(0, plan.classpath.len);
    try std.testing.expect(plan.native_plan == .extract);
    const bundles = plan.native_plan.extract;
    try std.testing.expectEqual(@as(usize, 1), bundles.len);
    try std.testing.expectEqualStrings("https://libraries.minecraft.net/lwjgl-64.jar", bundles[0].url);
    try std.testing.expectEqualStrings("META-INF/", bundles[0].exclude[0]);
    try std.testing.expect(std.mem.endsWith(u8, plan.natives_dir, "1.7.10\\natives"));

    try std.testing.expect(plan.assets.legacy_hint);
    try std.testing.expectEqualStrings("legacy", plan.assets.index_id);

    // minecraftArguments normalized into flat game args at plan time.
    try std.testing.expectEqual(@as(usize, 4), plan.game_args.len);
    try std.testing.expectEqualStrings("${auth_player_name}", plan.game_args[1]);
}

const ancient_json =
    \\{
    \\  "id": "a1.2.5",
    \\  "type": "old_alpha",
    \\  "mainClass": "net.minecraft.client.MinecraftApplet",
    \\  "libraries": []
    \\}
;

test "a version with no assetIndex and no logging plans clean empties" {
    var state = arenaState();
    defer state.deinit();
    const arena = state.allocator();

    var dirs_state = try paths_mod.GameDirs.init(std.testing.allocator, "C:\\mc");
    defer dirs_state.deinit();

    const version = try version_mod.parse(arena, ancient_json);
    const plan = try planLaunch(arena, &dirs_state, version, "a1.2.5", "C:\\game", .{ .os = .windows, .arch = .x86_64 });

    try std.testing.expect(plan.log == null);
    try std.testing.expect(plan.client == null);
    try std.testing.expect(!plan.assets.hasIndex());
    try std.testing.expect(plan.native_plan == .none);
    try std.testing.expectEqualStrings("net.minecraft.client.MinecraftApplet", plan.main_class);
}

test "LaunchWrapper keeps positional arguments and extracts duplicate classifier-only JInput once" {
    const json =
        \\{"id":"1.0","type":"release","mainClass":"net.minecraft.launchwrapper.Launch","assets":"pre-1.6",
        \\ "minecraftArguments":"${auth_player_name} ${auth_session} --gameDir ${game_directory} --assetsDir ${game_assets}",
        \\ "libraries":[
        \\  {"name":"net.minecraft:launchwrapper:1.5"},
        \\  {"name":"net.java.jinput:jinput-platform:2.0.5","natives":{"windows":"natives-windows"},"downloads":{"classifiers":{"natives-windows":{"url":"https://example.org/jinput.jar"}}}},
        \\  {"name":"net.java.jinput:jinput-platform:2.0.5","natives":{"windows":"natives-windows"},"downloads":{"classifiers":{"natives-windows":{"url":"https://example.org/jinput.jar"}}}}
        \\ ]}
    ;
    var state = arenaState();
    defer state.deinit();
    const arena = state.allocator();
    var dirs = try paths_mod.GameDirs.init(std.testing.allocator, "C:\\mc");
    defer dirs.deinit();
    const v = try version_mod.parse(arena, json);
    const plan = try planLaunch(arena, &dirs, v, v.id, "C:\\game", .{ .os = .windows, .arch = .x86_64 });
    try std.testing.expectEqual(1, plan.classpath.len);
    try std.testing.expectEqualStrings("https://libraries.minecraft.net/net/minecraft/launchwrapper/1.5/launchwrapper-1.5.jar", plan.classpath[0].url.?);
    try std.testing.expectEqual(1, plan.native_plan.extract.len);
    try std.testing.expect(plan.assets.legacy_hint);
    try std.testing.expectEqualStrings("net.minecraft.launchwrapper.Launch", plan.main_class);
    try std.testing.expectEqual(6, plan.game_args.len);
    try std.testing.expectEqualStrings("${auth_player_name}", plan.game_args[0]);
    try std.testing.expectEqualStrings("${auth_session}", plan.game_args[1]);
    try std.testing.expectEqualStrings("${game_assets}", plan.game_args[5]);
}

test "LWJGL native map still contributes a distinct main artifact in classpath order" {
    const json =
        \\{"id":"1.18.2","mainClass":"Main","libraries":[
        \\  {"name":"org.lwjgl:lwjgl:3.2.2","downloads":{"artifact":{"path":"lwjgl.jar"}}},
        \\  {"name":"org.lwjgl:lwjgl:3.2.2","downloads":{"artifact":{"path":"lwjgl.jar"}},"natives":{"windows":"natives-windows"}},
        \\  {"name":"org.lwjgl:lwjgl-stb:3.2.2","downloads":{"artifact":{"path":"stb.jar"}},"natives":{"windows":"natives-windows"}}
        \\]}
    ;
    var state = arenaState();
    defer state.deinit();
    const arena = state.allocator();
    var dirs = try paths_mod.GameDirs.init(std.testing.allocator, "C:\\mc");
    defer dirs.deinit();
    const v = try version_mod.parse(arena, json);
    const plan = try planLaunch(arena, &dirs, v, v.id, "C:\\game", .{ .os = .windows, .arch = .x86_64 });
    try std.testing.expectEqual(2, plan.classpath.len);
    try std.testing.expectEqualStrings("lwjgl.jar", plan.classpath[0].rel_path);
    try std.testing.expectEqualStrings("stb.jar", plan.classpath[1].rel_path);
    try std.testing.expectEqual(2, plan.native_plan.extract.len);
}
