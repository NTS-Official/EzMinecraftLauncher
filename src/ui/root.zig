//! Module root for the UI layer: design tokens, runtime theme, the hand-painted
//! control visuals and the application shell.

const std = @import("std");

pub const tokens = @import("tokens.zig");
pub const theme = @import("theme.zig");
pub const widgets = @import("widgets.zig");
pub const text_field = @import("text_field.zig");
pub const logfmt = @import("logfmt.zig");
// `shell.zig` is intentionally *not* exported here: it drives a real window
// through capy, so it is compiled as part of the executable module (which owns
// the capy import) while this module stays headless and testable.

test {
    std.testing.refAllDeclsRecursive(@This());
}