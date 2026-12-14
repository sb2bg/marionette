//! Deterministic simulation engine state.
//!
//! A `World` owns one fake clock, one scheduled PRNG, one trace log, and the
//! registered disk, network, I/O, and scheduler resources for a simulation.

const std = @import("std");
const record_format = @import("record_format.zig");

const allocation_module = @import("allocation.zig");
const clock_module = @import("clock.zig");
const clocks_module = @import("clocks.zig");
const decision_module = @import("decision.zig");
const disk_module = @import("disk/root.zig");
const env_module = @import("env.zig");
const io_module = @import("io/root.zig");
const network_module = @import("network/root.zig");
const process_module = @import("process.zig");
const scheduler_module = @import("scheduler.zig");
const seed_module = @import("seed.zig");

/// Errors returned while writing deterministic trace records.
pub const TraceError = error{
    /// The formatted trace payload is not a valid line-oriented trace event.
    InvalidTracePayload,
};

/// Errors returned while recording or exact-replaying semantic decisions.
pub const DecisionError = decision_module.Error;

/// One structured trace field written by `World.recordFields`.
pub const TraceField = struct {
    key: []const u8,
    value: TraceValue,
};

/// Replay-safe scalar trace value.
pub const TraceValue = union(enum) {
    /// Already-encoded stable value text. It is still validated before writing.
    literal: []const u8,
    /// User text encoded with Marionette percent escaping.
    text: []const u8,
    /// User text prefixed by a stable type name, such as `string:<text>`.
    typed_text: TypedText,
    int: i64,
    uint: u64,
    boolean: bool,
    float: f64,

    pub const TypedText = struct {
        type_name: []const u8,
        value: []const u8,
    };
};

/// Descriptive errors for harness-supplied time: a duration that is not a
/// whole number of ticks, and an advance past the clock's range.
pub const TimeError = error{ DurationNotTickAligned, ClockOverflow };

/// Build one structured trace field.
pub fn traceField(key: []const u8, value: TraceValue) TraceField {
    return .{ .key = key, .value = value };
}

// Compatibility aliases: process ownership lives in process.zig.
pub const ProcessLifecycle = process_module.ProcessLifecycle;
pub const ManagedProcess = process_module.ManagedProcess;
pub const ProcessSupervisor = process_module.ProcessSupervisor;

const TransactionCheckpoint = struct {
    trace_len: usize,
    event_index: u64,
    random: seed_module.RandomState,
    decisions: decision_module.Engine.Checkpoint,
};

/// Infallible observation seam used by the runner's out-of-process watchdog.
/// It mirrors committed trace prefixes and scheduler task boundaries into
/// shared memory without granting simulated code any host authority.
pub const ExecutionObserver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        trace: *const fn (*anyopaque, []const u8, u64, usize) void,
        task_start: *const fn (*anyopaque, u64) void,
        task_stop: *const fn (*anyopaque, u64) void,
    };

    fn publishTrace(self: ExecutionObserver, trace: []const u8, event_count: u64, replace_from: usize) void {
        self.vtable.trace(self.ptr, trace, event_count, replace_from);
    }

    fn taskStart(self: ExecutionObserver, task_id: u64) void {
        self.vtable.task_start(self.ptr, task_id);
    }

    fn taskStop(self: ExecutionObserver, task_id: u64) void {
        self.vtable.task_stop(self.ptr, task_id);
    }
};

/// Internal hooks shared by simulator components and white-box tests.
pub const internal = struct {
    pub fn ioRuntime(sim: World.Simulation) *io_module.internal.ProcessRuntime {
        return sim.ioRuntime();
    }

    pub fn transactionCheckpoint(world: *const World) TransactionCheckpoint {
        return world.transactionCheckpoint();
    }

    pub fn rollbackTransaction(world: *World, checkpoint: TransactionCheckpoint) void {
        world.rollbackTransaction(checkpoint);
    }

    pub fn hasExecutionObserver(world: *const World) bool {
        return world.execution_observer != null;
    }
};

fn allocationTraceRecord(ptr: *anyopaque, payload: []const u8) !void {
    const world: *World = @ptrCast(@alignCast(ptr));
    try world.recordPayload(payload);
}

fn allocationRandomIntLessThan(ptr: *anyopaque, less_than: u32) !u32 {
    const world: *World = @ptrCast(@alignCast(ptr));
    return try world.chooseIntLessThan("allocation.failure", u32, less_than);
}

/// The trace value of an empty string field (`key=%`). Escaping writes `%`
/// only as the start of a `%HH` triple, so a lone `%` cannot mean anything else.
pub const empty_trace_text = record_format.empty_text;

/// Write text as an unambiguous trace value fragment.
///
/// Spaces, `=`, `%`, backslash, control bytes, and non-ASCII bytes are encoded
/// as `%HH`. Empty bare text values are rejected because trace values must be
/// non-empty; typed text may pass `allow_empty = true` because the type prefix
/// keeps the final value non-empty.
pub fn writeEscapedTraceText(writer: anytype, bytes: []const u8, allow_empty: bool) TraceError!void {
    if (bytes.len == 0 and !allow_empty) return error.InvalidTracePayload;

    record_format.writeEscaped(writer, bytes) catch return error.InvalidTracePayload;
}

/// Container for deterministic simulation engine state.
///
/// `World` owns the fake clock, scheduled random stream, and trace log used by
/// simulation tests. Application code should usually receive `Env` rather than
/// `World` directly; `World` is the harness-owned engine.
pub const World = struct {
    /// Allocator used for the trace log.
    allocator: std.mem.Allocator,
    /// Fake clock advanced explicitly by the world.
    sim_clock: clock_module.SimClock,
    /// Scheduled pseudorandom state for reproducible choices.
    random: seed_module.RandomState,
    /// Globally ordered semantic decisions recorded or consumed by this world.
    decisions: decision_module.Engine,
    /// `Options.decision_source`.
    decision_source: ?DecisionSource = null,
    /// Byte trace compared by determinism tests.
    trace_log: std.ArrayList(u8),
    /// Next event index to write into the trace.
    event_index: u64,
    /// Whether this world has successfully constructed its simulation.
    simulation_created: bool,
    /// Whether the one-shot liveness transition has already run.
    liveness_transitioned: bool,
    /// Simulator resources owned by the world and torn down in reverse order.
    teardowns: std.ArrayList(Teardown),
    execution_observer: ?ExecutionObserver = null,
    /// First failure of an app-facing recording call. Recording never fails at
    /// the call site; the runner fails the run at its next boundary.
    recording_failure: ?anyerror = null,
    /// The most recent fired fault, so its effects can name it.
    last_fault: ?FaultRef = null,
    /// `SimulateOptions.strict_capabilities` for this simulation.
    strict_capabilities: bool = false,
    /// `SimulateOptions.unix_stream_buffer_bytes` for this simulation.
    unix_stream_buffer_bytes: usize = default_unix_stream_buffer_bytes,
    /// The simulation's storage domains, once created.
    storage_domains: ?*StorageDomains = null,
    /// Hosts in this simulation.
    host_count: usize = 1,
    /// Per-host clocks, created by clock options or the first clock fault.
    clock_model: ?clocks_module.Model = null,
    /// Timeouts armed on host clocks, reprojected by clock faults.
    armed_deadlines: clocks_module.DeadlineList = .{},
    /// First unmodeled operation touched under strict capabilities.
    unsupported_operation: ?[]const u8 = null,

    /// A fired fault's trace event and, when a decision chose it, that
    /// decision's tape index.
    pub const FaultRef = struct {
        event: u64,
        decision: ?u64,
    };

    /// Mark the event just recorded as a fired fault. `chosen` says whether
    /// the decision just made selected it.
    pub fn noteFault(self: *World, chosen: bool) void {
        if (self.event_index == 0) return;
        const position = self.decisions.position();
        self.last_fault = .{
            .event = self.event_index - 1,
            .decision = if (chosen and position > 0) position - 1 else null,
        };
    }

    /// Destructor signature for world-owned simulator resources.
    pub const TeardownFn = *const fn (*anyopaque, std.mem.Allocator) void;

    const Teardown = struct {
        ptr: *anyopaque,
        deinit: TeardownFn,
    };

    /// Configuration for a simulation world.
    pub const Options = struct {
        /// Initial seed for the world's random stream.
        seed: u64,
        /// Ordered seed cutovers. The borrowed slice must outlive the world.
        seed_schedule: seed_module.SeedSchedule = &.{},
        /// Initial simulated timestamp in nanoseconds.
        start_ns: clock_module.Timestamp = 0,
        /// Nanoseconds advanced by one world tick.
        tick_ns: clock_module.Duration = clock_module.default_tick_ns,
        /// Record a new decision tape or replay an existing borrowed tape.
        decisions: decision_module.Mode = .record,
        /// While recording, supplies each choice in place of the seeded
        /// random stream, such as from `std.testing.fuzz` input. The tape
        /// records the supplied values, so the run replays without it.
        decision_source: ?DecisionSource = null,
    };

    /// Supplies simulator choices: scheduling, faults, and application
    /// random draws. Values outside a choice's alternatives wrap into them.
    /// Invalid requests do not consume input. A source need not be rewindable,
    /// so abandon the case if recording fails after the callback runs.
    pub const DecisionSource = struct {
        ptr: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            /// A value for a scalar choice at `site_id`.
            scalar: *const fn (ptr: *anyopaque, site_id: []const u8, alternatives: decision_module.Alternatives) u64,
            /// Fills `buffer` for a byte choice at `site_id`.
            bytes: *const fn (ptr: *anyopaque, site_id: []const u8, buffer: []u8) void,
        };

        fn scalar(self: DecisionSource, site_id: []const u8, alternatives: decision_module.Alternatives) u64 {
            const value = self.vtable.scalar(self.ptr, site_id, alternatives);
            return switch (alternatives) {
                .any_u64, .bytes => value,
                .boolean => value & 1,
                .unsigned_less_than => |bounded| value % bounded.less_than,
            };
        }
    };

    pub const InitError = std.mem.Allocator.Error || seed_module.SeedScheduleError;

    /// Construct a world with deterministic time, randomness, and tracing.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!World {
        const random = try seed_module.RandomState.init(
            options.seed,
            options.seed_schedule,
            options.start_ns,
        );
        var world: World = .{
            .allocator = allocator,
            .sim_clock = .init(.{
                .start_ns = options.start_ns,
                .tick_ns = options.tick_ns,
            }),
            .random = random,
            .decisions = .init(allocator, options.decisions),
            .decision_source = options.decision_source,
            .trace_log = .empty,
            .event_index = 0,
            .simulation_created = false,
            .liveness_transitioned = false,
            .teardowns = .empty,
        };
        errdefer world.deinit();

        try world.trace_log.appendSlice(allocator, "marionette.trace format=text version=5\n");
        try world.recordInit(
            "world.init seed={} start_ns={} tick_ns={}",
            .{ options.seed, options.start_ns, options.tick_ns },
        );
        for (options.seed_schedule, 0..) |cutover, index| {
            try world.recordInit(
                "world.seed_cutover_config index={} at_ns={} microstep={} seed={}",
                .{ index, cutover.at.sim_time_ns, cutover.at.microstep, cutover.seed },
            );
        }

        return world;
    }

    /// Latch the first app-facing recording failure.
    pub fn latchRecordingFailure(self: *World, err: anyerror) void {
        if (self.recording_failure == null) self.recording_failure = err;
    }

    /// The first app-facing recording failure, if any.
    pub fn recordingFailure(self: *const World) ?anyerror {
        return self.recording_failure;
    }

    /// Record that application code touched an operation the simulator does
    /// not model. Under strict capabilities the runner then fails the run as
    /// `unsupported_operation`, whatever the application did with the error.
    pub fn noteUnmodeled(self: *World, comptime operation: []const u8, node: u64, incarnation: u64) void {
        self.recordFields("io.unmodeled", &.{
            traceField("operation", .{ .literal = operation }),
            traceField("node", .{ .uint = node }),
            traceField("incarnation", .{ .uint = incarnation }),
            traceField("strict", .{ .boolean = self.strict_capabilities }),
        }) catch |err| self.latchRecordingFailure(err);
        if (self.strict_capabilities and self.unsupported_operation == null) self.unsupported_operation = operation;
    }

    fn recordInit(self: *World, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        self.record(fmt, args) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidTracePayload => unreachable,
        };
    }

    /// Release memory owned by the world.
    pub fn deinit(self: *World) void {
        var index = self.teardowns.items.len;
        while (index > 0) {
            index -= 1;
            const teardown = self.teardowns.items[index];
            teardown.deinit(teardown.ptr, self.allocator);
        }
        self.teardowns.deinit(self.allocator);
        self.dropClockModel();
        self.trace_log.deinit(self.allocator);
        self.decisions.deinit();
        self.* = undefined;
    }

    /// Register a world-owned resource to tear down when the world exits.
    ///
    /// Simulator capabilities use this for stable storage that can be safely
    /// referenced by copied app/control bundles.
    pub fn registerTeardown(
        self: *World,
        ptr: *anyopaque,
        teardown_fn: TeardownFn,
    ) std.mem.Allocator.Error!void {
        try self.teardowns.append(self.allocator, .{
            .ptr = ptr,
            .deinit = teardown_fn,
        });
    }

    /// Attach the runner-owned watchdog observer and publish the trace prefix
    /// already produced by `World.init`.
    pub fn attachExecutionObserver(self: *World, observer: ExecutionObserver) void {
        self.execution_observer = observer;
        observer.publishTrace(self.traceBytes(), self.event_index, 0);
    }

    pub fn executionTaskStart(self: *World, task_id: u64) void {
        if (self.execution_observer) |observer| observer.taskStart(task_id);
    }

    pub fn executionTaskStop(self: *World, task_id: u64) void {
        if (self.execution_observer) |observer| observer.taskStop(task_id);
    }

    /// Tear down and unregister every resource added after `checkpoint`.
    ///
    /// Construction paths use this as a transaction rollback so a failed
    /// composition cannot leave stale world-owned pointers behind.
    fn rollbackTeardowns(self: *World, checkpoint: usize) void {
        std.debug.assert(checkpoint <= self.teardowns.items.len);
        var index = self.teardowns.items.len;
        while (index > checkpoint) {
            index -= 1;
            const teardown = self.teardowns.items[index];
            teardown.deinit(teardown.ptr, self.allocator);
        }
        self.teardowns.shrinkRetainingCapacity(checkpoint);
    }

    /// Static configuration for `World.simulate`, fixed for the life of
    /// the simulation. Runtime fault rates live on `SimControl` instead.
    /// Linux's default socket buffer size (`net.core.wmem_default`).
    pub const default_unix_stream_buffer_bytes: u32 = 212992;

    pub const SimulateOptions = struct {
        allocation: allocation_module.FaultOptions = .{},
        disk: disk_module.DiskOptions = .{},
        network: ?network_module.SimNetworkOptions = null,
        /// Stack size for scheduler-backed `std.Io` tasks. Raise this when a
        /// simulated SUT's call chains outgrow the default; stacks cost
        /// address space, not resident memory, on guard-page targets.
        task_stack_size: usize = scheduler_module.default_task_stack_size,
        /// Maximum seeded initial delay for scheduler-backed tasks, in
        /// nanoseconds. When nonzero, every spawned task draws a uniform
        /// delay in `[0, max]` from the world PRNG and becomes runnable
        /// only after that much virtual time, so seeds explore start
        /// orderings (for example connect-before-listen races) that the
        /// cooperative scheduler otherwise masks structurally. Zero (the
        /// default) consumes no randomness and emits no trace, leaving
        /// existing traces unchanged. Draws are trace-visible as
        /// `scheduler.start_jitter`.
        task_start_jitter_ns: u64 = 0,
        /// Whether a task fiber overflowing its guarded stack produces a
        /// targeted stderr diagnostic (task id, process, configured stack
        /// size, the `task_stack_size` fix) before the fault chains to the
        /// previously installed signal handler. Installs a process-global
        /// `SIGSEGV`/`SIGBUS` handler on first task spawn; embedders that
        /// own their signal dispositions should disable this. POSIX
        /// guard-page targets only; elsewhere it is inert.
        fiber_overflow_diagnostics: bool = true,
        /// Deterministic bound on scheduler work: task dispatches plus
        /// scheduler-driven clock advances. Exceeding it fails the run as
        /// `step_budget_exceeded` at the same step on every replay, so a
        /// yielding livelock keeps a complete, reducible decision tape.
        /// Code that never yields still needs the watchdog. Null (the
        /// default) leaves scheduling unbounded.
        step_budget: ?u64 = null,
        /// Bytes one direction of a Unix-domain stream holds before a write
        /// waits for the reader. A write takes what fits and returns that
        /// count; with no room it waits until the reader drains bytes or
        /// either side closes. The default is Linux's socket buffer size.
        unix_stream_buffer_bytes: u32 = default_unix_stream_buffer_bytes,
        /// Independent per-host clocks: offsets, drift, and timer delays.
        /// The default keeps every host on true simulated time.
        clocks: clocks_module.Options = .{},
        /// Fail the run as `unsupported_operation` when application code
        /// touches an operation the simulator does not model (symbolic and
        /// hard links, ownership, memory maps, datagram sockets, and Unix
        /// autobinding and descriptor passing), even if the application
        /// handles the error it returns. Off, the operation still fails as a host without the
        /// feature would and records `io.unmodeled`, so intentional
        /// feature-absence testing stays selectable.
        strict_capabilities: bool = false,

        /// Omit an unset step budget, the default capability mode, and the
        /// default Unix stream buffer so artifacts without them keep the
        /// earlier byte format. Parsing restores the defaults.
        pub fn jsonStringify(self: SimulateOptions, writer: anytype) !void {
            try writer.beginObject();
            inline for (@typeInfo(SimulateOptions).@"struct".field_names) |name| {
                const omit = (comptime std.mem.eql(u8, name, "step_budget")) and self.step_budget == null or
                    (comptime std.mem.eql(u8, name, "strict_capabilities")) and !self.strict_capabilities or
                    (comptime std.mem.eql(u8, name, "unix_stream_buffer_bytes")) and
                        self.unix_stream_buffer_bytes == default_unix_stream_buffer_bytes or
                    (comptime std.mem.eql(u8, name, "clocks")) and self.clocks.isDefault();
                if (!omit) {
                    try writer.objectField(name);
                    try writer.write(@field(self, name));
                }
            }
            try writer.endObject();
        }
    };

    /// The two views over one simulation: the app-facing `env` and the
    /// harness-facing `control`. Returned by `World.simulate`.
    pub const Simulation = struct {
        env: env_module.Env,
        control: env_module.SimControl,

        /// An environment whose `std.Io` is bound to one node's logical
        /// process, so handles and tasks are killed with that process.
        pub fn envForNode(self: Simulation, node: network_module.NodeId) !env_module.Env {
            var env = self.env;
            env.io_backend = try self.ioRuntime().io(node);
            env.disk = (try self.control.world.diskForHost(node)).disk();
            return env;
        }

        /// Open one typed simulated endpoint on `node`. Requires a
        /// configured network (`error.NetworkUnavailable` otherwise).
        /// `Payload` is copied by value, so a payload type that contains
        /// pointers or slices is a compile error; see `borrowedEndpoint`.
        pub fn endpoint(self: Simulation, comptime Payload: type, node: network_module.NodeId) !network_module.Endpoint(Payload) {
            comptime network_module.requireValuePayload(Payload);
            return try network_module.internal.endpointFromControl(Payload, self.control.network, node);
        }

        /// Open a typed endpoint whose payload borrows memory: the explicit
        /// opt-in for pointer and slice payloads. Referenced storage must
        /// remain valid and immutable for the simulation lifetime.
        pub fn borrowedEndpoint(self: Simulation, comptime Payload: type, node: network_module.NodeId) !network_module.Endpoint(Payload) {
            return try network_module.internal.endpointFromControl(Payload, self.control.network, node);
        }

        /// Open typed endpoints on `count` consecutive nodes starting at
        /// `first_node`.
        pub fn endpoints(
            self: Simulation,
            comptime Payload: type,
            comptime count: usize,
            first_node: network_module.NodeId,
        ) ![count]network_module.Endpoint(Payload) {
            var handles: [count]network_module.Endpoint(Payload) = undefined;
            for (&handles, 0..) |*endpoint_handle, index| {
                endpoint_handle.* = try self.endpoint(Payload, first_node + @as(network_module.NodeId, @intCast(index)));
            }
            return handles;
        }

        /// Own process state and routine kill/reopen callbacks. The initializer
        /// receives the revived node's Env and reopens surviving durable state.
        pub fn manageProcess(self: Simulation, comptime App: type, node: network_module.NodeId, comptime initialize: fn (env_module.Env) anyerror!App) !*ManagedProcess(App) {
            return self.processSupervisor().manageProcess(App, node, initialize);
        }

        /// Finish managed processes before the runner captures traces or checks
        /// resources. Explicitly registered lifecycles keep their default policy.
        pub fn finishManagedProcesses(self: Simulation) (std.mem.Allocator.Error || TraceError)!void {
            try self.processSupervisor().finishManagedProcesses();
        }

        /// Makes `programs` available to `std.process.spawn` on every node.
        /// `programs` must outlive the simulation.
        pub fn installPrograms(self: Simulation, programs: []const io_module.Program) void {
            for (self.ioRuntime().backends) |*backend| backend.programs = programs;
        }

        /// Sends `signal` to the simulated children on `node` that `target`
        /// selects. Fails with `error.ProcessNotFound` when it selects none.
        pub fn signal(
            self: Simulation,
            node: network_module.NodeId,
            target: io_module.SignalTarget,
            which: io_module.Signal,
        ) error{ InvalidNode, ProcessNotFound }!void {
            const backend = try self.ioRuntime().backendForNode(node);
            if (backend.signalChildren(target, which) == 0) return error.ProcessNotFound;
        }

        /// The bytes that simulated children on `node` wrote to inherited
        /// stdout and stderr.
        pub fn inheritedOutput(self: Simulation, node: network_module.NodeId) error{InvalidNode}![]const u8 {
            const backend = try self.ioRuntime().backendForNode(node);
            return backend.inherited_output.items;
        }

        /// Register lifecycle callbacks for one logical process.
        pub fn registerProcess(self: Simulation, node: network_module.NodeId, lifecycle: ProcessLifecycle) !void {
            try self.processSupervisor().registerProcess(node, lifecycle);
        }

        /// One-shot transition into liveness mode, following the VOPR
        /// `transition_to_liveness_mode` shape: zero every probabilistic
        /// simulator fault rate, restore links, clogs, and node state
        /// inside the core, bring killed core processes back up, and leave
        /// non-core failures permanent so a bounded run can prove the core
        /// makes progress.
        ///
        /// Every storage domain containing a core host restarts before core
        /// processes revive; domains outside the core stay crashed. Killed
        /// core processes rerun their registered lifecycle, or only revive
        /// their I/O without one; alive core processes keep their current
        /// incarnation. Core node ids are checked before any state changes,
        /// so a failed call leaves the transition unconsumed and retryable
        /// after the harness corrects it. Harness-owned deterministic
        /// faults stay in place: an armed `crashAfterOps` budget is not
        /// disarmed, and app-level `Env.buggify` rates are the app
        /// harness's own to zero.
        pub fn transitionToLiveness(self: Simulation, core: []const network_module.NodeId) !void {
            const world = self.control.world;
            // Misuse contract: the transition is one-shot; a second call
            // is a harness bug and asserts.
            std.debug.assert(!world.liveness_transitioned);

            // Preflight recoverable errors before consuming the one-shot
            // flag or touching any fault state, so a failed call leaves
            // the simulation unchanged and the transition retryable.
            const supervisor = self.processSupervisor();
            try supervisor.validateCore(core);
            try world.record("liveness.transition core_count={}", .{core.len});

            // Zero probabilistic rates first so no new fault schedules
            // while the core is restored.
            try supervisor.disableDynamics();
            try self.control.allocation.setFaults(.{});
            const storage = world.storage_domains.?;
            for (storage.disks) |disk| try disk.control().setFaults(.{});
            if (network_module.internal.processCountFromControl(self.control.network) != null) {
                try self.control.network.setLossiness(.{});
                try self.control.network.setClogs(.{});
                try self.control.network.setPartitionDynamics(.{});
                try self.control.network.restoreCoreLiveness(core);
            }

            for (storage.disks, 0..) |disk, domain| {
                if (!disk.crashed) continue;
                for (core) |host| {
                    if (storage.host_domain[host] != domain) continue;
                    try disk.control().restart();
                    break;
                }
            }
            try supervisor.reviveCore(core);
            world.liveness_transitioned = true;
        }

        fn processSupervisor(self: Simulation) *ProcessSupervisor {
            return @ptrCast(@alignCast(self.control.process.ptr));
        }

        fn ioRuntime(self: Simulation) *io_module.internal.ProcessRuntime {
            return self.processSupervisor().io_runtime;
        }
    };

    /// Build app and harness views over world-owned simulator resources.
    ///
    /// A world may construct one simulation. Failed construction rolls back
    /// registered resources and leaves the world available for another attempt.
    pub fn simulate(self: *World, options: SimulateOptions) !Simulation {
        if (self.simulation_created) return error.SimulationAlreadyCreated;
        try options.allocation.validate();

        const transaction_checkpoint = self.transactionCheckpoint();
        errdefer self.rollbackTransaction(transaction_checkpoint);

        if (options.unix_stream_buffer_bytes == 0) return error.InvalidUnixStreamBuffer;
        const clock_hosts = if (options.network) |network_options| @max(network_options.nodes, 1) else 1;
        try options.clocks.validate(clock_hosts);

        self.simulation_created = true;
        errdefer self.simulation_created = false;
        self.strict_capabilities = options.strict_capabilities;
        self.unix_stream_buffer_bytes = options.unix_stream_buffer_bytes;

        const teardown_checkpoint = self.teardowns.items.len;
        errdefer self.rollbackTeardowns(teardown_checkpoint);

        if (options.network) |network_options| {
            // Domain ids are NodeIds too. Reject invalid topologies before
            // allocating domains or casting a host index into that type.
            if (network_options.nodes == 0 or network_options.nodes > @as(usize, std.math.maxInt(network_module.NodeId)) + 1)
                return error.InvalidNode;
            try network_options.validateStorage();
        }
        const host_count = clock_hosts;
        self.host_count = host_count;
        if (!options.clocks.isDefault()) try self.initClockModel(options.clocks);
        errdefer self.dropClockModel();
        const storage = try StorageDomains.create(self, options, host_count);
        var storage_registered = false;
        errdefer if (!storage_registered) StorageDomains.destroyOpaque(storage, self.allocator);
        try self.registerTeardown(storage, StorageDomains.destroyOpaque);
        storage_registered = true;
        self.storage_domains = storage;
        errdefer self.storage_domains = null;
        const sim_disk = storage.diskForHost(0);

        const sim_allocation = try self.allocator.create(allocation_module.Authority);
        var sim_allocation_registered = false;
        errdefer if (!sim_allocation_registered) self.allocator.destroy(sim_allocation);

        sim_allocation.* = allocation_module.Authority.init(self.allocator, .{
            .faults = options.allocation,
            .trace = .{ .ptr = self, .record = allocationTraceRecord },
            .random = .{ .ptr = self, .int_less_than = allocationRandomIntLessThan },
        });

        try self.registerTeardown(sim_allocation, deinitAllocationAuthority);
        sim_allocation_registered = true;

        const network_control = if (options.network) |network_options|
            try network_module.internal.initSimControl(self, network_options)
        else
            network_module.AnyNetworkControl.unavailable();
        const process_count = network_module.internal.processCountFromControl(network_control) orelse 1;

        const sim_io = try self.allocator.create(io_module.internal.ProcessRuntime);
        var sim_io_registered = false;
        errdefer if (!sim_io_registered) self.allocator.destroy(sim_io);

        std.debug.assert(process_count == host_count);
        const host_disks = try self.allocator.alloc(disk_module.Disk, process_count);
        defer self.allocator.free(host_disks);
        for (host_disks, 0..) |*host_disk, host| host_disk.* = storage.diskForHost(host).disk();
        try sim_io.initDomains(self.allocator, self, host_disks, storage.host_domain, storage.disks.len, sim_disk.sectorSize());
        errdefer if (!sim_io_registered) sim_io.deinit();

        try self.registerTeardown(sim_io, io_module.internal.deinitProcessRuntimeOpaque);
        sim_io_registered = true;

        sim_io.attachNetworkControl(network_control);

        // The simulation gets a cooperative scheduler owned by the world,
        // so `Io.async`, `Io.concurrent`, and scheduler-backed waits (futex,
        // net, sleep) work out of the box without caller setup.
        const scheduler = try self.allocator.create(scheduler_module.TaskScheduler);
        var scheduler_registered = false;
        errdefer if (!scheduler_registered) self.allocator.destroy(scheduler);

        scheduler.* = scheduler_module.TaskScheduler.init(self.allocator, self);
        scheduler.task_stack_size = options.task_stack_size;
        scheduler.task_start_jitter_ns = options.task_start_jitter_ns;
        scheduler.overflow_diagnostics = options.fiber_overflow_diagnostics;
        scheduler.step_budget = options.step_budget;
        errdefer if (!scheduler_registered) scheduler.deinit();

        try self.registerTeardown(scheduler, scheduler_module.deinitTaskSchedulerOpaque);
        scheduler_registered = true;

        sim_io.attachFutexWaitSet(scheduler_module.futexWaitSet(scheduler));
        sim_io.attachTaskRuntime(scheduler_module.taskRuntime(scheduler));
        sim_io.attachProcessTaskControl(scheduler_module.processTaskControl(scheduler));
        network_module.internal.attachStreamWaitObserverFromControl(
            network_control,
            io_module.internal.streamWaitObserver(sim_io),
        );
        network_module.internal.attachSocketNotifierFromControl(
            network_control,
            io_module.internal.socketNotifier(sim_io),
        );
        for (storage.disks) |domain_disk| domain_disk.attachLatencyRuntime(scheduler_module.diskLatencyRuntime(scheduler));

        const base_env: env_module.Env = .{
            .io_backend = try sim_io.io(0),
            .memory = sim_allocation.allocator(),
            .disk = sim_disk.disk(),
            .trace = env_module.Recorder.fromWorld(self),
            .buggify_enabled = true,
        };

        const process_supervisor = try self.allocator.create(ProcessSupervisor);
        var process_supervisor_registered = false;
        errdefer if (!process_supervisor_registered) self.allocator.destroy(process_supervisor);

        process_supervisor.* = try ProcessSupervisor.init(self.allocator, self, base_env, sim_io);
        errdefer if (!process_supervisor_registered) process_supervisor.deinit();

        try self.registerTeardown(process_supervisor, deinitProcessSupervisorOpaque);
        process_supervisor_registered = true;

        storage.attachSupervisor(process_supervisor);

        const control: env_module.SimControl = .{
            .allocation = sim_allocation.control(),
            .disk = sim_disk.control(),
            .network = network_control,
            .process = process_supervisor.control(),
            .tasks = scheduler_module.taskControl(scheduler),
            .world = self,
        };
        scheduler.attachFaultEvolution(control.faultEvolution());

        return .{
            .env = base_env,
            .control = control,
        };
    }

    fn deinitAllocationAuthority(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const authority: *allocation_module.Authority = @ptrCast(@alignCast(ptr));
        allocator.destroy(authority);
    }

    fn deinitProcessSupervisorOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const process_supervisor: *ProcessSupervisor = @ptrCast(@alignCast(ptr));
        process_supervisor.deinit();
        allocator.destroy(process_supervisor);
    }

    /// Host storage domains: one simulated disk per domain, and the domain
    /// of every host. With a single domain the disk's trace is unchanged;
    /// with several, every disk event names its domain.
    pub const StorageDomains = struct {
        disks: []*disk_module.SimDisk,
        /// Index into `disks` for each host.
        host_domain: []usize,
        observers: []Observer,

        const Observer = struct {
            supervisor: ?*ProcessSupervisor = null,
            /// Null when one domain holds every host.
            domain: ?usize,
        };

        fn create(world: *World, options: SimulateOptions, host_count: usize) !*StorageDomains {
            const allocator = world.allocator;
            const host_domain = try allocator.alloc(usize, host_count);
            errdefer allocator.free(host_domain);
            // Domain ids are the lowest host in each domain, in host order.
            var ids: std.ArrayList(u16) = .empty;
            defer ids.deinit(allocator);
            for (host_domain, 0..) |*slot, host| {
                const id: u16 = if (options.network) |network_options| network_options.storageDomainOf(host) else 0;
                const index = std.mem.indexOfScalar(u16, ids.items, id) orelse index: {
                    try ids.append(allocator, id);
                    break :index ids.items.len - 1;
                };
                slot.* = index;
            }

            const self = try allocator.create(StorageDomains);
            errdefer allocator.destroy(self);
            const disks = try allocator.alloc(*disk_module.SimDisk, ids.items.len);
            errdefer allocator.free(disks);
            const observers = try allocator.alloc(Observer, ids.items.len);
            errdefer allocator.free(observers);
            var created: usize = 0;
            errdefer for (disks[0..created]) |disk| {
                disk.deinit();
                allocator.destroy(disk);
            };
            const several = ids.items.len > 1;
            for (ids.items, 0..) |id, index| {
                var hosts: u64 = 0;
                for (host_domain, 0..) |domain, host| {
                    if (domain == index and host < 64) hosts |= @as(u64, 1) << @intCast(host);
                }
                const disk = try allocator.create(disk_module.SimDisk);
                errdefer allocator.destroy(disk);
                disk.* = try disk_module.SimDisk.initDomain(world, options.disk, if (several) .{ .id = id, .hosts = hosts } else null);
                disks[index] = disk;
                observers[index] = .{ .domain = if (several) index else null };
                created += 1;
            }
            self.* = .{ .disks = disks, .host_domain = host_domain, .observers = observers };
            return self;
        }

        fn attachSupervisor(self: *StorageDomains, supervisor: *ProcessSupervisor) void {
            for (self.disks, self.observers) |disk, *observer| {
                observer.supervisor = supervisor;
                disk.setCrashObserver(.{ .ptr = observer, .prepare = prepare, .commit = commit });
            }
        }

        fn prepare(ptr: *anyopaque) disk_module.DiskError!void {
            const observer: *Observer = @ptrCast(@alignCast(ptr));
            try observer.supervisor.?.prepareDomainCrash(observer.domain);
        }

        fn commit(ptr: *anyopaque) void {
            const observer: *Observer = @ptrCast(@alignCast(ptr));
            observer.supervisor.?.commitDomainCrash(observer.domain);
        }

        pub fn diskForHost(self: *const StorageDomains, host: usize) *disk_module.SimDisk {
            return self.disks[self.host_domain[host]];
        }

        fn destroyOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *StorageDomains = @ptrCast(@alignCast(ptr));
            for (self.disks) |disk| {
                disk.deinit();
                allocator.destroy(disk);
            }
            allocator.free(self.disks);
            allocator.free(self.host_domain);
            allocator.free(self.observers);
            allocator.destroy(self);
        }
    };

    /// The storage domain disk of `host`.
    pub fn diskForHost(self: *const World, host: network_module.NodeId) error{InvalidNode}!*disk_module.SimDisk {
        const storage = self.storage_domains orelse return error.InvalidNode;
        if (host >= storage.host_domain.len) return error.InvalidNode;
        return storage.diskForHost(host);
    }

    /// Return the world's simulated clock.
    ///
    /// Application code should read time through `std.Io.Clock` over
    /// `Env.io()`. This is a low-level world authority for harnesses and
    /// simulator internals.
    pub fn clock(self: *World) *clock_module.SimClock {
        return &self.sim_clock;
    }

    /// Fill a buffer from the world's scheduled random stream.
    ///
    /// The trace stores a fixed-size digest rather than the payload itself.
    pub fn randomBytes(self: *World, buffer: []u8) !void {
        const checkpoint = self.transactionCheckpoint();
        errdefer self.rollbackTransaction(checkpoint);
        try self.prepareRandomDraw();
        const request = try self.decisions.request("io.random", self.now(), self.precedingEventIndex(), .{ .bytes = buffer.len });
        if (self.recordingSource()) |source|
            source.vtable.bytes(source.ptr, "io.random", buffer)
        else
            self.random.random().bytes(buffer);
        try self.decisions.chooseBytes(request, buffer);
        const digest = std.hash.Wyhash.hash(0, buffer);
        try self.recordFields("io.random", &.{
            traceField("len", .{ .uint = @intCast(buffer.len) }),
            traceField("digest", .{ .uint = digest }),
        });
        self.random.finishDraw();
    }

    /// Draw a traced `u64` from the world's seeded random stream using the
    /// legacy generic site id. Simulator components should use `chooseU64`
    /// with a stable semantic site id.
    pub fn randomU64(self: *World) !u64 {
        return self.chooseU64("world.random_u64");
    }

    /// Draw a traced boolean using the legacy generic site id.
    pub fn randomBool(self: *World) !bool {
        return self.chooseBool("world.random_bool");
    }

    /// Draw a traced unbiased integer using the legacy generic site id.
    pub fn randomIntLessThan(self: *World, comptime T: type, less_than: T) !T {
        return self.chooseIntLessThan("world.random_int_less_than", T, less_than);
    }

    /// Choose an unsigned scalar at a stable semantic site.
    pub fn chooseU64(self: *World, comptime site_id: []const u8) !u64 {
        return self.chooseScalar(u64, site_id, .any_u64);
    }

    pub fn chooseBool(self: *World, comptime site_id: []const u8) !bool {
        return (try self.chooseScalar(u64, site_id, .boolean)) != 0;
    }

    pub fn chooseIntLessThan(self: *World, comptime site_id: []const u8, comptime T: type, less_than: T) !T {
        const info = @typeInfo(T);
        if (info != .int or info.int.signedness != .unsigned or info.int.bits > 64)
            @compileError("decision choices require unsigned integers no wider than u64");
        if (less_than == 0) return error.InvalidDecisionRequest;
        return @intCast(try self.chooseScalar(T, site_id, .{ .unsigned_less_than = .{
            .bits = info.int.bits,
            .less_than = @intCast(less_than),
        } }));
    }

    fn chooseScalar(self: *World, comptime T: type, comptime site_id: []const u8, alternatives: decision_module.Alternatives) !u64 {
        const checkpoint = self.transactionCheckpoint();
        errdefer self.rollbackTransaction(checkpoint);
        try self.prepareRandomDraw();
        const request = try self.decisions.request(site_id, self.now(), self.precedingEventIndex(), alternatives);
        const generated: u64 = if (self.recordingSource()) |source| source.scalar(site_id, alternatives) else switch (alternatives) {
            .any_u64 => self.random.random().int(u64),
            .boolean => @intFromBool(self.random.random().boolean()),
            .unsigned_less_than => |bounded| @intCast(self.random.random().intRangeLessThan(T, 0, @intCast(bounded.less_than))),
            .bytes => unreachable,
        };
        const selected = try self.decisions.choose(request, generated);
        switch (alternatives) {
            .any_u64 => try self.record("world.random_u64 site=" ++ site_id ++ " value={}", .{selected}),
            .boolean => try self.record("world.random_bool site=" ++ site_id ++ " value={}", .{selected != 0}),
            .unsigned_less_than => |bounded| try self.record("world.random_int_less_than site=" ++ site_id ++ " type={s} less_than={} value={}", .{ @typeName(T), bounded.less_than, selected }),
            .bytes => unreachable,
        }
        self.random.finishDraw();
        return selected;
    }

    /// The decision source, while this world records a new tape.
    fn recordingSource(self: *const World) ?DecisionSource {
        if (self.decisions.mode != .record) return null;
        return self.decision_source;
    }

    /// A reducible harness action is enabled during exploration and controlled
    /// by its boolean tape entry during exact replay or reduction.
    pub fn actionEnabled(self: *World, comptime id: []const u8) !bool {
        const checkpoint = self.transactionCheckpoint();
        errdefer self.rollbackTransaction(checkpoint);
        const request = try self.decisions.request("action." ++ id, self.now(), self.precedingEventIndex(), .boolean);
        const enabled = (try self.decisions.choose(request, 1)) != 0;
        try self.recordFields("run.action", &.{
            traceField("id", .{ .text = id }),
            traceField("enabled", .{ .boolean = enabled }),
        });
        return enabled;
    }

    /// Borrow the complete recorded or supplied decision tape.
    pub fn decisionTape(self: *const World) []const decision_module.Decision {
        return self.decisions.entries();
    }

    /// Clone the decision tape so it remains valid after this world exits.
    pub fn cloneDecisionTape(
        self: *const World,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!decision_module.Tape {
        return decision_module.Tape.clone(allocator, self.decisionTape());
    }

    /// Return the first exact-replay mismatch, if replay has diverged.
    pub fn decisionDivergence(self: *const World) ?decision_module.Divergence {
        return self.decisions.divergence;
    }

    /// Verify that exact replay consumed every supplied decision.
    pub fn finishDecisionReplay(self: *World) decision_module.Error!void {
        try self.decisions.finishReplay();
    }

    fn precedingEventIndex(self: *const World) ?u64 {
        return if (self.event_index == 0) null else self.event_index - 1;
    }

    fn prepareRandomDraw(self: *World) (std.mem.Allocator.Error || TraceError)!void {
        self.random.syncTime(self.now());
        while (self.random.nextDueCutover()) |_| {
            const cutover = self.random.applyNextCutover();
            try self.record(
                "world.seed_cutover at_ns={} microstep={} applied_ns={} applied_microstep={} seed={}",
                .{
                    cutover.at.sim_time_ns,
                    cutover.at.microstep,
                    self.random.point.sim_time_ns,
                    self.random.point.microstep,
                    cutover.seed,
                },
            );
        }
    }

    /// Snapshot the trace and seeded-choice state for a larger simulator
    /// transaction. Callers that perform several traced choices before one
    /// externally visible commit use this to make the entire sequence
    /// retryable after trace or allocator failure.
    fn transactionCheckpoint(self: *const World) TransactionCheckpoint {
        return .{
            .trace_len = self.trace_log.items.len,
            .event_index = self.event_index,
            .random = self.random,
            .decisions = self.decisions.checkpoint(),
        };
    }

    /// Roll back a checkpoint created by `transactionCheckpoint`.
    fn rollbackTransaction(self: *World, checkpoint: TransactionCheckpoint) void {
        std.debug.assert(checkpoint.trace_len <= self.trace_log.items.len);
        self.trace_log.shrinkRetainingCapacity(checkpoint.trace_len);
        self.event_index = checkpoint.event_index;
        self.random = checkpoint.random;
        self.decisions.rollback(checkpoint.decisions);
        self.publishExecutionTrace(checkpoint.trace_len);
    }

    /// Advance the world by one simulation tick.
    pub fn tick(self: *World) !void {
        try self.validateAdvance(self.clock().tick_ns);
        const now_before = self.now();
        errdefer self.sim_clock.now_ns = now_before;
        self.sim_clock.tick();
        try self.record("world.tick now_ns={}", .{self.now()});
    }

    /// Advance the world by a duration measured in nanoseconds.
    ///
    /// `duration_ns` must be an exact multiple of the world's tick size
    /// (`error.DurationNotTickAligned`) and must not move the clock past its
    /// range (`error.ClockOverflow`).
    pub fn runFor(self: *World, duration_ns: clock_module.Duration) !void {
        try self.validateAdvance(duration_ns);
        const start_ns = self.now();
        errdefer self.sim_clock.now_ns = start_ns;
        self.sim_clock.runFor(duration_ns);
        try self.record(
            "world.run_for start_ns={} duration_ns={} end_ns={}",
            .{ start_ns, duration_ns, self.now() },
        );
    }

    /// Check a harness-supplied clock advance before any state changes.
    pub fn validateAdvance(self: *const World, duration_ns: clock_module.Duration) TimeError!void {
        if (duration_ns % self.sim_clock.tick_ns != 0) return error.DurationNotTickAligned;
        if (std.math.maxInt(clock_module.Timestamp) - self.now() < duration_ns) return error.ClockOverflow;
    }

    /// Return the world's current simulated timestamp in nanoseconds.
    /// Create the clock model: every host on true time, then fixed and
    /// seeded offsets and drift.
    fn initClockModel(self: *World, options: clocks_module.Options) !void {
        std.debug.assert(self.clock_model == null);
        const hosts = try self.allocator.alloc(clocks_module.Model.State, self.host_count);
        const now_ns = self.now();
        for (hosts) |*state| state.* = .{ .anchor_true = now_ns, .anchor_scaled = @as(i128, now_ns) * clocks_module.ppm_scale, .drift_ppm = 0 };
        self.clock_model = .{ .hosts = hosts, .max_timer_delay_ns = options.max_timer_delay_ns };
        errdefer self.dropClockModel();
        for (hosts, 0..) |*state, host| {
            var settings: clocks_module.Host = if (host < options.hosts.len) options.hosts[host] else .{};
            if (host >= options.hosts.len) {
                if (options.max_offset_ns != 0) {
                    // Validation bounds the span by maxInt(i64), so this fits.
                    const span = options.max_offset_ns;
                    const draw = try self.chooseIntLessThan("clock.offset", u64, span * 2 + 1);
                    settings.offset_ns = @intCast(@as(i128, draw) - span);
                }
                if (options.max_drift_ppm != 0) {
                    const draw = try self.chooseIntLessThan("clock.drift", u32, options.max_drift_ppm * 2 + 1);
                    settings.drift_ppm = @intCast(@as(i64, draw) - options.max_drift_ppm);
                }
            }
            state.anchor_scaled += @as(i128, settings.offset_ns) * clocks_module.ppm_scale;
            state.drift_ppm = settings.drift_ppm;
            if (settings.offset_ns != 0 or settings.drift_ppm != 0) {
                try self.record("clock.host host={} offset_ns={} drift_ppm={}", .{ host, settings.offset_ns, settings.drift_ppm });
            }
        }
    }

    fn dropClockModel(self: *World) void {
        if (self.clock_model) |*model| model.deinit(self.allocator);
        self.clock_model = null;
    }

    /// The clock model, created with every host on true time on first use.
    pub fn clockModel(self: *World) !*clocks_module.Model {
        if (self.clock_model == null) try self.initClockModel(.{});
        return &self.clock_model.?;
    }

    /// What `clock` reads on `host` now.
    pub fn hostClockNow(self: *const World, host: usize, which: std.Io.Clock) i128 {
        const model = self.clock_model orelse return self.now();
        return model.hosts[host].read(which, self.now());
    }

    /// One wall clock per storage domain, chosen by its lowest host ID.
    /// The disk model stores unsigned nanoseconds, even for negative offsets.
    pub fn storageTimestamp(self: *const World, domain: ?u16) u64 {
        const wall = self.hostClockNow(domain orelse 0, .real);
        return @intCast(std.math.clamp(wall, 0, std.math.maxInt(u64)));
    }

    /// Arm `timeout` (not `.none`, on a supported clock) on `host`'s clocks
    /// and register it, so clock faults reproject it until `disarmDeadline`.
    /// Keep even an unreachable deadline armed. A later change of rate or
    /// a wall-clock jump can bring it back into range.
    pub fn armDeadline(self: *World, deadline: *clocks_module.Deadline, task: ?u64, host: usize, timeout: std.Io.Timeout) void {
        const base = clocks_module.baseClock(timeout);
        const now_ns = self.now();
        const target: i128 = switch (timeout) {
            .none => unreachable,
            .duration => |duration| self.hostClockNow(host, base) + duration.raw.nanoseconds,
            .deadline => |at| at.raw.nanoseconds,
        };
        const due = if (self.clock_model) |model|
            model.hosts[host].trueTimeAt(base, target, now_ns)
        else
            std.math.cast(u64, @max(target, 0));
        deadline.* = .{ .host = host, .base = base, .target = target, .due = due };
        if (due == null or due.? > now_ns) deadline.delay = self.timerDelay();
        deadline.task = task;
        self.armed_deadlines.arm(deadline);
    }

    /// Disarm the deadlines on a retired task's discarded stack.
    pub fn disarmTaskDeadlines(self: *World, task: u64) void {
        self.armed_deadlines.disarmTask(task);
    }

    pub fn disarmDeadline(self: *World, deadline: *clocks_module.Deadline) void {
        self.armed_deadlines.disarm(deadline);
    }

    /// Reproject every armed deadline after a clock fault.
    pub fn refreshDeadlines(self: *World) void {
        const model = &(self.clock_model orelse return);
        self.armed_deadlines.refresh(model, self.now());
    }

    /// A drawn timer delay, or zero.
    pub fn timerDelay(self: *World) u64 {
        const model = self.clock_model orelse return 0;
        if (model.max_timer_delay_ns == 0) return 0;
        const draw = if (model.max_timer_delay_ns == std.math.maxInt(u64))
            self.chooseU64("clock.timer_delay")
        else
            self.chooseIntLessThan("clock.timer_delay", u64, model.max_timer_delay_ns + 1);
        return draw catch |err| {
            self.latchRecordingFailure(err);
            return 0;
        };
    }

    pub fn now(self: *const World) clock_module.Timestamp {
        return self.sim_clock.now();
    }

    /// Append one line to the world's trace.
    ///
    /// The format string should not include a trailing newline; `record`
    /// adds one so trace records stay line-oriented and comparable.
    pub fn record(self: *World, comptime fmt: []const u8, args: anytype) (std.mem.Allocator.Error || TraceError)!void {
        const start_len = self.trace_log.items.len;
        errdefer {
            self.trace_log.shrinkRetainingCapacity(start_len);
            self.publishExecutionTrace(start_len);
        }

        try self.trace_log.print(self.allocator, "event={} ", .{self.event_index});
        const payload_start = self.trace_log.items.len;
        // Literal grammar, nonempty escaped strings, and ordinary scalars
        // establish validity without reparsing the trace. Keep the full check
        // for empty strings, custom formatters, and unfamiliar specifiers.
        try record_format.appendRecord(&self.trace_log, self.allocator, fmt, args);
        if (!record_format.payloadKnownValid(fmt, args) and !isValidTracePayload(self.trace_log.items[payload_start..])) {
            return error.InvalidTracePayload;
        }
        try self.trace_log.append(self.allocator, '\n');
        self.event_index += 1;
        self.publishExecutionTrace(start_len);
    }

    /// Append two trace records as one transaction. If either record fails,
    /// neither remains visible and the next event index is restored.
    pub fn recordPair(
        self: *World,
        comptime first_fmt: []const u8,
        first_args: anytype,
        comptime second_fmt: []const u8,
        second_args: anytype,
    ) (std.mem.Allocator.Error || TraceError)!void {
        const start_len = self.trace_log.items.len;
        const start_event_index = self.event_index;
        errdefer {
            self.trace_log.shrinkRetainingCapacity(start_len);
            self.event_index = start_event_index;
            self.publishExecutionTrace(start_len);
        }

        try self.record(first_fmt, first_args);
        try self.record(second_fmt, second_args);
    }

    /// Append one preformatted line to the world's trace.
    ///
    /// This is for type-erased callbacks that cannot take a comptime format
    /// string. The payload still uses the same trace validation as `record`.
    pub fn recordPayload(self: *World, payload: []const u8) (std.mem.Allocator.Error || TraceError)!void {
        const start_len = self.trace_log.items.len;
        errdefer {
            self.trace_log.shrinkRetainingCapacity(start_len);
            self.publishExecutionTrace(start_len);
        }

        if (!isValidTracePayload(payload)) return error.InvalidTracePayload;
        try self.trace_log.print(self.allocator, "event={} ", .{self.event_index});
        try self.trace_log.appendSlice(self.allocator, payload);
        try self.trace_log.append(self.allocator, '\n');
        self.event_index += 1;
        self.publishExecutionTrace(start_len);
    }

    /// Append one event with structured fields.
    ///
    /// Text values are percent-encoded so caller-provided strings can appear in
    /// traces without breaking the line-oriented parser.
    pub fn recordFields(
        self: *World,
        name: []const u8,
        fields: []const TraceField,
    ) (std.mem.Allocator.Error || TraceError)!void {
        const start_len = self.trace_log.items.len;
        errdefer {
            self.trace_log.shrinkRetainingCapacity(start_len);
            self.publishExecutionTrace(start_len);
        }

        if (!isValidTraceName(name)) return error.InvalidTracePayload;

        try self.trace_log.print(self.allocator, "event={} {s}", .{ self.event_index, name });
        for (fields) |field| {
            if (!isValidTraceKey(field.key)) return error.InvalidTracePayload;

            try self.trace_log.print(self.allocator, " {s}=", .{field.key});
            try self.writeTraceValue(field.value);
        }
        try self.trace_log.append(self.allocator, '\n');
        self.event_index += 1;
        self.publishExecutionTrace(start_len);
    }

    /// Return the trace bytes recorded so far.
    ///
    /// The returned slice is invalidated by later trace writes.
    pub fn traceBytes(self: *const World) []const u8 {
        return self.trace_log.items;
    }

    /// Return the index that will be assigned to the next trace event.
    pub fn nextEventIndex(self: *const World) u64 {
        return self.event_index;
    }

    fn publishExecutionTrace(self: *World, replace_from: usize) void {
        if (self.execution_observer) |observer| {
            observer.publishTrace(self.traceBytes(), self.event_index, replace_from);
        }
    }

    fn writeTraceValue(self: *World, value: TraceValue) (std.mem.Allocator.Error || TraceError)!void {
        switch (value) {
            .literal => |literal| {
                if (!isValidTraceValue(literal)) return error.InvalidTracePayload;
                try self.trace_log.appendSlice(self.allocator, literal);
            },
            .text => |text| if (text.len == 0)
                try self.trace_log.appendSlice(self.allocator, empty_trace_text)
            else
                try self.appendEscapedTraceText(text, false),
            .typed_text => |typed| {
                if (!isValidTraceValue(typed.type_name)) return error.InvalidTracePayload;
                try self.trace_log.print(self.allocator, "{s}:", .{typed.type_name});
                try self.appendEscapedTraceText(typed.value, true);
            },
            .int => |int| try self.trace_log.print(self.allocator, "{}", .{int}),
            .uint => |uint| try self.trace_log.print(self.allocator, "{}", .{uint}),
            .boolean => |boolean| try self.trace_log.print(self.allocator, "{}", .{boolean}),
            .float => |float| try self.trace_log.print(self.allocator, "{d}", .{float}),
        }
    }

    fn appendEscapedTraceText(
        self: *World,
        bytes: []const u8,
        allow_empty: bool,
    ) (std.mem.Allocator.Error || TraceError)!void {
        if (bytes.len == 0 and !allow_empty) return error.InvalidTracePayload;

        try record_format.appendEscaped(&self.trace_log, self.allocator, bytes);
    }
};

pub fn isValidTracePayload(payload: []const u8) bool {
    if (payload.len == 0) return false;
    if (payload[0] == ' ' or payload[payload.len - 1] == ' ') return false;

    var fields = std.mem.splitScalar(u8, payload, ' ');
    const name = fields.next() orelse return false;
    if (!isValidTraceName(name)) return false;

    while (fields.next()) |field| {
        if (field.len == 0) return false;

        const equals_index = std.mem.indexOfScalar(u8, field, '=') orelse return false;
        if (std.mem.indexOfScalar(u8, field[equals_index + 1 ..], '=') != null) return false;

        const key = field[0..equals_index];
        const value = field[equals_index + 1 ..];
        if (!isValidTraceKey(key) or !isValidTraceValue(value)) return false;
    }

    return true;
}

fn isValidTraceName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |char| {
        switch (char) {
            'a'...'z', '0'...'9', '_', '.' => {},
            else => return false,
        }
    }
    return true;
}

fn isValidTraceKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |char| {
        switch (char) {
            'a'...'z', '0'...'9', '_' => {},
            else => return false,
        }
    }
    return true;
}

fn isValidTraceValue(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |char| {
        switch (char) {
            ' ', '=', '\n', '\r', '\t', '\\' => return false,
            else => {},
        }
    }
    return true;
}

test "world: trace payload validation rejects ambiguous fields" {
    try std.testing.expect(isValidTracePayload("request.accepted id=42"));
    try std.testing.expect(isValidTracePayload("buggify hook=drop_packet rate=20/100 roll=73 fired=false"));

    try std.testing.expect(!isValidTracePayload("request accepted id=42"));
    try std.testing.expect(!isValidTracePayload("request.accepted message=hello world"));
    try std.testing.expect(!isValidTracePayload("request.accepted message=a=b"));
    try std.testing.expect(!isValidTracePayload("request.accepted message=line\nbreak"));
    try std.testing.expect(!isValidTracePayload("request.accepted path=C:\\tmp"));
}

fn simulateAllocationFailureSweep(allocator: std.mem.Allocator) !void {
    var world = try World.init(allocator, .{ .seed = 0xA110C });
    defer world.deinit();

    _ = try world.simulate(.{
        .network = .{
            .nodes = 2,
            .path_capacity = 4,
        },
    });
}

test "world: simulate rolls back teardown registrations on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        simulateAllocationFailureSweep,
        .{},
    );
}

test "world: failed simulation construction leaves the world retryable" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x51A });
    defer world.deinit();

    const teardown_checkpoint = world.teardowns.items.len;
    const trace_checkpoint = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(trace_checkpoint);
    const event_checkpoint = world.nextEventIndex();
    try std.testing.expectError(
        error.InvalidNode,
        world.simulate(.{ .network = .{ .nodes = 0 } }),
    );
    try std.testing.expectEqual(teardown_checkpoint, world.teardowns.items.len);
    try std.testing.expect(!world.simulation_created);
    try std.testing.expectEqualStrings(trace_checkpoint, world.traceBytes());
    try std.testing.expectEqual(event_checkpoint, world.nextEventIndex());

    _ = try world.simulate(.{});
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, world.traceBytes(), " disk.model "),
    );
    const before_teardown_count = world.teardowns.items.len;
    const before_now = world.now();
    var expected_random = world.random;

    try std.testing.expectError(error.SimulationAlreadyCreated, world.simulate(.{}));
    try std.testing.expectEqual(before_teardown_count, world.teardowns.items.len);
    try std.testing.expectEqual(before_now, world.now());
    try std.testing.expectEqual(
        expected_random.random().int(u64),
        world.random.random().int(u64),
    );
}

test "world: owns scheduled random and simulated clock" {
    var a = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer a.deinit();
    var b = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer b.deinit();

    try a.tick();
    try b.tick();

    try std.testing.expectEqual(@as(clock_module.Timestamp, 10), a.now());
    try std.testing.expectEqual(a.now(), b.now());

    for (0..128) |_| {
        try std.testing.expectEqual(try a.randomU64(), try b.randomU64());
    }
}

test "world: rejects unordered seed schedules" {
    try std.testing.expectError(error.InvalidSeedSchedule, World.init(std.testing.allocator, .{
        .seed = 0,
        .seed_schedule = &.{
            .{ .at = .{ .sim_time_ns = 10 }, .seed = 1 },
            .{ .at = .{ .sim_time_ns = 5 }, .seed = 2 },
        },
    }));
}

test "world: seed cutover at time applies before the next draw" {
    var scheduled = try World.init(std.testing.allocator, .{
        .seed = 1,
        .seed_schedule = &.{
            .{ .at = .{ .sim_time_ns = 10 }, .seed = 2 },
        },
    });
    defer scheduled.deinit();
    var expected = try World.init(std.testing.allocator, .{
        .seed = 2,
        .start_ns = 10,
    });
    defer expected.deinit();

    try scheduled.runFor(10);
    try std.testing.expectEqual(try expected.randomU64(), try scheduled.randomU64());
    try std.testing.expect(std.mem.indexOf(
        u8,
        scheduled.traceBytes(),
        "world.seed_cutover at_ns=10 microstep=0 applied_ns=10 applied_microstep=0 seed=2",
    ) != null);
}

test "world: seed cutover microstep selects an exact draw" {
    var scheduled = try World.init(std.testing.allocator, .{
        .seed = 1,
        .seed_schedule = &.{
            .{ .at = .{ .sim_time_ns = 0, .microstep = 1 }, .seed = 2 },
        },
    });
    defer scheduled.deinit();
    var before = try World.init(std.testing.allocator, .{ .seed = 1 });
    defer before.deinit();
    var after = try World.init(std.testing.allocator, .{ .seed = 2 });
    defer after.deinit();

    try std.testing.expectEqual(try before.randomU64(), try scheduled.randomU64());
    try std.testing.expectEqual(try after.randomU64(), try scheduled.randomU64());
}

test "world: runFor advances whole simulated ticks" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0, .tick_ns = 3 });
    defer world.deinit();

    try world.runFor(12);

    try std.testing.expectEqual(@as(clock_module.Timestamp, 12), world.now());
}

test "world: trace records deterministic actions" {
    var world = try World.init(std.testing.allocator, .{
        .seed = 0xC0FFEE,
        .start_ns = 5,
        .tick_ns = 2,
    });
    defer world.deinit();

    try world.tick();
    try world.runFor(4);
    try world.record("service.allowed request_id={}", .{7});

    try std.testing.expectEqualStrings(
        \\marionette.trace format=text version=5
        \\event=0 world.init seed=12648430 start_ns=5 tick_ns=2
        \\event=1 world.tick now_ns=7
        \\event=2 world.run_for start_ns=7 duration_ns=4 end_ns=11
        \\event=3 service.allowed request_id=7
        \\
    , world.traceBytes());
}

test "world: same seed and actions produce identical traces" {
    var a = try World.init(std.testing.allocator, .{ .seed = 42, .tick_ns = 10 });
    defer a.deinit();
    var b = try World.init(std.testing.allocator, .{ .seed = 42, .tick_ns = 10 });
    defer b.deinit();

    try a.tick();
    try b.tick();

    _ = try a.randomU64();
    _ = try b.randomU64();

    try a.record("service.count value={}", .{3});
    try b.record("service.count value={}", .{3});

    try std.testing.expectEqualStrings(a.traceBytes(), b.traceBytes());
}

test "world: randomIntLessThan records unbiased bounded draws" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    for (0..128) |_| {
        const value = try world.randomIntLessThan(u64, 1_000_000);
        try std.testing.expect(value < 1_000_000);
    }
}

test "world: semantic choices record logical time microsteps and causal events" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99, .start_ns = 7 });
    defer world.deinit();

    _ = try world.chooseIntLessThan("scheduler.select", usize, 3);
    _ = try world.chooseBool("network.drop");
    try world.tick();
    _ = try world.chooseU64("disk.latency");

    const tape = world.decisionTape();
    try std.testing.expectEqual(@as(usize, 3), tape.len);
    try std.testing.expectEqualStrings("scheduler.select", tape[0].site_id);
    try std.testing.expectEqual(@as(u64, 7), tape[0].logical_time_ns);
    try std.testing.expectEqual(@as(u64, 0), tape[0].microstep);
    try std.testing.expectEqual(@as(?u64, 0), tape[0].preceding_event_index);
    try std.testing.expectEqual(@as(u64, 1), tape[1].microstep);
    try std.testing.expectEqual(@as(u64, 0), tape[2].microstep);
    try std.testing.expectEqual(@as(?u64, 3), tape[2].preceding_event_index);
}

test "world: exact replay returns tape values independently of the new seed" {
    var recording = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer recording.deinit();
    const selected_index = try recording.chooseIntLessThan("scheduler.select", usize, 7);
    const selected_bool = try recording.chooseBool("network.drop");

    var replaying = try World.init(std.testing.allocator, .{
        .seed = 0xDEADBEEF,
        .decisions = .{ .replay = recording.decisionTape() },
    });
    defer replaying.deinit();
    try std.testing.expectEqual(
        selected_index,
        try replaying.chooseIntLessThan("scheduler.select", usize, 7),
    );
    try std.testing.expectEqual(selected_bool, try replaying.chooseBool("network.drop"));
    try replaying.finishDecisionReplay();
}

test "world: exact replay reports the first semantic site divergence" {
    const tape = [_]decision_module.Decision{.{
        .site_id = "scheduler.select",
        .logical_time_ns = 0,
        .microstep = 0,
        .preceding_event_index = 0,
        .alternatives = .{ .unsigned_less_than = .{ .bits = @bitSizeOf(usize), .less_than = 3 } },
        .selected = 1,
    }};
    var world = try World.init(std.testing.allocator, .{
        .seed = 0,
        .decisions = .{ .replay = &tape },
    });
    defer world.deinit();

    try std.testing.expectError(
        error.DecisionReplayDiverged,
        world.chooseIntLessThan("scheduler.wake", usize, 3),
    );
    const divergence = world.decisionDivergence().?;
    try std.testing.expectEqual(decision_module.DivergenceKind.site_mismatch, divergence.kind);
    try std.testing.expectEqualStrings("scheduler.select", divergence.expected.?.site_id);
    try std.testing.expectEqualStrings("scheduler.wake", divergence.actual.?.site_id);
    try std.testing.expectEqual(@as(?u64, 0), divergence.actual.?.preceding_event_index);
}

const TracedChoice = enum { integer, boolean, bounded, bytes };

fn drawTracedChoice(world: *World, choice: TracedChoice) !u64 {
    return switch (choice) {
        .integer => try world.randomU64(),
        .boolean => @intFromBool(try world.randomBool()),
        .bounded => try world.randomIntLessThan(u64, 1_000_000),
        .bytes => blk: {
            var buffer: [32]u8 = undefined;
            try world.randomBytes(&buffer);
            break :blk std.hash.Wyhash.hash(0, &buffer);
        },
    };
}

fn fillTraceCapacity(world: *World) !void {
    try world.trace_log.appendNTimes(
        world.allocator,
        0,
        world.trace_log.capacity - world.trace_log.items.len,
    );
}

test "world: trace allocation failure rolls back random draws and cutovers" {
    const options = World.Options{
        .seed = 0xA110C,
        .seed_schedule = &.{
            .{ .at = .{ .sim_time_ns = 0 }, .seed = 0xC070FF },
        },
    };
    for (std.enums.values(TracedChoice)) |choice| {
        var expected = try World.init(std.testing.allocator, options);
        defer expected.deinit();
        const expected_value = try drawTracedChoice(&expected, choice);

        var world = try World.init(std.testing.allocator, options);
        defer world.deinit();
        try fillTraceCapacity(&world);

        // Buffer growth may resize in place with Zig 0.17's testing allocator.
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
        world.allocator = failing.allocator();
        try std.testing.expectError(error.OutOfMemory, drawTracedChoice(&world, choice));
        world.allocator = std.testing.allocator;

        try std.testing.expectEqual(@as(usize, 0), world.decisionTape().len);
        try std.testing.expectEqual(expected_value, try drawTracedChoice(&world, choice));
        try std.testing.expectEqual(@as(usize, 1), world.decisionTape().len);
    }
}

test "world: recordPair rolls back both records when the second allocation fails" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xA70C });
    defer world.deinit();

    // Leave room for the short first record while forcing the much larger
    // second record to grow the trace buffer.
    const first_record_room = 32;
    try world.trace_log.appendNTimes(
        world.allocator,
        0,
        world.trace_log.capacity - world.trace_log.items.len - first_record_room,
    );
    const trace_before = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(trace_before);
    const event_before = world.nextEventIndex();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    world.allocator = failing.allocator();
    try std.testing.expectError(
        error.OutOfMemory,
        world.recordPair("first", .{}, "second payload={s}", .{@as([1024]u8, @splat('x'))}),
    );
    world.allocator = std.testing.allocator;

    try std.testing.expectEqualStrings(trace_before, world.traceBytes());
    try std.testing.expectEqual(event_before, world.nextEventIndex());
    try world.record("retry", .{});
    try std.testing.expectEqual(event_before + 1, world.nextEventIndex());
}

test "world: trace allocation failure rolls back clock movement" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xA110C, .tick_ns = 10 });
    defer world.deinit();
    try fillTraceCapacity(&world);

    var tick_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    world.allocator = tick_failing.allocator();
    try std.testing.expectError(error.OutOfMemory, world.tick());
    try std.testing.expectEqual(@as(clock_module.Timestamp, 0), world.now());

    world.allocator = std.testing.allocator;
    try fillTraceCapacity(&world);
    var run_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    world.allocator = run_failing.allocator();
    try std.testing.expectError(error.OutOfMemory, world.runFor(20));
    try std.testing.expectEqual(@as(clock_module.Timestamp, 0), world.now());
    world.allocator = std.testing.allocator;
}

test "world: failed record rolls back bytes and event index" {
    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);

    var world = try World.init(fixed.allocator(), .{ .seed = 99 });
    defer world.deinit();

    const before_trace = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(before_trace);
    const before_event_index = world.nextEventIndex();

    var large_value: [512]u8 = undefined;
    @memset(&large_value, 'a');

    try std.testing.expectError(
        error.OutOfMemory,
        world.record("service.large value={s}", .{large_value[0..]}),
    );
    try std.testing.expectEqual(before_event_index, world.nextEventIndex());
    try std.testing.expectEqualStrings(before_trace, world.traceBytes());
}

test "world: invalid trace payload returns error and rolls back" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    const before_trace = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(before_trace);
    const before_event_index = world.nextEventIndex();

    // A value whose own formatting has a space cannot be made valid.
    try std.testing.expectError(
        error.InvalidTracePayload,
        world.record("service.message value={any}", .{@as([]const u8, "hi")}),
    );
    try std.testing.expectEqual(before_event_index, world.nextEventIndex());
    try std.testing.expectEqualStrings(before_trace, world.traceBytes());
}

test "world: record escapes ordinary string values" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    try world.record("service.message value={s} len={}", .{ "hello world=\n", @as(u64, 13) });
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "service.message value=hello%20world%3D%0A len=13") != null);

    // An empty string is recorded, not rejected.
    try world.record("service.message value={s}", .{""});
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "service.message value=%\n") != null);
}

test "world: trusted record formats keep validation for unsafe values" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();
    // Empty substitutions are legal inside an otherwise nonempty value, and a
    // whole field that formats to nothing records the empty marker.
    try world.record("app.empty value=prefix{s}{s}", .{ "", "" });
    try world.record("app.whole value={s}{s}", .{ "", "" });
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "app.whole value=%\n") != null);
    try world.record("app.scalars n={} hex={x} flag={} float={d}", .{ @as(i64, -17), @as(u32, 255), true, @as(f64, 1.25) });
    const length = world.traceBytes().len;
    const events = world.nextEventIndex();
    try std.testing.expectError(error.InvalidTracePayload, world.record("app.char value={c}", .{@as(u8, ' ')}));
    try std.testing.expectError(error.InvalidTracePayload, world.record("app.padded value={d:4}", .{@as(u8, 1)}));
    const Custom = struct {
        pub fn format(_: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.writeAll("bad=value");
        }
    };
    try std.testing.expectError(error.InvalidTracePayload, world.record("app.custom value={f}", .{Custom{}}));
    try std.testing.expectEqual(events, world.nextEventIndex());
    try std.testing.expectEqual(length, world.traceBytes().len);
}

test "world: structured fields escape ambiguous text bytes" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    try world.recordFields("service.path", &.{
        traceField("path", .{ .text = "a b=c%\\\n" }),
        traceField("label", .{ .typed_text = .{ .type_name = "string", .value = "" } }),
    });

    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "service.path path=a%20b%3Dc%25%5C%0A label=string:",
    ) != null);
}

test "world: empty structured text records the empty marker" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    try world.recordFields("service.path", &.{
        traceField("path", .{ .text = "" }),
        traceField("next", .{ .uint = 1 }),
    });
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "service.path path=% next=1\n") != null);
}

test "world: an invalid structured field rolls back" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99 });
    defer world.deinit();

    const before_trace = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(before_trace);
    const before_event_index = world.nextEventIndex();

    try std.testing.expectError(
        error.InvalidTracePayload,
        world.recordFields("service.path", &.{
            traceField("label", .{ .typed_text = .{ .type_name = "bad type", .value = "x" } }),
        }),
    );
    try std.testing.expectEqual(before_event_index, world.nextEventIndex());
    try std.testing.expectEqualStrings(before_trace, world.traceBytes());
}

test "world: harness time inputs return descriptive errors" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 10 });
    defer world.deinit();
    const trace_len = world.traceBytes().len;
    try std.testing.expectError(error.DurationNotTickAligned, world.runFor(15));
    try std.testing.expectEqual(@as(clock_module.Timestamp, 0), world.now());
    try std.testing.expectEqual(trace_len, world.traceBytes().len);

    const sim = try world.simulate(.{});
    try std.testing.expectError(error.DurationNotTickAligned, sim.control.runFor(7));
    try sim.control.runFor(20);
    try std.testing.expectEqual(@as(clock_module.Timestamp, 20), world.now());
    // Aligned, but past the clock's range from now.
    try std.testing.expectError(error.ClockOverflow, world.runFor(std.math.maxInt(u64) - 15));
    try std.testing.expectError(error.ClockOverflow, sim.control.runFor(std.math.maxInt(u64) - 15));
    try std.testing.expectEqual(@as(clock_module.Timestamp, 20), world.now());
}
