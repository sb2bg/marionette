//! The concurrency cases use seeds from the Big Pile of Zig reproductions
//! (joshuarli/big-pile-of-zig#147) with the same disk latency distribution.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const t = std.testing;
const cwd = Io.Dir.cwd();

const Race = struct {
    fn init(_: mar.Sim) Race {
        return .{};
    }

    fn create(io: Io, name: []const u8) !void {
        (try cwd.createFile(io, name, .{ .exclusive = true })).close(io);
    }

    fn publish(io: Io, socket: bool, connect: bool) !void {
        if (!socket) return create(io, "a");
        const address = try Io.net.UnixAddress.init("a");
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        if (connect) (try address.connect(io)).close(io);
    }

    fn observe(io: Io, socket: bool, list: bool) !void {
        if (!list) {
            try create(io, "b");
            if (socket) {
                try create(io, "c");
                try create(io, "d");
            }
            return;
        }
        for (0..12) |_| {
            const dir = try cwd.openDir(io, ".", .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            const entry = try it.next(io) orelse continue;
            const stat = try cwd.statFile(io, "a", .{});
            try t.expectEqual(stat.inode, entry.inode);
            try t.expectEqual(stat.kind, entry.kind);
        }
    }

    fn run(comptime socket: bool, comptime list: bool, seed: u64) !void {
        const H = mar.Harness(.{
            .init = init,
            .scenario = struct {
                fn scenario(case: *mar.SimCase(Race)) !void {
                    const io = case.env().io();
                    var a = try io.concurrent(publish, .{ io, socket, !list });
                    var b = try io.concurrent(observe, .{ io, socket, list });
                    const result = a.await(io);
                    try b.await(io);
                    try result;
                }
            }.scenario,
            .simulate = mar.World.SimulateOptions{ .disk = .{
                .sector_size = 16,
                .latency_jitter_ns = 100 * mar.default_tick_ns,
            } },
        });
        try H.expectPass(t.allocator, .{ .seed = seed });
    }
};

test "concurrent file creation and Unix bind publish complete directory entries" {
    if (!mar.process.supported) return error.SkipZigTest;
    try Race.run(false, false, 9);
    try Race.run(false, true, 1);
    try Race.run(true, false, 2);
    try Race.run(true, true, 1);
}

test "readLink during creation cannot split one inode into two lock identities" {
    if (!mar.process.supported) return error.SkipZigTest;
    const App = struct {
        fn probe(io: Io) !void {
            var buf: [8]u8 = undefined;
            for (0..6) |_| {
                _ = cwd.readLink(io, "a", &buf) catch |err| switch (err) {
                    error.FileNotFound, error.NotLink => continue,
                    else => return err,
                };
                return error.UnexpectedLink;
            }
        }

        fn createLocked(io: Io) !void {
            const file = try cwd.createFile(io, "a", .{ .lock = .exclusive });
            defer file.close(io);
            try t.expectError(error.WouldBlock, cwd.openFile(io, "a", .{ .lock = .exclusive, .lock_nonblocking = true }));
        }

        fn scenario(case: *mar.SimCase(Race)) !void {
            const io = case.env().io();
            var a = try io.concurrent(createLocked, .{io});
            var b = try io.concurrent(probe, .{io});
            const result = a.await(io);
            try b.await(io);
            try result;
        }
    };
    const H = mar.Harness(.{
        .init = Race.init,
        .scenario = App.scenario,
        .simulate = mar.World.SimulateOptions{ .disk = .{ .latency_jitter_ns = 100 * mar.default_tick_ns } },
    });
    try H.expectPass(t.allocator, .{ .seed = 1 });
}

test "directory readers survive deletion of returned entries, batches and reset" {
    var world = try mar.World.init(t.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    var name: [8]u8 = undefined;
    for (0..40) |i| try Race.create(io, try std.fmt.bufPrint(&name, "f{d}", .{i}));
    const dir = try cwd.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var buffer: [Io.Dir.Reader.min_buffer_len]u8 align(@alignOf(usize)) = undefined;
    var reader = Io.Dir.Reader.init(dir, &buffer);
    var batch: [3]Io.Dir.Entry = undefined;
    var count: usize = 0;
    while (reader.state != .finished) {
        const n = try reader.read(io, &batch);
        for (batch[0..n]) |entry| try dir.deleteFile(io, entry.name);
        count += n;
    }
    try t.expectEqual(40, count);
    reader.reset();
    try t.expectEqual(null, try reader.next(io));
    try Race.create(io, "again");
    reader.reset();
    try t.expectEqualStrings("again", (try reader.next(io)).?.name);
}

fn expectBytes(io: Io, file: Io.File, expected: []const u8) !void {
    var bytes: [16]u8 = undefined;
    const n = try file.readPositionalAll(io, &bytes, 0);
    try t.expectEqualStrings(expected, bytes[0..n]);
}

test "unlink and replacement preserve open descriptions across path reuse and directory sync" {
    for ([_]bool{ false, true }) |replace| {
        var world = try mar.World.init(t.allocator, .{ .seed = 77 });
        defer world.deinit();
        const sim = try world.simulate(.{ .disk = .{ .sector_size = 4 } });
        const io = sim.env.io();
        const old = try cwd.createFile(io, "live", .{ .read = true });
        try old.writeStreamingAll(io, "old!");
        const inode = (try old.stat(io)).inode;
        const reader = try cwd.openFile(io, "live", .{});
        defer reader.close(io);
        if (!replace) try cwd.deleteFile(io, "live");
        const fresh = try cwd.createFile(io, if (replace) "tmp" else "live", .{ .read = true, .exclusive = true });
        defer fresh.close(io);
        try fresh.writePositionalAll(io, "new!", 0);
        if (replace) try cwd.rename("tmp", cwd, "live", io);
        try t.expectEqual(0, (try old.stat(io)).nlink);
        try t.expectEqual(1, (try fresh.stat(io)).nlink);
        try t.expect(inode != (try cwd.statFile(io, "live", .{})).inode);
        try expectBytes(io, reader, "old!");
        try old.writeStreamingAll(io, "more");
        try sim.env.disk.syncDir(.{ .path = "." });
        try expectBytes(io, reader, "old!more");
        try old.setLength(io, 3);
        try old.writePositionalAll(io, "X", 1);
        try old.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(555) } });
        try old.sync(io);
        old.close(io);
        try t.expectEqual(inode, (try reader.stat(io)).inode);
        try t.expectEqual(555, (try reader.stat(io)).mtime.nanoseconds);
        try expectBytes(io, reader, "oXd");
        try expectBytes(io, fresh, "new!");
    }
}

test "a locked open retains the original inode across durable unlink and name reuse" {
    if (!mar.process.supported) return error.SkipZigTest;
    const Waiter = struct {
        fn open(io: Io, inode: Io.File.INode) !void {
            const file = try cwd.openFile(io, "a", .{ .lock = .exclusive });
            defer file.close(io);
            const stat = try file.stat(io);
            try t.expectEqual(inode, stat.inode);
            try t.expectEqual(0, stat.nlink);
            try expectBytes(io, file, "data");
        }
    };

    var world = try mar.World.init(t.allocator, .{ .seed = 9 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 4 } });
    const io = sim.env.io();
    const holder = try cwd.createFile(io, "a", .{ .lock = .exclusive });
    try holder.writePositionalAll(io, "data", 0);
    try holder.sync(io);
    try sim.env.disk.syncDir(.{ .path = "." });
    var waiter = try io.concurrent(Waiter.open, .{ io, (try holder.stat(io)).inode });
    try t.expectError(error.Deadlock, sim.control.runTasksUntilIdle());
    try t.expectEqual(1, sim.control.blockedTaskCount());

    try cwd.deleteFile(io, "a");
    try sim.env.disk.syncDir(.{ .path = "." });
    const fresh = try cwd.createFile(io, "a", .{ .exclusive = true, .lock = .exclusive, .lock_nonblocking = true });
    defer fresh.close(io);
    holder.close(io);
    try waiter.await(io);
}

test "canceling or killing a blocked opener releases the unlinked inode" {
    if (!mar.process.supported) return error.SkipZigTest;
    const Waiter = struct {
        fn open(io: Io, canceled: *bool) void {
            const file = cwd.openFile(io, "a", .{ .lock = .exclusive }) catch |err| {
                canceled.* = err == error.Canceled;
                return;
            };
            file.close(io);
        }
    };

    for ([_]bool{ false, true }) |kill| {
        var world = try mar.World.init(t.allocator, .{ .seed = 9 });
        defer world.deinit();
        const sim = try world.simulate(.{
            .disk = .{ .sector_size = 4 },
            .network = .{ .storage = .shared, .nodes = 2 },
        });
        try sim.control.disk.setFaults(.{ .capacity_bytes = 4 });
        const io = (try sim.envForNode(0)).io();
        const other = (try sim.envForNode(1)).io();
        const holder = try cwd.createFile(io, "a", .{ .lock = .exclusive });
        try holder.writePositionalAll(io, "data", 0);
        var canceled = false;
        var waiter = try other.concurrent(Waiter.open, .{ other, &canceled });
        try t.expectError(error.Deadlock, sim.control.runTasksUntilIdle());

        try cwd.deleteFile(io, "a");
        try sim.env.disk.syncDir(.{ .path = "." });
        if (kill) {
            try sim.control.process.kill(1);
            waiter.await(io);
        } else {
            waiter.cancel(other);
            try t.expect(canceled);
        }
        holder.close(io);
        const fresh = try cwd.createFile(io, "a", .{});
        defer fresh.close(io);
        try fresh.writePositionalAll(io, "fits", 0);
    }
}

test "raw disk unlink charges capacity until the last open description closes" {
    for ([_]bool{ false, true }) |durable| {
        var world = try mar.World.init(t.allocator, .{ .seed = 9 });
        defer world.deinit();
        const sim = try world.simulate(.{ .disk = .{ .sector_size = 4 } });
        try sim.control.disk.setFaults(.{ .capacity_bytes = 4 });
        const io = sim.env.io();
        const a = try cwd.createFile(io, "a", .{});
        try a.writePositionalAll(io, "data", 0);
        const b = try cwd.openFile(io, "a", .{});
        try sim.env.disk.delete(.{ .path = "a" });
        if (durable) try sim.env.disk.syncDir(.{ .path = "." });
        a.close(io);
        const next = try cwd.createFile(io, "a", .{ .exclusive = true });
        defer next.close(io);
        try t.expectError(error.NoSpaceLeft, next.writePositionalAll(io, "full", 0));
        try expectBytes(io, b, "data");
        b.close(io);
        try next.writePositionalAll(io, "fits", 0);
    }
}

test "sync through an unlinked handle reaches the inode restored by a lost delete" {
    var world = try mar.World.init(t.allocator, .{ .seed = 3 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 4 } });
    const io = sim.env.io();
    const disk = sim.env.disk;
    const old = try cwd.createFile(io, "a", .{});
    try old.writePositionalAll(io, "old!", 0);
    try old.sync(io);
    try disk.syncDir(.{ .path = "." });
    try cwd.deleteFile(io, "a");
    try disk.write(.{ .path = "a", .offset = 0, .bytes = "new!" });
    try old.writePositionalAll(io, "kept", 0);
    try old.sync(io);
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    var bytes: [4]u8 = undefined;
    try disk.read(.{ .path = "a", .offset = 0, .buffer = &bytes });
    try t.expectEqualStrings("kept", &bytes);
}
