//! Module root for the win32 platform layer: the owned composition window,
//! D3D11 rendering on its swapchain, DirectComposition bindings and system
//! integration (theme, accent, backdrop, dark title bar).

pub const win32 = @import("win32.zig");
pub const dcomp = @import("dcomp.zig");
pub const host = @import("host.zig");
pub const renderer = @import("renderer.zig");
pub const renderer_test = if (@import("builtin").is_test) @import("renderer_test.zig") else struct {};
pub const system = @import("system.zig");
pub const bedrock = @import("bedrock.zig");
pub const mft = @import("mft.zig");
pub const tray = @import("tray.zig");
pub const sound = @import("sound.zig");

test {
    _ = tray;
    _ = bedrock;
    _ = host;
    _ = sound;
    _ = dcomp;
    _ = renderer;
    _ = @import("renderer_test.zig");
    _ = @import("gpu.zig");
    _ = @import("paint_types.zig");
    _ = @import("font_set.zig");
    _ = @import("dwrite.zig");
    _ = @import("atlas.zig");
}
