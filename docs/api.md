# API Reference

```zig
const mar = @import("marionette");
```

Marionette is pre-1.0, so pin the package revision. The roles below separate
application integration, harness controls, and model implementation surfaces.
An exported type is not necessarily an application capability.

## API Roles And Compatibility

| Role | Entry points | Intended use |
| --- | --- | --- |
| Application | Host or simulated `std.Io`, `Recorder`, `Operation`, `TraceField`, `TraceValue`, `Env`, `Production` | Pass narrow capabilities to application code; use `Env` and `Production` at the composition root. `Disk` / `RealDisk` remain available for explicit disk-capability integrations. |
| Harness | `SimCase`, `Sim`, `World.init` / `simulate`, `runSimCase`, `expectSim*`, `StateCheck`, `Control`, process lifecycle helpers, fault/profile options | Construct and drive simulations, inject faults, check properties, and own cleanup. These powers belong in tests. |
| Evidence | `RunReport`, `DecisionTape`, `ReplayCapsule`, `ReplayIdentity`, `reduceSimCase`, `runCampaign`, artifact writers, trace summaries | Retain failures, exact-replay complete executions, run bounded campaigns, and reduce failures within a budget. Call each owned result's `deinit`. |
| Experimental and model | `Endpoint(Message)`, `SimDisk`, `SimClock`, direct model operations and `World` engine fields | Explore protocol models or test simulator contracts. Typed endpoints do not promise production transport parity; prefer `std.Io` for application behavior. |
| Implementation | Source-module `internal` namespaces, supervisor wiring, I/O backend, scheduler and fiber internals | Used by simulator components and white-box tests; not a downstream integration contract. |

The [Stability Ledger](stability.md) classifies each surface as a 1.0
candidate, experimental, or deprecated, and states the deprecation rules.
Breaking export changes are documented with migration guidance.

API compatibility is separate from replay compatibility. A capsule still needs
matching build, SUT/input, Zig, target, optimization, and disk-model identities.
Unchanged trace and capsule formats do not authorize cross-build replay. Keep the
matching harness with retained artifacts; see [Decision Tapes](decision-tapes.md).

## Simulation Runner

`mar.Harness(spec)` is the typed entry point: build it once from `init`,
`scenario`, optional `checks`, `simulate`, `name`, `capture`, and `Input`,
then call `run`, `runWithArtifacts`, `runCapture`, `expectPass`,
`expectFailure`, `fuzz`, `replay`, `reduce`, `reduceCapsule`, `campaign`,
`sweepCrashPoints`, or `expectCrashPointsPass`. See
[One Typed Harness](run.md#one-typed-harness).

`runSimCase` is the underlying runner. It creates a world, constructs the
simulation, initializes application state, runs the scenario and configured properties,
then repeats the execution using the first execution's semantic decision tape
and compares traces.

```zig
const Case = mar.SimCase(App);

fn init(sim: mar.Sim) !App {
    return App.init(sim.env.io(), sim.env.recorder());
}

fn scenario(case: *Case) !void {
    try case.app.work();
    try case.control().tick();
}

fn invariant(case: *const Case) !void {
    if (!case.app.valid()) return error.InvalidState;
}

const checks = [_]mar.StateCheck(Case){
    .{ .name = "application state is valid", .check = invariant },
};

test "scenario" {
    try mar.expectSimPass(.{
        .allocator = std.testing.allocator,
        .seed = 0xC0FFEE,
        .simulate = mar.World.SimulateOptions{},
        .init = init,
        .scenario = scenario,
        .checks = &checks,
    });
}
```

Runner fields:

- **Required:** `allocator`, `simulate` (a `mar.World.SimulateOptions` value),
  `init`, and `scenario`.
- **Optional:** `seed`, `seed_schedule`, `start_ns`, `tick_ns`, `name`,
  `tags`, `attributes`, `checks`, `watchdog`, `check_resources`, and
  `artifacts`.
- Any other field is a compile error that names it, so a misspelled `checks`
  cannot silently skip the checks.

`.check_resources = true` checks simulated handles after application cleanup,
and `sim.control.checkResources()` checks at an explicit point. See
[Outcomes](run.md#outcomes) for scope and failure behavior.

Entry points:

- `runSimCase` returns an owned `RunReport`.
- `expectSimPass` accepts only a passing replay.
- `expectSimFailure` accepts a replayable failure; an optional `failure =
  FailureExpectation{ ... }` constrains its kind, error name, and/or check
  name.
- `expectSimFuzz` repeats a case across a derived seed sequence; add `seeds`.
  Optional `shard: mar.seed.Shard` partitions that total across worker processes
  without changing the seed sequence; typed harnesses use `FuzzOptions.shard`.
- `expectTraceContains` prints the trace tail when an expected event is absent.

### Reports

Call `RunReport.deinit`. `takeDecisionTape` transfers tape ownership.

- A **passed** report contains the first trace, event count, and owned
  decision tape.
- A **failed** report contains its failure kind, error and check names, owned
  decision tape, partial first trace, and a second trace when replay diverged.

`RunFailureKind` covers scenario and check errors, structured scheduler
deadlocks and errors, deterministic `step_budget_exceeded` failures,
watchdog-classified `non_yielding`, `livelock`, and `worker_crashed` failures,
`replay_diverged`, `resource_leak`, and the three trace/outcome
replay-mismatch kinds. The full list is in [Outcomes](run.md#outcomes).

### Watchdog

`WatchdogOptions` enables optional worker-process containment, bounded by
`stall_timeout_ns`, `run_timeout_ns`, `trace_capacity`, and `result_capacity`.

- Available on Linux, macOS, the supported BSD hosts, and illumos.
- Uses host monotonic time outside simulation. Enable it only from a
  single-threaded harness process.

| Error                            | Cause                                                                                   |
| -------------------------------- | --------------------------------------------------------------------------------------- |
| `error.WatchdogUnavailable`      | Unsupported host.                                                                       |
| `error.InvalidWatchdogOptions`   | Invalid or unrepresentable bounds.                                                      |
| `error.WatchdogTraceTooLarge`    | The encoded completed execution, including its tape, did not fit the result channel.    |

See [Liveness Watchdog](run.md#liveness-watchdog).

## Scenario State

`SimCase(App)` contains:

- `sim`: the `World.Simulation` returned by `World.simulate`;
- `app`: state returned by the configured initializer;
- `env()`: the node-zero application environment;
- `control()`: harness-only fault and scheduling controls.

If `App` defines `pub fn deinit`, the runner calls it after every replay.

`StateCheck(State)` contains a unique, nonempty stable property `name`, a
function taking `*const State`, and a `phase: CheckPhase` (`after_init`,
`after_scenario`, `both`, `checkpoint`, or `always`). The default is
`after_scenario`. Check errors become `check_failed` reports. Invalid names
return `InvalidStateChecks`.
See [Property Lifecycle](run.md#property-lifecycle) for ordering and cleanup.

## Application Capabilities

`Env` supplies the remaining Marionette-aware capabilities:

- `io()` returns deterministic `std.Io` in simulation or caller-provided host
  I/O in production;
- `allocator()` returns the configured application allocator;
- `recorder()` returns a narrow `Recorder`;
- `record` writes one structured trace event and never fails at the call
  site;
- `buggify` evaluates a named simulation-only fault hook;
- `reach` marks a state the run reached, for
  [required states](run.md#required-states).

`Recorder.none()` drops events, and `Recorder.fromSink(sink)` hands each
formatted line to a production sink. Simulation environments return a recorder
backed by the world's trace. Recording is infallible at the call site: in
simulation the first failure is latched and the runner reports
`recording_failed` at its next boundary.

Production-shaped libraries should usually accept `std.Io`, `std.Io.Dir`, and
`Recorder`, not all of `Env`.

`Production.init` combines caller-owned host I/O, a root directory, an
allocator, and an optional recorder into an `Env`. Call `deinit` when finished.

## World And Simulation

`World.init(allocator, options)` owns scheduled randomness, virtual time, trace
bytes, and simulator resources. Call `deinit`. `World.Options.seed_schedule`
borrows a strictly ordered `SeedSchedule` for the lifetime of the world.

Traced harness/model randomness uses `World.randomU64`, `World.randomBool`,
`World.randomIntLessThan`, or `World.randomBytes`. Application randomness uses
`std.Random.IoSource` over `Env.io()` so the same schedule covers both layers.

`World.simulate(options)` is one-shot and returns `Sim`:

- `sim.env` is the node-zero application environment;
- `sim.control` is the harness authority;
- `sim.envForNode(node)` returns process-scoped I/O;
- `sim.endpoint(Payload, node)` opens an experimental typed endpoint;
- process registration, kill, restart, and liveness transition helpers live on
  the simulation value.
- `sim.installPrograms(programs)` makes simulated child processes available to
  `std.process.spawn`. `sim.signal(node, target, signal)` signals them, and
  `sim.inheritedOutput(node)` returns their inherited stdout and stderr. See
  [Child Processes](#child-processes).

`World.SimulateOptions` configures allocation faults, disk geometry/latency,
optional network topology and model (`semantics`, `address_model`, `timing`,
and `tcp` buffers), task stacks, start jitter, fiber overflow
diagnostics, and an optional deterministic `step_budget` (see
[Step Budget](run.md#step-budget)).

`World.Options.decisions` selects decision recording (the default) or exact
replay from a borrowed `[]const Decision`. `chooseU64`, `chooseBool`, and
`chooseIntLessThan` require stable semantic site IDs. `decisionTape` borrows
the current entries, `cloneDecisionTape` returns owned storage, and
`finishDecisionReplay` rejects an unconsumed replay suffix. See
[Decision Tapes](decision-tapes.md).

## Child Processes

`std.process.spawn`, `Child.wait`, and `Child.kill` run simulated programs. A
`mar.process.Program` has a `name` and a `main` function. `main` receives a
`Program.Context` with the child's `Io`, process ID, argv, working directory,
environment, and stdio, and returns the exit code. Spawn selects the program
whose name equals `argv[0]` or its basename, and fails with `FileNotFound` when
no program matches. With `exe = .explicit`, the explicit path takes the place
of `argv[0]`. The program runs as a task on the spawning node, so a node
kill also ends its children. `Io.Dir.cwd()` in the program's own task names
its working directory: `cwd = .{ .path = ... }` resolves against the
spawner's, and `.inherit` keeps it. Spawn fails with `FileNotFound` or
`NotDir` when the path names no directory. Absolute paths start at the
node's root. Tasks the program starts with `Io.async`, `Io.concurrent`, or a
group belong to it, as threads belong to a process: they share its working
directory and process group. When the program returns, the tasks it started
are canceled, and the files, sockets, and directories it opened or was passed
close and their locks release. The program keeps its context until its workers
have unwound. `Child.wait` waits for that cleanup. Children it spawned
are processes of their own and run on.

A child shares its node's handle numbers, as a process does after `fork`.
A file the parent passes to it keeps its handle and its open file
description, so the parent and the child share a position. Each process that
holds a handle closes its own reference: the handle stays open until its last
holder closes it or ends. A close by a process that does not hold a shared
handle does nothing, as closing a descriptor a process never had fails with
`EBADF`. Unlike a real process, a program can name any handle on its node;
only the ones it holds stay open for it.

Stdio are simulated pipes or the parent's files:

- `.pipe` connects the child to the parent. A read waits for bytes or for the
  write end to close. A write waits while the 64 KiB pipe is full, and fails
  with `BrokenPipe` once the read end closes. In a `Batch`, such as the one
  `std.process.run` reads both pipes with, each waits for readiness, so its
  timeout holds.
- `.ignore` and `.close` give the child an empty stdin and discard its output.
- `.inherit` gives the child an empty stdin. Its stdout and stderr go to
  `sim.inheritedOutput(node)`.
- `.file` passes the parent's file, pipe end, or connected stream socket.
  The child reads or writes it under the parent's handle, and the parent
  may close its own reference at once. Socket stdio supports streaming reads,
  writes and batch readiness. A pipe end passed from one child to the
  next carries a pipeline. The reader sees end of stream once every holder
  of the write end has closed it.

`inherit_files` and `inherit_dirs` pass more handles. The program finds them
in `Context.inherited_files` and `Context.inherited_dirs`, in the order spawn
received them. Passing a handle that is not open fails with `Unexpected`, as
`dup2` fails with `EBADF`.

A child spawned with `pgid = 0` leads a new process group. Otherwise it joins
the given group, or the group of the program that spawned it. As with
`setpgid`, joining a group that no unreaped child belongs to fails with
`PermissionDenied`; group `1` holds every task that is not a simulated child.
`sim.signal(node, .{ .process = pid }, signal)` or `.{ .group = pgid }` ends
the selected children. Everything a child holds closes with the signal, as
when a kernel kills a process: its stdio, files, sockets, and directories,
and its locks release. Marionette then cancels its tasks, which run on until
their next `Io` call fails with `error.Canceled`. `Child.wait` then reports
`.signal`. A program must return once an `Io` call
fails with `error.Canceled`. `Program.ends_on_term = false` makes a program
ignore `.term`. `Child.kill` sends `.term` and waits, as it does on a real
system.

`Child.wait` closes the parent's stdio and sets `id` and the stdio fields to
null, as on a real system. A node kill closes the child's pipes: a caller
outside the node, such as the harness, that waits on one fails with
`NotOpenForReading` or `NotOpenForWriting`. After a node kill, `Child.wait`
reports `.unknown`, and spawn on that node fails with `OperationUnsupported`
until the node restarts.

`sim.installPrograms` keeps the slice, so the programs must outlive the
simulation. `sim.inheritedOutput` grows without limit, and further child
output invalidates the slice that it returns. Do not let a program write
without end to inherited output.

Spawn fails with `OperationUnsupported` for `exe = .file` and
`start_suspended`, and records `io.unmodeled`, so a run with
`strict_capabilities` fails. It ignores `uid`, `gid`,
`expand_arg0`, `create_no_window`, `progress_node`, and
`request_resource_usage_statistics`.

Child processes are unavailable on Windows and WASI hosts, where
`mar.process.supported` is false and spawn fails with `OperationUnsupported`.

## Control

`Control` contains:

- `allocation`: fault configuration and address-free statistics;
- `disk`: crash/restart and disk-fault controls;
- `network`: loss, latency, clogs, link and node state, and fault handles
  (`partition`, `isolate`, `cut`, `degrade`, `healFault`), the simulated DNS
  (`addHostName`), and `recordNetstat`; see [Network Model](network.md);
- `process`: the one process-control surface (`kill`, `restart`,
  `setDynamics`);
- `tasks`: cooperative scheduler inspection;
- `tick`, `runFor`, and `runTasksUntilIdle` for virtual-time execution;
- `failRun` to fail the run from a task or the scenario;
- `jumpClock`, `suspendClock`, `setClockDrift`, and `hostClock` for
  [host clocks](clocks.md);
- `reach` to mark a [required state](run.md#required-states);
- `chooseBool`, `chooseIntLessThan`, `chooseU64`, and `randomBytes` for traced
  harness decisions, `now`, an infallible `record`, `traceBytes`, and
  `harnessAllocator` for harness-owned state.

`Control.world` is the engine behind these controls; harnesses should not
need it. Do not store harness authority in production application state.

## Namespaces

Root exports are grouped as `mar.disk`, `mar.net`, `mar.replay`,
`mar.decision`, `mar.trace`, `mar.campaign`, `mar.crash`, `mar.process`,
`mar.alloc`, `mar.seed`, and `mar.testing`, plus `mar.Harness`, `mar.cli`, and `mar.repro`.
The flat names remain as aliases until the first stabilization candidate.

## Profiles And Metadata

`SimProfile` expands named workload profiles into simulate options, tags, and
typed replay attributes. `apply(control)` sets its runtime faults, with its
disk faults on every storage domain. `runAttribute(key, value)` accepts
strings, integers, booleans, and floats.

## Traces And Summaries

`World.record` and `Env.record` append line-oriented events. Their literal
format text is validated at compile time and `{s}` string arguments are
escaped, so ordinary text cannot invalidate the trace grammar. See
[Trace Format](trace-format.md).

`TraceFocus`, `writeTraceHistory`, `writeTraceTail`, and
`firstTraceDifference` derive focused histories, bounded tails, and the first
differing event from trace bytes; `RunFailure.writeDiagnosis` combines them.
`TimeError` names the descriptive `DurationNotTickAligned` and
`ClockOverflow` errors of harness time inputs.

`summarize(allocator, trace)` builds an owned `Summary` with event, subsystem,
run metadata, network, and fault counts. Call `Summary.deinit`.
`faultCoverage(trace)` returns a `FaultCoverage` without allocating; see
[Fault Coverage](run.md#fault-coverage).

## Seed Loops

`mar.testing.Seeds` runs a plain `test` block over many seeds when a test
drives `std.Io` itself instead of going through `mar.Harness`:

```zig
var cases = mar.testing.Seeds.init(.{
    .allocator = std.testing.allocator,
    .first_seed = 0,
    .count = 32,
    .world = .{ .tick_ns = std.time.ns_per_ms },
    .simulate = .{ .network = .{ .nodes = 3 } },
});
defer cases.deinit();

while (try cases.next()) |sim| {
    const io = try sim.io(0);
    // Test application behavior.
}
```

Case `k` uses seed `first_seed + k` and gets a fresh `World` and simulation,
which `next` frees before building the following case. Each case exposes
`seed`, `world`, `sim`, `io(node)`, and `control()`, and is valid until the
next call to `next` or `deinit`. When the loop body fails, `deinit` prints
the seed it stopped at; `.rerun = seed` runs only that seed, and `.shard`
splits the cases across workers as `FuzzOptions.shard` does. Seed loops give
no capsule, replay, or reduction; move a test to `mar.Harness` when it needs
them.

## Choosing An Allocator

The allocator passed to `World.init`, `Seeds`, or a harness owns everything
one run builds: the trace, the decision tape, disk contents, handle tables,
and whatever application code allocates through `Env.allocator()`. All of it
is freed when the world deinitializes.

- `std.testing.allocator` is the default for tests. It reports leaks from
  Marionette and from application code that uses `Env.allocator()`, which is
  worth the slower allocations in ordinary test runs.
- `std.heap.smp_allocator` suits long seed sweeps and campaigns, where many
  short runs allocate and free the same shapes and leak checks already ran in
  the ordinary suite.
- An arena per run trades memory for speed: it frees nothing until the run
  ends, so peak memory follows every byte the run ever allocated, including
  each outgrown trace buffer and every short-lived message, rather than what
  is live at once. It suits short cases only.
- Allocation faults (`SimulateOptions.allocation`) apply only to
  `Env.allocator()`, the application's allocator. The trace, tape, and
  `control.harnessAllocator()` are never faulted, so an injected OOM cannot
  damage the evidence of the run it fails.

## Seeds And Schedules

`parseSeed` accepts a decimal `u64` or a 40-character Git hash. Hashes map to
the first eight raw digest bytes in big-endian order.

`DecisionPoint` identifies a traced random-call boundary by simulated time and
microstep. `SeedCutover` assigns a new seed at one point, `SeedSchedule` is a
borrowed ordered slice of cutovers, and `validateSeedSchedule` checks strict
lexicographic ordering. Invalid schedules return `error.InvalidSeedSchedule`.

Schedules are positional and guaranteed only by the same-build determinism
contract; they do not replace a semantic decision tape for durable replay.

## Persistent Replay

`ReplayIdentity` identifies the pinned build, workload/SUT, toolchain, target,
optimization mode, and disk model. The capsule's simulation options carry the
network semantics and model version. Decode rejects a capsule from another
model version with `error.IncompatibleNetworkModel`, and one written before
0.9, whose `legacy_v0` model was removed, with
`error.UnsupportedReplayVersion`.

- `ReplayCapsule.encode` returns caller-owned JSON bytes from a complete
  reproducible report. The report retains the simulation options actually
  used.
- `ReplayCapsule.decode` owns the parsed artifact. Call `deinit` after use.
- `replaySimCase(config, &capsule, identity)` verifies compatibility and
  reexecutes the recorded choices, checking the trace and failure identity.
  Its config supplies the allocator, initializer, scenario, and original
  checks. The capsule supplies runtime options.

See [Decision Tapes And Replay Capsules](decision-tapes.md).

## Reduction and Explanation

- `reduceSimCase(config, ReductionOptions)` returns an owned
  `ReductionResult`.
- `reduceCapsule(config, &capsule, identity, ReductionOptions)` replays a
  retained capsule exactly, then reduces it under the capsule's own options,
  so a fresh process needs only the pinned harness and the artifact.
- `FailureFingerprint` compares full stable failure identities.
- `ArtifactOptions` and `writeRunArtifacts` persist reports through
  caller-supplied host I/O.
- `Recorder.event` returns `?EventId`, and `Recorder.beginOperation` returns
  an `Operation` span.
- `sim.manageProcess(App, node, initialize)` returns world-owned
  `*ManagedProcess(App)` state with automatic restart/reopen and runner
  cleanup.

See the [complete contracts and examples](reduction-and-explanation.md).

## Crash-Point Sweeps

- `sweepCrashPoints(config, CrashSweepOptions)` runs a `runSimCase` config
  once per disk crash point under a required `CrashProfile`. It returns an
  owned `CrashSweepResult` with the number of points, how many crashes were
  injected, eligible, and effective, and the first failing report.
- `expectCrashPointsPass` fails the test instead of returning the report.
- `CrashEffectRequirement` makes a sweep require data or namespace effects.
- `crashEffects(trace)` returns `CrashEffects` for any trace.
- Scenarios mark the work under test with `SimCase.armCrashPoint` and
  `SimCase.finishCrashPoint`.

See [Crash-Point Sweeps](run.md#crash-point-sweeps).

## Campaigns

- `runCampaign(config, CampaignOptions)` runs a bounded range of `runSimCase`
  seeds. It returns an owned `CampaignSummary` with counts, a
  `CampaignStopReason`, one `CampaignFailure` per distinct failure identity,
  and `CampaignCaseError` entries (with a `CampaignCasePhase`) for runner
  errors.
- `CampaignArtifacts` selects a new or resumed evidence directory.
- `CampaignOptions.reduction` reduces each new reproducible failure. Its
  `CampaignReduction` records the cost and outcome.
- `CampaignSummary.metrics()` returns `CampaignMetrics`.
- `loadCampaignSummary(allocator, io, dir)` reads a campaign journal without
  running anything.

See [Campaigns](campaigns.md).

## Build Tidy

The build API exports `addTidyStep` and `addTidyExecutable`. The AST-based scan
rejects configured ambient host authorities while ignoring comments and string
literals. Prefer narrow pattern allowlists to whole-file exemptions.
