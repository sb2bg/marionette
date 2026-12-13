//! Opt-in unicast datagrams. Each copy has its own delivery time. A packet
//! names an address, never a socket, until it reaches its destination.
const std = @import("std");
const tcp = @import("tcp.zig");
const types = @import("types.zig");
const Rate = @import("../fault.zig").BuggifyRate;
const NodeId = types.NodeId;
const Ip = std.Io.net.IpAddress;
const SendError = std.Io.Operation.NetSend.Error;

const Packet = struct {
    from: NodeId,
    to: NodeId,
    source: Ip,
    destination: Ip,
    data: []u8,
    id: u64,
    copy: usize,
    at: u64,
    ready_at: ?u64 = null,
    blocked: bool = false,
    // Until the first arrival the two in-flight copies point at each other.
    sibling: ?*Packet = null,
    prior_delivery: ?u64 = null,
    next: ?*Packet = null,

    fn order(_: void, a: *Packet, b: *Packet) std.math.Order {
        if (a.ready_at != b.ready_at) {
            if (a.ready_at == null) return .gt;
            if (b.ready_at == null) return .lt;
            return std.math.order(a.ready_at.?, b.ready_at.?);
        }
        if (a.at != b.at) return std.math.order(a.at, b.at);
        if (a.id != b.id) return std.math.order(a.id, b.id);
        return std.math.order(a.copy, b.copy);
    }

    fn earlier(_: void, a: *Packet, b: *Packet) bool {
        return order({}, a, b) == .lt;
    }
};

const Socket = struct {
    host: NodeId,
    local: Ip,
    peer: ?Ip,
    head: ?*Packet = null,
    tail: ?*Packet = null,
    packets: usize = 0,
    bytes: usize = 0,

    fn matches(self: *const Socket, host: NodeId, address: Ip) bool {
        return self.host == host and tcp.Engine.sameFamily(self.local, address) and
            self.local.getPort() == address.getPort() and
            (tcp.Engine.isUnspecified(self.local) or tcp.Engine.isUnspecified(address) or
                tcp.Engine.sameIp(self.local, address));
    }
};

pub const Engine = struct {
    network: *tcp.Engine,
    options: types.UdpOptions,
    sockets: std.AutoArrayHashMapUnmanaged(u64, Socket) = .empty,
    pending: std.PriorityQueue(*Packet, void, Packet.order) = .empty,
    next_id: u64 = 0,
    cursors: ?[]u16 = null,

    pub fn deinit(self: *Engine) void {
        const allocator = self.network.allocator;
        for (self.sockets.values()) |*socket| self.drain(socket);
        self.sockets.deinit(allocator);
        for (self.pending.items) |packet| self.destroy(packet);
        self.pending.deinit(allocator);
        if (self.cursors) |cursors| allocator.free(cursors);
    }

    fn destroy(self: *Engine, packet: *Packet) void {
        self.network.allocator.free(packet.data);
        self.network.allocator.destroy(packet);
    }

    fn record(self: *Engine, comptime fmt: []const u8, args: anytype) void {
        const world = self.network.fabric.world;
        world.record(fmt, args) catch |err| world.latchRecordingFailure(err);
    }

    fn lookup(self: *Engine, host: NodeId, address: Ip) ?u64 {
        for (self.sockets.values(), self.sockets.keys()) |*socket, handle| {
            if (socket.matches(host, address)) return handle;
        }
        return null;
    }

    fn ephemeral(self: *Engine, host: NodeId, local: *Ip) !void {
        if (self.cursors == null) {
            self.cursors = try self.network.allocator.alloc(u16, self.network.fabric.nodes);
            @memset(self.cursors.?, tcp.ephemeral_port_min);
        }
        const cursor = &self.cursors.?[host];
        for (0..tcp.ephemeral_port_max - tcp.ephemeral_port_min + 1) |_| {
            local.setPort(cursor.*);
            cursor.* = if (cursor.* == tcp.ephemeral_port_max) tcp.ephemeral_port_min else cursor.* + 1;
            if (self.lookup(host, local.*) == null) return;
        }
        return error.AddressInUse;
    }

    fn sourceFor(host: NodeId, dst: Ip, port: u16) Ip {
        return switch (dst) {
            .ip4 => if (tcp.Engine.isLoopback(dst)) .{ .ip4 = .loopback(port) } else tcp.Engine.hostIp4(host, port),
            .ip6 => if (tcp.Engine.isLoopback(dst)) .{ .ip6 = .loopback(port) } else tcp.Engine.hostIp6(host, port),
        };
    }

    fn route(self: *Engine, host: NodeId, dst: Ip) error{NetworkUnreachable}!NodeId {
        if (dst.getPort() == 0) return error.NetworkUnreachable;
        if (tcp.Engine.isLoopback(dst)) return host;
        return self.network.hostOwning(dst) orelse error.NetworkUnreachable;
    }

    pub fn open(self: *Engine, host: NodeId, handle: u64, address: Ip, connected: bool) !Ip {
        self.pump();
        if (connected) _ = try self.route(host, address);
        var local = if (connected) sourceFor(host, address, 0) else address;
        if (!self.network.hostMayBind(host, local)) return error.AddressUnavailable;
        if (local.getPort() == 0) {
            try self.ephemeral(host, &local);
        } else if (self.lookup(host, local) != null) return error.AddressInUse;
        try self.sockets.putNoClobber(self.network.allocator, handle, .{
            .host = host,
            .local = local,
            .peer = if (connected) address else null,
        });
        self.record("udp.bind handle={} node={} local={f} connected={}", .{ handle, host, local, connected });
        return local;
    }

    pub fn peer(self: *Engine, handle: u64) ?Ip {
        const socket = self.sockets.getPtr(handle) orelse return null;
        return socket.peer;
    }

    pub fn recordNetstat(self: *Engine) !void {
        const world = self.network.fabric.world;
        try world.record("netstat.udp_summary sockets={} in_flight={}", .{ self.sockets.count(), self.pending.count() });
        for (self.sockets.values(), self.sockets.keys()) |*socket, handle| {
            try world.record("netstat.udp handle={} host={} local={f} connected={} packets={} recv_q={}", .{
                handle, socket.host, socket.local, socket.peer != null, socket.packets, socket.bytes,
            });
        }
    }

    pub fn close(self: *Engine, handle: u64) void {
        self.pump();
        const socket = self.sockets.getPtr(handle) orelse return;
        self.drain(socket);
        _ = self.sockets.swapRemove(handle);
        self.record("udp.close handle={}", .{handle});
    }

    fn drain(self: *Engine, socket: *Socket) void {
        while (socket.head) |packet| {
            socket.head = packet.next;
            self.destroy(packet);
        }
    }

    fn fires(self: *Engine, comptime site: []const u8, rate: Rate) !bool {
        if (rate.numerator == 0) return false;
        return rate.fires(try self.network.fabric.world.chooseIntLessThan(site, u32, rate.denominator));
    }

    fn jitter(self: *Engine, comptime site: []const u8, maximum: u64) !u64 {
        const world = self.network.fabric.world;
        const tick = world.clock().tick_ns;
        const ticks = maximum / tick;
        if (ticks == 0) return 0;
        if (ticks == std.math.maxInt(u64)) return world.chooseU64(site);
        return tick * try world.chooseIntLessThan(site, u64, ticks + 1);
    }

    /// All configurable latency components are tick-aligned. An overflow
    /// cannot be represented by an event on this clock.
    fn deliveryTime(self: *Engine, from: NodeId, to: NodeId) !?u64 {
        const fabric = self.network.fabric;
        var at = fabric.world.now();
        if (from == to) return at;
        const options = fabric.faults;
        if (try self.fires("network.udp_drop", options.drop_rate)) return null;
        at = try std.math.add(u64, at, options.min_latency_ns);
        at = try std.math.add(u64, at, try self.jitter("network.udp_latency", options.latency_jitter_ns));
        const path = fabric.registry.pathIndex(from, to);
        for (fabric.registry.faults.items) |*fault| {
            if (fault.mode != .slow or !fault.covers(path)) continue;
            if (fault.until_ns) |until| if (until <= fabric.world.now()) continue;
            if (try self.fires("network.udp_degrade_drop", fault.drop_rate)) return null;
            at = try std.math.add(u64, at, fault.delay_ns);
            at = try std.math.add(u64, at, try self.jitter("network.udp_degrade_latency", fault.jitter_ns));
        }
        return at;
    }

    pub fn maxPayload(address: Ip) usize {
        return if (address == .ip4) 65507 else 65527;
    }

    pub fn send(self: *Engine, handle: u64, dst: Ip, data: []const u8) SendError!void {
        self.pump();
        const socket = self.sockets.getPtr(handle) orelse return error.SocketUnconnected;
        if (!tcp.Engine.sameFamily(socket.local, dst)) return error.AddressFamilyUnsupported;
        if (data.len > maxPayload(dst)) return error.MessageOversize;
        const from = socket.host;
        const to = try self.route(from, dst);
        if (tcp.Engine.isLoopback(socket.local) and from != to) return error.NetworkUnreachable;
        const src = if (tcp.Engine.isUnspecified(socket.local)) sourceFor(from, dst, socket.local.getPort()) else socket.local;
        const id = self.next_id;
        self.next_id += 1;
        if (self.network.fabric.down_nodes[from]) {
            self.record("udp.drop id={} from={} to={} reason=source_down", .{ id, from, to });
            return;
        }
        const duplicate = from != to and (self.fires("network.udp_duplicate", self.options.duplicate_rate) catch |err| {
            self.network.fabric.world.latchRecordingFailure(err);
            return error.SystemResources;
        });
        // Stage both copies before publishing either. A failed send must
        // never leave half a datagram operation in the network.
        const allocator = self.network.allocator;
        var staged: [2]*Packet = undefined;
        var count: usize = 0;
        errdefer for (staged[0..count]) |packet| self.destroy(packet);
        const copies: usize = if (duplicate) 2 else 1;
        for (0..copies) |copy| {
            const at = (self.deliveryTime(from, to) catch |err| {
                if (err != error.Overflow) self.network.fabric.world.latchRecordingFailure(err);
                return error.SystemResources;
            }) orelse {
                self.record("udp.drop id={} copy={} from={} to={} reason=loss", .{ id, copy, from, to });
                continue;
            };
            if (self.pending.count() + count == self.options.max_in_flight) {
                self.record("udp.drop id={} copy={} from={} to={} reason=in_flight_limit", .{ id, copy, from, to });
                continue;
            }
            const packet = allocator.create(Packet) catch return error.SystemResources;
            packet.* = .{
                .id = id,
                .copy = copy,
                .from = from,
                .to = to,
                .source = src,
                .destination = dst,
                .at = at,
                .data = allocator.dupe(u8, data) catch {
                    allocator.destroy(packet);
                    return error.SystemResources;
                },
            };
            self.schedule(packet);
            staged[count] = packet;
            count += 1;
        }
        if (count == 2) {
            staged[0].sibling = staged[1];
            staged[1].sibling = staged[0];
        }
        try self.publish(staged[0..count]);
        self.pump();
    }

    fn publish(self: *Engine, packets: []const *Packet) SendError!void {
        self.pending.pushSlice(self.network.allocator, packets) catch return error.SystemResources;
        for (packets) |packet| {
            self.record("udp.send id={} copy={} from={} to={} src={f} dst={f} len={} deliver_at={}", .{
                packet.id, packet.copy, packet.from, packet.to, packet.source, packet.destination, packet.data.len, packet.at,
            });
        }
    }

    // Test expiry at nominal arrival, even when time advances through
    // several boundaries without a receiver polling. Mutations settle all
    // due packets first. A permanent hold contributes no scheduler deadline.
    fn schedule(self: *const Engine, packet: *Packet) void {
        packet.ready_at = packet.at;
        packet.blocked = false;
        if (packet.from == packet.to) return;
        const registry = self.network.fabric.registry;
        const path = registry.pathIndex(packet.from, packet.to);
        for (registry.faults.items) |*fault| {
            if (!fault.covers(path)) continue;
            if (fault.until_ns) |until| if (until <= packet.at) continue;
            switch (fault.mode) {
                .drop, .reject => {
                    packet.blocked = true;
                    packet.ready_at = packet.at;
                    return;
                },
                .slow => {},
                .hold => if (packet.ready_at) |at| {
                    packet.ready_at = if (fault.until_ns) |until| @max(at, until) else null;
                },
            }
        }
    }

    pub fn faultsChanged(self: *Engine) void {
        // Recompute deadlines only on registry changes. A sorted slice is
        // also a valid min-heap and does not need a second allocation.
        for (self.pending.items) |packet| self.schedule(packet);
        std.mem.sortUnstable(*Packet, self.pending.items, {}, Packet.earlier);
        self.pump();
    }

    pub fn nextEventAt(self: *const Engine) ?u64 {
        const next = self.pending.peek() orelse return null;
        return next.ready_at;
    }

    pub fn pump(self: *Engine) void {
        while (self.nextEventAt()) |at| {
            if (at > self.network.fabric.world.now()) break;
            const packet = self.pending.pop().?;
            if (packet.sibling) |other| other.sibling = null;
            if (self.arrive(packet)) |reason| {
                self.record("udp.drop id={} copy={} from={} to={} reason={s}", .{ packet.id, packet.copy, packet.from, packet.to, reason });
                self.destroy(packet);
            }
        }
    }

    fn arrive(self: *Engine, packet: *Packet) ?[]const u8 {
        if (packet.blocked) return "fault";
        if (self.network.fabric.down_nodes[packet.to]) return "destination_down";
        const handle = self.lookup(packet.to, packet.destination) orelse return "unbound";
        const socket = self.sockets.getPtr(handle).?;
        if (socket.peer) |remote| {
            if (!tcp.Engine.sameEndpoint(packet.source, remote)) return "peer";
        }
        if (socket.packets == self.options.receive_queue_packets or
            packet.data.len > self.options.receive_buffer_bytes - socket.bytes) return "queue_full";
        if (socket.tail) |tail| tail.next = packet else socket.head = packet;
        socket.tail = packet;
        socket.packets += 1;
        socket.bytes += packet.data.len;
        if (packet.sibling) |other| {
            other.prior_delivery = handle;
            packet.sibling = null;
        }
        self.record("udp.deliver id={} copy={} from={} to={} duplicate={} handle={} packets={} recv_q={}", .{
            packet.id, packet.copy, packet.from, packet.to, packet.prior_delivery == handle, handle, socket.packets, socket.bytes,
        });
        if (self.network.notifier) |observer| observer.notify(observer.ptr, .connection, handle);
        return null;
    }

    /// Pointers remain valid until receive or close. Callers must reacquire
    /// them after any suspension.
    pub fn peek(self: *Engine, handle: u64) ?*const Packet {
        self.pump();
        const socket = self.sockets.getPtr(handle) orelse return null;
        return socket.head;
    }

    pub fn finishReceive(self: *Engine, handle: u64, copied: usize, peek_only: bool) void {
        const socket = self.sockets.getPtr(handle).?;
        const packet = socket.head.?;
        if (!peek_only) {
            socket.head = packet.next;
            if (socket.head == null) socket.tail = null;
            socket.packets -= 1;
            socket.bytes -= packet.data.len;
        }
        self.record("udp.receive id={} copy={} handle={} copied={} trunc={} peek={} packets={} recv_q={}", .{
            packet.id, packet.copy, handle, copied, copied < packet.data.len, peek_only, socket.packets, socket.bytes,
        });
        if (!peek_only) self.destroy(packet);
    }
};
