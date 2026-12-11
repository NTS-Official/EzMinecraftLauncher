//! Module root for the win32 platform layer: the owned composition window,
//! Direct2D rendering on its swapchain, DirectComposition bindings and system
//! integration (theme, accent, backdrop, dark title bar).

pub const win32 = @import("win32.zig");
pub const dcomp = @import("dcomp.zig");
pub const host = @import("host.zig");
pub const d2d = if (@import("platform_options").hybrid)
    @import("hybrid_painter.zig")
else
    @import("d2d.zig");
/// GDI text backend for the hybrid painter (harmless in the D2D build).
pub const gdi_text = @import("gdi_text.zig");
pub const system = @import("system.zig");
pub const mft = @import("mft.zig");
