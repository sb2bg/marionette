//! Independent per-host clocks: offsets, drift, wall-clock jumps, suspend,
//! timer delays, and their seeded draws.
const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");

const fibers = builtin.os.tag == .macos or builtin.os.tag == .linux;
const Io = std.Io;

fn reads(io: Io, clock: Io.Clock) i96 {
    return Io.Clock.now(clock, io).nanoseconds;
}

fn twoHosts(world: *mar.World, clocks: mar.ClockOptions) !mar.Sim {
    return world.simulate(.{ .network = .{ .nodes = 2 }, .clocks = clocks });
}

test "clocks: the default keeps every host on one clock" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0, .start_ns = 500 });
    defer world.deinit();
    const sim = try twoHosts(&world, .{});
    try sim.control.runFor(40);
    for (0..2) |node| {
        const io = (try sim.envForNode(@intCast(node))).io();
        inline for (.{ Io.Clock.real, .awake, .boot }) |clock| try std.testing.expectEqual(@as(i96, 540), reads(io, clock));
    }
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "clock.") == null);
}

test "clocks: a host's offset and drift shape all three of its clocks" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try twoHosts(&world, .{ .hosts = &.{ .{}, .{ .offset_ns = 1000, .drift_ppm = 100_000 } } });
    try sim.control.runFor(1000);
    const steady = (try sim.envForNode(0)).io();
    const fast = (try sim.envForNode(1)).io();
    inline for (.{ Io.Clock.real, .awake, .boot }) |clock| {
        try std.testing.expectEqual(@as(i96, 1000), reads(steady, clock));
        try std.testing.expectEqual(@as(i96, 2100), reads(fast, clock));
    }
    try std.testing.expectEqual(@as(i128, 2100), try sim.control.hostClock(1, .awake));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "clock.host host=1 offset_ns=1000 drift_ppm=100000\n") != null);
    try std.testing.expectError(error.InvalidNode, sim.control.hostClock(2, .awake));
}

test "clocks: a sleep lasts its duration on the host's own clock" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try twoHosts(&world, .{ .hosts = &.{ .{ .drift_ppm = -500_000 }, .{ .drift_ppm = 100_000 } } });

    // Half speed: 100 local nanoseconds take 200 of true time.
    try Io.sleep((try sim.envForNode(0)).io(), .fromNanoseconds(100), .awake);
    try std.testing.expectEqual(@as(u64, 200), world.now());
    // 10% fast: 1100 local nanoseconds take 1000.
    try Io.sleep((try sim.envForNode(1)).io(), .fromNanoseconds(1100), .boot);
    try std.testing.expectEqual(@as(u64, 1200), world.now());
}

const Sleeper = struct {
    io: Io,
    timeout: Io.Timeout,
    woke_at: ?u64 = null,
    world: *mar.World,

    fn run(self: *Sleeper) void {
        self.timeout.sleep(self.io) catch return;
        self.woke_at = self.world.now();
    }
};

test "clocks: a real-clock jump moves absolute real deadlines only" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();

    var absolute: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .deadline = .{ .raw = .fromNanoseconds(1000), .clock = .real } } };
    var relative: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .duration = .{ .raw = .fromNanoseconds(1000), .clock = .real } } };
    var monotonic: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .deadline = .{ .raw = .fromNanoseconds(1000), .clock = .awake } } };
    var a = try io.concurrent(Sleeper.run, .{&absolute});
    var b = try io.concurrent(Sleeper.run, .{&relative});
    var c = try io.concurrent(Sleeper.run, .{&monotonic});
    // The sleepers start when the main task first blocks.
    try Io.sleep(io, .fromNanoseconds(100), .awake);

    try sim.control.jumpClock(0, 600);
    try std.testing.expectEqual(@as(i96, 700), reads(io, .real));
    try std.testing.expectEqual(@as(i96, 100), reads(io, .awake));
    try std.testing.expectEqual(@as(i96, 100), reads(io, .boot));
    a.await(io);
    b.await(io);
    c.await(io);
    try std.testing.expectEqual(@as(?u64, 400), absolute.woke_at);
    try std.testing.expectEqual(@as(?u64, 1000), relative.woke_at);
    try std.testing.expectEqual(@as(?u64, 1000), monotonic.woke_at);

    // A backward jump makes an absolute real deadline later.
    try sim.control.jumpClock(0, -500);
    try std.testing.expectEqual(@as(i96, 1100), reads(io, .real));
    var later: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .deadline = .{ .raw = .fromNanoseconds(1200), .clock = .real } } };
    later.run();
    try std.testing.expectEqual(@as(?u64, 1100), later.woke_at);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "clock.jump host=0 delta_ns=-500\n") != null);
}

test "clocks: a suspend moves boot and real but not awake" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();

    var boot: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .duration = .{ .raw = .fromNanoseconds(1000), .clock = .boot } } };
    var awake: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .duration = .{ .raw = .fromNanoseconds(1000), .clock = .awake } } };
    var a = try io.concurrent(Sleeper.run, .{&boot});
    var b = try io.concurrent(Sleeper.run, .{&awake});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    try sim.control.suspendClock(0, 300);
    try std.testing.expectEqual(@as(i96, 400), reads(io, .boot));
    try std.testing.expectEqual(@as(i96, 400), reads(io, .real));
    try std.testing.expectEqual(@as(i96, 100), reads(io, .awake));
    a.await(io);
    b.await(io);
    try std.testing.expectEqual(@as(?u64, 700), boot.woke_at);
    try std.testing.expectEqual(@as(?u64, 1000), awake.woke_at);
}

test "clocks: a drift change applies from now on" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    try sim.control.runFor(100);
    try sim.control.setClockDrift(0, 250_000);
    try sim.control.runFor(400);
    try std.testing.expectEqual(@as(i128, 600), try sim.control.hostClock(0, .awake));
    try std.testing.expectError(error.InvalidClockOptions, sim.control.setClockDrift(0, 600_000));
    try std.testing.expectError(error.InvalidNode, sim.control.jumpClock(1, 5));
}

test "clocks: a futex timeout runs on the host's clock" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{ .clocks = .{ .hosts = &.{.{ .drift_ppm = -500_000 }} } });
    const io = sim.env.io();
    var word: u32 = 0;
    try io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromNanoseconds(50), .clock = .awake } });
    try std.testing.expectEqual(@as(u64, 100), world.now());
}

test "clocks: timers fire late by a drawn delay" {
    if (!fibers) return error.SkipZigTest;
    var late_sleep = false;
    var late_wait = false;
    for (0..16) |seed| {
        var world = try mar.World.init(std.testing.allocator, .{ .seed = seed });
        defer world.deinit();
        const sim = try world.simulate(.{ .clocks = .{ .max_timer_delay_ns = 50 } });
        const io = sim.env.io();
        try Io.sleep(io, .fromNanoseconds(10), .awake);
        try std.testing.expect(world.now() >= 10 and world.now() <= 60);
        if (world.now() > 10) late_sleep = true;
        try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "site=clock.timer_delay") != null);

        const start = world.now();
        var word: u32 = 0;
        try io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromNanoseconds(10), .clock = .awake } });
        try std.testing.expect(world.now() - start >= 10 and world.now() - start <= 60);
        if (world.now() - start > 10) late_wait = true;
    }
    try std.testing.expect(late_sleep and late_wait);
}

test "clocks: seeded offsets and drift are drawn per host and replay" {
    var offsets: [2]i128 = undefined;
    for (0..2) |round| {
        var world = try mar.World.init(std.testing.allocator, .{ .seed = 77 });
        defer world.deinit();
        const sim = try world.simulate(.{
            .network = .{ .nodes = 3 },
            .clocks = .{ .hosts = &.{.{}}, .max_offset_ns = 1_000_000, .max_drift_ppm = 200 },
        });
        try sim.control.runFor(1_000_000);
        try std.testing.expectEqual(@as(i128, 1_000_000), try sim.control.hostClock(0, .awake));
        const one = try sim.control.hostClock(1, .awake);
        const two = try sim.control.hostClock(2, .awake);
        try std.testing.expect(one != two);
        for ([_]i128{ one, two }) |reading| try std.testing.expect(@abs(reading - 1_000_000) <= 1_000_200);
        offsets[round] = one;
        try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "site=clock.offset") != null);
        try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "site=clock.drift") != null);
    }
    try std.testing.expectEqual(offsets[0], offsets[1]);
}

test "clocks: invalid options are rejected" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    try std.testing.expectError(error.InvalidClockOptions, world.simulate(.{ .clocks = .{ .hosts = &.{ .{}, .{} } } }));
    try std.testing.expectError(error.InvalidClockOptions, world.simulate(.{ .clocks = .{ .hosts = &.{.{ .drift_ppm = 500_001 }} } }));
    try std.testing.expectError(error.InvalidClockOptions, world.simulate(.{ .clocks = .{ .max_drift_ppm = 500_001 } }));
}

const Skewed = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }

    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = case.env().io();
        try Io.sleep(io, .fromNanoseconds(100), .awake);
        try case.control().jumpClock(1, -40);
        const skew = reads((try case.sim.envForNode(1)).io(), .real) - reads(io, .real);
        if (skew < 0) return error.ClockWentBackward;
    }
};

test "clocks: a capsule carries clock options and replays" {
    if (!fibers) return error.SkipZigTest;
    const H = mar.Harness(.{
        .init = Skewed.init,
        .scenario = Skewed.scenario,
        .simulate = mar.World.SimulateOptions{
            .network = .{ .nodes = 2 },
            .clocks = .{ .hosts = &.{.{ .drift_ppm = 3 }}, .max_offset_ns = 20, .max_timer_delay_ns = 5 },
        },
    });
    const identity: mar.replay.Identity = .{ .build = "clocks", .sut = "skew" };
    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var report = try H.run(std.testing.allocator, .{ .seed = seed });
        defer report.deinit();
        if (report == .passed) continue;
        try std.testing.expectEqualStrings("ClockWentBackward", report.failed.error_name.?);
        const encoded = try mar.replay.Capsule.encode(std.testing.allocator, &report, identity);
        defer std.testing.allocator.free(encoded);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "\"max_offset_ns\":20") != null);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "\"drift_ppm\":3") != null);
        var capsule = try mar.replay.Capsule.decode(std.testing.allocator, encoded);
        defer capsule.deinit();
        var replayed = try H.replay(std.testing.allocator, &capsule, identity);
        defer replayed.deinit();
        try std.testing.expectEqualStrings(report.failed.first_trace, replayed.failed.first_trace);
        return;
    }
    return error.NoSkewFound;
}

test "clocks: network timeouts run on the host's clock" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 7, .tick_ns = 1 });
    defer world.deinit();
    // Both hosts run at half speed, so each timeout takes twice its length.
    const sim = try world.simulate(.{
        .network = .{ .nodes = 2 },
        .clocks = .{ .hosts = &.{ .{ .drift_ppm = -500_000 }, .{ .drift_ppm = -500_000 } } },
    });
    const server_io = (try sim.envForNode(0)).io();
    const client_io = (try sim.envForNode(1)).io();
    const address = mar.AnyNetworkControl.hostIp4(0, 7000);
    var listener = try address.listen(server_io, .{});
    defer listener.deinit(server_io);

    // A connect that cannot finish: the link's latency is unbounded.
    try sim.control.network.setLatency(.{ .min_latency_ns = 0, .latency_jitter_ns = std.math.maxInt(u64) });
    try std.testing.expectError(error.Timeout, address.connect(client_io, .{
        .mode = .stream,
        .timeout = .{ .duration = .{ .raw = .fromNanoseconds(10), .clock = .awake } },
    }));
    try std.testing.expectEqual(@as(u64, 20), world.now());

    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    const client = try address.connect(client_io, .{ .mode = .stream });
    defer client.close(client_io);
    const server = try listener.accept(server_io);
    defer server.close(server_io);
    var buffer: [1]u8 = undefined;
    var data = [_][]u8{&buffer};
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    defer batch.cancel(server_io);
    _ = batch.add(.{ .net_read = .{ .socket_handle = server.socket.handle, .data = &data } });
    const start = world.now();
    const local_start = reads(server_io, .awake);
    try std.testing.expectError(error.Timeout, batch.awaitConcurrent(server_io, .{ .duration = .{ .raw = .fromNanoseconds(50), .clock = .awake } }));
    try std.testing.expectEqual(local_start + 50, reads(server_io, .awake));
    // Half speed: the true wait is twice as long, give or take the local
    // clock's rounding.
    try std.testing.expect(world.now() - start >= 99 and world.now() - start <= 100);
}

fn realAt(ns: i96) Io.Timeout {
    return .{ .deadline = .{ .raw = .fromNanoseconds(ns), .clock = .real } };
}

const FutexWaiter = struct {
    io: Io,
    world: *mar.World,
    timeout: Io.Timeout,
    word: u32 = 0,
    woke_at: ?u64 = null,

    fn run(self: *FutexWaiter) void {
        self.io.futexWaitTimeout(u32, &self.word, 0, self.timeout) catch return;
        self.woke_at = self.world.now();
    }
};

test "clocks: a jump moves a parked futex wait's deadline either way" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();

    var earlier: FutexWaiter = .{ .io = io, .world = &world, .timeout = realAt(1000) };
    var first = try io.concurrent(FutexWaiter.run, .{&earlier});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    try sim.control.jumpClock(0, 600);
    first.await(io);
    try std.testing.expectEqual(@as(?u64, 400), earlier.woke_at);

    // Real reads 1000 at true 400; wait for 1500, then step back 300.
    var later: FutexWaiter = .{ .io = io, .world = &world, .timeout = realAt(1500) };
    var second = try io.concurrent(FutexWaiter.run, .{&later});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    try sim.control.jumpClock(0, -300);
    second.await(io);
    try std.testing.expectEqual(@as(?u64, 1200), later.woke_at);
    try std.testing.expect(world.armed_deadlines.head == null);
}

const Jumper = struct {
    control: mar.Control,
    io: Io,

    fn run(self: *Jumper) void {
        Io.sleep(self.io, .fromNanoseconds(100), .awake) catch return;
        self.control.jumpClock(0, 600) catch return;
    }
};

test "clocks: a jump moves the main context's parked deadline" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    var jumper: Jumper = .{ .control = sim.control, .io = io };
    var task = try io.concurrent(Jumper.run, .{&jumper});
    var word: u32 = 0;
    try io.futexWaitTimeout(u32, &word, 0, realAt(1000));
    try std.testing.expectEqual(@as(u64, 400), world.now());
    task.await(io);
}

const Connector = struct {
    io: Io,
    world: *mar.World,
    result: ?anyerror = null,
    at: u64 = 0,

    fn run(self: *Connector) void {
        if (mar.AnyNetworkControl.hostIp4(0, 7000).connect(self.io, .{ .mode = .stream, .timeout = realAt(1000) })) |stream| {
            stream.close(self.io);
        } else |err| self.result = err;
        self.at = self.world.now();
    }
};

test "clocks: a jump moves a parked connect's deadline" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 7 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const server_io = (try sim.envForNode(0)).io();
    const client_io = (try sim.envForNode(1)).io();
    var listener = try mar.AnyNetworkControl.hostIp4(0, 7000).listen(server_io, .{});
    defer listener.deinit(server_io);
    try sim.control.network.setLatency(.{ .min_latency_ns = 0, .latency_jitter_ns = std.math.maxInt(u64) });

    var connector: Connector = .{ .io = client_io, .world = &world };
    var task = try client_io.concurrent(Connector.run, .{&connector});
    try Io.sleep(server_io, .fromNanoseconds(100), .awake);
    try sim.control.jumpClock(1, 600);
    task.await(client_io);
    try std.testing.expectEqual(@as(?anyerror, error.Timeout), connector.result);
    try std.testing.expectEqual(@as(u64, 400), connector.at);
}

const BatchReader = struct {
    io: Io,
    world: *mar.World,
    handle: Io.net.Socket.Handle,
    timed_out: bool = false,
    at: u64 = 0,

    fn run(self: *BatchReader) void {
        var buffer: [1]u8 = undefined;
        var data = [_][]u8{&buffer};
        var storage: [1]Io.Operation.Storage = undefined;
        var batch = Io.Batch.init(&storage);
        defer batch.cancel(self.io);
        _ = batch.add(.{ .net_read = .{ .socket_handle = self.handle, .data = &data } });
        if (batch.awaitConcurrent(self.io, realAt(1000))) |_| {} else |err| self.timed_out = err == error.Timeout;
        self.at = self.world.now();
    }
};

test "clocks: a backward jump delays a parked batch's deadline" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 7 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const server_io = (try sim.envForNode(0)).io();
    const client_io = (try sim.envForNode(1)).io();
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    const address = mar.AnyNetworkControl.hostIp4(0, 7000);
    var listener = try address.listen(server_io, .{});
    defer listener.deinit(server_io);
    const client = try address.connect(client_io, .{ .mode = .stream });
    defer client.close(client_io);
    const server = try listener.accept(server_io);
    defer server.close(server_io);

    const start = world.now();
    var reader: BatchReader = .{ .io = server_io, .world = &world, .handle = server.socket.handle };
    var task = try server_io.concurrent(BatchReader.run, .{&reader});
    try Io.sleep(client_io, .fromNanoseconds(100), .awake);
    try sim.control.jumpClock(0, -200);
    task.await(server_io);
    try std.testing.expect(reader.timed_out);
    try std.testing.expectEqual(@as(u64, 1200), reader.at);
    try std.testing.expect(start < 1000);
}

test "clocks: a killed task's armed deadline is disarmed" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const io = (try sim.envForNode(1)).io();
    var waiter: FutexWaiter = .{ .io = io, .world = &world, .timeout = realAt(1000) };
    _ = try io.concurrent(FutexWaiter.run, .{&waiter});
    try Io.sleep(sim.env.io(), .fromNanoseconds(100), .awake);
    try std.testing.expect(world.armed_deadlines.head != null);
    try sim.control.process.kill(1);
    try std.testing.expect(world.armed_deadlines.head == null);
    try sim.control.jumpClock(1, 600);
    try std.testing.expectEqual(@as(?u64, null), waiter.woke_at);
}

test "clocks: a timer that fired stays fired when the clock steps back" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    var sleeper: Sleeper = .{ .io = io, .world = &world, .timeout = realAt(1000) };
    var task = try io.concurrent(Sleeper.run, .{&sleeper});
    // The main context's wait ends at 1000 before the sleeper, which fired
    // at the same time, runs again.
    try Io.sleep(io, .fromNanoseconds(1000), .awake);
    try sim.control.jumpClock(0, -500);
    task.await(io);
    try std.testing.expectEqual(@as(?u64, 1000), sleeper.woke_at);
}

test "clocks: CPU clocks are not host clocks" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{ .clocks = .{ .hosts = &.{.{ .offset_ns = 5 }} } });
    try std.testing.expectError(error.ClockUnavailable, sim.control.hostClock(0, .cpu_process));
    try std.testing.expectError(error.ClockUnavailable, sim.control.hostClock(0, .cpu_thread));
}

test "clocks: a far-future absolute deadline waits instead of expiring" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const never: Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(std.math.maxInt(i96)), .clock = .awake } };

    var waiter: FutexWaiter = .{ .io = io, .world = &world, .timeout = never };
    var task = try io.concurrent(FutexWaiter.run, .{&waiter});
    var sleeper: Sleeper = .{ .io = io, .world = &world, .timeout = never };
    var sleeping = try io.concurrent(Sleeper.run, .{&sleeper});
    // A duration past the clock's range used to panic.
    var long: Sleeper = .{ .io = io, .world = &world, .timeout = .{ .duration = .{ .raw = .fromNanoseconds(std.math.maxInt(i96)), .clock = .awake } } };
    var long_sleep = try io.concurrent(Sleeper.run, .{&long});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    try std.testing.expectEqual(@as(?u64, null), waiter.woke_at);
    try std.testing.expectEqual(@as(?u64, null), sleeper.woke_at);
    try std.testing.expectEqual(@as(?u64, null), long.woke_at);
    try std.testing.expectEqual(@as(usize, 3), sim.control.blockedTaskCount());
    io.futexWake(u32, &waiter.word, 1);
    task.await(io);
    try std.testing.expectEqual(@as(?u64, 100), waiter.woke_at);
    sleeping.cancel(io);
    long_sleep.cancel(io);
}

test "clocks: an absolute deadline near the end of time on a coarse tick waits" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const late: Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(std.math.maxInt(u64) - 3), .clock = .awake } };
    var waiter: FutexWaiter = .{ .io = io, .world = &world, .timeout = late };
    var task = try io.concurrent(FutexWaiter.run, .{&waiter});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    io.futexWake(u32, &waiter.word, 1);
    task.await(io);
    try std.testing.expectEqual(@as(?u64, 100), waiter.woke_at);
}

test "clocks: a deadline a slow host's clock never reaches waits" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{ .clocks = .{ .hosts = &.{.{ .offset_ns = -1000 }} } });
    const io = sim.env.io();
    const late: Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(std.math.maxInt(u64) - 3), .clock = .awake } };
    var waiter: FutexWaiter = .{ .io = io, .world = &world, .timeout = late };
    var task = try io.concurrent(FutexWaiter.run, .{&waiter});
    try Io.sleep(io, .fromNanoseconds(100), .awake);
    io.futexWake(u32, &waiter.word, 1);
    task.await(io);
    try std.testing.expectEqual(@as(?u64, 100), waiter.woke_at);
}

test "clocks: a wall jump brings an out-of-range target back onto the timeline" {
    if (!fibers) return error.SkipZigTest;
    const end = std.math.maxInt(u64);
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0, .start_ns = end - 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    var sleeper: Sleeper = .{ .io = io, .world = &world, .timeout = realAt(@as(i96, end) + 4) };
    var future = try io.concurrent(Sleeper.run, .{&sleeper});
    try io.sleep(.fromNanoseconds(2), .awake);
    try sim.control.jumpClock(0, 4);
    future.await(io);
    try std.testing.expectEqual(@as(?u64, end), sleeper.woke_at);
}

test "clocks: shared storage timestamps come from the domain owner and clamp before the epoch" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0 });
    defer world.deinit();
    const sim = try world.simulate(.{
        .network = .{ .nodes = 2, .storage = .shared },
        .clocks = .{ .hosts = &.{ .{ .offset_ns = -500 }, .{ .offset_ns = 800 } } },
    });
    const io = (try sim.envForNode(1)).io();
    const file = try Io.Dir.cwd().createFile(io, "shared", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "data");
    try std.testing.expectEqual(@as(i96, 0), (try file.stat(io)).mtime.nanoseconds);
    try sim.control.jumpClock(0, 1000);
    try file.setLength(io, 2);
    const time = (try file.stat(io)).mtime.nanoseconds;
    try std.testing.expectEqual(@as(i128, time), try sim.control.hostClock(0, .real));
    try file.setTimestamps(io, .{ .modify_timestamp = .now, .access_timestamp = .unchanged });
    try std.testing.expectEqual(time, (try file.stat(io)).mtime.nanoseconds);
}

test "clocks: coverage distinguishes changes from no-ops and delay draws" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    try sim.control.jumpClock(0, 0);
    try sim.control.suspendClock(0, 0);
    try sim.control.setClockDrift(0, 0);
    try std.testing.expect(!(try mar.faultCoverage(world.traceBytes())).fired());
    try sim.control.jumpClock(0, -12);
    try sim.control.suspendClock(0, 7);
    try sim.control.setClockDrift(0, 100);
    const coverage = try mar.faultCoverage(world.traceBytes());
    try std.testing.expectEqual(@as(u64, 3), coverage.clock_changes);
    try std.testing.expect(coverage.fired());
    const draw = try mar.faultCoverage("event=0 world.random_u64 site=clock.timer_delay value=1\n");
    try std.testing.expectEqual(@as(u64, 1), draw.timer_delays_drawn);
    try std.testing.expect(!draw.fired());
}
