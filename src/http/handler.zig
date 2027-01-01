// responsibility:
//   defines Handler boundary (Request → Response)
//   dispatch via table lookup only
//
// guarantees:
//   - pure interface
//   - Context carries capabilities only
//   - dispatch does not grow with features
//
// non-goals:
//   - no I/O in interface
//   - no behavior in Context
//   - no method-specific logic here

pub const Request = @import("request.zig").Request;
pub const Response = @import("response.zig").Response;
const Method = @import("request.zig").Method;

/// Capabilities passed to handler. No IO. No behavior.
///
/// `root` is the directory files are served from. Read once at startup and
/// handed down, so a request never consults the environment.
pub const Context = struct {
    root: []const u8 = "./public",
};

/// Handler boundary. Pure function.
/// All extensions (proxy, app, thread pool) go through here.
///
/// A handler cannot fail. Failure is behavior, and behavior is a Response:
/// a missing file answers 404, an unreachable upstream answers 502. The server
/// has no answer of its own to give on a handler's behalf, so it is not given
/// the chance to invent one.
///
/// `scratch` is temporary response storage owned by the Connection.
/// A Response may reference `scratch`, but only until the response is written.
/// The server consumes Response synchronously before reusing the buffer.
///
/// Response may borrow from:
/// - static memory
/// - scratch buffer (connection-owned)
/// - sendfile fd (connection consumes it)
///
/// Response must not borrow from:
/// - handler stack
/// - temporary local arrays
pub const Handler = *const fn (*Context, Request, []u8) Response;

// =============================================================================
// Dispatch (table lookup only)
// =============================================================================

/// Dispatch requests to services.
/// Routing only. No logic. Does not grow with features.
pub fn dispatch(ctx: *Context, req: Request, scratch: []u8) Response {
    const handler = table.get(req.method) orelse return method_not_allowed;
    return handler(ctx, req, scratch);
}

/// The methods this dispatcher has handlers for, as a field value.
///
/// Derived from the table rather than written beside it: adding a handler adds
/// it here, and there is no second place to forget. RFC 9110 15.5.6 requires
/// the list on a 405, and a list that disagreed with the table would be worse
/// than none.
const allowed_methods = blk: {
    var list: []const u8 = "";

    for (@typeInfo(Method).@"enum".field_names) |name| {
        if (table.get(@field(Method, name)) == null) continue;
        list = if (list.len == 0) name else list ++ ", " ++ name;
    }

    break :blk list;
};

const method_not_allowed: Response =
    @import("response.zig").rejectWithAllow(.method_not_allowed, allowed_methods);

// =============================================================================
// Dispatch Table
// =============================================================================

const table = struct {
    pub fn get(method: Method) ?Handler {
        return switch (method) {
            .GET => handleGet,
            .HEAD => handleHead,
            else => null,
        };
    }
};

// =============================================================================
// Method Handlers (wrappers)
// =============================================================================

const get_service = @import("service/get.zig");

fn handleGet(ctx: *Context, req: Request, scratch: []u8) Response {
    return get_service.handle(ctx, req, scratch);
}

fn handleHead(ctx: *Context, req: Request, scratch: []u8) Response {
    _ = scratch;
    return get_service.handleHead(ctx, req);
}

// =============================================================================
// Tests
// =============================================================================

const std = @import("std");
const testing = std.testing;

test "allowed_methods: derived from the table, in declaration order" {
    try testing.expectEqualStrings("GET, HEAD", allowed_methods);
}

test "allowed_methods: every listed method has a handler, and no other does" {
    inline for (@typeInfo(Method).@"enum".field_names) |name| {
        const listed = std.mem.indexOf(u8, allowed_methods, name) != null;
        const handled = table.get(@field(Method, name)) != null;

        try testing.expectEqual(handled, listed);
    }
}

test "dispatch: a method with no handler is answered 405 with Allow" {
    var ctx = Context{};
    var scratch: [64]u8 = undefined;

    const res = dispatch(&ctx, .{
        .method = .POST,
        .path = "/",
        .protocol = .http11,
        .host = "x",
        .content_length = null,
        .body = "",
        .headers = "",
        .message_len = 0,
    }, &scratch);

    try testing.expectEqual(@import("status.zig").Status.method_not_allowed, res.status);
    try testing.expectEqualStrings("GET, HEAD", res.allow.?);
}
