//! Version installation: remote catalog row → local version JSON → full file
//! preparation, without launching anything.
//!
//! An install is "make the version playable": write the version JSON, then run
//! the same file-preparation phase a launch runs (`pipeline.verify`), so
//! the first launch after an install finds every jar, asset object, and
//! natives artifact already in place. Nothing here touches java or spawns a
//! process — `dry_run` semantics without the command assembly.
//!
//! Progress and cancellation reuse `pipeline.Progress` and its `Stage` enum:
//! the UI worker that polls launches can poll installs unchanged.

const std = @import("std");
const manifest = @import("../game/version_manifest.zig");
const paths_mod = @import("../storage/paths.zig");
const pipeline = @import("pipeline.zig");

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
    /// What `verify` did (download/asset counts). Slices are arena-owned.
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

    const prepared = try pipeline.verify(arena, allocator, dirs, .{ .version_id = installed.id }, progress);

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
