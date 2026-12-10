//! Portable no-fault `std.Io.net` observations compared with the host backend.

const std = @import("std");
const mar = @import("marionette");

const Io = std.Io;

const Outcome = struct {
    accepted_peer_port_is_nonzero: bool = false,
    accepted_peer_port_differs_from_listener: bool = false,
    accepted_peer_family_matches_connect: bool = false,
    server_read: [4]u8 = undefined,
    server_read_len: usize = 0,
    client_read: [4]u8 = undefined,
    client_read_len: usize = 0,
    client_saw_eof: bool = false,
    accepted_peer_ip_is_loopback: bool = false,
};

const ServerTask = struct {
    io: Io,
    server: *Io.net.Server,
    connect_address: Io.net.IpAddress,
    outcome: *Outcome,

    fn run(self: *@This()) void {
        const stream = self.server.accept(self.io) catch @panic("differential accept failed");
        defer stream.close(self.io);
        self.outcome.accepted_peer_port_is_nonzero = stream.socket.address.getPort() != 0;
        self.outcome.accepted_peer_port_differs_from_listener =
            stream.socket.address.getPort() != self.server.socket.address.getPort();
        self.outcome.accepted_peer_family_matches_connect =
            std.meta.activeTag(stream.socket.address) == std.meta.activeTag(self.connect_address);
        self.outcome.accepted_peer_ip_is_loopback = switch (stream.socket.address) {
            .ip4 => |ip4| ip4.bytes[0] == 127,
            .ip6 => |ip6| ip6.isLoopBack(),
        };

        var read_buffers: [1][]u8 = .{&self.outcome.server_read};
        self.outcome.server_read_len = netRead(
            self.io,
            stream.socket.handle,
            &read_buffers,
        ) catch @panic("differential server read failed");

        const write_buffers: [1][]const u8 = .{"pong"};
        const written = netWrite(
            self.io,
            stream.socket.handle,
            "",
            &write_buffers,
            1,
        ) catch @panic("differential server write failed");
        if (written != 4) @panic("differential short server write");
        stream.shutdown(self.io, .send) catch @panic("differential server shutdown failed");
    }
};

fn runExchange(
    io: Io,
    server: *Io.net.Server,
    client_io: Io,
    connect_address: Io.net.IpAddress,
    outcome: *Outcome,
) !void {
    var server_task = ServerTask{
        .io = io,
        .server = server,
        .connect_address = connect_address,
        .outcome = outcome,
    };
    var future = try Io.concurrent(io, ServerTask.run, .{&server_task});

    const client = try connect_address.connect(client_io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer client.close(client_io);

    const write_buffers: [1][]const u8 = .{"ping"};
    try std.testing.expectEqual(
        @as(usize, 4),
        try netWrite(
            client_io,
            client.socket.handle,
            "",
            &write_buffers,
            1,
        ),
    );

    var read_buffers: [1][]u8 = .{&outcome.client_read};
    outcome.client_read_len = try netRead(
        client_io,
        client.socket.handle,
        &read_buffers,
    );
    var eof_byte: [1]u8 = undefined;
    var eof_buffers: [1][]u8 = .{&eof_byte};
    outcome.client_saw_eof = try netRead(
        client_io,
        client.socket.handle,
        &eof_buffers,
    ) == 0;

    future.await(io);
}

fn hostOutcome() !Outcome {
    const io = std.testing.io;
    const bind_address = Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var server = try bind_address.listen(io, .{});
    defer server.deinit(io);

    var outcome: Outcome = .{};
    try runExchange(io, &server, io, server.socket.address, &outcome);
    return outcome;
}

fn hostWildcardOutcome() !Outcome {
    const io = std.testing.io;
    const wildcard = Io.net.IpAddress.parseIp4("0.0.0.0", 0) catch unreachable;
    var server = try wildcard.listen(io, .{});
    defer server.deinit(io);
    const loopback = Io.net.IpAddress.parseIp4(
        "127.0.0.1",
        server.socket.address.getPort(),
    ) catch unreachable;

    var outcome: Outcome = .{};
    try runExchange(io, &server, io, loopback, &outcome);
    return outcome;
}

// Exercise the same operation dispatch used by Zig 0.17 stream readers/writers.
fn netRead(io: std.Io, handle: std.Io.net.Socket.Handle, data: [][]u8) std.Io.net.Stream.Reader.Error!usize {
    return (try (try io.operate(.{ .net_read = .{
        .socket_handle = handle,
        .data = data,
    } })).net_read).data_len;
}

fn netWrite(io: std.Io, handle: std.Io.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) std.Io.net.Stream.Writer.Error!usize {
    return try (try io.operate(.{ .net_write = .{
        .socket_handle = handle,
        .header = header,
        .data = data,
        .splat = splat,
    } })).net_write;
}

/// A host owns its loopback, so the same-host exchange the host backend runs
/// is the honest comparison, including the client's source address.
fn simulatedTcpOutcome(wildcard: bool) !Outcome {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0xD1FD, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const io = (try sim.envForNode(0)).io();
    const bind = Io.net.IpAddress.parseIp4(if (wildcard) "0.0.0.0" else "127.0.0.1", 0) catch unreachable;
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const connect_address = Io.net.IpAddress.parseIp4("127.0.0.1", server.socket.address.getPort()) catch unreachable;

    var outcome: Outcome = .{};
    try runExchange(io, &server, io, connect_address, &outcome);
    return outcome;
}

fn expectSameOutcome(host: Outcome, simulated: Outcome) !void {
    try std.testing.expectEqual(host.accepted_peer_port_is_nonzero, simulated.accepted_peer_port_is_nonzero);
    try std.testing.expectEqual(host.accepted_peer_port_differs_from_listener, simulated.accepted_peer_port_differs_from_listener);
    try std.testing.expectEqual(host.accepted_peer_family_matches_connect, simulated.accepted_peer_family_matches_connect);
    try std.testing.expectEqual(host.accepted_peer_ip_is_loopback, simulated.accepted_peer_ip_is_loopback);
    try std.testing.expectEqual(host.server_read_len, simulated.server_read_len);
    try std.testing.expectEqualStrings(host.server_read[0..host.server_read_len], simulated.server_read[0..simulated.server_read_len]);
    try std.testing.expectEqual(host.client_read_len, simulated.client_read_len);
    try std.testing.expectEqualStrings(host.client_read[0..host.client_read_len], simulated.client_read[0..simulated.client_read_len]);
    try std.testing.expectEqual(host.client_saw_eof, simulated.client_saw_eof);
}

test "tcp_v1 no-fault loopback exchange matches the host backend, source address included" {
    const host = try hostOutcome();
    try std.testing.expect(host.accepted_peer_ip_is_loopback);
    try expectSameOutcome(host, try simulatedTcpOutcome(false));
}

test "tcp_v1 wildcard loopback exchange matches the host backend, source address included" {
    try expectSameOutcome(try hostWildcardOutcome(), try simulatedTcpOutcome(true));
}

/// Observations of one Unix-socket scenario: each step's result as text, so
/// the host and the simulator are compared step by step.
const UnixLog = struct {
    entries: [24][]const u8 = undefined,
    data: [24][8]u8 = undefined,
    len: usize = 0,

    fn add(log: *UnixLog, entry: []const u8) void {
        log.entries[log.len] = entry;
        log.len += 1;
    }

    fn addResult(log: *UnixLog, result: anytype) void {
        if (result) |_| log.add("ok") else |err| log.add(@errorName(err));
    }

    fn addBytes(log: *UnixLog, bytes: []const u8) void {
        const slot = &log.data[log.len];
        @memcpy(slot[0..bytes.len], bytes);
        log.add(slot[0..bytes.len]);
    }
};

/// The portable part of Unix-socket behavior: refusals, the socket file, a
/// round trip, a closed peer, and the stale file. `prefix` is the directory
/// that `dir` names, as a path from the process's working directory.
fn unixScenario(io: Io, dir: Io.Dir, prefix: []const u8, log: *UnixLog) !void {
    var path_buffer: [128]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(&path_buffer, "{s}/d.sock", .{prefix});
    const address = try Io.net.UnixAddress.init(socket_path);

    log.addResult(address.connect(io));
    var under_file_buffer: [128]u8 = undefined;
    const plain = try dir.createFile(io, "plain", .{});
    plain.close(io);
    const under_file = try Io.net.UnixAddress.init(try std.fmt.bufPrint(&under_file_buffer, "{s}/plain/x.sock", .{prefix}));
    log.addResult(under_file.listen(io, .{}));
    var missing_parent_buffer: [128]u8 = undefined;
    const missing_parent = try Io.net.UnixAddress.init(try std.fmt.bufPrint(&missing_parent_buffer, "{s}/absent/x.sock", .{prefix}));
    log.addResult(missing_parent.listen(io, .{}));

    var server = try address.listen(io, .{});
    log.add(@tagName((try dir.statFile(io, "d.sock", .{})).kind));
    const client = try address.connect(io);
    const accepted = try server.accept(io);
    log.add(if (accepted.socket.address.eql(&.{ .ip4 = .loopback(0) })) "placeholder" else "address");

    var buffer: [8]u8 = undefined;
    var read_buffers: [1][]u8 = .{&buffer};
    _ = try netWrite(io, client.socket.handle, "", &.{"ping"}, 1);
    log.addBytes(buffer[0..try netRead(io, accepted.socket.handle, &read_buffers)]);
    _ = try netWrite(io, accepted.socket.handle, "", &.{"bye"}, 1);
    accepted.close(io);
    log.addBytes(buffer[0..try netRead(io, client.socket.handle, &read_buffers)]);
    log.addBytes(buffer[0..try netRead(io, client.socket.handle, &read_buffers)]);
    log.addResult(netWrite(io, client.socket.handle, "", &.{"x"}, 1));
    client.close(io);
    server.deinit(io);

    log.addResult(address.connect(io));
    log.addResult(address.listen(io, .{}));
    try dir.deleteFile(io, "d.sock");
    log.addResult(address.connect(io));
}

test "unix stream scenario matches the host backend" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;

    var host_log: UnixLog = .{};
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var prefix_buffer: [64]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        try unixScenario(std.testing.io, tmp.dir, prefix, &host_log);
    }

    var world = try mar.World.init(std.testing.allocator, .{ .seed = 0xD1FE, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    try Io.Dir.cwd().createDirPath(io, "scenario");
    const dir = try Io.Dir.cwd().openDir(io, "scenario", .{});
    defer dir.close(io);
    var sim_log: UnixLog = .{};
    try unixScenario(io, dir, "scenario", &sim_log);

    const expected = [_][]const u8{
        "FileNotFound", "NotDir", "FileNotFound", // no file, a file as parent, no parent
        "unix_domain_socket", "placeholder", // the bound file and the accepted address
        "ping", "bye", "", "SocketUnconnected", // a round trip, then a closed peer (EPIPE)
        "ConnectionRefused", "AddressInUse", "FileNotFound", // the stale file, then unlinked
    };
    for ([_]*const UnixLog{ &host_log, &sim_log }) |log| {
        try std.testing.expectEqual(expected.len, log.len);
        for (expected, log.entries[0..log.len]) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}
