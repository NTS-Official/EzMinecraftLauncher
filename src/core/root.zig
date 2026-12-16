//! Pure-std core of the launcher: no win32 UI, no rendering, no platform imports.
//!
//! The UI layer is a thin shell on top of these modules, and `zig build test`
//! exercises all of it without a window. Anything that needs a platform handle
//! is injected through `io` (see `base/io.zig`) so the core stays portable.
//!
//! The files are grouped by responsibility (mirroring how Prism Launcher and
//! HMCL split their trees into `net` / game / `auth` / launch / settings
//! packages). The flat re-exports below keep the public `mcl.*` surface
//! stable — only the on-disk layout is organized, not the API:
//!
//!   base/    process I/O infrastructure: io, io_fs, win_fs, logging
//!   storage/ launcher-owned data: paths, config, instances
//!   net/     HTTP transport, mirrors, downloads, scheduler
//!   game/    Mojang manifest domain: version, assets, natives, runtime
//!   java/    local Java runtime discovery
//!   auth/    accounts
//!   launch/  game launch: args, launch_plan, launch, pipeline
//!
//! `base/win_fs.zig` and `net/win_http.zig` stay internal: they are Windows
//! transport details, not part of the `mcl.*` facade.

pub const io = @import("base/io.zig");
pub const io_fs = @import("base/io_fs.zig");
pub const logging = @import("base/logging.zig");
pub const paths = @import("storage/paths.zig");
pub const config = @import("storage/config.zig");
pub const game_files = @import("storage/game_files.zig");
pub const instances = @import("storage/instances.zig");
pub const http = @import("net/http.zig");
pub const mirror = @import("net/mirror.zig");
pub const download = @import("net/download.zig");
pub const scheduler = @import("net/scheduler.zig");
pub const http_meta = @import("net/http_meta.zig");
pub const version = @import("game/version.zig");
pub const version_manifest = @import("game/version_manifest.zig");
pub const assets = @import("game/assets.zig");
pub const natives = @import("game/natives.zig");
pub const runtime = @import("game/runtime.zig");
pub const java = @import("java/java.zig");
pub const auth = @import("auth/auth.zig");
pub const args = @import("launch/args.zig");
pub const launch_plan = @import("launch/launch_plan.zig");
pub const launch = @import("launch/launch.zig");
pub const pipeline = @import("launch/pipeline.zig");
pub const installer = @import("launch/installer.zig");

test {
    const testing = @import("std").testing;
    // Zig 0.17 replaced refAllDeclsRecursive with the explicit, non-recursive
    // refAllDecls. Keep every core module in this list so its tests are
    // discovered when this aggregate root is used by `zig build test`.
    testing.refAllDecls(io);
    testing.refAllDecls(io_fs);
    testing.refAllDecls(logging);
    testing.refAllDecls(paths);
    testing.refAllDecls(config);
    testing.refAllDecls(game_files);
    testing.refAllDecls(instances);
    testing.refAllDecls(http);
    testing.refAllDecls(mirror);
    testing.refAllDecls(download);
    testing.refAllDecls(scheduler);
    testing.refAllDecls(http_meta);
    testing.refAllDecls(version);
    testing.refAllDecls(version_manifest);
    testing.refAllDecls(assets);
    testing.refAllDecls(natives);
    testing.refAllDecls(runtime);
    testing.refAllDecls(java);
    testing.refAllDecls(auth);
    testing.refAllDecls(args);
    testing.refAllDecls(launch_plan);
    testing.refAllDecls(launch);
    testing.refAllDecls(pipeline);
    testing.refAllDecls(installer);
}
