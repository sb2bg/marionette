# Architecture

Marionette substitutes deterministic authorities at the boundaries where
application code already performs I/O or waits. The application sees `std.Io`
and narrow sibling capabilities. The harness sees explicit simulator control.

## Execution Shape

```text
runSimCase
  -> World
     -> Env / std.Io                 application authority
     -> Control                      harness authority
     -> disk, network, scheduler     deterministic models
     -> decision tape                executable choices
     -> trace                        explanatory evidence
```

`runSimCase` constructs this graph twice. Each execution:

1. initializes app state from `Sim`;
2. evaluates the configured lifecycle properties;
3. runs the scenario and its explicit checkpoints;
4. deinitializes app and managed process state before capture.

The first execution records semantic choices. The second replays them exactly
and the traces are compared. Failures are returned as owned data in
`RunReport`.

## Authorities

| Authority | Holder           | Contents                                                  |
| --------- | ---------------- | --------------------------------------------------------- |
| `Env`     | Application code | I/O, allocation, disk, recording, and BUGGIFY             |
| `Control` | Harness code     | Time movement and fault injection                         |

The split keeps production code from acquiring crash, partition, or scheduler
powers. Pass application code the smallest capabilities it needs: code that
only uses files and trace events should accept `std.Io`, `std.Io.Dir`, and
`Recorder`, not `Env`.

## Deterministic `std.Io`

The simulated backend implements the subsets the current validations need:

- clocks, sleeps, randomness, async and concurrent tasks, groups,
  cancellation, futures, futexes, mutexes, and conditions;
- file and directory operations over the disk model;
- TCP streams, Unix streams, pipes and opt-in UDP datagrams.

`src/io/backend.zig` wires the `std.Io` dispatch table to the process
runtime. `descriptors.zig` owns handle lifetimes and sharing between
programs. `batch.zig` checks readiness and parks one waiter across pending
operations. `futures.zig` handles task and group cancellation and collection.
The backend registers these resources in one ordered process table.

Unsupported operations fail closed. Marionette does not intercept host
syscalls and cannot make ambient nondeterminism reproducible.

## Scheduling And Time

Tasks run cooperatively on guarded fibers and switch only at modeled I/O,
wait, or explicit scheduler boundaries. When no task can run, the scheduler
delivers due packets and checks for newly runnable work. It then considers
the main caller's deadline, blocked tasks' deadlines and the next observable
network event together. An unread packet already in a socket queue cannot
keep the scheduler running. Simulated application code never consults host
wall time.

The scheduler is deterministic for a seed. It does not model OS preemption or
the CPU memory model, so thread, sanitizer, integration, and platform testing
remain necessary.

## Fault Models

Disk, network, allocation, and process models share the world's random stream
and trace.

- Disabled probabilistic faults consume no draws.
- `sim.control.runFor` stops at scheduled fault boundaries, so automatic
  changes happen at their exact virtual times. Raw `World.runFor` and
  `World.tick` move the clock directly.
- Disk recovery follows the named `portable_v2` contract, which keeps data and
  namespace durability separate.
- Network streams share bounded queues and byte-pool capacity. Typed endpoints
  and streams run on the same network runtime.
- Allocation traces use counters and sizes, never addresses.

### Shared Filesystem Metadata

Each storage domain owns one metadata store (`src/io/file_store.zig`) and
one set of locks and path leases (`src/io/file_locks.zig`). All hosts in
the domain share them.

- Descriptor access mode, cursor, lock ownership, and process lifetime are
  local to the descriptor.
- The shared lock table is keyed by stable file identity, so rename needs no
  rekeying.
- The simulated disk is the authority for identity, visible length, and
  modification time, including pending writes.
- A non-suspending identity lookup refreshes metadata and resolves paths after
  direct disk mutations. Custom disks may omit this lookup and keep the cached
  adapter contract.
- After a crash, stale metadata is rediscovered on first touch. Length,
  timestamps, and permissions are refreshed from the disk's record of the
  surviving inode.

## Process Lifecycles

Network and I/O handles are process-scoped.

- **Kill** cancels the process's tasks, closes its resources, and invokes its
  registered lifecycle callback.
- **Restart** reruns the initializer against surviving durable state.
- Harness-owned application memory must be reset explicitly in the lifecycle
  callback.
- A node with no registered lifecycle restarts with only its I/O revived.

Each process keeps one table of what it owns (`src/io/resources.zig`): handles,
directory handles, futures, closures, groups, futex keys, operation scratch,
batch waits, and children. Every entry records its process incarnation and,
for what only one task can release, that task. Each kind declares its exit,
reap, leak, and release behavior in one place, and a column without a kind
does not compile. Kill and power loss stop a process in the same phases:
each kind exits in a fixed, trace-visible order; the scheduler destroys the
process's tasks; what only those tasks could release is reaped; and safe
builds check that the stopped incarnation holds nothing a process owns.
Futures outlive it until collected. Leak checks and deinit run over the same
kinds in the same order.

`process.zig` owns supervision, automatic transition schedules, and managed
volatile state. `World` constructs it and exposes it through the `Sim`
lifecycle entry points. Managed state reserves a world teardown slot before
initialization. On success, its destructor runs before dependencies registered
by the initializer. Tasks stop before app state is freed, and runner cleanup
finishes managed processes before trace capture and resource checks.

## Runner Internals

Normal runs, replay, and reduction share callback and property preparation in
`run.zig`. Normal runs and reduction also share owned configuration
preparation. Replay takes its runtime configuration only from the
identity-checked capsule.

Runner callbacks execute on a reusable fiber. They are not scheduler tasks and
consume no steps or decisions. A terminal untyped await can return control
directly to the runner, which keeps the scheduler failure and enters cleanup
through a fresh callback frame instead of inventing a result value.

The runner normalizes and owns runtime configuration once across both
executions:

- `execution.zig`: each execution returns one owned trace, decision tape,
  completion flag, and pass or failure outcome. The comparator creates the
  public report and owns shared metadata once.
- `watchdog.zig`: worker isolation and bounded transport. Worker termination
  marks the tape incomplete.
- `execution_codec.zig`: the versioned payload shared with persistent
  capsules.

## Decisions And Tracing

A decision entry identifies a semantic site, logical time, microstep,
preceding trace event, typed alternatives, and selected value. Every trace
event has a global index. Dynamic text is percent-escaped, and simulator
traces contain no addresses, wall-clock values, unordered iteration, or
unstable error formatting.

The tape controls replay. The trace explains and verifies the result.

`Recorder` carries explicit causal event references and operation span tokens.

## Reduction And Artifacts

`reduceSimCase` reuses the same lifecycle runner. Candidate exploration
matches semantic site occurrences and records a new tape. A candidate is
accepted only after exact replay with full failure-identity equality, so a
minimized capsule runs through `replaySimCase` against the unchanged pinned
harness.

`runSimCase` writes requested artifacts only after deterministic execution,
using caller-supplied host I/O. See
[Reduction and Explanation](reduction-and-explanation.md) for the contracts.

## Production Boundary

Production-shaped libraries receive host `std.Io`, a root directory, and an
optional recorder. `Production` composes those host capabilities. Marionette
is not a production runtime and ships no socket transport.

Typed `Endpoint(Message)` is an experimental protocol-modeling surface without
wire parity. Socket-facing code should use `std.Io.net`.
