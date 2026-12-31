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
const posix = std.posix;

/// Milliseconds on a monotonic clock.
///
/// The epoch is unspecified, so only differences are meaningful. The clock is
/// unaffected by wall clock changes: a deadline cannot be moved by NTP.
pub fn nowMs() u64 {
    // CLOCK_MONOTONIC is always present on Linux. EINVAL is the only
    // documented failure, and it cannot apply to a constant clock id.
    const ts = posix.clock_gettime(.MONOTONIC) catch unreachable;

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
    const a = nowMs();
    std.Thread.sleep(2 * std.time.ns_per_ms);

    try testing.expect(nowMs() > a);
}
