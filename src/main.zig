//! Executable entry point for the launcher.
//!
//! The process host installs Zig's `std.Io` and environment before invoking
//! core/CLI/UI operations. Core modules do not import this host or any windowing
//! API; they receive the process I/O context through `mcl.io`.

const std = @import("std");
const mcl = @import("emcl");
const ui = @import("winui");
const l10n = ui.l10n;
const win32 = @import("win32");
const bedrock = win32.bedrock;

const paths = mcl.paths;
const pipeline = mcl.pipeline;
const launch = mcl.launch;

/// `settings.dpi_awareness` is applied at UI start-up, before the first window
/// exists (platform/win/system.zig). Keep third-party debug chatter out of
/// normal logs; the launcher uses its own structured logger for diagnostics.
pub const std_options: std.Options = .{ .log_level = .info };

const default_username = "Player";

const Options = struct {
    mode: Mode = .gui,
    bedrock_channel: bedrock.Channel = .release,
    version: []const u8 = "",
    username: []const u8 = default_username,
    root: ?[]const u8 = null,
    check_assets: bool = true,
    /// Skip the download phase during CLI verify/print-command (`--no-auto-complete`).
    auto_complete: bool = true,
    /// Only meaningful with `--print-command`: actually spawn the game instead
    /// of stopping after printing the command line.
    launch: bool = false,
    /// Console output follows the Windows UI language; assigned in main.
    lang: l10n.Lang = .zh_cn,

    const Mode = enum { gui, print_command, list_versions, verify, install_java, diagnostics, install, list_remote, list_bedrock, launch_bedrock };
};

pub fn main(init: std.process.Init) !u8 {
    mcl.io.install(init.io, init.minimal.environ);
    l10n.boot(init.arena.allocator());
    const allocator = init.gpa;
    const args = try std.process.Args.toSlice(init.minimal.args, init.arena.allocator());

    var options = parseArgs(args) catch |err| switch (err) {
        error.HelpRequested => {
            try stdoutWrite(l10n.usageText(languageForConsole()));
            return 0;
        },
        else => {
            try stderrWrite(l10n.usageText(languageForConsole()));
            return err;
        },
    };

    options.lang = languageForConsole();

    switch (options.mode) {
        .gui => try runGui(allocator, options),
        .print_command => try printCommand(allocator, options),
        .list_versions => try listVersions(allocator, options),
        .verify => try verifyOnly(allocator, options),
        .install_java => try installJava(allocator, options),
        .diagnostics => try exportDiagnostics(allocator, options),
        .install => try installVersionCli(allocator, options),
        .list_remote => try listRemote(allocator, options),
        .list_bedrock => {
            for (std.enums.values(bedrock.Channel)) |channel| {
                const installed = bedrock.find(channel) catch |err| {
                    try writeBedrockError(options.lang, channel, err);
                    return err;
                };
                if (installed) |game| {
                    const v = game.version;
                    try printStdout("{s}\t{d}.{d}.{d}.{d}\t{f}\n", .{
                        @tagName(channel), v[0], v[1], v[2], v[3], std.unicode.fmtUtf16Le(std.mem.sliceTo(&game.app_id, 0)),
                    });
                } else try printStdout("{s}\t{s}\n", .{ @tagName(channel), l10n.text(options.lang, .cli_bedrock_absent) });
            }
        },
        .launch_bedrock => {
            const pid = bedrock.launch(options.bedrock_channel) catch |err| {
                try writeBedrockError(options.lang, options.bedrock_channel, err);
                if (err == error.NotInstalled) return 1;
                return err;
            };
            try printStdout("{s}\t{s}: {d}\n", .{ @tagName(options.bedrock_channel), l10n.text(options.lang, .cli_bedrock_activation_pid), pid });
        },
    }
    return 0;
}

fn writeBedrockError(lang: l10n.Lang, channel: bedrock.Channel, err: bedrock.Error) !void {
    const key: l10n.Key = switch (err) {
        error.NotInstalled => .cli_bedrock_absent,
        error.ActivationFailed, error.ActivationUnavailable => .cli_bedrock_activation_failed,
        else => .cli_bedrock_query_failed,
    };
    var line: [512]u8 = undefined;
    try stderrWrite(try std.mem.print(&line, "{s}: {s}\n", .{ @tagName(channel), l10n.text(lang, key) }));
}

fn stdoutWrite(bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(mcl.io.get(), bytes);
}

fn stderrWrite(bytes: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(mcl.io.get(), bytes);
}

fn printStdout(comptime format: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writer(mcl.io.get(), &buffer);
    try writer.interface.print(format, args);
    try writer.interface.flush();
}

const ArgError = error{ HelpRequested, MissingValue, UnknownOption };

fn parseArgs(args: anytype) ArgError!Options {
    var options = Options{};
    var index: usize = 1;
    var positional: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "--list-bedrock")) {
            if (index != 1 or args.len != 2) return error.UnknownOption;
            return .{ .mode = .list_bedrock };
        } else if (std.mem.eql(u8, arg, "--launch-bedrock")) {
            if (index != 1 or args.len > 3) return error.UnknownOption;
            const channel = if (args.len == 2) bedrock.Channel.release else std.meta.stringToEnum(bedrock.Channel, args[index + 1]) orelse return error.UnknownOption;
            return .{ .mode = .launch_bedrock, .bedrock_channel = channel };
        } else if (std.mem.eql(u8, arg, "--print-command")) {
            options.mode = .print_command;
        } else if (std.mem.eql(u8, arg, "--list-versions")) {
            options.mode = .list_versions;
        } else if (std.mem.eql(u8, arg, "--verify")) {
            options.mode = .verify;
        } else if (std.mem.eql(u8, arg, "--install-java")) {
            options.mode = .install_java;
        } else if (std.mem.eql(u8, arg, "--install")) {
            options.mode = .install;
        } else if (std.mem.eql(u8, arg, "--list-remote")) {
            options.mode = .list_remote;
        } else if (std.mem.eql(u8, arg, "--diagnostics")) {
            options.mode = .diagnostics;
        } else if (std.mem.eql(u8, arg, "--no-assets")) {
            options.check_assets = false;
        } else if (std.mem.eql(u8, arg, "--no-auto-complete")) {
            options.auto_complete = false;
        } else if (std.mem.eql(u8, arg, "--launch")) {
            options.mode = .print_command;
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

    switch (options.mode) {
        .install_java => {
            if (std.mem.eql(u8, options.version, "auto")) {
                if (positional != 2) return error.MissingValue;
                options.version = options.username;
            } else if (positional > 1) return error.UnknownOption;
            if (options.version.len == 0) return error.MissingValue;
        },
        .print_command, .verify, .install => if (options.version.len == 0) return error.MissingValue,
        else => {},
    }
    return options;
}

test "Bedrock listing and activation never accept Java arguments or arbitrary IDs" {
    for ([_][]const []const u8{
        &.{ "emcl", "--list-bedrock", "preview" },
        &.{ "emcl", "--launch-bedrock", "1.21.11" },
        &.{ "emcl", "--launch-bedrock", "release", "Player" },
        &.{ "emcl", "--launch-bedrock", "--launch" },
        &.{ "emcl", "--root", "somewhere", "--launch-bedrock" },
    }) |args| try std.testing.expectError(error.UnknownOption, parseArgs(args));
}

test "Bedrock list is read-only and launch defaults to the release channel" {
    const list = [_][]const u8{ "emcl", "--list-bedrock" };
    const launch_args = [_][]const u8{ "emcl", "--launch-bedrock", "preview" };
    const opts = try parseArgs(&list);
    try std.testing.expectEqual(.list_bedrock, opts.mode);
    const normal = try parseArgs(launch_args[0..2]);
    try std.testing.expectEqual(.launch_bedrock, normal.mode);
    try std.testing.expectEqual(.release, normal.bedrock_channel);
    try std.testing.expectEqual(.preview, (try parseArgs(&launch_args)).bedrock_channel);
    const explicit = [_][]const u8{ "emcl", "--launch-bedrock", "release" };
    try std.testing.expectEqual(.release, (try parseArgs(&explicit)).bedrock_channel);
}

test "--launch runs a version even without --print-command" {
    const args = [_][]const u8{ "emcl", "--launch", "1.0", "Player" };
    const opts = try parseArgs(&args);
    try std.testing.expectEqual(.print_command, opts.mode);
    try std.testing.expect(opts.launch);
}

test "--install-java auto requires a version and accepts an alternate game root" {
    const args = [_][]const u8{ "emcl", "--install-java", "auto", "1.6.4", "--root", "test-root" };
    try std.testing.expectError(error.MissingValue, parseArgs(args[0..3]));
    const opts = try parseArgs(&args);
    try std.testing.expectEqualStrings("1.6.4", opts.version);
    try std.testing.expectEqualStrings("test-root", opts.root.?);
}

fn openDirs(allocator: std.mem.Allocator, options: Options) !paths.GameDirs {
    if (options.root) |root| return paths.GameDirs.init(allocator, root);
    const root = try paths.defaultRoot(allocator);
    defer allocator.free(root);
    return paths.GameDirs.init(allocator, root);
}

/// The pipeline publishes data, not words: the CLI renders the last event with
/// the same localization table the GUI uses.
fn printProgressDetail(progress: *const pipeline.Progress) void {
    const event = progress.event orelse return;
    var buf: [256]u8 = undefined;
    const rendered = l10n.eventText(&buf, languageForConsole(), &event);
    if (rendered.len > 0) std.debug.print("  {s}\n", .{rendered});
}

/// CLI output follows the terminal locale, not the GUI settings page.
/// Terminal conventions (LC_ALL > LC_MESSAGES > LANGUAGE > LANG, per GNU
/// gettext) take precedence; when none is set, fall back to the Windows UI
/// language. Each variable may be a list (`LANGUAGE=zh:en`) or carry an
/// encoding suffix (`zh_CN.UTF-8`), so match on the leading language token.
fn languageForConsole() l10n.Lang {
    if (langFromConsoleEnv()) |lang| return lang;
    return switch (win32.system.userLanguage()) {
        .zh_cn => .zh_cn,
        .en_us => .en_us,
    };
}

fn langFromConsoleEnv() ?l10n.Lang {
    const allocator = std.heap.page_allocator;
    const vars = [_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANGUAGE", "LANG" };
    for (vars) |name| {
        const value = mcl.io.getEnvVarOwned(allocator, name) catch continue;
        defer allocator.free(value);
        if (value.len == 0) continue;
        if (langFromLocale(value)) |lang| return lang;
    }
    return null;
}

fn langFromLocale(value: []const u8) ?l10n.Lang {
    // Variables hold a colon-separated ordered list (`LANGUAGE=fr:zh`), where
    // the first entry we support wins. The C/POSIX locale means "no
    // localization" — keep looking at lower-precedence variables instead of
    // forcing English. Match the whole token so `ca_ES` (Catalan) is not
    // mistaken for `C.UTF-8`.
    var rest = value;
    while (true) {
        const token = if (std.mem.indexOfScalar(u8, rest, ':')) |i| rest[0..i] else rest;
        if (!(std.ascii.eqlIgnoreCase(token, "C") or
            std.ascii.startsWithIgnoreCase(token, "C.") or
            std.ascii.startsWithIgnoreCase(token, "POSIX")))
        {
            if (std.ascii.startsWithIgnoreCase(token, "zh")) return .zh_cn;
            if (std.ascii.startsWithIgnoreCase(token, "en")) return .en_us;
        }
        if (token.len == rest.len) break;
        rest = rest[token.len + 1 ..];
    }
    return null;
}

test "langFromLocale maps Chinese and English locale names" {
    try std.testing.expectEqual(.zh_cn, langFromLocale("zh_CN.UTF-8"));
    try std.testing.expectEqual(.zh_cn, langFromLocale("zh"));
    try std.testing.expectEqual(.en_us, langFromLocale("en_US.UTF-8"));
    try std.testing.expectEqual(.en_us, langFromLocale("en-GB"));
    try std.testing.expectEqual(.zh_cn, langFromLocale("fr:zh:en"));
    try std.testing.expectEqual(null, langFromLocale("C"));
    try std.testing.expectEqual(null, langFromLocale("C.UTF-8"));
    try std.testing.expectEqual(null, langFromLocale("POSIX"));
    try std.testing.expectEqual(null, langFromLocale("ca_ES.UTF-8"));
    try std.testing.expectEqual(null, langFromLocale("fr_FR.UTF-8"));
}

const w = std.os.windows;
extern "kernel32" fn GetFileType(handle: w.HANDLE) callconv(.winapi) w.DWORD;
extern "kernel32" fn SetHandleInformation(handle: w.HANDLE, mask: w.DWORD, flags: w.DWORD) callconv(.winapi) w.BOOL;

fn printCommand(allocator: std.mem.Allocator, options: Options) !void {
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    var progress = pipeline.Progress{};
    defer progress.deinit(allocator);

    const launcher_dir = try launcherDir(allocator);
    defer allocator.free(launcher_dir);
    var outcome = pipeline.run(arena_state.allocator(), allocator, &dirs, .{
        .launcher_dir = launcher_dir,
        .version_id = options.version,
        .username = options.username,
        .dry_run = true,
        .check_assets = options.check_assets,
        .auto_complete = options.auto_complete,
    }, &progress) catch |err| {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliPrepareFailed(&msg_buf, options.lang, @errorName(err))});
        printProgressDetail(&progress);
        return err;
    };
    defer outcome.deinit(allocator);

    try printStdout("{s}\n", .{progress.command_line_buf.items});
    try printStdout("// java: {s} ({d})\n", .{ outcome.java.path, outcome.java.major });
    try printStdout("// files: {d} downloaded, {d} asset entries ({d} restored)\n", .{
        outcome.downloaded,
        outcome.assets_total,
        outcome.assets_missing,
    });

    if (options.launch) {
        // Same call the GUI's worker thread ends with (pipeline.zig run() tail),
        // except that we do not wait: the caller only wants to see the game
        // come up.
        // Windows inherits unrelated inheritable handles even with .stdout = .ignore.
        // A caller capturing CLI output must get EOF when we exit, not when Java exits.
        const file_type_pipe = 3;
        const handle_flag_inherit = 1;
        for ([_]std.Io.File{ .stdout(), .stderr(), .stdin() }) |stream| {
            if (GetFileType(stream.handle) != file_type_pipe) continue;
            if (!SetHandleInformation(stream.handle, handle_flag_inherit, 0).toBool()) return error.CannotDetachConsolePipe;
        }
        const child = try launch.spawn(allocator, outcome.command.argv.items, dirs.root);
        try printStdout("// launched pid {d}\n", .{launch.processId(&child)});
    }
}

/// 校验并修复：跑完整的准备流程（检查本地文件、补齐缺失文件、校验资源、解压本地库），
/// 与 GUI 共用纯文件校验流程，无需账号或 Java。
fn verifyOnly(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    var progress = pipeline.Progress{};
    defer progress.deinit(allocator);

    const outcome = pipeline.verify(arena_state.allocator(), allocator, &dirs, .{
        .version_id = options.version,
        .check_assets = options.check_assets,
        .auto_complete = options.auto_complete,
    }, &progress) catch |err| {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliVerifyFailed(&msg_buf, options.lang, @errorName(err))});
        printProgressDetail(&progress);
        return err;
    };

    try printStdout("{s}\n", .{l10n.cliVersion(&line_buf, options.lang, options.version)});
    try printStdout("{s}\n", .{l10n.cliVerifySummary(&line_buf, options.lang, outcome.downloaded, outcome.assets_total, outcome.assets_missing)});
    try printStdout("{s}\n", .{l10n.cliVerifyDone(&line_buf, options.lang)});
}

/// 下载 Mojang 提供的 Java 运行时。
///
/// 位置参数既可以是组件名（`java-runtime-epsilon`），也可以是版本号（`26.3`）——
/// 后者会从版本 JSON 的 `javaVersion.component` 读取组件，也就是「这个版本需要哪个
/// 运行时」的官方答案。
fn installJava(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    const launcher_dir = launcherDir(allocator) catch |err| {
        try printStdout("{s}\n", .{l10n.cliLauncherDirFailed(&line_buf, options.lang, @errorName(err))});
        return err;
    };
    defer allocator.free(launcher_dir);

    const component = try resolveRuntimeComponent(allocator, &dirs, options.version);
    defer allocator.free(component);

    try printStdout("{s}\n", .{l10n.cliComponentManifest(&line_buf, options.lang, component)});
    var plan = mcl.runtime.fetchPlan(allocator, component, .{}) catch |err| {
        try printStdout("{s}\n", .{l10n.cliManifestFailed(&line_buf, options.lang, @errorName(err))});
        return err;
    };
    defer plan.deinit();

    const total_mib = @as(f64, @floatFromInt(plan.totalBytes())) / (1024.0 * 1024.0);
    try printStdout("{s}\n", .{l10n.cliRuntimePlan(&line_buf, options.lang, plan.component, plan.version_name, plan.files.len, total_mib)});

    var reporter = ProgressReporter{ .lang = options.lang };
    const result = mcl.runtime.install(allocator, launcher_dir, &plan, .{
        .progress = ProgressReporter.onProgress,
        .ctx = &reporter,
    }) catch |err| {
        try printStdout("{s}\n", .{l10n.cliDownloadFailed(&line_buf, options.lang, @errorName(err))});
        return err;
    };
    defer result.deinit(allocator);

    try printStdout("{s}\n", .{l10n.cliInstallDone(&line_buf, options.lang, result.runtime_dir)});
    try printStdout("{s}\n", .{l10n.cliJavaOnly(&line_buf, options.lang, result.java_path)});
    try printStdout("{s}\n", .{l10n.text(options.lang, .cli_install_hint)});
}

const ProgressReporter = struct {
    last_percent: u8 = 255,
    lang: l10n.Lang = .zh_cn,

    fn onProgress(ctx: *anyopaque, done_files: usize, total_files: usize, done_bytes: u64, total_bytes: u64) void {
        const self: *ProgressReporter = @ptrCast(@alignCast(ctx));
        const percent: u8 = if (total_bytes == 0) 0 else @intCast(@min(done_bytes * 100 / total_bytes, 100));
        if (percent == self.last_percent and done_files != total_files) return;
        self.last_percent = percent;
        var buffer: [256]u8 = undefined;
        var writer = std.Io.File.stdout().writer(mcl.io.get(), &buffer);
        var line: [192]u8 = undefined;
        writer.interface.print("\r{s}", .{l10n.cliProgress(&line, self.lang, percent, done_files, total_files)}) catch return;
        if (done_files == total_files) writer.interface.writeAll("\n") catch {};
        writer.interface.flush() catch {};
    }
};

/// `<组件名>` 直接使用；`<版本号>` 则解析该版本的 `javaVersion.component`。
fn resolveRuntimeComponent(allocator: std.mem.Allocator, dirs: *const paths.GameDirs, spec: []const u8) ![]u8 {
    if (!mcl.version_manifest.isSafeVersionId(spec)) return error.UnknownRuntimeComponent;
    if (std.mem.startsWith(u8, spec, "java-runtime-") or
        std.mem.startsWith(u8, spec, "jre-") or
        std.mem.eql(u8, spec, "minecraft-java-exe"))
    {
        return allocator.dupe(u8, spec);
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const version = try pipeline.readVersion(scratch.allocator(), dirs, spec);
    const component = version.java_component orelse return error.UnknownRuntimeComponent;
    return allocator.dupe(u8, component);
}

/// 导出诊断信息（系统、配置、日志尾部）到 `<launcher_dir>/diagnostics.txt`。
///
/// 界面上的「导出诊断包」按钮走的是同一条 `logging.exportDiagnostics`，这个模式
/// 只是让它能在没有桌面会话的情况下验证：跑一次，文件就该带着当前配置和日志。
fn exportDiagnostics(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;

    const launcher_dir = launcherDir(allocator) catch |err| {
        try printStdout("{s}\n", .{l10n.cliLauncherDirFailed(&line_buf, options.lang, @errorName(err))});
        return err;
    };
    defer allocator.free(launcher_dir);

    const config_path = try std.fs.path.join(allocator, &.{ launcher_dir, "launcher.toml" });
    defer allocator.free(config_path);
    const log_path = try std.fs.path.join(allocator, &.{ launcher_dir, "launcher.log" });
    defer allocator.free(log_path);
    const out_path = try std.fs.path.join(allocator, &.{ launcher_dir, "diagnostics.txt" });
    defer allocator.free(out_path);

    try mcl.logging.exportDiagnostics(allocator, out_path, config_path, log_path);

    const stat = try mcl.io_fs.cwd().statFile(out_path);
    try printStdout("{s}\n", .{l10n.cliDiagnosticsBundle(&line_buf, options.lang, out_path, stat.size)});
    try printStdout("{s}\n", .{l10n.cliDiagnosticsContents(&line_buf, options.lang, config_path, log_path)});
}
fn launcherDir(allocator: std.mem.Allocator) ![]u8 {
    return paths.launcherDataDirForSelf(allocator);
}

fn listVersions(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var ids = try mcl.version_manifest.listInstalled(allocator, &dirs);
    defer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }

    if (ids.items.len == 0) {
        try printStdout("{s}\n", .{l10n.cliNoVersions(&line_buf, options.lang, dirs.versions)});
        return;
    }
    for (ids.items) |id| try printStdout("{s}\n", .{id});
}

/// `--list-remote`: prints every entry of the remote catalog, one id per line.
fn listRemote(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = mcl.installer.default_manifest_url;
    const catalog = mcl.installer.listRemoteVersions(allocator, arena, url, &.{}) catch |err| {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliPrepareFailed(&msg_buf, options.lang, @errorName(err))});
        return err;
    };

    try printStdout("{s}\n", .{l10n.cliRemoteHeader(&line_buf, options.lang, catalog.entries.len, url)});
    for (catalog.entries) |entry| try printStdout("{s}\n", .{entry.id});
}

/// `--install <版本号>`: fetches the remote catalog, downloads the version JSON
/// and prepares every file the launch will need — the GUI's remote install on
/// the versions page, minus the desktop.
fn installVersionCli(allocator: std.mem.Allocator, options: Options) !void {
    var line_buf: [512]u8 = undefined;
    var dirs = try openDirs(allocator, options);
    defer dirs.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = mcl.installer.default_manifest_url;
    const catalog = mcl.installer.listRemoteVersions(allocator, arena, url, &.{}) catch |err| {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliPrepareFailed(&msg_buf, options.lang, @errorName(err))});
        return err;
    };

    // Exact id match first, then the first case-insensitive match — manifest
    // ids are stable, but users type "1.21.1" style ids from memory.
    var entry: ?mcl.version_manifest.Entry = mcl.version_manifest.findEntry(catalog, options.version);
    if (entry == null) {
        for (catalog.entries) |candidate| {
            if (std.ascii.eqlIgnoreCase(candidate.id, options.version)) {
                entry = candidate;
                break;
            }
        }
    }
    const found = entry orelse {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliVersionNotInCatalog(&msg_buf, options.lang, options.version, url)});
        return error.VersionNotInCatalog;
    };

    try printStdout("{s}\n", .{l10n.cliVersion(&line_buf, options.lang, found.id)});

    var progress = pipeline.Progress{};
    defer progress.deinit(allocator);

    const outcome = mcl.installer.install(arena, allocator, &dirs, found.url, found.sha1, &progress) catch |err| {
        var msg_buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{l10n.cliPrepareFailed(&msg_buf, options.lang, @errorName(err))});
        printProgressDetail(&progress);
        return err;
    };

    try printStdout("{s}\n", .{l10n.cliVerifySummary(&line_buf, options.lang, outcome.prepared.downloaded, outcome.prepared.assets_total, outcome.prepared.assets_missing)});
    try printStdout("{s}\n", .{l10n.text(options.lang, .cli_verify_done)});
}

fn runGui(allocator: std.mem.Allocator, options: Options) !void {
    try ui.shell.run(allocator, .{
        .version = options.version,
        .username = options.username,
        .root = options.root,
    });
}
