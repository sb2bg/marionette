//! Program, helper and descriptor lifetimes across exit and cancellation.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const t = std.testing;
const Context = mar.process.Program.Context;
const cwd = Io.Dir.cwd();
fn setup(w: *mar.World) !Io {
    const sim = try w.simulate(.{});
    sim.installPrograms(&.{
        .{ .name = "writer", .main = writer },
        .{ .name = "holder", .main = holder },
        .{ .name = "connect", .main = connect },
    });
    return sim.env.io();
}

fn writer(ctx: *Context) u8 {
    ctx.stdout.writeStreamingAll(ctx.io, "abc") catch return 1;
    return 0;
}

fn holder(ctx: *Context) u8 {
    defer ctx.inherited_files[0].close(ctx.io);
    ctx.io.sleep(.fromSeconds(5), .awake) catch return 0;
    return 0;
}

fn connect(ctx: *Context) u8 {
    const addr = Io.net.UnixAddress.init("s") catch unreachable;
    const client = addr.connect(ctx.io) catch return 1;
    defer client.close(ctx.io);
    _ = netWrite(ctx.io, client, "a") catch return 2;
    return 0;
}
fn netWrite(io: Io, s: Io.net.Stream, bytes: []const u8) !usize {
    return try (try io.operate(.{ .net_write = .{ .socket_handle = s.socket.handle, .data = &.{bytes} } })).net_write;
}

test "01 signal followed by deferred close preserves parent descriptor" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    const file = try cwd.createFile(io, "x", .{});
    defer file.close(io);
    var child = try std.process.spawn(io, .{ .argv = &.{"holder"}, .inherit_files = &.{file} });
    try io.sleep(.fromMilliseconds(1), .awake);
    child.kill(io);
    try file.writeStreamingAll(io, "parent");
}

test "02 accept after child client exits still delivers data" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    const addr = try Io.net.UnixAddress.init("s");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var child = try std.process.spawn(io, .{ .argv = &.{"connect"} });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    var buf: [1]u8 = undefined;
    var parts = [_][]u8{&buf};
    const r = try (try io.operate(.{ .net_read = .{ .socket_handle = accepted.socket.handle, .data = &parts } })).net_read;
    try t.expectEqual(@as(usize, 1), r.data_len);
    try t.expectEqualStrings("a", &buf);
}

test "03 socket passed as file stdout supports writeStreamingAll" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    const addr = try Io.net.UnixAddress.init("s");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try addr.connect(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    const output: Io.File = .{ .handle = client.socket.handle, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{ .argv = &.{"writer"}, .stdout = .{ .file = output } });
    client.close(io);
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    const input: Io.File = .{ .handle = accepted.socket.handle, .flags = .{ .nonblocking = false } };
    var data: [3]u8 = undefined;
    try t.expectEqual(@as(usize, 3), try input.readStreaming(io, &.{&data}));
    try t.expectEqualStrings("abc", &data);
    try t.expectError(error.EndOfStream, input.readStreaming(io, &.{&data}));
}

fn spawnAt(io: Io) !std.process.Child {
    return std.process.spawn(io, .{ .argv = &.{"writer"}, .cwd = .{ .path = "work" } });
}

test "14 two concurrent spawns with cwd must get distinct PIDs" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    try cwd.createDirPath(io, "work");
    var a = try io.concurrent(spawnAt, .{io});
    var b = try io.concurrent(spawnAt, .{io});
    var first = try a.await(io);
    var second = try b.await(io);
    defer first.kill(io);
    defer second.kill(io);
    try t.expect(first.id.? != second.id.?);
}

const Helper = struct {
    var entered: usize = 0;
    var exited: usize = 0;
    var group: Io.Group = .init;
    fn worker(io: Io) void {
        entered += 1;
        defer exited += 1;
        io.sleep(.fromSeconds(10), .awake) catch return;
    }
    fn main(ctx: *Context) u8 {
        _ = ctx.io.concurrent(worker, .{ctx.io}) catch return 1;
        group.concurrent(ctx.io, worker, .{ctx.io}) catch return 1;
        ctx.io.sleep(.fromMilliseconds(1), .awake) catch return 2;
        return 0;
    }
};

test "25 program helper cleanup should precede the reap that frees its context" {
    for (0..16) |seed| {
        Helper.entered = 0;
        Helper.exited = 0;
        var w = try mar.World.init(t.allocator, .{ .seed = seed });
        defer w.deinit();
        const sim = try w.simulate(.{});
        sim.installPrograms(&.{.{ .name = "helper", .main = Helper.main }});
        const io = sim.env.io();
        var child = try std.process.spawn(io, .{ .argv = &.{"helper"} });
        try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
        try t.expectEqual(@as(usize, 2), Helper.entered);
        try t.expectEqual(@as(usize, 2), Helper.exited);
        try Helper.group.await(io);
        try t.expect(w.now() < std.time.ns_per_s);
    }
}

test "batch and direct writes agree about empty input on a full child pipe" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    var child = try std.process.spawn(io, .{ .argv = &.{"writer"}, .stdin = .pipe });
    defer child.kill(io);
    const input = child.stdin.?;
    const full: [64 * 1024]u8 = @splat(0);
    try input.writeStreamingAll(io, &full);
    const write: Io.Operation = .{ .file_write_streaming = .{ .file = input, .data = &.{"x"}, .splat = 0 } };
    try t.expectEqual(@as(usize, 0), try (try io.operate(write)).file_write_streaming);
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    _ = batch.add(write);
    try batch.awaitConcurrent(io, .{ .duration = .{ .raw = .zero, .clock = .awake } });
    try t.expectEqual(@as(usize, 0), try batch.next().?.result.file_write_streaming);
}

test "a header-only write to a child pipe needs no data vector" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const io = try setup(&w);
    var child = try std.process.spawn(io, .{ .argv = &.{"writer"}, .stdin = .pipe });
    defer child.kill(io);
    const result = try io.operate(.{ .file_write_streaming = .{ .file = child.stdin.?, .header = "abc", .data = &.{} } });
    try t.expectEqual(@as(usize, 3), try result.file_write_streaming);
}

test "a failed cancellation trace cannot prevent child termination or lose the parent handle" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{});
    sim.installPrograms(&.{.{ .name = "holder", .main = holder }});
    const io = sim.env.io();
    const file = try cwd.createFile(io, "x", .{});
    defer file.close(io);
    var child = try std.process.spawn(io, .{ .argv = &.{"holder"}, .inherit_files = &.{file} });
    try io.sleep(.fromMilliseconds(1), .awake);
    {
        const length = w.trace_log.items.len;
        try w.trace_log.appendNTimes(w.allocator, 0, w.trace_log.capacity - length);
        defer w.trace_log.shrinkRetainingCapacity(length);
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
        w.allocator = failing.allocator();
        defer w.allocator = t.allocator;
        try sim.signal(0, .{ .process = child.id.? }, .kill);
        try t.expectEqual(error.OutOfMemory, w.recordingFailure().?);
    }
    try t.expectEqual(null, sim.control.tasks.failure());
    try t.expect((try child.wait(io)) == .signal);
    try t.expect(w.now() < std.time.ns_per_s);
    try file.writeStreamingAll(io, "parent");
}
