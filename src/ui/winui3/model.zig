//! UI thread owns the shell, selection, text fields and transient overlays.
//! Workers publish only through their progress channels and the log listener.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const l10n = @import("l10n.zig");
const profiles = @import("profiles.zig");
const draw = ui.draw;
const Rect = draw.Rect;
const host = ui.host;
const anim = ui.anim;
const frame = ui.frame;
const nav = ui.navigation;
const title_bar = ui.title_bar;
const feedback = ui.feedback;
const mft = @import("win32").mft;
const paths = mcl.paths;
const config_mod = mcl.config;
const java_mod = mcl.java;
const logging = mcl.logging;
const pipeline = mcl.pipeline;
const c = host.c;
const Theme = ui.theme.Theme;
const TextField = ui.text_field.TextField;
pub const logo = @embedFile("assets/app_logo_64.bgra");
pub const Page = enum { home, instances, versions, accounts, logs, about, settings };
pub const nav_pages = std.enums.values(Page);
pub const page_keys = [_]l10n.Key{ .nav_play, .nav_manage, .nav_get, .nav_accounts, .nav_debug, .nav_about, .nav_settings };
pub const icons = [_][]const u8{ "\u{e768}", "\u{e8b7}", "\u{e896}", "\u{e77b}", "\u{e756}", "\u{e946}", "\u{e713}" };
pub const manage_keys = [_]l10n.Key{ .general, .components, .mods, .worlds, .files };
pub const download_keys = [_]l10n.Key{ .card_remote, .local_cores };
pub const levels = [_]l10n.Key{ .level_debug, .level_info, .level_warn, .level_err };
pub const Option = profiles.Option;
pub const Folder = enum { instance, mods, saves, data };
pub const ScrollTarget = enum { page, list };
pub const Focus = enum { none, game_root, memory, instance_memory, instance_name, instance_jvm, jvm_args, parallel_downloads, mirror_base, dialog_name };
pub const Flyout = enum { none, nav_style, nav_more, instance, target, account, java, instance_java, overflow, option_menu, theme, language, behavior, log_level, resolution, version };
pub const Filter = enum { all, version };
pub const Hit = union(enum) {
    back,
    hamburger,
    cap_min,
    cap_max,
    cap_close,
    nav: Page,
    nav_more,
    dismiss_pane,
    pane,
    scroll_bar: ScrollTarget,
    combo: Flyout,
    flyout_option: usize,
    dismiss,
    dismiss_info,
    field: Focus,
    manage_tab: usize,
    download_tab: usize,
    category: mcl.version_manifest.Kind,
    get_version,
    launch,
    cancel,
    check_assets,
    export_diag,
    refind_java,
    java_mft_search,
    java_download,
    instance_verify,
    instance_new,
    instance_check,
    confirm_name,
    memory_slider,
    folder: Folder,
    copy: Option,
    card: Option,
    log_clear,
    log_autoscroll,
    log_copy,
    log_export,
    log_filter: ?logging.Level,
    defaults,
    element_sound,
    system_accent,
    version_folder: usize,
    version_verify: usize,
    version_launch: usize,
    version_new_instance: usize,
    install: usize,
    latest,
    refresh,
    add_account,
    rename_account: usize,
    delete_account: usize,
    dialog_accept,
    dialog_close,
    dialog_copy,
    target_check: usize,
    filter: Filter,
    import_folder,
    external_version,
    select_account: usize,
    forward_log,
    diagnostic: mcl.pipeline.diagnostics.Kind,
    files: @import("files.zig").Action,
};
pub const HitRect = ui.input.Target(Hit);
pub const Dialog = union(enum) {
    none,
    add_account,
    rename_account: usize,
    delete_account: usize,
    delete_instance,
    create: usize,
    install: usize,
    runtime: pipeline.Str,
    broadcast: Option,
    custom_resolution,
    import_settings,
    export_settings,
};
pub const Modal = struct {
    kind: Dialog = .none,
    unlinked: bool = false,
    exchange: profiles.Exchange = .{},
    reveal: anim.Tween = .{},
    previous: ?Hit = null,
    issue: ?l10n.Key = null,
    selected: []bool = &.{},
    first: usize = 0,
    visible: usize = 0,
    filter: ?Filter = null,
};
pub const Notice = struct {
    key: l10n.Key,
    kind: ui.widgets.InfoKind,
    start_ms: i64,
};
pub const Selector = struct { index: usize = 0, from: usize = 0, slide: anim.Tween = .{ .from = 1, .to = 1 } };
pub const Motion = struct {
    current: ?Hit = null,
    previous: ?Hit = null,
    value: anim.Tween = .{},
    fade: anim.Tween = .{},
};
pub const Switch = enum { assets, global_assets, accent, sound, forward_log, autoscroll };
pub const RamSlider = struct {
    pub const step_mb: u32 = 512;
    pub const steps: u32 = 31;
    pub const span_mb = step_mb * steps;
};
pub const Install = struct { name: TextField, id: TextField };
pub const Size = struct { w: f32, h: f32 };
pub const ScrollRegion = struct {
    rail: frame.Rail = .{},
    bar: ?frame.Bar = null,
    viewport: ?Rect = null,
};
const ScrollDrag = struct { target: ScrollTarget, grab: frame.Grab };
pub const LogRing = struct {
    pub const max_lines = 400;
    pub const line_len = 256;

    mutex: mcl.io.Mutex = .{},
    buf: [max_lines][line_len]u8 = undefined,
    lens: [max_lines]u16 = @splat(0),
    head: usize = 0,
    count: usize = 0,
    dirty: std.atomic.Value(bool) = .init(false),
    levels: [max_lines]logging.Level = @splat(.info),
};
/// Progress of a Mojang runtime download. The worker thread writes it under the
/// mutex; the UI only ever reads a snapshot, so a slow install never stalls a frame.
pub const JavaDownload = struct {
    mutex: mcl.io.Mutex = .{},
    cancel_requested: std.atomic.Value(bool) = .init(false),
    active: bool = false,
    finished: bool = false,
    /// Set by the UI once it has reported the result into the log.
    consumed: bool = false,
    ok: bool = false,
    component: []const u8 = "",
    done_files: usize = 0,
    total_files: usize = 0,
    done_bytes: u64 = 0,
    total_bytes: u64 = 0,
    java_path: [std.fs.max_path_bytes]u8 = undefined,
    java_path_len: usize = 0,
    message: [192]u8 = undefined,
    message_len: usize = 0,
};
/// Read with the Java worker's mutex held. Byte counters take precedence over file counts.
pub fn javaFraction(job: *const JavaDownload) ?f32 {
    const total = if (job.total_bytes > 0) job.total_bytes else job.total_files;
    const done = if (job.total_bytes > 0) job.done_bytes else job.done_files;
    if (total == 0) return null;
    return @as(f32, @floatFromInt(@min(total, done))) / @as(f32, @floatFromInt(total));
}

/// Separate status/result channel so an opt-in MFT scan never replaces the
/// routine Java-discovery line used on the Home and Instances pages.
pub const MftSearch = struct {
    mutex: mcl.io.Mutex = .{},
    cancel_requested: std.atomic.Value(bool) = .init(false),
    active: bool = false,
    finished: bool = false,
    consumed: bool = false,
    ok: bool = false,
    has_result: bool = false,
    result: mft.ScanResult = .{},
    message: [192]u8 = undefined,
    message_len: usize = 0,
};
pub const App = struct {
    external: @import("external.zig").State = .{},
    scan_ready: bool = false,
    files: @import("files.zig").State = .{},
    diagnostic: mcl.pipeline.diagnostics.Task = .{},
    visibility: @import("win32").tray.State = .{},
    parallel_downloads: TextField = .{},
    mirror_base: TextField = .{},
    allocator: std.mem.Allocator,
    dirs: paths.GameDirs,
    config: config_mod.Config,
    config_path: []const u8 = "",
    launcher_dir: []const u8 = "",
    logger: logging.Logger,
    theme: Theme,
    page: Page = .home,
    hwnd: c.HWND = null,
    /// Resolved UI language: `config.language` with `.system` mapped through
    /// the platform's user default UI language at startup.
    lang: l10n.Lang = .zh_cn,

    title_state: title_bar.State = .{},
    navigation: nav.State = .{},
    menu: [nav_pages.len]nav.Item = undefined,
    menu_scale: f32 = 0,
    menu_lang: ?l10n.Lang = null,
    more_rect: ?Rect = null,
    sounds: feedback.State = .{},
    keyboard: ?Hit = null,
    hit_clip: ?Rect = null,
    scrolls: [nav_pages.len]frame.Scroll = @splat(.{}),
    flyout_cursor: ?usize = null,
    flyout_first: usize = 0,
    /// Window is the foreground window: the top border and title follow.
    active: bool = true,
    maximized: bool = false,
    /// Previous pages in visit order. Re-selecting a page and going back never push.
    history: std.ArrayListUnmanaged(Page) = .empty,

    // interaction
    hits: std.ArrayListUnmanaged(HitRect) = .empty,
    hot: ?Hit = null,
    hover_tip: ?Hit = null,
    pressed: ?Hit = null,
    focus: Focus = .none,
    before_edit: TextField = .{},
    caret_on: bool = true,
    caret_at_ms: i64 = 0,
    /// High half of a surrogate pair seen in WM_CHAR, waiting for its low half.
    pending_high_surrogate: ?u16 = null,

    // motion: each animated value rides its own tween; a settled tween costs
    // nothing, so only active ones keep the frame loop invalidating.
    motion_was_running: bool = false,
    gear: anim.icon.gear.State = .idle,
    transition_from: ?Page = null,
    transition: ?frame.Transition = null,
    /// Set while the outgoing page is re-painted; keeps its hit rects out of
    /// the input map during the 150ms hand-over.
    hit_suppressed: bool = false,
    /// Reduced-motion mode: tracks jump to their end value after their delay.
    motion_mode: anim.Mode = .full,
    /// Pointer position in client pixels; WinUI's ScrollBar expands only while
    /// the pointer is over its 12px rail and after a 400ms hover delay.
    pointer: draw.Point = .{ .x = -1, .y = -1 },
    regions: [std.enums.values(ScrollTarget).len]ScrollRegion = @splat(.{}),
    scroll_drag: ?ScrollDrag = null,
    /// Focus underline growth on the focused field.
    focus_tween: anim.Tween = .{ .from = 0, .to = 0 },

    // fields
    version: TextField,
    game_root: TextField,
    memory: TextField,
    instance_name: TextField,
    instance_jvm: TextField,
    jvm_args: TextField,

    // data
    version_ids: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Instances live on disk; the list is reloaded after every mutation.
    instances: []mcl.instances.Instance = &.{},
    store: ?mcl.instances.Store = null,
    selected_instance: usize = 0,
    java_line: []const u8 = "",
    java_major: u32 = 0,
    instance_java_major: ?u32 = null,
    /// Every Java runtime found on this machine, so the user can pick one.
    runtimes: []java_mod.Runtime = &.{},
    /// Mojang runtime download; written by a worker thread, read by the UI.
    java_download: JavaDownload = .{},
    java_worker: ?std.Thread = null,
    java_fraction: f32 = 0,
    /// User-triggered, read-only MFT enumeration; separate from auto-discovery.
    mft_search: MftSearch = .{},
    mft_worker: ?std.Thread = null,

    // logging
    /// Allocated on the first visit to the debug page: the ring is 100 KiB of
    /// line buffers that an idle launcher never needs, and the same lines are
    /// already on disk.
    log_ring: ?*LogRing = null,
    minimized: bool = false,
    runtimes_loaded: bool = false,
    java_req_id: [64]u8 = undefined,
    java_req_id_len: usize = 0,
    java_req_major: ?u32 = null,
    java_req_loaded: bool = false,
    log_scroll: usize = 0,
    log_autoscroll: bool = true,
    log_level: u8 = 1,

    // launch worker
    progress: pipeline.Progress = .{},
    worker: ?std.Thread = null,
    running: bool = false,
    /// True while `running` is a remote version install rather than a launch.
    running_install: bool = false,
    game_pid: u32 = 0,
    stopped: bool = false,
    launch_game_dir: ?[]const u8 = null,
    last_stage: pipeline.Stage = .idle,
    last_event_serial: u32 = 0,
    detail_buf: [512]u8 = undefined,
    detail_len: usize = 0,

    /// Owned window + D3D11/DirectComposition surface. The renderer paints into
    /// its swapchain, so the two live and die together.
    composition: host.Composition = undefined,
    renderer: draw.Renderer = undefined,
    has_renderer: bool = false,
    recovering_device: bool = false,
    dirty: bool = true,
    scale: f32 = 1,
    mica: bool = false,
    java_line_buf: [96]u8 = undefined,

    // ComboBox flyout: which dropdown is open, its animation, and the anchor
    // rects recorded by the last paint (the flyout hangs off them).
    flyout: Flyout = .none,
    flyout_tween: anim.Tween = .{ .from = 0, .to = 0 },
    flyout_anchor: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    frame_ms: i64 = 0,
    hover: Motion = .{},
    press: Motion = .{},
    ghost: Motion = .{},
    switches: [std.enums.values(Switch).len]?anim.Tween = @splat(null),
    stage: @import("stage.zig").State = .{},
    manage: Selector = .{},
    download: Selector = .{},
    filter: mcl.version_manifest.Kind = .release,
    catalog: @import("catalog.zig").Catalog = .{},
    manifest_requested: bool = false,
    latest_requested: bool = false,
    installing: ?Install = null,
    verifying: bool = false,
    launch_name: TextField = .{},
    launch_version: TextField = .{},
    launch_memory: u32 = 0,
    launch_java_major: u32 = 0,
    launch_progress: anim.Tween = .{},
    batch_total: u64 = 0,
    instance_memory: TextField = .{},
    slider_drag: ?Rect = null,
    option: Option = .memory,
    modal: Modal = .{},
    dialog_name: TextField = .{},
    notice: ?Notice = null,
    log_filter: ?logging.Level = null,
    log_guard: mcl.io.Mutex = .{},
    defaults_open: bool = false,
    follow_accent: bool = true,

    pub const design_width: f32 = (nav.Dimensions{}).expanded_at;
    pub const design_height: f32 = 680;
};

pub fn selected(app: *const App) ?*mcl.instances.Instance {
    if (app.selected_instance >= app.instances.len) return null;
    return &app.instances[app.selected_instance];
}

pub fn field(app: *App, focus: Focus) ?*TextField {
    return switch (focus) {
        .none => null,
        inline else => |tag| &@field(app, @tagName(tag)),
    };
}

pub fn sameHit(a: ?Hit, b: ?Hit) bool {
    return std.meta.eql(a, b);
}

pub fn findCard(app: *const App, point: draw.Point) ?Option {
    if (app.modal.kind != .none or app.flyout != .none or nav.isOverlayOpen(&app.navigation)) return null;
    for (app.hits.items) |item| {
        if (item.hit != .card or !item.rect.contains(point.x, point.y)) continue;
        if (item.clip) |clip| if (!frame.contains(clip, point)) continue;
        return item.hit.card;
    }
    return null;
}

pub fn duration(app: *const App, ms: i64) i64 {
    return if (app.motion_mode == .reduced) 0 else ms;
}

pub fn transition(app: *const App, tween: *anim.Tween, now: i64, to: f32, ms: i64) void {
    if (app.motion_mode == .reduced) return tween.set(to);
    tween.begin(now, tween.value(now), to, ms, .fast_out_slow_in);
}

pub fn phase(start_ms: i64, now: i64, ms: i64, mode: anim.Mode) f32 {
    if (mode == .reduced) return 1;
    return std.math.clamp(@as(f32, @floatFromInt(now - start_ms)) / @as(f32, @floatFromInt(ms)), 0, 1);
}

pub fn optionName(option: Option) l10n.Key {
    return switch (option) {
        .name => .instance_name,
        .memory => .memory,
        .java => .card_java,
        .assets => .asset_check,
        .resolution => .resolution,
        .jvm => .args,
    };
}

pub fn optionValue(app: *const App, instance: *const mcl.instances.Instance, option: Option, buf: []u8) []const u8 {
    return switch (option) {
        .name => instance.name,
        .memory => std.mem.print(buf, "{d} MB", .{if (instance.memory_mb == 0) app.config.jvm.mem else instance.memory_mb}) catch "",
        .java => if (instance.java_path.len != 0) instance.java_path else l10n.text(app.lang, .follow_global),
        .assets => l10n.text(app.lang, if (instance.check_assets) .on_label else .off_label),
        .resolution => if (instance.resolution) |size| std.mem.print(buf, "{d} × {d}", .{ size[0], size[1] }) catch "" else l10n.text(app.lang, .badge_default),
        .jvm => if (instance.jvm_args.len != 0) instance.jvm_args else l10n.text(app.lang, .follow_global),
    };
}

pub fn selectedCount(modal: *const Modal) usize {
    var n: usize = 0;
    for (modal.selected) |picked| n += @intFromBool(picked);
    return n;
}

pub fn logLine(ring: *const LogRing, slot: usize) []const u8 {
    return ring.buf[slot][0..ring.lens[slot]];
}
