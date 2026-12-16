//! UI owns the list and at most one future. Workers only see copied inputs.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const fs = mcl.game_files;
const model = @import("model.zig");
const ctl = @import("components.zig");
const layout = @import("layout.zig");
const strings = @import("files_text.zig");
const text = strings.text;
const App = model.App;
const Rect = ui.draw.Rect;
const c = ui.host.c;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;

pub const message = c.WM_APP + 73;
const Target = struct { index: usize, generation: usize };
pub const Action = union(enum) { reload, up, sort: fs.Field, enter: Target, locate: Target, toggle: Target, backup: Target };
const Operation = enum { scan, locate, toggle, backup };
const Job = struct {
    arena: Arena,
    instance: mcl.instances.Instance,
    store: []const u8,
    launcher: []const u8,
    view: fs.View,
    relative: []const u8,
    operation: Operation,
    row: ?fs.Entry,
    order: fs.Sort,
    rows: []fs.Entry = &.{},
    game_root: []const u8 = "",
};
const Pending = struct { job: *Job, future: Io.Future(?strings.Key), generation: usize };
pub const State = struct {
    page: ?*Job = null,
    pending: ?Pending = null,
    generation: usize = 0,
    path: std.ArrayList(u8) = .empty,
    order: fs.Sort = .{},
    status: ?strings.Key = null,
    requested: bool = false,
};

pub fn writing(app: *const App) bool {
    const pending = app.files.pending orelse return false;
    return pending.job.operation == .toggle or pending.job.operation == .backup;
}

fn release(app: *App, job: *Job) void {
    job.arena.deinit();
    app.allocator.destroy(job);
}

pub fn deinit(app: *App) void {
    const s = &app.files;
    if (s.pending) |*pending| {
        _ = pending.future.cancel(mcl.io.get());
        release(app, pending.job);
    }
    if (s.page) |page| release(app, page);
    s.path.deinit(app.allocator);
    s.* = .{};
}

fn invalidate(app: *App) void {
    const s = &app.files;
    if (s.page) |page| release(app, page);
    s.page = null;
    s.generation +%= 1;
    s.status = null;
    s.requested = false;
    app.scrolls[@backingInt(model.Page.instances)].offset = 0;
}

/// Called when switching tabs, instances or game roots. Outstanding results expire.
pub fn refresh(app: *App) void {
    app.files.path.clearRetainingCapacity();
    invalidate(app);
    app.dirty = true;
}

fn view(app: *const App) ?fs.View {
    return switch (app.manage.index) {
        2 => .mods,
        3 => .worlds,
        4 => .files,
        else => null,
    };
}

extern "shell32" fn SHParseDisplayName([*:0]const u16, ?*anyopaque, *?*anyopaque, u32, ?*u32) callconv(.winapi) i32;
extern "shell32" fn SHOpenFolderAndSelectItems(*anyopaque, u32, ?*anyopaque, u32) callconv(.winapi) i32;

fn reveal(a: std.mem.Allocator, path: []const u8) !void {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    if (c.CoInitializeEx(null, c.COINIT_APARTMENTTHREADED) < 0) return error.ShellUnavailable;
    defer c.CoUninitialize();
    var pidl: ?*anyopaque = null;
    if (SHParseDisplayName(wide, null, &pidl, 0, null) < 0) return error.ShellUnavailable;
    const item = pidl orelse return error.ShellUnavailable;
    defer c.CoTaskMemFree(item);
    if (SHOpenFolderAndSelectItems(item, 0, null, 0) < 0) return error.ShellUnavailable;
}

fn run(io: Io, job: *Job) !void {
    const a = job.arena.allocator();
    const root = try job.instance.minecraftDir(a, job.store);
    if (job.operation != .scan and !std.mem.eql(u8, job.game_root, root)) return error.Changed;
    job.game_root = root;
    const loc: fs.Location = .{ .root = root, .view = job.view, .relative = job.relative };
    switch (job.operation) {
        .scan => {
            job.rows = try fs.scan(a, io, loc);
            fs.sort(job.rows, job.order);
        },
        .locate => try reveal(a, try fs.locate(a, io, loc, job.row orelse return error.NoSelection)),
        .toggle => try fs.toggle(a, io, root, job.row orelse return error.NoSelection),
        .backup => try fs.backup(a, io, .{ .root = root, .launcher = job.launcher, .timestamp_ms = Io.Timestamp.now(io, .real).toMilliseconds() }, job.row orelse return error.NoSelection),
    }
}

fn worker(io: Io, hwnd: c.HWND, job: *Job) ?strings.Key {
    defer if (hwnd != null and c.PostMessageW(hwnd, message, 0, 0) == 0) std.log.warn("file operation completion message failed", .{});
    run(io, job) catch |err| {
        if (err != error.Canceled) std.log.warn("game files {t}: {t}", .{ job.operation, err });
        return switch (err) {
            error.PathAlreadyExists => .conflict,
            error.Changed, error.FileNotFound => .changed,
            error.UnsafeEntry, error.InvalidName => .unsafe,
            else => .failed,
        };
    };
    return null;
}

fn start(app: *App, op: Operation, row: ?fs.Entry) !void {
    const s = &app.files;
    if (s.pending != null) return error.Busy;
    const inst = model.selected(app) orelse return error.NoInstance;
    const store = app.store orelse return error.NoStore;
    const tab = view(app) orelse return error.NoTab;
    const job = try app.allocator.create(Job);
    errdefer app.allocator.destroy(job);
    var arena = Arena.init(app.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var entry = row;
    if (entry) |*item| item.name = try a.dupe(u8, item.name);
    const instance: mcl.instances.Instance = .{
        .name = "",
        .version_id = "",
        .id = try a.dupe(u8, inst.id),
        .external_path = if (inst.external_path) |path| try a.dupe(u8, path) else null,
        .external_mode = inst.external_mode,
    };
    const root = try a.dupe(u8, store.root);
    const launcher = try a.dupe(u8, app.launcher_dir);
    const relative = try a.dupe(u8, s.path.items);
    const scanned_root = if (s.page) |page| try a.dupe(u8, page.game_root) else "";
    job.* = .{ .game_root = scanned_root, .arena = arena, .store = root, .launcher = launcher, .instance = instance, .view = tab, .relative = relative, .operation = op, .row = entry, .order = s.order };
    const io = mcl.io.get();
    const future = try io.concurrent(worker, .{ io, app.hwnd, job });
    s.pending = .{ .job = job, .future = future, .generation = s.generation };
    s.status = if (op == .scan) .scanning else .working;
}

/// Consume the worker's message on the UI thread. No worker reads app state.
pub fn finish(app: *App) void {
    const s = &app.files;
    var pending = s.pending orelse return;
    s.pending = null;
    const failure = pending.future.await(mcl.io.get());
    app.dirty = true;
    const job = pending.job;
    const same_instance = if (model.selected(app)) |inst| std.mem.eql(u8, inst.id, job.instance.id) else false;
    if (pending.generation != s.generation or job.view != view(app) or !same_instance) {
        s.requested = false;
        return release(app, job);
    }
    s.status = failure;
    if (failure != null) return release(app, job);
    switch (job.operation) {
        .scan => {
            if (s.page) |page| release(app, page);
            s.page = job;
            return;
        },
        .backup => s.status = .saved,
        .toggle => invalidate(app),
        .locate => {},
    }
    release(app, job);
}

fn locked(app: *const App) bool {
    if (!app.running and app.game_pid == 0) return false;
    const active = app.launch_game_dir orelse return true;
    const page = app.files.page orelse return true;
    return std.ascii.eqlIgnoreCase(active, page.game_root);
}

pub fn activate(app: *App, action: Action) void {
    const s = &app.files;
    if (app.page != .instances or s.pending != null) return;
    const tab = view(app) orelse return;
    app.dirty = true;
    switch (action) {
        .reload => invalidate(app),
        .up => {
            if (tab != .files) return;
            s.path.shrinkRetainingCapacity(std.mem.findScalarLast(u8, s.path.items, '/') orelse 0);
            invalidate(app);
        },
        .sort => |field| {
            if (s.order.field == field) s.order.direction = if (s.order.direction == .lt) .gt else .lt else s.order = .{ .field = field };
            if (s.page) |page| fs.sort(page.rows, s.order);
            s.generation +%= 1;
            app.scrolls[@backingInt(model.Page.instances)].offset = 0;
        },
        .enter, .locate, .toggle, .backup => |target| {
            const page = s.page orelse return;
            const inst = model.selected(app) orelse return;
            if (target.generation != s.generation or page.view != tab or target.index >= page.rows.len or !std.mem.eql(u8, page.instance.id, inst.id)) return;
            const item = page.rows[target.index];
            if (action == .enter) {
                if (item.kind != .directory) return;
                s.path.ensureUnusedCapacity(app.allocator, item.name.len + 1) catch {
                    s.status = .failed;
                    return;
                };
                if (s.path.items.len != 0) s.path.appendAssumeCapacity('/');
                s.path.appendSliceAssumeCapacity(item.name);
                return invalidate(app);
            }
            const op: Operation = if (action == .locate) .locate else if (action == .toggle and tab == .mods) .toggle else if (action == .backup and tab == .worlds) .backup else return;
            if (op != .locate and locked(app)) {
                s.status = .running;
                return;
            }
            start(app, op, item) catch {
                s.status = .failed;
            };
        },
    }
}

pub fn extent(app: *const App, width: f32) f32 {
    return ui.list.extent(ui.list.layout(width, app.scale), if (app.files.page) |page| page.rows.len else 0);
}

fn toolbar(app: *App, area: Rect, grid: ui.list.Layout, tab: fs.View) void {
    const s = &app.files;
    const u = app.scale;
    const busy = s.pending != null;
    const line = layout.row(area, 0, 32 * u);
    const wrapped = grid.wrapped;
    const tools = if (wrapped) line else layout.right(line, 228 * u, line.h);
    const paths = ui.list.actions(3, tools, 4 * u);
    const folder: model.Folder = switch (tab) {
        .mods => .mods,
        .worlds => .saves,
        .files => .instance,
    };
    if (tab == .files) ctl.button(app, paths[0], .{ .text = text(app.lang, .up), .hit = if (s.path.items.len != 0 and !busy) .{ .files = .up } else null });
    ctl.button(app, paths[1], .{ .text = text(app.lang, .refresh), .hit = if (busy) null else .{ .files = .reload } });
    ctl.button(app, paths[2], .{ .icon = "\u{e8b7}", .hit = .{ .folder = folder } });
    const headings = if (wrapped) layout.row(area, 38 * u, 32 * u) else layout.left(line, @min(290 * u, tools.x - line.x - 6 * u), line.h);
    const slots = ui.list.actions(3, headings, 4 * u);
    for ([_]fs.Field{ .name, .size, .modified }, [_]strings.Key{ .name, .size, .modified }, slots) |field, key, slot| {
        const active = field == s.order.field;
        const arrow: []const u8 = if (!active) "" else if (s.order.direction == .lt) " ↑" else " ↓";
        var buf: [64]u8 = undefined;
        const title = std.mem.print(&buf, "{s}{s}", .{ text(app.lang, key), arrow }) catch text(app.lang, key);
        ctl.button(app, slot, .{ .style = if (active) .standard else .subtle, .text = title, .hit = if (busy) null else .{ .files = .{ .sort = field } } });
    }
    const path = switch (tab) {
        .mods => @import("l10n.zig").text(app.lang, .mods_vanilla),
        .worlds => "saves",
        .files => if (s.path.items.len == 0) text(app.lang, .root) else s.path.items,
    };
    const status: ?strings.Key = if (locked(app) and tab != .files and s.pending == null) .running else s.status;
    const critical = if (status) |key| switch (key) {
        .failed, .changed, .unsafe, .conflict, .unavailable => true,
        else => false,
    } else false;
    ctl.label(app, layout.row(area, grid.toolbar, 26 * u), if (status) |key| text(app.lang, key) else path, ui.tokens.typography.caption, if (critical) .critical else .secondary, .left);
}

fn detail(app: *const App, buf: []u8, row: fs.Entry) []const u8 {
    const seconds = @divFloor(row.modified.toMilliseconds(), 1000);
    if (seconds < 0 or seconds > 253402300799) return "—";
    const stamp: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    const year = stamp.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = stamp.getDaySeconds();
    var utc: c.SYSTEMTIME = .{ .wYear = year.year, .wMonth = month.month.numeric(), .wDay = month.day_index + 1, .wHour = day.getHoursIntoDay(), .wMinute = day.getMinutesIntoHour() };
    var local = utc;
    if (c.SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0) local = utc;
    const state = switch (row.kind) {
        .enabled => text(app.lang, .enabled),
        .disabled => text(app.lang, .disabled),
        else => "",
    };
    var storage: [32]u8 = undefined;
    const size = if (row.kind == .directory) "" else std.mem.print(&storage, "{Bi:.2}  ·  ", .{row.size}) catch "";
    return std.mem.print(buf, "{s}{s}{s}{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ state, if (state.len > 0) "  ·  " else "", size, local.wYear, local.wMonth, local.wDay, local.wHour, local.wMinute }) catch "—";
}

fn drawRow(app: *App, rect: Rect, item: fs.Entry, target: Target) void {
    const u = app.scale;
    const busy = app.files.pending != null;
    const key: ?strings.Key = switch (item.kind) {
        .world => .backup,
        .enabled => .disable,
        .disabled => .enable,
        .directory => .enter,
        .file => null,
    };
    const compact = rect.w < 440 * u;
    const locate_width = if (compact) 34 * u else 74 * u;
    var buf: [128]u8 = undefined;
    const controls = ctl.card(app, rect, .{ .icon = switch (item.kind) {
        .directory => "\u{e8b7}",
        .world => "\u{e774}",
        .file => "\u{e7c3}",
        else => "\u{e74c}",
    }, .title = item.name, .subtitle = detail(app, &buf, item), .width = locate_width + if (key != null) 82 * u else 0 });
    ctl.button(app, layout.right(controls, locate_width, controls.h), .{ .text = if (compact) "" else text(app.lang, .locate), .icon = if (compact) "\u{e8b7}" else "", .hit = if (busy) null else .{ .files = .{ .locate = target } } });
    const label = key orelse return;
    const action: Action = switch (item.kind) {
        .world => .{ .backup = target },
        .enabled, .disabled => .{ .toggle = target },
        .directory => .{ .enter = target },
        .file => return,
    };
    ctl.button(app, layout.left(controls, 76 * u, controls.h), .{ .text = text(app.lang, label), .hit = if (busy or (item.kind != .directory and locked(app))) null else .{ .files = action } });
}

pub fn draw(app: *App, area: Rect) void {
    const s = &app.files;
    const tab = view(app) orelse return;
    if (!s.requested and s.pending == null and !app.hit_suppressed and app.store != null) {
        s.requested = true;
        start(app, .scan, null) catch {
            s.status = .unavailable;
        };
    }
    const grid = ui.list.layout(area.w, app.scale);
    toolbar(app, area, grid, tab);
    const page = s.page orelse return;
    if (page.rows.len == 0) return ctl.label(app, layout.row(area, grid.top, grid.pitch), text(app.lang, .empty), ui.tokens.typography.body, .secondary, .center);
    const visible = layout.visibleRows(app.hit_clip orelse area, area.y + grid.top, grid.pitch, page.rows.len);
    for (visible.first..visible.end) |i| {
        const rect = layout.row(area, grid.top + @as(f32, @floatFromInt(i)) * grid.pitch, 64 * app.scale);
        drawRow(app, rect, page.rows[i], .{ .index = i, .generation = s.generation });
    }
}

test "an expired scan cannot populate a new tab and running games reject writes" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try temp.dir.createDirPath(testing.io, "one/minecraft/mods");
    try temp.dir.writeFile(testing.io, .{ .sub_path = "one/minecraft/mods/demo.jar", .data = "test" });
    try temp.dir.createDirPath(testing.io, "one/minecraft/saves/demo");
    try temp.dir.writeFile(testing.io, .{ .sub_path = "one/minecraft/saves/demo/level.dat", .data = "data" });
    var instances = [_]mcl.instances.Instance{.{ .name = "One", .id = "one", .version_id = "26.3" }};
    var app: App = .{
        .allocator = gpa,
        .config = .{},
        .dirs = undefined,
        .launcher_dir = root,
        .store = .{ .allocator = gpa, .root = root },
        .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true },
        .theme = ui.theme.resolve(.light, .light, ui.tokens.Accent.fromBase(ui.tokens.default_accent)),
        .version = .{},
        .game_root = .{},
        .memory = .{},
        .instance_name = .{},
        .instance_jvm = .{},
        .jvm_args = .{},
        .page = .instances,
        .manage = .{ .index = 2 },
        .instances = &instances,
        .running = true,
    };
    defer deinit(&app);
    try start(&app, .scan, null);
    refresh(&app);
    finish(&app);
    try testing.expect(app.files.page == null);
    for ([_]usize{ 2, 3 }) |index| {
        app.manage.index = index;
        refresh(&app);
        try start(&app, .scan, null);
        finish(&app);
        const page = app.files.page orelse return error.ScanFailed;
        try testing.expectEqual(1, page.rows.len);
        const target: Target = .{ .index = 0, .generation = app.files.generation };
        activate(&app, if (index == 2) .{ .toggle = target } else .{ .backup = target });
        try testing.expectEqual(strings.Key.running, app.files.status);
        try testing.expect(!writing(&app));
    }
    const world_page = app.files.page orelse return error.ScanFailed;
    app.launch_game_dir = world_page.game_root;
    try testing.expect(locked(&app));
    app.launch_game_dir = "other/minecraft";
    try testing.expect(!locked(&app));
    app.launch_game_dir = null;
    app.running = false;
    app.manage.index = 2;
    refresh(&app);
    try start(&app, .scan, null);
    finish(&app);
    const toggle: Action = .{ .toggle = .{ .index = 0, .generation = app.files.generation } };
    activate(&app, toggle);
    try testing.expect(writing(&app));
    finish(&app);
    try testing.expect(!writing(&app));
    _ = try temp.dir.statFile(testing.io, "one/minecraft/mods/demo.jar.disabled", .{});
    activate(&app, toggle);
    try testing.expect(!writing(&app));
}
