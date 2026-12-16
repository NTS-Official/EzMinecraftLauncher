//! Windows UI primitives. Applications supply data, input, time and a renderer.
const std = @import("std");
/// Optional Win32 window and composition surface for applications without an existing host.
pub const host = @import("win32").host;
pub const draw = @import("win32").renderer;
pub const render_test = if (@import("builtin").is_test) @import("win32").renderer_test else struct {};
pub const tokens = @import("tokens.zig");
pub const theme = @import("theme.zig");
pub const widgets = @import("widgets.zig");
pub const text_field = @import("text_field.zig");
pub const anim = @import("anim.zig");
pub const list = @import("list.zig");
pub const frame = @import("frame.zig");
pub const navigation = @import("navigation.zig");
pub const input = @import("input.zig");
pub const flyout = @import("flyout.zig");
pub const feedback = @import("feedback.zig");
pub const title_bar = @import("title_bar.zig");

test {
    inline for (.{ tokens, theme, widgets, text_field, anim, frame, list, navigation, input, flyout, feedback, title_bar }) |component| {
        std.testing.refAllDecls(component);
    }
}
