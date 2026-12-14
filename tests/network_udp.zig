const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const Ip = Io.net.IpAddress;
const Socket = Io.net.Socket;
const testing = std.testing;
const ms = std.time.ns_per_ms;
const ip4 = mar.AnyNetworkControl.hostIp4;
const ip6 = mar.AnyNetworkControl.hostIp6;
const dgram: Ip.BindOptions = .{ .mode = .dgram, .protocol = .udp };

fn timeout(ns: i96) Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake } };
}

fn udpSim(world: *mar.World, options: mar.net.UdpOptions) !mar.Sim {
    return world.simulate(.{ .network = .{ .nodes = 2, .udp = options } });
}

test "UDP: wildcard bind selects a routable source, ephemeral ports are host-local" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 1, .tick_ns = ms });
    defer world.deinit();
    const sim = try udpSim(&world, .{});
    const a = (try sim.envForNode(0)).io();
    const b = (try sim.envForNode(1)).io();
    const any: Ip = .{ .ip4 = .unspecified(0) };
    const left = try any.bind(a, dgram);
    defer left.close(a);
    const right = try any.bind(b, dgram);
    defer right.close(b);
    const port = right.address.getPort();
    try testing.expect(port != 0);
    try testing.expectEqual(left.address.getPort(), port);
    try testing.expectError(error.AddressInUse, ip4(0, port).bind(a, dgram));
    try testing.expectError(error.AddressUnavailable, ip4(1, 1).bind(a, dgram));
    const dst = ip4(1, port);
    try left.send(a, &dst, "one");
    var bytes: [12]u8 = undefined;
    const first = try right.receive(b, &bytes);
    try testing.expectEqualStrings("one", first.data);
    try testing.expect(first.from.eql(&ip4(0, port)));
    try testing.expectEqual(ms, world.now());
    try right.send(b, &first.from, "two");
    const second = try left.receiveTimeout(a, &bytes, timeout(4 * ms));
    try testing.expectEqualStrings("two", second.data);
    try testing.expect(second.from.eql(&dst));
    try testing.expectEqual(2 * ms, world.now());
}

test "UDP: IPv6 connected sockets select a local address and accept only the remote peer" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 2, .tick_ns = ms });
    defer world.deinit();
    const sim = try udpSim(&world, .{});
    const a = (try sim.envForNode(0)).io();
    const b = (try sim.envForNode(1)).io();
    const server = try ip6(1, 4000).bind(b, dgram);
    const other = try ip6(1, 4001).bind(b, dgram);
    const client = try server.address.connect(a, .{ .mode = .dgram });
    try testing.expect(client.socket.address.eql(&ip6(0, client.socket.address.getPort())));
    const data = [_][]const u8{"ab"};
    try testing.expectEqual(5, try (try a.operate(.{ .net_write = .{
        .socket_handle = client.socket.handle,
        .header = "x",
        .data = &data,
        .splat = 2,
    } })).net_write);
    var buf: [16]u8 = undefined;
    const request = try server.receive(b, &buf);
    try testing.expect(request.from.eql(&client.socket.address));
    try testing.expectEqualStrings("xabab", request.data);
    try other.send(b, &request.from, "wrong");
    try server.send(b, &request.from, "right");
    var buffers = [_][]u8{ buf[0..1], buf[1..3] };
    const result = try (try a.operate(.{ .net_read = .{ .socket_handle = client.socket.handle, .data = &buffers } })).net_read;
    try testing.expectEqual(3, result.data_len);
    try testing.expectEqualStrings("rig", buf[0..3]);
    try testing.expectError(error.Timeout, client.socket.receiveTimeout(a, &buf, timeout(ms)));
    client.close(a);
    Socket.closeMany(b, &.{ server, other });
    try sim.control.checkResources();
}

fn outgoing(dest: *const Ip, bytes: []const u8) Io.net.OutgoingMessage {
    return .{ .address = dest, .data_ptr = bytes.ptr, .data_len = bytes.len };
}

test "UDP: empty messages, peek, truncation, partial send and both receive limits" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 3, .tick_ns = ms });
    defer world.deinit();
    const sim = try udpSim(&world, .{ .receive_queue_packets = 3, .receive_buffer_bytes = 5 });
    const io = sim.env.io();
    const local: Ip = .{ .ip4 = .loopback(0) };
    const sock = try local.bind(io, dgram);
    defer sock.close(io);
    const dst = &sock.address;
    const wrong = ip6(0, 4);
    var out = [_]Io.net.OutgoingMessage{
        outgoing(dst, "abc"), outgoing(dst, "XYZ"), outgoing(dst, ""),
        outgoing(dst, "de"),  outgoing(dst, ""),    outgoing(&wrong, "no"),
    };
    const failure, const sent = sock.sendManyTimeout(io, &out, .{}, timeout(ms));
    try testing.expectEqual(error.AddressFamilyUnsupported, failure.?);
    try testing.expectEqual(5, sent);
    var buf: [8]u8 = undefined;
    var incoming: [4]Io.net.IncomingMessage = @splat(.init);
    const pe, const peeked = sock.receiveManyTimeout(io, &incoming, buf[0..2], .{ .peek = true }, timeout(0));
    try testing.expect(pe == null);
    try testing.expectEqual(1, peeked);
    try testing.expectEqualStrings("ab", incoming[0].data);
    try testing.expect(incoming[0].flags.trunc);
    const re, const received = sock.receiveManyTimeout(io, &incoming, buf[0..4], .{}, timeout(0));
    try testing.expect(re == null);
    try testing.expectEqual(3, received);
    try testing.expectEqualStrings("abc", incoming[0].data);
    try testing.expect(!incoming[0].flags.trunc);
    try testing.expectEqualStrings("", incoming[1].data);
    try testing.expect(!incoming[1].flags.trunc);
    try testing.expectEqualStrings("d", incoming[2].data);
    try testing.expect(incoming[2].flags.trunc);
    try testing.expectError(error.Timeout, sock.receiveTimeout(io, &buf, timeout(0)));
    try sock.send(io, dst, "");
    try testing.expect(!(try sock.receive(io, &.{})).flags.trunc);
    try sock.send(io, dst, "full!");
    try testing.expect((try sock.receive(io, &.{})).flags.trunc);
    const too_large: [65508]u8 = @splat(0);
    try testing.expectError(error.MessageOversize, sock.send(io, dst, &too_large));
}

const Pair = struct {
    sim: mar.Sim,
    a: Io,
    b: Io,
    sender: Socket,
    receiver: Socket,

    fn init(world: *mar.World, options: mar.net.UdpOptions) !Pair {
        const sim = try udpSim(world, options);
        const a = (try sim.envForNode(0)).io();
        const b = (try sim.envForNode(1)).io();
        return .{
            .sim = sim,
            .a = a,
            .b = b,
            .sender = try ip4(0, 5555).bind(a, dgram),
            .receiver = try ip4(1, 5555).bind(b, dgram),
        };
    }

    fn close(self: Pair) void {
        self.sender.close(self.a);
        self.receiver.close(self.b);
    }

    fn send(self: Pair, bytes: []const u8) !void {
        try self.sender.send(self.a, &self.receiver.address, bytes);
    }

    fn expect(self: Pair, expected: ?[]const u8, ns: i96) !void {
        var bytes: [32]u8 = undefined;
        const result = self.receiver.receiveTimeout(self.b, &bytes, timeout(ns));
        if (expected) |value| {
            try testing.expectEqualStrings(value, (try result).data);
        } else try testing.expectError(error.Timeout, result);
    }
};

test "UDP: loss, duplication, in-flight limits and independent arrival order" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 4, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{ .duplicate_rate = .always(), .max_in_flight = 4 });
    defer pair.close();
    const net = pair.sim.control.network;
    try net.setLossiness(.{ .drop_rate = .always() });
    try pair.send("lost");
    try net.setLossiness(.{ .drop_rate = .never() });
    const delay = try net.degrade(0, 1, .{ .delay_ns = 4 * ms });
    var payload = [_]u8{'a'};
    try pair.send(&payload);
    payload[0] = 'b';
    try net.healFault(delay);
    try pair.send(&payload);
    try pair.send("overflow");
    try pair.expect("b", 2 * ms);
    try pair.expect("b", 0);
    try pair.expect("a", 6 * ms);
    try pair.expect("a", 0);
    try pair.expect(null, ms);
    try testing.expectEqual(6 * ms, world.now());
    var summary = try mar.trace.summarize(testing.allocator, world.traceBytes());
    defer summary.deinit();
    try testing.expectEqual(4, summary.network_sends);
    try testing.expectEqual(4, summary.network_deliveries);
    try testing.expectEqual(4, summary.network_drops);
    try testing.expectEqual(2, summary.faults.network_duplicates);
    try testing.expectEqual(4, summary.faults.network_drops);
}

test "UDP: holds wake a receiver at expiry and overlapping cuts settle before healing" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 5, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    const net = pair.sim.control.network;
    _ = try net.cut(0, 1, .{ .mode = .hold, .duration_ns = 4 * ms });
    try pair.send("held");
    try pair.expect("held", 7 * ms);
    try testing.expectEqual(4 * ms, world.now());
    const hold = try net.cut(0, 1, .{ .mode = .hold });
    try pair.send("manual");
    try pair.expect(null, 2 * ms);
    try net.healFault(hold);
    try pair.expect("manual", 0);
    _ = try net.cut(0, 1, .{ .duration_ns = 2 * ms });
    try pair.send("before");
    try net.setLatency(.{ .min_latency_ns = 2 * ms });
    try pair.send("at expiry");
    try world.runFor(5 * ms);
    try net.heal();
    try pair.expect("at expiry", 0);
    try pair.expect(null, 0);
}

test "UDP: the socket bound on arrival owns the packet, even without polling" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 6, .tick_ns = ms });
    defer world.deinit();
    var pair = try Pair.init(&world, .{});
    defer pair.close();
    const dst = pair.receiver.address;
    try pair.send("old");
    try world.runFor(ms);
    pair.receiver.close(pair.b);
    try pair.send("unbound");
    try world.runFor(ms);
    try pair.send("new");
    pair.receiver = try dst.bind(pair.b, dgram);
    try pair.expect("new", 2 * ms);
    try pair.expect(null, 0);
    try testing.expect(!(try mar.trace.faultCoverage(world.traceBytes())).fired());
    try pair.send("down");
    try pair.sim.control.network.setNode(1, false);
    try world.runFor(ms);
    try pair.sim.control.network.setNode(1, true);
    try pair.expect(null, 0);
}

const fibers = @import("builtin").os.tag == .macos or @import("builtin").os.tag == .linux;

fn blocked(io: Io, sock: Socket, timed: bool) !void {
    var bytes: [1]u8 = undefined;
    if (timed) {
        _ = try sock.receiveTimeout(io, &bytes, timeout(500 * ms));
    } else {
        _ = try sock.receive(io, &bytes);
    }
}

test "UDP: canceling parked receives consumes nothing and close wakes every waiter" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(testing.allocator, .{ .seed = 7, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    const io = pair.b;
    for ([_]bool{ false, true }) |timed| {
        var canceled = try io.concurrent(blocked, .{ io, pair.receiver, timed });
        try Io.sleep(pair.a, .fromNanoseconds(ms), .awake);
        try testing.expectError(error.Canceled, canceled.cancel(io));
        try pair.send("still readable");
        try pair.expect("still readable", 2 * ms);
    }
    var direct = try io.concurrent(blocked, .{ io, pair.receiver, false });
    var timed = try io.concurrent(blocked, .{ io, pair.receiver, true });
    try Io.sleep(pair.a, .fromNanoseconds(ms), .awake);
    pair.close();
    try testing.expectError(error.SocketUnconnected, direct.await(io));
    try testing.expectError(error.SocketUnconnected, timed.await(io));
    try testing.expectEqual(5 * ms, world.now());
    try pair.sim.control.checkResources();
}

test "UDP: one batch can wait on two sockets without consuming a late packet at a rounded deadline" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 8, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    const io = pair.b;
    const other = try ip4(1, 0).bind(io, dgram);
    defer other.close(io);
    var storage: [2]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    var messages: [2]Io.net.IncomingMessage = @splat(.init);
    var data: [2][8]u8 = undefined;
    for ([_]Socket{ other, pair.receiver }, 0..) |socket, i| {
        batch.addAt(@intCast(i), .{ .net_receive = .{
            .socket_handle = socket.handle,
            .message_buffer = messages[i..][0..1],
            .data_buffer = &data[i],
            .flags = .{},
        } });
    }
    try pair.send("late");
    try testing.expectError(error.Timeout, batch.awaitConcurrent(io, timeout(ms - 1)));
    try testing.expect(batch.next() == null);
    try batch.awaitConcurrent(io, timeout(0));
    const result = batch.next().?;
    try testing.expectEqual(1, result.index);
    try testing.expectEqual(1, result.result.net_receive[1]);
    try testing.expectEqualStrings("late", messages[1].data);
    try pair.sender.send(pair.a, &other.address, "next");
    try batch.awaitAsync(io);
    try testing.expectEqual(0, batch.next().?.index);
    try testing.expectEqualStrings("next", messages[0].data);
}

test "UDP: process restart frees its ports and queue" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 9, .tick_ns = ms });
    defer world.deinit();
    var pair = try Pair.init(&world, .{});
    defer pair.close();
    try pair.send("old");
    try pair.sim.control.runFor(ms);
    try pair.sim.control.process.kill(1);
    try pair.sim.control.process.restart(1);
    pair.b = (try pair.sim.envForNode(1)).io();
    pair.receiver = try pair.receiver.address.bind(pair.b, dgram);
    try pair.expect(null, 0);
    try pair.send("new");
    try pair.expect("new", 2 * ms);
}

test "UDP: invalid queue limits and probabilities are rejected before use" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 10, .tick_ns = ms });
    defer world.deinit();
    try testing.expectError(error.InvalidNetworkModel, udpSim(&world, .{ .receive_queue_packets = 0 }));
    try testing.expectError(error.InvalidNetworkModel, udpSim(&world, .{ .receive_buffer_bytes = 0 }));
    try testing.expectError(error.InvalidNetworkModel, udpSim(&world, .{ .max_in_flight = 0 }));
    try testing.expectError(error.InvalidRate, udpSim(&world, .{ .duplicate_rate = .{ .numerator = 2, .denominator = 1 } }));
}

// Two DNS A queries reuse a socket. A delayed duplicate of the first answer
// comes from the right IP and port, but belongs to the wrong transaction.
// The responder is scripted. Both clients parse the wire format with Zig's
// production DNS decoder from the toolchain pinned in .zig-version.
const Matcher = enum { peer_only, transaction };
const question = "\x01a\x04test\x00\x00\x01\x00\x01";
const prefix = "\x00\x00\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++ question;
const answer = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x01";

fn dnsExchange(client_io: Io, server_io: Io, client_addr: Ip, server_addr: Ip, first_id: u16, matcher: Matcher) !void {
    const client = try client_addr.bind(client_io, dgram);
    defer client.close(client_io);
    const server = try server_addr.bind(server_io, dgram);
    defer server.close(server_io);
    var buf: [512]u8 = undefined;
    for (0..2) |i| {
        const id = first_id +% @as(u16, @intCast(i));
        var query = prefix.*;
        std.mem.writeInt(u16, query[0..2], id, .big);
        query[13] = 'a' + @as(u8, @intCast(i));
        try client.send(client_io, &server.address, &query);
        // Skip any duplicate request still queued on the responder.
        while (true) {
            const request = try server.receiveTimeout(server_io, &buf, timeout(std.time.ns_per_s));
            if (!request.from.eql(&client.address)) return error.WrongSource;
            if (!std.mem.eql(u8, request.data, &query)) continue;
            var reply = (prefix ++ answer).*;
            @memcpy(reply[0..query.len], request.data);
            reply[2] = 0x81;
            reply[3] = 0x80;
            reply[7] = 1;
            reply[reply.len - 1] = @intCast(i + 1);
            try server.send(server_io, &request.from, &reply);
            break;
        }
        while (true) {
            const message = try client.receiveTimeout(client_io, &buf, timeout(std.time.ns_per_s));
            if (!message.from.eql(&server.address)) continue;
            if (message.flags.trunc or message.data.len < 12) return error.InvalidDnsPacket;
            if (matcher == .transaction and std.mem.readInt(u16, message.data[0..2], .big) != id) continue;
            var response = try Io.net.HostName.DnsResponse.init(message.data);
            const record = try response.next() orelse return error.MissingAnswer;
            if (record.rr != .A or record.data_len != 4) return error.InvalidAnswer;
            const address = record.packet[record.data_off..][0..4];
            if (!std.mem.eql(u8, address, &.{ 192, 0, 2, @intCast(i + 1) })) return error.StaleAnswer;
            break;
        }
    }
}

test "UDP: std.Io DNS exchanges use the same code on native and simulated loopback" {
    if (!fibers) return error.SkipZigTest;
    const loop: Ip = .{ .ip4 = .loopback(0) };
    try dnsExchange(testing.io, testing.io, loop, loop, 123, .transaction);
    var world = try mar.World.init(testing.allocator, .{ .seed = 11, .tick_ns = ms });
    defer world.deinit();
    const sim = try udpSim(&world, .{});
    try dnsExchange(sim.env.io(), sim.env.io(), loop, loop, 123, .transaction);
    try sim.control.checkResources();
}

const Dns = struct {
    const H = mar.Harness(.{
        .Input = Matcher,
        .init = init,
        .scenario = scenario,
        .simulate = mar.World.SimulateOptions{ .network = .{ .nodes = 2, .udp = .{ .duplicate_rate = .oneIn(2) } } },
    });

    fn init(_: mar.Sim) Dns {
        return .{};
    }

    fn scenario(case: *mar.SimCase(Dns)) !void {
        const id = try case.control().world.chooseIntLessThan("dns.first_id", u16, 65535);
        try case.control().network.setLatency(.{ .min_latency_ns = ms, .latency_jitter_ns = 3 * ms });
        try dnsExchange(case.env().io(), (try case.sim.envForNode(1)).io(), ip4(0, 0), ip4(1, 53), id, H.input());
    }
};

test "UDP: reduce and exactly replay a stale DNS answer, then verify the corrected matcher" {
    const allocator = testing.allocator;
    const identity: mar.ReplayIdentity = .{ .build = "udp-v1", .sut = "dns-matcher" };
    var found = false;
    for (0..16) |seed| {
        var fixed = try Dns.H.run(allocator, .{ .seed = seed, .tick_ns = ms, .input = .transaction, .check_resources = true });
        defer fixed.deinit();
        try testing.expect(fixed == .passed);
        if (found) continue;
        var broken = try Dns.H.run(allocator, .{ .seed = seed, .tick_ns = ms, .input = .peer_only, .check_resources = true });
        defer broken.deinit();
        if (broken == .passed) continue;
        try testing.expectEqualStrings("StaleAnswer", broken.failed.error_name.?);
        const encoded = try mar.ReplayCapsule.encode(allocator, &broken, identity);
        defer allocator.free(encoded);
        var capsule = try mar.ReplayCapsule.decode(allocator, encoded);
        defer capsule.deinit();
        var reduced = try Dns.H.reduceCapsule(allocator, &capsule, identity, .{});
        defer reduced.deinit();
        try testing.expect(reduced.one_minimal);
        try testing.expect(reduced.remaining_groups < reduced.original_groups);
        const minimal = try mar.ReplayCapsule.encode(allocator, reduced.report(), identity);
        defer allocator.free(minimal);
        var decoded = try mar.ReplayCapsule.decode(allocator, minimal);
        defer decoded.deinit();
        var replay = try Dns.H.replay(allocator, &decoded, identity);
        defer replay.deinit();
        try testing.expect(replay == .failed);
        try testing.expectEqualStrings("StaleAnswer", replay.failed.error_name.?);
        try testing.expectEqualStrings(reduced.report().failed.first_trace, replay.failed.first_trace);
        found = true;
    }
    try testing.expect(found);
}

test "UDP: packet limits apply at arrival and typed messages keep per-path FIFO" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 12, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{ .receive_queue_packets = 1, .duplicate_rate = .always() });
    defer pair.close();
    const sim = pair.sim;
    const source = try sim.endpoint(u8, 0);
    const sink = try sim.endpoint(u8, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = 3 * ms });
    try pair.send("slow");
    try source.send(1, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = ms });
    try pair.send("fast");
    try source.send(1, 2);
    try sim.control.runFor(4 * ms);
    try sim.control.network.recordNetstat("queued");
    try testing.expect(std.mem.indexOf(u8, world.traceBytes(), "packets=1 recv_q=4") != null);
    try pair.expect("fast", 0);
    try pair.expect(null, 0);
    try testing.expectEqual(1, (try sink.poll()).?.message);
    try testing.expectEqual(2, (try sink.poll()).?.message);
    try testing.expect(try sink.poll() == null);
    const coverage = try mar.trace.faultCoverage(world.traceBytes());
    try testing.expectEqual(0, coverage.network_duplicates);
    try testing.expectEqual(3, coverage.network_drops);
}

test "UDP: overlapping holds keep the last expiry and do not starve an unrelated path" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 13, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    const net = pair.sim.control.network;
    try pair.send("held");
    _ = try net.cut(0, 1, .{ .mode = .hold, .duration_ns = 4 * ms });
    const forever = try net.cut(0, 1, .{ .mode = .hold });
    try pair.receiver.send(pair.b, &pair.sender.address, "back");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("back", (try pair.sender.receive(pair.a, &buf)).data);
    try testing.expectEqual(ms, world.now());
    try net.healFault(forever);
    try pair.expect("held", 5 * ms);
    try testing.expectEqual(4 * ms, world.now());
    const drop = try net.cut(0, 1, .{});
    try pair.send("healed");
    try net.healFault(drop);
    try pair.expect("healed", 2 * ms);
}

test "UDP: strict mode rejects multicast even when the application catches the error" {
    const Example = struct {
        fn init(_: mar.Sim) @This() {
            return .{};
        }
        fn scenario(case: *mar.SimCase(@This())) !void {
            const io = case.env().io();
            const sock = try ip4(0, 0).bind(io, dgram);
            defer sock.close(io);
            const group = try Ip.parseIp4("224.0.0.1", 1234);
            try testing.expectError(error.AccessDenied, sock.send(io, &group, "test"));
        }
    };
    var report = try mar.runSimCase(.{
        .allocator = testing.allocator,
        .simulate = mar.World.SimulateOptions{ .strict_capabilities = true, .network = .{ .nodes = 1, .udp = .{} } },
        .init = Example.init,
        .scenario = Example.scenario,
    });
    defer report.deinit();
    try testing.expectEqual(mar.RunFailureKind.unsupported_operation, report.failed.kind);
    try testing.expectEqualStrings("net_datagram_address", report.failed.error_name.?);
}

fn datagramEdges(io: Io) !void {
    const loop: Ip = .{ .ip4 = .loopback(0) };
    const server = try loop.bind(io, dgram);
    defer server.close(io);
    const other = try loop.bind(io, dgram);
    defer other.close(io);
    const client = try server.address.connect(io, .{ .mode = .dgram, .protocol = .udp });
    defer client.close(io);
    const dst = &client.socket.address;
    try testing.expect(dst.getPort() != 0);
    try other.send(io, dst, "wrong");
    try server.send(io, dst, "");
    var buf: [2]u8 = undefined;
    const deadline = timeout(std.time.ns_per_s);
    const empty = try client.socket.receiveTimeout(io, &buf, deadline);
    try testing.expect(empty.from.eql(&server.address));
    try testing.expectEqual(0, empty.data.len);
    try testing.expect(!empty.flags.trunc);

    try server.send(io, dst, "abcd");
    var messages = [_]Io.net.IncomingMessage{.init};
    const err, const count = client.socket.receiveManyTimeout(io, &messages, &buf, .{ .peek = true }, deadline);
    if (err) |failure| return failure;
    try testing.expectEqual(1, count);
    try testing.expectEqualStrings("ab", messages[0].data);
    try testing.expect(messages[0].flags.trunc);
    const short = try client.socket.receiveTimeout(io, &buf, deadline);
    try testing.expectEqualStrings("ab", short.data);
    try testing.expect(short.flags.trunc);
    try server.send(io, dst, "ok");
    const next = try client.socket.receiveTimeout(io, &buf, deadline);
    try testing.expectEqualStrings("ok", next.data);
    try testing.expect(!next.flags.trunc);
}

test "UDP: peer filtering, empty datagrams, peek and truncation agree with native loopback" {
    if (!fibers) return error.SkipZigTest;
    try datagramEdges(testing.io);
    var world = try mar.World.init(testing.allocator, .{ .seed = 14, .tick_ns = ms });
    defer world.deinit();
    const sim = try udpSim(&world, .{});
    try datagramEdges(sim.env.io());
    try sim.control.checkResources();
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var world = try mar.World.init(allocator, .{ .seed = 15, .tick_ns = ms });
    defer world.deinit();
    const pair = Pair.init(&world, .{ .duplicate_rate = .always() }) catch |err| switch (err) {
        error.SystemResources => return error.OutOfMemory,
        else => return err,
    };
    pair.send("copies") catch |err| switch (err) {
        error.SystemResources => return error.OutOfMemory,
        else => return err,
    };
    try pair.sim.control.runFor(ms);
    // Drain one copy. Socket teardown owns the remaining queued copy.
    var data: [6]u8 = undefined;
    const message = try pair.receiver.receive(pair.b, &data);
    try testing.expectEqualStrings("copies", message.data);
    pair.close();
    if (world.recordingFailure()) |err| return err;
}

test "UDP: allocation failure during setup, duplication or delivery frees all packet and socket state" {
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(backing.allocator(), allocationCase, .{});
}

const Change = enum { none, cut, hold, clog, down, up, disable, heal };
const Poll = enum { prompt, delayed, raw_clock };
const History = struct {
    // Four one-byte sends, each with at most one duplicate. Leave enough
    // queue space that polling cannot change admission.
    bytes: [8]u8 = @splat(0),
    count: usize = 0,

    fn drain(self: *History, pair: Pair) !void {
        var buf: [1]u8 = undefined;
        while (true) {
            const message = pair.receiver.receiveTimeout(pair.b, &buf, timeout(0)) catch |err| switch (err) {
                error.Timeout => return,
                else => return err,
            };
            try testing.expect(message.data.len == 1 and self.count < self.bytes.len);
            self.bytes[self.count] = message.data[0];
            self.count += 1;
        }
    }

    fn run(seed: u64, steps: []const Change, poll: Poll) !History {
        var storage: [224 * 1024]u8 = undefined;
        var arena = std.heap.FixedBufferAllocator.init(&storage);
        var world = try mar.World.init(arena.allocator(), .{ .seed = seed, .tick_ns = 1 });
        defer world.deinit();
        const pair = try Pair.init(&world, .{ .duplicate_rate = .oneIn(2) });
        defer pair.close();
        const control = pair.sim.control;
        const net = control.network;
        try net.setLatency(.{ .min_latency_ns = 1, .latency_jitter_ns = 3 });
        var result: History = .{};
        for (steps, 1..) |change, i| {
            switch (change) {
                .none => {},
                .cut => _ = try net.cut(0, 1, .{ .duration_ns = 2 }),
                .hold => _ = try net.cut(0, 1, .{ .mode = .hold, .duration_ns = 3 }),
                .clog => try net.clog(0, 1, 2),
                .down => try net.setNode(1, false),
                .up => try net.setNode(1, true),
                .disable => try net.setLink(0, 1, false),
                .heal => try net.heal(),
            }
            try pair.send(&.{@intCast(i)});
            if (poll == .raw_clock) try world.runFor(1) else try control.runFor(1);
            if (poll == .prompt) try result.drain(pair);
        }
        if (poll == .raw_clock) try world.runFor(6) else try control.runFor(6);
        try net.heal();
        try result.drain(pair);
        return result;
    }
};

test "UDP: delivery order survives three polling schedules across 4096 link histories" {
    var cases = try mar.testing.Histories(Change, 4).init(std.enums.values(Change), .{ .min_steps = 4 });
    var checked: usize = 0;
    while (cases.next()) |case| {
        errdefer {
            var buf: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "UDP history {d} {any}\n", .{ case.index, case.steps }) catch unreachable;
            Io.File.stderr().writeStreamingAll(testing.io, msg) catch {};
        }
        const expected = try History.run(case.index, case.steps, .prompt);
        try testing.expectEqualDeep(expected, try History.run(case.index, case.steps, .delayed));
        try testing.expectEqualDeep(expected, try History.run(case.index, case.steps, .raw_clock));
        checked += 1;
    }
    try testing.expectEqual(4096, checked);
}

test "UDP: raw time cannot strand a datagram ahead of an unrelated sleep" {
    if (!fibers) return error.SkipZigTest;
    const Task = struct {
        fn nap(io: Io) !void {
            try Io.sleep(io, .fromNanoseconds(ms), .awake);
        }
    };
    for ([_]bool{ false, true }) |in_task| {
        var world = try mar.World.init(testing.allocator, .{ .seed = 1, .tick_ns = ms });
        defer world.deinit();
        const pair = try Pair.init(&world, .{});
        defer pair.close();
        try pair.send("unread");
        if (in_task) try world.runFor(3 * ms) else try world.tick();
        const start = world.now();
        if (in_task) {
            var task = try pair.a.concurrent(Task.nap, .{pair.a});
            try task.await(pair.a);
        } else try Task.nap(pair.a);
        try testing.expectEqual(start + ms, world.now());
        try pair.expect("unread", 0);
    }
}

test "UDP: a parked reader wakes on a raw clock advance without another timer" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(testing.allocator, .{ .seed = 2, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    var task = try pair.b.concurrent(blocked, .{ pair.b, pair.receiver, false });
    try Io.sleep(pair.a, .fromNanoseconds(ms), .awake);
    try pair.send("x");
    try world.tick();
    try task.await(pair.b);
    try testing.expectEqual(2 * ms, world.now());
    try pair.expect(null, 0);
}

test "UDP: netstat includes due arrivals without a receiver poll" {
    var world = try mar.World.init(testing.allocator, .{ .seed = 3, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    try pair.send("hello");
    try world.runFor(3 * ms);
    try pair.sim.control.network.recordNetstat("queued");
    const trace = world.traceBytes();
    const rows = trace[std.mem.indexOf(u8, trace, "netstat.begin").?..];
    try testing.expect(std.mem.indexOf(u8, rows, "netstat.udp_summary sockets=2 in_flight=0") != null);
    try testing.expect(std.mem.indexOf(u8, rows, "packets=1 recv_q=5") != null);
    try pair.expect("hello", 0);
}

test "UDP and TCP share the host address and keep separate port bindings" {
    if (!fibers) return error.SkipZigTest;
    var world = try mar.World.init(testing.allocator, .{ .seed = 21, .tick_ns = ms });
    defer world.deinit();
    const pair = try Pair.init(&world, .{});
    defer pair.close();
    const dst = pair.receiver.address;
    var listener = try dst.listen(pair.b, .{});
    defer listener.deinit(pair.b);
    try testing.expectError(error.AddressInUse, dst.bind(pair.b, dgram));
    try pair.send("first");
    const client = try dst.connect(pair.a, .{ .mode = .stream });
    defer client.close(pair.a);
    const server = try listener.accept(pair.b);
    defer server.close(pair.b);
    try pair.expect("first", 0);
    try pair.send("second");
    try pair.expect("second", 2 * ms);
}
