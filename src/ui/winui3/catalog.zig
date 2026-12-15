//! On-demand remote versions. Only the UI thread accesses Catalog; the
//! background task owns its HTTP/parse allocations and never touches the UI.

const std = @import("std");
const mcl = @import("emcl");
const manifest = mcl.version_manifest;
const Entry = manifest.Entry;

const Listing = struct {
    entries: []const Entry = &.{},
    strings: []const u8 = &.{},
    release_count: usize = 0,
    latest_release_index: ?usize = null,
};

const Refresh = struct {
    ready: std.Io.Event = .unset,
    future: std.Io.Future(anyerror!Listing) = undefined,
};

/// UI-owned; initialize with .{} and call deinit before dropping it. Use the
/// same thread-safe allocator for refresh, collect and deinit.
pub const Catalog = struct {
    listing: Listing = .{},
    pending: ?*Refresh = null,
};

/// Starts fetching the official manifest in the background. If a refresh is
/// already pending (including an uncollected result), leaves it in place.
pub fn refresh(catalog: *Catalog, gpa: std.mem.Allocator) !void {
    try startRefresh(catalog, gpa, mcl.installer.default_manifest_url);
}

fn startRefresh(catalog: *Catalog, gpa: std.mem.Allocator, url: []const u8) !void {
    if (busy(catalog)) return;
    const pending = try gpa.create(Refresh);
    errdefer gpa.destroy(pending);
    pending.* = .{};
    const io = mcl.io.get();
    pending.future = try io.concurrent(fetchListing, .{ io, gpa, url, &pending.ready });
    catalog.pending = pending;
}

/// True until the UI collects the result or closes the catalog.
pub fn busy(catalog: *const Catalog) bool {
    return catalog.pending != null;
}

/// For UI tick: false if nothing is ready, true after replacing the listing.
/// Fetch errors are returned once and leave the previous listing intact.
pub fn collect(catalog: *Catalog, gpa: std.mem.Allocator) !bool {
    const pending = catalog.pending orelse return false;
    if (!pending.ready.isSet()) return false;
    const result = pending.future.await(mcl.io.get());
    catalog.pending = null;
    gpa.destroy(pending);
    const listing = try result;
    freeListing(gpa, catalog.listing);
    catalog.listing = listing;
    return true;
}

/// Cancels and waits for any pending fetch before freeing its state. Safe to
/// call again on the reset catalog.
pub fn deinit(catalog: *Catalog, gpa: std.mem.Allocator) void {
    if (catalog.pending) |pending| {
        if (pending.future.cancel(mcl.io.get())) |listing| {
            freeListing(gpa, listing);
        } else |_| {
            // No UI remains to report the fetch error; errors own no listing.
        }
        gpa.destroy(pending);
    }
    freeListing(gpa, catalog.listing);
    catalog.* = .{};
}

/// Borrowed until the next successful collect or deinit. Each kind keeps the
/// manifest order. release_time is YYYY-MM-DD (empty if unavailable).
pub fn rows(catalog: *const Catalog, kind: manifest.Kind) []const Entry {
    const listing = catalog.listing;
    return switch (kind) {
        .release => listing.entries[0..listing.release_count],
        .snapshot => listing.entries[listing.release_count..],
        .old_beta, .old_alpha, .other => &.{},
    };
}

/// Borrowed on the same terms as rows. Null if the manifest's latest release
/// is absent or filtered out, even when other releases are available.
pub fn latestRelease(catalog: *const Catalog) ?Entry {
    const index = catalog.listing.latest_release_index orelse return null;
    return catalog.listing.entries[index];
}

fn fetchListing(io: std.Io, gpa: std.mem.Allocator, url: []const u8, ready: *std.Io.Event) anyerror!Listing {
    defer ready.set(io);
    try io.checkCancel();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const remote = try mcl.installer.listRemoteVersions(gpa, scratch.allocator(), url, &.{});
    try io.checkCancel();
    return packListing(gpa, remote);
}

fn freeListing(gpa: std.mem.Allocator, listing: Listing) void {
    gpa.free(listing.entries);
    gpa.free(listing.strings);
}

fn installable(entry: Entry) bool {
    return entry.url.len != 0 and manifest.isVanillaEntry(entry);
}

fn releaseDate(timestamp: []const u8) []const u8 {
    if (timestamp.len < 10 or (timestamp.len > 10 and timestamp[10] != 'T')) return "";
    for (timestamp[0..10], 0..) |ch, i| {
        if (i == 4 or i == 7) {
            if (ch != '-') return "";
        } else if (!std.ascii.isDigit(ch)) return "";
    }
    return timestamp[0..10];
}

fn copyString(remaining: *[]u8, text: []const u8) []const u8 {
    const target = remaining.*[0..text.len];
    @memcpy(target, text);
    remaining.* = remaining.*[text.len..];
    return target;
}

fn packListing(gpa: std.mem.Allocator, remote: manifest.Catalog) !Listing {
    // The parser also returns an empty catalog for a missing versions array.
    if (remote.entries.len == 0) return error.EmptyRemoteCatalog;
    var count: usize = 0;
    var release_count: usize = 0;
    var string_bytes: usize = 0;
    for (remote.entries) |entry| {
        if (!installable(entry)) continue;
        count += 1;
        release_count += @intFromBool(entry.kind == .release);
        string_bytes += entry.id.len + entry.url.len + (if (entry.sha1) |sha1| sha1.len else 0) + releaseDate(entry.release_time).len;
    }
    if (count == 0) return .{};

    const entries = try gpa.alloc(Entry, count);
    errdefer gpa.free(entries);
    const strings = try gpa.alloc(u8, string_bytes);
    var remaining = strings;
    var next_release: usize = 0;
    var next_snapshot: usize = release_count;
    var latest_release_index: ?usize = null;
    for (remote.entries) |entry| {
        if (!installable(entry)) continue;
        const next = if (entry.kind == .release) &next_release else &next_snapshot;
        if (entry.kind == .release and latest_release_index == null) {
            if (remote.latest_release) |latest| {
                if (std.mem.eql(u8, latest, entry.id)) latest_release_index = next.*;
            }
        }
        entries[next.*] = .{
            .id = copyString(&remaining, entry.id),
            .kind = entry.kind,
            .url = copyString(&remaining, entry.url),
            .sha1 = if (entry.sha1) |sha1| copyString(&remaining, sha1) else null,
            .release_time = copyString(&remaining, releaseDate(entry.release_time)),
        };
        next.* += 1;
    }
    return .{
        .entries = entries,
        .strings = strings,
        .release_count = release_count,
        .latest_release_index = latest_release_index,
    };
}

const test_manifest =
    \\{"latest":{"release":"26.1.2","snapshot":"26.2-snapshot-2"},"versions":[
    \\  {"id":"26.2-snapshot-2","type":"snapshot","url":"https://example.test/s2","releaseTime":"2026-05-12T10:03:04+00:00"},
    \\  {"id":"27.1","type":"release","url":"https://example.test/future"},
    \\  {"id":"26.3","type":"release","url":"https://example.test/r3","releaseTime":"invalid"},
    \\  {"id":"1.21.11","type":"release","url":"https://example.test/old"},
    \\  {"id":"26.1.2","type":"release","url":"https://example.test/r12","sha1":"0123456789abcdef0123456789abcdef01234567","releaseTime":"2026-04-09T00:00:00Z"},
    \\  {"id":"26.2-snapshot-1","type":"snapshot","url":"https://example.test/s1"},
    \\  {"id":"26.1/../bad","type":"release","url":"https://example.test/unsafe"},
    \\  {"id":"26.1.","type":"release","url":"https://example.test/alias"},
    \\  {"id":"26.x","type":"release","url":"https://example.test/not-a-version"},
    \\  {"id":"1.12.2","type":"release","url":"https://example.test/legacy","releaseTime":"2017-09-18T08:39:46Z"},
    \\  {"id":"1.8.9","type":"release","url":""},
    \\  {"id":"1.0","type":"release","url":"https://example.test/first"},
    \\  {"id":"1.21.11","type":"snapshot","url":"https://example.test/wrong-channel"},
    \\  {"id":"26.2","type":"old_beta","url":"https://example.test/beta"}
    \\]}
;

fn expectPackedManifest(gpa: std.mem.Allocator) !void {
    const listing = blk: {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const input = try scratch.allocator().dupe(u8, test_manifest);
        break :blk try packListing(gpa, try manifest.parseCatalog(scratch.allocator(), input));
    };
    var catalog: Catalog = .{ .listing = listing };
    defer deinit(&catalog, gpa);

    const releases = rows(&catalog, .release);
    try std.testing.expectEqual(@as(usize, 5), releases.len);
    try std.testing.expectEqualStrings("26.3", releases[0].id);
    try std.testing.expectEqualStrings("", releases[0].release_time);
    try std.testing.expectEqualStrings("1.21.11", releases[1].id);
    try std.testing.expectEqualStrings("26.1.2", releases[2].id);
    try std.testing.expectEqualStrings("1.12.2", releases[3].id);
    try std.testing.expectEqualStrings("2017-09-18", releases[3].release_time);
    try std.testing.expectEqualStrings("1.0", releases[4].id);
    try std.testing.expectEqualStrings("https://example.test/first", releases[4].url);
    const snapshots = rows(&catalog, .snapshot);
    try std.testing.expectEqual(@as(usize, 2), snapshots.len);
    try std.testing.expectEqualStrings("26.2-snapshot-2", snapshots[0].id);
    try std.testing.expectEqualStrings("2026-05-12", snapshots[0].release_time);
    try std.testing.expectEqualStrings("26.2-snapshot-1", snapshots[1].id);
    try std.testing.expectEqual(null, snapshots[1].sha1);
    try std.testing.expectEqual(@as(usize, 0), rows(&catalog, .old_beta).len);
    const latest = latestRelease(&catalog) orelse return error.TestExpectedLatestRelease;
    try std.testing.expectEqualStrings("26.1.2", latest.id);
    try std.testing.expectEqualStrings("https://example.test/r12", latest.url);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", latest.sha1 orelse "");
    try std.testing.expectEqualStrings("2026-04-09", latest.release_time);
}

test "pack real manifest rows independently of parser memory and clean up on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, expectPackedManifest, .{});
}

test "latest release outside supported rows is not replaced with the first row" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const remote = try manifest.parseCatalog(scratch.allocator(),
        \\{"latest":{"release":"27.1"},"versions":[
        \\  {"id":"27.1","type":"release","url":"https://example.test/new"},
        \\  {"id":"26.3","type":"release","url":"https://example.test/old"}
        \\]}
    );
    var catalog: Catalog = .{ .listing = try packListing(gpa, remote) };
    defer deinit(&catalog, gpa);
    try std.testing.expectEqual(@as(usize, 1), rows(&catalog, .release).len);
    try std.testing.expectEqual(null, latestRelease(&catalog));
}

test "default catalog needs no work or cleanup" {
    const gpa = std.testing.allocator;
    var catalog: Catalog = .{};
    defer deinit(&catalog, gpa);
    try std.testing.expect(!busy(&catalog));
    try std.testing.expect(!try collect(&catalog, gpa));
    try std.testing.expectEqual(@as(usize, 0), rows(&catalog, .release).len);
    try std.testing.expectEqual(null, latestRelease(&catalog));
    deinit(&catalog, gpa);
}

fn respondManifest(listener: *std.Io.net.Server, body: []const u8) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buf: [1024]u8 = undefined;
    var write_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try request.respond(body, .{ .keep_alive = false });
}

test "collect reports a failed refresh once and preserves the old rows" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var catalog: Catalog = .{};
    defer deinit(&catalog, gpa);
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/manifest", .{listener.socket.address.getPort()});

    try startRefresh(&catalog, gpa, url);
    try refresh(&catalog, gpa); // A second refresh must leave the first in place.
    try std.testing.expect(busy(&catalog));
    try std.testing.expect(!try collect(&catalog, gpa));
    try respondManifest(&listener, test_manifest);
    try (catalog.pending orelse return error.TestExpectedRefresh).ready.wait(io);
    try std.testing.expect(try collect(&catalog, gpa));
    const old_rows = rows(&catalog, .release);

    try startRefresh(&catalog, gpa, url);
    try respondManifest(&listener, "{}");
    try (catalog.pending orelse return error.TestExpectedRefresh).ready.wait(io);
    try std.testing.expectError(error.EmptyRemoteCatalog, collect(&catalog, gpa));
    try std.testing.expect(!busy(&catalog));
    try std.testing.expect(!try collect(&catalog, gpa));
    try std.testing.expectEqual(old_rows.ptr, rows(&catalog, .release).ptr);
}

test "deinit cancels a refresh while its HTTP peer withholds a response" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var catalog: Catalog = .{};
    defer deinit(&catalog, gpa);
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/manifest", .{listener.socket.address.getPort()});
    try startRefresh(&catalog, gpa, url);
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    // Read the complete request before canceling, while the peer stays open.
    var http_reader: std.http.Reader = .{
        .in = &reader.interface,
        .state = .ready,
        .interface = undefined,
        .max_head_len = read_buf.len,
        .side = .request,
    };
    _ = try http_reader.receiveHead();
    deinit(&catalog, gpa);
    try std.testing.expect(!busy(&catalog));
}
