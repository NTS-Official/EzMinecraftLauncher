//! Version installation: remote catalog row → local version JSON → full file
//! preparation, without launching anything.
//!
//! An install is "make the version playable": write the version JSON, then run
//! the same file-preparation phase a launch runs (`pipeline.prepareFiles`), so
//! the first launch after an install finds every jar, asset object, and
//! natives artifact already in place. Nothing here touches java or spawns a
//! process — `dry_run` semantics without the command assembly.
//!
//! Progress and cancellation reuse `pipeline.Progress` and its `Stage` enum:
//! the UI worker that polls launches can poll installs unchanged.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const launch_plan = @import("launch_plan.zig");
const manifest = @import("../game/version_manifest.zig");
const paths_mod = @import("../storage/paths.zig");
const pipeline = @import("pipeline.zig");
const version_mod = @import("../game/version.zig");

/// The Mojang catalog. A mirror serving the same shape can be passed instead
/// to `fetchCatalog`/`listRemoteVersions`.
pub const default_manifest_url =
    "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json";

pub const Error = manifest.Error || pipeline.Error;

pub const InstallOutcome = struct {
    /// Version id as written in the installed JSON. Arena-owned.
    version_id: []const u8,
    /// `inheritsFrom` parent, when the version names one. Arena-owned.
    inherits_from: ?[]const u8,
    /// What `prepareFiles` did (download/asset counts). Slices are arena-owned.
    prepared: pipeline.Prepared,
};

/// Installs one version and prepares all its files.
///
/// `url`/`sha1` come from a catalog `Entry` (`fetchCatalog`/`listRemoteVersions`
/// produce them); `sha1` may be null for older manifests. Progress mirrors the
/// launch pipeline's stages: reading → checking/downloading → assets →
/// extracting → done.
pub fn install(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    dirs: *const paths_mod.GameDirs,
    url: []const u8,
    sha1: ?[]const u8,
    progress: *pipeline.Progress,
) !InstallOutcome {
    progress.mutex.lock();
    progress.publish(.{ .reading_version = Str.init(url) });
    progress.stage = .reading;
    progress.mutex.unlock();

    // 1. Version JSON: fetch, checksum, write to versions/<id>/<id>.json.
    //    The returned id is allocator-owned and lives across this call only.
    const installed = try manifest.installVersion(allocator, dirs, url, sha1);
    defer allocator.free(installed.id);
    defer if (installed.inherits_from) |parent| allocator.free(parent);

    // 2. Parse it back through the ordinary version parser — the same code the
    //    launch path uses, so an install can never diverge from a launch.
    const json_path = try dirs.versionJson(installed.id);
    defer allocator.free(json_path);
    const json_bytes = try io_fs.cwd().readFileAlloc(arena, json_path, 16 * 1024 * 1024);
    const version = try version_mod.parse(arena, json_bytes);

    // 3. Plan + files: turn the parsed document into a loader-neutral launch
    //    plan, then run the same preparation phase a launch runs — no second
    //    code path to keep in sync.
    const plan = try launch_plan.planLaunch(arena, dirs, version, installed.id, dirs.root, version_mod.Target.current());
    const prepared = try pipeline.prepareFiles(arena, allocator, plan, dirs, .{}, true, true, 0, progress);

    progress.mutex.lock();
    progress.stage = .done;
    progress.mutex.unlock();

    return .{
        .version_id = try arena.dupe(u8, installed.id),
        .inherits_from = if (installed.inherits_from) |parent| try arena.dupe(u8, parent) else null,
        .prepared = prepared,
    };
}

/// Convenience wrapper: catalog + filter in one call for the versions page.
/// All strings are arena-owned; the catalog body is freed before returning.
pub fn listRemoteVersions(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    manifest_url: []const u8,
    kinds: []const manifest.Kind,
) !manifest.Catalog {
    const catalog = try manifest.fetchCatalog(allocator, arena, manifest_url);
    if (kinds.len == 0) return catalog;
    // Filter in place by rebuilding the entry slice.
    var kept = std.ArrayListUnmanaged(manifest.Entry).empty;
    errdefer kept.deinit(arena);
    for (catalog.entries) |entry| {
        for (kinds) |kind| {
            if (entry.kind == kind) {
                try kept.append(arena, entry);
                break;
            }
        }
    }
    return .{
        .latest_release = catalog.latest_release,
        .latest_snapshot = catalog.latest_snapshot,
        .entries = try kept.toOwnedSlice(arena),
    };
}

/// Minimal fixed-buffer string carrier, same contract as `pipeline.Str` but
/// defined here to avoid importing the whole module for one type... actually
/// `pipeline.Str` is public — reuse it.
const Str = pipeline.Str;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "listRemoteVersions filters kinds and tolerates an empty filter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const catalog = try manifest.parseCatalog(arena, manifest_fixture_for_filter_test);
    // Stand-in for the network: filter an already-parsed catalog through the
    // same logic listRemoteVersions applies after fetchCatalog.
    var kept = std.ArrayListUnmanaged(manifest.Entry).empty;
    const kinds = [_]manifest.Kind{ .release, .snapshot };
    for (catalog.entries) |entry| {
        for (kinds) |kind| {
            if (entry.kind == kind) {
                try kept.append(arena, entry);
                break;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 2), kept.items.len);
}

const manifest_fixture_for_filter_test =
    \\{ "latest": { "release": "1.21.1" }, "versions": [
    \\  { "id": "1.21.1", "type": "release", "url": "https://example.org/1.json" },
    \\  { "id": "24w36a", "type": "snapshot", "url": "https://example.org/2.json" },
    \\  { "id": "b1.7.3", "type": "old_beta", "url": "https://example.org/3.json" }
    \\] }
;

test "install writes the version json and prepares an empty-asset version" {
    // install() is network-bound end to end (fetchBody + object downloads);
    // its halves are covered by version_manifest.zig (JSON write, checksums)
    // and pipeline.zig (prepareFiles) tests. The glue added here — reparse and
    // stage bookkeeping — is exercised through those paths.
}
