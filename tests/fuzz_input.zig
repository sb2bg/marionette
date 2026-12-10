//! `std.testing.fuzz` input as the source of simulator decisions.
const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");

const fibers = builtin.os.tag == .macos or builtin.os.tag == .linux;

const Picks = struct {
    var values: [3]u64 = undefined;

    fn init(_: mar.Sim) @This() {
        return .{};
    }

    /// Fails when the coin lands true and the pick is small.
    fn scenario(case: *mar.SimCase(@This())) !void {
        const world = case.control().world;
        values[0] = try world.chooseIntLessThan("fuzz.pick", u64, 1000);
        values[1] = @intFromBool(try world.chooseBool("fuzz.coin"));
        values[2] = try world.chooseU64("fuzz.wide");
        if (values[1] == 1 and values[0] < 500) return error.SmallPickWithCoin;
    }
};

const H = mar.Harness(.{ .init = Picks.init, .scenario = Picks.scenario });

fn picksFor(bytes: []const u8) ![3]u64 {
    var smith: std.testing.Smith = .{ .in = bytes };
    var report = try H.runFuzzInput(std.testing.allocator, .{ .seed = 1 }, &smith);
    defer report.deinit();
    return Picks.values;
}

fn input(comptime fill: u8) [64]u8 {
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = fill +% @as(u8, @truncate(index *% 37));
    return bytes;
}

test "fuzz input: the input chooses the decisions and the tape records them" {
    const first_input = input(1);
    const first = try picksFor(&first_input);
    try std.testing.expectEqualSlices(u64, &first, &(try picksFor(&first_input)));
    const other_input = input(200);
    try std.testing.expect(!std.mem.eql(u64, &first, &(try picksFor(&other_input))));

    // The seed alone no longer decides: the seeded run differs.
    var seeded = try H.run(std.testing.allocator, .{ .seed = 1 });
    defer seeded.deinit();
    try std.testing.expect(!std.mem.eql(u64, &first, &Picks.values));

    var smith: std.testing.Smith = .{ .in = &first_input };
    var report = try H.runFuzzInput(std.testing.allocator, .{ .seed = 1 }, &smith);
    defer report.deinit();
    const tape = switch (report) {
        .passed => |passed| passed.decision_tape.entries,
        .failed => |failed| failed.decision_tape.entries,
    };
    try std.testing.expectEqual(@as(usize, 3), tape.len);
    try std.testing.expectEqual(first[0], tape[0].selected);
    try std.testing.expectEqual(first[1], tape[1].selected);
    try std.testing.expectEqual(first[2], tape[2].selected);
}

/// Corpus-mode smith input: each choice reads one little-endian `u64`.
fn corpusValues(comptime choices: []const u64) [choices.len * 8]u8 {
    var bytes: [choices.len * 8]u8 = undefined;
    for (choices, 0..) |choice, index| std.mem.writeInt(u64, bytes[index * 8 ..][0..8], choice, .little);
    return bytes;
}

test "fuzz input: a failure replays and reduces from its capsule without the fuzzer" {
    const identity: mar.replay.Identity = .{ .build = "fuzz-input", .sut = "picks" };
    // pick 5, coin true: the failing combination.
    const bytes = corpusValues(&.{ 5, 1, 42 });
    var smith: std.testing.Smith = .{ .in = &bytes };
    var report = try H.runFuzzInput(std.testing.allocator, .{ .seed = 7 }, &smith);
    defer report.deinit();
    try std.testing.expectEqualStrings("SmallPickWithCoin", report.failed.error_name.?);
    // The seed alone passes.
    try H.expectPass(std.testing.allocator, .{ .seed = 7 });

    const encoded = try mar.replay.Capsule.encode(std.testing.allocator, &report, identity);
    defer std.testing.allocator.free(encoded);
    var capsule = try mar.replay.Capsule.decode(std.testing.allocator, encoded);
    defer capsule.deinit();

    var replayed = try H.replay(std.testing.allocator, &capsule, identity);
    defer replayed.deinit();
    try std.testing.expectEqualStrings("SmallPickWithCoin", replayed.failed.error_name.?);
    try std.testing.expectEqualStrings(report.failed.first_trace, replayed.failed.first_trace);

    var reduced = try H.reduceCapsule(std.testing.allocator, &capsule, identity, .{});
    defer reduced.deinit();
    try std.testing.expect(reduced.report().* == .failed);
}

test "fuzz input: the input steers the scheduler" {
    if (!fibers) return error.SkipZigTest;

    const Order = struct {
        var first: ?u8 = null;

        fn init(_: mar.Sim) @This() {
            return .{};
        }

        fn mark(id: u8) void {
            if (first == null) first = id;
        }

        fn scenario(case: *mar.SimCase(@This())) !void {
            const io = case.env().io();
            first = null;
            var a = try std.Io.concurrent(io, mark, .{1});
            var b = try std.Io.concurrent(io, mark, .{2});
            a.await(io);
            b.await(io);
        }
    };
    const Scheduled = mar.Harness(.{ .init = Order.init, .scenario = Order.scenario });

    // Always the first ready task, then always the second where there is one.
    const zeros: [16]u64 = @splat(0);
    const ones: [16]u64 = @splat(1);
    const firsts = corpusValues(&zeros);
    const seconds = corpusValues(&ones);
    var seen = [_]bool{ false, false };
    inline for (.{ &firsts, &seconds }) |bytes| {
        var smith: std.testing.Smith = .{ .in = bytes };
        try Scheduled.expectFuzzInputPass(std.testing.allocator, .{ .seed = 3 }, &smith);
        seen[Order.first.? - 1] = true;
    }
    try std.testing.expect(seen[0] and seen[1]);
}

var fuzz_runs: usize = 0;

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    fuzz_runs += 1;
    const Passing = mar.Harness(.{ .init = Picks.init, .scenario = passingScenario });
    try Passing.expectFuzzInputPass(std.testing.allocator, .{}, smith);
}

fn passingScenario(case: *mar.SimCase(Picks)) !void {
    _ = try case.control().world.chooseIntLessThan("fuzz.pick", u64, 1000);
}

test "fuzz input: std.testing.fuzz drives a harness" {
    fuzz_runs = 0;
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{ "seed corpus", "another input" } });
    try std.testing.expect(fuzz_runs >= 2);
}

test "fuzz input: a watchdog is rejected" {
    var smith: std.testing.Smith = .{ .in = "" };
    try std.testing.expectError(error.FuzzInputWithWatchdog, H.runFuzzInput(std.testing.allocator, .{ .watchdog = .{} }, &smith));
}
