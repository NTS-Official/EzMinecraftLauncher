const l10n = @import("l10n.zig");
pub const Key = enum { name, size, modified, refresh, up, locate, enter, enable, disable, backup, scanning, empty, failed, conflict, changed, saved, running, working, root, unsafe, unavailable, enabled, disabled };
pub fn text(lang: l10n.Lang, key: Key) []const u8 {
    return l10n.text(lang, switch (key) {
        .refresh => .refresh,
        inline else => |tag| @field(l10n.Key, "files_" ++ @tagName(tag)),
    });
}
