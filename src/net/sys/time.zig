// responsibility:
//   syscall remap for the monotonic clock
//
// guarantees:
//   - 1:1 syscall mapping
//   - monotonic: never moves backward
//   - no policy
//
// non-goals:
//   - no wall clock
//   - no timers
//   - no formatting

const std = @import("std");
const linux = std.os.linux;
const errno = @import("errno.zig");

/// Milliseconds on a monotonic clock.
///
/// The epoch is unspecified, so only differences are meaningful. The clock is
/// unaffected by wall clock changes: a deadline cannot be moved by NTP.
pub fn nowMs() u64 {
    // CLOCK_MONOTONIC is always present on Linux. EINVAL is the only
    // documented failure, and it cannot apply to a constant clock id.
    var ts: linux.timespec = undefined;
    errno.expect(linux.clock_gettime(.MONOTONIC, &ts)) catch unreachable;

    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);

    return sec * 1000 + nsec / 1_000_000;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "nowMs: does not move backward" {
    const a = nowMs();
    const b = nowMs();

    try testing.expect(b >= a);
}

test "nowMs: advances" {
    const start = nowMs();

    // Spin rather than sleep: sleeping now takes an Io, and the wait is a
    // single millisecond. Bounded, so a stuck clock fails instead of hanging.
    var spins: usize = 0;
    while (nowMs() == start and spins < 1 << 30) : (spins += 1) {}

    try testing.expect(nowMs() > start);
}
