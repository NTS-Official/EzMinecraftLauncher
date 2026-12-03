//! Parsing of the timestamps written into `launcher.log`.
//!
//! The file is written in UTC (so logs from different machines can be compared
//! without guessing a time zone), while the 日志 page shows local time. Turning
//! a file line back into an instant is what lets the lazily seeded ring show
//! the same clock as freshly received records.

const std = @import("std");

/// Days since 1970-01-01 for a proleptic Gregorian date, Howard Hinnant's
/// `days_from_civil`. `std.time.epoch` only converts the other way.
pub fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const mp = if (month > 2) month - 3 else month + 9; // [0, 11]
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Reads the `YYYY-MM-DD HH:MM:SS.mmm` prefix of a formatted log line and
/// returns it as UTC milliseconds since the epoch, or null when the line does
/// not start with such a stamp.
pub fn parseStamp(line: []const u8) ?i64 {
    if (line.len < 23) return null;
    if (line[4] != '-' or line[7] != '-' or line[10] != ' ') return null;
    if (line[13] != ':' or line[16] != ':' or line[19] != '.') return null;

    const year = std.fmt.parseInt(i64, line[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, line[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, line[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, line[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, line[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, line[17..19], 10) catch return null;
    const millis = std.fmt.parseInt(i64, line[20..23], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;

    const days = daysFromCivil(year, month, day);
    return days * 86_400_000 + (hour * 3600 + minute * 60 + second) * 1000 + millis;
}

test "daysFromCivil matches the epoch and a known modern date" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 1), daysFromCivil(1970, 1, 2));
    try std.testing.expectEqual(@as(i64, 365), daysFromCivil(1971, 1, 1));
    // 2000-03-01 is the day after the leap day of a century-leap year.
    try std.testing.expectEqual(@as(i64, 11017), daysFromCivil(2000, 3, 1));
    try std.testing.expectEqual(@as(i64, 20788), daysFromCivil(2026, 12, 1));
}

test "parseStamp reads a formatted log line" {
    const stamp = parseStamp("1970-01-01 00:00:00.000 INFO  [app] 界面已启动");
    try std.testing.expectEqual(@as(i64, 0), stamp.?);

    const later = parseStamp("2026-12-01 14:08:22.687 INFO  [app] 界面已启动");
    try std.testing.expectEqual(daysFromCivil(2026, 12, 1) * 86_400_000 + 14 * 3_600_000 + 8 * 60_000 + 22_687, later.?);

    try std.testing.expect(parseStamp("not a log line") == null);
    try std.testing.expect(parseStamp("2026-12-01 14:08:22") == null);
    try std.testing.expect(parseStamp("2026-13-01 14:08:22.687 x") == null);
}

test "parseStamp keeps the milliseconds" {
    const stamp = parseStamp("1970-01-01 00:00:00.999 x").?;
    try std.testing.expectEqual(@as(i64, 999), stamp);
}
