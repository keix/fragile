// responsibility:
//   advance connection state for writable events
//
// guarantees:
//   - reads connection state, advances it
//   - returns intent: keep driving, rearm for next request, or close
//   - does not touch epoll
//   - does not enforce policy (keep-alive limits live in the loop)
//
// non-goals:
//   - no I/O scheduling
//   - no protocol logic

const Connection = @import("connection.zig").Connection;

pub const Step = enum {
    /// More to write. Call again.
    again,
    /// Response complete, connection reused. The loop arms for the next read.
    rearm_read,
    /// Response complete, connection ends. The loop decides what ending costs:
    /// it drains before closing so the answer is not destroyed by the close.
    close,
};

/// Advance the writing state by one writev.
/// On header+body completion, transitions to sending_file when a file body
/// remains, otherwise finishes the response.
pub fn driveWrite(conn: *Connection) !Step {
    const before_header = conn.out.header_pos;
    const before_body = conn.out.body_pos;

    if (try conn.writev()) {
        if (conn.hasFileBody()) {
            conn.state = .sending_file;
            return .again;
        }
        return finishResponse(conn);
    }

    // Not reachable through a stream socket: writev either moves bytes or
    // reports EAGAIN. It is kept because handleWritable loops on .again, and a
    // writev that somehow reported neither would spin there forever. A guard
    // against a hang, not a rejection reason -- which is why it has no test.
    if (conn.out.header_pos == before_header and conn.out.body_pos == before_body) {
        return error.NoProgress;
    }
    return .again;
}

/// Advance the sending_file state by one sendfile.
pub fn driveSendFile(conn: *Connection) !Step {
    if (try conn.sendFile()) {
        conn.file.close();
        return finishResponse(conn);
    }
    return .again;
}

/// Response complete. Reset for keep-alive or signal close.
fn finishResponse(conn: *Connection) Step {
    if (conn.keep_alive) {
        conn.reset();
        return .rearm_read;
    }
    return .close;
}

// =============================================================================
// Tests
// =============================================================================
//
// The driver moves bytes, so these tests give it real descriptors: a socketpair
// for the connection and an anonymous file for the sendfile path. Nothing here
// touches the filesystem or the network.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

const State = @import("connection.zig").State;
const errno = @import("../net/sys/errno.zig");
const sys_fd = @import("../net/sys/fd.zig");

/// A connected pair of non-blocking sockets: [ours, theirs].
fn socketPair() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;

    try errno.expect(linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK,
        0,
        &fds,
    ));

    return fds;
}

/// An anonymous file holding `contents`, positioned at the start.
fn memFile(contents: []const u8) !linux.fd_t {
    const fd = try errno.checkFd(linux.memfd_create("fragile-test", 0));

    var written: usize = 0;
    while (written < contents.len) {
        written += try errno.check(linux.pwrite(
            fd,
            contents[written..].ptr,
            contents.len - written,
            @intCast(written),
        ));
    }

    return fd;
}

/// Larger than any socket send buffer, so one writev cannot drain it.
/// In .rodata, not on the test stack.
const filler: [1 << 20]u8 = @splat("x"[0]);

/// A connection with a header and body staged, ready to be driven.
fn staged(fd: linux.fd_t, header: []const u8, body: []const u8) Connection {
    var conn = Connection.init(fd, 0);

    @memcpy(conn.out.header_buf[0..header.len], header);
    conn.out.header_len = header.len;
    conn.out.body_slice = body;
    conn.state = .writing;

    return conn;
}

test "driveWrite: a finished response on a reused connection rearms for read" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    var conn = staged(fds[0], "HEADER", "BODY");
    conn.keep_alive = true;

    // The request that is being answered occupied the whole buffer, so
    // nothing follows it.
    conn.read_pos = 7;
    conn.message_len = 7;

    try testing.expectEqual(Step.rearm_read, try driveWrite(&conn));

    // finishResponse resets: reading again, response state cleared, and the
    // buffer holding only what the finished message did not consume.
    try testing.expectEqual(State.reading, conn.state);
    try testing.expectEqual(@as(usize, 0), conn.read_pos);
    try testing.expect(conn.out.done());
}

test "driveWrite: a finished response on a closing connection asks to close" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    var conn = staged(fds[0], "HEADER", "BODY");
    conn.keep_alive = false;

    // .close is the intent only. The loop turns it into drain-then-close, and
    // the driver neither knows nor may know that.
    try testing.expectEqual(Step.close, try driveWrite(&conn));
    try testing.expectEqual(State.writing, conn.state);
}

test "driveWrite: header and body reach the peer, in that order" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    var conn = staged(fds[0], "HTTP/1.1 200 OK\r\n\r\n", "hello");
    conn.keep_alive = false;

    _ = try driveWrite(&conn);

    var buf: [64]u8 = undefined;
    const n = try sys_fd.read(fds[1], &buf);

    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\n\r\nhello", buf[0..n]);
}

test "driveWrite: a file body hands over to sending_file" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    const file = try memFile("file body");
    var conn = staged(fds[0], "HEADER", "");
    conn.file = .{ .fd = file, .size = 9, .sent = 0, .owned = true };

    // The header is written, then the body is someone else's job.
    try testing.expectEqual(Step.again, try driveWrite(&conn));
    try testing.expectEqual(State.sending_file, conn.state);
    try testing.expect(conn.file.active());
}

test "driveWrite: a partial write asks to be called again" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    // The peer is not reading, so the send buffer fills.
    var conn = staged(fds[0], "H", &filler);
    conn.keep_alive = false;

    try testing.expectEqual(Step.again, try driveWrite(&conn));

    // Progress was made, and there is more to send.
    try testing.expect(conn.out.body_pos > 0);
    try testing.expect(!conn.out.done());
}

test "driveWrite: a full send buffer is WouldBlock, not an error" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    var conn = staged(fds[0], "H", &filler);

    // Drive until the socket refuses more. The loop arms for EPOLLOUT here.
    var steps: usize = 0;
    while (steps < 64) : (steps += 1) {
        const step = driveWrite(&conn) catch |err| {
            try testing.expectEqual(error.WouldBlock, err);
            return;
        };
        if (step != .again) break;
    }

    return error.ExpectedWouldBlock;
}

test "driveSendFile: sends the file, closes it, and finishes the response" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    const body = "file body";
    const file = try memFile(body);

    var conn = Connection.init(fds[0], 0);
    conn.state = .sending_file;
    conn.keep_alive = false;
    conn.file = .{ .fd = file, .size = body.len, .sent = 0, .owned = true };

    try testing.expectEqual(Step.close, try driveSendFile(&conn));

    // The descriptor is released by the driver, not leaked to the loop.
    try testing.expect(!conn.file.active());

    var buf: [64]u8 = undefined;
    const n = try sys_fd.read(fds[1], &buf);
    try testing.expectEqualStrings(body, buf[0..n]);
}

test "driveSendFile: an unfinished send asks to be called again" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    const body = "file body";
    const file = try memFile(body);
    defer sys_fd.close(file);

    var conn = Connection.init(fds[0], 0);
    conn.state = .sending_file;

    // Claim the file is longer than it is, so one sendfile cannot finish it.
    conn.file = .{ .fd = file, .size = body.len + 1, .sent = 0, .owned = false };

    try testing.expectEqual(Step.again, try driveSendFile(&conn));
    try testing.expect(conn.file.active());
}

test "finishResponse: keep-alive decides between rearm and close" {
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);
    defer sys_fd.close(fds[0]);

    var conn = Connection.init(fds[0], 0);

    conn.keep_alive = true;
    try testing.expectEqual(Step.rearm_read, finishResponse(&conn));

    conn.keep_alive = false;
    try testing.expectEqual(Step.close, finishResponse(&conn));
}

test "driveWrite: a reused connection keeps the message after the one it answered" {
    // The driver does not know what a message is, but it must not destroy one.
    const fds = try socketPair();
    defer sys_fd.close(fds[1]);

    var conn = staged(fds[0], "HEADER", "BODY");
    conn.keep_alive = true;

    @memcpy(conn.read_buf[0..11], "FIRSTSECOND");
    conn.read_pos = 11;
    conn.message_len = 5;

    try testing.expectEqual(Step.rearm_read, try driveWrite(&conn));
    try testing.expectEqualStrings("SECOND", conn.buffer());
}
