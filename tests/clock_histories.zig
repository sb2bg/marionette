//! A tick-by-tick clock oracle. Only the simulator projects deadlines
//! onto the scheduler timeline. The reference waits for a reading to
//! reach its target and never computes the inverse.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const t = std.testing;
const Change = enum { forward, backward, suspend_host, slow, fast, normal };
const Wait = enum { awake, boot, real, elapsed_real };
const offset = -5;
const duration = 10;

fn wakeTime(steps: []const Change, wait: Wait) u64 {
    var half_ticks: i64 = offset * 2;
    var rate: i64 = 2;
    var suspended: i64 = 0;
    var jumped: i64 = 0;
    for (1..64) |tick| {
        half_ticks += rate;
        if (tick <= steps.len) switch (steps[tick - 1]) {
            .forward => jumped += 3,
            .backward => jumped -= 3,
            .suspend_host => suspended += 3,
            .slow => rate = 1,
            .fast => rate = 3,
            .normal => rate = 2,
        };
        const extra = switch (wait) {
            .awake => 0,
            .boot, .elapsed_real => suspended,
            .real => suspended + jumped,
        };
        if (@divFloor(half_ticks, 2) + extra >= duration + offset) return tick;
    }
    unreachable; // Even three backward jumps and half speed take at most 38 ticks.
}

const Sleeper = struct {
    io: Io,
    world: *mar.World,
    wait: Wait,
    woke_at: ?u64 = null,

    fn run(self: *Sleeper) void {
        const timeout: Io.Timeout = switch (self.wait) {
            .elapsed_real => .{ .duration = .{ .raw = .fromNanoseconds(duration), .clock = .real } },
            else => .{ .deadline = .{
                .raw = .fromNanoseconds(offset + duration),
                .clock = switch (self.wait) {
                    .awake => .awake,
                    .boot => .boot,
                    .real => .real,
                    .elapsed_real => unreachable,
                },
            } },
        };
        timeout.sleep(self.io) catch return;
        self.woke_at = self.world.now();
    }
};

fn check(steps: []const Change) !void {
    var world = try mar.World.init(t.allocator, .{ .seed = 13 });
    defer world.deinit();
    const sim = try world.simulate(.{
        .network = .{ .nodes = 2 },
        .clocks = .{ .hosts = &.{ .{}, .{ .offset_ns = offset } } },
    });
    const steady = sim.env.io();
    const under_test = (try sim.envForNode(1)).io();
    var sleepers: [4]Sleeper = undefined;
    var group: Io.Group = .init;
    defer group.cancel(under_test);
    for (&sleepers, std.enums.values(Wait)) |*sleeper, wait| {
        sleeper.* = .{ .io = under_test, .world = &world, .wait = wait };
        try group.concurrent(under_test, Sleeper.run, .{sleeper});
    }
    // No deadline can expire before the final change. A change can make
    // an absolute deadline immediately due.
    for (steps) |change| {
        try steady.sleep(.fromNanoseconds(1), .awake);
        switch (change) {
            .forward => try sim.control.jumpClock(1, 3),
            .backward => try sim.control.jumpClock(1, -3),
            .suspend_host => try sim.control.suspendClock(1, 3),
            .slow => try sim.control.setClockDrift(1, -500_000),
            .fast => try sim.control.setClockDrift(1, 500_000),
            .normal => try sim.control.setClockDrift(1, 0),
        }
    }
    try group.await(under_test);
    for (sleepers) |sleeper| try t.expectEqual(@as(?u64, wakeTime(steps, sleeper.wait)), sleeper.woke_at);
    try sim.control.checkResources();
}

test "clock changes while waiting agree with an independent tick-by-tick model" {
    switch (@import("builtin").os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    var cases = try mar.testing.Histories(Change, 3).init(std.enums.values(Change), .{});
    while (cases.next()) |case| {
        errdefer {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "clock history {d} {any}\n", .{ case.index, case.steps }) catch unreachable;
            Io.File.stderr().writeStreamingAll(t.io, msg) catch {};
        }
        try check(case.steps);
    }
}
