// responsibility:
//   the public surface the wire proof (test/wire.zig) reads from the source
//
// guarantees:
//   - one module, so a file is not claimed by two
//   - re-exports only; no behaviour of its own
//
// non-goals:
//   - not imported by the server: it exists for the proof's Coverage section,
//     which checks the wire against these same declarations

pub const Status = @import("status.zig").Status;
pub const MediaType = @import("media.zig").MediaType;
pub const parser = @import("parser.zig");
pub const rejection = @import("rejection.zig");
pub const date = @import("date.zig");
