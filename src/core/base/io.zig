//! Cross-platform execution context for core services.
//!
//! Core code depends on this small `std.Io` seam, never on a windowing or OS
//! UI module. `main` installs the thread-safe I/O and environment supplied by
//! Zig's process initializer before invoking the launcher. Tests use Zig's
//! test I/O by default.

const std = @import("std");
const builtin = @import("builtin");

var current_io: std.Io = if (builtin.is_test)
    std.testing.io
else
    std.Io.Threaded.global_single_threaded.io();

var current_environ: ?std.process.Environ = null;

pub fn install(io: std.Io, environ: std.process.Environ) void {
    current_io = io;
    current_environ = environ;
}

pub fn get() std.Io {
    return current_io;
}

/// Returns an owned copy of an environment variable supplied by the process
/// host. On Windows tests, use the global environment block when no host has
/// installed an explicit environment yet.
pub fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (current_environ) |environ| {
        return std.process.Environ.getAlloc(environ, allocator, name);
    }
    if (builtin.os.tag == .windows) {
        return std.process.Environ.getAlloc(.{ .block = std.process.Environ.Block.global }, allocator, name);
    }
    return error.EnvironmentVariableMissing;
}

/// Blocking mutex adapter; the owning app installs its thread-safe `std.Io`
/// implementation before worker threads start. Core algorithms keep the old
/// lock/unlock shape while tests and non-UI callers remain independent.
pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(get());
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(get());
    }
};

test "blocking mutex adapter acquires and releases" {
    var mutex: Mutex = .{};
    mutex.lock();
    mutex.unlock();
}
