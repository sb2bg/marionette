//! 0.11 independent host storage: each host owns a storage namespace and
//! crash domain unless sharing is requested.
const std = @import("std");
const mar = @import("marionette");

fn noopRestart(_: *anyopaque, _: mar.Env) anyerror!void {}

fn simulate(world: *mar.World, network: mar.SimNetworkOptions) !mar.World.Simulation {
    const sim = try world.simulate(.{ .network = network, .disk = .{ .sector_size = 4 } });
    for (0..network.nodes) |node| try sim.registerProcess(@intCast(node), .{ .ptr = world, .restart = noopRestart });
    return sim;
}

fn writeFile(io: std.Io, path: []const u8, bytes: []const u8, durable: bool) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writePositionalAll(io, bytes, 0);
    if (durable) {
        try file.sync(io);
        var root = try std.Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true });
        defer root.close(io);
        try root.sync(io);
    }
}

fn readFile(io: std.Io, path: []const u8, buffer: []u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const len = try file.readPositionalAll(io, buffer, 0);
    return buffer[0..len];
}

test "011: hosts use the same local paths independently" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try simulate(&world, .{ .nodes = 3 });
    inline for (.{ "AAAA", "BBBB", "CCCC" }, 0..) |bytes, node| {
        try writeFile((try sim.envForNode(node)).io(), "state", bytes, true);
    }
    inline for (.{ "AAAA", "BBBB", "CCCC" }, 0..) |bytes, node| {
        var buffer: [8]u8 = undefined;
        try std.testing.expectEqualStrings(bytes, try readFile((try sim.envForNode(node)).io(), "state", &buffer));
    }
    // Each domain announces itself with its hosts.
    try mar.expectTraceContains(world.traceBytes(), "disk.model domain=0 contract=portable_v2");
    try mar.expectTraceContains(world.traceBytes(), "disk.model domain=2 contract=portable_v2 version=7 sector_size=4 torn_write=sector_prefix reorder=crash_global_reverse lifecycle=identity_pending hosts=4");
}

test "011: crashing host A leaves B and C alive with their storage intact" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try simulate(&world, .{ .nodes = 3 });
    for (0..3) |node| {
        const io = (try sim.envForNode(@intCast(node))).io();
        try writeFile(io, "durable", "SYNC", true);
        try writeFile(io, "pending", "PEND", false);
    }

    const host_a = try sim.control.diskFor(0);
    try host_a.crashWith(.lost_write);
    try host_a.restart();

    // Only host 0 stopped.
    try mar.expectTraceContains(world.traceBytes(), "process.kill node=0 reason=disk_crash");
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "process.kill node=1 reason=disk_crash") == null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "process.kill node=2 reason=disk_crash") == null);
    try mar.expectTraceContains(world.traceBytes(), "disk.crash domain=0 ");

    // B and C keep durable and pending state; A keeps only what was synced.
    for (1..3) |node| {
        const io = (try sim.envForNode(@intCast(node))).io();
        var buffer: [8]u8 = undefined;
        try std.testing.expectEqualStrings("SYNC", try readFile(io, "durable", &buffer));
        try std.testing.expectEqualStrings("PEND", try readFile(io, "pending", &buffer));
    }
    try sim.control.process.restart(0);
    const io_a = (try sim.envForNode(0)).io();
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("SYNC", try readFile(io_a, "durable", &buffer));
    try std.testing.expectError(error.FileNotFound, readFile(io_a, "pending", &buffer));
}

test "011: explicitly shared hosts fail together as declared" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    // Hosts 1 and 2 share one domain; host 0 keeps its own.
    const sim = try simulate(&world, .{ .nodes = 3, .shared_storage_hosts = 0b110 });
    try writeFile((try sim.envForNode(1)).io(), "shared", "ONE1", false);
    var buffer: [8]u8 = undefined;
    // A shared domain is one namespace.
    try std.testing.expectEqualStrings("ONE1", try readFile((try sim.envForNode(2)).io(), "shared", &buffer));
    try std.testing.expectError(error.FileNotFound, readFile((try sim.envForNode(0)).io(), "shared", &buffer));

    const shared = try sim.control.diskFor(2);
    try shared.crashWith(.lost_write);
    try shared.restart();
    try mar.expectTraceContains(world.traceBytes(), "disk.crash domain=1 ");
    try mar.expectTraceContains(world.traceBytes(), "process.kill node=1 reason=disk_crash");
    try mar.expectTraceContains(world.traceBytes(), "process.kill node=2 reason=disk_crash");
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "process.kill node=0 reason=disk_crash") == null);
    try mar.expectTraceContains(world.traceBytes(), "disk.model domain=1 contract=portable_v2 version=7 sector_size=4 torn_write=sector_prefix reorder=crash_global_reverse lifecycle=identity_pending hosts=6");
}

test "011: storage layouts are validated and capsules record them" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    try std.testing.expectError(error.InvalidStorageLayout, world.simulate(.{ .network = .{
        .nodes = 3,
        .storage = .shared,
        .shared_storage_hosts = 0b11,
    } }));
    try std.testing.expectError(error.InvalidStorageLayout, world.simulate(.{ .network = .{
        .nodes = 2,
        .shared_storage_hosts = 0b100,
    } }));

    // Options from before 0.11 carry no layout and mean one shared domain.
    const parsed = try std.json.parseFromSlice(mar.SimNetworkOptions, std.testing.allocator, "{\"nodes\":3,\"semantics\":\"tcp_v1\"}", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(mar.net.StorageLayout.shared, parsed.value.storage);
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, mar.SimNetworkOptions{ .nodes = 3 }, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"storage\":\"per_host\"") != null);
}

/// A crash-point sweep aimed at one host's domain.
const HostSweep = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }

    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = (try case.sim.envForNode(2)).io();
        try case.armCrashPoint();
        const written = writeFile(io, "data", "DATA", true);
        const fired = try case.finishCrashPoint();
        written catch |err| {
            if (!fired) return err;
            try (try case.control().diskFor(2)).restart();
            try case.control().process.restart(2);
        };
    }
};

test "011: a crash-point sweep names and crashes only its host's domain" {
    var result = try mar.sweepCrashPoints(.{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 3 }, .disk = .{ .sector_size = 4 } },
        .init = HostSweep.init,
        .scenario = HostSweep.scenario,
    }, .{ .profile = .lost_write, .host = 2 });
    defer result.deinit();
    try std.testing.expect(result.failure == null);
    try std.testing.expect(result.injected > 0);

    var report = try mar.runSimCase(.{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 3 }, .disk = .{ .sector_size = 4 } },
        .init = HostSweep.init,
        .scenario = HostSweep.scenario,
        .attributes = &.{
            mar.runAttribute(mar.crash_point_attribute, @as(u64, 2)),
            mar.runAttribute(mar.crash_profile_attribute, "lost_write"),
            mar.runAttribute(mar.crash.host_attribute, @as(u64, 2)),
        },
    });
    defer report.deinit();
    const trace = report.passed.trace;
    try mar.expectTraceContains(trace, "disk.crash domain=2 ");
    try mar.expectTraceContains(trace, "process.kill node=2 reason=disk_crash");
    try std.testing.expect(std.mem.indexOf(u8, trace, "process.kill node=0 reason=disk_crash") == null);
}

const Leaky = struct {
    file: ?std.Io.File = null,
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = (try case.sim.envForNode(1)).io();
        case.app.file = try std.Io.Dir.cwd().createFile(io, "left-open", .{});
    }
};

test "011: another domain's tracked crash cannot satisfy a sweep requirement" {
    const App = struct {
        fn init(_: mar.Sim) @This() {
            return .{};
        }
        fn scenario(case: *mar.SimCase(@This())) !void {
            // The sweep targets host 1. All work below is on host 0, whose
            // separately tracked request must not count as the sweep's.
            try case.armCrashPoint();
            const disk = case.env().disk;
            try disk.write(.{ .path = "durable", .offset = 0, .bytes = "OLD1" });
            try disk.sync(.{ .path = "durable" });
            try disk.syncDir(.{ .path = "." });
            try disk.write(.{ .path = "durable", .offset = 0, .bytes = "NEW1" });
            try disk.write(.{ .path = "temporary", .offset = 0, .bytes = "" });
            try case.control().disk.setCrashProfile(.lost_write);
            var trigger: mar.DiskControl.CrashTrigger = .{};
            try case.control().disk.crashAfterOpsTracked(0, &trigger);
            try std.testing.expectError(error.DiskCrashed, disk.stat(.{ .path = "durable" }));
            try std.testing.expect(trigger.fired);
            try case.control().disk.restart();
            try case.control().process.restart(0);
            try std.testing.expect(!try case.finishCrashPoint());
        }
    };
    const config = .{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 2 }, .disk = .{ .sector_size = 4 } },
        .init = App.init,
        .scenario = App.scenario,
    };
    var result = try mar.sweepCrashPoints(config, .{ .profile = .lost_write, .host = 1 });
    defer result.deinit();
    try std.testing.expect(result.failure == null);
    try std.testing.expectEqual(@as(u64, 1), result.points);
    try std.testing.expectEqual(@as(u64, 0), result.injected);
    try std.testing.expectEqual(mar.CrashEffects{}, result.effects);
    try std.testing.expectError(error.CrashEffectRequirementUnmet, mar.sweepCrashPoints(config, .{ .profile = .lost_write, .host = 1, .require = .data_and_metadata }));
}

test "011: resource checks name the leaking host's storage domain" {
    var report = try mar.runSimCase(.{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 2 } },
        .init = Leaky.init,
        .scenario = Leaky.scenario,
        .check_resources = true,
    });
    defer report.deinit();
    try std.testing.expectEqual(mar.RunFailureKind.resource_leak, report.failed.kind);
    try mar.expectTraceContains(report.failed.first_trace, "resource.leak node=1 domain=1 kind=file");
}

test "011: liveness restores every core disk before restarting its process" {
    const State = struct {
        restarts: usize = 0,

        fn restart(raw: *anyopaque, env: mar.Env) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try writeFile(env.io(), "reopened", "CORE", false);
            self.restarts += 1;
        }
    };
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 3 }, .disk = .{ .sector_size = 4 } });
    var state: State = .{};
    const outside_disk = (try sim.envForNode(0)).disk;
    try sim.registerProcess(1, .{ .ptr = &state, .restart = State.restart });
    try (try sim.control.diskFor(0)).crash();
    try (try sim.control.diskFor(1)).crash();
    // An alive core host must also lose its configured operation faults.
    try (try sim.control.diskFor(2)).setFaults(.{ .write_error_rate = .always() });

    try sim.transitionToLiveness(&.{ 1, 2 });
    try std.testing.expectEqual(@as(usize, 1), state.restarts);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("CORE", try readFile((try sim.envForNode(1)).io(), "reopened", &buffer));
    try writeFile((try sim.envForNode(2)).io(), "healthy", "LIVE", false);
    try std.testing.expectError(error.DiskCrashed, outside_disk.write(.{ .path = "outside", .offset = 0, .bytes = "DOWN" }));
    try std.testing.expectError(error.ProcessKilled, sim.envForNode(0));
    try mar.expectTraceContains(world.traceBytes(), "disk.restart domain=1 status=ok");
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.restart domain=0") == null);
}

test "011: liveness restarts a shared core domain once and leaves non-core processes killed" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try simulate(&world, .{ .nodes = 3, .shared_storage_hosts = 0b110 });
    try (try sim.control.diskFor(2)).crash();
    try sim.transitionToLiveness(&.{1});
    try writeFile((try sim.envForNode(1)).io(), "healthy", "LIVE", false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, world.traceBytes(), "disk.restart domain=1"));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "process.restart node=2") == null);
    try std.testing.expectError(error.ProcessKilled, sim.envForNode(2));
}

test "011: invalid host counts are rejected before constructing storage domains" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    try std.testing.expectError(error.InvalidNode, world.simulate(.{ .network = .{ .nodes = 0 } }));
    try std.testing.expectError(error.InvalidNode, world.simulate(.{ .network = .{ .nodes = @as(usize, std.math.maxInt(mar.NodeId)) + 2 } }));
    const sim = try simulate(&world, .{ .nodes = 2 });
    try writeFile((try sim.envForNode(1)).io(), "healthy", "LIVE", false);
}

test "011: deleting a file on one host leaves another host's open handles alone" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 31 });
    defer world.deinit();
    const sim = try simulate(&world, .{ .nodes = 2 });
    const a = (try sim.envForNode(0)).io();
    const b = (try sim.envForNode(1)).io();

    // Each host's first file takes the first slot in its own domain.
    try writeFile(a, "doomed", "AAAA", false);
    try writeFile(b, "kept", "BBBB", false);
    var kept = try std.Io.Dir.cwd().openFile(b, "kept", .{});
    defer kept.close(b);

    try std.Io.Dir.cwd().deleteFile(a, "doomed");
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try kept.readPositionalAll(b, &buffer, 0));
    try std.testing.expectEqualStrings("BBBB", &buffer);
}

test "011: a profile's disk faults reach every host's storage domain" {
    const profile: mar.SimProfile = .{
        .kind = .baseline,
        .simulate = .{ .network = .{ .nodes = 3 }, .disk = .{ .sector_size = 4 } },
        .disk_faults = .{ .write_error_rate = .always() },
    };
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 32 });
    defer world.deinit();
    const sim = try world.simulate(profile.simulateOptions());
    try profile.apply(sim.control);
    for (0..3) |node| {
        // Creating the file is already a disk write, so it fails first.
        const io = (try sim.envForNode(@intCast(node))).io();
        if (writeFile(io, "f", "abcd", false)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

/// The event index of the first trace line containing `needle`.
fn eventOf(trace: []const u8, needle: []const u8) !u64 {
    const at = std.mem.indexOf(u8, trace, needle) orelse return error.TestUnexpectedResult;
    const line_start = (std.mem.lastIndexOfScalar(u8, trace[0..at], '\n') orelse 0) + 1;
    const line = trace[line_start..at];
    const prefix = "event=";
    const start = (std.mem.indexOf(u8, line, prefix) orelse return error.TestUnexpectedResult) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, line, start, ' ') orelse return error.TestUnexpectedResult;
    return std.fmt.parseInt(u64, line[start..end], 10);
}

test "011: a crashed disk's errors name its own domain's crash" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try simulate(&world, .{ .nodes = 2 });

    try (try sim.control.diskFor(0)).crashWith(.lost_write);
    try (try sim.control.diskFor(1)).crashWith(.lost_write);
    const trace = world.traceBytes();
    const first = try eventOf(trace, "disk.crash domain=0 ");
    const second = try eventOf(trace, "disk.crash domain=1 ");
    try std.testing.expect(first < second);

    // Host 0 runs again on its still-crashed disk.
    try sim.control.process.restart(0);
    try std.testing.expectError(error.Unexpected, writeFile((try sim.envForNode(0)).io(), "after", "DATA", false));
    var expected: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&expected, "cause=DiskCrashed error=Unexpected fault_event={d} ", .{first});
    // It used to cite the other domain's later crash.
    try mar.expectTraceContains(world.traceBytes(), needle);
}
