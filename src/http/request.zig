// responsibility:
//   defines HTTP request structures
//
// guarantees:
//   - pure data, no behavior
//   - slices only, no allocation
//
// non-goals:
//   - no parsing
//   - no validation

/// Methods are defined by RFC 9110 (Table 4).
/// Fragile treats them as opaque tokens.
pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    DELETE,
    CONNECT,
    OPTIONS,
    TRACE,
};

pub const Protocol = enum {
    http11,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    method: Method,
    /// The absolute-path alone. A query is a separate component of the
    /// request-target (RFC 9112 3.2.1) and is not part of it.
    path: []const u8,
    protocol: Protocol,
    host: []const u8,
    content_length: ?usize,
    body: []const u8,
    headers: []const u8,

    /// The body arrived chunked (RFC 9112 7.1) rather than with a declared
    /// length. `body` is empty: parsing found where the content is, and
    /// nothing in this server consumes one, so it is not copied out.
    chunked: bool,

    /// Bytes this message occupied. The next message begins where it ends.
    ///
    /// Framing, not content: without it a caller cannot tell a body from the
    /// request that follows, and has to guess which it is looking at.
    message_len: usize,
};
