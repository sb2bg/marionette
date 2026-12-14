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
systems code. It has already found
[confirmed bugs in unmodified third-party projects](#evidence-on-real-code).

## Why deterministic simulation?

A torn write during recovery, a response arriving just after a timeout, or a
late completion racing a new lease may appear once in millions of ordinary
test runs. In Marionette, simulated choices come from a seed and every run
produces a structured trace. When a check fails, the same seed recreates the
same execution for a fixed build and workload.

## What a failure looks like

In this shortened failure trace, a crash tears an unsynced WAL record. Buggy
recovery accepts the damaged record, and a named invariant check turns the
execution into a replayable failure:

```text
disk.crash_write op=6 path=kv.wal offset=16 len=16 result=torn landed_len=8
kv.recover.record offset=16 key=2 value=0 mode=buggy_accept_magic_only
kv.invariant_violation reason=unsynced_record_recovered

marionette failure: kind=check_failed seed=12648430 name=kv-store-bug
  error=UnsyncedRecordRecovered
  check="synced records recover and unsynced records are rejected"
```

The trace preserves the path to the failure and the seed reproduces it. With
Zig 0.17 installed, you can produce this trace yourself from a clone:

```sh
git clone https://github.com/sb2bg/marionette && cd marionette
zig build run-example -- kv-store-bug --seed 12648430 --expect-failure --trace
```

The full scenario lives in [`examples/kv_store.zig`](examples/kv_store.zig),
and [the examples guide](docs/examples.md) lists the others.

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

A disk-recovery test has three pieces: initialize application state from the
simulated `Env`, drive a scenario through the application and `Control`, then
check the final state. This excerpt omits `KVStore` itself:

```zig
const Case = mar.SimCase(KVStore);

fn init(sim: mar.Sim) !KVStore {
    return try KVStore.init(sim.env.io(), std.Io.Dir.cwd(), sim.env.recorder());
}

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

fn recoveredStateIsSafe(case: *const Case) !void {
    if (case.app.valueFor(1) != 41) return error.CommittedRecordNotRecovered;
    if (case.app.countKey(2) != 0) return error.UnsyncedRecordRecovered;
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

Every run executes twice: the first execution records its semantic choices,
the second replays them exactly, and the two traces must match. `fuzz` repeats
that across derived seeds. A task that finds a violation calls
`control.failRun(err)` instead of panicking, so the failure stays replayable.

Recorded decisions persist as versioned
[replay capsules](docs/decision-tapes.md), which the same harness replays and
reduces for a pinned build and workload. The
[simulation runner guide](docs/run.md) covers seed schedules and the other
exploration controls.

## Evidence on real code

Marionette's boundaries are exercised against pinned, unmodified Zig projects,
not only simulator-native examples. Two bugs it found in an HTTP library are
now fixed upstream:

- The client connection pool never evicted a dead connection, so a client
  could not recover after a server crash.
- Graceful shutdown with an active handler
  [spun forever on a latched event](docs/blog/a-graceful-shutdown-that-only-worked-because-of-thread-preemption.md).

| Boundary                                      | Validation target    |
| --------------------------------------------- | -------------------- |
| Storage and crash recovery                    | `xit-vcs/xitdb`      |
| Cooperative concurrency                       | `g41797/mailbox`     |
| Queue protocol and process restart            | `g41797/beanstalkz`  |
| PostgreSQL client protocol and error recovery | `karlseguin/pg.zig`  |
| Redis retries, pipelining, and pool recovery  | `lalinsky/redis.zig` |

Each target runs from a `zig build validate-*` step. The PostgreSQL and Redis
clients talk to scripted protocol peers, so those rows cover selected client
behavior, not complete database servers or TLS. Ochi validation returns when
Ochi supports Zig 0.17.

## Install

Marionette v0.13.0 requires Zig 0.17 and is tested with Zig 0.17.1:

```sh
zig fetch --save https://github.com/sb2bg/marionette/archive/refs/tags/v0.13.0.tar.gz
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

- **Determinism core:** seeded randomness, virtual time, typed decision tapes,
  exact choice replay, and byte-identical structured traces.
- **Disk:** a directory-aware `std.Io.File` / `Dir` subset with lost, torn,
  reordered, corrupt, and failed operations, plus crash-point sweeps. Each
  host has its own storage and loses power on its own, unless hosts are
  declared to share a disk. ([fault model](docs/disk-fault-model.md))
- **Network:** `std.Io.net` streams over a TCP-lite fabric with handshakes,
  windows, retransmission, `FIN`, and `RST`. Partitions, cut or degraded links,
  holds, and rejects produce silence, not invented errors, and every packet's
  fate is in the trace. ([network model](docs/network.md))
- **Scheduler:** cooperative `std.Io` tasks, groups, cancellation, and the
  futex waits behind `Mutex` / `Condition`. Deadlocks and yielding livelocks
  become structured, replayable failures, and an opt-in watchdog catches code
  that never yields.
- **Memory:** deterministic allocation faults.
- **Harness:** one typed `mar.Harness` per scenario runs, fuzzes, replays, and
  reduces with the same checks. `-Dmarionette-seed` reruns a seed without
  editing code.
- **Campaigns:** unattended runs that deduplicate failures, retain replay
  capsules, reduce each new failure, and resume after a kill.
  ([campaigns](docs/campaigns.md))
- **Experimental networking** includes [unicast UDP](docs/network.md#unicast-udp)
  with bounded queues, loss, duplication and reordering,
  [Unix-domain streams](docs/std-io-net-conformance.md#unix-domain-streams)
  within a host, and typed endpoints for protocol tests.
- **Experimental test helpers** include [seed loops](docs/api.md#seed-loops)
  and [bounded action histories](docs/run.md#bounded-histories) with
  direct reruns and sharding.
- **Experimental [child processes](docs/api.md#child-processes)** run registered
  Zig programs through `std.process` with piped stdio and signals.

## Status

Marionette is alpha software. It is a `0.x` release with no API stability
guarantee before 1.0.

It is a library, not a production runtime or a framework that owns your
application. Your composition root supplies explicit I/O authorities, and
ordinary unit tests still belong in `std.testing`.

The simulator covers deliberate subsets of `std.Io`. It is not syscall
interception and cannot make arbitrary nondeterministic code deterministic. It
does not model preemptive OS-thread scheduling, the CPU memory model, or real
DNS. Scheduler-backed fibers are tested on Linux and macOS. The
[platform matrix](docs/development.md#platforms) lists the WASI subset
and the Win64 compile checks. Windows execution remains unsupported.

For exact contracts and unsupported behavior, see the
[`std.Io.net` conformance matrix](docs/std-io-net-conformance.md),
[disk fault model](docs/disk-fault-model.md), and [architecture](docs/architecture.md).

## Documentation

- **Start:** [examples](docs/examples.md) and the [simulation runner](docs/run.md)
- **Understand the design:** [architecture](docs/architecture.md) and [determinism contract](docs/determinism.md)
- **Use the library:** [API reference](docs/api.md), [campaigns](docs/campaigns.md), and [trace format](docs/trace-format.md)
- **Follow the project:** [roadmap](ROADMAP.md), [findings](FOUND_BUGS.md), and the [technical blog](docs/blog/index.md)
- **Contribute:** [local verification](docs/development.md) and [discovery measurements](docs/performance.md#discovery)

The complete documentation is published at [sb2bg.github.io/marionette](https://sb2bg.github.io/marionette/).

## Acknowledgments

Marionette builds on the deterministic simulation testing tradition of [FoundationDB](https://apple.github.io/foundationdb/testing.html), [TigerBeetle](https://tigerbeetle.com/blog/2023-03-28-random-fuzzy-thoughts), and [Antithesis](https://antithesis.com/).

## License

MIT
