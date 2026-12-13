# Trace Format

Opt-in handle checks add `run.resources enabled=true` and, on failure,
`resource.leak node=<id> kind=<file|directory|listener|connection|pipe|child>
handle=<id> path=<escaped-path>` events. Socket paths are `-`; file paths
reflect current model metadata. A `child` event has the child's process ID as
`handle` and its program name as `path`. A `pipe` event has the program name of
the child whose stdio the pipe carried, and is omitted while that child is
itself reported. Events follow process order and deterministic handle-table
order. These additive events consume no random decisions. A successful
explicit checkpoint emits no events.

Simulated child processes add `io.process.spawn pid=<id> pgid=<id>
program=<escaped-name>` when `std.process.spawn` starts one, and
`io.process.exit pid=<id> term=exited code=<u8>` or `io.process.exit
pid=<id> term=signal signal=<hup|int|term|kill>` when `Child.wait` or
`Child.kill` reaps it. A child that a node kill discards records no exit.
These additive events consume no random decisions.

The trace is Marionette's human-readable explanatory artifact and a
byte-identical replay check. The typed [decision tape](decision-tapes.md)
controls exact choice replay; the trace verifies and explains the resulting
execution, so its bytes still need a small spec.

## Text Format

Traces use newline-delimited UTF-8 text.

The first line is a header:

```text
marionette.trace format=text version=5
```

Version 1 (2026-06-11) added `io.random` events: every `Io.random` /
`Io.randomSecure` draw in simulation records its length and a fixed-seed
Wyhash digest of the produced bytes, so replay divergence is visible at the
draw site without inflating traces by buffer size.

Version 2 (2026-08-02) adds the mandatory `disk.model` event emitted when a
simulated disk is composed. This makes the portable disk semantic contract
and sector size explicit before any disk operation is traced.

Version 3 (0.7) adds seed cutover context, uses scientific notation for float
attributes, records watchdog result capacity, and removes loss draws for disabled
network loss. Random-byte choices retain their existing length/digest trace shape
and store full bytes separately in the tape. Old trace bytes are not claimed to
match the new model; capsules reject unsupported trace versions.

Version 4 (unreleased) adds `run.check id=<escaped-text>
phase=<after_init|after_scenario|checkpoint>` immediately before each state-check callback.
The ID is the check's stable `name`; checks configured for `both` emit one event
at each reached boundary. Events consume no random choices. Their positions
identify the first attempted property and phase, including watchdog stalls.
Version 4 also adds `run.checkpoint id=<text>`, `run.action id=<text>
enabled=<bool>`, `operation.begin name=<text>`, `operation.end`, and optional
`cause=<event-id>` references through `Recorder.event`. Operation child events
and ends reference the begin event. `scheduler.deadlock_cycle tasks=<closed-path>`
reports known task-completion cycles. Managed process cleanup occurs before
runner capture. These changes are part of the same unreleased version 4 contract.
Version 3 capsules are rejected by the current execution codec.

Version 5 (0.10) names the choice site of every decision event:
`world.random_u64 site=<site> value=<u64>`, `world.random_bool site=<site>
value=<bool>`, and `world.random_int_less_than site=<site> type=<type>
less_than=<u64> value=<u64>`. The site is the same identity the decision tape
records, such as `disk.fault.crash_lost_write` or `network.typed_drop`.
Version 5 also adds `io.fault_effect node=<u64> incarnation=<u64>
operation=<std.Io operation> cause=<disk error> error=<std.Io error>
fault_event=<u64> decision=<u64|none>` when a fault-induced disk error
(`ReadError`, `WriteError`, or `DiskCrashed`) reaches application code; a
capacity `NoSpaceLeft` is not a fault effect and records none. It also adds
`io.unmodeled operation=<name> node=<u64>
incarnation=<u64> strict=<bool>` when code touches an operation the simulator
does not model. Version 4 capsules are rejected.

`record(fmt, args)` validates its literal format text at compile time: the
event name and keys must be literal and valid, and every field must be
`key=value`; literal values may not contain `%`, which is reserved for escapes.
`{s}` string arguments are written with the escaping below, so no string value
breaks the grammar: a field whose value is only placeholders that all format
to nothing, such as `key={s}{s}` with two empty strings, is written as `%`.
Other values must format without spaces, `=`, or control bytes.

Every later line is one event:

```text
event=<u64> <component>.<action> <key>=<value> ...
```

Example:

```text
marionette.trace format=text version=5
event=0 world.init seed=12648430 start_ns=0 tick_ns=1
event=1 run.name value=smoke
event=2 run.tag value=scenario:smoke
event=3 run.attribute key=packet_loss_percent value=uint:20
event=4 world.tick now_ns=1
event=5 world.random_u64 site=world.random_u64 value=10121301305976376037
event=6 buggify hook=drop_packet rate=20/100 roll=73 fired=false
event=7 request.accepted id=42
```

Rules:

- Lines end with `\n`.
- Event indexes start at zero and increase by one for every `World.record`
  call and every traced simulator helper.
- Event indexes are global within one `World`.
- Component and action names use lowercase words separated by `_`, with one
  dot between the component and action. The current `buggify` event name is a
  short special case.
- Keys use lowercase words separated by `_`.
- Values must be non-empty stable text for the same Marionette version, Zig
  version, target platform, user code, options, and seed.
- `World.record` returns `error.InvalidTracePayload` if a formatted event
  payload is ambiguous: no leading, trailing, or repeated spaces; every field
  after the event name must be exactly `key=value`; keys may contain only
  lowercase ASCII, digits, and `_`; values may not contain space, `=`, newline,
  carriage return, tab, or `\`.
- `World.recordFields` writes the same event shape from structured fields.
  Text values are percent-encoded byte-by-byte for ambiguous bytes: space,
  `=`, `%`, `\`, ASCII control bytes, and non-ASCII bytes become `%HH`.
  Existing unambiguous ASCII such as `scenario:smoke` remains readable.
  An empty text value is written as a lone `%` (`path=%`). Escaping writes `%`
  only as the start of a `%HH` triple, so the lone `%` is unambiguous.
- Run attributes encode the Marionette scalar type in the value text:
  `string:<escaped-text>`, `int:<i64>`, `uint:<u64>`, `bool:<true|false>`, or
  `float:<f64>`.
- BUGGIFY events use
  `buggify hook=<comptime-tag> rate=<numerator>/<denominator> roll=<value> fired=<bool>`.
- Required-state marks (`Env.reach`, `Control.reach`) use
  `run.reach name=<comptime-name>`.
- Allocation authority events use `allocation.alloc`, `allocation.resize`,
  `allocation.remap`, and `allocation.free` with `op`, length, `align`,
  `status`, `reason`, `roll`, `live_bytes`, and `successful_allocations`
  fields. They never contain addresses. Outcomes never depend on the host
  allocator: `allocation.resize` always declines in place
  (`status=fail reason=in_place_unsupported`), and an `allocation.remap`
  shrink always succeeds without consuming fault budget.
- Cooperative cancellation records `scheduler.cancel_request task=<u64>` when
  a request is armed and `scheduler.cancel_deliver task=<u64>` when
  `error.Canceled` is delivered at a cancellation point.
- A proven scheduler deadlock records
  `scheduler.wait_state waits=<task>:<key>[@<deadline>],...` in task order,
  followed by `scheduler.deadlock tasks=<u64> completed=<u64> blocked=<u64>`.
- A run whose `SimulateOptions.step_budget` runs out records
  `scheduler.step_budget_exceeded budget=<u64> ready=<u64> blocked=<u64>` once,
  at the refused step. This failure-only event appears only when a budget is
  set.
- Watchdog-enabled runs record `run.watchdog` with the configured stall,
  total-run, and trace-capacity bounds. If the host worker must be terminated,
  the preserved trace ends with `watchdog.non_yielding task=<u64-or-main>` or
  `watchdog.livelock task=<u64>`. Host timestamps are never recorded. These
  optional and failure-only vocabulary additions do not change the text
  envelope, so the trace format remains version 2.
- A non-empty seed schedule records one `world.seed_cutover_config` event per
  ordered cutover during world initialization, with `index`, `at_ns`,
  `microstep`, and `seed` fields. When a cutover takes effect,
  `world.seed_cutover` records its requested `at_ns`/`microstep`, the actual
  `applied_ns`/`applied_microstep` next random-call boundary, and the new
  `seed`. These optional events use the existing event grammar, so the text
  envelope remains version 2.
- Time-evolved simulator faults are preceded by
  `fault_evolution.boundary now_ns=<u64>`. Seeded scheduling draws and any
  network or process state transitions caused at that timestamp follow the
  boundary record.
- Typed endpoint messages use `network.send`, `network.drop`, and
  `network.deliver` with stable packet ids and node ids.
- Node-state changes use `network.node`.
- Link-filter changes use `network.link`, `network.partition`, and
  `network.heal`. Link-only healing uses `network.heal_links`.
- Path-clog changes use `network.clog`, `network.unclog`, and
  `network.unclog_all`.
- Logical process lifecycle records use `process.kill node=<u64> reason=<literal>`
  and `process.restart node=<u64>`. Reasons are `manual` (the harness killed
  it), `restart` (the kill before a harness restart), `auto_crash` (process
  dynamics), `disk_crash` (part of a machine crash), and `run_end` (the
  runner's teardown of managed processes after the scenario). Fault coverage
  does not count `disk_crash` or `run_end`.
- Simulated disks begin with
  `disk.model contract=portable_v2 version=7 sector_size=<u64> torn_write=sector_prefix reorder=crash_global_reverse lifecycle=identity_pending`.
  A disk crash publishes all fault choices, per-metadata then per-data
  classifications (`disk.crash_metadata`, then `disk.crash_write` and
  `disk.crash_set_length`), its summary, and process-kill records
  transactionally. If any trace allocation fails, none of that crash sequence
  remains visible. Data of an identity that did not survive is classified
  `result=orphaned`, and `disk.crash` counts it in `orphaned=<u64>`.
- Applying a named crash profile records
  `disk.crash_profile name=<literal> lost_write=<rate> torn_write=<rate> reordered_write=<rate> lost_metadata=<rate>`.
  A crash-point sweep's profile is also the run attribute
  `marionette.crash_profile`.
- Arming a sweep records `run.crash_point armed_event=<u64>`, referencing the
  `disk.fault kind=armed_crash after_ops=<u64>` event for that request. A
  tracked request's `disk.crash` summary carries the same `armed_event`.
  Sweep effects count only those matching summaries; unrelated crashes and
  replacement requests cannot satisfy a sweep's effect requirement.
- `disk.set_length`, `disk.delete`, and `disk.rename` carry no
  `committed_writes` field: under `portable_v2` they commit no data.
- The one-shot liveness transition records `liveness.transition core_count=<u64>`
  followed by the zeroed-rate events and, when a network is configured,
  `network.liveness_restore` with `core_count`, `restored_links`,
  `cleared_clogs`, and `revived_nodes` fields.

## Network Events Under `tcp_v1`

`tcp_v1` (0.9) adds these events without changing the line grammar. Addresses
print as `10.0.0.1:7000` or `[fd00::1]:7000`.

- `network.model semantics=tcp_v1 address_model=per_host_v1
  timing=<linux|compressed> mss=<u64> send_buffer=<u64> receive_buffer=<u64>`
  once, when the network is composed.
- With UDP enabled, `udp.model` records queue limits and the duplication
  rate. `udp.bind` gives the local address. `udp.send` records the datagram
  `id`, copy index, endpoints, payload length and nominal `deliver_at` for
  each scheduled copy. `udp.deliver` sets `duplicate=true` on a second
  delivery to the same socket. `udp.drop` records `loss`, `fault`,
  `source_down`, `destination_down`, `in_flight_limit`, `queue_full`,
  `unbound` or `peer`. Both delivery and drop carry `from` and `to`.
  `udp.receive` records bytes copied, truncation and peeking. Deliveries
  and receives include the handle and current packet and byte counts.
  `udp.close` retires the handle from watchdog reconstruction.
- `net.send pkt=<u64> from=<node> to=<node> src=<addr> dst=<addr>
  flags=<S|A|F|R...> seq=<u64> ack=<u64> len=<u64> wnd=<u64>
  deliver_at=<ns>`; a segment lost at send omits `deliver_at` and is followed by
  its `net.drop`.
- `net.drop pkt=<u64> from=<node> to=<node> reason=<loss|fault|source_down|destination_down|hold_overflow>`,
  with `fault=<id> mode=<drop|reject|slow>` for fault drops and `roll=<u32>` for
  seeded losses.
- `net.hold pkt=<u64> fault=<id>` and `net.release pkt=<u64>` around a `hold`
  fault.
- `net.deliver pkt=<u64> from=<node> to=<node>` with `conn=<id>`,
  `sock=<listener id>`, or `socket=none` (answered with an `RST`).
- `net.unreachable pkt=<u64> fault=<id> conn=<id|none>` when a `reject`
  fault's signal reaches the sender.
- `tcp.listen`, `tcp.listen_close`, `tcp.connect`, `tcp.accept`,
  `tcp.state conn=<id> host=<node> state=<SYN_SENT|SYN_RECV|ESTABLISHED|FIN_WAIT1|FIN_WAIT2|CLOSING|TIME_WAIT|CLOSE_WAIT|LAST_ACK|CLOSED>`,
  `tcp.retransmit conn=<id> seq=<u64> attempt=<u8> rto_ns=<ns>`,
  `tcp.fast_retransmit`, `tcp.window_probe`, `tcp.syn_drop`,
  `tcp.ack_drop conn=<id> sock=<listener id> reason=backlog_full accept_queue=<u64>`,
  `tcp.reset reason=<text>`, `tcp.error error=<refused|reset|timed_out|host_unreachable|...>`,
  `tcp.timeout`, `tcp.fin_wait2_timeout`, and `tcp.machine_crash host=<node>`.
- `network.fault fault=<id> kind=<partition|isolate|cut|degrade|link|clog|auto_partition|auto_clog>
  mode=<drop|hold|slow|reject> paths=<u64> delay_ns=<ns> until_ns=<ns|0>`,
  `network.fault_heal fault=<id> reason=<healed|expired|link_enabled|unclog|unclog_all|auto_heal|replaced>`,
  and `network.fault_heal_all faults=<u64>` (with `scope=links` from
  `healLinks`).
- `netstat.begin reason=<deadlock|check_failed|scenario_error|watchdog|...>`,
  `netstat.listen`, `netstat.tcp`, `netstat.fault`, optional `netstat.udp_summary`
  and `netstat.udp` queue rows, and `netstat.end`. A
  watchdog failure's table carries `derived=trace`.
- `io.net.lookup ... node=<node>` for a simulated host name, and
  `io.net.connect_timeout handle=<id> conn=<id>` when a `connect` deadline
  abandons an attempt.

## What Goes In

Record data that explains simulator decisions and user-visible simulated
behavior:

- Seed and simulation options.
- Time movement.
- Random choices that affect behavior.
- Scheduler decisions.
- Disk and network fault decisions.
- User service events that help explain a failure.
- Invariant failures and liveness failures.

## What Stays Out

Do not record:

- Pointer addresses.
- Stack or heap addresses.
- OS thread ids.
- Wall-clock timestamps.
- Hash map iteration order unless sorted first.
- Raw unordered container dumps.
- Host file descriptors.
- Platform-specific error strings when a stable code is available.

## Stability Policy

Trace bytes are guaranteed only within the full determinism contract: same
Marionette version, Zig version, target platform, user code, simulation
options, initial seed, and seed schedule.

If Marionette changes the trace layout, it must bump the trace format version.
If Zig's formatter changes output for a value, that is outside the cross-version
trace guarantee, but Marionette should avoid relying on ambiguous formatting in
core simulator events.
