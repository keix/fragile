// responsibility:
//   syscall remap for process operations
//
// guarantees:
//   - 1:1 syscall mapping
//   - no policy
//
// non-goals:
//   - no process management logic

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const errno = @import("errno.zig");

pub const pid_t = linux.pid_t;

pub const WaitResult = struct {
    pid: pid_t,
    status: u32,
};

pub fn fork() !pid_t {
    return @intCast(try errno.check(linux.fork()));
}

pub fn waitpid(pid: pid_t, flags: u32) !WaitResult {
    var status: i32 = undefined;

    const rc = try errno.check(linux.waitpid(pid, &status, flags));

    return .{
        .pid = @intCast(rc),
        .status = @bitCast(status),
    };
}

pub const WNOHANG = linux.W.NOHANG;

// Signal disposition is still a posix-level concept: Sigaction carries a
// handler pointer and a mask, not a raw register.
pub const Sigaction = posix.Sigaction;
pub const sigset_t = posix.sigset_t;
pub const SIG = posix.SIG;
pub const SA = posix.SA;

pub fn sigemptyset() sigset_t {
    return posix.sigemptyset();
}

/// Returns void: an invalid signal number is a programming error, and the
/// kernel has no other way to fail here.
pub fn sigaction(sig: SIG, act: ?*const Sigaction, oact: ?*Sigaction) void {
    posix.sigaction(sig, act, oact);
}
