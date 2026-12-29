# Local Verification

Use Zig 0.17.1 and run from a Git checkout. Set `ZIG=/path/to/zig` to select a
toolchain.

```sh
tools/verify.sh fmt    # formatting and whitespace only
tools/verify.sh quick  # build, debug tests, tidy, downstream consumer
tools/verify.sh        # full native optimization and external validation matrix
```

## What Each Level Runs

**`fmt`** checks the `.zig` and `.zon` files Git tracks or would track, so
ignored dependencies and build caches are skipped. It works in a dirty
checkout, and CI runs the same command.

**The ordinary test step** includes tidy, the package consumer, supported host
fiber checks, and the bounded queue, network KV, and storage compatibility
validations.

**The full command** runs:

- Debug, safe, and fast tests
- All six pinned external validations and the campaign-to-regression
  validation
- Cross-compilation of the complete library test root and the disabled
  Win64 fiber path
- An SVE AArch64 Linux build (`zig build check-sve`)
- Release symbol checks and deterministic baseline budgets

Notes:

- External validations may fetch their pinned lazy dependencies on first run.
- Negative-run tests print failure summaries on purpose. Use the build summary
  and exit status to tell them apart from failing tests.
- The native matrix validates only the current host. Linux and macOS CI jobs
  are release gates, and a green local run says nothing about another OS. The
  [release checklist](releasing.md) also requires Pages and a clean
  installation.

## Platforms

| Target | Release checks | Scope |
| --- | --- | --- |
| Linux | Debug, Safe and Fast tests, external validations, campaigns and SVE compile | Native simulator and production adapters |
| macOS | Debug and Safe tests | Native simulator and production adapters |
| WASI | Library compile and smoke tests with and without libc | Subset without scheduler fibers or child processes |
| Windows x86-64 GNU | Cross-compile `src/root.zig` tests and the disabled fiber path | Compile only. Windows execution, fibers and child processes are unsupported. |

### Ochi

Ochi validation is unavailable until its upstream build and dependencies
support Zig 0.17. `zig build validate-ochi` reports this. The harness is kept
in `validation/ochi_store.zig`, syntax-ported to Zig 0.17, and not compiled
until Ochi builds again. The previous pin was
`f8b2e9c804571e4d2203658589123e974feac4c2`.

## Compatibility Fixtures

`tests/compatibility_072.zig` compares lifecycle and reduction traces, tapes,
capsules and manifests against the pinned 0.13.0 fixtures. Those scenarios
change only in the disk revision field for 0.13.1. The test also checks the
documented differences between older releases.

## Campaign Validation

`zig build validate-campaigns` runs, kills, resumes, replays, and reduces
campaigns on pinned xitdb and redis.zig in separate processes. See
[Campaigns](campaigns.md#validation-on-real-systems). Evidence lands in
`zig-out/campaigns` unless `-Dcampaign-dir` is set.

## Downstream Checks

These optional examples use local checkouts containing the pinned commits.
Run from the Marionette root with Zig 0.17.1. The helper exports committed
sources to a temporary directory and tests them with the current `src/`.
Local edits to the downstream applications are ignored. The raftz build
may download its pinned Zig dependencies.

```sh
python3 tools/verify-downstream.py jig ../jig
# Run the raftz build on Linux.
python3 tools/verify-downstream.py raftz ../raftz
```

- **Jig** at `9db3f53923e9384c7d75160f158f37490df0f1c3` exercises
  `src/testing/Sim.zig` and `src/session/crash_test.zig`. The helper sets
  `sim_seed = 0` and `sim_seeds = 16`. The socket checks use Jig's TCP
  shim. The journal tests interrupt session creation, writes and child
  agent logging with simulated power loss.
- **raftz** at `8273007b4247e7c5ef17f8f954042fa79277360c` runs
  `tests/vopr/wal_fs_adapter.zig` against the production WAL. The build
  retains the downstream Marionette module wrapper and substitutes our
  library source. The scenarios exercise committed prefixes, compaction,
  sector tears, reordering and directory loss. This covers the WAL test
  target only.

On an ARM64 Mac, add `--emit-linux-arm64 /tmp/wal-durability` to the
raftz command to export the same tests for a Linux runner. Choose a fresh
output path. The helper adds an install step only to the temporary build.
Run the resulting binary on ARM64 Linux to complete the check. For 0.13
the Jig test root passed all 9 tests on macOS and the WAL binary passed
all 11 on Linux, including its default fuzz corpus.

## Performance

| Command                                         | Purpose                                                                                                                             |
| ----------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `zig build baseline -Doptimize=fast`            | Prints one JSON line of run, reduction, and lossy `tcp_v1` transfer throughput, plus retained trace and tape sizes.                 |
| `zig build check-baseline -Doptimize=fast`      | Regression budget. Fails when a baseline workload's deterministic totals exceed `benchmarks/budget.json`.                           |
| `zig build baseline-scaling -Doptimize=fast`    | Measures frequent task switches, long trace strings, and reduction of a 1,024-decision tape with repeated sites.                    |

`zig build discovery -Doptimize=fast -- 10 24` compares search methods at
a fixed time budget. See [Discovery](performance.md#discovery) for the
workload, reporting rules and raw results.

The baseline budget covers trace bytes, tape bytes, decisions, and events, and allows
10% over v0.10. Elapsed time is reported but never budgeted. A change that
grows the totals on purpose updates the budget in the same commit.

`baseline-scaling` output includes deterministic trace digests, event counts,
and reduction attempts.

### Before/After Comparisons

Build the same benchmark source against both revisions with the same Zig,
target, optimization, and allocator, then run:

```sh
python3 tools/compare-performance.py --before /tmp/before --after /tmp/after \
  --runs 7 --output /tmp/comparison.json
```

The script warms both executables, alternates their order, checks all
deterministic JSON fields, and saves raw samples plus median timings. Keep
compilation and other CPU-heavy work out of the measurement interval.

[Performance measurements](performance.md) records before/after results, raw
samples, limitations, and the commands to reproduce them.

## Seed Sweeps

The nightly sweep can use isolated parallel workers:

```sh
zig build seed-sweep -Doptimize=safe -Dseed-sweep-count=10000 -Dseed-sweep-shards=4
```

- The count is the total per scenario, divided among the workers.
- One test executable is compiled and launched once per shard. The build
  runner's `-j` limit also bounds concurrency.
- The default is one shard.
- Each worker keeps the checking allocator and exact replay.
