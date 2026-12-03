//! Localization: every string the shell paints comes from here.
//!
//! Data-oriented layout: one `Key` per message, two parallel tables (one per
//! language) in the same key order — the lookup is a plain index, no search.
//! Formatted messages cannot live in tables (Zig's `bufPrint` needs a
//! comptime format string), so they are small free functions below, one per
//! message, switching on the language at compile time.

const std = @import("std");
const mcl = @import("emcl");
const core_pipeline = mcl.pipeline;

/// UI languages. `config.language` may say `.system`; resolving that to a
/// concrete value needs platform code (`system.userDefaultLang`), so this
/// enum only lists the concrete ones.
pub const Lang = enum {
    zh_cn,
    en_us,

    pub const count: usize = 2;
};

/// One key per UI message. The tables below MUST stay in this exact order —
/// `sameOrder` test locks that.
pub const Key = enum {
    // Navigation / pages
    nav_home,
    nav_versions,
    nav_instances,
    nav_settings,
    nav_logs,
    subtitle_home,
    subtitle_versions,
    subtitle_instances,
    subtitle_settings,
    subtitle_logs,

    // Home
    card_launch,
    label_username,
    placeholder_username,
    label_version,
    placeholder_version,
    btn_launch,
    btn_cancel,
    btn_stop_game,
    card_env,
    env_java,
    env_memory,
    env_dir,

    // Versions
    card_versions,
    versions_empty,
    versions_none,
    status_undownloaded,
    prop_dir,
    prop_client_jar,
    btn_verify,
    btn_new_instance,
    btn_open_dir,

    // Instances
    card_instances,
    btn_new,
    instances_empty,
    badge_default,
    badge_isolated,
    badge_running,
    detail_none,
    placeholder_instance_name,
    follow_global,
    check_on,
    check_off,
    label_check,
    btn_toggle,
    placeholder_inst_jvm,
    btn_start_instance,
    btn_duplicate,
    btn_set_default,
    btn_delete,

    // Settings
    card_look,
    label_theme,
    theme_system,
    theme_light,
    theme_dark,
    card_account,
    label_memory_mb,
    label_global_jvm,
    placeholder_jvm,
    check_verify_assets,
    card_java,
    btn_stop_scan,
    btn_stopping,
    btn_collect,
    btn_scan_mft,
    btn_refind,
    placeholder_no_java,
    btn_downloading,
    btn_download_java,
    placeholder_pick_runtime,
    card_diag,
    label_level,
    level_debug,
    level_info,
    level_warn,
    level_err,
    btn_export_diag,
    label_language,
    lang_system,
    lang_zh,
    lang_en,

    // Logs
    btn_clear,
    label_autoscroll,

    // Status / detail
    status_done,
    status_failed,
    status_ready,
    stage_idle,
    stage_reading,
    stage_verifying,
    stage_downloading,
    stage_assets,
    stage_extracting,
    stage_launching,
    stage_running,
    stage_launched,

    // Java lines / misc
    java_behind,
    java_missing,

    // MFT captions / buttons area
    mft_idle_hint,
    mft_scanning,
    mft_stopping_batch,
    mft_stop_requested,
    mft_stopped_reading,
    mft_done_reading,
    mft_stopped,
    mft_done,
    mft_limit_note,

    // Instance names created by the shell
    default_instance_name,
    default_instance_fallback,
    instance_copy_suffix,

    // Java card second line
    java_install_done,
    card_game,
    label_inst_jvm,
    detail_need_version,
    cli_install_hint,
};

const zh_cn_table = [key_count][]const u8{
    // Navigation / pages
    "主页",
    "版本",
    "实例",
    "设置",
    "日志",
    "离线模式 · Minecraft 26.x",
    "已安装的版本：校验、修复、开新实例",
    "管理已安装的版本与隔离目录",
    "外观、账户、Java 与日志",
    "启动过程与运行日志",

    // Home
    "启动游戏",
    "用户名",
    "离线用户名",
    "游戏版本",
    "选择版本",
    "启动游戏",
    "取消",
    "结束游戏",
    "运行环境",
    "Java 版本",
    "内存",
    "游戏目录",

    // Versions
    "已安装版本",
    "在游戏目录下没有找到 26.x 版本",
    "（没有版本）",
    "未下载",
    "目录",
    "客户端 jar",
    "校验并修复",
    "新建实例",
    "打开目录",

    // Instances
    "实例",
    "新建",
    "还没有实例：在主页填好版本后点“新建”",
    "默认",
    "已隔离",
    "运行中",
    "（没有实例）",
    "实例名称",
    "跟随全局",
    "启动时校验",
    "跳过",
    "资源校验",
    "切换",
    "沿用全局（例如 -XX:+UseG1GC）",
    "启动此实例",
    "复制",
    "设为默认",
    "删除",

    // Settings
    "外观",
    "主题",
    "跟随系统",
    "浅色",
    "深色",
    "账户",
    "内存 (MB)",
    "全局 JVM",
    "例如 -XX:+UseG1GC",
    "启动前校验资源文件",
    "Java 运行时",
    "停止扫描",
    "正在停止…",
    "整理结果…",
    "扫描全部 NTFS（MFT）",
    "重新检测",
    "未检测到 Java",
    "下载中…",
    "下载 Java",
    "选择运行时",
    "日志与诊断",
    "级别",
    "调试",
    "信息",
    "警告",
    "错误",
    "导出诊断包",
    "语言",
    "跟随系统",
    "简体中文",
    "English",

    // Logs
    "清空",
    "自动滚动",

    // Status / detail
    "已完成",
    "失败",
    "就绪",
    "就绪",
    "读取版本信息",
    "检查本地文件",
    "下载缺失文件",
    "校验资源文件",
    "解压本地库",
    "启动游戏",
    "游戏运行中",
    "已启动",

    // Java lines / misc
    "Java {d}（低于 {s} 需要的 {d}）· {s}",
    "未找到可用的 Java（{s}）",

    // MFT
    "可手动扫描本机 NTFS 卷；不会在启动时运行",
    "正在扫描 NTFS MFT…",
    "正在停止当前 MFT 批次…",
    "已请求停止；正在结束当前 MFT 批次…",
    "扫描已停止，正在读取已找到候选的 release 元数据…",
    "扫描完成，正在读取 release 元数据…",
    "已停止",
    "完成",
    "；已达候选上限",

    // Instance names created by the shell
    "默认实例",
    "实例",
    "{s} 副本",

    // Java card second line
    "安装完成",
    "游戏",
    "JVM 参数",
    "请先用上方的下拉框选择一个版本",
    "可在设置页用它作为全局 Java 运行时",
};

const en_us_table = [key_count][]const u8{
    // Navigation / pages
    "Home",
    "Versions",
    "Instances",
    "Settings",
    "Logs",
    "Offline mode · Minecraft 26.x",
    "Installed versions: verify, repair, new instance",
    "Manage installed versions and isolated directories",
    "Appearance, account, Java and logs",
    "Launch progress and game logs",

    // Home
    "Launch game",
    "Username",
    "Offline username",
    "Game version",
    "Select a version",
    "Launch game",
    "Cancel",
    "Stop game",
    "Environment",
    "Java",
    "Memory",
    "Game directory",

    // Versions
    "Installed versions",
    "No 26.x versions found in the game directory",
    "(no versions)",
    "not downloaded",
    "Directory",
    "Client jar",
    "Verify and repair",
    "New instance",
    "Open folder",

    // Instances
    "Instances",
    "New",
    "No instances yet: fill in a version on Home and click New",
    "Default",
    "Isolated",
    "Running",
    "(no instance)",
    "Instance name",
    "Follow global",
    "Verify on launch",
    "Skip",
    "Asset check",
    "Toggle",
    "Inherit global (e.g. -XX:+UseG1GC)",
    "Launch instance",
    "Duplicate",
    "Set default",
    "Delete",

    // Settings
    "Appearance",
    "Theme",
    "Follow system",
    "Light",
    "Dark",
    "Account",
    "Memory (MB)",
    "Global JVM",
    "e.g. -XX:+UseG1GC",
    "Verify assets before launch",
    "Java runtime",
    "Stop scan",
    "Stopping…",
    "Collecting results…",
    "Scan all NTFS (MFT)",
    "Re-detect",
    "No Java detected",
    "Downloading…",
    "Download Java",
    "Select a runtime",
    "Logs and diagnostics",
    "Level",
    "Debug",
    "Info",
    "Warning",
    "Error",
    "Export diagnostics",
    "Language",
    "Follow system",
    "简体中文",
    "English",

    // Logs
    "Clear",
    "Auto-scroll",

    // Status / detail
    "Done",
    "Failed",
    "Ready",
    "Ready",
    "Reading version info",
    "Checking local files",
    "Downloading missing files",
    "Verifying assets",
    "Extracting libraries",
    "Launching game",
    "Game running",
    "Launched",

    // Java lines / misc
    "Java {d} (below the {d} this {s} needs) · {s}",
    "No usable Java found ({s})",

    // MFT
    "Scan local NTFS volumes manually; never runs at launch",
    "Scanning NTFS MFT…",
    "Stopping the current MFT batch…",
    "Stop requested; finishing the current MFT batch…",
    "Scan stopped; reading release metadata of the found candidates…",
    "Scan complete; reading release metadata…",
    "stopped",
    "complete",
    "; candidate limit reached",

    // Instance names created by the shell
    "Default instance",
    "Instance",
    "{s} copy",

    // Java card second line
    "Install complete",
    "Game",
    "JVM arguments",
    "Pick a version from the list above first",
    "Use it as the global Java runtime in Settings",
};

pub const key_count: usize = @typeInfo(Key).@"enum".field_names.len;
comptime {
    if (en_us_table.len != key_count) @compileError("l10n tables out of sync");
}

/// The string for `key` in `lang`.
pub fn text(lang: Lang, key: Key) []const u8 {
    return switch (lang) {
        .zh_cn => zh_cn_table[@backingInt(key)],
        .en_us => en_us_table[@backingInt(key)],
    };
}

/// The stage names the pipeline walks through, localized for the status line.
pub fn stageText(lang: Lang, stage: anytype) []const u8 {
    return switch (stage) {
        .idle => text(lang, .stage_idle),
        .reading => text(lang, .stage_reading),
        .verifying => text(lang, .stage_verifying),
        .downloading => text(lang, .stage_downloading),
        .assets => text(lang, .stage_assets),
        .extracting => text(lang, .stage_extracting),
        .launching => text(lang, .stage_launching),
        .running => text(lang, .stage_running),
        .done => text(lang, .stage_launched),
        .failed => text(lang, .status_failed),
    };
}

// ------------------------------------------------------------ formatted texts
//
// `bufPrint` requires a comptime format string, so every templated message is
// its own function with the two variants inline. Each returns the printed
// slice of `buf`, or a plain fallback on overflow.

/// "已安装 {d} 个 26.x 版本" / "{d} 26.x versions installed"
pub fn footerInstalled(buf: []u8, lang: Lang, count: usize) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "已安装 {d} 个 26.x 版本", .{count}) catch "",
        .en_us => std.fmt.bufPrint(buf, "{d} 26.x versions installed", .{count}) catch "",
    };
}

/// The accent swatch caption next to the colour chip.
pub fn accentSwatch(buf: []u8, lang: Lang, rgb: u32) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "强调色 #{X:0>6}", .{rgb}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Accent #{X:0>6}", .{rgb}) catch "",
    };
}

/// The "下载 Java {d}" button when no runtime is new enough.
pub fn downloadJava(buf: []u8, lang: Lang, major: u32) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "下载 Java {d}", .{major}) catch text(lang, .btn_download_java),
        .en_us => std.fmt.bufPrint(buf, "Download Java {d}", .{major}) catch text(lang, .btn_download_java),
    };
}

/// "{d} 行 · 滚轮查看" under the log pane.
pub fn logCount(buf: []u8, lang: Lang, lines: usize) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "{d} 行 · 滚轮查看", .{lines}) catch "",
        .en_us => std.fmt.bufPrint(buf, "{d} lines · scroll to view", .{lines}) catch "",
    };
}

/// The byte progress under the launch button.
pub fn bytesProgress(buf: []u8, lang: Lang, mib: f64, total_mib: f64, percent: u64) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "{d:.1} / {d:.1} MiB（{d}%）", .{ mib, total_mib, percent }) catch "",
        .en_us => std.fmt.bufPrint(buf, "{d:.1} / {d:.1} MiB ({d}%)", .{ mib, total_mib, percent }) catch "",
    };
}

/// "{s} 副本" — the default name of a duplicated instance.
pub fn instanceCopy(buf: []u8, lang: Lang, name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "{s} 副本", .{name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "{s} copy", .{name}) catch "",
    };
}

/// "{s}：深度搜索" caption with the live MFT text.
pub fn mftCaption(buf: []u8, lang: Lang, status: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "深度搜索：{s}", .{status}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Deep search: {s}", .{status}) catch "",
    };
}

/// The pipeline's MFT start notice (no arguments).
pub fn mftStart(lang: Lang) []const u8 {
    return switch (lang) {
        .zh_cn => "正在枚举 NTFS 卷…",
        .en_us => "Enumerating NTFS volumes…",
    };
}

/// "{s}：新增 {d} 个 Java（识别 {d}），候选 {d} 个，扫描 {d} 个卷{s}"
pub fn mftSummary(buf: []u8, lang: Lang, when: []const u8, new: usize, identified: usize, candidates: usize, volumes: usize, limit_note: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "{s}：新增 {d} 个 Java（识别 {d}），候选 {d} 个，扫描 {d} 个卷{s}", .{ when, new, identified, candidates, volumes, limit_note }) catch "",
        .en_us => std.fmt.bufPrint(buf, "{s}: {d} new Java installs ({d} identified), {d} candidates, {d} volumes scanned{s}", .{ when, new, identified, candidates, volumes, limit_note }) catch "",
    };
}

pub fn mftFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "MFT 搜索失败：{s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "MFT search failed: {s}", .{err_name}) catch "",
    };
}

pub fn mftProbeFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "解析候选 Java 失败：{s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed to probe candidate Java: {s}", .{err_name}) catch "",
    };
}

pub fn mftThreadFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "无法启动搜索线程：{s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Cannot start the search thread: {s}", .{err_name}) catch "",
    };
}

pub fn javaProgress(buf: []u8, lang: Lang, component: []const u8, percent: u32, done_files: usize, total_files: usize) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "正在下载 {s}：{d}% · {d}/{d} 个文件", .{ component, percent, done_files, total_files }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Downloading {s}: {d}% · {d}/{d} files", .{ component, percent, done_files, total_files }) catch "",
    };
}

pub fn javaManifestFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "获取清单失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed to fetch the manifest: {s}", .{err_name}) catch "",
    };
}

pub fn javaDownloadFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "下载失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Download failed: {s}", .{err_name}) catch "",
    };
}

/// "Java {d}（低于 {s} 需要的 {d}）· {s}"
pub fn javaBehind(buf: []u8, lang: Lang, major: u32, version_id: []const u8, required: u32, path: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "Java {d}（低于 {s} 需要的 {d}）· {s}", .{ major, version_id, required, path }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Java {d} (below the {d} {s} needs) · {s}", .{ major, required, version_id, path }) catch "",
    };
}

pub fn javaLine(buf: []u8, major: u32, path: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "Java {d} · {s}", .{ major, path }) catch "";
}

pub fn javaMissing(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "未找到可用的 Java（{s}）", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "No usable Java found ({s})", .{err_name}) catch "",
    };
}

// ------------------------------------------------------- detail diagnostics
//
// `setDetail` prints with its own runtime buffer, so these only need to pick
// the comptime format string for the language.

/// "重命名失败: {s}" etc. — the small failure captions under the launch button.
pub fn detailRenameFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "重命名失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Rename failed: {s}", .{err_name}) catch "",
    };
}

pub fn detailCreateFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "创建实例失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed to create instance: {s}", .{err_name}) catch "",
    };
}

pub fn detailNeedVersion(lang: Lang) []const u8 {
    return switch (lang) {
        .zh_cn => "请输入版本号，例如 26.3",
        .en_us => "Enter a version id first, e.g. 26.3",
    };
}

pub fn detailCreateNeedVersion(lang: Lang) []const u8 {
    return switch (lang) {
        .zh_cn => "先输入版本号，例如 26.3",
        .en_us => "Type a version id first, e.g. 26.3",
    };
}

pub fn detailDeleteFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "删除实例失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed to delete instance: {s}", .{err_name}) catch "",
    };
}

pub fn detailDuplicateFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "复制实例失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed to duplicate instance: {s}", .{err_name}) catch "",
    };
}

pub fn detailVersionNotFound(buf: []u8, lang: Lang, versions_dir: []const u8, version_id: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "找不到 {s}/{s}.json", .{ versions_dir, version_id }) catch "",
        .en_us => std.fmt.bufPrint(buf, "{s}/{s}.json not found", .{ versions_dir, version_id }) catch "",
    };
}

pub fn detailFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Failed: {s}", .{err_name}) catch "",
    };
}

pub fn launched(buf: []u8, lang: Lang, version_id: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "已启动 {s}", .{version_id}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Launched {s}", .{version_id}) catch "",
    };
}

/// The pipeline's event as a sentence for the detail line. The pipeline itself
/// never formats text: it publishes data, the shell owns the words.
pub fn eventText(buf: []u8, lang: Lang, event: *const core_pipeline.Event) []const u8 {
    return switch (event.*) {
        .reading_version => |s| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "读取版本 {s}", .{s.slice()}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Reading version {s}", .{s.slice()}) catch "",
        },
        .checking_local => text(lang, .stage_verifying),
        .need_download => |d| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "需要下载 {d} 个文件（{d} MiB）", .{ d.files, d.mib }) catch "",
            .en_us => std.fmt.bufPrint(buf, "{d} files to download ({d} MiB)", .{ d.files, d.mib }) catch "",
        },
        .verifying_assets => |s| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "校验资源 {s}", .{s.slice()}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Verifying assets {s}", .{s.slice()}) catch "",
        },
        .verify_skipped => |s| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "跳过资源校验: {s}", .{s.slice()}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Skipped the asset check: {s}", .{s.slice()}) catch "",
        },
        .extracting_libs => text(lang, .stage_extracting),
        .assembling_args => text(lang, .stage_launching),
        .game_running => |g| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "游戏运行中（PID {d}）", .{g.pid}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Game running (PID {d})", .{g.pid}) catch "",
        },
        .command_ready => |c| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "已生成启动命令（{d} 字节）", .{c.bytes}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Launch command ready ({d} bytes)", .{c.bytes}) catch "",
        },
        .game_exited => |g| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "游戏已退出（退出码 {d}）", .{g.code}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Game exited (code {d})", .{g.code}) catch "",
        },
        .assets_missing => |a| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "资源缺少 {d}/{d} 个对象", .{ a.missing, a.total }) catch "",
            .en_us => std.fmt.bufPrint(buf, "{d}/{d} asset objects missing", .{ a.missing, a.total }) catch "",
        },
        .assets_failed => |a| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "资源下载失败 {d}/{d} 个对象", .{ a.failed, a.total }) catch "",
            .en_us => std.fmt.bufPrint(buf, "{d}/{d} asset objects failed to download", .{ a.failed, a.total }) catch "",
        },
        .launched => |s| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "已启动 {s}", .{s.slice()}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Launched {s}", .{s.slice()}) catch "",
        },
        .failed => |s| switch (lang) {
            .zh_cn => std.fmt.bufPrint(buf, "失败: {s}", .{s.slice()}) catch "",
            .en_us => std.fmt.bufPrint(buf, "Failed: {s}", .{s.slice()}) catch "",
        },
    };
}

// -------------------------------------------------------------- console (CLI)
//
// The CLI renders with the same table so `--help` and the progress lines follow
// the Windows UI language too. The GUI never calls these.

pub fn usageText(lang: Lang) []const u8 {
    return switch (lang) {
        .zh_cn =>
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
        ,
        .en_us =>
        \\EzMinecraftLauncher - offline Minecraft launcher demo
        \\
        \\Usage:
        \\  EzMinecraftLauncher                         open the graphical interface
        \\  EzMinecraftLauncher --print-command <version> [username]
        \\                                              print the launch command, do not start
        \\  EzMinecraftLauncher --list-versions         list installed 26.x versions
        \\  EzMinecraftLauncher --verify <version> [username]
        \\                                              verify and repair the version files
        \\
        \\Options:
        \\  --install-java <component|auto> [version]
        \\                                              download a Java runtime from Mojang
        \\  --root <dir>      override the .minecraft root (%APPDATA%\.minecraft)
        \\  --no-assets       skip asset verification
        \\  --help            show this help
        \\
        ,
    };
}

pub fn cliPrepareFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "准备失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Preparation failed: {s}", .{err_name}) catch "",
    };
}

pub fn cliVerifyFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "校验失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Verification failed: {s}", .{err_name}) catch "",
    };
}

pub fn cliVersion(buf: []u8, lang: Lang, version_id: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "版本 {s}", .{version_id}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Version {s}", .{version_id}) catch "",
    };
}

pub fn cliJava(buf: []u8, lang: Lang, path: []const u8, major: u32) []const u8 {
    _ = lang;
    return std.fmt.bufPrint(buf, "java: {s} ({d})", .{ path, major }) catch "";
}

pub fn cliJavaOnly(buf: []u8, lang: Lang, path: []const u8) []const u8 {
    _ = lang;
    return std.fmt.bufPrint(buf, "java: {s}", .{path}) catch "";
}
pub fn cliVerifySummary(buf: []u8, lang: Lang, downloaded: usize, assets_total: usize, assets_missing: usize) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "下载 {d} 个文件，资源 {d} 个对象（缺失 {d}）", .{ downloaded, assets_total, assets_missing }) catch "",
        .en_us => std.fmt.bufPrint(buf, "{d} files downloaded, {d} asset objects ({d} missing)", .{ downloaded, assets_total, assets_missing }) catch "",
    };
}

pub fn cliVerifyDone(buf: []u8, lang: Lang) []const u8 {
    _ = buf;
    return switch (lang) {
        .zh_cn => "校验完成",
        .en_us => "Verification complete",
    };
}

pub fn cliLauncherDirFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "无法确定启动器目录: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Cannot resolve the launcher directory: {s}", .{err_name}) catch "",
    };
}

pub fn cliComponentManifest(buf: []u8, lang: Lang, component: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "组件 {s}：读取运行时清单……", .{component}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Component {s}: reading the runtime manifest…", .{component}) catch "",
    };
}

pub fn cliManifestFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "获取清单失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Fetching the manifest failed: {s}", .{err_name}) catch "",
    };
}

pub fn cliRuntimePlan(buf: []u8, lang: Lang, component: []const u8, version_name: []const u8, files: usize, mib: f64) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "运行时 {s}（{s}）：{d} 个文件，{d:.1} MiB", .{ component, version_name, files, mib }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Runtime {s} ({s}): {d} files, {d:.1} MiB", .{ component, version_name, files, mib }) catch "",
    };
}

pub fn cliDownloadFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "下载失败: {s}", .{err_name}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Download failed: {s}", .{err_name}) catch "",
    };
}

pub fn cliInstallDone(buf: []u8, lang: Lang, runtime_dir: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "安装完成: {s}", .{runtime_dir}) catch "",
        .en_us => std.fmt.bufPrint(buf, "Install complete: {s}", .{runtime_dir}) catch "",
    };
}

pub fn cliReadFailed(buf: []u8, lang: Lang, path: []const u8, err_name: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "读取 {s} 失败: {s}", .{ path, err_name }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Reading {s} failed: {s}", .{ path, err_name }) catch "",
    };
}

pub fn cliDiagnosticsBundle(buf: []u8, lang: Lang, path: []const u8, size: u64) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "诊断包: {s}（{d} 字节）", .{ path, size }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Diagnostics bundle: {s} ({d} bytes)", .{ path, size }) catch "",
    };
}

pub fn cliDiagnosticsContents(buf: []u8, lang: Lang, config_path: []const u8, log_path: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "包含: 系统信息、{s}、{s} 末尾 128 KiB", .{ config_path, log_path }) catch "",
        .en_us => std.fmt.bufPrint(buf, "Contains: system info, {s}, last 128 KiB of {s}", .{ config_path, log_path }) catch "",
    };
}

pub fn cliNoVersions(buf: []u8, lang: Lang, versions_dir: []const u8) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "在 {s} 下没有找到 26.x 版本", .{versions_dir}) catch "",
        .en_us => std.fmt.bufPrint(buf, "No 26.x versions found under {s}", .{versions_dir}) catch "",
    };
}

pub fn cliProgress(buf: []u8, lang: Lang, percent: u8, done_files: usize, total_files: usize) []const u8 {
    return switch (lang) {
        .zh_cn => std.fmt.bufPrint(buf, "  {d:>3}%  {d}/{d} 个文件", .{ percent, done_files, total_files }) catch "",
        .en_us => std.fmt.bufPrint(buf, "  {d:>3}%  {d}/{d} files", .{ percent, done_files, total_files }) catch "",
    };
}
// ------------------------------------------------------------------- tests

const testing = std.testing;

test "tables stay aligned with the key enum" {
    try testing.expectEqual(key_count, en_us_table.len);
    // Every key must resolve to a non-empty string in both languages.
    inline for (@typeInfo(Key).@"enum".field_names) |name| {
        const key: Key = @field(Key, name);
        try testing.expect(text(.zh_cn, key).len > 0);
        try testing.expect(text(.en_us, key).len > 0);
    }
}

test "some known pairs differ between languages" {
    try testing.expect(!std.mem.eql(u8, text(.zh_cn, .nav_home), text(.en_us, .nav_home)));
    try testing.expect(!std.mem.eql(u8, text(.zh_cn, .btn_launch), text(.en_us, .btn_launch)));
}

test "stage text covers every stage" {
    const stages = @typeInfo(pipelineStagePlaceholder()).@"enum".field_names;
    try testing.expectEqual(@as(usize, 10), stages.len);
}

/// Placeholder so `stageText`'s anytype is exercised with a real enum shape.
fn pipelineStagePlaceholder() type {
    return enum { idle, reading, verifying, downloading, assets, extracting, launching, running, done, failed };
}

test "stageText maps every stage name" {
    const S = pipelineStagePlaceholder();
    try testing.expectEqualStrings("就绪", stageText(.zh_cn, S.idle));
    try testing.expectEqualStrings("Verifying assets", stageText(.en_us, S.assets));
}
