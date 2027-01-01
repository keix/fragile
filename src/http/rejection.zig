// responsibility:
//   maps rejection reason to status
//
// guarantees:
//   - total: every parse error has a declared answer
//   - exhaustive switch, no else
//   - pure function
//   - no allocation
//   - no I/O
//
// non-goals:
//   - no response construction
//   - no connection policy
//   - no parsing

const parser = @import("parser.zig");
const Status = @import("status.zig").Status;

pub const Error = parser.Error;
pub const Overflow = parser.Overflow;

/// The status that answers a rejection.
///
/// `null` means the input is not a rejection: the message is well formed so
/// far, and more bytes may complete it.
///
/// This switch has no `else`. A new parse error cannot reach the wire until it
/// is named here.
pub fn statusOf(err: Error) ?Status {
    return switch (err) {
        // Not a rejection. Incomplete, not invalid.
        error.Incomplete => null,

        // Malformed message syntax.
        error.InvalidLineEnding,
        error.InvalidRequestLine,
        error.FramingConflict,
        error.MalformedVersion,
        error.ChunkedNotFinal,
        error.InvalidChunk,
        error.InvalidPath,
        error.InvalidHeader,
        error.InvalidContentLength,
        error.MissingHost,
        error.InvalidHost,
        error.DuplicateHost,
        error.DuplicateContentLength,
        error.ObsoleteLineFolding,
        => .bad_request,

        // Well formed. Not implemented.
        error.InvalidMethod,
        error.TransferEncodingNotSupported,
        => .not_implemented,

        // Well formed. The version is refused.
        error.UnsupportedVersion,
        => .http_version_not_supported,
    };
}

/// The status that answers a buffer which filled without completing a message.
///
/// Not optional: an overflow is always a rejection. No room remains, so no
/// further byte can complete the message.
///
/// This switch has no `else` either.
pub fn statusOfOverflow(err: Overflow) Status {
    return switch (err) {
        error.RequestLineTooLong => .uri_too_long,
        error.HeaderFieldsTooLarge => .request_header_fields_too_large,
        error.BodyTooLarge => .content_too_large,
    };
}

// =============================================================================
// Tests
// =============================================================================

const testing = @import("std").testing;

test "rejection: every reason is named" {
    inline for (@typeInfo(Error).error_set.error_names.?) |name| {
        const err = @field(Error, name);

        if (err == error.Incomplete) {
            try testing.expect(statusOf(err) == null);
        } else {
            try testing.expect(statusOf(err) != null);
        }
    }
}

test "rejection: malformed syntax answers 400" {
    try testing.expectEqual(Status.bad_request, statusOf(error.InvalidPath).?);
    try testing.expectEqual(Status.bad_request, statusOf(error.MissingHost).?);
    try testing.expectEqual(Status.bad_request, statusOf(error.ObsoleteLineFolding).?);
}

test "rejection: unknown method answers 501" {
    try testing.expectEqual(Status.not_implemented, statusOf(error.InvalidMethod).?);
}

test "rejection: unsupported transfer coding answers 501" {
    try testing.expectEqual(Status.not_implemented, statusOf(error.TransferEncodingNotSupported).?);
}

test "rejection: refused version answers 505" {
    try testing.expectEqual(Status.http_version_not_supported, statusOf(error.UnsupportedVersion).?);
}

test "rejection: incomplete is not a rejection" {
    try testing.expectEqual(@as(?Status, null), statusOf(error.Incomplete));
}

test "rejection: every overflow is named" {
    inline for (@typeInfo(Overflow).error_set.error_names.?) |name| {
        const err = @field(Overflow, name);
        _ = statusOfOverflow(err);
    }
}

test "rejection: overflow answers by what does not fit" {
    try testing.expectEqual(Status.uri_too_long, statusOfOverflow(error.RequestLineTooLong));
    try testing.expectEqual(
        Status.request_header_fields_too_large,
        statusOfOverflow(error.HeaderFieldsTooLarge),
    );
    try testing.expectEqual(Status.content_too_large, statusOfOverflow(error.BodyTooLarge));
}
