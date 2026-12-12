# Simulator Findings

This is the active Marionette defect backlog. Completed findings remain in Git
history and release notes rather than this file. Confirmed bugs in external
systems under test belong in `FOUND_BUGS.md`.

The September 4 audit's SIM-001 through SIM-004 are fixed on `feat/0.7.0`.
Their permanent regressions are in `tests/regressions_070.zig`; completed
findings and the additional self-review fixes are described in `CHANGELOG.md`.

## Open

The 0.12 review at `e57f1ff` found these release risks. Numbers identify
the original regression probes. Several probes exercise the same defect.

| Probes | Reproduction and required invariant | Location |
| --- | --- | --- |
| 08, 09 | Mutating caller clocks or freeing a capsule must leave saved reports intact. | `run.zig` |
| 18, 23 | A mismatched wake aborts replay. A missing model version inherits today's version. Reject incomplete evidence and report divergence. | `scheduler.zig`, `replay.zig` |
| 13, 22 | Name allocation failure leaks campaign storage. A rejected request consumes fuzz input. | `campaign.zig`, `world.zig` |
| 01, 14, 25 | Deferred close after a signal drops the parent's file. Concurrent cwd checks reuse a PID. Helpers unwind after context disposal. | `io/child.zig`, `io/backend.zig` |
| 02, 03 | Client exit discards a pending Unix connection. Socket stdio cannot stream. | `io/net.zig`, `io/file.zig` |
| 12, 15, 17 | A full buffer hides immediate batch results. Strict mode misses ancillary writes. | `io/backend.zig` |
| 10, 11 | Recovery rolls back a later synced rename. ENOSPC can hide an accepted prefix and leave the cursor behind. | `disk/sim.zig`, `io/file.zig` |
| 04–07, 21 | Automatic and explicit timestamps disagree. Drift changes lose fractional time. Timer range checks precede projection. Clock faults partially commit on recording failure. | `clocks.zig`, `env.zig`, `world.zig` |
| 16, 19, 20, 24 | Close after half-close skips unread reset. Delayed polling changes typed message loss and ordering. | `network/tcp.zig`, `network/sim.zig` |

## Later Or Scope-Dependent

| Severity | Target | Finding | Primary location |
| --- | --- | --- | --- |
| Medium | 0.9/1.0 | Windows root compilation fails because real-disk inode and simulated file/network handles assume Unix integer representations. Harden or explicitly narrow supported targets. | `src/disk/real.zig`, `src/io/backend.zig`, `src/io/file.zig`, `src/io/net.zig` |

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
