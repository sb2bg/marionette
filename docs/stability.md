# Stability Ledger

This ledger classifies every public surface ahead of the first stabilization
candidate.

- **Candidate** rows are what 1.0 commits to. As of 0.11 this list is
  complete.
- **Experimental** rows may change in any release.
- **Deprecated** rows will be removed or frozen before the first candidate.

## Candidates For The 1.0 Contract

| Surface | Notes |
| --- | --- |
| Simulated `std.Io` (files, directories, `std.Io.net` streams, time, randomness, tasks, futexes, `Batch`) | The subsets in [`std.Io.net` Conformance](std-io-net-conformance.md) and the [disk fault model](disk-fault-model.md). Unsupported operations fail with explicit errors. |
| `Env`, `Production`, `Recorder` (`record`, `event`, `beginOperation`, `fromSink`), `Operation` | Application-facing capabilities. Recording never fails at the call site. |
| `mar.Harness` and its methods, `SimCase`, `StateCheck`, `CheckPhase` | The typed harness: run, capture, typed inputs, expectations, fuzz, replay, reduction, campaigns, crash-point sweeps. |
| `mar.seed.Shard`, `FuzzOptions.shard`, `CampaignOptions.shard` | Disjoint original case indices across isolated workers; global planned totals, local execution counts, shard identity checked on resume. |
| `Control` and its sub-controls (`allocation`, `disk`, `network`, `process`, `tasks`) | Including `failRun`, the decision helpers, `record`, `traceBytes`, `now`, and `harnessAllocator`. `diskFor(host)` controls one host's storage domain. |
| `CrashProfile`, crash-point sweep options and results, `CrashEffects`, `crashEffects` | Named durability profiles and effect requirements; the `portable_v2` disk contract, per-host storage domains (`mar.net.StorageLayout`, `shared_storage_hosts`), and sweeps aimed at one host. |
| `TraceFocus`, `writeTraceHistory`, `writeTraceTail`, `firstTraceDifference`, `RunFailure.writeDiagnosis` | Text diagnostics derived from trace bytes. |
| `SimulateOptions.strict_capabilities`, `TimeError` | Unsupported-operation runs and descriptive time errors. |
| Network fault handles (`partition`, `isolate`, `cut`, `degrade`, `healFault`) and `tcp_v1` | The [network model](network.md). |
| `RunReport`, `RunFailure`, `RunFailureKind`, `FailureExpectation` | Failure kinds may gain variants; switch with an `else` prong. |
| `ReplayCapsule`, `ReplayIdentity`, `mar.repro`, `mar.cli`, `reproOptions` | Evidence and reproduction. |
| Grouped namespaces `mar.disk`, `mar.net`, `mar.replay`, `mar.decision`, `mar.trace`, `mar.campaign`, `mar.crash`, `mar.process`, `mar.alloc`, `mar.seed` | The preferred names for everything above. |
| Trace grammar, trace format version, capsule format, decision tape format | Versioned; see [Trace Format](trace-format.md) and [Decision Tapes](decision-tapes.md). |

## Experimental

| Surface | Why |
| --- | --- |
| Unicast UDP, `mar.net.UdpOptions` | Opt-in in 0.13. See [UDP conformance](std-io-net-conformance.md#unicast-udp) and the DNS matcher regression. |
| `Endpoint(Message)`, `sim.borrowedEndpoint` | No wire, flow control, or lifecycle, under a declared delivery and ownership contract; see [Typed Endpoints](network.md#typed-endpoints). |
| `World` and its fields and methods | The engine behind `Control`. Harnesses should not need it. |
| `SimDisk`, `SimClock`, direct model operations | Simulator contracts and white-box tests. |
| `SimProfile` | Awaits workload evidence. |
| `mar.testing.Histories` | New in 0.13. See [Bounded Histories](run.md#bounded-histories). |
| `mar.testing.Seeds` | Becomes a candidate once Jig has moved to it, which counts toward independent usability. |
| Unix-domain stream sockets, `SimulateOptions.unix_stream_buffer_bytes` | The pinned Jig tests still use a TCP shim. A full backlog refuses new connections. See [Unix-Domain Streams](std-io-net-conformance.md#unix-domain-streams). |
| Simulated child processes: `sim.installPrograms`, `sim.signal`, `sim.inheritedOutput`, `mar.process.{Program,Signal,SignalTarget,supported}` | No `exe = .file` or `start_suspended`, no Windows or WASI hosts; see [Child Processes](api.md#child-processes). |
| Host clocks: `SimulateOptions.clocks` (`mar.ClockOptions`), `Control.jumpClock`, `suspendClock`, `setClockDrift`, `hostClock` | New in 0.12. See [Host Clocks](clocks.md). |
| Required states: `Env.reach`, `Control.reach`, the harness's `must_reach`, `CrashSweepOptions.must_reach`, `campaign.Options.must_reach`, `Summary.reached`, `mar.trace.markReached` | New in 0.12. See [Required States](run.md#required-states). |
| Fuzz input: `H.runFuzzInput`, `H.runFuzzInputWithArtifacts`, `H.expectFuzzInputPass`, `mar.testing.fuzzDecisions`, `World.DecisionSource` | New in 0.12; follows `std.testing.fuzz`, which is still changing. See [Fuzz Input](run.md#fuzz-input). |

## Deprecated

| Surface | Replacement |
| --- | --- |
| Flat root aliases (`NetworkFault`, `ReplayCapsule`, `DiskControl`, `runCampaign`, ...) | The grouped namespaces. |
| `anytype` config entry points (`runSimCase`, `expectSim*`, `replaySimCase`, `reduceSimCase`, `reduceCapsule`, `runCampaign`, `sweepCrashPoints`) | `mar.Harness`. |

## Rules

- A breaking change to a candidate surface needs a changelog entry under
  **Breaking** with migration guidance, and is batched into a minor release.
- A deprecated surface keeps working for at least one minor release after its
  replacement ships, and its removal is announced in the changelog first.
- A behavior change that alters replay of the same decisions bumps the
  relevant semantic version (`disk_semantic_version`,
  `network_semantic_version`, or the trace format), so stale capsules are
  rejected instead of misreplayed. Before 1.0, a patch release may advance
  a simulator model revision to fix incorrect behavior. The changelog must
  identify the affected revision and explain how to replay older capsules.
- Two consecutive stabilization candidates must ship without breaking any
  candidate surface before 1.0.
