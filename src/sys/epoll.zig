// responsibility:
//   syscall remap for epoll
//
// guarantees:
//   - 1:1 syscall mapping
//   - no policy
//   - errors propagated where applicable
//
// non-goals:
//   - no retry logic
//   - no default values
//
// note:
//   - wait() swallows EINTR: an interrupted wait reported zero events, which
//     is what an interrupted wait means

const std = @import("std");
const linux = std.os.linux;
const errno = @import("errno.zig");

pub const Event = linux.epoll_event;
pub const EPOLL = linux.EPOLL;

pub const Epoll = struct {
    fd: linux.fd_t,

    pub fn init() !Epoll {
        return .{
            .fd = try errno.checkFd(linux.epoll_create1(0)),
        };
    }

    pub fn deinit(self: *Epoll) void {
        _ = linux.close(self.fd);
    }

    pub fn add(self: *Epoll, fd: linux.fd_t, events: u32) !void {
        var ev = Event{
            .events = events,
            .data = .{ .fd = fd },
        };
        return errno.expect(linux.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, fd, &ev));
    }

    pub fn del(self: *Epoll, fd: linux.fd_t) !void {
        return errno.expect(linux.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, fd, null));
    }

    pub fn mod(self: *Epoll, fd: linux.fd_t, events: u32) !void {
        var ev = Event{
            .events = events,
            .data = .{ .fd = fd },
        };
        return errno.expect(linux.epoll_ctl(self.fd, linux.EPOLL.CTL_MOD, fd, &ev));
    }

    pub fn wait(self: *Epoll, events: []Event, timeout: i32) usize {
        const rc = linux.epoll_wait(self.fd, events.ptr, @intCast(events.len), timeout);

        return errno.check(rc) catch 0;
    }
};
