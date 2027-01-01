// responsibility:
//   holds connection state and buffers
//
// guarantees:
//   - explicit state transitions
//   - exposes state, does not decide
//
// non-goals:
//   - no protocol logic
//   - no parsing
//   - no HTTP knowledge

const std = @import("std");
const posix = std.posix;
const sys_fd = @import("../net/sys/fd.zig");

pub const State = enum {
    reading,
    writing,
    sending_file,
    draining,
};

// =============================================================================
// FileSend: file body send state
// =============================================================================

pub const FileSend = struct {
    fd: i32 = -1,
    size: usize = 0,
    sent: usize = 0,
    owned: bool = false,

    pub fn active(self: FileSend) bool {
        return self.fd >= 0;
    }

    pub fn remaining(self: FileSend) usize {
        return self.size - self.sent;
    }

    pub fn done(self: FileSend) bool {
        return self.sent >= self.size;
    }

    pub fn close(self: *FileSend) void {
        if (self.fd >= 0 and self.owned) {
            sys_fd.close(self.fd);
        }
        self.* = .{};
    }
};

// =============================================================================
// Outgoing: response write state
// =============================================================================

pub const Outgoing = struct {
    header_buf: [1024]u8 = undefined,
    header_len: usize = 0,
    header_pos: usize = 0,

    body_slice: []const u8 = &.{},
    body_pos: usize = 0,

    scratch: [SCRATCH_SIZE]u8 = undefined,

    pub const SCRATCH_SIZE = 8192;

    pub fn reset(self: *Outgoing) void {
        self.header_len = 0;
        self.header_pos = 0;
        self.body_slice = &.{};
        self.body_pos = 0;
    }

    pub fn headerRemaining(self: *const Outgoing) []const u8 {
        return self.header_buf[self.header_pos..self.header_len];
    }

    pub fn bodyRemaining(self: *const Outgoing) []const u8 {
        return self.body_slice[self.body_pos..];
    }

    pub fn done(self: *const Outgoing) bool {
        return self.header_pos >= self.header_len and self.body_pos >= self.body_slice.len;
    }
};

// =============================================================================
// Connection
// =============================================================================

pub const Connection = struct {
    fd: i32,
    state: State,

    read_buf: [4096]u8,
    read_pos: usize,

    keep_alive: bool,
    requests_served: usize,
    write_armed: bool,

    /// Monotonic milliseconds of the last event on this connection.
    /// The loop owns the clock; the connection only stores what it is told.
    last_active: u64,

    /// Bytes read and discarded while draining.
    drained: usize,

    /// Bytes occupied by the message currently being answered.
    ///
    /// The loop sets it from the parsed request; reset keeps whatever followed
    /// it. Like `last_active`, this is a number the connection is told, not one
    /// it works out: the length of a message is the parser's knowledge.
    message_len: usize,

    out: Outgoing,
    file: FileSend,

    pub fn init(fd: i32, now: u64) Connection {
        return .{
            .fd = fd,
            .state = .reading,
            .read_buf = undefined,
            .read_pos = 0,
            .keep_alive = true,
            .requests_served = 0,
            .write_armed = false,
            .last_active = now,
            .drained = 0,
            .message_len = 0,
            .out = .{},
            .file = .{},
        };
    }

    /// Reset for the next request (keep-alive).
    ///
    /// The buffer is compacted, not cleared. Bytes that arrived after the
    /// finished message are the next message: they were received, and
    /// discarding them would drop a request the server has already accepted.
    pub fn reset(self: *Connection) void {
        self.file.close();

        const consumed = @min(self.message_len, self.read_pos);
        const remaining = self.read_pos - consumed;

        if (remaining > 0) {
            // Regions overlap: the remainder moves toward the front.
            std.mem.copyForwards(
                u8,
                self.read_buf[0..remaining],
                self.read_buf[consumed..self.read_pos],
            );
        }

        self.read_pos = remaining;
        self.message_len = 0;
        self.write_armed = false;
        self.drained = 0;
        self.out.reset();
        self.state = .reading;
    }

    pub fn touch(self: *Connection, now: u64) void {
        self.last_active = now;
    }

    /// Milliseconds since the last event. Saturates rather than wrapping:
    /// the clock is monotonic, so a negative difference cannot occur.
    pub fn idleFor(self: *const Connection, now: u64) u64 {
        return now -| self.last_active;
    }

    /// Has this connection received any byte of the current request?
    /// Nothing received means nothing was asked, and nothing is owed.
    pub fn received(self: *const Connection) bool {
        return self.read_pos > 0;
    }

    /// No room remains in the read buffer.
    /// A message that is not complete here can never complete.
    pub fn atCapacity(self: *const Connection) bool {
        return self.read_pos >= self.read_buf.len;
    }

    pub fn read(self: *Connection) !usize {
        if (self.atCapacity()) {
            return error.BufferFull;
        }

        const n = try sys_fd.read(self.fd, self.read_buf[self.read_pos..]);
        self.read_pos += n;
        return n;
    }

    /// Half-close, then read and discard whatever is still arriving.
    ///
    /// Closing a socket with bytes unread in its receive queue makes the
    /// kernel send RST, and an RST discards what the peer has received but not
    /// yet read -- including the response just written. Draining first lets
    /// the close send FIN, so the answer survives.
    pub fn startDrain(self: *Connection) void {
        sys_fd.shutdownWrite(self.fd);
        self.drained = 0;
        self.state = .draining;
    }

    /// Read and discard. Returns 0 when the peer has closed its own side.
    pub fn drain(self: *Connection) !usize {
        const n = try sys_fd.read(self.fd, &self.read_buf);
        self.drained += n;
        return n;
    }

    /// Write header + body via writev (slice body only)
    pub fn writev(self: *Connection) !bool {
        const header_remaining = self.out.headerRemaining();
        const body_remaining = self.out.bodyRemaining();

        if (header_remaining.len == 0 and body_remaining.len == 0) return true;

        var iovecs: [2]posix.iovec_const = .{ undefined, undefined };
        var iov_count: usize = 0;

        if (header_remaining.len > 0) {
            iovecs[iov_count] = .{ .base = header_remaining.ptr, .len = header_remaining.len };
            iov_count += 1;
        }
        if (body_remaining.len > 0) {
            iovecs[iov_count] = .{ .base = body_remaining.ptr, .len = body_remaining.len };
            iov_count += 1;
        }

        const n = try sys_fd.writev(self.fd, iovecs[0..iov_count]);
        if (n == 0) return false; // no progress, wait for EPOLLOUT

        if (n <= header_remaining.len) {
            self.out.header_pos += n;
        } else {
            self.out.header_pos = self.out.header_len;
            self.out.body_pos += n - header_remaining.len;
        }

        return self.out.done();
    }

    /// Send file body via sendfile (large files only)
    pub fn sendFile(self: *Connection) !bool {
        if (self.file.remaining() == 0) return true;

        _ = try sys_fd.sendfile(self.fd, self.file.fd, &self.file.sent, self.file.remaining());
        return self.file.done();
    }

    pub fn close(self: *Connection) void {
        self.file.close();
        sys_fd.close(self.fd);
    }

    pub fn buffer(self: *Connection) []const u8 {
        return self.read_buf[0..self.read_pos];
    }

    /// Scratch buffer for response body.
    /// Lifetime: valid until response write completes.
    pub fn scratch(self: *Connection) []u8 {
        return &self.out.scratch;
    }

    pub fn hasFileBody(self: *Connection) bool {
        return self.file.active();
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = @import("std").testing;

test "init: default state is reading" {
    const conn = Connection.init(42, 0);
    try testing.expectEqual(State.reading, conn.state);
    try testing.expectEqual(@as(i32, 42), conn.fd);
    try testing.expectEqual(@as(usize, 0), conn.read_pos);
    try testing.expectEqual(@as(usize, 0), conn.out.header_len);
    try testing.expectEqual(@as(usize, 0), conn.out.header_pos);
}

test "buffer: returns read data" {
    var conn = Connection.init(0, 0);
    conn.read_buf[0] = 'H';
    conn.read_buf[1] = 'I';
    conn.read_pos = 2;
    try testing.expectEqualStrings("HI", conn.buffer());
}

test "buffer: empty when no data" {
    var conn = Connection.init(0, 0);
    try testing.expectEqualStrings("", conn.buffer());
}

test "FileSend: active when fd >= 0" {
    var fs = FileSend{};
    try testing.expect(!fs.active());
    fs.fd = 5;
    try testing.expect(fs.active());
}

test "Outgoing: done when all sent" {
    var out = Outgoing{};
    try testing.expect(out.done());

    out.header_len = 10;
    try testing.expect(!out.done());

    out.header_pos = 10;
    try testing.expect(out.done());

    out.body_slice = "hello";
    try testing.expect(!out.done());

    out.body_pos = 5;
    try testing.expect(out.done());
}

test "atCapacity: full when read_pos reaches buffer length" {
    var conn = Connection.init(0, 0);
    try testing.expect(!conn.atCapacity());

    conn.read_pos = conn.read_buf.len;
    try testing.expect(conn.atCapacity());
}

test "idleFor: measures time since last event" {
    var conn = Connection.init(0, 1000);
    try testing.expectEqual(@as(u64, 500), conn.idleFor(1500));

    conn.touch(1500);
    try testing.expectEqual(@as(u64, 0), conn.idleFor(1500));
}

test "idleFor: saturates instead of wrapping" {
    const conn = Connection.init(0, 1000);
    try testing.expectEqual(@as(u64, 0), conn.idleFor(500));
}

test "received: true once a byte has arrived" {
    var conn = Connection.init(0, 0);
    try testing.expect(!conn.received());

    conn.read_pos = 1;
    try testing.expect(conn.received());
}

test "reset: with nothing after the message, the buffer empties" {
    var conn = Connection.init(0, 0);
    @memcpy(conn.read_buf[0..4], "GET ");
    conn.read_pos = 4;
    conn.message_len = 4;

    conn.reset();

    try testing.expectEqual(@as(usize, 0), conn.read_pos);
    try testing.expect(!conn.received());
}

test "reset: the remainder survives the response before it" {
    var conn = Connection.init(0, 0);
    @memcpy(conn.read_buf[0..11], "FIRSTSECOND");
    conn.read_pos = 11;
    conn.message_len = 5;

    conn.reset();

    try testing.expectEqual(@as(usize, 6), conn.read_pos);
    try testing.expectEqualStrings("SECOND", conn.buffer());
}

test "reset: the remainder moves to the front, not just the length" {
    // A length without the bytes at the front would parse the wrong thing.
    var conn = Connection.init(0, 0);
    @memcpy(conn.read_buf[0..27], "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    @memcpy(conn.read_buf[27..31], "NEXT");
    conn.read_pos = 31;
    conn.message_len = 27;

    conn.reset();

    try testing.expectEqualStrings("NEXT", conn.buffer());
}

test "reset: clears the length so the next message is not charged for this one" {
    var conn = Connection.init(0, 0);
    conn.read_pos = 11;
    conn.message_len = 5;

    conn.reset();
    try testing.expectEqual(@as(usize, 0), conn.message_len);

    // A second reset must not consume another five bytes.
    conn.reset();
    try testing.expectEqual(@as(usize, 6), conn.read_pos);
}

test "reset: a length beyond what was read consumes everything" {
    // Defensive: the loop sets message_len from a request parsed out of this
    // same buffer, so it cannot exceed read_pos. Saturating beats wrapping.
    var conn = Connection.init(0, 0);
    conn.read_pos = 4;
    conn.message_len = 99;

    conn.reset();

    try testing.expectEqual(@as(usize, 0), conn.read_pos);
}

test "reset: state returns to reading with the remainder in place" {
    var conn = Connection.init(0, 0);
    @memcpy(conn.read_buf[0..8], "ONETWO__");
    conn.read_pos = 6;
    conn.message_len = 3;
    conn.state = .writing;
    conn.write_armed = true;

    conn.reset();

    try testing.expectEqual(State.reading, conn.state);
    try testing.expect(!conn.write_armed);
    try testing.expectEqualStrings("TWO", conn.buffer());
}
