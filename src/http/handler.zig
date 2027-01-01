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
    if (table.get(req.method)) |handler| return handler(ctx, req, scratch);

    // RFC 9110 15.5.6: a 405 says the method is not supported *by the target
    // resource*, and Allow lists what that resource does support. Neither
    // statement can be made about a resource that is not there -- and GET
    // answers 404 for it, so a 405 would contradict GET about the same URI.
    if (addressesResource(req) and get_service.handleHead(ctx, req).status != .ok) {
        return not_found;
    }

    return method_not_allowed;
}

/// Whether the request-target names a resource rather than the server itself.
///
/// The asterisk-form addresses the server (RFC 9112 3.2.4) and the
/// authority-form a tunnel endpoint (3.2.3). Neither is a resource whose
/// absence could be reported, so neither is looked up.
fn addressesResource(req: Request) bool {
    if (req.method == .CONNECT) return false;
    return !@import("std").mem.eql(u8, req.path, "*");
}

const not_found: Response = @import("response.zig").reject(.not_found);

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
const Status = @import("status.zig").Status;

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
        .chunked = false,
        .message_len = 0,
    }, &scratch);

    try testing.expectEqual(Status.method_not_allowed, res.status);
    try testing.expectEqualStrings("GET, HEAD", res.allow.?);
}

fn request(method: Method, path: []const u8) Request {
    return .{
        .method = method,
        .path = path,
        .protocol = .http11,
        .host = "x",
        .content_length = null,
        .body = "",
        .headers = "",
        .chunked = false,
        .message_len = 0,
    };
}

test "dispatch: a missing resource answers 404 whatever the method" {
    // 405 says a method is not supported by the target resource, and Allow
    // names what that resource supports. Neither can be said of a resource
    // that is not there, and GET answers 404 for it.
    var ctx = Context{};
    var scratch: [64]u8 = undefined;

    for ([_]Method{ .GET, .HEAD, .POST, .PUT, .DELETE, .OPTIONS, .TRACE }) |method| {
        const res = dispatch(&ctx, request(method, "/nope-for-certain"), &scratch);

        try testing.expectEqual(Status.not_found, res.status);
        try testing.expectEqual(@as(?[]const u8, null), res.allow);
    }
}

test "addressesResource: the server itself is not one" {
    // The asterisk-form addresses the server and the authority-form a tunnel
    // endpoint. Looking either up on disk would answer a question nobody asked.
    try testing.expect(!addressesResource(request(.OPTIONS, "*")));
    try testing.expect(!addressesResource(request(.CONNECT, "example.com:443")));

    try testing.expect(addressesResource(request(.POST, "/")));
    try testing.expect(addressesResource(request(.PUT, "/a.html")));
}
