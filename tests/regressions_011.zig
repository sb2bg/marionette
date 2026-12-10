//! Regressions for defects found after 0.10.0: a failed sparse write that
//! left its gap behind, a stale directory handle that reported its
//! replacement, the accept backlog on the handshake's final ACK, and data
//! that reaches a socket after it was closed.
const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");
const Io = std.Io;

const ms = std.time.ns_per_ms;
const s = std.time.ns_per_s;
const fibers = builtin.os.tag == .macos or builtin.os.tag == .linux;

test "regression: a sparse write that does not fit leaves no zero-filled gap" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 4, .min_latency_ns = 1 } });
    const io = sim.env.io();
    const file = try Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "ab", 0);
    try sim.control.disk.setFaults(.{ .capacity_bytes = 8 });

    // The gap 2..6 fits in two sectors, but the payload would need a third.
    try std.testing.expectError(error.NoSpaceLeft, file.writePositional(io, &.{"XXXX"}, 6));
    try std.testing.expectEqual(@as(u64, 2), try file.length(io));

    // A sparse write that fits still zero-fills its gap.
    try file.writePositionalAll(io, "Y", 5);
    var bytes: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), try file.readPositionalAll(io, &bytes, 0));
    try std.testing.expectEqualSlices(u8, &.{ 'a', 'b', 0, 0, 0, 'Y' }, &bytes);
}

test "regression: a stale directory handle does not report its replacement" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 4, .min_latency_ns = 1 } });
    const io = sim.env.io();
    const cwd = Io.Dir.cwd();

    try cwd.createDir(io, "d", .default_dir);
    var dir = try cwd.openDir(io, "d", .{});
    defer dir.close(io);
    const opened = (try dir.stat(io)).inode;
    const as_file = try cwd.openFile(io, "d", .{});
    defer as_file.close(io);
    try std.testing.expectEqual(opened, (try as_file.stat(io)).inode);

    // The path now names a different directory. Like a deleted file's
    // handle, the removed directory's handles report AccessDenied.
    try cwd.deleteDir(io, "d");
    try cwd.createDir(io, "d", .default_dir);
    try std.testing.expect((try cwd.statFile(io, "d", .{})).inode != opened);
    try std.testing.expectError(error.AccessDenied, dir.stat(io));
    try std.testing.expectError(error.AccessDenied, as_file.stat(io));
}

fn tcpWorld(seed: u64) !mar.World {
    return mar.World.init(std.testing.allocator, .{ .seed = seed, .tick_ns = 1 * ms });
}

fn serverAddress(port: u16) Io.net.IpAddress {
    return mar.AnyNetworkControl.hostIp4(0, port);
}

const Connector = struct {
    io: Io,
    stream: ?Io.net.Stream = null,

    fn run(self: *Connector) !void {
        self.stream = try serverAddress(7000).connect(self.io, .{ .mode = .stream });
    }
};

test "regression: the accept backlog holds when handshakes complete together" {
    if (!fibers) return error.SkipZigTest;
    var world = try tcpWorld(0xB0);
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 3, .semantics = .tcp_v1 } });
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 * ms });
    const server_io = (try sim.envForNode(0)).io();

    var listener = try serverAddress(7000).listen(server_io, .{ .kernel_backlog = 1 });
    defer listener.deinit(server_io);

    // Both SYNs find the accept queue empty, so both handshakes start.
    var first: Connector = .{ .io = (try sim.envForNode(1)).io() };
    var second: Connector = .{ .io = (try sim.envForNode(2)).io() };
    var first_task = try Io.concurrent(first.io, Connector.run, .{&first});
    var second_task = try Io.concurrent(second.io, Connector.run, .{&second});
    try first_task.await(first.io);
    try second_task.await(second.io);
    defer first.stream.?.close(first.io);
    defer second.stream.?.close(second.io);

    // Both clients are established; the server sees their final ACKs a
    // millisecond later. The second finds the queue full and is dropped.
    try sim.control.runFor(5 * ms);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "tcp.ack_drop") != null);
    const accepted = try listener.accept(server_io);
    defer accepted.close(server_io);

    // The SYN-ACK retransmission draws a fresh ACK that now fits.
    const before_retransmit = world.now();
    const late = try listener.accept(server_io);
    defer late.close(server_io);
    try std.testing.expect(world.now() >= before_retransmit + 900 * ms);
}

fn tcpPair(world: *mar.World) !struct {
    sim: mar.Sim,
    server_io: Io,
    client_io: Io,
    listener: Io.net.Server,
    server: Io.net.Stream,
    client: Io.net.Stream,
} {
    const sim = try world.simulate(.{ .network = .{ .nodes = 2, .semantics = .tcp_v1 } });
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 * ms });
    const server_io = (try sim.envForNode(0)).io();
    const client_io = (try sim.envForNode(1)).io();
    var listener = try serverAddress(7000).listen(server_io, .{});
    errdefer listener.deinit(server_io);
    const client = try serverAddress(7000).connect(client_io, .{ .mode = .stream });
    const server = try listener.accept(server_io);
    return .{ .sim = sim, .server_io = server_io, .client_io = client_io, .listener = listener, .server = server, .client = client };
}

fn writeOnce(io: Io, stream: Io.net.Stream, bytes: []const u8) !usize {
    const data: [1][]const u8 = .{bytes};
    return (try (try io.operate(.{ .net_write = .{ .socket_handle = stream.socket.handle, .header = "", .data = &data, .splat = 1 } })).net_write);
}

fn readOnce(io: Io, stream: Io.net.Stream, buffer: []u8) !usize {
    var data: [1][]u8 = .{buffer};
    return (try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } })).net_read).data_len;
}

test "regression: data sent to a closed socket resets the sender" {
    var world = try tcpWorld(0xC1);
    defer world.deinit();
    var pair = try tcpPair(&world);
    defer pair.listener.deinit(pair.server_io);
    defer pair.client.close(pair.client_io);

    // The server closes with nothing unread: a FIN, then FIN_WAIT_2.
    pair.server.close(pair.server_io);
    try pair.sim.control.runFor(10 * ms);

    // The client has not read the FIN and writes anyway. Linux answers the
    // data with an RST, so the client's next write fails a round trip
    // later instead of after the 60 s FIN_WAIT_2 timeout.
    const written_at = world.now();
    try std.testing.expectEqual(@as(usize, 5), try writeOnce(pair.client_io, pair.client, "after"));
    try pair.sim.control.runFor(10 * ms);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "reason=data_after_close") != null);
    try std.testing.expectError(error.ConnectionResetByPeer, writeOnce(pair.client_io, pair.client, "again"));
    try std.testing.expect(world.now() < written_at + 1 * s);
}

test "regression: a half-closed socket still receives data" {
    var world = try tcpWorld(0xC2);
    defer world.deinit();
    var pair = try tcpPair(&world);
    defer pair.listener.deinit(pair.server_io);
    defer pair.server.close(pair.server_io);
    defer pair.client.close(pair.client_io);

    // shutdown(.send) enters FIN_WAIT but keeps the read side open.
    try pair.server.shutdown(pair.server_io, .send);
    try pair.sim.control.runFor(10 * ms);
    try std.testing.expectEqual(@as(usize, 5), try writeOnce(pair.client_io, pair.client, "after"));
    var buffer: [8]u8 = undefined;
    const count = try readOnce(pair.server_io, pair.server, &buffer);
    try std.testing.expectEqualStrings("after", buffer[0..count]);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "tcp.reset") == null);
}
