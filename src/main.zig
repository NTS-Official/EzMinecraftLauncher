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

    const Mode = enum { gui, print_command, list_versions, verify };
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
