//! Entry point for the launcher demo.
//!
//! Two modes share the same pipeline:
//!
//! * `--print-command <version> [username]` resolves everything, prints the
//!   fully substituted java command line and exits without launching the game.
//!   This is the headless acceptance test for the parsing/arg-substitution
//!   code.
//! * anything else opens the capy window.

const std = @import("std");
const mcl = @import("emcl");

const paths = mcl.paths;
const pipeline = mcl.pipeline;
const launch = mcl.launch;

/// capy allocates through `root.capy_allocator` when the root module declares
/// it (`internal.zig:29-49`). The SMP allocator is safe to call from the UI
/// thread and from the worker thread at the same time.
pub const capy_allocator = std.heap.smp_allocator;

/// capy's vendored zigwin32 needs the TCHAR mode pinned by the *root* module
/// (`vendor/zigwin32/win32/zig.zig` `unicode_mode`); the win32 Dropdown peer
/// uses `_T()`, so without this the build fails with
/// "'_T' requires that UNICODE be set to true or false in the root module".
pub const UNICODE = true;

/// DPI awareness is declared in `src/platform/win/app.manifest`
/// (`PerMonitorV2, PerMonitor`), which is the right place: it takes effect before
/// the first window exists, so nothing is ever painted at the wrong scale.
///
/// capy's win32 backend then calls `SetProcessDpiAwarenessContext()` again
/// (`backends/win32/backend.zig:82`). An awareness context can only be set once
/// per process, so that second call returns 0 with ERROR_ACCESS_DENIED and capy
/// logs `debug(win32): could not set dpi awareness mode; windows might look
/// blurry on high-dpi screens` — a harmless duplicate, not a real failure.
/// We keep the manifest (no blurry first frame) and stop the misleading line by
/// pinning the log level to `info`: third-party debug chatter is not our
/// diagnostics, our own `logging` module is.
pub const std_options: std.Options = .{ .log_level = .info };

const default_username = "Player";

const Options = struct {
    mode: Mode = .gui,
    version: []const u8 = "",
    username: []const u8 = default_username,
    root: ?[]const u8 = null,
    check_assets: bool = true,
    /// Only meaningful with `--print-command`: actually spawn the game instead
    /// of stopping after printing the command line.
    launch: bool = false,

    const Mode = enum { gui, print_command, list_versions, verify, install_java, diagnostics };
};

const usage =
    \\EzMinecraftLauncher - 离线 Minecraft 启动器示例
    \\
    \\用法:
    \\  EzMinecraftLauncher                         打开图形界面
    \\  EzMinecraftLauncher --print-command <版本> [用户名]
    \\                                              打印启动命令但不启动游戏
    \\  EzMinecraftLauncher --list-versions         列出已安装的 26.x 版本
    \\  EzMinecraftLauncher --verify <版本> [用户名]
    \\                                              校验并修复版本文件，不启动游戏
    \\
    \\选项:
    \\  --install-java <组件|auto> [版本]
    \\                                              下载 Mojang 提供的 Java 运行时
    \\  --root <目录>     覆盖 .minecraft 根目录（默认 %APPDATA%\.minecraft）
    \\  --no-assets       跳过资源文件校验
    \\  --help            显示本帮助
    \\
;

pub fn main() !void {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    const options = parseArgs(args) catch |err| switch (err) {
        error.HelpRequested => {
            try std.io.getStdOut().writeAll(usage);
            return;
        },
        else => {
            try std.io.getStdErr().writeAll(usage);
            return err;
        },
    };

    switch (options.mode) {
        .gui => try runGui(allocator, options),
        .print_command => try printCommand(allocator, options),
        .list_versions => try listVersions(allocator, options),
        .verify => try verifyOnly(allocator, options),
        .install_java => try installJava(allocator, options),
        .diagnostics => try exportDiagnostics(allocator, options),
    }
}

const ArgError = error{ HelpRequested, MissingValue, UnknownOption };

fn parseArgs(args: []const []const u8) ArgError!Options {
    var options = Options{};
    var index: usize = 1;
    var positional: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "--print-command")) {
            options.mode = .print_command;
        } else if (std.mem.eql(u8, arg, "--list-versions")) {
            options.mode = .list_versions;
        } else if (std.mem.eql(u8, arg, "--verify")) {
            options.mode = .verify;
        } else if (std.mem.eql(u8, arg, "--install-java")) {
            options.mode = .install_java;
        } else if (std.mem.eql(u8, arg, "--diagnostics")) {
            options.mode = .diagnostics;
        } else if (std.mem.eql(u8, arg, "--no-assets")) {
            options.check_assets = false;
        } else if (std.mem.eql(u8, arg, "--launch")) {
            options.launch = true;
        } else if (std.mem.eql(u8, arg, "--root")) {
            index += 1;
            if (index >= args.len) return error.MissingValue;
            options.root = args[index];
        } else if (std.mem.startsWith(u8, arg, "--root=")) {
            options.root = arg["--root=".len..];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            // Positional: first is the version id, second the username.
            switch (positional) {
                0 => options.version = arg,
                1 => options.username = arg,
                else => return error.UnknownOption,
            }
            positional += 1;
        }
    }

    if (options.mode == .print_command and options.version.len == 0) {
        return error.MissingValue;
    }
    if (options.mode == .verify and options.version.len == 0) {
        return error.MissingValue;
    }
    return options;
}

fn openDirs(allocator: std.mem.Allocator, options: Options) !paths.GameDirs {
    if (options.root) |root| return paths.GameDirs.init(allocator, root);
    const root = try paths.defaultRoot(allocator);
    defer allocator.free(root);
    return paths.GameDirs.init(allocator, root);
}

fn printCommand(allocator: std.mem.Allocator, options: Options) !void {
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    var progress = pipeline.Progress{};
    defer progress.deinit(allocator);

    var outcome = pipeline.run(arena_state.allocator(), allocator, &dirs, .{
        .version_id = options.version,
        .username = options.username,
        .dry_run = true,
        .check_assets = options.check_assets,
    }, &progress) catch |err| {
        std.debug.print("准备失败: {s}\n", .{@errorName(err)});
        if (progress.message().len > 0) std.debug.print("  {s}\n", .{progress.message()});
        return err;
    };
    defer outcome.deinit(allocator);

    var stdout = std.io.getStdOut().writer();
    try stdout.print("{s}\n", .{progress.command_line_buf.items});
    try stdout.print("// java: {s} ({d})\n", .{ outcome.java.path, outcome.java.major });
    try stdout.print("// libraries: {d} downloaded, assets {d} objects ({d} missing)\n", .{
        outcome.downloaded,
        outcome.assets_total,
        outcome.assets_missing,
    });

    if (options.launch) {
        // Same call the GUI's worker thread ends with (pipeline.zig run() tail),
        // except that we do not wait: the caller only wants to see the game
        // come up.
        const cwd = dirs.root;
        const child = try launch.spawn(allocator, outcome.command.argv.items, cwd);
        try stdout.print("// launched pid {d}\n", .{launch.processId(child)});
    }
}

/// 校验并修复：跑完整的准备流程（检查本地文件、补齐缺失文件、校验资源、解压本地库），
/// 但停在启动之前。GUI 的「校验并修复」走同一条 `dry_run` 路径。
fn verifyOnly(allocator: std.mem.Allocator, options: Options) !void {
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    var progress = pipeline.Progress{};
    defer progress.deinit(allocator);

    var outcome = pipeline.run(arena_state.allocator(), allocator, &dirs, .{
        .version_id = options.version,
        .username = options.username,
        .dry_run = true,
        .check_assets = options.check_assets,
    }, &progress) catch |err| {
        std.debug.print("校验失败: {s}\n", .{@errorName(err)});
        if (progress.message().len > 0) std.debug.print("  {s}\n", .{progress.message()});
        return err;
    };
    defer outcome.deinit(allocator);

    var stdout = std.io.getStdOut().writer();
    try stdout.print("版本 {s}\n", .{options.version});
    try stdout.print("java: {s} ({d})\n", .{ outcome.java.path, outcome.java.major });
    try stdout.print("下载 {d} 个文件，资源 {d} 个对象（缺失 {d}）\n", .{
        outcome.downloaded,
        outcome.assets_total,
        outcome.assets_missing,
    });
    try stdout.print("校验完成\n", .{});
}

/// 下载 Mojang 提供的 Java 运行时。
///
/// 位置参数既可以是组件名（`java-runtime-epsilon`），也可以是版本号（`26.3`）——
/// 后者会从版本 JSON 的 `javaVersion.component` 读取组件，也就是「这个版本需要哪个
/// 运行时」的官方答案。
fn installJava(allocator: std.mem.Allocator, options: Options) !void {
    var stdout = std.io.getStdOut().writer();
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    const launcher_dir = launcherDir(allocator) catch |err| {
        try stdout.print("无法确定启动器目录: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(launcher_dir);

    const component = try resolveRuntimeComponent(allocator, options.version);
    defer allocator.free(component);

    try stdout.print("组件 {s}：读取运行时清单……\n", .{component});
    var plan = mcl.runtime.fetchPlan(allocator, component, .{}) catch |err| {
        try stdout.print("获取清单失败: {s}\n", .{@errorName(err)});
        return err;
    };
    defer plan.deinit();

    const total_mib = @as(f64, @floatFromInt(plan.totalBytes())) / (1024.0 * 1024.0);
    try stdout.print("运行时 {s}（{s}）：{d} 个文件，{d:.1} MiB\n", .{
        plan.component,
        plan.version_name,
        plan.files.len,
        total_mib,
    });

    var reporter = ProgressReporter{ .stdout = stdout };
    const result = mcl.runtime.install(allocator, launcher_dir, &plan, .{
        .progress = ProgressReporter.onProgress,
        .ctx = &reporter,
    }) catch |err| {
        try stdout.print("\n下载失败: {s}\n", .{@errorName(err)});
        return err;
    };
    defer result.deinit(allocator);

    try stdout.print("\n安装完成: {s}\n", .{result.runtime_dir});
    try stdout.print("java: {s}\n", .{result.java_path});
    try stdout.print("可在设置页用它作为全局 Java 运行时\n", .{});
}

const ProgressReporter = struct {
    stdout: std.fs.File.Writer,
    last_percent: u8 = 255,

    fn onProgress(ctx: *anyopaque, done_files: usize, total_files: usize, done_bytes: u64, total_bytes: u64) void {
        const self: *ProgressReporter = @ptrCast(@alignCast(ctx));
        const percent: u8 = if (total_bytes == 0) 0 else @intCast(@min(done_bytes * 100 / total_bytes, 100));
        if (percent == self.last_percent and done_files != total_files) return;
        self.last_percent = percent;
        self.stdout.print("\r  {d:>3}%  {d}/{d} 个文件", .{ percent, done_files, total_files }) catch {};
        if (done_files == total_files) self.stdout.writeAll("\n") catch {};
    }
};

/// `<组件名>` 直接使用；`<版本号>` 则解析该版本的 `javaVersion.component`。
fn resolveRuntimeComponent(allocator: std.mem.Allocator, spec: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, spec, "java-runtime-") or
        std.mem.startsWith(u8, spec, "jre-") or
        std.mem.eql(u8, spec, "minecraft-java-exe"))
    {
        return allocator.dupe(u8, spec);
    }

    var dirs = try openDirs(allocator, .{ .version = spec });
    defer dirs.deinit();
    const json_path = try dirs.versionJson(spec);
    defer dirs.allocator.free(json_path);

    const json = std.fs.cwd().readFileAlloc(allocator, json_path, 8 * 1024 * 1024) catch |err| {
        std.debug.print("读取 {s} 失败: {s}\n", .{ json_path, @errorName(err) });
        return err;
    };
    defer allocator.free(json);

    const component = mcl.runtime.componentOf(json) orelse return error.UnknownRuntimeComponent;
    return allocator.dupe(u8, component);
}

/// 导出诊断信息（系统、配置、日志尾部）到 `<launcher_dir>/diagnostics.txt`。
///
/// 界面上的「导出诊断包」按钮走的是同一条 `logging.exportDiagnostics`，这个模式
/// 只是让它能在没有桌面会话的情况下验证：跑一次，文件就该带着当前配置和日志。
fn exportDiagnostics(allocator: std.mem.Allocator, options: Options) !void {
    _ = options;
    var stdout = std.io.getStdOut().writer();

    const launcher_dir = launcherDir(allocator) catch |err| {
        try stdout.print("无法确定启动器目录: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(launcher_dir);

    const config_path = try std.fs.path.join(allocator, &.{ launcher_dir, "config.json" });
    defer allocator.free(config_path);
    const log_path = try std.fs.path.join(allocator, &.{ launcher_dir, "launcher.log" });
    defer allocator.free(log_path);
    const out_path = try std.fs.path.join(allocator, &.{ launcher_dir, "diagnostics.txt" });
    defer allocator.free(out_path);

    try mcl.logging.exportDiagnostics(allocator, out_path, config_path, log_path);

    const stat = try std.fs.cwd().statFile(out_path);
    try stdout.print("诊断包: {s}（{d} 字节）\n", .{ out_path, stat.size });
    try stdout.print("包含: 系统信息、{s}、{s} 末尾 128 KiB\n", .{ config_path, log_path });
}
fn launcherDir(allocator: std.mem.Allocator) ![]u8 {
    const base = std.process.getEnvVarOwned(allocator, "APPDATA") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return error.NoAppData,
        else => return err,
    };
    defer allocator.free(base);
    return std.fs.path.join(allocator, &.{ base, "EzMinecraftLauncher" });
}

fn listVersions(allocator: std.mem.Allocator, options: Options) !void {
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var ids = try dirs.listVersions(allocator, "26.");
    defer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }

    var stdout = std.io.getStdOut().writer();
    if (ids.items.len == 0) {
        try stdout.print("在 {s} 下没有找到 26.x 版本\n", .{dirs.versions});
        return;
    }
    for (ids.items) |id| try stdout.print("{s}\n", .{id});
}

fn runGui(allocator: std.mem.Allocator, options: Options) !void {
    const shell = @import("ui/shell.zig");
    try shell.run(allocator, .{
        .version = options.version,
        .username = options.username,
        .root = options.root,
    });
}
