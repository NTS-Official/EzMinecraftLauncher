//! Launcher-specific Windows pages, commands, translations and log formatting.
const std = @import("std");
pub const logfmt = @import("logfmt.zig");
pub const l10n = @import("l10n.zig");
pub const shell = @import("shell.zig");

test {
    _ = @import("layout.zig");
    std.testing.refAllDecls(logfmt);
    std.testing.refAllDecls(l10n);
}
