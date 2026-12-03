//! Memory-bounded, read-only NTFS MFT search for java.exe/javaw.exe.
//!
//! This deliberately opens only mounted drive-letter volumes, never elevates,
//! and never creates or changes a USN journal. Access and volume failures are
//! returned per volume; only allocator exhaustion is an API error.

const std = @import("std");
const c = @import("win32.zig").c;

const DWORD = c.DWORD;
const BOOL = c.BOOL;
const HANDLE = ?*anyopaque;

const MAX_CANDIDATES = 32;
const MAX_DRIVE_LETTERS = 26;
const ENUM_BUFFER_BYTES = 64 * 1024;
const MAX_FILE_RECORD_BYTES = 64 * 1024;
const FILE_RECORD_OUTPUT_HEADER_BYTES = 12;
const MAX_COMPONENT_UNITS = 255;
const MAX_PARENT_DEPTH = 64;
/// Includes room for a trailing NUL; returned paths contain at most 259 UTF-16 units.
const MAX_PATH_UNITS = 260;
const MAX_PATH_UTF8_BYTES = MAX_PATH_UNITS * 3;

const FILE_DEVICE_FILE_SYSTEM: u32 = 0x00000009;
const METHOD_NEITHER: u32 = 3;
const FILE_ANY_ACCESS: u32 = 0;
const FSCTL_ENUM_USN_DATA: DWORD = ctlCode(44);
const FSCTL_GET_NTFS_FILE_RECORD: DWORD = ctlCode(26);
const FSCTL_GET_NTFS_VOLUME_DATA: DWORD = ctlCode(25);

const GENERIC_READ: DWORD = 0x80000000;
const FILE_SHARE_READ: DWORD = 0x00000001;
const FILE_SHARE_WRITE: DWORD = 0x00000002;
const OPEN_EXISTING: DWORD = 3;

const ERROR_INVALID_FUNCTION: DWORD = 1;
const ERROR_ACCESS_DENIED: DWORD = 5;
const ERROR_HANDLE_EOF: DWORD = 38;
const ERROR_NOT_SUPPORTED: DWORD = 50;
const ERROR_INVALID_PARAMETER: DWORD = 87;
const ERROR_MORE_DATA: DWORD = 234;
const ERROR_PRIVILEGE_NOT_HELD: DWORD = 1314;
const ERROR_JOURNAL_NOT_ACTIVE: DWORD = 1179;
const ERROR_NO_MORE_FILES: DWORD = 18;

const USN_RECORD_V2_MAJOR: u16 = 2;
const USN_RECORD_V2_MINOR: u16 = 0;
const USN_RECORD_V2_HEADER_BYTES: usize = 60;
const FILE_NAME_ATTRIBUTE: u32 = 0x00000030;
const ATTRIBUTE_END: u32 = 0xFFFFFFFF;
const FILE_RECORD_IN_USE: u16 = 0x0001;
const FILE_RECORD_HEADER_BYTES: usize = 48;
const FILE_NAME_VALUE_HEADER_BYTES: usize = 66;
const FRN_RECORD_MASK: u64 = 0x0000FFFFFFFFFFFF;

extern "kernel32" fn CreateFileW(
    file_name: [*:0]const u16,
    desired_access: DWORD,
    share_mode: DWORD,
    security_attributes: ?*anyopaque,
    creation_disposition: DWORD,
    flags_and_attributes: DWORD,
    template_file: HANDLE,
) callconv(.winapi) HANDLE;

extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn GetLogicalDrives() callconv(.winapi) DWORD;

extern "kernel32" fn GetVolumeInformationW(
    root_path_name: [*:0]const u16,
    volume_name_buffer: ?[*]u16,
    volume_name_size: DWORD,
    volume_serial_number: ?*DWORD,
    maximum_component_length: ?*DWORD,
    file_system_flags: ?*DWORD,
    file_system_name_buffer: ?[*]u16,
    file_system_name_size: DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn DeviceIoControl(
    device: HANDLE,
    control_code: DWORD,
    input_buffer: ?*const anyopaque,
    input_buffer_size: DWORD,
    output_buffer: ?*anyopaque,
    output_buffer_size: DWORD,
    bytes_returned: *DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) BOOL;

pub const VolumeStatus = enum {
    /// A logical drive letter not reached after the global candidate cap.
    not_scanned,
    complete,
    partial,
    cancelled,
    access_denied,
    unsupported_volume,
    journal_unavailable,
    unavailable,
    io_error,
    malformed_data,
    unsupported_record_version,
    candidate_limit_reached,
};

pub const Candidate = struct {
    /// Owned UTF-8 path without a trailing NUL; release with deinitResult.
    path: []u8,
    volume_letter: u8,
    file_reference_number: u64,
};

pub const VolumeOutcome = struct {
    drive_letter: u8,
    status: VolumeStatus = .not_scanned,
    /// The Win32 error for an OS operation, or zero when not applicable.
    win32_error: DWORD = 0,
    /// Set when enumeration stopped on an unsupported USN_RECORD version.
    unsupported_version: u32 = 0,
    /// Matching executable records for which a safe path could not be resolved.
    unresolved_candidates: u32 = 0,
};

pub const ScanResult = struct {
    /// Only candidates in `candidates[0..candidate_count]` are initialized.
    candidates: [MAX_CANDIDATES]Candidate = undefined,
    candidate_count: usize = 0,
    /// Only volumes in `volumes[0..volume_count]` are initialized.
    volumes: [MAX_DRIVE_LETTERS]VolumeOutcome = undefined,
    volume_count: usize = 0,
    /// True if an additional unique candidate existed beyond the hard cap.
    candidate_limit_reached: bool = false,
    /// True when a caller requested cancellation between synchronous I/O calls.
    cancelled: bool = false,
    /// Nonzero if GetLogicalDrives itself failed.
    drive_query_error: DWORD = 0,
};

const MftEnumDataV0 = extern struct {
    starting_file_reference_number: u64,
    low_usn: i64,
    high_usn: i64,
};

const FileRecordInput = extern struct {
    file_reference_number: u64,
};

const FileName = struct {
    units: [MAX_COMPONENT_UNITS]u16 = undefined,
    len: u16 = 0,
};

const ParentInfo = struct {
    parent_reference_number: u64,
    name: FileName,
};

const UsnCandidate = struct {
    file_reference_number: u64,
    parent_reference_number: u64,
    name: FileName,
};

const UsnParse = union(enum) {
    not_match,
    match: UsnCandidate,
    malformed,
    unsupported_version: u32,
};

const ParentQuery = union(enum) {
    resolved: ParentInfo,
    unresolved,
    win32_error: DWORD,
};

const PathResolution = union(enum) {
    resolved: usize,
    unresolved,
    win32_error: DWORD,
};

/// Scans each mounted drive-letter volume for exact java.exe/javaw.exe entries.
///
/// The result owns each returned UTF-8 candidate path. `deinitResult` must be
/// called with the same allocator. Per-volume access, unsupported-volume, and
/// I/O conditions are reported in `result.volumes`; only allocation failure
/// is returned as an error. Enumeration and path resolution use fixed buffers.
/// `scan` is the convenience entry point for callers that do not need cancellation.
pub fn scan(allocator: std.mem.Allocator) std.mem.Allocator.Error!ScanResult {
    var never_cancel: std.atomic.Value(bool) = .init(false);
    return scanWithCancel(allocator, &never_cancel);
}

/// Scans all visible drive-letter volumes until completion, the candidate cap,
/// an error, or a caller-requested cancellation between synchronous I/O calls.
pub fn scanWithCancel(
    allocator: std.mem.Allocator,
    cancel_requested: *const std.atomic.Value(bool),
) std.mem.Allocator.Error!ScanResult {
    var result: ScanResult = .{};
    errdefer deinitResult(allocator, &result);

    if (cancel_requested.load(.acquire)) {
        result.cancelled = true;
        return result;
    }

    const drive_mask = GetLogicalDrives();
    if (drive_mask == 0) {
        result.drive_query_error = GetLastError();
        result.cancelled = cancel_requested.load(.acquire);
        return result;
    }

    for (0..MAX_DRIVE_LETTERS) |drive_index| {
        const bit = @as(DWORD, 1) << @intCast(drive_index);
        if (drive_mask & bit == 0) continue;
        result.volumes[result.volume_count] = .{
            .drive_letter = @intCast(@as(usize, 'A') + drive_index),
        };
        result.volume_count += 1;
    }

    for (result.volumes[0..result.volume_count]) |*outcome| {
        if (cancel_requested.load(.acquire)) {
            result.cancelled = true;
            break;
        }
        if (result.candidate_limit_reached) break;
        try scanVolume(allocator, outcome.drive_letter, outcome, &result, cancel_requested);
        if (cancel_requested.load(.acquire)) {
            outcome.status = .cancelled;
            result.cancelled = true;
            break;
        }
    }

    return result;
}

/// Releases paths returned by scan. The result is reset to an empty value.
pub fn deinitResult(allocator: std.mem.Allocator, result: *ScanResult) void {
    for (result.candidates[0..result.candidate_count]) |candidate| {
        allocator.free(candidate.path);
    }
    result.* = .{};
}

fn scanVolume(
    allocator: std.mem.Allocator,
    drive_letter: u8,
    outcome: *VolumeOutcome,
    result: *ScanResult,
    cancel_requested: *const std.atomic.Value(bool),
) std.mem.Allocator.Error!void {
    if (cancel_requested.load(.acquire)) {
        outcome.status = .cancelled;
        return;
    }
    const root: [3:0]u16 = .{ drive_letter, ':', '\\' };
    var file_system_name: [16]u16 = undefined;
    const volume_info_ok = GetVolumeInformationW(
        &root,
        null,
        0,
        null,
        null,
        null,
        file_system_name[0..].ptr,
        @intCast(file_system_name.len),
    );
    if (volume_info_ok == 0) {
        const win32_error = GetLastError();
        outcome.win32_error = win32_error;
        outcome.status = statusForError(win32_error);
        return;
    }
    if (!isNtfsName(&file_system_name)) {
        outcome.status = .unsupported_volume;
        return;
    }

    const device_path: [6:0]u16 = .{ '\\', '\\', '.', '\\', drive_letter, ':' };
    const opened = CreateFileW(
        &device_path,
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        null,
        OPEN_EXISTING,
        0,
        null,
    );
    if (opened == null or @intFromPtr(opened.?) == std.math.maxInt(usize)) {
        const win32_error = GetLastError();
        outcome.win32_error = win32_error;
        outcome.status = statusForError(win32_error);
        return;
    }
    const handle = opened.?;
    defer _ = CloseHandle(handle);

    var volume_data: [128]u8 = undefined;
    var volume_data_bytes: DWORD = 0;
    const volume_data_ok = DeviceIoControl(
        handle,
        FSCTL_GET_NTFS_VOLUME_DATA,
        null,
        0,
        @ptrCast(&volume_data),
        @intCast(volume_data.len),
        &volume_data_bytes,
        null,
    );
    if (volume_data_ok == 0) {
        const win32_error = GetLastError();
        outcome.win32_error = win32_error;
        outcome.status = statusForError(win32_error);
        return;
    }
    if (volume_data_bytes < 52) {
        outcome.status = .malformed_data;
        return;
    }

    const bytes_per_sector = readU32(&volume_data, 40);
    const bytes_per_record = readU32(&volume_data, 48);
    if (bytes_per_sector < 512 or
        (bytes_per_sector & (bytes_per_sector - 1)) != 0 or
        bytes_per_sector > bytes_per_record or
        bytes_per_record < FILE_RECORD_HEADER_BYTES or
        bytes_per_record > MAX_FILE_RECORD_BYTES or
        bytes_per_record % bytes_per_sector != 0)
    {
        outcome.status = .malformed_data;
        return;
    }

    try enumerateVolume(
        allocator,
        handle,
        drive_letter,
        bytes_per_sector,
        bytes_per_record,
        outcome,
        result,
        cancel_requested,
    );
}

fn enumerateVolume(
    allocator: std.mem.Allocator,
    handle: HANDLE,
    drive_letter: u8,
    bytes_per_sector: u32,
    bytes_per_record: u32,
    outcome: *VolumeOutcome,
    result: *ScanResult,
    cancel_requested: *const std.atomic.Value(bool),
) std.mem.Allocator.Error!void {
    var input = MftEnumDataV0{
        .starting_file_reference_number = 0,
        .low_usn = 0,
        .high_usn = std.math.maxInt(i64),
    };
    var batch: [ENUM_BUFFER_BYTES]u8 = undefined;

    while (true) {
        if (cancel_requested.load(.acquire)) {
            outcome.status = .cancelled;
            return;
        }
        var bytes_returned: DWORD = 0;
        const call_ok = DeviceIoControl(
            handle,
            FSCTL_ENUM_USN_DATA,
            @ptrCast(&input),
            @intCast(@sizeOf(MftEnumDataV0)),
            @ptrCast(&batch),
            @intCast(batch.len),
            &bytes_returned,
            null,
        );
        if (call_ok == 0) {
            const win32_error = GetLastError();
            if (win32_error == ERROR_HANDLE_EOF or win32_error == ERROR_NO_MORE_FILES) {
                outcome.status = completeStatus(outcome);
                return;
            }
            outcome.win32_error = win32_error;
            outcome.status = statusForError(win32_error);
            return;
        }
        if (bytes_returned < @sizeOf(u64) or bytes_returned > batch.len) {
            outcome.status = .malformed_data;
            return;
        }
        if (bytes_returned == @sizeOf(u64)) {
            outcome.status = completeStatus(outcome);
            return;
        }

        const next_start = readU64(&batch, 0);
        var offset: usize = @sizeOf(u64);
        while (offset < bytes_returned) {
            if (cancel_requested.load(.acquire)) {
                outcome.status = .cancelled;
                return;
            }
            const remaining = @as(usize, bytes_returned) - offset;
            if (remaining < 8) {
                outcome.status = .malformed_data;
                return;
            }
            const record_length = readU32(&batch, offset);
            if (record_length < USN_RECORD_V2_HEADER_BYTES or
                record_length % 8 != 0 or
                record_length > remaining)
            {
                outcome.status = .malformed_data;
                return;
            }

            const record_end = offset + @as(usize, record_length);
            const parsed = parseUsnRecord(batch[offset..record_end]);
            switch (parsed) {
                .not_match => {},
                .malformed => {
                    outcome.status = .malformed_data;
                    return;
                },
                .unsupported_version => |version| {
                    outcome.unsupported_version = version;
                    outcome.status = .unsupported_record_version;
                    return;
                },
                .match => |candidate| {
                    var path_utf16: [MAX_PATH_UNITS]u16 = undefined;
                    const resolution = resolveCandidatePath(
                        handle,
                        drive_letter,
                        candidate.parent_reference_number,
                        candidate.name.units[0..candidate.name.len],
                        bytes_per_sector,
                        bytes_per_record,
                        &path_utf16,
                    );
                    switch (resolution) {
                        .unresolved => incrementSaturating(&outcome.unresolved_candidates),
                        .win32_error => |win32_error| {
                            if (win32_error == ERROR_ACCESS_DENIED or win32_error == ERROR_PRIVILEGE_NOT_HELD) {
                                outcome.win32_error = win32_error;
                                outcome.status = .access_denied;
                                return;
                            }
                            if (isUnsupportedError(win32_error)) {
                                outcome.win32_error = win32_error;
                                outcome.status = statusForError(win32_error);
                                return;
                            }
                            incrementSaturating(&outcome.unresolved_candidates);
                        },
                        .resolved => |path_len| {
                            var path_utf8: [MAX_PATH_UTF8_BYTES]u8 = undefined;
                            const path_utf8_len = std.unicode.utf16LeToUtf8(
                                &path_utf8,
                                path_utf16[0..path_len],
                            ) catch {
                                incrementSaturating(&outcome.unresolved_candidates);
                                offset = record_end;
                                continue;
                            };
                            const utf8_path = path_utf8[0..path_utf8_len];
                            var duplicate = false;
                            for (result.candidates[0..result.candidate_count]) |existing| {
                                if (std.mem.eql(u8, existing.path, utf8_path)) {
                                    duplicate = true;
                                    break;
                                }
                            }
                            if (!duplicate) {
                                if (result.candidate_count == MAX_CANDIDATES) {
                                    result.candidate_limit_reached = true;
                                    outcome.status = .candidate_limit_reached;
                                    return;
                                }
                                const owned_path = try allocator.dupe(u8, utf8_path);
                                result.candidates[result.candidate_count] = .{
                                    .path = owned_path,
                                    .volume_letter = drive_letter,
                                    .file_reference_number = candidate.file_reference_number,
                                };
                                result.candidate_count += 1;
                            }
                        },
                    }
                },
            }
            offset = record_end;
        }

        const previous_record_number = input.starting_file_reference_number & FRN_RECORD_MASK;
        const next_record_number = next_start & FRN_RECORD_MASK;
        if (next_record_number <= previous_record_number) {
            outcome.status = .malformed_data;
            return;
        }
        input.starting_file_reference_number = next_start;
    }
}

fn parseUsnRecord(record: []const u8) UsnParse {
    if (record.len < USN_RECORD_V2_HEADER_BYTES) return .malformed;
    const declared_length = readU32(record, 0);
    if (declared_length != record.len or declared_length % 8 != 0) return .malformed;

    const major = readU16(record, 4);
    const minor = readU16(record, 6);
    if (major != USN_RECORD_V2_MAJOR or minor != USN_RECORD_V2_MINOR) {
        return .{ .unsupported_version = (@as(u32, major) << 16) | minor };
    }

    const name_length = readU16(record, 56);
    const name_offset = readU16(record, 58);
    if (name_length == 0 or name_length % 2 != 0 or
        name_offset < USN_RECORD_V2_HEADER_BYTES or
        name_offset > record.len or
        name_length > record.len - name_offset)
    {
        return .malformed;
    }

    const name_units = @as(usize, name_length) / 2;
    if (name_units > MAX_COMPONENT_UNITS) return .malformed;
    var name: FileName = .{};
    for (0..name_units) |index| {
        name.units[index] = readU16(record, @as(usize, name_offset) + index * 2);
    }
    name.len = @intCast(name_units);
    if (!isJavaExecutableName(name.units[0..name_units])) return .not_match;

    return .{ .match = .{
        .file_reference_number = readU64(record, 8),
        .parent_reference_number = readU64(record, 16),
        .name = name,
    } };
}

fn resolveCandidatePath(
    handle: HANDLE,
    drive_letter: u8,
    parent_reference_number: u64,
    executable_name: []const u16,
    bytes_per_sector: u32,
    bytes_per_record: u32,
    path: *[MAX_PATH_UNITS]u16,
) PathResolution {
    if (!isValidPathComponent(executable_name)) return .unresolved;

    var components: [MAX_PARENT_DEPTH]FileName = undefined;
    var visited: [MAX_PARENT_DEPTH]u64 = undefined;
    var component_count: usize = 0;
    var current_reference = parent_reference_number;
    var record_buffer: [MAX_FILE_RECORD_BYTES + FILE_RECORD_OUTPUT_HEADER_BYTES]u8 = undefined;
    var reached_root = false;

    for (0..MAX_PARENT_DEPTH) |depth| {
        if (current_reference == 0) return .unresolved;
        for (visited[0..depth]) |previous| {
            if (previous == current_reference) return .unresolved;
        }
        visited[depth] = current_reference;

        const parent_query = queryParentInfo(
            handle,
            current_reference,
            bytes_per_sector,
            bytes_per_record,
            &record_buffer,
        );
        const parent = switch (parent_query) {
            .unresolved => return .unresolved,
            .win32_error => |win32_error| return .{ .win32_error = win32_error },
            .resolved => |info| info,
        };

        if (parent.parent_reference_number == current_reference) {
            reached_root = true;
            break;
        }
        if (component_count == components.len) return .unresolved;
        components[component_count] = parent.name;
        component_count += 1;
        current_reference = parent.parent_reference_number;
    }
    if (!reached_root) return .unresolved;

    var path_len: usize = 0;
    path[path_len] = drive_letter;
    path[path_len + 1] = ':';
    path[path_len + 2] = '\\';
    path_len += 3;

    var component_index = component_count;
    while (component_index > 0) {
        component_index -= 1;
        if (path_len == 0 or path[path_len - 1] != '\\') {
            if (!appendPathUnit(path, &path_len, '\\')) return .unresolved;
        }
        const component = components[component_index];
        if (!appendPathUnits(path, &path_len, component.units[0..component.len])) return .unresolved;
    }
    if (path[path_len - 1] != '\\' and !appendPathUnit(path, &path_len, '\\')) return .unresolved;
    if (!appendPathUnits(path, &path_len, executable_name)) return .unresolved;
    path[path_len] = 0;

    // The returned slice is copied synchronously by the caller before this stack buffer expires.
    return .{ .resolved = path_len };
}

fn queryParentInfo(
    handle: HANDLE,
    expected_reference: u64,
    bytes_per_sector: u32,
    bytes_per_record: u32,
    output: *[MAX_FILE_RECORD_BYTES + FILE_RECORD_OUTPUT_HEADER_BYTES]u8,
) ParentQuery {
    var input = FileRecordInput{ .file_reference_number = expected_reference };
    var bytes_returned: DWORD = 0;
    const output_size = FILE_RECORD_OUTPUT_HEADER_BYTES + @as(usize, bytes_per_record);
    if (output_size > output.len) return .unresolved;

    const call_ok = DeviceIoControl(
        handle,
        FSCTL_GET_NTFS_FILE_RECORD,
        @ptrCast(&input),
        @intCast(@sizeOf(FileRecordInput)),
        @ptrCast(output),
        @intCast(output_size),
        &bytes_returned,
        null,
    );
    if (call_ok == 0) return .{ .win32_error = GetLastError() };
    if (bytes_returned < FILE_RECORD_OUTPUT_HEADER_BYTES) return .unresolved;

    const returned_reference = readU64(output, 0);
    const record_length = readU32(output, 8);
    if (returned_reference != expected_reference or
        record_length != bytes_per_record or
        record_length > output_size - FILE_RECORD_OUTPUT_HEADER_BYTES or
        bytes_returned < FILE_RECORD_OUTPUT_HEADER_BYTES + record_length)
    {
        return .unresolved;
    }

    const record = output[FILE_RECORD_OUTPUT_HEADER_BYTES .. FILE_RECORD_OUTPUT_HEADER_BYTES + record_length];
    const parent_info = parseFileRecord(record, expected_reference, bytes_per_sector) orelse return .unresolved;
    return .{ .resolved = parent_info };
}

fn parseFileRecord(record: []u8, expected_reference: u64, bytes_per_sector: u32) ?ParentInfo {
    if (record.len < FILE_RECORD_HEADER_BYTES or bytes_per_sector < 2) return null;
    if (record[0] != 'F' or record[1] != 'I' or record[2] != 'L' or record[3] != 'E') return null;

    const sequence_number = readU16(record, 16);
    if (sequence_number != @as(u16, @truncate(expected_reference >> 48))) return null;
    const flags = readU16(record, 22);
    if (flags & FILE_RECORD_IN_USE == 0) return null;
    if (record.len % bytes_per_sector != 0) return null;

    const usa_offset = @as(usize, readU16(record, 4));
    const usa_count = @as(usize, readU16(record, 6));
    const expected_usa_count = record.len / bytes_per_sector + 1;
    if (usa_count != expected_usa_count or
        usa_offset < FILE_RECORD_HEADER_BYTES or
        usa_offset > record.len or
        usa_count > (record.len - usa_offset) / 2)
    {
        return null;
    }

    const update_sequence = readU16(record, usa_offset);
    for (1..usa_count) |sector_index| {
        const trailer_offset = sector_index * @as(usize, bytes_per_sector) - 2;
        if (trailer_offset > record.len - 2 or readU16(record, trailer_offset) != update_sequence) return null;
        writeU16(record, trailer_offset, readU16(record, usa_offset + sector_index * 2));
    }

    const attribute_offset = @as(usize, readU16(record, 20));
    const bytes_in_use = @as(usize, readU32(record, 24));
    const bytes_allocated = @as(usize, readU32(record, 28));
    if (bytes_in_use < FILE_RECORD_HEADER_BYTES or
        bytes_in_use > record.len or
        bytes_allocated > record.len or
        bytes_in_use > bytes_allocated or
        attribute_offset < FILE_RECORD_HEADER_BYTES or
        attribute_offset > bytes_in_use)
    {
        return null;
    }

    var offset = attribute_offset;
    var fallback: ?ParentInfo = null;
    while (offset < bytes_in_use) {
        if (bytes_in_use - offset < 4) return null;
        const attribute_type = readU32(record, offset);
        if (attribute_type == ATTRIBUTE_END) return fallback;
        if (bytes_in_use - offset < 16) return null;

        const attribute_length = @as(usize, readU32(record, offset + 4));
        const non_resident = record[offset + 8];
        const attribute_name_length = record[offset + 9];
        const attribute_name_offset = @as(usize, readU16(record, offset + 10));
        if (non_resident > 1 or
            attribute_length < 16 or
            attribute_length % 8 != 0 or
            attribute_length > bytes_in_use - offset)
        {
            return null;
        }
        const attribute_header_length: usize = if (non_resident == 0) 24 else 64;
        if (attribute_length < attribute_header_length) return null;
        if (attribute_name_length > 0) {
            const attribute_name_bytes = @as(usize, attribute_name_length) * 2;
            if (attribute_name_offset < attribute_header_length or
                attribute_name_offset > attribute_length or
                attribute_name_bytes > attribute_length - attribute_name_offset)
            {
                return null;
            }
        }

        if (attribute_type == FILE_NAME_ATTRIBUTE and non_resident == 0 and attribute_name_length == 0) {
            const value_length = @as(usize, readU32(record, offset + 16));
            const value_offset = @as(usize, readU16(record, offset + 20));
            if (value_offset < 24 or
                value_offset > attribute_length or
                value_length > attribute_length - value_offset)
            {
                return null;
            }
            if (value_length >= FILE_NAME_VALUE_HEADER_BYTES) {
                const value_start = offset + value_offset;
                const name_units = @as(usize, record[value_start + 64]);
                const namespace = record[value_start + 65];
                const name_bytes = name_units * 2;
                if (name_units > 0 and
                    name_units <= MAX_COMPONENT_UNITS and
                    name_bytes <= value_length - FILE_NAME_VALUE_HEADER_BYTES and
                    namespace <= 3)
                {
                    var name: FileName = .{};
                    for (0..name_units) |index| {
                        name.units[index] = readU16(record, value_start + FILE_NAME_VALUE_HEADER_BYTES + index * 2);
                    }
                    name.len = @intCast(name_units);
                    const parent_reference_number = readU64(record, value_start);
                    if (isValidPathComponent(name.units[0..name_units])) {
                        const parsed = ParentInfo{
                            .parent_reference_number = parent_reference_number,
                            .name = name,
                        };
                        if (fallback == null) fallback = parsed;
                        if (namespace == 1 or namespace == 3) return parsed;
                    }
                }
            }
        }
        offset += attribute_length;
    }
    return fallback;
}

fn isNtfsName(file_system_name: []const u16) bool {
    return file_system_name.len >= 4 and
        asciiLower(file_system_name[0]) == 'n' and
        asciiLower(file_system_name[1]) == 't' and
        asciiLower(file_system_name[2]) == 'f' and
        asciiLower(file_system_name[3]) == 's';
}

fn isJavaExecutableName(name: []const u16) bool {
    return equalsAsciiIgnoreCase(name, "java.exe") or equalsAsciiIgnoreCase(name, "javaw.exe");
}

fn equalsAsciiIgnoreCase(name: []const u16, expected: []const u8) bool {
    if (name.len != expected.len) return false;
    for (name, expected) |unit, byte| {
        if (asciiLower(unit) != byte) return false;
    }
    return true;
}

fn asciiLower(unit: u16) u16 {
    return if (unit >= 'A' and unit <= 'Z') unit + ('a' - 'A') else unit;
}

fn isValidPathComponent(component: []const u16) bool {
    if (component.len == 0 or component.len > MAX_COMPONENT_UNITS) return false;
    if (!isValidUtf16(component)) return false;
    if (component[0] == '.' and (component.len == 1 or (component.len == 2 and component[1] == '.'))) return false;
    if (component[component.len - 1] == '.' or component[component.len - 1] == ' ') return false;

    for (component) |unit| {
        if (unit == 0 or unit < 0x20 or unit == '\\' or unit == '/' or unit == ':' or
            unit == '"' or unit == '<' or unit == '>' or unit == '|' or unit == '?' or unit == '*')
        {
            return false;
        }
    }
    return true;
}

fn isValidUtf16(units: []const u16) bool {
    var index: usize = 0;
    while (index < units.len) : (index += 1) {
        if (std.unicode.utf16IsHighSurrogate(units[index])) {
            if (index + 1 >= units.len or !std.unicode.utf16IsLowSurrogate(units[index + 1])) return false;
            index += 1;
        } else if (std.unicode.utf16IsLowSurrogate(units[index])) {
            return false;
        }
    }
    return true;
}

fn appendPathUnit(path: *[MAX_PATH_UNITS]u16, path_len: *usize, unit: u16) bool {
    if (path_len.* >= MAX_PATH_UNITS - 1) return false;
    path[path_len.*] = unit;
    path_len.* += 1;
    return true;
}

fn appendPathUnits(path: *[MAX_PATH_UNITS]u16, path_len: *usize, units: []const u16) bool {
    if (path_len.* >= MAX_PATH_UNITS or units.len > (MAX_PATH_UNITS - 1) - path_len.*) return false;
    @memcpy(path[path_len.*..][0..units.len], units);
    path_len.* += units.len;
    return true;
}

fn completeStatus(outcome: *const VolumeOutcome) VolumeStatus {
    return if (outcome.unresolved_candidates == 0) .complete else .partial;
}

fn incrementSaturating(value: *u32) void {
    if (value.* < std.math.maxInt(u32)) value.* += 1;
}

fn statusForError(win32_error: DWORD) VolumeStatus {
    if (win32_error == ERROR_ACCESS_DENIED or win32_error == ERROR_PRIVILEGE_NOT_HELD) return .access_denied;
    if (win32_error == ERROR_JOURNAL_NOT_ACTIVE) return .journal_unavailable;
    if (isUnsupportedError(win32_error)) return .unsupported_volume;
    if (win32_error == 2 or win32_error == 3 or win32_error == 15 or win32_error == 21) return .unavailable;
    return .io_error;
}

fn isUnsupportedError(win32_error: DWORD) bool {
    return win32_error == ERROR_INVALID_FUNCTION or
        win32_error == ERROR_NOT_SUPPORTED or
        win32_error == ERROR_INVALID_PARAMETER or
        win32_error == ERROR_MORE_DATA;
}

fn ctlCode(function: u32) DWORD {
    return (FILE_DEVICE_FILE_SYSTEM << 16) | (FILE_ANY_ACCESS << 14) | (function << 2) | METHOD_NEITHER;
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return @as(u32, bytes[offset]) |
        (@as(u32, bytes[offset + 1]) << 8) |
        (@as(u32, bytes[offset + 2]) << 16) |
        (@as(u32, bytes[offset + 3]) << 24);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    var value: u64 = 0;
    for (0..8) |index| value |= @as(u64, bytes[offset + index]) << @intCast(index * 8);
    return value;
}

fn writeU16(bytes: []u8, offset: usize, value: u16) void {
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
    bytes[offset + 2] = @truncate(value >> 16);
    bytes[offset + 3] = @truncate(value >> 24);
}

fn writeU64(bytes: []u8, offset: usize, value: u64) void {
    for (0..8) |index| bytes[offset + index] = @truncate(value >> @intCast(index * 8));
}

test {
    std.testing.refAllDecls(@This());
}

test "cancelled MFT scan stops before enumerating drives" {
    var cancel_requested: std.atomic.Value(bool) = .init(true);
    var result = try scanWithCancel(std.testing.allocator, &cancel_requested);
    defer deinitResult(std.testing.allocator, &result);
    try std.testing.expect(result.cancelled);
    try std.testing.expectEqual(@as(usize, 0), result.volume_count);
    try std.testing.expectEqual(@as(usize, 0), result.candidate_count);
}

test "USN V2 parser filters executable names and validates bounds" {
    var record: [80]u8 = @splat(0);
    writeU32(&record, 0, record.len);
    writeU16(&record, 4, USN_RECORD_V2_MAJOR);
    writeU16(&record, 6, USN_RECORD_V2_MINOR);
    writeU64(&record, 8, 0x0001000000000042);
    writeU64(&record, 16, 0x0002000000000005);
    writeU16(&record, 56, 16);
    writeU16(&record, 58, USN_RECORD_V2_HEADER_BYTES);
    for ("java.exe", 0..) |byte, index| writeU16(&record, USN_RECORD_V2_HEADER_BYTES + index * 2, byte);

    const parsed = parseUsnRecord(&record);
    try std.testing.expect(parsed == .match);
    try std.testing.expectEqual(@as(u64, 0x0001000000000042), parsed.match.file_reference_number);
    try std.testing.expectEqual(@as(u64, 0x0002000000000005), parsed.match.parent_reference_number);
    try std.testing.expectEqual(@as(u16, 8), parsed.match.name.len);

    writeU16(&record, 56, 15);
    try std.testing.expect(parseUsnRecord(&record) == .malformed);
}

test "USN V2 parser reports unsupported record versions" {
    var record: [64]u8 = @splat(0);
    writeU32(&record, 0, record.len);
    writeU16(&record, 4, 3);
    writeU16(&record, 6, 0);
    try std.testing.expect(parseUsnRecord(&record) == .unsupported_version);
}

test "FILE record parser validates USA and extracts a resident FILE_NAME" {
    var record: [1024]u8 = @splat(0);
    record[0] = 'F';
    record[1] = 'I';
    record[2] = 'L';
    record[3] = 'E';
    writeU16(&record, 4, 48);
    writeU16(&record, 6, 3);
    writeU16(&record, 16, 1);
    writeU16(&record, 20, 56);
    writeU16(&record, 22, FILE_RECORD_IN_USE);
    writeU32(&record, 24, 180);
    writeU32(&record, 28, record.len);
    writeU16(&record, 48, 0xA55A);
    writeU16(&record, 50, 0x1111);
    writeU16(&record, 52, 0x2222);
    writeU16(&record, 510, 0xA55A);
    writeU16(&record, 1022, 0xA55A);

    const attribute_offset: usize = 56;
    writeU32(&record, attribute_offset, FILE_NAME_ATTRIBUTE);
    writeU32(&record, attribute_offset + 4, 120);
    record[attribute_offset + 8] = 0;
    record[attribute_offset + 9] = 0;
    writeU32(&record, attribute_offset + 16, 92);
    writeU16(&record, attribute_offset + 20, 24);
    const value_offset = attribute_offset + 24;
    writeU64(&record, value_offset, 0x0001000000000005);
    writeU32(&record, value_offset + 60, 0x10);
    record[value_offset + 64] = 13;
    record[value_offset + 65] = 1;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Program Files");
    for (name, 0..) |unit, index| writeU16(&record, value_offset + 66 + index * 2, unit);
    writeU32(&record, attribute_offset + 120, ATTRIBUTE_END);

    const parent = parseFileRecord(&record, 0x0001000000000006, 512) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 0x0001000000000005), parent.parent_reference_number);
    try std.testing.expectEqualSlices(u16, name, parent.name.units[0..parent.name.len]);
    try std.testing.expectEqual(@as(u16, 0x1111), readU16(&record, 510));
    try std.testing.expectEqual(@as(u16, 0x2222), readU16(&record, 1022));

    try std.testing.expect(parseFileRecord(&record, 0x0002000000000006, 512) == null);
}

test "path component validation rejects unsafe names" {
    const valid = std.unicode.utf8ToUtf16LeStringLiteral("Program Files");
    try std.testing.expect(isValidPathComponent(valid));
    try std.testing.expect(!isValidPathComponent(std.unicode.utf8ToUtf16LeStringLiteral("..")));
    try std.testing.expect(!isValidPathComponent(std.unicode.utf8ToUtf16LeStringLiteral("bad\\name")));
}
