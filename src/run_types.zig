//! Public run data types and metadata helpers.

const std = @import("std");

const clock_module = @import("clock.zig");
const seed_module = @import("seed.zig");
const decision_module = @import("decision.zig");
const world_module = @import("world.zig");
const World = world_module.World;

/// Replay-visible scalar attribute value.
pub const RunAttributeValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    boolean: bool,
    float: f64,

    /// Preserve the tagged union shape, using JSON strings for nonfinite floats.
    /// Zig's generic float serializer can emit bare `inf`, which is not JSON.
    pub fn jsonStringify(self: RunAttributeValue, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField(@tagName(self));
        switch (self) {
            .float => |value| {
                if (std.math.isFinite(value)) {
                    try writer.write(value);
                } else if (std.math.isNan(value)) {
                    try writer.write(if (std.math.signbit(value)) "-nan" else "nan");
                } else {
                    try writer.write(if (std.math.signbit(value)) "-inf" else "inf");
                }
            },
            inline else => |value| try writer.write(value),
        }
        try writer.endObject();
    }

    pub fn write(self: RunAttributeValue, writer: anytype) !void {
        switch (self) {
            .string => |value| {
                try writer.print("string:", .{});
                try world_module.writeEscapedTraceText(writer, value, true);
            },
            .int => |value| try writer.print("int:{}", .{value}),
            .uint => |value| try writer.print("uint:{}", .{value}),
            .boolean => |value| try writer.print("bool:{}", .{value}),
            .float => |value| try writer.print("float:{e}", .{value}),
        }
    }
};

/// Replay-visible typed attribute attached to a run.
///
/// Keys should be stable scalar text. Values keep their type so tooling does
/// not need to infer meaning from presentation strings.
pub const RunAttribute = struct {
    key: []const u8,
    value: RunAttributeValue,

    pub fn write(self: RunAttribute, writer: anytype) !void {
        try writer.writeAll("run.attribute key=");
        try world_module.writeEscapedTraceText(writer, self.key, false);
        try writer.writeAll(" value=");
        try self.value.write(writer);
    }
};

/// Build one replay-visible typed attribute from a scalar value.
pub fn runAttribute(key: []const u8, value: anytype) RunAttribute {
    return .{ .key = key, .value = runAttributeValue(value) };
}

fn runAttributeValue(value: anytype) RunAttributeValue {
    const Value = @TypeOf(value);
    return switch (@typeInfo(Value)) {
        .bool => .{ .boolean = value },
        .int => |int_info| switch (int_info.signedness) {
            .signed => .{ .int = @intCast(value) },
            .unsigned => .{ .uint = @intCast(value) },
        },
        .comptime_int => if (value < 0)
            .{ .int = @intCast(value) }
        else
            .{ .uint = @intCast(value) },
        .float, .comptime_float => .{ .float = @floatCast(value) },
        .pointer => |pointer_info| stringAttributeValue(Value, pointer_info, value),
        .array => |array_info| {
            if (array_info.child != u8) {
                @compileError("run attribute arrays must be u8 strings");
            }
            return .{ .string = value[0..array_info.len] };
        },
        else => @compileError("unsupported run attribute value type: " ++ @typeName(Value)),
    };
}

fn stringAttributeValue(comptime Value: type, comptime pointer_info: std.builtin.Type.Pointer, value: Value) RunAttributeValue {
    switch (pointer_info.size) {
        .slice => {
            if (pointer_info.child != u8) {
                @compileError("run attribute slices must be []const u8 strings");
            }
            return .{ .string = value };
        },
        .one => switch (@typeInfo(pointer_info.child)) {
            .array => |array_info| {
                if (array_info.child != u8) {
                    @compileError("run attribute pointers-to-array must point to u8 strings");
                }
                return .{ .string = value[0..array_info.len] };
            },
            else => @compileError("unsupported run attribute pointer type: " ++ @typeName(Value)),
        },
        else => @compileError("unsupported run attribute pointer type: " ++ @typeName(Value)),
    }
}

/// Deterministic application lifecycle boundaries for state checks.
pub const CheckPhase = enum {
    after_init,
    after_scenario,
    both,
    checkpoint,
    always,
};

/// Named property over user-owned scenario state.
pub fn StateCheck(comptime State: type) type {
    return struct {
        /// Stable property ID included in failure reports and capsules.
        /// Must be nonempty and unique within the case's checks.
        name: []const u8,
        /// Select lifecycle boundaries, explicit checkpoints, or all safe points.
        /// Checks run in declaration order, before application teardown.
        phase: CheckPhase = .after_scenario,
        /// Check function. It may inspect state and record through authorities
        /// owned by the state.
        check: *const fn (*const State) anyerror!void,
    };
}

/// Configuration for one deterministic scenario run.
pub const RunOptions = struct {
    /// Initial seed for the world's random stream.
    seed: u64,
    /// Ordered seed cutovers. The borrowed slice must remain valid for the run.
    seed_schedule: seed_module.SeedSchedule = &.{},
    /// Initial simulated timestamp in nanoseconds.
    start_ns: clock_module.Timestamp = 0,
    /// Nanoseconds advanced by one world tick.
    tick_ns: clock_module.Duration = clock_module.default_tick_ns,
    /// Optional stable run name, such as "smoke", "swarm", or "replay".
    name: ?[]const u8 = null,
    /// Loose searchable labels.
    tags: []const []const u8 = &.{},
    /// Expanded typed run facts needed to reproduce the scenario.
    attributes: []const RunAttribute = &.{},
    /// Optional out-of-process liveness watchdog. Disabled unless supplied so
    /// ordinary runs keep their existing execution/allocator behavior.
    watchdog: ?WatchdogOptions = null,

    /// Check simulated handles after successful scenario/checks and App.deinit.
    check_resources: bool = false,
    pub fn worldOptions(self: RunOptions) World.Options {
        return .{
            .seed = self.seed,
            .seed_schedule = self.seed_schedule,
            .start_ns = self.start_ns,
            .tick_ns = self.tick_ns,
        };
    }
};

/// Real-time bounds for isolating cooperative tasks that stop making progress.
/// These durations observe the worker process only; they never enter simulated
/// time or the deterministic choice stream.
pub const WatchdogOptions = struct {
    /// No trace event or scheduler boundary for this long while a task is
    /// running classifies the task as `non_yielding`.
    stall_timeout_ns: u64 = 5 * std.time.ns_per_s,
    /// Total worker duration before continuing activity is classified as
    /// `livelock`.
    run_timeout_ns: u64 = 30 * std.time.ns_per_s,
    /// Maximum partial trace retained in shared memory.
    trace_capacity: usize = 4 * 1024 * 1024,
    /// Maximum encoded completed result (including decisions) in worker shared memory.
    result_capacity: usize = 16 * 1024 * 1024,

    pub fn validate(self: WatchdogOptions) error{InvalidWatchdogOptions}!void {
        if (self.stall_timeout_ns == 0 or self.run_timeout_ns == 0 or self.trace_capacity == 0 or self.result_capacity == 0) {
            return error.InvalidWatchdogOptions;
        }
        if (self.stall_timeout_ns > self.run_timeout_ns) return error.InvalidWatchdogOptions;
        if (self.trace_capacity > std.math.maxInt(u64)) return error.InvalidWatchdogOptions;
    }
};

pub fn cloneRunOptions(allocator: std.mem.Allocator, options: RunOptions) std.mem.Allocator.Error!RunOptions {
    var cloned: RunOptions = .{
        .seed = options.seed,
        .start_ns = options.start_ns,
        .tick_ns = options.tick_ns,
        .watchdog = options.watchdog,
        .check_resources = options.check_resources,
    };
    errdefer deinitRunOptions(allocator, &cloned);

    if (options.seed_schedule.len > 0) {
        cloned.seed_schedule = try allocator.dupe(seed_module.SeedCutover, options.seed_schedule);
    }
    if (options.name) |name| {
        cloned.name = try allocator.dupe(u8, name);
    }

    if (options.tags.len > 0) {
        const tags = try allocator.alloc([]const u8, options.tags.len);
        cloned.tags = tags;
        for (tags) |*tag| tag.* = &.{};
        for (options.tags, 0..) |tag, index| {
            tags[index] = try allocator.dupe(u8, tag);
        }
    }

    if (options.attributes.len > 0) {
        const attributes = try allocator.alloc(RunAttribute, options.attributes.len);
        cloned.attributes = attributes;
        for (attributes) |*attribute| {
            attribute.* = .{ .key = &.{}, .value = .{ .uint = 0 } };
        }
        for (options.attributes, 0..) |attribute, index| {
            attributes[index].key = try allocator.dupe(u8, attribute.key);
            attributes[index].value = try cloneRunAttributeValue(allocator, attribute.value);
        }
    }

    return cloned;
}

pub fn deinitRunOptions(allocator: std.mem.Allocator, options: *RunOptions) void {
    allocator.free(options.seed_schedule);
    if (options.name) |name| allocator.free(name);
    for (options.tags) |tag| allocator.free(tag);
    allocator.free(options.tags);
    for (options.attributes) |attribute| {
        allocator.free(attribute.key);
        deinitRunAttributeValue(allocator, attribute.value);
    }
    allocator.free(options.attributes);
    options.* = undefined;
}

fn cloneRunAttributeValue(
    allocator: std.mem.Allocator,
    value: RunAttributeValue,
) std.mem.Allocator.Error!RunAttributeValue {
    return switch (value) {
        .string => |string| .{ .string = try allocator.dupe(u8, string) },
        .int => |int| .{ .int = int },
        .uint => |uint| .{ .uint = uint },
        .boolean => |boolean| .{ .boolean = boolean },
        .float => |float| .{ .float = float },
    };
}

fn deinitRunAttributeValue(allocator: std.mem.Allocator, value: RunAttributeValue) void {
    switch (value) {
        .string => |string| allocator.free(string),
        .int, .uint, .boolean, .float => {},
    }
}

/// Successful scenario result.
pub const RunResult = struct {
    allocator: std.mem.Allocator,
    options: RunOptions,
    /// Simulation configuration with owned clock settings in runner reports.
    simulate_options: World.SimulateOptions = .{},
    owns_options: bool = false,
    trace: []u8,
    event_count: u64,
    /// Owned semantic choices from the recorded execution.
    decision_tape: decision_module.Tape = .{},
    /// False when watchdog termination prevented a complete decision record.
    tape_complete: bool = true,
    /// Whether a sweep crash fired in the scenario's armed region. Null when
    /// the scenario never called `SimCase.armCrashPoint` in a sweep.
    crash_point_fired: ?bool = null,

    /// Release the owned trace.
    pub fn deinit(self: *RunResult) void {
        self.allocator.free(self.trace);
        self.decision_tape.deinit();
        if (self.owns_options) {
            deinitRunOptions(self.allocator, &self.options);
            self.allocator.free(self.simulate_options.clocks.hosts);
        }
        self.* = undefined;
    }

    /// Transfer ownership of the trace to the caller.
    pub fn takeTrace(self: *RunResult) []u8 {
        const trace = self.trace;
        self.trace = &.{};
        self.event_count = 0;
        self.tape_complete = false;
        return trace;
    }

    /// Transfer ownership of the recorded semantic choices to the caller.
    pub fn takeDecisionTape(self: *RunResult) decision_module.Tape {
        const tape = self.decision_tape;
        self.decision_tape = .empty();
        self.tape_complete = false;
        return tape;
    }
};

/// Failure kind captured by the runner.
pub const RunFailureKind = enum(u8) {
    /// The scenario returned an error. The first trace is the partial trace.
    scenario_error,
    /// A named check returned an error. The first trace is the partial trace.
    check_failed,
    /// The scheduler proved that blocked work cannot make progress.
    scheduler_deadlock,
    /// The scheduler itself failed while an ABI bridge was driving work.
    scheduler_error,
    /// A watchdog observed worker code running without reaching a trace or
    /// scheduler suspension boundary.
    non_yielding,
    /// A watchdog observed continuing scheduler activity without completion.
    livelock,
    /// The isolated worker exited without publishing a completed result.
    worker_crashed,
    /// Exact replay reached a different semantic decision boundary or left
    /// recorded decisions unconsumed.
    replay_diverged,
    /// Two executions with the same seed produced different traces.
    determinism_mismatch,
    /// The first run passed but the second failed with the same seed. This
    /// is a determinism leak surfaced through an error rather than trace
    /// bytes; `error_name` (and `check_name`, if set) describe the second
    /// run's failure.
    second_run_failed,
    /// The first run failed but the second passed with the same seed. This
    /// is a determinism leak: the failure did not reproduce. `error_name`
    /// (and `check_name`, if set) describe the first run's failure, and the
    /// second trace is the passing run's trace.
    first_run_failed,
    /// Application cleanup left simulated file, directory, or socket handles.
    resource_leak,
    /// The simulation's deterministic `step_budget` ran out while work was
    /// still runnable or pending. Unlike a watchdog `livelock`, the decision
    /// tape is complete, so the failure replays exactly and can be reduced.
    step_budget_exceeded,
    /// A task or the scenario failed the run with `Control.failRun`. The
    /// scheduler stopped at that point; `error_name` names the error. The
    /// decision tape is complete, so the failure replays and reduces.
    task_failed,
    /// An app-facing `Recorder` or `Env.record` call failed: an invalid
    /// event, a bad causal reference, or exhausted memory. Recording never
    /// fails at the call site; the runner reports it at the next boundary.
    recording_failed,
    /// Under `SimulateOptions.strict_capabilities`, application code touched
    /// an operation the simulator does not model. `error_name` names it. The
    /// run's result says nothing about the application.
    unsupported_operation,
};

/// Optional identity constraints for `expectSimFailure`.
///
/// Omitted fields accept any value. Supplying one or more fields prevents an
/// unrelated replayable setup, scenario, or check failure from satisfying a
/// planted-bug test.
pub const FailureExpectation = struct {
    kind: ?RunFailureKind = null,
    error_name: ?[]const u8 = null,
    check_name: ?[]const u8 = null,

    pub fn matches(self: FailureExpectation, failure: RunFailure) bool {
        if (self.kind) |kind| {
            if (failure.kind != kind) return false;
        }
        if (self.error_name) |error_name| {
            const actual = failure.error_name orelse return false;
            if (!std.mem.eql(u8, error_name, actual)) return false;
        }
        if (self.check_name) |check_name| {
            const actual = failure.check_name orelse return false;
            if (!std.mem.eql(u8, check_name, actual)) return false;
        }
        return true;
    }
};

/// Data-bearing failure report.
pub const RunFailure = struct {
    allocator: std.mem.Allocator,
    options: RunOptions,
    /// Simulation configuration with owned clock settings in runner reports.
    simulate_options: World.SimulateOptions = .{},
    owns_options: bool = false,
    kind: RunFailureKind,
    first_trace: []u8,
    second_trace: []u8 = &.{},
    first_event_count: u64,
    second_event_count: u64 = 0,
    error_name: ?[]const u8 = null,
    owns_error_name: bool = false,
    check_name: ?[]const u8 = null,
    owns_check_name: bool = false,
    /// Second run's failure details when both runs failed differently.
    second_error_name: ?[]const u8 = null,
    owns_second_error_name: bool = false,
    second_check_name: ?[]const u8 = null,
    owns_second_check_name: bool = false,
    /// Owned semantic choices from the first execution.
    decision_tape: decision_module.Tape = .{},
    /// False when watchdog termination prevented a complete decision record.
    tape_complete: bool = true,
    /// Detailed first exact-replay mismatch, when `kind` is `replay_diverged`.
    replay_divergence: ?decision_module.Divergence = null,

    /// Release owned traces.
    pub fn deinit(self: *RunFailure) void {
        self.allocator.free(self.first_trace);
        self.allocator.free(self.second_trace);
        self.decision_tape.deinit();
        if (self.replay_divergence) |*divergence| divergence.deinit(self.allocator);
        if (self.owns_options) {
            deinitRunOptions(self.allocator, &self.options);
            self.allocator.free(self.simulate_options.clocks.hosts);
        }
        if (self.owns_check_name) {
            if (self.check_name) |name| self.allocator.free(name);
        }
        if (self.owns_error_name) {
            if (self.error_name) |name| self.allocator.free(name);
        }
        if (self.owns_second_check_name) {
            if (self.second_check_name) |name| self.allocator.free(name);
        }
        if (self.owns_second_error_name) {
            if (self.second_error_name) |name| self.allocator.free(name);
        }
        self.* = undefined;
    }

    /// Write a compact, stable failure summary.
    pub fn writeSummary(self: RunFailure, writer: anytype) !void {
        try writer.print(
            "marionette failure: kind={s} seed={}",
            .{ @tagName(self.kind), self.options.seed },
        );
        if (self.options.name) |name| {
            try writer.print(" name=", .{});
            try world_module.writeEscapedTraceText(writer, name, false);
        }
        try writer.print(
            " start_ns={} tick_ns={} first_events={} second_events={}",
            .{
                self.options.start_ns,
                self.options.tick_ns,
                self.first_event_count,
                self.second_event_count,
            },
        );
        for (self.options.seed_schedule) |cutover| {
            try writer.print(
                " seed_cutover={}:{}:{}",
                .{ cutover.at.sim_time_ns, cutover.at.microstep, cutover.seed },
            );
        }
        if (self.options.watchdog) |watchdog| {
            try writer.print(
                " watchdog_stall_ns={} watchdog_run_ns={} watchdog_trace_capacity={} watchdog_result_capacity={}",
                .{ watchdog.stall_timeout_ns, watchdog.run_timeout_ns, watchdog.trace_capacity, watchdog.result_capacity },
            );
        }
        for (self.options.tags) |tag| {
            try writer.print(" tag=", .{});
            try world_module.writeEscapedTraceText(writer, tag, false);
        }
        for (self.options.attributes) |attribute| {
            try writer.writeByte(' ');
            try world_module.writeEscapedTraceText(writer, attribute.key, false);
            try writer.writeByte('=');
            try attribute.value.write(writer);
        }
        if (self.error_name) |name| {
            try writer.print(" error={s}", .{name});
        }
        if (self.check_name) |name| {
            try writer.print(" check=", .{});
            try world_module.writeEscapedTraceText(writer, name, false);
        }
        if (self.second_error_name) |name| {
            try writer.print(" second_error={s}", .{name});
        }
        if (self.second_check_name) |name| {
            try writer.print(" second_check=", .{});
            try world_module.writeEscapedTraceText(writer, name, false);
        }
        if (self.replay_divergence) |divergence| {
            try writer.print(
                " replay={s} tape_index={}",
                .{ @tagName(divergence.kind), divergence.tape_index },
            );
            if (divergence.expected) |expected| {
                try writer.print(
                    " expected_site={s} expected_time_ns={} expected_microstep={}",
                    .{ expected.site_id, expected.logical_time_ns, expected.microstep },
                );
                if (expected.preceding_event_index) |event_index| {
                    try writer.print(" expected_after_event={}", .{event_index});
                }
            }
            if (divergence.actual) |actual| {
                try writer.print(
                    " actual_site={s} actual_time_ns={} actual_microstep={}",
                    .{ actual.site_id, actual.logical_time_ns, actual.microstep },
                );
                if (actual.preceding_event_index) |event_index| {
                    try writer.print(" actual_after_event={}", .{event_index});
                }
            }
        }
        try writer.writeByte('\n');
    }

    /// Explain the failure boundary after the summary: where two executions
    /// first differed, the fault effects the application observed, and a
    /// bounded tail of the failing execution.
    pub fn writeDiagnosis(self: RunFailure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const diagnosis = @import("diagnosis.zig");
        if (self.second_trace.len != 0) {
            if (diagnosis.firstDifference(self.first_trace, self.second_trace)) |difference| {
                try writer.print("first difference at event {}:\n", .{difference.position});
                try writer.print("  first:  {s}\n", .{difference.first orelse "<end of trace>"});
                try writer.print("  second: {s}\n", .{difference.second orelse "<end of trace>"});
            }
        }
        try diagnosis.writeFaultEffects(writer, self.first_trace, 8);
        try diagnosis.writeTail(writer, self.first_trace, diagnosis_tail_events);
    }

    /// Events of the failing execution shown by `writeDiagnosis`.
    pub const diagnosis_tail_events = 16;

    /// Transfer ownership of the recorded semantic choices to the caller.
    pub fn takeDecisionTape(self: *RunFailure) decision_module.Tape {
        const tape = self.decision_tape;
        self.decision_tape = .empty();
        self.tape_complete = false;
        return tape;
    }

    /// Print a compact failure report.
    pub fn print(self: RunFailure) void {
        var buffer: [1024]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        self.writeSummary(&stderr.file_writer.interface) catch {};
        self.writeDiagnosis(&stderr.file_writer.interface) catch {};
    }
};

/// Result of `run`: either a verified replay or a data-bearing failure.
pub const RunReport = union(enum) {
    passed: RunResult,
    failed: RunFailure,

    /// Release any owned traces.
    pub fn deinit(self: *RunReport) void {
        switch (self.*) {
            .passed => |*passed| passed.deinit(),
            .failed => |*failed| failed.deinit(),
        }
        self.* = undefined;
    }
};

test "runAttribute: accepts string literals" {
    const attribute = runAttribute("profile", "smoke");

    try std.testing.expectEqualStrings("profile", attribute.key);
    try std.testing.expectEqualStrings("smoke", attribute.value.string);
}

test "cloneRunOptions owns seed schedule" {
    const schedule = [_]seed_module.SeedCutover{
        .{ .at = .{ .sim_time_ns = 10, .microstep = 2 }, .seed = 99 },
    };
    var cloned = try cloneRunOptions(std.testing.allocator, .{
        .seed = 1,
        .seed_schedule = &schedule,
    });
    defer deinitRunOptions(std.testing.allocator, &cloned);

    try std.testing.expectEqualSlices(seed_module.SeedCutover, &schedule, cloned.seed_schedule);
    try std.testing.expect(cloned.seed_schedule.ptr != schedule[0..].ptr);
}
