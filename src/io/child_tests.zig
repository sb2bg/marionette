//! Child process lifecycles across node stops, checked against the backend's
//! resource tables.

const std = @import("std");

const child_module = @import("child.zig");
const world_module = @import("../world.zig");
const World = world_module.World;
const Io = std.Io;
const fiber_supported = @import("../fiber.zig").supported;

fn sleepLong(context: *child_module.Program.Context) u8 {
    context.io.sleep(.fromSeconds(1000), .awake) catch return 0;
    return 0;
}

/// Writes a file, so an armed disk crash fires inside its own I/O call.
fn diskWriter(context: *child_module.Program.Context) u8 {
    const file = Io.Dir.cwd().createFile(context.io, "data", .{}) catch return 1;
    defer file.close(context.io);
    file.writePositionalAll(context.io, "payload", 0) catch return 2;
    return 0;
}

const programs = [_]child_module.Program{
    .{ .name = "sleep", .main = sleepLong },
    .{ .name = "stubborn", .main = sleepLong, .ends_on_term = false },
    .{ .name = "writer", .main = diskWriter },
};

test "child: kill survives a node stop during its wait" {
    if (!fiber_supported) return error.SkipZigTest;

    const Killer = struct {
        fn run(sim: World.Simulation, io: Io) void {
            io.sleep(.fromMilliseconds(1), .awake) catch return;
            sim.control.process.kill(0) catch @panic("process kill failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0xC41, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    sim.installPrograms(&programs);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"stubborn"} });
    var killer = Io.async(io, Killer.run, .{ sim, io });
    // The child ignores the term signal, so the kill waits until the node
    // stop discards the child; it used to find no child and panic.
    child.kill(io);
    try std.testing.expectEqual(null, child.id);
    killer.await(io);

    const backend = try world_module.internal.ioRuntime(sim).backendForNode(0);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.async_futures.items.len);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.future_waits.items.len);
}

test "child: node stops free the futures of discarded children" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xC42, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    sim.installPrograms(&programs);
    const io = sim.env.io();
    const backend = try world_module.internal.ioRuntime(sim).backendForNode(0);

    for (0..3) |_| {
        var child = try std.process.spawn(io, .{ .argv = &.{"sleep"} });
        try sim.control.process.kill(0);
        try std.testing.expectEqual(std.process.Child.Term{ .unknown = 0 }, try child.wait(io));
        try sim.control.process.restart(0);
        try sim.control.checkResources();
        try std.testing.expectEqual(@as(usize, 0), backend.resources.async_futures.items.len);
    }
}

test "child: a disk crash inside the child's own I/O keeps the child until its task ends" {
    if (!fiber_supported) return error.SkipZigTest;

    var world = try World.init(std.testing.allocator, .{ .seed = 0xC43, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    sim.installPrograms(&programs);
    const io = sim.env.io();
    const backend = try world_module.internal.ioRuntime(sim).backendForNode(0);

    // The crash fires in the child's first disk operation. The scheduler
    // lets that task run on until its program returns, and the program then
    // writes to its child record and future, which the stop used to free.
    try sim.control.disk.crashAfterOps(0);
    var child = try std.process.spawn(io, .{ .argv = &.{"writer"} });
    try std.testing.expectEqual(std.process.Child.Term{ .unknown = 0 }, try child.wait(io));
    try mar_expectTrace(&world, "disk.crash ");
    try std.testing.expectEqual(@as(usize, 1), backend.resources.discarded_children.items.len);
    try std.testing.expect(backend.resources.discarded_children.items[0].exited);

    try sim.control.disk.restart();
    try sim.control.process.restart(0);
    // The next stop reaps the child, whose task has ended, and its future.
    try sim.control.process.kill(0);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.discarded_children.items.len);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.async_futures.items.len);
}

test "child: a harness read of a child's pipe survives the node's kill" {
    try expectHarnessReadSurvives(false);
}

test "child: a harness read of a child's pipe survives a kill and restart" {
    // The restart runs before the harness resumes, so the node's
    // incarnation differs from the one the wait began in.
    try expectHarnessReadSurvives(true);
}

fn expectHarnessReadSurvives(restart: bool) !void {
    if (!fiber_supported) return error.SkipZigTest;

    const Killer = struct {
        fn run(sim: World.Simulation, io: Io, then_restart: bool) void {
            io.sleep(.fromMilliseconds(1), .awake) catch return;
            sim.control.process.kill(0) catch @panic("process kill failed");
            if (then_restart) sim.control.process.restart(0) catch @panic("process restart failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0xC44, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    sim.installPrograms(&programs);
    const io = sim.env.io();
    const backend = try world_module.internal.ioRuntime(sim).backendForNode(0);

    var child = try std.process.spawn(io, .{ .argv = &.{"sleep"}, .stdout = .pipe });
    var killer = Io.async(io, Killer.run, .{ sim, io, restart });
    // The harness survives the kill. It used to stay parked on a freed end.
    var buffer: [8]u8 = undefined;
    try std.testing.expectError(error.NotOpenForReading, child.stdout.?.readStreaming(io, &.{&buffer}));
    killer.await(io);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.pipe_waits.items.len);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.detached_pipe_ends.items.len);
    try std.testing.expectEqual(std.process.Child.Term{ .unknown = 0 }, try child.wait(io));
}

fn mar_expectTrace(world: *World, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), needle) != null);
}
