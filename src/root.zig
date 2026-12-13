//! Marionette: deterministic I/O and simulation testing for Zig.
//!
//! Public API entry point. Application code uses std.Io and narrow recording
//! capabilities; runner and fault controls belong to the harness. Typed
//! endpoints and concrete model types are experimental/model-facing surfaces.
//! See docs/api.md for API roles and compatibility policy.

const std = @import("std");

const allocation_module = @import("allocation.zig");
const clock_module = @import("clock.zig");
const decision_module = @import("decision.zig");
const disk_module = @import("disk/root.zig");
const env_module = @import("env.zig");
const fault_module = @import("fault.zig");
const fiber_module = @import("fiber.zig");
const io_module = @import("io/root.zig");
const network_module = @import("network/root.zig");
const profile_module = @import("profile.zig");
const testing_module = @import("testing.zig");
const run_module = @import("run.zig");
const seed_module = @import("seed.zig");
const trace_summary_module = @import("trace_summary.zig");

test {
    _ = allocation_module;
    _ = fault_module;
    _ = fiber_module;
    _ = profile_module;
}

/// Duration in nanoseconds.
pub const Duration = clock_module.Duration;

/// Deterministic fake clock advanced explicitly by tests.
pub const SimClock = clock_module.SimClock;

/// Timestamp in nanoseconds.
pub const Timestamp = clock_module.Timestamp;

/// Stable simulated node/process identifier.
pub const NodeId = network_module.NodeId;

/// Errors returned by deterministic network runtime validation.
pub const NetworkError = network_module.NetworkError;

/// Default simulated tick size in nanoseconds.
pub const default_tick_ns = clock_module.default_tick_ns;

/// One globally ordered semantic choice stored in a decision tape.
pub const Decision = decision_module.Decision;

/// Actual semantic choice boundary presented during exact replay.
pub const DecisionRequest = decision_module.Request;

/// Typed alternatives presented at a deterministic choice site.
pub const DecisionAlternatives = decision_module.Alternatives;

/// Record choices or replay a borrowed decision tape.
pub const DecisionMode = decision_module.Mode;

/// Owned decision tape returned by runner results.
pub const DecisionTape = decision_module.Tape;

/// First exact-replay mismatch and its expected/actual choice boundary.
pub const DecisionDivergence = decision_module.Divergence;

/// Exact-replay mismatch classification.
pub const DecisionDivergenceKind = decision_module.DivergenceKind;

/// Current in-memory decision-tape semantic version.
pub const decision_tape_format_version = decision_module.format_version;

/// Errors returned while recording or exact-replaying semantic decisions.
pub const DecisionError = decision_module.Error;

/// App-facing disk capability.
pub const Disk = disk_module.Disk;

/// Simulator-control disk capability.
pub const DiskControl = disk_module.DiskControl;

/// Deterministic in-memory disk simulator.
pub const SimDisk = disk_module.SimDisk;

/// Production disk adapter backed by a real root directory.
pub const RealDisk = disk_module.RealDisk;

/// Configuration for one deterministic disk simulator.
pub const DiskOptions = disk_module.DiskOptions;

/// Named, versioned semantics implemented by the disk simulator.
pub const DiskSemanticContract = disk_module.DiskSemanticContract;

/// Current disk semantic contract and numeric version.
pub const disk_semantic_contract = disk_module.disk_semantic_contract;
pub const disk_semantic_version = disk_module.disk_semantic_version;

/// Fault rates and corruption controls for one deterministic disk simulator.
pub const DiskFaultOptions = disk_module.DiskFaultOptions;
/// Named crash-time durability profile: clean, lost_write, torn_write, mixed.
pub const CrashProfile = disk_module.CrashProfile;

/// Errors returned by deterministic disk operations.
pub const DiskError = disk_module.DiskError;

/// Concrete app-facing environment capability bundle.
pub const Env = env_module.Env;

/// Production capability composition root.
pub const Production = env_module.Production;

/// Narrow structured recording capability for `std.Io`-shaped code.
pub const Recorder = env_module.Recorder;
pub const Operation = env_module.Operation;
/// World-global trace event index, also used for causal references.
pub const EventId = u64;

/// Simulator-control capability bundle.
pub const Control = env_module.SimControl;

/// App and control views returned by `World.simulate`.
pub const Sim = @import("world.zig").World.Simulation;

/// Type-erased logical-process lifecycle callbacks for simulation restart.
pub const ProcessLifecycle = @import("world.zig").ProcessLifecycle;

/// Simulator-control process capability.
pub const ProcessControl = env_module.ProcessControl;

/// Runtime process crash/restart fault configuration.
pub const ProcessDynamicsOptions = env_module.ProcessDynamicsOptions;

/// Probability that a BUGGIFY hook fires in simulation.
pub const BuggifyRate = fault_module.BuggifyRate;

/// Errors returned by BUGGIFY runtime validation.
pub const BuggifyError = fault_module.BuggifyError;

/// Runtime allocation-fault configuration.
pub const AllocationFaultOptions = env_module.AllocationFaultOptions;

/// Address-free allocation counters exposed to harnesses.
pub const AllocationStats = env_module.AllocationStats;

/// Simulator-control allocation capability.
pub const AllocationControl = env_module.AllocationControl;

/// Deterministic simulation engine state.
pub const World = @import("world.zig").World;
/// Descriptive errors for harness-supplied durations and clock advances.
pub const TimeError = @import("world.zig").TimeError;

/// Runtime network loss configuration.
pub const NetworkLossOptions = network_module.NetworkLossOptions;

/// Runtime network latency configuration.
pub const NetworkLatencyOptions = network_module.NetworkLatencyOptions;

/// Runtime network path-clog configuration.
pub const NetworkClogOptions = network_module.NetworkClogOptions;

/// Runtime automatic partition and heal dynamics.
pub const NetworkPartitionDynamicsOptions = network_module.NetworkPartitionDynamicsOptions;

/// Runtime topology for a composition-root network simulation.
pub const SimNetworkOptions = network_module.SimNetworkOptions;
/// How hosts map to storage domains: shared, or one per host.
pub const StorageLayout = network_module.StorageLayout;

/// Typed app-facing process endpoint.
pub const Endpoint = network_module.Endpoint;

/// Type-erased harness network control (`sim.control.network`). Its static
/// `hostIp4` and `hostIp6` name each node's own address under
/// `per_host_v1`.
pub const AnyNetworkControl = network_module.AnyNetworkControl;

/// Network semantics version. `tcp_v1` is the only one.
pub const NetworkSemantics = network_module.Semantics;

/// How simulated hosts own addresses and ports.
pub const NetworkAddressModel = network_module.AddressModel;

/// `tcp_v1` timer profile (`linux` or `compressed`).
pub const NetworkTimingProfile = network_module.TimingProfile;

/// `tcp_v1` socket buffer sizes.
pub const TcpOptions = network_module.TcpOptions;

/// A handle to one injected network fault.
pub const NetworkFault = network_module.Fault;

/// How a network fault disrupts packets.
pub const NetworkFaultMode = network_module.FaultMode;

/// Which injection produced a network fault.
pub const NetworkFaultKind = network_module.FaultKind;

/// Options for `partition`, `isolate`, and `cut`.
pub const NetworkFaultOptions = network_module.FaultOptions;

/// Options for `degrade`.
pub const NetworkDegradeOptions = network_module.DegradeOptions;

/// Named simulation profile expansion helpers.
pub const SimProfile = profile_module.SimProfile;

/// Replay-visible typed attribute attached to a run.
pub const RunAttribute = run_module.RunAttribute;

/// Replay-visible scalar attribute value.
pub const RunAttributeValue = run_module.RunAttributeValue;

/// Build one replay-visible typed attribute from a scalar value.
pub const runAttribute = run_module.runAttribute;

/// Named scenario check over user-owned scenario state.
pub const StateCheck = run_module.StateCheck;

/// Deterministic lifecycle boundaries for state checks.
pub const CheckPhase = run_module.CheckPhase;

/// Data-bearing scenario failure.
pub const RunFailure = run_module.RunFailure;
/// Optional exact identity constraints for `expectSimFailure`.
pub const FailureExpectation = run_module.FailureExpectation;

/// Failure kind captured by the runner.
pub const RunFailureKind = run_module.RunFailureKind;

/// Versioned, owned replay artifact for one complete, reproducible run.
pub const ReplayCapsule = @import("replay.zig").Capsule;
/// Pinned build, workload, toolchain, target, and disk-model identity that a
/// capsule replays against.
pub const ReplayIdentity = @import("replay.zig").Identity;
/// Re-execute a capsule's recorded decisions against a matching identity.
pub const replaySimCase = run_module.replaySimCase;

/// Result of `runSimCase`: either a verified replay or a failure report.
pub const RunReport = run_module.RunReport;
/// Optional out-of-process liveness watchdog configuration.
pub const WatchdogOptions = run_module.WatchdogOptions;

/// Errors returned by the deterministic scenario runner itself.
pub const RunError = run_module.RunError;

/// Errors returned while writing deterministic trace records.
pub const TraceError = run_module.TraceError;

/// One structured trace field written by `World.recordFields`.
pub const TraceField = @import("world.zig").TraceField;

/// Replay-safe scalar trace value.
pub const TraceValue = @import("world.zig").TraceValue;

/// Build one structured trace field.
pub const traceField = @import("world.zig").traceField;

/// Standard simulation scenario state wrapper.
pub const SimCase = run_module.SimCase;

/// Run a simulation case through the struct-config runner.
pub const runSimCase = run_module.runSimCase;

/// Expect a simulation case to pass.
pub const expectSimPass = run_module.expectSimPass;

/// Expect a simulation case to fail.
pub const expectSimFailure = run_module.expectSimFailure;

/// Expect a trace to contain a needle, printing the tail on failure.
pub const expectTraceContains = run_module.expectTraceContains;

/// Expect a simulation case to pass over many seeds.
pub const expectSimFuzz = run_module.expectSimFuzz;

/// A disjoint partition of the original fuzz/campaign case indices.
pub const SeedShard = seed_module.Shard;

/// Errors returned by expectation helpers.
pub const ExpectRunError = run_module.ExpectRunError;

/// One superdense logical point in the deterministic choice stream.
pub const DecisionPoint = seed_module.DecisionPoint;

/// Switch the world's random stream at one logical point.
pub const SeedCutover = seed_module.SeedCutover;

/// Strictly ordered seed cutovers for one run.
pub const SeedSchedule = seed_module.SeedSchedule;

/// Errors returned by seed-schedule validation.
pub const SeedScheduleError = seed_module.SeedScheduleError;

/// Validate a seed schedule without constructing a world.
pub const validateSeedSchedule = seed_module.validateSeedSchedule;

/// Errors returned while parsing a user-supplied seed.
pub const SeedParseError = seed_module.SeedParseError;

/// Parse a decimal seed or 40-character Git hash.
pub const parseSeed = seed_module.parseSeed;

/// Owned deterministic summary of one Marionette trace.
pub const Summary = trace_summary_module.Summary;

/// Errors returned while summarizing a trace.
pub const TraceSummaryError = trace_summary_module.TraceSummaryError;

/// Build an owned summary from line-oriented trace bytes.
pub const summarize = trace_summary_module.summarize;

/// Injected faults counted from one trace, and whether any had an effect.
pub const FaultCoverage = trace_summary_module.FaultCoverage;

/// Count injected faults in trace bytes without allocating.
pub const faultCoverage = trace_summary_module.faultCoverage;

/// Focused trace history selector: a node, disk operation, path, or fault.
pub const TraceFocus = @import("diagnosis.zig").Focus;
/// Write every event that names a focus.
pub const writeTraceHistory = @import("diagnosis.zig").writeHistory;
/// Write a bounded tail of a trace without empty scheduler wakes.
pub const writeTraceTail = @import("diagnosis.zig").writeTail;
/// The first event at which two traces differ.
pub const firstTraceDifference = @import("diagnosis.zig").firstDifference;

/// Crash injections, their eligibility, and their data and namespace effects.
pub const CrashEffects = trace_summary_module.CrashEffects;

/// Count crash injections and effects in trace bytes without allocating.
pub const crashEffects = trace_summary_module.crashEffects;

test "public roots hide internal wiring" {
    const public_api = @This();

    try std.testing.expect(!@hasDecl(public_api, "MessagePool"));
    try std.testing.expect(!@hasDecl(public_api, "NetworkFrame"));
    try std.testing.expect(!@hasDecl(public_api, "ByteEndpoint"));

    try std.testing.expect(!@hasDecl(public_api, "SimIo"));
    try std.testing.expect(!@hasDecl(public_api.Sim, "byteEndpoint"));
    try std.testing.expect(!@hasDecl(public_api.Sim, "byteEndpoints"));
    try std.testing.expect(!@hasField(public_api.Sim, "io_runtime"));
    try std.testing.expect(!@hasField(public_api.Sim, "process_supervisor"));

    try std.testing.expect(!@hasDecl(io_module, "Backend"));
    try std.testing.expect(!@hasDecl(io_module, "ProcessRuntime"));
    try std.testing.expect(!@hasDecl(io_module, "TaskRuntime"));
    try std.testing.expect(!@hasDecl(io_module, "TaskControl"));
    try std.testing.expect(!@hasDecl(io_module, "FutexWaitSet"));

    try std.testing.expect(!@hasDecl(network_module, "NetworkSimulation"));
    try std.testing.expect(!@hasDecl(network_module, "UnstableNetwork"));
    try std.testing.expect(!@hasDecl(network_module, "ProductionNetworkEntry"));
    try std.testing.expect(!@hasDecl(network_module, "initSimControl"));
    try std.testing.expect(!@hasDecl(network_module, "sendStreamBytesFromControl"));
}

test {
    _ = @import("disk/root.zig");
    _ = @import("decision.zig");
    _ = @import("testing.zig");
    _ = @import("record_format.zig");
    _ = @import("diagnosis.zig");
    _ = @import("env.zig");
    _ = @import("network/root.zig");
    _ = @import("run.zig");
    _ = @import("run_types.zig");
    _ = @import("scheduler.zig");
    _ = @import("seed.zig");
    _ = @import("tidy.zig");
    _ = @import("trace_summary.zig");
}

/// Stable failure identity and bounded semantic-group reduction.
/// Full failure identity: kind, error name, and check name.
pub const FailureFingerprint = @import("reduce.zig").FailureFingerprint;
/// Bounded reduction budget.
pub const ReductionOptions = @import("reduce.zig").Options;
/// Owned original and best reduced report.
pub const ReductionResult = @import("reduce.zig").Result;
/// Reduce a failing run's semantic decisions within a budget.
pub const reduceSimCase = @import("reduce.zig").reduceSimCase;
/// Reduce a retained capsule in a fresh process.
pub const reduceCapsule = @import("reduce.zig").reduceCapsule;

/// Where and under which identity `writeRunArtifacts` stores a report.
pub const ArtifactOptions = @import("artifact.zig").Options;
/// Write a report's trace, capsule, and manifest to a new directory.
pub const writeRunArtifacts = @import("artifact.zig").write;

/// Bounded unattended seed campaigns with deduplicated failure evidence.
pub const runCampaign = @import("campaign.zig").runCampaign;
pub const CampaignOptions = @import("campaign.zig").Options;
pub const CampaignArtifacts = @import("campaign.zig").Artifacts;
pub const CampaignSummary = @import("campaign.zig").Summary;
pub const CampaignStopReason = @import("campaign.zig").StopReason;
pub const CampaignFailure = @import("campaign.zig").DistinctFailure;
pub const CampaignCaseError = @import("campaign.zig").CaseError;
pub const CampaignCasePhase = @import("campaign.zig").CasePhase;
pub const CampaignReduction = @import("campaign.zig").Reduction;
pub const CampaignMetrics = @import("campaign.zig").Metrics;
pub const loadCampaignSummary = @import("campaign.zig").loadSummary;

/// Crash-point sweeps: one run per disk operation, crashing before it.
pub const sweepCrashPoints = @import("crash_points.zig").sweepCrashPoints;
pub const expectCrashPointsPass = @import("crash_points.zig").expectCrashPointsPass;
pub const CrashSweepOptions = @import("crash_points.zig").Options;
pub const CrashSweepResult = @import("crash_points.zig").Result;
pub const CrashEffectRequirement = @import("crash_points.zig").EffectRequirement;
/// Run attribute that records a sweep's crash point.
pub const crash_point_attribute = @import("run.zig").crash_point_attribute;
/// Run attribute that records a sweep's crash profile.
pub const crash_profile_attribute = @import("run.zig").crash_profile_attribute;
/// Run attribute that records the host whose storage domain a sweep crashes.
pub const crash_host_attribute = @import("run.zig").crash_host_attribute;

/// World-owned volatile state for one logical process, reopened on restart.
pub const ManagedProcess = @import("world.zig").ManagedProcess;

// ---------------------------------------------------------------------------
// Grouped namespaces (0.10). Prefer these over the flat names above, which
// remain as aliases until the first stabilization candidate.

/// One typed harness built from an app, scenario, checks, and default
/// simulation options; drives run, fuzz, replay, reduction, campaigns, and
/// crash-point sweeps. See `src/harness.zig`.
pub const Harness = @import("harness.zig").Harness;
/// `SimulateOptions.clocks`: independent per-host clocks.
pub const ClockOptions = @import("clocks.zig").Options;

/// Rerun, replay, and reduce from a downstream harness executable.
pub const cli = @import("cli.zig");

/// Reproduction inputs from the build: rerun seed, capsule path, and a
/// replay identity from the consumer's Git revision.
pub const repro = @import("repro.zig");

/// Disk capabilities, models, options, and errors.
pub const disk = struct {
    pub const Disk = disk_module.Disk;
    pub const Control = disk_module.DiskControl;
    pub const Sim = disk_module.SimDisk;
    pub const Real = disk_module.RealDisk;
    pub const Options = disk_module.DiskOptions;
    pub const FaultOptions = disk_module.DiskFaultOptions;
    pub const Error = disk_module.DiskError;
    pub const SemanticContract = disk_module.DiskSemanticContract;
    pub const semantic_contract = disk_module.disk_semantic_contract;
    pub const semantic_version = disk_module.disk_semantic_version;
};

/// Network topology, model, fault handles, and typed endpoints.
pub const net = struct {
    pub const NodeId = network_module.NodeId;
    pub const Error = network_module.NetworkError;
    pub const Control = network_module.AnyNetworkControl;
    pub const Options = network_module.SimNetworkOptions;
    /// How hosts map to storage domains: one per host, or shared.
    pub const StorageLayout = network_module.StorageLayout;
    pub const LossOptions = network_module.NetworkLossOptions;
    pub const LatencyOptions = network_module.NetworkLatencyOptions;
    pub const ClogOptions = network_module.NetworkClogOptions;
    pub const PartitionDynamicsOptions = network_module.NetworkPartitionDynamicsOptions;
    pub const Semantics = network_module.Semantics;
    pub const AddressModel = network_module.AddressModel;
    pub const TimingProfile = network_module.TimingProfile;
    pub const TcpOptions = network_module.TcpOptions;
    pub const UdpOptions = network_module.UdpOptions;
    pub const Fault = network_module.Fault;
    pub const FaultMode = network_module.FaultMode;
    pub const FaultKind = network_module.FaultKind;
    pub const FaultOptions = network_module.FaultOptions;
    pub const DegradeOptions = network_module.DegradeOptions;
    pub const Endpoint = network_module.Endpoint;
    pub const semantic_version = network_module.network_semantic_version;
    pub const hostIp4 = network_module.AnyNetworkControl.hostIp4;
    pub const hostIp6 = network_module.AnyNetworkControl.hostIp6;
};

/// Durable evidence: capsules, identities, replay, reduction, and artifacts.
pub const replay = struct {
    pub const Capsule = @import("replay.zig").Capsule;
    pub const Identity = @import("replay.zig").Identity;
    pub const run = run_module.replaySimCase;
    pub const reduce = @import("reduce.zig").reduceSimCase;
    pub const reduceCapsule = @import("reduce.zig").reduceCapsule;
    pub const ReductionOptions = @import("reduce.zig").Options;
    pub const ReductionResult = @import("reduce.zig").Result;
    pub const FailureFingerprint = @import("reduce.zig").FailureFingerprint;
    pub const ArtifactOptions = @import("artifact.zig").Options;
    pub const writeArtifacts = @import("artifact.zig").write;
};

/// Semantic decisions and their tapes.
pub const decision = struct {
    pub const Decision = decision_module.Decision;
    pub const Request = decision_module.Request;
    pub const Alternatives = decision_module.Alternatives;
    pub const Mode = decision_module.Mode;
    pub const Tape = decision_module.Tape;
    pub const Divergence = decision_module.Divergence;
    pub const DivergenceKind = decision_module.DivergenceKind;
    pub const Error = decision_module.Error;
    pub const format_version = decision_module.format_version;
};

/// Trace recording, fields, summaries, and fault coverage.
pub const trace = struct {
    pub const Recorder = env_module.Recorder;
    pub const Operation = env_module.Operation;
    pub const EventId = u64;
    pub const Field = @import("world.zig").TraceField;
    pub const Value = @import("world.zig").TraceValue;
    pub const field = @import("world.zig").traceField;
    pub const Error = run_module.TraceError;
    pub const Summary = trace_summary_module.Summary;
    pub const SummaryError = trace_summary_module.TraceSummaryError;
    pub const summarize = trace_summary_module.summarize;
    pub const FaultCoverage = trace_summary_module.FaultCoverage;
    pub const faultCoverage = trace_summary_module.faultCoverage;
    pub const markReached = trace_summary_module.markReached;
};

/// Unattended seed campaigns.
pub const campaign = struct {
    pub const run = @import("campaign.zig").runCampaign;
    pub const Options = @import("campaign.zig").Options;
    pub const Artifacts = @import("campaign.zig").Artifacts;
    pub const Summary = @import("campaign.zig").Summary;
    pub const StopReason = @import("campaign.zig").StopReason;
    pub const Failure = @import("campaign.zig").DistinctFailure;
    pub const CaseError = @import("campaign.zig").CaseError;
    pub const CasePhase = @import("campaign.zig").CasePhase;
    pub const ReachCount = @import("campaign.zig").ReachCount;
    pub const Reduction = @import("campaign.zig").Reduction;
    pub const Metrics = @import("campaign.zig").Metrics;
    pub const loadSummary = @import("campaign.zig").loadSummary;
};

/// Crash-point sweeps.
pub const crash = struct {
    pub const sweep = @import("crash_points.zig").sweepCrashPoints;
    pub const expectPass = @import("crash_points.zig").expectCrashPointsPass;
    pub const SweepOptions = @import("crash_points.zig").Options;
    pub const SweepResult = @import("crash_points.zig").Result;
    pub const point_attribute = @import("run.zig").crash_point_attribute;
    pub const profile_attribute = @import("run.zig").crash_profile_attribute;
    pub const host_attribute = @import("run.zig").crash_host_attribute;
};

/// Deterministic seed loops, bounded action histories and fuzz inputs.
pub const testing = struct {
    pub const Seeds = testing_module.Seeds;
    pub const Histories = @import("histories.zig").Histories;
    pub const fuzzDecisions = testing_module.fuzzDecisions;
};

/// Logical processes: the one control surface and managed ownership.
pub const process = struct {
    pub const Control = env_module.ProcessControl;
    pub const DynamicsOptions = env_module.ProcessDynamicsOptions;
    pub const Lifecycle = @import("world.zig").ProcessLifecycle;
    pub const Managed = @import("world.zig").ManagedProcess;
    /// A Zig function that `std.process.spawn` runs as a simulated child.
    pub const Program = io_module.Program;
    /// A signal that `Sim.signal` sends to simulated children.
    pub const Signal = io_module.Signal;
    /// The simulated children that `Sim.signal` selects.
    pub const SignalTarget = io_module.SignalTarget;
    /// Whether simulated child processes are available on this host.
    pub const supported = io_module.process_supported;
};

/// Allocation faults.
pub const alloc = struct {
    pub const FaultOptions = env_module.AllocationFaultOptions;
    pub const Stats = env_module.AllocationStats;
    pub const Control = env_module.AllocationControl;
};

/// Seeds and seed schedules.
pub const seed = struct {
    pub const Shard = seed_module.Shard;
    pub const DecisionPoint = seed_module.DecisionPoint;
    pub const Cutover = seed_module.SeedCutover;
    pub const Schedule = seed_module.SeedSchedule;
    pub const ScheduleError = seed_module.SeedScheduleError;
    pub const validateSchedule = seed_module.validateSeedSchedule;
    pub const ParseError = seed_module.SeedParseError;
    pub const parse = seed_module.parseSeed;
};

test "namespaces resolve every grouped declaration" {
    inline for (.{ disk, net, replay, decision, trace, campaign, crash, process, alloc, seed, testing }) |namespace| {
        inline for (comptime std.meta.declarations(namespace)) |name| {
            _ = @field(namespace, name);
        }
    }
}
