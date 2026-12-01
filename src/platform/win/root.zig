//! Module root for the win32 platform layer: Direct2D rendering, system
//! integration (theme, accent, backdrop) and the single win32 cimport.

pub const win32 = @import("win32.zig");
pub const d2d = @import("d2d.zig");
pub const system = @import("system.zig");