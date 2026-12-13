const std = @import("std");
const mar = @import("marionette");
const t = std.testing;

test "histories enumerate the empty case and each ordered word shortest first" {
    var search = try mar.testing.Histories(u8, 2).init("ba", .{});
    const expected = [_][]const u8{ "", "b", "a", "bb", "ba", "ab", "aa" };
    try t.expectEqual(expected.len, search.total);
    for (expected, 0..) |steps, index| {
        const case = search.next().?;
        try t.expectEqual(index, case.index);
        try t.expectEqualStrings(steps, case.steps);
        try t.expectEqualStrings("aa", search.at(6).?.steps);
    }
    try t.expect(search.next() == null and search.at(7) == null);
    var empty = try mar.testing.Histories(u8, 0).init("x", .{});
    try t.expectEqualStrings("", empty.next().?.steps);
    try t.expect(empty.next() == null);
}

test "histories shard a depth range without gaps, rerun by global index and reject bad requests" {
    const Search = mar.testing.Histories(u8, 3);
    var whole = try Search.init("ab", .{ .min_steps = 2 });
    try t.expectEqual(@as(u64, 12), whole.total);
    try t.expectEqualStrings("aa", whole.at(0).?.steps);
    try t.expectEqualStrings("aaa", whole.at(4).?.steps);
    for ([_]u64{ 1, 3, 5, 15 }) |workers| {
        var seen: [12]bool = @splat(false);
        for (0..@intCast(workers)) |index| {
            const shard: mar.seed.Shard = .{ .index = index, .count = workers };
            var search = try Search.init("ab", .{ .min_steps = 2, .shard = shard });
            var n: u64 = 0;
            while (search.next()) |case| {
                try t.expectEqual(index, case.index % workers);
                try t.expect(!seen[case.index]);
                seen[case.index] = true;
                try t.expectEqualStrings(whole.at(case.index).?.steps, case.steps);
                n += 1;
            }
            try t.expectEqual(n, search.count());
        }
        for (seen) |yes| try t.expect(yes);
    }
    var rerun = try Search.init("ab", .{ .min_steps = 2, .shard = .{ .index = 1, .count = 2 }, .rerun = 6 });
    try t.expectEqualStrings("aba", rerun.next().?.steps);
    try t.expect(rerun.next() == null);
    try t.expectError(error.InvalidHistoryBounds, Search.init("", .{}));
    try t.expectError(error.InvalidHistoryBounds, Search.init("ab", .{ .min_steps = 4 }));
    try t.expectError(error.InvalidHistoryIndex, Search.init("ab", .{ .min_steps = 2, .rerun = 12 }));
    try t.expectError(error.InvalidSeedShard, Search.init("ab", .{ .shard = .{ .count = 0 } }));
}

test "histories count and seek at the u64 limit without wrapping" {
    const end = std.math.maxInt(u64);
    var search = try mar.testing.Histories(u8, 63).init("01", .{});
    try t.expectEqual(end, search.total);
    for (search.at(end - 1).?.steps) |byte| try t.expectEqual(@as(u8, '1'), byte);
    try t.expect(search.at(end) == null);
    try t.expectError(error.HistoryCountOverflow, mar.testing.Histories(u8, 64).init("01", .{}));
    try t.expectError(error.HistoryCountOverflow, mar.testing.Histories(u8, 41).init("abc", .{}));
}

const Op = enum { write, sync, crash };

const Example = struct {
    const H = mar.Harness(.{ .Input = []const Op, .init = init, .scenario = scenario });

    fn init(_: mar.Sim) Example {
        return .{};
    }

    fn scenario(case: *mar.SimCase(Example)) !void {
        var state: enum { empty, dirty, durable } = .empty;
        for (H.input()) |op| switch (op) {
            .write => state = .dirty,
            .sync => if (state == .dirty) {
                state = .durable;
            },
            .crash => if (state == .dirty) return error.UnsyncedWrite,
        };
        case.env().record("example.complete", .{});
    }
};

test "the harness records the concrete history across buffer reuse and replay" {
    var search = try mar.testing.Histories(Op, 3).init(&.{ .write, .sync, .crash }, .{});
    const identity: mar.ReplayIdentity = .{ .build = "history-test", .sut = "write-policy" };
    while (search.next()) |case| {
        var report = try Example.H.run(t.allocator, .{ .input = case.steps });
        defer report.deinit();
        if (report == .passed) continue;
        try t.expectEqualSlices(Op, &.{ .write, .crash }, case.steps);
        _ = search.next().?;
        const bytes = try mar.ReplayCapsule.encode(t.allocator, &report, identity);
        defer t.allocator.free(bytes);
        var capsule = try mar.ReplayCapsule.decode(t.allocator, bytes);
        defer capsule.deinit();
        var replayed = try Example.H.replay(t.allocator, &capsule, identity);
        defer replayed.deinit();
        try t.expect(replayed == .failed);
        try t.expectEqual(mar.RunFailureKind.scenario_error, replayed.failed.kind);
        try t.expectEqualStrings("UnsyncedWrite", replayed.failed.error_name.?);
        try t.expectEqualStrings(report.failed.first_trace, replayed.failed.first_trace);
        return;
    }
    return error.MissedShortestFailure;
}
