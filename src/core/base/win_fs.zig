//! Minimal Win32 declarations the core needs on top of `std.os.windows`.
//!
//! Zig 0.17 removed `@cImport`, and the translated `win32_c` module is only
//! available to the platform/UI layers, so the core keeps the handful of
//! kernel32 entry points it uses (fast directory enumeration and atomic file
//! replacement) as local `extern` declarations. Nothing here is referenced on
//! non-Windows targets, so cross builds never pull the import libraries in.

const std = @import("std");
const builtin = @import("builtin");
const io_fs = @import("io_fs.zig");
const core_io = @import("io.zig");

const w = std.os.windows;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

pub const FILE_ATTRIBUTE_DIRECTORY: w.DWORD = 0x10;
/// Ask `FindFirstFileExW` for a large kernel-side directory buffer: one
/// syscall sweep per bucket instead of a round trip per name.
pub const FIND_FIRST_EX_LARGE_FETCH: w.DWORD = 0x2;
pub const MOVEFILE_REPLACE_EXISTING: w.DWORD = 0x1;

const find_ex_info_basic: c_int = 1;
const find_ex_search_name_match: c_int = 0;

// ---------------------------------------------------------------------------
// Extern declarations (kernel32)
// ---------------------------------------------------------------------------

pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: w.DWORD,
    ftCreationTime: w.FILETIME,
    ftLastAccessTime: w.FILETIME,
    ftLastWriteTime: w.FILETIME,
    nFileSizeHigh: w.DWORD,
    nFileSizeLow: w.DWORD,
    dwReserved0: w.DWORD,
    dwReserved1: w.DWORD,
    cFileName: [260]w.WCHAR,
    cAlternateFileName: [14]w.WCHAR,
};

pub extern "kernel32" fn FindFirstFileExW(
    lpFileName: w.LPCWSTR,
    fInfoLevelId: c_int,
    lpFindFileData: *WIN32_FIND_DATAW,
    fSearchOp: c_int,
    lpSearchFilter: ?*const anyopaque,
    dwAdditionalFlags: w.DWORD,
) callconv(.winapi) w.HANDLE;

pub extern "kernel32" fn FindNextFileW(
    hFindFile: w.HANDLE,
    lpFindFileData: *WIN32_FIND_DATAW,
) callconv(.winapi) w.BOOL;

pub extern "kernel32" fn FindClose(
    hFindFile: w.HANDLE,
) callconv(.winapi) w.BOOL;

pub extern "kernel32" fn MoveFileExW(
    lpExistingFileName: w.LPCWSTR,
    lpNewFileName: w.LPCWSTR,
    dwFlags: w.DWORD,
) callconv(.winapi) w.BOOL;

// ---------------------------------------------------------------------------
// Path conversion
// ---------------------------------------------------------------------------

/// Converts a UTF-8 path into a null-terminated UTF-16 string inside `buf`.
/// Returns the full null-terminated slice; `error.NameTooLong` when the path
/// does not fit.
pub fn utf16Path(buf: []w.WCHAR, path: []const u8) error{ NameTooLong, InvalidUtf8 }![*:0]const w.WCHAR {
    if (path.len >= buf.len - 1) return error.NameTooLong;
    const len = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], path) catch return error.InvalidUtf8;
    buf[len] = 0;
    return @ptrCast(buf[0..len :0].ptr);
}

fn mapFindError(code: w.Win32Error) anyerror {
    return switch (code) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        else => error.Unexpected,
    };
}

// ---------------------------------------------------------------------------
// Bucket scan
// ---------------------------------------------------------------------------

/// `(hash -> size on disk)` for one `assets/objects/<xx>` bucket.
pub const DiskMap = std.AutoHashMapUnmanaged([20]u8, u64);

/// Enumerates one `assets/objects/<xx>` bucket with `FindFirstFileExW`
/// (`FindExInfoBasic` + `FIND_FIRST_EX_LARGE_FETCH`), reading file names and
/// sizes straight out of `WIN32_FIND_DATAW` — no per-file `statFile` and no
/// intermediate heap allocations beyond the map itself.
///
/// Only 40-character hex file names are recorded; `.`/`..`, subdirectories,
/// `.tmp` download leftovers and any other non-conforming name are skipped.
/// Returns `error.FileNotFound` when the bucket itself is absent.
pub fn scanHexBucket(
    allocator: std.mem.Allocator,
    bucket_path: []const u8,
    map: *DiskMap,
) !void {
    // "<path>\*": buckets are short relative paths under the objects root, so
    // a 4 KiB stack buffer covers every realistic layout without touching the
    // heap. The entry data itself lands in a stack `WIN32_FIND_DATAW`.
    var pattern_buf: [2048]w.WCHAR = undefined;
    if (bucket_path.len >= pattern_buf.len - 3) return error.NameTooLong;
    const len = std.unicode.utf8ToUtf16Le(pattern_buf[0 .. pattern_buf.len - 3], bucket_path) catch return error.InvalidUtf8;
    pattern_buf[len] = '\\';
    pattern_buf[len + 1] = '*';
    pattern_buf[len + 2] = 0;
    const pattern: w.LPCWSTR = @ptrCast(pattern_buf[0 .. len + 2 :0].ptr);

    var find_data: WIN32_FIND_DATAW = undefined;
    const handle = FindFirstFileExW(
        pattern,
        find_ex_info_basic,
        &find_data,
        find_ex_search_name_match,
        null,
        FIND_FIRST_EX_LARGE_FETCH,
    );
    if (handle == w.INVALID_HANDLE_VALUE) {
        return mapFindError(w.GetLastError());
    }
    defer _ = FindClose(handle);

    while (true) {
        const size: u64 = (@as(u64, find_data.nFileSizeHigh) << 32) | find_data.nFileSizeLow;
        const name_w = std.mem.sliceTo(&find_data.cFileName, 0);
        if (find_data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0) {
            if (hexNameToHash(u16, name_w)) |hash| {
                try recordEntry(allocator, map, hash, size);
            }
        }

        if (!FindNextFileW(handle, &find_data).toBool()) {
            const code = w.GetLastError();
            switch (code) {
                .NO_MORE_FILES => return,
                else => return mapFindError(code),
            }
        }
    }
}

/// Decodes a 40-character hex file name (any case) into its 20 raw bytes.
/// `T` is the code unit type: `u8` for POSIX/UTF-8 names, `u16` for the
/// UTF-16 names `FindFirstFileExW` reports. Any non-hex character rejects the
/// name, which also excludes `.tmp` download leftovers.
pub fn hexNameToHash(comptime T: type, name: []const T) ?[20]u8 {
    if (name.len != 40) return null;
    var hash: [20]u8 = undefined;
    for (name, 0..) |unit, i| {
        if (unit > 0x7f) return null;
        const nibble = hexNibble(@intCast(unit)) orelse return null;
        if (i % 2 == 0) {
            hash[i / 2] = nibble << 4;
        } else {
            hash[i / 2] |= nibble;
        }
    }
    return hash;
}

/// Records one validated directory entry in the bucket map.
pub fn recordEntry(
    allocator: std.mem.Allocator,
    map: *DiskMap,
    hash: [20]u8,
    size: u64,
) !void {
    try map.put(allocator, hash, size);
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Atomic replacement
// ---------------------------------------------------------------------------

/// Atomically moves `tmp_path` over `dest_path`. On Windows this is
/// `MoveFileExW` with `MOVEFILE_REPLACE_EXISTING` (deliberately *without*
/// `MOVEFILE_WRITE_THROUGH`: a batch of thousands of small asset files must
/// not wait on a disk flush per file).
///
/// A rare `ACCESS_DENIED` is retried once after deleting a stale destination —
/// the same remedy the previous rename-based path used, needed when another
/// process (e.g. an antivirus scanner) briefly holds the destination open.
pub fn moveReplace(tmp_path: []const u8, dest_path: []const u8) !void {
    if (builtin.os.tag != .windows) {
        return io_fs.cwd().rename(tmp_path, dest_path);
    }

    var tmp_buf: [2048]w.WCHAR = undefined;
    var dest_buf: [2048]w.WCHAR = undefined;
    const tmp_w = try utf16Path(&tmp_buf, tmp_path);
    const dest_w = try utf16Path(&dest_buf, dest_path);

    if (MoveFileExW(tmp_w, dest_w, MOVEFILE_REPLACE_EXISTING).toBool()) return;
    switch (w.GetLastError()) {
        .ACCESS_DENIED => {
            io_fs.cwd().deleteFile(dest_path) catch {};
            if (MoveFileExW(tmp_w, dest_w, MOVEFILE_REPLACE_EXISTING).toBool()) return;
            return error.Unexpected;
        },
        else => return error.Unexpected,
    }
}
