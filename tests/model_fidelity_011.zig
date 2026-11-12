//! Regressions for model fidelity: RTT sampling, corrupt sectors, internal
//! page fills, and torn-write tear points.
const std = @import("std");
const mar = @import("marionette");

const ms = std.time.ns_per_ms;
const s = std.time.ns_per_s;

fn read(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) !usize {
    var data: [1][]u8 = .{buffer};
    return (try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } })).net_read).data_len;
}

fn writeAll(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const data: [1][]const u8 = .{bytes[offset..]};
        offset += try (try io.operate(.{ .net_write = .{ .socket_handle = stream.socket.handle, .header = "", .data = &data, .splat = 1 } })).net_write;
    }
}

test "tcp_v1: idle time between writes is not sampled as round-trip time" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 * ms });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2, .semantics = .tcp_v1 } });
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 * ms });
    const server_io = (try sim.envForNode(0)).io();
    const client_io = (try sim.envForNode(1)).io();
    const address = mar.AnyNetworkControl.hostIp4(0, 7000);
    var listener = try address.listen(server_io, .{});
    const client = try address.connect(client_io, .{ .mode = .stream, .protocol = .tcp });
    const server = try listener.accept(server_io);
    var buffer: [64]u8 = undefined;

    try writeAll(client_io, client, "first");
    _ = try read(server_io, server, &buffer);
    try sim.control.runFor(10 * s);
    try writeAll(client_io, client, "second");
    _ = try read(server_io, server, &buffer);
    try sim.control.runFor(1 * s);

    // Each segment's own ACK samples a 2 ms round trip, so the first
    // retransmission waits the 200 ms minimum, not the 10 s of think time.
    const fault = try sim.control.network.partition(&.{0}, &.{1}, .{});
    try writeAll(client_io, client, "third");
    try sim.control.runFor(1 * s);
    try sim.control.network.healFault(fault);
    try mar.expectTraceContains(world.traceBytes(), "tcp.retransmit conn=2 seq=12 attempt=1 rto_ns=400000000");

    client.close(client_io);
    server.close(server_io);
    listener.deinit(server_io);
}

fn readSector(disk: *mar.SimDisk, path: []const u8) ![4]u8 {
    var buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{ .path = path, .offset = 0, .buffer = &buffer });
    return buffer;
}

test "disk: rewriting a whole corrupt sector repairs it once the write is durable" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 2, .tick_ns = 10 });
    defer world.deinit();
    var disk = try mar.SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "f", .offset = 0, .bytes = "abcd" });
    try disk.disk().sync(.{ .path = "f" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.control().corruptSector("f", 0);
    try std.testing.expect(!std.mem.eql(u8, "abcd", &(try readSector(&disk, "f"))));

    // The repair is visible at once, but the media stays damaged until the
    // repair is synced: a crash that loses it brings the corruption back.
    try disk.disk().write(.{ .path = "f", .offset = 0, .bytes = "wxyz" });
    try std.testing.expectEqualStrings("wxyz", &(try readSector(&disk, "f")));
    try disk.control().crashWith(.lost_write);
    try disk.control().restart();
    try std.testing.expect(!std.mem.eql(u8, "abcd", &(try readSector(&disk, "f"))));

    try disk.disk().write(.{ .path = "f", .offset = 0, .bytes = "wxyz" });
    try disk.disk().sync(.{ .path = "f" });
    try std.testing.expectEqualStrings("wxyz", &(try readSector(&disk, "f")));
    try disk.control().crashWith(.lost_write);
    try disk.control().restart();
    try std.testing.expectEqualStrings("wxyz", &(try readSector(&disk, "f")));
}

test "disk: a write issued before the corruption does not repair the sector" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 3, .tick_ns = 10 });
    defer world.deinit();
    var disk = try mar.SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "f", .offset = 0, .bytes = "abcd" });
    try disk.control().corruptSector("f", 0);
    try std.testing.expect(!std.mem.eql(u8, "abcd", &(try readSector(&disk, "f"))));
    try disk.disk().sync(.{ .path = "f" });
    try std.testing.expect(!std.mem.eql(u8, "abcd", &(try readSector(&disk, "f"))));
}

test "std.Io: every byte of a corrupt sector reads damaged, and only that sector" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 4, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
    const io = sim.env.io();

    var file = try std.Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "0123456789abcdefghijklmnopqrstuv", 0);
    try file.sync(io);
    try sim.control.disk.corruptSector("f", 0);

    // A read that skips the sector's first byte still observes the damage.
    var tail: [8]u8 = undefined;
    _ = try file.readPositionalAll(io, &tail, 8);
    for (tail, "89abcdef") |got, clean| try std.testing.expect(got != clean);
    // A read across the boundary is damaged only inside the corrupt sector.
    var across: [8]u8 = undefined;
    _ = try file.readPositionalAll(io, &across, 12);
    for (across[0..4], "cdef") |got, clean| try std.testing.expect(got != clean);
    try std.testing.expectEqualStrings("ghij", across[4..]);
}

test "std.Io: an unaligned write does not persist a transient read fault" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 5, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
    const io = sim.env.io();

    var file = try std.Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "0123456789abcdef", 0);
    try file.sync(io);

    // The write's own page fill takes neither fault; the application's
    // reads still do.
    try sim.control.disk.setFaults(.{ .corrupt_read_rate = .always(), .read_error_rate = .always() });
    try file.writePositionalAll(io, "WXYZ", 8);
    var all: [16]u8 = undefined;
    try std.testing.expectError(error.InputOutput, file.readPositionalAll(io, &all, 0));
    try sim.control.disk.setFaults(.{});
    try file.sync(io);

    _ = try file.readPositionalAll(io, &all, 0);
    try std.testing.expectEqualStrings("01234567WXYZcdef", &all);
}

fn tornSectors(seed: u64, sectors: usize) !u64 {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = seed, .tick_ns = 10 });
    defer world.deinit();
    var disk = try mar.SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();
    const bytes = try std.testing.allocator.alloc(u8, sectors * 4);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    try disk.control().setFaults(.{ .crash_torn_write_rate = .always() });
    try disk.disk().write(.{ .path = "f", .offset = 0, .bytes = bytes });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.control().crash();
    try disk.control().restart();
    const landed = (try disk.disk().stat(.{ .path = "f" })).size / 4;
    var expected: [64]u8 = undefined;
    try mar.expectTraceContains(world.traceBytes(), try std.fmt.bufPrint(&expected, "result=torn landed_len={}", .{landed * 4}));
    return landed;
}

test "disk: a torn write tears at a seeded sector boundary" {
    // One sector cannot tear, and two have a single tear point.
    try std.testing.expectEqual(@as(u64, 0), try tornSectors(1, 1));
    try std.testing.expectEqual(@as(u64, 1), try tornSectors(1, 2));

    var seen: [8]bool = @splat(false);
    for (0..64) |seed| {
        const landed = try tornSectors(seed, 8);
        try std.testing.expect(landed >= 1 and landed <= 7);
        seen[@intCast(landed)] = true;
        try std.testing.expectEqual(landed, try tornSectors(seed, 8));
    }
    for (seen[1..]) |reached| try std.testing.expect(reached);
}
