//! Single-line text editing buffer.
//!
//! The buffer is byte-oriented because that is what the Win32 side hands us,
//! but every mutation goes through UTF-8 boundaries: a CJK character or an
//! emoji is inserted, deleted and stepped over as one unit. Without this the
//! caret can land in the middle of a multi-byte sequence, which renders as a
//! replacement glyph and corrupts the value that eventually reaches the config
//! file or a command line.

const std = @import("std");

pub const TextField = struct {
    /// 256 bytes is enough for a user name, a version id, a directory or a
    /// short JVM argument list fragment; longer values are clamped.
    pub const capacity = 256;

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    caret: usize = 0,

    pub fn init(text: []const u8) TextField {
        var field = TextField{};
        field.set(text);
        return field;
    }

    pub fn slice(self: *const TextField) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *TextField, text: []const u8) void {
        var n = @min(text.len, self.buf.len);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.buf[0..n], text[0..n]);
        self.len = n;
        self.caret = n;
    }

    pub fn insert(self: *TextField, ch: u8) void {
        self.insertSlice(&[_]u8{ch});
    }

    /// Inserts a whole code point. The clamp keeps the buffer valid: a partial
    /// code point at the end would be unrepresentable, so nothing is inserted
    /// when it does not fit.
    pub fn insertSlice(self: *TextField, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.len + bytes.len > self.buf.len) return;
        std.mem.copyBackwards(u8, self.buf[self.caret + bytes.len .. self.len + bytes.len], self.buf[self.caret..self.len]);
        @memcpy(self.buf[self.caret .. self.caret + bytes.len], bytes);
        self.len += bytes.len;
        self.caret += bytes.len;
    }

    /// First byte of the code point that ends at `caret`.
    pub fn prevBoundary(self: *const TextField) usize {
        var index = self.caret;
        while (index > 0) {
            index -= 1;
            if (self.buf[index] & 0xC0 != 0x80) break;
        }
        return index;
    }

    /// First byte after the code point that starts at `caret`.
    pub fn nextBoundary(self: *const TextField) usize {
        if (self.caret >= self.len) return self.len;
        var index = self.caret + 1;
        while (index < self.len and (self.buf[index] & 0xC0) == 0x80) index += 1;
        return index;
    }

    pub fn backspace(self: *TextField) void {
        const start = self.prevBoundary();
        if (start == self.caret) return;
        const removed = self.caret - start;
        std.mem.copyForwards(u8, self.buf[start .. self.len - removed], self.buf[self.caret..self.len]);
        self.len -= removed;
        self.caret = start;
    }

    pub fn deleteForward(self: *TextField) void {
        if (self.caret >= self.len) return;
        const end = self.nextBoundary();
        const removed = end - self.caret;
        std.mem.copyForwards(u8, self.buf[self.caret .. self.len - removed], self.buf[end..self.len]);
        self.len -= removed;
    }

    pub fn toInt(self: *const TextField) ?u32 {
        return std.fmt.parseInt(u32, self.slice(), 10) catch null;
    }

    /// Feeds one UTF-16 unit as delivered by `WM_CHAR`. Surrogate pairs are
    /// recombined through `pending`, which the caller keeps in the view state
    /// because a lone high surrogate may be followed by anything.
    pub fn insertCodeUnit(self: *TextField, unit: u16, pending: *?u16) void {
        if (unit < 32) return;

        var bytes: [4]u8 = undefined;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            pending.* = unit;
            return;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            const high = pending.* orelse return;
            pending.* = null;
            const codepoint: u21 = 0x10000 + ((@as(u21, high) - 0xD800) << 10) + (@as(u21, unit) - 0xDC00);
            const n = std.unicode.utf8Encode(codepoint, &bytes) catch return;
            self.insertSlice(bytes[0..n]);
            return;
        }

        pending.* = null;
        const n = std.unicode.utf8Encode(@intCast(unit), &bytes) catch return;
        self.insertSlice(bytes[0..n]);
    }
};

// ---------------------------------------------------------------------- tests

test "ascii typing and backspace at the end" {
    var field = TextField.init("abc");
    field.insert('d');
    try std.testing.expectEqualStrings("abcd", field.slice());
    field.backspace();
    try std.testing.expectEqualStrings("abc", field.slice());
    try std.testing.expectEqual(@as(usize, 3), field.caret);
}

test "a CJK character is inserted and removed as one unit" {
    var field = TextField.init("");
    var pending: ?u16 = null;
    // 中 is U+4E2D, three bytes in UTF-8.
    field.insertCodeUnit(0x4E2D, &pending);
    try std.testing.expectEqualStrings("\u{4e2d}", field.slice());
    try std.testing.expectEqual(@as(usize, 3), field.len);

    field.backspace();
    try std.testing.expectEqualStrings("", field.slice());
    try std.testing.expectEqual(@as(usize, 0), field.caret);
}

test "caret movement lands on UTF-8 boundaries" {
    var field = TextField.init("a中b");
    field.caret = field.len; // 5 bytes: 'a', 3 bytes of 中, 'b'

    field.caret = field.prevBoundary();
    try std.testing.expectEqual(@as(usize, 4), field.caret); // before 'b'
    field.caret = field.prevBoundary();
    try std.testing.expectEqual(@as(usize, 1), field.caret); // before 中
    field.caret = field.prevBoundary();
    try std.testing.expectEqual(@as(usize, 0), field.caret); // before 'a'

    field.caret = field.nextBoundary();
    try std.testing.expectEqual(@as(usize, 1), field.caret);
    field.caret = field.nextBoundary();
    try std.testing.expectEqual(@as(usize, 4), field.caret); // skips all three bytes
    field.caret = field.nextBoundary();
    try std.testing.expectEqual(@as(usize, 5), field.caret);
    field.caret = field.nextBoundary();
    try std.testing.expectEqual(@as(usize, 5), field.caret); // stays at the end
}

test "deleteForward removes the code point under the caret" {
    var field = TextField.init("a中b");
    field.caret = 1;
    field.deleteForward();
    try std.testing.expectEqualStrings("ab", field.slice());
    try std.testing.expectEqual(@as(usize, 1), field.caret);
}

test "a surrogate pair becomes one four byte sequence" {
    var field = TextField.init("");
    var pending: ?u16 = null;
    // U+1F600, high 0xD83D / low 0xDE00.
    field.insertCodeUnit(0xD83D, &pending);
    try std.testing.expectEqual(@as(usize, 0), field.len); // nothing yet
    try std.testing.expectEqual(@as(?u16, 0xD83D), pending);
    field.insertCodeUnit(0xDE00, &pending);
    try std.testing.expectEqualStrings("\u{1f600}", field.slice());
    try std.testing.expectEqual(@as(usize, 4), field.len);
    try std.testing.expectEqual(@as(?u16, null), pending);

    field.backspace();
    try std.testing.expectEqualStrings("", field.slice());
}

test "control characters are ignored" {
    var field = TextField.init("x");
    var pending: ?u16 = null;
    field.insertCodeUnit(0x09, &pending);
    field.insertCodeUnit(0x0D, &pending);
    try std.testing.expectEqualStrings("x", field.slice());
}

test "a code point that does not fit is rejected whole" {
    var field = TextField.init("");
    field.len = TextField.capacity - 2;
    field.caret = field.len;
    var pending: ?u16 = null;
    field.insertCodeUnit(0x4E2D, &pending); // three bytes into a two-byte hole
    try std.testing.expectEqual(@as(usize, TextField.capacity - 2), field.len);
    field.insert('a');
    try std.testing.expectEqual(@as(usize, TextField.capacity - 1), field.len);
}

test "toInt parses only digits" {
    var field = TextField.init("2048");
    try std.testing.expectEqual(@as(?u32, 2048), field.toInt());
    field.set("12x");
    try std.testing.expectEqual(@as(?u32, null), field.toInt());
}

test "clamping a saved field never leaves a partial UTF-8 character" {
    var value: [TextField.capacity + 1]u8 = @splat('x');
    @memcpy(value[value.len - 3 ..], "中");
    const field = TextField.init(&value);
    try std.testing.expect(std.unicode.utf8ValidateSlice(field.slice()));
    try std.testing.expectEqual(value.len - 3, field.caret);
}
