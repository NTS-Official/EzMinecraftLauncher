//! Pure-std core of the launcher: no win32, no rendering, no platform imports.
//!
//! The UI layer is a thin shell on top of these modules, and `zig build test`
//! exercises all of it without a window. Anything that needs a platform handle
//! is injected through `io` (see `io.zig`) so the core stays portable.

pub const io = @import("io.zig");
pub const io_fs = @import("io_fs.zig");
pub const paths = @import("paths.zig");
pub const version = @import("version.zig");
pub const auth = @import("auth.zig");
pub const args = @import("args.zig");
pub const assets = @import("assets.zig");
pub const download = @import("download.zig");
pub const scheduler = @import("scheduler.zig");
pub const mirror = @import("mirror.zig");
pub const http_meta = @import("http_meta.zig");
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
    const testing = @import("std").testing;
    // Zig 0.17 replaced refAllDeclsRecursive with the explicit, non-recursive
    // refAllDecls. Keep every core module in this list so its tests are
    // discovered when this aggregate root is used by `zig build test`.
    testing.refAllDecls(io);
    testing.refAllDecls(io_fs);
    testing.refAllDecls(paths);
    testing.refAllDecls(version);
    testing.refAllDecls(auth);
    testing.refAllDecls(args);
    testing.refAllDecls(assets);
    testing.refAllDecls(download);
    testing.refAllDecls(scheduler);
    testing.refAllDecls(mirror);
    testing.refAllDecls(http_meta);
    testing.refAllDecls(natives);
    testing.refAllDecls(java);
    testing.refAllDecls(launch);
    testing.refAllDecls(pipeline);
    testing.refAllDecls(config);
    testing.refAllDecls(instances);
    testing.refAllDecls(logging);
    testing.refAllDecls(http);
    testing.refAllDecls(runtime);
}
