# Roadmap

This file contains current and future work. Completed work belongs in
`CHANGELOG.md`; confirmed external bugs belong in `FOUND_BUGS.md`; open
simulator defects belong in `SIMULATOR_FINDINGS.md`.

## North Star

Marionette should make failures in Zig systems code reproducible, explainable,
and reducible while keeping application code shaped around `std.Io` and narrow
application-owned capabilities.

## 0.12

Local IPC and processes closer to a real kernel, simulator decisions driven
by a fuzzer, and hosts that disagree about time.

- **Bounded Unix socket buffers and write backpressure.** A Unix stream
  write waits while the peer's receive buffer is full, as on a real host,
  instead of never blocking. Land it before Unix sockets become a
  stabilization candidate.
- **Subprocess `.file` stdio and descriptor inheritance.** `.file` stdio, and
  `inherit_files` and `inherit_dirs`, which spawn now rejects as unmodeled.
- **Stronger subprocess termination semantics.** Closer to what a real
  kernel does when a program ends or is signaled.
- **`std.testing.fuzz` input drives simulator decisions.** Coverage-guided
  fuzzing steers faults, schedules, and application choices through the
  decision tape, and the existing reducer shrinks what it finds. raftz, which
  runs its nightly WAL fuzzing with Marionette only seeded from the fuzzer
  today, is the first consumer.
- **Required-reachability checks.** A test declares states it must reach at
  least once, such as a crash between a write and its sync, and a sweep,
  fuzz run, or campaign that never reaches one fails. Crash sweeps that
  require effects and campaigns that count fault-free cases already do this
  for faults.
- **Independent clocks.** Last in this release, so it can move to 0.13 without
  holding the rest back. Defaults keep every host on one clock, so 0.11
  workloads replay unchanged.
  - A per-host initial clock offset.
  - Per-host clock drift in parts per million.
  - Wall-clock jumps forward and backward.
  - Distinct monotonic, boot, and real clock semantics.
  - Timer firing delays.
  - Seeded, replayable temporal fault injection.

## 0.13

- **UDP and datagram networking.** Datagrams under a declared delivery
  contract, with `Endpoint(Message)` rebuilt on them. It lands with a pinned
  datagram workload as its validation, as Unix sockets landed with Jig.
- **Coverage-guided decision exploration and search efficiency.** Building on
  0.12's fuzzer-driven decisions: steer exploration toward states a test
  reports it is close to, and measure how many cases a known bug takes to
  find.
- **Windows build.** Close the open Windows compile finding in
  `SIMULATOR_FINDINGS.md`, or narrow the supported targets explicitly.

## Later: Fidelity

In this order. Each keeps the deterministic core and the decision tape, so
replay and reduction keep working.

1. **Schedule search.** Scheduling stays cooperative: deterministic
   preemption needs hardware counters, as in rr, or a deterministic
   hypervisor, as in Antithesis, which is too heavy and too tied to one
   platform for a library. Instead, choose better at the existing switch
   points and add more of them.
   - PCT scheduling: random task priorities with a few priority-change
     points, which carries a probability guarantee for bugs that need a few
     specific orderings.
   - Preemption-bounded exploration: every schedule with at most k forced
     switches, for small tests.
   - Opt-in schedule points: application code marks where a switch may
     happen, with an explicit yield point or a wrapper around atomics in
     code it owns, as Loom does in Rust. This reaches races between plain
     memory accesses where the user marks them.
   - 0.12's fuzzer-driven decisions steer scheduling choices too.

   Races between unmarked memory accesses stay a documented boundary;
   ThreadSanitizer and real threads cover them.
2. **`tcp_v2`: behavior an application can see.** Add each piece when a
   pinned workload depends on it. Throughput realism, including congestion
   control, stays a delay distribution, since it changes timing rather than
   outcomes.
   - Send-buffer limits and backpressure: writes that block or return
     partial counts.
   - Close as a process: data in flight after a close, `RST` on close with
     unread data, and lingering.
   - Keepalive and dead-peer detection timing.
   - Connect retries and timeouts, and port reuse: SYN retransmission and
     `TIME_WAIT` producing `AddressInUse`.
   - Nagle's algorithm and delayed ACKs, for the latency stalls they cause.
3. **Real filesystem profiles, after 1.0.** `portable_v2` stays the default
   lower bound. Named profiles, starting with ext4 in `data=ordered` mode,
   swap in a filesystem's durability rules: which writes are atomic, which
   operations commit unsynced data, and which metadata operations are
   ordered. The profile is part of the disk model identity in capsules.
   - First use is triage: whether a crash state that failed under
     `portable_v2` is one the named filesystem could produce.
   - Then teams that ship on one filesystem can test against it.
   - Each profile needs host-differential crash tests against the real
     filesystem, since real semantics vary with mount options and kernel
     versions. APFS needs its `fsync` and `F_FULLFSYNC` distinction modeled.

## Stabilization Candidates

The candidates run alongside 0.12 and 0.13: their remaining gates are
downstream adoption, not new features here.

The public contract is complete as of 0.11: `portable_v2` storage durability,
`tcp_v1` networking, the `mar.Harness` workflow, and per-host storage domains.
The stabilization candidates freeze it.

One item from the 0.11 plan lives outside this repository. The pinned Raft
validation is downstream in raftz, so its independent power-loss scenarios run
there. The replicated-service example covers the same path here.

Work for the stabilization candidates, in order:

- **`mar.testing.Seeds`.** Added as Experimental in 0.11. Mark it a candidate
  once Jig has moved to it, which counts toward the independent-usability
  gate.
- **Native Unix stream sockets.** Added as Experimental in 0.11. Mark them a
  candidate once 0.12's bounded buffers land and Jig drops its TCP shim and
  its round-trip, refusal, and closed-peer checks pass on them; the shim's
  closed-peer write waited out a 60 s `FIN_WAIT_2` that a Unix socket does
  not have.
- **Allocator guidance.** Documented in 0.11 ([Choosing An
  Allocator](https://sb2bg.github.io/marionette/api/#choosing-an-allocator)).
  The measurements behind it belong to the support-and-performance gate
  below, with Jig as a real-world scaling workload.

### Target Architecture

Internally, the simulated `std.Io` should settle into three layers under the
unchanged `std.Io` dispatch:

1. Resource subsystems: filesystem, TCP/IP, local IPC (pipes, then Unix
   sockets), processes, synchronization, and allocation.
2. One resource ownership and lifecycle layer that every subsystem registers
   its resource kinds with.
3. The deterministic core: scheduler, time, decisions, and tracing.

The subsystems exist as `Ops(Backend)` files (`file.zig`, `net.zig`,
`net_tcp.zig`, `pipe.zig`, `child.zig`, `futex.zig`), and the core is
separate. The middle layer landed in 0.11 (`src/io/resources.zig`): each
process keeps one owner-keyed table, and kill, power loss, leak checks, and
deinit run over its kinds. A new resource kind is a column plus one kind
declaring its exit, reap, and leak behavior. Unix sockets, the first
subsystem added on it, needed neither: their listeners and connections are
handles, so kill, power loss, and leak checks covered them unchanged. The
subsystems stay coupled where real systems couple them: they share one handle
space, `Batch` waits across them, and a process owns resources in all of
them.

## Stabilization And 1.0 Acceptance

1.0 commits to the documented deterministic `std.Io` subset and testing
workflow. The release-candidate phase must close these evidence gates first.

- **Stable public contract:** identify supported application/harness APIs and
  explicitly experimental surfaces; publish deprecation and compatibility rules.
  Complete two consecutive stabilization candidates without breaking that API,
  with a downstream upgrade exercised in CI.
- **Trustworthy models:** contract and host-differential tests cover supported
  semantics. Mutation tests demonstrate that claimed bug classes are exposed:
  known-correct workloads pass and deliberately broken ones fail. Unsupported
  capabilities are distinguishable from modeled application errors. No
  unresolved defects may invalidate determinism, ownership, or correctness
  results on supported targets.
- **Durable evidence:** complete corpus failures exact-replay from a fresh
  process with pinned build/SUT/toolchain identity; incompatible or malformed
  artifacts and disk/network model mismatches are rejected. Reduction preserves
  the full failure identity and produces an executable, replay-verified capsule
  within its budget. Cross-build replay is not required; artifact versioning
  and retention rules are explicit.
- **Operational reliability:** campaigns enforce budgets, retain partial failures,
  deduplicate and resume correctly, and leave no leaked workers or owned resources.
  Keep the pinned external validations release-blocking and require a
  consecutive 30-day nightly run with no unexplained simulator failures or hangs.
  Ochi is suspended until upstream supports Zig 0.17; restore it to the
  release-blocking set once it builds again.
- **Independent usability:** at least two independently maintained real projects
  can integrate, diagnose, replay, and preserve regressions using published APIs
  and documentation without editing Marionette internals.
- **Support and performance:** publish the exact OS/architecture/Zig/optimization
  matrix, enforce it in CI, and test clean package installation. Publish measured
  scaling across node, connection, task, and event counts, tracking peak memory,
  trace/tape bytes, throughput, and reduction cost. Include Jig as a real-world
  scaling workload, and use the results to back the allocator guidance.
  Establish regression budgets from those workloads and declare evidence-size limits and overflow behavior.
  Bounded or streamed capture must preserve original failure evidence, including
  nondeterminism mismatches that may not regenerate on demand.

Linearizability checking, semantic coverage, network nemesis and swarm
profiles, targeted packet rules, and new transports require concrete workload
evidence. They, the 0.12 and 0.13 features, and the fidelity work are not
prerequisites for a narrow, dependable 1.0.

## Deferred Harness Work

- Add allocation-site stacks and generic user-resource tracking beyond the
  existing simulated-handle checks.
- Reduce individual occurrences after site-level removal when a workload needs
  finer minimization. Preserve full failure identity and executable replay;
  today's minimality guarantee remains relative to whole site groups.
- Add bounded or streamed trace retention when scaling measurements exceed the
  declared limits. Preserve captured evidence of the original execution rather
  than relying on regeneration after a nondeterminism failure.
- Build a network nemesis, per-seed swarm fault profiles, and targeted packet
  rules on 0.9's fault handles.

## Standing Decisions

### `std.Io` Is The Production Seam

Production-shaped SUT code accepts host `std.Io`; simulation substitutes the
deterministic backend. Marionette does not ship a production runtime or socket
bus. Harness fault powers stay out of application handles.

### Typed Messages Are Experimental

`std.Io.net` tests codecs, framing, partial I/O, stream lifecycle, and transport
glue. `Endpoint(Message)` explores protocol/state-machine behavior above the
wire. It does not promise production transport parity. It stays experimental
under a declared delivery and ownership contract, with a documented migration
path to `std.Io.net`, and will be rebuilt on datagrams in 0.13.

### Breadth Is SUT-Driven

UDP, Unix sockets, richer DNS, new storage profiles, extension hooks, and wider
protocol surfaces require evidence from a pinned SUT or concrete adopter. Unix
stream sockets had one in Jig and landed in 0.11 as Experimental; UDP, planned
for 0.13, lands with a pinned datagram workload.
Graphical debugging, DPOR, and scheduler rewrites wait for mature artifacts or
measurement.

### Model Contracts Must Expose Claimed Bugs

A named contract makes assumptions inspectable; agreement between its tests and
implementation is only part of the evidence. Supported bug classes also need
deliberately broken workloads that the model detects. Corrected semantics get
new identities, while older artifacts retain their pinned-build interpretation.

## Contribution Gate

Changes must pass debug, safe, and fast tests, formatting, tidy,
relevant target checks, and applicable external validations. Model changes need
contract/state-machine coverage and paired correct/broken workloads for the
affected guarantees; ownership-changing fallible paths need targeted failure
coverage. Public or semantic changes update the relevant contract documentation,
model identity, and replay compatibility checks.
