const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const hybrid = b.option(bool, "hybrid", "Use the hybrid painter") orelse false;

    // The single Win32/DirectX translation unit. Zig 0.17 removed `@cImport`,
    // so the headers are translated ahead of time by the build system itself
    // and the result is exposed as the `win32_c` module. Every other module
    // imports that one module, which also keeps a single nominal set of
    // HWND/ID2D1* types across the tree.
    const win32_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/win/win32.h"),
        .target = target,
        .optimize = optimize,
    });
    const win32_c_mod = win32_translate.createModule();

    // Pure-std logic: version parsing, rules, downloads, natives, launching,
    // configuration and logging. Kept free of win32 *and* of the UI so
    // `zig build test` needs no window, no GPU and no D2D import libraries.
    const emcl_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const jsonz_dep = b.dependency("jsonz", .{ .target = target, .optimize = optimize });
    emcl_mod.addImport("jsonz", jsonz_dep.module("jsonz"));
    // TOML (parsing) for the launcher.toml settings document.
    const toml_dep = b.dependency("toml", .{ .target = target, .optimize = optimize });
    emcl_mod.addImport("toml", toml_dep.module("toml"));

    // First-startup config templates: `@embedFile` cannot reach outside the
    // module root, so the example documents are copied into a generated
    // directory that also holds a tiny embedding module.
    const config_wf = b.addWriteFiles();
    _ = config_wf.addCopyFile(b.path("resources/examples/launcher_release.toml"), "config_toml/launcher_release.toml");
    _ = config_wf.addCopyFile(b.path("resources/examples/launcher_debug.toml"), "config_toml/launcher_debug.toml");
    _ = config_wf.add("config_toml/embedded.zig",
        \\pub const release = @embedFile("launcher_release.toml");
        \\pub const debug = @embedFile("launcher_debug.toml");
    );
    const config_embed_mod = b.createModule(.{
        .root_source_file = config_wf.getDirectory().path(b, "config_toml/embedded.zig"),
        .target = target,
        .optimize = optimize,
    });
    emcl_mod.addImport("config_template", config_embed_mod);
    // The scheduler's WinHTTP transport (Windows only; the externs are
    // unreferenced elsewhere, so cross builds never need the import library).
    if (target.result.os.tag == .windows) {
        emcl_mod.linkSystemLibrary("winhttp", .{ .use_pkg_config = .no });
    }

    // Win32 platform layer: the translated headers, the Direct2D renderer, the
    // composition host that owns the toplevel window, and system integration
    // (theme, accent, backdrop, dark title bar).
    const platform_win32_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/win/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform_win32_mod.addImport("win32_c", win32_c_mod);
    const platform_options = b.addOptions();
    platform_options.addOption(bool, "hybrid", hybrid);
    platform_win32_mod.addOptions("platform_options", platform_options);

    // Linux platform (PLACEHOLDER)
    const platform_linux_mod = b.createModule(.{ .root_source_file = b.path("src/platform/linux/root.zig"), .target = target, .optimize = optimize });

    // WinUI3 layer: tokens, theme, control visuals, shell. It may import the
    // platform layer and the core, never the other way around.
    const winui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/winui3/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    winui_mod.addImport("emcl", emcl_mod);
    winui_mod.addImport("win32", platform_win32_mod);
    winui_mod.addImport("jsonz", jsonz_dep.module("jsonz"));

    // Localization resources: `@embedFile` cannot reach outside the module
    // root, so the JSON files are copied into a generated directory that also
    // holds a tiny `.zig` file embedding them (`l10n.boot` prefers the files
    // installed next to the executable and falls back to these copies).
    const i18n_wf = b.addWriteFiles();
    _ = i18n_wf.addCopyFile(b.path("resources/i18n/zh_cn.json"), "i18n_json/zh_cn.json");
    _ = i18n_wf.addCopyFile(b.path("resources/i18n/en_us.json"), "i18n_json/en_us.json");
    _ = i18n_wf.add("i18n_json/embedded.zig",
        \\pub const zh_cn = @embedFile("zh_cn.json");
        \\pub const en_us = @embedFile("en_us.json");
    );
    const i18n_embed_mod = b.createModule(.{
        .root_source_file = i18n_wf.getDirectory().path(b, "i18n_json/embedded.zig"),
        .target = target,
        .optimize = optimize,
    });
    winui_mod.addImport("i18n_embed", i18n_embed_mod);

    try linkWin32Ui(winui_mod);

    // Gnome UI (PLACEHOLDER)
    const gnome_ui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/gnome/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    gnome_ui_mod.addImport("emcl", emcl_mod);
    gnome_ui_mod.addImport("linux", platform_linux_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("emcl", emcl_mod);
    exe_mod.addImport("winui", winui_mod);
    exe_mod.addImport("gnome_ui", gnome_ui_mod);
    exe_mod.addImport("win32", platform_win32_mod);

    // Our own manifest, emitted as *numeric* RT_MANIFEST(24)/1, so the process
    // starts on comctl32 6 and ICC_STANDARD_CLASSES is available. See
    // src/platform/win/resource.rc.
    exe_mod.addWin32ResourceFile(.{ .file = b.path("src/platform/win/resource.rc") });

    const exe = b.addExecutable(.{
        .name = "EzMinecraftLauncher",
        .root_module = exe_mod,
    });
    // The self-hosted (non-LLVM) codegen path drops `addWin32ResourceFile`
    // objects, which silently removes RT_MANIFEST: the process then starts
    // DPI-unaware (Windows bitmap-stretches the window) and loses comctl32 6.
    // Keep LLVM for every mode so the manifest reaches the image.
    exe.use_llvm = true;
    // Debug keeps a console so --print-command output is visible.
    exe.subsystem = switch (optimize) {
        .Debug => .console,
        else => .windows,
    };

    try linkWin32Ui(exe_mod);

    b.installArtifact(exe);

    // Ship the localization resources next to the executable; `l10n.boot`
    // reads them at startup and falls back to the embedded copies otherwise.
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("resources/i18n"),
        .install_dir = .prefix,
        .install_subdir = "resources/i18n",
    }).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Core tests: no win32, no window, no GPU.
    const lib_unit_tests = b.addTest(.{ .root_module = emcl_mod });
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);

    // UI tests: theme tokens, control geometry and eliding. These touch
    // Direct2D types through the translated headers but never create a window,
    // so they run headlessly as well.
    const ui_unit_tests = b.addTest(.{ .root_module = winui_mod });
    try linkWin32Ui(ui_unit_tests.root_module);
    test_step.dependOn(&b.addRunArtifact(ui_unit_tests).step);
}

/// Everything that reaches win32/Direct2D needs libc plus the D2D/DirectWrite/
/// DWM import libraries. The composition host additionally links d3d11, dxgi
/// and dcomp.
fn linkWin32Ui(mod: *std.Build.Module) !void {
    mod.link_libc = true;
    inline for (.{
        "d2d1",
        "dwrite",
        "d3d11",
        "dxgi",
        "user32",
        "gdi32",
        "dwmapi",
        "shcore",
        "advapi32",
        "shell32",
        "ole32",
    }) |lib| {
        mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }
}
