# Architecture

Architecture defines how bytes flow, how state evolves, and how the system executes.

## Data flows
```mermaid
flowchart LR
    A[bytes] --> B[parser]
    B -->|valid| C[Request]
    B -->|invalid| D[close]
    C --> F[handler]
    F --> G[Response]
    G --> H[bytes]
```

## Lifecycle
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

## Structure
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

## Execution Model
Fragile uses a multi-process architecture.

The parent process initializes the listening socket and spawns worker processes.  
Each worker runs an independent event loop and accepts connections directly.

Workers do not share state.  
No synchronization or locking is used.

Load is distributed by the kernel using `SO_REUSEPORT`.  
Each worker is a complete and isolated server instance.

## Memory Model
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

## Deadlines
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

