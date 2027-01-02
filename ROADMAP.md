# Roadmap

A version is not a feature count.  
A version is a property that becomes true, and stays true.

Fragile is a specification. The implementation is that specification in
executable form. A version lands when the two can be shown to be the same
object.

No dates. A version lands when its property holds.

This document records what has landed and defines the next landing point. One at
a time. What follows that one is a sketch, not a promise: Fragile does not
reserve boundaries it cannot defend today.

## Releases

A release is a version whose property has been demonstrated, named so that it
can be pointed at.

It is a tag. A property that becomes true and stays true needs a point, not a
line: a branch would be a second copy of a history that already exists. The tag
message is the property and nothing else, so a reader who trusts the tag is
trusting exactly one sentence.

### The gate

A release may be cut only when, at that commit:

- `zig build test --summary all` passes, with nothing skipped
- `sh smoke.sh` passes, Coverage section included
- `zig fmt --check src/ build.zig` is clean
- every step of the version is marked landed here
- the compiler in `README.md` is the one `flake.lock` pins
- the vocabulary in `docs/SPECIFICATION.md` matches the switches it is
  transcribed from, and its response fields match what the serializer writes
- every requirement in `docs/CONFORMANCE.md` still cites a proof that exists

None of this is work done at release time. If the gate fails, the version had
not landed, and the document was wrong to say so.

### The compiler is part of the release

No libc, one compiler. `flake.lock` pins it and `README.md` names it. "It
builds" is not a property of the source alone, so a release states what it was
built with.

### Numbering

`vMAJOR.MINOR.PATCH`

**MINOR** counts properties. v0.1 is the first property that became true, v0.2
the second. A version with no property is not a version.

**PATCH** moves only to fix a released line after the mainline has passed it.
That is also the only thing a release branch would be for, so neither exists
until the first such fix is needed. Until then a patch number would name a line
with no tenant.

**MAJOR** becomes 1 when two things hold at once: the Scope list is closed —
every item in it implemented and proven — and every bound the implementation
declares has been reached. Scope closing is not enough on its own. A server that
announces 1.0 while never having held 2048 connections is making the kind of
undemonstrated claim this project exists to refuse.

v0.3 closes the Scope list: `Message framing within a stream` is its last
unimplemented item. The bound is v0.4. **1.0 is therefore the release after
v0.4, and v0.3 is a release under 0.x** — the Scope being closed is not the same
as its claims being true.

### Where `master` begins

This section said the mainline takes its name at the first release, and that
`master` is cut at the release commit. That is not what happened, and the
reasoning is worth keeping rather than quietly rewriting.

`master` was cut at the commit where the last known deviation from RFC 9112
closed, with no tag. The question the branch answers turned out not to be "what
was released" but "what satisfies the specification", and those came apart: four
readings of the RFC found fifteen deviations, and the fifteenth closed long after
v0.3's property held. Cutting at a release would have named a point where the
property was true and the conformance was not.

One line, renamed at a point that means something. `main` stopped being the
mainline there and was deleted: there is no second long-lived branch.

A release is still a tag, and the gate above is still what one is cut against.
Nothing has been tagged yet.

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
Update Scope and Structure in `README.md`. (Structure has since moved to
`docs/ARCHITECTURE.md`.)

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

`InvalidRequestLine` was removed in v0.2 step 3 for having no producer at all,
and reinstated in v0.3 step 4 when one appeared: a request line that does not
divide into three words is malformed, which is not the same as a method nobody
implements.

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

v0.3 found a second, and it is the protocol's own: a connection that has
announced `Connection: close` has discharged its obligation, and pipelined bytes
sitting behind that announcement are the client's to resend (RFC 9112 9.6). The
announcement is what makes it defined rather than silent.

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

## v0.2 — The answer is defined — landed

> Every byte Fragile serves is accompanied by a declaration of what it is.
> A representation whose type cannot be declared is not served.

v0.1 made Fragile strict about what it receives. v0.2 makes it strict about what
it sends.

Three requests, for an HTML document, a stylesheet and an image, are answered
with byte-identical headers:

```
HTTP/1.1 200 OK          HTTP/1.1 200 OK          HTTP/1.1 200 OK
Content-Length: 213      Content-Length: 18       Content-Length: 100
Connection: close        Connection: close        Connection: close
```

No `Content-Type`. No `Date`.

The Philosophy opens by refusing what this requires:

> Most servers are permissive.  
> They accept garbage, guess intent, and recover from ambiguity.

Fragile hands over bytes and says nothing about them, so the client must inspect
them to find out. The ambiguity is not resolved — it is delegated, and the
delegate is asked to be permissive on Fragile's behalf.

`Date` is the same shape of problem from the other side. RFC 9110 §6.6.1 makes it
a MUST for an origin server with a clock, in every 2xx and 4xx. Fragile rejects a
request for a missing `Host` while omitting a required field of its own. That is
not strict. It is demanding.

### Steps

Each step is independently landable, in order.

#### 0. Admit the two clauses, in writing — landed

Scope says RFC 9110 is out of scope. `Content-Type` and `Date` are RFC 9110. The
document changes before the code does, and it names what it admits:

> RFC 9110 is out of scope except where the wire requires it of an origin
> server: `Date` (§6.6.1) and `Content-Type` (§8.3). Nothing else.

The exception is a closed list, not a direction of travel.

**Done when:** Scope names exactly which parts of RFC 9110 are in scope, and the
list is closed.

#### 1. Name every representation — landed

`src/http/media.zig`: extension → media type, as an exhaustive `switch` over a
declared set. The chain v0.1 built gains one more link, and a type that is not
named cannot reach the wire.

The set is closed. It grows by decision, not by default:

| extension | media type |
| --- | --- |
| `.html` | `text/html; charset=utf-8` |
| `.css` | `text/css; charset=utf-8` |
| `.js` | `text/javascript; charset=utf-8` |
| `.json` | `application/json` |
| `.txt` | `text/plain; charset=utf-8` |
| `.svg` | `image/svg+xml` |
| `.png` | `image/png` |
| `.jpeg`, `.jpg` | `image/jpeg` |
| `.ico` | `image/x-icon` |
| `.woff2` | `font/woff2` |

The charset is declared, not detected. Fragile does not read a file to find out
what it is; the declaration is a constraint on the document root, and a document
root that violates it is misconfigured, not misread.

**A file whose type is not named is not served.** It answers `404`: the document
root is not a filesystem, it is a set of declared representations, and a file
Fragile cannot name is not among them. This is the decided behavior — an
undeclared extension disappears from the server until its type is declared.

`Response` gains the type, and gains it by construction. `reject(status)` builds
an answer with no body and no type; a second constructor builds a representation
and cannot be called without one. Two constructors, each total, so no 200 can be
assembled untyped.

**Done when:** no `200` leaves without a `Content-Type`, and a file whose
extension is not in the table is not served.

#### 2. Say when — landed

`net/sys/time.zig` gains the wall clock; `http/date.zig` formats an IMF-fixdate
from it. Pure function, fixed width, no allocation — a civil-date conversion and
a weekday, both arithmetic.

Every response carries it, rejections included: §6.6.1 says 2xx **and** 4xx, and
Fragile's answers are all one or the other.

The clock is read once per wakeup already. Whether the formatted string is also
cached per second is a question for measurement, not for now.

**Done when:** every response carries a `Date`, and the formatting is tested
against known timestamps.

#### 3. Prove it on the wire — landed

Every declared media type is served and checked in `smoke.sh`, an undeclared
extension is shown to answer `404`, and `Date` is shown present on both a `200`
and a `400`.

The coverage check grows a third claim: every entry in the media table appears in
`smoke.sh`, checked against the source the way the statuses and reasons already
are. A type added without a wire test does not pass quietly.

**Done when:** every media type in the table is proven on a socket, and the
coverage check fails naming any that is not.

### Not in v0.2

- Request bodies delivered to handlers
- Content negotiation (`Accept`, `Vary`)
- Conditional requests and caching (RFC 9111)
- `ETag`, `Last-Modified`
- Any further part of RFC 9110

## v0.3 — The message ends where it ends

> A message ends where its framing says it ends. The bytes after it are the next
> message, and they are answered too.

v0.1 made the rejection total. v0.2 made the answer defined. v0.3 is not the next
thing after those: it is a hole in the first one.

### Two requests, one segment

Sent together, as RFC 9112 §9.3 permits a client to do:

```
GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\n\r\n
```

```
responses: 1  (expected 2)
    HTTP/1.1 400 Bad Request
```

The valid `GET` is rejected. `http1/parser.zig` treats the second request's bytes
as a body the first request never declared:

```zig
// Reject body without Content-Length
if (buf.len > body_start and content_length == null)
    return error.InvalidContentLength;
```

RFC 9112 §6.3 is explicit: a request with neither `Content-Length` nor
`Transfer-Encoding` **has no body**. Bytes past the header terminator are the
next message. The check conflates "the buffer still holds bytes" with "this
message has a body", and is wrong as written.

Give the first request a `Content-Length: 0` and it breaks the other way:

```
responses: 1  (expected 2)
    HTTP/1.1 200 OK
```

The first is answered. The second disappears when `reset` sets `read_pos` to
zero, and the client waits for an answer that never comes until the deadline
closes the connection — silently, because with `read_pos` zeroed there is no
received byte left for the sweep to see.

### One cause

`parse` returns a `Request` and never says **how many bytes the message
consumed**. The caller cannot know where the next message begins, so it either
mistakes the remainder for a body or throws it away.

And v0.1's property does not hold:

> no received byte reaches a closed socket without a response

Those bytes were received. They got nothing.

### Why this precedes the measurement

*After v0.2* put the unmeasured bound first. This displaces it, on one rule:

**A claim that is false outranks a claim that is merely undemonstrated.**

2048 connections have not been reached, but nothing says the bound is wrong.
Framing is wrong now, on valid input, in the property v0.1 declared landed.

No Scope amendment is needed: message framing is RFC 9112, already in scope. The
in-scope list gains a line naming it, which is clarification rather than
expansion.

### Steps

Each step is independently landable, in order.

#### 0. Say where a message ends — landed

`parse` reports the length of the message it parsed, alongside the request.

The body check above is removed as incorrect framing, not relaxed. With it goes
one of `InvalidContentLength`'s two producers; a non-numeric `Content-Length`
remains, so the reason keeps a producer and stays reachable. `rejection.zig` and
the table at the top of `smoke.sh` are corrected to match — a rejection reason
whose meaning narrows is a specification change, and the specification is those
two files.

**Done when:** `parse` reports where the message ends, and no well-formed request
is rejected because of bytes that follow it.

#### 1. Carry the remainder — landed

`Connection.reset` compacts rather than zeroes: bytes beyond the finished message
move to the front of the buffer, and `read_pos` keeps them.

This step was expected to change no behavior, on the reasoning that nothing looks
at the remainder until an event a pipelining client will not send. That was
wrong, and wrong in a useful direction. The remainder leaves `read_pos` above
zero, so the sweep sees a connection in `reading` that has received something,
and answers it `408` instead of dropping it:

```
before:  200            (the second request vanishes)
after:   200, then 408  (the second request is answered, wrongly)
```

v0.1's invariant is restored here: a received byte is answered. Step 2 makes the
answer the right one.

**Done when:** a byte received and not yet consumed survives the response that
preceded it.

#### 2. Answer what is already buffered — landed

After a response completes on a reused connection, the loop parses again instead
of waiting for an event. A message already in the buffer is answered.

Order falls out of the structure rather than needing a mechanism: one message is
processed at a time, and the next begins only after `finishResponse`, so
responses leave in request order as HTTP/1.1 requires. Depth is bounded by
`read_buf`, so no pipeline can ask for unbounded work.

The continuation sits in the `rearm_read` arm and recurses back through
`sendResponse`, once per buffered message. `read_buf` is 4 KiB and the shortest
message a client can send is 27 bytes, so the depth is bounded by the buffer
rather than by the peer.

A pipeline longer than the buffer still works: messages are answered until the
remainder is incomplete, and the next read appends to it. Measured at 140, 300
and 1000 requests in one segment, the third of which stops at 800 -- the
keep-alive limit, announcing itself with the one `Connection: close` it is
supposed to send. A bound that had never been reached before, reached by
accident while testing something else.

**Done when:** two requests in one segment receive two responses, in order, with
and without `Content-Length`.

#### 3. Prove it on the wire — landed

`smoke.sh` gains pipelined pairs, both framings, and an ordering check.

The ordering check sends `/nope` first, so a pass cannot be an accident of both
answers being the same code. Six assertions in all, and they are specification
rather than profile: any implementation of HTTP/1.1 Strict has to satisfy them,
which is not true of the media table or the document root beside them.

The helper is wrapped in `timeout`. A server that answers the first request and
then stops would hold the connection open, and a suite that stalls reports
nothing at all -- which is worse than reporting a failure.

v0.1's invariant is re-proven rather than assumed: a received byte is answered.
That is the claim this version exists to restore, so it is checked on a socket.

**Done when:** a pipelined request is answered in `smoke.sh`, and the suite fails
if it stops being.

#### 4. Close the deviations the freeze exposed — landed

Freezing the vocabulary meant reading the document against RFC 9112 rather than
against the code, and fourteen places came back where they disagree. Eight came
from the first pass, two from a second, three from a third and one from a
fourth -- which is its own finding about how much one pass is worth.

The first two passes read the parser. The third and fourth read the responses,
and both found something there: a MUST that was missing, and two answers about
one URI that contradicted each other. A suite that only asks what is rejected
will not notice either. They are not
framing, so they are not what this version is named after. They are closed here
anyway: a release that tags a specification should not tag one with known
deviations in it.

Three of them are Fragile being wrong rather than strict. It rejects messages
RFC 9112 calls well formed, which is the opposite of what Scope claims:

| deviation | clause | status |
| --- | --- | --- |
| `Host:x` rejected -- OWS is optional | §5.2 | landed |
| `Connection: keep-alive, close` ignored | §9.6 | landed |
| absolute-form rejected, an explicit MUST | §3.2.2 | landed |

Four are Fragile being looser than the RFC, which is the same failure facing the
other way:

| deviation | clause | status |
| --- | --- | --- |
| `Content-Length: +0` accepted; `1*DIGIT` | §6.2 | landed |
| field-name accepts non-token characters | RFC 9110 §5.6.2 | landed |
| a fragment in the request-target served as part of a filename | §3.2.2 | landed |
| obs-text in a field value rejected, where it is opaque data | RFC 9110 §5.5 | landed |

Two were in what Fragile sends rather than in what it accepts:

| deviation | clause | status |
| --- | --- | --- |
| no `Allow` on a `405`, which is a MUST | RFC 9110 §15.5.6 | landed |
| `405` for a resource that is not there, contradicting the `404` `GET` gives it | RFC 9110 §15.5.6 | landed |

And four are answers of the wrong kind:

| deviation | clause | status |
| --- | --- | --- |
| bare LF answered `408` after five seconds, not `400` | §2.2 | landed |
| a query was taken as part of the path, so every request carrying one answered `404` | §3.2.1 | landed |
| a malformed request line answered `501` or `400` depending on where it broke | §3 | landed |
| `Transfer-Encoding` beside `Content-Length` answered `501` rather than being rejected and closed | §6.1 | landed |
| a malformed HTTP-version answered `505`, as though it were a version | §2.3 | landed |

The last deserves its own note. A message with bare LF line endings is malformed,
and Fragile treats it as incomplete: it waits for a terminator that will never
arrive, and the deadline answers a timeout. The answer arrives, so v0.1 holds,
but the reason is wrong and it costs five seconds to give. It is the same
mistake, in a different place, as treating a following request as a body.

`HTTP/1.0` answering `505` is not on the list. RFC 9112 §2.6 expects a 1.1 server
to process it, so that one is a deliberate narrowing rather than an oversight --
but it was implicit, and a deliberate deviation that nobody wrote down is
indistinguishable from an accidental one. Profile names it.

The seventh was found last, while testing the sixth, and it had been there all
along: `#` is visible ASCII, and the old path check asked for nothing more, so
`/index.html#top` went looking for a file of that name.

Three further defects came out of the same tests, and they are not deviations --
they were in the code written to close the sixth, and none of them survived to a
merge:

- `/r?to=http://x/` answered `400`. The draft looked for `://` before the
  leading slash, so an ordinary path was read as an absolute-form with the
  scheme `/r?to=http`. A regression, introduced by the fix and caught by the
  fix's own tests.
- `http://h?q=1` gave a host of `h?q=1`. The authority ended at a slash and
  nothing else.
- `http://u@x/` took the userinfo as part of the host. The question could not
  arise before, because the form was rejected outright.

They are recorded because the distinction is worth keeping: a deviation is
something the specification got wrong, and a regression is something a fix got
wrong. Writing the tests before believing the change is what told them apart.

**Done when:** no message RFC 9112 calls well formed is rejected, nothing it
forbids is accepted, and every remaining divergence is a named decision in
Profile.

#### 5. Cut the release

The gate above is checked, and then three things are named in git.

`v0.1.0` and `v0.2.0` are tagged retroactively, at the commits where their
properties became true:

```
v0.1.0   8dd4c97   The rejection is total.
v0.2.0   233e3f9   The answer is defined.
```

This document has claimed both landed for some time while git could point at
neither. The tags do not rewrite anything; they record where something already
happened, which is the minimum a record owes a reader.

`v0.3.0` is tagged at the commit that completes step 3, and `master` is cut
there and made the default branch.

**Done when:** every version this document calls landed has a tag, `master`
points at the newest one, and the gate passed at each tagged commit.

### Not in v0.3

- Chunked transfer encoding
- More than one response in flight
- Responses out of request order
- The unmeasured bound, which is v0.4
- A release branch, and a PATCH number: neither has a tenant yet

## v0.4 — The bound is reached — landed

> Every slot the server declares can be held at once, and holding them all
> changes none of its answers.

v0.1 made the rejection total, v0.2 the answer defined, v0.3 the framing. Each
was a claim about correctness. v0.4 is the first claim about scale, and Scope
being closed since v0.3 means scale is the only thing left between here and 1.0.

`MAX_CONNECTIONS` was 2048 per worker, and no run had ever filled it. `wrk` had
been in the flake since the beginning without a single recorded number. A
declared bound that has not been reached is a claim, not a property — the same
distinction the numbering section draws for 1.0 itself.

So it was reached, and three things that only show at the bound were answered in
the reaching. None is a feature; each is the bound made true where it was only
asserted.

### Steps

Each step is independently landable, in order.

#### 0. Reach the bound and record it — landed

Four workers, 2048 slots each, filled exactly: `wrk -t4 -c8192` holds 8192
connections, 2048 to a worker. The 8193rd is accepted and closed, not dropped in
silence — the table's edge answers like every other edge here. The number exists
now, on a socket, where before there was only the constant.

**Done when:** a run holds `MAX_CONNECTIONS` on every worker at once, and the
connection past the last is answered rather than hung.

#### 1. Index the per-event lookup — landed

`findConnection` scanned the whole table for every event, comparing each slot's
descriptor, when the descriptor is already a small integer the kernel hands
back. At an empty table the scan is short and invisible; at a full one it is up
to 2048 comparisons per event, 2048 events per wakeup. A map from descriptor to
slot replaces the scan with a load.

A/B at a full table (`wrk -t4 -c8192`, ReleaseFast, the port checked empty
before each run):

```
            throughput     latency
scan        ~365k req/s    ~22.0ms
indexed     ~470k req/s    ~13.9ms
```

+28% and a third off the latency, and only at the full table: at a low one the
two are within noise. The cost was the scan, and it was the scan the bound
exposed.

**Done when:** an event finds its connection by indexing, and the full table no
longer costs what the empty one does not.

#### 2. Distribute the bound across workers — landed

`worker.zig` promised the kernel distributed connections by `SO_REUSEPORT`. It
did not: one socket was bound before the fork and the workers inherited it, so
`SO_REUSEPORT` had a single socket to work with and there was nothing to spread
across. Each worker now binds its own after the fork. The parent binds none: a
connection hashed to a socket no loop accepts on would wait unanswered.

Four workers, 4096 held connections, per-worker counts:

```
shared socket   872 .. 1158   (one carries a fifth more)
per worker     1002 .. 1053   (within five percent)
```

The aggregate bound of 8192 is four separate 2048s. If arrivals skew, the
busiest worker refuses while the others have room, and the 8192 is nominal. Even
arrival is what makes it real.

**Done when:** each worker binds its own listener, and connections land evenly
enough that no worker's table fills while another's has room.

#### 3. Bound the drain in time, not just in bytes — landed

A draining connection — answered, now reading the peer's leftover bytes so the
close does not RST the reply — was held by the same 5s idle deadline as a client
still trying to send, and that deadline reset on every byte drained. A peer could
trickle one byte at a time and hold a slot until the 64 KiB cap. A draining
connection gets `DRAIN_TIMEOUT_MS` instead, and its clock is not touched by the
bytes it discards, so the deadline runs from when draining began.

6000 oversized-then-silent connections, opened at once and left silent — the one
case the deadline governs:

```
before   held ~6000, reclaimed at ~5s
after    held ~3000 at peak, reclaimed at ~1s
```

Half the slots at the peak, reaped about as fast as they arrive, and cleared five
times sooner. This does not make the table immune to a flood that reconnects at
full rate — a bounded table accepting one connection per slot never is, and the
claim is the narrower true one: a drained connection is held only as long as
draining can legitimately need, and no trickle can stretch it.

**Done when:** a draining connection is reaped on a fixed short deadline, and no
sequence of bytes from the peer extends it.

### Not in v0.4

- Per-source connection limits. A flood that reconnects at full rate still fills
  the table; bounding it per source needs state the workers deliberately do not
  share, and is a decision for when it has a tenant, not before.
- A timer wheel for the sweep. The sweep is still linear over the table, and at
  this scale still costs nothing. Measurement has not asked for one.
- The body, and the release — both below.

## After v0.4

**The release.** v0.3 step 5 cuts the first tags, and has not run: `v0.1.0`,
`v0.2.0` and `v0.3.0` are named in this document and point at nothing in git. The
gate is unchanged, and now has one more property to check before it — v0.4's,
reached above. Nothing is tagged until it does.

**Then the body.** The parser already produces `Request.body` and
`Request.content_length`, and no handler consumes them. That stays correct until
a handler needs one: delivering bodies to handlers that may not interpret them
would rebuild the boundary step 0 removed, this time with the body as its
tenantless occupant. `POST` answers `405` because nothing is defined for it,
which is correct, not incomplete.

When a handler does need a body, Scope changes first, in writing. Then the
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
