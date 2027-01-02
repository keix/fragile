# Conformance

What RFC 9112 requires of a server that receives requests, and what in this
repository shows that Fragile does it. It sits beside the proof it maps to:
`wire.zig`, the suite `zig build smoke` runs.

Every row cites evidence by name: a unit test in `src/`, a `wire` check in
`wire.zig`, or both. The names are the ones the tests carry, so a reader can
open the file and find the row's proof where it runs.

Requirements binding a client, a sender, an intermediary or a user agent are not
listed. Fragile is none of those.

## How to read the levels

**MUST** and **MUST NOT** are obligations. **SHOULD** may be declined, and where
Fragile declines one the row says so and why: declining a SHOULD is a decision,
and an undocumented decision is indistinguishable from an oversight.

## Message parsing (§2.2)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §2.2 MUST | parse as octets in a superset of US-ASCII | the parser reads bytes, never a decoded string | `field-value: obs-text is opaque data, not a rejection` |
| §2.2 MUST | treat a bare CR as invalid, or replace it | rejected: `isFieldValue` admits neither CR nor LF | `field-value: controls and DEL are still not opaque data` |
| §2.2 SHOULD | ignore an empty line before the request-line | **declined.** Ignoring it recovers from a client's mistake; the refusal is the point, and only the reason for it was ever wrong | `request line: an empty line before the request line is not ignored` |
| §2.2 MUST | reject whitespace between start-line and first field, or consume those lines | rejected as obsolete line folding | `line folding: reject SP continuation`, wire `SP folding rejected` |
| §2.2 SHOULD | answer 400 and close on a message that does not match the grammar | every malformed message answers 400 and closes | wire `Coverage`, and every `(400)` section |

## Request line and target (§3, §3.2)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §3 SHOULD | answer 400 to an invalid request-line | `InvalidRequestLine` | `request line: a line that is not three words is malformed` |
| §3 SHOULD NOT | autocorrect and process | nothing is corrected; the parser only rejects | `request line: reject consecutive SP after method` |
| §3.2 MUST | answer 400 to a request lacking Host, carrying more than one, or carrying an invalid value | `MissingHost`, `DuplicateHost`, `InvalidHost` | `host: required`, `host: reject duplicate`, `host: a value that is not a host is rejected` |
| §3.2.2 MUST | accept the absolute-form | all four target forms are classified | `target: absolute-form is accepted`, wire `absolute-form served` |
| §3.2.2 MUST | ignore the Host field when the target carries an authority | the target's authority wins | `target: the absolute-form's authority overrides Host` |
| §2.3 / §3 | HTTP-version is `"HTTP/" DIGIT "." DIGIT` | malformed is 400, unsupported is 505 | `protocol: malformed versions are not declined, they are rejected` |

## Field syntax (§5)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §5.1 MUST | reject with 400 any whitespace between field name and colon | the name must be a token, and SP is not a tchar | `header: field-name reject space`, wire `space in field-name` |
| §5.2 MUST | reject an obs-fold, or replace it with SP | rejected | `line folding: reject HTAB continuation` |
| §5.2 | `field-line = field-name ":" OWS field-value OWS` | OWS is optional on both sides and trimmed | `header: OWS after the colon is optional`, `header: trailing OWS is not part of the value` |

## Message body (§6)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §6.1 MUST | be able to parse the chunked coding | `chunkedBodyEnd` walks it | `transfer-encoding: chunked is read, not refused`, wire `chunked is read` |
| §6.1 SHOULD | answer 501 to a transfer coding it does not understand | a coding stacked under chunked answers 501 | `transfer-encoding: chunked under another coding is not understood` |
| §6.1 MUST | close the connection after answering a request carrying both Content-Length and Transfer-Encoding | `FramingConflict` rejects, and rejections close | `framing: Transfer-Encoding beside Content-Length is a conflict`, wire `TE beside Content-Length` |
| §6.2 | `Content-Length = 1*DIGIT` | digits are checked before conversion | `content-length: reject a signed value` |
| §6.3 MUST | answer 400 when chunked is present but not the final coding | `ChunkedNotFinal` | `transfer-encoding: a coding that is not chunked last cannot be framed` |
| §6.3 MUST | answer 400 and close on an invalid Content-Length | `InvalidContentLength` | `content-length: reject anything that is not digits` |
| §6.3 MUST | consider a message incomplete if the indicated octets do not arrive | `Incomplete`, bounded by the deadline | `incomplete: body shorter than content-length`, wire `incomplete request` |

## Chunked coding (§7.1)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §7.1 MUST | be able to parse **and decode** the coding | `chunkedBodyEnd` parses; `decodeChunked` decodes | `decodeChunked: chunks are joined, framing is dropped` |
| §7.1 MUST | anticipate large hexadecimal numerals and prevent overflow | checked arithmetic; an unrepresentable size is a rejection | `chunkSize: large hexadecimal numerals do not wrap` |
| §7.1 SHOULD | treat parameters on the chunked coding as an error | `InvalidChunk` | `transfer-encoding: the chunked coding takes no parameters` |
| §7.1.2 MUST NOT | merge a trailer field into the header section | trailers are read past and discarded | `chunked: a trailer section is read past` |

## Connection management (§9)

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §9.3 SHOULD | support persistent connections | keep-alive is the default | wire `pipelined pair`, and `num_connects=0` over two requests |
| §9.3 MUST | read the entire request body, or close after responding | the body is within `message_len`; rejections close | `chunked: the next message begins where the chunked one ends` |
| §9.6 MUST | close after sending the final response on a connection carrying a close option | the close path drains, then closes | wire `close honoured` |
| §9.6 MUST NOT | process further requests on that connection | buffered requests behind a close are drained, not answered | wire `close in a list honoured` |
| §9.6 SHOULD | send a close option in that final response | every ending response carries it | wire `400 carries a Date` section, `close honoured` |

## Response requirements (RFC 9110)

Only the three clauses Scope admits. The rest of RFC 9110 is out of scope, and
out of scope is not the same as met.

| clause | requirement | met by | evidence |
| --- | --- | --- | --- |
| §6.6.1 MUST | send Date in 2xx and 4xx | every response carries one | wire `200 carries a Date`, `400 carries a Date`, `404 carries a Date` |
| §8.3 | declare the media type of a representation | the media table, exhaustively switched | wire `Media Types` section |
| §15.5.6 MUST | send Allow on a 405, listing what the resource supports | derived from the dispatch table | `allowed_methods: derived from the table, in declaration order`, wire `405 carries Allow` |
| §15.5.6 | 405 speaks about a target resource | a resource that is not there answers 404 instead | `dispatch: a missing resource answers 404 whatever the method` |

## What this table is not

It is not a proof of conformance. It is a map from each requirement to the thing
that would fail if the requirement stopped being met -- which is less than a
proof and a great deal more than an assertion.

Requirements absent from it are absent because Fragile is not the role they bind
or because Scope declines the part of the protocol they belong to. Neither of
those is the same as satisfying them.
