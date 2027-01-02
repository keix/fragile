// responsibility:
//   drives epoll loop and dispatches events
//
// guarantees:
//   - manages connection lifecycle
//   - owns the connection table (mapped once at init)
//   - dispatches parsed requests to the handler
//   - defines event policy (IN | HUP | ERR)
//   - defines timeout policy (idle deadline, swept)
//   - owns the clock: connections store time, they do not read it
//
// non-goals:
//   - no parsing logic
//   - no response generation
//   - no allocation per connection or per request

const std = @import("std");

const epoll = @import("../net/sys/epoll.zig");
const Epoll = epoll.Epoll;
const Event = epoll.Event;
const EPOLL = epoll.EPOLL;

const Listener = @import("../net/listener.zig").Listener;
const sys_fd = @import("../net/sys/fd.zig");
const sys_mem = @import("../net/sys/mem.zig");
const sys_time = @import("../net/sys/time.zig");

const Connection = @import("connection.zig").Connection;
const response_writer = @import("response_writer.zig");
const driver = @import("connection_driver.zig");
const parser = @import("../http/parser.zig");
const response = @import("../http/response.zig");
const rejection = @import("../http/rejection.zig");
const handler = @import("../http/handler.zig");

const Handler = handler.Handler;
const Context = handler.Context;
const Response = response.Response;
const Status = response.Status;

const MAX_EVENTS = 2048;
const MAX_CONNECTIONS = 2048;
const MAX_REQUESTS_PER_CONN = 800;

/// Upper bound on any connection's descriptor, so fd can index a table.
///
/// Descriptors are handed out lowest-first, and a worker never holds more than
/// MAX_CONNECTIONS of them plus the few it inherited (stdio, the listener, the
/// epoll fd, and whatever the parent left open). The ceiling covers both with
/// room to spare; a descriptor past it is closed rather than tracked, which the
/// bound says cannot happen and the guard makes safe if it ever does.
const FD_CEILING = MAX_CONNECTIONS + 256;

/// How long a connection may go without an event before it is answered and
/// released. A connection that is silent this long is not making progress.
const IDLE_TIMEOUT_MS = 5000;

/// How long a connection may drain. A draining connection has already been
/// answered: it is only reading the peer's leftover bytes so the close does not
/// RST the reply. A peer that received the answer closes its side at once, well
/// inside this; only one that stalls or trickles reaches it, and it has nothing
/// left to be owed. Far shorter than IDLE_TIMEOUT_MS so a flood of answered-
/// then-silent connections cannot hold the table for the full idle budget.
const DRAIN_TIMEOUT_MS = 1000;

/// How often the table is swept. Also the epoll timeout, so the loop wakes at
/// least this often even with no traffic. A connection therefore lives at most
/// its deadline plus SWEEP_INTERVAL_MS past its last event.
const SWEEP_INTERVAL_MS = 1000;

/// Upper bound on bytes read and discarded while draining. A peer that keeps
/// sending past this has already received the response; the cap is there to
/// stop it from holding a slot.
const MAX_DRAIN_BYTES = 64 * 1024;

/// What a connection past its deadline is owed.
const Expiry = enum {
    /// A request was begun and never finished. Incomplete input is rejected,
    /// so the wait ends with an answer.
    answer,
    /// Nothing was asked, or the answer is already written and the peer has
    /// stopped responding. There is nothing left to say.
    release,
};

/// Whether an expired connection is owed an answer.
///
/// A decision over connection state and nothing else, so it is a function
/// rather than a branch inside the sweep: this is the line between a reaper
/// and a server that rejects incomplete input.
fn expiryOf(conn: *const Connection) Expiry {
    if (conn.state == .reading and conn.received()) return .answer;
    return .release;
}

/// How long this connection may sit idle before the sweep acts on it.
///
/// A draining connection has had its answer and owes nothing more; it gets a
/// short window, not the full budget a reading client needs to send a request.
fn deadlineOf(conn: *const Connection) u64 {
    return if (conn.state == .draining) DRAIN_TIMEOUT_MS else IDLE_TIMEOUT_MS;
}

/// Whether a connection may carry another request.
///
/// The limit is folded into keep_alive once, where the response is prepared,
/// so that everything downstream consults a single flag.
fn mayReuse(conn: *const Connection) bool {
    return conn.requests_served < MAX_REQUESTS_PER_CONN;
}

pub const Loop = struct {
    epoll: Epoll,
    listener: *Listener,
    handler: Handler,
    ctx: Context,

    /// The wall clock as of the current wakeup. Used for Date, never for a
    /// deadline: deadlines use the monotonic clock.
    wall_seconds: i64,

    /// Connection slots. Mapped once at init, released at deinit.
    /// Not inline: the table is megabytes wide and must not live on the stack.
    connections: []?Connection,

    /// fd -> slot, so an event finds its connection by indexing rather than
    /// scanning the table. Stores `slot + 1`, so a zero-filled map reads as all
    /// empty, the same convention the connection table keeps. Zero means no
    /// connection holds that descriptor.
    fd_slot: []u32,

    const READ_EVENTS = EPOLL.IN | EPOLL.HUP | EPOLL.ERR;
    const WRITE_EVENTS = EPOLL.OUT | EPOLL.HUP | EPOLL.ERR;

    pub fn init(listener: *Listener, h: Handler, ctx: Context) !Loop {
        // Slots start empty: anonymous pages are zero-filled, and zero is the
        // `null` representation of `?Connection` (see test below).
        // Left untouched so pages fault in as connections arrive.
        const connections = try sys_mem.mapSlice(?Connection, MAX_CONNECTIONS);
        errdefer sys_mem.unmapSlice(?Connection, connections);

        // Zero-filled, so every descriptor starts owning no slot.
        const fd_slot = try sys_mem.mapSlice(u32, FD_CEILING);
        errdefer sys_mem.unmapSlice(u32, fd_slot);

        var ep = try Epoll.init();
        errdefer ep.deinit();

        try ep.add(listener.fd, READ_EVENTS);

        return .{
            .epoll = ep,
            .listener = listener,
            .handler = h,
            .ctx = ctx,
            .wall_seconds = sys_time.wallSeconds(),
            .connections = connections,
            .fd_slot = fd_slot,
        };
    }

    pub fn deinit(self: *Loop) void {
        self.epoll.deinit();
        sys_mem.unmapSlice(?Connection, self.connections);
        sys_mem.unmapSlice(u32, self.fd_slot);
    }

    pub fn run(self: *Loop) void {
        var events: [MAX_EVENTS]Event = undefined;

        while (true) {
            const n = self.waitEvents(&events);

            // One reading per wakeup. Every connection touched in this batch
            // shares it, so the clock is read once, not once per event.
            const now = sys_time.nowMs();
            self.wall_seconds = sys_time.wallSeconds();

            for (events[0..n]) |ev| {
                if (ev.data.fd == self.listener.fd) {
                    self.accept(now);
                } else {
                    self.handle(ev.data.fd, now);
                }
            }

            self.sweep(now);
        }
    }

    fn waitEvents(self: *Loop, events: []Event) usize {
        return self.epoll.wait(events, SWEEP_INTERVAL_MS);
    }

    fn accept(self: *Loop, now: u64) void {
        while (true) {
            const fd = self.listener.accept() catch return;
            if (fd == null) return;

            // A descriptor past the ceiling cannot index the map. The bound
            // says it will not happen; closing rather than tracking keeps it
            // safe if it ever does.
            if (fd.? < 0 or fd.? >= FD_CEILING) {
                sys_fd.close(fd.?);
                continue;
            }

            if (self.findSlot()) |index| {
                self.connections[index] = Connection.init(fd.?, now);
                self.fd_slot[@intCast(fd.?)] = @intCast(index + 1);
                self.epoll.add(fd.?, READ_EVENTS) catch {
                    sys_fd.close(fd.?);
                    self.connections[index] = null;
                    self.fd_slot[@intCast(fd.?)] = 0;
                };
            } else {
                sys_fd.close(fd.?);
            }
        }
    }

    fn handle(self: *Loop, fd: i32, now: u64) void {
        const conn = self.findConnection(fd) orelse return;

        // A draining connection's clock is not reset by the bytes it discards.
        // Its deadline runs from when it began draining, so a peer that trickles
        // cannot keep the slot alive one drained byte at a time.
        if (conn.state != .draining) conn.touch(now);

        switch (conn.state) {
            .reading => self.handleRead(conn),
            .writing, .sending_file => self.handleWritable(conn),
            .draining => self.handleDrain(conn),
        }
    }

    /// Answer or release every connection past its deadline.
    ///
    /// Linear over the table. At this scale that costs nothing, and it needs no
    /// timer wheel until measurement says otherwise.
    fn sweep(self: *Loop, now: u64) void {
        for (self.connections) |*slot| {
            const conn = if (slot.*) |*c| c else continue;
            if (conn.idleFor(now) < deadlineOf(conn)) continue;

            switch (expiryOf(conn)) {
                .answer => self.reject(conn, .request_timeout),
                .release => self.closeConnection(conn),
            }
        }
    }

    fn handleRead(self: *Loop, conn: *Connection) void {
        // A read error leaves no peer to answer. Closing is the only outcome.
        const n = conn.read() catch |err| switch (err) {
            // Unreachable while the capacity check below answers first. Kept
            // because a full buffer is answerable, and must never be a close.
            error.BufferFull => return self.rejectOverflow(conn),
            else => return self.closeConnection(conn),
        };

        // Peer is gone.
        if (n == 0) {
            self.closeConnection(conn);
            return;
        }

        self.answerBuffered(conn);
    }

    /// Answer the message at the front of the read buffer.
    ///
    /// Called after a read, and again after a response completes on a reused
    /// connection: the bytes behind the message just answered are the next
    /// message, and waiting for an event that a pipelining client will not send
    /// would leave them unanswered.
    fn answerBuffered(self: *Loop, conn: *Connection) void {
        const req = parser.parse(conn.buffer()) catch |err| {
            if (rejection.statusOf(err)) |status| {
                self.reject(conn, status);
                return;
            }

            // Incomplete, not invalid. With no room left it can never
            // complete, so the buffer is answered now rather than waited on.
            if (conn.atCapacity()) self.rejectOverflow(conn);
            return;
        };

        // Connection is a list (RFC 9110 7.6.1), so the close token has to be
        // looked for among the elements rather than compared against the whole
        // value. HTTP/1.1 keeps the connection open unless told otherwise.
        conn.keep_alive = if (parser.findHeader(req.headers, "Connection")) |val|
            !parser.listContains(val, "close")
        else
            true;
        conn.requests_served += 1;

        // Where this message ended. reset keeps whatever followed it.
        conn.message_len = req.message_len;

        const res = self.handler(&self.ctx, req, conn.scratch());

        self.sendResponse(conn, res);
    }

    fn handleWritable(self: *Loop, conn: *Connection) void {
        while (true) {
            const result = switch (conn.state) {
                .writing => driver.driveWrite(conn),
                .sending_file => driver.driveSendFile(conn),
                .reading, .draining => unreachable,
            };

            const step = result catch |err| switch (err) {
                error.WouldBlock => {
                    self.armWrite(conn);
                    return;
                },
                else => {
                    self.closeConnection(conn);
                    return;
                },
            };

            switch (step) {
                .again => continue,
                .rearm_read => {
                    self.armRead(conn) catch {
                        self.closeConnection(conn);
                        return;
                    };

                    // reset kept whatever followed the message just answered.
                    // If another message is already there, answer it now.
                    //
                    // This recurses back through sendResponse, once per
                    // buffered message. read_buf is 4 KiB and the shortest
                    // message a client can send is 27 bytes, so the depth is
                    // bounded by the buffer rather than by the peer.
                    if (conn.received()) self.answerBuffered(conn);
                    return;
                },
                .close => {
                    self.endConnection(conn);
                    return;
                },
            }
        }
    }

    /// The response is written and the connection ends. Draining comes first,
    /// so the answer is not destroyed by the close itself. The driver reports
    /// only the intent to close; what closing costs is the loop's business.
    fn endConnection(self: *Loop, conn: *Connection) void {
        // Draining reads, so the connection must be armed for input even
        // though nothing more will be answered on it.
        self.armRead(conn) catch {
            self.closeConnection(conn);
            return;
        };

        conn.startDrain();
        self.handleDrain(conn);
    }

    /// Read and discard until the peer closes, the cap is reached, or nothing
    /// more has arrived. The deadline bounds the wait in every case.
    fn handleDrain(self: *Loop, conn: *Connection) void {
        while (true) {
            const n = conn.drain() catch |err| switch (err) {
                // Nothing more has arrived yet. The sweep ends this if the
                // peer never speaks again.
                error.WouldBlock => return,
                else => return self.closeConnection(conn),
            };

            // The peer closed its side: its receive queue is settled and the
            // close below sends no RST.
            if (n == 0) return self.closeConnection(conn);

            if (conn.drained >= MAX_DRAIN_BYTES) return self.closeConnection(conn);
        }
    }

    fn sendResponse(self: *Loop, conn: *Connection, res: Response) void {
        if (!mayReuse(conn)) conn.keep_alive = false;
        response_writer.prepare(conn, res, self.wall_seconds, !conn.keep_alive);
        conn.state = .writing;
        self.handleWritable(conn);
    }

    fn armWrite(self: *Loop, conn: *Connection) void {
        if (conn.write_armed) return;
        self.epoll.mod(conn.fd, WRITE_EVENTS) catch {
            self.closeConnection(conn);
            return;
        };
        conn.write_armed = true;
    }

    fn armRead(self: *Loop, conn: *Connection) !void {
        if (!conn.write_armed) return;
        try self.epoll.mod(conn.fd, READ_EVENTS);
        conn.write_armed = false;
    }

    /// Answer a rejection, then close. A rejected message ends the connection:
    /// the stream cannot be resynchronized without guessing where it resumes.
    fn reject(self: *Loop, conn: *Connection, status: Status) void {
        conn.keep_alive = false;
        self.sendResponse(conn, response.reject(status));
    }

    /// Answer a buffer that filled without completing a message.
    fn rejectOverflow(self: *Loop, conn: *Connection) void {
        self.reject(conn, rejection.statusOfOverflow(parser.overflow(conn.buffer())));
    }

    fn closeConnection(self: *Loop, conn: *Connection) void {
        const fd = conn.fd;
        self.epoll.del(fd) catch {};
        conn.close();

        // The map knows which slot without a scan. Clear it first: the slot is
        // freed below, and a later accept may take it for a new descriptor.
        if (fd >= 0 and fd < FD_CEILING) {
            const encoded = self.fd_slot[@intCast(fd)];
            self.fd_slot[@intCast(fd)] = 0;
            if (encoded != 0) self.connections[encoded - 1] = null;
        }
    }

    fn findSlot(self: *Loop) ?usize {
        for (self.connections, 0..) |slot, i| {
            if (slot == null) return i;
        }
        return null;
    }

    /// The connection a descriptor belongs to, by indexing rather than
    /// scanning. `fd_slot` stores `slot + 1`; zero means none. The stored fd
    /// is checked against the event's: a descriptor closed and not yet reused
    /// leaves a zero, and one reused by another slot will not match here.
    fn findConnection(self: *Loop, fd: i32) ?*Connection {
        if (fd < 0 or fd >= FD_CEILING) return null;
        const encoded = self.fd_slot[@intCast(fd)];
        if (encoded == 0) return null;
        if (self.connections[encoded - 1]) |*conn| {
            if (conn.fd == fd) return conn;
        }
        return null;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const State = @import("connection.zig").State;

test "connection table: fresh mapping reads as empty slots" {
    // Loop.init relies on this: it maps the table and never initializes it,
    // so an unfaulted slot must be observable as `null`.
    const slots = try sys_mem.mapSlice(?Connection, 64);
    defer sys_mem.unmapSlice(?Connection, slots);

    for (slots) |slot| try testing.expect(slot == null);
}

test "connection table: does not live on the stack" {
    try testing.expect(@sizeOf(Loop) < 1024);
}

test "findConnection: indexes by fd, and a stale descriptor finds nothing" {
    // Only the two tables findConnection reads are set; the rest of the loop
    // is not needed to exercise the lookup.
    var loop: Loop = undefined;
    loop.connections = try sys_mem.mapSlice(?Connection, 8);
    defer sys_mem.unmapSlice(?Connection, loop.connections);
    loop.fd_slot = try sys_mem.mapSlice(u32, FD_CEILING);
    defer sys_mem.unmapSlice(u32, loop.fd_slot);

    // Empty map: no descriptor owns a slot.
    try testing.expect(loop.findConnection(5) == null);

    // fd 5 lives in slot 3. The map stores slot + 1.
    loop.connections[3] = Connection.init(5, 0);
    loop.fd_slot[5] = 3 + 1;
    try testing.expectEqual(&loop.connections[3].?, loop.findConnection(5).?);

    // Out of range, either side, is not a descriptor the map can hold.
    try testing.expect(loop.findConnection(-1) == null);
    try testing.expect(loop.findConnection(FD_CEILING) == null);

    // The slot the map points at now holds a different descriptor -- reused
    // after a close. The fd check rejects it rather than returning a stranger.
    loop.connections[3].?.fd = 9;
    try testing.expect(loop.findConnection(5) == null);
}

test "expiryOf: an unfinished request is owed an answer" {
    var conn = Connection.init(0, 0);
    conn.state = .reading;
    conn.read_pos = 1;

    try testing.expectEqual(Expiry.answer, expiryOf(&conn));
}

test "expiryOf: a connection that asked nothing is owed nothing" {
    // No received byte, so the invariant that every received byte is answered
    // is not at stake. This is the distinction that keeps the sweep from being
    // a reaper.
    var conn = Connection.init(0, 0);
    conn.state = .reading;
    conn.read_pos = 0;

    try testing.expectEqual(Expiry.release, expiryOf(&conn));
}

test "deadlineOf: draining is held briefly, everything else gets the idle budget" {
    var conn = Connection.init(0, 0);

    conn.state = .draining;
    try testing.expectEqual(DRAIN_TIMEOUT_MS, deadlineOf(&conn));
    try testing.expect(DRAIN_TIMEOUT_MS < IDLE_TIMEOUT_MS);

    for ([_]State{ .reading, .writing, .sending_file }) |state| {
        conn.state = state;
        try testing.expectEqual(IDLE_TIMEOUT_MS, deadlineOf(&conn));
    }
}

test "expiryOf: a stalled write is released, not answered" {
    // The answer is already written. There is nothing left to say, and a
    // second response would be a protocol error.
    var conn = Connection.init(0, 0);
    conn.read_pos = 1;

    for ([_]State{ .writing, .sending_file, .draining }) |state| {
        conn.state = state;
        try testing.expectEqual(Expiry.release, expiryOf(&conn));
    }
}

test "mayReuse: the limit is a boundary, not a range" {
    var conn = Connection.init(0, 0);

    conn.requests_served = 0;
    try testing.expect(mayReuse(&conn));

    conn.requests_served = MAX_REQUESTS_PER_CONN - 1;
    try testing.expect(mayReuse(&conn));

    conn.requests_served = MAX_REQUESTS_PER_CONN;
    try testing.expect(!mayReuse(&conn));

    conn.requests_served = MAX_REQUESTS_PER_CONN + 1;
    try testing.expect(!mayReuse(&conn));
}

test "mayReuse: counts requests, not keep-alive" {
    // The two are separate dimensions. sendResponse folds the limit into
    // keep_alive; mayReuse must not consult the flag it feeds.
    var conn = Connection.init(0, 0);
    conn.keep_alive = false;
    conn.requests_served = 0;

    try testing.expect(mayReuse(&conn));
}
