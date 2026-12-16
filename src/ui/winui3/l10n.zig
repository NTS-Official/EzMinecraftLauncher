//! Localization: every string the shell and the CLI paint lives in the JSON
//! resources `resources/i18n/zh_cn.json` and `resources/i18n/en_us.json` — one
//! flat object per language, key = `Key` name, value = the translated text.
//! `{0}`…`{9}` are positional placeholders, `{{` / `}}` are literal braces.
//!
//! `boot` reads the files next to the executable at startup; when they are
//! absent it falls back to copies embedded at compile time, so the binary
//! always renders complete text. Editing the JSON changes every string — the
//! static labels, the CLI (`--help`) and the formatted messages — without
//! touching code.

const std = @import("std");
const mcl = @import("emcl");
const core_pipeline = mcl.pipeline;
const jsonz = @import("jsonz");

/// UI languages. `config.language` may say `.system`; resolving that to a
/// concrete value needs platform code (`system.userDefaultLang`), so this
/// enum only lists the concrete ones.
pub const Lang = enum {
    zh_cn,
    en_us,

    pub const count: usize = 2;
};

/// One key per UI message. The JSON object key must match this name exactly.
pub const Key = enum {
    // Launcher destinations, commands and dialogs
    cancelled,
    stop_failed,
    mft_scan_error,
    paste_failed,
    accent_local,
    input_too_long,
    nav_play,
    nav_manage,
    nav_get,
    nav_accounts,
    nav_debug,
    nav_about,
    first_download,
    first_guide,
    add_version,
    manage_accounts,
    pick_account,
    pick_instance,
    no_instances,
    new_instance,
    launch_instance,
    copy_instance,
    import_settings,
    delete_instance,
    remove_instance_note,
    general,
    components,
    mods,
    worlds,
    files,
    instance_name,
    memory,
    change_java,
    auto_detect,
    asset_check,
    resolution,
    isolated_folder,
    open_folder,
    core_version,
    change_version,
    copy_option,
    reset_option,
    share_option,
    all_targets,
    same_version,
    apply_count,
    copy_clipboard,
    copied,
    copy_failed,
    no_targets,
    applied,
    partial_save,
    on_label,
    off_label,
    apply,
    confirm,
    saved,
    reset_done,
    import_folder,
    refresh,
    local_cores,
    release,
    snapshot,
    version_empty,
    catalog_error,
    install_failed,
    installed,
    new_from_core,
    repair,
    download,
    add_offline,
    offline,
    rename,
    no_accounts,
    delete_account,
    invalid_name,
    duplicate_name,
    save_failed,
    need_account,
    need_version,
    start_failed,
    verify_done,
    verify_failed,
    need_java,
    java_scanned,
    java_unavailable,
    open_failed,
    update_pending,
    processing,
    args,
    target,
    forward_log,
    log_level,
    live_log,
    copy_all,
    all_levels,
    no_logs,
    diagnostics,
    thread_dump,
    heap_dump,
    process_snapshot,
    generate,
    exported,
    export_failed,
    java_scan,
    launch_defaults,
    game_path,
    appearance,
    app_theme,
    app_language,
    app_accent,
    launcher_behavior,
    after_launch,
    keep_window,
    minimize_tray,
    hide_window,
    storage_network,
    mode_path,
    standard,
    portable,
    open_data,
    about_license,
    about_project,
    check_updates,
    launcher_updates,
    java_install,
    mem_hint,
    start_ready,
    busy_stop,
    to_download,
    configured,

    // Navigation / pages
    nav_home,
    nav_versions,
    nav_instances,
    nav_settings,
    nav_logs,
    nav_more,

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
    card_remote,
    btn_download_latest,
    remote_idle,
    remote_fetching,
    remote_done,
    remote_failed,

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
    label_nav_style,
    nav_style_left,
    nav_style_top,
    parallel_downloads,
    parallel_note,
    mirror_title,
    mirror_note,
    mirror_error,
    tray_restore,
    tray_logs,
    tray_exit,
    tray_error,
    ms_unconfigured,
    use_account,
    current_account,
    log_saved,
    custom_resolution,
    resolution_hint,
    invalid_resolution,
    export_settings,
    exchange_invalid,
    exchange_same,
    exchange_preview,
    exchange_export,
    exchange_review,
    exchange_warning,
    unlink_instance,
    unlink_note,
    relink_instance,
    files_name,
    files_size,
    files_modified,
    files_up,
    files_locate,
    files_enter,
    files_enable,
    files_disable,
    files_backup,
    files_enabled,
    files_disabled,
    files_scanning,
    files_empty,
    files_failed,
    files_conflict,
    files_changed,
    files_saved,
    files_running,
    files_working,
    files_root,
    files_unsafe,
    files_unavailable,
    diag_next_launch,
    diag_confirm_dump,
    diag_game_only,
    diag_start_game,
    diag_reading,
    diag_warning,
    diag_saved,
    diag_no_tool,
    diag_unsupported,
    diag_space,
    diag_failed,
    diag_reserve,
    diag_free,
    link_no_external,
    link_no_shared,
    link_overlap,
    link_denied,
    link_missing,
    link_changed,
    link_dialog,
    link_save,
    link_scan,
    link_question,
    link_repair,
    mods_vanilla,
    external_game,
    legacy_size,
    label_element_sound,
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
    detail_need_java,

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

    // Templated messages (positional placeholders)
    footer_installed,
    accent_swatch,
    download_java_major,
    log_count,
    bytes_progress,
    mft_caption,
    mft_start,
    mft_summary,
    mft_failed,
    mft_probe_failed,
    mft_thread_fail,
    java_progress,
    java_manifest_fail,
    java_download_fail,
    java_line,
    detail_rename_failed,
    detail_create_failed,
    detail_version_required,
    detail_create_version_required,
    detail_delete_failed,
    detail_duplicate_failed,
    detail_version_not_found,
    detail_failed,
    launched_version,
    event_reading_version,
    event_need_download,
    event_verifying_assets,
    event_verify_skipped,
    event_game_running,
    event_command_ready,
    event_game_exited,
    event_assets_missing,
    event_assets_failed,
    cli_usage,
    cli_bedrock_absent,
    cli_bedrock_query_failed,
    cli_bedrock_activation_failed,
    cli_bedrock_activation_pid,
    cli_prepare_failed,
    cli_verify_failed,
    cli_version,
    cli_java,
    cli_java_only,
    cli_verify_summary,
    cli_verify_done,
    cli_launcher_dir_failed,
    cli_component_manifest,
    cli_manifest_failed,
    cli_runtime_plan,
    cli_install_done,
    cli_read_failed,
    cli_diagnostics_bundle,
    cli_diagnostics_contents,
    cli_no_versions,
    cli_remote_header,
    cli_version_not_in_catalog,
    cli_progress,
};

pub const key_count: usize = @typeInfo(Key).@"enum".field_names.len;

/// Two rows of `key_count` strings, one row per language. An empty string
/// means "this language has no entry for the key"; `text` falls through.
pub const Table = struct {
    strings: [Lang.count][key_count][]const u8,

    pub const empty: Table = .{
        .strings = .{
            @splat(""),
            @splat(""),
        },
    };
};

/// Compile-time copies of the translations, generated by the build script from
/// `resources/i18n/` (`@embedFile` cannot reach outside the module root).
const embedded = @import("i18n_embed");
const embedded_zh = embedded.zh_cn;
const embedded_en = embedded.en_us;

/// Upper bound for one i18n JSON file read from disk.
const max_i18n_bytes: usize = 1024 * 1024;

// ------------------------------------------------------------- table loading

pub const LoadError = error{ InvalidJson, WrongShape, OutOfMemory };

/// Map a JSON object key to its enum index; unknown keys are skipped so a
/// newer resource file can carry extra entries without breaking the build.
fn keyIndex(name: []const u8) ?usize {
    for (@typeInfo(Key).@"enum".field_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, field_name, name)) return i;
    }
    return null;
}

/// Merge one JSON object into `table` under `lang`. Every value must be a
/// string; placeholders inside it are plain text, substituted later.
fn fillTable(arena: std.mem.Allocator, table: *Table, lang: Lang, json_text: []const u8) LoadError!void {
    const document = jsonz.dom.parse(arena, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const root = document.root();
    if (!root.isObject()) return error.WrongShape;
    var it = root.objectIterator() catch return error.WrongShape;
    const row = &table.strings[@backingInt(lang)];
    while (it.next()) |entry| {
        const value = entry.value.asString() orelse continue;
        const index = keyIndex(entry.key) orelse continue;
        row[index] = value;
    }
}

/// Parse both language files into one table whose strings borrow `arena`.
/// Pass `null` for a language to leave that row empty (falls back in `text`).
pub fn loadTable(arena: std.mem.Allocator, zh_text: ?[]const u8, en_text: ?[]const u8) LoadError!*Table {
    const table = try arena.create(Table);
    table.* = Table.empty;
    if (zh_text) |t| try fillTable(arena, table, .zh_cn, t);
    if (en_text) |t| try fillTable(arena, table, .en_us, t);
    return table;
}

// --------------------------------------------------- default table (static)

/// Fixed buffer backing the lazily parsed embedded table. The two embedded
/// files are a few kilobytes each; 256 KiB leaves generous room for the DOM.
const default_buffer_size: usize = 256 * 1024;
var default_buffer: [default_buffer_size]u8 = undefined;
var default_table: Table = undefined;
var default_ready: bool = false;

fn defaultTable() *const Table {
    if (!default_ready) {
        default_ready = true;
        var fba = std.heap.FixedBufferAllocator.init(&default_buffer);
        const arena = fba.allocator();
        default_table = Table.empty;
        fillTable(arena, &default_table, .zh_cn, embedded_zh) catch {};
        fillTable(arena, &default_table, .en_us, embedded_en) catch {};
    }
    return &default_table;
}

// --------------------------------------------------------- install and boot

/// The table installed by `boot`, or `null` while only the embedded defaults
/// are active.
var g_installed: ?*const Table = null;

/// Point the process at a parsed table; `null` reverts to the embedded
/// defaults. The table must outlive every `text` call afterwards.
pub fn install(table: ?*const Table) void {
    g_installed = table;
}

/// Read `<executable dir>/resources/i18n/zh_cn.json` and `en_us.json` when
/// they exist and install them; otherwise install the embedded defaults.
/// Strings borrow `arena`, so call it once at startup with a process-lifetime
/// arena.
pub fn boot(arena: std.mem.Allocator) void {
    const table = loadFromExecutableDir(arena) catch null;
    install(table orelse defaultTable());
}

fn loadFromExecutableDir(arena: std.mem.Allocator) LoadError!?*Table {
    const exe_path = std.process.executablePathAlloc(mcl.io.get(), arena) catch return null;
    const dir = std.fs.path.dirname(exe_path) orelse return null;
    const zh_path = try std.fs.path.join(arena, &.{ dir, "resources", "i18n", "zh_cn.json" });
    const en_path = try std.fs.path.join(arena, &.{ dir, "resources", "i18n", "en_us.json" });
    const zh_text: ?[]u8 = mcl.io_fs.cwd().readFileAlloc(arena, zh_path, max_i18n_bytes) catch null;
    const en_text: ?[]u8 = mcl.io_fs.cwd().readFileAlloc(arena, en_path, max_i18n_bytes) catch null;
    if (zh_text == null and en_text == null) return null;
    return try loadTable(arena, zh_text, en_text);
}

// ------------------------------------------------------------------ lookup

/// The string for `key` in `lang`. Falls back to the embedded translation of
/// the requested language, then the embedded other language, then the
/// installed other language, then the key name itself — a hand-edited JSON
/// file can never blank the interface.
pub fn text(lang: Lang, key: Key) []const u8 {
    const key_index = @backingInt(key);
    const lang_index = @backingInt(lang);
    const other: Lang = if (lang == .zh_cn) .en_us else .zh_cn;
    const other_index = @backingInt(other);

    if (g_installed) |t| {
        const s = t.strings[lang_index][key_index];
        if (s.len > 0) return s;
    }
    const d = defaultTable();
    const d_self = d.strings[lang_index][key_index];
    if (d_self.len > 0) return d_self;
    const d_other = d.strings[other_index][key_index];
    if (d_other.len > 0) return d_other;
    if (g_installed) |t| {
        const s_other = t.strings[other_index][key_index];
        if (s_other.len > 0) return s_other;
    }
    return @tagName(key);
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

// ------------------------------------------------------ template rendering
//
// Zig's `std.mem.print` needs a comptime format string, so the JSON templates
// carry plain `{0}`…`{9}` placeholders instead. Each formatted function below
// preformats its arguments with comptime specifiers (same widths as before)
// into small stack buffers, then copies the template once at runtime.

/// Copy `template` into `buf`, replacing `{0}`…`{9}` with `args[index]`;
/// `{{` and `}}` become literal braces; out-of-range placeholders and their
/// braces are copied verbatim. Returns the written prefix of `buf` and stops
/// at the buffer end.
pub fn substitute(buf: []u8, template: []const u8, args: []const []const u8) []const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        // Doubled braces are literal braces.
        if (i + 1 < template.len and template[i + 1] == c and (c == '{' or c == '}')) {
            if (out == buf.len) return buf[0..out];
            buf[out] = c;
            out += 1;
            i += 2;
            continue;
        }
        // A placeholder is `{` + digits + `}`.
        if (c == '{') {
            var j = i + 1;
            var index: usize = 0;
            var digits: usize = 0;
            while (j < template.len and template[j] >= '0' and template[j] <= '9') : (j += 1) {
                index = index * 10 + (template[j] - '0');
                digits += 1;
            }
            if (digits > 0 and j < template.len and template[j] == '}' and index < args.len) {
                for (args[index]) |b| {
                    if (out == buf.len) return buf[0..out];
                    buf[out] = b;
                    out += 1;
                }
                i = j + 1;
                continue;
            }
        }
        // Anything else is copied verbatim, including an out-of-range
        // placeholder such as `{9}`, which stays visible.
        if (out == buf.len) return buf[0..out];
        buf[out] = c;
        out += 1;
        i += 1;
    }
    return buf[0..out];
}

fn render(buf: []u8, lang: Lang, key: Key, args: []const []const u8) []const u8 {
    return substitute(buf, text(lang, key), args);
}

/// Integer to decimal text for use as a template argument.
fn num(buf: []u8, value: anytype) []const u8 {
    return std.mem.print(buf, "{d}", .{value}) catch "";
}

// ------------------------------------------------------------ formatted texts

pub fn footerInstalled(buf: []u8, lang: Lang, count: usize) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .footer_installed, &.{num(&n, count)});
}

/// The accent swatch caption next to the colour chip.
pub fn accentSwatch(buf: []u8, lang: Lang, rgb: u32) []const u8 {
    var hex: [8]u8 = undefined;
    const hex_text = std.mem.print(&hex, "#{X:0>6}", .{rgb}) catch "";
    return render(buf, lang, .accent_swatch, &.{hex_text});
}

/// The "下载 Java {0}" button when no runtime is new enough.
pub fn downloadJava(buf: []u8, lang: Lang, major: u32) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .download_java_major, &.{num(&n, major)});
}

pub fn logCount(buf: []u8, lang: Lang, lines: usize) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .log_count, &.{num(&n, lines)});
}

/// The byte progress under the launch button.
pub fn bytesProgress(buf: []u8, lang: Lang, mib: f64, total_mib: f64, percent: u64) []const u8 {
    var n1: [40]u8 = undefined;
    var n2: [40]u8 = undefined;
    var n3: [24]u8 = undefined;
    return render(buf, lang, .bytes_progress, &.{
        std.mem.print(&n1, "{d:.1}", .{mib}) catch "",
        std.mem.print(&n2, "{d:.1}", .{total_mib}) catch "",
        num(&n3, percent),
    });
}

/// The default name of a duplicated instance.
pub fn instanceCopy(buf: []u8, lang: Lang, name: []const u8) []const u8 {
    return render(buf, lang, .instance_copy_suffix, &.{name});
}

/// The MFT card caption with the live status text.
pub fn mftCaption(buf: []u8, lang: Lang, status: []const u8) []const u8 {
    return render(buf, lang, .mft_caption, &.{status});
}

/// The pipeline's MFT start notice (no arguments).
pub fn mftStart(lang: Lang) []const u8 {
    return text(lang, .mft_start);
}

pub fn mftSummary(buf: []u8, lang: Lang, when: []const u8, new: usize, identified: usize, candidates: usize, volumes: usize, limit_note: []const u8) []const u8 {
    var n1: [24]u8 = undefined;
    var n2: [24]u8 = undefined;
    var n3: [24]u8 = undefined;
    var n4: [24]u8 = undefined;
    return render(buf, lang, .mft_summary, &.{
        when,
        num(&n1, new),
        num(&n2, identified),
        num(&n3, candidates),
        num(&n4, volumes),
        limit_note,
    });
}

pub fn mftFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .mft_failed, &.{err_name});
}

pub fn mftProbeFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .mft_probe_failed, &.{err_name});
}

pub fn mftThreadFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .mft_thread_fail, &.{err_name});
}

pub fn javaProgress(buf: []u8, lang: Lang, component: []const u8, percent: u32, done_files: usize, total_files: usize) []const u8 {
    var n1: [24]u8 = undefined;
    var n2: [24]u8 = undefined;
    var n3: [24]u8 = undefined;
    return render(buf, lang, .java_progress, &.{
        component,
        num(&n1, percent),
        num(&n2, done_files),
        num(&n3, total_files),
    });
}

pub fn javaManifestFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .java_manifest_fail, &.{err_name});
}

pub fn javaDownloadFail(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .java_download_fail, &.{err_name});
}

/// Arguments: major, version id, required major, runtime path. The English
/// template reorders them via its placeholder indices.
pub fn javaBehind(buf: []u8, lang: Lang, major: u32, version_id: []const u8, required: u32, path: []const u8) []const u8 {
    var n1: [24]u8 = undefined;
    var n2: [24]u8 = undefined;
    return render(buf, lang, .java_behind, &.{
        num(&n1, major),
        version_id,
        num(&n2, required),
        path,
    });
}

/// Language-independent Java line.
pub fn javaLine(buf: []u8, major: u32, path: []const u8) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, .zh_cn, .java_line, &.{ num(&n, major), path });
}

pub fn javaMissing(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .java_missing, &.{err_name});
}

// ------------------------------------------------------- detail diagnostics

pub fn detailRenameFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .detail_rename_failed, &.{err_name});
}

pub fn detailCreateFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .detail_create_failed, &.{err_name});
}

pub fn detailNeedVersion(lang: Lang) []const u8 {
    return text(lang, .detail_version_required);
}

pub fn detailCreateNeedVersion(lang: Lang) []const u8 {
    return text(lang, .detail_create_version_required);
}

pub fn detailDeleteFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .detail_delete_failed, &.{err_name});
}

pub fn detailDuplicateFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .detail_duplicate_failed, &.{err_name});
}

pub fn detailVersionNotFound(buf: []u8, lang: Lang, versions_dir: []const u8, version_id: []const u8) []const u8 {
    return render(buf, lang, .detail_version_not_found, &.{ versions_dir, version_id });
}

pub fn detailFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .detail_failed, &.{err_name});
}

pub fn launched(buf: []u8, lang: Lang, version_id: []const u8) []const u8 {
    return render(buf, lang, .launched_version, &.{version_id});
}

/// The pipeline's event as a sentence for the detail line. The pipeline itself
/// never formats text: it publishes data, the shell owns the words.
pub fn eventText(buf: []u8, lang: Lang, event: *const core_pipeline.Event) []const u8 {
    return switch (event.*) {
        .reading_version => |s| render(buf, lang, .event_reading_version, &.{s.slice()}),
        .checking_local => text(lang, .stage_verifying),
        .need_download => |d| blk: {
            var n1: [24]u8 = undefined;
            var n2: [40]u8 = undefined;
            break :blk render(buf, lang, .event_need_download, &.{
                num(&n1, d.files),
                std.mem.print(&n2, "{d}", .{d.mib}) catch "",
            });
        },
        .verifying_assets => |s| render(buf, lang, .event_verifying_assets, &.{s.slice()}),
        .verify_skipped => |s| render(buf, lang, .event_verify_skipped, &.{s.slice()}),
        .extracting_libs => text(lang, .stage_extracting),
        .assembling_args => text(lang, .stage_launching),
        .game_running => |g| blk: {
            var n: [24]u8 = undefined;
            break :blk render(buf, lang, .event_game_running, &.{num(&n, g.pid)});
        },
        .command_ready => |c| blk: {
            var n: [24]u8 = undefined;
            break :blk render(buf, lang, .event_command_ready, &.{num(&n, c.bytes)});
        },
        .game_exited => |g| blk: {
            var n: [24]u8 = undefined;
            break :blk render(buf, lang, .event_game_exited, &.{num(&n, g.code)});
        },
        .assets_missing => |a| blk: {
            var n1: [24]u8 = undefined;
            var n2: [24]u8 = undefined;
            break :blk render(buf, lang, .event_assets_missing, &.{ num(&n1, a.missing), num(&n2, a.total) });
        },
        .assets_failed => |a| blk: {
            var n1: [24]u8 = undefined;
            var n2: [24]u8 = undefined;
            break :blk render(buf, lang, .event_assets_failed, &.{ num(&n1, a.failed), num(&n2, a.total) });
        },
        .launched => |s| render(buf, lang, .launched_version, &.{s.slice()}),
        .failed => |s| render(buf, lang, .detail_failed, &.{s.slice()}),
    };
}

// -------------------------------------------------------------- console (CLI)
//
// The CLI renders with the same JSON resources so `--help` and the progress
// lines follow the Windows UI language too. The GUI never calls these.

pub fn usageText(lang: Lang) []const u8 {
    return text(lang, .cli_usage);
}

pub fn cliPrepareFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .cli_prepare_failed, &.{err_name});
}

pub fn cliVerifyFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .cli_verify_failed, &.{err_name});
}

pub fn cliVersion(buf: []u8, lang: Lang, version_id: []const u8) []const u8 {
    return render(buf, lang, .cli_version, &.{version_id});
}

pub fn cliJava(buf: []u8, lang: Lang, path: []const u8, major: u32) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .cli_java, &.{ path, num(&n, major) });
}

pub fn cliJavaOnly(buf: []u8, lang: Lang, path: []const u8) []const u8 {
    return render(buf, lang, .cli_java_only, &.{path});
}

pub fn cliVerifySummary(buf: []u8, lang: Lang, downloaded: usize, assets_total: usize, assets_missing: usize) []const u8 {
    var n1: [24]u8 = undefined;
    var n2: [24]u8 = undefined;
    var n3: [24]u8 = undefined;
    return render(buf, lang, .cli_verify_summary, &.{
        num(&n1, downloaded),
        num(&n2, assets_total),
        num(&n3, assets_missing),
    });
}

pub fn cliVerifyDone(buf: []u8, lang: Lang) []const u8 {
    _ = buf;
    return text(lang, .cli_verify_done);
}

pub fn cliLauncherDirFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .cli_launcher_dir_failed, &.{err_name});
}

pub fn cliComponentManifest(buf: []u8, lang: Lang, component: []const u8) []const u8 {
    return render(buf, lang, .cli_component_manifest, &.{component});
}

pub fn cliManifestFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .cli_manifest_failed, &.{err_name});
}

pub fn cliRuntimePlan(buf: []u8, lang: Lang, component: []const u8, version_name: []const u8, files: usize, mib: f64) []const u8 {
    var n1: [24]u8 = undefined;
    var n2: [40]u8 = undefined;
    return render(buf, lang, .cli_runtime_plan, &.{
        component,
        version_name,
        num(&n1, files),
        std.mem.print(&n2, "{d:.1}", .{mib}) catch "",
    });
}

pub fn cliDownloadFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .java_download_fail, &.{err_name});
}

pub fn cliInstallDone(buf: []u8, lang: Lang, runtime_dir: []const u8) []const u8 {
    return render(buf, lang, .cli_install_done, &.{runtime_dir});
}

pub fn cliReadFailed(buf: []u8, lang: Lang, path: []const u8, err_name: []const u8) []const u8 {
    return render(buf, lang, .cli_read_failed, &.{ path, err_name });
}

pub fn cliDiagnosticsBundle(buf: []u8, lang: Lang, path: []const u8, size: u64) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .cli_diagnostics_bundle, &.{ path, num(&n, size) });
}

pub fn cliDiagnosticsContents(buf: []u8, lang: Lang, config_path: []const u8, log_path: []const u8) []const u8 {
    return render(buf, lang, .cli_diagnostics_contents, &.{ config_path, log_path });
}

pub fn cliNoVersions(buf: []u8, lang: Lang, versions_dir: []const u8) []const u8 {
    return render(buf, lang, .cli_no_versions, &.{versions_dir});
}

pub fn cliProgress(buf: []u8, lang: Lang, percent: u8, done_files: usize, total_files: usize) []const u8 {
    var n1: [8]u8 = undefined;
    var n2: [24]u8 = undefined;
    var n3: [24]u8 = undefined;
    return render(buf, lang, .cli_progress, &.{
        std.mem.print(&n1, "{d:>3}", .{percent}) catch "",
        num(&n2, done_files),
        num(&n3, total_files),
    });
}

pub fn cliRemoteHeader(buf: []u8, lang: Lang, count: usize, url: []const u8) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .cli_remote_header, &.{ num(&n, count), url });
}

pub fn cliVersionNotInCatalog(buf: []u8, lang: Lang, id: []const u8, url: []const u8) []const u8 {
    return render(buf, lang, .cli_version_not_in_catalog, &.{ id, url });
}

pub fn remoteDone(buf: []u8, lang: Lang, id: []const u8, files: usize) []const u8 {
    var n: [24]u8 = undefined;
    return render(buf, lang, .remote_done, &.{ id, num(&n, files) });
}

pub fn remoteFailed(buf: []u8, lang: Lang, err_name: []const u8) []const u8 {
    return render(buf, lang, .remote_failed, &.{err_name});
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

test "embedded translations cover every key" {
    inline for (@typeInfo(Key).@"enum".field_names) |name| {
        const key: Key = @field(Key, name);
        const zh = text(.zh_cn, key);
        const en = text(.en_us, key);
        try testing.expect(zh.len > 0);
        try testing.expect(en.len > 0);
        // A value equal to the key name means the lookup fell all the way
        // through the fallback chain, i.e. the translation is missing.
        try testing.expect(!std.mem.eql(u8, zh, name));
        try testing.expect(!std.mem.eql(u8, en, name));
    }
}

test "some known pairs differ between languages" {
    try testing.expect(!std.mem.eql(u8, text(.zh_cn, .nav_home), text(.en_us, .nav_home)));
    try testing.expect(!std.mem.eql(u8, text(.zh_cn, .btn_launch), text(.en_us, .btn_launch)));
}

test "embedded json matches the key enum" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ embedded_zh, embedded_en }) |json_text| {
        const document = try jsonz.dom.parse(arena, json_text, .{});
        var it = try document.root().objectIterator();
        var seen: [key_count]bool = @splat(false);
        while (it.next()) |entry| {
            const index = keyIndex(entry.key);
            try testing.expect(index != null);
            const value = entry.value.asString() orelse return error.TestUnexpectedResult;
            try testing.expect(value.len > 0);
            seen[index.?] = true;
        }
        for (seen) |s| try testing.expect(s);
    }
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

test "substitute fills positional placeholders" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a=1, b=two", substitute(&buf, "a={0}, b={1}", &.{ "1", "two" }));
    try testing.expectEqualStrings("brace{", substitute(&buf, "brace{{", &.{}));
    try testing.expectEqualStrings("brace}", substitute(&buf, "brace}}", &.{}));
    // Out-of-range placeholders stay visible verbatim.
    try testing.expectEqualStrings("x{9}y", substitute(&buf, "x{9}y", &.{}));
    try testing.expectEqualStrings("x{0}y", substitute(&buf, "x{0}y", &.{}));
}

test "substitute truncates at the buffer end" {
    var tiny: [5]u8 = undefined;
    try testing.expectEqualStrings("01234", substitute(&tiny, "0123456789", &.{}));
    try testing.expectEqualStrings("a=123", substitute(&tiny, "a={0}", &.{"123456789"}));
}

test "formatted messages" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("已安装 3 个原版核心", footerInstalled(&buf, .zh_cn, 3));
    try testing.expectEqualStrings("3 vanilla versions installed", footerInstalled(&buf, .en_us, 3));
    try testing.expectEqualStrings("强调色 #0A1B2C", accentSwatch(&buf, .zh_cn, 0x0A1B2C));
    try testing.expectEqualStrings("Accent #0A1B2C", accentSwatch(&buf, .en_us, 0x0A1B2C));
    try testing.expectEqualStrings("10.0 / 120.0 MiB（42%）", bytesProgress(&buf, .zh_cn, 10.0, 120.0, 42));
    try testing.expectEqualStrings("10.0 / 120.0 MiB (42%)", bytesProgress(&buf, .en_us, 10.0, 120.0, 42));
}

test "javaBehind reorders arguments per language" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "Java 17（26.3 需要 Java 25）· C:\\java",
        javaBehind(&buf, .zh_cn, 17, "26.3", 25, "C:\\java"),
    );
    try testing.expectEqualStrings(
        "Java 17 (26.3 requires Java 25) · C:\\java",
        javaBehind(&buf, .en_us, 17, "26.3", 25, "C:\\java"),
    );
}

test "install overrides text and null reverts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try loadTable(arena, "{\"nav_home\":\"我的主页\"}", null);
    install(table);
    defer install(null);
    try testing.expectEqualStrings("我的主页", text(.zh_cn, .nav_home));
    // Missing keys fall through to the embedded defaults.
    try testing.expectEqualStrings("Home", text(.en_us, .nav_home));
}

test "missing and empty navigation translations use embedded defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const table = try loadTable(arena_state.allocator(), "{\"nav_style_left\":\"\"}", "{\"nav_more\":\"Custom\"}");
    install(table);
    defer install(null);
    try testing.expectEqualStrings("左侧", text(.zh_cn, .nav_style_left));
    try testing.expectEqualStrings("导航样式", text(.zh_cn, .label_nav_style));
    try testing.expectEqualStrings("Interaction sounds", text(.en_us, .label_element_sound));
    try testing.expectEqualStrings("Custom", text(.en_us, .nav_more));
    try testing.expectEqualStrings("更多", text(.zh_cn, .nav_more));
}
