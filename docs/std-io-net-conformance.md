# `std.Io.net` Conformance

This ledger classifies Marionette's simulated `std.Io.net` surface against Zig
0.17.x. It is the source of truth for supported operations and options.

- **Exact:** portable observable behavior is intended to match host
  `std.Io.net`.
- **Abstracted:** the application contract is preserved without modeling a
  particular kernel implementation.
- **Unsupported:** the operation or option fails explicitly.
- **Divergent:** intentional behavior differs from the host contract and is
  stated here.

## IP Streams Under `tcp_v1`

`tcp_v1` is the default since 0.9. See [Network Model](network.md#tcp-lite) for
the protocol and its error mechanisms.

| Surface | Classification | Simulated contract |
| --- | --- | --- |
| IPv4 and IPv6 literal lookup | Exact | Returns the parsed address without host DNS state. |
| `localhost` lookup | Abstracted | Deterministically returns IPv6 then IPv4 loopback. |
| Simulated host names | Abstracted | `nodeN` and names added with `addHostName` resolve to that host's IPv4 then IPv6 address. |
| Other hostname lookup | Unsupported | Returns `error.UnknownHostName`; DNS and host files are ambient host state. |
| `listen` mode `.stream`, protocol `.tcp` | Exact | Creates a listener in the host's own port table. |
| Listen address scope | Exact | A host may bind the unspecified address, loopback, or its own address; any other address returns `error.AddressUnavailable`. Wildcard and exact binds conflict per host and per family. IPv4 and IPv6 are separate families (as with `IPV6_V6ONLY`). |
| `listen.kernel_backlog` | Exact | Bounds established, unaccepted connections. As on Linux, a `SYN` arriving while the queue is full is dropped and the client retransmits, and a handshake's final `ACK` arriving while it is full is dropped; the half-open connection retransmits its `SYN-ACK` and completes when the client answers with room in the queue. |
| `listen.reuse_address` | Abstracted | Accepted. `TIME_WAIT` never blocks a bind, as if `SO_REUSEADDR` were always set. |
| Listen port `0` | Exact | Assigns a port from the host's ephemeral range, 32768 to 60999. |
| `connect` mode `.stream`, protocol `.tcp` | Exact | A three-way handshake over the fabric. Refusal is an `RST` one round trip later; silence retransmits the `SYN` at 1, 2, 4, ... s and times out after 127 s under `.linux`. Unroutable addresses fail with `NetworkUnreachable` at once; absent in-subnet hosts with `HostUnreachable` after an ARP timeout. |
| `connect.timeout` duration or deadline | Exact | Bounds establishment in simulated time and returns `error.Timeout`, abandoning the attempt. |
| Connect cancellation | Exact | Returns `error.Canceled` and abandons the attempt. |
| `accept` | Exact | Blocks cancelably and returns the client's real address and ephemeral port. A connection reset before `accept` is still returned; its first read reports the reset. |
| Stream read/write ordering | Exact | Bytes arrive in order, exactly once, across loss, reordering, and duplication. |
| Write flow control | Exact | A write copies what fits in the bounded send buffer and blocks while it is full; the peer's receive window limits what is in flight. |
| Partial write progress | Exact | A write returns the bytes it accepted. |
| `operateTimeout` and `Batch` | Exact | Read and write readiness are real; `awaitConcurrent` honors its timeout with `error.Timeout`. |
| Stream read metadata | Exact | Reads report byte count, zero ancillary bytes, and no control truncation. |
| Ancillary writes | Unsupported | Nonempty control data returns `error.Unexpected` before sending payload bytes. |
| Stream errors | Exact | `ConnectionResetByPeer` after an `RST`, `ConnectionTimedOut` after retransmissions or window probes run out. A read reports an error once, then end of stream; writes keep reporting it. |
| Read/write cancellation | Exact | Armed cancellation is delivered at entry and at blocking waits. |
| `shutdown(.recv)` | Abstracted | Later reads return end of stream; arriving data is acknowledged and discarded. |
| `shutdown(.send)` | Exact | Sends a `FIN` after buffered data; later writes fail; the peer reads end of stream. |
| `shutdown(.both)` | Exact | Both of the above without closing the handle. New data arriving afterward resets the connection, as `close` does. |
| `close` | Exact | Sends buffered data and a `FIN`, or an `RST` over unread data. The kernel finishes the connection after the handle is gone. New data that arrives after the close is answered with an `RST`, as on Linux (`TCPAbortOnData`), so the peer's next write fails a round trip later. |
| Process kill | Exact | The host's kernel closes each socket as `close` does. |
| Disk crash | Abstracted | A machine crash: sockets vanish silently and peers learn by sending. |

## IP Streams Without A Network

With no `network` option the world has one host and no packet fabric.
Connections are in-memory pipes between its tasks.

| Surface | Classification | Simulated contract |
| --- | --- | --- |
| Listen address scope | Divergent | One port namespace; any address may be bound. |
| `listen.kernel_backlog` | Divergent | Excess connects are refused at once. |
| `connect` | Abstracted | Completes at once, with no handshake. |
| Stream data | Abstracted | A write lands in the peer's buffer at once, with no latency, loss, or flow control. |
| `close` and process kill | Divergent | Reach the peer at once. |
| `Batch` | Abstracted | Ready operations complete; waiting on an unready stream reports `ConcurrencyUnavailable`. |

## Unix-Domain Streams

Experimental since 0.11. Unix streams never use the packet fabric: with or
without a network they are in-memory pipes within one host, and a socket file
lives in the host's storage domain.

| Surface | Classification | Simulated contract |
| --- | --- | --- |
| `listen` on a pathname | Exact | Creates the socket file. Anything already at the path, a stale socket file included, is `AddressInUse`; a missing parent is `FileNotFound`, and a file in a parent's place `NotDir`. The file stays after the listener closes, until it is unlinked. |
| The socket file | Exact | `stat` and directory listings report `unix_domain_socket`; opening it fails with `NoDevice` (`ENXIO`). Renaming moves the binding with the file; unlinking it or replacing it at the path refuses later connects. |
| Socket file durability | Abstracted | Binding is a namespace change made through the disk, so a crash keeps or loses the file as it would a new file. The socket type belongs to the file's inode, kept in the domain's metadata rather than on the disk, so a crash that brings the socket back to its path brings back its type. |
| `listen` on an abstract name | Abstracted | A leading NUL binds in a per-host namespace with no file, and the name frees with its listener, as on Linux; the simulator offers it on every host OS. |
| Empty address | Unsupported | Linux autobinding is not modeled: listen returns `AddressUnavailable` and connect `FileNotFound`, each recorded as unmodeled. |
| `connect` | Exact | Completes at once. A missing path is `FileNotFound`. A path whose file has no listener bound to it, a stale socket, a regular file, or a directory, is `ConnectionRefused`. |
| Hosts | Exact | A connect reaches only listeners on its own host. A host sharing a storage domain sees the socket file and is refused. |
| `listen.kernel_backlog` | Divergent | An excess connect is refused at once, as on macOS and BSD; Linux would block it. |
| `accept` | Exact | Returns the placeholder address `127.0.0.1:0` that `std.Io.Threaded` gives a Unix peer. |
| Stream data | Abstracted | Each direction holds `SimulateOptions.unix_stream_buffer_bytes` (default 212992, Linux's socket buffer size). A write takes what fits and returns that count; with no room it waits until the reader drains bytes or either side closes. A host accounts buffers per packet and blocks a write until all of it is sent; the bytes the reader sees are the same. |
| Closed peer | Exact | Reads drain buffered data, then return end of stream. Writes fail at once with `SocketUnconnected`, which is how `std.Io.Threaded` reports `EPIPE`. As on Linux, closing a socket with unread data makes the peer's next read fail with `ConnectionResetByPeer`. |
| `shutdown` | Exact | `.send`: the peer reads end of stream. `.recv`: reads return end of stream, a read already waiting included, and the peer's writes fail with `SocketUnconnected`. |
| `Batch` and `operateTimeout` | Exact | Readiness is real. A read is ready with data, end of stream, or an error; a write with room in the peer's buffer or an error. |
| Ancillary data | Unsupported | Passing file descriptors is not modeled; nonempty control data returns `error.Unexpected`, as for IP streams. |
| Process kill | Exact | The host's kernel closes each socket; the socket file stays. |
| Disk crash | Abstracted | The domain's processes stop and their sockets vanish; the file survives only if the crash keeps it. |

## Unicast UDP

Experimental in 0.13. Set `.network.udp = .{}` on a configured network
to enable the [datagram model](network.md#unicast-udp). By default a bind
returns `ProtocolUnsupportedBySystem` and a datagram connect returns
`SocketModeUnsupported`.

| Surface | Classification | Simulated contract |
| --- | --- | --- |
| `bind` | Abstracted | IPv4 or IPv6 unicast, loopback, wildcard and port zero. Each family has a separate port table. TCP and UDP can bind the same port. |
| `connect(.dgram)` | Abstracted | Immediate local bind with a fixed receive peer. The socket reports its local address. A `net_write` targets that peer. A `net_read` scatters one datagram and discards excess bytes. Use `Socket.receive` for empty messages and truncation flags. |
| `send`, `sendManyTimeout` | Abstracted | An explicit destination selects the target for that send. Maximum payloads are 65,507 bytes for IPv4 and 65,527 for IPv6. Multi-send reports the accepted prefix and first error. |
| `receive`, `receiveManyTimeout` | Abstracted | One or more complete packet boundaries, source addresses, zero-length packets, `flags.trunc` on a short buffer, and single-packet `peek`. Multiple replies share the caller's buffer in order. |
| `Batch` and timeouts | Abstracted | Readiness follows arrivals, including empty packets. Timeout and cancellation leave queued data intact. Closing wakes direct and batch waiters. |
| Queue and network loss | Abstracted | Silent drops, including unbound ports and rejected paths. No asynchronous ICMP errors, fragmentation or path MTU discovery. |
| Other options | Unsupported | Broadcast, multicast, dual-stack binds, scoped IPv6 addresses, ancillary sends, send flags, receive flags except `peek`, connect timeouts and datagram `shutdown`. |

## Explicit Scope

External DNS, keepalive, congestion control, Nagle's algorithm, urgent data
and broader socket-option parity are unsupported. Sending a file to a stream returns
`Unimplemented` to the standard writer, which then reads the file and writes
its bytes.

The no-fault differential tests run the same portable bidirectional exchange,
accepted-peer port/family observations, send-half-close/EOF scenario, and IPv4
wildcard-listener exchange against host `std.Io.net` and Marionette. They do
not claim source-IP equivalence. A Unix-socket differential runs the portable
refusals, the socket file, a round trip, a closed peer, and the stale file
against a real socket in a temporary directory. Fault behavior remains an
explicit simulator abstraction rather than an attempt to reproduce one host
kernel.
