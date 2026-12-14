//! Shared IP address space, fault controls and scheduler notifications.
//! The network runtime owns the fabric. Transports own their sockets,
//! packet queues and port cursors.
const std = @import("std");
const types = @import("types.zig");
const NodeId = types.NodeId;
const IpAddress = std.Io.net.IpAddress;
const Fabric = @This();

world: *@import("../world.zig").World,
nodes: usize,
down_nodes: []const bool,
registry: *@import("faults.zig").Registry,
faults: *const types.NetworkFaultOptions,
notifier: ?Notifier = null,
/// Extra host names resolved by the simulated DNS.
names: std.ArrayList(Name) = .empty,

const Name = struct {
    name: []u8,
    host: NodeId,
};

/// How the application or kernel is told that a socket became ready.
pub const Notifier = struct {
    ptr: *anyopaque,
    notify: *const fn (*anyopaque, kind: Kind, handle: u64) void,

    pub const Kind = enum { connection, listener };
};

pub fn notify(self: *const Fabric, kind: Notifier.Kind, handle: u64) void {
    const observer = self.notifier orelse return;
    observer.notify(observer.ptr, kind, handle);
}

pub fn jitter(self: *const Fabric, comptime site: []const u8, maximum_ns: u64) !u64 {
    const tick = self.world.clock().tick_ns;
    const ticks = maximum_ns / tick;
    if (ticks == 0) return 0;
    if (ticks == std.math.maxInt(u64)) return self.world.chooseU64(site);
    return tick * try self.world.chooseIntLessThan(site, u64, ticks + 1);
}

pub const ephemeral_port_min: u16 = 32768;
const ephemeral_port_max: u16 = 60999;
pub const ephemeral_count = ephemeral_port_max - ephemeral_port_min + 1;

pub fn nextPort(cursor: *u16) u16 {
    const port = cursor.*;
    cursor.* = if (port == ephemeral_port_max) ephemeral_port_min else port + 1;
    return port;
}

/// Host-owned IPv4 address: `10.0.0.0/8` offset by `node + 1`.
pub fn hostIp4(node: NodeId, port: u16) IpAddress {
    const value: u32 = @as(u32, node) + 1;
    return .{ .ip4 = .{
        .bytes = .{ 10, @truncate(value >> 16), @truncate(value >> 8), @truncate(value) },
        .port = port,
    } };
}

/// Host-owned IPv6 address: `fd00::/8` offset by `node + 1`.
pub fn hostIp6(node: NodeId, port: u16) IpAddress {
    const value: u32 = @as(u32, node) + 1;
    var bytes: [16]u8 = @splat(0);
    bytes[0] = 0xfd;
    std.mem.writeInt(u32, bytes[12..16], value, .big);
    return .{ .ip6 = .{ .bytes = bytes, .port = port } };
}

pub fn sourceFor(host: NodeId, dst: IpAddress, port: u16) IpAddress {
    const loop = isLoopback(dst) or isUnspecified(dst);
    return switch (dst) {
        .ip4 => if (loop) .{ .ip4 = .loopback(port) } else hostIp4(host, port),
        .ip6 => if (loop) .{ .ip6 = .loopback(port) } else hostIp6(host, port),
    };
}

pub fn isLoopback(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| ip6.isLoopBack(),
    };
}

pub fn isUnspecified(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| std.mem.allEqual(u8, &ip4.bytes, 0),
        .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
    };
}

pub fn sameIp(a: IpAddress, b: IpAddress) bool {
    return switch (a) {
        .ip4 => |x| switch (b) {
            .ip4 => |y| std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip6 => false,
        },
        .ip6 => |x| switch (b) {
            .ip6 => |y| std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip4 => false,
        },
    };
}

pub fn sameFamily(a: IpAddress, b: IpAddress) bool {
    return std.meta.activeTag(a) == std.meta.activeTag(b);
}

pub fn sameEndpoint(a: IpAddress, b: IpAddress) bool {
    return sameIp(a, b) and a.getPort() == b.getPort();
}

pub fn inSimulatedSubnet(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 10,
        .ip6 => |ip6| ip6.bytes[0] == 0xfd,
    };
}

/// The host owning `address`, if any host does.
pub fn hostOwning(self: *const Fabric, address: IpAddress) ?NodeId {
    switch (address) {
        .ip4 => |ip4| {
            if (ip4.bytes[0] != 10) return null;
            const value = (@as(u32, ip4.bytes[1]) << 16) | (@as(u32, ip4.bytes[2]) << 8) | ip4.bytes[3];
            if (value == 0 or value > self.nodes) return null;
            return @intCast(value - 1);
        },
        .ip6 => |ip6| {
            if (ip6.bytes[0] != 0xfd) return null;
            if (!std.mem.allEqual(u8, ip6.bytes[1..12], 0)) return null;
            const value = std.mem.readInt(u32, ip6.bytes[12..16], .big);
            if (value == 0 or value > self.nodes) return null;
            return @intCast(value - 1);
        },
    }
}

/// Whether `host` may bind `address` (unspecified, loopback, or its own).
pub fn hostMayBind(self: *const Fabric, host: NodeId, address: IpAddress) bool {
    if (isUnspecified(address) or isLoopback(address)) return true;
    return self.hostOwning(address) == host;
}

pub fn deinit(self: *Fabric) void {
    for (self.names.items) |entry| self.world.allocator.free(entry.name);
    self.names.deinit(self.world.allocator);
}

pub fn registerName(self: *Fabric, name: []const u8, host: NodeId) !void {
    if (@as(usize, host) >= self.nodes) return error.InvalidNode;
    for (self.names.items) |*entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) {
            entry.host = host;
            return;
        }
    }
    const owned = try self.world.allocator.dupe(u8, name);
    errdefer self.world.allocator.free(owned);
    try self.names.append(self.world.allocator, .{ .name = owned, .host = host });
}

/// Resolve a simulated host name: registered names, then `nodeN`.
pub fn resolveName(self: *const Fabric, name_with_dot: []const u8) ?NodeId {
    const name = if (name_with_dot.len > 0 and name_with_dot[name_with_dot.len - 1] == '.')
        name_with_dot[0 .. name_with_dot.len - 1]
    else
        name_with_dot;
    for (self.names.items) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.host;
    }
    if (name.len > 4 and std.ascii.eqlIgnoreCase(name[0..4], "node")) {
        const index = std.fmt.parseInt(NodeId, name[4..], 10) catch return null;
        if (@as(usize, index) < self.nodes) return index;
    }
    return null;
}
