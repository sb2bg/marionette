//! Scenario runner with built-in deterministic replay verification.

const std = @import("std");
const builtin = @import("builtin");

const decision_module = @import("decision.zig");
const env_module = @import("env.zig");
const run_types = @import("run_types.zig");
const seed_module = @import("seed.zig");
const world_module = @import("world.zig");
const World = @import("world.zig").World;
const CrashProfile = @import("disk/model.zig").CrashProfile;

pub const RunAttribute = run_types.RunAttribute;
pub const RunAttributeValue = run_types.RunAttributeValue;
pub const FailureExpectation = run_types.FailureExpectation;
pub const RunFailure = run_types.RunFailure;
pub const RunFailureKind = run_types.RunFailureKind;
pub const RunOptions = run_types.RunOptions;
pub const RunReport = run_types.RunReport;
pub const RunResult = run_types.RunResult;
pub const WatchdogOptions = run_types.WatchdogOptions;
pub const StateCheck = run_types.StateCheck;
pub const CheckPhase = run_types.CheckPhase;
pub const runAttribute = run_types.runAttribute;
pub const TraceError = world_module.TraceError;

/// Infrastructure errors from the runners themselves; scenario failures
/// are reported through `RunReport`, not as errors.
pub const RunError = std.mem.Allocator.Error || TraceError || @import("artifact.zig").Error || error{
    InvalidSeedSchedule,
    InvalidStateChecks,
    InvalidWatchdogOptions,
    WatchdogUnavailable,
    WatchdogTraceTooLarge,
};
/// Errors specific to the `expect*` wrappers: outcome mismatches and invalid
/// expectation configuration.
pub const ExpectError = error{
    ExpectedRunFailure,
    ExpectedRunPass,
    UnexpectedRunFailure,
    InvalidSeedCount,
    InvalidSeedShard,
};
pub const ExpectRunError = RunError || ExpectError;

const cloneRunOptions = run_types.cloneRunOptions;
const deinitRunOptions = run_types.deinitRunOptions;
const traceField = world_module.traceField;

const execution = @import("execution.zig");
const RunOnceResult = execution.Result;
const watchdog_module = @import("watchdog.zig");
const watchdog_supported = watchdog_module.supported;

/// Standard simulation scenario state: the world-owned simulator handles plus
/// user application state initialized from `mar.Sim`.
pub fn SimCase(comptime App: type) type {
    return struct {
        const Self = @This();

        sim: World.Simulation,
        app: App,
        state_checks: []const StateCheck(Self) = &.{},
        /// Disk operations before this run's armed crash, in a crash-point
        /// sweep. Null otherwise.
        crash_point: ?u64 = null,
        /// The sweep's named crash profile, applied when the point is armed.
        crash_profile: ?CrashProfile = null,
        /// The host whose storage domain the sweep crashes.
        crash_host: u16 = 0,
        crash_point_armed: bool = false,
        crash_point_trigger: @import("disk/control.zig").DiskControl.CrashTrigger = .{},
        /// Null until this scenario arms a sweep point; retained after finish.
        crash_point_fired: ?bool = null,
        property_failure: ?struct { err: anyerror, name: []const u8 } = null,

        /// Execute an optional action group. Keep dependencies and required
        /// setup outside actions; disabled groups are visible in the tape.
        pub fn action(self: *Self, comptime id: []const u8, comptime callback: fn (*Self) anyerror!void) !void {
            if (try self.control().world.actionEnabled(id)) try callback(self);
        }

        /// Arm this run's crash point: in a crash-point sweep, the sweep's
        /// crash profile replaces the crash-time fault rates and the disk
        /// crashes before the operation that would exceed the point. Does
        /// nothing outside a sweep, so the same scenario runs normally too.
        pub fn armCrashPoint(self: *Self) !void {
            const point = self.crash_point orelse return;
            const disk = try self.control().diskFor(self.crash_host);
            if (self.crash_profile) |profile| try disk.setCrashProfile(profile);
            try disk.crashAfterOpsTracked(point, &self.crash_point_trigger);
            self.crash_point_armed = true;
            if (self.crash_point_fired == null) self.crash_point_fired = false;
            if (self.crash_point_trigger.armed_event) |event| {
                try self.control().world.recordFields("run.crash_point", &.{
                    traceField("armed_event", .{ .uint = event }),
                });
            }
        }

        /// End the work under test: an armed crash that has not fired is
        /// disarmed, so recovery and checks run without it. Returns whether
        /// the armed crash fired; false outside a sweep. The runner also
        /// disarms when the scenario returns, before checks run.
        /// A separate request armed during recovery is left alone.
        pub fn finishCrashPoint(self: *Self) !bool {
            if (!self.crash_point_armed) return false;
            _ = try (try self.control().diskFor(self.crash_host)).disarmTrackedCrash(&self.crash_point_trigger);
            const fired = self.crash_point_trigger.fired;
            self.crash_point_armed = false;
            self.crash_point_fired = (self.crash_point_fired orelse false) or fired;
            return fired;
        }

        /// Evaluate explicitly selected properties at a named harness safe point.
        /// The first failure stays fatal even if the scenario catches the error.
        pub fn checkpoint(self: *Self, comptime id: []const u8) !void {
            if (comptime !decision_module.isValidSiteId(id)) @compileError("checkpoint IDs must be semantic site IDs");
            if (self.property_failure) |failure| return failure.err;
            try self.control().world.recordFields("run.checkpoint", &.{traceField("id", .{ .text = id })});
            try self.evaluateChecks(.checkpoint);
        }

        fn evaluateChecks(self: *Self, phase: CheckPhase) !void {
            if (self.property_failure) |failure| return failure.err;
            for (self.state_checks) |check| {
                if (check.phase != .always and check.phase != phase and
                    !(check.phase == .both and phase != .checkpoint)) continue;
                try self.control().world.recordFields("run.check", &.{
                    traceField("id", .{ .text = check.name }),
                    traceField("phase", .{ .text = @tagName(phase) }),
                });
                check.check(self) catch |err| {
                    // A scheduler failure inside the check predates its error.
                    if (self.control().tasks.failure() != null) return error.PropertySchedulerFailure;
                    self.property_failure = .{ .err = err, .name = check.name };
                    return err;
                };
                if (self.control().tasks.failure() != null) return error.PropertySchedulerFailure;
            }
        }

        /// The node-0 app-facing environment.
        pub fn env(self: *const Self) env_module.Env {
            return self.sim.env;
        }

        /// The harness-facing simulator controls.
        pub fn control(self: *const Self) env_module.SimControl {
            return self.sim.control;
        }

        /// Deinitialize the app state if it defines `deinit`; the
        /// runner tears down world-owned simulator state itself.
        pub fn deinit(self: *Self) void {
            if (comptime appHasDeinit(App)) {
                self.app.deinit();
            }
            self.* = undefined;
        }
    };
}

/// Run one simulation case.
///
/// Required fields:
/// - `allocator`
/// - `simulate: mar.World.SimulateOptions`
/// - `init: fn (mar.Sim) App` or `fn (mar.Sim) !App`
/// - `scenario: fn (*mar.SimCase(App)) !void`
///
/// Optional fields are `seed`, `seed_schedule`, `start_ns`, `tick_ns`,
/// `name`, `tags`, `attributes`, `checks`, `watchdog`, `check_resources`,
/// and host-owned `artifacts`. Any other field is a compile error.
pub fn runSimCase(config: anytype) RunError!RunReport {
    comptime requireKnownConfigFields(@TypeOf(config), "runSimCase", &.{});
    return runSimCaseUnchecked(config);
}

fn runSimCaseUnchecked(config: anytype) RunError!RunReport {
    var report = try runConfiguredCase(config, null, .record);
    errdefer report.deinit();
    if (@hasField(@TypeOf(config), "artifacts")) try @import("artifact.zig").write(config.allocator, &report, config.artifacts);
    return report;
}

/// Execute a saved capsule against the exact harness build/input identity.
/// Config supplies allocator, init, scenario, and optional compile-time checks.
/// Runtime options and simulation configuration come exclusively from the
/// capsule, so the original run config may be passed unchanged.
pub fn replaySimCase(config: anytype, capsule: *const @import("replay.zig").Capsule, identity: @import("replay.zig").Identity) !RunReport {
    comptime requireKnownConfigFields(@TypeOf(config), "replaySimCase", &.{});
    try capsule.validateIdentity(identity);
    const Harness = PreparedHarness(config.init, config.scenario, if (@hasField(@TypeOf(config), "checks")) config.checks else &.{});
    try Harness.validate();
    var expected = try capsule.executionResult(config.allocator);
    errdefer expected.deinit();
    const options = capsule.options();
    const actual = try runOnceDispatched(config.allocator, options, capsule.simulateOptions(), Harness.App, Harness.initialize, Harness.scenario, Harness.checks, .{ .replay = expected.decision_tape.entries });
    const result = compareRunOnceResults(config.allocator, options, capsule.simulateOptions(), expected, actual);
    expected = .{ .allocator = config.allocator, .trace = &.{}, .event_count = 0 };
    return result;
}

/// Expect a simulation case to pass. Prints the failure summary otherwise.
pub fn expectSimPass(config: anytype) ExpectRunError!void {
    comptime requireKnownConfigFields(@TypeOf(config), "expectSimPass", &.{});
    var report = try runSimCaseUnchecked(config);
    defer report.deinit();

    switch (report) {
        .passed => {},
        .failed => |failure| {
            failure.print();
            return error.ExpectedRunPass;
        },
    }
}

/// Expect a simulation case to fail. An optional `failure` field constrains
/// the accepted kind, error name, and/or check name. Use `runSimCase` directly
/// when the test needs to inspect the full failure details.
pub fn expectSimFailure(config: anytype) ExpectRunError!void {
    comptime requireKnownConfigFields(@TypeOf(config), "expectSimFailure", &.{"failure"});
    var report = try runSimCaseUnchecked(config);
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            const expectation: FailureExpectation = if (@hasField(@TypeOf(config), "failure")) config.failure else .{};
            if (!expectation.matches(failure)) {
                failure.print();
                return error.UnexpectedRunFailure;
            }
        },
    }
}

/// Run a simulation case over many deterministic seeds.
///
/// Required extra field: `seeds`, which must be greater than zero. Optional
/// `seed` acts as the base seed.
pub fn expectSimFuzz(config: anytype) ExpectRunError!void {
    if (!@hasField(@TypeOf(config), "seeds")) {
        @compileError("expectSimFuzz config requires a `seeds` field");
    }
    comptime requireKnownConfigFields(@TypeOf(config), "expectSimFuzz", &.{ "seeds", "shard" });
    if (config.seeds == 0) return error.InvalidSeedCount;
    const shard: seed_module.Shard = fieldOrDefault(config, "shard", seed_module.Shard{});
    try shard.validate();
    var ordinal: u64 = 0;
    while (shard.caseIndex(config.seeds, ordinal)) |iteration| : (ordinal += 1) {
        const seed = caseSeed(config, iteration);
        var report = try runConfiguredCase(config, seed, .record);
        defer report.deinit();

        switch (report) {
            .passed => {},
            .failed => |failure| {
                std.debug.print("marionette sim fuzz failure: seed={} iteration={}\n", .{ seed, iteration });
                failure.print();
                return error.ExpectedRunPass;
            },
        }
    }
}

/// Expect `trace` to contain `needle`; on failure, print the needle and the
/// tail of the trace so the mismatch is diagnosable from test output.
pub fn expectTraceContains(trace: []const u8, needle: []const u8) error{TraceNeedleMissing}!void {
    if (std.mem.indexOf(u8, trace, needle) != null) return;
    const tail_len = @min(trace.len, 4096);
    std.debug.print(
        "trace does not contain \"{s}\"; trace tail ({} of {} bytes):\n{s}\n",
        .{ needle, tail_len, trace.len, trace[trace.len - tail_len ..] },
    );
    return error.TraceNeedleMissing;
}

// Shared compile-time callbacks and property validation for ordinary runs,
// exact capsule replay, and reduction.
fn PreparedHarness(
    comptime init_app: anytype,
    comptime scenario_fn: anytype,
    comptime state_checks: []const StateCheck(SimCase(appTypeFromSimInit(init_app))),
) type {
    const AppType = appTypeFromSimInit(init_app);
    const Case = SimCase(AppType);
    validateSimScenario(Case, scenario_fn);
    return struct {
        const App = AppType;
        const initialize = fallibleSimInit(App, init_app);
        const scenario = fallibleSimScenario(Case, scenario_fn);
        const checks = state_checks;

        fn validate() error{InvalidStateChecks}!void {
            try validateStateChecks(Case, checks);
        }
    };
}

fn runConfiguredCase(config: anytype, seed_override: ?u64, mode: decision_module.Mode) RunError!RunReport {
    return runConfiguredCaseWith(config, seed_override, mode, &.{});
}

fn runConfiguredCaseWith(config: anytype, seed_override: ?u64, mode: decision_module.Mode, extra_attributes: []const RunAttribute) RunError!RunReport {
    if (!@hasField(@TypeOf(config), "simulate")) {
        @compileError("runSimCase config requires a `simulate` field");
    }
    const Harness = PreparedHarness(config.init, config.scenario, if (@hasField(@TypeOf(config), "checks")) config.checks else &.{});
    try Harness.validate();
    var options = try runOptionsFromConfig(config, seed_override, extra_attributes);
    defer deinitRunOptions(config.allocator, &options);
    return runTwiceWithSimCase(
        config.allocator,
        options,
        config.simulate,
        Harness.App,
        Harness.initialize,
        Harness.scenario,
        Harness.checks,
        mode,
    );
}

fn validateStateChecks(comptime State: type, checks: []const StateCheck(State)) error{InvalidStateChecks}!void {
    for (checks, 0..) |check, index| {
        if (check.name.len == 0) return error.InvalidStateChecks;
        for (checks[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, check.name)) return error.InvalidStateChecks;
        }
    }
}

/// Fields a run config may carry. Entry points add their own extras.
const run_config_fields = [_][]const u8{
    "allocator",     "simulate", "init",     "scenario",        "seed",
    "seed_schedule", "start_ns", "tick_ns",  "name",            "tags",
    "attributes",    "checks",   "watchdog", "check_resources", "artifacts",
};

/// The first field of `Config` that no runner reads, if any.
pub fn unknownConfigField(comptime Config: type, comptime extra: []const []const u8) ?[]const u8 {
    outer: for (@typeInfo(Config).@"struct".field_names) |name| {
        for (run_config_fields ++ extra) |known| {
            if (std.mem.eql(u8, name, known)) continue :outer;
        }
        return name;
    }
    return null;
}

/// Optional config fields are read by name, so a misspelled one would be
/// ignored and a test could pass without its checks. Reject it instead.
pub fn requireKnownConfigFields(comptime Config: type, comptime entry_point: []const u8, comptime extra: []const []const u8) void {
    if (unknownConfigField(Config, extra)) |name| {
        @compileError(entry_point ++ " config has no field `" ++ name ++ "`; check its spelling");
    }
}

/// Internal campaign execution: record one case with an explicit seed.
pub fn runSeededCase(config: anytype, seed: u64) RunError!RunReport {
    return runConfiguredCase(config, seed, .record);
}

/// Seed for fuzz iteration or campaign case `index`, keyed by the config seed.
pub fn caseSeed(config: anytype, index: u64) u64 {
    return fuzzSeed(configSeed(config), index);
}

/// Internal candidate execution: generate a fresh tape, then verify exact replay.
/// A null seed uses the config's own seed.
pub fn runReductionCandidate(config: anytype, seed: ?u64, source: []const decision_module.Decision, omitted_sites: []const []const u8) RunError!RunReport {
    return runConfiguredCase(config, seed, .{ .reduce = .{ .source = source, .omitted_sites = omitted_sites } });
}

/// Internal candidate execution under a capsule's runtime and simulation
/// options instead of the config's. The config supplies only callbacks.
pub fn runCapsuleCandidate(
    config: anytype,
    options: RunOptions,
    simulate_options: World.SimulateOptions,
    source: []const decision_module.Decision,
    omitted_sites: []const []const u8,
) RunError!RunReport {
    const Harness = PreparedHarness(config.init, config.scenario, if (@hasField(@TypeOf(config), "checks")) config.checks else &.{});
    try Harness.validate();
    return runTwiceWithSimCase(
        config.allocator,
        options,
        simulate_options,
        Harness.App,
        Harness.initialize,
        Harness.scenario,
        Harness.checks,
        .{ .reduce = .{ .source = source, .omitted_sites = omitted_sites } },
    );
}

/// Run attribute carrying a crash-point sweep's current point, so capsules
/// replay the same point.
pub const crash_point_attribute = "marionette.crash_point";

/// Run attribute carrying a sweep's named crash profile, applied when the
/// scenario arms its point, so capsules replay the same crash semantics.
pub const crash_profile_attribute = "marionette.crash_profile";

fn crashProfileFromOptions(options: RunOptions) ?CrashProfile {
    for (options.attributes) |attribute| {
        if (!std.mem.eql(u8, attribute.key, crash_profile_attribute)) continue;
        return switch (attribute.value) {
            .string => |name| std.meta.stringToEnum(CrashProfile, name),
            else => null,
        };
    }
    return null;
}

fn crashPointFromOptions(options: RunOptions) ?u64 {
    for (options.attributes) |attribute| {
        if (!std.mem.eql(u8, attribute.key, crash_point_attribute)) continue;
        return switch (attribute.value) {
            .uint => |point| point,
            else => null,
        };
    }
    return null;
}

/// Internal crash-point sweep execution: one recorded case at `point`.
pub fn runCrashPoint(config: anytype, point: u64, profile: CrashProfile, host: u16) RunError!RunReport {
    if (host == 0) return runConfiguredCaseWith(config, null, .record, &.{
        runAttribute(crash_point_attribute, point),
        runAttribute(crash_profile_attribute, @tagName(profile)),
    });
    return runConfiguredCaseWith(config, null, .record, &.{
        runAttribute(crash_point_attribute, point),
        runAttribute(crash_profile_attribute, @tagName(profile)),
        runAttribute(crash_host_attribute, host),
    });
}

/// Run attribute naming the host whose storage domain a sweep crashes, when
/// it is not host 0.
pub const crash_host_attribute = "marionette.crash_host";

fn crashHostFromOptions(options: RunOptions) u16 {
    for (options.attributes) |attribute| {
        if (!std.mem.eql(u8, attribute.key, crash_host_attribute)) continue;
        return switch (attribute.value) {
            .uint => |host| std.math.cast(u16, host) orelse 0,
            else => 0,
        };
    }
    return 0;
}

fn runOptionsFromConfig(config: anytype, seed_override: ?u64, extra_attributes: []const RunAttribute) std.mem.Allocator.Error!RunOptions {
    const schedule = if (@hasField(@TypeOf(config), "seed_schedule"))
        try normalizeSchedule(config.allocator, config.seed_schedule)
    else
        try config.allocator.alloc(seed_module.SeedCutover, 0);
    defer config.allocator.free(schedule);
    const config_attributes: []const RunAttribute = if (@hasField(@TypeOf(config), "attributes")) config.attributes else &.{};
    const attributes = try config.allocator.alloc(RunAttribute, config_attributes.len + extra_attributes.len);
    defer config.allocator.free(attributes);
    @memcpy(attributes[0..config_attributes.len], config_attributes);
    @memcpy(attributes[config_attributes.len..], extra_attributes);
    // Coerce collection literals here and clone while their backing storage is live.
    const borrowed: RunOptions = .{
        .seed = seed_override orelse configSeed(config),
        .seed_schedule = schedule,
        .start_ns = fieldOrDefault(config, "start_ns", @as(u64, 0)),
        .tick_ns = fieldOrDefault(config, "tick_ns", @import("clock.zig").default_tick_ns),
        .name = if (@hasField(@TypeOf(config), "name")) config.name else null,
        .tags = if (@hasField(@TypeOf(config), "tags")) config.tags else &.{},
        .attributes = attributes,
        .watchdog = fieldOrDefault(config, "watchdog", @as(?WatchdogOptions, null)),
        .check_resources = fieldOrDefault(config, "check_resources", false),
    };
    return cloneRunOptions(config.allocator, borrowed);
}

fn normalizeSchedule(allocator: std.mem.Allocator, input: anytype) ![]seed_module.SeedCutover {
    const result = try allocator.alloc(seed_module.SeedCutover, input.len);
    const pointer = @typeInfo(@TypeOf(input)).pointer;
    const tuple = pointer.size == .one and @typeInfo(pointer.child) == .@"struct";
    if (comptime tuple) {
        inline for (input.*, 0..) |cutover, index| result[index] = coerceCutover(cutover);
    } else {
        for (input, 0..) |cutover, index| result[index] = coerceCutover(cutover);
    }
    return result;
}

fn coerceCutover(value: anytype) seed_module.SeedCutover {
    return .{ .seed = value.seed, .at = .{
        .sim_time_ns = value.at.sim_time_ns,
        .microstep = if (@hasField(@TypeOf(value.at), "microstep")) value.at.microstep else 0,
    } };
}

pub fn configSeed(config: anytype) u64 {
    return fieldOrDefault(config, "seed", @as(u64, 0));
}

fn fieldOrDefault(config: anytype, comptime name: []const u8, default: anytype) @TypeOf(default) {
    return if (@hasField(@TypeOf(config), name)) @field(config, name) else default;
}

/// Derive the seed for one fuzz iteration.
///
/// A keyed two-dimensional derivation, not plain XOR or addition: XOR with
/// the iteration makes bases differing only in their low log2(seed_count)
/// bits cover identical seed sets, and `splitmix64(base + iteration)` makes
/// adjacent bases overlap by all but one seed. Hashing the iteration before
/// mixing makes cross-base collisions birthday-bound instead of structural.
pub fn fuzzSeed(base_seed: u64, iteration: u64) u64 {
    return splitmix64(base_seed ^ splitmix64(iteration));
}

fn splitmix64(input: u64) u64 {
    var z = input +% 0x9E37_79B9_7F4A_7C15;
    z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
    return z ^ (z >> 31);
}

pub fn appTypeFromSimInit(comptime init_app: anytype) type {
    const Return = simInitReturnType(init_app);
    return switch (@typeInfo(Return)) {
        .error_union => |error_union| error_union.payload,
        else => Return,
    };
}

fn simInitReturnType(comptime init_app: anytype) type {
    const Init = @TypeOf(init_app);
    const info = switch (@typeInfo(Init)) {
        .@"fn" => |fn_info| fn_info,
        else => @compileError("runSimCase config.init must be a function"),
    };
    if (info.param_types.len != 1 or info.param_types[0] != World.Simulation) {
        @compileError("runSimCase config.init must take `mar.Sim`");
    }
    return info.return_type orelse @compileError("runSimCase config.init must return app state");
}

fn validateSimScenario(comptime Case: type, comptime scenario: anytype) void {
    const info = switch (@typeInfo(@TypeOf(scenario))) {
        .@"fn" => |fn_info| fn_info,
        else => @compileError("runSimCase config.scenario must be a function"),
    };
    if (info.param_types.len != 1 or info.param_types[0] != *Case) {
        @compileError("runSimCase config.scenario must take `*mar.SimCase(App)`");
    }
    const Return = info.return_type orelse @compileError("runSimCase config.scenario must return void or !void");
    switch (@typeInfo(Return)) {
        .error_union => |error_union| if (error_union.payload != void) {
            @compileError("runSimCase config.scenario must return void or !void");
        },
        else => if (Return != void) {
            @compileError("runSimCase config.scenario must return void or !void");
        },
    }
}

fn fallibleSimScenario(comptime Case: type, comptime scenario: anytype) fn (*Case) anyerror!void {
    const Return = @typeInfo(@TypeOf(scenario)).@"fn".return_type.?;
    return switch (@typeInfo(Return)) {
        .error_union => struct {
            fn run(case: *Case) anyerror!void {
                try scenario(case);
            }
        }.run,
        else => struct {
            fn run(case: *Case) anyerror!void {
                scenario(case);
            }
        }.run,
    };
}

fn fallibleSimInit(comptime App: type, comptime init_app: anytype) fn (World.Simulation) anyerror!App {
    const Return = simInitReturnType(init_app);
    return switch (@typeInfo(Return)) {
        .error_union => struct {
            fn init(sim: World.Simulation) anyerror!App {
                return try init_app(sim);
            }
        }.init,
        else => struct {
            fn init(sim: World.Simulation) anyerror!App {
                return init_app(sim);
            }
        }.init,
    };
}

fn appHasDeinit(comptime App: type) bool {
    return switch (@typeInfo(App)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(App, "deinit"),
        .pointer => |pointer| pointer.size == .one and appHasDeinit(pointer.child),
        else => false,
    };
}

/// Fail with `RequiredStateUnreached`, naming the first unreached state.
pub fn requireReached(comptime runner: []const u8, names: []const []const u8, seen: []const bool) error{RequiredStateUnreached}!void {
    for (names, seen) |name, reached| {
        if (reached) continue;
        std.debug.print("marionette " ++ runner ++ ": required state never reached: {s}\n", .{name});
        return error.RequiredStateUnreached;
    }
}

/// Supplies the decisions of the next run's first execution, which records
/// them; its second execution replays that tape. `Harness.runFuzzInput` sets
/// it for one run. Thread-local, so runs on other threads are unaffected.
pub threadlocal var first_execution_source: ?World.DecisionSource = null;

fn runTwiceWithSimCase(
    allocator: std.mem.Allocator,
    options: RunOptions,
    simulate_options: World.SimulateOptions,
    comptime App: type,
    comptime init_app: fn (World.Simulation) anyerror!App,
    comptime scenario: fn (*SimCase(App)) anyerror!void,
    comptime state_checks: []const StateCheck(SimCase(App)),
    initial_mode: decision_module.Mode,
) RunError!RunReport {
    // Validate runner configuration before optional watchdog isolation. Runner
    // errors discovered only in the worker must cross a deliberately narrow
    // shared-memory result channel, so configuration errors belong here.
    try seed_module.validateSeedSchedule(options.seed_schedule);

    // Always execute both runs, even when the first fails: a failure that
    // does not reproduce with the same seed is itself a determinism leak,
    // and a failure that does reproduce is verified replayable.
    var first = try runOnceDispatched(
        allocator,
        options,
        simulate_options,
        App,
        init_app,
        scenario,
        state_checks,
        initial_mode,
    );
    errdefer first.deinit();

    // A watchdog worker may be killed before it can publish an owned tape.
    // Keep its existing same-seed replay until the capsule transport can
    // mirror partial decisions out of process. Ordinary runs exact-replay the
    // first execution's semantic decisions.
    const second_mode: decision_module.Mode = if (first.tape_complete)
        .{ .replay = first.decisionEntries() }
    else
        .record;
    const second = runOnceDispatched(
        allocator,
        options,
        simulate_options,
        App,
        init_app,
        scenario,
        state_checks,
        second_mode,
    ) catch |err| return err;

    // Ownership passes to the comparator, including its error path.
    const result = compareRunOnceResults(allocator, options, simulate_options, first, second);
    first = .{ .allocator = allocator, .trace = &.{}, .event_count = 0 };
    return result;
}

fn runOnceDispatched(
    allocator: std.mem.Allocator,
    options: RunOptions,
    simulate_options: World.SimulateOptions,
    comptime App: type,
    comptime init_app: fn (World.Simulation) anyerror!App,
    comptime scenario: fn (*SimCase(App)) anyerror!void,
    comptime state_checks: []const StateCheck(SimCase(App)),
    decision_mode: decision_module.Mode,
) RunError!RunOnceResult {
    if (options.watchdog) |watchdog| {
        try watchdog.validate();
        const Bridge = struct {
            fn execute(a: std.mem.Allocator, o: RunOptions, so: World.SimulateOptions, observer: ?world_module.ExecutionObserver, mode: decision_module.Mode) RunError!RunOnceResult {
                return runOnceWithSimCase(a, o, so, App, init_app, scenario, state_checks, observer, mode);
            }
        };
        return watchdog_module.run(allocator, options, simulate_options, Bridge.execute, watchdog, decision_mode);
    }
    return runOnceWithSimCase(
        allocator,
        options,
        simulate_options,
        App,
        init_app,
        scenario,
        state_checks,
        null,
        decision_mode,
    );
}

fn compareRunOnceResults(
    allocator: std.mem.Allocator,
    options: RunOptions,
    simulate_options: World.SimulateOptions,
    first_result: RunOnceResult,
    second_result: RunOnceResult,
) RunError!RunReport {
    var first = first_result;
    defer first.deinit();
    var second = second_result;
    defer second.deinit();
    const equal_trace = std.mem.eql(u8, first.trace, second.trace);
    const first_failure: ?execution.Failure = if (first.outcome == .failed) first.outcome.failed else null;
    const second_failure: ?execution.Failure = if (second.outcome == .failed) second.outcome.failed else null;
    const reproduced = if (first_failure) |a| if (second_failure) |b|
        a.kind == b.kind and optionalTextEqual(a.error_name, b.error_name) and optionalTextEqual(a.check_name, b.check_name) and
            (equal_trace or (isWatchdogFailure(a.kind) and watchdogTracePrefixesCompatible(first.trace, second.trace)))
    else
        false else second_failure == null and equal_trace and first.crash_point_fired == second.crash_point_fired;
    var owned_options = try cloneRunOptions(allocator, options);
    errdefer deinitRunOptions(allocator, &owned_options);
    // Both the caller's options and a decoded capsule may go away before
    // the resulting report is encoded or reduced.
    var owned_simulate = simulate_options;
    const hosts = simulate_options.clocks.hosts;
    owned_simulate.clocks.hosts = try allocator.dupe(std.meta.Elem(@TypeOf(hosts)), hosts);
    const trace = first.trace;
    first.trace = &.{};
    const tape = first.decision_tape;
    first.decision_tape = .empty();
    if (reproduced and first_failure == null) return .{ .passed = .{
        .allocator = allocator,
        .options = owned_options,
        .simulate_options = owned_simulate,
        .owns_options = true,
        .trace = trace,
        .event_count = first.event_count,
        .decision_tape = tape,
        .tape_complete = first.tape_complete,
        .crash_point_fired = first.crash_point_fired,
    } };
    const kind: RunFailureKind = if (second_failure != null and second_failure.?.kind == .replay_diverged) .replay_diverged else if (reproduced) first_failure.?.kind else if (first_failure == null and second_failure != null) .second_run_failed else if (first_failure != null and second_failure == null) .first_run_failed else .determinism_mismatch;
    var report: RunFailure = .{
        .allocator = allocator,
        .options = owned_options,
        .simulate_options = owned_simulate,
        .owns_options = true,
        .kind = kind,
        .first_trace = trace,
        .first_event_count = first.event_count,
        .decision_tape = tape,
        .tape_complete = first.tape_complete,
    };
    if (!reproduced) {
        report.second_trace = second.trace;
        second.trace = &.{};
        report.second_event_count = second.event_count;
    }
    const primary = if (first_failure != null) &first else &second;
    if (primary.outcome == .failed) {
        const failure = &primary.outcome.failed;
        report.error_name = failure.error_name;
        report.owns_error_name = failure.error_name != null;
        failure.error_name = null;
        report.check_name = failure.check_name;
        report.owns_check_name = failure.check_name != null;
        failure.check_name = null;
    }
    if (!reproduced and first_failure != null and second_failure != null) {
        const failure = &second.outcome.failed;
        report.second_error_name = failure.error_name;
        report.owns_second_error_name = failure.error_name != null;
        failure.error_name = null;
        report.second_check_name = failure.check_name;
        report.owns_second_check_name = failure.check_name != null;
        failure.check_name = null;
    }
    const diagnostic = if (second_failure != null and second_failure.?.divergence != null) &second else &first;
    if (diagnostic.outcome == .failed) {
        report.replay_divergence = diagnostic.outcome.failed.divergence;
        diagnostic.outcome.failed.divergence = null;
    }
    return .{ .failed = report };
}

fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn isWatchdogFailure(kind: RunFailureKind) bool {
    return kind == .non_yielding or kind == .livelock;
}

fn watchdogTracePrefixesCompatible(first: []const u8, second: []const u8) bool {
    const first_prefix = traceBeforeFinalEvent(first);
    const second_prefix = traceBeforeFinalEvent(second);
    const common_len = @min(first_prefix.len, second_prefix.len);
    return std.mem.eql(u8, first_prefix[0..common_len], second_prefix[0..common_len]);
}

fn traceBeforeFinalEvent(trace: []const u8) []const u8 {
    const without_final_newline = if (std.mem.endsWith(u8, trace, "\n"))
        trace[0 .. trace.len - 1]
    else
        trace;
    const final_line_start = std.mem.lastIndexOfScalar(u8, without_final_newline, '\n') orelse return &.{};
    return trace[0 .. final_line_start + 1];
}

fn runOnceWithSimCase(
    allocator: std.mem.Allocator,
    options: RunOptions,
    simulate_options: World.SimulateOptions,
    comptime App: type,
    comptime init_app: fn (World.Simulation) anyerror!App,
    comptime scenario: fn (*SimCase(App)) anyerror!void,
    comptime state_checks: []const StateCheck(SimCase(App)),
    observer: ?world_module.ExecutionObserver,
    decision_mode: decision_module.Mode,
) RunError!RunOnceResult {
    var world_options = options.worldOptions();
    world_options.decisions = decision_mode;
    if (decision_mode == .record) {
        // Only the first execution draws from the source.
        world_options.decision_source = first_execution_source;
        first_execution_source = null;
    }
    var world = try World.init(allocator, world_options);
    defer world.deinit();
    if (observer) |execution_observer| world.attachExecutionObserver(execution_observer);
    try recordRunContext(&world, options);

    const sim = world.simulate(simulate_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            return try failureFromWorld(
                allocator,
                options,
                .scenario_error,
                &world,
                err,
                null,
            );
        },
    };

    var state: SimCase(App) = .{
        .sim = sim,
        .state_checks = state_checks,
        .crash_point = crashPointFromOptions(options),
        .crash_profile = crashProfileFromOptions(options),
        .crash_host = crashHostFromOptions(options),
        .app = invokeHarness(sim, init_app, .{sim}) catch |err| {
            try finishManagedProcesses(sim);
            // The same precedence as a failed scenario: an unmodeled operation
            // under strict capabilities wins over the error it caused.
            if (world.unsupported_operation) |operation| return try unsupportedFailure(allocator, options, &world, operation);
            // An initializer that ran out of steps reports the budget, not
            // the error its interrupted wait surfaced.
            if (sim.control.tasks.failure()) |failure| return try schedulerFailureFromWorld(allocator, options, &world, failure);
            if (world.recordingFailure()) |recording| return try failureFromWorld(allocator, options, .recording_failed, &world, recording, null);
            return try failureFromWorld(
                allocator,
                options,
                .scenario_error,
                &world,
                err,
                null,
            );
        },
    };
    var state_live = true;
    defer if (state_live) deinitCase(&state) catch {};

    for ([_]CheckPhase{ .after_init, .after_scenario }) |phase| {
        var scenario_error: ?anyerror = null;
        if (phase == .after_scenario) {
            invokeHarness(sim, scenario, .{&state}) catch |err| {
                scenario_error = err;
            };
            // Disarm before checks and cleanup even when the scenario failed,
            // keeping the scenario's error over any disarm failure.
            _ = state.finishCrashPoint() catch |err| {
                if (scenario_error == null) scenario_error = err;
            };
        }
        // A caught checkpoint failure must win over later execution failures.
        if (scenario_error == null and state.property_failure == null and state.control().tasks.failure() == null) {
            invokeHarness(sim, SimCase(App).evaluateChecks, .{ &state, phase }) catch |err| {
                if (state.property_failure == null and state.control().tasks.failure() == null) return @errorCast(err);
            };
        }
        const scheduler_failure = state.control().tasks.failure();
        const property_failure = state.property_failure;
        const recording_failure = world.recordingFailure();
        const unsupported = world.unsupported_operation;
        if (scheduler_failure != null or property_failure != null or scenario_error != null or recording_failure != null or unsupported != null) {
            // Explain the network at the failure: sockets, queues, and the
            // faults still active. A deadlock already recorded its own.
            if (scheduler_failure == null) {
                sim.control.network.recordNetstat(if (property_failure != null) "check_failed" else "scenario_error") catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
            state_live = false;
            try deinitCase(&state);
            try finishManagedProcesses(sim);
            // An unmodeled operation makes every other outcome meaningless.
            if (unsupported) |operation| return try unsupportedFailure(allocator, options, &world, operation);
            if (property_failure) |failure| return try failureFromWorld(allocator, options, .check_failed, &world, failure.err, failure.name);
            if (scheduler_failure) |failure| return try schedulerFailureFromWorld(allocator, options, &world, failure);
            if (recording_failure) |err| return try failureFromWorld(allocator, options, .recording_failed, &world, err, null);
            return try failureFromWorld(allocator, options, .scenario_error, &world, scenario_error.?, null);
        }
    }

    const crash_point_fired = state.crash_point_fired;
    state_live = false;
    try deinitCase(&state);
    try finishManagedProcesses(sim);
    // Application cleanup still schedules work: a budget or deadlock reached
    // there fails the run instead of passing with the failure in its trace.
    if (sim.control.tasks.failure()) |failure| return try schedulerFailureFromWorld(allocator, options, &world, failure);
    if (world.recordingFailure()) |err| return try failureFromWorld(allocator, options, .recording_failed, &world, err, null);
    if (world.unsupported_operation) |operation| return try unsupportedFailure(allocator, options, &world, operation);
    if (options.check_resources) {
        sim.control.checkResources() catch |err| switch (err) {
            error.ResourceLeak => return try failureFromWorld(
                allocator,
                options,
                .resource_leak,
                &world,
                err,
                null,
            ),
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidTracePayload => return error.InvalidTracePayload,
            else => unreachable,
        };
    }
    world.finishDecisionReplay() catch |err| {
        return try failureFromWorld(
            allocator,
            options,
            .replay_diverged,
            &world,
            err,
            null,
        );
    };
    var result = try execution.Result.take(&world, null);
    result.crash_point_fired = crash_point_fired;
    return result;
}

fn HarnessPayload(comptime callback: anytype) type {
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type.?;
    return switch (@typeInfo(Return)) {
        .error_union => |info| info.payload,
        else => Return,
    };
}

/// Keep the scenario in the main scheduler context, but give an untyped
/// await a safe return boundary if its result can no longer be produced.
fn invokeHarness(sim: World.Simulation, comptime callback: anytype, args: anytype) anyerror!HarnessPayload(callback) {
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type.?;
    const Context = struct {
        args: @TypeOf(args),
        result: ?Return = null,

        fn invoke(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result = @call(.auto, callback, self.args);
        }
    };
    var context: Context = .{ .args = args };
    try sim.control.tasks.invoke(Context.invoke, &context);
    return context.result.?;
}

fn deinitCase(state: anytype) RunError!void {
    invokeHarness(state.sim, @TypeOf(state.*).deinit, .{state}) catch |err| switch (err) {
        error.SchedulerFailed => {}, // The runner reports the retained failure.
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

fn finishManagedProcesses(sim: World.Simulation) RunError!void {
    invokeHarness(sim, World.Simulation.finishManagedProcesses, .{sim}) catch |err| switch (err) {
        error.SchedulerFailed => {},
        else => return @errorCast(err),
    };
}

fn schedulerFailureFromWorld(
    allocator: std.mem.Allocator,
    options: RunOptions,
    world: *World,
    failure: @import("io/root.zig").internal.TaskControl.Failure,
) RunError!RunOnceResult {
    return switch (failure) {
        .deadlock => failureFromWorldName(
            allocator,
            options,
            .scheduler_deadlock,
            world,
            "Deadlock",
            null,
        ),
        .step_budget_exceeded => failureFromWorldName(
            allocator,
            options,
            .step_budget_exceeded,
            world,
            "StepBudgetExceeded",
            null,
        ),
        .task_failed => |error_name| failureFromWorldName(
            allocator,
            options,
            .task_failed,
            world,
            error_name,
            null,
        ),
        .scheduler_error => |error_name| failureFromWorldName(
            allocator,
            options,
            .scheduler_error,
            world,
            error_name,
            null,
        ),
    };
}

fn recordRunContext(world: *World, options: RunOptions) RunError!void {
    if (options.check_resources) try world.record("run.resources enabled=true", .{});
    if (options.name) |name| {
        try world.recordFields("run.name", &.{
            traceField("value", .{ .text = name }),
        });
    }
    for (options.tags) |tag| {
        try world.recordFields("run.tag", &.{
            traceField("value", .{ .text = tag }),
        });
    }
    for (options.attributes) |attribute| {
        var line = std.Io.Writer.Allocating.init(world.allocator);
        defer line.deinit();
        attribute.write(&line.writer) catch return error.OutOfMemory;
        try world.recordPayload(line.written());
    }
    if (options.watchdog) |watchdog| {
        try world.recordFields("run.watchdog", &.{
            traceField("stall_timeout_ns", .{ .uint = watchdog.stall_timeout_ns }),
            traceField("run_timeout_ns", .{ .uint = watchdog.run_timeout_ns }),
            traceField("trace_capacity", .{ .uint = @intCast(watchdog.trace_capacity) }),
            traceField("result_capacity", .{ .uint = @intCast(watchdog.result_capacity) }),
        });
    }
}

fn failureFromWorld(
    allocator: std.mem.Allocator,
    options: RunOptions,
    kind: RunFailureKind,
    world: *World,
    err: anyerror,
    check_name: ?[]const u8,
) std.mem.Allocator.Error!RunOnceResult {
    return failureFromWorldName(
        allocator,
        options,
        kind,
        world,
        @errorName(err),
        check_name,
    );
}

fn unsupportedFailure(
    allocator: std.mem.Allocator,
    options: RunOptions,
    world: *World,
    operation: []const u8,
) std.mem.Allocator.Error!RunOnceResult {
    return failureFromWorldName(allocator, options, .unsupported_operation, world, operation, null);
}

fn failureFromWorldName(
    allocator: std.mem.Allocator,
    options: RunOptions,
    kind: RunFailureKind,
    world: *World,
    error_name: ?[]const u8,
    check_name: ?[]const u8,
) std.mem.Allocator.Error!RunOnceResult {
    _ = allocator;
    _ = options;
    // A failing execution must also consume its entire supplied tape.
    world.finishDecisionReplay() catch {};
    const divergence = world.decisionDivergence();
    return execution.Result.take(world, .{
        .kind = if (divergence != null) .replay_diverged else kind,
        .error_name = if (divergence != null) "DecisionReplayDiverged" else error_name,
        .check_name = check_name,
        .divergence = divergence,
    });
}

test "resource checks: opt in, cleanup boundary, replay and primary errors" {
    const App = struct {
        io: std.Io,
        file: std.Io.File,
        close: bool = false,

        fn init(sim: World.Simulation) !@This() {
            const io = sim.env.io();
            return .{ .io = io, .file = try std.Io.Dir.cwd().createFile(io, "leaked file", .{}) };
        }
        pub fn deinit(self: *@This()) void {
            if (self.close) self.file.close(self.io);
        }
        fn leaveOpen(_: *SimCase(@This())) void {}
        fn clean(case: *SimCase(@This())) void {
            case.app.close = true;
        }
        fn fail(_: *SimCase(@This())) !void {
            return error.PrimaryFailure;
        }
    };
    try expectSimPass(.{ .allocator = std.testing.allocator, .simulate = World.SimulateOptions{}, .init = App.init, .scenario = App.leaveOpen });
    try expectSimPass(.{ .allocator = std.testing.allocator, .simulate = World.SimulateOptions{}, .init = App.init, .scenario = App.clean, .check_resources = true });
    try expectSimFailure(.{ .allocator = std.testing.allocator, .simulate = World.SimulateOptions{}, .init = App.init, .scenario = App.fail, .check_resources = true, .failure = FailureExpectation{ .kind = .scenario_error, .error_name = "PrimaryFailure" } });
    inline for (.{ @as(?WatchdogOptions, null), if (watchdog_supported) @as(?WatchdogOptions, .{}) else null }) |watchdog| {
        var report = try runSimCase(.{ .allocator = std.testing.allocator, .simulate = World.SimulateOptions{}, .init = App.init, .scenario = App.leaveOpen, .check_resources = true, .watchdog = watchdog });
        defer report.deinit();
        switch (report) {
            .passed => return error.ExpectedLeak,
            .failed => |failure| {
                try std.testing.expectEqual(RunFailureKind.resource_leak, failure.kind);
                try std.testing.expectEqualStrings("ResourceLeak", failure.error_name.?);
                try std.testing.expect(failure.options.check_resources);
                try expectTraceContains(failure.first_trace, "resource.leak node=0 kind=file handle=1000 path=leaked%20file");
            },
        }
    }
}

test "resource checkpoints: failed diagnostics roll back without closing handles" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var world = try World.init(failing.allocator(), .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const file = try std.Io.Dir.cwd().createFile(io, "still open", .{});
    const original = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(original);
    const events = world.nextEventIndex();
    // Force the next diagnostic to grow the trace, then fail that allocation.
    try world.trace_log.appendNTimes(failing.allocator(), 'x', world.trace_log.capacity - world.trace_log.items.len);
    const checkpoint_len = world.trace_log.items.len;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, sim.control.checkResources());
    try std.testing.expectEqual(checkpoint_len, world.trace_log.items.len);
    try std.testing.expectEqual(events, world.nextEventIndex());
    world.trace_log.shrinkRetainingCapacity(original.len);
    try std.testing.expectEqualStrings(original, world.traceBytes());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    file.close(io);
    try sim.control.checkResources();
}

test "resource checkpoints: directories, sockets, close and process kill" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const io = sim.env.io();
    const other_io = (try sim.envForNode(1)).io();
    try sim.control.checkResources();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    try expectTraceContains(world.traceBytes(), "kind=directory");
    dir.close(io);
    try sim.control.checkResources();
    const address = @TypeOf(sim.control.network).hostIp4(0, 1244);
    var server = try address.listen(io, .{});
    const client = try address.connect(other_io, .{ .mode = .stream, .protocol = .tcp });
    const before = world.nextEventIndex();
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    // Listener and client are owned by the application; pending accept is not.
    try std.testing.expectEqual(before + 2, world.nextEventIndex());
    const accepted = try server.accept(io);
    const after_accept = world.nextEventIndex();
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    try std.testing.expectEqual(after_accept + 3, world.nextEventIndex());
    accepted.close(io);
    client.close(other_io);
    server.deinit(io);
    try sim.control.checkResources();
    _ = try std.Io.Dir.cwd().createFile(other_io, "killed", .{});
    try sim.control.process.kill(1);
    try sim.control.checkResources();
}

test "fuzzSeed: distinct within a run and across related bases" {
    const seed_count = 8;

    // Distinct seeds within one run.
    var seeds: [seed_count]u64 = undefined;
    for (0..seed_count) |iteration| {
        seeds[iteration] = fuzzSeed(1234, iteration);
    }
    for (seeds, 0..) |seed, i| {
        for (seeds[i + 1 ..]) |other| {
            try std.testing.expect(seed != other);
        }
    }

    // Bases differing only in low bits must not cover the same seed set.
    // The old XOR derivation made base and base ^ 1 identical sets.
    for (0..seed_count) |iteration| {
        const other = fuzzSeed(1235, iteration);
        for (seeds) |seed| {
            try std.testing.expect(seed != other);
        }
    }
}

const FailSimDiskAllocation = struct {
    backing: std.mem.Allocator,
    failed: bool = false,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.failed and len == @sizeOf(@import("disk/root.zig").SimDisk)) {
            self.failed = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, return_address);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

test "runSimCase: simulation setup allocation errors remain runner errors" {
    const App = struct {};
    const Functions = struct {
        fn init(_: World.Simulation) App {
            return .{};
        }

        fn scenario(_: *SimCase(App)) !void {}
    };

    var failing = FailSimDiskAllocation{ .backing = std.testing.allocator };
    try std.testing.expectError(error.OutOfMemory, runSimCase(.{
        .allocator = failing.allocator(),
        .seed = 1234,
        .simulate = World.SimulateOptions{},
        .init = Functions.init,
        .scenario = Functions.scenario,
    }));
    try std.testing.expect(failing.failed);
}

const SeedScheduleApp = struct {
    world: *World,

    fn init(sim: World.Simulation) SeedScheduleApp {
        return .{ .world = sim.control.world };
    }
};

fn seedScheduleScenario(case: *SimCase(SeedScheduleApp)) !void {
    _ = try case.app.world.randomU64();
    _ = try case.app.world.randomU64();
}

test "runSimCase: applies seed schedules at exact random microsteps" {
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1,
        .seed_schedule = @as(seed_module.SeedSchedule, &.{
            .{ .at = .{ .sim_time_ns = 0, .microstep = 1 }, .seed = 2 },
        }),
        .simulate = World.SimulateOptions{},
        .init = SeedScheduleApp.init,
        .scenario = seedScheduleScenario,
    });
    defer report.deinit();

    switch (report) {
        .passed => |passed| try expectTraceContains(
            passed.trace,
            "world.seed_cutover at_ns=0 microstep=1 applied_ns=0 applied_microstep=1 seed=2",
        ),
        .failed => return error.UnexpectedRunFailure,
    }
}

test "runSimCase: rejects unordered seed schedules" {
    const App = struct {};
    const Functions = struct {
        fn init(_: World.Simulation) App {
            return .{};
        }

        fn scenario(_: *SimCase(App)) !void {}
    };

    try std.testing.expectError(error.InvalidSeedSchedule, runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1,
        .seed_schedule = @as(seed_module.SeedSchedule, &.{
            .{ .at = .{ .sim_time_ns = 10 }, .seed = 2 },
            .{ .at = .{ .sim_time_ns = 5 }, .seed = 3 },
        }),
        .simulate = World.SimulateOptions{},
        .init = Functions.init,
        .scenario = Functions.scenario,
    }));
}

test "runSimCase: rejects unordered seed schedules before watchdog isolation" {
    const App = struct {};
    const Functions = struct {
        fn init(_: World.Simulation) App {
            return .{};
        }

        fn scenario(_: *SimCase(App)) !void {}
    };

    try std.testing.expectError(error.InvalidSeedSchedule, runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1,
        .seed_schedule = @as(seed_module.SeedSchedule, &.{
            .{ .at = .{ .sim_time_ns = 10 }, .seed = 2 },
            .{ .at = .{ .sim_time_ns = 5 }, .seed = 3 },
        }),
        .watchdog = WatchdogOptions{},
        .simulate = World.SimulateOptions{},
        .init = Functions.init,
        .scenario = Functions.scenario,
    }));
}

var sim_case_deinit_count: u8 = 0;

const SimCaseApp = struct {
    env: env_module.Env,
    value: u8 = 0,

    fn init(sim: World.Simulation) !SimCaseApp {
        _ = try sim.endpoint(u8, 0);
        return .{ .env = sim.env };
    }

    pub fn deinit(_: *SimCaseApp) void {
        sim_case_deinit_count += 1;
    }
};

fn simCaseScenario(case: *SimCase(SimCaseApp)) !void {
    case.app.value += 1;
    try case.control().network.setLossiness(.{});
    _ = case.env().io();
    _ = (try case.sim.envForNode(0)).io();
    _ = try case.sim.endpoint(u8, 0);
    try case.control().tick();
    case.env().record("simcase.value value={}", .{case.app.value});
}

fn simCaseCheck(case: *const SimCase(SimCaseApp)) !void {
    if (case.app.value != 1) return error.BadSimCaseState;
    case.env().record("simcase.check value={}", .{case.app.value});
}

test "runSimCase: initializes app from simulation and deinitializes each replay" {
    sim_case_deinit_count = 0;
    const case_checks = [_]StateCheck(SimCase(SimCaseApp)){
        .{ .name = "sim case is one", .check = simCaseCheck },
    };

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
    });
    defer report.deinit();

    switch (report) {
        .passed => |passed| {
            try std.testing.expectEqual(@as(u8, 2), sim_case_deinit_count);
            try std.testing.expect(std.mem.indexOf(u8, passed.trace, "simcase.value value=1") != null);
            try std.testing.expect(std.mem.indexOf(u8, passed.trace, "simcase.check value=1") != null);
        },
        .failed => return error.UnexpectedRunFailure,
    }
}

test "runSimCase: accepts an infallible scenario" {
    const App = struct { calls: u8 = 0 };
    const Functions = struct {
        fn init(_: World.Simulation) App {
            return .{};
        }

        fn scenario(case: *SimCase(App)) void {
            case.app.calls += 1;
        }
    };

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{},
        .init = Functions.init,
        .scenario = Functions.scenario,
    });
    defer report.deinit();

    switch (report) {
        .passed => {},
        .failed => return error.UnexpectedRunFailure,
    }
}

var pointer_sim_app_deinit_count: u8 = 0;

const PointerSimApp = struct {
    allocator: std.mem.Allocator,

    fn init(_: World.Simulation) !*PointerSimApp {
        const app = try std.testing.allocator.create(PointerSimApp);
        app.* = .{ .allocator = std.testing.allocator };
        return app;
    }

    pub fn deinit(self: *PointerSimApp) void {
        pointer_sim_app_deinit_count += 1;
        self.allocator.destroy(self);
    }
};

fn pointerSimAppScenario(_: *SimCase(*PointerSimApp)) !void {}

test "runSimCase: deinitializes pointer-valued apps after each replay" {
    pointer_sim_app_deinit_count = 0;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{},
        .init = PointerSimApp.init,
        .scenario = pointerSimAppScenario,
    });
    defer report.deinit();

    switch (report) {
        .passed => try std.testing.expectEqual(@as(u8, 2), pointer_sim_app_deinit_count),
        .failed => return error.UnexpectedRunFailure,
    }
}

var teardown_trace_count: u8 = 0;

const TeardownTraceApp = struct {
    env: env_module.Env,

    fn init(sim: World.Simulation) TeardownTraceApp {
        return .{ .env = sim.env };
    }

    pub fn deinit(self: *TeardownTraceApp) void {
        teardown_trace_count += 1;
        self.env.record("app.deinit count={}", .{teardown_trace_count});
    }
};

fn teardownTraceScenario(_: *SimCase(TeardownTraceApp)) !void {}

test "runSimCase: includes app teardown in replay comparison" {
    teardown_trace_count = 0;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{},
        .init = TeardownTraceApp.init,
        .scenario = teardownTraceScenario,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedDeterminismMismatch,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.determinism_mismatch, failure.kind);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "app.deinit count=1") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.second_trace, "app.deinit count=2") != null);
        },
    }
}

test "expectSimPass and expectSimFuzz accept passing cases" {
    const case_checks = [_]StateCheck(SimCase(SimCaseApp)){
        .{ .name = "sim case is one", .check = simCaseCheck },
    };

    try expectSimPass(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
    });

    try expectSimFuzz(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .seeds = 4,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
    });
}

test "expectSimFuzz rejects zero-run campaigns" {
    const App = struct {};
    const Functions = struct {
        fn init(_: World.Simulation) App {
            return .{};
        }

        fn scenario(_: *SimCase(App)) !void {}
    };
    const seed_count: usize = 0;

    try std.testing.expectError(error.InvalidSeedCount, expectSimFuzz(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .seeds = seed_count,
        .simulate = World.SimulateOptions{},
        .init = Functions.init,
        .scenario = Functions.scenario,
    }));
}

fn failingSimCaseCheck(case: *const SimCase(SimCaseApp)) !void {
    case.env().record("simcase.check.fail value={}", .{case.app.value});
    return error.SimCaseInvariantBroken;
}

test "expectSimFailure accepts failing simulation cases" {
    const case_checks = [_]StateCheck(SimCase(SimCaseApp)){
        .{ .name = "sim case fails", .check = failingSimCaseCheck },
    };

    try expectSimFailure(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
        .failure = FailureExpectation{
            .kind = .check_failed,
            .error_name = "SimCaseInvariantBroken",
            .check_name = "sim case fails",
        },
    });
}

test "expectSimFailure rejects a replayable failure with the wrong identity" {
    const case_checks = [_]StateCheck(SimCase(SimCaseApp)){
        .{ .name = "sim case fails", .check = failingSimCaseCheck },
    };

    try std.testing.expectError(error.UnexpectedRunFailure, expectSimFailure(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
        .failure = FailureExpectation{ .error_name = "DifferentFailure" },
    }));
}

const DeadlockApp = struct {
    io: std.Io,

    fn init(sim: World.Simulation) DeadlockApp {
        return .{ .io = sim.env.io() };
    }
};

fn neverCompletes(io: std.Io, word: *u32) void {
    io.futexWaitUncancelable(u32, word, 0);
}

fn awaitDeadlockedFuture(case: *SimCase(DeadlockApp)) !void {
    var word: u32 = 0;
    var future = try std.Io.concurrent(case.app.io, neverCompletes, .{ case.app.io, &word });
    future.await(case.app.io);
}

test "runSimCase: main-context await deadlock is a structured replayable failure" {
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xDEAD10CC,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = awaitDeadlockedFuture,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.scheduler_deadlock, failure.kind);
            try std.testing.expectEqualStrings("Deadlock", failure.error_name.?);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.wait_state waits=0:") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.deadlock") != null);
        },
    }
}

fn groupMemberThatCannotCancel(io: std.Io, word: *u32) std.Io.Cancelable!void {
    io.futexWaitUncancelable(u32, word, 0);
}

fn cancelDeadlockedGroup(case: *SimCase(DeadlockApp)) !void {
    var word: u32 = 0;
    var group: std.Io.Group = .init;
    try group.concurrent(case.app.io, groupMemberThatCannotCancel, .{ case.app.io, &word });
    try std.Io.sleep(case.app.io, .fromNanoseconds(10), .awake);
    group.cancel(case.app.io);
}

test "runSimCase: Group.cancel preserves a scheduler deadlock as a structured failure" {
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xCACE1,
        .tick_ns = 10,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = cancelDeadlockedGroup,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.scheduler_deadlock, failure.kind);
            try std.testing.expectEqualStrings("Deadlock", failure.error_name.?);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.wait_state") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.deadlock") != null);
        },
    }
}

fn nonYieldingTask() void {
    var counter: u64 = 0;
    while (true) {
        counter +%= 1;
        std.mem.doNotOptimizeAway(counter);
    }
}

fn awaitNonYieldingTask(case: *SimCase(DeadlockApp)) !void {
    var future = try std.Io.concurrent(case.app.io, nonYieldingTask, .{});
    future.await(case.app.io);
}

fn runNonYieldingOnMain(case: *SimCase(DeadlockApp)) !void {
    case.env().record("app.progress event=payload", .{});
    nonYieldingTask();
}

fn noOpDeadlockScenario(_: *SimCase(DeadlockApp)) !void {}

fn livelockedTask(io: std.Io) void {
    while (true) {
        std.Io.sleep(io, .fromNanoseconds(10), .awake) catch return;
    }
}

fn awaitLivelockedTask(case: *SimCase(DeadlockApp)) !void {
    var future = try std.Io.concurrent(case.app.io, livelockedTask, .{case.app.io});
    future.await(case.app.io);
}

test "runSimCase: watchdog classifies a non-yielding task and preserves its trace" {
    if (!watchdog_supported) return error.SkipZigTest;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xBAD1009,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = awaitNonYieldingTask,
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 20 * std.time.ns_per_ms,
            .run_timeout_ns = 500 * std.time.ns_per_ms,
            .trace_capacity = 64 * 1024,
        },
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.non_yielding, failure.kind);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.select") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "watchdog.non_yielding task=0") != null);
        },
    }
}

test "runSimCase: watchdog contains non-yielding main-context application code" {
    if (!watchdog_supported) return error.SkipZigTest;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xBAD1CA11,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = runNonYieldingOnMain,
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 20 * std.time.ns_per_ms,
            .run_timeout_ns = 500 * std.time.ns_per_ms,
            .trace_capacity = 64 * 1024,
        },
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.non_yielding, failure.kind);
            try std.testing.expectEqual(watchdog_module.retainedTraceEventCount(failure.first_trace), failure.first_event_count);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "app.progress event=payload") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "watchdog.non_yielding task=main") != null);
        },
    }
}

test "runSimCase: watchdog wait tolerates inherited SIGCHLD ignore" {
    if (comptime !watchdog_supported or std.posix.Sigaction == void) return error.SkipZigTest;

    var old_action: std.posix.Sigaction = undefined;
    const ignored_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.CHLD, &ignored_action, &old_action);
    defer std.posix.sigaction(.CHLD, &old_action, null);

    try expectSimPass(.{
        .allocator = std.testing.allocator,
        .seed = 0x51C41D,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = noOpDeadlockScenario,
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 100 * std.time.ns_per_ms,
            .run_timeout_ns = 1 * std.time.ns_per_s,
            .trace_capacity = 64 * 1024,
        },
    });
}

test "expectSimFailure keeps exact failure identity across watchdog isolation" {
    if (!watchdog_supported) return error.SkipZigTest;

    const case_checks = [_]StateCheck(SimCase(SimCaseApp)){
        .{ .name = "sim case fails", .check = failingSimCaseCheck },
    };
    try expectSimFailure(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{ .network = .{ .nodes = 1 } },
        .init = SimCaseApp.init,
        .scenario = simCaseScenario,
        .checks = &case_checks,
        .failure = FailureExpectation{
            .kind = .check_failed,
            .error_name = "SimCaseInvariantBroken",
            .check_name = "sim case fails",
        },
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 100 * std.time.ns_per_ms,
            .run_timeout_ns = 1 * std.time.ns_per_s,
            .trace_capacity = 64 * 1024,
        },
    });
}

test "runSimCase: watchdog distinguishes a yielding livelock" {
    if (!watchdog_supported) return error.SkipZigTest;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0x11FE10CC,
        .tick_ns = 10,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = awaitLivelockedTask,
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 100 * std.time.ns_per_ms,
            .run_timeout_ns = 1 * std.time.ns_per_s,
            .trace_capacity = 4 * 1024,
        },
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.livelock, failure.kind);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "scheduler.timeout") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "watchdog.livelock task=0") != null);
        },
    }
}

test "runSimCase: watchdog total-time livelock replays compatible trace prefixes" {
    if (!watchdog_supported) return error.SkipZigTest;

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0x71AE0CC,
        .tick_ns = 10,
        .simulate = World.SimulateOptions{},
        .init = DeadlockApp.init,
        .scenario = awaitLivelockedTask,
        .watchdog = WatchdogOptions{
            .stall_timeout_ns = 100 * std.time.ns_per_ms,
            .run_timeout_ns = 100 * std.time.ns_per_ms,
            .trace_capacity = 64 * 1024 * 1024,
        },
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.livelock, failure.kind);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "watchdog.livelock task=0") != null);
        },
    }
}

const FallibleSimApp = struct {
    fn init(_: World.Simulation) !FallibleSimApp {
        return error.SimInitFailed;
    }
};

fn unreachableSimCaseScenario(_: *SimCase(FallibleSimApp)) !void {
    return error.UnreachableSimScenario;
}

test "runSimCase: init errors become scenario failures" {
    const case_checks = [_]StateCheck(SimCase(FallibleSimApp)){};

    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 1234,
        .simulate = World.SimulateOptions{},
        .init = FallibleSimApp.init,
        .scenario = unreachableSimCaseScenario,
        .checks = &case_checks,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.scenario_error, failure.kind);
            try std.testing.expectEqualStrings("SimInitFailed", failure.error_name.?);
            try std.testing.expect(std.mem.indexOf(u8, failure.first_trace, "world.init") != null);
        },
    }
}

const ReplaySiteDivergenceApp = struct {
    second_execution: bool,
    var execution_count: usize = 0;

    fn init(_: World.Simulation) ReplaySiteDivergenceApp {
        const second_execution = execution_count != 0;
        execution_count += 1;
        return .{ .second_execution = second_execution };
    }
};

fn divergeAtSemanticSite(case: *SimCase(ReplaySiteDivergenceApp)) !void {
    if (case.app.second_execution) {
        _ = try case.control().world.chooseIntLessThan("scheduler.wake", usize, 3);
    } else {
        _ = try case.control().world.chooseIntLessThan("scheduler.select", usize, 3);
    }
}

test "runSimCase: second execution exact-replays the first decision tape" {
    ReplaySiteDivergenceApp.execution_count = 0;
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xDEC1DE,
        .simulate = World.SimulateOptions{},
        .init = ReplaySiteDivergenceApp.init,
        .scenario = divergeAtSemanticSite,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.replay_diverged, failure.kind);
            try std.testing.expectEqual(@as(usize, 1), failure.decision_tape.entries.len);
            try std.testing.expectEqualStrings(
                "scheduler.select",
                failure.decision_tape.entries[0].site_id,
            );
            const divergence = failure.replay_divergence.?;
            try std.testing.expectEqual(
                decision_module.DivergenceKind.site_mismatch,
                divergence.kind,
            );
            try std.testing.expectEqual(@as(usize, 0), divergence.tape_index);
            try std.testing.expectEqualStrings("scheduler.select", divergence.expected.?.site_id);
            try std.testing.expectEqualStrings("scheduler.wake", divergence.actual.?.site_id);
            try std.testing.expectEqual(
                divergence.expected.?.preceding_event_index,
                divergence.actual.?.preceding_event_index,
            );
        },
    }
}

const ReplayRemainingApp = struct {
    second_execution: bool,
    var execution_count: usize = 0;

    fn init(_: World.Simulation) ReplayRemainingApp {
        const second_execution = execution_count != 0;
        execution_count += 1;
        return .{ .second_execution = second_execution };
    }
};

fn leaveDecisionUnconsumed(case: *SimCase(ReplayRemainingApp)) !void {
    if (!case.app.second_execution) {
        _ = try case.control().world.chooseBool("network.drop");
    }
}

test "runSimCase: exact replay rejects an unconsumed tape suffix" {
    ReplayRemainingApp.execution_count = 0;
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0xDEC1DE,
        .simulate = World.SimulateOptions{},
        .init = ReplayRemainingApp.init,
        .scenario = leaveDecisionUnconsumed,
    });
    defer report.deinit();

    switch (report) {
        .passed => return error.ExpectedRunFailure,
        .failed => |failure| {
            try std.testing.expectEqual(RunFailureKind.replay_diverged, failure.kind);
            try std.testing.expectEqual(
                decision_module.DivergenceKind.tape_remaining,
                failure.replay_divergence.?.kind,
            );
            try std.testing.expectEqualStrings(
                "network.drop",
                failure.replay_divergence.?.expected.?.site_id,
            );
            try std.testing.expectEqual(@as(?decision_module.Request, null), failure.replay_divergence.?.actual);
        },
    }
}

const DecisionTapePassApp = struct {
    fn init(_: World.Simulation) DecisionTapePassApp {
        return .{};
    }
};

fn recordPassingDecision(case: *SimCase(DecisionTapePassApp)) !void {
    _ = try case.control().world.chooseBool("network.drop");
}

test "runSimCase: passing report owns the first execution decision tape" {
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0x7A9E,
        .simulate = World.SimulateOptions{},
        .init = DecisionTapePassApp.init,
        .scenario = recordPassingDecision,
    });
    defer report.deinit();

    switch (report) {
        .passed => |passed| {
            try std.testing.expectEqual(@as(usize, 1), passed.decision_tape.entries.len);
            try std.testing.expectEqualStrings(
                "network.drop",
                passed.decision_tape.entries[0].site_id,
            );
        },
        .failed => return error.ExpectedRunPass,
    }
}

const SchedulerTapeApp = struct {
    io: std.Io,
    first: u8 = 0,
    second: u8 = 0,

    fn init(sim: World.Simulation) SchedulerTapeApp {
        return .{ .io = sim.env.io() };
    }
};

fn incrementTapeValue(value: *u8) void {
    value.* += 1;
}

fn runSchedulerTapeScenario(case: *SimCase(SchedulerTapeApp)) !void {
    var first = try std.Io.concurrent(case.app.io, incrementTapeValue, .{&case.app.first});
    var second = try std.Io.concurrent(case.app.io, incrementTapeValue, .{&case.app.second});
    first.await(case.app.io);
    second.await(case.app.io);
}

test "runSimCase: scheduler decisions use stable tape sites" {
    var report = try runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 0x5C4ED,
        .simulate = World.SimulateOptions{ .task_start_jitter_ns = 3 },
        .init = SchedulerTapeApp.init,
        .scenario = runSchedulerTapeScenario,
    });
    defer report.deinit();

    switch (report) {
        .passed => |passed| {
            var start_jitter_count: usize = 0;
            var select_count: usize = 0;
            for (passed.decision_tape.entries) |entry| {
                if (std.mem.eql(u8, entry.site_id, "scheduler.start_jitter")) {
                    start_jitter_count += 1;
                } else if (std.mem.eql(u8, entry.site_id, "scheduler.select")) {
                    select_count += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 2), start_jitter_count);
            try std.testing.expect(select_count >= 2);
        },
        .failed => return error.ExpectedRunPass,
    }
}

fn compareOwnershipAllocationCase(allocator: std.mem.Allocator, first_failed: bool, second_failed: bool, differs: bool) !void {
    var world = try World.init(std.testing.allocator, .{ .seed = 7 });
    defer world.deinit();
    _ = try world.chooseBool("ownership.choice");
    var first = try execution.Result.capture(allocator, &world, if (first_failed) .{ .kind = .check_failed, .error_name = "Primary", .check_name = "owned check" } else null);
    errdefer first.deinit();
    if (differs) try world.record("ownership.second", .{});
    const second = try execution.Result.capture(allocator, &world, if (second_failed) .{ .kind = .check_failed, .error_name = "Primary", .check_name = "owned check" } else null);
    const result = compareRunOnceResults(allocator, .{ .seed = 7, .name = "owned options", .tags = &.{"tag"}, .attributes = &.{runAttribute("key", "value")} }, .{}, first, second);
    first = .{ .allocator = allocator, .trace = &.{}, .event_count = 0 };
    var report = try result;
    defer report.deinit();
    try std.testing.expect((report == .passed) == (!first_failed and !second_failed and !differs));
}

test "execution result comparison owns all outcome pairs across allocation failure" {
    for ([_]bool{ false, true }) |first_failed| {
        for ([_]bool{ false, true }) |second_failed| {
            for ([_]bool{ false, true }) |differs| {
                try std.testing.checkAllAllocationFailures(std.testing.allocator, compareOwnershipAllocationCase, .{ first_failed, second_failed, differs });
            }
        }
    }
}

test "properties: successful check cannot hide a scheduler deadlock" {
    const Checks = struct {
        fn scenario(_: *SimCase(DeadlockApp)) void {}
        fn deadlock(state: *const SimCase(DeadlockApp)) !void {
            var word: u32 = 0;
            var future = try std.Io.concurrent(state.app.io, neverCompletes, .{ state.app.io, &word });
            future.await(state.app.io);
        }
    };
    inline for (.{ CheckPhase.after_init, CheckPhase.after_scenario }) |phase| {
        const checks = [_]StateCheck(SimCase(DeadlockApp)){
            .{ .name = "scheduler.failure", .phase = phase, .check = Checks.deadlock },
        };
        try expectSimFailure(.{
            .allocator = std.testing.allocator,
            .simulate = World.SimulateOptions{},
            .init = DeadlockApp.init,
            .scenario = Checks.scenario,
            .checks = &checks,
            .failure = FailureExpectation{ .kind = .scheduler_deadlock, .error_name = "Deadlock" },
        });
    }
}

test "runner configs: a misspelled field is reported by name" {
    // Entry points turn a non-null result into a compile error naming it.
    const Misspelled = @TypeOf(.{ .allocator = std.testing.allocator, .chekcs = {} });
    try std.testing.expectEqualStrings("chekcs", comptime unknownConfigField(Misspelled, &.{}).?);
    const Fuzz = @TypeOf(.{ .allocator = std.testing.allocator, .checks = {}, .seeds = 1 });
    try std.testing.expectEqualStrings("seeds", comptime unknownConfigField(Fuzz, &.{}).?);
    try std.testing.expect(comptime unknownConfigField(Fuzz, &.{"seeds"}) == null);
}
