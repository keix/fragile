# Specification

HTTP is a contract over bytes.  
It defines how text is structured, not how it is interpreted.

Fragile defines a strict subset of HTTP/1.1.  
Ambiguity is not tolerated.

This document is the specification, and the suites freeze it: `zig build test`
defines the syntax Fragile accepts, `zig build smoke` defines the answer it
gives, and the tables below are read out of the source rather than written
beside it.

There is no copy of this elsewhere. A specification kept somewhere the code
cannot reach would drift from it, and a specification that has drifted is worse
than none: it is a claim with nothing behind it.

It lives in the document root Fragile serves, and Fragile will not serve it:
`.md` is not a type the media table names, so a request for this file is
answered `404` while it sits on disk. The specification is readable here, by a
person; it is not a representation the server holds.

## Reference
RFC 9112 — HTTP/1.1  
https://www.rfc-editor.org/rfc/rfc9112

RFC 9110 - HTTP Semantics  
https://www.rfc-editor.org/rfc/rfc9110

RFC 9111 - HTTP Caching  
https://www.rfc-editor.org/rfc/rfc9111

This implementation defines message syntax (RFC 9112).  
Caching (RFC 9111) is intentionally out of scope.

So is semantics (RFC 9110), except where the wire requires it of an origin
server: `Date` (§6.6.1), `Content-Type` (§8.3) and `Allow` (§15.5.6). Nothing
else.

`Allow` joined the list late. It is a MUST on a 405, and its absence went
unnoticed through three readings of this document because every one of them read
what Fragile accepts and none read what it sends.

The exception is a closed list, not a direction of travel.

## Scope
Fragile defines a strict HTTP/1.1 (RFC 9112) message layer.

It accepts well-formed and unambiguous input.  
Invalid or incomplete input is rejected.

The implementation operates at the syntax level only.  
It does not interpret message semantics.

The following are in scope:

- Request line parsing (method, request-target, HTTP-version)
- Request-target forms: origin, absolute, authority, asterisk
- Header parsing (strict format)
- Content-Length handling
- Message completeness validation
- Message framing within a stream (pipelined requests)
- The `chunked` transfer coding (RFC 9112 §7.1), which a recipient MUST read
- Response serialization
- Representation metadata (`Content-Type`, `Date`)
- Response fields the wire requires (`Allow` on a 405)
- Connection lifecycle management (keep-alive)

The following are out of scope:

- HTTP semantics (RFC 9110), beyond the two clauses named above
- Caching (RFC 9111)
- Content interpretation (e.g. JSON, form, multipart)
- Transfer codings other than `chunked` (e.g. `gzip`)

Scope defines the protocol boundary, not the architecture.

## Profile
Scope says what the specification covers. This section says what this server
chose within it.

The distinction matters because the two are not equally binding. A second
implementation of HTTP/1.1 Strict would have to answer `505` to `HTTP/1.0` and
`400` to a missing `Host`. It would not have to serve files, name `.woff2`, or
refuse a symlink. Those are this server's answers to questions the specification
leaves open.

**It serves representations, not files.** The document root is not a filesystem.
It is a set of declared representations: a file whose type Fragile cannot name
is not among them, and answers `404`. The set is the Representation table below.

**It does not interpret a query.** RFC 9112 3.2.1 makes the query a component
of the request-target beside the path. Fragile resolves the path and discards
the query, so `/a.css` and `/a.css?v=1` are the same representation. A server
with resources that read their query would answer differently, and would still
conform.

**It declares the type of what it serves, and does not inspect it.** The
declaration constrains the document root rather than describing it, so a root
that contradicts it is misconfigured rather than misread.

**A representation is the file itself, not a link to it.** The final path
component is opened with `O_NOFOLLOW`, so a symlink in the document root is not
served. An intermediate symlinked directory is still resolved; containing that
needs `openat2` with `RESOLVE_BENEATH`, which this kernel layer does not expose
yet.

**It refuses `HTTP/1.0`.** RFC 9112 2.6 expects a 1.1 server to process a 1.0
message. Fragile answers `505`: the request is well formed and the version is
refused. This is the one place the profile is narrower than the RFC by
intention rather than by oversight, and it is written here so the two can be
told apart.

**It implements `GET` and `HEAD`.** Which methods have handlers is a profile
decision; the rule that chooses between `501`, `405` and `404` is not. A method
nobody implements answers `501`. A method this server has no handler for answers
`405` when the target is a resource it holds, and `404` when it is not -- since
`405` and its `Allow` both speak about a resource, and neither can speak about
one that is absent. An unrecognized
method token is not implemented anywhere and answers `501`. A method this
specification recognizes, for which this server has no handler, answers `405`.

**Its bounds are numbers, and the numbers are its own.** The read buffer decides
when a request becomes `414`, `431` or `413`; the idle deadline decides when
silence becomes `408`; the keep-alive limit decides when a connection is told to
close. That these bounds exist and are answered rather than hidden is the
specification. The values are constants at the top of `src/server/loop.zig` and
`src/server/connection.zig` -- another implementation would choose different
ones and still conform.

## Vocabulary

Each table below is an exhaustive switch somewhere in `src/http/`, so a value
that is not here cannot reach the wire. The first is the exception: the fields a
response may carry are a list, not a switch, and the only thing keeping it
honest is that one file writes them all.

The tables are transcribed from those switches by hand. Between releases nothing
checks that they still match; the release gate is where they are confirmed, and
the tag is what freezes them.

### Response fields

Every field Fragile can put on the wire, and when. There are no others: the
serializer writes these and the status line, and nothing assembles a header
anywhere else.

| field | sent | clause |
| --- | --- | --- |
| `Content-Length` | on every response | RFC 9112 §6.2 |
| `Date` | on every response | RFC 9110 §6.6.1 |
| `Content-Type` | on a representation, and only there | RFC 9110 §8.3 |
| `Allow` | on a `405`, and only there | RFC 9110 §15.5.6 |
| `Connection: close` | when the response ends the connection | RFC 9112 §9.6 |

This table was added after `Allow` was found missing. The rejection table below
had been read four times and the response side none, because there was nothing
here to read: a vocabulary that lists only what arrives describes half a
protocol.

### Status

Every status the server can serialize. There are no others:
`serializeHeader` switches over this enum without an `else`.

| code | reason phrase | name |
| --- | --- | --- |
| 200 | OK | `ok` |
| 400 | Bad Request | `bad_request` |
| 404 | Not Found | `not_found` |
| 405 | Method Not Allowed | `method_not_allowed` |
| 408 | Request Timeout | `request_timeout` |
| 413 | Content Too Large | `content_too_large` |
| 414 | URI Too Long | `uri_too_long` |
| 431 | Request Header Fields Too Large | `request_header_fields_too_large` |
| 501 | Not Implemented | `not_implemented` |
| 505 | HTTP Version Not Supported | `http_version_not_supported` |

### Rejection

Every reason the parser can return, and the status that answers it.
The mapping is an exhaustive switch: a reason cannot reach the wire
without appearing here.

| reason | answered with |
| --- | --- |
| `Incomplete` | nothing -- not a rejection |
| `InvalidLineEnding` | `bad_request` |
| `InvalidRequestLine` | `bad_request` |
| `FramingConflict` | `bad_request` |
| `MalformedVersion` | `bad_request` |
| `ChunkedNotFinal` | `bad_request` |
| `InvalidChunk` | `bad_request` |
| `InvalidPath` | `bad_request` |
| `InvalidHeader` | `bad_request` |
| `InvalidContentLength` | `bad_request` |
| `MissingHost` | `bad_request` |
| `InvalidHost` | `bad_request` |
| `DuplicateHost` | `bad_request` |
| `DuplicateContentLength` | `bad_request` |
| `ObsoleteLineFolding` | `bad_request` |
| `InvalidMethod` | `not_implemented` |
| `TransferEncodingNotSupported` | `not_implemented` |
| `UnsupportedVersion` | `http_version_not_supported` |

### Overflow

A buffer that reached capacity without completing a message. Always a
rejection, so this mapping is total rather than optional.

| condition | answered with |
| --- | --- |
| `RequestLineTooLong` | `uri_too_long` |
| `HeaderFieldsTooLarge` | `request_header_fields_too_large` |
| `BodyTooLarge` | `content_too_large` |

### Representation

Every type the server can declare, and the extension that selects it.
A file whose extension is not here has no representation and is not
served.

| extension | media type |
| --- | --- |
| `.html` | `text/html; charset=utf-8` |
| `.css` | `text/css; charset=utf-8` |
| `.js` | `text/javascript; charset=utf-8` |
| `.json` | `application/json` |
| `.txt` | `text/plain; charset=utf-8` |
| `.svg` | `image/svg+xml` |
| `.png` | `image/png` |
| `.jpeg` | `image/jpeg` |
| `.jpg` | `image/jpeg` |
| `.ico` | `image/x-icon` |
| `.woff2` | `font/woff2` |
