# Simulator Findings

This is the active Marionette defect backlog. Completed findings remain in Git
history and release notes rather than this file. Confirmed bugs in external
systems under test belong in `FOUND_BUGS.md`.

The September 4 audit's SIM-001 through SIM-004 are fixed on `feat/0.7.0`.
Their permanent regressions are in `tests/regressions_070.zig`; completed
findings and the additional self-review fixes are described in `CHANGELOG.md`.

The 0.12 review found 25 failing cases at `e57f1ff`. The [release notes](CHANGELOG.md)
summarize the fixes. The original list is in `3a780be` and the probes live in
`tests/regressions_012.zig` and `tests/process_lifetime_012.zig`, with additional
boundary cases in the clock, replay, reachability and network tests.

## Open

No open findings. The Windows check covers compilation of the full
library and its tests. Windows runtime support remains outside the
[supported platform matrix](docs/development.md#platforms).

## Standing Model Decisions

- `portable_v1`, through 0.8.2, committed pending writes at `setLength`,
  delete, and rename. `portable_v2` keeps that data pending on the file's
  identity; older artifacts retain their pinned-build interpretation and are
  rejected by later builds.
- Default crash fault rates are zero, so a default disk crash preserves pending
  writes and metadata while stopping processes. This is a deliberate clean
  crash case. Durability checks name a `CrashProfile` and can require effects
  rather than relying on configured rates.
- The harness main context is a scheduler driver, not a normal application
  task.
- Seed schedules are positional same-build exploration controls. Persisted
  capsules own durable replay for pinned builds/workloads, not cross-version
  migration. Killed watchdog workers have incomplete tapes.
- Protocol/runtime expansion is SUT-driven and is not a bug backlog.

Add a row when a suspected simulator defect has a concrete reproduction and
location. Remove it when the fixing change and regression test land.
