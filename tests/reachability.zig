//! Required states: seed loops, crash sweeps, and campaigns that never reach
//! a state in `must_reach` can enforce it. Campaigns opt in on the summary.
const std = @import("std");
const mar = @import("marionette");

const identity: mar.ReplayIdentity = .{ .build = "reach-test", .sut = "reach" };

/// Reaches `coin.heads` or `coin.tails`, and `coin.edge` only for one value
/// in a thousand.
const Coin = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }

    fn scenario(case: *mar.SimCase(@This())) !void {
        const control = case.control();
        if (try control.chooseBool("coin.flip")) control.reach("coin.heads") else case.env().reach("coin.tails");
        if (try control.chooseIntLessThan("coin.roll", u32, 1000) == 0) control.reach("coin.edge");
    }
};

test "reach: a seed loop must reach every required state" {
    const Both = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario, .must_reach = &.{ "coin.heads", "coin.tails" } });
    try Both.fuzz(std.testing.allocator, .{ .seed = 5 }, .{ .seeds = 16 });

    const Edge = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario, .must_reach = &.{ "coin.heads", "coin.edge" } });
    try std.testing.expectError(error.RequiredStateUnreached, Edge.fuzz(std.testing.allocator, .{ .seed = 5 }, .{ .seeds = 16 }));
    // A rerun checks one seed's failure only, never reachability.
    try Edge.fuzz(std.testing.allocator, .{}, .{ .seeds = 16, .rerun = 3 });
    // A shard checks its own seeds; an empty shard checks nothing.
    try Both.fuzz(std.testing.allocator, .{ .seed = 5 }, .{ .seeds = 16, .shard = .{ .index = 1, .count = 2 } });
    try Edge.fuzz(std.testing.allocator, .{ .seed = 5 }, .{ .seeds = 1, .shard = .{ .index = 1, .count = 2 } });

    // A harness without `must_reach` requires nothing.
    const Free = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario });
    try Free.fuzz(std.testing.allocator, .{ .seed = 5 }, .{ .seeds = 2 });
}

test "reach: the trace marks each reached state" {
    const H = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario });
    var report = try H.run(std.testing.allocator, .{ .seed = 5 });
    defer report.deinit();
    const trace = report.passed.trace;
    const names = [_][]const u8{ "coin.heads", "coin.tails", "coin.edge" };
    var seen = [_]bool{ false, false, false };
    try mar.trace.markReached(trace, &names, &seen);
    try std.testing.expect(seen[0] != seen[1]);
    try std.testing.expect(std.mem.indexOf(u8, trace, if (seen[0]) " run.reach name=coin.heads\n" else " run.reach name=coin.tails\n") != null);
}

test "reach: production envs record nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var production = try mar.Production.init(.{ .allocator = std.testing.allocator, .io = std.testing.io, .root_dir = tmp.dir });
    defer production.deinit();
    production.env().reach("never.recorded");
}

/// Writes a file and syncs it, under a lost-write crash sweep.
const WriteSync = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }

    fn scenario(case: *mar.SimCase(@This())) !void {
        const control = case.control();
        const disk = case.env().disk;
        try case.armCrashPoint();
        const outcome = blk: {
            disk.write(.{ .path = "data", .offset = 0, .bytes = "DATA" }) catch |err| break :blk err;
            disk.sync(.{ .path = "data" }) catch |err| {
                case.env().reach("crash.after_write_before_sync");
                break :blk err;
            };
        };
        const fired = try case.finishCrashPoint();
        outcome catch |err| switch (err) {
            error.DiskCrashed => {
                try std.testing.expect(fired);
                try control.disk.restart();
                try control.process.restart(0);
            },
            else => return err,
        };
    }
};

test "reach: a crash sweep must reach every required state" {
    const simulate: mar.World.SimulateOptions = .{ .disk = .{ .sector_size = 4 } };
    const H = mar.Harness(.{
        .init = WriteSync.init,
        .scenario = WriteSync.scenario,
        .simulate = simulate,
        .must_reach = &.{"crash.after_write_before_sync"},
    });
    var result = try H.sweepCrashPoints(std.testing.allocator, .{}, .{ .profile = .lost_write });
    defer result.deinit();
    try std.testing.expect(result.failure == null);

    const Never = mar.Harness(.{
        .init = WriteSync.init,
        .scenario = WriteSync.scenario,
        .simulate = simulate,
        .must_reach = &.{ "crash.after_write_before_sync", "crash.before_write" },
    });
    try std.testing.expectError(error.RequiredStateUnreached, Never.sweepCrashPoints(std.testing.allocator, .{}, .{ .profile = .lost_write }));

    // The sweep's own list replaces the harness's.
    try std.testing.expectError(error.RequiredStateUnreached, H.sweepCrashPoints(std.testing.allocator, .{}, .{
        .profile = .lost_write,
        .must_reach = &.{"crash.before_write"},
    }));
}

test "reach: a campaign counts the cases that reached each state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const H = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario, .must_reach = &.{ "coin.heads", "coin.tails", "coin.edge" } });

    var stopped = try H.campaign(std.testing.allocator, .{ .seed = 9 }, .{
        .io = std.testing.io,
        .cases = 24,
        .time_budget_ns = 0,
        .artifacts = .{ .parent = tmp.dir, .name = "coins", .identity = identity },
    });
    defer stopped.deinit();
    try std.testing.expectEqual(@as(u64, 1), stopped.executed_cases);

    var resumed = try H.campaign(std.testing.allocator, .{ .seed = 9 }, .{
        .io = std.testing.io,
        .cases = 24,
        .artifacts = .{ .parent = tmp.dir, .name = "coins", .identity = identity, .resume_existing = true },
    });
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 3), resumed.reached.len);
    try std.testing.expectEqualStrings("coin.heads", resumed.reached[0].name);
    try std.testing.expectEqual(@as(u64, 24), resumed.reached[0].cases + resumed.reached[1].cases);
    try std.testing.expect(resumed.reached[0].cases > 0 and resumed.reached[1].cases > 0);
    try std.testing.expectEqualStrings("coin.edge", resumed.unreached().?);
    try std.testing.expectError(error.RequiredStateUnreached, resumed.requireReached());

    // An uninterrupted campaign counts the same.
    var whole = try H.campaign(std.testing.allocator, .{ .seed = 9 }, .{ .io = std.testing.io, .cases = 24 });
    defer whole.deinit();
    for (whole.reached, resumed.reached) |expected, actual| try std.testing.expectEqual(expected.cases, actual.cases);

    var loaded_dir = try tmp.dir.openDir(std.testing.io, "coins", .{});
    defer loaded_dir.close(std.testing.io);
    var loaded = try mar.campaign.loadSummary(std.testing.allocator, std.testing.io, loaded_dir);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 3), loaded.reached.len);
    try std.testing.expectEqual(resumed.reached[1].cases, loaded.reached[1].cases);
}

test "reach: a resumed campaign must require the same states" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const H = mar.Harness(.{ .init = Coin.init, .scenario = Coin.scenario, .must_reach = &.{"coin.heads"} });
    var stopped = try H.campaign(std.testing.allocator, .{}, .{
        .io = std.testing.io,
        .cases = 4,
        .time_budget_ns = 0,
        .artifacts = .{ .parent = tmp.dir, .name = "coins", .identity = identity },
    });
    defer stopped.deinit();
    try std.testing.expectError(error.IncompatibleCampaign, H.campaign(std.testing.allocator, .{}, .{
        .io = std.testing.io,
        .cases = 4,
        .must_reach = &.{"coin.tails"},
        .artifacts = .{ .parent = tmp.dir, .name = "coins", .identity = identity, .resume_existing = true },
    }));
}
