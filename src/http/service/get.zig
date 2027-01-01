// responsibility:
//   handles GET requests (file serving)
//
// guarantees:
//   - returns Response
//   - no shared state (stack buffer only)
//   - path traversal safe
//   - serves nothing it cannot name
//
// non-goals:
//   - no routing logic
//   - no caching
//   - no type detection

const std = @import("std");
const Request = @import("../request.zig").Request;
const response = @import("../response.zig");
const Response = response.Response;
const Context = @import("../handler.zig").Context;
const media = @import("../media.zig");
const fd = @import("../../net/sys/fd.zig");

/// Handle GET request.
/// `scratch` is connection-owned buffer for small response bodies.
pub fn handle(ctx: *const Context, req: Request, scratch: []u8) Response {
    var path_buf: [256]u8 = undefined;

    const file_path = mapRequestPath(ctx.root, req.path, &path_buf) orelse return not_found;

    // A file whose type cannot be named is not a representation this server
    // holds. Checked before opening: existence is beside the point.
    const kind = media.typeOf(file_path) orelse return not_found;

    const file = fd.open(file_path) catch return not_found;
    const file_size = fd.size(file) catch {
        fd.close(file);
        return not_found;
    };

    // Small file: read into scratch buffer
    if (file_size <= scratch.len) {
        const body = scratch[0..file_size];
        const n = fd.read(file, body) catch {
            fd.close(file);
            return not_found;
        };
        fd.close(file);

        if (n != file_size) return not_found;

        return response.represent(.{ .slice = body }, file_size, kind);
    }

    // Large file: sendfile path
    return response.represent(
        .{ .file = .{ .fd = file, .size = file_size, .owned = true } },
        file_size,
        kind,
    );
}

pub fn handleHead(ctx: *const Context, req: Request) Response {
    var path_buf: [256]u8 = undefined;

    const file_path = mapRequestPath(ctx.root, req.path, &path_buf) orelse return not_found;

    const kind = media.typeOf(file_path) orelse return not_found;

    const file = fd.open(file_path) catch return not_found;
    defer fd.close(file);

    const file_size = fd.size(file) catch return not_found;

    // The representation is described, not sent.
    return response.represent(.{ .slice = "" }, file_size, kind);
}

fn mapRequestPath(root: []const u8, path: []const u8, path_buf: *[256]u8) ?[]const u8 {
    // must start with "/"
    if (path.len == 0 or path[0] != '/') return null;

    // reject path traversal
    if (std.mem.indexOf(u8, path, "..")) |_| return null;

    // "/" → "/index.html"
    const file = if (path.len == 1) "/index.html" else path;

    // root + path
    const result = std.fmt.bufPrint(path_buf, "{s}{s}", .{ root, file }) catch return null;
    return result;
}

const not_found: Response = response.reject(.not_found);

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn mapped(path: []const u8) ?[]const u8 {
    const buf = struct {
        var storage: [256]u8 = undefined;
    };
    return mapRequestPath("./public", path, &buf.storage);
}

test "mapRequestPath: root becomes the index" {
    try testing.expectEqualStrings("./public/index.html", mapped("/").?);
}

test "mapRequestPath: a path is appended to the root" {
    try testing.expectEqualStrings("./public/a.css", mapped("/a.css").?);
    try testing.expectEqualStrings("./public/dir/a.png", mapped("/dir/a.png").?);
}

test "mapRequestPath: traversal is rejected" {
    try testing.expectEqual(@as(?[]const u8, null), mapped("/../etc/passwd"));
    try testing.expectEqual(@as(?[]const u8, null), mapped("/.."));
    try testing.expectEqual(@as(?[]const u8, null), mapped("/a/../../etc/passwd"));
    try testing.expectEqual(@as(?[]const u8, null), mapped("/....//etc/passwd"));
    try testing.expectEqual(@as(?[]const u8, null), mapped("/dir/..%2fetc"));
}

test "mapRequestPath: a path must be rooted" {
    // The parser rejects these first; the guard does not rely on that.
    try testing.expectEqual(@as(?[]const u8, null), mapped("etc/passwd"));
    try testing.expectEqual(@as(?[]const u8, null), mapped(""));
}

test "mapRequestPath: percent-encoding is not decoded" {
    // Safety here rests on decoding nothing. %2e%2e stays nine characters and
    // never becomes "..", so it maps to a name that does not exist.
    try testing.expectEqualStrings("./public/%2e%2e/etc", mapped("/%2e%2e/etc").?);
}

test "mapRequestPath: a path beyond the buffer is rejected" {
    var long: [512]u8 = undefined;
    long[0] = '/';
    @memset(long[1..], 'a');

    try testing.expectEqual(@as(?[]const u8, null), mapped(&long));
}
