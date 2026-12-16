//! Native counters are read through a duplicate of the launch handle, never a PID lookup.
const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const Memory = extern struct {
    size: u32 = @sizeOf(Memory),
    faults: u32 = 0,
    peak_working: usize = 0,
    working: usize = 0,
    quotas: [4]usize = @splat(0),
    pagefile: usize = 0,
    peak_pagefile: usize = 0,
    private: usize = 0,
};
const ThreadEntry = extern struct {
    size: u32 = @sizeOf(ThreadEntry),
    usage: u32 = 0,
    id: u32 = 0,
    owner: u32 = 0,
    priority: i32 = 0,
    delta: i32 = 0,
    flags: u32 = 0,
};
comptime {
    std.debug.assert(@sizeOf(Memory) == 8 + 9 * @sizeOf(usize));
    std.debug.assert(@sizeOf(ThreadEntry) == 28);
}
extern "kernel32" fn DuplicateHandle(Handle, Handle, Handle, *Handle, u32, i32, u32) callconv(.winapi) i32;
extern "kernel32" fn GetProcessTimes(Handle, *u64, *u64, *u64, *u64) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimeAsFileTime(*u64) callconv(.winapi) void;
extern "kernel32" fn GetProcessHandleCount(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn K32GetProcessMemoryInfo(Handle, *Memory, u32) callconv(.winapi) i32;
extern "kernel32" fn CreateToolhelp32Snapshot(u32, u32) callconv(.winapi) Handle;
extern "kernel32" fn Thread32First(Handle, *ThreadEntry) callconv(.winapi) i32;
extern "kernel32" fn Thread32Next(Handle, *ThreadEntry) callconv(.winapi) i32;
extern "kernel32" fn QueryFullProcessImageNameW(Handle, u32, [*]u16, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetDiskFreeSpaceExW([*:0]const u16, *u64, ?*u64, ?*u64) callconv(.winapi) i32;

pub fn retain(game: Handle) !Handle {
    const current = win.GetCurrentProcess();
    var copy: Handle = undefined;
    if (DuplicateHandle(current, game, current, &copy, 0, 0, 2) == 0) return error.GameUnavailable;
    return copy;
}

pub fn javaPath(arena: std.mem.Allocator, game: Handle) ![]const u8 {
    var path: [32768]u16 = undefined;
    var n: u32 = path.len;
    if (QueryFullProcessImageNameW(game, 0, &path, &n) == 0) return error.GameUnavailable;
    return std.unicode.wtf16LeToWtf8Alloc(arena, path[0..n]);
}

pub fn spaceAvailable(arena: std.mem.Allocator, path: []const u8) !u64 {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
    var bytes: u64 = 0;
    if (GetDiskFreeSpaceExW(wide, &bytes, null, null) == 0) return error.UnknownFreeSpace;
    return bytes;
}

fn threadCount(pid: u32) !usize {
    const snapshot = CreateToolhelp32Snapshot(4, 0); // TH32CS_SNAPTHREAD
    if (snapshot == win.INVALID_HANDLE_VALUE) return error.ThreadCountUnavailable;
    defer win.CloseHandle(snapshot);
    var entry: ThreadEntry = .{};
    var count: usize = 0;
    if (Thread32First(snapshot, &entry) == 0) return error.ThreadCountUnavailable;
    while (true) {
        if (entry.owner == pid) count += 1;
        entry.size = @sizeOf(ThreadEntry);
        if (Thread32Next(snapshot, &entry) == 0) break;
    }
    if (win.GetLastError() != .NO_MORE_FILES or count == 0) return error.ThreadCountUnavailable;
    return count;
}

pub fn report(arena: std.mem.Allocator, game: Handle, pid: u32) ![]const u8 {
    var memory: Memory = .{};
    var handles: u32 = 0;
    var created: u64 = 0;
    var end: u64 = 0;
    var kernel: u64 = 0;
    var user: u64 = 0;
    var now: u64 = 0;
    if (GetProcessTimes(game, &created, &end, &kernel, &user) == 0 or
        K32GetProcessMemoryInfo(game, &memory, memory.size) == 0 or
        GetProcessHandleCount(game, &handles) == 0) return error.CountersUnavailable;
    GetSystemTimeAsFileTime(&now);
    return arena.print("pid={d}\nuptime_ms={d}\ncpu_ms={d}\nworking_set_bytes={d}\nprivate_bytes={d}\nthreads={d}\nhandles={d}\n", .{
        pid, (now -| created) / 10000, (kernel + user) / 10000, memory.working, memory.private, try threadCount(pid), handles,
    });
}
