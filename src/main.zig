// responsibility:
//   wires all layers and starts the server
//
// guarantees:
//   - single entry point
//
// non-goals:
//   - no logic beyond wiring

const std = @import("std");

const Worker = @import("server/worker.zig").Worker;
const handler = @import("http/handler.zig");

const NUM_WORKERS = 4;
const PORT = 8080;
const DEFAULT_ROOT = "./public";

/// The environment arrives as a parameter. It is read once, here, and handed
/// down as a capability: no layer below reaches for it.
pub fn main(init: std.process.Init.Minimal) !void {
    const ctx: handler.Context = .{
        .root = std.process.Environ.getPosix(init.environ, "FRAGILE_ROOT") orelse DEFAULT_ROOT,
    };

    // The parent binds no socket: each worker binds its own after forking,
    // so the kernel has N listeners to hash connections across.
    var worker = Worker.init(PORT, handler.dispatch, ctx, NUM_WORKERS);
    try worker.run();
}

test {
    _ = @import("http/http1/parser.zig");
    _ = @import("http/response.zig");
    _ = @import("http/rejection.zig");
    _ = @import("http/media.zig");
    _ = @import("http/date.zig");
    _ = @import("http/service/get.zig");
    _ = @import("server/connection.zig");
    _ = @import("server/loop.zig");
    _ = @import("server/connection_driver.zig");
    _ = @import("net/sys/mem.zig");
    _ = @import("net/sys/time.zig");
}
