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

### Data flows
```mermaid
flowchart LR
    A[bytes] --> B[parser]
    B -->|valid| C[Request]
    B -->|invalid| D[close]
    C --> F[handler]
    F --> G[Response]
    G --> H[bytes]
```

### Lifecycle
```mermaid
flowchart LR
    E[epoll] -->|event| L[listener]
    L -->|accept| FD[fd]
    FD -->|init| C[Connection]

    C -->|EPOLLIN| R[reading]
    R --> W[writing]
    R -->|rejected| W
    R -->|deadline| W

    W -->|keep-alive| R
    W -->|close| D[draining]
    D --> X[closing]
```

Invalid input does not reach `closing` directly. It is answered first.

No layer guesses intent.  
No layer corrects invalid input.  
If the structure is not defined, it is rejected.  

This architecture makes boundaries explicit.

### Structure
```
src/
  main.zig               -- wires all layers
  net/
    sys/
      errno.zig          -- syscall error convention
      epoll.zig          -- syscall remap (epoll)
      fd.zig             -- syscall remap (open/read/write/writev/statx)
      socket.zig         -- syscall remap (socket/bind/listen/accept)
      process.zig        -- syscall remap (fork/waitpid/sigaction)
      mem.zig            -- syscall remap (mmap/munmap)
      time.zig           -- syscall remap (clock_gettime, monotonic and wall)
    listener.zig         -- composes syscalls into listening socket
  server/
    worker.zig           -- forks workers, monitors children
    loop.zig             -- drives epoll loop, defines policy
    connection.zig       -- holds connection state and buffers
    connection_driver.zig -- advances connection state, reports intent
  http/
    parser.zig           -- protocol dispatch facade
    request.zig          -- defines HTTP request structures
    response.zig         -- defines Response and serializes to bytes
    status.zig           -- protocol data (200, 400, 404...)
    rejection.zig        -- maps rejection reason to status
    media.zig            -- names the type of what is served
    date.zig             -- formats a timestamp as an HTTP-date
    handler.zig          -- defines Handler boundary
    http1/
      parser.zig         -- HTTP/1.1 parsing logic
```

Every file is reachable from `main.zig` and defines behavior that exists.  
Nothing is reserved for later.

`net/sys/` calls `std.os.linux` directly. Not `std.posix`, which is a
portability layer: the boundary is this kernel, named as such. Each call is one
syscall, and `errno.zig` holds the convention they share — negative is an error,
nothing else is.

### Execution Model
Fragile uses a multi-process architecture.

The parent process initializes the listening socket and spawns worker processes.  
Each worker runs an independent event loop and accepts connections directly.

Workers do not share state.  
No synchronization or locking is used.

Load is distributed by the kernel using `SO_REUSEPORT`.  
Each worker is a complete and isolated server instance.

### Memory Model
Memory is mapped once, at startup, by the worker that owns it.

Each worker maps its connection table (`MAX_CONNECTIONS` slots) with `mmap` and
releases it at shutdown. Nothing is allocated per connection or per request.

Connection slots are not initialized. Anonymous pages are zero-filled by the
kernel, and zero is the empty slot. Pages fault in as connections arrive, so an
idle worker holds no buffers.

Request and response buffers are fields of `Connection`:

```
read_buf    4 KiB    request bytes
header_buf  1 KiB    serialized response header
scratch     8 KiB    small response bodies
```

Bodies larger than `scratch` are not buffered. They are sent from their file
descriptor with `sendfile`.

There is no allocator. There is no heap. The bound is declared at startup, and
the kernel is the only source of memory.

### Deadlines
Waiting is bounded. A connection that stops making progress is answered and
released.

```
IDLE_TIMEOUT_MS     5000    silence allowed before a connection is swept
SWEEP_INTERVAL_MS   1000    epoll timeout, and how often the table is swept
MAX_DRAIN_BYTES     64 KiB  discarded before a close gives up on draining
```

A request begun and never finished is incomplete input, and incomplete input is
rejected: it is answered `408` rather than waited on. A connection that sent
nothing asked nothing, and is closed without a response.

The loop owns the clock. It reads the monotonic clock once per wakeup, and
connections store the time they are given rather than reading it themselves.

It reads the wall clock there too, for `Date`. The two are not interchangeable:
a deadline measured against the wall clock could be moved by NTP, and a `Date`
taken from the monotonic clock would be counted from boot. A response carries
the second its wakeup began, so it can trail the clock by at most one sweep
interval.

Before closing, a connection drains. Closing a socket with bytes still unread in
its receive queue makes the kernel send RST, and an RST discards whatever the
peer has received but not yet read -- including the answer. Draining lets the
close send FIN instead, so the answer survives.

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
