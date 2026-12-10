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

const programs = [_]child_module.Program{
    .{ .name = "sleep", .main = sleepLong },
    .{ .name = "stubborn", .main = sleepLong, .ends_on_term = false },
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
