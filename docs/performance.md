# Performance Measurements

Measured November 4, 2026 against commit
`03ee618cfadda5bb75c85f2b8338b40307fbf314`, using Zig 0.17.0 on native
AArch64 macOS 26.5.1. These are local workload measurements, not guarantees for
other machines, operating systems, or applications.

The 90,000-case nightly sweep took **7.78 s before**, **6.85 s after with one
process**, and **2.13 s after with four processes**. That is **1.14× serial
throughput** and **3.65× throughput using four processes**, with the same total
cases and exact replay enabled. Four processes use more CPU resources; their
additional 3.21× gain over the optimized single process is parallelism.

## Results

Times are medians for the entire workload in a row. Speedup is the ratio of
before and after medians. Compilation is excluded.

| Workload | Before | After | Speedup | Runs per version |
| --- | ---: | ---: | ---: | ---: |
| Nightly sweep, 90,000 cases, one process | 7.780 s | 6.854 s | **1.14×** | 5 |
| Same sweep, four processes after | 7.780 s | 2.132 s | **3.65×** | 5 |
| Task scheduling, 512 cases with 8 workers × 128 sleeps | 752.18 ms | 568.12 ms | **1.32×** | 7 |
| Trace formatting, 4,096 cases × 256 long records | 885.73 ms | 426.74 ms | **2.08×** | 7 |
| Reduction, 128 cases with 1,024 decisions at repeated sites | 706.45 ms | 149.18 ms | **4.74×** | 7 |
| Lossy TCP, 1,000 transfers of 64 KiB | 457.69 ms | 376.81 ms | **1.21×** | 16 |
| Small KV, 10,000 cases | 531.63 ms | 486.93 ms | 1.09×, noisy | 16 |
| Small reduction, 10,000 cases | 2,226.66 ms | 2,207.95 ms | 1.01×, effectively unchanged | 16 |

The small benchmarks were inconsistent between batches. The initial seven
pairs showed KV 2.5% slower and small reduction 14.2% slower; a follow-up nine
pairs showed them 12.4% and 8.1% faster. The table pools **all 16 pairs**, without
removing outliers. Their overlapping ranges and reversal between batches do
not support a confident speedup claim. TCP improved in both batches.

The improvements matter most as work per execution grows. Very small cases
still pay for creating and destroying guarded callback-fiber stacks. A separate
`/usr/bin/time -p` observation of the complete small benchmark executable
reported 1.17 s user / 1.99 s system before and 0.98 s user / 2.28 s system after.
That suggests host overhead deserves profiling next; it does not establish an
individual syscall's contribution. Stack pooling was not added.

## Changes measured together

- Reuse scheduler ID and formatting buffers across non-suspending bookkeeping.
  Ready-set sorting, ordered removals, choices, and recorded order are preserved.
- Move final trace and recorded tape buffers into execution results, avoiding
  deep copies. Replay results borrow their input tape during comparison;
  diagnostic data retains independent ownership.
- Escape ordinary trace text in spans. Skip the second payload scan when the
  compile-time grammar and argument formats establish validity. Empty values,
  custom formatters, characters, and padded formats retain full validation.
- Index reduction source occurrences and omitted sites for long tapes. Tiny
  tapes keep the scan path. Rollback reconstructs cursors without allocation,
  and allocation failures do not consume source occurrences.
- Partition fuzz tests, campaigns, and nightly sweeps by global seed index.
  Each process runs its own deterministic simulation. Nightly CI uses two
  workers; the local parallel measurement uses four.

The timings measure these changes together, so they do not isolate each
optimization's contribution. Public defaults remain one shard. Campaign
journals now write version 2 with shard identity; version 1 remains readable
and resumable as unsharded. Older builds cannot read version 2 journals. Each
campaign worker needs its own artifact directory and has its own budgets and
failure grouping; see [campaign sharding](campaigns.md).

## Method and raw evidence

The small and scaling executables use `-O fast` and `std.process.Init.gpa`.
Both revisions use identical benchmark sources. Each executable is warmed,
then before/after order alternates between pairs. The scaling workloads also
warm each scenario internally. Every JSON field other than elapsed time must
match: seeds, samples, event/decision counts, retained sizes, reduction
attempts, and the scaling benchmark's rolling trace digest. Every case includes
the runner's exact replay verification.

The sweep uses `-O safe`, `std.testing.allocator`, 30,000 cases per scenario,
and three scenarios: retry queue, KV recovery, and durable broadcast. That is
90,000 cases / 180,000 executions per configuration. All configurations are
warmed; their order alternates each round. Wall time includes process startup
and completion. The four workers partition the same 90,000 cases. Their test
exit statuses are checked; separate tests verify that shard unions preserve
the unsharded seeds, fault metrics, failures, and global indices.

Compilation and the verification matrix finished before measurement. No
benchmark configurations were run concurrently, except the intentional shard
workers. Background activity on this development machine was not controlled.

- [Small workloads: initial seven pairs](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/perf-aarch64-macos-baseline.json)
- [Small workloads: follow-up nine pairs](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/perf-aarch64-macos-baseline-repeat.json)
- [Small workloads: pooled summary](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/perf-aarch64-macos-baseline-pooled.json)
- [Scaling workloads: seven pairs](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/perf-aarch64-macos-scaling.json)
- [Nightly sweep: five rounds](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/perf-aarch64-macos-sweeps.json)

## Reproduce

Use Zig 0.17.0 from this revision's checkout. The following builds the current
benchmark sources against both libraries, then measures prebuilt executables:

```sh
perf_tmp=$(mktemp -d)
perf_current=$PWD
mkdir "$perf_tmp/before"
git archive 03ee618cfadda5bb75c85f2b8338b40307fbf314 | tar -x -C "$perf_tmp/before"

build_benchmarks() {
  perf_source=$1
  perf_label=$2
  zig build-exe -O fast --dep marionette --dep examples \
    -Mroot="$perf_current/benchmarks/baseline.zig" \
    -O fast -Mmarionette="$perf_source/src/root.zig" \
    -O fast --dep marionette -Mexamples="$perf_source/examples/root.zig" \
    -femit-bin="$perf_tmp/$perf_label-baseline"
  zig build-exe -O fast --dep marionette \
    -Mroot="$perf_current/benchmarks/scaling.zig" \
    -O fast -Mmarionette="$perf_source/src/root.zig" \
    -femit-bin="$perf_tmp/$perf_label-scaling"
}
build_benchmarks "$perf_tmp/before" before
build_benchmarks "$perf_current" after

python3 tools/compare-performance.py \
  --before "$perf_tmp/before-baseline" --after "$perf_tmp/after-baseline" \
  --runs 7 --output "$perf_tmp/baseline.json"
python3 tools/compare-performance.py \
  --before "$perf_tmp/before-scaling" --after "$perf_tmp/after-scaling" \
  --runs 7 --output "$perf_tmp/scaling.json"
```

For the sweep, retain the shell variables above and build the test executables
without running them. The filtered test excludes imported unit tests from the
timed workload:

```sh
cat > "$perf_tmp/one.zig" <<'EOF'
pub const count: usize = 30000;
pub const shards: u64 = 1;
EOF
cat > "$perf_tmp/four.zig" <<'EOF'
pub const count: usize = 30000;
pub const shards: u64 = 4;
EOF

build_sweep() {
  perf_source=$1
  perf_options=$2
  perf_label=$3
  zig test --test-no-exec --test-filter 'nightly deterministic seed sweep' \
    -O safe --dep marionette --dep examples --dep seed_sweep_options \
    -Mroot="$perf_source/validation/nightly_seed_sweep.zig" \
    -O safe -Mmarionette="$perf_source/src/root.zig" \
    -O safe --dep marionette -Mexamples="$perf_source/examples/root.zig" \
    -Mseed_sweep_options="$perf_options" -femit-bin="$perf_tmp/$perf_label"
}
build_sweep "$perf_tmp/before" "$perf_tmp/one.zig" before-sweep
build_sweep "$perf_current" "$perf_tmp/one.zig" after-sweep
build_sweep "$perf_current" "$perf_tmp/four.zig" parallel-sweep

python3 tools/compare-seed-sweep.py \
  --before "$perf_tmp/before-sweep" --after "$perf_tmp/after-sweep" \
  --parallel "$perf_tmp/parallel-sweep" --shards 4 \
  --cases-per-scenario 30000 --runs 5 --output "$perf_tmp/sweeps.json"
```

For normal use, the build target handles compiling once and launching workers:

```sh
zig build seed-sweep -Doptimize=safe -Dseed-sweep-count=30000 -Dseed-sweep-shards=4
```

## Validation

`tools/verify.sh` passed on this macOS host:

- 686/686 tests in each of debug, safe, and fast.
- 47/47 external tests in each mode, across the six enabled pinned integrations,
  plus campaign kill/resume/replay/reduction process checks.
- Existing byte-for-byte trace, tape, capsule, and manifest compatibility
  fixtures, plus allocation-failure checks for the new ownership/index paths.
- Disabled Win64 fiber-path compilation, AArch64 Linux SVE compilation,
  release-symbol checks, and deterministic baseline budgets.

An additional 37-case-per-scenario sweep with four shards passed, exercising
uneven partitions through the build runner. New tests cover shard identity on
resume, empty and invalid shards, legacy journals, overflow boundaries,
reduction rollback/retry, and unsafe trace formats. These local checks do not
replace native Linux/other-platform CI.

## Discovery

How often does each method catch a missing durability barrier within the
same time budget? Run `zig build discovery -Doptimize=fast -- 10 24` to
give each method 10 milliseconds per round for 24 rounds. Omit both
arguments for 100 milliseconds and 10 rounds. The command emits JSON.

Each case chooses four operations from stage, sync file, publish, sync
directory and crash. All three publishers run the same choices. One skips
the file sync before rename, one skips the directory sync after rename,
and one performs both. A crash applies the lost-write profile and checks
the live name and contents after restart. Of the 625 possible sequences,
13 expose payload loss and 14 expose name loss. Actions after the first
crash have no effect.

- **Seeded** runs the harness with successive seeds.
- **Guided** mutates one choice and uses `runFuzzInput` with a
  `std.testing.Smith` input. The local corpus keeps new starting actions
  and adjacent pairs through the first crash. This measures that specific
  feedback rule. Zig compiler coverage feedback is outside this benchmark.
- **Bounded** visits a seeded permutation of the 625 histories without
  replacement. Fixed lexicographic order finds both bugs at case 15 on
  every run. Shuffling tests how detection varies with the starting order.

The methods rotate order each round and share a starting seed. The clock
includes search setup and all three executions per case. A case finishing
past the deadline earns no credit. Bounded search stops on exhaustion.
After timing, each first finding must survive capsule encoding, exact
trace replay, reduction and exact replay of the exported reduced capsule.
A replay mismatch, an unexpected failure or a failed control aborts the run.

### Local sample

Zig 0.17.1, fast, ARM64 macOS, December 14, 2026. Hit counts are out of
24 rounds. Medians include hits only. A missing result has no detection
time. Effects count lost data operations for the file defect and rolled
back namespace changes for the directory defect across all cases.

| Method | Missing sync | Hits | Misses | Median case | Median time | Median reduction | Effects |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Seeded | File | 20 | 4 | 23.5 | 2.57 ms | 199 µs | 87 |
| Seeded | Directory | 19 | 5 | 36 | 3.35 ms | 191 µs | 302 |
| Guided | File | 17 | 7 | 18 | 1.86 ms | 194 µs | 109 |
| Guided | Directory | 17 | 7 | 18 | 1.86 ms | 193 µs | 433 |
| Bounded | File | 23 | 1 | 28 | 3.21 ms | 188 µs | 102 |
| Bounded | Directory | 23 | 1 | 28 | 3.21 ms | 195 µs | 350 |

Bounded search found both bugs in 23 rounds, seeded in 19 and guided
in 16. Guided search triggered the most relevant fault effects and still
missed more often. An effect can occur before publication, when losing
data is harmless. All 119 first findings replayed exactly before and
after reduction. The corrected publisher passed all 6,666 cases.

The [raw samples](https://github.com/sb2bg/marionette/blob/main/benchmarks/results/discovery-aarch64-macos.json)
include hit fractions, trial seeds, injections, eligible crashes, effects,
distinct failures and reduction attempts. Summary timing and case totals
are sums over hits. The two defects often share a trigger. Short time
budgets depend on host load, and this small storage workload alone provides
little evidence about other applications or task scheduling.
