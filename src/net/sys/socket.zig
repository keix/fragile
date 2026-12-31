// responsibility:
//   syscall remap for socket operations
//
// guarantees:
//   - 1:1 syscall mapping
//   - no policy
//
// non-goals:
//   - no address interpretation
//   - no default flags

const std = @import("std");
const linux = std.os.linux;
const errno = @import("errno.zig");

pub const AF = linux.AF;
pub const SOCK = linux.SOCK;
pub const SOL = linux.SOL;
pub const SO = linux.SO;
pub const sockaddr = linux.sockaddr;
pub const socklen_t = linux.socklen_t;
pub const fd_t = linux.fd_t;

pub fn socket(domain: u32, sock_type: u32, protocol: u32) !fd_t {
    return errno.checkFd(linux.socket(domain, sock_type, protocol));
}

pub fn bind(fd: fd_t, addr: *const sockaddr, len: socklen_t) !void {
    return errno.expect(linux.bind(fd, addr, len));
}

pub fn listen(fd: fd_t, backlog: u31) !void {
    return errno.expect(linux.listen(fd, backlog));
}

pub fn accept(fd: fd_t, flags: u32) !fd_t {
    return errno.checkFd(linux.accept4(fd, null, null, flags));
}

pub fn setsockopt(fd: fd_t, level: i32, optname: u32, optval: []const u8) !void {
    return errno.expect(linux.setsockopt(fd, level, optname, optval.ptr, @intCast(optval.len)));
}
