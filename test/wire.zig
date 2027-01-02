// responsibility:
//   proves on a socket every answer the server gives -- each status, each
//   rejection reason, each media type -- against a server it starts
//
// guarantees:
//   - drives the kernel directly, as the server does: bytes are sent as
//     written, a bare LF or a NUL with no shell to escape them
//   - Coverage reads the Status enum, the media table and the parser's error
//     sets from the source, and fails if one reaches the wire unproven
//   - the server runs in its own process group, reaped on exit
//
// non-goals:
//   - no unit assertions: src/ defines the syntax, this defines the answer
//   - no shell, no nc, no curl

const std = @import("std");
const linux = std.os.linux;

const fragile = @import("fragile");
const parser = fragile.parser;
const rejection = fragile.rejection;
const date = fragile.date;

const Status = fragile.Status;
const MediaType = fragile.MediaType;

const PORT: u16 = 8080;
const ROOT = "/tmp/fragile-wire-root";

// ---- syscalls -------------------------------------------------------------
// std.posix moved behind std.Io in this compiler; the server answers that by
// calling the kernel directly, and so does its proof.

fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

fn connectClient() !i32 {
    const s = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (!ok(s)) return error.Socket;
    const fd: i32 = @intCast(s);
    errdefer _ = linux.close(fd);

    var addr = linux.sockaddr.in{
        .port = std.mem.nativeToBig(u16, PORT),
        .addr = 0x0100007f, // 127.0.0.1, network order
    };
    if (!ok(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) return error.Connect;

    // A receive timeout keeps a silent or stalled server from hanging the suite.
    var tv = linux.timeval{ .sec = 12, .usec = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(linux.timeval));
    return fd;
}

/// Open a connection, write `bytes`, read the whole reply until the peer closes
/// (every request carries Connection: close, or the deadline ends it).
fn exchange(bytes: []const u8) ![]u8 {
    const fd = try connectClient();
    defer _ = linux.close(fd);

    var off: usize = 0;
    while (off < bytes.len) {
        const w = linux.write(fd, bytes.ptr + off, bytes.len - off);
        if (!ok(w)) break;
        off += w;
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(S.alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const r = linux.read(fd, &chunk, chunk.len);
        if (!ok(r) or r == 0) break; // EAGAIN (timeout), reset, or EOF
        try buf.appendSlice(S.alloc, chunk[0..r]);
    }
    return buf.toOwnedSlice(S.alloc);
}

// ---- response parsing -----------------------------------------------------

fn codeOf(line: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, line, "HTTP/")) return null;
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = line[sp + 1 ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..end], 10) catch null;
}

fn firstStatus(resp: []const u8) u16 {
    var it = std.mem.splitSequence(u8, resp, "\r\n");
    while (it.next()) |line| {
        if (codeOf(line)) |c| return c;
    }
    return 0;
}

fn allStatuses(resp: []const u8, out: *std.ArrayList(u16)) !void {
    // Split on LF, not CRLF: a served body may end in a bare LF, gluing the
    // next response's status line to it under a CRLF split.
    var it = std.mem.splitScalar(u8, resp, '\n');
    while (it.next()) |raw| {
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (codeOf(line)) |c| try out.append(S.alloc, c);
    }
}

/// Case-insensitive header lookup, trimmed of surrounding space.
fn headerValue(resp: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, resp, "\r\n");
    _ = it.next(); // status line
    while (it.next()) |line| {
        if (line.len == 0) break; // end of headers
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn contentType(resp: []const u8) []const u8 {
    return headerValue(resp, "content-type") orelse "";
}

/// How many header lines equal `want` exactly (for Connection and Allow).
fn headerLineCount(resp: []const u8, want: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, resp, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.eql(u8, line, want)) n += 1;
    }
    return n;
}

fn bodyOf(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

// ---- harness state --------------------------------------------------------

const State = struct {
    alloc: std.mem.Allocator,
    pass: usize = 0,
    fail: usize = 0,
    seen_status: std.AutoHashMap(u16, void),
    seen_media: std.StringHashMap(void),
};

var S: State = undefined;

fn report(name: []const u8, pass: bool) void {
    if (pass) {
        S.pass += 1;
        std.debug.print("  [PASS] {s}\n", .{name});
    } else {
        S.fail += 1;
        std.debug.print("  [FAIL] {s}\n", .{name});
    }
}

/// Send raw bytes; assert the first status; record it for Coverage.
fn checkStatus(name: []const u8, bytes: []const u8, expected: u16) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    const got = firstStatus(resp);
    S.seen_status.put(got, {}) catch {};
    if (got != expected) std.debug.print("    expected {d}, got {d}\n", .{ expected, got });
    report(name, got == expected);
}

fn req(method: []const u8, path: []const u8) []const u8 {
    return std.fmt.allocPrint(
        S.alloc,
        "{s} {s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        .{ method, path },
    ) catch unreachable;
}

fn checkMethod(name: []const u8, method: []const u8, path: []const u8, expected: u16) void {
    const bytes = req(method, path);
    defer S.alloc.free(bytes);
    checkStatus(name, bytes, expected);
}

/// GET a path; assert its Content-Type; record the type for Coverage.
fn checkServed(name: []const u8, path: []const u8, expected: []const u8) void {
    const bytes = req("GET", path);
    defer S.alloc.free(bytes);
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    const got = contentType(resp);
    if (got.len > 0) { // the key must outlive `resp`
        const key = S.alloc.dupe(u8, got) catch return report(name, false);
        S.seen_media.put(key, {}) catch {};
    }
    report(name, std.mem.eql(u8, got, expected));
}

fn checkCount(name: []const u8, bytes: []const u8, want_line: []const u8, expected: usize) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    report(name, headerLineCount(resp, want_line) == expected);
}

fn checkSeq(name: []const u8, bytes: []const u8, expected: []const u16) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    var got: std.ArrayList(u16) = .empty;
    defer got.deinit(S.alloc);
    allStatuses(resp, &got) catch return report(name, false);
    for (got.items) |c| S.seen_status.put(c, {}) catch {};
    report(name, std.mem.eql(u16, got.items, expected));
}

/// A connection that is owed nothing: the reply must be empty.
fn checkEmpty(name: []const u8, bytes: []const u8) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    report(name, resp.len == 0);
}

fn checkBody(name: []const u8, path: []const u8, needle: []const u8) void {
    const bytes = req("GET", path);
    defer S.alloc.free(bytes);
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    report(name, std.mem.indexOf(u8, bodyOf(resp), needle) != null);
}

/// RFC 9110 6.6.1: a Date of the IMF-fixdate shape, fixed width, GMT.
fn validDate(v: []const u8) bool {
    if (v.len != 29) return false;
    const days = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var day_ok = false;
    for (days) |d| if (std.mem.eql(u8, v[0..3], d)) {
        day_ok = true;
    };
    var mon_ok = false;
    for (months) |m| if (std.mem.eql(u8, v[8..11], m)) {
        mon_ok = true;
    };
    return day_ok and mon_ok and
        std.mem.eql(u8, v[3..5], ", ") and v[7] == ' ' and v[11] == ' ' and
        v[16] == ' ' and v[19] == ':' and v[22] == ':' and std.mem.eql(u8, v[25..29], " GMT");
}

fn checkDate(name: []const u8, bytes: []const u8) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    const v = headerValue(resp, "date") orelse return report(name, false);
    report(name, validDate(v));
}

/// The Date agrees with the clock, to the minute. Computed with the server's
/// own formatter so the comparison is against what it should have written.
fn checkDateAgrees(name: []const u8, bytes: []const u8) void {
    const resp = exchange(bytes) catch return report(name, false);
    defer S.alloc.free(resp);
    const v = headerValue(resp, "date") orelse return report(name, false);

    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.REALTIME, &ts);
    var expected: [date.len]u8 = undefined;
    date.write(&expected, @intCast(ts.sec));

    // Compare through the minute (first 22 bytes), so a second's drift is fine.
    report(name, v.len >= 22 and std.mem.eql(u8, v[0..22], expected[0..22]));
}

// ---- sections (the suite) -------------------------------------------------

fn sectionMethods() void {
    std.debug.print("\n=== Implemented Methods ===\n", .{});
    checkMethod("GET", "GET", "/", 200);
    checkMethod("HEAD", "HEAD", "/", 200);
}

fn sectionResource() void {
    std.debug.print("\n=== Resource (404) ===\n", .{});
    checkMethod("missing file", "GET", "/nope", 404);
    checkMethod("missing file via HEAD", "HEAD", "/nope", 404);
}

fn sectionMediaTypes() void {
    std.debug.print("\n=== Media Types ===\n", .{});
    checkServed("html", "/", "text/html; charset=utf-8");
    checkServed("css", "/smoke.css", "text/css; charset=utf-8");
    checkServed("js", "/smoke.js", "text/javascript; charset=utf-8");
    checkServed("json", "/smoke.json", "application/json");
    checkServed("txt", "/smoke.txt", "text/plain; charset=utf-8");
    checkServed("svg", "/smoke.svg", "image/svg+xml");
    checkServed("png", "/smoke.png", "image/png");
    checkServed("jpeg", "/smoke.jpeg", "image/jpeg");
    checkServed("jpg", "/smoke.jpg", "image/jpeg");
    checkServed("ico", "/smoke.ico", "image/x-icon");
    checkServed("woff2", "/smoke.woff2", "font/woff2");
}

fn sectionPath() void {
    std.debug.print("\n=== Path ===\n", .{});
    checkStatus("traversal", "GET /../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("traversal, nested", "GET /a/../../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("traversal, doubled", "GET /....//etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("traversal, encoded", "GET /%2e%2e/etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("traversal, encoded sep", "GET /..%2Fetc%2Fpasswd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("absolute escape", "GET //etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("NUL in path", "GET /a\x00b.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("dot segment is not traversal", "GET /./index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkMethod("symlink not followed", "GET", "/smoke-link.txt", 404);
    checkMethod("regular file still served", "GET", "/smoke-real.txt", 200);
}

fn sectionRepresentation() void {
    std.debug.print("\n=== Representation ===\n", .{});
    checkServed("html declares its type", "/", "text/html; charset=utf-8");
    checkServed("unnamed extension not served has no type", "/smoke.unknown", "");
    checkMethod("unnamed extension not served", "GET", "/smoke.unknown", 404);
    checkMethod("no extension not served", "GET", "/smoke-noext", 404);
    checkServed("rejection declares no type", "/nope", "");
}

fn sectionDate() void {
    std.debug.print("\n=== Date ===\n", .{});
    checkDate("200 carries a Date", "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    checkDate("400 carries a Date", "GET / HTTP/1.1\r\n\r\n");
    checkDate("404 carries a Date", "GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    checkDateAgrees("Date agrees with the clock", "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
}

fn sectionConnection() void {
    std.debug.print("\n=== Connection ===\n", .{});
    checkCount("close honoured", "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", "Connection: close", 1);
    checkCount("close in a list honoured", "GET / HTTP/1.1\r\nHost: x\r\nConnection: keep-alive, close\r\n\r\n", "Connection: close", 1);
    checkCount("close is matched whole", "GET / HTTP/1.1\r\nHost: x\r\nConnection: closely\r\nContent-Length: 0\r\n\r\n", "Connection: close", 0);
    checkStatus("signed Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: +0\r\nConnection: close\r\n\r\n", 400);
    checkStatus("non-digit Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0x10\r\nConnection: close\r\n\r\n", 400);
}

fn sectionUnimplemented() void {
    std.debug.print("\n=== Unimplemented Methods (405) ===\n", .{});
    checkMethod("POST", "POST", "/", 405);
    checkMethod("PUT", "PUT", "/", 405);
    checkMethod("DELETE", "DELETE", "/", 405);
    checkMethod("OPTIONS", "OPTIONS", "/", 405);
    checkStatus("CONNECT", "CONNECT / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 405);
    checkStatus("TRACE", "TRACE / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 405);
    checkCount("405 carries Allow", "POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", "Allow: GET, HEAD", 1);
    checkStatus("405 only where a resource is", "POST /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("the server is not a resource", "OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 405);
    checkCount("200 carries no Allow", "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", "Allow: GET, HEAD", 0);
    checkStatus("obs-text is opaque", "GET / HTTP/1.1\r\nHost: x\r\nX-Note: caf\xc3\xa9\r\nConnection: close\r\n\r\n", 200);
}

fn sectionInvalidMethods() void {
    std.debug.print("\n=== Invalid Methods (501) ===\n", .{});
    checkStatus("lowercase method", "get / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 501);
    checkStatus("unknown method", "INVALID / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 501);
}

fn sectionProtocol() void {
    std.debug.print("\n=== Protocol ===\n", .{});
    checkStatus("HTTP/1.0 rejected", "GET / HTTP/1.0\r\nHost: x\r\nConnection: close\r\n\r\n", 505);
    checkStatus("HTTP/2.0 unsupported", "GET / HTTP/2.0\r\nHost: x\r\nConnection: close\r\n\r\n", 505);
    checkStatus("HTTP/2 is malformed", "GET / HTTP/2\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("HTTP/1.11 is malformed", "GET / HTTP/1.11\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("lowercase scheme name", "GET / http/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
}

fn sectionHost() void {
    std.debug.print("\n=== Host Header (400) ===\n", .{});
    checkStatus("missing Host", "GET / HTTP/1.1\r\nConnection: close\r\n\r\n", 400);
    checkStatus("duplicate Host", "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n", 400);
    checkStatus("Host with a space", "GET / HTTP/1.1\r\nHost: a b\r\nConnection: close\r\n\r\n", 400);
    checkStatus("Host with a path", "GET / HTTP/1.1\r\nHost: x/y\r\nConnection: close\r\n\r\n", 400);
    checkStatus("Host with a bad port", "GET / HTTP/1.1\r\nHost: x:abc\r\nConnection: close\r\n\r\n", 400);
    checkStatus("empty Host", "GET / HTTP/1.1\r\nHost:\r\nConnection: close\r\n\r\n", 400);
    checkStatus("Host with a port", "GET / HTTP/1.1\r\nHost: x:8080\r\nConnection: close\r\n\r\n", 200);
    checkStatus("Host as an IP-literal", "GET / HTTP/1.1\r\nHost: [::1]:8080\r\nConnection: close\r\n\r\n", 200);
}

fn sectionContentLength() void {
    std.debug.print("\n=== Content-Length (400) ===\n", .{});
    checkStatus("valid Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nConnection: close\r\n\r\ntest", 405);
    checkStatus("duplicate Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 400);
    checkStatus("invalid Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\nConnection: close\r\n\r\n", 400);
}

fn sectionTransferEncoding() void {
    std.debug.print("\n=== Transfer-Encoding ===\n", .{});
    checkStatus("TE beside Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nhello", 400);
}

fn sectionChunked() void {
    std.debug.print("\n=== Chunked ===\n", .{});
    checkStatus("chunked is read", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n", 405);
    checkStatus("chunked with a trailer", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nhi\r\n0\r\nX-T: v\r\n\r\n", 405);
    checkStatus("chunk extensions", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2;a=b\r\nhi\r\n0\r\n\r\n", 405);
    checkStatus("chunked not final", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\nConnection: close\r\n\r\n", 400);
    checkStatus("a coding that is not chunked", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\nConnection: close\r\n\r\n", 400);
    checkStatus("a coding under chunked", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n0\r\n\r\n", 501);
    checkStatus("chunked takes no parameters", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked;q=1\r\nConnection: close\r\n\r\n0\r\n\r\n", 400);
    checkStatus("a chunk size that is not hex", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nzz\r\nhi\r\n0\r\n\r\n", 400);
    checkStatus("a chunk not ended by CRLF", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nhiXX0\r\n\r\n", 400);
    checkSeq("a message after a chunked one", "POST /a HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 404, 200 });
}

fn sectionHeaderFieldSyntax() void {
    std.debug.print("\n=== Header Field Syntax ===\n", .{});
    checkStatus("space in field-name", "GET / HTTP/1.1\r\nHost: x\r\nX Bad: v\r\nConnection: close\r\n\r\n", 400);
    checkStatus("control char in field-name", "GET / HTTP/1.1\r\nHost: x\r\nX-\x01Bad: v\r\nConnection: close\r\n\r\n", 400);
    checkStatus("control char in field-value", "GET / HTTP/1.1\r\nHost: x\r\nX-Bad: a\x01b\r\nConnection: close\r\n\r\n", 400);
    checkStatus("no space after colon is valid", "GET / HTTP/1.1\r\nHost:x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("tab after colon is valid", "GET / HTTP/1.1\r\nHost:\tx\r\nConnection: close\r\n\r\n", 200);
    checkStatus("trailing OWS is trimmed", "GET / HTTP/1.1\r\nHost: x  \r\nConnection: close\r\n\r\n", 200);
}

fn sectionLineEndings() void {
    std.debug.print("\n=== Line Endings (400) ===\n", .{});
    checkStatus("bare LF throughout", "GET / HTTP/1.1\nHost: x\nConnection: close\n\n", 400);
    checkStatus("one bare LF among CRLFs", "GET / HTTP/1.1\r\nHost: x\nConnection: close\r\n\r\n", 400);
}

fn sectionFieldName() void {
    std.debug.print("\n=== Field Name (400) ===\n", .{});
    checkStatus("parenthesis in field-name", "GET / HTTP/1.1\r\nHost: x\r\nX(Bad): v\r\nConnection: close\r\n\r\n", 400);
    checkStatus("at sign in field-name", "GET / HTTP/1.1\r\nHost: x\r\nX@Bad: v\r\nConnection: close\r\n\r\n", 400);
    checkStatus("comma in field-name", "GET / HTTP/1.1\r\nHost: x\r\nX,Bad: v\r\nConnection: close\r\n\r\n", 400);
    checkStatus("tchar field-name accepted", "GET / HTTP/1.1\r\nHost: x\r\nX-Ok_1.2: v\r\nConnection: close\r\n\r\n", 200);
}

fn sectionLineFolding() void {
    std.debug.print("\n=== Line Folding (400) ===\n", .{});
    checkStatus("SP folding rejected", "GET / HTTP/1.1\r\nHost: x\r\nX-Test: a\r\nConnection: close\r\n continued\r\n\r\n", 400);
    checkStatus("HTAB folding rejected", "GET / HTTP/1.1\r\nHost: x\r\nX-Test: a\r\nConnection: close\r\n\tcontinued\r\n\r\n", 400);
}

fn sectionRequestLine() void {
    std.debug.print("\n=== Request Line (400) ===\n", .{});
    checkStatus("double SP after method", "GET  / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("double SP before proto", "GET /  HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("request line of one word", "GET\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("request line of two words", "GET /\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("empty line before it", "\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("path without leading slash", "GET foo HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("control char in path", "GET /a\x01b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
}

fn sectionFraming() void {
    std.debug.print("\n=== Framing ===\n", .{});
    checkSeq("pipelined pair", "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 200, 404 });
    checkSeq("pipelined pair, with Content-Length", "GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 200, 404 });
    checkSeq("responses follow request order", "GET /nope HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 404, 200 });
    checkSeq("three in one segment", "GET /a.html HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\nGET /b.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 404, 200, 404 });
    checkSeq("a body is not the request after it", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhiGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &.{ 405, 404 });
    checkSeq("trailing bytes do not reject the first", "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\n\r\n", &.{ 200, 400 });
}

fn sectionRequestTarget() void {
    std.debug.print("\n=== Request Target ===\n", .{});
    checkStatus("query does not hide the file", "GET /index.html?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("query on the root", "GET /?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("empty query", "GET /index.html? HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkServed("query does not hide the type", "/index.html?v=1", "text/html; charset=utf-8");
    checkStatus("query does not open traversal", "GET /../etc/passwd?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("absolute-form served", "GET http://x/index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("absolute-form, no path", "GET http://x HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("absolute-form, https scheme", "GET https://x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("unknown scheme rejected", "GET ftp://x/a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("absolute-form needs a host", "GET http:///a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("absolute-form, no traversal", "GET http://x/../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("origin-form may hold a URL", "GET /r?to=http://x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 404);
    checkStatus("authority may carry a port", "GET http://x:8080/index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("a query ends the authority", "GET http://x?q=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 200);
    checkStatus("userinfo rejected", "GET http://u@x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("fragment rejected", "GET /index.html#top HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("asterisk-form on OPTIONS", "OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 405);
    checkStatus("asterisk-form on GET", "GET * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 400);
    checkStatus("authority-form on CONNECT", "CONNECT x:443 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 405);
}

fn sectionOversized() void {
    std.debug.print("\n=== Oversized Input ===\n", .{});
    const pad = S.alloc.alloc(u8, 5000) catch return;
    defer S.alloc.free(pad);
    @memset(pad, 'a');

    const line = std.fmt.allocPrint(S.alloc, "GET /{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{pad}) catch return;
    defer S.alloc.free(line);
    checkStatus("long request line", line, 414);

    const hdr = std.fmt.allocPrint(S.alloc, "GET / HTTP/1.1\r\nHost: x\r\nX-Pad: {s}\r\n\r\n", .{pad}) catch return;
    defer S.alloc.free(hdr);
    checkStatus("large header block", hdr, 431);

    const body = std.fmt.allocPrint(S.alloc, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999\r\n\r\n{s}", .{pad}) catch return;
    defer S.alloc.free(body);
    checkStatus("large body", body, 413);
}

fn sectionDeadline() void {
    std.debug.print("\n=== Deadline ===\n", .{});
    // A request begun and never finished is incomplete input, and is answered.
    checkStatus("incomplete request", "GET / HTTP/1.1\r\n", 408);
    // A connection that asked for nothing is owed nothing.
    checkEmpty("silent connection", "");
}

fn sectionResponseBody() void {
    std.debug.print("\n=== Response Body ===\n", .{});
    checkBody("body contains html", "/", "<!doctype html>");
}

// ---- coverage -------------------------------------------------------------
// The claims above are checked against the source, not trusted. A status the
// server can serialize, a reason the parser can return, or a media type it can
// name that nobody proved on the wire shows up here as what is missing.

fn sectionCoverage() void {
    std.debug.print("\n=== Coverage ===\n", .{});

    // Every status enum value appeared on the wire.
    var missing_status = false;
    inline for (@typeInfo(Status).@"enum".field_values) |val| {
        if (!S.seen_status.contains(@intCast(val))) {
            std.debug.print("    unproven status: {d}\n", .{val});
            missing_status = true;
        }
    }
    report("every status is proven on the wire", !missing_status);

    // Every rejection reason maps to a status, and that status was proven.
    var missing_reason = false;
    inline for (@typeInfo(parser.http1.Error).error_set.error_names.?) |name| {
        const err = @field(parser.http1.Error, name);
        if (rejection.statusOf(err)) |st| {
            if (!S.seen_status.contains(@backingInt(st))) {
                std.debug.print("    unproven reason: {s}\n", .{name});
                missing_reason = true;
            }
        }
    }
    inline for (@typeInfo(parser.http1.Overflow).error_set.error_names.?) |name| {
        const err = @field(parser.http1.Overflow, name);
        if (!S.seen_status.contains(@backingInt(rejection.statusOfOverflow(err)))) {
            std.debug.print("    unproven overflow: {s}\n", .{name});
            missing_reason = true;
        }
    }
    report("every rejection reason is accounted for", !missing_reason);

    // Every media type the table can name was served.
    var missing_media = false;
    inline for (@typeInfo(MediaType).@"enum".field_values) |val| {
        const v: MediaType = @fromBackingInt(@intCast(val));
        if (!S.seen_media.contains(v.name())) {
            std.debug.print("    unproven media: {s}\n", .{v.name()});
            missing_media = true;
        }
    }
    report("every media type is proven on the wire", !missing_media);
}

// ---- docroot fixtures -----------------------------------------------------

fn openRoot() !i32 {
    _ = linux.mkdirat(linux.AT.FDCWD, ROOT, 0o755); // EEXIST is fine
    const d = linux.openat(linux.AT.FDCWD, ROOT, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (!ok(d)) return error.OpenRoot;
    return @intCast(d);
}

fn writeAt(dirfd: i32, name: [*:0]const u8, data: []const u8) void {
    const f = linux.openat(dirfd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (!ok(f)) return;
    const fd: i32 = @intCast(f);
    defer _ = linux.close(fd);
    _ = linux.write(fd, data.ptr, data.len);
}

fn setupRoot() !void {
    const dirfd = try openRoot();
    defer _ = linux.close(dirfd);

    writeAt(dirfd, "index.html", "<!doctype html>\n<title>x</title>\n");
    inline for (.{ "css", "js", "json", "txt", "svg", "png", "jpeg", "jpg", "ico", "woff2" }) |e|
        writeAt(dirfd, "smoke." ++ e, "x\n");
    writeAt(dirfd, "smoke.unknown", "x\n");
    writeAt(dirfd, "smoke-noext", "x\n");
    writeAt(dirfd, "smoke-real.txt", "real\n");

    _ = linux.unlinkat(dirfd, "smoke-link.txt", 0);
    _ = linux.symlinkat("/etc/hostname", dirfd, "smoke-link.txt");
}

// ---- server lifecycle -----------------------------------------------------

fn spawnServer() !linux.pid_t {
    const rc = linux.fork();
    if (!ok(rc)) return error.Fork;
    const pid: linux.pid_t = @intCast(rc);

    if (pid == 0) {
        // Detach into its own process group and drop the harness's stdout, so
        // the forked workers neither hold the pipe this suite writes to nor
        // outlive the group kill below.
        const dn = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (ok(dn)) {
            const nfd: i32 = @intCast(dn);
            _ = linux.dup2(nfd, 0);
            _ = linux.dup2(nfd, 1);
            _ = linux.dup2(nfd, 2);
        }
        _ = linux.setsid();

        // The server reads only FRAGILE_ROOT from its environment.
        var argv = [_:null]?[*:0]const u8{"./zig-out/bin/fragile"};
        var envp = [_:null]?[*:0]const u8{"FRAGILE_ROOT=" ++ ROOT};
        _ = linux.execve("./zig-out/bin/fragile", &argv, &envp);
        std.process.exit(127);
    }

    // Wait for a worker to be listening.
    var tries: usize = 0;
    while (tries < 300) : (tries += 1) {
        if (connectClient()) |fd| {
            _ = linux.close(fd);
            return pid;
        } else |_| {
            var ts = linux.timespec{ .sec = 0, .nsec = 10_000_000 };
            _ = linux.nanosleep(&ts, null);
        }
    }
    return error.ServerNeverListened;
}

// ---- main -----------------------------------------------------------------

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    S = .{
        .alloc = alloc,
        .seen_status = std.AutoHashMap(u16, void).init(alloc),
        .seen_media = std.StringHashMap(void).init(alloc),
    };

    try setupRoot();
    const pid = try spawnServer();
    // The server is its own process group (setsid in the child); the negative
    // pid kills the parent and every worker it forked.
    defer _ = linux.kill(-pid, linux.SIG.KILL);

    sectionMethods();
    sectionResource();
    sectionMediaTypes();
    sectionPath();
    sectionRepresentation();
    sectionDate();
    sectionConnection();
    sectionUnimplemented();
    sectionInvalidMethods();
    sectionProtocol();
    sectionHost();
    sectionContentLength();
    sectionTransferEncoding();
    sectionChunked();
    sectionHeaderFieldSyntax();
    sectionLineEndings();
    sectionFieldName();
    sectionLineFolding();
    sectionRequestLine();
    sectionFraming();
    sectionRequestTarget();
    sectionOversized();
    sectionDeadline();
    sectionResponseBody();
    sectionCoverage();

    std.debug.print("\n=== Summary ===\n  Passed: {d}\n  Failed: {d}\n", .{ S.pass, S.fail });
    if (S.fail > 0) std.process.exit(1);
}
