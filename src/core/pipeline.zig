//! End-to-end "prepare and launch a version" pipeline.
//!
//! This is the piece that mirrors Prism's launch task sequence
//! (`ReconstructAssets` -> jar/library checks -> `ExtractNatives` -> java
//! command), collapsed into one callable function that reports progress through
//! a mutex-guarded `Progress` the UI can poll.

const std = @import("std");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");
const builtin = @import("builtin");

const args_mod = @import("args.zig");
const assets_mod = @import("assets.zig");
const auth = @import("auth.zig");
const download = @import("download.zig");
const java_mod = @import("java.zig");
const launch = @import("launch.zig");
const natives = @import("natives.zig");
const paths = @import("paths.zig");
const version_mod = @import("version.zig");

pub const Error = error{
    Cancelled,
    NoVersion,
    NoClientJar,
    NoLibraries,
};

pub const Stage = enum {
    idle,
    reading,
    verifying,
    downloading,
    assets,
    extracting,
    launching,
    running,
    done,
    failed,

    pub fn label(self: Stage) []const u8 {
        return switch (self) {
            .idle => "就绪",
            .reading => "读取版本信息",
            .verifying => "检查本地文件",
            .downloading => "下载缺失文件",
            .assets => "校验资源文件",
            .extracting => "解压本地库",
            .launching => "启动游戏",
            .running => "游戏运行中",
            .done => "已启动",
            .failed => "失败",
        };
    }
};

/// Shared between the UI thread and the worker. Every field is read or written
/// under `mutex`.
pub const Progress = struct {
    mutex: core_io.Mutex = .{},
    stage: Stage = .idle,
    message_buf: [512]u8 = undefined,
    message_len: usize = 0,
    /// Overall byte progress across the current download batch.
    done: u64 = 0,
    total: u64 = 0,
    finished: bool = false,
    ok: bool = false,
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Fully substituted command line, for the log pane and `--print-command`.
    command_line_buf: std.ArrayListUnmanaged(u8) = .empty,
    command_line_ready: bool = false,
    /// Process id of the running game, `0` when nothing is running. Published
    /// before the pipeline blocks in `child.wait()` so the UI can offer
    /// "结束游戏" while the log is still being read.
    game_pid: u32 = 0,
    /// Exit code of the game process; -1 while it runs and after a kill that
    /// left no code behind.
    exit_code: i32 = -1,

    pub fn message(self: *const Progress) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    pub fn setMessage(self: *Progress, comptime fmt: []const u8, fmt_args: anytype) void {
        const text = std.fmt.bufPrint(&self.message_buf, fmt, fmt_args) catch blk: {
            break :blk self.message_buf[0..];
        };
        self.message_len = text.len;
    }

    pub fn requestCancel(self: *Progress) void {
        self.cancel.store(true, .seq_cst);
    }

    pub fn isCancelled(self: *Progress) bool {
        return self.cancel.load(.seq_cst);
    }

    pub fn reset(self: *Progress) void {
        self.stage = .idle;
        self.message_len = 0;
        self.done = 0;
        self.total = 0;
        self.finished = false;
        self.ok = false;
        self.command_line_ready = false;
        self.game_pid = 0;
        self.exit_code = -1;
        self.cancel.store(false, .seq_cst);
    }

    pub fn deinit(self: *Progress, allocator: std.mem.Allocator) void {
        self.command_line_buf.deinit(allocator);
    }
};

pub const Options = struct {
    version_id: []const u8,
    username: []const u8,
    /// When false the pipeline stops right before spawning java.
    dry_run: bool = false,
    /// Optional override for the game directory.
    game_dir: ?[]const u8 = null,
    /// Verify (and repair) the asset bundle described by the version's asset
    /// index. Mirrors Prism's `ReconstructAssets`, minus the `virtual` /
    /// `map_to_resources` layouts that no 26.x version uses.
    check_assets: bool = true,
    /// Heap size in MiB. `null` leaves the JVM default in place; Prism always
    /// passes an explicit `-Xmx`, so instances do too.
    memory_mb: ?u32 = null,
    /// Extra JVM arguments, whitespace separated, prepended before the
    /// version's own arguments so they win on a conflict.
    extra_jvm_args: []const u8 = "",
    /// Explicit java executable; `null` asks `java.find` to pick one.
    java_path: ?[]const u8 = null,
};

pub const Outcome = struct {
    command: launch.Command,
    java: java_mod.Java,
    /// Number of files that had to be downloaded.
    downloaded: usize = 0,
    /// Number of bytes downloaded.
    bytes: u64 = 0,
    /// Objects listed by the asset index.
    assets_total: usize = 0,
    /// Objects that were absent or truncated on disk.
    assets_missing: usize = 0,

    pub fn deinit(self: *Outcome, allocator: std.mem.Allocator) void {
        self.command.deinit();
        self.java.deinit(allocator);
    }
};

fn cancelHelper(userdata: ?*anyopaque) bool {
    const progress: *Progress = @ptrCast(@alignCast(userdata.?));
    return progress.isCancelled();
}

const ProgressCtx = struct {
    progress: *Progress,
};

fn progressHelper(userdata: ?*anyopaque, done: u64, total: u64) void {
    const ctx: *ProgressCtx = @ptrCast(@alignCast(userdata.?));
    ctx.progress.mutex.lock();
    defer ctx.progress.mutex.unlock();
    ctx.progress.done = done;
    ctx.progress.total = total;
}

/// Runs the full prepare-and-launch sequence on the calling thread.
///
/// Everything it allocates is owned by `arena`; the returned `Outcome` holds
/// its own copies so it stays valid for the caller's lifetime.
pub fn run(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    dirs: *const paths.GameDirs,
    options: Options,
    progress: *Progress,
) !Outcome {
    progress.mutex.lock();
    progress.setMessage("读取版本 {s}", .{options.version_id});
    progress.stage = .reading;
    progress.mutex.unlock();

    // ---- read the version JSON -------------------------------------------
    // dirs.* allocate with the GameDirs allocator, not the arena. Freeing
    // them through arena both leaks and poisons the buffer: in safe builds
    // Allocator.free fills the released block with undefined (0xAA).
    const json_path = try dirs.versionJson(options.version_id);
    defer dirs.allocator.free(json_path);

    const json_bytes = io_fs.cwd().readFileAlloc(arena, json_path, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return Error.NoVersion,
        else => return err,
    };

    const version = try version_mod.parse(arena, json_bytes);
    const target = version_mod.Target.current();

    const session = try auth.offlineSession(arena, options.username);

    // ---- figure out what is missing --------------------------------------
    progress.mutex.lock();
    progress.setMessage("检查本地文件", .{});
    progress.stage = .verifying;
    progress.mutex.unlock();

    const client_jar = try dirs.versionJar(options.version_id);
    defer dirs.allocator.free(client_jar);

    const active = try version.activeLibraries(arena, target);

    var classpath_entries = std.ArrayListUnmanaged([]const u8).empty;
    var native_jars = std.ArrayListUnmanaged([]const u8).empty;
    var download_jobs = std.ArrayListUnmanaged(Job).empty;

    var total_bytes: u64 = 0;

    for (active.items) |lib| {
        const relative = try lib.relativePath(arena);
        defer arena.free(relative);
        const full = try dirs.library(relative);
        defer dirs.allocator.free(full);

        // Only legacy `natives` maps need unzipping into the natives folder;
        // 26.x ships its natives as ordinary classpath jars that LWJGL unpacks
        // itself (Prism gates `ExtractNatives` on `Library::isNative()` the
        // same way).
        if (lib.has_natives_map) {
            try native_jars.append(arena, try arena.dupe(u8, full));
        }
        // Prism keeps every active artifact on the classpath, natives included.
        try classpath_entries.append(arena, try arena.dupe(u8, full));

        const present = download.fileHasSize(arena, full, lib.size) catch false;
        if (!present) {
            const url = lib.url orelse continue;
            try download_jobs.append(arena, .{
                .url = try arena.dupe(u8, url),
                .dest = try arena.dupe(u8, full),
                .sha1 = if (lib.sha1) |s| try arena.dupe(u8, s) else null,
                .size = lib.size,
            });
            total_bytes += lib.size orelse 0;
        }
    }

    // The client jar is the last classpath entry; Prism's comment is explicit
    // that order matters here.
    const client_present = download.fileHasSize(arena, client_jar, version.client_size) catch false;
    if (!client_present) {
        const url = version.client_url orelse return Error.NoClientJar;
        try download_jobs.append(arena, .{
            .url = try arena.dupe(u8, url),
            .dest = try arena.dupe(u8, client_jar),
            .sha1 = if (version.client_sha1) |s| try arena.dupe(u8, s) else null,
            .size = version.client_size,
        });
        total_bytes += version.client_size orelse 0;
    }
    // Appended whether it was already there or just queued for download:
    // leaving it out after a repair would launch a game whose own classes are
    // missing from the classpath.
    try classpath_entries.append(arena, try arena.dupe(u8, client_jar));

    // ---- download ---------------------------------------------------------
    progress.mutex.lock();
    progress.stage = .downloading;
    progress.done = 0;
    progress.total = total_bytes;
    progress.setMessage("需要下载 {d} 个文件（{d} MiB）", .{
        download_jobs.items.len,
        total_bytes / (1024 * 1024),
    });
    progress.mutex.unlock();

    var ctx = ProgressCtx{ .progress = progress };
    var downloaded: usize = 0;
    var downloaded_bytes: u64 = 0;

    for (download_jobs.items) |job| {
        if (progress.isCancelled()) return Error.Cancelled;
        try download.ensureFile(
            allocator,
            job.url,
            job.dest,
            job.sha1,
            job.size,
            progressHelper,
            &ctx,
            cancelHelper,
            progress,
        );
        downloaded += 1;
        downloaded_bytes += job.size orelse 0;
    }

    // ---- log config -------------------------------------------------------
    if (version.log_url) |url| {
        const log_name = version.log_file_id orelse "client.xml";
        const log_path = try std.fs.path.join(arena, &.{ dirs.log_configs, log_name });
        defer arena.free(log_path);
        // Non-fatal: without it the game logs to stdout instead of a file.
        download.ensureFile(allocator, url, log_path, version.log_sha1, null, null, null, cancelHelper, progress) catch {};
    }

    // ---- assets -----------------------------------------------------------
    // Mirrors Prism's `ReconstructAssets` task. The index is treated as
    // best-effort: a missing index or a failed object download degrades to a
    // log line rather than blocking the launch, because the game itself still
    // starts with a partial asset bundle (it just shows placeholders).
    var assets_total: usize = 0;
    var assets_missing: usize = 0;
    if (options.check_assets) {
        progress.mutex.lock();
        progress.setMessage("校验资源 {s}", .{version.asset_index_id});
        progress.stage = .assets;
        progress.done = 0;
        progress.total = 0;
        progress.mutex.unlock();

        const result = verifyAssets(arena, allocator, dirs, progress, version) catch |err| blk: {
            progress.mutex.lock();
            progress.setMessage("跳过资源校验: {s}", .{@errorName(err)});
            progress.mutex.unlock();
            break :blk AssetsResult{};
        };
        assets_total = result.total;
        assets_missing = result.missing;
    }

    // ---- natives ----------------------------------------------------------
    // Versions without legacy `natives` maps need no extraction at all: their
    // natives jars stay on the classpath and LWJGL unpacks the DLLs into
    // `${natives_directory}/lwjgl` itself. Prism behaves identically
    // (`ExtractNatives::executeTask` returns early when `getNativeJars()` is
    // empty), and skipping it keeps our natives folder from filling up with a
    // `windows/x64/...` tree that nothing loads.
    // `${natives_directory}` is referenced by the version's own jvm args even
    // when we extract nothing, so it is resolved unconditionally.
    const natives_dir = try dirs.nativesDir(options.version_id);
    defer dirs.allocator.free(natives_dir);

    if (native_jars.items.len > 0) {
        progress.mutex.lock();
        progress.setMessage("解压本地库", .{});
        progress.stage = .extracting;
        progress.mutex.unlock();

        // A natives folder that already holds the right files does not need to
        // be rebuilt, but detecting that reliably is more work than it is worth
        // here; rebuilding is cheap next to the download.
        _ = natives.wipeAndExtract(arena, natives_dir, native_jars.items) catch |err| switch (err) {
            // Missing natives jars mean the download step could not finish;
            // report it as a download failure rather than an exotic error.
            natives.Error.MissingJar => return Error.NoLibraries,
            else => return err,
        };
    }

    // ---- build the command ------------------------------------------------
    progress.mutex.lock();
    progress.setMessage("组装启动参数", .{});
    progress.stage = .launching;
    progress.mutex.unlock();

    const classpath = try launch.joinClasspath(arena, classpath_entries.items, ";");

    var vars = args_mod.Variables{};
    vars.auth_player_name = session.name;
    vars.auth_uuid = session.uuid;
    vars.auth_access_token = session.access_token;
    vars.auth_session = session.session;
    vars.user_type = session.user_type;
    vars.user_properties = session.user_properties;
    vars.version_name = version.id;
    vars.version_type = version.type_;
    vars.profile_name = version.id;
    vars.game_directory = options.game_dir orelse dirs.root;
    vars.assets_root = dirs.assets;
    vars.assets_index_name = version.asset_index_id;
    vars.game_assets = dirs.assets;
    vars.library_directory = dirs.libraries;
    vars.natives_directory = natives_dir;
    vars.classpath = classpath;
    vars.classpath_separator = ";";

    var unknown = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (unknown.items) |key| arena.free(key);
        unknown.deinit(arena);
    }

    var jvm_raw = try version_mod.collectArgs(arena, version.jvm_args, target);
    defer jvm_raw.deinit(arena);
    if (version.log_arg) |log_arg| {
        const log_path = try std.fs.path.join(arena, &.{
            dirs.log_configs,
            version.log_file_id orelse "client.xml",
        });
        // The log4j argument is prepended, as Prism does, so a bad config
        // fails loudly before the game's own -D flags.
        const expanded = try args_mod.expand(arena, log_arg, vars, null);
        const with_path = try std.mem.replaceOwned(u8, arena, expanded, "${path}", log_path);
        // No `defer arena.free(with_path)` here: the arena reclaims everything
        // when `run` returns, and `ArenaAllocator.free` first memsets the block
        // to `undefined`, which would wipe the string `jvm_raw` now points at.
        try jvm_raw.insert(arena, 0, with_path);
    }

    var jvm = try args_mod.expandAll(arena, jvm_raw.items, vars, &unknown);
    defer args_mod.freeAll(arena, &jvm);

    // User-supplied arguments go in front: `-Xmx` must not be overridden by a
    // version JSON that happens to carry its own heap flags.
    var prefix_count: usize = 0;
    if (options.memory_mb) |memory_mb| {
        try jvm.insert(arena, prefix_count, try std.fmt.allocPrint(arena, "-Xms{d}M", .{memory_mb / 2}));
        prefix_count += 1;
        try jvm.insert(arena, prefix_count, try std.fmt.allocPrint(arena, "-Xmx{d}M", .{memory_mb}));
        prefix_count += 1;
    }
    var extra_args = std.mem.tokenizeAny(u8, options.extra_jvm_args, " \t");
    while (extra_args.next()) |token| {
        try jvm.insert(arena, prefix_count, try arena.dupe(u8, token));
        prefix_count += 1;
    }

    var game_raw = try version_mod.collectArgs(arena, version.game_args, target);
    defer game_raw.deinit(arena);
    var game = try args_mod.expandAll(arena, game_raw.items, vars, &unknown);
    defer args_mod.freeAll(arena, &game);

    const java = if (options.java_path) |explicit|
        try java_mod.fromPath(allocator, explicit)
    else
        try java_mod.find(allocator, version.java_major);

    var command = try launch.build(allocator, java.path, jvm.items, version.main_class, game.items);
    errdefer command.deinit();

    // ---- publish + launch -------------------------------------------------
    const rendered = try command.render(allocator);
    defer allocator.free(rendered);

    progress.mutex.lock();
    progress.command_line_buf.clearRetainingCapacity();
    progress.command_line_buf.appendSlice(allocator, rendered) catch {};
    progress.command_line_ready = true;
    progress.mutex.unlock();

    if (!options.dry_run) {
        const cwd = options.game_dir orelse dirs.root;
        var child = try launch.spawn(allocator, command.argv.items, cwd);
        // Publish the pid before blocking: the launcher stays open so the user
        // can read the log, exactly like Prism's "keep launcher open"
        // behaviour, and needs a way to stop a game that is already running.
        // `Child.id` is the process HANDLE on Windows, not a pid.
        const pid = launch.processId(&child);
        progress.mutex.lock();
        progress.game_pid = pid;
        progress.stage = .running;
        progress.setMessage("游戏运行中（PID {d}）", .{pid});
        progress.mutex.unlock();

        // The exit code is the only crash signal a launcher gets for free: the
        // game writes `crash-reports/` itself, but a hard kill (or a JVM that
        // never got that far) is only visible here.
        const term: ?std.process.Child.Term = child.wait(core_io.get()) catch null;
        const exit_code: i32 = if (term) |t| switch (t) {
            .exited => |code| @intCast(code),
            else => -1,
        } else -1;

        progress.mutex.lock();
        progress.game_pid = 0;
        progress.exit_code = exit_code;
        progress.mutex.unlock();
    }

    progress.mutex.lock();
    progress.stage = .done;
    if (options.dry_run) {
        progress.setMessage("已生成启动命令", .{});
    } else {
        progress.setMessage("游戏已退出（退出码 {d}）", .{progress.exit_code});
    }
    progress.mutex.unlock();

    return .{
        .command = command,
        .java = java,
        .downloaded = downloaded,
        .bytes = downloaded_bytes,
        .assets_total = assets_total,
        .assets_missing = assets_missing,
    };
}

const Job = struct {
    url: []const u8,
    dest: []const u8,
    sha1: ?[]const u8,
    size: ?u64,
};

const AssetsResult = struct {
    total: usize = 0,
    missing: usize = 0,
};

/// Base URL for the asset content-addressed store.
const assets_base_url = "https://resources.download.minecraft.net";

/// Checks the asset bundle against its index and downloads what is absent.
///
/// Only the modern layout is supported: objects live at
/// `assets/objects/<hh>/<hash>`, which is true for every 26.x index. The legacy
/// `virtual` and `map_to_resources` layouts are reported but not reconstructed,
/// matching the scope of this demo.
fn verifyAssets(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    dirs: *const paths.GameDirs,
    progress: *Progress,
    version: version_mod.Version,
) !AssetsResult {
    const index_path = try dirs.assetIndexJson(version.asset_index_id);
    defer dirs.allocator.free(index_path);

    const json_bytes = io_fs.cwd().readFileAlloc(arena, index_path, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => blk: {
            // A launcher-provisioned install may lack the index; fetch it once.
            const url = version.asset_index_url orelse return error.NoAssetIndex;
            download.ensureFile(
                arena,
                url,
                index_path,
                null,
                null,
                null,
                null,
                cancelHelper,
                progress,
            ) catch return error.NoAssetIndex;
            break :blk try io_fs.cwd().readFileAlloc(arena, index_path, 64 * 1024 * 1024);
        },
        else => return err,
    };

    const index = try assets_mod.parse(arena, json_bytes);

    // Open (or create) the objects directory; a fresh install has none yet.
    io_fs.cwd().makePath(dirs.assets_objects) catch {};
    var objects_dir = io_fs.cwd().openDir(dirs.assets_objects, .{}) catch return error.NoAssetObjects;
    defer objects_dir.close();

    var missing = try assets_mod.collectMissing(arena, index, objects_dir);
    defer missing.deinit(arena);

    const result = AssetsResult{
        .total = index.objects.len,
        .missing = missing.items.len,
    };

    if (missing.items.len == 0) return result;

    progress.mutex.lock();
    progress.setMessage("资源缺少 {d}/{d} 个对象", .{ missing.items.len, index.objects.len });
    progress.total = 0;
    for (missing.items) |m| progress.total +|= m.size;
    progress.mutex.unlock();

    var ctx = ProgressCtx{ .progress = progress };
    var failures: usize = 0;

    for (missing.items) |m| {
        if (progress.isCancelled()) return Error.Cancelled;

        const url = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{
            assets_base_url,
            m.hash[0..2],
            m.hash,
        });
        defer arena.free(url);

        const dest = try dirs.assetObject(m.hash);
        defer dirs.allocator.free(dest);

        // A single unreachable object must not abort the launch: the game runs
        // with placeholders, exactly as Prism does for optional resources.
        download.ensureFile(
            allocator,
            url,
            dest,
            m.hash,
            m.size,
            progressHelper,
            &ctx,
            cancelHelper,
            progress,
        ) catch |err| switch (err) {
            download.Error.Cancelled => return Error.Cancelled,
            else => failures += 1,
        };
    }

    if (failures > 0) {
        progress.mutex.lock();
        progress.setMessage("资源下载失败 {d}/{d} 个对象", .{ failures, missing.items.len });
        progress.mutex.unlock();
    }

    return result;
}
