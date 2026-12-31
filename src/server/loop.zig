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

/// How long a connection may go without an event before it is answered and
/// released. A connection that is silent this long is not making progress.
const IDLE_TIMEOUT_MS = 5000;

/// How often the table is swept. Also the epoll timeout, so the loop wakes at
/// least this often even with no traffic. A connection therefore lives at most
/// IDLE_TIMEOUT_MS + SWEEP_INTERVAL_MS past its last event.
const SWEEP_INTERVAL_MS = 1000;

/// Upper bound on bytes read and discarded while draining. A peer that keeps
/// sending past this has already received the response; the cap is there to
/// stop it from holding a slot.
const MAX_DRAIN_BYTES = 64 * 1024;

pub const Loop = struct {
    epoll: Epoll,
    listener: *Listener,
    handler: Handler,
    ctx: Context,

    /// Connection slots. Mapped once at init, released at deinit.
    /// Not inline: the table is megabytes wide and must not live on the stack.
    connections: []?Connection,

    const READ_EVENTS = EPOLL.IN | EPOLL.HUP | EPOLL.ERR;
    const WRITE_EVENTS = EPOLL.OUT | EPOLL.HUP | EPOLL.ERR;

    pub fn init(listener: *Listener, h: Handler, ctx: Context) !Loop {
        // Slots start empty: anonymous pages are zero-filled, and zero is the
        // `null` representation of `?Connection` (see test below).
        // Left untouched so pages fault in as connections arrive.
        const connections = try sys_mem.mapSlice(?Connection, MAX_CONNECTIONS);
        errdefer sys_mem.unmapSlice(?Connection, connections);

        var ep = try Epoll.init();
        errdefer ep.deinit();

        try ep.add(listener.fd, READ_EVENTS);

        return .{
            .epoll = ep,
            .listener = listener,
            .handler = h,
            .ctx = ctx,
            .connections = connections,
        };
    }

    pub fn deinit(self: *Loop) void {
        self.epoll.deinit();
        sys_mem.unmapSlice(?Connection, self.connections);
    }

    pub fn run(self: *Loop) void {
        var events: [MAX_EVENTS]Event = undefined;

        while (true) {
            const n = self.waitEvents(&events);

            // One reading per wakeup. Every connection touched in this batch
            // shares it, so the clock is read once, not once per event.
            const now = sys_time.nowMs();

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

            if (self.findSlot()) |slot| {
                slot.* = Connection.init(fd.?, now);
                self.epoll.add(fd.?, READ_EVENTS) catch {
                    sys_fd.close(fd.?);
                    slot.* = null;
                };
            } else {
                sys_fd.close(fd.?);
            }
        }
    }

    fn handle(self: *Loop, fd: i32, now: u64) void {
        const conn = self.findConnection(fd) orelse return;
        conn.touch(now);

        switch (conn.state) {
            .reading => self.handleRead(conn),
            .writing => self.handleWrite(conn),
            .sending_file => self.handleSendFile(conn),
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
            if (conn.idleFor(now) < IDLE_TIMEOUT_MS) continue;

            // A request was begun and never finished. Incomplete input is
            // rejected, so the wait ends with an answer.
            if (conn.state == .reading and conn.received()) {
                self.reject(conn, .request_timeout);
                continue;
            }

            // Nothing was asked, or the answer is already written and the peer
            // has stopped responding. There is nothing left to say.
            self.closeConnection(conn);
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

        // Update keep-alive state (HTTP/1.1 defaults to keep-alive)
        // Note: minimal parsing - "close, upgrade" won't be detected
        conn.keep_alive = if (parser.findHeader(req.headers, "Connection")) |val|
            !std.ascii.eqlIgnoreCase(val, "close")
        else
            true;
        conn.requests_served += 1;

        const res = self.handler(&self.ctx, req, conn.scratch());

        self.sendResponse(conn, res);
    }

    fn handleWrite(self: *Loop, conn: *Connection) void {
        while (true) {
            const before_header = conn.out.header_pos;
            const before_body = conn.out.body_pos;
            const done = conn.writev() catch |err| switch (err) {
                error.WouldBlock => {
                    self.armWrite(conn);
                    return;
                },
                else => {
                    self.closeConnection(conn);
                    return;
                },
            };

            if (!done and conn.out.header_pos == before_header and conn.out.body_pos == before_body) {
                self.closeConnection(conn);
                return;
            }

            if (!done) continue;

            if (conn.hasFileBody()) {
                conn.state = .sending_file;
                self.handleSendFile(conn);
            } else {
                self.finishResponse(conn);
            }
            return;
        }
    }

    fn handleSendFile(self: *Loop, conn: *Connection) void {
        while (true) {
            const done = conn.sendFile() catch |err| switch (err) {
                error.WouldBlock => {
                    self.armWrite(conn);
                    return;
                },
                else => {
                    self.closeConnection(conn);
                    return;
                },
            };

            if (done) {
                conn.file.close();
                self.finishResponse(conn);
                return;
            }
        }
    }

    fn finishResponse(self: *Loop, conn: *Connection) void {
        self.armRead(conn) catch {
            self.closeConnection(conn);
            return;
        };

        if (conn.keep_alive and conn.requests_served < MAX_REQUESTS_PER_CONN) {
            conn.reset();
            return;
        }

        // The response is written and the connection ends. Drain before
        // closing so the answer is not destroyed by the close itself.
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
        const close = !conn.keep_alive or conn.requests_served >= MAX_REQUESTS_PER_CONN;
        response_writer.prepare(conn, res, close);
        conn.state = .writing;
        self.handleWrite(conn);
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

        for (self.connections) |*slot| {
            if (slot.*) |*c| {
                if (c.fd == fd) {
                    slot.* = null;
                    return;
                }
            }
        }
    }

    fn findSlot(self: *Loop) ?*?Connection {
        for (self.connections) |*slot| {
            if (slot.* == null) return slot;
        }
        return null;
    }

    fn findConnection(self: *Loop, fd: i32) ?*Connection {
        for (self.connections) |*slot| {
            if (slot.*) |*conn| {
                if (conn.fd == fd) return conn;
            }
        }
        return null;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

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
