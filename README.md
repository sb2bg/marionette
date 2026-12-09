<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/transparent_logo_dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/transparent_logo.svg">
  <img src="assets/transparent_logo.svg" alt="Marionette" width="126px" align="left">
</picture>

### Marionette

Deterministic I/O and simulation testing for Zig.

[![Docs](https://img.shields.io/badge/docs-0a7ea4?style=for-the-badge&logo=readthedocs&logoColor=white)](https://sb2bg.github.io/marionette/)
[![CI](https://img.shields.io/github/actions/workflow/status/sb2bg/marionette/ci.yml?branch=main&style=for-the-badge&logo=github&logoColor=white&label=ci)](https://github.com/sb2bg/marionette/actions/workflows/ci.yml)
[![Zig](https://img.shields.io/badge/zig-0.17-%23F7A41D?style=for-the-badge&logo=zig&logoColor=white)](https://ziglang.org/download)
[![Status](https://img.shields.io/badge/status-alpha-ff7a00?style=for-the-badge)](#status)
[![License](https://img.shields.io/badge/license-MIT-3fb950?style=for-the-badge)](#license)

<hr>

Marionette makes failures involving time, disk, networking, and cooperative
concurrency reproducible. Write production-shaped code against `std.Io`, run
it under deterministic simulation, inject faults from your test, and replay a
failure from its recorded decisions, configuration, and trace.

The long-term target is a deterministic `std.Io` for Zig. Today, Marionette
provides the simulator, fault models, structured traces, replay checks, and the
current file, network, and scheduler-backed I/O subsets needed to test real
systems code.

## Why deterministic simulation?

A torn write during recovery, a response arriving just after a timeout, or a
late completion racing a new lease may appear once in millions of ordinary
test runs. In Marionette, simulated choices come from a seed and every run
produces a structured trace. When a check fails, the same seed recreates the
same execution for a fixed build and workload.

Marionette is a library, not a production runtime or a framework that owns your
application. Your composition root supplies explicit I/O authorities, but ordinary
unit tests still belong in `std.testing`.

## What a failure looks like

In this shortened failure trace, a crash tears an unsynced WAL record. Buggy
recovery accepts the damaged record, and a named invariant check turns the
execution into a replayable failure:

```text
disk.crash_write op=4 path=kv.wal offset=16 len=16 result=torn
kv.recover.record offset=16 key=2 value=0 mode=buggy_accept_magic_only
kv.invariant_violation reason=unsynced_record_recovered

marionette failure: kind=check_failed seed=12648430
  error=UnsyncedRecordRecovered
  check="synced records recover and unsynced records are rejected"
```

The trace preserves the path to the failure and the seed reproduces it. The full
scenario lives in [`examples/kv_store.zig`](examples/kv_store.zig).

## How it fits

Marionette separates the code under test from the test's fault controls:

| Surface   | Used by                      | Role                                                                       |
| --------- | ---------------------------- | -------------------------------------------------------------------------- |
| `std.Io`  | Application code             | File, network, time, and cooperative task operations                       |
| `Env`     | Composition and harness code | Supplies `io()`, recording, allocation, and remaining capabilities         |
| `Control` | Simulation tests only        | Injects crashes, corruption, loss, latency, partitions, and process events |

Production code receives host `std.Io`, simulation receives Marionette's
deterministic implementation. The application path stays the same while the
test gains explicit control over failures.

An abridged disk-recovery test has three pieces: initialize application state,
drive a scenario through the application and `Control`, then check the final
state.

```zig
const Case = mar.SimCase(KVStore);

fn scenario(case: *Case) !void {
    try case.app.put(1, 41, .sync);
    try case.control().disk.setFaults(.{
        .crash_lost_write_rate = .always(),
    });
    try case.app.put(2, 99, .no_sync);
    try case.control().disk.crash();
    try case.control().disk.restart();
    try case.control().process.restart(0);
    try case.app.reopen();
    try case.app.recover(.strict);
}

const checks = [_]mar.StateCheck(Case){
    .{ .name = "only durable records recover", .check = recoveredStateIsSafe },
};

const Harness = mar.Harness(.{
    .init = init,
    .scenario = scenario,
    .checks = &checks,
    .simulate = mar.World.SimulateOptions{ .disk = .{ .sector_size = 16 } },
});

test "WAL recovery is deterministic" {
    try Harness.expectPass(std.testing.allocator, .{ .seed = 0xC0FFEE });
    try Harness.fuzz(std.testing.allocator, .{}, .{ .seeds = 256 });
}
```

The complete, runnable version is
[`examples/kv_store.zig`](examples/kv_store.zig). Every run records semantic
choices on the first execution, exact-replays them on the second, and compares
traces; `fuzz` repeats that across derived seeds, and the same harness replays
and reduces retained capsules. A task that finds a violation calls
`control.failRun(err)` instead of panicking, so the failure stays replayable.
Advanced harnesses can supply a strictly ordered `seed_schedule` to reset
the random stream at a simulated-time/random-call microstep. Schedules are
same-build exploration controls; recorded decisions are the replay authority.
Versioned [replay capsules](docs/decision-tapes.md) persist those decisions,
including application random bytes, for a pinned build and workload.

## Install

Marionette v0.10.0 uses Zig 0.17.1 and supports 0.17.0 as its minimum:

```sh
zig fetch --save https://github.com/sb2bg/marionette/archive/refs/tags/v0.10.0.tar.gz
```

For Zig 0.16.x, use v0.7.2 instead.

Add the module to your test build:

```zig
const marionette = b.dependency("marionette", .{
    .target = target,
    .optimize = optimize,
});
tests_module.addImport("marionette", marionette.module("marionette"));
```

Then import it in Zig:

```zig
const mar = @import("marionette");
```

## What it can simulate

- Seeded randomness, virtual time, typed decision tapes, exact choice replay,
  and byte-identical structured traces.
- A directory-aware `std.Io.File` / `Dir` subset with lost, torn, reordered,
  corrupt, and failed disk operations.
- `std.Io.net` streams over TCP-lite: hosts own their addresses, a push-based
  fabric carries handshakes, ACKs, windows, retransmissions, `FIN`, and `RST`,
  and partitions, isolated nodes, cut and degraded links, holds, and rejects are
  fault handles that produce silence rather than invented errors. Every
  packet's fate is in the trace, and failures end with a `netstat` table.
- Cooperative `std.Io` tasks, groups, cancellation, and futex waits used by
  `Mutex` / `Condition` code.
- Structured deadlock and scheduler failures with compact wait-state traces,
  deterministic step budgets that make yielding livelocks replayable, and an
  opt-in worker watchdog for code that never yields.
- One typed `mar.Harness` per scenario: run, fuzz, replay, reduce, campaigns,
  and crash-point sweeps with the same checks, outcome capture, typed inputs,
  and reruns from a build option (`-Dmarionette-seed`) without editing code.
- Unattended campaigns that deduplicate failures, retain replay capsules,
  reduce each new failure, report throughput, and resume after a kill. Retained
  failures replay and reduce from a fresh process.
- Deterministic allocation faults and an explicit transition from fault
  exploration to liveness checking.
- Experimental typed endpoints for testing protocol and state-machine behavior
  above the wire.

## Evidence on real code

Marionette's boundaries are exercised against pinned, unmodified Zig projects,
not only simulator-native examples:

| Boundary                           | Validation target     |
| ---------------------------------- | --------------------- |
| Storage and crash recovery         | `xit-vcs/xitdb` (Ochi awaits upstream Zig 0.17 support) |
| Cooperative concurrency            | `g41797/mailbox`      |
| HTTP over `std.Io.net`             | `lalinsky/dusty`      |
| Queue protocol and process restart | `g41797/beanstalkz`   |
| PostgreSQL client protocol and error recovery | `karlseguin/pg.zig` |
| Redis retries, pipelining, and pool recovery | `lalinsky/redis.zig` |

These validations have shown robust behavior and uncovered confirmed bugs in real third-party code. The [findings ledger](FOUND_BUGS.md) distinguishes confirmed system-under-test bugs from simulator boundaries and harness/model mistakes.

`zig build validate-pg` and `zig build validate-redis`
exercise unmodified clients against scripted protocol peers, including fragmented
and truncated replies. These cover selected client behavior rather than complete
database servers or TLS. The Redis lost-reply case characterizes automatic
reexecution of `INCR`; it does not assert an exactly-once guarantee.

`zig build validate-campaigns` runs the full campaign workflow on xitdb and
redis.zig: a campaign kills itself partway, a fresh process resumes it, and
another replays and reduces every retained failure from its capsule alone. A
5,000-case run of that workflow caught a false positive in Marionette's own
xitdb oracle (XITDB-003), which is now fixed.

## Status

Marionette is alpha software. It is a `0.x` release with no API stability guarantee before 1.0.

The simulator covers deliberate subsets of `std.Io`, it is not syscall
interception and cannot make arbitrary nondeterministic code deterministic. It
does not model preemptive OS-thread scheduling, the CPU memory model, or real
DNS. Scheduler-backed fibers are tested on Linux and macOS, and the x86_64 Windows
fiber path is currently disabled. Typed `Endpoint(Message)` networking remains
experimental.

For exact contracts and unsupported behavior, see the
[`std.Io.net` conformance matrix](docs/std-io-net-conformance.md),
[disk fault model](docs/disk-fault-model.md), and [architecture](docs/architecture.md).

## Documentation

- **Start -** [examples](docs/examples.md) and the [simulation runner](docs/run.md)
- **Understand the design -** [architecture](docs/architecture.md) and [determinism contract](docs/determinism.md)
- **Use the library -** [API reference](docs/api.md), [campaigns](docs/campaigns.md), [determinism contract](docs/determinism.md), and [trace format](docs/trace-format.md)
- **Follow the project -** [roadmap](ROADMAP.md), [findings](FOUND_BUGS.md), and the [technical blog](docs/blog/index.md)
- **Contribute -** [local verification](docs/development.md)

The complete documentation is published at [sb2bg.github.io/marionette](https://sb2bg.github.io/marionette/).

## Acknowledgments

Marionette builds on the deterministic simulation testing tradition of [FoundationDB](https://apple.github.io/foundationdb/testing.html), [TigerBeetle](https://tigerbeetle.com/blog/2023-03-28-random-fuzzy-thoughts), and Antithesis.

## License

MIT
