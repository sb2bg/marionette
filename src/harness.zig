//! One typed harness built once from an app, a scenario, and its checks.
//!
//! ```zig
//! const H = mar.Harness(.{ .init = App.init, .scenario = App.scenario, .checks = &checks });
//! var report = try H.run(allocator, .{ .seed = 42 });
//! var replayed = try H.replay(allocator, &capsule, identity);
//! ```
//!
//! Every entry point (run, expectations, fuzz, replay, reduction, campaigns,
//! and crash-point sweeps) uses the same initializer, scenario, and checks, so
//! a capsule can never be replayed against different checks. Simulation
//! options default to the harness's `simulate`, or to `.{}`.
//!
//! `must_reach` is enforced by seed loops and crash sweeps. Campaigns
//! report counts and let the caller enforce them with `Summary.requireReached`.

const std = @import("std");

const campaign_module = @import("campaign.zig");
const clock_module = @import("clock.zig");
const crash_points_module = @import("crash_points.zig");
const reduce_module = @import("reduce.zig");
const replay_module = @import("replay.zig");
const run_module = @import("run.zig");
const testing_module = @import("testing.zig");
const env_module = @import("env.zig");
const trace_summary = @import("trace_summary.zig");
const run_types = @import("run_types.zig");
const seed_module = @import("seed.zig");
const World = @import("world.zig").World;

pub fn Harness(comptime spec: anytype) type {
    const Spec = @TypeOf(spec);
    comptime {
        if (!@hasField(Spec, "init")) @compileError("Harness spec requires `init`");
        if (!@hasField(Spec, "scenario")) @compileError("Harness spec requires `scenario`");
        for (std.meta.fieldNames(Spec)) |name| {
            const known = std.mem.eql(u8, name, "init") or std.mem.eql(u8, name, "scenario") or
                std.mem.eql(u8, name, "checks") or std.mem.eql(u8, name, "simulate") or
                std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "capture") or
                std.mem.eql(u8, name, "Input") or std.mem.eql(u8, name, "must_reach");
            if (!known) @compileError("Harness spec has unknown field `" ++ name ++ "`");
        }
    }
    const App = run_module.appTypeFromSimInit(spec.init);
    const Case = run_module.SimCase(App);
    const Check = run_module.StateCheck(Case);
    const has_capture = @hasField(Spec, "capture");
    const Outcome = if (has_capture) CaptureOutcome(spec.capture) else void;
    const outcome_has_deinit = if (has_capture) std.meta.hasMethod(Outcome, "deinit") else false;

    const Capturing = struct {
        threadlocal var allocator: ?std.mem.Allocator = null;
        threadlocal var slot: ?Outcome = null;

        fn release() void {
            if (slot) |*outcome| {
                if (comptime outcome_has_deinit) outcome.deinit();
                slot = null;
            }
        }

        fn scenario(case: *Case) anyerror!void {
            const Return = @typeInfo(@TypeOf(spec.scenario)).@"fn".return_type.?;
            if (comptime @typeInfo(Return) == .error_union) try spec.scenario(case) else spec.scenario(case);
            // Capture runs in every execution, replay included, so its errors
            // and recordings belong to the run whether or not the caller
            // keeps the outcome.
            const outcome = try spec.capture(case, allocator orelse case.control().harnessAllocator());
            if (allocator == null) return discard(outcome);
            // The runner executes twice; keep the latest outcome.
            release();
            slot = outcome;
        }

        fn discard(outcome: Outcome) void {
            var owned = outcome;
            if (comptime outcome_has_deinit) owned.deinit();
            _ = &owned;
        }
    };
    const scenario_fn = if (has_capture) Capturing.scenario else spec.scenario;
    const Input = if (@hasField(Spec, "Input")) spec.Input else void;
    const has_input = Input != void;

    const Inputs = struct {
        threadlocal var current: ?Input = null;
    };

    return struct {
        /// The typed per-run input, or `void` without one.
        pub const InputType = Input;

        /// Attribute key that carries the JSON-encoded input in traces and
        /// capsules.
        pub const input_attribute = "harness.input";

        /// The current run's input. Call from `init`, the scenario, checks,
        /// or `capture`; the input is set for every execution and replay.
        pub fn input() Input {
            if (!has_input) @compileError("input() requires an `Input` type in the Harness spec");
            return Inputs.current orelse @panic("Harness.input() called outside a run of this harness");
        }

        /// What `capture` returns, or `void` without one.
        pub const CapturedOutcome = Outcome;

        /// A report plus the outcome `capture` extracted from the app state
        /// at the end of the scenario. The outcome is null when the scenario
        /// failed or ran in a watchdog worker. Call `deinit`.
        pub const Captured = struct {
            report: run_types.RunReport,
            outcome: ?Outcome,

            pub fn deinit(self: *Captured) void {
                self.report.deinit();
                if (self.outcome) |*outcome| {
                    if (comptime outcome_has_deinit) outcome.deinit();
                }
                self.* = undefined;
            }
        };

        /// Run once and return the report with the captured outcome. The
        /// harness spec must define `capture: fn (*SimCase(App),
        /// std.mem.Allocator) !Outcome`; an outcome with `deinit` owns its
        /// allocations.
        pub fn runCapture(allocator: std.mem.Allocator, options: Options) !Captured {
            if (!has_capture) @compileError("runCapture requires a `capture` field in the Harness spec");
            Capturing.allocator = allocator;
            defer Capturing.allocator = null;
            errdefer Capturing.release();
            const report = try run(allocator, options);
            const outcome = Capturing.slot;
            Capturing.slot = null;
            return .{ .report = report, .outcome = if (report == .passed) outcome else blk: {
                if (outcome) |value| {
                    var owned = value;
                    if (comptime outcome_has_deinit) owned.deinit();
                }
                break :blk null;
            } };
        }

        pub const AppType = App;
        pub const CaseType = Case;
        pub const checks: []const Check = if (@hasField(Spec, "checks")) spec.checks else &.{};
        pub const default_simulate: World.SimulateOptions = if (@hasField(Spec, "simulate")) spec.simulate else .{};
        pub const default_name: ?[]const u8 = if (@hasField(Spec, "name")) spec.name else null;
        /// States that `fuzz`, `sweepCrashPoints`, and `campaign` must reach.
        pub const must_reach: []const []const u8 = if (@hasField(Spec, "must_reach")) blk: {
            for (spec.must_reach) |name| env_module.validateReachName(name);
            break :blk spec.must_reach;
        } else &.{};

        /// Per-run options. Everything else comes from the harness.
        pub const Options = struct {
            seed: u64 = 0,
            seed_schedule: []const seed_module.SeedCutover = &.{},
            start_ns: clock_module.Timestamp = 0,
            tick_ns: clock_module.Duration = clock_module.default_tick_ns,
            /// Overrides the harness's run name.
            name: ?[]const u8 = null,
            tags: []const []const u8 = &.{},
            attributes: []const run_types.RunAttribute = &.{},
            watchdog: ?run_types.WatchdogOptions = null,
            check_resources: bool = false,
            /// Overrides the harness's simulation options for this run.
            simulate: ?World.SimulateOptions = null,
            /// The run's typed input (required when the spec has `Input`).
            /// It is recorded as the `harness.input` attribute, so a capsule
            /// replays with the same input.
            input: if (has_input) ?Input else void = if (has_input) null else {},
        };

        fn config(allocator: std.mem.Allocator, options: Options) Config {
            return .{
                .allocator = allocator,
                .simulate = options.simulate orelse default_simulate,
                .seed = options.seed,
                .seed_schedule = options.seed_schedule,
                .start_ns = options.start_ns,
                .tick_ns = options.tick_ns,
                .name = options.name orelse default_name,
                .tags = options.tags,
                .attributes = options.attributes,
                .watchdog = options.watchdog,
                .check_resources = options.check_resources,
            };
        }

        const Config = struct {
            allocator: std.mem.Allocator,
            simulate: World.SimulateOptions,
            comptime init: @TypeOf(spec.init) = spec.init,
            comptime scenario: @TypeOf(scenario_fn) = scenario_fn,
            comptime checks: []const Check = checks,
            seed: u64,
            seed_schedule: []const seed_module.SeedCutover,
            start_ns: clock_module.Timestamp,
            tick_ns: clock_module.Duration,
            name: ?[]const u8,
            tags: []const []const u8,
            attributes: []const run_types.RunAttribute,
            watchdog: ?run_types.WatchdogOptions,
            check_resources: bool,
        };

        const ArtifactConfig = struct {
            allocator: std.mem.Allocator,
            simulate: World.SimulateOptions,
            comptime init: @TypeOf(spec.init) = spec.init,
            comptime scenario: @TypeOf(scenario_fn) = scenario_fn,
            comptime checks: []const Check = checks,
            seed: u64,
            seed_schedule: []const seed_module.SeedCutover,
            start_ns: clock_module.Timestamp,
            tick_ns: clock_module.Duration,
            name: ?[]const u8,
            tags: []const []const u8,
            attributes: []const run_types.RunAttribute,
            watchdog: ?run_types.WatchdogOptions,
            check_resources: bool,
            artifacts: @import("artifact.zig").Options,
        };

        /// Run once (with its exact second execution) and return the report.
        pub fn run(allocator: std.mem.Allocator, options: Options) !run_types.RunReport {
            if (!has_input) return run_module.runSimCase(config(allocator, options));
            var scope = try InputScope.begin(allocator, options);
            defer scope.end();
            return run_module.runSimCase(config(allocator, scope.options));
        }

        /// Sets the current input and appends its attribute for one call.
        const InputScope = struct {
            allocator: std.mem.Allocator,
            options: Options,
            json: []u8 = &.{},
            attributes: []run_types.RunAttribute = &.{},

            fn begin(allocator: std.mem.Allocator, options: Options) !InputScope {
                const value = options.input orelse return error.HarnessInputRequired;
                // Replay decodes the first `harness.input` attribute; a
                // caller's own would shadow the real input.
                for (options.attributes) |attribute| {
                    if (std.mem.eql(u8, attribute.key, input_attribute)) return error.ReservedRunAttribute;
                }
                const json = std.json.Stringify.valueAlloc(allocator, value, .{}) catch return error.OutOfMemory;
                errdefer allocator.free(json);
                const attributes = try allocator.alloc(run_types.RunAttribute, options.attributes.len + 1);
                @memcpy(attributes[0..options.attributes.len], options.attributes);
                attributes[options.attributes.len] = run_types.runAttribute(input_attribute, @as([]const u8, json));
                var scoped = options;
                scoped.attributes = attributes;
                Inputs.current = value;
                return .{ .allocator = allocator, .options = scoped, .json = json, .attributes = attributes };
            }

            fn end(self: *InputScope) void {
                Inputs.current = null;
                self.allocator.free(self.attributes);
                self.allocator.free(self.json);
            }
        };

        /// Decode a capsule's recorded input and make it current for replay.
        const ReplayInput = struct {
            parsed: ?std.json.Parsed(Input) = null,

            fn begin(allocator: std.mem.Allocator, capsule: *const replay_module.Capsule) !ReplayInput {
                if (!has_input) return .{};
                for (capsule.options().attributes) |attribute| {
                    if (!std.mem.eql(u8, attribute.key, input_attribute)) continue;
                    const json = switch (attribute.value) {
                        .string => |text| text,
                        else => return error.InvalidHarnessInput,
                    };
                    const parsed = std.json.parseFromSlice(Input, allocator, json, .{ .allocate = .alloc_always }) catch
                        return error.InvalidHarnessInput;
                    Inputs.current = parsed.value;
                    return .{ .parsed = parsed };
                }
                return error.HarnessInputRequired;
            }

            fn end(self: *ReplayInput) void {
                if (!has_input) return;
                Inputs.current = null;
                if (self.parsed) |*parsed| parsed.deinit();
            }
        };

        /// Run and write replayable artifacts for a failure.
        pub fn runWithArtifacts(
            allocator: std.mem.Allocator,
            options: Options,
            artifacts: @import("artifact.zig").Options,
        ) !run_types.RunReport {
            var scope: ?InputScope = if (has_input) try InputScope.begin(allocator, options) else null;
            defer if (scope) |*active| active.end();
            const base = config(allocator, if (scope) |active| active.options else options);
            const with: ArtifactConfig = .{
                .allocator = base.allocator,
                .simulate = base.simulate,
                .seed = base.seed,
                .seed_schedule = base.seed_schedule,
                .start_ns = base.start_ns,
                .tick_ns = base.tick_ns,
                .name = base.name,
                .tags = base.tags,
                .attributes = base.attributes,
                .watchdog = base.watchdog,
                .check_resources = base.check_resources,
                .artifacts = artifacts,
            };
            return run_module.runSimCase(with);
        }

        /// Expect the run to pass; prints the failure summary otherwise.
        pub fn expectPass(allocator: std.mem.Allocator, options: Options) !void {
            var report = try run(allocator, options);
            defer report.deinit();
            switch (report) {
                .passed => {},
                .failed => |failure| {
                    failure.print();
                    return error.ExpectedRunPass;
                },
            }
        }

        /// Expect the run to fail as `expectation` describes.
        pub fn expectFailure(
            allocator: std.mem.Allocator,
            options: Options,
            expectation: run_types.FailureExpectation,
        ) !void {
            var report = try run(allocator, options);
            defer report.deinit();
            switch (report) {
                .passed => return error.ExpectedRunFailure,
                .failed => |failure| if (!expectation.matches(failure)) {
                    failure.print();
                    return error.UnexpectedRunFailure;
                },
            }
        }

        pub const FuzzOptions = struct {
            /// Deterministic seeds derived from `Options.seed`.
            seeds: usize,
            /// Partition the original `seeds` cases across isolated workers.
            shard: seed_module.Shard = .{},
            /// Run exactly this seed instead, as a failure reported it.
            /// Wire it to `-Dmarionette-seed` with `addReproOptions`.
            rerun: ?u64 = null,
        };

        /// Run many deterministic seeds, or rerun one. A failure prints its
        /// summary and the build option that reruns it. When every seed
        /// passes, a state in `must_reach` that none reached fails with
        /// `RequiredStateUnreached`; a shard checks only its own seeds.
        pub fn fuzz(allocator: std.mem.Allocator, options: Options, fuzz_options: FuzzOptions) !void {
            if (fuzz_options.rerun) |seed| {
                var rerun_options = options;
                rerun_options.seed = seed;
                return expectPass(allocator, rerun_options);
            }
            if (fuzz_options.seeds == 0) return error.InvalidSeedCount;
            try fuzz_options.shard.validate();
            var seen: [must_reach.len]bool = @splat(false);
            var ordinal: u64 = 0;
            while (fuzz_options.shard.caseIndex(fuzz_options.seeds, ordinal)) |iteration| : (ordinal += 1) {
                var iteration_options = options;
                iteration_options.seed = run_module.fuzzSeed(options.seed, iteration);
                var report = try run(allocator, iteration_options);
                defer report.deinit();
                switch (report) {
                    .passed => |passed| try trace_summary.markReached(passed.trace, must_reach, &seen),
                    .failed => |failure| {
                        std.debug.print(
                            "marionette harness fuzz failure: seed={} iteration={}; rerun with -Dmarionette-seed={}\n",
                            .{ iteration_options.seed, iteration, iteration_options.seed },
                        );
                        failure.print();
                        return error.ExpectedRunPass;
                    },
                }
            }
            if (ordinal == 0) return;
            try run_module.requireReached("harness fuzz", must_reach, &seen);
        }

        /// Run one case whose simulator decisions come from
        /// `std.testing.fuzz` input instead of the seeded random stream:
        /// scheduling, faults, and random draws. The report's decision tape
        /// records them, so a failure encodes as a replay capsule that
        /// replays and reduces (`reduceCapsule`) without the fuzzer. The
        /// seed does not reproduce such a run.
        pub fn runFuzzInput(allocator: std.mem.Allocator, options: Options, smith: *std.testing.Smith) !run_types.RunReport {
            if (options.watchdog != null) return error.FuzzInputWithWatchdog;
            run_module.first_execution_source = testing_module.fuzzDecisions(smith);
            defer run_module.first_execution_source = null;
            return run(allocator, options);
        }

        /// As `runFuzzInput`, writing replayable artifacts for a failure.
        pub fn runFuzzInputWithArtifacts(
            allocator: std.mem.Allocator,
            options: Options,
            smith: *std.testing.Smith,
            artifacts: @import("artifact.zig").Options,
        ) !run_types.RunReport {
            if (options.watchdog != null) return error.FuzzInputWithWatchdog;
            run_module.first_execution_source = testing_module.fuzzDecisions(smith);
            defer run_module.first_execution_source = null;
            return runWithArtifacts(allocator, options, artifacts);
        }

        /// Expect a fuzz-input case to pass, for a `std.testing.fuzz` test
        /// function. A failure prints its summary.
        pub fn expectFuzzInputPass(allocator: std.mem.Allocator, options: Options, smith: *std.testing.Smith) !void {
            var report = try runFuzzInput(allocator, options, smith);
            defer report.deinit();
            switch (report) {
                .passed => {},
                .failed => |failure| {
                    std.debug.print(
                        "marionette fuzz input failure: the fuzzer chose its decisions, so the seed does not rerun it; " ++
                            "use runFuzzInputWithArtifacts to keep a replay capsule\n",
                        .{},
                    );
                    failure.print();
                    return error.ExpectedRunPass;
                },
            }
        }

        /// Replay a capsule against this harness's initializer, scenario,
        /// and checks.
        pub fn replay(
            allocator: std.mem.Allocator,
            capsule: *const replay_module.Capsule,
            identity: replay_module.Identity,
        ) !run_types.RunReport {
            var replay_input = try ReplayInput.begin(allocator, capsule);
            defer replay_input.end();
            return run_module.replaySimCase(.{
                .allocator = allocator,
                .init = spec.init,
                .scenario = scenario_fn,
                .checks = checks,
            }, capsule, identity);
        }

        /// Run, then reduce the failure's semantic decisions within a budget.
        pub fn reduce(
            allocator: std.mem.Allocator,
            options: Options,
            reduction: reduce_module.Options,
        ) !reduce_module.Result {
            if (!has_input) return reduce_module.reduceSimCase(config(allocator, options), reduction);
            var scope = try InputScope.begin(allocator, options);
            defer scope.end();
            return reduce_module.reduceSimCase(config(allocator, scope.options), reduction);
        }

        /// Reduce a retained capsule in this process.
        pub fn reduceCapsule(
            allocator: std.mem.Allocator,
            capsule: *const replay_module.Capsule,
            identity: replay_module.Identity,
            reduction: reduce_module.Options,
        ) !reduce_module.Result {
            var replay_input = try ReplayInput.begin(allocator, capsule);
            defer replay_input.end();
            return reduce_module.reduceCapsule(.{
                .allocator = allocator,
                .init = spec.init,
                .scenario = scenario_fn,
                .checks = checks,
            }, capsule, identity, reduction);
        }

        /// Run an unattended seed campaign.
        pub fn campaign(
            allocator: std.mem.Allocator,
            options: Options,
            campaign_options: campaign_module.Options,
        ) !campaign_module.Summary {
            var with = campaign_options;
            if (with.must_reach.len == 0) with.must_reach = must_reach;
            if (!has_input) return campaign_module.runCampaign(config(allocator, options), with);
            var scope = try InputScope.begin(allocator, options);
            defer scope.end();
            return campaign_module.runCampaign(config(allocator, scope.options), with);
        }

        /// Sweep disk crash points across the scenario's armed region.
        pub fn sweepCrashPoints(
            allocator: std.mem.Allocator,
            options: Options,
            sweep: crash_points_module.Options,
        ) !crash_points_module.Result {
            var with = sweep;
            if (with.must_reach.len == 0) with.must_reach = must_reach;
            if (!has_input) return crash_points_module.sweepCrashPoints(config(allocator, options), with);
            var scope = try InputScope.begin(allocator, options);
            defer scope.end();
            return crash_points_module.sweepCrashPoints(config(allocator, scope.options), with);
        }

        /// Expect every crash point to pass.
        pub fn expectCrashPointsPass(
            allocator: std.mem.Allocator,
            options: Options,
            sweep: crash_points_module.Options,
        ) !void {
            var result = try sweepCrashPoints(allocator, options, sweep);
            defer result.deinit();
            if (result.failure) |failure| {
                failure.failed.print();
                return error.ExpectedRunPass;
            }
        }
    };
}

fn CaptureOutcome(comptime capture: anytype) type {
    const Return = @typeInfo(@TypeOf(capture)).@"fn".return_type.?;
    return switch (@typeInfo(Return)) {
        .error_union => |info| info.payload,
        else => Return,
    };
}
