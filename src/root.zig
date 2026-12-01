//! Pure-std logic for the Minecraft launcher demo.
//!
//! Nothing here imports capy: the UI layer is a thin shell on top of these
//! modules, and `zig build test` exercises all of it without a window.

pub const paths = @import("mc/paths.zig");
pub const version = @import("mc/version.zig");
pub const auth = @import("mc/auth.zig");
pub const args = @import("mc/args.zig");
pub const assets = @import("mc/assets.zig");
pub const download = @import("mc/download.zig");
pub const natives = @import("mc/natives.zig");
pub const java = @import("mc/java.zig");
pub const launch = @import("mc/launch.zig");
pub const pipeline = @import("mc/pipeline.zig");

test {
    @import("std").testing.refAllDeclsRecursive(@This());
}
