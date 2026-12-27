const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const linux_gl = b.option(bool, "linux-gl", "Build the standalone Linux OpenGL preview") orelse false;
    if (target.result.os.tag == .linux) {
        const linux_test_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/linux/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        const linux_test = b.addTest(.{
            .root_module = linux_test_mod,
        });
        const tests = b.step("test", "Run Linux preview's dependency-free tests");
        tests.dependOn(&b.addRunArtifact(linux_test).step);
        const model = b.createModule(.{
            .root_source_file = b.path("src/ui/plasma/model.zig"),
            .target = target,
            .optimize = optimize,
        });
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = model })).step);
        if (linux_gl) buildLinuxPreview(b, target, optimize);
        return;
    }

    // The single Win32/DirectX translation unit. Zig 0.17 removed `@cImport`,
    // so the headers are translated ahead of time by the build system itself
    // and the result is exposed as the `win32_c` module. Every other module
    // imports that one module, which also keeps a single nominal set of
    // HWND/ID3D11* types across the tree.
    const win32_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/win/win32.h"),
        .target = target,
        .optimize = optimize,
    });
    const win32_c_mod = win32_translate.createModule();

    // Pure-std logic: version parsing, rules, downloads, natives, launching,
    // configuration and logging. Kept free of win32 *and* of the UI so
    // core tests need no window or graphics device.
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

    // Win32 platform layer and build-time shader bytecode.
    const platform_win32_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/win/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform_win32_mod.addImport("win32_c", win32_c_mod);
    // Both device types use the same D3D11 renderer, DXBC and font collection.
    const driver = b.option(enum { auto, warp }, "d3d11-driver", "D3D11 device: auto (hardware, then WARP) or warp") orelse .auto;
    const device_options = b.addOptions();
    device_options.addOption(bool, "force_warp", driver == .warp);
    platform_win32_mod.addOptions("d3d11_device", device_options);
    const shader_compiler = b.addExecutable(.{
        .name = "compile_shaders",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platform/win/compile_shaders.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    shader_compiler.root_module.linkSystemLibrary("d3dcompiler_47", .{ .use_pkg_config = .no });
    const compile_shaders = b.addRunArtifact(shader_compiler);
    compile_shaders.addFileArg(b.path("src/platform/win/ui.hlsl"));
    const shader_files = b.addWriteFiles();
    inline for (.{ "vertex", "geometry", "texture", "glyph" }) |name| {
        const filename = name ++ ".dxbc";
        _ = shader_files.addCopyFile(compile_shaders.addOutputFileArg(filename), filename);
    }
    const shader_root = shader_files.add("shaders.zig",
        \\pub const vertex = @embedFile("vertex.dxbc");
        \\pub const geometry = @embedFile("geometry.dxbc");
        \\pub const texture = @embedFile("texture.dxbc");
        \\pub const glyph = @embedFile("glyph.dxbc");
    );
    platform_win32_mod.addImport("shaders", b.createModule(.{
        .root_source_file = shader_root,
        .target = target,
        .optimize = optimize,
    }));
    const shader_step = b.step("shaders", "Compile Windows UI shaders");
    shader_step.dependOn(&shader_files.step);

    // Reusable controls have no dependency on launcher pages, configuration or translations.
    const fluent = b.addModule("fluent", .{
        .root_source_file = b.path("src/ui/fluent/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    fluent.addImport("win32", platform_win32_mod);
    linkWin32Ui(fluent);

    const winui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/winui3/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const identity = b.addOptions();
    identity.addOption([]const u8, "version", @import("build.zig.zon").version);
    winui_mod.addOptions("identity", identity);
    winui_mod.addImport("fluent", fluent);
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

    linkWin32Ui(winui_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("emcl", emcl_mod);
    exe_mod.addImport("winui", winui_mod);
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
        .debug => .console,
        else => .windows,
    };

    linkWin32Ui(exe_mod);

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
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe_mod })).step);

    // Live Mojang metadata is opt-in: ordinary tests stay offline and deterministic.
    const vanilla_mod = b.createModule(.{
        .root_source_file = b.path("src/vanilla_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    vanilla_mod.addImport("emcl", emcl_mod);
    const vanilla_run = b.addRunArtifact(b.addTest(.{ .root_module = vanilla_mod }));
    vanilla_run.has_side_effects = true;
    b.step("test-vanilla", "Check live Mojang release profiles and asset indexes (metadata only)").dependOn(&vanilla_run.step);

    const win32_unit_tests = b.addTest(.{ .root_module = platform_win32_mod });
    linkWin32Ui(win32_unit_tests.root_module);
    test_step.dependOn(&b.addRunArtifact(win32_unit_tests).step);

    const test_ui = b.step("test-ui", "Test the standalone Fluent controls and example");
    test_ui.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fluent })).step);
    const example = b.createModule(.{
        .root_source_file = b.path("src/ui/examples/fluent.zig"),
        .target = target,
        .optimize = optimize,
    });
    example.addImport("fluent", fluent);
    test_ui.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = example })).step);
    test_step.dependOn(test_ui);

    // Launcher-specific UI tests run headlessly.
    const ui_unit_tests = b.addTest(.{ .root_module = winui_mod });
    linkWin32Ui(ui_unit_tests.root_module);
    test_step.dependOn(&b.addRunArtifact(ui_unit_tests).step);
}

fn buildLinuxPreview(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    const gl = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/linux/opengl.h"),
        .target = target,
        .optimize = optimize,
    });
    gl.linkSystemLibrary("glfw3", .{ .use_pkg_config = .force });
    gl.linkSystemLibrary("gl", .{ .use_pkg_config = .force });

    inline for (.{ "fontconfig", "freetype2", "harfbuzz" }) |lib|
        gl.linkSystemLibrary(lib, .{ .use_pkg_config = .force });

    const linux_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/linux/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    linux_mod.addImport("gl", gl.createModule());

    const kwin = b.option(bool, "kwin", "Enable KWin Wayland integration") orelse true;
    const desktop = b.addOptions();
    desktop.addOption(bool, "kwin", kwin);
    linux_mod.addOptions("desktop", desktop);
    if (kwin) {
        const dir = b.option([]const u8, "kwin-protocols", "Absolute Plasma Wayland protocols directory") orelse "/usr/share/plasma-wayland-protocols";
        linux_mod.linkSystemLibrary("wayland-client", .{ .use_pkg_config = .force });
        inline for (.{ "blur", "contrast" }) |name| {
            addWaylandProtocol(b, linux_mod, name, b.pathJoin(&.{ dir, name ++ ".xml" }));
        }
        // Keep builds with older wayland-protocols packages working.
        const default_xml: []const u8 = "/usr/share/wayland-protocols/staging/ext-background-effect/ext-background-effect-v1.xml";
        const background = b.option([]const u8, "background-protocol", "Absolute path to ext-background-effect-v1.xml") orelse
            if (std.Io.Dir.accessAbsolute(b.graph.io, default_xml, .{})) |_| default_xml else |_| null;
        if (background) |xml| {
            addWaylandProtocol(b, linux_mod, "background", xml);
            linux_mod.addCMacro("EMCL_BACKGROUND_EFFECT", "1");
        }
        // Only the experimental desktop integration build consumes this private XML.
        const tokamak = b.option([]const u8, "tokamak-protocol", "Absolute path to Tokamak desktop surface effects v1 XML");
        if (tokamak) |xml| addWaylandProtocol(b, linux_mod, "surface", xml);
        linux_mod.addCSourceFile(.{
            .file = b.path("src/platform/linux/kwin.c"),
            .flags = if (tokamak != null) &.{"-DEMCL_TOKAMAK_DESKTOP"} else &.{},
        });
    }
    const assets = b.addWriteFiles();
    _ = assets.addCopyFile(b.path("resources/icon.svg"), "icon.svg");
    _ = assets.addCopyFile(b.path("resources/i18n/zh_cn.json"), "zh.json");
    _ = assets.addCopyFile(b.path("resources/i18n/en_us.json"), "en.json");
    const data = assets.add("assets.zig",
        \\pub const logo = @embedFile("icon.svg");
        \\pub const zh = @embedFile("zh.json");
        \\pub const en = @embedFile("en.json");
    );
    const resources = b.createModule(.{ .root_source_file = data, .target = target, .optimize = optimize });
    linux_mod.addImport("assets", resources);
    const plasma_ui_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/plasma/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    plasma_ui_mod.addImport("linux", linux_mod);
    plasma_ui_mod.addImport("assets", resources);
    const identity = b.addOptions();
    identity.addOption([]const u8, "version", @import("build.zig.zon").version);
    plasma_ui_mod.addOptions("identity", identity);

    const preview_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/examples/plasma.zig"),
        .target = target,
        .optimize = optimize,
    });
    preview_mod.link_libc = true;
    preview_mod.addImport("plasma_ui", plasma_ui_mod);
    const preview = b.addExecutable(.{
        .name = "emcl-linux-gl",
        .root_module = preview_mod,
    });

    const install = b.step("linux-gl", "Build the Linux OpenGL preview");
    install.dependOn(&b.addInstallArtifact(preview, .{}).step);

    const run = b.addRunArtifact(preview);
    run.addPassthruArgs();
    b.step("run-linux-gl", "Run the Linux OpenGL preview without installing it").dependOn(&run.step);

    const check = b.addRunArtifact(preview);
    check.addArg("--check");
    check.has_side_effects = true;
    b.step("check-linux-gl", "Render and verify the preview on a Linux display").dependOn(&check.step);
}

fn addWaylandProtocol(b: *std.Build, mod: *std.Build.Module, comptime name: []const u8, path: []const u8) void {
    const xml: std.Build.LazyPath = .{ .cwd_relative = path };
    const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    header.addFileArg(xml);
    mod.addIncludePath(header.addOutputFileArg(name ++ ".h").dirname());
    const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    code.addFileArg(xml);
    mod.addCSourceFile(.{ .file = code.addOutputFileArg(name ++ ".c") });
}

/// System libraries used by the Windows UI and platform modules.
fn linkWin32Ui(mod: *std.Build.Module) void {
    mod.link_libc = true;
    inline for (.{
        "dwrite",
        "d3d11",
        "dxgi",
        "user32",
        "dwmapi",
        "shcore",
        "advapi32",
        "shell32",
        "ole32",
    }) |lib| {
        mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }
}
