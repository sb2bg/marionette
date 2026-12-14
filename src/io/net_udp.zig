//! std.Io datagram operations. The handle and its waiters live in Backend.
//! The network owns the binding and queued packets until final close.
const std = @import("std");
const descriptor = @import("handles.zig");
const Io = std.Io;
const Ip = Io.net.IpAddress;
const Socket = Io.net.Socket;
const Receive = Io.Operation.NetReceive;
const Send = Io.Operation.NetSend;
const Engine = @import("../network/root.zig").internal.UdpEngine;
const writev = @import("writev.zig");

pub fn Ops(comptime Backend: type) type {
    return struct {
        fn takeCancel(backend: *Backend) Io.Cancelable!void {
            const runtime = backend.task_runtime orelse return;
            if (runtime.takeCancelRequest()) return error.Canceled;
        }

        fn unsupportedDestination(backend: *Backend, address: Ip) bool {
            const unicast = switch (address) {
                .ip4 => |ip| ip.bytes[0] & 0xf0 != 0xe0 and !std.mem.allEqual(u8, &ip.bytes, 255),
                .ip6 => |ip| !ip.isMultiCast() and ip.interface.isNone(),
            };
            if (!unicast) backend.unmodeled("net_datagram_address");
            return !unicast;
        }

        fn open(backend: *Backend, address: Ip, connected: bool) !Socket {
            try takeCancel(backend);
            const host = (try backend.allocateNetworkNode()) orelse return error.NetworkDown;
            const state = try backend.allocator.create(Backend.ConnectionState);
            errdefer backend.allocator.destroy(state);
            state.* = .{ .address = address, .node = host, .transport = .udp };
            const handle = try backend.createHandle(.{ .connection = state });
            errdefer _ = backend.resources.handles.pop();
            state.address = try backend.udpEngine().?.open(host, descriptor.id(handle), address, connected);
            return .{ .handle = handle, .address = state.address };
        }

        pub fn bind(backend: *Backend, address: Ip, options: Ip.BindOptions) Ip.BindError!Socket {
            if (backend.udpEngine() == null or options.mode != .dgram or (options.protocol orelse .udp) != .udp) {
                backend.unmodeled("net_bind_datagram");
                return error.ProtocolUnsupportedBySystem;
            }
            if (unsupportedDestination(backend, address)) return error.AddressUnavailable;
            if (options.allow_broadcast or options.ip6_only == false or (options.ip6_only != null and address != .ip6)) {
                backend.unmodeled("net_bind_datagram_options");
                return error.OptionUnsupported;
            }
            return open(backend, address, false) catch |err| switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.NetworkUnreachable => unreachable,
                else => |other| other,
            };
        }

        pub fn connect(backend: *Backend, address: Ip, options: Ip.ConnectOptions) Ip.ConnectError!Socket {
            if (backend.udpEngine() == null) {
                backend.unmodeled("net_connect_datagram");
                return error.SocketModeUnsupported;
            }
            if ((options.protocol orelse .udp) != .udp) {
                backend.unmodeled("net_connect_datagram_protocol");
                return error.ProtocolUnsupportedBySystem;
            }
            if (unsupportedDestination(backend, address)) return error.AccessDenied;
            if (options.timeout != .none) {
                backend.unmodeled("net_connect_datagram_timeout");
                return error.OptionUnsupported;
            }
            return open(backend, address, true) catch |err| switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.AddressInUse => error.AddressUnavailable,
                else => |other| other,
            };
        }

        pub fn send(backend: *Backend, op: Send) Io.Cancelable!Send.Result {
            const engine = backend.udpEngine() orelse {
                backend.unmodeled("net_send_datagram");
                return .{ error.NetworkDown, 0 };
            };
            try takeCancel(backend);
            const state = backend.connection(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 };
            if (state.transport != .udp or state.closed) return .{ error.SocketUnconnected, 0 };
            if (@as(u8, @bitCast(op.flags)) != 0) {
                backend.unmodeled("net_send_datagram_flags");
                return .{ error.Unexpected, 0 };
            }
            for (op.messages, 0..) |message, i| {
                if (message.control.len != 0) {
                    backend.unmodeled("net_send_datagram_control");
                    return .{ error.Unexpected, i };
                }
                if (unsupportedDestination(backend, message.address.*)) return .{ error.AccessDenied, i };
                engine.send(descriptor.id(op.socket_handle), message.address.*, message.data_ptr[0..message.data_len]) catch |err| return .{ err, i };
            }
            return .{ null, op.messages.len };
        }

        fn unsupported(flags: Io.net.ReceiveFlags) bool {
            var remaining = flags;
            remaining.peek = false;
            return @as(u8, @bitCast(remaining)) != 0;
        }

        pub fn receiveReady(backend: *Backend, op: Receive) bool {
            if (op.message_buffer.len == 0 or unsupported(op.flags)) return true;
            const state = backend.connection(op.socket_handle) orelse return true;
            return state.transport != .udp or state.closed or backend.udpEngine().?.peek(descriptor.id(op.socket_handle)) != null;
        }

        fn wait(backend: *Backend, handle: Socket.Handle, state: *Backend.ConnectionState) (Io.Cancelable || error{ SystemResources, SocketUnconnected })!void {
            const engine = backend.udpEngine().?;
            while (engine.peek(descriptor.id(handle)) == null) {
                const set = backend.futex_wait_set orelse return error.SystemResources;
                state.waiters += 1;
                const result = set.blockUntilCancelable(backend.connectionWaitKey(handle), null);
                state.waiters -= 1;
                const closed = state.closed;
                if (closed) backend.retireClosedNetHandleIfIdle(handle);
                switch (result) {
                    .woken, .timed_out => if (closed) return error.SocketUnconnected,
                    .failed, .canceled => return error.Canceled,
                }
            }
        }

        pub fn receive(backend: *Backend, op: Receive) Io.Cancelable!Receive.Result {
            const engine = backend.udpEngine() orelse {
                backend.unmodeled("net_receive_datagram");
                return .{ error.NetworkDown, 0 };
            };
            try takeCancel(backend);
            const state = backend.connection(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 };
            if (state.transport != .udp or state.closed) return .{ error.SocketUnconnected, 0 };
            if (unsupported(op.flags)) {
                backend.unmodeled("net_receive_datagram_flags");
                return .{ error.Unexpected, 0 };
            }
            if (op.message_buffer.len == 0) return .{ null, 0 };
            wait(backend, op.socket_handle, state) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return .{ err, 0 },
            };
            const handle: u64 = descriptor.id(op.socket_handle);
            var buffer = op.data_buffer;
            var count: usize = 0;
            for (op.message_buffer) |*message| {
                const packet = engine.peek(handle) orelse break;
                const n = @min(packet.data.len, buffer.len);
                @memcpy(buffer[0..n], packet.data[0..n]);
                message.* = .{
                    .from = packet.source,
                    .data = buffer[0..n],
                    .control = message.control[0..0],
                    .flags = .{ .eor = false, .trunc = n < packet.data.len, .ctrunc = false, .oob = false, .errqueue = false },
                };
                count += 1;
                engine.finishReceive(handle, n, op.flags.peek);
                if (op.flags.peek) break;
                buffer = buffer[n..];
                if (buffer.len == 0) break;
            }
            return .{ null, count };
        }

        /// IpAddress.connect returns a Stream even for datagram sockets.
        /// Each read consumes one datagram, scattering only its fitting prefix.
        pub fn read(backend: *Backend, handle: Socket.Handle, state: *Backend.ConnectionState, data: []const []u8) Io.net.Stream.Reader.Error!usize {
            const engine = backend.udpEngine().?;
            const id: u64 = descriptor.id(handle);
            if (engine.peer(id) == null) return error.SocketUnconnected;
            try wait(backend, handle, state);
            var rest = engine.peek(id).?.data;
            var total: usize = 0;
            for (data) |buffer| {
                const n = @min(buffer.len, rest.len);
                @memcpy(buffer[0..n], rest[0..n]);
                total += n;
                rest = rest[n..];
                if (rest.len == 0) break;
            }
            engine.finishReceive(id, total, false);
            return total;
        }

        pub fn write(backend: *Backend, handle: Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) Io.net.Stream.Writer.Error!usize {
            const engine = backend.udpEngine().?;
            const id: u64 = descriptor.id(handle);
            const remote = engine.peer(id) orelse return error.SocketUnconnected;
            const length = writev.length(header, data, splat);
            if (length > Engine.maxPayload(remote)) return error.SystemResources;
            var packet: std.ArrayList(u8) = .empty;
            defer packet.deinit(backend.allocator);
            writev.appendPrefix(&packet, backend.allocator, header, data, splat, length) catch return error.SystemResources;
            engine.send(id, remote, packet.items) catch |err| switch (err) {
                error.MessageOversize, error.AccessDenied => unreachable,
                else => |other| return other,
            };
            return length;
        }
    };
}
