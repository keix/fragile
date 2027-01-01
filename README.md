# Fragile
Fragile is not fragile. It defines HTTP at the kernel boundary.

## Philosophy
Most servers are permissive.  
They accept garbage, guess intent, and recover from ambiguity.

Fragile rejects this.

Invalid input is rejected. Ambiguity is not resolved.

What appears fragile is precision.

The behavior is fixed. The boundaries are defined. Nothing is implicit.  
Fragile accepts bytes. It defines boundaries. It rejects ambiguity.

> No libc.  
> Boundary is the kernel.

At the lowest layer, everything looks fragile. That is why nothing breaks.

## Requirements
- Zig 0.17.1
- Linux (epoll; Tested with Gentoo 6.12.21)

Fragile runs with Zig alone. No additional tools are required.  
Alternatively, a reproducible development environment is provided via Nix:
```
nix develop
```

This environment provides Zig in a fixed version and includes optional tools such as netcat, wrk, and jq for testing and debugging.

## Running
```
zig build run
curl http://localhost:8080
```

## Testing

### Smoke Test
Run a quick end-to-end test:

```
sh smoke.sh
```

This verifies that the server accepts valid requests and rejects invalid ones.

### Unit Tests
Run the parser test suite:

```
zig build test --summary all
```

These tests define the accepted syntax and rejection rules.

Unit tests define what is accepted. Smoke tests define the answer. Every status
the server can serialize, and every reason the parser can return, is exercised
on a socket — and `smoke.sh` checks that claim against the source rather than
asserting it.

## Specification
HTTP is a contract over bytes.  
It defines how text is structured, not how it is interpreted.

Fragile - HTTP/1.1 Strict (draft specification)  
https://fragile-v1.notion.site/

Fragile defines a strict subset of this specification.  
Ambiguity is not tolerated.

### Reference
RFC 9112 — HTTP/1.1  
https://www.rfc-editor.org/rfc/rfc9112

RFC 9110 - HTTP Semantics  
https://www.rfc-editor.org/rfc/rfc9110

RFC 9111 - HTTP Caching  
https://www.rfc-editor.org/rfc/rfc9111

This implementation defines message syntax (RFC 9112).  
Caching (RFC 9111) is intentionally out of scope.

So is semantics (RFC 9110), except where the wire requires it of an origin
server: `Date` (§6.6.1) and `Content-Type` (§8.3). Nothing else.

The exception is a closed list, not a direction of travel.

## Scope
Fragile defines a strict HTTP/1.1 (RFC 9112) message layer.

It accepts well-formed and unambiguous input.  
Invalid or incomplete input is rejected.

The implementation operates at the syntax level only.  
It does not interpret message semantics.

It declares the type of what it serves. It does not inspect it.

The document root is not a filesystem. It is a set of declared representations:
a file whose type Fragile cannot name is not among them, and answers `404`.

A representation is the file itself, not a link to it. The final path component
is opened with `O_NOFOLLOW`, so a symlink in the document root is not served. An
intermediate symlinked directory is still resolved; containing that needs
`openat2` with `RESOLVE_BENEATH`, which this kernel layer does not expose yet.

The following are in scope:

- Request line parsing (method, path, protocol)
- Header parsing (strict format)
- Content-Length handling
- Message completeness validation
- Message framing within a stream (pipelined requests)
- Response serialization
- Representation metadata (`Content-Type`, `Date`)
- Connection lifecycle management (keep-alive)

The following are out of scope:

- HTTP semantics (RFC 9110), beyond the two clauses named above
- Caching (RFC 9111)
- Content interpretation (e.g. JSON, form, multipart)
- Transfer encodings (e.g. chunked)

Scope defines the protocol boundary, not the architecture.

## Architecture
Architecture defines how bytes flow, how state evolves, and how the system executes.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the data flows, the
connection lifecycle, the source structure, and the execution, memory and
deadline models.

## Design
No allocation in the HTTP core. Non-blocking I/O. Explicit state.

Modules are composable.  
They attach at defined boundaries. No module alters the core flow.

The system exposes a single integration point:

```
Handler(Request) → Response
```

All extensions are implemented as handlers.

A handler cannot fail. Failure is behavior, and behavior is a Response.

Handlers receive capabilities, never ambient state. The document root arrives as
a parameter to `main`, is read once, and is carried in `Context`. No request
consults the environment.

Modules are independent. Modules do not share state.  
Allocation, if any, is explicit and local. The core flow is fixed.

The core defines structure. Handlers define behavior.

Fragile does not implement HTTP. It defines it.

## Roadmap
Versions are properties, not feature counts. A release is a property that has
been demonstrated, named as a tag so it can be pointed at.

v0.1 — the rejection is total — has landed. So has v0.2 — the answer is defined.  
The next landing point is v0.3 — the message ends where it ends.  
See [ROADMAP.md](ROADMAP.md).

## License
Copyright KEI SAWAMURA 2026.  
Fragile is licensed under the MIT License. Use, copy, and modify freely.
