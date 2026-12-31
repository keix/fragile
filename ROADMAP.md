# Roadmap

A version is not a feature count.  
A version is a property that becomes true, and stays true.

Fragile is a specification. The implementation is that specification in
executable form. A version lands when the two can be shown to be the same
object.

No dates. A version lands when its property holds.

This document defines one landing point. What follows it is a sketch, not a
promise. Fragile does not reserve boundaries it cannot defend today.

## v0.1 — The rejection is total — landed

> Every byte sequence that enters Fragile ends, in bounded time,
> with exactly one defined response.

No feature is added in v0.1. Only totality.

The Philosophy already claimed this:

> Invalid input is rejected. Ambiguity is not resolved.

The implementation did not satisfy it. Three gaps, all now closed.

| gap | before | now |
| --- | --- | --- |
| oversized request | TCP close, no response | `414` / `431` / `413`, then close |
| idle connection | waits forever | bounded, then `408` |
| rejection reason | eleven reasons became `400` | one status per reason |

A silent close is not a rejection.  
It cannot be distinguished from a crash.

An unbounded wait is not a rejection.  
It is the last undefined state in the lifecycle.

One status for eleven reasons is not a specification.  
It is a shrug.

### The chain of totality

```mermaid
flowchart LR
    B[bytes] --> P[parser]
    P -->|Error| J[rejection]
    J -->|Status| S[serializeHeader]
    S --> W[bytes]
```

Every arrow is an exhaustive `switch` with no `else`.

A new rejection reason cannot reach the wire undefined.  
It cannot compile until it is named at every link.

Drift between specification and implementation is not prevented by discipline.
It is prevented by the build.

### Steps

Each step is independently landable, in order.

#### 0. Remove speculative boundaries — landed

Delete `src/payload/` and `src/http/gate.zig`.  
`Loop` and `Worker` drop the `gates` parameter.  
Update Scope and Structure in `README.md`.

`payload/` promises content interpretation that Scope declares out of scope.
`error.NotImplemented` is an undefined boundary in a tree that claims nothing is
implicit.

`gate.zig` has no caller. `main.zig` passes `&.{}`. Rejection lives in the
parser, and will live there for as long as the scope is RFC 9112. A boundary
with no tenant grows with features by definition.

`parseHeaderLine` was exported for the gate alone. It becomes private, and its
tests keep defining header field syntax.

Both return when a real tenant exists. Until then, git remembers them.

**Done when:** every file under `src/` is reachable from `main.zig` and defines
behavior that exists.

#### 1. Name every rejection — landed

Add `src/http/rejection.zig`: the rejection table, `parser.Error → Status`.  
Extend `status.zig` and the templates in `response.zig`.  
`Loop.sendError` becomes `Loop.reject`, and answers with the named status.

| reason | status |
| --- | --- |
| `InvalidRequestLine` | 400 Bad Request |
| `InvalidPath` | 400 Bad Request |
| `InvalidHeader` | 400 Bad Request |
| `InvalidContentLength` | 400 Bad Request |
| `MissingHost` | 400 Bad Request |
| `DuplicateHost` | 400 Bad Request |
| `DuplicateContentLength` | 400 Bad Request |
| `ObsoleteLineFolding` | 400 Bad Request |
| `InvalidMethod` | 501 Not Implemented |
| `TransferEncodingNotSupported` | 501 Not Implemented |
| `InvalidProtocol` | 505 HTTP Version Not Supported |
| `Incomplete` | none — not a rejection |

`statusOf` returns `?Status`. `null` says the message is incomplete, not
invalid, and more bytes may complete it. The loop acts on the absence of a
status and no longer names a single protocol error of its own. Step 3 bounds how
long that absence may last.

`HTTP/1.0` answers `505`, not `400`. The request is well formed. The version is
refused.

An unrecognized method token answers `501`. A recognized method with no handler
answers `405`. The distinction is the specification.

A rejection carries no body. The status line states the reason, and
`Content-Length: 0` leaves nothing to interpret.

**Done when:** `parser.Error` has no variant without a status, and the mapping
compiles without `else`.

#### 2. Answer oversized input — landed

`parser.overflow` classifies a buffer that reached capacity without completing a
message. The reason names the part that did not fit:

| condition | status |
| --- | --- |
| request line unterminated at capacity | 414 URI Too Long |
| header block unterminated at capacity | 431 Request Header Fields Too Large |
| body beyond capacity | 413 Content Too Large |

`Overflow` is a separate error set from `Error`, because `parse` is
capacity-blind and can never return one. Each set has its own total mapping, and
`statusOfOverflow` returns a `Status` rather than `?Status`: an overflow is
always a rejection, since no further byte can complete the message.

The buffer is answered as soon as it is known to be full, not on the next read.
A full buffer that is not a message can never become one, and waiting would
answer `408` to something that is not a timeout.

The handler boundary narrows in the same step:

```
Handler(Request) → Response        // was: anyerror!Response
```

A handler cannot fail. Failure is behavior, and behavior is a Response — a
missing file answers `404`, an unreachable upstream answers `502`. With
`anyerror` gone, the loop has no handler error to swallow, and the last silent
close on a well formed request disappears with it.

**Done when:** no received byte reaches a closed socket without a response.

A close with no response is correct in exactly one case: there is no peer left
to answer. A read error or EOF is that case. Nothing else is.

#### 3. Bound every connection in time — landed

`epoll_wait` takes a timeout. `Connection` records last activity. Idle
connections are swept and answered with `408 Request Timeout`.

`Incomplete` stops meaning "wait" and starts meaning "wait, with a deadline".
Incomplete input is then rejected, as Scope says it is.

The sweep distinguishes two silences. A connection that began a request and
stopped is holding incomplete input, and is answered `408`. A connection that
sent nothing asked nothing, and is closed without a response — there is no
received byte, so nothing is owed.

The loop owns the clock. It reads the monotonic clock once per wakeup and hands
the reading to every connection it touches, so the clock is read once per
wakeup rather than once per event. `connection.zig` stores time and never reads
it, which keeps it free of policy.

A linear sweep over `MAX_CONNECTIONS` costs nothing at this scale. It needs no
timer wheel, and will not get one until measurement demands it.

The deadline also makes the close safe. Closing a socket while bytes sit unread
in its receive queue makes the kernel send RST, and an RST discards whatever the
peer has received but not yet read — including the rejection just written. A
client still sending when it is rejected can therefore lose its answer.

The connection gains a `draining` state. On the close path it half-closes, then
reads and discards until the peer closes, the cap is reached, or the deadline
ends it. The close then sends FIN, and the answer survives. Measured over twenty
runs per case:

```
            before          after
414    answered  9/10   answered 20/20
431    answered 10/10   answered 20/20
413         —           answered 20/20
```

**Done when:** a connection that sends nothing is answered and released within
the deadline, no slot is held by a client that never speaks, and a rejection
written to a still-sending peer is not destroyed by the close that follows it.

#### 4. Prove it on the wire — landed

`smoke.sh` covers every variant of `parser.Error` and every `Status`.

Unit tests define the accepted syntax. Smoke tests define the answer. v0.1
claims a property about bytes on a socket, so the proof belongs on the socket.

The coverage claim is itself checked. `smoke.sh` reads the `Status` enum and the
`Error` set out of the source and fails, naming what is missing, if either
contains something no wire test exercises. A status added without a wire test
does not pass quietly.

Writing the proof is what found the last two holes, which is the argument for
putting this step last and not skipping it:

**`InvalidRequestLine` could not be produced.** `parse` searched for the request
line terminator inside a slice that always contains it, because the header
terminator had already been found. The variant was removed, and the search
rewritten so the impossible branch does not exist rather than being asserted:

```zig
const line_end = std.mem.indexOf(u8, buf[0..header_end], "\r\n") orelse header_end;
```

**`InvalidHeader` could not be produced either, and that one was a real defect.**
`parseHeaderLine` defined field syntax in seven tests, and `parse` never called
it. `findHeader` skipped malformed fields instead of rejecting them, so
`GET / HTTP/1.1` with `X Bad: v`, or a control character in a field value, was
answered `200`. A malformed `Host` was rejected only by accident, as
`MissingHost`, because the broken line could not be found.

`parse` now validates every field. Scope says header parsing is strict; until
this step it was strict only in the tests.

**Done when:** every rejection reason and every status appears in `smoke.sh`.

### Not in v0.1

- Request bodies delivered to handlers
- Content interpretation (JSON, form, multipart)
- Routing beyond method dispatch
- Chunked transfer encoding
- TLS, HTTP/2, caching
- Performance work

Performance is not a goal. It is a consequence of the bound.

## After v0.1

The next question is the body.

The parser already produces `Request.body` and `Request.content_length`. No
handler consumes them. `POST` answers `405` because nothing is defined for it,
which is correct, not incomplete.

When a handler needs a body, `gate.zig` returns with its first real tenant —
policy above syntax, such as a size limit — and `payload/` returns with an
implementation rather than a stub. Scope changes first, in writing. Then the
boundary. Then the code.

Not before.

## Invariants

Every version preserves these. A change that breaks one is a different project.

- No libc. The boundary is the kernel.
- No allocation per connection or per request. The bound is declared at startup.
- Workers share no state. No locks.
- The handler boundary is `Handler(Request) → Response`, and it is pure.
- Parsing is a pure function over bytes. No I/O, no ambiguity resolution.
- Nothing is implicit. If the structure is not defined, it is rejected.
