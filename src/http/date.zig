// responsibility:
//   formats a timestamp as an HTTP-date
//
// guarantees:
//   - IMF-fixdate, the one format RFC 9110 requires a server to send
//   - fixed width: always exactly `len` bytes
//   - pure function
//   - no allocation
//   - no I/O, and no clock of its own
//
// non-goals:
//   - no parsing
//   - no time zones: HTTP-date is GMT by definition
//   - no other date formats (obs-date is read-only, and Fragile reads none)

const std = @import("std");

/// "Sun, 06 Nov 1994 08:49:37 GMT" — RFC 9110 §5.6.7.
pub const len = 29;

const day_names = [7][3]u8{
    "Sun".*, "Mon".*, "Tue".*, "Wed".*, "Thu".*, "Fri".*, "Sat".*,
};

const month_names = [12][3]u8{
    "Jan".*, "Feb".*, "Mar".*, "Apr".*, "May".*, "Jun".*,
    "Jul".*, "Aug".*, "Sep".*, "Oct".*, "Nov".*, "Dec".*,
};

/// Write the HTTP-date for `unix_seconds`. Always writes exactly `len` bytes.
pub fn write(out: *[len]u8, unix_seconds: i64) void {
    const days = @divFloor(unix_seconds, 86400);
    const secs: u64 = @intCast(@mod(unix_seconds, 86400));

    const civil = civilFromDays(days);

    // 1970-01-01 was a Thursday, which is index 4.
    const weekday: usize = @intCast(@mod(days + 4, 7));

    @memcpy(out[0..3], &day_names[weekday]);
    out[3] = ',';
    out[4] = ' ';
    writeTwo(out[5..7], civil.day);
    out[7] = ' ';
    @memcpy(out[8..11], &month_names[civil.month - 1]);
    out[11] = ' ';
    writeFour(out[12..16], civil.year);
    out[16] = ' ';
    writeTwo(out[17..19], @intCast(secs / 3600));
    out[19] = ':';
    writeTwo(out[20..22], @intCast(secs % 3600 / 60));
    out[22] = ':';
    writeTwo(out[23..25], @intCast(secs % 60));
    @memcpy(out[25..29], " GMT");
}

const Civil = struct {
    year: u16,
    month: u8,
    day: u8,
};

/// Days since 1970-01-01 to a civil date.
///
/// Howard Hinnant's algorithm: shift the epoch to 0000-03-01 so that the leap
/// day lands at the end of the cycle, then divide by the 400-year era.
fn civilFromDays(days: i64) Civil {
    const z = days + 719468;

    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097); // [0, 146096]
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    const mp = (5 * doy + 2) / 153; // [0, 11], March = 0
    const day = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    const month = if (mp < 10) mp + 3 else mp - 9; // [1, 12]

    const year = @as(i64, @intCast(yoe)) + era * 400 + @intFromBool(month <= 2);

    return .{
        .year = @intCast(year),
        .month = @intCast(month),
        .day = @intCast(day),
    };
}

fn writeTwo(out: *[2]u8, value: u8) void {
    out[0] = '0' + value / 10;
    out[1] = '0' + value % 10;
}

fn writeFour(out: *[4]u8, value: u16) void {
    out[0] = '0' + @as(u8, @intCast(value / 1000 % 10));
    out[1] = '0' + @as(u8, @intCast(value / 100 % 10));
    out[2] = '0' + @as(u8, @intCast(value / 10 % 10));
    out[3] = '0' + @as(u8, @intCast(value % 10));
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn expectDate(expected: []const u8, unix_seconds: i64) !void {
    var buf: [len]u8 = undefined;
    write(&buf, unix_seconds);

    try testing.expectEqualStrings(expected, &buf);
}

test "write: the example from RFC 9110" {
    try expectDate("Sun, 06 Nov 1994 08:49:37 GMT", 784111777);
}

test "write: the epoch" {
    try expectDate("Thu, 01 Jan 1970 00:00:00 GMT", 0);
}

test "write: the last second of a year" {
    try expectDate("Fri, 31 Dec 1999 23:59:59 GMT", 946684799);
}

test "write: the first second of a year" {
    try expectDate("Sat, 01 Jan 2000 00:00:00 GMT", 946684800);
}

test "write: a leap day" {
    try expectDate("Tue, 29 Feb 2000 12:00:00 GMT", 951825600);
}

test "write: the day after a leap day" {
    try expectDate("Wed, 01 Mar 2000 00:00:00 GMT", 951868800);
}

test "write: a century that is not a leap year" {
    // 1900 is divisible by 4 and is not a leap year; 2000 is, because of 400.
    // February ends on the 28th and the next day is March.
    try expectDate("Wed, 28 Feb 1900 00:00:00 GMT", -2203977600);
    try expectDate("Thu, 01 Mar 1900 00:00:00 GMT", -2203891200);
}

test "write: past the 32-bit boundary" {
    try expectDate("Tue, 19 Jan 2038 03:14:08 GMT", 2147483648);
}

test "write: far ahead" {
    try expectDate("Fri, 31 Dec 9999 23:59:59 GMT", 253402300799);
}

test "write: before the epoch" {
    try expectDate("Wed, 31 Dec 1969 23:59:59 GMT", -1);
}

test "write: always exactly len bytes" {
    // Fixed width is what lets the header buffer be sized without a guess.
    var buf: [len]u8 = undefined;

    for ([_]i64{ 0, 1, 784111777, -1, 2147483648, 253402300799 }) |t| {
        @memset(&buf, 0);
        write(&buf, t);

        for (buf) |c| try testing.expect(c != 0);
    }
}

test "write: every weekday is reachable and ordered" {
    // A week from the epoch: Thursday through Wednesday.
    const expected = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };

    for (expected, 0..) |name, i| {
        var buf: [len]u8 = undefined;
        write(&buf, @as(i64, @intCast(i)) * 86400);

        try testing.expectEqualStrings(name, buf[0..3]);
    }
}

test "write: every month name is reachable" {
    const expected = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };

    // The first of each month in 2001, a common year.
    const firsts = [_]i64{
        978307200, 980985600, 983404800, 986083200,  988675200,  991353600,
        993945600, 996624000, 999302400, 1001894400, 1004572800, 1007164800,
    };

    for (expected, firsts) |name, t| {
        var buf: [len]u8 = undefined;
        write(&buf, t);

        try testing.expectEqualStrings(name, buf[8..11]);
    }
}
