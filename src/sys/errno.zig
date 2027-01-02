// responsibility:
//   turns a raw syscall return into an error union
//
// guarantees:
//   - the kernel's own convention: negative is an error, nothing else is
//   - one mapping, shared by every syscall in this layer
//   - no policy
//
// non-goals:
//   - no retry
//   - no logging
//   - no per-call error sets

const std = @import("std");
const linux = std.os.linux;

pub const E = linux.E;

/// Errors the server distinguishes. Everything else is Unexpected: the
/// difference would not change what the loop does with the connection.
pub const Error = error{
    WouldBlock,
    Interrupted,
    ConnectionReset,
    BrokenPipe,
    BadFd,
    AddressInUse,
    AccessDenied,
    NotFound,
    IsDir,
    OutOfMemory,
    Unexpected,
};

/// Check a raw syscall return. Success yields the value unchanged.
///
/// Linux reports failure as -4095..-1 in the return register. `linux.errno`
/// reads that convention; this maps it to the error set above.
pub fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .CONNRESET => error.ConnectionReset,
        .PIPE => error.BrokenPipe,
        .BADF => error.BadFd,
        .ADDRINUSE => error.AddressInUse,
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.NotFound,
        .ISDIR => error.IsDir,
        .NOMEM => error.OutOfMemory,
        else => error.Unexpected,
    };
}

/// Check a raw syscall return that yields a file descriptor.
pub fn checkFd(rc: usize) Error!linux.fd_t {
    return @intCast(try check(rc));
}

/// Check a raw syscall return that yields nothing.
pub fn expect(rc: usize) Error!void {
    _ = try check(rc);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "check: success passes the value through" {
    try testing.expectEqual(@as(usize, 0), try check(0));
    try testing.expectEqual(@as(usize, 4096), try check(4096));
}

test "check: negative returns map to errors" {
    try testing.expectError(error.WouldBlock, check(negative(.AGAIN)));
    try testing.expectError(error.ConnectionReset, check(negative(.CONNRESET)));
    try testing.expectError(error.BadFd, check(negative(.BADF)));
}

test "check: unlisted errno is Unexpected" {
    try testing.expectError(error.Unexpected, check(negative(.DOM)));
}

test "check: a large success is not mistaken for an error" {
    // The error window is -4095..-1. A read of many bytes must stay a success.
    try testing.expectEqual(@as(usize, 1 << 20), try check(1 << 20));
}

fn negative(e: E) usize {
    const code: isize = @backingInt(e);
    return @bitCast(-code);
}
