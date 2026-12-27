//! In-memory preview data. No launcher paths or system operations.
const std = @import("std");
pub const Page = enum { play, manage, downloads, accounts, debug, about, settings };
pub const Theme = enum { system, light, dark };
pub const Filter = enum { all, releases, snapshots };
pub const Overlay = enum { none, accounts, instances, cores, java, add, rename, remove, create, edit, erase, jvm };
pub const Field = enum { search, version, draft };
pub const Action = union(enum) {
    none,
    back,
    launch,
    cancel,
    submit,
    dismiss,
    clear,
    toggle_mod,
    backup,
    verify,
    check_files,
    motion,
    auto_select,
    language,
    accent,
    log,
    memory: i16,
    page: Page,
    shortcut: Page,
    stop,
    instance: usize,
    account: usize,
    tab: usize,
    download: usize,
    open: Overlay,
    input: Field,
    core: usize,
    java: u8,
    filter: Filter,
    theme: Theme,
};

pub const Text = struct {
    data: [192]u8 = @splat(0),
    len: usize = 0,
};
pub fn read(t: *const Text) []const u8 {
    return t.data[0..t.len];
}
pub fn append(t: *Text, bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return;
    for (bytes) |c| {
        if (c < 32 or c == 127) continue;
        if (t.len == t.data.len - 1) break;
        t.data[t.len] = c;
        t.len += 1;
    }
    while (!std.unicode.utf8ValidateSlice(read(t))) t.len -= 1;
    t.data[t.len] = 0;
}
pub fn write(bytes: []const u8) Text {
    var t: Text = .{};
    append(&t, bytes);
    return t;
}
pub fn backspace(t: *Text) void {
    if (t.len == 0) return;
    t.len -= 1;
    while (t.len > 0 and t.data[t.len] & 0xc0 == 0x80) t.len -= 1;
    t.data[t.len] = 0;
}
pub fn contains(value: []const u8, query: []const u8) bool {
    if (query.len > value.len) return false;
    for (0..value.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(value[i..][0..query.len], query)) return true;
    return false;
}

pub const versions = [_][]const u8{ "1.21.11", "26.1", "1.12.2", "26.2", "26.2-rc1", "26.1-snapshot-1", "1.20.6", "1.19.4", "1.16.5", "1.8.9", "1.7.10", "1.0" };
pub fn snapshot(index: usize) bool {
    return std.mem.findScalar(u8, versions[index], '-') != null;
}
pub fn javaVersion(index: usize) u8 {
    return switch (index) {
        1, 3, 4, 5 => 25,
        0, 6 => 21,
        7 => 17,
        else => 8,
    };
}
pub const Instance = struct {
    name: Text,
    core: usize,
    memory: i32 = 4096,
    java: ?u8 = null,
    check: bool = true,
    mod: bool = true,
    backups: usize = 0,
    args: Text = .{},
};
pub const Job = enum { idle, launching, running, downloading, checking };
pub const Entry = enum { ready, start, playing, stop, download, installed, check, done, saved, cancelled, backup };
pub const Spring = struct { x: f32 = 0, v: f32 = 0 };
pub fn advance(s: *Spring, target: f32, seconds: f32) void {
    const t = @min(seconds, 1);
    const k = 30;
    const diff = s.x - target;
    const speed = s.v + k * diff;
    const decay = @exp(-k * t);
    s.x = target + (diff + speed * t) * decay;
    s.v = (s.v - k * speed * t) * decay;
    if (@abs(s.x - target) < 0.001 and @abs(s.v) < 0.02) s.* = .{ .x = target };
}
pub const State = struct {
    page: Page = .play,
    history: [32]Page = undefined,
    depth: usize = 0,
    detail: bool = false,
    narrow: bool = false,
    tab: usize = 0,
    local: bool = false,
    filter: Filter = .all,
    instances: [128]Instance = undefined,
    count: usize = 0,
    selected: usize = 0,
    accounts: [32]Text = undefined,
    users: usize = 1,
    active: usize = 0,
    installed: [versions.len]bool = @splat(false),
    search: Text = .{},
    version: Text = .{},
    draft: Text = .{},
    input: ?Field = null,
    mark: bool = false,
    overlay: Overlay = .none,
    invalid: bool = false,
    pending: usize = 0,
    scroll: f32 = 0,
    menu_scroll: f32 = 0,
    job: Job = .idle,
    elapsed: f32 = 0,
    subject: Text = .{},
    progress: f32 = 0,
    running_seconds: u32 = 0,
    entries: [32]Entry = undefined,
    logs: usize = 0,
    level: u8 = 0,
    theme: Theme = .system,
    english: bool = false,
    accent: usize = 0,
    motion: bool = true,
    auto_select: bool = true,
    slide: Spring = .{},
    popup: Spring = .{},
};
pub fn init() State {
    var s: State = .{};
    for ([_][]const u8{ "生存世界", "原版体验", "怀旧版本" }, 0..) |name, i| {
        s.instances[i] = .{ .name = write(name), .core = i, .memory = if (i == 2) 2048 else 4096 };
        s.installed[i] = true;
        s.count += 1;
    }
    s.accounts[0] = write("Player");
    record(&s, .ready);
    return s;
}
pub fn field(s: *State, id: Field) *Text {
    return switch (id) {
        .search => &s.search,
        .version => &s.version,
        .draft => &s.draft,
    };
}
pub fn record(s: *State, entry: Entry) void {
    if (s.logs == s.entries.len) {
        @memmove(s.entries[0 .. s.logs - 1], s.entries[1..]);
        s.logs -= 1;
    }
    s.entries[s.logs] = entry;
    s.logs += 1;
}
fn dismiss(s: *State) void {
    s.overlay = .none;
    s.input = null;
    s.invalid = false;
    s.mark = false;
}
pub fn navigate(s: *State, p: Page, back: bool) void {
    dismiss(s);
    if (p != s.page and !back) {
        if (s.depth == s.history.len) {
            @memmove(s.history[0 .. s.depth - 1], s.history[1..]);
            s.depth -= 1;
        }
        s.history[s.depth] = s.page;
        s.depth += 1;
    }
    s.page = p;
    s.detail = false;
    s.scroll = 0;
    const direction: f32 = if (back) -1 else 1;
    s.slide.x = direction * 72;
}
pub fn hasDraft(o: Overlay) bool {
    return switch (o) {
        .add, .rename, .create, .edit, .jvm => true,
        .none, .instances, .accounts, .cores, .java, .remove, .erase => false,
    };
}
pub fn isMenu(o: Overlay) bool {
    return switch (o) {
        .instances, .accounts, .cores, .java => true,
        .none, .add, .rename, .create, .edit, .jvm, .remove, .erase => false,
    };
}
fn open(s: *State, o: Overlay) void {
    s.overlay = o;
    s.popup = .{};
    s.menu_scroll = 0;
    s.invalid = false;
    s.draft = switch (o) {
        .rename => s.accounts[s.active],
        .edit => s.instances[s.selected].name,
        .jvm => s.instances[s.selected].args,
        .create => write(versions[s.pending]),
        .none, .accounts, .instances, .cores, .java, .add, .remove, .erase => .{},
    };
    s.input = if (hasDraft(o)) .draft else null;
    s.mark = s.input != null;
}
fn addInstance(s: *State, name: Text) void {
    if (s.count == s.instances.len) return;
    s.instances[s.count] = .{ .name = name, .core = s.pending };
    if ((s.auto_select and s.overlay == .none) or s.count == 0) s.selected = s.count;
    s.count += 1;
    s.installed[s.pending] = true;
    s.search = .{};
    record(s, .installed);
    if (s.auto_select and s.overlay == .none) navigate(s, .play, false);
}
fn start(s: *State, job: Job, name: Text, entry: Entry) void {
    s.job = job;
    s.subject = name;
    s.progress = 0;
    s.elapsed = 0;
    s.running_seconds = 0;
    record(s, entry);
}
fn submit(s: *State) void {
    const value = std.mem.trim(u8, read(&s.draft), " ");
    if (hasDraft(s.overlay) and s.overlay != .jvm and value.len == 0) {
        s.invalid = true;
        s.input = .draft;
        s.mark = true;
        return;
    }
    if (s.overlay == .rename or s.overlay == .add) {
        for (s.accounts[0..s.users], 0..) |*name, i| {
            if (s.overlay == .rename and i == s.active) continue;
            if (std.ascii.eqlIgnoreCase(read(name), value)) {
                s.invalid = true;
                s.input = .draft;
                s.mark = true;
                return;
            }
        }
    }
    s.draft = write(value);
    switch (s.overlay) {
        .add => {
            if (s.users == s.accounts.len) return;
            s.active = s.users;
            s.users += 1;
            s.accounts[s.active] = s.draft;
        },
        .rename => s.accounts[s.active] = s.draft,
        .remove => {
            s.users -= 1;
            @memmove(s.accounts[s.active..s.users], s.accounts[s.active + 1 ..][0 .. s.users - s.active]);
            s.active = 0;
        },
        .erase => {
            s.count -= 1;
            @memmove(s.instances[s.selected..s.count], s.instances[s.selected + 1 ..][0 .. s.count - s.selected]);
            s.selected = s.selected -| 1;
            if (s.count == 0) {
                s.search = .{};
                navigate(s, .play, false);
            }
        },
        .edit => s.instances[s.selected].name = s.draft,
        .jvm => s.instances[s.selected].args = s.draft,
        .create => {
            dismiss(s);
            if (s.installed[s.pending]) addInstance(s, s.draft) else start(s, .downloading, s.draft, .download);
            return;
        },
        .none, .instances, .accounts, .cores, .java => return,
    }
    record(s, .saved);
    dismiss(s);
}
pub fn tick(s: *State, dt: f32, speed: f32) void {
    const t = if (s.motion and speed > 0) dt / speed else 1;
    advance(&s.slide, 0, t);
    advance(&s.popup, if (s.overlay == .none) 0 else 1, t);
    if (s.job == .idle) return;
    s.elapsed += dt;
    if (s.job == .running) {
        s.running_seconds = @intFromFloat(s.elapsed);
        return;
    }
    s.progress = @min(1, s.elapsed / 3);
    if (s.progress < 1) return;
    const job = s.job;
    s.job = .idle;
    switch (job) {
        .launching => start(s, .running, s.subject, .playing),
        .downloading => {
            addInstance(s, s.subject);
        },
        .checking => record(s, .done),
        .running, .idle => unreachable,
    }
}
pub fn dispatch(s: *State, a: Action) void {
    s.input = null;
    s.mark = false;
    switch (a) {
        .none => {},
        .page, .shortcut => |p| navigate(s, p, false),
        .back => if (s.overlay != .none) {
            dismiss(s);
        } else if (s.detail) {
            s.detail = false;
            s.slide.x = -72;
        } else if (s.depth > 0) {
            s.depth -= 1;
            navigate(s, s.history[s.depth], true);
        },
        .instance => |i| {
            s.selected = i;
            dismiss(s);
            if (s.page == .play and s.narrow) {
                s.detail = true;
                s.slide.x = 72;
            }
        },
        .account => |i| {
            s.active = i;
            dismiss(s);
        },
        .input => |id| s.input = id,
        .tab => |i| {
            if (s.page == .manage) s.tab = i else s.local = i == 1;
            s.scroll = 0;
        },
        .filter => |f| {
            s.filter = f;
            s.scroll = 0;
        },
        .download => |i| {
            if (s.job != .idle or s.count == s.instances.len) return;
            s.pending = i;
            open(s, .create);
        },
        .open => |o| open(s, o),
        .dismiss => dismiss(s),
        .submit => submit(s),
        .launch => if (s.job == .idle and s.count > 0 and s.users > 0) {
            start(s, .launching, s.instances[s.selected].name, .start);
        },
        .cancel, .stop => if (s.job != .idle) {
            record(s, if (s.job == .running) .stop else .cancelled);
            s.job = .idle;
            s.progress = 0;
        },
        .verify => if (s.job == .idle) {
            start(s, .checking, s.instances[s.selected].name, .check);
        },
        .core => |i| {
            s.instances[s.selected].core = i;
            dismiss(s);
        },
        .java => |i| {
            s.instances[s.selected].java = if (i == 0) null else i;
            dismiss(s);
        },
        .memory => |delta| {
            const inst = &s.instances[s.selected];
            inst.memory = std.math.clamp(inst.memory + delta, 512, 16384);
        },
        .check_files => {
            const inst = &s.instances[s.selected];
            inst.check = !inst.check;
        },
        .toggle_mod => {
            const inst = &s.instances[s.selected];
            inst.mod = !inst.mod;
        },
        .backup => {
            s.instances[s.selected].backups += 1;
            record(s, .backup);
        },
        .theme => |theme| s.theme = theme,
        .motion => s.motion = !s.motion,
        .auto_select => s.auto_select = !s.auto_select,
        .language => s.english = !s.english,
        .accent => s.accent = (s.accent + 1) % 4,
        .log => s.level = (s.level + 1) % 3,
        .clear => s.logs = 0,
    }
}

test "downloads survive edits and publish local core only on completion" {
    var s = init();
    dispatch(&s, .{ .download = 3 });
    dispatch(&s, .submit);
    tick(&s, 1, 1);
    try std.testing.expect(!s.installed[3] and s.progress > 0);
    dispatch(&s, .cancel);
    try std.testing.expectEqual(3, s.count);
    dispatch(&s, .{ .download = 3 });
    dispatch(&s, .submit);
    dispatch(&s, .{ .open = .add });
    s.draft = write("Alex");
    dispatch(&s, .submit);
    tick(&s, 4, 1);
    try std.testing.expect(s.installed[3] and s.count == 4 and s.selected == 3);
    try std.testing.expectEqualStrings("26.2", read(&s.instances[3].name));
    dispatch(&s, .launch);
    tick(&s, 4, 1);
    try std.testing.expectEqual(Job.running, s.job);
    dispatch(&s, .cancel);
    try std.testing.expectEqual(Job.idle, s.job);
}
test "empty library, account validation and navigation" {
    var s = init();
    dispatch(&s, .{ .open = .add });
    s.draft = write("player");
    dispatch(&s, .submit);
    try std.testing.expect(s.invalid and s.users == 1);
    dispatch(&s, .dismiss);
    dispatch(&s, .{ .page = .manage });
    while (s.count > 0) {
        dispatch(&s, .{ .open = .erase });
        dispatch(&s, .submit);
    }
    try std.testing.expect(s.page == .play and s.count == 0);
    dispatch(&s, .{ .download = 0 });
    dispatch(&s, .submit);
    try std.testing.expectEqual(1, s.count);
    dispatch(&s, .{ .open = .remove });
    dispatch(&s, .submit);
    dispatch(&s, .launch);
    try std.testing.expect(s.users == 0 and s.job == .idle);
}
test "UTF-8 editing stays on codepoint boundaries" {
    var t = write("Alex中文");
    backspace(&t);
    try std.testing.expectEqualStrings("Alex中", read(&t));
    for (0..100) |_| append(&t, "界");
    try std.testing.expect(std.unicode.utf8ValidateSlice(read(&t)));
    try std.testing.expect(contains(read(&t), "aLeX"));
}
test "spring reverses smoothly and settles" {
    var s: Spring = .{};
    advance(&s, 1, 0.04);
    try std.testing.expect(s.x > 0 and s.x < 1);
    advance(&s, 0, 0.1);
    try std.testing.expect(s.v < 0);
    advance(&s, 0, 1);
    try std.testing.expectEqual(0, s.x);
}
test {
    _ = @import("theme.zig");
}

test "background download does not overwrite an edit or switch its target" {
    var s = init();
    dispatch(&s, .{ .download = 3 });
    dispatch(&s, .submit);
    dispatch(&s, .{ .page = .manage });
    dispatch(&s, .{ .open = .edit });
    s.draft = write("Keep this");
    tick(&s, 4, 1);
    try std.testing.expectEqual(Overlay.edit, s.overlay);
    try std.testing.expectEqualStrings("Keep this", read(&s.draft));
    dispatch(&s, .submit);
    try std.testing.expectEqualStrings("Keep this", read(&s.instances[0].name));
    try std.testing.expectEqualStrings("26.2", read(&s.instances[3].name));
}
test "per-instance options and account selection" {
    var s = init();
    dispatch(&s, .{ .memory = -512 });
    dispatch(&s, .toggle_mod);
    dispatch(&s, .backup);
    dispatch(&s, .{ .instance = 1 });
    try std.testing.expect(s.instances[1].memory == 4096 and s.instances[1].mod and s.instances[1].backups == 0);
    dispatch(&s, .{ .open = .add });
    s.draft = write("Alex");
    dispatch(&s, .submit);
    dispatch(&s, .{ .open = .rename });
    s.draft = write("Player");
    dispatch(&s, .submit);
    try std.testing.expect(s.invalid and s.input == .draft and s.active == 1);
    s.draft = write("Guest");
    dispatch(&s, .submit);
    try std.testing.expectEqualStrings("Guest", read(&s.accounts[1]));
    dispatch(&s, .{ .open = .remove });
    dispatch(&s, .submit);
    try std.testing.expect(s.active == 0 and s.users == 1);
}
