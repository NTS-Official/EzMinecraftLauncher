const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // capy is the GUI library. installCapyDependencies() is applied to the
    // capy module itself, so importing it pulls in comctl32/gdi32/gdiplus,
    // the win32 resource file, zigwin32 and zigimg automatically.
    const capy_dep = b.dependency("capy", .{
        .target = target,
        .optimize = optimize,
    });

    // Pure-std logic: version parsing, rules, downloads, natives, launching.
    // Kept free of capy so `zig build test` needs no window and no GPU.
    const mcl_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("mcl", mcl_mod);
    exe_mod.addImport("capy", capy_dep.module("capy"));

    // Our own manifest, emitted as *numeric* RT_MANIFEST(24)/1. See
    // src/platform/win/resource.rc: capy's resource.rc uses the symbolic "MANIFEST"
    // type, which Zig's resource compiler turns into a string-typed resource
    // that Windows ignores — which in turn leaves the process on comctl32
    // 5.82 and makes ICC_STANDARD_CLASSES fail.
    exe_mod.addWin32ResourceFile(.{ .file = b.path("src/platform/win/resource.rc") });

    const exe = b.addExecutable(.{
        .name = "EzMinecraftLauncher",
        .root_module = exe_mod,
    });
    // Debug keeps a console so --print-command output is visible.
    exe.subsystem = switch (optimize) {
        .Debug => .Console,
        else => .Windows,
    };

    // The renderer reaches win32/Direct2D through @cImport, so the executable
    // needs libc plus the D2D/DirectWrite import libraries.
    exe.linkLibC();
    exe.linkSystemLibrary("d2d1");
    exe.linkSystemLibrary("dwrite");
    exe.linkSystemLibrary("user32");
    exe.linkSystemLibrary("gdi32");

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const lib_unit_tests = b.addTest(.{ .root_module = mcl_mod });
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);
}
