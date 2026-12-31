// responsibility:
//   syscall remap for anonymous memory mapping
//
// guarantees:
//   - 1:1 syscall mapping
//   - no policy
//   - mapped once, released once
//   - anonymous pages are zero-filled by the kernel
//
// non-goals:
//   - no allocator interface
//   - no free list, no reuse
//   - no resizing
//   - no per-request allocation

const std = @import("std");
const posix = std.posix;

const page_size = std.heap.page_size_min;

/// Map `count` elements of `T` as private anonymous memory.
///
/// Pages are faulted on first touch, not at map time.
/// Contents are zero: the kernel guarantees this for MAP_ANONYMOUS.
/// Callers that depend on a zero value meaning something (e.g. `null`)
/// must state that assumption themselves.
pub fn mapSlice(comptime T: type, count: usize) ![]T {
    std.debug.assert(count > 0);

    const bytes = try posix.mmap(
        null,
        count * @sizeOf(T),
        posix.PROT.READ | posix.PROT.WRITE,
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );

    const ptr: [*]T = @ptrCast(@alignCast(bytes.ptr));
    return ptr[0..count];
}

/// Release a mapping obtained from `mapSlice`.
/// The slice must be the exact slice returned, not a subslice.
pub fn unmapSlice(comptime T: type, slice: []T) void {
    const ptr: [*]align(page_size) u8 = @ptrCast(@alignCast(slice.ptr));
    posix.munmap(ptr[0 .. slice.len * @sizeOf(T)]);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "mapSlice: returns requested length" {
    const slice = try mapSlice(u64, 1024);
    defer unmapSlice(u64, slice);

    try testing.expectEqual(@as(usize, 1024), slice.len);
}

test "mapSlice: pages are zero-filled" {
    const slice = try mapSlice(u64, 512);
    defer unmapSlice(u64, slice);

    for (slice) |v| try testing.expectEqual(@as(u64, 0), v);
}

test "mapSlice: mapping is writable" {
    const slice = try mapSlice(u64, 8);
    defer unmapSlice(u64, slice);

    slice[7] = 0xDEAD;
    try testing.expectEqual(@as(u64, 0xDEAD), slice[7]);
}

test "mapSlice: base is page aligned" {
    const slice = try mapSlice(u8, 1);
    defer unmapSlice(u8, slice);

    try testing.expectEqual(@as(usize, 0), @intFromPtr(slice.ptr) % page_size);
}
