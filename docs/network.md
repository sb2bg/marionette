# Network Model

Marionette has two network altitudes:

- deterministic `std.Io.net` for socket-facing code, codecs, framing, partial
  I/O, deadlines, and connection lifecycle;
- experimental `Endpoint(Message)` for protocol and state-machine exploration
  above the wire.

`std.Io.net` is the canonical same-code production seam. Marionette does not
provide a production endpoint bus.

## Semantics Versions

`World.SimulateOptions.network.semantics` selects the network model. Capsules
record it, so a run always replays under the model it was recorded with.

| Semantics | Since | What it models |
| --- | --- | --- |
| `tcp_v1` | 0.9 | TCP-lite over a push-based packet fabric. Faults produce silence; errors come from Linux-shaped mechanisms. |

`tcp_v1` is the only model. The pre-0.9 pull model, `legacy_v0`, and its
`shared_v0` address model were removed in 0.11. Capsules written before 0.9
name no model, and decode rejects them with `error.UnsupportedReplayVersion`;
they replay only on their pinned build.
A capsule carries `model_version`
(`network_semantic_version`); replay rejects a capsule from another version with
`error.IncompatibleNetworkModel`.
Model version 2 corrects typed-endpoint holds, slow faults, per-path ordering,
full-range TCP jitter, and RTT sampling. Model version 3 preserves raw
application deadlines when scheduler waits round up to a tick. Model version 4
wakes all pending batch reads and writes when their local socket closes.
Model version 5 (0.11) drops a handshake's final `ACK` while the accept
queue is full and resets a connection when data arrives after `close`.
Model version 6 (0.12) bounds Unix-domain stream buffers, so a write to a
full buffer waits for the reader. It resolves typed messages at their
effective arrival time and resets TCP connections closed with unread
data after a send shutdown.
Model version 7 (0.13) resets new TCP data after close or shutdown of
both halves even while a full peer window holds up the `FIN`.
Capsules recorded under earlier versions, including 0.12.0's version 6,
require their pinned build. Leave `SimNetworkOptions.model_version` at its
default. A new simulation with another revision fails with `InvalidNetworkModel`.
Encoding a report, decoding, replaying or reducing a capsule with a stale
revision fails with `IncompatibleNetworkModel`.

## Topology

`World.SimulateOptions.network` configures:

- `nodes`: total hosts, one logical process each;
- `service_nodes`: the prefix eligible for automatic partitions and restored by
  the liveness transition;
- `semantics`, `address_model`, and `timing` (see below);
- `tcp`: per-socket send and receive buffer sizes and the segment size;
- Set `udp` to `.{}` to enable [experimental unicast datagrams](#unicast-udp).
- `path_capacity`: queued capacity per directed path for typed endpoints;
- `storage` and `shared_storage_hosts`: the hosts' storage domains (see
  [Storage Domains](disk-fault-model.md#storage-domains)).

Node IDs are stable `u16` values. Links are directed, so cutting `A -> B` does
not cut `B -> A`.

## Hosts Own Addresses

Under `address_model = .per_host_v1`, the only address model, each host owns:

- IPv4 `10.0.0.0/8` offset by `node + 1`, so node 0 is `10.0.0.1`;
- IPv6 `fd00::/8` offset by `node + 1`, so node 0 is `fd00::1`;
- its own loopback (`127.0.0.0/8`, `::1`), reachable only from itself;
- its own port table and ephemeral range (32768 to 60999, as on Linux).

`AnyNetworkControl.hostIp4(node, port)` and `hostIp6(node, port)` name these
addresses. Every node may listen on `0.0.0.0:7000` at once. Binding another
host's address fails with `error.AddressUnavailable`. `accept` reports the
client's real address and ephemeral port.

The simulated DNS resolves `nodeN` and names registered with
`control.network.addHostName(name, node)` to that host's addresses, IPv4
first: RFC 6724 ranks IPv4 above unique-local IPv6. Literals and `localhost`
resolve as before.

Connecting to an address outside the simulated subnets fails at once with
`error.NetworkUnreachable`, as with no route. An address inside them that no
host owns fails with `error.HostUnreachable` after an ARP timeout.

Without a `network` option there is no fabric and no TCP: `std.Io.net`
connects tasks of the one simulated host through in-memory pipes, as
[the conformance ledger](std-io-net-conformance.md#ip-streams-without-a-network)
describes.

## TCP-Lite

Every socket's state lives in its own host's table. Endpoints interact only
through segments carried by the fabric:

- a three-way handshake (`SYN`, `SYN-ACK`, `ACK`); a listener whose accept
  queue is full drops the `SYN`, as Linux does, and the client retries;
- cumulative ACKs, delayed ACKs (every second segment or after the delayed-ACK
  timer), and an out-of-order queue, so loss costs a retransmission, not the
  stream;
- receive windows over bounded per-socket buffers, with window updates when the
  reader drains and window probes when the peer's window is zero;
- timed retransmission with exponential backoff, Karn's rule, RTT estimation
  (RTO = SRTT + 4 RTTVAR, clamped), fast retransmit on three duplicate ACKs, and
  partial-ACK recovery;
- `FIN` and `RST` on the wire, `FIN_WAIT`, `CLOSE_WAIT`, `LAST_ACK`, `CLOSING`,
  and `TIME_WAIT`.

A fault by itself produces silence. An application sees an error only from:

| Error | Mechanism |
| --- | --- |
| `ConnectionRefused` | An `RST` answering a `SYN` to a port nobody listens on. |
| `ConnectionResetByPeer` | An `RST`: the peer closed over unread data or received data after it closed, a listener closed with the connection unaccepted, or a segment reached a socket that no longer exists. |
| `Timeout` (connect) | SYN retries ran out (127 s under `.linux`), or the caller's own `connect` timeout. |
| `ConnectionTimedOut` (read/write) | Data retransmissions ran out (`tcp_retries2`, 15), or window probes went unanswered as long. |
| `HostUnreachable` | An ARP timeout, or a `reject` fault's unreachable signal (it aborts a connect at once; on an established connection it becomes the final error if retries run out). |
| `NetworkUnreachable` | No route to the destination. |

Without an application timeout, a read across a partition blocks. If nothing
else can happen, the scheduler reports a deadlock, so a missing timeout is a
finding, not a hang. Applications set timeouts the production way: a `connect`
timeout, or `io.operateTimeout` around a read or write (`Batch` awaits are
supported). Scheduler waits round up to a clock tick, but an operation that
has blocked still checks its original deadline before accepting readiness.
The timeout wins when the wake is at or after that deadline; late reads do
not consume data, and late writes do not consume send-buffer capacity. An
already-ready batch operation may complete immediately with a zero timeout.

### Close, Kill, And Crash

- `close` sends buffered data and a `FIN`; the kernel finishes the connection
  after the application lets go. Closing over unread data sends an `RST`
  instead, and so does data that arrives after the close.
- A process kill closes every socket that process held, the same way.
  The `FIN` crosses the fabric, so it waits behind a partition like any packet.
- A disk crash is a machine crash: sockets vanish without sending anything.
  A peer learns only when it next sends and gets an `RST`, or when its
  retransmissions run out.

`listen.reuse_address` is accepted; `TIME_WAIT` never blocks a bind.

### Timing Profiles

`timing = .linux` uses Linux defaults: 1 s SYN RTO with 6 retries, 200 ms
minimum and 120 s maximum RTO, 15 data retries, 40 ms delayed ACK, 60 s
`FIN_WAIT2` and `TIME_WAIT`, 3 s ARP timeout. `timing = .compressed` divides
every interval by 100 for long-horizon scenarios. Intervals round up to the
world tick.

## Push-Based Fabric

TCP and UDP share host addresses, name resolution, link controls and
socket wakeups. Each transport keeps its own port bindings and pending
events. The scheduler considers both queues even when every task is
blocked without a deadline.

Use `sim.control.runFor` to advance through scheduled fault boundaries.
After a raw `World.runFor` or `World.tick`, the scheduler delivers packets
already due before it chooses the next deadline. A `netstat` snapshot
also processes those arrivals. Reading the packet can wait until the
application is ready.

Timers that cannot change what
an application sees (`TIME_WAIT` and orphaned `FIN_WAIT2` expiry, and window
probes that would be answered with a zero window again) do not keep the
scheduler awake.

## Faults As Handles

`case.control().network` injects faults and returns a `NetworkFault` handle:

```zig
const fault = try control.network.partition(&.{0}, &.{ 1, 2 }, .{});
const lossy = try control.network.degrade(1, 0, .{ .delay_ns = 20 * ms, .drop_rate = .percent(5) });
const refused = try control.network.cut(2, 0, .{ .mode = .reject, .duration_ns = 1 * s });
_ = try control.network.isolate(3, .{ .mode = .hold });
try control.network.healFault(fault); // the others stay
```

- `partition(left, right, options)` cuts every link between the groups.
  Nodes in neither group still reach both sides: a partial partition.
- `isolate(node, options)` cuts one node off from all others, the shape
  failure studies find behind most partition bugs.
- `cut(from, to, options)` disrupts one directed link.
- `degrade(from, to, options)` adds latency, jitter, and seeded loss to one
  directed link (`tcp_v1` only).

Each fault has a disruption mode:

| Mode | Effect on a covered packet |
| --- | --- |
| `drop` | It vanishes. |
| `hold` | It waits at the fault and continues, in order, when the fault heals. |
| `slow` | It is delayed by `delay_ns`. |
| `reject` | It vanishes and the sender's host receives an unreachable signal one base latency later. |

A fault may carry `duration_ns` and then heals itself. **Composition rule:** the
most disruptive mode among the faults covering a path decides a packet's fate,
`drop` before `reject` before `hold`; `slow` delays add. The oldest fault of
the deciding mode is credited in traces. `healFault` heals one fault and
returns `error.FaultNotActive` once it has healed or expired.
`heal()` heals every fault and brings every node up.

Today's calls map onto handles: `setLink(from, to, false)` is a `cut`,
`clog` is a `hold` cut with a duration, automatic partitions are `isolate`
faults, and automatic clogs are timed `hold` cuts.

`setLossiness` and `setLatency` set the defaults every link applies, and
`setNode(node, false)` takes a host's interface down: packets from or to it
vanish while its sockets keep their state.

Application code never receives this capability. It receives node-scoped
`std.Io` from `sim.envForNode(node)` or a typed endpoint from `sim.endpoint`.

## Explaining Every Packet

Under `tcp_v1` the trace records every segment's fate:

```text
net.send pkt=3 from=1 to=0 src=10.0.0.2:32768 dst=10.0.0.1:7000 flags=A seq=1 ack=1 len=5 wnd=65536 deliver_at=4000000
net.drop pkt=3 from=1 to=0 reason=fault fault=1 mode=drop
net.hold pkt=4 fault=2
net.release pkt=4
net.deliver pkt=4 from=1 to=0 conn=3
```

Drop reasons are `loss`, `fault` (with the fault id and mode), `source_down`,
and `destination_down`. Socket events (`tcp.connect`, `tcp.listen`,
`tcp.accept`, `tcp.state`, `tcp.retransmit`, `tcp.fast_retransmit`,
`tcp.window_probe`, `tcp.reset`, `tcp.error`) and fault events
(`network.fault`, `network.fault_heal`) explain the rest.

On a deadlock, and when a scenario or check fails, the trace ends with a
`netstat` table: every listener with its accept queue, every connection with its
state, addresses, send and receive queues, unacknowledged and unsent bytes,
windows, retries, RTO, and owner, and every active fault. A watchdog failure
appends a table reconstructed from the trace, since the killed worker cannot be
asked. `control.network.recordNetstat(reason)` records one on demand.

## Unicast UDP

Enable datagrams in the harness. The application uses ordinary
`std.Io.net` sockets. The default leaves datagram operations unsupported.

```zig
const sim = try world.simulate(.{ .network = .{
    .nodes = 2,
    .udp = .{ .duplicate_rate = .oneIn(10) },
} });
const a = (try sim.envForNode(0)).io();
const b = (try sim.envForNode(1)).io();
const src = mar.AnyNetworkControl.hostIp4(0, 0);
const dst = mar.AnyNetworkControl.hostIp4(1, 5353);
const client = try src.bind(a, .{ .mode = .dgram });
defer client.close(a);
const server = try dst.bind(b, .{ .mode = .dgram });
defer server.close(b);
try client.send(a, &server.address, "query");
var buf: [512]u8 = undefined;
const request = try server.receive(b, &buf);
try server.send(b, &request.from, "answer");
```

IPv4 and IPv6 each have a UDP port space per host. A wildcard bind accepts
the host's addresses in that family. The sender chooses a concrete source
address for each destination. A connected socket selects its source up front
and accepts replies only from the configured address and port.

A cross-host send can produce two copies. Each copy samples loss and
latency independently using `setLossiness`, `setLatency` and `degrade`.
Jitter can reorder copies or successive sends on the same path. To force a
specific order, send the first packet through a slow link, heal that fault
and send again. The first packet retains its sampled delay. Same-host
traffic bypasses link faults, latency and duplication.

A drop or reject discards a packet at arrival. A hold delays it until the
last covering hold expires or heals. Ties use nominal arrival then send
order. A port lookup at arrival determines who receives a packet, even if
the original socket closed or the application polls much later.

`mar.net.UdpOptions` defaults to 4,096 in-flight copies across the network
and 256 queued packets or 65,536 payload bytes per socket, whichever fills
first. Each copy counts as one packet, including empty datagrams. If a
limit would be exceeded, the new copy is discarded. A successful send
only establishes local acceptance. The trace distinguishes queue pressure,
an unbound port, peer filtering and link loss. Network summaries count
each copy admitted to the fabric as a send. Fault coverage credits a
duplicate only when both copies reach the same socket.

The regression in `tests/network_udp.zig` uses Zig 0.17.1's
`std.Io.net.HostName.DnsResponse` to decode two answers on a shared socket.
It runs the same exchange on native and simulated loopback, then uses two
simulated hosts to reproduce, reduce and replay a stale answer when the
client checks only the source. Checking the transaction ID discards that
reply. The responder is scripted and all DNS traffic stays local.
See [UDP conformance](std-io-net-conformance.md#unicast-udp) for limits.

## Typed Endpoints

`Endpoint(Message)` stays experimental. It sends typed values over per-path
queues and obeys the same fault handles (`drop` and `reject` discard, clogs
and `hold` delay, and `slow` adds directed latency, jitter, and loss), but it has no wire, no flow control, and no connection lifecycle. raftz
builds cluster tests on it; it is not promoted to a stable surface. Retaining
it requires the contract below.

Delivery: each send is delivered at most once and never duplicated. Loss can
happen at send (configured loss, a down source) or when the message becomes due
(a down destination, a disabled link, a dropping or rejecting fault), and every
loss records `network.drop` with its reason. A timed fault excludes its
expiry tick. Manual changes first resolve packets already due on that tick.
A later poll cannot reverse an arrival or a loss. Holds and clogs move the
effective delivery time to the release time unless a dropping fault wins.
At the same timestamp, messages ready before a manual change precede
those released by it. Simultaneous arrivals use send order. Latency
can reorder messages on different paths but never on one path. A lost
message frees its slot without a poll. Unread arrivals still count toward
the path limit. A full path returns `error.EventQueueFull`.

Ownership: `send` copies the message by value and the receiver owns its copy.
`sim.endpoint(Message, node)` rejects at compile time a `Message` containing
pointers or slices, since nothing would keep the referenced storage alive or
unchanged. `sim.borrowedEndpoint(Message, node)` is the explicit opt-in; its
referenced storage must stay valid and immutable for the simulation.

Time: `poll()` returns a message ready now, or null, and never advances
virtual time. `awaitDelivery()` is the explicit harness-driver operation: it
advances time to this endpoint's own next delivery, or returns null without
advancing when no packet has a finite delivery time. An indefinite hold can
therefore return null while messages remain queued; healing the hold makes
them eligible again. 0.10 removed `receive()`, which could advance time to a
delivery for any endpoint on the bus.

Migration path: keep the protocol's state machine and its message type, add a
codec, and carry the encoded messages over `std.Io.net` streams between
`hostIp4` addresses. The codec and framing then run in production too, and
partitions, slow links, and restarts exercise the application's real timeouts
and reconnects. For a datagram protocol, use [unicast UDP](#unicast-udp)
and handle possible duplicates and reordering in the protocol. Typed
endpoints retain their own queues and at-most-once per-path FIFO contract.

## Limits

The model does not provide external DNS, congestion control,
Nagle's algorithm, keepalive, urgent data, or socket options beyond those
listed in [`std.Io.net` Conformance](std-io-net-conformance.md). All hosts share a timeline with optional
[per-host clocks](clocks.md). Each host has its own storage domain unless sharing is
requested. Unix stream sockets connect only within a host and never cross the
fabric; see [Unix-Domain
Streams](std-io-net-conformance.md#unix-domain-streams). See [the
client/server example](std-io-net-example.md) for usage.
