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
- Linux (epoll; tested with Gentoo 6.12.21)

Fragile runs with Zig alone. The tree is Zig and Nix: the server, and its proof,
call the kernel directly, so nothing else is needed to build or test it. A
reproducible toolchain is provided via Nix:
```
nix develop
```

This environment provides the one compiler the build is pinned to, and nothing
else.

## Running
```
zig build run
curl http://localhost:8080
```

Fragile serves the document root it is given. `FRAGILE_ROOT` names it, defaulting
to `./public` — which in this repository holds only the specification, a `.md`
file the server will not serve, so out of the box every request is answered
`404`. Give it something it can name:

```
echo '<!doctype html>Hello, Fragile.' > public/index.html
curl -i http://localhost:8080

HTTP/1.1 200 OK
Content-Length: 31
Date: Sat, 02 Jan 2027 08:13:58 GMT
Content-Type: text/html; charset=utf-8

<!doctype html>Hello, Fragile.
```

It declares the type; it does not guess it. Point it at content and it serves
that content, or nothing.

## Testing
```
zig build test --summary all   # the syntax: unit tests define what is accepted
zig build smoke                # the answer: the wire proof, on a real socket
```

`test/wire.zig` starts the server and drives it over a socket the same way the
kernel does, sending the exact bytes a browser or a shell would have to escape.
Its Coverage section reads the Status enum, the media table and the parser's
error sets out of the source and fails if any one of them reaches the wire
unproven — the claim is checked against the source, not asserted beside it.

## Specification
HTTP is a contract over bytes.  
It defines how text is structured, not how it is interpreted.

Fragile defines a strict subset of HTTP/1.1.  
Ambiguity is not tolerated.

The specification is this repository. There is no copy of it elsewhere that
could disagree with the code.

See [public/README.md](public/README.md) for the scope, the RFC references, and
the vocabulary: every status, every rejection reason and every media type the
server can put on the wire. See [test/README.md](test/README.md) for what RFC
9112 requires of a server and the proof, in `test/wire.zig`, that Fragile does
it — every row cites a test by name.

## Design
No allocation in the HTTP core. Non-blocking I/O. Explicit state. The structure
is in the source: each file opens with its responsibility, its guarantees, and
its non-goals. The layers, bottom up:

```
src/
  sys/       the kernel, wrapped: sockets, epoll, fds, memory, the clock, fork
  net/       a listening socket, composed from sys
  http/      a pure function over bytes: parse, reject, serialize -- no I/O
  server/    the event loop: accepts, drives connections, answers in bounded time
  main.zig   wiring: the environment is read once and handed down as capability
test/
  wire.zig   the proof, on a socket
```

The system exposes a single integration point:

```
Handler(Request) → Response
```

All extensions are handlers. A handler cannot fail: failure is behavior, and
behavior is a Response. Handlers receive capabilities, never ambient state — the
document root arrives as a parameter to `main`, is read once, and is carried in
`Context`. No request consults the environment.

The core defines structure. Handlers define behavior.

Fragile does not implement HTTP. It defines it.

## Releasing
A version is a property that becomes true and stays true, not a feature count. A
release is a version demonstrated, named as a **tag** so it can be pointed at;
the tag message is the property and nothing else. Cut so far:

```
v0.1.0   The rejection is total.
v0.2.0   The answer is defined.
v0.3.0   The message ends where it ends.
v0.4.0   The bound is reached.
```

`1.0` is the next landing: the release that asserts the scope is closed and
every declared bound has been reached — both of which now hold.

A release may be cut only when, at that commit:

- `zig build test --summary all` passes, with nothing skipped
- `zig build smoke` passes, Coverage section included
- `zig fmt --check src/ build.zig test/` is clean
- the compiler in this file is the one `flake.lock` pins
- the vocabulary in `public/README.md` matches the switches it is read from
- every requirement in `test/README.md` still cites a test that exists

None of this is work done at release time. If the gate fails, the version had
not landed.

## Invariants
Every version preserves these. A change that breaks one is a different project.

- No libc. The boundary is the kernel.
- No allocation per connection or per request. The bound is declared at startup.
- Workers share no state. No locks.
- The handler boundary is `Handler(Request) → Response`, and it is pure.
- Parsing is a pure function over bytes. No I/O, no ambiguity resolution.
- Nothing is implicit. If the structure is not defined, it is rejected.

## License
Copyright KEI SAWAMURA 2026.  
Fragile is licensed under the MIT License. Use, copy, and modify freely.
