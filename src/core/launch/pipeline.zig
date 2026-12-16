//! End-to-end "prepare and launch a version" pipeline.
//!
//! This is the piece that mirrors Prism's launch task sequence
//! (`ReconstructAssets` -> jar/library checks -> `ExtractNatives` -> java
//! command), collapsed into one callable function that reports progress through
//! a mutex-guarded `Progress` the UI can poll.

const std = @import("std");
const io_fs = @import("../base/io_fs.zig");
const core_io = @import("../base/io.zig");
const builtin = @import("builtin");

const args_mod = @import("args.zig");
const assets_mod = @import("../game/assets.zig");
const auth = @import("../auth/auth.zig");
const download = @import("../net/download.zig");
const http_meta_mod = @import("../net/http_meta.zig");
const java_mod = @import("../java/java.zig");
const launch = @import("launch.zig");
pub const diagnostics = @import("diagnostics.zig");
const monitor = @import("monitor.zig");
const launch_plan_mod = @import("launch_plan.zig");
const mirror_mod = @import("../net/mirror.zig");
const natives = @import("../game/natives.zig");
const paths = @import("../storage/paths.zig");
const scheduler_mod = @import("../net/scheduler.zig");
const manifest = @import("../game/version_manifest.zig");
const version_mod = @import("../game/version.zig");

pub const Error = error{
    Cancelled,
    NoVersion,
    NoClientJar,
    NoLibraries,
    NoLogConfig,
    NoAssetIndex,
    MissingAssets,
    IncompatibleJava,
};

/// Scheduler pool size for `options.concurrent_threads`: `0` keeps the
/// scheduler's adaptive default, any other value becomes a fixed pool size.
fn workerCount(configured: u32) usize {
    return if (configured == 0) scheduler_mod.default_worker_count else configured;
}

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

    // Display text for a stage belongs to the UI/CLI layer (`l10n.stageText`).
    // The core publishes the enum as data and intentionally owns no words.
};

/// A short text payload carried by an event. The pipeline copies the text it
/// wants shown, so the event stays valid after the arena is released and after
/// the worker returns — no dangling slices cross the thread boundary.
pub const Str = struct {
    buf: [96]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(text: []const u8) Str {
        var value = Str{};
        const n = @min(text.len, value.buf.len);
        @memcpy(value.buf[0..n], text[0..n]);
        value.len = @intCast(n);
        return value;
    }

    pub fn slice(self: *const Str) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Everything the pipeline wants the user to read, as data. The core never
/// formats user-facing sentences: the UI and the CLI turn these into text in
/// the user's language (`l10n.eventText` for the shell).
pub const Event = union(enum) {
    reading_version: Str,
    checking_local,
    need_download: struct { files: usize, mib: u64 },
    verifying_assets: Str,
    verify_skipped: Str,
    extracting_libs,
    assembling_args,
    game_running: struct { pid: u32 },
    command_ready: struct { bytes: usize },
    game_exited: struct { code: i32 },
    assets_missing: struct { missing: usize, total: usize },
    assets_failed: struct { failed: usize, total: usize },
    launched: Str,
    failed: Str,

    pub fn text(self: *const Event) Str {
        return switch (self.*) {
            .reading_version => |s| s,
            .verifying_assets => |s| s,
            .verify_skipped => |s| s,
            .launched => |s| s,
            .failed => |s| s,
            .checking_local, .need_download, .extracting_libs, .assembling_args, .game_running, .command_ready, .game_exited, .assets_missing, .assets_failed => .{},
        };
    }
};

/// Shared between the UI thread and the worker. Every field is read or written
/// under `mutex`.
pub const Progress = struct {
    mutex: core_io.Mutex = .{},
    stage: Stage = .idle,
    /// Latest user-facing event; `null` until the pipeline publishes one.
    event: ?Event = null,
    /// Monotonic counter bumped on every published event, so the UI can tell a
    /// repeat of the same text apart from a fresh one without comparing words.
    event_serial: u32 = 0,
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
    /// before the launch worker starts monitoring the child so the UI can offer
    /// "结束游戏" while the log is still being read.
    game_pid: u32 = 0,
    /// Borrowed under mutex, revoked before wait or detach closes the handle.
    game_handle: ?std.os.windows.HANDLE = null,
    game_serial: u64 = 0,
    /// Exit code of the game process; -1 while it runs and after a kill that
    /// left no code behind.
    exit_code: i32 = -1,

    /// Publish an event. The caller must hold `mutex`.
    pub fn publish(self: *Progress, event: Event) void {
        self.event = event;
        self.event_serial +%= 1;
    }

    pub fn requestCancel(self: *Progress) void {
        self.cancel.store(true, .seq_cst);
    }

    pub fn isCancelled(self: *Progress) bool {
        return self.cancel.load(.seq_cst);
    }

    pub fn reset(self: *Progress) void {
        self.stage = .idle;
        self.event = null;
        self.event_serial +%= 1;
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
    username: []const u8 = "",
    /// Launcher-owned runtimes are independent of the selected game root.
    launcher_dir: ?[]const u8 = null,
    /// When false the pipeline stops right before spawning java.
    dry_run: bool = false,
    resolution: ?[2]u16 = null,
    forward_log: bool = false,
    /// Optional override for the game directory.
    game_dir: ?[]const u8 = null,
    /// Skip object verification only when requested. Old clients still use virtual paths.
    check_assets: bool = true,
    /// Auto completion: download missing libraries, the client jar, and asset
    /// objects during the launch. `false` makes the preparation a pure check
    /// that fails instead of fetching anything.
    auto_complete: bool = true,
    /// Heap size in MiB. `null` leaves the JVM default in place; Prism always
    /// passes an explicit `-Xmx`, so instances do too.
    memory_mb: ?u32 = null,
    /// Extra JVM arguments, whitespace separated, prepended before the
    /// version's own arguments so they win on a conflict.
    extra_jvm_args: []const u8 = "",
    /// Explicit java executable; `null` asks `java.find` to pick one.
    java_path: ?[]const u8 = null,
    /// Multi-source routing: mirrors (in priority order) and the routing mode.
    /// The default is official-only direct connections; pass a config with
    /// mirror bases to enable "mirror first → official fallback".
    mirror: mirror_mod.MirrorConfig = .{},
    /// Download worker count. `0` keeps the scheduler's adaptive default;
    /// otherwise the value is a fixed pool size (`settings.
    /// downloading_concurrent_threads` — "not a threshold, but a must value").
    concurrent_threads: u32 = 0,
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
    /// Legacy layouts: files copied into `assets/virtual/<id>/` and
    /// `<game>/resources/` (zero for modern indexes).
    reconstructed_virtual: usize = 0,
    reconstructed_resources: usize = 0,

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

/// Everything the file-preparation phase produces. All slices point into the
/// arena (or into `dirs` allocations documented per field) and are consumed
/// immediately by the caller — command assembly in `run`, or nothing at all
/// for an install that only wants the files present.
pub const Prepared = struct {
    /// Classpath entries in launch order (libraries first, client jar last).
    classpath_entries: []const []const u8 = &.{},
    /// The (arena-owned) natives directory path, resolved even when nothing
    /// was extracted — the version's own jvm args reference it.
    natives_dir: []const u8 = "",
    downloaded: usize = 0,
    bytes: u64 = 0,
    assets_total: usize = 0,
    assets_missing: usize = 0,
    /// Legacy layouts: files copied into `assets/virtual/<id>/` and
    /// `<game>/resources/` (zero for modern indexes).
    reconstructed_virtual: usize = 0,
    reconstructed_resources: usize = 0,
    /// Legacy indexes only: when the index turned out to be `virtual`, the
    /// directory the game's `${game_assets}` should point at
    /// (`assets/virtual/<id>/`). Empty for modern indexes.
    game_assets_override: []const u8 = "",
};

const Check = enum { launch, verify };

/// Ordinary launches check sizes; explicit repairs also detect same-size jar corruption.
fn fileMatches(path: []const u8, size: ?u64, digest: ?[20]u8, check: Check) !bool {
    const stat = io_fs.cwd().statFile(path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file or (size != null and stat.size != size.?)) return false;
    if (check == .launch and size != null) return true;
    const expected = digest orelse return true;
    var chunk: [64 * 1024]u8 = undefined;
    var sha1 = std.crypto.hash.Sha1.init(.{});
    _ = try download.warmupSha1(path, &sha1, &chunk);
    return std.mem.eql(u8, &sha1.finalResult(), &expected);
}

fn prepareFiles(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    plan: launch_plan_mod.LaunchPlan,
    dirs: *const paths.GameDirs,
    options: Options,
    check: Check,
    progress: *Progress,
) !Prepared {
    const auto_complete = options.auto_complete;
    if (progress.isCancelled()) return Error.Cancelled;
    // ---- figure out what is missing --------------------------------------
    progress.mutex.lock();
    progress.publish(.checking_local);
    progress.stage = .verifying;
    progress.mutex.unlock();

    const client_jar = try dirs.versionJar(plan.version_id);
    defer dirs.allocator.free(client_jar);

    var classpath_list = std.ArrayListUnmanaged([]const u8).empty;
    var native_jars = std.ArrayListUnmanaged(natives.NativeJar).empty;
    var download_tasks = std.ArrayListUnmanaged(scheduler_mod.DownloadTask).empty;

    var total_bytes: u64 = 0;

    // Native bundles the plan says must be unzipped into the natives folder
    // before java starts (`NativePlan.extract`). They stay off the classpath,
    // exactly like Prism's ExtractNatives path. A `.custom` plan is carried
    // for loader-specific staging; the vanilla executor has nothing to do
    // with it today, so it behaves like `.none`.
    switch (plan.native_plan) {
        .none, .custom => {},
        .extract => |bundles| {
            for (bundles) |nat| {
                const nat_full = try dirs.library(nat.rel_path);
                defer dirs.allocator.free(nat_full);
                const digest = if (nat.sha1) |hex| assets_mod.decodeHexSha1(hex) else null;
                const nat_present = try fileMatches(nat_full, nat.size, digest, check);
                if (!nat_present) {
                    if (!auto_complete) return Error.NoLibraries;
                    try download_tasks.append(arena, .{
                        .url = try arena.dupe(u8, nat.url),
                        .dest_path = try arena.dupe(u8, nat_full),
                        .expected_sha1 = digest,
                        .expected_size = nat.size,
                        .required = true,
                        .tag = "library",
                    });
                    total_bytes += nat.size orelse 0;
                }
                try native_jars.append(arena, .{
                    .path = try arena.dupe(u8, nat_full),
                    .exclude = nat.exclude,
                });
            }
        },
    }

    for (plan.classpath) |entry| {
        const full = try dirs.library(entry.rel_path);
        defer dirs.allocator.free(full);

        // The library's artifact always lands on the classpath.
        try classpath_list.append(arena, try arena.dupe(u8, full));

        if (progress.isCancelled()) return Error.Cancelled;
        const present = try fileMatches(full, entry.size, entry.sha1, check);
        if (!present) {
            if (!auto_complete) return Error.NoLibraries;
            // `url == null` means the plan found no download source; the
            // artifact is local-only, exactly like the version-driven path.
            const url = entry.url orelse return Error.NoLibraries;
            try download_tasks.append(arena, .{
                .url = try arena.dupe(u8, url),
                .dest_path = try arena.dupe(u8, full),
                .expected_sha1 = entry.sha1,
                .expected_size = entry.size,
                .required = true,
                .tag = "library",
            });
            total_bytes += entry.size orelse 0;
        }
    }

    // The client jar is the last classpath entry; Prism's comment is explicit
    // that order matters here.
    const client_present = try fileMatches(client_jar, if (plan.client) |c| c.size else null, if (plan.client) |c| c.sha1 else null, check);
    if (!client_present) {
        if (!auto_complete) return Error.NoClientJar;
        const client = plan.client orelse return Error.NoClientJar;
        try download_tasks.append(arena, .{
            .url = try arena.dupe(u8, client.url),
            .dest_path = try arena.dupe(u8, client_jar),
            .expected_sha1 = client.sha1,
            .expected_size = client.size,
            .required = true,
            .tag = "client",
        });
        total_bytes += client.size orelse 0;
    }
    // Appended whether it was already there or just queued for download:
    // leaving it out after a repair would launch a game whose own classes are
    // missing from the classpath.
    try classpath_list.append(arena, try arena.dupe(u8, client_jar));

    if (plan.log) |log| {
        if (!manifest.isSafeVersionId(log.file_id)) return Error.NoLogConfig;
        const log_path = try std.fs.path.join(arena, &.{ dirs.log_configs, log.file_id });
        const digest = if (log.sha1) |hex| assets_mod.decodeHexSha1(hex) orelse return Error.NoLogConfig else null;
        if (!try fileMatches(log_path, log.size, digest, .verify)) {
            if (!auto_complete) return Error.NoLogConfig;
            try download_tasks.append(arena, .{
                .url = log.url,
                .dest_path = log_path,
                .expected_sha1 = digest,
                .expected_size = log.size,
                .required = true,
                .tag = "log",
            });
            total_bytes += log.size orelse 0;
        }
    }

    // ---- download ---------------------------------------------------------
    progress.mutex.lock();
    progress.stage = .downloading;
    progress.done = 0;
    progress.total = total_bytes;
    progress.publish(.{ .need_download = .{
        .files = download_tasks.items.len,
        .mib = total_bytes / (1024 * 1024),
    } });
    progress.mutex.unlock();

    var ctx = ProgressCtx{ .progress = progress };
    var downloaded: usize = 0;
    var downloaded_bytes: u64 = 0;

    // One transport (and therefore one WinHTTP session with HTTP/2 and per-host
    // connection reuse) serves both batches: libraries/client.jar now, asset
    // objects during verifyAssets.
    var transport_slot: ?scheduler_mod.HttpTransport = null;
    defer if (transport_slot) |t| t.deinit(allocator);

    // Multi-source routing + host health. Both live for the whole phase so
    // cooldowns learned during the libraries batch carry over to assets.
    var health = mirror_mod.HostHealthTable{};
    var router = mirror_mod.MirrorRouter.init(options.mirror, &health);

    // Metadata sidecar cache for conditional GETs (assetIndex without a
    // published SHA-1). Lives in the regenerable `<root>/cache/` directory.
    const meta_cache_path = try std.fs.path.join(arena, &.{ dirs.root, "cache", "http_meta.bin" });
    var meta_cache = http_meta_mod.Cache.load(allocator, meta_cache_path);
    defer meta_cache.deinit();
    // Persist only when something changed; a failure here is never fatal.
    defer if (meta_cache.dirty) meta_cache.save(meta_cache_path) catch {};

    if (download_tasks.items.len > 0) {
        const batch = scheduler_mod.run(
            allocator,
            download_tasks.items,
            try ensureTransport(allocator, &transport_slot),
            .{
                .worker_count = workerCount(options.concurrent_threads),
                .on_progress = progressHelper,
                .progress_userdata = &ctx,
                .is_cancelled = cancelHelper,
                .cancel_userdata = progress,
                .router = &router,
            },
        ) catch |err| switch (err) {
            scheduler_mod.Error.Cancelled => return Error.Cancelled,
            else => return err,
        };
        if (batch.failed_required > 0) {
            // A required failure blocks the launch, exactly as the old serial
            // loop's first error did.
            if (batch.first_failure) |failure| {
                if (std.mem.eql(u8, failure.task.tag, "client")) return Error.NoClientJar;
                if (std.mem.eql(u8, failure.task.tag, "log")) return Error.NoLogConfig;
            }
            return Error.NoLibraries;
        }
        downloaded = batch.succeeded;
        downloaded_bytes = batch.succeeded_bytes;
    }

    var assets_result = AssetsResult{};
    if (plan.assets.hasIndex() and !manifest.isSafeVersionId(plan.assets.index_id)) return Error.NoAssetIndex;
    if (plan.assets.legacy_hint) {
        assets_result.game_assets = try std.fs.path.join(arena, &.{ dirs.assets, "virtual", plan.assets.index_id });
    }
    if (plan.assets.hasIndex() and options.check_assets) {
        progress.mutex.lock();
        progress.publish(.{ .verifying_assets = .init(plan.assets.index_id) });
        progress.stage = .assets;
        progress.done = 0;
        progress.total = 0;
        progress.mutex.unlock();

        assets_result = try verifyAssets(arena, allocator, dirs, progress, plan.assets, plan.game_dir, &transport_slot, &router, &meta_cache, options);
    }
    if (progress.isCancelled()) return Error.Cancelled;

    // ---- natives ----------------------------------------------------------
    // Versions without legacy `natives` maps need no extraction at all: their
    // natives jars stay on the classpath and LWJGL unpacks the DLLs into
    // `${natives_directory}/lwjgl` itself. Prism behaves identically
    // (`ExtractNatives::executeTask` returns early when `getNativeJars()` is
    // empty), and skipping it keeps our natives folder from filling up with a
    // `windows/x64/...` tree that nothing loads.
    // `${natives_directory}` is referenced by the version's own jvm args even
    // when we extract nothing, so it is resolved unconditionally.
    const natives_dir = plan.natives_dir;

    if (native_jars.items.len > 0) {
        progress.mutex.lock();
        progress.publish(.extracting_libs);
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

    return .{
        .classpath_entries = try classpath_list.toOwnedSlice(arena),
        .natives_dir = natives_dir,
        .downloaded = downloaded + assets_result.missing,
        .bytes = downloaded_bytes + assets_result.bytes,
        .assets_total = assets_result.total,
        .assets_missing = assets_result.missing,
        .reconstructed_virtual = assets_result.reconstructed_virtual,
        .reconstructed_resources = assets_result.reconstructed_resources,
        .game_assets_override = assets_result.game_assets orelse "",
    };
}

/// Reads one installed profile into the caller's arena. No network or Java lookup.
pub fn readVersion(arena: std.mem.Allocator, dirs: *const paths.GameDirs, id: []const u8) !version_mod.Version {
    if (!manifest.isSafeVersionId(id)) return Error.NoVersion;
    const json_path = try dirs.versionJson(id);
    defer dirs.allocator.free(json_path);
    const bytes = io_fs.cwd().readFileAlloc(arena, json_path, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return Error.NoVersion,
        else => return err,
    };
    return version_mod.parse(arena, bytes);
}

const Preparation = struct { plan: launch_plan_mod.LaunchPlan, files: Prepared };

fn prepare(arena: std.mem.Allocator, allocator: std.mem.Allocator, dirs: *const paths.GameDirs, options: Options, check: Check, progress: *Progress) !Preparation {
    progress.mutex.lock();
    progress.publish(.{ .reading_version = .init(options.version_id) });
    progress.stage = .reading;
    progress.mutex.unlock();

    const version = try readVersion(arena, dirs, options.version_id);
    const plan = try launch_plan_mod.planLaunch(arena, dirs, version, options.version_id, options.game_dir orelse dirs.root, version_mod.Target.current());
    return .{ .plan = plan, .files = try prepareFiles(arena, allocator, plan, dirs, options, check, progress) };
}

/// Checks and optionally repairs installed files without requiring an account or Java.
/// Returned paths live in the caller's arena. Cancellation and missing files propagate.
pub fn verify(arena: std.mem.Allocator, allocator: std.mem.Allocator, dirs: *const paths.GameDirs, options: Options, progress: *Progress) !Prepared {
    const result = try prepare(arena, allocator, dirs, options, .verify, progress);
    progress.mutex.lock();
    defer progress.mutex.unlock();
    progress.stage = .done;
    return result.files;
}

/// Runs the full prepare-and-launch sequence on the calling thread.
///
/// The `arena` argument is the **LaunchArena**: every temporary the launch
/// needs (version JSON, parsed structures, the missing-asset list, download
/// task strings, argument expansion) is allocated there and released in one
/// block when the caller deinits it — which every call site already does by
/// backing `arena` with a dedicated `ArenaAllocator` whose `deinit` is
/// deferred immediately after `run` returns. Nothing leaks into a
/// longer-lived allocator, and the memory of a finished launch is dropped
/// wholesale (useful exactly when the game process keeps running). The
/// returned `Outcome` holds its own copies from `allocator` so it stays valid
/// for the caller's lifetime.
pub fn run(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    dirs: *const paths.GameDirs,
    options: Options,
    progress: *Progress,
) !Outcome {
    const session = try auth.offlineSession(arena, options.username);
    const result = try prepare(arena, allocator, dirs, options, .launch, progress);
    const plan = result.plan;
    const prepared = result.files;

    // ---- build the command ------------------------------------------------
    progress.mutex.lock();
    progress.publish(.assembling_args);
    progress.stage = .launching;
    progress.mutex.unlock();

    const classpath = try launch.joinClasspath(arena, prepared.classpath_entries, ";");

    var vars = args_mod.Variables{};
    vars.auth_player_name = session.name;
    vars.auth_uuid = session.uuid;
    vars.auth_access_token = session.access_token;
    vars.auth_session = session.session;
    vars.user_type = session.user_type;
    vars.user_properties = session.user_properties;
    vars.version_name = plan.version_id;
    vars.version_type = plan.version_type;
    vars.profile_name = plan.version_id;
    vars.game_directory = plan.game_dir;
    vars.assets_root = dirs.assets;
    vars.assets_index_name = plan.assets.index_id;
    // Legacy virtual indexes get a dedicated mirror tree; the game of that
    // era resolves its resources through `${game_assets}`.
    vars.game_assets = if (prepared.game_assets_override.len > 0) prepared.game_assets_override else dirs.assets;
    vars.library_directory = dirs.libraries;
    vars.natives_directory = plan.natives_dir;
    vars.classpath = classpath;
    vars.classpath_separator = ";";

    var unknown = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (unknown.items) |key| arena.free(key);
        unknown.deinit(arena);
    }

    // Plan arguments are already rules-filtered; the log4j argument is
    // prepended, as Prism does, so a bad config fails loudly before the
    // game's own -D flags.
    var jvm_raw = std.ArrayListUnmanaged([]const u8).empty;
    try jvm_raw.appendSlice(arena, plan.jvm_args);
    if (plan.log) |log| {
        const log_path = try std.fs.path.join(arena, &.{
            dirs.log_configs,
            log.file_id,
        });
        const expanded = try args_mod.expand(arena, log.argument, vars, null);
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
        try jvm.insert(arena, prefix_count, try arena.print("-Xms{d}M", .{memory_mb / 2}));
        prefix_count += 1;
        try jvm.insert(arena, prefix_count, try arena.print("-Xmx{d}M", .{memory_mb}));
        prefix_count += 1;
    }
    var extra_args = std.mem.tokenizeAny(u8, options.extra_jvm_args, " \t");
    while (extra_args.next()) |token| {
        try jvm.insert(arena, prefix_count, try arena.dupe(u8, token));
        prefix_count += 1;
    }

    var game = try args_mod.expandAll(arena, plan.game_args, vars, &unknown);
    defer args_mod.freeAll(arena, &game);
    if (supportsResolution(plan.main_class)) try setResolution(arena, &game, options.resolution);

    const java = if (options.java_path) |explicit|
        try java_mod.fromPath(allocator, explicit)
    else if (options.launcher_dir) |root|
        try java_mod.findWithManaged(allocator, plan.java_major, root)
    else
        try java_mod.find(allocator, plan.java_major);
    errdefer java.deinit(allocator);
    if (!java_mod.isCompatible(java.major, plan.java_major)) return Error.IncompatibleJava;

    var command = try launch.build(allocator, java.path, jvm.items, plan.main_class, game.items);
    errdefer command.deinit();

    // ---- publish + launch -------------------------------------------------
    const rendered = try command.render(allocator);
    defer allocator.free(rendered);

    {
        progress.mutex.lock();
        defer progress.mutex.unlock();
        progress.command_line_buf.clearRetainingCapacity();
        try progress.command_line_buf.appendSlice(allocator, rendered);
        progress.command_line_ready = true;
    }
    if (progress.isCancelled()) return Error.Cancelled;

    if (!options.dry_run) {
        const cwd = plan.game_dir;
        const output: launch.Output = if (builtin.target.os.tag == .windows and options.forward_log) .forward else .ignore;
        var child = try launch.spawnGame(command.argv.items, cwd, output);
        // Publish the pid before blocking: the launcher stays open so the user
        // can read the log, exactly like Prism's "keep launcher open"
        // behaviour, and needs a way to stop a game that is already running.
        // `Child.id` is the process HANDLE on Windows, not a pid.
        const pid = launch.processId(&child);
        progress.mutex.lock();
        progress.game_pid = pid;
        progress.game_serial +%= 1;
        if (builtin.target.os.tag == .windows) progress.game_handle = child.id;
        progress.stage = .running;
        progress.publish(.{ .game_running = .{ .pid = pid } });
        progress.mutex.unlock();

        const completion = if (builtin.target.os.tag == .windows)
            monitor.watch(core_io.get(), &child, &progress.cancel, @import("../base/logging.zig").global)
        else
            monitor.Completion.exited;
        progress.mutex.lock();
        progress.game_handle = null;
        progress.game_pid = 0;
        progress.mutex.unlock();
        if (builtin.target.os.tag == .windows and completion != .exited) {
            monitor.detach(&child);
            return if (completion == .detached) Error.Cancelled else error.GameWaitFailed;
        }
        const term = child.wait(core_io.get()) catch |err| {
            if (builtin.target.os.tag == .windows) monitor.detach(&child);
            return err;
        };
        const exit_code: i32 = switch (term) {
            .exited => |code| @intCast(code),
            else => -1,
        };

        progress.mutex.lock();
        progress.exit_code = exit_code;
        progress.mutex.unlock();
    }

    progress.mutex.lock();
    progress.stage = .done;
    if (options.dry_run) {
        progress.publish(.{ .command_ready = .{ .bytes = rendered.len } });
    } else {
        progress.publish(.{ .game_exited = .{ .code = progress.exit_code } });
    }
    progress.mutex.unlock();

    return .{
        .command = command,
        .java = java,
        .downloaded = prepared.downloaded,
        .bytes = prepared.bytes,
        .assets_total = prepared.assets_total,
        .assets_missing = prepared.assets_missing,
        .reconstructed_virtual = prepared.reconstructed_virtual,
        .reconstructed_resources = prepared.reconstructed_resources,
    };
}

const AssetsResult = struct {
    bytes: u64 = 0,
    total: usize = 0,
    missing: usize = 0,
    /// Legacy layouts only: files copied into `assets/virtual/<id>/` and
    /// `<game>/resources/` by the reconstruction pass.
    reconstructed_virtual: usize = 0,
    reconstructed_resources: usize = 0,
    /// Legacy virtual indexes only: the `assets/virtual/<id>/` directory the
    /// game's `${game_assets}` should point at. Arena-owned.
    game_assets: ?[]const u8 = null,
};

/// Lazily builds the shared transport once, reused across both download
/// batches (required files first, asset objects during verifyAssets).
fn ensureTransport(
    allocator: std.mem.Allocator,
    slot: *?scheduler_mod.HttpTransport,
) !scheduler_mod.HttpTransport {
    if (slot.*) |t| return t;
    slot.* = try scheduler_mod.defaultTransport(allocator);
    return slot.*.?;
}

/// Base URL for the asset content-addressed store.
const assets_base_url = "https://resources.download.minecraft.net";

/// Checks the asset bundle against its index and downloads what is absent.
///
/// The index itself is verified against its published SHA-1 first: a stale or
/// truncated `assets/indexes/<id>.json` is re-downloaded (and re-verified on
/// the next launch) instead of silently driving thousands of bogus object
/// checks. Both layouts are supported:
///   - modern (1.8+): objects live at `assets/objects/<hh>/<hash>` and are
///     fetched from the content-addressed store directly;
///   - legacy (pre-1.8, `virtual` / `map_to_resources` indexes): the same
///     objects are downloaded, then copied into `assets/virtual/<id>/...` and
///     — for `map_to_resources` — `<game_dir>/resources/...`, the layout the
///     game of that era actually reads (Prism `AssetsUtils::reconstructAssets`).
fn verifyAssets(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    dirs: *const paths.GameDirs,
    progress: *Progress,
    asset_plan: launch_plan_mod.AssetPlan,
    game_dir: []const u8,
    transport_slot: *?scheduler_mod.HttpTransport,
    router: *mirror_mod.MirrorRouter,
    meta_cache: *http_meta_mod.Cache,
    options: Options,
) !AssetsResult {
    if (progress.isCancelled()) return Error.Cancelled;
    const index_path = try dirs.assetIndexJson(asset_plan.index_id);
    defer dirs.allocator.free(index_path);

    // ---- index presence + integrity ---------------------------------------
    if (asset_plan.index_sha1) |sha1_hex| {
        const digest = assets_mod.decodeHexSha1(sha1_hex) orelse return Error.NoAssetIndex;
        if (!try fileMatches(index_path, asset_plan.index_size, digest, .verify)) {
            if (!options.auto_complete) return Error.NoAssetIndex;
            const url = asset_plan.index_url orelse return error.NoAssetIndex;
            // Always-download path (not `ensureFile`, which would trust a
            // size match and keep the corrupt file).
            try download.downloadToFile(
                arena,
                url,
                index_path,
                sha1_hex,
                asset_plan.index_size,
                null,
                null,
                cancelHelper,
                progress,
            );
        }
    } else {
        // No published checksum: conditional-GET the index (ETag/304 via the
        // sidecar cache), trying the mirror candidates before the official
        // URL. Local checks never send a conditional request.
        const exists = if (io_fs.cwd().statFile(index_path)) |_| true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        if (!exists and !options.auto_complete) return Error.NoAssetIndex;
        if (options.auto_complete and (!exists or meta_cache.find(asset_plan.index_url orelse "") != null)) {
            const url = asset_plan.index_url orelse return error.NoAssetIndex;
            var candidate_buf: [mirror_mod.max_candidates * 256]u8 = undefined;
            var candidates: [mirror_mod.max_candidates][]const u8 = undefined;
            const candidate_count = router.resolveCandidates(
                .{ .metadata = .{ .explicit_url = url } },
                &candidate_buf,
                &candidates,
            );
            const now_sec: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(core_io.get(), .real).nanoseconds, std.time.ns_per_s));
            var fetched = false;
            for (candidates[0..candidate_count]) |candidate| {
                _ = http_meta_mod.fetchCachedMetadata(
                    arena,
                    try ensureTransport(allocator, transport_slot),
                    meta_cache,
                    candidate,
                    index_path,
                    .{},
                    now_sec,
                ) catch |err| {
                    router.recordUrlFailure(candidate, err);
                    continue;
                };
                router.recordUrlSuccess(candidate);
                fetched = true;
                break;
            }
            if (!fetched) return error.NoAssetIndex;
        }
    }

    const json_bytes = io_fs.cwd().readFileAlloc(arena, index_path, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return error.NoAssetIndex,
        else => return err,
    };

    const index = try assets_mod.parse(arena, json_bytes);

    // A fresh install has no objects directory yet.
    if (options.auto_complete) try io_fs.cwd().makePath(dirs.assets_objects);

    // One sweep per referenced bucket instead of one statFile per object.
    const missing = try assets_mod.collectMissing(arena, index, dirs.assets_objects);
    defer arena.free(missing);

    var result = AssetsResult{
        .total = index.objects.len,
        .missing = missing.len,
    };

    if (missing.len != 0) {
        progress.mutex.lock();
        progress.publish(.{ .assets_missing = .{ .missing = missing.len, .total = index.objects.len } });
        progress.total = 0;
        for (missing) |m| progress.total +|= m.size;
        progress.mutex.unlock();

        if (!options.auto_complete) return Error.MissingAssets;
        var ctx = ProgressCtx{ .progress = progress };

        var tasks = std.ArrayListUnmanaged(scheduler_mod.DownloadTask).empty;
        for (missing) |entry| {
            var rel_buf: [43]u8 = undefined;
            const rel = entry.relPath(&rel_buf);
            try tasks.append(arena, .{
                .url = try arena.print("{s}/{s}", .{ assets_base_url, rel }),
                .dest_path = try std.fs.path.join(arena, &.{ dirs.assets_objects, rel }),
                .expected_sha1 = entry.hash,
                .expected_size = entry.size,
                .required = true,
                .tag = "asset",
            });
        }

        const batch = scheduler_mod.run(
            allocator,
            tasks.items,
            try ensureTransport(allocator, transport_slot),
            .{
                .worker_count = workerCount(options.concurrent_threads),
                .on_progress = progressHelper,
                .progress_userdata = &ctx,
                .is_cancelled = cancelHelper,
                .cancel_userdata = progress,
                .router = router,
            },
        ) catch |err| switch (err) {
            scheduler_mod.Error.Cancelled => return Error.Cancelled,
            else => return err,
        };

        result.bytes = batch.succeeded_bytes;
        if (batch.failed > 0) {
            progress.mutex.lock();
            progress.publish(.{ .assets_failed = .{ .failed = batch.failed, .total = missing.len } });
            progress.mutex.unlock();
            return Error.MissingAssets;
        }
    }

    if (progress.isCancelled()) return Error.Cancelled;
    if (index.is_virtual or index.map_to_resources) {
        var pathed = try assets_mod.parseWithPathedObjects(arena, json_bytes);
        // pre-1.6 only sets map_to_resources, but LaunchWrapper also receives
        // --assetsDir ${game_assets}. Preserve both independent trees.
        pathed.index.is_virtual = true;
        const virtual_dir = try std.fs.path.join(arena, &.{ dirs.assets, "virtual", asset_plan.index_id });
        const resources_dir = try std.fs.path.join(arena, &.{ game_dir, "resources" });

        progress.mutex.lock();
        progress.publish(.{ .verifying_assets = .init(asset_plan.index_id) });
        progress.mutex.unlock();

        const reconstructed = try assets_mod.reconstructLegacy(arena, pathed, dirs.assets_objects, virtual_dir, resources_dir);
        result.reconstructed_virtual = reconstructed.virtual;
        result.reconstructed_resources = reconstructed.resources;
        // The game of this era reads `${game_assets}`: point it at the mirror
        // tree it actually understands.
        result.game_assets = virtual_dir;
    }

    return result;
}

test "local repair prepares a pre-1.6 instance without Java and preserves logical aliases" {
    const gpa = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dir = io_fs.Dir.fromRaw(temporary.dir);
    const root = try dir.realpathAlloc(arena, ".");
    var dirs = try paths.GameDirs.init(gpa, root);
    defer dirs.deinit();
    const body =
        \\{"id":"1.0","type":"release","mainClass":"net.minecraft.launchwrapper.Launch",
        \\ "minecraftArguments":"--assetsDir ${game_assets}","assets":"pre-1.6",
        \\ "downloads":{"client":{"url":"https://example.invalid/client","size":3,"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d"}}}
    ;
    const installed = try manifest.installVersionFromBody(arena, &dirs, body, null);
    try dir.writeFile(.{ .sub_path = "versions/1.0/1.0.jar", .data = "abc" });
    try dir.makePath("assets/indexes");
    try dir.writeFile(.{ .sub_path = "assets/indexes/pre-1.6.json", .data =
        \\{"map_to_resources":true,"objects":{
        \\ "sound/a.ogg":{"hash":"a9993e364706816aba3e25717850c26c9cd0d89d","size":3},
        \\ "sound/b.ogg":{"hash":"a9993e364706816aba3e25717850c26c9cd0d89d","size":3}}}
    });
    try dir.makePath("assets/objects/a9");
    try dir.writeFile(.{ .sub_path = "assets/objects/a9/a9993e364706816aba3e25717850c26c9cd0d89d", .data = "abc" });
    var progress: Progress = .{};
    defer progress.deinit(gpa);
    const files = try verify(arena, gpa, &dirs, .{
        .version_id = installed.id,
        .game_dir = try std.Io.Dir.path.join(arena, &.{ root, "isolated" }),
        .java_path = "does-not-exist",
        .auto_complete = false,
    }, &progress);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ dirs.assets, "virtual", "pre-1.6" }), files.game_assets_override);
    try std.testing.expectEqual(2, files.reconstructed_resources);
    try std.testing.expectEqual(2, files.reconstructed_virtual);
    try std.testing.expectEqualStrings("abc", try dir.readFileAlloc(arena, "isolated/resources/sound/b.ogg", 4));
    try std.testing.expectError(error.FileNotFound, dir.statFile("resources/sound/a.ogg"));
    try std.testing.expect(!progress.command_line_ready);
}

test "offline checks reject missing resources and corrupt jars, while skipping assets preserves the virtual path" {
    const gpa = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dir = io_fs.Dir.fromRaw(temporary.dir);
    var dirs = try paths.GameDirs.init(gpa, try dir.realpathAlloc(arena, "."));
    defer dirs.deinit();
    const body =
        \\{"id":"1.6.4","type":"release","mainClass":"Main","assets":"legacy",
        \\ "downloads":{"client":{"url":"https://example.invalid/client","size":3,"sha1":"a9993e364706816aba3e25717850c26c9cd0d89d"}}}
    ;
    _ = try manifest.installVersionFromBody(arena, &dirs, body, null);
    const options = Options{ .version_id = "1.6.4", .auto_complete = false };
    var progress: Progress = .{};
    defer progress.deinit(gpa);
    try dir.writeFile(.{ .sub_path = "versions/1.6.4/1.6.4.jar", .data = "bad" });
    try std.testing.expectError(Error.NoClientJar, verify(arena, gpa, &dirs, options, &progress));
    try dir.writeFile(.{ .sub_path = "versions/1.6.4/1.6.4.jar", .data = "abc" });
    try std.testing.expectError(Error.NoAssetIndex, verify(arena, gpa, &dirs, options, &progress));
    try dir.makePath("assets/indexes");
    try dir.writeFile(.{ .sub_path = "assets/indexes/legacy.json", .data =
        \\{"virtual":true,"objects":{"a":{"hash":"a9993e364706816aba3e25717850c26c9cd0d89d","size":3}}}
    });
    try std.testing.expectError(Error.MissingAssets, verify(arena, gpa, &dirs, options, &progress));
    const files = try verify(arena, gpa, &dirs, .{ .version_id = "1.6.4", .auto_complete = false, .check_assets = false }, &progress);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ dirs.assets, "virtual", "legacy" }), files.game_assets_override);
    progress.requestCancel();
    try std.testing.expectError(Error.Cancelled, verify(arena, gpa, &dirs, options, &progress));
}

/// The pre-1.6 LaunchWrapper path ignores custom width and height.
pub fn supportsResolution(main_class: []const u8) bool {
    return std.mem.eql(u8, main_class, "net.minecraft.client.main.Main");
}

test "LaunchWrapper cannot apply custom dimensions" {
    try std.testing.expect(!supportsResolution("net.minecraft.launchwrapper.Launch"));
    try std.testing.expect(supportsResolution("net.minecraft.client.main.Main"));
}

fn setResolution(gpa: std.mem.Allocator, game: *std.ArrayList([]const u8), resolution: ?[2]u16) !void {
    const size = resolution orelse return;
    if (size[0] == 0 or size[1] == 0) return error.InvalidResolution;
    var i: usize = 0;
    while (i < game.items.len) {
        const arg = game.items[i];
        const separate = std.mem.eql(u8, arg, "--width") or std.mem.eql(u8, arg, "--height");
        if (!separate and !std.mem.startsWith(u8, arg, "--width=") and !std.mem.startsWith(u8, arg, "--height=")) {
            i += 1;
            continue;
        }
        gpa.free(game.orderedRemove(i));
        if (separate and i < game.items.len and !std.mem.startsWith(u8, game.items[i], "--")) gpa.free(game.orderedRemove(i));
    }
    try game.ensureUnusedCapacity(gpa, 4);
    for ([_][]const u8{ "--width", "--height" }, size) |key, value| {
        game.appendAssumeCapacity(try gpa.dupe(u8, key));
        game.appendAssumeCapacity(try gpa.print("{d}", .{value}));
    }
}

test "resolution replaces manifest flags once and preserves other arguments" {
    const gpa = std.testing.allocator;
    var game: std.ArrayList([]const u8) = .empty;
    defer args_mod.freeAll(gpa, &game);
    for ([_][]const u8{ "--width", "800", "--fullscreen", "--height=600", "--width=640" }) |arg| {
        try game.ensureUnusedCapacity(gpa, 1);
        game.appendAssumeCapacity(try gpa.dupe(u8, arg));
    }
    try setResolution(gpa, &game, .{ 1920, 1080 });
    const expected = [_][]const u8{ "--fullscreen", "--width", "1920", "--height", "1080" };
    try std.testing.expectEqual(expected.len, game.items.len);
    for (expected, game.items) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectError(error.InvalidResolution, setResolution(gpa, &game, .{ 0, 720 }));
}

test "legacy game resolution follows the main class and defaults to no flags" {
    const gpa = std.testing.allocator;
    var game: std.ArrayList([]const u8) = .empty;
    defer args_mod.freeAll(gpa, &game);
    const options = Options{ .version_id = "1.6.4" };
    try setResolution(gpa, &game, options.resolution);
    try std.testing.expectEqual(0, game.items.len);
    try setResolution(gpa, &game, .{ 1280, 720 });
    var command = try launch.build(gpa, "java", &.{"-Xmx1G"}, "Main", game.items);
    defer command.deinit();
    const expected = [_][]const u8{ "java", "-Xmx1G", "Main", "--width", "1280", "--height", "720" };
    try std.testing.expectEqual(expected.len, command.argv.items.len);
    for (expected, command.argv.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "launch diagnostics modules" {
    std.testing.refAllDecls(monitor);
    std.testing.refAllDecls(diagnostics);
}
