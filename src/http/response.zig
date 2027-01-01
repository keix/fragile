// responsibility:
//   defines Response and serializes header to bytes
//
// guarantees:
//   - pure function (serializeHeader)
//   - writes to provided buffer
//   - no allocation
//
// non-goals:
//   - no I/O

pub const Status = @import("status.zig").Status;
pub const MediaType = @import("media.zig").MediaType;
const date = @import("date.zig");

pub const Body = union(enum) {
    slice: []const u8,
    file: struct {
        fd: i32,
        size: usize,
        owned: bool,
    },
};

/// A Response is built by one of the two constructors below, never by hand.
/// Between them they make an untyped representation unconstructible.
pub const Response = struct {
    status: Status,
    body: Body,
    content_length: usize,

    /// What the body is. Null only where there is no body to describe.
    media: ?MediaType,

    /// The methods the target resource supports. RFC 9110 15.5.6 makes this a
    /// MUST on a 405, and only the dispatcher knows the answer, so it is
    /// carried rather than guessed at here.
    allow: ?[]const u8 = null,
};

/// A rejection carries no body. The status line states the reason, and there
/// is nothing to declare a type for.
pub fn reject(status: Status) Response {
    return .{
        .status = status,
        .body = .{ .slice = "" },
        .content_length = 0,
        .media = null,
    };
}

/// A rejection that names the methods the resource does support.
///
/// RFC 9110 15.5.6: an origin server MUST send Allow on a 405.
pub fn rejectWithAllow(status: Status, allow: []const u8) Response {
    var res = reject(status);
    res.allow = allow;
    return res;
}

/// A representation. It cannot be built without naming its type.
///
/// `body` may be empty while `content_length` is not: a HEAD response describes
/// a representation it does not send.
pub fn represent(body: Body, content_length: usize, media: MediaType) Response {
    return .{
        .status = .ok,
        .body = body,
        .content_length = content_length,
        .media = media,
    };
}

// Status line templates (compile-time)
// Connection is a separate dimension, not encoded here.
const status_lines = struct {
    const @"200" = "HTTP/1.1 200 OK\r\nContent-Length: ";
    const @"400" = "HTTP/1.1 400 Bad Request\r\nContent-Length: ";
    const @"404" = "HTTP/1.1 404 Not Found\r\nContent-Length: ";
    const @"405" = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: ";
    const @"408" = "HTTP/1.1 408 Request Timeout\r\nContent-Length: ";
    const @"413" = "HTTP/1.1 413 Content Too Large\r\nContent-Length: ";
    const @"414" = "HTTP/1.1 414 URI Too Long\r\nContent-Length: ";
    const @"431" = "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: ";
    const @"501" = "HTTP/1.1 501 Not Implemented\r\nContent-Length: ";
    const @"505" = "HTTP/1.1 505 HTTP Version Not Supported\r\nContent-Length: ";

    inline fn get(status: Status) []const u8 {
        return switch (status) {
            .ok => @"200",
            .bad_request => @"400",
            .not_found => @"404",
            .method_not_allowed => @"405",
            .request_timeout => @"408",
            .content_too_large => @"413",
            .uri_too_long => @"414",
            .request_header_fields_too_large => @"431",
            .not_implemented => @"501",
            .http_version_not_supported => @"505",
        };
    }
};

const allow_prefix = "\r\nAllow: ";
const date_prefix = "\r\nDate: ";
const content_type_prefix = "\r\nContent-Type: ";
const suffix_keepalive = "\r\n\r\n";
const suffix_close = "\r\nConnection: close\r\n\r\n";

/// Serialize header only (body sent via writev or sendfile).
///
/// Takes the whole Response so the declared type cannot drift from the body it
/// describes, and takes the time rather than reading it: this file has no
/// clock, and the loop already owns one.
pub inline fn serializeHeader(res: Response, wall_seconds: i64, out: []u8, close: bool) usize {
    var pos: usize = 0;

    const status_line = status_lines.get(res.status);
    @memcpy(out[pos..][0..status_line.len], status_line);
    pos += status_line.len;

    pos += writeInt(out[pos..], res.content_length);

    // RFC 9110 6.6.1: an origin server with a clock sends Date in every 2xx
    // and 4xx. Fragile has a clock, and sends it in all of them.
    @memcpy(out[pos..][0..date_prefix.len], date_prefix);
    pos += date_prefix.len;
    date.write(out[pos..][0..date.len], wall_seconds);
    pos += date.len;

    if (res.allow) |allow| {
        @memcpy(out[pos..][0..allow_prefix.len], allow_prefix);
        pos += allow_prefix.len;
        @memcpy(out[pos..][0..allow.len], allow);
        pos += allow.len;
    }

    if (res.media) |media| {
        @memcpy(out[pos..][0..content_type_prefix.len], content_type_prefix);
        pos += content_type_prefix.len;

        const name = media.name();
        @memcpy(out[pos..][0..name.len], name);
        pos += name.len;
    }

    const suffix = if (close) suffix_close else suffix_keepalive;
    @memcpy(out[pos..][0..suffix.len], suffix);
    pos += suffix.len;

    return pos;
}

// Pre-computed strings for small Content-Length values (0-99)
const small_ints = blk: {
    var table: [100][2]u8 = undefined;
    for (0..100) |i| {
        if (i < 10) {
            table[i] = .{ '0' + @as(u8, @intCast(i)), 0 };
        } else {
            table[i] = .{
                '0' + @as(u8, @intCast(i / 10)),
                '0' + @as(u8, @intCast(i % 10)),
            };
        }
    }
    break :blk table;
};

inline fn writeInt(buf: []u8, value: usize) usize {
    // Fast path: small values (common for small responses)
    if (value < 100) {
        if (value < 10) {
            buf[0] = small_ints[value][0];
            return 1;
        } else {
            buf[0] = small_ints[value][0];
            buf[1] = small_ints[value][1];
            return 2;
        }
    }

    // General case
    var v = value;
    var len: usize = 0;
    var tmp: [20]u8 = undefined;

    while (v > 0) {
        tmp[len] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        len += 1;
    }

    var i: usize = 0;
    while (i < len) : (i += 1) {
        buf[i] = tmp[len - 1 - i];
    }

    return len;
}

// =============================================================================
// Tests
// =============================================================================

const std = @import("std");
const testing = std.testing;

/// A fixed instant, so the expected bytes below are exact.
/// "Sun, 06 Nov 1994 08:49:37 GMT" -- the example from RFC 9110.
const fixed = 784111777;

test "serializeHeader: a representation declares its type" {
    var buf: [256]u8 = undefined;
    const res = represent(.{ .slice = "" }, 1234, .html);
    const len = serializeHeader(res, fixed, &buf, false);

    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 1234\r\n" ++
            "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\n" ++
            "Content-Type: text/html; charset=utf-8\r\n\r\n",
        buf[0..len],
    );
}

test "serializeHeader: type and close are separate dimensions" {
    var buf: [256]u8 = undefined;
    const res = represent(.{ .slice = "" }, 5, .png);
    const len = serializeHeader(res, fixed, &buf, true);

    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n" ++
            "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\n" ++
            "Content-Type: image/png\r\nConnection: close\r\n\r\n",
        buf[0..len],
    );
}

test "serializeHeader: a rejection declares no type" {
    var buf: [256]u8 = undefined;
    const len = serializeHeader(reject(.not_found), fixed, &buf, true);

    try testing.expectEqualStrings(
        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n" ++
            "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\nConnection: close\r\n\r\n",
        buf[0..len],
    );
}

test "serializeHeader: every status serializes" {
    inline for (@typeInfo(Status).@"enum".field_names) |field| {
        const status = @field(Status, field);

        var buf: [256]u8 = undefined;
        const len = serializeHeader(reject(status), fixed, &buf, true);

        // The status line carries the code, and the header is terminated.
        try testing.expect(len > 0);
        try testing.expect(std.mem.startsWith(u8, buf[0..len], "HTTP/1.1 "));
        try testing.expect(std.mem.endsWith(u8, buf[0..len], "\r\n\r\n"));
    }
}

test "serializeHeader: every media type serializes" {
    inline for (@typeInfo(MediaType).@"enum".field_names) |field| {
        const kind = @field(MediaType, field);

        var buf: [256]u8 = undefined;
        const res = represent(.{ .slice = "" }, 0, kind);
        const len = serializeHeader(res, fixed, &buf, false);

        try testing.expect(std.mem.indexOf(u8, buf[0..len], kind.name()) != null);
    }
}

test "reject: carries no body and no type" {
    const res = reject(.bad_request);

    try testing.expectEqual(Status.bad_request, res.status);
    try testing.expectEqual(@as(usize, 0), res.content_length);
    try testing.expectEqualStrings("", res.body.slice);
    try testing.expectEqual(@as(?MediaType, null), res.media);
}

test "represent: carries the type it was given" {
    const res = represent(.{ .slice = "body" }, 4, .json);

    try testing.expectEqual(Status.ok, res.status);
    try testing.expectEqual(@as(usize, 4), res.content_length);
    try testing.expectEqual(MediaType.json, res.media.?);
}

test "represent: describes a body it need not send" {
    // HEAD: content_length is the representation's, the body is empty.
    const res = represent(.{ .slice = "" }, 9000, .css);

    try testing.expectEqual(@as(usize, 9000), res.content_length);
    try testing.expectEqualStrings("", res.body.slice);
}

test "writeInt: zero" {
    var buf: [20]u8 = undefined;
    const len = writeInt(&buf, 0);
    try testing.expectEqualStrings("0", buf[0..len]);
}

test "writeInt: single digit" {
    var buf: [20]u8 = undefined;
    const len = writeInt(&buf, 5);
    try testing.expectEqualStrings("5", buf[0..len]);
}

test "writeInt: multiple digits" {
    var buf: [20]u8 = undefined;
    const len = writeInt(&buf, 12345);
    try testing.expectEqualStrings("12345", buf[0..len]);
}

test "serializeHeader: every response carries a Date" {
    // 2xx and 4xx are required to; Fragile sends it in all of them.
    inline for (@typeInfo(Status).@"enum".field_names) |field| {
        var buf: [256]u8 = undefined;
        const len = serializeHeader(reject(@field(Status, field)), fixed, &buf, true);

        try testing.expect(std.mem.indexOf(u8, buf[0..len], "\r\nDate: ") != null);
    }
}

test "serializeHeader: the header fits the buffer it is given" {
    // header_buf is 1 KiB. The longest header is the longest status line plus
    // a Date plus the longest media type plus the close suffix.
    var buf: [256]u8 = undefined;
    const res = represent(.{ .slice = "" }, std.math.maxInt(usize), .javascript);
    const len = serializeHeader(res, fixed, &buf, true);

    try testing.expect(len < 256);
}

test "serializeHeader: no field is written that the specification does not list" {
    // docs/SPECIFICATION.md names five response fields. This is the other half
    // of that claim: the serializer writes the status line and those, and a
    // field appearing here that is not there would be undocumented behaviour.
    var buf: [256]u8 = undefined;

    const representation = represent(.{ .slice = "" }, 1, .html);
    const len = serializeHeader(representation, fixed, &buf, true);

    var lines = std.mem.splitSequence(u8, buf[0..len], "\r\n");
    _ = lines.next(); // the status line, which has no colon to read

    while (lines.next()) |line| {
        if (line.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, line, ':').?;
        const name = line[0..colon];

        const listed = std.mem.eql(u8, name, "Content-Length") or
            std.mem.eql(u8, name, "Date") or
            std.mem.eql(u8, name, "Content-Type") or
            std.mem.eql(u8, name, "Allow") or
            std.mem.eql(u8, name, "Connection");

        try testing.expect(listed);
    }
}

test "serializeHeader: Allow appears on a 405 and nowhere else" {
    var buf: [256]u8 = undefined;

    const allowed = serializeHeader(rejectWithAllow(.method_not_allowed, "GET, HEAD"), fixed, &buf, true);
    try testing.expect(std.mem.indexOf(u8, buf[0..allowed], "\r\nAllow: GET, HEAD") != null);

    var other: [256]u8 = undefined;
    const plain = serializeHeader(reject(.not_found), fixed, &other, true);
    try testing.expect(std.mem.indexOf(u8, other[0..plain], "Allow") == null);
}
