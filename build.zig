const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // capy is the GUI library: it owns the window and the message pump. The
    // launcher paints everything itself with Direct2D.
    const capy_dep = b.dependency("capy", .{
        .target = target,
        .optimize = optimize,
    });

    // Pure-std logic: version parsing, rules, downloads, natives, launching,
    // configuration and logging. Kept free of capy *and* of win32 so
    // `zig build test` needs no window, no GPU and no D2D import libraries.
    const emcl_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // win32 platform layer: the single cimport, Direct2D renderer, system
    // integration (theme, accent, backdrop, dark title bar).
    const platform_win32_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/win/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // UI layer: tokens, theme, control visuals, shell. It may import the
    // platform layer and the core, never the other way around.
    const ui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_mod.addImport("emcl", emcl_mod);
    ui_mod.addImport("win32", platform_win32_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("emcl", emcl_mod);
    exe_mod.addImport("ui", ui_mod);
    exe_mod.addImport("win32", platform_win32_mod);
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

    linkWin32Ui(exe);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Core tests: no win32, no capy, no window.
    const lib_unit_tests = b.addTest(.{ .root_module = emcl_mod });
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);

    // UI tests: theme tokens, control geometry and eliding. These touch
    // Direct2D types (through @cImport) but never create a window, so they run
    // headlessly in CI as well.
    const ui_unit_tests = b.addTest(.{ .root_module = ui_mod });
    linkWin32Ui(ui_unit_tests);
    test_step.dependOn(&b.addRunArtifact(ui_unit_tests).step);
}

/// Everything that reaches win32/Direct2D through `@cImport` needs libc plus
/// the D2D/DirectWrite/DWM import libraries.
fn linkWin32Ui(artifact: *std.Build.Step.Compile) void {
    artifact.linkLibC();
    artifact.linkSystemLibrary("d2d1");
    artifact.linkSystemLibrary("dwrite");
    artifact.linkSystemLibrary("user32");
    artifact.linkSystemLibrary("gdi32");
    artifact.linkSystemLibrary("dwmapi");
    artifact.linkSystemLibrary("advapi32");
}
