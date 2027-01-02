// responsibility:
//   syscall remap for fd operations
//
// guarantees:
//   - 1:1 syscall mapping
//   - no policy
//
// non-goals:
//   - no buffering
//   - no interpretation

const std = @import("std");
const linux = std.os.linux;
const errno = @import("errno.zig");

pub const fd_t = linux.fd_t;
pub const iovec_const = std.posix.iovec_const;

pub fn open(path: []const u8) !fd_t {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;

    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;

    // NOFOLLOW: the final component must be the file itself, not a link to it.
    // An intermediate symlinked directory is still resolved; containing that
    // needs openat2 with RESOLVE_BENEATH, which this kernel layer does not
    // expose yet.
    return errno.checkFd(linux.open(
        buf[0..path.len :0],
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true },
        0,
    ));
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

/// Half-close: send FIN, keep receiving.
pub fn shutdownWrite(fd: fd_t) void {
    _ = linux.shutdown(fd, linux.SHUT.WR);
}

pub fn read(fd: fd_t, buf: []u8) !usize {
    return errno.check(linux.read(fd, buf.ptr, buf.len));
}

pub fn write(fd: fd_t, buf: []const u8) !usize {
    return errno.check(linux.write(fd, buf.ptr, buf.len));
}

pub fn writev(fd: fd_t, iovecs: []const iovec_const) !usize {
    return errno.check(linux.writev(fd, iovecs.ptr, @intCast(iovecs.len)));
}

pub fn sendfile(out_fd: fd_t, in_fd: fd_t, offset: *usize, count: usize) !usize {
    var off: i64 = @intCast(offset.*);

    const n = try errno.check(linux.sendfile(out_fd, in_fd, &off, count));
    if (n == 0 and count != 0) return error.UnexpectedEof;

    offset.* = @intCast(off);
    return n;
}

/// File size of an open fd.
///
/// fstat is no longer exposed; statx answers the same question, and asks for
/// only the one field this layer needs.
pub fn size(fd: fd_t) !usize {
    var st: linux.Statx = undefined;

    try errno.expect(linux.statx(
        fd,
        "",
        linux.AT.EMPTY_PATH,
        .{ .SIZE = true },
        &st,
    ));

    if (!st.mask.SIZE) return error.Unexpected;

    return @intCast(st.size);
}
