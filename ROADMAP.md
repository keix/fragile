# Roadmap

A version is not a feature count.  
A version is a property that becomes true, and stays true.

Fragile is a specification. The implementation is that specification in
executable form. A version lands when the two can be shown to be the same
object.

No dates. A version lands when its property holds.

This document records what has landed and names the next landing. The landed
versions are folded to their property and what made it true; the steps that got
there are in git, where they belong. What comes after the next landing is a
sketch, not a promise: Fragile does not reserve boundaries it cannot defend
today.

## How a version lands

A **version** is a property. v0.1 is the first property that became true, v0.2
the second, and so on. A version with no property is not a version.

A **release** is a version whose property has been demonstrated, named so it can
be pointed at. It is a tag, not a branch: a property that becomes true and stays
true needs a point, not a line. The tag message is the property and nothing
else, so a reader who trusts the tag is trusting exactly one sentence.

### The gate

A release may be cut only when, at that commit:

- `zig build test --summary all` passes, with nothing skipped
- `zig build smoke` passes, Coverage section included
- `zig fmt --check src/ build.zig` is clean
- every step of the version is marked landed in its commits
- the compiler in `README.md` is the one `flake.lock` pins
- the vocabulary in `docs/SPECIFICATION.md` matches the switches it is
  transcribed from, and its response fields match what the serializer writes
- every requirement in `docs/CONFORMANCE.md` still cites a proof that exists

None of this is work done at release time. If the gate fails, the version had
not landed, and the document was wrong to say so.

The compiler is part of the release. No libc, one compiler: `flake.lock` pins it
and `README.md` names it. "It builds" is not a property of the source alone.

### Numbering

`vMAJOR.MINOR.PATCH`

**MINOR** counts properties.

**PATCH** moves only to fix a released line after the mainline has passed it.
That is the only thing a release branch would be for, so neither exists until
the first such fix is needed. Until then a patch number would name a line with
no tenant.

**MAJOR** becomes 1 when two things hold at once: the Scope list is closed —
every item in it implemented and proven — and every bound the implementation
declares has been reached. Scope closing is not enough on its own. A server that
announces 1.0 while never having held 2048 connections is making the kind of
undemonstrated claim this project exists to refuse.

v0.3 closed the Scope list. v0.4 reached the bound. Both conditions now hold, so
**1.0 is the next landing** — a release that asserts them, cut against the gate
like any other.

### Where `master` begins

`master` was cut at the commit where the last known deviation from RFC 9112
closed, with no tag. The question the branch answers turned out not to be "what
was released" but "what satisfies the specification", and those came apart: four
readings of the RFC found fifteen deviations, and the fifteenth closed long
after v0.3's property held. Cutting at a release would have named a point where
the property was true and the conformance was not. One line, renamed at a point
that means something; `main` was deleted, so there is no second long-lived
branch.

A release is still a tag, and the gate above is what one is cut against. Three
have been cut, retroactively, at the commits where their properties became true:

```
v0.1.0   8dd4c97   The rejection is total.
v0.2.0   233e3f9   The answer is defined.
v0.3.0   9431123   The message ends where it ends.
```

The tags do not rewrite anything; they record where something already happened,
which is the minimum a record owes a reader. v0.4 is on `master` now, so
`v0.4.0` is the next tag to cut against the gate; `v1.0.0` is the release after
it.

## Landed

### v0.1 — The rejection is total — `v0.1.0`

> Every byte sequence that enters Fragile ends, in bounded time, with exactly
> one defined response.

No feature, only totality. Three gaps closed: an oversized request, which had
closed the socket in silence, is answered `414` / `431` / `413`; an idle
connection, which had waited forever, is bounded and then `408`; and the eleven
reasons that had all become `400` each got their own status. A silent close
cannot be told from a crash, an unbounded wait is the last undefined state, and
one status for eleven reasons is a shrug — none is a rejection.

The chain from bytes to parser to rejection to status to bytes is an exhaustive
`switch` with no `else` at every link: a new rejection reason cannot reach the
wire undefined, because it cannot compile until it is named everywhere. Drift
between specification and implementation is prevented by the build, not by
discipline.

Writing the wire proof found the last two holes, which is the argument for
proving on a socket. `InvalidRequestLine` could not be produced and was removed;
`InvalidHeader` could not be produced either, and that one was a real defect —
`parse` never validated fields, so a malformed header was answered `200`. It
validates every field now. Scope said header parsing is strict; until then it
was strict only in the tests.

### v0.2 — The answer is defined — `v0.2.0`

> Every byte Fragile serves is accompanied by a declaration of what it is. A
> representation whose type cannot be declared is not served.

v0.1 made Fragile strict about what it receives; v0.2, about what it sends.
`media.zig` maps extension to media type as an exhaustive `switch` over a closed
set, and the chain gains a link: a type that is not named cannot reach the wire.
The charset is declared, not detected — a document root that violates it is
misconfigured, not misread. A file whose type is not named is answered `404`
while sitting on disk: the document root is a set of declared representations,
not a filesystem.

`Date` is the same demand from the other side. RFC 9110 makes it a MUST for an
origin server with a clock, in every 2xx and 4xx; Fragile rejecting a missing
`Host` while omitting a required field of its own was not strict but demanding.
Both clauses are a closed exception to RFC 9110 being out of scope, named in
writing before the code moved.

### v0.3 — The message ends where it ends — `v0.3.0`

> A message ends where its framing says it ends. The bytes after it are the next
> message, and they are answered too.

Not the next thing after v0.1, but a hole in it. Two requests in one segment, as
RFC 9112 permits, were mishandled both ways: without `Content-Length` the second
request's bytes were read as a body the first never declared and the valid `GET`
was rejected; with `Content-Length: 0` the second vanished and the client waited
for an answer that never came. One cause — `parse` never said how many bytes the
message consumed — so the caller could not find where the next began. v0.1's own
property did not hold: those bytes were received and got nothing.

`parse` now reports the message length, `reset` compacts the buffer rather than
zeroing it, and a reused connection re-parses what is already buffered, in
request order, bounded by the buffer. A false claim outranks an undemonstrated
one, which is why this displaced the unmeasured bound.

Then the freeze: reading the vocabulary against RFC 9112 rather than against the
code exposed fifteen deviations across four passes — three where Fragile was
strict but wrong (rejecting messages the RFC calls well formed), four where it
was looser than the RFC, two in what it sends (a missing `Allow` on `405`, a
`405` where `404` was owed), and the rest answers of the wrong kind (a bare LF
waited on instead of refused, a query taken as a path, a malformed version
answered as a version). All closed. Three further defects in the same tests were
regressions, not deviations — the distinction between what the specification got
wrong and what a fix got wrong is worth keeping, and writing the tests before
believing the change is what told them apart.

### v0.4 — The bound is reached — `v0.4.0` pending

> Every slot the server declares can be held at once, and holding them all
> changes none of its answers.

The first property about scale. `MAX_CONNECTIONS` was 2048 per worker and no run
had ever filled it; a declared bound that has not been reached is a claim, not a
property. Four workers times 2048 were filled exactly, the connection past the
last answered rather than hung, and three things that only show at a full table
were closed in the reaching:

- **The per-event scan.** `findConnection` scanned the whole table per event; a
  descriptor-to-slot map replaced it with a load. At a full table, `+28%`
  throughput and a third off the latency; at a low one, within noise — the cost
  was the scan, and only the full table exposed it.
- **The distribution.** `SO_REUSEPORT` was promised but one socket was bound
  before the fork and shared, so there was nothing to spread across. Each worker
  now binds its own, and four separate 2048s fill evenly (per-worker spread went
  from `872..1158` to `1002..1053`) — which is what makes the aggregate real.
- **The drain.** A draining connection, already answered, was held by the 5s
  idle deadline, and that deadline reset on every byte drained. It now gets a
  short deadline that runs from when draining began, so a flood of answered-
  then-silent connections is reclaimed in ~1s not ~5s and no trickle extends it.

The drain step does not claim immunity: a bounded table that accepts one
connection per slot is not flood-proof, and the record says so rather than
rounding up.

## Next

**1.0.** The two conditions the numbering sets — Scope closed, every declared
bound reached — both hold as of v0.4. 1.0 is the release that asserts them. It
adds no property; it is the point at which the 0.x line is shown to be what it
claimed, cut against the gate once `v0.4.0` closes the 0.x line.

**Then the body.** The parser already produces `Request.body` and
`Request.content_length`, and no handler consumes them. That stays correct until
a handler needs one: delivering bodies to handlers that may not interpret them
would rebuild the boundary v0.1 removed, with the body as its tenantless
occupant. `POST` answers `405` because nothing is defined for it, which is
correct, not incomplete. When a handler does need a body, Scope changes first,
in writing. Then the boundary. Then the code. Not before.

Per-source connection limits and a timer wheel for the sweep are the same kind
of thing: a flood that reconnects at full rate still fills the table, and the
sweep is still linear over it, but neither has a tenant yet. They land when
measurement asks for them.

## Invariants

Every version preserves these. A change that breaks one is a different project.

- No libc. The boundary is the kernel.
- No allocation per connection or per request. The bound is declared at startup.
- Workers share no state. No locks.
- The handler boundary is `Handler(Request) → Response`, and it is pure.
- Parsing is a pure function over bytes. No I/O, no ambiguity resolution.
- Nothing is implicit. If the structure is not defined, it is rejected.
