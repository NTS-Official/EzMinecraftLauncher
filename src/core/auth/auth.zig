//! Offline-mode identity.
//!
//! The UUID derivation mirrors Prism Launcher's
//! `MinecraftAccount::uuidFromUsername()` (the standard "OfflinePlayer" scheme
//! that every launcher and server uses): MD5 over `OfflinePlayer:<name>`, then
//! force the version-3 and RFC 4122 IETF variant bits.

const std = @import("std");

pub const Error = error{
    EmptyUsername,
    UsernameTooLong,
};

/// Vanilla rejects names outside this range, so refuse to build a session for
/// something the server would kick anyway.
pub const max_username_len = 16;

pub const Session = struct {
    name: []const u8,
    uuid: []const u8,
    access_token: []const u8 = "0",
    user_type: []const u8 = "legacy",
    clientid: []const u8 = "",
    xuid: []const u8 = "",
    /// `${auth_session}`; offline servers ignore the value but the placeholder
    /// must still substitute to something.
    session: []const u8,
    user_properties: []const u8 = "{}",
};

/// Formats `name` into the offline UUID at `out` (36 chars, lowercase).
pub fn uuidForUsername(name: []const u8, out: *[36]u8) void {
    var digest: [16]u8 = undefined;
    var hasher = std.crypto.hash.Md5.init(.{});
    hasher.update("OfflinePlayer:");
    hasher.update(name);
    hasher.final(&digest);

    // Version 3 (name-based MD5).
    digest[6] = (digest[6] & 0x0f) | 0x30;
    // RFC 4122 IETF variant.
    digest[8] = (digest[8] & 0x3f) | 0x80;

    const hex = "0123456789abcdef";
    var i: usize = 0;
    for (digest, 0..) |byte, index| {
        if (index == 4 or index == 6 or index == 8 or index == 10) {
            out[i] = '-';
            i += 1;
        }
        out[i] = hex[byte >> 4];
        out[i + 1] = hex[byte & 0x0f];
        i += 2;
    }
}

/// Builds an offline session. All memory comes from `allocator`.
pub fn offlineSession(
    allocator: std.mem.Allocator,
    name: []const u8,
) !Session {
    if (name.len == 0) return Error.EmptyUsername;
    if (name.len > max_username_len) return Error.UsernameTooLong;

    var raw: [36]u8 = undefined;
    uuidForUsername(name, &raw);
    const uuid = try allocator.dupe(u8, &raw);
    errdefer allocator.free(uuid);

    const session = try std.fmt.allocPrint(allocator, "token:{s}:{s}", .{ "0", uuid });
    errdefer allocator.free(session);

    return .{
        .name = try allocator.dupe(u8, name),
        .uuid = uuid,
        .session = session,
    };
}

pub fn deinit(session: Session, allocator: std.mem.Allocator) void {
    allocator.free(session.name);
    allocator.free(session.uuid);
    allocator.free(session.session);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectUuid(name: []const u8, expected: []const u8) !void {
    var raw: [36]u8 = undefined;
    uuidForUsername(name, &raw);
    try std.testing.expectEqualStrings(expected, &raw);
}

test "offline UUIDs match the canonical Notch/Steve values" {
    try expectUuid("Notch", "b50ad385-829d-3141-a216-7e7d7539ba7f");
    try expectUuid("Steve", "5627dd98-e6be-3c21-b8a8-e92344183641");
    try expectUuid("Player", "a01e3843-e521-3998-958a-f459800e4d11");
    try expectUuid("TestUser", "097d3392-865a-3f3c-8b4a-da1c3473466c");
}

test "offline UUID sets the version-3 and IETF variant bits" {
    var raw: [36]u8 = undefined;
    uuidForUsername("anything", &raw);
    // 15th hex digit is the version nibble.
    try std.testing.expectEqual(@as(u8, '3'), raw[14]);
    // 20th hex digit high bits must be 10xx.
    const variant = raw[19];
    try std.testing.expect(variant == '8' or variant == '9' or
        variant == 'a' or variant == 'b');
}

test "offline session builds a usable token" {
    const a = std.testing.allocator;
    const session = try offlineSession(a, "Notch");
    defer deinit(session, a);

    try std.testing.expectEqualStrings("Notch", session.name);
    try std.testing.expectEqualStrings("b50ad385-829d-3141-a216-7e7d7539ba7f", session.uuid);
    try std.testing.expectEqualStrings("token:0:b50ad385-829d-3141-a216-7e7d7539ba7f", session.session);
    try std.testing.expectEqualStrings("0", session.access_token);
}

test "offline session rejects impossible usernames" {
    const a = std.testing.allocator;
    try std.testing.expectError(Error.EmptyUsername, offlineSession(a, ""));
    try std.testing.expectError(Error.UsernameTooLong, offlineSession(a, "abcdefghijklmnopq"));
}
