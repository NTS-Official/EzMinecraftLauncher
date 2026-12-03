//! Module root for the UI layer: design tokens, runtime theme, the hand-painted
//! control visuals and the application shell.

const std = @import("std");

pub const tokens = @import("tokens.zig");
pub const theme = @import("theme.zig");
pub const widgets = @import("widgets.zig");
pub const text_field = @import("text_field.zig");
pub const logfmt = @import("logfmt.zig");
pub const anim = @import("anim.zig");
pub const l10n = @import("l10n.zig");
// The shell owns a real window through the Win32 host. It lives in this module
// so the whole UI layer shares one set of token/widget files; the executable
// only calls `shell.run`.
pub const shell = @import("shell.zig");
// `shell.zig` is intentionally *not* exported here: it drives a real window
// through the Win32 host, so it is compiled as part of the executable module
// (which owns the `win32` import) while this module stays headless and testable.

test {
    // Zig 0.17 dropped `refAllDeclsRecursive`, so the list is explicit.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(tokens);
    std.testing.refAllDecls(theme);
    std.testing.refAllDecls(widgets);
    std.testing.refAllDecls(text_field);
    std.testing.refAllDecls(logfmt);
    std.testing.refAllDecls(anim);
    std.testing.refAllDecls(l10n);
}
