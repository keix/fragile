// responsibility:
//   transforms bytes into Request
//
// guarantees:
//   - pure function
//   - no allocation
//   - no I/O
//   - rejects invalid input
//   - reports where the message ends
//
// constraints:
//   - headers must be complete (\r\n\r\n present)
//   - body must match Content-Length
//
// non-goals:
//   - no ambiguity resolution
//   - no chunked encoding

const std = @import("std");
const request = @import("../request.zig");

pub const Request = request.Request;
pub const Method = request.Method;
pub const Protocol = request.Protocol;
pub const Header = request.Header;

pub const Error = error{
    Incomplete,
    InvalidLineEnding,
    InvalidRequestLine,
    FramingConflict,
    InvalidMethod,
    InvalidPath,
    UnsupportedVersion,
    InvalidHeader,
    InvalidContentLength,
    MissingHost,
    InvalidHost,
    DuplicateHost,
    DuplicateContentLength,
    MalformedVersion,
    ChunkedNotFinal,
    InvalidChunk,
    TransferEncodingNotSupported,
    ObsoleteLineFolding,
};

/// Why a buffer that reached capacity cannot become a message.
/// Disjoint from Error: parse() is capacity-blind and never returns these.
pub const Overflow = error{
    RequestLineTooLong,
    HeaderFieldsTooLarge,
    BodyTooLarge,
};

/// Classify a buffer that reached capacity without completing a message.
///
/// The message can no longer complete: no room remains. This is always a
/// rejection, so the result is an Overflow and never `Incomplete`.
pub fn overflow(buf: []const u8) Overflow {
    // No line terminator: the request line itself does not fit.
    if (std.mem.indexOf(u8, buf, "\r\n") == null) {
        return error.RequestLineTooLong;
    }

    // No header terminator: the field block does not fit.
    if (std.mem.indexOf(u8, buf, "\r\n\r\n") == null) {
        return error.HeaderFieldsTooLarge;
    }

    // The field block is complete, so the body is what does not fit.
    return error.BodyTooLarge;
}

/// Parse HTTP/1.1 request. Pure function.
pub fn parse(buf: []const u8) Error!Request {
    const header_end = try findHeaderEnd(buf);

    const body_start = header_end + 4;

    // The request line ends at the first \r\n, or at the header terminator
    // when the message carries no fields. It cannot be absent: the terminator
    // was already found, so there is nothing to reject here.
    const line_end = std.mem.indexOf(u8, buf[0..header_end], "\r\n") orelse header_end;

    // The shape of the line comes before what is in it. A line that is not
    // three space-separated words is malformed, which is not the same as a
    // method nobody implements: one answers 400 and the other 501, and they
    // were being conflated in whichever direction the line happened to break.
    const raw_target = rawTarget(buf[0..line_end]) orelse
        return error.InvalidRequestLine;

    const method = parseMethod(buf[0..line_end]) orelse
        return error.InvalidMethod;

    const target = parseTarget(raw_target, method) orelse
        return error.InvalidPath;

    const protocol = try parseProtocol(buf[0..line_end]);

    // Parse headers (may be empty if line_end + 2 >= header_end)
    const headers_buf = if (line_end + 2 < header_end)
        buf[line_end + 2 .. header_end]
    else
        "";

    // Reject obsolete line folding (lines starting with SP or HTAB).
    // Checked before field syntax: a folded line is not a malformed field,
    // it is a construction this version of the protocol removed.
    if (hasLineFolding(headers_buf))
        return error.ObsoleteLineFolding;

    // Every field must be well formed. This precedes the checks below so that
    // a malformed Host is reported as a malformed field, not as a missing one.
    try validateHeaders(headers_buf);

    // Host: required, no duplicates
    if (countHeader(headers_buf, "Host") > 1)
        return error.DuplicateHost;
    // RFC 9112 3.2: a 1.1 request MUST carry Host, so its absence is a
    // rejection even when the request-target supplies one. When it does, 3.2.2
    // requires the field to be ignored in favour of the target.
    const host_field = findHeader(headers_buf, "Host") orelse
        return error.MissingHost;
    if (!isHost(host_field)) return error.InvalidHost;

    const host = target.host orelse host_field;

    // Content-Length: no duplicates
    if (countHeader(headers_buf, "Content-Length") > 1)
        return error.DuplicateContentLength;
    const content_length = parseContentLength(headers_buf) catch
        return error.InvalidContentLength;

    // Transfer-Encoding decides the framing, and RFC 9112 is specific about
    // each case (6.1, 6.3 bullet 4, 7.1):
    //
    //   with Content-Length   the framing is ambiguous; reject and close
    //   chunked last          read the chunked body
    //   chunked not last      the length cannot be determined: MUST 400
    //   chunked with a        the coding defines no parameters, so their
    //     parameter           presence SHOULD be an error
    //   any other coding      not understood: 501
    var chunked = false;
    var body_end = body_start + (content_length orelse 0);

    if (findHeader(headers_buf, "Transfer-Encoding")) |te| {
        if (content_length != null) return error.FramingConflict;

        const last = lastListElement(te);

        if (std.mem.indexOfScalar(u8, last, ';') != null) return error.InvalidChunk;
        if (!std.ascii.eqlIgnoreCase(last, "chunked")) return error.ChunkedNotFinal;

        // chunked is final, but this server understands nothing stacked under
        // it, so a list of more than one coding is a coding it cannot read.
        if (std.mem.indexOfScalar(u8, te, ',') != null) {
            return error.TransferEncodingNotSupported;
        }

        chunked = true;
        body_end = try chunkedBodyEnd(buf, body_start);
    }

    // A request with neither Content-Length nor Transfer-Encoding has no body
    // (RFC 9112 6.3). Bytes past the header terminator are the next message,
    // so their presence says nothing about this one.
    if (buf.len < body_end)
        return error.Incomplete;

    // A chunked body is found, not copied: its content is not contiguous in
    // the buffer, and nothing here consumes one. decodeChunked is where the
    // decoding lives.
    const body = if (chunked) "" else buf[body_start..body_end];

    return .{
        .method = method,
        .path = target.path,
        .protocol = protocol,
        .host = host,
        .content_length = content_length,
        .body = body,
        .headers = headers_buf,
        .chunked = chunked,
        .message_len = body_end,
    };
}

fn parseMethod(line: []const u8) ?Method {
    const end = std.mem.indexOf(u8, line, " ") orelse return null;
    const m = line[0..end];

    if (std.mem.eql(u8, m, "GET")) return .GET;
    if (std.mem.eql(u8, m, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, m, "POST")) return .POST;
    if (std.mem.eql(u8, m, "PUT")) return .PUT;
    if (std.mem.eql(u8, m, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, m, "CONNECT")) return .CONNECT;
    if (std.mem.eql(u8, m, "OPTIONS")) return .OPTIONS;
    if (std.mem.eql(u8, m, "TRACE")) return .TRACE;

    return null;
}

/// The request-target and what it says about the host.
///
/// RFC 9112 3.2 defines four forms, and which are legal depends on the method:
/// asterisk-form is OPTIONS only, authority-form is CONNECT only.
const Target = struct {
    path: []const u8,

    /// Set by the absolute-form alone. Its authority overrides the Host field,
    /// which RFC 9112 3.2.2 requires an origin server to ignore when the
    /// request-target carries one.
    host: ?[]const u8 = null,
};

/// The absolute-path of a target, without its query.
///
/// RFC 9112 3.2.1: the query is a component beside the path, not inside it.
/// Concatenating the whole target onto the document root looked for a file
/// named after the query, so every request carrying one answered 404.
fn pathOf(target: []const u8) []const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return target;
    return target[0..q];
}

/// The raw request-target: the second of the three request-line words.
///
/// Rejects consecutive spaces, which would make the division ambiguous.
fn rawTarget(line: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, line, " ") orelse return null;
    const rest = line[start + 1 ..];

    if (rest.len == 0 or rest[0] == ' ') return null;

    const end = std.mem.indexOf(u8, rest, " ") orelse return null;
    if (end + 1 < rest.len and rest[end + 1] == ' ') return null;

    return rest[0..end];
}

/// Classify a request-target, given the method that constrains which forms it
/// may take.
fn parseTarget(target: []const u8, method: Method) ?Target {
    if (target.len == 0) return null;
    if (!isVisibleAscii(target)) return null;

    // RFC 9112 3.2.2: a client MUST NOT generate a fragment in a
    // request-target. A fragment addresses part of a representation rather
    // than a representation, so there is nothing here it could select.
    if (std.mem.indexOfScalar(u8, target, '#') != null) return null;

    // asterisk-form: a server-wide OPTIONS and nothing else (3.2.4).
    if (std.mem.eql(u8, target, "*")) {
        return if (method == .OPTIONS) Target{ .path = target } else null;
    }

    // origin-form: absolute-path [ "?" query ] (3.2.1).
    //
    // Tested before the absolute-form, and that order is the whole of it: an
    // origin-form may carry "://" inside its query, and an absolute-form never
    // begins with a slash. Looking for the scheme first rejects
    // /r?to=http://x/, which is an ordinary path.
    if (target[0] == '/') return .{ .path = pathOf(target) };

    // absolute-form: scheme "://" authority path-abempty (3.2.2). A server
    // MUST accept it, even though a 1.1 client sends it only to proxies.
    if (std.mem.indexOf(u8, target, "://")) |sep| {
        const scheme = target[0..sep];
        if (!std.ascii.eqlIgnoreCase(scheme, "http") and
            !std.ascii.eqlIgnoreCase(scheme, "https")) return null;

        const rest = target[sep + 3 ..];

        // The authority ends where the path or the query begins.
        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        const authority = rest[0..end];
        if (authority.len == 0) return null;

        // RFC 9110 4.2.4 deprecates userinfo in http URIs and tells a
        // recipient to treat its presence as an error.
        if (std.mem.indexOfScalar(u8, authority, '@') != null) return null;

        return .{
            // No path at all addresses the root. A query is not a path, so a
            // target of the form http://h?q reaches the root as well.
            .path = if (end < rest.len and rest[end] == '/') pathOf(rest[end..]) else "/",
            .host = authority,
        };
    }

    // authority-form: a tunnel request and nothing else (3.2.3). Its internal
    // shape is not checked, because CONNECT has no handler and the request
    // cannot get past 405 whatever the authority says.
    if (method == .CONNECT) return .{ .path = target };

    return null;
}

/// The HTTP-version, RFC 9112 2.3: "HTTP/" DIGIT "." DIGIT.
///
/// Exactly one digit on each side. HTTP/1.11 is not a version this server
/// declines -- it is not a version, and the two answers differ: malformed
/// syntax is 400, a version nobody here speaks is 505.
fn parseProtocol(line: []const u8) Error!Protocol {
    const last_space = std.mem.lastIndexOf(u8, line, " ") orelse
        return error.InvalidRequestLine;

    const proto = line[last_space + 1 ..];

    if (proto.len != "HTTP/0.0".len) return error.MalformedVersion;
    if (!std.mem.startsWith(u8, proto, "HTTP/")) return error.MalformedVersion;
    if (proto[6] != '.') return error.MalformedVersion;
    if (proto[5] < '0' or proto[5] > '9') return error.MalformedVersion;
    if (proto[7] < '0' or proto[7] > '9') return error.MalformedVersion;

    if (std.mem.eql(u8, proto, "HTTP/1.1")) return .http11;

    return error.UnsupportedVersion;
}

pub fn findHeader(headers: []const u8, name: []const u8) ?[]const u8 {
    var iter = std.mem.splitSequence(u8, headers, "\r\n");

    while (iter.next()) |line| {
        if (line.len == 0) continue;

        const colon = std.mem.indexOf(u8, line, ":") orelse continue;
        if (colon == 0) continue;

        const header_name = line[0..colon];

        if (!isToken(header_name)) continue;

        if (!std.ascii.eqlIgnoreCase(header_name, name)) continue;

        const value = trimOws(line[colon + 1 ..]);

        if (!isFieldValue(value)) continue;

        return value;
    }

    return null;
}

fn countHeader(headers: []const u8, name: []const u8) usize {
    var iter = std.mem.splitSequence(u8, headers, "\r\n");
    var count: usize = 0;

    while (iter.next()) |line| {
        if (line.len == 0) continue;

        const colon = std.mem.indexOf(u8, line, ":") orelse continue;
        if (colon == 0) continue;

        const header_name = line[0..colon];
        if (std.ascii.eqlIgnoreCase(header_name, name)) count += 1;
    }

    return count;
}

fn parseContentLength(headers: []const u8) !?usize {
    const value = findHeader(headers, "Content-Length") orelse
        return null;

    // RFC 9112 6.2: Content-Length = 1*DIGIT. parseInt accepts a leading sign,
    // which is not a digit, so the digits are checked before it is asked.
    if (value.len == 0) return error.InvalidContentLength;
    for (value) |c| {
        if (c < '0' or c > '9') return error.InvalidContentLength;
    }

    return std.fmt.parseInt(usize, value, 10) catch
        return error.InvalidContentLength;
}

fn hasLineFolding(headers: []const u8) bool {
    var iter = std.mem.splitSequence(u8, headers, "\r\n");

    while (iter.next()) |line| {
        if (line.len == 0) continue;
        // Line folding: line starts with SP or HTAB
        if (line[0] == ' ' or line[0] == '\t') return true;
    }

    return false;
}

/// Where the field block ends: the index of the CR that begins CRLF CRLF.
///
/// RFC 9112 2.2 lets a recipient recognize a bare LF as a line terminator.
/// Fragile does not, and rejects it here rather than further on, because a
/// message with bare LF endings never produces the terminator being searched
/// for -- so it would look unfinished rather than malformed, and be answered
/// with a timeout five seconds later instead of a rejection now.
fn findHeaderEnd(buf: []const u8) Error!usize {
    var i: usize = 0;

    while (i < buf.len) : (i += 1) {
        if (buf[i] != '\n') continue;
        if (i == 0 or buf[i - 1] != '\r') return error.InvalidLineEnding;

        // CRLF CRLF: the field block is over.
        if (i >= 3 and buf[i - 2] == '\n' and buf[i - 3] == '\r') return i - 3;
    }

    return error.Incomplete;
}

/// Walk a chunked body and report where it ends.
///
/// RFC 9112 7.1:
///
///     chunked-body   = *chunk last-chunk trailer-section CRLF
///     chunk          = chunk-size [ chunk-ext ] CRLF chunk-data CRLF
///     chunk-size     = 1*HEXDIG
///     last-chunk     = 1*("0") [ chunk-ext ] CRLF
///
/// Returns the index just past the body. Incomplete while the terminating
/// empty line has not arrived: a chunked message is not over until it says so,
/// which is the whole reason the coding exists.
fn chunkedBodyEnd(buf: []const u8, start: usize) Error!usize {
    var i = start;

    while (true) {
        const size_end = std.mem.indexOfPos(u8, buf, i, "\r\n") orelse return error.Incomplete;

        const size = try chunkSize(buf[i..size_end]);
        i = size_end + 2;

        if (size == 0) return trailerEnd(buf, i);

        // chunk-data CRLF
        if (i + size + 2 > buf.len) return error.Incomplete;
        if (buf[i + size] != '\r' or buf[i + size + 1] != '\n') return error.InvalidChunk;

        i += size + 2;
    }
}

/// chunk-size [ chunk-ext ], as 1*HEXDIG followed by extensions this server
/// reads past without interpreting.
///
/// RFC 9112 7.1 requires a recipient to anticipate large hexadecimal numerals
/// and prevent overflow, so the accumulation is checked rather than wrapped: a
/// size that cannot be represented is a rejection, not a smaller number.
fn chunkSize(line: []const u8) Error!usize {
    const digits_end = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
    const digits = trimOws(line[0..digits_end]);

    if (digits.len == 0) return error.InvalidChunk;

    var size: usize = 0;
    for (digits) |c| {
        const value: usize = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidChunk,
        };

        size = std.math.mul(usize, size, 16) catch return error.InvalidChunk;
        size = std.math.add(usize, size, value) catch return error.InvalidChunk;
    }

    return size;
}

/// The trailer section and the empty line that ends the body.
///
/// Trailer fields are read past and discarded. RFC 9112 7.1.2 forbids merging
/// them into the header section, and discarding is the one treatment that
/// cannot accidentally do so.
fn trailerEnd(buf: []const u8, start: usize) Error!usize {
    var i = start;

    while (true) {
        const line_end = std.mem.indexOfPos(u8, buf, i, "\r\n") orelse return error.Incomplete;

        // The empty line ends the body.
        if (line_end == i) return i + 2;

        _ = try parseHeaderLine(buf[i..line_end]);
        i = line_end + 2;
    }
}

/// Decode a chunked body into `dst`, returning the decoded length.
///
/// RFC 9112 7.1 requires a recipient to be able to parse *and decode* the
/// coding. Nothing in this server consumes a request body yet, so nothing
/// calls this outside its tests -- the requirement is the tenant, and the
/// tests are how the capability is shown to exist rather than claimed.
pub fn decodeChunked(src: []const u8, dst: []u8) Error!usize {
    var i: usize = 0;
    var written: usize = 0;

    while (true) {
        const size_end = std.mem.indexOfPos(u8, src, i, "\r\n") orelse return error.Incomplete;

        const size = try chunkSize(src[i..size_end]);
        i = size_end + 2;

        if (size == 0) {
            _ = try trailerEnd(src, i);
            return written;
        }

        if (i + size + 2 > src.len) return error.Incomplete;
        if (written + size > dst.len) return error.InvalidChunk;

        @memcpy(dst[written..][0..size], src[i..][0..size]);
        written += size;
        i += size + 2;
    }
}

/// Whether a Host field value is well formed.
///
/// RFC 9110 7.2: Host = uri-host [ ":" port ], and RFC 9112 3.2 makes a Host
/// with an invalid field value a 400 alongside a missing or duplicated one.
/// The value was not being looked at, so `a b`, `x/y` and an empty one were all
/// accepted as hosts.
///
/// uri-host is an IP-literal in brackets or a reg-name (RFC 3986 3.2.2); port
/// is *DIGIT, so a trailing colon with no digits is still syntax.
fn isHost(value: []const u8) bool {
    if (value.len == 0) return false;

    var host = value;

    // An IP-literal keeps its brackets and may hold a colon; a reg-name may
    // not, so the port is only looked for outside them.
    if (host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        for (host[1..close]) |c| {
            switch (c) {
                '0'...'9', 'a'...'f', 'A'...'F', ':', '.' => {},
                else => return false,
            }
        }
        if (close == 1) return false;
        host = host[close + 1 ..];
        if (host.len == 0) return true;
        if (host[0] != ':') return false;
        return isPort(host[1..]);
    }

    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (!isPort(host[colon + 1 ..])) return false;
        host = host[0..colon];
    }

    if (host.len == 0) return false;

    for (host) |c| {
        switch (c) {
            // unreserved
            '0'...'9', 'a'...'z', 'A'...'Z', '-', '.', '_', '~' => {},
            // pct-encoded, checked only as far as its introducer
            '%' => {},
            // sub-delims
            '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => {},
            else => return false,
        }
    }

    return true;
}

/// port = *DIGIT (RFC 3986 3.2.3), so an empty port is syntax.
fn isPort(s: []const u8) bool {
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// The last element of a comma-separated field value, trimmed.
///
/// The final transfer coding is the one that decides the framing, so it is the
/// one that has to be looked at.
fn lastListElement(value: []const u8) []const u8 {
    const comma = std.mem.lastIndexOfScalar(u8, value, ',') orelse return trimOws(value);
    return trimOws(value[comma + 1 ..]);
}

/// Whether a comma-separated field value contains `token`, case-insensitively.
///
/// RFC 9110 5.6.1: a list is elements separated by commas, each surrounded by
/// optional whitespace. Comparing the whole value against one token misses
/// every list with more than one element in it.
pub fn listContains(value: []const u8, token: []const u8) bool {
    var iter = std.mem.splitScalar(u8, value, ',');

    while (iter.next()) |element| {
        if (std.ascii.eqlIgnoreCase(trimOws(element), token)) return true;
    }

    return false;
}

/// Optional whitespace, RFC 9112 5.2: OWS = *( SP / HTAB ).
fn trimOws(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and (s[start] == ' ' or s[start] == '\t')) start += 1;

    var end = s.len;
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;

    return s[start..end];
}

/// token = 1*tchar, RFC 9110 5.6.2.
fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;

    for (s) |c| {
        switch (c) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
            '0'...'9', 'A'...'Z', 'a'...'z' => {},
            else => return false,
        }
    }

    return true;
}

/// Visible ASCII: %x21-7E (! to ~)
fn isVisibleAscii(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x21 or c > 0x7E) return false;
    }
    return true;
}

/// field-value = *field-content, with field-vchar = VCHAR / obs-text
/// (RFC 9110 5.5). obs-text is %x80-FF, and a recipient should treat it as
/// opaque data rather than reject it -- rejecting a value the grammar admits
/// is the same mistake as requiring a space after the colon was.
///
/// SP and HTAB may appear between field-vchars. Other controls and DEL may
/// not.
fn isFieldValue(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            ' ', '\t' => {},
            0x21...0x7E => {},
            0x80...0xFF => {},
            else => return false,
        }
    }
    return true;
}

/// Every field in the block must parse. Rejects; does not skip.
///
/// Without this, a malformed field was simply not found by findHeader, and a
/// request carrying one was answered 200. The syntax below was defined by its
/// tests and enforced on nothing.
fn validateHeaders(headers: []const u8) Error!void {
    var iter = std.mem.splitSequence(u8, headers, "\r\n");

    while (iter.next()) |line| {
        if (line.len == 0) continue;
        _ = try parseHeaderLine(line);
    }
}

/// Parse single header line. Defines header field syntax.
fn parseHeaderLine(line: []const u8) Error!Header {
    const colon = std.mem.indexOf(u8, line, ":") orelse
        return error.InvalidHeader;

    if (colon == 0)
        return error.InvalidHeader;

    const header_name = line[0..colon];

    // RFC 9110 5.6.2: field-name is a token. Delimiters such as ( ) @ , ; are
    // not tchar, and were being accepted as visible ASCII.
    if (!isToken(header_name))
        return error.InvalidHeader;

    // RFC 9112 5.2: field-line = field-name ":" OWS field-value OWS.
    // OWS is *( SP / HTAB ), so it may be absent on either side. Requiring
    // exactly one space rejected `Host:x`, which is well formed.
    const value = trimOws(line[colon + 1 ..]);

    if (!isFieldValue(value))
        return error.InvalidHeader;

    return .{
        .name = header_name,
        .value = value,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

// -- Request Line --

test "request line: valid minimal" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqual(Method.GET, req.method);
    try testing.expectEqualStrings("/", req.path);
    try testing.expectEqual(Protocol.http11, req.protocol);
}

test "request line: reject consecutive SP after method" {
    // InvalidRequestLine, not InvalidPath: nothing is wrong with the path, the
    // line does not divide into three words.
    try testing.expectError(error.InvalidRequestLine, parse("GET  / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "request line: reject consecutive SP before protocol" {
    try testing.expectError(error.InvalidRequestLine, parse("GET /  HTTP/1.1\r\nHost: x\r\n\r\n"));
}

// -- Method --

test "method: all RFC 9110 methods" {
    const methods = [_]struct { []const u8, Method }{
        .{ "GET", .GET },
        .{ "HEAD", .HEAD },
        .{ "POST", .POST },
        .{ "PUT", .PUT },
        .{ "DELETE", .DELETE },
        .{ "CONNECT", .CONNECT },
        .{ "OPTIONS", .OPTIONS },
        .{ "TRACE", .TRACE },
    };

    for (methods) |m| {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} / HTTP/1.1\r\nHost: x\r\n\r\n", .{m[0]}) catch unreachable;
        const req = try parse(line);
        try testing.expectEqual(m[1], req.method);
    }
}

test "method: reject unknown" {
    try testing.expectError(error.InvalidMethod, parse("INVALID / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "method: reject lowercase" {
    try testing.expectError(error.InvalidMethod, parse("get / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

// -- Path --

test "path: root" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqualStrings("/", req.path);
}

test "path: with segments" {
    const req = try parse("GET /foo/bar HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqualStrings("/foo/bar", req.path);
}

test "path: a query is not part of the path" {
    // RFC 9112 3.2.1: origin-form = absolute-path [ "?" query ]. The query sat
    // in the path until now, and was concatenated onto the document root, so
    // every request carrying one looked for a file named after it.
    const req = try parse("GET /search?q=test HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqualStrings("/search", req.path);
}

test "path: an empty query is still not part of the path" {
    try testing.expectEqualStrings("/a", (try parse("GET /a? HTTP/1.1\r\nHost: x\r\n\r\n")).path);
}

test "path: the root with a query is still the root" {
    try testing.expectEqualStrings("/", (try parse("GET /?v=1 HTTP/1.1\r\nHost: x\r\n\r\n")).path);
}

test "path: reject not starting with slash" {
    try testing.expectError(error.InvalidPath, parse("GET foo HTTP/1.1\r\nHost: x\r\n\r\n"));
}

// -- Protocol --

test "protocol: HTTP/1.1" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqual(Protocol.http11, req.protocol);
}

test "protocol: reject HTTP/1.0" {
    try testing.expectError(error.UnsupportedVersion, parse("GET / HTTP/1.0\r\nHost: x\r\n\r\n"));
}

test "protocol: HTTP/2 has no minor digit, so it is malformed" {
    // RFC 9112 2.3: HTTP-version = "HTTP/" DIGIT "." DIGIT. Not a version this
    // server declines -- not a version.
    try testing.expectError(error.MalformedVersion, parse("GET / HTTP/2\r\nHost: x\r\n\r\n"));
}

test "protocol: a well formed version nobody speaks here is unsupported" {
    try testing.expectError(error.UnsupportedVersion, parse("GET / HTTP/2.0\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.UnsupportedVersion, parse("GET / HTTP/9.9\r\nHost: x\r\n\r\n"));
}

test "protocol: malformed versions are not declined, they are rejected" {
    for ([_][]const u8{ "HTTP/1.11", "HTTP/01.1", "HTTP/1.", "HTTP/11", "http/1.1", "HTTP/1,1" }) |v| {
        var buf: [64]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "GET / {s}\r\nHost: x\r\n\r\n", .{v});

        try testing.expectError(error.MalformedVersion, parse(msg));
    }
}

// -- Host Header --

test "host: required" {
    try testing.expectError(error.MissingHost, parse("GET / HTTP/1.1\r\n\r\n"));
}

test "host: valid" {
    const req = try parse("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    try testing.expectEqualStrings("example.com", req.host);
}

test "host: reject duplicate" {
    try testing.expectError(error.DuplicateHost, parse("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n"));
}

// -- Content-Length --

test "content-length: absent is null" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqual(@as(?usize, null), req.content_length);
}

test "content-length: zero" {
    const req = try parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(@as(?usize, 0), req.content_length);
}

test "content-length: with body" {
    const req = try parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\ntest");
    try testing.expectEqual(@as(?usize, 4), req.content_length);
    try testing.expectEqualStrings("test", req.body);
}

test "content-length: reject duplicate" {
    try testing.expectError(error.DuplicateContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
    ));
}

test "content-length: reject non-numeric" {
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n",
    ));
}

test "content-length: absent means no body, not a rejection" {
    // Trailing bytes are the next message. This answered InvalidContentLength
    // until the parser could say where a message ends: with no length to
    // report, "the buffer holds more" was the only signal available, and it
    // does not mean what the check took it to mean.
    const req = try parse("POST / HTTP/1.1\r\nHost: x\r\n\r\nbody");

    try testing.expectEqual(@as(?usize, null), req.content_length);
    try testing.expectEqualStrings("", req.body);
    try testing.expectEqual("POST / HTTP/1.1\r\nHost: x\r\n\r\n".len, req.message_len);
}

// -- Incomplete --

test "incomplete: no header terminator" {
    try testing.expectError(error.Incomplete, parse("GET / HTTP/1.1\r\nHost: x"));
}

test "incomplete: body shorter than content-length" {
    try testing.expectError(error.Incomplete, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nshort",
    ));
}

// -- Transfer-Encoding --

test "transfer-encoding: chunked is read, not refused" {
    // RFC 9112 7.1: a recipient MUST be able to parse and decode the chunked
    // transfer coding. This answered 501 until it could.
    const req = try parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
    );

    try testing.expect(req.chunked);
    try testing.expectEqual(@as(?usize, null), req.content_length);
}

test "transfer-encoding: a chunked body is not over until it says so" {
    try testing.expectError(error.Incomplete, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n",
    ));
    try testing.expectError(error.Incomplete, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
    ));
}

test "transfer-encoding: a coding that is not chunked last cannot be framed" {
    // RFC 9112 6.3 bullet 4: the length cannot be determined reliably, and the
    // server MUST respond 400.
    try testing.expectError(error.ChunkedNotFinal, parse(
        "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n",
    ));
    try testing.expectError(error.ChunkedNotFinal, parse(
        "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\n\r\n",
    ));
}

test "transfer-encoding: chunked under another coding is not understood" {
    // chunked is final, so the framing is readable, but what it wraps is not.
    try testing.expectError(error.TransferEncodingNotSupported, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
    ));
}

test "transfer-encoding: the chunked coding takes no parameters" {
    // RFC 9112 7.1: their presence SHOULD be treated as an error.
    try testing.expectError(error.InvalidChunk, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked;q=1\r\n\r\n0\r\n\r\n",
    ));
}

// -- Line Folding --

test "line folding: reject SP continuation" {
    try testing.expectError(error.ObsoleteLineFolding, parse(
        "GET / HTTP/1.1\r\nHost: x\r\nX-Custom: value\r\n continued\r\n\r\n",
    ));
}

test "line folding: reject HTAB continuation" {
    try testing.expectError(error.ObsoleteLineFolding, parse(
        "GET / HTTP/1.1\r\nHost: x\r\nX-Custom: value\r\n\tcontinued\r\n\r\n",
    ));
}

// -- Path Character Validation --

test "path: reject NUL character" {
    try testing.expectError(error.InvalidPath, parse("GET /foo\x00bar HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "path: reject control character" {
    try testing.expectError(error.InvalidPath, parse("GET /foo\x1Fbar HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "path: reject DEL character" {
    try testing.expectError(error.InvalidPath, parse("GET /foo\x7Fbar HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "path: reject high byte" {
    try testing.expectError(error.InvalidPath, parse("GET /foo\x80bar HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "path: accept every visible ASCII except the fragment delimiter" {
    // RFC 9112 3.2.2 excludes "#" from a request-target, so "all visible
    // ASCII" was one character too generous.
    const req = try parse("GET /!\"$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~ HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expect(req.path.len > 0);
}

// -- Header Field Validation --

// A malformed field is rejected as malformed. These answered MissingHost until
// parse validated the field block: findHeader skipped the broken line, and the
// Host simply appeared to be absent.

test "header: field-name reject space" {
    try testing.expectError(error.InvalidHeader, parse("GET / HTTP/1.1\r\nHo st: x\r\n\r\n"));
}

test "header: field-name reject control char" {
    try testing.expectError(error.InvalidHeader, parse("GET / HTTP/1.1\r\nHos\x00t: x\r\n\r\n"));
}

test "header: field-value reject control char" {
    try testing.expectError(error.InvalidHeader, parse("GET / HTTP/1.1\r\nHost: x\x00y\r\n\r\n"));
}

test "header: reject malformed field beside a valid Host" {
    // The request that was answered 200: Host is present and well formed, so
    // nothing downstream had any reason to object.
    try testing.expectError(
        error.InvalidHeader,
        parse("GET / HTTP/1.1\r\nHost: x\r\nX Bad: v\r\n\r\n"),
    );
}

test "header: OWS after the colon is optional" {
    // RFC 9112 5.2: field-line = field-name ":" OWS field-value OWS, and OWS is
    // *( SP / HTAB ). This answered InvalidHeader until the parser stopped
    // requiring exactly one space, which rejected messages that are well formed.
    const req = try parse("GET / HTTP/1.1\r\nHost:x\r\n\r\n");

    try testing.expectEqualStrings("x", req.host);
}

test "header: OWS may be more than one space, and a tab" {
    try testing.expectEqualStrings("x", (try parse("GET / HTTP/1.1\r\nHost:   x\r\n\r\n")).host);
    try testing.expectEqualStrings("x", (try parse("GET / HTTP/1.1\r\nHost:\tx\r\n\r\n")).host);
}

test "header: trailing OWS is not part of the value" {
    try testing.expectEqualStrings("x", (try parse("GET / HTTP/1.1\r\nHost: x  \r\n\r\n")).host);
    try testing.expectEqualStrings("x", (try parse("GET / HTTP/1.1\r\nHost: x\t\r\n\r\n")).host);
}

test "header: internal space survives the trim" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\nX-Custom:  hello world  \r\n\r\n");

    try testing.expectEqualStrings("hello world", findHeader(req.headers, "X-Custom").?);
}

test "header: an empty field value is valid" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\nX-Empty:\r\n\r\n");

    try testing.expectEqualStrings("", findHeader(req.headers, "X-Empty").?);
}

test "header: accept request with no fields at all" {
    // line_end falls on the header terminator. Host is then missing, which is
    // the only thing wrong with it.
    try testing.expectError(error.MissingHost, parse("GET / HTTP/1.1\r\n\r\n"));
}

test "header: field-value accept space" {
    const req = try parse("GET / HTTP/1.1\r\nHost: example.com\r\nX-Custom: hello world\r\n\r\n");
    try testing.expectEqualStrings("example.com", req.host);
}

test "parseHeaderLine: reject field-name with space" {
    try testing.expectError(error.InvalidHeader, parseHeaderLine("X Custom: value"));
}

test "parseHeaderLine: reject field-name with control char" {
    try testing.expectError(error.InvalidHeader, parseHeaderLine("X-\x00Custom: value"));
}

test "parseHeaderLine: reject field-value with control char" {
    try testing.expectError(error.InvalidHeader, parseHeaderLine("X-Custom: val\x00ue"));
}

test "parseHeaderLine: accept field-value with space" {
    const hdr = try parseHeaderLine("X-Custom: hello world");
    try testing.expectEqualStrings("X-Custom", hdr.name);
    try testing.expectEqualStrings("hello world", hdr.value);
}

test "overflow: request line without terminator" {
    try testing.expectEqual(error.RequestLineTooLong, overflow("GET /aaaaaaaaaaaaaaaa"));
}

test "overflow: header block without terminator" {
    try testing.expectEqual(
        error.HeaderFieldsTooLarge,
        overflow("GET / HTTP/1.1\r\nHost: x\r\nX-Pad: aaaaaaaa"),
    );
}

test "overflow: body beyond capacity" {
    try testing.expectEqual(
        error.BodyTooLarge,
        overflow("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999\r\n\r\naaaa"),
    );
}

test "message_len: a message with no body ends at the header terminator" {
    const message = "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
    const req = try parse(message);

    try testing.expectEqual(message.len, req.message_len);
}

test "message_len: a message with a body includes it" {
    const message = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\ntest";
    const req = try parse(message);

    try testing.expectEqualStrings("test", req.body);
    try testing.expectEqual(message.len, req.message_len);
}

test "message_len: trailing bytes do not belong to the message" {
    const one = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    const two = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /next HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqual(one.message_len, two.message_len);
}

test "message_len: the next message begins where this one ends" {
    // The whole point of reporting a length: a caller can find the second
    // request without guessing, and neither one is mistaken for the other's
    // body.
    const stream = "GET /first HTTP/1.1\r\nHost: x\r\n\r\nGET /second HTTP/1.1\r\nHost: x\r\n\r\n";

    const first = try parse(stream);
    try testing.expectEqualStrings("/first", first.path);

    const second = try parse(stream[first.message_len..]);
    try testing.expectEqualStrings("/second", second.path);
    try testing.expectEqual(stream.len, first.message_len + second.message_len);
}

test "message_len: a body is not confused with the message after it" {
    const stream = "POST /first HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhiGET /second HTTP/1.1\r\nHost: x\r\n\r\n";

    const first = try parse(stream);
    try testing.expectEqualStrings("hi", first.body);

    const second = try parse(stream[first.message_len..]);
    try testing.expectEqualStrings("/second", second.path);
}

test "listContains: a single element" {
    try testing.expect(listContains("close", "close"));
    try testing.expect(!listContains("keep-alive", "close"));
}

test "listContains: close anywhere in the list" {
    // The defect: comparing the whole value against one token answered false
    // for every one of these.
    try testing.expect(listContains("keep-alive, close", "close"));
    try testing.expect(listContains("close, upgrade", "close"));
    try testing.expect(listContains("a, b, close, c", "close"));
}

test "listContains: case and surrounding whitespace do not matter" {
    try testing.expect(listContains("Keep-Alive,  CLOSE  ", "close"));
    try testing.expect(listContains("\tclose\t", "close"));
}

test "listContains: a token is matched whole, not as a substring" {
    try testing.expect(!listContains("closely", "close"));
    try testing.expect(!listContains("not-close", "close"));
}

test "listContains: empty elements are tolerated" {
    // RFC 9110 5.6.1 allows empty list elements from legacy senders.
    try testing.expect(listContains(", close,", "close"));
    try testing.expect(!listContains(",,", "close"));
}

test "content-length: reject a signed value" {
    // RFC 9112 6.2: Content-Length = 1*DIGIT. parseInt would take the sign.
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: +0\r\n\r\n",
    ));
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n",
    ));
}

test "content-length: reject anything that is not digits" {
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0x10\r\n\r\n",
    ));
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1 1\r\n\r\n",
    ));
}

test "content-length: reject an empty value" {
    try testing.expectError(error.InvalidContentLength, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length:\r\n\r\n",
    ));
}

test "content-length: OWS around the digits is not part of them" {
    const req = try parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length:  4 \r\n\r\ntest");

    try testing.expectEqual(@as(?usize, 4), req.content_length);
}

test "line ending: a bare LF is malformed, not unfinished" {
    // It answered Incomplete, so the deadline answered 408 five seconds later.
    // Wrong reason, and slowly.
    try testing.expectError(error.InvalidLineEnding, parse("GET / HTTP/1.1\nHost: x\n\n"));
}

test "line ending: one bare LF among CRLFs is enough" {
    try testing.expectError(
        error.InvalidLineEnding,
        parse("GET / HTTP/1.1\r\nHost: x\nX-A: b\r\n\r\n"),
    );
}

test "line ending: a bare CR is not a terminator either" {
    // No LF at all, so there is nothing to terminate the block: unfinished.
    try testing.expectError(error.Incomplete, parse("GET / HTTP/1.1\rHost: x\r\r"));
}

test "line ending: CRLF throughout parses" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("x", req.host);
}

test "line ending: LF in a body is not the parser's business" {
    // The field block is over, so what follows is opaque bytes.
    const req = try parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\na\nb");

    try testing.expectEqualStrings("a\nb", req.body);
}

test "field-name: delimiters are not tchar" {
    // RFC 9110 5.6.2. These were accepted as visible ASCII.
    for ([_][]const u8{ "X(Bad)", "X@Bad", "X,Bad", "X;Bad", "X=Bad", "X[Bad]", "X{Bad}", "X\"Bad\"", "X/Bad", "X?Bad", "X\\Bad", "X<Bad>" }) |name| {
        var buf: [128]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: x\r\n{s}: v\r\n\r\n", .{name});

        try testing.expectError(error.InvalidHeader, parse(msg));
    }
}

test "field-name: every tchar is accepted" {
    const name = "!#$%&'*+-.^_`|~0123456789AZaz";

    var buf: [128]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: x\r\n{s}: v\r\n\r\n", .{name});
    const req = try parse(msg);

    try testing.expectEqualStrings("v", findHeader(req.headers, name).?);
}

test "field-name: an empty name is not a token" {
    try testing.expectError(error.InvalidHeader, parse("GET / HTTP/1.1\r\nHost: x\r\n: v\r\n\r\n"));
}

test "target: absolute-form is accepted" {
    // RFC 9112 3.2.2 makes this a MUST, and it answered 400.
    const req = try parse("GET http://example.com/a.html HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("/a.html", req.path);
}

test "target: the absolute-form's authority overrides Host" {
    // 3.2.2: an origin server MUST ignore the Host field when the target
    // carries its own authority.
    const req = try parse("GET http://example.com/ HTTP/1.1\r\nHost: elsewhere\r\n\r\n");

    try testing.expectEqualStrings("example.com", req.host);
    try testing.expectEqualStrings("/", req.path);
}

test "target: an absolute-form with no path addresses the root" {
    const req = try parse("GET http://example.com HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("/", req.path);
    try testing.expectEqualStrings("example.com", req.host);
}

test "target: an absolute-form's query is not part of its path either" {
    const req = try parse("GET http://h/a?b=c HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("/a", req.path);
    try testing.expectEqualStrings("h", req.host);
}

test "target: the scheme is case-insensitive" {
    try testing.expectEqualStrings("h", (try parse("GET HTTP://h/ HTTP/1.1\r\nHost: x\r\n\r\n")).host);
    try testing.expectEqualStrings("h", (try parse("GET https://h/ HTTP/1.1\r\nHost: x\r\n\r\n")).host);
}

test "target: an unknown scheme is not a target this server serves" {
    try testing.expectError(
        error.InvalidPath,
        parse("GET ftp://h/a HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
}

test "target: an absolute-form needs an authority" {
    try testing.expectError(
        error.InvalidPath,
        parse("GET http:///a HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
}

test "target: Host is still required with an absolute-form" {
    // 3.2 says a 1.1 request MUST carry Host. The target supplies the value
    // that is used, not the obligation to send the field.
    try testing.expectError(
        error.MissingHost,
        parse("GET http://h/ HTTP/1.1\r\n\r\n"),
    );
}

test "target: asterisk-form belongs to OPTIONS" {
    const req = try parse("OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("*", req.path);
    try testing.expectEqual(Method.OPTIONS, req.method);
}

test "target: asterisk-form on any other method is not a target" {
    try testing.expectError(error.InvalidPath, parse("GET * HTTP/1.1\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.InvalidPath, parse("HEAD * HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "target: authority-form belongs to CONNECT" {
    const req = try parse("CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("example.com:443", req.path);
    try testing.expectEqual(Method.CONNECT, req.method);
}

test "target: origin-form still requires a leading slash" {
    try testing.expectError(error.InvalidPath, parse("GET foo HTTP/1.1\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.InvalidPath, parse("GET a/b HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "target: an origin-form may carry a URL in its query" {
    // The regression this ordering exists to prevent: looking for "://" before
    // the leading slash read this as an absolute-form with the scheme
    // "/r?to=http", and rejected an ordinary path.
    const req = try parse("GET /r?to=http://x/ HTTP/1.1\r\nHost: x\r\n\r\n");

    // The query holds a URL and the path does not: both halves of the point.
    try testing.expectEqualStrings("/r", req.path);
    try testing.expectEqualStrings("x", req.host);
}

test "target: the authority may carry a port" {
    const req = try parse("GET http://example.com:8080/a HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("example.com:8080", req.host);
    try testing.expectEqualStrings("/a", req.path);
}

test "target: a query ends the authority" {
    // It used to end nowhere: the host came out as "example.com?q=1".
    const req = try parse("GET http://example.com?q=1 HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("example.com", req.host);
    try testing.expectEqualStrings("/", req.path);
}

test "target: userinfo is rejected" {
    // RFC 9110 4.2.4 deprecates it and tells a recipient to treat it as an
    // error. It was being taken as part of the host.
    try testing.expectError(
        error.InvalidPath,
        parse("GET http://user@example.com/ HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
    try testing.expectError(
        error.InvalidPath,
        parse("GET http://user:pass@example.com/ HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
}

test "target: a fragment is rejected in either form" {
    // RFC 9112 3.2.2. It was being served as part of a filename.
    try testing.expectError(
        error.InvalidPath,
        parse("GET /index.html#top HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
    try testing.expectError(
        error.InvalidPath,
        parse("GET http://x/index.html#top HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
}

test "target: a scheme with nothing after it is not a target" {
    try testing.expectError(error.InvalidPath, parse("GET http:// HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "target: a deeper path survives the authority split" {
    const req = try parse("GET http://h/a/b/c.css?v=1 HTTP/1.1\r\nHost: x\r\n\r\n");

    try testing.expectEqualStrings("h", req.host);
    try testing.expectEqualStrings("/a/b/c.css", req.path);
}

test "request line: a line that is not three words is malformed" {
    // All of these answered 501 or 400 depending on where the line happened to
    // break. They are the same defect: the line does not divide into three.
    try testing.expectError(error.InvalidRequestLine, parse("GET\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.InvalidRequestLine, parse("GET /\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.InvalidRequestLine, parse("\r\nHost: x\r\n\r\n"));
}

test "request line: an empty line before the request line is not ignored" {
    // RFC 9112 2.2 says a server SHOULD ignore one. Fragile rejects it, which
    // the SHOULD permits -- but it answered 501, as though the empty method
    // were a method nobody implements.
    try testing.expectError(
        error.InvalidRequestLine,
        parse("\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    );
}

test "request line: an unknown method is still not implemented" {
    // The distinction this ordering exists to keep: a well formed line whose
    // method nobody implements answers 501, not 400.
    try testing.expectError(error.InvalidMethod, parse("FOO / HTTP/1.1\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.InvalidMethod, parse("get / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "framing: Transfer-Encoding beside Content-Length is a conflict" {
    // RFC 9112 6.1 makes this a MUST-400 and names it as a request smuggling
    // signal. It answered 501, the code for a coding nobody implements.
    try testing.expectError(error.FramingConflict, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello",
    ));
}

test "framing: Transfer-Encoding alone frames the body rather than failing" {
    const req = try parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    );

    try testing.expect(req.chunked);
}

test "field-value: obs-text is opaque data, not a rejection" {
    // RFC 9110 5.5: field-vchar = VCHAR / obs-text, and a recipient should
    // treat obs-text (%x80-FF) as opaque. Rejecting it was the same mistake as
    // requiring a space after the colon.
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\nX-Note: caf\xc3\xa9\r\n\r\n");

    try testing.expectEqualStrings("caf\xc3\xa9", findHeader(req.headers, "X-Note").?);
}

test "field-value: SP and HTAB may appear inside a value" {
    const req = try parse("GET / HTTP/1.1\r\nHost: x\r\nX-Note: a b\tc\r\n\r\n");

    try testing.expectEqualStrings("a b\tc", findHeader(req.headers, "X-Note").?);
}

test "field-value: controls and DEL are still not opaque data" {
    for ([_][]const u8{ "a\x01b", "a\x00b", "a\x1fb", "a\x7fb" }) |value| {
        var buf: [96]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: x\r\nX-Note: {s}\r\n\r\n", .{value});

        try testing.expectError(error.InvalidHeader, parse(msg));
    }
}

test "chunked: message_len covers the whole body" {
    const message = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
    const req = try parse(message);

    try testing.expectEqual(message.len, req.message_len);
}

test "chunked: the next message begins where the chunked one ends" {
    const stream = "POST /a HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n" ++
        "GET /b HTTP/1.1\r\nHost: x\r\n\r\n";

    const first = try parse(stream);
    const second = try parse(stream[first.message_len..]);

    try testing.expectEqualStrings("/b", second.path);
}

test "chunked: a trailer section is read past" {
    // RFC 9112 7.1.2 forbids merging trailer fields into the header section.
    // Discarding them is the one treatment that cannot accidentally do so.
    const req = try parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "2\r\nhi\r\n0\r\nX-Trailer: v\r\n\r\n",
    );

    try testing.expect(req.chunked);
    try testing.expectEqual(@as(?[]const u8, null), findHeader(req.headers, "X-Trailer"));
}

test "chunked: a malformed trailer field is still a malformed field" {
    try testing.expectError(error.InvalidHeader, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX Bad: v\r\n\r\n",
    ));
}

test "chunked: chunk extensions are read past" {
    // RFC 9112 7.1.1 allows them on a chunk; this server does not interpret
    // any, and reading past them is not the same as rejecting them.
    const req = try parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2;name=value\r\nhi\r\n0\r\n\r\n",
    );

    try testing.expect(req.chunked);
}

test "chunked: a chunk that does not end in CRLF is malformed" {
    try testing.expectError(error.InvalidChunk, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhiXX0\r\n\r\n",
    ));
}

test "chunked: a size that is not hex is malformed" {
    try testing.expectError(error.InvalidChunk, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nhi\r\n0\r\n\r\n",
    ));
    try testing.expectError(error.InvalidChunk, parse(
        "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n\r\nhi\r\n0\r\n\r\n",
    ));
}

test "chunkSize: large hexadecimal numerals do not wrap" {
    // RFC 9112 7.1: recipients MUST anticipate potentially large hexadecimal
    // numerals and prevent parsing errors from overflow or precision loss. A
    // size that cannot be represented is a rejection, not a smaller number.
    try testing.expectEqual(@as(usize, 0xFFFF), try chunkSize("ffff"));
    try testing.expectEqual(@as(usize, 0xABC), try chunkSize("AbC"));

    try testing.expectError(error.InvalidChunk, chunkSize("FFFFFFFFFFFFFFFFF"));
    try testing.expectError(error.InvalidChunk, chunkSize("10000000000000000"));
}

test "decodeChunked: chunks are joined, framing is dropped" {
    var out: [64]u8 = undefined;
    const n = try decodeChunked("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n", &out);

    try testing.expectEqualStrings("hello world", out[0..n]);
}

test "decodeChunked: an empty body decodes to nothing" {
    var out: [8]u8 = undefined;

    try testing.expectEqual(@as(usize, 0), try decodeChunked("0\r\n\r\n", &out));
}

test "decodeChunked: extensions and trailers do not reach the content" {
    var out: [64]u8 = undefined;
    const n = try decodeChunked("2;a=b\r\nhi\r\n0\r\nX-T: v\r\n\r\n", &out);

    try testing.expectEqualStrings("hi", out[0..n]);
}

test "decodeChunked: a body larger than the destination is refused" {
    var out: [2]u8 = undefined;

    try testing.expectError(error.InvalidChunk, decodeChunked("5\r\nhello\r\n0\r\n\r\n", &out));
}

test "decodeChunked: an unfinished body is incomplete, not invalid" {
    var out: [64]u8 = undefined;

    try testing.expectError(error.Incomplete, decodeChunked("5\r\nhello\r\n", &out));
}

test "host: a value that is not a host is rejected" {
    // RFC 9112 3.2 puts an invalid Host value beside a missing and a
    // duplicated one: all three are 400. The value was not being read at all.
    for ([_][]const u8{ "a b", "x/y", "x:abc", "x y:80", "a@b", "x?y" }) |value| {
        var buf: [96]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{value});

        try testing.expectError(error.InvalidHost, parse(msg));
    }
}

test "host: an empty value is not a host" {
    try testing.expectError(error.InvalidHost, parse("GET / HTTP/1.1\r\nHost:\r\n\r\n"));
    try testing.expectError(error.InvalidHost, parse("GET / HTTP/1.1\r\nHost:  \r\n\r\n"));
}

test "host: reg-name, port and IP-literal are hosts" {
    for ([_][]const u8{
        "example.com",
        "example.com:8080",
        "localhost",
        "127.0.0.1:80",
        "x",
        "a-b_c~d",
        "example.com:", // port = *DIGIT, so an empty port is syntax
        "[::1]",
        "[::1]:8080",
        "[2001:db8::1]",
    }) |value| {
        var buf: [96]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{value});
        const req = try parse(msg);

        try testing.expectEqualStrings(value, req.host);
    }
}

test "host: a bracket that never closes is not a host" {
    try testing.expectError(error.InvalidHost, parse("GET / HTTP/1.1\r\nHost: [::1\r\n\r\n"));
    try testing.expectError(error.InvalidHost, parse("GET / HTTP/1.1\r\nHost: []\r\n\r\n"));
    try testing.expectError(error.InvalidHost, parse("GET / HTTP/1.1\r\nHost: [::1]x\r\n\r\n"));
}

test "host: the absolute-form still overrides an otherwise valid field" {
    // The field must be present and well formed; the value that is used comes
    // from the target.
    const req = try parse("GET http://example.com/ HTTP/1.1\r\nHost: elsewhere\r\n\r\n");

    try testing.expectEqualStrings("example.com", req.host);
}
