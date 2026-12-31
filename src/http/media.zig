// responsibility:
//   names the type of what is served
//
// guarantees:
//   - total: every declared type has a name on the wire
//   - closed: the set grows by decision, not by default
//   - pure function
//   - no allocation
//   - no I/O
//
// non-goals:
//   - no detection: the file is never read to find out what it is
//   - no negotiation
//   - no default type

const std = @import("std");

/// The types Fragile can declare. Nothing else is served.
pub const MediaType = enum {
    html,
    css,
    javascript,
    json,
    text,
    svg,
    png,
    jpeg,
    icon,
    woff2,

    /// The field value sent on the wire.
    ///
    /// This switch has no `else`. A type cannot be declared here without
    /// being named, so a nameless type cannot reach a response.
    pub fn name(self: MediaType) []const u8 {
        return switch (self) {
            .html => "text/html; charset=utf-8",
            .css => "text/css; charset=utf-8",
            .javascript => "text/javascript; charset=utf-8",
            .json => "application/json",
            .text => "text/plain; charset=utf-8",
            .svg => "image/svg+xml",
            .png => "image/png",
            .jpeg => "image/jpeg",
            .icon => "image/x-icon",
            .woff2 => "font/woff2",
        };
    }
};

/// Extension to type. This table is the declared set.
///
/// The charset is declared, not detected. It constrains the document root
/// rather than describing an inspection of it.
const table = [_]struct { ext: []const u8, media: MediaType }{
    .{ .ext = "html", .media = .html },
    .{ .ext = "css", .media = .css },
    .{ .ext = "js", .media = .javascript },
    .{ .ext = "json", .media = .json },
    .{ .ext = "txt", .media = .text },
    .{ .ext = "svg", .media = .svg },
    .{ .ext = "png", .media = .png },
    .{ .ext = "jpeg", .media = .jpeg },
    .{ .ext = "jpg", .media = .jpeg },
    .{ .ext = "ico", .media = .icon },
    .{ .ext = "woff2", .media = .woff2 },
};

// A declared type no file can select would be a boundary with no tenant.
comptime {
    for (@typeInfo(MediaType).@"enum".field_names) |field| {
        const declared = @field(MediaType, field);

        var reachable = false;
        for (table) |entry| {
            if (entry.media == declared) reachable = true;
        }

        if (!reachable) @compileError("media type has no extension: " ++ field);
    }
}

/// The type of the representation at `path`, or null if Fragile cannot name it.
///
/// Null is not a default type. It means there is no representation to serve.
pub fn typeOf(path: []const u8) ?MediaType {
    const ext = extension(path) orelse return null;

    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry.ext)) return entry.media;
    }

    return null;
}

/// The extension of the last path segment, without the dot.
///
/// A segment with no dot has none. Neither does a dotfile: the dot that
/// begins a name is part of the name, not a separator.
fn extension(path: []const u8) ?[]const u8 {
    const name_start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash|
        slash + 1
    else
        0;

    const segment = path[name_start..];
    const dot = std.mem.lastIndexOfScalar(u8, segment, '.') orelse return null;

    if (dot == 0) return null;
    if (dot + 1 == segment.len) return null;

    return segment[dot + 1 ..];
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "typeOf: every declared extension resolves" {
    for (table) |entry| {
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/dir/file.{s}", .{entry.ext});

        try testing.expectEqual(entry.media, typeOf(path).?);
    }
}

test "typeOf: names are what goes on the wire" {
    try testing.expectEqualStrings("text/html; charset=utf-8", typeOf("/index.html").?.name());
    try testing.expectEqualStrings("image/png", typeOf("/a.png").?.name());
    try testing.expectEqualStrings("image/jpeg", typeOf("/a.jpg").?.name());
}

test "typeOf: extension case is not significant" {
    try testing.expectEqual(MediaType.html, typeOf("/INDEX.HTML").?);
    try testing.expectEqual(MediaType.png, typeOf("/a.PNG").?);
}

test "typeOf: an unnamed extension has no type" {
    try testing.expectEqual(@as(?MediaType, null), typeOf("/archive.tar.gz"));
    try testing.expectEqual(@as(?MediaType, null), typeOf("/program.exe"));
}

test "typeOf: no extension has no type" {
    try testing.expectEqual(@as(?MediaType, null), typeOf("/README"));
    try testing.expectEqual(@as(?MediaType, null), typeOf("/"));
}

test "typeOf: a dotfile is a name, not an extension" {
    try testing.expectEqual(@as(?MediaType, null), typeOf("/.htaccess"));
    try testing.expectEqual(@as(?MediaType, null), typeOf("/dir/.env"));
}

test "typeOf: a trailing dot names nothing" {
    try testing.expectEqual(@as(?MediaType, null), typeOf("/file."));
}

test "typeOf: a dot in a directory is not the file's extension" {
    try testing.expectEqual(@as(?MediaType, null), typeOf("/v1.0/README"));
    try testing.expectEqual(MediaType.css, typeOf("/v1.0/site.css").?);
}

test "typeOf: the last extension wins" {
    try testing.expectEqual(MediaType.html, typeOf("/page.min.html").?);
}
