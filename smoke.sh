#!/bin/sh
# Smoke test for Fragile HTTP server
#
# Every rejection reason, every status and every media type is proven here, on
# a socket. Unit tests define the accepted syntax; these define the answer.
#
# The Coverage section at the end checks all three claims against the source,
# so none of them can be asserted without being true.
#
#   reason                        status
#   ----------------------------  ------------------------------------
#   (served)                      200 OK
#   (no such file)                404 Not Found
#   (method with no handler)      405 Method Not Allowed
#   Incomplete + deadline         408 Request Timeout
#   InvalidLineEnding             400 Bad Request
#   InvalidRequestLine            400 Bad Request
#   FramingConflict               400 Bad Request
#   ChunkedNotFinal               400 Bad Request
#   InvalidChunk                  400 Bad Request
#   InvalidPath                   400 Bad Request
#   InvalidHeader                 400 Bad Request
#   InvalidContentLength          400 Bad Request
#   MissingHost                   400 Bad Request
#   InvalidHost                   400 Bad Request
#   DuplicateHost                 400 Bad Request
#   DuplicateContentLength        400 Bad Request
#   ObsoleteLineFolding           400 Bad Request
#   InvalidMethod                 501 Not Implemented
#   TransferEncodingNotSupported  501 Not Implemented
#   MalformedVersion              400 Bad Request
#   UnsupportedVersion            505 HTTP Version Not Supported
#   RequestLineTooLong            414 URI Too Long
#   HeaderFieldsTooLarge          431 Request Header Fields Too Large
#   BodyTooLarge                  413 Content Too Large

set -e

PORT=8080
PASS=0
FAIL=0

# Build. `zig build smoke` has already built it and sets FRAGILE_NO_BUILD: a
# zig build nested inside one blocks forever on the cache lock.
[ -n "$FRAGILE_NO_BUILD" ] || zig build -Doptimize=ReleaseFast

# Start server
./zig-out/bin/fragile & PID=$!
sleep 0.3

cleanup() {
    kill $PID 2>/dev/null || true
}
trap cleanup EXIT

check() {
    name=$1
    expected=$2
    actual=$3

    if [ "$actual" = "$expected" ]; then
        echo "  [PASS] $name"
        PASS=$((PASS + 1))
    else
        echo "  [FAIL] $name"
        echo "    expected: $expected"
        echo "    actual:   $actual"
        FAIL=$((FAIL + 1))
    fi
}

# Every status code from one connection, in order.
#
# Wrapped in timeout: a server that stops answering the second request would
# otherwise hold the connection open and stall the suite instead of failing it.
sequence() {
    printf "$1" | timeout 8 nc -w5 127.0.0.1 $PORT 2>/dev/null | tr -d '\r' |
        sed -n 's/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | tr '\n' ' ' | sed 's/ *$//'
}

# Helper: extract status code from raw response
status() {
    printf "$1" | nc -w1 127.0.0.1 $PORT 2>/dev/null | head -1 | sed -n 's/.*HTTP\/[0-9.]* \([0-9]*\).*/\1/p'
}

echo "=== Implemented Methods ==="

check "GET" "200" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/)"
check "HEAD" "200" "$(curl -s -o /dev/null -w '%{http_code}' -I http://127.0.0.1:$PORT/)"

echo ""
echo "=== Resource (404) ==="

check "missing file" "404" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/nope)"
check "missing file via HEAD" "404" "$(curl -s -o /dev/null -w '%{http_code}' -I http://127.0.0.1:$PORT/nope)"

echo ""
echo "=== Media Types ==="

# Every declared type, served from a real file. The table in media.zig is the
# specification; these are it, on a socket.
for ext in css js json txt svg png jpeg jpg ico woff2; do
    echo "x" > "public/smoke.$ext"
done

served() {
    curl -s -o /dev/null -w '%{content_type}' "http://127.0.0.1:$PORT/$1"
}

check "html"  "text/html; charset=utf-8"       "$(served '')"
check "css"   "text/css; charset=utf-8"        "$(served smoke.css)"
check "js"    "text/javascript; charset=utf-8" "$(served smoke.js)"
check "json"  "application/json"               "$(served smoke.json)"
check "txt"   "text/plain; charset=utf-8"      "$(served smoke.txt)"
check "svg"   "image/svg+xml"                  "$(served smoke.svg)"
check "png"   "image/png"                      "$(served smoke.png)"
check "jpeg"  "image/jpeg"                     "$(served smoke.jpeg)"
check "jpg"   "image/jpeg"                     "$(served smoke.jpg)"
check "ico"   "image/x-icon"                   "$(served smoke.ico)"
check "woff2" "font/woff2"                     "$(served smoke.woff2)"

for ext in css js json txt svg png jpeg jpg ico woff2; do
    rm -f "public/smoke.$ext"
done

echo ""
echo "=== Path ==="

# Safety rests on two things: the guard below, and decoding nothing. Neither is
# allowed to regress unobserved.
check "traversal"              "404" "$(status 'GET /../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "traversal, nested"      "404" "$(status 'GET /a/../../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "traversal, doubled"     "404" "$(status 'GET /....//etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "traversal, encoded"     "404" "$(status 'GET /%2e%2e/etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "traversal, encoded sep" "404" "$(status 'GET /..%2Fetc%2Fpasswd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute escape"        "404" "$(status 'GET //etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "NUL in path"            "400" "$(status 'GET /a\x00b.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "dot segment is not traversal" "200" "$(status 'GET /./index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# O_NOFOLLOW: the final component must be the file, not a link to it.
ln -sf /etc/hostname public/smoke-link.txt
echo "real" > public/smoke-real.txt

check "symlink not followed" "404" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/smoke-link.txt)"
check "regular file still served" "200" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/smoke-real.txt)"

rm -f public/smoke-link.txt public/smoke-real.txt

echo ""
echo "=== Representation ==="

# A file whose type cannot be named is not a representation this server holds.
# It answers 404 even though it is on disk.
echo "x" > public/smoke.unknown
echo "x" > public/smoke-noext

check "html declares its type" "text/html; charset=utf-8" "$(curl -s -o /dev/null -w '%{content_type}' http://127.0.0.1:$PORT/)"
check "HEAD declares it too" "text/html; charset=utf-8" "$(curl -s -o /dev/null -w '%{content_type}' -I http://127.0.0.1:$PORT/)"
check "unnamed extension not served" "404" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/smoke.unknown)"
check "no extension not served" "404" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/smoke-noext)"
check "rejection declares no type" "" "$(curl -s -o /dev/null -w '%{content_type}' http://127.0.0.1:$PORT/nope)"

rm -f public/smoke.unknown public/smoke-noext

echo ""
echo "=== Date ==="

# RFC 9110 6.6.1: an origin server with a clock sends Date in every 2xx and
# 4xx. It is IMF-fixdate, fixed width, GMT.
fixdate='^Date: (Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$'

headers() {
    printf "$1" | nc -w2 127.0.0.1 $PORT 2>/dev/null | tr -d '\r'
}

check "200 carries a Date" "1" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -cE "$fixdate")"
check "400 carries a Date" "1" "$(headers 'GET / HTTP/1.1\r\n\r\n' | grep -cE "$fixdate")"
check "404 carries a Date" "1" "$(headers 'GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -cE "$fixdate")"
check "Date agrees with the clock" "1" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -c "^Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M')")"

echo ""

echo ""
echo "=== Connection ==="

# RFC 9110 7.6.1: Connection is a list of tokens. The close token has to be
# found among the elements, not compared against the whole value.
check "close honoured"              "1" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -c '^Connection: close$')"
check "close in a list honoured"    "1" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: keep-alive, close\r\n\r\n' | grep -c '^Connection: close$')"
check "close is matched whole"      "0" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: closely\r\nContent-Length: 0\r\n\r\n' | grep -c '^Connection: close$')"

# RFC 9112 6.2: Content-Length = 1*DIGIT.
check "signed Content-Length"       "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: +0\r\nConnection: close\r\n\r\n')"
check "non-digit Content-Length"    "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0x10\r\nConnection: close\r\n\r\n')"
echo "=== Unimplemented Methods (405) ==="

check "POST" "405" "$(curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:$PORT/)"
check "PUT" "405" "$(curl -s -o /dev/null -w '%{http_code}' -X PUT http://127.0.0.1:$PORT/)"
check "DELETE" "405" "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE http://127.0.0.1:$PORT/)"
check "OPTIONS" "405" "$(curl -s -o /dev/null -w '%{http_code}' -X OPTIONS http://127.0.0.1:$PORT/)"
check "CONNECT" "405" "$(status 'CONNECT / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "TRACE" "405" "$(status 'TRACE / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# RFC 9110 15.5.6: an origin server MUST send Allow on a 405. The list is
# derived from the dispatch table, so it cannot disagree with it.
check "405 carries Allow"      "1" "$(headers 'POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -c '^Allow: GET, HEAD$')"
check "405 only where a resource is"  "404" "$(status 'POST /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "the server is not a resource"  "405" "$(status 'OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "200 carries no Allow"   "0" "$(headers 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | grep -c '^Allow:')"
check "obs-text is opaque"   "200" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-Note: caf\xc3\xa9\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Invalid Methods (501) ==="

check "lowercase method" "501" "$(status 'get / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "unknown method" "501" "$(status 'INVALID / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Protocol ==="

check "HTTP/1.0 rejected" "505" "$(status 'GET / HTTP/1.0\r\nHost: x\r\nConnection: close\r\n\r\n')"
# RFC 9112 2.3: HTTP-version = "HTTP/" DIGIT "." DIGIT. A malformed version is
# not a version this server declines, so it answers 400 rather than 505.
check "HTTP/2.0 unsupported"    "505" "$(status 'GET / HTTP/2.0\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "HTTP/2 is malformed"     "400" "$(status 'GET / HTTP/2\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "HTTP/1.11 is malformed"  "400" "$(status 'GET / HTTP/1.11\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "lowercase scheme name"   "400" "$(status 'GET / http/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Host Header (400) ==="

check "missing Host" "400" "$(status 'GET / HTTP/1.1\r\nConnection: close\r\n\r\n')"
check "duplicate Host" "400" "$(status 'GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n')"
# RFC 9112 3.2 puts an invalid Host value beside a missing and a duplicated one.
check "Host with a space"      "400" "$(status 'GET / HTTP/1.1\r\nHost: a b\r\nConnection: close\r\n\r\n')"
check "Host with a path"       "400" "$(status 'GET / HTTP/1.1\r\nHost: x/y\r\nConnection: close\r\n\r\n')"
check "Host with a bad port"   "400" "$(status 'GET / HTTP/1.1\r\nHost: x:abc\r\nConnection: close\r\n\r\n')"
check "empty Host"             "400" "$(status 'GET / HTTP/1.1\r\nHost:\r\nConnection: close\r\n\r\n')"
check "Host with a port"       "200" "$(status 'GET / HTTP/1.1\r\nHost: x:8080\r\nConnection: close\r\n\r\n')"
check "Host as an IP-literal"  "200" "$(status 'GET / HTTP/1.1\r\nHost: [::1]:8080\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Content-Length (400) ==="

check "valid Content-Length" "405" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nConnection: close\r\n\r\ntest')"
check "duplicate Content-Length" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')"
check "invalid Content-Length" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Transfer-Encoding ==="

# RFC 9112 6.1: a server MAY reject a request carrying both, and MUST close the
# connection after answering one either way. Fragile rejects.
check "TE beside Content-Length"    "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nhello')"

echo ""
echo "=== Chunked ==="

# RFC 9112 7.1: a recipient MUST be able to parse and decode the chunked
# transfer coding. The framing is read; POST has no handler, so 405 is as far
# as the request gets -- which is further than the 501 it used to get.
check "chunked is read"          "405" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n')"
check "chunked with a trailer"   "405" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nhi\r\n0\r\nX-T: v\r\n\r\n')"
check "chunk extensions"         "405" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2;a=b\r\nhi\r\n0\r\n\r\n')"

# 6.3 bullet 4: if chunked is not the final coding the length cannot be
# determined, and the server MUST respond 400.
check "chunked not final"        "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\nConnection: close\r\n\r\n')"
check "a coding that is not chunked" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\nConnection: close\r\n\r\n')"

# chunked is final and readable, but this server understands nothing under it.
check "a coding under chunked"   "501" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n0\r\n\r\n')"
check "chunked takes no parameters" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked;q=1\r\nConnection: close\r\n\r\n0\r\n\r\n')"
check "a chunk size that is not hex" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nzz\r\nhi\r\n0\r\n\r\n')"
check "a chunk not ended by CRLF" "400" "$(status 'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nhiXX0\r\n\r\n')"

# The body is framed, so the message after it is found.
check "a message after a chunked one" "404 200" \
    "$(sequence 'POST /a HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Header Field Syntax ==="

check "space in field-name" "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX Bad: v\r\nConnection: close\r\n\r\n')"
check "control char in field-name" "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-\x01Bad: v\r\nConnection: close\r\n\r\n')"
check "control char in field-value" "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-Bad: a\x01b\r\nConnection: close\r\n\r\n')"
# RFC 9112 5.2: field-line = field-name ":" OWS field-value OWS, and OWS may be
# absent. A field with no space after the colon is well formed.
check "no space after colon is valid" "200" "$(status 'GET / HTTP/1.1\r\nHost:x\r\nConnection: close\r\n\r\n')"
check "tab after colon is valid"      "200" "$(status 'GET / HTTP/1.1\r\nHost:\tx\r\nConnection: close\r\n\r\n')"
check "trailing OWS is trimmed"       "200" "$(status 'GET / HTTP/1.1\r\nHost: x  \r\nConnection: close\r\n\r\n')"

echo ""

echo ""
echo "=== Line Endings (400) ==="

# RFC 9112 2.2: the line terminator is CRLF. A recipient MAY recognize a bare
# LF; Fragile does not. It is rejected now rather than waited on, since a
# message with bare LF endings never produces the terminator being searched for.
check "bare LF throughout"          "400" "$(status 'GET / HTTP/1.1\nHost: x\nConnection: close\n\n')"
check "one bare LF among CRLFs"     "400" "$(status 'GET / HTTP/1.1\r\nHost: x\nConnection: close\r\n\r\n')"

echo ""
echo "=== Field Name (400) ==="

# RFC 9110 5.6.2: field-name is a token. Delimiters are not tchar.
check "parenthesis in field-name"   "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX(Bad): v\r\nConnection: close\r\n\r\n')"
check "at sign in field-name"       "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX@Bad: v\r\nConnection: close\r\n\r\n')"
check "comma in field-name"         "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX,Bad: v\r\nConnection: close\r\n\r\n')"
check "tchar field-name accepted"   "200" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-Ok_1.2: v\r\nConnection: close\r\n\r\n')"
echo "=== Line Folding (400) ==="

check "SP folding rejected" "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-Test: a\r\nConnection: close\r\n continued\r\n\r\n')"
check "HTAB folding rejected" "400" "$(status 'GET / HTTP/1.1\r\nHost: x\r\nX-Test: a\r\nConnection: close\r\n\tcontinued\r\n\r\n')"

echo ""
echo "=== Request Line (400) ==="

check "double SP after method" "400" "$(status 'GET  / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "double SP before proto" "400" "$(status 'GET /  HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "request line of one word"    "400" "$(status 'GET\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "request line of two words"   "400" "$(status 'GET /\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "empty line before it"        "400" "$(status '\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "path without leading slash" "400" "$(status 'GET foo HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "control char in path" "400" "$(status 'GET /a\x01b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

echo ""
echo "=== Framing ==="

# RFC 9112 9.3 permits a client to send its next request without waiting.
# A message ends where its framing says it ends; the bytes after it are the
# next message, and they are answered too.

check "pipelined pair" "200 404" \
    "$(sequence 'GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

check "pipelined pair, with Content-Length" "200 404" \
    "$(sequence 'GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# Reversed, so passing cannot be an accident of both answers being the same.
check "responses follow request order" "404 200" \
    "$(sequence 'GET /nope HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

check "three in one segment" "404 200 404" \
    "$(sequence 'GET /a.html HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\nGET /b.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# A declared body is the message's own. What follows it is not.
check "a body is not the request after it" "405 404" \
    "$(sequence 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhiGET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# An undeclared body is not a body at all: bytes past the terminator are the
# next message, so the first request is valid and must not be rejected for the
# company it keeps.
check "trailing bytes do not reject the first" "200 400" \
    "$(sequence 'GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\n\r\n')"

echo ""

echo ""
echo "=== Request Target ==="

# RFC 9112 3.2 defines four forms, and which are legal depends on the method.
# 3.2.2 makes accepting the absolute-form a MUST.

# RFC 9112 3.2.1: origin-form = absolute-path [ "?" query ]. The query is a
# component beside the path, and this server does not interpret it.
check "query does not hide the file"  "200" "$(status 'GET /index.html?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "query on the root"             "200" "$(status 'GET /?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "empty query"                   "200" "$(status 'GET /index.html? HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "query does not hide the type"  "text/html; charset=utf-8" "$(curl -s -o /dev/null -w '%{content_type}' 'http://127.0.0.1:'$PORT'/index.html?v=1')"
check "query does not open traversal" "404" "$(status 'GET /../etc/passwd?v=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute-form served"        "200" "$(status 'GET http://x/index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute-form, no path"      "200" "$(status 'GET http://x HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute-form, https scheme" "200" "$(status 'GET https://x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "unknown scheme rejected"     "400" "$(status 'GET ftp://x/a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute-form needs a host"  "400" "$(status 'GET http:///a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "absolute-form, no traversal" "404" "$(status 'GET http://x/../etc/passwd HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "origin-form may hold a URL"  "404" "$(status 'GET /r?to=http://x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "authority may carry a port"  "200" "$(status 'GET http://x:8080/index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "a query ends the authority"  "200" "$(status 'GET http://x?q=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "userinfo rejected"           "400" "$(status 'GET http://u@x/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "fragment rejected"           "400" "$(status 'GET /index.html#top HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# asterisk-form is OPTIONS only (3.2.4); OPTIONS has no handler, so 405.
check "asterisk-form on OPTIONS"    "405" "$(status 'OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
check "asterisk-form on GET"        "400" "$(status 'GET * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"

# authority-form is CONNECT only (3.2.3); CONNECT has no handler, so 405.
check "authority-form on CONNECT"   "405" "$(status 'CONNECT x:443 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')"
echo "=== Oversized Input ==="

# read_buf is 4096 bytes. Anything that cannot complete within it is answered,
# not closed, and the status names which part did not fit.
PAD=$(head -c 5000 /dev/zero | tr '\0' 'a')

check "long request line" "414" "$(status "GET /$PAD HTTP/1.1\r\nHost: x\r\n\r\n")"
check "large header block" "431" "$(status "GET / HTTP/1.1\r\nHost: x\r\nX-Pad: $PAD\r\n\r\n")"
check "large body" "413" "$(status "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999\r\n\r\n$PAD")"

echo ""
echo "=== Deadline ==="

# A request begun and never finished is incomplete input, and incomplete input
# is rejected. A connection that asked for nothing is owed nothing.
check "incomplete request" "408" "$(printf 'GET / HTTP/1.1\r\n' | nc -w10 127.0.0.1 $PORT 2>/dev/null | head -1 | sed -n 's/.*HTTP\/[0-9.]* \([0-9]*\).*/\1/p')"
check "silent connection" "" "$(nc -w10 127.0.0.1 $PORT </dev/null 2>/dev/null)"

echo ""
echo "=== Response Body ==="

check "body contains html" "1" "$(curl -s http://127.0.0.1:$PORT/ | grep -c '<!doctype html>')"

echo ""
echo "=== Coverage ==="

# The claim above is checked against the source, not trusted. A status the
# server can serialize, or a reason the parser can return, that nobody proved
# on the wire shows up here as the thing that is missing.

missing=""
for code in $(grep -oE '= [0-9]{3},' src/http/status.zig | grep -oE '[0-9]{3}'); do
    grep -q "^check \".*\" \"$code\"" "$0" || missing="$missing $code"
done
check "every status is proven on the wire" "" "$missing"

missing=""
for reason in $(sed -n '/^pub const Error = error{/,/^};/p' src/http/http1/parser.zig |
                grep -oE '^    [A-Z][A-Za-z]+,' | tr -d ' ,'); do
    grep -q "#   $reason" "$0" || missing="$missing $reason"
done
check "every rejection reason is accounted for" "" "$missing"

missing=""
for name in $(sed -n '/pub fn name(self: MediaType)/,/^    }/p' src/http/media.zig |
              grep -oE '"[^"]+"' | tr -d '"' | tr ' ' '~'); do
    grep -q "$(echo "$name" | tr '~' ' ')" "$0" || missing="$missing $name"
done
check "every media type is proven on the wire" "" "$missing"

# Every name docs/CONFORMANCE.md cites as evidence must exist. A table that
# cites a proof nobody wrote is an assertion wearing a citation.
missing=""
for name in $(grep -oE '`[a-zA-Z][^`]*`' docs/CONFORMANCE.md | tr -d '`' |
              grep -E '^[a-z][a-zA-Z-]*: ' | sort -u | tr ' ' '\036'); do
    plain=$(echo "$name" | tr '\036' ' ')
    if grep -qF "test \"$plain\"" src/http/*.zig src/http/*/*.zig src/server/*.zig src/net/sys/*.zig 2>/dev/null; then
        continue
    fi
    if grep -qF "check \"$plain\"" "$0"; then
        continue
    fi
    missing="$missing [$plain]"
done
check "every cited proof exists" "" "$missing"

# The sample site states the vocabulary back to the reader. A page that lists a
# stale table is a small lie told by the server it describes.
missing=""
for code in $(grep -oE '= [0-9]{3},' src/http/status.zig | grep -oE '[0-9]{3}'); do
    grep -qE "^    $code,?$" public/spec.json || missing="$missing $code"
done
for name in $(sed -n '/pub fn name(self: MediaType)/,/^    }/p' src/http/media.zig |
              grep -oE '"[^"]+"' | tr -d '"' | tr ' ' '\036'); do
    grep -qF "$(echo "$name" | tr '\036' ' ')" public/spec.json || missing="$missing $name"
done
check "the sample site states the current vocabulary" "" "$missing"

echo ""
echo "=== Summary ==="
echo "  Passed: $PASS"
echo "  Failed: $FAIL"

if [ $FAIL -gt 0 ]; then
    exit 1
fi
