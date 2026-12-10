//! Simulated child processes through `std.process`.
const std = @import("std");
const mar = @import("marionette");

const Context = mar.process.Program.Context;

fn cat(context: *Context) u8 {
    var buffer: [256]u8 = undefined;
    while (true) {
        const size = context.stdin.readStreaming(context.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return 1,
        };
        context.stdout.writeStreamingAll(context.io, buffer[0..size]) catch return 1;
    }
}

fn exitWith(context: *Context) u8 {
    return std.fmt.parseInt(u8, context.argv[1], 10) catch 255;
}

fn sleep(context: *Context) u8 {
    context.io.sleep(.fromSeconds(1000), .awake) catch return 0;
    return 0;
}

fn yes(context: *Context) u8 {
    while (true) context.stdout.writeStreamingAll(context.io, "y\n") catch |err| switch (err) {
        error.BrokenPipe => return 1,
        else => return 2,
    };
}

/// Prints its working directory and the value of `NAME`.
fn show(context: *Context) u8 {
    const name = if (context.environ) |map| map.get("NAME") orelse "-" else "-";
    context.stdout.writeStreamingAll(context.io, context.cwd orelse "-") catch return 1;
    context.stdout.writeStreamingAll(context.io, " ") catch return 1;
    context.stdout.writeStreamingAll(context.io, name) catch return 1;
    return 0;
}

/// Sleeps two seconds without writing anything.
fn slow(context: *Context) u8 {
    context.io.sleep(.fromSeconds(2), .awake) catch return 0;
    return 0;
}

/// Creates `marker` in its working directory.
fn touch(context: *Context) u8 {
    const file = std.Io.Dir.cwd().createFile(context.io, "marker", .{}) catch return 1;
    file.close(context.io);
    return 0;
}

fn hello(context: *Context) u8 {
    context.stdout.writeStreamingAll(context.io, "out ") catch return 1;
    context.stderr.writeStreamingAll(context.io, "err") catch return 1;
    return 0;
}

/// Starts `sleep` in its own process group and waits for it.
fn parent(context: *Context) u8 {
    var child = std.process.spawn(context.io, .{ .argv = &.{"sleep"} }) catch return 1;
    const term = child.wait(context.io) catch |err| switch (err) {
        error.Canceled => {
            child.kill(context.io);
            return 2;
        },
        else => return 3,
    };
    return switch (term) {
        .signal => 4,
        else => 5,
    };
}

/// Takes an exclusive lock on `lock` and exits without closing it.
fn locker(context: *Context) u8 {
    _ = std.Io.Dir.cwd().createFile(context.io, "lock", .{ .lock = .exclusive }) catch return 1;
    return 0;
}

/// Prints the real paths of "/" and ".".
fn where(context: *Context) u8 {
    var buffer: [64]u8 = undefined;
    const root = std.Io.Dir.cwd().realPathFile(context.io, "/", &buffer) catch return 1;
    context.stdout.writeStreamingAll(context.io, buffer[0..root]) catch return 1;
    context.stdout.writeStreamingAll(context.io, " ") catch return 1;
    const here = std.Io.Dir.cwd().realPathFile(context.io, ".", &buffer) catch return 2;
    context.stdout.writeStreamingAll(context.io, buffer[0..here]) catch return 1;
    return 0;
}

/// Appends its handle number to the file it inherited first.
fn append(context: *Context) u8 {
    const file = context.inherited_files[0];
    var buffer: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{file.handle}) catch return 1;
    file.writeStreamingAll(context.io, text) catch return 2;
    return 0;
}

/// Creates `made` in the directory it inherited first.
fn make(context: *Context) u8 {
    const file = context.inherited_dirs[0].createFile(context.io, "made", .{}) catch return 1;
    file.close(context.io);
    return 0;
}

/// Takes an exclusive lock on `lock`, then sleeps holding it.
fn holder(context: *Context) u8 {
    const file = std.Io.Dir.cwd().createFile(context.io, "lock", .{ .lock = .exclusive }) catch return 1;
    _ = file;
    context.io.sleep(.fromSeconds(1000), .awake) catch return 0;
    return 0;
}

var ticks: u32 = 0;

fn tickForever(io: std.Io) void {
    while (true) {
        io.sleep(.fromSeconds(1), .awake) catch return;
        ticks += 1;
    }
}

/// Starts a task that ticks once a second, then sleeps without awaiting it.
fn threads(context: *Context) u8 {
    _ = context.io.concurrent(tickForever, .{context.io}) catch return 1;
    context.io.sleep(.fromSeconds(1000), .awake) catch return 0;
    return 0;
}

/// Starts a task that ticks once a second, then exits without awaiting it.
fn quitter(context: *Context) u8 {
    _ = context.io.concurrent(tickForever, .{context.io}) catch return 1;
    return 0;
}

fn tickMain(context: *Context) u8 {
    tickForever(context.io);
    return 0;
}

/// Starts `tick` and exits without waiting for it.
fn orphaner(context: *Context) u8 {
    _ = std.process.spawn(context.io, .{ .argv = &.{"tick"} }) catch return 1;
    return 0;
}

fn createMarker(io: std.Io, result: *u8) void {
    const file = std.Io.Dir.cwd().createFile(io, "marker", .{}) catch {
        result.* = 1;
        return;
    };
    // Left open: the program's exit closes it.
    _ = file;
    result.* = 0;
}

/// Creates `marker` from a task it starts, in its own working directory.
fn helper(context: *Context) u8 {
    var result: u8 = 2;
    var future = context.io.concurrent(createMarker, .{ context.io, &result }) catch return 1;
    future.await(context.io);
    return result;
}

const programs = [_]mar.process.Program{
    .{ .name = "cat", .main = cat },
    .{ .name = "exit", .main = exitWith },
    .{ .name = "sleep", .main = sleep },
    .{ .name = "stubborn", .main = sleep, .ends_on_term = false },
    .{ .name = "yes", .main = yes },
    .{ .name = "hello", .main = hello },
    .{ .name = "show", .main = show },
    .{ .name = "slow", .main = slow },
    .{ .name = "touch", .main = touch },
    .{ .name = "parent", .main = parent },
    .{ .name = "locker", .main = locker },
    .{ .name = "where", .main = where },
    .{ .name = "append", .main = append },
    .{ .name = "make", .main = make },
    .{ .name = "holder", .main = holder },
    .{ .name = "threads", .main = threads },
    .{ .name = "quitter", .main = quitter },
    .{ .name = "tick", .main = tickMain },
    .{ .name = "orphaner", .main = orphaner },
    .{ .name = "helper", .main = helper },
    .{ .name = "two words", .main = exitWith },
};

fn readAll(io: std.Io, file: std.Io.File, buffer: []u8) ![]u8 {
    var len: usize = 0;
    while (true) {
        len += file.readStreaming(io, &.{buffer[len..]}) catch |err| switch (err) {
            error.EndOfStream => return buffer[0..len],
            else => |e| return e,
        };
    }
}

fn simulate(world: *mar.World) !mar.World.Simulation {
    const sim = try world.simulate(.{});
    sim.installPrograms(&programs);
    return sim;
}

test "a child reads its piped input, writes its output and exits with a code" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"/bin/cat"}, .stdin = .pipe, .stdout = .pipe });
    try child.stdin.?.writeStreamingAll(io, "hello");
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try readAll(io, child.stdout.?, &buffer));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    try std.testing.expectEqual(null, child.stdout);

    var exit = try std.process.spawn(io, .{ .argv = &.{ "exit", "3" } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, try exit.wait(io));

    try std.testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"missing"} }));
    try sim.control.checkResources();
}

test "a child receives its working directory and environment" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 7 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("NAME", "value");
    try std.Io.Dir.cwd().createDir(io, "work", .default_dir);
    var child = try std.process.spawn(io, .{
        .argv = &.{"show"},
        .cwd = .{ .path = "/work" },
        .environ_map = &environ,
        .stdout = .pipe,
    });
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/work value", try readAll(io, child.stdout.?, &buffer));
    _ = try child.wait(io);

    var bare = try std.process.spawn(io, .{ .argv = &.{"show"}, .stdout = .pipe });
    try std.testing.expectEqualStrings("- -", try readAll(io, bare.stdout.?, &buffer));
    _ = try bare.wait(io);
    try sim.control.checkResources();
}

test "a child resolves relative paths against its working directory" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 17 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "work");

    var child = try std.process.spawn(io, .{ .argv = &.{"touch"}, .cwd = .{ .path = "work" } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    _ = try cwd.statFile(io, "work/marker", .{});
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, "marker", .{}));

    var inherited = try std.process.spawn(io, .{ .argv = &.{"touch"} });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try inherited.wait(io));
    _ = try cwd.statFile(io, "marker", .{});
    try sim.control.checkResources();
}

test "run collects both pipes and its timeout bounds a silent child" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 19 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    const result = try std.process.run(std.testing.allocator, io, .{ .argv = &.{"hello"} });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("out ", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);

    // The batch used to treat pipe reads as ready and block in the first
    // one, so the timeout went unchecked until the child exited.
    const start = sim.control.now();
    try std.testing.expectError(error.Timeout, std.process.run(std.testing.allocator, io, .{
        .argv = &.{"slow"},
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } },
    }));
    try std.testing.expect(sim.control.now() - start < std.time.ns_per_s);
    try sim.control.checkResources();
}

test "spawn rejects options that a simulated child cannot honor" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 8 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{ "exit", "0" }, .stdout = .pipe });
    const stdin = child.stdout.?;
    try std.testing.expectError(error.OperationUnsupported, std.process.spawn(io, .{ .argv = &.{"cat"}, .exe = .{ .file = stdin } }));
    try std.testing.expectError(error.OperationUnsupported, std.process.spawn(io, .{ .argv = &.{"cat"}, .start_suspended = true }));
    _ = try child.wait(io);
    try sim.control.checkResources();
}

test "an explicit executable path selects the program instead of argv[0]" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 10 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    const cwd = std.Io.Dir.cwd();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "cat", "4" },
        .exe = .{ .explicit = .{ .dir = cwd, .path = "/bin/exit" } },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 4 }, try child.wait(io));
    try std.testing.expectError(error.FileNotFound, std.process.spawn(io, .{
        .argv = &.{"cat"},
        .exe = .{ .explicit = .{ .dir = cwd, .path = "/nonexistent/prog" } },
    }));
    try sim.control.checkResources();
}

test "a write fails with BrokenPipe once the read end closes" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 2 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"yes"}, .stdout = .pipe });
    var buffer: [4]u8 = undefined;
    _ = try child.stdout.?.readStreaming(io, &.{&buffer});
    child.stdout.?.close(io);
    child.stdout = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(io));
    try sim.control.checkResources();
}

test "ignored output is discarded and inherited output is kept for the node" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 3 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var ignored = try std.process.spawn(io, .{ .argv = &.{"hello"}, .stdout = .ignore, .stderr = .ignore });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try ignored.wait(io));
    try std.testing.expectEqualStrings("", try sim.inheritedOutput(0));

    var inherited = try std.process.spawn(io, .{ .argv = &.{"hello"} });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try inherited.wait(io));
    try std.testing.expectEqualStrings("out err", try sim.inheritedOutput(0));

    var no_input = try std.process.spawn(io, .{ .argv = &.{"cat"}, .stdin = .ignore });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try no_input.wait(io));

    var closed = try std.process.spawn(io, .{ .argv = &.{"hello"}, .stdin = .close, .stdout = .close, .stderr = .close });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try closed.wait(io));
    try std.testing.expectEqualStrings("out err", try sim.inheritedOutput(0));
    try sim.control.checkResources();
}

test "a signal ends a child unless it ignores the signal" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 4 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var sleeping = try std.process.spawn(io, .{ .argv = &.{"sleep"} });
    try sim.signal(0, .{ .process = sleeping.id.? }, .term);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try sleeping.wait(io));

    var stubborn = try std.process.spawn(io, .{ .argv = &.{"stubborn"} });
    try sim.signal(0, .{ .process = stubborn.id.? }, .term);
    try sim.signal(0, .{ .process = stubborn.id.? }, .kill);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try stubborn.wait(io));

    var killed = try std.process.spawn(io, .{ .argv = &.{"sleep"} });
    killed.kill(io);
    try std.testing.expectEqual(null, killed.id);

    try std.testing.expectError(error.ProcessNotFound, sim.signal(0, .{ .process = 9999 }, .term));
    try sim.control.checkResources();
}

test "a group signal reaches the children that a child starts" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 5 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var bystander = try std.process.spawn(io, .{ .argv = &.{"sleep"} });
    var leader = try std.process.spawn(io, .{ .argv = &.{"parent"}, .pgid = 0 });
    const group = leader.id.?;
    var member = try std.process.spawn(io, .{ .argv = &.{"sleep"}, .pgid = group });
    try io.sleep(.fromMilliseconds(10), .awake);
    try sim.signal(0, .{ .group = group }, .kill);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try leader.wait(io));
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try member.wait(io));
    var expected: [64]u8 = undefined;
    try mar.expectTraceContains(
        world.traceBytes(),
        try std.fmt.bufPrint(&expected, "pgid={d} program=sleep", .{group}),
    );

    try sim.signal(0, .{ .process = bystander.id.? }, .term);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try bystander.wait(io));
    try sim.control.checkResources();
}

test "a child that is never waited for is a leaked resource" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 6 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{ "exit", "0" }, .stdout = .pipe });
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    var expected: [64]u8 = undefined;
    try mar.expectTraceContains(
        world.traceBytes(),
        try std.fmt.bufPrint(&expected, "resource.leak node=0 kind=child handle={d} path=exit", .{child.id.?}),
    );
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "kind=pipe") == null);

    const stdout = child.stdout.?;
    child.stdout = null;
    _ = try child.wait(io);
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    try mar.expectTraceContains(
        world.traceBytes(),
        try std.fmt.bufPrint(&expected, "resource.leak node=0 kind=pipe handle={d} path=exit", .{stdout.handle}),
    );
    stdout.close(io);
    try sim.control.checkResources();
}

test "a node kill ends the node's children" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 9 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"cat"}, .stdin = .pipe, .stdout = .pipe });
    try sim.control.process.kill(0);
    try std.testing.expectEqual(std.process.Child.Term{ .unknown = 0 }, try child.wait(io));
    try std.testing.expectEqual(null, child.id);
    try std.testing.expectEqual(null, child.stdout);
    try std.testing.expectError(error.OperationUnsupported, std.process.spawn(io, .{ .argv = &.{"cat"} }));

    try sim.control.process.restart(0);
    var restarted = try std.process.spawn(io, .{ .argv = &.{ "exit", "0" } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try restarted.wait(io));
    try sim.control.checkResources();
}

test "a child may join only a process group that exists" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 11 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    try std.testing.expectError(error.PermissionDenied, std.process.spawn(io, .{ .argv = &.{"sleep"}, .pgid = 4242 }));
    var leader = try std.process.spawn(io, .{ .argv = &.{"sleep"}, .pgid = 0 });
    const group = leader.id.?;
    var member = try std.process.spawn(io, .{ .argv = &.{"sleep"}, .pgid = group });
    try sim.signal(0, .{ .group = group }, .term);
    _ = try leader.wait(io);
    _ = try member.wait(io);
    // Once every member is reaped, the group no longer exists.
    try std.testing.expectError(error.PermissionDenied, std.process.spawn(io, .{ .argv = &.{"sleep"}, .pgid = group }));
    try sim.control.checkResources();
}

test "process events escape program names and record how a child ended" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 12 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{ "two words", "7" } });
    const pid = child.id.?;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, try child.wait(io));
    var expected: [96]u8 = undefined;
    try mar.expectTraceContains(world.traceBytes(), try std.fmt.bufPrint(&expected, "io.process.spawn pid={d} pgid=1 program=two%20words", .{pid}));
    try mar.expectTraceContains(world.traceBytes(), try std.fmt.bufPrint(&expected, "io.process.exit pid={d} term=exited code=7", .{pid}));
    try std.testing.expectEqual(null, world.recordingFailure());
    try sim.control.checkResources();
}

test "a child's files and locks close when it exits" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 23 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"locker"} });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    // The parent used to get WouldBlock: the exited child still held it.
    const file = try std.Io.Dir.cwd().createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
    file.close(io);
    try sim.control.checkResources();
}

test "spawn rejects a working directory that is missing or no directory" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 29 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    try std.testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"touch"}, .cwd = .{ .path = "missing" } }));
    const file = try std.Io.Dir.cwd().createFile(io, "plain", .{});
    file.close(io);
    try std.testing.expectError(error.NotDir, std.process.spawn(io, .{ .argv = &.{"touch"}, .cwd = .{ .path = "plain" } }));
    // Neither ran: no marker anywhere.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, "marker", .{}));
    try sim.control.checkResources();
}

test "a child's absolute real paths start at the root" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 31 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    try std.Io.Dir.cwd().createDir(io, "work", .default_dir);
    var child = try std.process.spawn(io, .{ .argv = &.{"where"}, .cwd = .{ .path = "/work" }, .stdout = .pipe });
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/ /work", try readAll(io, child.stdout.?, &buffer));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}

const SuspendedSpawn = struct {
    fn init(sim: mar.Sim) @This() {
        sim.installPrograms(&programs);
        return .{};
    }

    fn scenario(case: *mar.SimCase(@This())) !void {
        // Code that falls back when it cannot start a child suspended.
        _ = std.process.spawn(case.env().io(), .{ .argv = &.{"sleep"}, .start_suspended = true }) catch {};
    }
};

test "strict capabilities flag an unsupported spawn option even when it is handled" {
    var strict = try mar.runSimCase(.{
        .allocator = std.testing.allocator,
        .simulate = mar.World.SimulateOptions{ .strict_capabilities = true },
        .init = SuspendedSpawn.init,
        .scenario = SuspendedSpawn.scenario,
    });
    defer strict.deinit();
    try std.testing.expectEqual(mar.RunFailureKind.unsupported_operation, strict.failed.kind);
    try std.testing.expectEqualStrings("process_spawn_start_suspended", strict.failed.error_name.?);
}

test "a child reads a file passed as stdin from the parent's position" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 30 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = "input", .data = "skip rest" });

    const input = try cwd.openFile(io, "input", .{});
    var skipped: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try input.readStreaming(io, &.{&skipped}));
    var child = try std.process.spawn(io, .{ .argv = &.{"cat"}, .stdin = .{ .file = input }, .stdout = .pipe });
    // The child holds its own reference: closing the parent's leaves it open.
    input.close(io);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("rest", try readAll(io, child.stdout.?, &buffer));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    try sim.control.checkResources();
}

test "a pipe passed between children carries a pipeline to end of stream" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 31 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var first = try std.process.spawn(io, .{ .argv = &.{"hello"}, .stdout = .pipe });
    var second = try std.process.spawn(io, .{ .argv = &.{"cat"}, .stdin = .{ .file = first.stdout.? }, .stdout = .pipe });
    // Waiting closes the parent's end of the first pipe; the second child
    // still holds it and reads to end of stream.
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try first.wait(io));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("out ", try readAll(io, second.stdout.?, &buffer));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try second.wait(io));
    try sim.control.checkResources();
}

test "a child writes to an inherited file under the parent's handle" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 32 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();

    const log = try cwd.createFile(io, "log", .{});
    var child = try std.process.spawn(io, .{ .argv = &.{"append"}, .inherit_files = &.{log} });
    log.close(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    var buffer: [32]u8 = undefined;
    var expected: [16]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expected, "{d}", .{log.handle}),
        try cwd.readFile(io, "log", &buffer),
    );
    try sim.control.checkResources();
}

test "a child creates a file in an inherited directory" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 33 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "work");

    const work = try cwd.openDir(io, "work", .{});
    var child = try std.process.spawn(io, .{ .argv = &.{"make"}, .inherit_dirs = &.{work} });
    work.close(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    const made = try cwd.openFile(io, "work/made", .{});
    made.close(io);
    try sim.control.checkResources();
}

test "spawn fails on a passed handle that is not open" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 34 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();

    const closed = try cwd.createFile(io, "closed", .{});
    closed.close(io);
    const open = try cwd.createFile(io, "open", .{});
    try std.testing.expectError(error.Unexpected, std.process.spawn(io, .{ .argv = &.{"cat"}, .stdin = .{ .file = closed } }));
    try std.testing.expectError(error.Unexpected, std.process.spawn(io, .{ .argv = &.{"cat"}, .inherit_files = &.{ open, closed } }));
    // The failed spawns left no hold behind: one close ends the file.
    open.close(io);
    try sim.control.checkResources();
}

test "a signal releases what a child holds before its task ends" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 35 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    var child = try std.process.spawn(io, .{ .argv = &.{"holder"} });
    try io.sleep(.fromMilliseconds(10), .awake);
    const cwd = std.Io.Dir.cwd();
    try std.testing.expectError(error.WouldBlock, cwd.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true }));
    try sim.signal(0, .{ .process = child.id.? }, .term);
    // The killed process's descriptors close with the signal.
    const file = try cwd.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
    file.close(io);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try child.wait(io));
    try sim.control.checkResources();
}

test "a program's tasks use its working directory and their files close with it" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 36 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "work");

    var child = try std.process.spawn(io, .{ .argv = &.{"helper"}, .cwd = .{ .path = "work" } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    const marker = try cwd.openFile(io, "work/marker", .{});
    marker.close(io);
    try sim.control.checkResources();
}

test "a signal or exit ends the tasks a program started" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 37 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    ticks = 0;
    var signaled = try std.process.spawn(io, .{ .argv = &.{"threads"} });
    try io.sleep(.fromMilliseconds(2500), .awake);
    try std.testing.expectEqual(@as(u32, 2), ticks);
    try sim.signal(0, .{ .process = signaled.id.? }, .term);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try signaled.wait(io));
    try io.sleep(.fromSeconds(5), .awake);
    try std.testing.expectEqual(@as(u32, 2), ticks);

    ticks = 0;
    var exited = try std.process.spawn(io, .{ .argv = &.{"quitter"} });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try exited.wait(io));
    try io.sleep(.fromSeconds(5), .awake);
    try std.testing.expectEqual(@as(u32, 0), ticks);
}

test "a child outlives the program that spawned it" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 38 });
    defer world.deinit();
    const sim = try simulate(&world);
    const io = sim.env.io();

    ticks = 0;
    var parent_process = try std.process.spawn(io, .{ .argv = &.{"orphaner"} });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try parent_process.wait(io));
    try io.sleep(.fromMilliseconds(3500), .awake);
    try std.testing.expectEqual(@as(u32, 3), ticks);
    // The orphan is never waited for; the node's kill ends it.
    try sim.control.process.kill(0);
}
