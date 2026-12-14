const std = @import("std");

const Blob = extern struct {
    vtable: *const extern struct {
        query_interface: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (*Blob) callconv(.winapi) u32,
        buffer_pointer: *const fn (*Blob) callconv(.winapi) [*]const u8,
        buffer_size: *const fn (*Blob) callconv(.winapi) usize,
    },
};

extern "d3dcompiler_47" fn D3DCompile(
    source: [*]const u8,
    source_size: usize,
    source_name: ?[*:0]const u8,
    defines: ?*const anyopaque,
    include: ?*const anyopaque,
    entry: [*:0]const u8,
    target: [*:0]const u8,
    flags1: u32,
    flags2: u32,
    code: *?*Blob,
    errors: *?*Blob,
) callconv(.winapi) i32;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try std.process.Args.toSlice(init.minimal.args, allocator);
    if (args.len != 6) return error.ExpectedSourceAndFourOutputPaths;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(16 * 1024 * 1024));
    const source_name = try allocator.dupeSentinel(u8, args[1], 0);
    const shaders = .{
        .{ "vsMain", "vs_4_0" },
        .{ "psGeometry", "ps_4_0" },
        .{ "psTexture", "ps_4_0" },
        .{ "psGlyph", "ps_4_0" },
    };
    inline for (shaders, 0..) |shader, i| {
        var code: ?*Blob = null;
        var diagnostics: ?*Blob = null;
        const result = D3DCompile(source.ptr, source.len, source_name, null, null, shader[0], shader[1], 0, 0, &code, &diagnostics);
        if (diagnostics) |message| {
            defer _ = message.vtable.release(message);
            const text = message.vtable.buffer_pointer(message)[0..message.vtable.buffer_size(message)];
            std.debug.print("{s}: {s}\n", .{ shader[0], std.mem.trimEnd(u8, text, "\x00\r\n") });
        }
        if (result < 0) {
            if (code) |blob| _ = blob.vtable.release(blob);
            return error.ShaderCompilationFailed;
        }
        const blob = code orelse return error.MissingShaderBytecode;
        defer _ = blob.vtable.release(blob);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[i + 2], .data = blob.vtable.buffer_pointer(blob)[0..blob.vtable.buffer_size(blob)] });
    }
}
