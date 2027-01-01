# Changelog

## v0.13.1 - 2027-01-01

- **Concurrent creation.** Unrelated lookups could make a file creation
  fail or a Unix socket refuse connections. Listings now report the real
  inode and kind throughout creation. A concurrent `readLink` or socket
  parent lookup can no longer create a second lock identity for one file.
  Locks also follow a rename over a destination cached before a crash.
  Thanks to Joshua Li and [Big Pile of Zig](https://github.com/joshuarli/big-pile-of-zig/pull/147)
  for the initial fix, reproductions and the two filesystem reports below.
- **Open files.** Deleting or replacing a name leaves existing handles
  attached to the original inode. An open waiting for a file lock also
  keeps that inode, even if the directory is synced and the name reused.
  Existing handles can still read, write and sync the file. Its space is
  freed when the last handle closes and no open is waiting for a lock.
- **Directory iteration.** Readers resume in bytewise name order. Removing
  entries already returned no longer skips their neighbors. A failed
  allocation while building a listing releases every copied name.
- **Breaking change to disk replay.** Disk revision 8 covers the corrected
  file operations and iteration order. Use the original pinned build for
  revision 7 capsules. New runs use revision 8 by default.

## v0.13.0 - 2026-12-17

- **Experimental UDP.** Set `.network.udp = .{}` on a simulated network
  for unicast datagrams, bounded receive queues, connected peer filtering,
  batch I/O, cancellation and timeouts. Cross-host copies can be lost,
  duplicated or reordered. `FaultCoverage.network_duplicates` counts
  extra deliveries to the same socket. The DNS regression reduces and
  replays a stale answer using Zig's standard decoder.
- **Scheduler progress.** After a raw `World.tick` or `World.runFor`,
  an unread datagram could freeze virtual time and a TCP reader could
  sleep past delivery. The scheduler now delivers due packets before
  selecting the next deadline. Socket snapshots and zero-timeout TCP
  polls now account for data and acknowledgments due on the current tick.
- **I/O cleanup.** Batch waits now register pending handles in one pass
  and roll back on failure. IP connects can no longer reach a Unix listener
  through its placeholder address. TCP and UDP share address selection,
  link timing and wakeups while retaining separate port spaces.
- **Bounded histories.** `mar.testing.Histories` enumerates short action
  sequences with stable case indices, reruns and disjoint shards.
  New model and native comparisons cover rename chains, crash recovery,
  open handles, descriptor handoff, connection teardown and clock changes
  during waits. The UDP suite checks 4,096 link histories with three
  receiver polling patterns.
- **Discovery measurements.** `zig build discovery -Doptimize=fast -- 10 24`
  compares seeded, mutation-guided and bounded searches on two missing
  durability barriers and a corrected publisher. The JSON includes misses,
  crash effects, time and cases to detection, and exact replay before and
  after reduction. See [measurements](docs/performance.md#discovery).
- **Downstream checks.** [Local verification](docs/development.md#downstream-checks)
  includes optional pinned Jig socket and journal scenarios and raftz WAL
  recovery tests.
- **Win64 compilation.** The library test root now cross-compiles for
  `x86_64-windows-gnu`. Simulated handles preserve their numeric identities
  and file metadata preserves all 64 inode bits. Windows execution remains
  unsupported.
- **Breaking change to network replay.** Model revision 7 resets late TCP
  data after close even when the peer window stalls FIN. Use the pinned
  0.12 build to replay revision 6 capsules. Leave the model revision at
  its default for new runs. Simulation, capsule encoding and replay reject
  stale revisions. A paired greeting regression demonstrates how closing
  early can truncate a reply and how send shutdown plus draining avoids it.

## v0.12.0 - 2026-12-13

- **Replay and diagnostics.** Passing and failing reports own their clock
  settings, including after the source capsule is freed. A divergent
  scheduler wake returns a replay diagnostic. Capsules must include format,
  version, build provenance and the configured network's model revision.
  Encoding, replay and reduction check the running disk revision. Invalid
  decision requests leave the fuzzer input untouched.
- **Network delivery.** Typed endpoint loss and ordering follow effective
  arrival time, including holds and clogs. A manual heal preserves the
  order of messages already visible on its tick. Polling after a partition heals
  cannot recover a lost message. TCP closes with unread data reset the peer
  even after a send shutdown. Unix batch writes report empty writes and
  unsupported control data immediately, including on a full buffer. Strict
  mode records unsupported socket operations. Pipes accept header-only
  writes and complete empty batch writes even when full. Repeated data
  larger than the address space can still supply a bounded write prefix.
- **Process lifetime.** Concurrent spawns with a working directory receive
  distinct PIDs. Signal cleanup and a later deferred close preserve other
  holders' descriptors. Process reap waits for cooperative helper cleanup.
  Connections awaiting accept survive the connecting child's exit. A socket
  passed as file stdio supports streaming I/O. Group cancellation no longer
  allocates a list of members. A failed cancellation or kill trace is
  reported without interrupting resource cleanup.
- **Clock and campaign boundaries.** Changes to drift preserve fractional
  time. A clock fault that fails to record leaves the reading unchanged.
  The coverage summary counts clock changes and nonzero timer delay draws.
  Campaign setup releases partially allocated reachability state, and
  malformed reach events propagate an error.

- **Disk model revision 7.** Syncing a rename preserves the earlier moves
  needed for that destination to survive a crash. Writes spanning sectors
  or buffers report an accepted prefix if a later part runs out of space,
  so retries advance the shared cursor. Automatic and `.now` file timestamps
  follow the storage domain's real clock. Revision 6 capsules require their
  pinned build.

- **Breaking: bounded Unix-domain stream buffers, network model version 6.**
  Each direction of a Unix stream holds
  `SimulateOptions.unix_stream_buffer_bytes` (default 212992, Linux's socket
  buffer size). A write takes what fits and returns that count; with no room
  it waits until the reader drains bytes or either side closes, and a write
  waiting on a peer that closes fails with `SocketUnconnected`. `Batch`
  reports write readiness. Writes used to land at once in an unbounded
  buffer, which hid deadlocks between processes that both write before
  reading. A zero buffer is `InvalidUnixStreamBuffer`. Replay rejects network
  capsules recorded under version 5.

- **Hosts disagree about time.** `SimulateOptions.clocks` gives each host
  its own `real`, `awake`, and `boot` clocks over the shared timeline: fixed
  or seeded offsets and drift, and timer delays drawn per sleep or timed
  wait. `Control.jumpClock`, `suspendClock`, and `setClockDrift` inject
  wall-clock jumps, suspends, and drift changes, and move every armed
  timeout to the true time its host's clock now reaches it. `hostClock`
  reads a host's clock. Every draw is on the decision tape and the options travel in
  capsules. Default clocks add no events or choices. Older capsules
  require their pinned build. See [Host Clocks](docs/clocks.md).

- **Required states.** `Env.reach` and `Control.reach` mark a state a run
  reached, and a harness's `must_reach` lists the ones a seed loop, crash
  sweep, or campaign must reach at least once. `H.fuzz` and
  `H.sweepCrashPoints` fail with `RequiredStateUnreached` when none of their
  cases reached one; campaigns count the cases per state in
  `Summary.reached`, keep the counts in the journal, and name the first
  unreached state with `Summary.unreached()`. Call
  `try summary.requireReached()` to enforce the requirement on a summary.

- **Fuzzer input drives simulator decisions.** `H.runFuzzInput`,
  `H.runFuzzInputWithArtifacts`, and `H.expectFuzzInputPass` run a case
  whose decisions come from `std.testing.fuzz` input: scheduling, wakeups,
  faults, and random draws, each keyed by its site id so coverage-guided
  fuzzing can steer them. The run records them on its decision tape, so a
  failure becomes a capsule that replays and reduces without the fuzzer.
  `mar.testing.fuzzDecisions` and `World.Options.decision_source` expose the
  source for hand-built worlds.

- **Files passed to child processes.** `.file` stdio and `inherit_files` and
  `inherit_dirs` work. A child shares its node's handle numbers, as after
  `fork`, so a passed file keeps its handle and its position, and
  `Context.inherited_files` and `Context.inherited_dirs` list what was
  inherited. A handle stays open until every process holding it closes it or
  ends, so a pipe end passed between two children carries a pipeline, and
  `Child.wait` closing the parent's end no longer closes a second child's
  stdin. Passing a handle that is not open fails with `Unexpected`.

- **Stronger child termination.** A signal that ends a child closes its
  files, sockets, and directories and releases its locks immediately, as a
  kernel does, instead of when its task next observes the cancellation. It
  used to close only the child's stdio.
- **A program's tasks belong to it.** Tasks a program starts with
  `Io.async`, `Io.concurrent`, or a group share its working directory and
  process group, close their files with it, and are canceled when it exits
  or is signaled, as a process's threads end with it. They used to resolve
  paths against the root and run on after the program ended. Children it
  spawned still outlive it.
- **Timeouts past the clock's range never fire.** A sleep, futex wait,
  connect, or batch wait whose timeout lies past the end of the simulated
  clock, or past its last tick on a coarse `tick_ns`, now waits until woken
  or canceled. Sleeps and coarse-tick waits used to panic, and some waits
  past the range timed out at once.

## v0.11.0 - 2026-12-10

Independent host storage: each host owns a storage namespace and a crash
domain, shared only on request. Experimental Unix-domain stream sockets,
simulated child processes, and seed loops for plain tests. One ownership
layer for every simulated resource. The fixes planned for 0.10.1 are folded
in.

- **Seed throughput.** Reuse scheduler scratch buffers, copy escaped trace
  text in spans, avoid reparsing provably valid record formats, transfer final
  trace/tape ownership, and index repeated reduction-site occurrences while preserving trace and decision semantics.
  `mar.seed.Shard` partitions the original fuzz/campaign sequence across isolated
  workers; `-Dseed-sweep-shards` runs nightly workers from one compiled test
  executable. Campaign journal version 2 records shard identity; version 1
  journals remain readable and resumable. `baseline-scaling` and
  `tools/compare-performance.py` provide reproducible before/after measurements.

- **Breaking: disk model revision 6.** A corrupt sector now reads damaged at
  every byte, not only its first, so `std.Io` reads that skip the sector's
  first byte observe it, and rewriting the whole sector repairs it once
  synced. A transient corrupt read damages the whole returned buffer. A torn
  write tears at a seeded sector boundary (`disk.fault.crash_torn_sectors`)
  instead of always at its midpoint, and `disk.crash_write result=torn` adds
  `landed_len`. Replay and reduction reject capsules recorded under earlier
  revisions. `tests/model_fidelity_011.zig` holds the regressions.

- **Liveness across domains.** The liveness transition clears faults on
  every storage domain and restarts each crashed domain that holds a core host
  before reviving its processes; non-core domains stay crashed. Invalid host
  counts fail before storage domains are allocated.
- **Domains stay independent everywhere.** Deleting a file on one host no
  longer closes an unrelated open file on another host whose file happened to
  share its slot in its own domain, and `SimProfile.apply` sets the profile's
  disk faults on every storage domain instead of only host 0's. A crashed
  disk's errors name its own domain's crash in `io.fault_effect`, not another
  domain's later one.
- **Seed loops for plain tests.** `mar.testing.Seeds` gives each of `count`
  consecutive seeds a fresh world and simulation, for tests that drive
  `std.Io` without `mar.Harness`. It supports `.shard` and `.rerun`, and
  prints the seed a failing loop stopped at. Experimental; see
  [Seed Loops](docs/api.md#seed-loops).
- **Allocator guidance.** [Choosing An
  Allocator](docs/api.md#choosing-an-allocator) covers which allocator to use
  for tests, sweeps, and arenas, and which allocations can be faulted.
- **Simulated child processes.** `std.process.spawn`, `Child.wait`, and
  `Child.kill` run Zig functions registered with `Sim.installPrograms` as
  child processes, with simulated pipes for stdio. `Sim.signal` signals a
  child or a process group. Joining a process group that does not exist
  fails with `PermissionDenied`, as `setpgid` does. A program resolves
  relative paths against its working directory, which must exist, and the
  files, sockets, and locks it opened close when it exits. Pipes wait for
  readiness in a `Batch`, so `std.process.run` honors its timeout. A node
  stop wakes a caller outside the node that waits on a child's pipe, such as
  the harness. Spawn options the simulator does not model record
  `io.unmodeled`, so strict runs flag them. Spawn and
  reap record `io.process.spawn` and `io.process.exit`, and a failure to
  record them fails the run instead of dropping the event. See
  [Child Processes](docs/api.md#child-processes).

- **Unix stream sockets.** `UnixAddress.listen` and `connect` are modeled
  instead of rejected. A pathname bind creates a socket file through the
  host's storage domain, so the file follows the disk's crash model and stays
  stale after its listener closes until it is unlinked; abstract names bind
  per host. Connects reach only the host's own listeners, and a closed peer
  fails writes at once with `SocketUnconnected`. One write wakes as many
  waiting readers as its bytes satisfy. A Batch read on a Unix stream waits
  for readiness. A full backlog refuses rather than blocks, and
  writes never block. Experimental; see [Unix-Domain
  Streams](docs/std-io-net-conformance.md#unix-domain-streams). A differential
  test checks the portable behavior against a real socket.
- **One owner for every simulated resource.** Internal. Each process keeps
  one table of what it owns (handles, directory handles, futures, closures,
  groups, futex keys, operation scratch, batch waits, children), and every
  entry records its process incarnation and, where only one task can release
  it, that task. Each kind declares its exit, reap, leak, and release
  behavior once, and kill, power loss, leak checks, and deinit all run over
  the kinds in one order; a column without a kind does not compile. Kill and
  power loss share one path, and safe builds check that a stopped
  incarnation holds nothing a process owns. Storage domains own file
  metadata, locks, and path leases; a domain's power loss marks its metadata
  stale once. A task killed inside a `Batch` wait no longer leaves its wait
  registered. A stop that a child's own I/O triggers keeps that child until
  its task returns, and keeps a pipe end until every surviving caller stops
  waiting on it. Traces and fixtures are unchanged.

- **Breaking: `legacy_v0` and `shared_v0` are removed.** Deprecated since
  0.9. `tcp_v1` with per-host addresses is the only network model, so
  `NetworkSemantics` and `AddressModel` each have one value. Capsules written
  before 0.9 name no model; decode now rejects them with
  `error.UnsupportedReplayVersion`, and they replay only on their pinned
  build. Without a `network` option, `std.Io.net` still connects tasks of
  the one host through in-memory pipes. Tests that characterized legacy
  behavior (connect probes, stream frames on path queues, shared stream
  backpressure, the `network_characterization` probes) are gone; their
  `tcp_v1` counterparts are in `tests/network_tcp.zig`. The rest now run
  under `tcp_v1`. The 0.11 compatibility fixtures for the process scenario
  were regenerated: its two hosts gain a `network.model` event and a
  `tcp.machine_crash` at the disk crash, and the test classifies exactly
  those changes against the revision 5 fixtures.

- **Breaking: per-host storage by default.** With a network, every host gets
  its own simulated disk (`SimNetworkOptions.storage = .per_host`), so hosts
  can use the same local paths independently. `shared_storage_hosts` names
  hosts that share one domain and fail together, and `.storage = .shared`
  restores one domain for every host. Workloads in which one host reads
  another's files must request sharing. Capsules record the layout
  (`mar.net.StorageLayout`); options recorded before 0.11 decode as
  `.shared`. `InvalidStorageLayout` rejects a mask that names missing hosts
  or is combined with `.shared`.
- **Per-domain power loss.** `control.diskFor(host)` returns that host's
  domain control (`control.disk` stays host 0's), and `envForNode(host).disk`
  is the host's own disk. Crashing a domain resolves only its pending state,
  stops only its hosts' processes, and drops only their sockets; the other
  hosts keep running with their durable and pending storage intact. Process
  restart reopens the host's own domain.
- **Domains in evidence.** With more than one domain, every disk event leads
  with `domain=<id>` and each `disk.model` event ends with `hosts=<mask>`;
  single-domain traces are unchanged. Resource-leak records name the domain
  too. Crash-point sweeps take `.host` and record it as the
  `marionette.crash_host` run attribute (`mar.crash.host_attribute`).
  `mar.crash.profile_attribute` names the existing profile attribute.
- The replicated-service example cuts power on every host's own domain and
  adds an independent power loss of one backup, under which the primary and
  the other backup keep running and keep their unsynced state.
  `tests/storage_domains_011.zig` covers same-path independence, crashing one
  host among three, explicitly shared hosts failing together, layout
  validation and encoding, and sweeps aimed at one host.

- **Breaking: disk model revision 5 and network semantic version 5.** The
  fixes below, planned as 0.10.1 and folded into this release, change what
  the same decisions replay to, so replay and reduction reject capsules
  recorded with 0.10.0 instead of misreplaying them. Revision 6 above builds
  on revision 5. `tests/regressions_011.zig` holds the regressions, and
  `tests/fixtures/0.10.0-revision5` shows the 0.10.0 workloads change only
  in their disk revision.
- **Data that arrives after `close` resets the connection.** Under `tcp_v1`,
  a socket in `FIN_WAIT` that can no longer read (closed, or shut down in
  both directions) used to accept new data, so the peer's writes succeeded
  until the 60 s `FIN_WAIT_2` timeout. As on Linux (`TCPAbortOnData`), it now
  answers with an `RST`, and the peer's next write fails with
  `ConnectionResetByPeer` a round trip later. A half-closed socket
  (`shutdown(.send)`) still receives data.
- **The accept backlog holds when handshakes complete together.** The limit
  was checked only when a `SYN` arrived, so handshakes started together could
  all complete and overfill the queue. As on Linux, a final `ACK` that finds
  the queue full is now dropped (`tcp.ack_drop`); the half-open connection
  retransmits its `SYN-ACK` and completes once there is room.
- **A write past end of file that does not fit leaves no gap behind.** The
  gap was zero-filled before the payload's capacity check, so a write that
  failed with `NoSpaceLeft` still extended the file with zeros. The gap fill
  now checks room for the whole write first (`DiskWrite.reserve_len`).
- **A stale directory handle no longer reports its replacement.** `stat` on a
  `Dir`, or on a directory opened as a `File`, looked the directory up by its
  stored path. After the directory was removed and the path reused, it
  reported the new directory's inode. It now reports `AccessDenied`, as a
  deleted file's handle does.
- **Disk latency options near the clock's end report `ClockOverflow`.** A
  minimum latency plus jitter past the u64 range, or a full-range jitter,
  overflowed with a panic instead.

## v0.10.0 - 2026-12-09

Harness and diagnostics: the common workflow, settled with the pinned
validations as its acceptance test, and failures that explain their
decisions and operations. The final API freeze follows 0.11.

- Development and CI use Zig 0.17.1. `minimum_zig_version` stays 0.17.0.
- **Disk model revision 4.** A partial write used to inject application read
  faults into its internal sector fill. This could fail the write or persist
  a transient read glitch in otherwise untouched bytes. Replay and reduction
  reject capsules recorded with earlier disk revisions.
- **Concurrent file writes no longer lose data.** Two tasks writing different
  bytes of one sector could each read the old sector across disk latency and
  write it back, so one write vanished with no fault injected. Two streaming
  writes on one handle could start from the same position and overwrite each
  other. Writes and length changes to a file now run one at a time, as under a
  kernel's per-inode write lock, and streaming reads, writes, and seeks on a
  handle run one at a time, as under its file position lock. Reads are not
  blocked by writes, and uncontended operations trace exactly as before.
- **A complete replicated-service example.** `examples/replicated_service.zig`
  replicates writes from a primary to two backups over `std.Io.net`, keeps
  durable logs, cuts power, restarts every replica as a managed process, and
  checks that acknowledged writes survive. Its planted bug (acknowledging
  before syncing) fails, exact-replays from a capsule, reduces, and is kept as
  a seed regression, using only public runner APIs.
- **Breaking: escaped structured recording.** `record(fmt, args)` validates
  its literal format text at compile time (a literal event name, literal keys,
  and `key=value` fields) and writes `{s}` string arguments with trace
  escaping, so no string value can break trace syntax. A field whose value
  formats to nothing, such as an empty string or `key={s}{s}` with two empty
  strings, is recorded as a lone `%` (`key=%`), in `record` and in structured
  text fields, instead of failing the run; escaping never otherwise writes a lone `%`, and
  literal format values may not contain one. A format that cannot form a valid
  payload is now a compile error.
- **Descriptive time errors.** `World.runFor`, `World.tick`, and
  `Control.runFor` return `DurationNotTickAligned` or `ClockOverflow` instead
  of asserting, before time moves; disk, network, and process options return
  the same errors (`TimeError`). `InvalidDuration` remains for zero or
  mode-inconsistent durations.
- **Breaking: choice sites in text traces.** Trace format version 5 adds
  `site=<choice site>` to every `world.random_*` decision event. Capsules
  with older traces are rejected with `UnsupportedReplayVersion`.
  `tests/fixtures/0.10.0` classifies the change against `0.8.3`.
- **Correlated fault effects.** A fault-induced disk error that reaches
  application code through `std.Io` records `io.fault_effect` with the node,
  its incarnation, the `std.Io` operation, the modeled cause, the mapped
  `std.Io` error, and the trace event and decision of the fired fault, even
  when the application handles the error. Only fired faults count: a
  `NoSpaceLeft` from `capacity_bytes` records no fault effect.
- **Failure diagnosis.** `RunFailure.print` and the CLI add, after the
  summary, the first differing events of both traces on a determinism
  mismatch, the observed fault effects with their causing events, and a
  bounded tail without empty scheduler wakes. `mar.writeTraceHistory` and
  `mar.TraceFocus` select every event naming a node, disk operation, path, or
  fault (CLI `--history node:1`); `mar.writeTraceTail` and
  `mar.firstTraceDifference` are available directly. Trace summaries count
  `empty_wakes` instead of listing them.
- **Strict capability mode.** `SimulateOptions.strict_capabilities` fails a
  run as the new `unsupported_operation` kind when code touches an operation
  the simulator does not model (symbolic and hard links,
  ownership, memory maps, datagram and Unix-domain sockets, including a
  datagram `connect`), even if the application handles its error, and even
  when the initializer returns the error the operation caused. Without it the operation fails as a host
  without the feature would and records `io.unmodeled`.
- **Breaking:** `Endpoint.receive`, deprecated in 0.9, is removed; use `poll`
  or `awaitDelivery`.
- `legacy_v0` stays deprecated. Its removal is deferred past the one-release
  window until the legacy characterization and regression tests are ported to
  `tcp_v1`, so their evidence is kept rather than dropped.

- **One typed harness.** `mar.Harness(.{ .init, .scenario, .checks,
  .simulate, .name, .capture, .Input })` is built once and drives `run`,
  `runWithArtifacts`, `runCapture`, `expectPass`, `expectFailure`, `fuzz`,
  `replay`, `reduce`, `reduceCapsule`, `campaign`, `sweepCrashPoints`, and
  `expectCrashPointsPass`. Replay always uses the harness's own checks, and
  simulation options default to the harness's or to `.{}`. The `anytype`
  config entry points remain for now.
- **Outcome assertions.** A harness `capture(case, allocator)` returns an
  outcome from the app state when the scenario returns; `runCapture` hands it
  back with the report. Capture runs in every execution, replay included, so
  a capture error or recording replays like the rest of the scenario.
- **Typed inputs.** A harness `Input` type makes a scenario parameterized:
  `Options.input` supplies it, `H.input()` reads it, and it is recorded as the
  `harness.input` run attribute, so replay and capsule reduction decode the
  same input. A caller-supplied `harness.input` attribute is rejected with
  `ReservedRunAttribute`.
- **Fail a run from a task.** `Control.failRun(err)` fails the run from any
  task or the scenario. The scheduler stops dispatching and records
  `run.task_failure`; the runner reports the new `task_failed` kind with the
  error name and a complete tape, so the failure replays and reduces instead
  of crashing the worker with a panic. Error-returning `std.Io` futures awaited
  by the scenario fail it with `scenario_error`.
- **Breaking: infallible recording.** `Recorder.record`, `Recorder.event`,
  `Recorder.beginOperation`, `Operation.event`, `Operation.end`, and
  `Env.record` no longer return errors; drop the `try`. In simulation the
  first recording failure is latched on the world and the runner fails the
  run with the new `recording_failed` kind at its next boundary.
  `Recorder.fromSink` gives production code a destination for formatted
  event lines.
- **`Control` carries what harnesses need.** `chooseBool`,
  `chooseIntLessThan`, `chooseU64`, `randomBytes`, `now`, an infallible
  `record`, `traceBytes`, and `harnessAllocator` (the runner's untraced
  allocator for harness-owned state). `World` stays an engine detail.
- **Breaking: one process-control surface.** `control.process` (`kill`,
  `restart`, `setDynamics`) is the only way to drive process faults;
  `Simulation.killProcess` and `restartProcess` are removed. Managed
  ownership stays on `sim.manageProcess`.
- **Grouped namespaces.** `mar.disk`, `mar.net`, `mar.replay`,
  `mar.decision`, `mar.trace`, `mar.campaign`, `mar.crash`, `mar.process`,
  `mar.alloc`, and `mar.seed`. The flat names remain as aliases until the
  first stabilization candidate.
- **Reproduce without editing code.** `reproOptions(b)` in `build.zig`
  declares `-Dmarionette-seed` and `-Dmarionette-capsule` and records the
  consumer's Git revision (with `-dirty`); `mar.repro.identity` fills a
  `ReplayIdentity` from it, and `Harness.fuzz` reruns exactly the requested
  seed. A fuzz failure prints the option that reruns it. `mar.cli.run`
  gives a downstream harness executable `rerun`, `replay`, and `reduce`
  commands over a seed or a retained capsule; `rerun --input <json>` supplies
  a typed harness input, which `replay` and `reduce` read from the capsule.
  `replay` exits 0 only when the capsule's recorded result reproduces and 1
  when the run now passes, fails differently, or diverges.
- **Precise errors.** Network control returns `ControlError` instead of
  `anyerror`.
- **Toward the stabilization gates.** The [stability ledger](docs/stability.md)
  classifies every public surface as a 1.0 candidate, experimental, or
  deprecated, with deprecation rules. `zig build check-baseline` fails when
  the deterministic baseline totals exceed `benchmarks/budget.json`, and CI
  runs it. The host-differential exchanges also run under `tcp_v1` and
  compare the accepted peer's source address.
- **The validations run through the runner.** beanstalkz, dusty, pg.zig,
  redis.zig, mailbox, xitdb, the std.Io.net KV example, and the bounded-queue
  scenarios are `mar.Harness` values: no `World.init`, no task panics, and no
  hand-compared traces; the runner's exact second execution proves replay, and
  failures leave capsules. The Ochi harness is unchanged until it builds on
  Zig 0.17 again.
- The runner's teardown of managed processes after the scenario records
  `process.kill reason=run_end` instead of `reason=manual`, and fault
  coverage no longer counts it as a process fault. The `0.10.0` fixtures
  classify the change.

- `Dir.realPath`, `Dir.realPathFile`, and `File.realPath` now work in
  simulation. They return absolute paths under the logical root `/`, which is
  the current directory, and follow a file across `rename`. A missing or
  removed path reports `FileNotFound`. A buffer that is too short reports
  `NameTooLong`. They previously reported `OperationUnsupported`.

- **The simulator compiles for WASI.** On `wasm32-wasi`, simulations run
  without fibers, as on other targets without fiber support. When Zig uses
  zero-sized permissions, simulated permission setters are no-ops and stat
  reports the defaults. `RealDisk.setMode` returns `OperationUnsupported` on
  WASI. CI runs a WASI smoke test both with and without libc.

## v0.9.0 - 2026-11-12

The honest network. Faults no longer turn into invented errors, and endpoints
no longer read each other's state.

- **Network semantics change: `tcp_v1` is the default.** New simulations run
  TCP-lite over a push-based fabric: a three-way handshake, cumulative and
  delayed ACKs, an out-of-order queue, receive windows over bounded per-socket
  buffers, window probes, timed retransmission with exponential backoff, RTT
  estimation, fast retransmit, and `FIN` and `RST` on the wire. A fault by
  itself produces silence. Errors come only from Linux-shaped mechanisms:
  refusal by `RST`, SYN or data retransmission exhaustion, an ARP timeout for
  an absent host, or an explicit `reject` fault. `timing = .linux` uses Linux
  defaults (connect gives up after 127 s, data after 15 retransmissions);
  `.compressed` divides every interval by 100. Set
  `SimNetworkOptions.semantics = .legacy_v0` to keep the previous model, which
  remains fully supported and replays unchanged.
- **Hosts own addresses** (`address_model = .per_host_v1`, the `tcp_v1`
  default). Node N owns `10.0.0.(N + 1)` and `fd00::(N + 1)`, its own loopback,
  port table, and ephemeral range (32768 to 60999). Every node can listen on
  the same port; binding another host's address fails with
  `AddressUnavailable`; `accept` reports the client's real address. A simulated
  DNS resolves `nodeN` and names added with `control.network.addHostName`.
  `AnyNetworkControl.hostIp4(node, port)` and `hostIp6` name the addresses.
  **Migration:** a client that reached another node at `127.0.0.1` must use the
  server's address, or select `address_model = .shared_v0`, which `tcp_v1`
  also supports.
- **The scheduler waits on the network.** Packet arrivals and protocol timers
  sit in one event queue; virtual time advances to them even when every task is
  blocked without a deadline, so delivery never waits for a reader and one
  stalled connection cannot starve another (probe G). A read that can never
  complete because the application set no timeout is reported as a deadlock.
- **Faults are handles.** `partition(left, right, options)`, `isolate(node,
  options)`, `cut(from, to, options)`, and `degrade(from, to, options)` return a
  `NetworkFault` with an id, a disruption mode (`drop`, `hold`, `slow`, or
  `reject`), and an optional `duration_ns`. One composition rule decides a
  packet's fate: `drop` before `reject` before `hold`, with `slow` delays added.
  `healFault` heals one fault and leaves the others; `heal()` still heals
  everything. Partial partitions (nodes in neither group reach both sides) and
  isolate-one partitions are first class. `setLink`, `clog`, automatic
  partitions, and automatic clogs are faults with handles too.
  **Breaking:** `partition` takes options and returns its fault:
  `_ = try control.network.partition(&a, &b, .{});`.
- **Every packet's fate is in the trace**: `net.send`, `net.deliver`,
  `net.drop` (with `reason=loss|fault|source_down|destination_down` and the
  fault id), `net.hold`, `net.release`, and `net.unreachable`, plus `tcp.*`
  socket events and `network.fault` / `network.fault_heal`. A deadlock, a failed
  scenario, and a failed check record a `netstat` table of listeners,
  connections, queues, windows, retries, and active faults; a watchdog failure
  appends one reconstructed from its trace. `control.network.recordNetstat`
  records one on demand. Trace summaries and fault coverage count the new
  events.
- **Real application timeouts.** `io.operateTimeout` and `Batch` awaits now work
  in simulation, with true read and write readiness under `tcp_v1`, so a client
  can bound a read the production way. The KV example's client gained a
  response timeout built this way.
- **Versioned semantics.** Capsules record the network semantics, address model,
  timing, buffers, and `model_version`; decode rejects a `tcp_v1` capsule from
  another model version with `IncompatibleNetworkModel`. Capsules written
  before 0.9 decode as `legacy_v0` and keep their bytes.
- Under `legacy_v0`, a partition is now a fault handle too, so
  `setLink(from, to, true)` no longer undoes one; heal its fault, or call
  `heal` or `healLinks`.
- Process kill closes the host's sockets the way a kernel does: buffered data
  and a `FIN`, or an `RST` over unread data, crossing the fabric like any
  packet. A disk crash is a machine crash: sockets vanish without a packet.
- The pinned validations run on `tcp_v1` and no longer rely on invented errors:
  the KV client and dusty's fetch use their own deadlines across partitions,
  and their oracles assert fault drops. All characterization probes have a
  `tcp_v1` counterpart with Linux expectations in `tests/network_tcp.zig`;
  the `legacy_v0` probes remain as the legacy contract.
- The baseline (`zig build baseline`) measures a lossy `tcp_v1` transfer.
- **`Endpoint(Message)` contract.** Typed endpoints stay experimental under a
  declared delivery and ownership contract (at most once, no duplication,
  ordered by delivery time then send order, traced loss reasons). Adds
  `Endpoint.poll`, which never advances virtual time, and `awaitDelivery`,
  which advances only to this endpoint's own next delivery.
  **Breaking:** `sim.endpoint` rejects payload types containing pointers or
  slices at compile time; `sim.borrowedEndpoint` is the explicit opt-in.
  `Endpoint.receive`, which could advance time to any endpoint's delivery, is
  deprecated and will be removed in 0.10. The examples use `awaitDelivery`.
  The [network model](docs/network.md#typed-endpoints) documents the contract
  and the migration path to `std.Io.net`.
- **Deprecated:** `semantics = .legacy_v0`. Under the one-release policy for
  replaced models, 0.10 removes it; its capsules replay on 0.9 or earlier
  pinned builds.

- **Release review fixes.** Fault registration and typed-endpoint creation
  free their allocations exactly once on failure. Typed endpoints honor
  overlapping and timed holds, drop/reject precedence, directed slow-fault
  latency, jitter, and loss, and FIFO delivery on each `tcp_v1` message path.
  TCP jitter accepts the full duration range without overflowing its draw
  bound, and RTT estimates use each segment's own ACK instead of counting
  idle time before a later write. Allocation-failure, fault-composition,
  ordering, timing, and capsule replay regressions cover these corrections.
- **Deadline ordering.** A TCP connect or blocked batch operation honors its
  original deadline before accepting readiness at a rounded scheduler tick.
  Timeouts do not consume late read data or newly available write capacity;
  already-ready batch operations still support zero-time polling. Tests cover
  relative and absolute deadlines, task and harness contexts, exact-deadline
  ties, batch retries, and both read and write side effects.
- **Socket-close wakeups.** Closing a TCP socket wakes all pending batch reads
  and writes, including timed operations, so they observe `SocketUnconnected`
  immediately instead of timing out or remaining blocked without a deadline.
- **Candidate compatibility.** Network model version 4 rejects earlier
  version-1, version-2, and version-3 candidate capsules with `IncompatibleNetworkModel`.
  Disk revision 3 and both storage review fixes shipped in 0.8.3 are retained
  unchanged.

## v0.8.3 - 2026-11-11

Storage correctness. The disk contract is now `portable_v2` (disk model
revision 3), which separates data durability from namespace durability. Two
`portable_v1` behaviors hid missing-sync bugs: rename committed unsynced
source data, and an empty creation was a pending zero-length write that a
lost-write crash removed even after a parent-directory sync.

- **Disk-model correction.** Unsynced writes and length changes stay pending
  on the file's identity across `rename`, `delete`, and `setLength`, which no
  longer commit data. Creation is a namespace record, so a parent sync alone
  makes an empty file durable. A crash resolves namespace changes first, then
  the data of surviving identities; data of an identity that did not survive
  is classified `orphaned` without a fault decision. A durable delete or
  replacement discards the removed identity's pending data. See the crash
  outcomes for replacement, truncation, deletion, and recreation in
  `docs/disk-fault-model.md`.
- **Versioned semantics.** `disk_semantic_contract` is `.portable_v2` and
  `disk_semantic_version` is 3. Replaying or reducing a capsule recorded under
  another disk version fails with the new `error.IncompatibleDiskModel`
  instead of `IncompatibleReplay`; `portable_v1` artifacts replay only on
  their pinned build. `disk.model` reports `lifecycle=identity_pending`.
- **Named crash profiles.** Adds `CrashProfile` (`clean`, `lost_write`,
  `torn_write`, `mixed`), `DiskControl.setCrashProfile` and `crashWith`, and
  `DiskFaultOptions.withCrashProfile`. Applying a profile records its
  resolved rates as `disk.crash_profile`.
- **Breaking:** `CrashSweepOptions.profile` is required. The sweep records it
  as the `marionette.crash_profile` run attribute and applies it when the
  scenario arms its point. `CrashSweepOptions.require`
  (`CrashEffectRequirement`) makes a passing sweep without the required data
  or namespace effects fail with `CrashEffectRequirementUnmet`.
  `CrashSweepResult` now counts injected, eligible, and effective points and
  sums their `CrashEffects`. Adds `crashEffects(trace)`.
- Paired correct and deliberately broken workloads (`tests/storage_083.zig`):
  atomic replacement without a file sync or without a parent sync, and an
  empty marker without a parent sync, each fail at an eligible `lost_write`
  crash point, exact-replay, and reduce; the correct versions pass with
  required effects. The pinned xitdb validation adds a commit crash-point
  sweep under `lost_write`, `torn_write`, and `mixed`, with a harness mutant
  that omits the parent sync.

- **Release review fixes.** Torn writes land in the same issue order as full
  writes and length changes, unless an explicit reorder fault reverses them.
  A pending truncation can no longer erase a later torn prefix without that
  fault. Crash-point counts and effect requirements include only the sweep's
  tracked requests, excluding unrelated setup, recovery, and replacement
  crashes. Tests cover both operation orders, reorder on/off, and sweep
  accounting with and without watchdog isolation.
- **Candidate compatibility.** Disk revision 3 rejects earlier revision-2
  candidate capsules with `IncompatibleDiskModel`; replay them using their
  original pinned build. Tracked crash summaries carry the arming event id,
  and `run.crash_point` identifies the sweep's request. The earlier
  `tests/fixtures/0.8.3` evidence remains intact; `0.8.3-revision3` changes only
  the disk revision for those unchanged workloads.

Changed expectations, classified:

- Traces: `disk.set_length`, `disk.delete`, and `disk.rename` drop the
  always-zero `committed_writes` field; `disk.crash` adds `orphaned`;
  `disk.crash_metadata` events now precede the data events of the same crash;
  a pending `setLength` is classified by `disk.crash_set_length`; an empty
  creation no longer appears as a zero-length `disk.crash_write`.
- `tests/fixtures/0.7.1` is kept unchanged as `portable_v1` evidence.
  `tests/fixtures/0.8.3` recaptures the same scenarios, and
  `tests/compatibility_072.zig` fails if any difference other than the
  declared model line, empty-creation classification, and the resulting
  event renumbering appears. The 0.7.1 capsule is rejected for replay.
- `setLength` always records a pending operation, so an extension with no
  earlier pending writes now allocates; allocation failure leaves the cached
  and disk lengths unchanged.
- Fault draws: a crash spends no decision on orphaned data, and namespace
  rolls now precede data rolls, so crash-time decision order differs from
  0.8.2 for workloads with pending state.

## v0.8.2 - 2026-11-03

- A terminal scheduler failure during `Future.await` or `cancel` now stops the
  runner callback instead of returning fabricated zero bytes as its result.
  Pointer-valued futures can no longer turn step-budget exhaustion into a
  worker or host crash. Initialization, checks, and cleanup use the same
  boundary; the original scheduler failure and complete tape are retained.
- Crash-point sweeps track whether their particular armed crash fired.
  Recovery rearming no longer stops a sweep early, and unrelated manual or
  replacement crashes no longer extend it. Finishing a sweep cancels only its
  own pending request. Adds caller-owned `DiskControl.CrashTrigger` tracking.
- **Decision-model correction.** A zero automatic process or network schedule
  draw now disables that occurrence, so reduction removes automatic crashes,
  restarts, partitions, heals, and clogs instead of giving them a finite delay.
  Previously recorded capsules containing these zero schedule draws no longer
  replay exactly; use a new harness build identity for new captures.
- Sending a file to a simulated stream (`Stream.Writer.sendFile`) now falls
  back to reading the file and writing its bytes, as on hosts without
  zero-copy support. It previously failed with a fabricated `NetworkDown`.
- `File.setTimestamps` and `Dir.setTimestamps` now set modification and access
  times in simulation; they silently did nothing. Simulated `stat` reports the
  access time it stores, and `Disk.setTimes` sets times on the simulated and
  real disks. Setting times never makes pending writes durable, and times
  survive a crash.
- `Dir.deleteDir`, and with it `Dir.deleteTree`, now remove directories in
  simulation; `deleteDir` previously reported `FileNotFound` for an existing
  directory. Adds `Disk.deleteDir` on the simulated and real disks. A removal is
  pending until its parent is synced, and once durable it keeps the deletes and
  renames that emptied the directory, so a crash cannot restore entries into a
  removed directory. A handle to a removed directory reaches nothing by name and
  never changes or syncs a directory recreated at its path.
- Adds `DiskFaultOptions.capacity_bytes`, a disk-full limit: a write or
  `setLength` extension that would grow usage past it fails with `NoSpaceLeft`,
  through `std.Io` as well (`File.setLength`, whose error set has no
  `NoSpaceLeft`, reports `FileTooBig`).
  Overwrites need no new space and deletes free it. Fault coverage counts these
  refusals as `disk_no_space_errors`.
- `File.lock`, `tryLock`, `unlock`, and `downgradeLock` now work in simulation
  on the same lock table as open-time `.lock` options; they previously failed.
  Changing a held lock releases it first, as `flock` does. Directory handles
  return `FileLocksUnsupported`.
- `Dir.createFileAtomic` and `Dir.renamePreserve` now work in simulation, so
  `File.Atomic.replace` and `link` can write a temporary file and move it into
  place. They previously failed, `createFileAtomic` with a fabricated
  `NoSpaceLeft`. The temporary name is a recorded random decision.
- Operations the simulator does not model now fail with honest errors instead
  of the standard stubs' `FileNotFound` and `NetworkDown`: hard links and
  `realPath` report `OperationUnsupported`; ownership changes and symbolic link
  creation report `PermissionDenied`; `readLink` reports `NotLink` for an
  existing path; UDP reports `ProtocolUnsupportedBySystem`; and Unix-domain
  sockets report `AddressFamilyUnsupported`.
- File and directory permissions now work in simulation: `File.setPermissions`,
  `Dir.setPermissions`, `Dir.setFilePermissions`, and the permissions given at
  creation set the mode `stat` reports, through `Disk.setMode` on the simulated
  and real disks. Modes are recorded, not enforced, and like timestamps they
  survive a crash. The setters previously reported `FileNotFound`.

## v0.8.1 - 2026-10-26

- **Decision-model change.** Every probabilistic fault roll (network drops,
  disk faults, allocation and application BUGGIFY) now fires on the top
  `numerator` rolls of `0..denominator` instead of the bottom ones, so a zero
  roll never fires. Reduction replaces removed decisions with zero, so it
  previously injected faults and could never remove one that had fired; it now
  strips them. `BuggifyRate.fires(roll)` states the rule. The same seed now
  produces different fault outcomes, so capsules recorded before 0.8.1 that
  contain fault rolls no longer replay; give the harness a new build identity.
- Runner configs reject unknown fields at compile time. Optional fields are read
  by name, so a misspelled one such as `.chekcs` was ignored and a test passed
  without running its checks. `runSimCase`, the `expectSim*` helpers,
  `replaySimCase`, the reduction entry points, and `runCampaign` now name the
  unknown field in a compile error.
- Canceling a task blocked in `Future.await` now forwards cancellation to the
  awaited child and joins it, fixing hangs when the child is waiting at a
  cancellation point. Cancellation responsibility follows Zig 0.17's
  `std.Io.Threaded`: the parent re-arms its request if the child does not
  acknowledge it or calls `recancel`. Explicit `Future.cancel` joins preserve
  the caller's own pending cancellation.
- Restarting a node with no registered lifecycle revives its I/O and runs no
  callback, so a disk crash, which kills every process, no longer forces a
  placeholder `ProcessLifecycle`. `transitionToLiveness` no longer requires
  lifecycles for killed core nodes, and automatic restarts revive unregistered
  nodes instead of failing with `ProcessNotRegistered`.
- Adds crash-point sweeps. `sweepCrashPoints` and `expectCrashPointsPass` run a
  scenario once per disk operation, crashing before it, until the work under
  test completes. Scenarios mark that work with `SimCase.armCrashPoint` and
  `finishCrashPoint`; each point is an ordinary exact-replayed run whose point
  is a run attribute, so a failing point replays from its capsule, and the
  config's `artifacts` receive the failing point. The armed crash is cancelled
  when the scenario returns or fails, before checks and cleanup. Adds
  `DiskControl.disarmCrash`, and a firing armed crash now records
  `disk.fault kind=armed_crash fired=true`.
  Sweep completion tracks the scenario's own armed region, so ordinary armed
  crashes during setup or recovery neither satisfy sweep arming nor keep a
  completed sweep running. Passing sweep outcomes survive watchdog execution
  and capsule replay.
- Documents and tests directory durability through `std.Io`: syncing a
  directory opened with `allow_directory` commits its entries, so durable code
  does not need the `Disk` capability for `syncDir`.
- Connect probes no longer take a stream buffer. Empty messages hold no pooled
  buffer, so a connection whose reader never reads can no longer exhaust the
  world's 64 stream buffers and make an unrelated connect fail with
  `SystemResources`. Unrelated connections still share those buffers for data
  until 0.9.
- Adds network characterization tests (`tests/network_characterization.zig`)
  that record how today's stream model reacts to partitions, closes, kills,
  loss, and binds, next to what Linux TCP does instead, so the 0.9 network
  model changes each expectation deliberately.

## v0.8.0 - 2026-10-20

- Requires Zig 0.17.0; updates the source, toolchain pin, and CI checks for the
  new compiler and standard library. Updates xitdb, dusty, and pg.zig validation
  pins; Ochi validation awaits upstream Zig 0.17 support.

- Adds `runCampaign` for bounded unattended seed campaigns over an ordinary
  `runSimCase` config. Campaigns stop on a case count, failure limit, or host
  time budget; survive watchdog-contained hangs and crashes; group failures by
  full failure identity; and record case-level runner errors without stopping.
- Campaign evidence directories hold the first occurrence of each distinct
  failure in the existing artifact layout and an atomically checkpointed
  `campaign.json` journal. Killed or limit-stopped campaigns resume from their
  last checkpoint without double counting or losing written evidence.
- Campaigns can reduce the first occurrence of each new reproducible failure
  within a bounded budget (`CampaignOptions.reduction`), reusing the recorded
  report. Minimized evidence is kept in the failure directory's `reduced`
  subdirectory, and each failure records its reduction cost and outcome.
  Reduction runner errors are recorded against the case with a
  `CampaignCasePhase`.
- `CampaignSummary.metrics()` and the journal report throughput, distinct and
  reproducible failures, reduced failures, and reduction cost.
  `loadCampaignSummary` reads a journal, including a killed campaign's,
  without running anything.
- Adds `reduceCapsule` to reduce a retained replay capsule in a fresh process.
  It replays the capsule exactly, then reduces under the capsule's own runtime
  and simulation options; with the same budget it repeats the original
  reduction step for step.

- Adds `faultCoverage` and `FaultCoverage`: counts of injected faults and their
  observable effects (lost, torn, and reordered crash writes, lost metadata,
  disk read and write errors, corrupt reads, network drops, process kills, and
  allocation failures) read from a trace, so a test can assert its faults
  fired. `summarize` and `--summary` include the same counts, and campaigns
  total them with `cases_without_faults`. Trace parsing no longer limits events
  to 32 fields.

- Adds `SimulateOptions.step_budget`, a deterministic bound on task dispatches
  and scheduler-driven clock advances. Exceeding it fails the run as
  `step_budget_exceeded` at the same step on every execution, records
  `scheduler.step_budget_exceeded`, and keeps a complete decision tape, so
  yielding livelocks replay from capsules and reduce. Budgets exhausted during
  initialization or application cleanup fail the run the same way, and awaiting
  parked work afterwards keeps the budget failure rather than reporting a
  deadlock. Unset budgets are omitted from serialized options, so 0.7 trace,
  capsule, and manifest bytes are unchanged.

- The simulated allocator no longer depends on the host allocator's in-place
  support. A `remap` shrink falls back to allocate, copy, and free, so it always
  succeeds without consuming fault budget; `resize` always declines in place
  (`reason=in_place_unsupported`). Previously, a shrink could fail with an armed
  allocation fault on one backing allocator and succeed on another, and in-place
  resizes recorded host-dependent outcomes.

- Artifact manifests are written to a temporary file and renamed into place, so
  an interrupted write leaves no manifest instead of a truncated one. Campaign
  resume keeps existing failure evidence only when its manifest parses as
  complete.

- Adds `zig build validate-campaigns`: run, kill, resume, replay, and reduce
  campaigns on pinned, unmodified xitdb and redis.zig, each step in its own
  process. Real contracts must hold; deliberate oracle mutants must yield one
  reproducible, reduced failure. CI runs it in every optimization mode and
  uploads the evidence; the nightly workflow runs 5,000 cases per workload.
- Fixes the xitdb crash oracles, which rejected a durable transaction whose
  crash landed after its commit point but before it was acknowledged
  (XITDB-003, a harness bug found by a 5,000-case campaign). A crash-point scan
  now keeps that window covered.

- Fixes compilation on AArch64 CPUs with SVE, such as AWS Graviton3 and
  Neoverse N2/V1 hosts: the fiber switch no longer names the reserved FFR
  register as a clobber. `zig build check-sve` compiles for a Neoverse V1
  target in CI.

## v0.7.2 - 2026-09-29

- Isolates process supervision and managed app ownership from `World` while
  preserving public lifecycle entry points, callback order, and teardown order.
- Runs, replay, and reduction now share one private path for preparing callbacks
  and property checks. Runs and reduction also share configuration setup.
- Documents application, harness, evidence, and experimental/model API roles.
- Adds `tools/verify.sh` for repeatable local checks that skip ignored
  dependencies and generated Zig files.
- Adds a repeatable `zig build baseline -Doptimize=ReleaseFast` workload for run
  throughput, retained trace/tape sizes, and bounded reduction cost.
- Locks representative lifecycle and reduction trace, decision, capsule, and
  artifact bytes to fixtures captured from v0.7.1; formats remain unchanged.

## v0.7.1 - 2026-09-22

- Adds explicit property checkpoints, `checkpoint`/`always` phases, and a fatal
  first-property latch that survives caught errors and later state repair.
- Adds reducible action groups and bounded semantic decision-group reduction.
  Candidates retain the complete failure fingerprint and must pass exact replay;
  minimized capsules execute against the unchanged pinned harness.
- Adds causal event references and explicit operation spans through `Recorder`,
  plus compact deadlock cycles for known task-completion dependencies.
- Adds caller-owned artifact directories with traces, replay capsules when
  available, complete failure/configuration manifests, and overwrite protection.
- Adds world-owned managed process state with automatic kill/reopen wiring,
  failed-reopen retry, and runner cleanup before trace capture/resource checks.
- Adds the runnable `reduce-idempotency` example and end-to-end, allocation-failure,
  capsule, artifact, process, and diagnostic coverage.

- Extends `StateCheck` with deterministic `after_init`, `after_scenario`
  (default), and `both` lifecycle phases. Checks run in declaration order and
  stop on the first failure, with application cleanup included in replay.
- Requires nonempty, unique check names as stable property IDs. Invalid IDs
  return `InvalidStateChecks` before simulation or watchdog isolation.
- Records each property ID and lifecycle phase before evaluation, including
  checks that stall. Advances the trace format to version 4; old version 3
  capsules require the matching released harness build.
- Preserves scheduler failure precedence when a check catches a scheduler
  error and returns successfully.

- Adds pinned lazy Redis client validation (`zig build validate-redis`) for
  command errors, fragmented replies, ambiguous lost-reply retries, and
  truncated pipelines. Checks pool recovery, execution counts, resource
  cleanup, and same-seed replay in the three-optimization external CI matrix.

- Adds pinned lazy pg.zig client validation (`zig build validate-pg`) for
  password authentication, simple-query affected counts, SQL error recovery,
  fragmented responses, and truncated frames, with same-seed trace replay
  and the Debug/ReleaseSafe/ReleaseFast external CI matrix.

## v0.7.0 - 2026-09-04

- Adds strictly ordered superdense seed schedules. A run can reset its
  pseudorandom stream at a `(sim_time_ns, microstep)` decision point, where
  the microstep counts successfully traced random calls at that simulated
  timestamp. Configuration and applied cutovers are trace-visible, retained
  in owned run metadata, and included in failure summaries.

- Routes world, simulator, scheduler, allocation, and simulated `std.Io`
  randomness through the scheduled stream. Random state, cutover position,
  and logical microstep roll back together when a larger traced transaction
  fails, preserving exact retries after allocation or trace errors.

- Removes the untraced `World.unsafeUntracedRandom` escape hatch. Harness and
  model randomness now use traced world methods, while application randomness
  continues to flow through `std.Random.IoSource` over `Env.io()`.

- Validates seed schedules before optional watchdog isolation so malformed
  schedules consistently return `error.InvalidSeedSchedule` instead of being
  misreported as a watchdog result-channel overflow.
- Adds opt-in `check_resources` runner checks after successful application
  cleanup, plus `sim.control.checkResources()` checkpoints. Surviving simulated
  files, directories, listeners, and accepted/client sockets produce
  `ResourceLeak` with deterministic process/handle/path diagnostics. Final
  checks report `resource_leak`, including through watchdog replay. Checks
  preserve primary failures, exclude closed sockets awaiting retirement and
  listener-owned pending accepts, and respect process-kill cleanup.

- Adds the version-1 in-memory decision-tape foundation. Ordinary scenario
  runs now record globally ordered typed choices with stable semantic site IDs,
  logical time, microstep, preceding trace event, alternatives, and selected
  value, then exact-replay that tape during the second execution. Scheduler,
  network, disk, allocation, and automatic-process choices use named sites;
  trace and PRNG rollback also roll tape state back transactionally.

- Returns an owned first-execution tape in passing and failing reports and
  classifies the first site, time, microstep, causal-event, alternatives, or
  tape-length mismatch as `replay_diverged` with expected/actual diagnostics.
  Direct `World` users can record, clone, replay, and finish tapes. Completed
  watchdog workers carry the same full execution record. Terminated workers
  explicitly mark their tapes incomplete and cannot produce replay capsules.

- Adds versioned JSON replay capsules containing exact choices (including
  application `std.Io` random bytes), runtime/model options, trace, failure
  identity, and pinned build/SUT/toolchain/target identities. `replaySimCase`
  rejects incompatible identities or malformed artifacts and verifies the
  full recorded execution. Seeds remain same-build exploration controls;
  arbitrary cross-version replay and reduction are outside this release.
  Nonfinite float metadata uses valid tagged JSON strings and round-trips.

- Fixes SIM-001: shared file metadata and disk identity lookup make live
  processes observe each other's writes/truncation and direct disk mutations.
  Process-local cursors and descriptor lifetimes remain separate. Crash and
  rename/delete behavior retain the named disk contract.
- Fixes SIM-002: fatal replay divergence survives retryable transaction rollback.
  World scalar choice entry points share one transactional implementation.
- Fixes SIM-003 and SIM-004: runner configuration owns inferred tuple metadata
  before its backing storage expires; trace/report attributes share dynamic
  formatting with scientific floats. CLI report writers no longer have fixed
  summary buffers. Reproductions now run in the ordinary regression suite.
- Removes the unused packet-core implementation, its `EventQueue`, and legacy
  `NetworkOptions` export. Unique network contract coverage now exercises the
  active runtime; use `World.SimulateOptions.network` for configuration.
- Fixes allocation-failure cleanup on Linux by completing failure payload
  cloning before publishing its union tag.
- Separates owned execution results, report comparison, watchdog transport, and
  the shared replay codec. Adds configurable watchdog `result_capacity`.
- Fixes cancellation of a parked file-lock waiter freeing the waiter twice.
- Keys file locks by stable shared file identity. Direct disk rename followed by
  reuse of the old pathname no longer inherits an unrelated lock. Deletes
  lock-path rekeying, copied handle lock paths, and retired-path storage while
  preserving destination reservations and source/destination waiter behavior.
- Stops disabled network loss from consuming random decisions, matching the
  documented disabled-fault contract for typed and stream sends.
- Classifies workers that exit before publishing a result as `worker_crashed`
  instead of waiting for and reporting a scheduler stall.
- Advances the text trace contract to version 3 for seed context, attribute
  formatting, watchdog result bounds, and disabled-network-loss draw changes.

## v0.6.3 - 2026-08-24

- Makes scheduler failure a structured, replayable runner outcome. Main-context
  waits now preserve deterministic deadlocks and internal scheduler errors
  instead of panicking; deadlock traces include a compact, task-sorted wait
  state before the scheduler census.

- Routes disk-latency and pathname/file-lock suspension through cancelable
  scheduler waits. Cancellation now reaches blocked file operations through
  the `std.Io` bridge as `error.Canceled`, while partial cancellation and wait
  traces remain available to the failure report.

- Adds an opt-in out-of-process watchdog on supported POSIX hosts. A worker
  that stops reaching scheduler or trace boundaries is classified as
  `non_yielding`; continuing activity that exhausts the total-time or partial-
  trace bound is classified as `livelock`. Shared-memory observation preserves
  completed trace bytes, and ordinary passing or failing runs retain exact
  replay comparison and failure identity across the worker boundary. Real-time
  watchdog cutoffs must reproduce the same identity with nested deterministic
  trace prefixes, so timing may change prefix length but cannot hide a
  divergence within the completed history.

- Lets `expectSimFailure` require any combination of failure kind, error name,
  and check name through `FailureExpectation`. An unrelated replayable setup,
  scenario, scheduler, or invariant failure can no longer satisfy a planted-
  bug test accidentally.

## v0.6.2 - 2026-08-11

- Removes the unused world-only `mar.run` path, `RunOptions`, world checks,
  the `Random` wrapper, and redundant `SimCase` forwarding helpers. Simulation
  cases now pass `World.SimulateOptions` directly instead of relying on a
  reflective field copier.

- Collapses `Tracer` and its wrapper into one `Recorder` capability. A recorder
  is either world-backed or disabled; production options now accept an optional
  recorder directly.

- Names and versions Marionette's simulated disk semantics as `portable_v1`
  (version `1`). Every simulated disk trace now records the sector size,
  sector-prefix tear model, crash-global reversal model, and lifecycle
  commit policy in a `disk.model` event. The public contract constants and
  disk fault-model documentation distinguish this portable adversarial model
  from any OS- or filesystem-specific promise. The trace header advances to
  format version `2` for the mandatory event-vocabulary change.

- Makes disk crash application transactional across allocation, tracing, and
  process notification. Only affected files, directories, and pending metadata
  are staged off to the side, avoiding a deep copy of unrelated durable media;
  seeded fault choices, per-operation classifications, the crash summary, and
  process-kill records roll back together on failure. Only after all fallible
  work succeeds does the disk atomically publish recovered media, enter the
  crashed state, invalidate process-local I/O, and run lifecycle kill callbacks.
  Newest-to-oldest metadata reconciliation gives later surviving creates and
  renames precedence over older rollbacks, rejects cross-kind path collisions,
  and causally preserves ancestor directories required by surviving or already
  durable descendants. Recovery therefore retains a unique, reachable namespace
  under mixed metadata outcomes.

- Makes `std.Io.File.setLength` extension one disk lifecycle operation instead
  of a sequence of fallible zero-sector writes. A failed extension can no
  longer leave disk-visible zero writes beyond the still-cached old length;
  successful extension remains zero-filled by the disk authority. Resizes with
  no pending writes allocate no media, while pending-write commits stage only
  the affected file.

- Adds contract, trace-failure, staged-allocation, tiny crash-boundary,
  metamorphic-sync, and all-profile durable-truth regressions. These make the
  existing whole-sector tear, globally classified reversal, and
  existing-media-only scripted corruption rules release-blocking rather than
  scenario-only expectations.

## v0.6.1 - 2026-07-27

- Makes simulated stream connection establishment a queued deterministic
  network event. Connect now observes source/destination liveness, link state,
  latency, duration/deadline timeouts, and task cancellation before publishing
  either endpoint; failed, timed-out, and canceled attempts roll back their
  probe and socket state. Competing probes on a directed path publish in
  `(deliver_at, packet_id)` order independently of reader-owned stream frames.

- Completes the supported TCP-stream lifecycle contract: listener backlogs are
  enforced, accepted sockets report deterministic abstracted peer metadata,
  port `0` assigns deterministic ephemeral ports, directional shutdown
  implements half-close, and cancellation is delivered at every supported
  blocking network point. Accepted peer IPs remain destination-derived because
  simulated nodes do not model source interfaces. Same-family wildcard
  listeners match literal destinations and preserve active-bind exclusivity.
  `reuse_address` is an explicit abstraction because the simulator has no
  kernel `TIME_WAIT` state.

- Preserves reliable-stream semantics under simulated faults. Segmented writes
  return accepted partial progress, loss cannot expose an interior byte hole,
  process reset discards delayed outbound frames before terminally resetting
  the peer, teardown reclaims queued path/pool capacity, and every capacity
  release wakes blocked writers. Explicit unclog and healing also wake queued
  stream/connect waits at their newly eligible simulated time.

- Adds a checked-in `std.Io.net` conformance ledger and no-fault differential
  coverage that runs the same bidirectional exchange, accepted-peer port/family
  checks, and send-half-close/EOF scenario against host `std.Io.net` and
  Marionette. Targeted allocation, timeout, cancellation, partition, backlog,
  and capacity regressions accompany the contract tests.

- Keeps connection probes separate from readable stream payloads. This avoids
  a ready probe owned by one connecting task making an unrelated reader
  busy-loop, while probe publication retains its own deterministic ordering
  domain. The ownership regression was caught by the pinned Dusty HTTP
  validation.

## v0.6.0 - 2026-07-17

- Exports the tidy build helper through Marionette's dependency `build.zig`.
  The helper locates its own dependency, so `src/main_tidy.zig` resolves inside
  Marionette while scan paths continue to resolve inside the consuming
  package; a nested consumer build now guards that boundary.

- Clarifies the two supported network-testing altitudes. Node-scoped
  `std.Io.net` is the canonical literal same-code path for codecs, framing,
  partial I/O, and stream lifecycle; experimental `Endpoint(Message)` remains
  a protocol-modeling surface with an explicitly documented shallow-copy and
  delivery contract. The redundant public `ByteEndpoint` facade is removed
  while its pooled byte machinery remains private to deterministic
  `std.Io.net`.

- Closes the simulator-TCB audit's runner and lifecycle gaps: `runSimCase`
  forwards every simulation option, keeps setup OOM distinct from scenario
  failure, accepts infallible scenarios, deinitializes pointer-valued apps
  before replay comparison, and rejects empty fuzz campaigns. Process-scoped
  `Env`/`Io` capabilities now fail while killed, manual restart invalidates
  file caches, and a failed restart rolls back partial tasks and handles.

- Hardens suspension and trace ownership. File metadata has stable allocation
  across disk-latency suspension, guarded fiber-stack arithmetic is checked,
  network enqueue/dequeue publishes only after fallible trace recording, closed
  streams reclaim queued pooled frames, async/group storage honors dynamic
  alignment, killed `Group.await` owners release their group state before the
  fiber stack is destroyed, and trace-summary plus low-level world time/random
  state roll back cleanly on allocation failure. Suspended file operations now
  hold kill-safe path snapshots, streaming operations reacquire handles on
  resume, and per-path leases serialize pathname mutations with in-flight I/O.
  Queued handle operations therefore follow a completed rename or reject a
  completed deletion instead of recreating or writing through an obsolete
  pathname. Process kill retires task-owned gate state and aborts a
  main-context pathname wait instead of letting a stale capability keep
  driving the scheduler. Killed async tasks now release their copied closure
  contexts and never-started scheduler adapters immediately; only the future
  result record remains until its required `await`/`cancel` collection.

- Makes final stream delivery transactional: the I/O bridge borrows a ready
  frame, reserves inbox capacity, publishes the network and `io.net` trace pair
  atomically, and only then removes the frame. Allocation failure leaves the
  original bytes queued for an exact retry.

- Confines every `RealDisk` operation beneath its configured root by walking
  parent components through non-following directory handles and refusing final
  symlinks. Exclusive create plus non-following reopen closes the create race;
  the regression covers every file surface and verifies outside data is
  unchanged.

- Makes `Env.io()` the single application-facing authority for clocks, sleeps,
  and randomness, removing the parallel `Env.clock` / `Env.random` interfaces
  and routing BUGGIFY draws through `std.Random.IoSource`. Scheduler timer
  jumps cross automatic process/network fault boundaries and yield to work
  created at each intermediate boundary, while `World.clock()` remains the
  explicit raw harness clock. App sleeps round to ticks, stale killed-node I/O
  returns `error.Canceled`, full-range task-start jitter and network-latency
  jitter avoid overflow, beyond-clock process and network transitions stay
  inert, and failed liveness transitions remain retryable. Tidy now targets
  Zig 0.16's real escape hatches—alternate host I/O backends, raw OS access,
  global logging, host-only process queries, threads, and ambient allocators—
  instead of obsolete time, entropy, filesystem, and network APIs.

- Makes the disk contract match its declared sector model: torn writes land a
  prefix of whole sectors, reorder is one consistently traced crash-global
  reversal, and scripted corruption rejects missing files. The WAL example now
  spans two sectors so its planted recovery bug depends on a real sector-prefix
  tear instead of accidental byte tearing. Reclassifies XITDB-001 as a
  Marionette model bug: its minimized 7-byte-sector counterexample disappears
  under the corrected whole-sector prefix model while the same crash-point
  sweep continues to exercise real unacknowledged windows.

- Canceling a task blocked in `Group.await` now cancels the group's members,
  waits for their completion, and resurfaces `error.Canceled` to the outer
  future.

- Updates the dusty crash and shutdown validations for upstream commit
  `e7a4f4b`: a dead pooled connection is evicted so the same client redials
  after server restart, and graceful shutdown with a parked keep-alive handler
  completes instead of timing out. The old DUSTY-001/002 scenarios remain as
  positive regression coverage for the upstream fixes. The fixed revision is
  now pinned in `build.zig.zon`.

- Removes the cancelled production endpoint bus, its deprecated
  `Production.endpoint`/`byteEndpoint` methods, and the private FIFO/socket
  transport. Production networking is host `std.Io.net`; Marionette endpoints
  are simulation-only. This also removes the blocking host-`accept` test from
  the ReleaseSafe gate.

- Binding a simulated `std.Io.net` listener to port 0 now allocates an
  ephemeral port, matching POSIX bind semantics (issue #2). Ports come
  from the IANA dynamic range (49152-65535) via a rotating cursor shared
  across process backends, so ports are unique world-wide, allocation is
  deterministic per seed, and a just-closed port is not immediately
  reused. The assigned port is surfaced through the returned socket's
  address (`server.socket.address.getPort()`), and `listen` fails with
  `AddressInUse` only once the whole range is occupied.

- Completes the architecture clobber set in Marionette's corrected fiber
  context switch. The x86_64 LLVM path now names the `xmm` and `ymm`
  aliases as well as `zmm`, so CPUs without the wider register classes do
  not retain stale SIMD values across a switch. AArch64 now clobbers the
  allocatable `x18` on targets such as Linux while omitting it on Android,
  Darwin, Fuchsia, Windows, and OpenHarmony targets where LLVM reserves it
  as a platform register by default.

- Hardens stream write backpressure from review findings. Writers now
  park on a world-global backpressure key instead of their own
  connection, so a writer blocked because another connection filled the
  shared byte pool is woken by any drain, not only its own peer's; a full
  directed path queue (`EventQueueFull`) now backpressures the same way
  instead of failing the write with `SystemResources`; and the peer is
  re-resolved and validated before every retry, so a peer that closes or
  dies while the writer is parked surfaces as `ConnectionResetByPeer`
  rather than a stale-pointer retry.

- Adds opt-in randomized task start jitter
  (`simulate(.{ .task_start_jitter_ns = ... })`): every scheduler-backed
  task draws a seeded initial delay and becomes runnable only after that
  much virtual time, so seed sweeps explore start orderings the
  cooperative scheduler otherwise masks structurally. A capability test
  deterministically reproduces a connect-before-listen race and replays
  it byte-identically from its seed. The option defaults off, consumes no
  randomness, and emits no trace when disabled, so existing traces are
  unchanged; enabled draws are trace-visible as `scheduler.start_jitter`.

- Lands 16e, large transfers: a dusty scenario uploads a 512 KiB
  position-patterned body the server verifies byte-for-byte, then
  downloads a 1 MiB chunked body the client verifies byte-for-byte, both
  over one keep-alive connection and spanning hundreds of simulated
  packets. This forced two stream-fidelity fixes in the simulated
  `std.Io.net` backend: writes larger than a pool slot are now segmented
  into 16 KiB frames like a real transport instead of failing with
  `MessageTooLarge`, and a full byte pool now applies write backpressure
  (the writer parks until the receiver drains a frame and wakes it)
  instead of surfacing `NetworkDown` mid-stream. Two peers both blocked
  writing at each other is a real deadlock, exactly as on TCP, and
  surfaces through deadlock detection.

- Lands 16d, dusty pooled keep-alive depth: a pool-reuse scenario (idle
  gaps in virtual time, concurrent fetches growing the pool, sequential
  fetches reusing both connections, connection count pinned via the new
  `io.net.connect` trace event) and a pool-poisoning crash scenario
  (server `killProcess` under a pooled keep-alive connection, restart
  through a registered lifecycle, fresh-client isolation probe). Pins
  `netShutdown` under partition in the before-response scenario: shutdown
  is local in simulation, succeeds mid-partition, and is trace-visible as
  the new `io.net.shutdown` event; partition-respecting peer visibility is
  a recorded gap.
- Records two confirmed dusty 0.1.0 bugs found by the 16d scenarios
  (FOUND_BUGS DUSTY-001/002): the client connection pool never evicts a
  dead connection because write failures never mark it closing, so a
  poisoned client can never recover even after the server returns; and the
  server's graceful-shutdown drain busy-spins forever once any earlier
  connection has closed, because the drain waits on a latched, never-reset
  `std.Io.Event`.
- Adds `mar.expectTraceContains`, the trace-substring assertion the dusty
  and xitdb validations each defined privately; failures print the needle
  and the trace tail.

- Removes the World-config runner family: `runCase`, `expectPass`,
  `expectFailure`, and `expectFuzz`. It was a complete parallel API to
  `runSimCase`/`expectSim*` with no consumers; harnesses with genuinely
  custom state drive `World` directly or use the world-only `mar.run`.
  `Check` and `world_checks` stay, since the sim runner accepts them.
- Removes the `SimControl` root export; `Control` is the single name for
  the simulator-control capability bundle (the two were aliases of the
  same type).
- Removes `ByteTransport`, `CodecTransport`, and the `codec` namespace
  (including `CodecRecvLifetime` and `default_codec_encode_buffer_size`).
  These were convenience wrappers with a single in-repo consumer, and a codec
  interface is a serialization concern that belongs to the app, not the
  simulator. The toy SQL example now encodes into an owned, value-only
  `Endpoint(Message)` payload; the redundant public byte-endpoint facade is
  removed as described above.
- Adds the pinned lazy beanstalkz validation (`validate-beanstalkz`): the
  unmodified `g41797/beanstalkz` work-queue client runs against a
  harness-owned in-memory beanstalkd speaking the text protocol over
  simulated `std.Io.net` streams. Covers a produce/consume round trip with
  bury/kick transitions and the pinned `error.Timeout` empty-reserve
  contract, sequential connection churn (connect, put, quit,
  `shutdown(.both)`, close) drained in FIFO order, a blocking
  `reserve-with-timeout` parked across a five-second virtual publish
  delay, and a server-process crash under a parked reserve that surfaces
  the pinned `error.CommunicationFailure` reset contract before a
  registered restart recovers on a fresh incarnation. All scenarios replay
  byte-identically from the same seed.

## v0.5.0 - 2026-07-06

- Adds the one-shot liveness transition `sim.transitionToLiveness(core)`,
  following the VOPR `transition_to_liveness_mode` shape: zeroes every
  probabilistic simulator fault rate (process dynamics, network lossiness,
  clog and partition dynamics, disk faults, allocation faults), restores
  links, clogs, and node-down state inside the core, restarts a crashed
  disk, and revives killed core processes through their registered
  lifecycles, while non-core failures stay permanent. Trace-visible as
  `liveness.transition` and `network.liveness_restore`; a second call
  asserts as harness misuse, and recoverable validation errors (invalid
  core node, killed core process without a registered lifecycle) are
  checked before any state changes so a failed call stays retryable.
- Keeps consumer builds lean: Marionette's build script registers only the
  public modules when built as a dependency, so depending on Marionette no
  longer fetches its lazy validation SUTs (xitdb, mailbox, Ochi, dusty, and
  their transitive dependency trees) or runs their build scripts, one of
  which shelled out to git and printed `fatal: not a git repository` noise
  into consumer projects.
- Documents the user-facing API surface with contract-level doc comments
  (errors, trace events, alignment and determinism rules): `Env`
  authorities, the network/disk/process/allocation simulator controls and
  their option structs, `SimProfile`, `SimCase` accessors, endpoints, the
  disk handle, and the message pool, so editor hover shows the same
  contracts as the API doc.
- Adds simulated `netLookup` for address literals: IPv4/IPv6 literals and
  RFC 6761 `localhost` names resolve deterministically through the std
  queue protocol (trace event `io.net.lookup`), so an unmodified
  `std.http.Client` request against a simulated server succeeds, including
  the `localhost` two-candidate `connectMany` race where the v6 loopback
  attempt fails cleanly and v4 wins. Real DNS, `/etc/hosts`, and search
  domains remain explicitly unsupported (`error.UnknownHostName`), and the
  fetch replays byte-identically from the same seed.
- Settles two simulator-wide conventions and documents them in the
  determinism doc: a disabled fault (zero rate) consumes no randomness and
  emits no trace, so `Env.buggify` at `.never()` no longer draws or records;
  and misaligned `runFor` durations assert as harness misuse across
  `SimControl` and network control instead of returning
  `error.InvalidDuration`. The buggify change can shift seed streams for
  workloads that rolled zero-rate hooks, which is why it lands inside the
  0.5 release boundary.
- Adds the structural disk crash trigger `control.disk.crashAfterOps(n)`:
  the disk crashes at the operation boundary after `n` more data/metadata
  operations, trace-visible as `disk.fault kind=armed_crash`. The xitdb
  crash-fault fuzzer now arms the trigger instead of measuring an
  undisturbed victim run and sleeping to a tick offset: `measureVictimTicks`
  is gone, each fuzz case runs once instead of twice, and the shrink test's
  crash-point scan is self-bounding via the `passed_no_window` outcome.
- Adds guarded fiber stack-overflow diagnostics on POSIX guard-page targets:
  task fibers register their guard regions with task/process metadata, and a
  `SIGSEGV`/`SIGBUS` handler on the alternate signal stack writes a targeted
  stderr diagnostic (task id, owning process, configured stack size, the
  `task_stack_size` fix) when a fault lands in a registered guard, then
  chains to the previously installed handler so Zig's Debug trace still
  shows the fault site. Non-guard faults chain through unchanged. Subprocess
  tests cover both the overflow diagnostic and the non-fiber fall-through;
  embedders opt out with `simulate(.{ .fiber_overflow_diagnostics = false })`.
- Adds the deterministic allocation authority core: `Env.allocator()` returns
  an app-facing `std.mem.Allocator`, simulation wraps the harness allocator
  with deterministic fail-after, live-byte quota, and BUGGIFY allocation
  faults configured through `control.allocation`, and allocation decisions
  are traced without raw addresses. Production envs return the caller-provided
  backing allocator with no faults.
- Adds the memtable allocation-pressure example: allocation failure is a
  modeled branch with a clean-rejection oracle, a planted commit-before-
  allocate bug the checker catches under deterministic OOM, and a
  `buggify_rate` fuzz scenario.
- Documents the allocation authority in the API and trace-format docs,
  including the decision that all allocation operations are traced by
  default.
- Raises the default scheduler task stack from 256 KiB to 1 MiB. dusty's
  Debug-mode client fetch path needs more than 640 KiB, and fiber stacks are
  lazily paged mmap regions on guard-page targets, so the increase costs
  address space rather than resident memory.
- Adds a pinned lazy dusty validation that runs the unmodified HTTP
  client/server library through simulated `std.Io.net` streams: routed GET
  and POST echo over one keep-alive connection, an exact response oracle,
  and byte-identical same-seed replay.
- Re-scopes the 0.6 roadmap target from production `Endpoint(Message)`
  transport to SUT-driven deterministic `std.Io.net` depth, and defers the
  production transport chain to 0.7.
- Adds cooperative cancellation following `std.Io`'s protocol: `Future.cancel`
  and `Group.cancel` arm a one-shot request that delivers `error.Canceled` at
  the task's next cancellation point (`checkCancel`, `futexWait`, `sleep`,
  `netAccept`, `netRead`, `netWrite`), interrupting cancelable parks
  immediately. `recancel` re-arms, `swapCancelProtection` defers delivery,
  uncancelable waits defer to the next point, and group members are canceled
  in ascending task order. Requests and deliveries are trace-visible as
  `scheduler.cancel_request` / `scheduler.cancel_deliver`.
- Runs the dusty validation through dusty's real `Server.listen` accept loop:
  multi-connection accept, keep-alive reuse, and two cancel-driven shutdown
  shapes, both with byte-identical same-seed replay. A clean shutdown
  delivers `error.Canceled` in the accept park with nothing left to drain;
  a hung-connection shutdown leaves a keep-alive handler parked in a read,
  so dusty's drain times out and its deferred group cancel sweeps the parked
  handler.
- Adds dusty HTTP fault scenarios with an oracle: partition before response
  and mid-response through futex handshakes, pin dusty's observed
  `error.Timeout` contract under a severed link, heal and retry with a fresh
  client, require exact response bodies, reject short-success partial chunked
  responses, and sweep every chunk cut point across deterministic seeds.
- Fixes closed-handle retirement when a canceled net wait loses a race with
  a concurrent close: the canceled accept/read paths now retire closed idle
  handles exactly like the woken paths.
- Defines the recovery-window vocabulary (durability boundary, durable truth,
  recovery window, destructive budget) in the disk fault model, with the KV
  example as the worked case: crash fault classes apply only to pending
  writes, and damaging durable truth requires an explicitly destructive
  fault. Adds the probabilistic KV recovery search: a window checker that
  asserts synced records recover exactly while unsynced records may be
  absent or exact but never damaged, held across a 32-seed fuzz, plus a
  seed search that finds the planted magic-only recovery bug as
  `DamagedRecordAccepted`.
- Adds the KV compatibility validation, a local storage surrogate that uses
  `std.Io` WAL appends, file sync, tmp-file compaction through rename,
  directory sync, WAL clear/delete, and crash-point fuzzing across aligned and
  misaligned sectors. Its oracle accepts either physical incarnation around
  pending metadata while requiring recovered key/value durable truth to
  converge exactly.
- Expands the xitdb crash-fault profile into a fuzzer with shrinking. Each
  case runs a seed-planned transaction workload, commits a durable setup
  boundary, then crashes the disk at a seed-varied simulated time while the
  final transaction runs mid-commit as a cooperative task, applying exactly
  one crash fault class (lost, torn, or reordered) to pending writes across
  512/4096-byte sectors. Failures shrink greedily to a 1-minimal transaction
  and operation sequence rendered as a readable repro. The shrinker
  demonstrably reduces the characterized XITDB-001 sub-field torn-header
  boundary (7-byte sectors) to at most three transactions.
- Fixes operation-scoped buffer leaks when a task is killed while parked in
  a disk-latency wait: sector scratch and resolved-path buffers held across
  `std.Io` file-operation suspension points now register with the backend
  and killed-task survivors are swept after task retirement, since a killed
  fiber never runs its defers.
- Widens the fiber stack guard from one page to a 256 KiB PROT_NONE region,
  so Debug-mode stack frames larger than a page fault at the overflow
  instead of silently corrupting neighboring mappings. The widened guard
  immediately caught a latent overflow in the dusty hung-shutdown
  validation that the single-page guard had missed. Adds
  `SimulateOptions.task_stack_size` so a simulation can raise the
  scheduler task stack for deep SUT call chains; the dusty validation now
  uses 8 MiB.

## v0.4.0 - 2026-06-30

- Adds named simulation profiles (`baseline`, `swarm`, `replay`, and
  `performance`) that expand into run metadata, simulator options, and explicit
  runtime-control application. The replicated-register swarm now uses the
  shared profile and reports the expanded profile values in traces and failure
  summaries.
- Adds a durable-broadcast bug-search test that finds the planted
  broadcast-before-sync bug under probabilistic crash-loss faults while keeping
  the deterministic single-seed failure for readable traces.
- Adds scheduler-backed `Io.Group` async/concurrent/await/cancel behavior with
  deterministic task ownership, reuse, and process-kill cleanup.
- Adds the simulated directory operations needed by ordinary storage engines:
  absolute and handle-relative paths, create/open/access/stat, iteration,
  directory syncing through `File.sync`, and process-coordinated blocking and
  non-blocking advisory file locks. Directory namespace state now lives in
  `SimDisk`, so processes share it and crash metadata faults apply to it.
- Adds a pinned lazy Ochi validation that starts the unmodified store, ingests
  a line, flushes index/data tables, queries the line, crashes and reopens the
  store, and verifies the same line through recovery.
- Fixes a same-directory `SimDisk.rename` metadata allocation leak.
- Fixes sector read-modify-write handling so short `std.Io` writes retain their
  logical file length across crashes, and atomic rename discards pending writes
  belonging to the replaced destination.
- Fixes cross-process file-lock rekeying on rename so open lock holders release
  the renamed path and source/destination waiters are preserved.
- Adds process-scoped simulation `std.Io` backends with stable per-node
  identity, shared listener/connection registration, and process-local futex
  namespaces.
- Adds logical process lifecycle controls: `killProcess`, registered process
  initializers, and restart semantics that discard volatile state while
  preserving durable disk state.
- Fixes cross-process async closure cleanup so awaits release task closures
  through the owning backend.
- Requires callers to pass an allocator to `Production.init`, removing the
  production default to `std.heap.smp_allocator`.
- Retires completed scheduler task records after completion while preserving
  stable task counts.
- Narrows the public/internal module boundary so backend coordinators, task
  runtimes, process runtimes, and teardown hooks are kept under explicit
  internal roots.
- Adds a release-symbol readiness check that verifies simulation-only symbols
  are absent from release binaries.
- Adds a contributor-facing repository layout guide.

## v0.3.0 - 2026-06-16

Marionette's third release makes deterministic `std.Io` execution the primary
integration tier:

- Adds scheduler-backed `Io.async`, `Io.concurrent`, and `Io.await`, including
  task-side suspension and main-context scheduler driving.
- Routes simulated sleep and disk-operation latency through scheduler
  deadlines, so a long I/O operation cannot skip an earlier timer.
- Adds traced deterministic `Io.random` / `Io.randomSecure` and compares replay
  outcomes symmetrically, including failures.
- Runs the pinned `g41797/mailbox` validation and the bounded-queue capability
  validation entirely through ordinary `std.Io` tasks.
- Adds an external-style fixed-frame KV client/server written only against
  `std.Io.net`, with deterministic happy-path replay and a
  partition/timeout/heal retry scenario.
- Adds `zig build validate-std-io-net-kv` plus runnable correct and planted-bug
  scenarios. The exact oracle catches duplicate mutation application even when
  the final value is unchanged.
- Suspends `std.Io.net` accept and read operations cooperatively and models
  stream latency, send-time loss, delivery-time partitions, healing, retry
  timeouts, and graceful close.
- Models disk crashes as process restarts for the file layer: open handles are
  invalidated and cached lengths are refreshed from durable disk state.
- Fixes Zig 0.16 fiber context-switch constraints and optimizer visibility,
  adds unwind-safe entry stacks, eagerly reclaims completed fiber stacks, and
  adds POSIX guard pages with a portable stack-canary fallback.
- Splits disk, network, and `std.Io` internals into focused modules and narrows
  obsolete top-level API aliases.
- Makes failed simulation construction roll back teardown registrations,
  enforces one simulation per world, and shares rooted logical-path validation
  between simulated and production disks.
- Makes production directory sync fail explicitly with
  `error.DirectorySyncUnsupported` rather than reporting durability without
  performing it.
- Disables x86_64 Windows fiber execution until the Win64 entry trampoline has
  execution coverage; the disabled target remains compile-checked.
- Expands CI to Debug, ReleaseSafe, and ReleaseFast validation, macOS execution,
  a Win64 fiber compile check, and bounded job timeouts.

Known limits remain: fibers are cooperative rather than preemptive; one world
hosts one simulation; current `std.Io.net` is still a narrow TCP-stream subset;
`Io.Group`, cooperative cancellation points, cross-process production
networking, and complete host filename parity remain roadmap work.

## v0.2.0 - 2026-06-02

Marionette's second tagged release adds the cooperative-concurrency tier:

- Adds the `std.Io.fiber`-backed scheduler stack: deterministic task spawning,
  seeded runnable selection, blocking wait sets, futex wakeups, and timed futex
  waits.
- Runs a real Zig cooperative-concurrency library, `g41797/mailbox` pinned at
  `d30ff69f1fa0288e1a8cb96b24ae3b552739f490`, unmodified through Marionette's
  scheduler-backed `std.Io`.
- Verifies same-seed replay for Mailbox timeout, same-deadline timeout
  ordering, and send/wake paths through `zig build validate-mailbox`.
- Keeps the concurrency claim deliberately scoped: cooperative `Mutex` /
  `Condition` code is modeled; arbitrary OS thread scheduling, memory-model
  interleavings, `async` / `await`, cancellation, allocator simulation, and
  production scheduler parity remain roadmap work.
- Keeps the v0.1 storage story intact: `zig build validate-xitdb` still runs
  the pinned xitdb validation target against the deterministic file backend.

## v0.1.0 - 2026-05-29

Marionette's first tagged release demonstrates the core thesis:

- Runs a real Zig storage engine, `xit-vcs/xitdb` pinned at
  `f86134242e4d265cddfb0dbebd4d2d6dd4967274`, unmodified through Marionette's
  deterministic `std.Io` file backend.
- Replays deterministically from a seed and validates xitdb against a modeled
  randomized workload.
- Confirms, on the pinned xitdb commit and the current validation profile, that
  acknowledged file-backed transactions survive lost-write crash injection.
- Checks xitdb old read-only moments after later writes and verifies the same
  modeled workload against both SimDisk and host `std.Io`.
- Surfaces a precise sub-field-granularity torn-write counterexample: xitdb's
  committed-size field lives at bytes 28-35, so it is structurally atomic for
  512- and 4096-byte sectors, but Marionette can demonstrate the recovery
  boundary with a deliberately non-realistic 7-byte sector.

This is still a `0.x` API. There is no stability guarantee before 1.0. The
intended-stable surface today is `World`, `Env`, `Control`, `SimCase`,
`runSimCase` / `expectSim*`, `runCase` / `expect*`, `Disk`, `SimDisk`,
`RealDisk`, `Production`, `Recorder`, and the app-facing `Endpoint(Message)`
shape. Everything else may change as the simulator grows.

Known scope limits for this release:

- `Mutex`, `Condition`, futex waits, and arbitrary OS thread scheduling are not
  modeled.
- Production network transport is partial; cross-process production endpoints
  remain roadmap work.
- Allocator simulation and shrinking are planned, not shipped.
