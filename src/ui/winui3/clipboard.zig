const std = @import("std");
const c = @import("win32").host.c;
const log = std.log.scoped(.clipboard);

/// Publishes UTF-8 text as CF_UNICODETEXT. Use the owning window on its UI
/// thread. An open failure leaves the clipboard alone; a set failure can leave
/// it empty, and a close failure can occur after the new text was published.
pub fn writeText(hwnd: c.HWND, gpa: std.mem.Allocator, text: []const u8) !void {
    if (hwnd == null) return error.InvalidClipboardWindow;
    const wide = try encodeClipboardText(gpa, text);
    defer gpa.free(wide);
    const payload = std.mem.sliceAsBytes(wide[0 .. wide.len + 1]);

    var memory = c.GlobalAlloc(c.GMEM_MOVEABLE, payload.len);
    if (memory == null) return error.ClipboardAllocationFailed;
    defer if (memory != null and c.GlobalFree(memory) != null) {
        log.err("GlobalFree failed: {d}", .{c.GetLastError()});
    };
    const dest: [*]u8 = @ptrCast(c.GlobalLock(memory) orelse return error.ClipboardLockFailed);
    @memcpy(dest[0..payload.len], payload);
    // Zero also means a successful unlock of the final lock.
    if (c.GlobalUnlock(memory) == 0 and c.GetLastError() != c.NO_ERROR)
        return error.ClipboardUnlockFailed;

    {
        if (c.OpenClipboard(hwnd) == 0) return error.ClipboardOpenFailed;
        errdefer if (c.CloseClipboard() == 0) {
            log.err("CloseClipboard failed: {d}", .{c.GetLastError()});
        };
        if (c.EmptyClipboard() == 0) return error.ClipboardEmptyFailed;
        if (c.SetClipboardData(c.CF_UNICODETEXT, memory) == null) return error.ClipboardSetFailed;
        // SetClipboardData transferred ownership to Windows.
        memory = null;
    }
    if (c.CloseClipboard() == 0) return error.ClipboardCloseFailed;
}

fn encodeClipboardText(gpa: std.mem.Allocator, text: []const u8) ![:0]u16 {
    if (std.mem.findScalar(u8, text, 0) != null) return error.EmbeddedNul;
    const line_breaks = "\r\n";
    var end = std.mem.findAny(u8, text, line_breaks) orelse return std.unicode.utf8ToUtf16LeAllocZ(gpa, text);
    // CF_UNICODETEXT requires CRLF; leave existing CRLF pairs as a single break.
    var normalized = try std.ArrayList(u8).initCapacity(gpa, text.len);
    defer normalized.deinit(gpa);
    var start: usize = 0;
    while (true) {
        try normalized.appendSlice(gpa, text[start..end]);
        try normalized.appendSlice(gpa, line_breaks);
        start = end + 1;
        if (text[end] == '\r' and start < text.len and text[start] == '\n') start += 1;
        end = std.mem.findAnyPos(u8, text, start, line_breaks) orelse break;
    }
    try normalized.appendSlice(gpa, text[start..]);
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, normalized.items);
}

const testing = std.testing;

test "clipboard text encodes Unicode, CRLF and a trailing zero" {
    const gpa = testing.allocator;
    const wide = try encodeClipboardText(gpa, "离线😀\nA\r\nB\rC");
    defer gpa.free(wide);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("离线😀\r\nA\r\nB\r\nC");
    try testing.expectEqualSlices(u16, expected[0 .. expected.len + 1], wide[0 .. wide.len + 1]);
}

test "clipboard encoding rejects malformed UTF-8 and embedded zero" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidUtf8, encodeClipboardText(gpa, "\xff"));
    try testing.expectError(error.EmbeddedNul, encodeClipboardText(gpa, "a\x00b"));
}

test "clipboard writing rejects a missing owner without opening the clipboard" {
    try testing.expectError(error.InvalidClipboardWindow, writeText(null, testing.allocator, "offline"));
}

/// Read a bounded Unicode line. Never split a surrogate pair or partially apply pasted text.
/// Read at most `limit` bytes. The caller owns the UTF-8 result.
pub fn readText(gpa: std.mem.Allocator, limit: usize, mode: enum { line, document }) ![]u8 {
    if (c.OpenClipboard(null) == 0) return error.ClipboardOpenFailed;
    defer if (c.CloseClipboard() == 0) log.warn("CloseClipboard failed: {d}", .{c.GetLastError()});
    const data = c.GetClipboardData(c.CF_UNICODETEXT) orelse return error.NoClipboardText;
    const ptr = c.GlobalLock(data) orelse return error.ClipboardLockFailed;
    defer _ = c.GlobalUnlock(data);
    const wide: [*]const u16 = @ptrCast(@alignCast(ptr));
    const cap = @min(c.GlobalSize(data) / 2, limit + 1);
    const end = std.mem.findAny(u16, wide[0..cap], if (mode == .line) &.{ 0, '\r', '\n' } else &.{0}) orelse return error.TextTooLong;
    const text = try std.unicode.utf16LeToUtf8Alloc(gpa, wide[0..end]);
    errdefer gpa.free(text);
    if (text.len > limit) return error.TextTooLong;
    return text;
}

pub fn pasteInto(gpa: std.mem.Allocator, field: *@import("fluent").text_field.TextField) !void {
    const text = try readText(gpa, field.buf.len - field.len, .line);
    defer gpa.free(text);
    field.insertSlice(text);
}
