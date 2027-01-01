// responsibility:
//   protocol dispatch facade
//
// guarantees:
//   - single import point for parsing
//   - delegates to protocol-specific parser
//
// non-goals:
//   - no parsing logic here

pub const http1 = @import("http1/parser.zig");

pub const parse = http1.parse;
pub const overflow = http1.overflow;
pub const findHeader = http1.findHeader;
pub const listContains = http1.listContains;

pub const Request = http1.Request;
pub const Method = http1.Method;
pub const Protocol = http1.Protocol;
pub const Header = http1.Header;
pub const Error = http1.Error;
pub const Overflow = http1.Overflow;
