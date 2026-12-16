//! Visibility of the launcher while its own game is running. The window owns
//! the icon and removes it on restore or before destroying the HWND.
const std = @import("std");
const c = @import("host.zig").c;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const hidden_marker = wide("EzMinecraftLauncher.HiddenDuringPlay");
pub const window_class = "EzMinecraftLauncherWindow";
pub const callback = c.WM_APP + 68;
pub const wake = c.WM_APP + 69;
pub const State = struct {
    mode: enum { visible, tray, hidden } = .visible,
    taskbar_created: u32 = 0,
};

/// A second launch only targets windows intentionally hidden for a game.
pub fn wakeHidden() bool {
    var previous: c.HWND = null;
    while (c.FindWindowExW(null, previous, wide(window_class), null)) |window| {
        if (c.GetPropW(window, hidden_marker) != null) {
            var result: c.DWORD_PTR = 0;
            if (c.SendMessageTimeoutW(window, wake, 0, 0, c.SMTO_ABORTIFHUNG, 1500, &result) != 0 and result == 1) return true;
        }
        previous = window;
    }
    return false;
}

fn icon(hwnd: c.HWND, action: enum { add, remove }) bool {
    var data = std.mem.zeroes(c.NOTIFYICONDATAW);
    data.cbSize = @sizeOf(c.NOTIFYICONDATAW);
    data.hWnd = hwnd;
    data.uID = 1;
    if (action == .remove) return c.Shell_NotifyIconW(c.NIM_DELETE, &data) != 0;
    data.uFlags = c.NIF_ICON | c.NIF_MESSAGE | c.NIF_TIP;
    data.uCallbackMessage = callback;
    data.hIcon = c.LoadIconW(c.GetModuleHandleW(null), wide("AppIcon")) orelse return false;
    const tip = wide("EzMinecraftLauncher");
    @memcpy(data.szTip[0..tip.len], tip);
    return c.Shell_NotifyIconW(c.NIM_ADD, &data) != 0;
}

pub fn hide(state: *State, hwnd: c.HWND, mode: enum { tray, hidden }) !void {
    if (state.mode != .visible) return;
    if (c.SetPropW(hwnd, hidden_marker, hwnd) == 0) return error.WakeRegistrationFailed;
    errdefer _ = c.RemovePropW(hwnd, hidden_marker);
    if (mode == .tray) {
        state.taskbar_created = c.RegisterWindowMessageW(wide("TaskbarCreated"));
        if (state.taskbar_created == 0 or !icon(hwnd, .add)) return error.TrayUnavailable;
        state.mode = .tray;
    } else state.mode = .hidden;
    _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

pub fn remove(state: *State, hwnd: c.HWND) void {
    if (state.mode == .visible) return;
    _ = c.RemovePropW(hwnd, hidden_marker);
    // Explorer may already have discarded the icon during a restart.
    if (state.mode == .tray) _ = icon(hwnd, .remove);
    state.* = .{};
}

pub fn restore(state: *State, hwnd: c.HWND) void {
    if (state.mode == .visible) return;
    remove(state, hwnd);
    _ = c.ShowWindow(hwnd, if (c.IsIconic(hwnd) != 0) c.SW_RESTORE else c.SW_SHOW);
    _ = c.SetForegroundWindow(hwnd);
}

pub fn readd(state: *State, hwnd: c.HWND) void {
    if (state.mode == .tray and !icon(hwnd, .add)) restore(state, hwnd);
}

pub const Command = enum { none, open, logs, exit };
pub fn menu(hwnd: c.HWND, labels: [3][]const u8) Command {
    const popup = c.CreatePopupMenu() orelse return .open;
    defer _ = c.DestroyMenu(popup);
    for (labels, 1..) |label, id| {
        var buf: [128]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(buf[0..127], label) catch return .open;
        buf[n] = 0;
        if (c.AppendMenuW(popup, c.MF_STRING, id, &buf) == 0) return .open;
    }
    var pos: c.POINT = undefined;
    if (c.GetCursorPos(&pos) == 0) return .open;
    _ = c.SetForegroundWindow(hwnd);
    defer _ = c.PostMessageW(hwnd, c.WM_NULL, 0, 0);
    return switch (c.TrackPopupMenu(popup, c.TPM_RETURNCMD | c.TPM_RIGHTBUTTON | c.TPM_NONOTIFY, pos.x, pos.y, 0, hwnd, null)) {
        1 => .open,
        2 => .logs,
        3 => .exit,
        else => .none,
    };
}

test "hidden game window registers a wake target until teardown" {
    const window = try @import("host.zig").Window.create("EzLauncherVisibilityTest", "Visibility test", 160, 100);
    defer window.destroy();
    var state: State = .{};
    try hide(&state, window.hwnd, .hidden);
    defer remove(&state, window.hwnd);
    try std.testing.expect(c.GetPropW(window.hwnd, hidden_marker) != null);
    try std.testing.expectEqual(0, c.IsWindowVisible(window.hwnd));
    remove(&state, window.hwnd);
    try std.testing.expect(c.GetPropW(window.hwnd, hidden_marker) == null);
    try std.testing.expect(state.mode == .visible);
}
