//! Pure-std core of the launcher: no capy, no win32, no rendering.
//!
//! Nothing here imports capy: the UI layer is a thin shell on top of these
//! modules, and `zig build test` exercises all of it without a window.

pub const paths = @import("paths.zig");
pub const version = @import("version.zig");
pub const auth = @import("auth.zig");
pub const args = @import("args.zig");
pub const assets = @import("assets.zig");
pub const download = @import("download.zig");
pub const natives = @import("natives.zig");
pub const java = @import("java.zig");
pub const launch = @import("launch.zig");
pub const pipeline = @import("pipeline.zig");
pub const config = @import("config.zig");
pub const instances = @import("instances.zig");
pub const logging = @import("logging.zig");
pub const http = @import("http.zig");
pub const runtime = @import("runtime.zig");

test {
    @import("std").testing.refAllDeclsRecursive(@This());
}
