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

const method_not_allowed: Response = @import("response.zig").reject(.method_not_allowed);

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
