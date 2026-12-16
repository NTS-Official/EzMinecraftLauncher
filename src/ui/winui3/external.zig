//! Windows folder association. The picker and version scan do not write to the target.
const std = @import("std");
const mcl = @import("emcl");
const c = @import("fluent").host.c;
const model = @import("model.zig");
const App = model.App;
const binding = @import("bindings.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const l10n = @import("l10n.zig");
const Instance = mcl.instances.Instance;

pub const message = c.WM_APP + 74;
const Arena = std.heap.ArenaAllocator;
const Scan = struct {
    arena: Arena,
    path: []const u8,
    store: []const u8,
    shared: []const u8,
    previous: ?[]const u8,
    mode: mcl.instances.ExternalMode,
    versions: []const []const u8 = &.{},
};
const Pending = struct { scan: *Scan, future: std.Io.Future(?anyerror) };
pub const State = struct { pending: ?Pending = null };

fn release(app: *App, scan: *Scan) void {
    scan.arena.deinit();
    app.allocator.destroy(scan);
}

pub fn deinit(app: *App) void {
    var pending = app.external.pending orelse return;
    app.external.pending = null;
    _ = pending.future.cancel(mcl.io.get());
    release(app, pending.scan);
}

pub fn importFolder(app: *App) void {
    chooseAssociation(app, null) catch |err| reportAssociation(app, err);
}

pub fn relink(app: *App) void {
    const previous = model.selected(app) orelse return;
    if (previous.external_path == null) return;
    chooseAssociation(app, previous) catch |err| reportAssociation(app, err);
}

fn reportAssociation(app: *App, err: anyerror) void {
    if (err == error.Busy) return binding.notify(app, .processing, .info);
    app.logger.log(.err, "external", "{s}", .{@errorName(err)});
    const reason: l10n.Key = switch (err) {
        error.NoExternalVersion => .link_no_external,
        error.NoSharedVersion => .link_no_shared,
        error.InstanceStoreOverlap => .link_overlap,
        error.AccessDenied => .link_denied,
        error.FileNotFound, error.NotDir, error.InvalidExternalPath => .link_missing,
        error.Changed => .link_changed,
        error.DialogFailed => .link_dialog,
        error.SaveFailed => .link_save,
        else => .link_scan,
    };
    binding.notify(app, reason, .warning);
}

fn chooseAssociation(app: *App, previous: ?*const Instance) !void {
    if (app.running or app.running_install or app.external.pending != null) return error.Busy;
    var scratch = Arena.init(app.allocator);
    defer scratch.deinit();
    const picked = try pickFolder(app, scratch.allocator()) orelse return;
    const question = try std.unicode.utf8ToUtf16LeAllocZ(scratch.allocator(), l10n.text(app.lang, .link_question));
    const mode: mcl.instances.ExternalMode = switch (c.MessageBoxW(app.hwnd, question.ptr, wide("EMCL"), c.MB_YESNOCANCEL | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION)) {
        c.IDYES => .full,
        c.IDNO => .game_only,
        c.IDCANCEL => return,
        else => return error.DialogFailed,
    };
    try startScan(app, previous, .{ .path = picked, .mode = mode });
}

/// Reuse the external installation picker rather than listing versions from the shared root.
pub fn changeVersion(app: *App) void {
    const inst = model.selected(app) orelse return;
    const path = inst.external_path orelse return;
    startScan(app, inst, .{ .path = path, .mode = .full }) catch |err| reportAssociation(app, err);
}

const Source = struct { path: []const u8, mode: mcl.instances.ExternalMode };
fn startScan(app: *App, previous: ?*const Instance, source: Source) !void {
    if (app.running or app.external.pending != null) return error.Busy;
    const store = app.store orelse return error.NoInstanceStore;
    const scan = try app.allocator.create(Scan);
    errdefer app.allocator.destroy(scan);
    var arena = Arena.init(app.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const path = try a.dupe(u8, source.path);
    const shared = try a.dupe(u8, app.dirs.root);
    const root = try a.dupe(u8, store.root);
    const id = if (previous) |inst| try a.dupe(u8, inst.id) else null;
    scan.* = .{ .arena = arena, .path = path, .shared = shared, .store = root, .previous = id, .mode = source.mode };
    const io = mcl.io.get();
    app.external.pending = .{ .scan = scan, .future = try io.concurrent(worker, .{ io, app.hwnd, scan }) };
    binding.notify(app, .processing, .info);
}

fn worker(io: std.Io, hwnd: c.HWND, scan: *Scan) ?anyerror {
    defer if (c.PostMessageW(hwnd, message, 0, 0) == 0) std.log.warn("external scan completion message failed", .{});
    scanVersions(io, scan) catch |err| return err;
    return null;
}

fn isVanilla(arena: std.mem.Allocator, dirs: *const mcl.paths.GameDirs, id: []const u8) !bool {
    if (!mcl.version_manifest.isSafeVersionId(id)) return false;
    const path = try dirs.versionJson(id);
    defer dirs.allocator.free(path);
    const body = try mcl.io_fs.cwd().readFileAlloc(arena, path, 16 * 1024 * 1024);
    const doc = try @import("jsonz").dom.parse(arena, body, .{});
    const profile = doc.root();
    if (profile.get("inheritsFrom") != null) return false;
    const kind = (profile.get("type") orelse return false).asString() orelse return false;
    if (!mcl.version_manifest.isVanillaEntry(.{ .id = id, .kind = mcl.version_manifest.Kind.fromString(kind), .url = "" })) return false;
    const version = try mcl.version.parse(arena, body);
    if (!std.mem.eql(u8, version.id, id)) return false;
    if (std.mem.eql(u8, version.main_class, "net.minecraft.client.main.Main")) return true;
    // Before 1.6 Mojang used LaunchWrapper too. Modded tweakers share its entry point.
    if (!std.mem.eql(u8, version.main_class, "net.minecraft.launchwrapper.Launch") or !std.mem.startsWith(u8, id, "1.")) return false;
    const minor = std.mem.sliceTo(id[2..], '.');
    if (minor.len != 1 or minor[0] > '5') return false;
    const legacy = version.minecraft_arguments orelse return false;
    return std.mem.find(u8, legacy, "--tweakClass") == null;
}

fn scanVersions(io: std.Io, scan: *Scan) !void {
    const a = scan.arena.allocator();
    scan.path = try mcl.instances.resolveExternal(a, scan.store, scan.path);
    const dirs = try mcl.paths.GameDirs.init(a, if (scan.mode == .full) scan.path else scan.shared);
    var ids = try mcl.version_manifest.listInstalled(a, &dirs);
    var kept: usize = 0;
    for (ids.items) |id| {
        try io.checkCancel();
        var scratch = Arena.init(scan.arena.child_allocator);
        defer scratch.deinit();
        const supported = isVanilla(scratch.allocator(), &dirs, id) catch |err| switch (err) {
            error.OutOfMemory, error.AccessDenied, error.Canceled => return err,
            else => continue, // One corrupt profile must not hide valid installations.
        };
        if (!supported) continue;
        ids.items[kept] = id;
        kept += 1;
    }
    if (kept == 0) return if (scan.mode == .full) error.NoExternalVersion else error.NoSharedVersion;
    scan.versions = ids.items[0..kept];
}

/// Call only for the scan completion message. True requests focus on the new name.
pub fn collect(app: *App) bool {
    var pending = app.external.pending orelse return false;
    app.external.pending = null;
    defer release(app, pending.scan);
    if (pending.future.await(mcl.io.get())) |err| {
        reportAssociation(app, err);
        return false;
    }
    return saveSelection(app, pending.scan) catch |err| {
        reportAssociation(app, err);
        return false;
    };
}

fn saveSelection(app: *App, scan: *Scan) !bool {
    if (app.running or app.running_install or @import("files.zig").writing(app)) return error.Changed;
    const store = app.store orelse return error.NoInstanceStore;
    if (!std.mem.eql(u8, store.root, scan.store) or (scan.mode == .game_only and !std.mem.eql(u8, app.dirs.root, scan.shared))) return error.Changed;
    const version = try pickVersion(app, scan.arena.allocator(), scan.versions) orelse return false;
    const previous = if (scan.previous) |id| blk: {
        const inst = model.selected(app) orelse return error.Changed;
        if (!std.mem.eql(u8, inst.id, id) or inst.external_path == null) return error.Changed;
        break :blk inst;
    } else null;
    var saved = mcl.instances.saveExternal(&store, app.allocator, .{ .path = scan.path, .mode = scan.mode, .version_id = version, .previous = previous }) catch |err| switch (err) {
        error.FileNotFound, error.InstanceStoreOverlap => return err,
        else => {
            app.logger.log(.err, "external", "save: {s}", .{@errorName(err)});
            return error.SaveFailed;
        },
    };
    defer saved.deinit(app.allocator);
    try binding.setConfigString(app, &app.config.launcher.selected_instance, saved.id);
    try binding.reloadInstances(app);
    binding.saveConfig(app);
    return scan.previous == null;
}

/// COM guarantees non-null vtable entries on the requested interfaces.
fn pickFolder(app: *App, arena: std.mem.Allocator) !?[]const u8 {
    const init = c.CoInitializeEx(null, c.COINIT_APARTMENTTHREADED);
    if (init < 0 and init != c.RPC_E_CHANGED_MODE) return error.DialogFailed;
    defer if (init >= 0) c.CoUninitialize();
    var result: ?*c.IFileOpenDialog = null;
    if (c.CoCreateInstance(&c.CLSID_FileOpenDialog, null, c.CLSCTX_INPROC_SERVER, &c.IID_IFileOpenDialog, @ptrCast(&result)) < 0) return error.DialogFailed;
    const dialog = result orelse return error.DialogFailed;
    const v = dialog.lpVtbl[0];
    defer _ = v.Release.?(dialog);
    var flags: c.FILEOPENDIALOGOPTIONS = 0;
    if (v.GetOptions.?(dialog, &flags) < 0 or v.SetOptions.?(dialog, flags | c.FOS_PICKFOLDERS | c.FOS_FORCEFILESYSTEM | c.FOS_PATHMUSTEXIST | c.FOS_NOCHANGEDIR) < 0) return error.DialogFailed;
    const hr = v.Show.?(dialog, app.hwnd);
    if (hr == -2147023673) return null; // HRESULT_FROM_WIN32(ERROR_CANCELLED)
    if (hr < 0) return error.DialogFailed;
    var item: [*c]c.IShellItem = null;
    if (v.GetResult.?(dialog, &item) < 0 or item == null) return error.DialogFailed;
    defer _ = item.*.lpVtbl[0].Release.?(item);
    var path: c.LPWSTR = null;
    if (item.*.lpVtbl[0].GetDisplayName.?(item, c.SIGDN_FILESYSPATH, &path) < 0 or path == null) return error.DialogFailed;
    defer c.CoTaskMemFree(path);
    return try std.unicode.utf16LeToUtf8Alloc(arena, std.mem.span(path));
}

fn pickVersion(app: *App, arena: std.mem.Allocator, ids: []const []const u8) !?[]const u8 {
    if (ids.len == 0) return error.NoVersion;
    if (ids.len == 1) return ids[0];
    const menu = c.CreatePopupMenu() orelse return error.DialogFailed;
    defer _ = c.DestroyMenu(menu);
    for (ids, 1..) |id, index| {
        const label = try std.unicode.utf8ToUtf16LeAllocZ(arena, id);
        if (c.AppendMenuW(menu, c.MF_STRING, index, label.ptr) == 0) return error.DialogFailed;
    }
    var point: c.POINT = undefined;
    if (c.GetCursorPos(&point) == 0) return error.DialogFailed;
    const choice = c.TrackPopupMenu(menu, c.TPM_RETURNCMD | c.TPM_NONOTIFY, point.x, point.y, 0, app.hwnd, null);
    if (choice <= 0 or choice > ids.len) return null;
    return ids[@intCast(choice - 1)];
}

pub fn confirmRepair(app: *App, path: []const u8) !bool {
    const text = l10n.text(app.lang, .link_repair);
    const msg = try app.allocator.print("{s}\n\n{s}", .{ text, path });
    defer app.allocator.free(msg);
    const title = try std.unicode.utf8ToUtf16LeAllocZ(app.allocator, msg);
    defer app.allocator.free(title);
    return c.MessageBoxW(app.hwnd, title.ptr, wide("EMCL"), c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONWARNING) == c.IDYES;
}

test "external game and full installations scan different roots, skipping inherited profiles" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "store");
    try tmp.dir.createDirPath(io, "full/versions/1.0");
    try tmp.dir.createDirPath(io, "full/versions/1.20");
    try tmp.dir.createDirPath(io, "shared/versions/26.4");
    try tmp.dir.writeFile(io, .{ .sub_path = "full/versions/1.0/1.0.json", .data =
        \\{"id":"1.0","type":"release","mainClass":"net.minecraft.launchwrapper.Launch","minecraftArguments":"${auth_player_name}"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "full/versions/1.20/1.20.json", .data =
        \\{"id":"1.20","type":"release","inheritsFrom":"1.19","mainClass":"net.minecraft.client.main.Main"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/versions/26.4/26.4.json", .data =
        \\{"id":"26.4","type":"release","mainClass":"net.minecraft.client.main.Main"}
    });
    const dir = mcl.io_fs.Dir.fromRaw(tmp.dir);
    const store = try dir.realpathAlloc(a, "store");
    const full = try dir.realpathAlloc(a, "full");
    const shared = try dir.realpathAlloc(a, "shared");
    for ([_]mcl.instances.ExternalMode{ .full, .game_only }, [_][]const u8{ "1.0", "26.4" }) |mode, expected| {
        var scan = Scan{ .arena = Arena.init(testing.allocator), .store = store, .path = full, .shared = shared, .previous = null, .mode = mode };
        defer scan.arena.deinit();
        try scanVersions(io, &scan);
        try testing.expectEqual(1, scan.versions.len);
        try testing.expectEqualStrings(expected, scan.versions[0]);
    }
}
