//! Windows inbox control cues, played through WinMM without loading XAML.

const std = @import("std");
const c = @import("win32.zig").c;

pub const Cue = enum { invoke, focus, show, hide, go_back, move_next, move_previous };

/// One zero-initialized player per process. Use one owner thread and do
/// not copy a player after use. The caller owns the enable/disable decision.
pub const Player = struct {
    wave: ?*Wave = null,
    winmm: ?Winmm = null,
    next_focus: usize = 0,
};

pub const PlayError = error{
    WindowsDirectoryUnavailable,
    CueMissing,
    CueUnreadable,
    InvalidCue,
    Canceled,
    OutOfMemory,
    WinmmUnavailable,
    PlaySoundUnavailable,
    PlaybackRejected,
    PlaybackStopUnconfirmed,
};

const log = std.log.scoped(.control_sound);
const focus_names = [_][]const u8{ "Focus0", "Focus1", "Focus2", "Focus3", "Focus4" };
const sample_rate = 48_000;
const channels = 1;
const bits_per_sample = 16;
const frame_bytes = channels * bits_per_sample / 8;
const bytes_per_second = sample_rate * frame_bytes;
const header_size = 44;
const max_pcm_size = bytes_per_second;
const Wave = struct {
    // An extra byte detects oversize input; alignment is for the Win32 ABI.
    bytes: [header_size + max_pcm_size + 1]u8 align(@alignOf(u16)),
};
const Winmm = struct {
    module: c.HMODULE,
    play_sound: *const @TypeOf(c.PlaySoundW),
};

/// Read one inbox PCM cue and submit it asynchronously. A new cue stops the
/// previous one; errors never fall back to a default Windows notification.
pub fn play(player: *Player, cue: Cue, io: std.Io) PlayError!void {
    // WinMM may still be reading the buffer after an SND_ASYNC call returns.
    if (player.winmm) |winmm| try stopPlayback(winmm);

    const wave = player.wave orelse alloc: {
        const wave = try std.heap.page_allocator.create(Wave);
        player.wave = wave;
        break :alloc wave;
    };
    const name = cueName(cue, player.next_focus);
    if (cue == .focus) player.next_focus = (player.next_focus + 1) % focus_names.len;
    _ = try readWave(io, name, wave);

    const winmm = player.winmm orelse load: {
        const winmm = try loadWinmm();
        player.winmm = winmm;
        break :load winmm;
    };
    if (winmm.play_sound(@ptrCast(&wave.bytes), null, c.SND_MEMORY | c.SND_ASYNC | c.SND_NODEFAULT) == 0) {
        return error.PlaybackRejected;
    }
}

/// Stop playback and release resources on disable or shutdown. Safe to call
/// on an unused player. A failed stop retains the buffer for a later deinit.
pub fn deinit(player: *Player) void {
    if (player.winmm) |winmm| {
        stopPlayback(winmm) catch |err| {
            log.warn("cannot release control sound: {s}", .{@errorName(err)});
            return;
        };
        if (!unloadWinmm(winmm.module)) return;
    }
    if (player.wave) |wave| std.heap.page_allocator.destroy(wave);
    player.* = .{};
}

fn stopPlayback(winmm: Winmm) error{PlaybackStopUnconfirmed}!void {
    if (winmm.play_sound(null, null, 0) == 0) return error.PlaybackStopUnconfirmed;
}

fn loadWinmm() error{ WinmmUnavailable, PlaySoundUnavailable }!Winmm {
    const module = c.LoadLibraryExW(std.unicode.wtf8ToWtf16LeStringLiteral("winmm.dll"), null, c.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse
        return error.WinmmUnavailable;
    errdefer _ = unloadWinmm(module);
    const proc = c.GetProcAddress(module, "PlaySoundW") orelse return error.PlaySoundUnavailable;
    return .{ .module = module, .play_sound = @ptrCast(proc) };
}

fn unloadWinmm(module: c.HMODULE) bool {
    if (c.FreeLibrary(module) != 0) return true;
    log.warn("cannot release WinMM: Win32 error {d}", .{c.GetLastError()});
    return false;
}

// Names and PCM format come from WinUI's ElementSoundPlayerService.
fn cueName(cue: Cue, focus: usize) []const u8 {
    return switch (cue) {
        .invoke => "Invoke",
        .focus => focus_names[focus],
        .show => "Show",
        .hide => "Hide",
        .go_back => "GoBack",
        .move_next => "MoveNext",
        .move_previous => "MovePrevious",
    };
}

fn readWave(io: std.Io, name: []const u8, wave: *Wave) error{
    WindowsDirectoryUnavailable,
    CueMissing,
    CueUnreadable,
    InvalidCue,
    Canceled,
}!usize {
    var windows: [c.MAX_PATH]u16 = undefined;
    const len = c.GetSystemWindowsDirectoryW(&windows, windows.len);
    if (len == 0 or len >= windows.len) return error.WindowsDirectoryUnavailable;

    var path: [windows.len * 3 + 64]u8 = undefined;
    const dir_len = std.unicode.wtf16LeToWtf8(&path, windows[0..len]);
    const separator = if (path[dir_len - 1] == '\\') "" else "\\";
    const suffix = std.mem.print(path[dir_len..], "{s}Media\\{s}_48000Hz.raw", .{ separator, name }) catch
        return error.WindowsDirectoryUnavailable;
    const pcm = std.Io.Dir.cwd().readFile(io, path[0 .. dir_len + suffix.len], wave.bytes[header_size..]) catch |err| switch (err) {
        error.FileNotFound => return error.CueMissing,
        error.Canceled => return error.Canceled,
        else => return error.CueUnreadable,
    };
    try writeWaveHeader(wave.bytes[0..header_size], pcm.len);
    return header_size + pcm.len;
}

fn writeWaveHeader(header: *[header_size]u8, pcm_size: usize) error{InvalidCue}!void {
    if (pcm_size == 0 or pcm_size > max_pcm_size or pcm_size % frame_bytes != 0) return error.InvalidCue;
    header[0..4].* = "RIFF".*;
    std.mem.writeInt(u32, header[4..8], @intCast(header_size - 8 + pcm_size), .little);
    header[8..16].* = "WAVEfmt ".*;
    std.mem.writeInt(u32, header[16..20], 16, .little); // PCM fmt chunk size
    std.mem.writeInt(u16, header[20..22], 1, .little); // WAVE_FORMAT_PCM
    std.mem.writeInt(u16, header[22..24], channels, .little);
    std.mem.writeInt(u32, header[24..28], sample_rate, .little);
    std.mem.writeInt(u32, header[28..32], bytes_per_second, .little);
    std.mem.writeInt(u16, header[32..34], frame_bytes, .little);
    std.mem.writeInt(u16, header[34..36], bits_per_sample, .little);
    header[36..40].* = "data".*;
    std.mem.writeInt(u32, header[40..44], @intCast(pcm_size), .little);
}

test "deinit an unused player does not load WinMM" {
    std.testing.refAllDecls(@This());
    const name = std.unicode.wtf8ToWtf16LeStringLiteral("winmm.dll");
    const before = c.GetModuleHandleW(name);
    var player: Player = .{};
    deinit(&player);
    try std.testing.expectEqual(before, c.GetModuleHandleW(name));
}

test "reject empty, partial and oversized PCM" {
    var header: [header_size]u8 = undefined;
    for ([_]usize{ 0, frame_bytes - 1, max_pcm_size + frame_bytes }) |size| {
        try std.testing.expectError(error.InvalidCue, writeWaveHeader(&header, size));
    }
}

test "system control PCM has playback-ready WAV headers" {
    const wave = try std.testing.allocator.create(Wave);
    defer std.testing.allocator.destroy(wave);
    inline for (std.enums.values(Cue)) |cue| {
        for (0..if (cue == .focus) focus_names.len else 1) |focus| {
            const size = readWave(std.testing.io, cueName(cue, focus), wave) catch |err| switch (err) {
                error.CueMissing => return error.SkipZigTest,
                else => return err,
            };
            const bytes = &wave.bytes;
            try std.testing.expectEqualSlices(u8, "RIFF", bytes[0..4]);
            try std.testing.expectEqual(size - 8, std.mem.readInt(u32, bytes[4..8], .little));
            try std.testing.expectEqualSlices(u8, "WAVEfmt ", bytes[8..16]);
            try std.testing.expectEqualSlices(u8, &.{ 16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xbb, 0, 0, 0x00, 0x77, 0x01, 0, 2, 0, 16, 0 }, bytes[16..36]);
            try std.testing.expectEqualSlices(u8, "data", bytes[36..40]);
            try std.testing.expectEqual(size - 44, std.mem.readInt(u32, bytes[40..44], .little));
        }
    }
}

test "inbox WinMM confirms stop without playing a sound" {
    const winmm = loadWinmm() catch |err| switch (err) {
        error.WinmmUnavailable => return error.SkipZigTest,
        else => return err,
    };
    const stopped = stopPlayback(winmm);
    try std.testing.expect(unloadWinmm(winmm.module));
    try stopped;
}
