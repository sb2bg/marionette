//! Paired discovery benchmark. Each search step exercises the same four
//! choices against two missing-barrier bugs and the corrected publisher.
const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Policy = enum { missing_file_sync, missing_dir_sync, correct };
const Method = enum { seeded, guided, bounded };
const Action = enum { stage, sync_file, publish, sync_dir, crash };
const actions = std.enums.values(Action);
const depth = 4;
const Steps = [depth]Action;
const Search = mar.testing.Histories(Action, depth);
const space = std.math.pow(usize, actions.len, depth);
const identity: mar.ReplayIdentity = .{ .build = "discovery-v1", .sut = "publish" };
const H = mar.Harness(.{
    .Input = Policy,
    .init = init,
    .scenario = scenario,
    .simulate = mar.World.SimulateOptions{ .disk = .{ .sector_size = 1 } },
});

const App = struct {};

fn init(_: mar.Sim) App {
    return .{};
}

fn site(comptime i: usize) []const u8 {
    return std.fmt.comptimePrint("publish.op{d}", .{i});
}

fn scenario(case: *mar.SimCase(App)) !void {
    const disk = case.env().disk;
    const control = case.control().disk;
    const policy = H.input();
    // Choose the whole schedule before any disk decision. A barrier in one
    // variant must never change which user operation comes next.
    var steps: Steps = undefined;
    inline for (&steps, 0..) |*step, i| {
        step.* = actions[try case.control().world.chooseIntLessThan(site(i), usize, actions.len)];
    }
    var staged = false;
    var published = false;
    for (steps) |action| switch (action) {
        .stage => if (!published) {
            try disk.write(.{ .path = "temp", .offset = 0, .bytes = "X" });
            staged = true;
        },
        .sync_file => if (staged) {
            try disk.sync(.{ .path = if (published) "live" else "temp" });
        },
        .publish => if (staged and !published) {
            if (policy != .missing_file_sync) try disk.sync(.{ .path = "temp" });
            try disk.rename(.{ .old_path = "temp", .new_path = "live" });
            if (policy != .missing_dir_sync) try disk.syncDir(.{ .path = "." });
            published = true;
        },
        .sync_dir => try disk.syncDir(.{ .path = "." }),
        .crash => {
            try control.crashWith(.lost_write);
            try control.restart();
            if (!published) return;
            const stat = disk.stat(.{ .path = "live" }) catch |err| switch (err) {
                error.FileNotFound => return error.NameLost,
                else => return err,
            };
            if (stat.size != 1) return error.PayloadLost;
            var byte: [1]u8 = undefined;
            try disk.read(.{ .path = "live", .offset = 0, .buffer = &byte });
            if (byte[0] != 'X') return error.PayloadLost;
            return;
        },
    };
}

fn run(allocator: Allocator, seed: u64, policy: Policy, prescribed: ?Steps) !mar.RunReport {
    const options: H.Options = .{ .seed = seed, .input = policy };
    const steps = prescribed orelse return H.run(allocator, options);
    var bytes: [steps.len * 8]u8 = undefined;
    for (steps, 0..) |action, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], @backingInt(action), .little);
    var smith: std.testing.Smith = .{ .in = &bytes };
    return H.runFuzzInput(allocator, options, &smith);
}

fn recordedSteps(report: *const mar.RunReport) !Steps {
    const entries = switch (report.*) {
        inline else => |v| v.decision_tape.entries,
    };
    var steps: Steps = undefined;
    if (entries.len < steps.len) return error.MissingChoices;
    inline for (&steps, 0..) |*step, i| {
        if (!std.mem.eql(u8, entries[i].site_id, site(i)) or entries[i].selected >= actions.len)
            return error.UnexpectedChoice;
        step.* = actions[@intCast(entries[i].selected)];
    }
    return steps;
}

// Retain inputs that exercise a new initial action or adjacent action
// pair. Suffixes after the first crash never execute and earn no credit.
const Corpus = struct {
    const edge_count = (actions.len + 1) * actions.len;
    seen: [edge_count]bool = @splat(false),
    entries: [edge_count]Steps = undefined,
    len: usize = 0,

    fn observe(self: *Corpus, steps: Steps) void {
        var previous: usize = actions.len;
        var novel = false;
        for (steps) |step| {
            const edge = previous * actions.len + @backingInt(step);
            if (!self.seen[edge]) novel = true;
            self.seen[edge] = true;
            if (step == .crash) break;
            previous = @backingInt(step);
        }
        if (novel) {
            self.entries[self.len] = steps;
            self.len += 1;
        }
    }

    fn mutate(self: *const Corpus, random: std.Random) Steps {
        var steps: Steps = if (self.len != 0) self.entries[random.uintLessThan(usize, self.len)] else @splat(.stage);
        const i = random.uintLessThan(usize, steps.len);
        const delta = 1 + random.uintLessThan(usize, actions.len - 1);
        steps[i] = actions[(@as(usize, @backingInt(steps[i])) + delta) % actions.len];
        return steps;
    }
};

fn validate(report: *const mar.RunReport, policy: Policy) !void {
    if (report.* == .passed) return;
    const expected: []const u8 = switch (policy) {
        .missing_file_sync => "PayloadLost",
        .missing_dir_sync => "NameLost",
        .correct => return error.CorrectPublisherFailed,
    };
    const failure = report.failed;
    if (failure.kind != .scenario_error or !std.mem.eql(u8, failure.error_name orelse "", expected))
        return error.UnexpectedFailure;
}

fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

const Finding = struct {
    case_number: usize,
    elapsed_ns: u64,
    steps: Steps,
    replay_ns: u64,
    reduction_ns: u64,
    reduced_replay_ns: u64,
    attempts: usize,
    original_groups: usize,
    remaining_groups: usize,
    one_minimal: bool,
};

const Counts = struct {
    effects: mar.CrashEffects = .{},
    failures: usize = 0,
    first: ?Finding = null,
};

const Trial = struct {
    method: Method,
    seed: u64,
    cases: usize = 0,
    elapsed_ns: u64 = 0,
    exhausted: bool = false,
    distinct_failures: usize = 0,
    missing_file_sync: Counts = .{},
    missing_dir_sync: Counts = .{},
    correct: Counts = .{},
};

const Hit = struct {
    case_number: usize,
    elapsed_ns: u64,
    report: mar.RunReport,

    // The search clock has stopped. A hit only counts if its capsule
    // replays exactly and reduction preserves the named failure.
    fn verify(self: *const Hit, allocator: Allocator, io: Io, policy: Policy) !Finding {
        const bytes = try mar.ReplayCapsule.encode(allocator, &self.report, identity);
        defer allocator.free(bytes);
        var capsule = try mar.ReplayCapsule.decode(allocator, bytes);
        defer capsule.deinit();
        const start = now(io);
        var replay = try H.replay(allocator, &capsule, identity);
        defer replay.deinit();
        const replayed = now(io);
        try validate(&replay, policy);
        if (replay != .failed or !std.mem.eql(u8, self.report.failed.first_trace, replay.failed.first_trace))
            return error.ReplayMismatch;
        const reducing = now(io);
        var reduced = try H.reduceCapsule(allocator, &capsule, identity, .{});
        defer reduced.deinit();
        const end = now(io);
        try validate(reduced.report(), policy);
        if (reduced.report().* != .failed) return error.FailureLost;

        // Reduction checks candidates internally. Also verify that the
        // exported, minimized artifact stands on its own.
        const minimal = try mar.ReplayCapsule.encode(allocator, reduced.report(), identity);
        defer allocator.free(minimal);
        var decoded = try mar.ReplayCapsule.decode(allocator, minimal);
        defer decoded.deinit();
        const replaying_minimal = now(io);
        var check = try H.replay(allocator, &decoded, identity);
        defer check.deinit();
        const verified = now(io);
        try validate(&check, policy);
        if (check != .failed or !std.mem.eql(u8, reduced.report().failed.first_trace, check.failed.first_trace))
            return error.ReducedReplayMismatch;
        return .{
            .case_number = self.case_number,
            .elapsed_ns = self.elapsed_ns,
            .steps = try recordedSteps(&self.report),
            .replay_ns = @intCast(replayed - start),
            .reduction_ns = @intCast(end - reducing),
            .reduced_replay_ns = @intCast(verified - replaying_minimal),
            .attempts = reduced.attempts,
            .original_groups = reduced.original_groups,
            .remaining_groups = reduced.remaining_groups,
            .one_minimal = reduced.one_minimal,
        };
    }
};

const Limit = union(enum) { time_ns: u64, cases: usize };

fn measure(allocator: Allocator, io: Io, method: Method, seed: u64, limit: Limit) !Trial {
    var trial: Trial = .{ .method = method, .seed = seed };
    var hits: [3]?Hit = @splat(null);
    defer for (&hits) |*hit| {
        if (hit.*) |*h| h.report.deinit();
    };
    const start = now(io);
    var search = try Search.init(actions, .{ .min_steps = depth });
    var corpus: Corpus = .{};
    var prng = std.Random.DefaultPrng.init(seed);
    const policies = std.enums.values(Policy);
    // Always starting in declaration order gives both defects the same
    // first hit on case 15 in every trial. Vary order without replacement
    // and charge permutation setup to the bounded search.
    var order: [space]u16 = undefined;
    if (method == .bounded) {
        for (&order, 0..) |*index, i| index.* = @intCast(i);
        prng.random().shuffle(u16, &order);
    }
    while (true) {
        if (method == .bounded and trial.cases == search.total) {
            trial.exhausted = true;
            break;
        }
        switch (limit) {
            .time_ns => |ns| if (now(io) - start >= ns) break,
            .cases => |n| if (trial.cases >= n) break,
        }
        const prescribed: ?Steps = switch (method) {
            .seeded => null,
            .guided => corpus.mutate(prng.random()),
            .bounded => search.at(order[trial.cases]).?.steps[0..depth].*,
        };
        const case_seed = seed +% trial.cases;
        var reports: [3]?mar.RunReport = @splat(null);
        defer for (&reports) |*report| {
            if (report.*) |*r| r.deinit();
        };
        var observed = prescribed;
        var effects: [3]mar.CrashEffects = undefined;
        for (policies, 0..) |policy, i| {
            reports[i] = try run(allocator, case_seed, policy, prescribed);
            const report = &reports[i].?;
            const steps = try recordedSteps(report);
            if (observed) |expected| {
                if (!std.mem.eql(Action, &expected, &steps)) return error.UnpairedSchedule;
            }
            observed = steps;
            try validate(report, policy);
            effects[i] = try mar.crashEffects(switch (report.*) {
                .passed => |p| p.trace,
                .failed => |f| f.first_trace,
            });
        }
        const elapsed: u64 = @intCast(now(io) - start);
        if (limit == .time_ns and elapsed > limit.time_ns) break;
        if (method == .guided) corpus.observe(observed.?);
        trial.cases += 1;
        inline for (policies, 0..) |policy, i| {
            const counts = &@field(trial, @tagName(policy));
            counts.effects.add(effects[i]);
            if (reports[i].? == .failed) {
                counts.failures += 1;
                if (hits[i] == null) {
                    hits[i] = .{ .case_number = trial.cases, .elapsed_ns = elapsed, .report = reports[i].? };
                    reports[i] = null;
                }
            }
        }
    }
    trial.elapsed_ns = @intCast(now(io) - start);
    inline for (policies, 0..) |policy, i| {
        if (hits[i]) |*hit| {
            @field(trial, @tagName(policy)).first = try hit.verify(allocator, io, policy);
            trial.distinct_failures += 1;
        }
    }
    return trial;
}

const Summary = struct {
    hits: usize = 0,
    misses: usize = 0,
    hit_rate: f64 = 0,

    // A trial only returns a finding after exact replay of both capsules.
    // All sums below are over hits only. A miss has no detection time.
    original_replays: usize = 0,
    reduced_replays: usize = 0,
    cases_to_hit: u64 = 0,
    ns_to_hit: u64 = 0,
    reduction_ns: u64 = 0,

    fn record(self: *Summary, first: ?Finding) void {
        if (first) |hit| {
            self.hits += 1;
            self.original_replays += 1;
            self.reduced_replays += 1;
            self.cases_to_hit += hit.case_number;
            self.ns_to_hit += hit.elapsed_ns;
            self.reduction_ns += hit.reduction_ns;
        } else self.misses += 1;
        self.hit_rate = @as(f64, @floatFromInt(self.hits)) / @as(f64, @floatFromInt(self.hits + self.misses));
    }
};

pub fn main(process: std.process.Init) !void {
    const allocator = process.gpa;
    const io = process.io;
    var args = try std.process.Args.Iterator.initAllocator(process.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    const ms = if (args.next()) |arg| try std.fmt.parseInt(u32, arg, 10) else 100;
    const rounds = if (args.next()) |arg| try std.fmt.parseInt(u16, arg, 10) else 10;
    if (args.next() != null or ms == 0 or rounds == 0) return error.ExpectedPositiveMillisecondsAndRounds;
    const methods = std.enums.values(Method);
    const trials = try allocator.alloc(Trial, @as(usize, rounds) * methods.len);
    defer allocator.free(trials);
    var summary: [3]struct {
        method: Method,
        missing_file_sync: Summary = .{},
        missing_dir_sync: Summary = .{},
    } = undefined;
    for (methods, 0..) |method, i| {
        summary[i] = .{ .method = method };
        _ = try measure(allocator, io, method, 0, .{ .cases = 1 });
    }
    for (0..rounds) |round| {
        const seed = 0xC0FFEE +% (@as(u64, round) *% 0x9e3779b97f4a7c15);
        for (0..methods.len) |j| {
            const i = (round + j) % methods.len;
            const sample = try measure(allocator, io, methods[i], seed, .{ .time_ns = @as(u64, ms) * std.time.ns_per_ms });
            trials[round * methods.len + j] = sample;
            summary[i].missing_file_sync.record(sample.missing_file_sync.first);
            summary[i].missing_dir_sync.record(sample.missing_dir_sync.first);
        }
    }
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{
        .workload = "publish-v1",
        .schedule_count = space,
        .zig = builtin.zig_version_string,
        .target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
        .optimize = @tagName(builtin.mode),
        .budget_ms = ms,
        .rounds = rounds,
        .summary = summary,
        .trials = trials,
    }, .{});
    defer allocator.free(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}

test "bounded discovery distinguishes the two barriers and reproduces only actual failures" {
    const t = std.testing;
    const sample = try measure(t.allocator, t.io, .bounded, 13, .{ .cases = 626 });
    try t.expect(sample.exhausted);
    try t.expectEqual(625, sample.cases);
    try t.expectEqual(2, sample.distinct_failures);
    try t.expectEqual(13, sample.missing_file_sync.failures);
    try t.expectEqual(14, sample.missing_dir_sync.failures);
    const file = sample.missing_file_sync.first.?;
    const dir = sample.missing_dir_sync.first.?;
    try t.expect(file.case_number <= sample.cases and dir.case_number <= sample.cases);
    try t.expect(file.one_minimal and dir.one_minimal);
    try t.expect(file.remaining_groups <= file.original_groups);
    try t.expect(dir.remaining_groups <= dir.original_groups);
    try t.expectEqual(0, sample.correct.failures);
    try t.expectEqual(625 - 256, sample.correct.effects.injected);
    try t.expect(sample.missing_file_sync.effects.data_effects > 0);
    try t.expect(sample.missing_dir_sync.effects.metadata_effects > 0);
}

test "search accounts for misses and only credits executed pairs" {
    const t = std.testing;
    var corpus: Corpus = .{};
    corpus.observe(.{ .stage, .crash, .publish, .sync_dir });
    corpus.observe(.{ .stage, .crash, .sync_file, .stage });
    try t.expectEqual(1, corpus.len);
    for (std.enums.values(Method)) |method| {
        const empty = try measure(t.allocator, t.io, method, 13, .{ .time_ns = 0 });
        try t.expectEqual(0, empty.cases);
        try t.expectEqual(0, empty.distinct_failures);
        try t.expect(!empty.exhausted);
        const short = try measure(t.allocator, t.io, method, 13, .{ .cases = 5 });
        try t.expectEqual(5, short.cases);
        try t.expect(!short.exhausted);
    }
}

test "all search methods pair the correct publisher and preserve reproducible findings" {
    const t = std.testing;
    for (std.enums.values(Method)) |method| {
        const trial = try measure(t.allocator, t.io, method, 0xC0FFEE, .{ .cases = 96 });
        try t.expectEqual(96, trial.cases);
        try t.expectEqual(0, trial.correct.failures);
        try t.expectEqual(trial.correct.effects.injected, trial.missing_file_sync.effects.injected);
        try t.expectEqual(trial.correct.effects.injected, trial.missing_dir_sync.effects.injected);
        var stats: Summary = .{};
        stats.record(null);
        stats.record(trial.missing_file_sync.first);
        stats.record(trial.missing_dir_sync.first);
        try t.expectEqual(trial.distinct_failures, stats.hits);
        try t.expectEqual(stats.hits, stats.original_replays);
        try t.expectEqual(stats.hits, stats.reduced_replays);
        try t.expectEqual(3, stats.hits + stats.misses);
    }
}
