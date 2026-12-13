//! Compare peer-visible EOF to a set of live descriptor owners. Each
//! child receives the same socket and a private pipe controlling its exit.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const t = std.testing;
const Op = enum {
    parent_close,
    first_exit,
    first_term,
    first_kill,
    second_exit,
    second_term,
    second_kill,

    fn actor(self: Op) usize {
        return switch (self) {
            .parent_close => 0,
            .first_exit, .first_term, .first_kill => 1,
            .second_exit, .second_term, .second_kill => 2,
        };
    }
};

fn holder(ctx: *mar.process.Program.Context) u8 {
    defer ctx.stdout.close(ctx.io);
    var byte: [1]u8 = undefined;
    _ = ctx.stdin.readStreaming(ctx.io, &.{&byte}) catch return 1;
    ctx.stdout.writeStreamingAll(ctx.io, &byte) catch return 2;
    return 0;
}

fn expectPeer(io: Io, peer: Io.net.Stream, eof: bool, sent: ?u8) !void {
    var byte: [1]u8 = undefined;
    var parts = [_][]u8{&byte};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = peer.socket.handle, .data = &parts } };
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    const poll: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
    if (sent) |expected| {
        _ = batch.add(read);
        try batch.awaitConcurrent(io, poll);
        try t.expectEqual(1, (try batch.next().?.result.net_read).data_len);
        try t.expectEqual(expected, byte[0]);
    }
    _ = batch.add(read);
    if (eof) {
        try batch.awaitConcurrent(io, poll);
        try t.expectEqual(0, (try batch.next().?.result.net_read).data_len);
    } else try t.expectError(error.Timeout, batch.awaitConcurrent(io, poll));
}

fn run(sim: mar.Sim, steps: []const Op, running: bool) !void {
    sim.installPrograms(&.{.{ .name = "holder", .main = holder }});
    const io = sim.env.io();
    const addr = try Io.net.UnixAddress.init("shared");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try addr.connect(io);
    var parent_open = true;
    defer if (parent_open) client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    const file: Io.File = .{ .handle = client.socket.handle, .flags = .{ .nonblocking = false } };
    var children: [2]std.process.Child = undefined;
    var spawned: usize = 0;
    defer for (children[0..spawned]) |*child| {
        if (child.id != null) child.kill(io);
    };
    for (&children) |*child| {
        child.* = try std.process.spawn(io, .{ .argv = &.{"holder"}, .stdin = .pipe, .stdout = .{ .file = file } });
        spawned += 1;
    }
    if (running) try io.sleep(.fromNanoseconds(1), .awake);

    for (steps, 1..) |op, closed| {
        var sent: ?u8 = null;
        if (op == .parent_close) {
            client.close(io);
            parent_open = false;
        } else {
            const child = &children[op.actor() - 1];
            switch (op) {
                .first_exit, .second_exit => {
                    sent = @intCast(op.actor());
                    try child.stdin.?.writeStreamingAll(io, &.{sent.?});
                    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
                },
                .first_term, .second_term => {
                    try sim.signal(0, .{ .process = child.id.? }, .term);
                    try t.expectEqual(std.process.Child.Term{ .signal = .TERM }, try child.wait(io));
                },
                .first_kill, .second_kill => child.kill(io),
                .parent_close => unreachable,
            }
        }
        try expectPeer(io, peer, closed == 3, sent);
    }
}

test "shared stream closes only after the last parent or child exits across all teardown orders" {
    var cases = try mar.testing.Histories(Op, 3).init(std.enums.values(Op), .{ .min_steps = 3 });
    var checked: usize = 0;
    while (cases.next()) |case| {
        const a, const b, const c = case.steps[0..3].*;
        if (a.actor() == b.actor() or a.actor() == c.actor() or b.actor() == c.actor()) continue;
        for ([_]bool{ false, true }) |running| {
            errdefer {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "handoff history {d} running={} {any}\n", .{ case.index, running, case.steps }) catch unreachable;
                Io.File.stderr().writeStreamingAll(t.io, msg) catch {};
            }
            var world = try mar.World.init(t.allocator, .{ .seed = 13 });
            defer world.deinit();
            const sim = try world.simulate(.{});
            try run(sim, case.steps, running);
            try sim.control.checkResources();
            checked += 1;
        }
    }
    try t.expectEqual(6 * 3 * 3 * 2, checked);
}
