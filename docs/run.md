# Running Scenarios

Every scenario runs twice. The first execution records a semantic decision
tape, the second replays it exactly, and the two traces must be byte-identical.
Scenario and check errors are returned as data. Allocation and
trace-infrastructure errors remain Zig errors.

[`mar.Harness`](#one-typed-harness) is the typed entry point. `runSimCase` is
the runner underneath it and takes the same pieces as one config value.

## Define A Case

```zig
const Case = mar.SimCase(Service);

fn init(sim: mar.Sim) !Service {
    return Service.init(sim.env.io(), sim.env.recorder());
}

fn scenario(case: *Case) !void {
    try case.app.request();
    _ = try case.control().network.partition(&.{0}, &.{1}, .{});
    try case.control().tick();
}

fn safe(case: *const Case) !void {
    if (!case.app.safe()) return error.InvariantBroken;
}
```

Run it directly with `runSimCase`:

```zig
const checks = [_]mar.StateCheck(Case){
    .{ .name = "service remains safe", .check = safe },
};

var report = try mar.runSimCase(.{
    .allocator = allocator,
    .seed = seed,
    .name = "partition",
    .simulate = mar.World.SimulateOptions{
        .network = .{ .nodes = 2 },
    },
    .init = init,
    .scenario = scenario,
    .checks = &checks,
});
defer report.deinit();
```

## One Typed Harness

`mar.Harness` builds the configuration once, so every entry point uses the same
initializer, scenario, and checks:

```zig
const H = mar.Harness(.{
    .init = init,
    .scenario = scenario,
    .checks = &checks,
    .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 2 } },
    .name = "partition",
});

var report = try H.run(allocator, .{ .seed = seed });
try H.fuzz(allocator, .{ .seed = base }, .{ .seeds = 256 });
var replayed = try H.replay(allocator, &capsule, identity);
var reduced = try H.reduce(allocator, .{ .seed = seed }, .{});
```

Optional spec fields:

- `capture: fn (*SimCase(App), std.mem.Allocator) !Outcome` extracts an
  outcome from the app state when the scenario returns. `H.runCapture` returns
  the report and the outcome; an outcome with `deinit` owns its allocations.
  Capture runs in every execution, replay included, so its errors and
  recordings are part of the run; other entry points discard the outcome.
- `Input: type` makes the scenario parameterized. Pass `.input` in the run
  options and read it with `H.input()` from `init`, the scenario, checks, or
  `capture`. It is recorded as the `harness.input` run attribute, so replay and
  capsule reduction decode the same input. Supplying that attribute yourself
  fails with `ReservedRunAttribute`.

### Failing From A Task

A task that finds a violation calls `case.control().failRun(err)` (or any
`Control` it holds) and returns. The scheduler stops dispatching, records
`run.task_failure`, and the runner reports `task_failed` with the error name
and a complete tape, so the failure replays and reduces. Tasks that return an
error through a future the scenario awaits fail it with `scenario_error`.

### Reproducing Without Editing Code

In `build.zig`, add Marionette's reproduction options to the test module:

```zig
tests.root_module.addOptions("marionette_repro", @import("marionette").reproOptions(b));
```

Then `H.fuzz(allocator, options, .{ .seeds = n, .rerun = mar.repro.rerunSeed(repro) })`
reruns exactly the seed passed as `zig build test -Dmarionette-seed=<seed>`,
and `mar.repro.identity(repro, sut)` builds a `ReplayIdentity` from the
consumer's Git revision. A small executable around `mar.cli.run(H, ...)` gives
`rerun <seed>`, `replay <capsule.json>`, and `reduce <capsule.json>` commands.
`rerun` uses the harness's own simulation options; a harness with an `Input`
type also takes `--input <json>`, the run's `harness.input` attribute.
`replay` and `reduce` read the input from the capsule. `rerun` exits 1 when
the run fails. `replay` exits 0 when the capsule's recorded result reproduces,
including a recorded failure, and 1 when it does not: a run that now passes,
fails differently, or diverges. Usage and input errors exit 2.

### Cleanup

The runner owns world and application cleanup. If the app type defines
`deinit`, it runs before each world is destroyed and is part of the replay
comparison.

## Property Lifecycle

`StateCheck.name` is the stable property ID used in `check_name` failure reports,
expectations, and replay capsules. Choose a semantic name such as
`service.safety`; changing the name changes failure identity. Empty or duplicate
names return `error.InvalidStateChecks` before initialization or watchdog
isolation, including when replaying a capsule.

Set `phase` to choose a deterministic lifecycle boundary:

```zig
const checks = [_]mar.StateCheck(Case){
    .{ .name = "service.initial", .phase = .after_init, .check = initial },
    .{ .name = "service.safety", .phase = .both, .check = safe },
    .{ .name = "service.complete", .check = complete },
};
```

| Phase              | Runs                                                           |
| ------------------ | -------------------------------------------------------------- |
| `.after_init`      | After successful initialization, before the scenario.          |
| `.after_scenario`  | After a successful scenario. This is the default.              |
| `.both`            | At both lifecycle boundaries above.                            |
| `.checkpoint`      | Only at explicit `case.checkpoint("semantic.id")` calls.       |
| `.always`          | At all three kinds of boundary.                                |

Ordering and failure rules:

- Within a boundary, checks run in declaration order.
- The first failure stops later checks, and stops the scenario if it has not
  started.
- Successfully initialized application state is cleaned up exactly once per
  execution, including after failed checks. Cleanup is part of replay.
- Initialization and scenario errors skip subsequent boundaries.
- A scheduler failure detected during a check takes precedence over the
  check's returned error.

Before invoking a check, the runner records `run.check` with its ID and phase,
which identifies the boundary even if the callback never returns.

Checks should inspect state without advancing the simulation or mutating the
application. Recording diagnostics is supported. Boundaries are harness call
points: they do not drain tasks, imply quiescence, or run after every
scheduler step. See [Reduction and Explanation](reduction-and-explanation.md)
for explicit checkpoints, action groups, reduction, artifacts, and managed
process cleanup.

Capsules retain failure IDs and lifecycle trace events; callbacks and their
phase configuration remain part of the pinned harness build. Supply the same
`checks` to `replaySimCase`.

## Seed Schedules

Use `seed_schedule` to reset the deterministic random stream at exact traced
random-call boundaries without changing simulated time:

```zig
const schedule = [_]mar.SeedCutover{
    .{
        .at = .{ .sim_time_ns = 10, .microstep = 0 },
        .seed = 0xA11CE,
    },
    .{
        .at = .{ .sim_time_ns = 10, .microstep = 3 },
        .seed = 0xB0B,
    },
};

var report = try mar.runSimCase(.{
    .allocator = allocator,
    .seed = 0xC0FFEE,
    .seed_schedule = @as(mar.SeedSchedule, &schedule),
    // simulate, init, and scenario omitted
});
defer report.deinit();
```

Cutovers must be strictly increasing by `(sim_time_ns, microstep)` or the
runner returns `error.InvalidSeedSchedule`. A microstep counts one successfully
traced random API call at that simulated timestamp, including one
`Io.random` call regardless of its buffer length. If execution passes a point
without drawing randomness there, the cutover takes effect before the next
later draw. Schedules are reproduced in traces and failure summaries.

This is a same-build positional control, not a durable replay format. Code that
adds or removes an earlier random call can shift later microsteps.

## Outcomes

`RunReport` is either `passed` or `failed`. The failure kinds are:

| Group                 | Kinds                                                                          |
| --------------------- | ------------------------------------------------------------------------------ |
| Scenario and checks   | `scenario_error`, `check_failed`, `task_failed`, `resource_leak`               |
| Scheduler             | `scheduler_deadlock`, `scheduler_error`, `step_budget_exceeded`                |
| Watchdog              | `non_yielding`, `livelock`, `worker_crashed`                                   |
| Replay                | `replay_diverged`, `determinism_mismatch`, `first_run_failed`, `second_run_failed` |
| Infrastructure        | `recording_failed`, `unsupported_operation`                                    |

### Resource Checks

Set `.check_resources = true` in the runner configuration to check simulated
handles after a successful scenario, named checks, and `App.deinit`, before
world teardown. The default is `false`, which lets scenarios finish with
services running. Leaks produce `resource_leak` with error name `ResourceLeak`.
Scenario and check failures take precedence. The option also works with the
watchdog and the expectation and fuzz helpers.

For an explicit checkpoint, call `try sim.control.checkResources()` after
application cleanup. It checks all processes, records diagnostics, and returns
`error.ResourceLeak` without closing resources. An error propagated from a
scenario or named check keeps its usual `scenario_error` or `check_failed`
classification.

Scope:

- **Covered:** live simulated files, directories, listeners, and client and
  accepted sockets. Pending accepts belong to their listener.
- **Excluded:** closed sockets awaiting internal retirement, and handles
  retired by process kill, disk crash, or the disk model's deletion semantics.
- **Not checked:** host descriptors, tasks and futures, memory, typed
  endpoints, and arbitrary user resources. Allocation-site stacks are not
  captured.

The check reports current modeled ownership, not every historical missing
close.

### Diagnosis

`RunFailure.writeSummary` writes a compact replay line, and
`RunFailure.writeDiagnosis` explains the failure boundary after it:

```text
first difference at event 42:
  first:  event=42 world.random_int_less_than site=disk.latency type=u64 less_than=3 value=1
  second: event=42 world.random_int_less_than site=disk.latency type=u64 less_than=3 value=2
fault effects: 1 observed by the application
  event=15 io.fault_effect node=0 incarnation=0 operation=write cause=WriteError error=InputOutput fault_event=13 decision=0
    caused by event=13 disk.fault op=4 path=data kind=write_error rate=1/1 roll=0 fired=true
trace tail: last 16 of 230 events (41 empty wakes omitted)
  ...
```

The first difference appears only when two executions disagree. `print`
writes both. `mar.writeTraceHistory(writer, trace, focus)` writes every event
naming a `TraceFocus`: `node:<id>` (`node=`, `host=`, `from=`, `to=`, `owner=`),
`op:<id>` (disk operation ids), `path:<path>` (`path=` or `new_path=`), or
`fault:<id>` (network fault handles and `fault_event=` references).

### Unmodeled Operations

Set `SimulateOptions.strict_capabilities = true` to fail a run as
`unsupported_operation` when application code touches an operation the
simulator does not model, even if the application handles the error. A passing
run then cannot depend on an unmodeled fallback. This includes the initializer
and an error it returns. `error_name` names the operation.

Without the option, the operation fails as it would on a host without the
feature and the trace records `io.unmodeled`. That keeps intentional
feature-absence tests possible.

### Ownership

A passed or failed report owns the first execution's decision tape. A replay
divergence also owns the expected and actual decision boundaries.
`takeDecisionTape` transfers tape ownership. All remaining metadata, traces,
and tape storage live until `RunReport.deinit`.

See [Decision Tapes](decision-tapes.md) for entry semantics and direct replay.

## Test Helpers

Use `expectSimPass` for normal cases and `expectSimFailure` for planted bugs.
An optional `failure` field can require any combination of kind, error name,
and check name:

```zig
try mar.expectSimFailure(.{
    // allocator, simulation, initializer, and scenario omitted
    .failure = mar.FailureExpectation{
        .kind = .check_failed,
        .error_name = "InvariantBroken",
        .check_name = "service remains safe",
    },
});
```

Omitted constraints accept any value. A mismatch returns
`error.UnexpectedRunFailure`. Use `runSimCase` directly when a test must inspect
the full failure or trace.

`expectSimFuzz` requires a nonzero `seeds` field. Each derived seed is replayed
twice. It stops at the first failure; use [`runCampaign`](campaigns.md) to keep
going, group failures, and retain evidence. Focused unit tests should use small
counts.

For independent worker processes, set `H.FuzzOptions.shard` (or the `shard`
field on `expectSimFuzz`) to `mar.seed.Shard{ .index = worker, .count = workers }`.
`seeds` remains the total across all workers. Shard `i` visits original indices
`i`, `i + workers`, and so on, using exactly the same seeds as an unsharded run.
Indices are zero-based; a zero worker count or an index outside the worker
count returns `InvalidSeedShard`. Empty shards succeed without running a case.
`FuzzOptions.rerun` still runs the requested exact seed, regardless of shard.

## Bounded Histories

Use `mar.testing.Histories` to try every short sequence from an ordered
list of operations. For a harness with `.Input = []const Op`, start a fresh
run for each case. The scenario reads the sequence with `H.input()`.

```zig
const Op = enum { write, sync, crash };
var cases = try mar.testing.Histories(Op, 3).init(&.{ .write, .sync, .crash }, .{});
while (cases.next()) |case| {
    var report = try H.run(allocator, .{ .input = case.steps });
    defer report.deinit();
    if (report == .failed) return error.HistoryFailed;
}
```

This visits 40 cases, starting with the empty sequence, then one, two and
three operations in list order. Set `.min_steps = 3` for just the 27 triples.
Each list position is a choice, including duplicates. Keep the list alive and
unchanged. The iterator owns the step buffer and reuses it on `next()` and
`at(index)`. The harness records the concrete input in the report, so a
saved capsule still replays after the iterator advances.

Use `.shard = .{ .index = 1, .count = 4 }` for global indices 1, 5, 9 and
so on. `cases.total` is the global count and `cases.count()` is the number
assigned to this worker. `.rerun = index` selects one global case even on a
different worker. `at(index)` looks up a global case without moving the cursor.
Keep the list order and minimum depth fixed when sharing indices. Invalid
bounds, an empty list, a bad shard, an out-of-range rerun or a count above
`u64` fail at initialization. This enumerates operation sequences only.
Scheduling and faults still follow the run configuration.

## Fuzz Input

Seeds explore at random. `std.testing.fuzz` explores with coverage feedback:
`H.runFuzzInput` runs one case whose simulator decisions come from the
fuzzer's input instead of the seeded random stream. Every choice on the
decision tape draws from it: which ready task runs, which waiter wakes, which
faults fire, and the application's random bytes. Each choice site hashes its
id, so the fuzzer can learn which sites lead to new coverage.

```zig
fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    try H.expectFuzzInputPass(std.testing.allocator, .{}, smith);
}

test "fuzz the service" {
    try std.testing.fuzz({}, fuzzOne, .{});
}
```

`zig build test` runs the corpus entries; `zig build test --fuzz` runs the
fuzzer. In corpus mode a smith reads one little-endian `u64` per choice and
uses the smallest alternative when the value is out of range.

The first execution records the values the fuzzer chose, and the second
replays that tape, so the determinism check still holds. The seed does not
reproduce such a run. Keep the failure as a capsule instead: use
`runFuzzInputWithArtifacts`, or encode the report from `runFuzzInput` with
`mar.replay.Capsule.encode`. The capsule replays with `H.replay` and reduces
with `H.reduceCapsule` without the fuzzer. `mar.testing.fuzzDecisions(smith)`
returns the underlying `World.DecisionSource` for a world built by hand
(`World.Options.decision_source`). A fuzz-input run cannot use the watchdog,
whose worker process records out of the fuzzer's reach, and returns
`FuzzInputWithWatchdog`.

## Fault Coverage

A passing run shows fault tolerance only if the faults had an effect. A crash
with no pending writes, or a partition that carried no traffic, passes the
same invariants as a run with no faults. `faultCoverage(trace)` counts the
injected faults in a trace without allocating:

```zig
var report = try mar.runSimCase(config);
defer report.deinit();
const coverage = try mar.faultCoverage(report.passed.trace);
try std.testing.expect(coverage.crash_lost_writes + coverage.crash_torn_writes > 0);
```

`FaultCoverage` counts disk crashes and partitions as injections. It also
counts the effects an application could observe:

- writes a crash lost, tore, or reordered, and lost metadata;
- disk read and write errors, corrupt reads, and writes refused by a full
  disk;
- network drops and additional UDP copies delivered to the same socket.
  Peer filtering and unbound UDP ports are excluded from fault coverage.
- process kills;
- injected allocation failures,
- wall-clock jumps, suspends and drift changes that alter a host clock.

`timer_delays_drawn` counts nonzero delays at arm time. It is an injection
count only, since cancellation or an earlier wake can end the wait.

`fired()` is true when any effect was counted. A disk crash restarts every
process, so its kills are not counted separately: a crash with nothing pending
is a clean restart and does not make `fired()` true.

`summarize` reports the same counts, and `--summary` output ends with a
`trace.faults` line. Campaigns total coverage across cases; see
[Campaigns](campaigns.md#fault-coverage).

## Required States

Fault coverage counts what the simulator injected. A test can also name the
states it must reach, such as a crash between a write and its sync, so a run
of seeds that never gets there fails instead of passing quietly. Mark a state
with `Env.reach` from application code or `Control.reach` from the scenario,
and list the required ones in the harness's `must_reach`:

```zig
fn commit(env: mar.Env) !void {
    try env.disk.write(.{ .path = "log", .offset = 0, .bytes = record });
    env.disk.sync(.{ .path = "log" }) catch |err| {
        env.reach("crash.after_write_before_sync");
        return err;
    };
}

const H = mar.Harness(.{
    .init = App.init,
    .scenario = App.scenario,
    .must_reach = &.{"crash.after_write_before_sync"},
});
```

A reach records a `run.reach name=...` trace event. Names use letters, digits,
and `._-:`, and are checked at compile time. Production environments record
nothing.

| Runner | When it checks |
| --- | --- |
| `H.fuzz` | After every seed passes. `RequiredStateUnreached` names the first state no seed reached. A shard checks only its seeds; `rerun` does not check. |
| `H.sweepCrashPoints` | After every point passes. `CrashSweepOptions.must_reach` replaces the harness's list. |
| `H.campaign` | Counts hits without stopping the campaign. Call `try summary.requireReached()` to enforce on this summary. `Summary.reached` counts the cases that reached each state, and `Summary.unreached()` names the first with none. The counts are kept in the journal; a resumed campaign must require the same states. |

Single runs (`run`, `runFuzzInput`) do not check: one case need not reach
every state. `mar.trace.markReached(trace, names, seen)` reads a trace for
code that checks its own runs.

## Crash-Point Sweeps

Durable code is usually correct or wrong at a specific crash point: after the
data is synced but before the directory entry is, for example. A sweep runs the
scenario once per disk operation, crashing before that operation:

```zig
fn scenario(case: *Case) !void {
    // ...setup...
    try case.armCrashPoint();
    const committed = commit(case.env());
    _ = try case.finishCrashPoint(); // true when the armed crash fired
    committed catch |err| if (err != error.DiskCrashed) return err;
    // ...restart if crashed, recover, and check...
}

try mar.expectCrashPointsPass(config, .{ .profile = .lost_write });
```

A sweep names its crash profile: `clean`, `lost_write`, `torn_write`, or
`mixed`. See [Crash profiles](disk-fault-model.md#crash-profiles).

### Arming And Finishing

- `armCrashPoint` applies the profile's crash-time rates and arms
  `crashAfterOps(k)` for the sweep's current point `k`. It does nothing in an
  ordinary run, so the same scenario works in both.
- `finishCrashPoint` cancels the armed crash if it has not fired, so recovery
  code after it runs normally. It returns `true` when the armed crash fired.
- The runner also cancels the crash when the scenario returns or fails, so
  checks and cleanup never run with a sweep crash armed.
- The firing outcome survives recovery rearming. Manual crashes and
  replacement requests do not count as its firing, and finishing leaves
  unrelated requests alone.
- Sweep arming is tracked separately from ordinary disk faults.
  `DiskControl.crashAfterOps` in setup does not replace `armCrashPoint`, and
  crashes before arming or after finishing do not extend the sweep.

### Running A Sweep

`sweepCrashPoints(config, CrashSweepOptions)` tries points 0, 1, 2, and so on
until a point where the armed crash never fired. It returns the first failing
report instead of stopping at an error.

- Each point is an ordinary recorded and exact-replayed run. Its point and
  profile are the `marionette.crash_point` and `marionette.crash_profile` run
  attributes, so a failing point's capsule replays that point under the same
  semantics.
- With `artifacts` in the config, the first failing point is written there.
  `include_passes` returns `InvalidCrashSweepArtifacts`, because the points
  cannot share one directory.
- A scenario that never arms returns `CrashPointNotArmed`.
- `max_points` (1024 by default) bounds a workload that never finishes.

### Requiring Effects

A passing sweep is evidence only if the crashes acted on something. The result
counts:

| Field        | Meaning                                                                     |
| ------------ | --------------------------------------------------------------------------- |
| `points`     | Points tried.                                                               |
| `injected`   | Points where the armed crash fired.                                         |
| `eligible`   | Injected points with pending state.                                         |
| `effective`  | Points whose crash lost, tore, reordered, or rolled back pending state.     |
| `effects`    | Summed effects across points.                                               |

Only the sweep's tracked requests count. Crashes during setup, during
recovery, or on another storage domain contribute no effects.

`.require = .data`, `.metadata`, or `.data_and_metadata` turns a sweep that
passed without such effects into `error.CrashEffectRequirementUnmet`.

## Step Budget

A task that keeps sleeping, waking a peer, or retrying never deadlocks, so
without a bound it runs forever. Set a deterministic budget on the simulation
to turn that into an ordinary failure:

```zig
.simulate = mar.World.SimulateOptions{ .step_budget = 100_000 },
```

One step is a task dispatch or a scheduler-driven clock advance, so loops that
only sleep, and tasks that only wake each other, both count. When the budget
runs out the scheduler records
`scheduler.step_budget_exceeded budget=<u64> ready=<u64> blocked=<u64>` and the
run fails as `step_budget_exceeded` with error name `StepBudgetExceeded`. No
task runs past the budget, including during application cleanup.

If an awaited future cannot finish after a terminal scheduler failure, the
runner stops the current callback rather than returning an invented value.
This applies to initialization, scenarios, checks, and cleanup, with or without
a watchdog. The interrupted callback's local defers do not run; keep owned
resources in application state with `deinit` or in managed process state for
runner cleanup. A cleanup callback that itself awaits unreachable work is also
stopped and is not retried.

The count depends only on the decisions, so both executions stop at the same
step. Unlike a watchdog `livelock`, the decision tape is complete: the failure
encodes as a replay capsule, replays exactly, and can be reduced.

- Choose a budget well above what passing runs use. A passing run's trace does
  not depend on the budget.
- Code that never yields takes no steps, so it still needs the watchdog below.
- An unset budget (the default) is omitted from serialized options, so earlier
  artifacts keep their bytes.

## Liveness Watchdog

Cooperative tasks normally yield at simulated I/O boundaries. To contain code
that never reaches one, opt into an isolated worker process:

```zig
.watchdog = mar.WatchdogOptions{
    .stall_timeout_ns = 5 * std.time.ns_per_s,
    .run_timeout_ns = 30 * std.time.ns_per_s,
    .trace_capacity = 4 * 1024 * 1024,
    .result_capacity = 16 * 1024 * 1024,
},
```

The stall bound classifies worker code with no observed progress as
`non_yielding`, whether it runs directly in the scenario (`task=main`) or in a
cooperative task. The total-time and partial-trace bounds classify continuing
activity as `livelock`. Completed trace events are copied from shared memory
and a final `watchdog.non_yielding` or `watchdog.livelock` event identifies the
classification.

Host requirements:

- Available on Linux, macOS, FreeBSD, NetBSD, OpenBSD, DragonFly BSD, and
  illumos.
- Deadlines use host monotonic time and never enter simulated time or
  deterministic choices.
- It uses `fork`, so enable it from a single-threaded harness process before
  starting unrelated host threads.
- Without `.watchdog`, execution and allocator behavior are unchanged.

Replay:

- Completed workers publish their full decision tape and use exact replay.
- Terminated workers set `tape_complete = false` and keep same-seed
  trace-prefix replay. Incomplete tapes cannot be encoded as replay capsules.
- An unexpected worker exit is `worker_crashed` and must reproduce its exact
  trace.
- `result_capacity` bounds the encoded completed result, including decisions.
  Overflow returns `WatchdogTraceTooLarge`.

See [Decision Tapes And Replay Capsules](decision-tapes.md) for persistent
replay.

## CLI

Run an included scenario with:

```sh
zig build run-example -- kv-store --seed 12648430 --summary
```

Use `--trace` for the full trace and `--expect-failure` for planted bugs. Run
without a valid scenario to print the current scenario list.
