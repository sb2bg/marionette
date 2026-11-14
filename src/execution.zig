//! One owned execution, independent of runner metadata and watchdog transport.
const std = @import("std");
const decision = @import("decision.zig");
const types = @import("run_types.zig");
const World = @import("world.zig").World;

pub const Failure = struct {
    kind: types.RunFailureKind,
    error_name: ?[]const u8 = null,
    check_name: ?[]const u8 = null,
    divergence: ?decision.Divergence = null,

    pub fn clone(self: Failure, allocator: std.mem.Allocator) !Failure {
        var result: Failure = .{ .kind = self.kind };
        errdefer result.deinit(allocator);
        if (self.error_name) |name| result.error_name = try allocator.dupe(u8, name);
        if (self.check_name) |name| result.check_name = try allocator.dupe(u8, name);
        if (self.divergence) |value| {
            const owned = try value.clone(allocator);
            result.divergence = owned;
        }
        return result;
    }

    pub fn deinit(self: *Failure, allocator: std.mem.Allocator) void {
        if (self.error_name) |name| allocator.free(name);
        if (self.check_name) |name| allocator.free(name);
        if (self.divergence) |*value| value.deinit(allocator);
        self.* = undefined;
    }
};

pub const Result = struct {
    allocator: std.mem.Allocator,
    trace: []u8,
    event_count: u64,
    decision_tape: decision.Tape = .{},
    tape_complete: bool = true,
    /// Explicit sweep outcome, independent of unrelated disk trace events.
    crash_point_fired: ?bool = null,
    outcome: union(enum) { passed, failed: Failure } = .passed,

    pub fn capture(allocator: std.mem.Allocator, world: *World, failure: ?Failure) !Result {
        var result: Result = .{ .allocator = allocator, .trace = try allocator.dupe(u8, world.traceBytes()), .event_count = world.nextEventIndex() };
        errdefer result.deinit();
        result.decision_tape = try world.cloneDecisionTape(allocator);
        if (failure) |value| {
            // A fallible clone must not use the destination union as its result
            // location: cleanup may observe the new tag before cloning succeeds.
            const owned = try value.clone(allocator);
            result.outcome = .{ .failed = owned };
        }
        return result;
    }

    /// Final capture immediately before world teardown. Recorded buffers move
    /// into the result. Replay borrows its input tape, whose owner must outlive
    /// the result (the runner keeps the first execution alive until comparison;
    /// watchdog workers serialize the result before exiting).
    pub fn take(world: *World, failure: ?Failure) !Result {
        var result: Result = .{ .allocator = world.allocator, .trace = &.{}, .event_count = world.nextEventIndex() };
        errdefer result.deinit();
        // Diagnostics can refer into the world's tape; clone before moving it.
        if (failure) |value| {
            const owned = try value.clone(world.allocator);
            result.outcome = .{ .failed = owned };
        }
        result.decision_tape = switch (world.decisions.mode) {
            .replay => |entries| .{ .entries = entries },
            .record, .reduce => .{
                .allocator = world.allocator,
                .entries = try world.decisions.recorded.toOwnedSlice(world.allocator),
            },
        };
        result.trace = try world.trace_log.toOwnedSlice(world.allocator);
        return result;
    }

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.trace);
        self.decision_tape.deinit();
        switch (self.outcome) {
            .passed => {},
            .failed => |*failure| failure.deinit(self.allocator),
        }
        self.* = undefined;
    }

    pub fn decisionEntries(self: *const Result) []const decision.Decision {
        return self.decision_tape.entries;
    }
};

fn cloneFailureAllocationCase(allocator: std.mem.Allocator) !void {
    const original: Failure = .{
        .kind = .replay_diverged,
        .error_name = "DecisionReplayDiverged",
        .check_name = "owned check",
        .divergence = .{
            .kind = .site_mismatch,
            .tape_index = 0,
            .expected = .{ .site_id = "expected.choice", .logical_time_ns = 0, .microstep = 0, .preceding_event_index = null, .alternatives = .boolean, .selected = 1 },
            .actual = .{ .site_id = "actual.choice", .logical_time_ns = 0, .microstep = 0, .preceding_event_index = null, .alternatives = .boolean },
        },
    };
    var owned = try original.clone(allocator);
    defer owned.deinit(allocator);
    try std.testing.expectEqualStrings("actual.choice", owned.divergence.?.actual.?.site_id);
}

test "execution: failure diagnostics remain unowned until cloning succeeds" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneFailureAllocationCase, .{});
}

fn takeAllocationCase(allocator: std.mem.Allocator) !void {
    var world = try World.init(allocator, .{ .seed = 17 });
    defer world.deinit();
    _ = try world.chooseIntLessThan("capture.choice", u8, 3);
    const expected = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(expected);
    var result = try Result.take(&world, .{ .kind = .scenario_error, .error_name = "Planted" });
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, expected, result.trace);
    try std.testing.expectEqual(@as(usize, 0), world.traceBytes().len);
    try std.testing.expectEqual(@as(usize, 0), world.decisions.recorded.items.len);
    try std.testing.expectEqualStrings("capture.choice", result.decision_tape.entries[0].site_id);
}

test "execution: final capture transfers buffers with allocation-safe cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, takeAllocationCase, .{});
}
