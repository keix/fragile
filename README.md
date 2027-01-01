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

## Nix package

The same locked compiler builds the package and runs the unit tests:

```sh
nix build
nix flake check
```

Run the packaged binary against the bundled document root:

```sh
FRAGILE_ROOT="$(pwd)/result/share/fragile/public" nix run .
```

Or install it into your profile and provide your own document root:

```sh
nix profile install .
FRAGILE_ROOT=/path/to/public fragile
```

The package does not start a service or change the default document root
(`./public`). The bundled files in the Nix store are read-only; set
`FRAGILE_ROOT` to a separate directory to serve your own files.

## Testing

### Smoke Test
Run a quick end-to-end test:

```
zig build smoke
```

This verifies that the server accepts valid requests and rejects invalid ones.
`sh smoke.sh` runs the same suite; the build step differs only in building the
binary itself before handing over.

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

Fragile defines a strict subset of HTTP/1.1.  
Ambiguity is not tolerated.

The specification is this repository. There is no copy of it elsewhere that
could disagree with the code.

See [docs/SPECIFICATION.md](docs/SPECIFICATION.md) for the scope, the RFC
references, and the vocabulary: every status, every rejection reason and every
media type the server can put on the wire.

See [docs/CONFORMANCE.md](docs/CONFORMANCE.md) for what RFC 9112 requires of a
server and what in this repository shows that Fragile does it. Every row cites a
proof by name, and `smoke.sh` fails if one of those names does not exist.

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

v0.1 — the rejection is total — has landed. So has v0.2 — the answer is defined,
and v0.3 — the message ends where it ends.  
The mainline is `master`, cut where the last known deviation from RFC 9112
closed.  
See [ROADMAP.md](ROADMAP.md).

## License
Copyright KEI SAWAMURA 2026.  
Fragile is licensed under the MIT License. Use, copy, and modify freely.
