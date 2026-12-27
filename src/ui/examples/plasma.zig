//! Standalone Linux OpenGL preview, independent of the Windows launcher.
const std = @import("std");
const plasma = @import("plasma_ui");

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const args = try std.process.Args.toSlice(init.minimal.args, init.arena.allocator());
    var check = false;
    var demo = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--check")) check = true else if (std.mem.eql(u8, arg, "--demo")) demo = true else {
            try std.Io.File.stderr().writeStreamingAll(init.io, "Usage: emcl-linux-gl [--check] [--demo]\n");
            return error.InvalidArgument;
        }
    }
    if (!demo) try plasma.run(init, check);
    if (demo or check) try plasma.preview(check);
}
