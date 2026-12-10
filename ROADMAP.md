# Roadmap

This file contains current and future work. Completed work belongs in
`CHANGELOG.md`; confirmed external bugs belong in `FOUND_BUGS.md`; open
simulator defects belong in `SIMULATOR_FINDINGS.md`.

## North Star

Marionette should make failures in Zig systems code reproducible, explainable,
and reducible while keeping application code shaped around `std.Io` and narrow
application-owned capabilities.

## Next: Stabilization Candidates

The public contract is complete as of 0.11: `portable_v2` storage durability,
`tcp_v1` networking, the `mar.Harness` workflow, and per-host storage domains.
The stabilization candidates freeze it.

One item from the 0.11 plan lives outside this repository. The pinned Raft
validation is downstream in raftz, so its independent power-loss scenarios run
there. The replicated-service example covers the same path here.

Work for the stabilization candidates, in order:

- **Remove `legacy_v0` and `shared_v0`.** Deprecated since 0.9, and the
  ledger requires deprecated surfaces gone or frozen before the first
  candidate. Port the remaining characterization and regression tests to
  `tcp_v1` first; most references are in `src/io/tests.zig` and
  `src/network/tests.zig`. Capsules recorded before 0.9 then fail to load
  instead of replaying under the legacy model. Removing the pull-based legacy
  streams also drops a special case from `Batch` readiness and process kill.
- **Unify resource ownership.** Internal, with no public API change. Each
  backend keeps about a dozen separate registries (handles, directory
  handles, futures, closures, group states, futex keys, op scratch, connect
  probes, batch waiters, children), and process kill, deinit, and leak checks
  tear each down by hand. Every new resource kind touches all of them, and
  ad hoc keys let ownership leak across boundaries: a file deletion once
  closed handles in another storage domain. Replace them with one owner-keyed
  table whose entries carry their own exit, crash, wake, and leak behavior,
  with owners for a process incarnation and for a storage domain. Teardown
  order is trace-visible, so the change must keep every trace and fixture
  byte-identical, or bump the affected semantic version. This is the
  ownership layer of the target architecture below.
- **`mar.testing.Seeds`.** Added as Experimental in 0.11. Mark it a candidate
  once Jig has moved to it, which counts toward the independent-usability
  gate.
- **Native Unix stream sockets.** Additive and Experimental, with Jig as a
  pinned external validation. A real project now needs them, which meets
  "Breadth Is SUT-Driven". Today these calls are rejected as unmodeled, so no
  existing artifact replays them and adding them costs no compatibility. Not
  a 1.0 blocker. They belong in the local IPC subsystem next to the pipes
  that carry child process stdio.
- **Allocator guidance.** Documented in 0.11 ([Choosing An
  Allocator](docs/api.md#choosing-an-allocator)). The measurements behind it
  belong to the support-and-performance gate below, with Jig as a real-world
  scaling workload.

### Target Architecture

Internally, the simulated `std.Io` should settle into three layers under the
unchanged `std.Io` dispatch:

1. Resource subsystems: filesystem, TCP/IP, local IPC (pipes, then Unix
   sockets), processes, synchronization, and allocation.
2. One resource ownership and lifecycle layer that every subsystem registers
   its resource kinds with.
3. The deterministic core: scheduler, time, decisions, and tracing.

The subsystems already exist as `Ops(Backend)` files (`file.zig`, `net.zig`,
`net_tcp.zig`, `pipe.zig`, `child.zig`, `futex.zig`). The core is already
separate. The missing piece is the middle layer, so this lands through the
ownership work above, one resource kind at a time, never as a rewrite. The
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

PCT, bounded schedule exploration, linearizability checking, semantic coverage,
campaign sharding, network nemesis and swarm profiles, targeted packet rules,
datagrams, new transports, and broader platform support require concrete
workload evidence. They are not prerequisites for a narrow, dependable 1.0.

## Deferred Harness Work

- Add allocation-site stacks and generic user-resource tracking beyond the
  existing simulated-handle checks.
- Add independent host clock skew and drift for lease and timeout workloads;
  0.11 delivered independent storage crash domains.
- Reduce individual occurrences after site-level removal when a workload needs
  finer minimization. Preserve full failure identity and executable replay;
  today's minimality guarantee remains relative to whole site groups.
- Add bounded or streamed trace retention when scaling measurements exceed the
  declared limits. Preserve captured evidence of the original execution rather
  than relying on regeneration after a nondeterminism failure.
- Build a network nemesis, per-seed swarm fault profiles, and targeted packet
  rules on 0.9's fault handles.
- Model TCP keepalive, congestion control, and Nagle's algorithm in a later
  `tcp_v2` once a pinned workload depends on them.
- Add datagrams, and rebuild `Endpoint(Message)` on them under a declared
  delivery contract, once a pinned workload needs UDP.
- Let `std.testing.fuzz` input drive simulator decisions, so coverage-guided
  fuzzing can steer faults and schedules. raftz runs its nightly WAL fuzzing
  this way, with Marionette only seeded from the fuzzer.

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
path to `std.Io.net`, and will be rebuilt on datagrams once a pinned workload
needs UDP.

### Breadth Is SUT-Driven

UDP, Unix sockets, richer DNS, new storage profiles, extension hooks, and wider
protocol surfaces require evidence from a pinned SUT or concrete adopter. Unix
stream sockets now have one in Jig.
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
