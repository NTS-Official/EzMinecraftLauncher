//! Mirror routing and host health tracking.
//!
//! A `MirrorRouter` turns a `ResourceKind` into a prioritized list of
//! candidate URLs (mirror first, official fallback by default). Only known
//! official Mojang hosts are ever rewritten; third-party Maven URLs (e.g.
//! Fabric's maven) are passed through untouched — a mirror prefix blindly
//! glued onto a foreign path would 404 every time.
//!
//! `HostHealthTable` is a fixed 32-slot, zero-allocation map from lowercase
//! host hash to consecutive-failure state. Three consecutive failures put a
//! host into exponential-backoff cooldown (15s → 30s → 60s → capped at
//! 120s); any success clears the state. HTTP 404 is deliberately *not* a
//! failure: a single file missing from one mirror is normal replication lag,
//! not a host fault, and must not blacklist the whole mirror.

const std = @import("std");
const core_io = @import("../base/io.zig");

pub const max_candidates = 4;

// ---------------------------------------------------------------------------
// Resources
// ---------------------------------------------------------------------------

/// What a download wants, expressed independently of any particular host.
/// `explicit_url` keeps plain direct-URL behavior fully compatible.
pub const ResourceKind = union(enum) {
    /// Content-addressed object at `<base>/<hh>/<hash>`.
    asset: struct { hash: [20]u8 },
    /// `libraries.minecraft.net/<rel_path>` or an explicit Maven URL.
    library: struct { rel_path: []const u8, explicit_url: ?[]const u8 = null },
    /// The version's client jar; always an explicit Mojang URL.
    client: struct { explicit_url: []const u8 },
    /// Mutable JSON/XML metadata (version manifest, asset indexes without a
    /// published SHA-1, ...).
    metadata: struct { explicit_url: []const u8 },
};

pub const official_asset_base = "https://resources.download.minecraft.net";
pub const official_library_base = "https://libraries.minecraft.net";

/// Hosts whose URLs are considered safe to rewrite onto a mirror base.
pub const official_hosts = [_][]const u8{
    "resources.download.minecraft.net",
    "libraries.minecraft.net",
    "piston-meta.mojang.com",
    "piston-data.mojang.com",
    "launchermeta.mojang.com",
};

pub fn isOfficialHost(host: []const u8) bool {
    for (official_hosts) |official| {
        if (std.ascii.eqlIgnoreCase(host, official)) return true;
    }
    return false;
}

/// Extracts the host component of a `scheme://host[:port]/path` URL.
pub fn urlHost(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest = url[scheme_end + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/:?#") orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

const UrlParts = struct {
    host: []const u8,
    /// Path portion including the leading `/`; empty when the URL has none.
    path: []const u8,
};

/// Splits a URL into host and path. Returns null for URLs with no authority
/// (the router never rewrites those).
fn splitUrl(url: []const u8) ?UrlParts {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest = url[scheme_end + 3 ..];
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..path_start];
    const path = rest[path_start..];
    var host = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
    }
    if (host.len == 0) return null;
    return .{ .host = host, .path = path };
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

pub const Mode = enum {
    /// Mirror candidates first, official source as the last fallback.
    mirror_first,
    /// Ignore configured mirrors entirely (direct official connections).
    official_only,
};

pub const MirrorConfig = struct {
    mode: Mode = .mirror_first,
    /// Mirror base URLs in priority order. Each base must end with `/` and is
    /// followed verbatim by the official URL's path, e.g.
    /// `https://bmclapi2.bangbang93.com/maven/` + `org/lwjgl/.../lwjgl.jar`.
    mirrors: []const []const u8 = &.{},
};

// ---------------------------------------------------------------------------
// Host health
// ---------------------------------------------------------------------------

/// Fixed-slot host health map: no dynamic allocation, `Mutex`-guarded, with
/// an injectable monotonic clock for deterministic tests.
pub const HostHealthTable = struct {
    pub const slot_count = 32;
    /// Failures needed before a host enters cooldown.
    pub const failure_threshold: u16 = 3;
    /// Exponential backoff: 15s → 30s → 60s, capped at 120s.
    pub const base_cooldown_ms: i64 = 15_000;
    pub const max_cooldown_ms: i64 = 120_000;

    const Slot = struct {
        host: [64]u8 = undefined,
        host_len: u8 = 0,
        consecutive_failures: u16 = 0,
        /// How many times this host has entered cooldown (drives the
        /// exponential ladder; reset by any success).
        cooldown_count: u16 = 0,
        cooldown_until_ms: i64 = 0,
        used: bool = false,
    };

    const max_host_len = 64;

    slots: [slot_count]Slot = @splat(.{}),
    mutex: core_io.Mutex = .{},
    /// Monotonic milliseconds. Injectable so tests can fast-forward cooldowns.
    now_ms: *const fn (?*anyopaque) i64 = defaultNowMs,
    now_ctx: ?*anyopaque = null,

    fn defaultNowMs(_: ?*anyopaque) i64 {
        const ns: i64 = @intCast(std.Io.Timestamp.now(core_io.get(), .awake).nanoseconds);
        return @divTrunc(ns, std.time.ns_per_ms);
    }

    fn now(self: *HostHealthTable) i64 {
        return self.now_ms(self.now_ctx);
    }

    fn slotIndex(host: []const u8) usize {
        // Lowercase on the fly: hosts are case-insensitive.
        var hasher = std.hash.Wyhash.init(0x4865616C);
        for (host) |c| hasher.update(&.{std.ascii.toLower(c)});
        return @intCast(hasher.final() % slot_count);
    }

    /// Finds (or claims) the slot for `host`. Callers hold the mutex.
    fn slotForLocked(self: *HostHealthTable, host: []const u8) ?*Slot {
        if (host.len > max_host_len) return null;
        const start = slotIndex(host);
        var probe: usize = 0;
        while (probe < slot_count) : (probe += 1) {
            const slot = &self.slots[(start + probe) % slot_count];
            if (!slot.used) {
                slot.used = true;
                slot.host_len = @intCast(host.len);
                @memcpy(slot.host[0..host.len], host);
                slot.consecutive_failures = 0;
                slot.cooldown_count = 0;
                slot.cooldown_until_ms = 0;
                return slot;
            }
            if (slot.host_len == host.len and
                std.ascii.eqlIgnoreCase(slot.host[0..slot.host_len], host))
            {
                return slot;
            }
        }
        // Table full (32 distinct hosts): reuse the slot that is cooling down
        // for the least remaining time, or the first slot if none cool.
        var best = &self.slots[0];
        const now_value = self.now();
        for (&self.slots) |*slot| {
            if (slot.cooldown_until_ms <= now_value and best.cooldown_until_ms > now_value) {
                best = slot;
            }
        }
        best.host_len = @intCast(host.len);
        @memcpy(best.host[0..host.len], host);
        best.consecutive_failures = 0;
        best.cooldown_count = 0;
        best.cooldown_until_ms = 0;
        return best;
    }

    fn findSlotLocked(self: *HostHealthTable, host: []const u8) ?*Slot {
        if (host.len > max_host_len) return null;
        const start = slotIndex(host);
        var probe: usize = 0;
        while (probe < slot_count) : (probe += 1) {
            const slot = &self.slots[(start + probe) % slot_count];
            if (!slot.used) return null;
            if (slot.host_len == host.len and
                std.ascii.eqlIgnoreCase(slot.host[0..slot.host_len], host))
            {
                return slot;
            }
        }
        return null;
    }

    /// Records one failure (connect/timeout/5xx/checksum). At
    /// `failure_threshold` consecutive failures the host enters exponential
    /// backoff cooldown.
    pub fn recordFailure(self: *HostHealthTable, host: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.slotForLocked(host) orelse return;
        slot.consecutive_failures += 1;
        const now_value = self.now();
        if (slot.consecutive_failures >= failure_threshold and
            now_value >= slot.cooldown_until_ms)
        {
            // Exponential ladder on *cooldown cycles*: the host escalates only
            // when it keeps failing after a cooldown has already expired —
            // 15s → 30s → 60s → capped at 120s.
            const exponent: u6 = @intCast(@min(slot.cooldown_count, 3));
            const doubling: i64 = @as(i64, 1) << exponent;
            slot.cooldown_until_ms = now_value + @min(base_cooldown_ms * doubling, max_cooldown_ms);
            slot.cooldown_count += 1;
        }
    }

    /// Any success immediately clears the failure count and cooldown.
    pub fn recordSuccess(self: *HostHealthTable, host: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.findSlotLocked(host) orelse return;
        slot.consecutive_failures = 0;
        slot.cooldown_count = 0;
        slot.cooldown_until_ms = 0;
    }

    pub fn isCooling(self: *HostHealthTable, host: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.findSlotLocked(host) orelse return false;
        return self.now() < slot.cooldown_until_ms;
    }

    /// `0` when the host is not cooling; otherwise the remaining cooldown in
    /// milliseconds. Used by the candidate ordering fallback.
    pub fn remainingCooldownMs(self: *HostHealthTable, host: []const u8) i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const slot = self.findSlotLocked(host) orelse return 0;
        const remaining = slot.cooldown_until_ms - self.now();
        return if (remaining > 0) remaining else 0;
    }
};

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

pub const MirrorRouter = struct {
    config: MirrorConfig,
    health: *HostHealthTable,

    pub fn init(config: MirrorConfig, health: *HostHealthTable) MirrorRouter {
        return .{ .config = config, .health = health };
    }

    /// Formats up to `max_candidates` candidate URLs into `buf_pool` and
    /// returns how many were written into `out_urls`. Order: by configured
    /// priority, then health-adjusted (cooling hosts demoted, and among the
    /// cooling ones the earliest expiry first, so a fully-cooled candidate set
    /// still yields a deterministic best effort instead of deadlocking).
    pub fn resolveCandidates(
        self: *MirrorRouter,
        resource: ResourceKind,
        buf_pool: []u8,
        out_urls: *[max_candidates][]const u8,
    ) usize {
        const count = self.genCandidates(resource, buf_pool, out_urls);
        self.orderByHealth(out_urls[0..count]);
        return count;
    }

    /// Health feedback: any error except "not found" counts against the host.
    pub fn recordUrlFailure(self: *MirrorRouter, url: []const u8, err: anyerror) void {
        // A missing file on one mirror is replication lag, not a host fault.
        if (err == error.NotFound) return;
        const host = urlHost(url) orelse return;
        self.health.recordFailure(host);
    }

    pub fn recordUrlSuccess(self: *MirrorRouter, url: []const u8) void {
        const host = urlHost(url) orelse return;
        self.health.recordSuccess(host);
    }

    const Candidate = struct {
        text: []const u8,
        cooling: bool,
        /// Remaining cooldown in ms (0 when not cooling); used for the
        /// earliest-expiry fallback ordering.
        remaining_ms: i64,
    };

    fn orderByHealth(self: *MirrorRouter, urls: [][]const u8) void {
        var candidates: [max_candidates]Candidate = undefined;
        for (urls, 0..) |url, i| {
            const remaining = self.health.remainingCooldownMs(urlHost(url) orelse "");
            candidates[i] = .{ .text = url, .cooling = remaining > 0, .remaining_ms = remaining };
        }
        // Stable insertion sort: non-cooling first (priority order preserved),
        // then cooling hosts by earliest expiry.
        for (1..urls.len) |i| {
            const key = candidates[i];
            const key_url = urls[i];
            var j: usize = i;
            while (j > 0) : (j -= 1) {
                const prev = candidates[j - 1];
                const key_before_prev = if (key.cooling == prev.cooling)
                    key.remaining_ms < prev.remaining_ms
                else
                    !key.cooling;
                if (!key_before_prev) break;
                candidates[j] = candidates[j - 1];
                urls[j] = urls[j - 1];
            }
            candidates[j] = key;
            urls[j] = key_url;
        }
    }

    fn genCandidates(
        self: *const MirrorRouter,
        resource: ResourceKind,
        buf_pool: []u8,
        out_urls: *[max_candidates][]const u8,
    ) usize {
        var used: usize = 0;
        var count: usize = 0;

        const official_url = switch (resource) {
            .asset => |a| blk: {
                var hex: [40]u8 = undefined;
                const hex_chars = "0123456789abcdef";
                for (a.hash, 0..) |byte, i| {
                    hex[i * 2] = hex_chars[byte >> 4];
                    hex[i * 2 + 1] = hex_chars[byte & 0x0f];
                }
                const hh: [2]u8 = .{ hex[0], hex[1] };
                const url = self.format(&used, buf_pool, &.{ official_asset_base, "/", hh[0..], "/", hex[0..] }) orelse break :blk null;
                break :blk url;
            },
            .library => |l| blk: {
                if (l.explicit_url) |url| {
                    // Third-party Maven URL: candidates are the URL itself,
                    // never rewritten.
                    break :blk url;
                }
                const url = self.format(&used, buf_pool, &.{ official_library_base, "/", l.rel_path }) orelse break :blk null;
                break :blk url;
            },
            .client => |c| c.explicit_url,
            .metadata => |m| m.explicit_url,
        } orelse return 0;

        // The official URL participates unless it is a foreign (non-official)
        // host, which must never be rewritten — but it is always a candidate.
        const parts = splitUrl(official_url) orelse {
            out_urls[0] = official_url;
            return 1;
        };
        const rewritable = isOfficialHost(parts.host);

        // Mirror rewrites of the official path (mirror URL = base + path).
        // The base may or may not carry a trailing slash; the official path
        // always starts with one, so exactly one separator ends up between
        // them.
        if (rewritable and self.config.mode == .mirror_first) {
            for (self.config.mirrors) |base_untrimmed| {
                if (count >= max_candidates) break;
                const base = std.mem.trimEnd(u8, base_untrimmed, "/");
                if (base.len + parts.path.len > buf_pool.len - used) continue;
                const url = self.append(&used, buf_pool, base, parts.path) orelse continue;
                out_urls[count] = url;
                count += 1;
            }
        }

        if (count < max_candidates) {
            out_urls[count] = official_url;
            count += 1;
        }
        return count;
    }

    fn format(
        self: *const MirrorRouter,
        used: *usize,
        buf_pool: []u8,
        parts: []const []const u8,
    ) ?[]const u8 {
        _ = self;
        var end = used.*;
        for (parts) |part| {
            if (end + part.len > buf_pool.len) return null;
            @memcpy(buf_pool[end .. end + part.len], part);
            end += part.len;
        }
        const slice = buf_pool[used.*..end];
        used.* = end;
        return slice;
    }

    fn append(
        self: *const MirrorRouter,
        used: *usize,
        buf_pool: []u8,
        base: []const u8,
        path: []const u8,
    ) ?[]const u8 {
        return self.format(used, buf_pool, &.{ base, path });
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeHash(hex: *const [40]u8) [20]u8 {
    var out: [20]u8 = undefined;
    for (0..20) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (@as(u8, @intCast(hi)) << 4) | @as(u8, @intCast(lo));
    }
    return out;
}

const TestClock = struct {
    value: i64 = 1_000_000,
    fn nowMs(ctx: ?*anyopaque) i64 {
        const self: *TestClock = @ptrCast(@alignCast(ctx.?));
        return self.value;
    }
    fn advance(self: *TestClock, ms: i64) void {
        self.value += ms;
    }
};

test "urlHost extracts the host" {
    try testing.expectEqualStrings("piston-data.mojang.com", urlHost("https://piston-data.mojang.com/v1/objects/x/client.jar").?);
    try testing.expectEqualStrings("localhost", urlHost("http://localhost:8080/x").?);
    try testing.expect(urlHost("not-a-url") == null);
}

test "mirror candidates rewrite official hosts and keep the official fallback last" {
    var health = HostHealthTable{};
    const mirrors = [_][]const u8{"https://mirror.example.com/maven"};
    var router = MirrorRouter.init(.{ .mirrors = &mirrors }, &health);

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;

    const count = router.resolveCandidates(
        .{ .library = .{ .rel_path = "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualStrings(
        "https://mirror.example.com/maven/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar",
        urls[0],
    );
    try testing.expectEqualStrings(
        "https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3.jar",
        urls[1],
    );
}

test "mirror asset candidates use the content-addressed path" {
    var health = HostHealthTable{};
    var router = MirrorRouter.init(.{ .mirrors = &.{"https://assets.mirror.example/"} }, &health);

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;
    const hash = makeHash("aabbccddeeff00112233445566778899aabbccdd");

    const count = router.resolveCandidates(.{ .asset = .{ .hash = hash } }, &buf, &urls);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualStrings(
        "https://assets.mirror.example/aa/aabbccddeeff00112233445566778899aabbccdd",
        urls[0],
    );
    try testing.expectEqualStrings(
        "https://resources.download.minecraft.net/aa/aabbccddeeff00112233445566778899aabbccdd",
        urls[1],
    );
}

test "third-party maven URLs are never rewritten" {
    var health = HostHealthTable{};
    const mirrors = [_][]const u8{"https://mirror.example.com/maven/"};
    var router = MirrorRouter.init(.{ .mirrors = &mirrors }, &health);

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;

    const count = router.resolveCandidates(
        .{ .library = .{ .rel_path = "", .explicit_url = "https://maven.fabricmc.net/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualStrings(
        "https://maven.fabricmc.net/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar",
        urls[0],
    );
}

test "official_only mode ignores configured mirrors" {
    var health = HostHealthTable{};
    const mirrors = [_][]const u8{"https://mirror.example.com/"};
    var router = MirrorRouter.init(.{ .mode = .official_only, .mirrors = &mirrors }, &health);

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;
    const count = router.resolveCandidates(
        .{ .client = .{ .explicit_url = "https://piston-data.mojang.com/v1/objects/abc/client.jar" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualStrings("https://piston-data.mojang.com/v1/objects/abc/client.jar", urls[0]);
}

test "piston URLs are rewritten but keep the official fallback" {
    var health = HostHealthTable{};
    var router = MirrorRouter.init(.{ .mirrors = &.{"https://mirror.example/"} }, &health);

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;
    const count = router.resolveCandidates(
        .{ .metadata = .{ .explicit_url = "https://piston-meta.mojang.com/v1/packages/x/34.json" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualStrings("https://mirror.example/v1/packages/x/34.json", urls[0]);
    try testing.expectEqualStrings("https://piston-meta.mojang.com/v1/packages/x/34.json", urls[1]);
}

test "three consecutive failures trigger exponential backoff cooldown" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const host = "mirror.example.com";

    health.recordFailure(host);
    health.recordFailure(host);
    try testing.expect(!health.isCooling(host));

    health.recordFailure(host); // 3rd failure → 15s cooldown
    try testing.expect(health.isCooling(host));
    try testing.expectEqual(@as(i64, 15_000), health.remainingCooldownMs(host));

    // Failures while already cooling do not escalate further.
    health.recordFailure(host);
    health.recordFailure(host);
    try testing.expectEqual(@as(i64, 15_000), health.remainingCooldownMs(host));

    // Once the cooldown expires and the host keeps failing, the next cycle is
    // longer (30s).
    clock.advance(16_000);
    try testing.expect(!health.isCooling(host));
    health.recordFailure(host);
    health.recordFailure(host);
    health.recordFailure(host);
    try testing.expectEqual(@as(i64, 30_000), health.remainingCooldownMs(host));
}

test "cooldown caps at 120s" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const host = "flaky.example.com";

    // Cycle 1: 15s.
    for (0..3) |_| health.recordFailure(host);
    try testing.expectEqual(@as(i64, 15_000), health.remainingCooldownMs(host));
    clock.advance(15_001);
    // Cycle 2: 30s.
    for (0..3) |_| health.recordFailure(host);
    try testing.expectEqual(@as(i64, 30_000), health.remainingCooldownMs(host));
    clock.advance(30_001);
    // Cycle 3: 60s.
    for (0..3) |_| health.recordFailure(host);
    try testing.expectEqual(@as(i64, 60_000), health.remainingCooldownMs(host));
    clock.advance(60_001);
    // Cycle 4+: capped at 120s.
    for (0..3) |_| health.recordFailure(host);
    try testing.expectEqual(@as(i64, HostHealthTable.max_cooldown_ms), health.remainingCooldownMs(host));
}

test "success clears failures and cooldown" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const host = "mirror.example.com";

    for (0..3) |_| health.recordFailure(host);
    try testing.expect(health.isCooling(host));

    health.recordSuccess(host);
    try testing.expect(!health.isCooling(host));
    try testing.expectEqual(@as(i64, 0), health.remainingCooldownMs(host));

    // Failure counter was reset: two more failures must not re-cool.
    health.recordFailure(host);
    health.recordFailure(host);
    try testing.expect(!health.isCooling(host));
}

test "cooling hosts are demoted to the back of the candidate list" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const mirrors = [_][]const u8{ "https://mirror-a.example/", "https://mirror-b.example/" };
    var router = MirrorRouter.init(.{ .mirrors = &mirrors }, &health);

    // mirror-b: 3 failures → cooling for 15s.
    for (0..3) |_| health.recordFailure("mirror-b.example");
    try testing.expect(health.isCooling("mirror-b.example"));

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;
    const count = router.resolveCandidates(
        .{ .client = .{ .explicit_url = "https://piston-data.mojang.com/v1/objects/abc/client.jar" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 3), count);
    // Official and mirror-a (healthy) come first; mirror-b is demoted.
    try testing.expectEqualStrings("https://mirror-a.example/v1/objects/abc/client.jar", urls[0]);
    try testing.expectEqualStrings("https://piston-data.mojang.com/v1/objects/abc/client.jar", urls[1]);
    try testing.expectEqualStrings("https://mirror-b.example/v1/objects/abc/client.jar", urls[2]);
}

test "when every candidate is cooling, the earliest expiry is tried first" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const mirrors = [_][]const u8{ "https://mirror-a.example/", "https://mirror-b.example/" };
    var router = MirrorRouter.init(.{ .mirrors = &mirrors }, &health);

    // mirror-a: two full failure cycles → 30s remaining; mirror-b: one cycle
    // → 15s remaining.
    for (0..3) |_| health.recordFailure("mirror-a.example");
    clock.advance(15_001);
    for (0..3) |_| health.recordFailure("mirror-a.example");
    for (0..3) |_| health.recordFailure("mirror-b.example");
    try testing.expectEqual(@as(i64, 30_000), health.remainingCooldownMs("mirror-a.example"));
    try testing.expectEqual(@as(i64, 15_000), health.remainingCooldownMs("mirror-b.example"));

    var buf: [max_candidates * 256]u8 = undefined;
    var urls: [max_candidates][]const u8 = undefined;
    const count = router.resolveCandidates(
        .{ .client = .{ .explicit_url = "https://piston-data.mojang.com/v1/objects/abc/client.jar" } },
        &buf,
        &urls,
    );
    try testing.expectEqual(@as(usize, 3), count);
    // Official host is not cooling at all → it leads; then mirror-b (15s)
    // before mirror-a (30s).
    try testing.expectEqualStrings("https://piston-data.mojang.com/v1/objects/abc/client.jar", urls[0]);
    try testing.expectEqualStrings("https://mirror-b.example/v1/objects/abc/client.jar", urls[1]);
    try testing.expectEqualStrings("https://mirror-a.example/v1/objects/abc/client.jar", urls[2]);
}

test "a cooled-down host becomes eligible again after expiry" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const host = "mirror.example.com";

    for (0..3) |_| health.recordFailure(host);
    try testing.expect(health.isCooling(host));
    clock.advance(15_001);
    try testing.expect(!health.isCooling(host));
}

test "health bookkeeping skips 404-like errors and only acts on known hosts" {
    var clock = TestClock{};
    var health = HostHealthTable{ .now_ms = TestClock.nowMs, .now_ctx = &clock };
    const mirrors = [_][]const u8{"https://mirror.example/"};
    var router = MirrorRouter.init(.{ .mirrors = &mirrors }, &health);

    // 404 must never penalize.
    router.recordUrlFailure("https://mirror.example/aa/bb", error.NotFound);
    try testing.expect(!health.isCooling("mirror.example"));

    // Other errors count...
    router.recordUrlFailure("https://mirror.example/aa/bb", error.Network);
    router.recordUrlFailure("https://mirror.example/aa/bb", error.Network);
    try testing.expect(!health.isCooling("mirror.example"));
    router.recordUrlFailure("https://mirror.example/aa/bb", error.HttpServer);
    try testing.expect(health.isCooling("mirror.example"));

    // ...and success clears again.
    router.recordUrlSuccess("https://mirror.example/aa/bb");
    try testing.expect(!health.isCooling("mirror.example"));
}
