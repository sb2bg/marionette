const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");

const identity: mar.ReplayIdentity = .{ .build = "test-build-080", .sut = "campaign-v1" };
const watchdog_supported = builtin.os.tag == .macos or builtin.os.tag == .linux;

/// One planted scenario error and one planted property failure, chosen per seed.
const Buggy = struct {
    broken: bool = false,

    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        switch (try case.control().world.chooseIntLessThan("workload.fault", u8, 4)) {
            0 => return error.PlantedFailure,
            1 => case.app.broken = true,
            else => {},
        }
    }
    fn invariant(case: *const mar.SimCase(@This())) !void {
        if (case.app.broken) return error.InvariantBroken;
    }
    const checks = [_]mar.StateCheck(mar.SimCase(@This())){
        .{ .name = "workload.safe", .check = invariant },
    };
};

fn buggyConfig(allocator: std.mem.Allocator) BuggyConfig {
    return .{ .allocator = allocator };
}
const BuggyConfig = struct {
    allocator: std.mem.Allocator,
    // The first failure is case 9, so index alignment is checked past zero.
    seed: u64 = 0xCA4C,
    name: []const u8 = "buggy",
    simulate: mar.World.SimulateOptions = .{},
    comptime init: @TypeOf(Buggy.init) = Buggy.init,
    comptime scenario: @TypeOf(Buggy.scenario) = Buggy.scenario,
    comptime checks: []const mar.StateCheck(mar.SimCase(Buggy)) = &Buggy.checks,
};

fn readFile(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1024 * 1024));
}

test "campaign: one replayable artifact per distinct failure identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary = try mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .artifacts = .{ .parent = tmp.dir, .name = "campaign", .identity = identity },
    });
    defer summary.deinit();

    try std.testing.expectEqual(mar.CampaignStopReason.completed, summary.stop_reason);
    try std.testing.expectEqual(@as(u64, 32), summary.executed_cases);
    try std.testing.expectEqual(summary.executed_cases, summary.passed_cases + summary.failed_cases);
    try std.testing.expectEqual(@as(usize, 2), summary.failures.len);
    try std.testing.expectEqual(@as(usize, 0), summary.errors.len);
    var occurrences: u64 = 0;
    for (summary.failures) |failure| occurrences += failure.occurrences;
    try std.testing.expectEqual(summary.failed_cases, occurrences);
    try std.testing.expect(summary.failures[0].occurrences > 1 or summary.failures[1].occurrences > 1);

    var campaign_dir = try tmp.dir.openDir(std.testing.io, "campaign", .{});
    defer campaign_dir.close(std.testing.io);
    for (summary.failures) |failure| {
        try std.testing.expect(failure.reproducible);
        var dir = try campaign_dir.openDir(std.testing.io, failure.artifact_name.?, .{});
        defer dir.close(std.testing.io);
        const bytes = try readFile(dir, "replay.json");
        defer std.testing.allocator.free(bytes);

        // The retained capsule alone reproduces the same failure identity.
        var capsule = try mar.ReplayCapsule.decode(std.testing.allocator, bytes);
        defer capsule.deinit();
        try std.testing.expectEqual(failure.first_seed, capsule.options().seed);
        var replay = try mar.replaySimCase(buggyConfig(std.testing.allocator), &capsule, identity);
        defer replay.deinit();
        try std.testing.expect(replay == .failed);
        try std.testing.expect(failure.fingerprint.eql(mar.FailureFingerprint.from(replay.failed)));
    }

    const summary_bytes = try readFile(campaign_dir, "campaign.json");
    defer std.testing.allocator.free(summary_bytes);
    const Recorded = struct { format: []const u8, executed_cases: u64, failed_cases: u64, stop_reason: mar.CampaignStopReason };
    const recorded = try std.json.parseFromSlice(Recorded, std.testing.allocator, summary_bytes, .{ .ignore_unknown_fields = true });
    defer recorded.deinit();
    try std.testing.expectEqualStrings("marionette.campaign", recorded.value.format);
    try std.testing.expectEqual(summary.executed_cases, recorded.value.executed_cases);
    try std.testing.expectEqual(summary.failed_cases, recorded.value.failed_cases);
}

fn fuzzBuggy(seeds: usize) !void {
    try mar.expectSimFuzz(.{
        .allocator = std.testing.allocator,
        .seed = (BuggyConfig{ .allocator = std.testing.allocator }).seed,
        .seeds = seeds,
        .simulate = mar.World.SimulateOptions{},
        .init = Buggy.init,
        .scenario = Buggy.scenario,
        .checks = &Buggy.checks,
    });
}

test "campaign: case indexes match expectSimFuzz iterations" {
    var summary = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32 });
    defer summary.deinit();
    const earliest = @min(summary.failures[0].first_case, summary.failures[1].first_case);
    // Fuzzing the same base seed fails exactly at the campaign's first failure.
    try std.testing.expect(earliest > 0);
    try fuzzBuggy(earliest);
    try std.testing.expectError(error.ExpectedRunPass, fuzzBuggy(earliest + 1));
}

test "campaign: failure limit and time budget stop remaining cases" {
    var limited = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .max_failures = 1 });
    defer limited.deinit();
    try std.testing.expectEqual(mar.CampaignStopReason.failure_limit, limited.stop_reason);
    try std.testing.expectEqual(@as(u64, 1), limited.failed_cases);
    try std.testing.expectEqual(limited.failures[0].first_case + 1, limited.executed_cases);

    var budgeted = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .time_budget_ns = 1 });
    defer budgeted.deinit();
    try std.testing.expectEqual(mar.CampaignStopReason.time_budget, budgeted.stop_reason);
    try std.testing.expectEqual(@as(u64, 1), budgeted.executed_cases);
}

/// Seeds choose a worker crash, a non-yielding task, or a passing case.
const Hostile = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        switch (try case.control().world.chooseIntLessThan("workload.hostile", u8, 3)) {
            0 => std.process.exit(42),
            1 => {
                var counter: u64 = 0;
                while (true) {
                    counter +%= 1;
                    std.mem.doNotOptimizeAway(counter);
                }
            },
            else => {},
        }
    }
};

test "campaign: survives crashed and hung workers and keeps their diagnostics" {
    if (!watchdog_supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary = try mar.runCampaign(.{
        .allocator = std.testing.allocator,
        .seed = 0xBAD,
        .simulate = mar.World.SimulateOptions{},
        .init = Hostile.init,
        .scenario = Hostile.scenario,
        .watchdog = mar.WatchdogOptions{
            .stall_timeout_ns = 20 * std.time.ns_per_ms,
            .run_timeout_ns = 500 * std.time.ns_per_ms,
            .trace_capacity = 64 * 1024,
        },
    }, .{
        .io = std.testing.io,
        .cases = 12,
        .artifacts = .{ .parent = tmp.dir, .name = "hostile", .identity = identity },
    });
    defer summary.deinit();

    try std.testing.expectEqual(@as(u64, 12), summary.executed_cases);
    try std.testing.expect(summary.passed_cases > 0);
    var campaign_dir = try tmp.dir.openDir(std.testing.io, "hostile", .{});
    defer campaign_dir.close(std.testing.io);
    var seen_crash = false;
    var seen_stall = false;
    for (summary.failures) |failure| {
        seen_crash = seen_crash or failure.fingerprint.kind == .worker_crashed;
        seen_stall = seen_stall or failure.fingerprint.kind == .non_yielding;
        // Killed workers cannot publish a complete tape: diagnostics only.
        try std.testing.expect(!failure.reproducible);
        var failure_dir = try campaign_dir.openDir(std.testing.io, failure.artifact_name.?, .{});
        defer failure_dir.close(std.testing.io);
        const trace = try readFile(failure_dir, "trace.txt");
        defer std.testing.allocator.free(trace);
        try std.testing.expect(std.mem.indexOf(u8, trace, "watchdog.") != null);
        try std.testing.expectError(error.FileNotFound, failure_dir.access(std.testing.io, "replay.json", .{}));
    }
    try std.testing.expect(seen_crash and seen_stall);
}

test "campaign: runner errors are recorded without stopping later cases" {
    if (!watchdog_supported) return error.SkipZigTest;
    var summary = try mar.runCampaign(.{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{},
        .init = Buggy.init,
        .scenario = Buggy.scenario,
        // Every completed worker result exceeds one byte of transport.
        .watchdog = mar.WatchdogOptions{ .result_capacity = 1 },
    }, .{ .io = std.testing.io, .cases = 3 });
    defer summary.deinit();
    try std.testing.expectEqual(@as(u64, 3), summary.executed_cases);
    try std.testing.expectEqual(@as(usize, 3), summary.errors.len);
    for (summary.errors, 0..) |case_error, index| {
        try std.testing.expectEqual(@as(u64, index), case_error.case);
        try std.testing.expectEqualStrings("WatchdogTraceTooLarge", case_error.error_name);
    }
}

test "campaign: invalid options and existing directories are rejected before running" {
    const config = buggyConfig(std.testing.allocator);
    try std.testing.expectError(error.InvalidCampaignOptions, mar.runCampaign(config, .{ .io = std.testing.io, .cases = 0 }));
    try std.testing.expectError(error.InvalidCampaignOptions, mar.runCampaign(config, .{ .io = std.testing.io, .cases = 1, .max_failures = 0 }));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "taken", .default_dir);
    try std.testing.expectError(error.ArtifactAlreadyExists, mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = 1,
        .artifacts = .{ .parent = tmp.dir, .name = "taken", .identity = identity },
    }));
    try std.testing.expectError(error.InvalidArtifactPath, mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = 1,
        .artifacts = .{ .parent = tmp.dir, .name = "../escape", .identity = identity },
    }));
}

fn expectSameWork(expected: mar.CampaignSummary, actual: mar.CampaignSummary) !void {
    try std.testing.expectEqual(expected.executed_cases, actual.executed_cases);
    try std.testing.expectEqual(expected.passed_cases, actual.passed_cases);
    try std.testing.expectEqual(expected.failed_cases, actual.failed_cases);
    try std.testing.expectEqual(expected.failures.len, actual.failures.len);
    for (expected.failures, actual.failures) |want, got| {
        try std.testing.expect(want.fingerprint.eql(got.fingerprint));
        try std.testing.expectEqual(want.first_case, got.first_case);
        try std.testing.expectEqual(want.occurrences, got.occurrences);
        try std.testing.expectEqualStrings(want.artifact_name.?, got.artifact_name.?);
    }
}

fn artifacts(dir: std.Io.Dir, name: []const u8, resume_existing: bool) mar.CampaignArtifacts {
    return .{ .parent = dir, .name = name, .identity = identity, .resume_existing = resume_existing };
}

test "campaign: shards preserve global coverage and resume identity" {
    var reference = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32 });
    defer reference.deinit();
    var total: u64 = 0;
    var failed: u64 = 0;
    var faults: mar.FaultCoverage = .{};
    for (0..3) |index| {
        const shard: mar.SeedShard = .{ .index = index, .count = 3 };
        var summary = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .shard = shard });
        defer summary.deinit();
        try std.testing.expectEqual(shard.caseCount(32), summary.executed_cases);
        for (summary.failures) |failure| try std.testing.expectEqual(index, failure.first_case % 3);
        total += summary.executed_cases;
        failed += summary.failed_cases;
        faults.add(summary.faults);
    }
    try std.testing.expectEqual(reference.executed_cases, total);
    try std.testing.expectEqual(reference.failed_cases, failed);
    try std.testing.expectEqualDeep(reference.faults, faults);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shard: mar.SeedShard = .{ .index = 2, .count = 3 };
    var stopped = try mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .shard = shard,
        .time_budget_ns = 1,
        .artifacts = artifacts(tmp.dir, "worker-2", false),
    });
    defer stopped.deinit();
    try std.testing.expectEqual(@as(u64, 1), stopped.executed_cases);
    try std.testing.expectEqual(@as(u64, 2), stopped.start_case);
    try std.testing.expectError(error.IncompatibleCampaign, mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .shard = .{ .index = 1, .count = 3 },
        .artifacts = artifacts(tmp.dir, "worker-2", true),
    }));
    var dir = try tmp.dir.openDir(std.testing.io, "worker-2", .{});
    defer dir.close(std.testing.io);
    var loaded = try mar.loadCampaignSummary(std.testing.allocator, std.testing.io, dir);
    defer loaded.deinit();
    try std.testing.expectEqualDeep(shard, loaded.shard);
    try std.testing.expectEqual(@as(u64, 5), loaded.start_case);
    var resumed = try mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .shard = shard,
        .artifacts = artifacts(tmp.dir, "worker-2", true),
    });
    defer resumed.deinit();
    var uninterrupted = try mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .shard = shard,
        .artifacts = artifacts(tmp.dir, "worker-2-reference", false),
    });
    defer uninterrupted.deinit();
    try expectSameWork(uninterrupted, resumed);
    try std.testing.expectEqual(@as(u64, 5), resumed.start_case);
    var empty = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 1, .shard = shard });
    defer empty.deinit();
    try std.testing.expectEqual(@as(u64, 0), empty.executed_cases);
    try std.testing.expectError(error.InvalidSeedShard, mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 1, .shard = .{ .count = 0 } }));
}

test "campaign: version one journals remain resumable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stopped = try mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 4,
        .time_budget_ns = 1,
        .artifacts = artifacts(tmp.dir, "legacy", false),
    });
    stopped.deinit();
    var dir = try tmp.dir.openDir(std.testing.io, "legacy", .{});
    defer dir.close(std.testing.io);
    const bytes = try readFile(dir, "campaign.json");
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    parsed.value.object.getPtr("version").?.* = .{ .integer = 1 };
    _ = parsed.value.object.swapRemove("shard");
    const legacy = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(legacy);
    try dir.writeFile(std.testing.io, .{ .sub_path = "campaign.json", .data = legacy });
    var resumed = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 4, .artifacts = artifacts(tmp.dir, "legacy", true) });
    defer resumed.deinit();
    try std.testing.expectEqual(@as(u64, 4), resumed.executed_cases);
}

test "campaign: resuming a stopped campaign finishes the same work as one run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reference = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .artifacts = artifacts(tmp.dir, "reference", false) });
    defer reference.deinit();

    var stopped = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .time_budget_ns = 1, .artifacts = artifacts(tmp.dir, "resumed", false) });
    stopped.deinit();

    // A kill between writing a failure and checkpointing it leaves evidence the
    // journal does not list. Complete evidence is kept; partial evidence,
    // including a manifest cut off mid-write, is replaced.
    var dir = try tmp.dir.openDir(std.testing.io, "resumed", .{});
    defer dir.close(std.testing.io);
    const complete_name = reference.failures[0].artifact_name.?;
    {
        var config = buggyConfig(std.testing.allocator);
        config.seed = reference.failures[0].first_seed;
        var report = try mar.runSimCase(config);
        defer report.deinit();
        try mar.writeRunArtifacts(std.testing.allocator, &report, .{ .io = std.testing.io, .parent = dir, .name = complete_name, .identity = identity });
    }
    const partial_name = reference.failures[1].artifact_name.?;
    try dir.createDir(std.testing.io, partial_name, .default_dir);
    for ([_][]const u8{ complete_name, partial_name }) |name| {
        var failure_dir = try dir.openDir(std.testing.io, name, .{});
        defer failure_dir.close(std.testing.io);
        try failure_dir.writeFile(std.testing.io, .{ .sub_path = "marker", .data = "" });
    }
    {
        var partial_dir = try dir.openDir(std.testing.io, partial_name, .{});
        defer partial_dir.close(std.testing.io);
        try partial_dir.writeFile(std.testing.io, .{ .sub_path = "manifest.json", .data = "{\"format\":\"marionette.artif" });
    }

    var resumed = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .artifacts = artifacts(tmp.dir, "resumed", true) });
    defer resumed.deinit();
    try std.testing.expectEqual(@as(u64, 1), resumed.start_case);
    try std.testing.expectEqual(mar.CampaignStopReason.completed, resumed.stop_reason);
    try expectSameWork(reference, resumed);
    {
        var kept = try dir.openDir(std.testing.io, complete_name, .{});
        defer kept.close(std.testing.io);
        try kept.access(std.testing.io, "marker", .{});
        var replaced = try dir.openDir(std.testing.io, partial_name, .{});
        defer replaced.close(std.testing.io);
        try std.testing.expectError(error.FileNotFound, replaced.access(std.testing.io, "marker", .{}));
        const manifest = try readFile(replaced, "manifest.json");
        defer std.testing.allocator.free(manifest);
        const Manifest = struct { format: []const u8, complete: bool };
        const parsed = try std.json.parseFromSlice(Manifest, std.testing.allocator, manifest, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expect(parsed.value.complete);
    }

    try std.testing.expectError(error.CampaignFinished, mar.runCampaign(buggyConfig(std.testing.allocator), .{
        .io = std.testing.io,
        .cases = 32,
        .artifacts = artifacts(tmp.dir, "resumed", true),
    }));
}

test "campaign: resumed limits apply before running more cases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .max_failures = 1, .artifacts = artifacts(tmp.dir, "limited", false) });
    defer first.deinit();
    try std.testing.expectEqual(mar.CampaignStopReason.failure_limit, first.stop_reason);

    var again = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .max_failures = 1, .artifacts = artifacts(tmp.dir, "limited", true) });
    defer again.deinit();
    try std.testing.expectEqual(mar.CampaignStopReason.failure_limit, again.stop_reason);
    try std.testing.expectEqual(first.executed_cases, again.executed_cases);

    var raised = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 32, .max_failures = 2, .artifacts = artifacts(tmp.dir, "limited", true) });
    defer raised.deinit();
    try std.testing.expectEqual(@as(u64, 2), raised.failed_cases);
    try std.testing.expectEqual(first.executed_cases, raised.start_case);
}

test "campaign: resume rejects a different or missing campaign" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stopped = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 8, .time_budget_ns = 1, .artifacts = artifacts(tmp.dir, "campaign", false) });
    stopped.deinit();

    var other_seed = buggyConfig(std.testing.allocator);
    other_seed.seed += 1;
    try std.testing.expectError(error.IncompatibleCampaign, mar.runCampaign(other_seed, .{ .io = std.testing.io, .cases = 8, .artifacts = artifacts(tmp.dir, "campaign", true) }));
    try std.testing.expectError(error.IncompatibleCampaign, mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 9, .artifacts = artifacts(tmp.dir, "campaign", true) }));
    var other_build = artifacts(tmp.dir, "campaign", true);
    other_build.identity.build = "other-build";
    try std.testing.expectError(error.IncompatibleCampaign, mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 8, .artifacts = other_build }));
    try std.testing.expectError(error.InvalidCampaignJournal, mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 8, .artifacts = artifacts(tmp.dir, "missing", true) }));

    var dir = try tmp.dir.openDir(std.testing.io, "campaign", .{});
    defer dir.close(std.testing.io);
    try dir.writeFile(std.testing.io, .{ .sub_path = "campaign.json", .data = "{\"format\":\"marionette.campaign\"" });
    try std.testing.expectError(error.InvalidCampaignJournal, mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 8, .artifacts = artifacts(tmp.dir, "campaign", true) }));
}

/// Removable noise around a seed-chosen bug, so reduction has work to do.
const Noisy = struct {
    noise: u32 = 0,
    broken: bool = false,

    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn addNoise(case: *mar.SimCase(@This())) !void {
        case.app.noise += 1;
        case.env().record("app.noise count={}", .{case.app.noise});
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        try case.action("noise.before", addNoise);
        if (try case.control().world.chooseIntLessThan("workload.bug", u8, 4) == 3) case.app.broken = true;
        try case.action("noise.after", addNoise);
    }
    fn invariant(case: *const mar.SimCase(@This())) !void {
        if (case.app.broken) return error.InvariantBroken;
    }
    const checks = [_]mar.StateCheck(mar.SimCase(@This())){
        .{ .name = "noisy.safe", .check = invariant },
    };
};

const NoisyConfig = struct {
    allocator: std.mem.Allocator,
    seed: u64 = 0x2015E,
    simulate: mar.World.SimulateOptions = .{},
    comptime init: @TypeOf(Noisy.init) = Noisy.init,
    comptime scenario: @TypeOf(Noisy.scenario) = Noisy.scenario,
    comptime checks: []const mar.StateCheck(mar.SimCase(Noisy)) = &Noisy.checks,
};

test "campaign: reduces new reproducible failures and keeps minimized evidence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary = try mar.runCampaign(NoisyConfig{ .allocator = std.testing.allocator }, .{
        .io = std.testing.io,
        .cases = 16,
        .reduction = .{},
        .artifacts = artifacts(tmp.dir, "noisy", false),
    });
    defer summary.deinit();
    try std.testing.expectEqual(@as(usize, 1), summary.failures.len);
    const failure = summary.failures[0];
    const reduction = failure.reduction.?;
    try std.testing.expect(reduction.minimized and reduction.one_minimal);
    try std.testing.expectEqual(@as(usize, 3), reduction.original_groups);
    try std.testing.expectEqual(@as(usize, 1), reduction.remaining_groups);

    const metrics = summary.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.distinct_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.reproducible_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.reduced_failures);
    try std.testing.expectEqual(@as(u64, reduction.attempts), metrics.reduction_attempts);

    // The minimized capsule replays alone, without the noise actions.
    var campaign_dir = try tmp.dir.openDir(std.testing.io, "noisy", .{});
    defer campaign_dir.close(std.testing.io);
    var reduced_dir = try openReduced(campaign_dir, failure.artifact_name.?);
    defer reduced_dir.close(std.testing.io);
    const bytes = try readFile(reduced_dir, "replay.json");
    defer std.testing.allocator.free(bytes);
    var capsule = try mar.ReplayCapsule.decode(std.testing.allocator, bytes);
    defer capsule.deinit();
    var replayed = try mar.replaySimCase(NoisyConfig{ .allocator = std.testing.allocator }, &capsule, identity);
    defer replayed.deinit();
    try std.testing.expect(failure.fingerprint.eql(mar.FailureFingerprint.from(replayed.failed)));
    try std.testing.expect(std.mem.indexOf(u8, replayed.failed.first_trace, "app.noise") == null);

    // The journal alone reproduces the summary, as a fresh process sees it.
    var loaded = try mar.loadCampaignSummary(std.testing.allocator, std.testing.io, campaign_dir);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(?mar.CampaignStopReason, .completed), loaded.stop_reason);
    try expectSameWork(summary, loaded);
    try std.testing.expectEqual(reduction, loaded.failures[0].reduction.?);
    try std.testing.expectEqual(metrics.reduction_attempts, loaded.metrics().reduction_attempts);
}

fn openReduced(campaign_dir: std.Io.Dir, failure_name: []const u8) !std.Io.Dir {
    var failure_dir = try campaign_dir.openDir(std.testing.io, failure_name, .{});
    defer failure_dir.close(std.testing.io);
    return failure_dir.openDir(std.testing.io, "reduced", .{});
}

test "campaign: a retained capsule reduces in a fresh run to the same minimized failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary = try mar.runCampaign(NoisyConfig{ .allocator = std.testing.allocator }, .{
        .io = std.testing.io,
        .cases = 16,
        .reduction = .{},
        .artifacts = artifacts(tmp.dir, "noisy", false),
    });
    defer summary.deinit();
    var campaign_dir = try tmp.dir.openDir(std.testing.io, "noisy", .{});
    defer campaign_dir.close(std.testing.io);
    var failure_dir = try campaign_dir.openDir(std.testing.io, summary.failures[0].artifact_name.?, .{});
    defer failure_dir.close(std.testing.io);

    const original = try readFile(failure_dir, "replay.json");
    defer std.testing.allocator.free(original);
    var capsule = try mar.ReplayCapsule.decode(std.testing.allocator, original);
    defer capsule.deinit();
    var reduced = try mar.reduceCapsule(NoisyConfig{ .allocator = std.testing.allocator }, &capsule, identity, .{});
    defer reduced.deinit();
    try std.testing.expect(reduced.one_minimal);
    try std.testing.expectEqual(summary.failures[0].reduction.?.attempts, reduced.attempts);

    const retained = try readFile(failure_dir, "reduced/trace.txt");
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(retained, reduced.report().failed.first_trace);

    var wrong_build = identity;
    wrong_build.build = "other-build";
    try std.testing.expectError(error.IncompatibleReplay, mar.reduceCapsule(NoisyConfig{ .allocator = std.testing.allocator }, &capsule, wrong_build, .{}));
}

/// Some seeds start a task that sleeps forever.
const Sleepy = struct {
    io: std.Io,

    fn init(sim: mar.Sim) @This() {
        return .{ .io = sim.env.io() };
    }
    fn sleeper(io: std.Io) void {
        while (true) std.Io.sleep(io, .fromNanoseconds(10), .awake) catch return;
    }
    fn noise(case: *mar.SimCase(@This())) !void {
        case.env().record("app.noise", .{});
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        try case.action("noise", noise);
        if (try case.control().world.chooseIntLessThan("workload.hang", u8, 3) != 2) return;
        var future = try std.Io.concurrent(case.app.io, sleeper, .{case.app.io});
        future.await(case.app.io);
    }
};

test "campaign: step-budget livelocks are retained as reproducible, reduced failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var summary = try mar.runCampaign(.{
        .allocator = std.testing.allocator,
        .seed = 0x51EE9,
        .tick_ns = 10,
        .simulate = mar.World.SimulateOptions{ .step_budget = 256 },
        .init = Sleepy.init,
        .scenario = Sleepy.scenario,
    }, .{
        .io = std.testing.io,
        .cases = 12,
        .reduction = .{},
        .artifacts = artifacts(tmp.dir, "sleepy", false),
    });
    defer summary.deinit();
    try std.testing.expect(summary.passed_cases > 0);
    try std.testing.expectEqual(@as(usize, 1), summary.failures.len);
    const failure = summary.failures[0];
    try std.testing.expectEqual(mar.RunFailureKind.step_budget_exceeded, failure.fingerprint.kind);
    try std.testing.expect(failure.reproducible);
    try std.testing.expect(failure.reduction.?.minimized);
}

test "campaign: a killed campaign's journal loads with no stop reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stopped = try mar.runCampaign(buggyConfig(std.testing.allocator), .{ .io = std.testing.io, .cases = 8, .time_budget_ns = 1, .artifacts = artifacts(tmp.dir, "campaign", false) });
    defer stopped.deinit();
    var dir = try tmp.dir.openDir(std.testing.io, "campaign", .{});
    defer dir.close(std.testing.io);

    // A kill leaves the last running checkpoint, whose stop reason is null.
    const bytes = try readFile(dir, "campaign.json");
    defer std.testing.allocator.free(bytes);
    const running = try std.mem.replaceOwned(u8, std.testing.allocator, bytes, "\"stop_reason\": \"time_budget\"", "\"stop_reason\": null");
    defer std.testing.allocator.free(running);
    try std.testing.expect(!std.mem.eql(u8, bytes, running));
    try dir.writeFile(std.testing.io, .{ .sub_path = "campaign.json", .data = running });

    var loaded = try mar.loadCampaignSummary(std.testing.allocator, std.testing.io, dir);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(?mar.CampaignStopReason, null), loaded.stop_reason);
    try std.testing.expectEqual(stopped.executed_cases, loaded.start_case);
    try std.testing.expectEqual(stopped.planned_cases, loaded.planned_cases);
}

// The sweep reruns the whole workload once per allocation, so its cost grows
// with the square of the allocation count. This seed reaches the same shape
// as 12 cases of the default seed in 4: the stopped run passes case 0, and the
// resumed run reduces 3 failures with 2 distinct identities.
const allocation_seed = 0xCA42;
const allocation_cases = 4;

fn allocationCase(allocator: std.mem.Allocator) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config: BuggyConfig = .{ .allocator = allocator, .seed = allocation_seed };
    var stopped = try mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = allocation_cases,
        .time_budget_ns = 1,
        .artifacts = artifacts(tmp.dir, "campaign", false),
    });
    stopped.deinit();
    var resumed = try mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = allocation_cases,
        .reduction = .{},
        .artifacts = artifacts(tmp.dir, "campaign", true),
    });
    resumed.deinit();
    var dir = try tmp.dir.openDir(std.testing.io, "campaign", .{});
    defer dir.close(std.testing.io);
    var loaded = try mar.loadCampaignSummary(allocator, std.testing.io, dir);
    loaded.deinit();
}

test "campaign: the allocation-failure workload retains and reduces distinct failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config: BuggyConfig = .{ .allocator = std.testing.allocator, .seed = allocation_seed };
    var stopped = try mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = allocation_cases,
        .time_budget_ns = 1,
        .artifacts = artifacts(tmp.dir, "campaign", false),
    });
    defer stopped.deinit();
    try std.testing.expectEqual(@as(u64, 1), stopped.executed_cases);
    try std.testing.expectEqual(@as(u64, 0), stopped.failed_cases);
    var resumed = try mar.runCampaign(config, .{
        .io = std.testing.io,
        .cases = allocation_cases,
        .reduction = .{},
        .artifacts = artifacts(tmp.dir, "campaign", true),
    });
    defer resumed.deinit();
    try std.testing.expectEqual(@as(u64, 1), resumed.start_case);
    try std.testing.expectEqual(@as(u64, 3), resumed.failed_cases);
    try std.testing.expectEqual(@as(usize, 2), resumed.failures.len);
}

test "campaign: allocation failure releases retained and resumed state" {
    // In-place growth depends on SafeAllocator's heap layout. Force allocation
    // on growth so the exhaustive failure sweep has a stable allocation count.
    var no_resize = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), allocationCase, .{});
}
