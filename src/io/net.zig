//! `std.Io.net` stream operations. With a simulated network configured IP
//! streams run on the TCP-lite engine (`net_tcp.zig`); without one, they are
//! in-memory pipes between tasks of the one simulated host. Unix-domain
//! streams are always in-memory pipes within one host.

const std = @import("std");
const clocks_module = @import("../clocks.zig");

const file_module = @import("file.zig");
const network_module = @import("../network/root.zig");
const net_tcp = @import("net_tcp.zig");
const traceField = @import("../world.zig").traceField;
const Io = std.Io;
const SocketHandle = Io.net.Socket.Handle;

pub fn Ops(comptime Backend: type) type {
    return struct {
        const tcp_ops = net_tcp.Ops(Backend);
        const file_ops = file_module.Ops(Backend);

        /// Accepted Unix sockets report the placeholder address that
        /// `std.Io.Threaded` gives any non-IP peer.
        const unix_placeholder_address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

        fn backendFromUserdata(userdata: ?*anyopaque) *Backend {
            return @ptrCast(@alignCast(userdata.?));
        }

        /// Deliver an armed cancellation request at a net cancellation point.
        fn takeCancel(backend: *Backend) Io.Cancelable!void {
            const runtime = backend.task_runtime orelse return;
            if (runtime.takeCancelRequest()) return error.Canceled;
        }

        fn connectTimeoutDeadlineNs(
            backend: *Backend,
            timeout: Io.Timeout,
        ) error{OptionUnsupported}!?u64 {
            if (timeout != .none and !simulatedClockSupported(clocks_module.baseClock(timeout))) return error.OptionUnsupported;
            const timestamp = switch (timeout) {
                .none => return null,
                .duration => |duration| blk: {
                    if (!simulatedClockSupported(duration.clock)) return error.OptionUnsupported;
                    break :blk Io.Timestamp.fromNanoseconds(
                        std.math.add(
                            i96,
                            @intCast(backend.world.now()),
                            duration.raw.nanoseconds,
                        ) catch std.math.maxInt(i96),
                    );
                },
                .deadline => |deadline| blk: {
                    if (!simulatedClockSupported(deadline.clock)) return error.OptionUnsupported;
                    break :blk deadline.raw;
                },
            };
            if (timestamp.nanoseconds <= 0) return 0;
            return std.math.cast(u64, timestamp.nanoseconds) orelse std.math.maxInt(u64);
        }

        fn simulatedClockSupported(clock: Io.Clock) bool {
            return switch (clock) {
                .real, .awake, .boot => true,
                .cpu_process, .cpu_thread => false,
            };
        }

        /// Bytes in a writev-style payload: the header, each data slice, and
        /// `splat` repetitions of the final slice.
        fn writevPayloadLen(header: []const u8, data: []const []const u8, splat: usize) usize {
            var total = header.len;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |bytes| total += bytes.len;
                total += data[data.len - 1].len * splat;
            }
            return total;
        }

        /// Append the first `limit` bytes of a writev-style payload to `list`.
        fn appendWritevPrefix(
            backend: *Backend,
            list: *std.ArrayList(u8),
            header: []const u8,
            data: []const []const u8,
            splat: usize,
            limit: usize,
        ) error{SystemResources}!void {
            list.ensureUnusedCapacity(backend.allocator, limit) catch return error.SystemResources;
            var left = limit;
            const take = struct {
                fn take(out: *std.ArrayList(u8), bytes: []const u8, remaining: *usize) void {
                    const size = @min(bytes.len, remaining.*);
                    out.appendSliceAssumeCapacity(bytes[0..size]);
                    remaining.* -= size;
                }
            }.take;
            take(list, header, &left);
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |bytes| take(list, bytes, &left);
                var repeat: usize = 0;
                while (repeat < splat and left > 0) : (repeat += 1) take(list, data[data.len - 1], &left);
            }
        }

        /// Append a writev-style payload to `list`: the header, then each data
        /// slice, then `splat` repetitions of the final slice. Mirrors std.Io's
        /// scatter/splat write encoding.
        fn appendWritevPayload(
            backend: *Backend,
            list: *std.ArrayList(u8),
            header: []const u8,
            data: []const []const u8,
            splat: usize,
        ) error{SystemResources}!void {
            list.appendSlice(backend.allocator, header) catch return error.SystemResources;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |bytes| {
                    list.appendSlice(backend.allocator, bytes) catch return error.SystemResources;
                }
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    list.appendSlice(backend.allocator, pattern) catch return error.SystemResources;
                }
            }
        }

        pub fn simNetListenIp(
            userdata: ?*anyopaque,
            address: *const Io.net.IpAddress,
            options: Io.net.IpAddress.ListenOptions,
        ) Io.net.IpAddress.ListenError!Io.net.Socket {
            if (options.mode != .stream) return error.SocketModeUnsupported;
            if (options.protocol != .tcp) return error.ProtocolUnsupportedBySystem;

            const backend = backendFromUserdata(userdata);
            if (backend.tcpEngine()) |engine| return tcp_ops.listen(backend, engine, address, options);
            try takeCancel(backend);
            if (!backend.processIsAlive()) return error.NetworkDown;
            // Port 0 asks for an ephemeral port, per POSIX bind semantics;
            // the assigned port is surfaced through the returned socket's
            // address so callers can connect to it.
            var bound_address = address.*;
            if (bound_address.getPort() == 0) {
                bound_address.setPort(try backend.allocateEphemeralPort(&bound_address));
            } else if (backend.findConflictingListenerRef(&bound_address) != null) {
                return error.AddressInUse;
            }

            const listener = backend.allocator.create(Backend.ListenerState) catch return error.SystemResources;
            errdefer backend.allocator.destroy(listener);
            listener.* = .{
                .address = bound_address,
                .backlog = options.kernel_backlog,
            };
            errdefer listener.pending.deinit(backend.allocator);

            const handle = backend.createHandle(.{ .listener = listener }) catch return error.SystemResources;
            errdefer _ = backend.resources.handles.pop();
            backend.registerListener(handle, bound_address) catch return error.SystemResources;
            return .{
                .handle = handle,
                .address = bound_address,
            };
        }

        /// Deterministic host-name lookup for address literals only.
        ///
        /// Resolves IPv4/IPv6 literals and RFC 6761 `localhost` names
        /// without consulting any host state; real DNS, `/etc/hosts`, and
        /// search domains are host behavior and stay explicitly
        /// unsupported (`error.UnknownHostName`). The result protocol
        /// mirrors `std.Io.Threaded.netLookup`: push `.address` results
        /// (plus `.canonical_name` when a buffer is supplied), then close
        /// the queue.
        pub fn simNetLookup(
            userdata: ?*anyopaque,
            host_name: Io.net.HostName,
            resolved: *Io.Queue(Io.net.HostName.LookupResult),
            options: Io.net.HostName.LookupOptions,
        ) Io.net.HostName.LookupError!void {
            const backend = backendFromUserdata(userdata);
            const backend_io = backend.io();
            defer resolved.close(backend_io);
            if (!backend.processIsAlive()) return error.NetworkDown;
            lookupLiterals(backend, backend_io, host_name, resolved, options) catch |err| switch (err) {
                error.Closed => unreachable, // `resolved` must not be closed until lookup returns
                else => |other| return other,
            };
        }

        const LookupPutError = Io.net.HostName.LookupError || error{Closed};

        fn lookupLiterals(
            backend: *Backend,
            backend_io: Io,
            host_name: Io.net.HostName,
            resolved: *Io.Queue(Io.net.HostName.LookupResult),
            options: Io.net.HostName.LookupOptions,
        ) LookupPutError!void {
            const name = host_name.bytes;

            if (Io.net.IpAddress.parseIp6(name, options.port)) |address| {
                if (options.family == .ip4) return error.UnknownHostName;
                try putLiteral(backend, backend_io, resolved, options, address, name);
                return;
            } else |_| {}

            if (Io.net.IpAddress.parseIp4(name, options.port)) |address| {
                if (options.family == .ip6) return error.UnknownHostName;
                try putLiteral(backend, backend_io, resolved, options, address, name);
                return;
            } else |_| {}

            // RFC 6761 Section 6.3.3: `localhost` names resolve to loopback
            // without consulting DNS. IPv6 loopback goes first, matching
            // the host resolver's ordering; a v6 connect attempt finds no
            // simulated listener and fails cleanly while v4 wins.
            const suffix = if (name.len > 0 and name[name.len - 1] == '.') "localhost." else "localhost";
            if (std.mem.endsWith(u8, name, suffix) and
                (name.len == suffix.len or name[name.len - suffix.len] == '.'))
            {
                var results: [3]Io.net.HostName.LookupResult = undefined;
                var count: usize = 0;
                if (options.family != .ip4) {
                    results[count] = .{ .address = .{ .ip6 = .loopback(options.port) } };
                    count += 1;
                }
                if (options.family != .ip6) {
                    results[count] = .{ .address = .{ .ip4 = .loopback(options.port) } };
                    count += 1;
                }
                if (copyCanonicalName(options.canonical_name_buffer, "localhost")) |canonical| {
                    results[count] = .{ .canonical_name = canonical };
                    count += 1;
                }
                backend.world.record(
                    "io.net.lookup host={s} port={} results={}",
                    .{ name, options.port, count },
                ) catch return error.NameServerFailure;
                try resolved.putAll(backend_io, results[0..count]);
                return;
            }

            if (backend.tcpEngine()) |engine| {
                if (engine.resolveName(name)) |node| {
                    var results: [3]Io.net.HostName.LookupResult = undefined;
                    var count: usize = 0;
                    // IPv4 first: RFC 6724 ranks IPv4 above ULA `fd00::/8`.
                    if (options.family != .ip6) {
                        results[count] = .{ .address = network_module.AnyNetworkControl.hostIp4(node, options.port) };
                        count += 1;
                    }
                    if (options.family != .ip4) {
                        results[count] = .{ .address = network_module.AnyNetworkControl.hostIp6(node, options.port) };
                        count += 1;
                    }
                    if (copyCanonicalName(options.canonical_name_buffer, name)) |canonical| {
                        results[count] = .{ .canonical_name = canonical };
                        count += 1;
                    }
                    backend.world.record(
                        "io.net.lookup host={s} port={} results={} node={}",
                        .{ name, options.port, count, node },
                    ) catch return error.NameServerFailure;
                    try resolved.putAll(backend_io, results[0..count]);
                    return;
                }
            }

            return error.UnknownHostName;
        }

        fn putLiteral(
            backend: *Backend,
            backend_io: Io,
            resolved: *Io.Queue(Io.net.HostName.LookupResult),
            options: Io.net.HostName.LookupOptions,
            address: Io.net.IpAddress,
            name: []const u8,
        ) LookupPutError!void {
            backend.world.record(
                "io.net.lookup host={s} port={} results=1",
                .{ name, options.port },
            ) catch return error.NameServerFailure;
            if (copyCanonicalName(options.canonical_name_buffer, name)) |canonical| {
                try resolved.putAll(backend_io, &.{
                    .{ .address = address },
                    .{ .canonical_name = canonical },
                });
            } else {
                try resolved.putOne(backend_io, .{ .address = address });
            }
        }

        fn copyCanonicalName(buffer: ?*[Io.net.HostName.max_len]u8, name: []const u8) ?Io.net.HostName {
            const destination_buffer = buffer orelse return null;
            const destination = destination_buffer[0..name.len];
            @memcpy(destination, name);
            return .{ .bytes = destination };
        }

        pub fn simNetConnectIp(
            userdata: ?*anyopaque,
            address: *const Io.net.IpAddress,
            options: Io.net.IpAddress.ConnectOptions,
        ) Io.net.IpAddress.ConnectError!Io.net.Socket {
            if (options.mode == .dgram) {
                // A host connects datagram sockets; the simulator does not.
                backendFromUserdata(userdata).unmodeled("net_connect_datagram");
                return error.SocketModeUnsupported;
            }
            if (options.mode != .stream) return error.SocketModeUnsupported;
            if (options.protocol) |protocol| {
                if (protocol != .tcp) return error.ProtocolUnsupportedBySystem;
            }

            const backend = backendFromUserdata(userdata);
            if (backend.tcpEngine()) |engine| return tcp_ops.connect(backend, engine, address, options);
            try takeCancel(backend);
            if (!backend.processIsAlive()) return error.NetworkDown;
            if (try connectTimeoutDeadlineNs(backend, options.timeout)) |single_clock_ns| {
                var deadline: clocks_module.Deadline = undefined;
                backend.armDeadline(&deadline, options.timeout, single_clock_ns);
                defer backend.disarmDeadline(&deadline);
                if (deadline.trueNs() <= backend.world.now()) return error.Timeout;
            }

            const listener_ref = backend.findOpenListenerRef(address) orelse return error.ConnectionRefused;
            const listener_backend = listener_ref.backend;
            const listener_handle = listener_ref.handle;
            const listener = listener_ref.state;
            if (listener.pending.items.len >= listener.backlog) return error.ConnectionRefused;

            const client = backend.allocator.create(Backend.ConnectionState) catch return error.SystemResources;
            errdefer backend.allocator.destroy(client);
            var client_address = address.*;
            client_address.setPort(
                backend.allocateEphemeralPort(&client_address) catch return error.AddressUnavailable,
            );
            client.* = .{ .address = address.* };
            errdefer client.inbox.deinit(backend.allocator);

            const server = listener_backend.allocator.create(Backend.ConnectionState) catch return error.SystemResources;
            errdefer listener_backend.allocator.destroy(server);
            server.* = .{ .address = client_address };
            errdefer server.inbox.deinit(listener_backend.allocator);

            const client_handle = backend.createHandle(.{ .connection = client }) catch return error.SystemResources;
            errdefer _ = backend.resources.handles.pop();
            const server_handle = listener_backend.createHandle(.{ .connection = server }) catch return error.SystemResources;
            errdefer _ = listener_backend.resources.handles.pop();

            client.peer = .{ .backend = listener_backend, .handle = server_handle };
            server.peer = .{ .backend = backend, .handle = client_handle };

            listener.pending.append(listener_backend.allocator, server_handle) catch return error.SystemResources;
            // A failed record must unpublish the handle, or accept would
            // hand out a socket whose state the errdefers destroyed. The
            // pop is safe because no suspension point sits between the
            // append and the record, so the entry is still last; recording
            // after the append keeps a failed connect out of the trace.
            errdefer _ = listener.pending.pop();
            backend.world.record(
                "io.net.connect handle={} port={}",
                .{ client_handle, address.getPort() },
            ) catch return error.SystemResources;
            listener_backend.wakeListener(listener_handle, 1);
            return .{
                .handle = client_handle,
                .address = address.*,
            };
        }

        pub fn simNetAccept(
            userdata: ?*anyopaque,
            server: SocketHandle,
            options: Io.net.Server.AcceptOptions,
        ) Io.net.Server.AcceptError!Io.net.Socket {
            _ = options;

            const backend = backendFromUserdata(userdata);
            const unix = if (backend.listener(server)) |state| state.unix != null else false;
            if (!unix) if (backend.tcpEngine()) |engine| return tcp_ops.accept(backend, engine, server);
            try takeCancel(backend);
            const state = backend.listener(server) orelse return error.SocketNotListening;
            if (state.closed) return error.SocketNotListening;
            while (state.pending.items.len == 0) {
                const wait_set = backend.futex_wait_set orelse return error.WouldBlock;
                state.waiters += 1;
                const wait_result = wait_set.blockUntilCancelable(backend.listenerWaitKey(server), null);
                state.waiters -= 1;
                switch (wait_result) {
                    .woken => {},
                    .timed_out => unreachable,
                    .canceled, .failed => {
                        // The listener may have been closed between the
                        // cancel unpark and this task resuming; a closed
                        // handle with no remaining waiters must still retire.
                        if (state.closed) backend.retireClosedNetHandleIfIdle(server);
                        return error.Canceled;
                    },
                }
                if (state.closed) {
                    backend.retireClosedNetHandleIfIdle(server);
                    return error.SocketNotListening;
                }
            }

            const handle = state.pending.orderedRemove(0);
            return .{
                .handle = handle,
                .address = (backend.connection(handle) orelse return error.SocketNotListening).address,
            };
        }

        pub fn simNetRead(userdata: ?*anyopaque, src: SocketHandle, data: [][]u8) Io.net.Stream.Reader.Error!usize {
            const backend = backendFromUserdata(userdata);
            try takeCancel(backend);
            const connection = backend.connection(src) orelse return error.SocketUnconnected;
            if (connection.closed) {
                backend.retireClosedNetHandleIfIdle(src);
                return error.SocketUnconnected;
            }
            if (connection.tcp != null) {
                return tcp_ops.read(backend, backend.tcpEngine().?, src, connection, data, null) catch |err| switch (err) {
                    error.Timeout => unreachable,
                    else => |other| other,
                };
            }
            if (connection.read_shutdown) return 0;
            while (connection.inbox.items.len == 0) {
                if (connection.read_error) |err| {
                    connection.read_error = null;
                    return err;
                }
                if (connection.read_failed) return 0;
                if (peerFinished(connection)) return 0;
                const wait_set = backend.futex_wait_set orelse return error.ConnectionTimedOut;
                connection.waiters += 1;
                const wait_result = wait_set.blockUntilCancelable(backend.connectionWaitKey(src), null);
                connection.waiters -= 1;
                switch (wait_result) {
                    .woken => {},
                    .timed_out => {},
                    .canceled, .failed => {
                        // Same closed-while-canceled race as the accept park:
                        // never skip retiring a closed idle handle.
                        if (connection.closed) backend.retireClosedNetHandleIfIdle(src);
                        return error.Canceled;
                    },
                }
                if (connection.closed) {
                    backend.retireClosedNetHandleIfIdle(src);
                    return error.SocketUnconnected;
                }
                // A local `shutdown(.recv)` while parked ends the read.
                if (connection.read_shutdown) return 0;
            }

            var total_read: usize = 0;
            for (data) |buffer| {
                if (buffer.len == 0) continue;
                const read_count = @min(buffer.len, connection.inbox.items.len - total_read);
                @memcpy(buffer[0..read_count], connection.inbox.items[total_read..][0..read_count]);
                total_read += read_count;
                if (total_read == connection.inbox.items.len) break;
            }

            connection.inbox.replaceRangeAssumeCapacity(0, total_read, &.{});
            if (connection.unix) {
                // Readers and the peer's writers share wait keys, so wake
                // all of them: this side's other readers for what is left,
                // and the peer's writers for the room this read made.
                if (connection.inbox.items.len > 0 and connection.waiters > 0)
                    backend.wakeConnection(src, std.math.maxInt(usize));
                if (connection.peer) |peer| {
                    peer.backend.wakeConnection(peer.handle, std.math.maxInt(usize));
                    peer.backend.wakeBatchWaiters(@intCast(peer.handle));
                }
                return total_read;
            }
            // A write wakes one reader. Hand what this read left to the next.
            if (connection.inbox.items.len > 0 and connection.waiters > 0) backend.wakeConnection(src, 1);
            return total_read;
        }

        pub fn simNetWrite(
            userdata: ?*anyopaque,
            dest: SocketHandle,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
        ) Io.net.Stream.Writer.Error!usize {
            const backend = backendFromUserdata(userdata);
            try takeCancel(backend);
            const connection = backend.connection(dest) orelse return error.SocketUnconnected;
            if (connection.tcp != null) {
                if (connection.closed) return error.SocketUnconnected;
                return tcp_ops.write(backend, backend.tcpEngine().?, dest, connection, header, data, splat, null) catch |err| switch (err) {
                    error.Timeout => unreachable,
                    else => |other| other,
                };
            }
            if (connection.unix) return writeUnix(backend, dest, header, data, splat);
            if (connection.closed or connection.write_shutdown) return error.SocketUnconnected;
            const peer_ref = connection.peer orelse return error.SocketUnconnected;
            const peer = peer_ref.backend.connection(peer_ref.handle) orelse return error.ConnectionResetByPeer;
            if (peer.closed) return error.ConnectionResetByPeer;

            const start_len = peer.inbox.items.len;
            errdefer peer.inbox.shrinkRetainingCapacity(start_len);

            try appendWritevPayload(peer_ref.backend, &peer.inbox, header, data, splat);
            peer_ref.backend.wakeConnection(peer_ref.handle, 1);
            return peer.inbox.items.len - start_len;
        }

        /// Whether a Unix write on `connection` completes without waiting:
        /// the peer's buffer has room, or the write fails.
        pub fn unixWriteReady(backend: *Backend, connection: *const Backend.ConnectionState) bool {
            if (connection.closed or connection.write_shutdown) return true;
            const peer_ref = connection.peer orelse return true;
            const peer = peer_ref.backend.connection(peer_ref.handle) orelse return true;
            if (peer.closed or peer.read_shutdown) return true;
            return peer.inbox.items.len < backend.world.unix_stream_buffer_bytes;
        }

        /// A Unix write takes what fits in the peer's buffer and returns that
        /// count. With no room it waits until the reader drains bytes or
        /// either side closes. A write to a closed or read-shutdown peer
        /// fails with EPIPE, which `std.Io.Threaded` reports as
        /// `SocketUnconnected`.
        fn writeUnix(
            backend: *Backend,
            dest: SocketHandle,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
        ) Io.net.Stream.Writer.Error!usize {
            const total = writevPayloadLen(header, data, splat);
            while (true) {
                const connection = backend.connection(dest) orelse return error.SocketUnconnected;
                if (connection.closed) {
                    backend.retireClosedNetHandleIfIdle(dest);
                    return error.SocketUnconnected;
                }
                if (connection.write_shutdown) return error.SocketUnconnected;
                const peer_ref = connection.peer orelse return error.SocketUnconnected;
                const peer = peer_ref.backend.connection(peer_ref.handle) orelse return error.SocketUnconnected;
                if (peer.closed or peer.read_shutdown) return error.SocketUnconnected;
                if (total == 0) return 0;
                const space = backend.world.unix_stream_buffer_bytes -| peer.inbox.items.len;
                if (space > 0) {
                    const size = @min(space, total);
                    try appendWritevPrefix(peer_ref.backend, &peer.inbox, header, data, splat, size);
                    // The peer's own writers share its wait key; wake all.
                    peer_ref.backend.wakeConnection(peer_ref.handle, std.math.maxInt(usize));
                    peer_ref.backend.wakeBatchWaiters(@intCast(peer_ref.handle));
                    return size;
                }
                const wait_set = backend.futex_wait_set orelse return error.ConnectionTimedOut;
                connection.waiters += 1;
                const wait_result = wait_set.blockUntilCancelable(backend.connectionWaitKey(dest), null);
                connection.waiters -= 1;
                switch (wait_result) {
                    .woken, .timed_out => {},
                    .canceled, .failed => {
                        if (connection.closed) backend.retireClosedNetHandleIfIdle(dest);
                        return error.Canceled;
                    },
                }
            }
        }

        pub fn simNetClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
            const backend = backendFromUserdata(userdata);
            for (sockets) |socket| {
                if (!backend.releaseHandleHold(@intCast(socket.handle), false, backend.callerPid())) continue;
                backend.retireNetHandle(socket.handle);
            }
        }

        /// Shutdown is local-only in simulation: direction state changes
        /// immediately, without a FIN traversing the network model.
        pub fn simNetShutdown(userdata: ?*anyopaque, handle: SocketHandle, how: Io.net.ShutdownHow) Io.net.ShutdownError!void {
            const backend = backendFromUserdata(userdata);
            try takeCancel(backend);
            if (!backend.processIsAlive()) return error.NetworkDown;
            const connection = backend.connection(handle) orelse return error.SocketUnconnected;
            if (connection.closed) return error.SocketUnconnected;
            if (connection.tcp != null) return tcp_ops.shutdown(backend, backend.tcpEngine().?, handle, connection, how);
            backend.world.record(
                "io.net.shutdown handle={} how={s}",
                .{ handle, @tagName(how) },
            ) catch return error.SystemResources;
            switch (how) {
                .recv => connection.read_shutdown = true,
                .send => connection.write_shutdown = true,
                .both => {
                    connection.read_shutdown = true;
                    connection.write_shutdown = true;
                },
            }
            if (connection.read_shutdown) connection.inbox.clearRetainingCapacity();
            backend.wakeConnection(handle, std.math.maxInt(usize));
            if (connection.unix) backend.wakeBatchWaiters(@intCast(handle));
            if (connection.peer) |peer| {
                peer.backend.wakeConnection(peer.handle, std.math.maxInt(usize));
                if (connection.unix) peer.backend.wakeBatchWaiters(@intCast(peer.handle));
            }
        }

        /// Whether an in-memory connection's peer will send nothing more.
        pub fn peerFinished(connection: *const Backend.ConnectionState) bool {
            const peer_ref = connection.peer orelse return true;
            const peer = peer_ref.backend.connection(peer_ref.handle) orelse return true;
            return peer.closed or peer.write_shutdown;
        }

        /// Binds and listens on a Unix-domain stream socket. A pathname
        /// creates a socket file through the host's storage domain, so the
        /// file follows the disk's durability and crash model and stays
        /// after the listener closes, as a host's does, until it is
        /// unlinked. A name with a leading NUL binds in the host's abstract
        /// namespace, which keeps no file.
        pub fn simNetListenUnix(
            userdata: ?*anyopaque,
            address: *const Io.net.UnixAddress,
            options: Io.net.UnixAddress.ListenOptions,
        ) Io.net.UnixAddress.ListenError!SocketHandle {
            const backend = backendFromUserdata(userdata);
            try takeCancel(backend);
            if (!backend.processIsAlive()) return error.NetworkDown;
            if (address.path.len == 0) {
                // An empty address asks Linux to autobind an abstract name.
                backend.unmodeled("net_listen_unix_autobind");
                return error.AddressUnavailable;
            }
            const binding: Backend.UnixBinding = if (address.path[0] == 0) b: {
                const name = address.path[1..];
                if (backend.findUnixListener(.{ .abstract = @constCast(name) }) != null) return error.AddressInUse;
                break :b .{ .abstract = backend.allocator.dupe(u8, name) catch return error.SystemResources };
            } else .{ .path = try file_ops.bindSocketPath(backend, address.path) };
            errdefer switch (binding) {
                .abstract => |name| backend.allocator.free(name),
                .path => {},
            };
            // Binding can suspend on disk latency; a process killed meanwhile
            // gets no listener.
            if (!backend.processIsAlive()) return error.NetworkDown;

            const listener = backend.allocator.create(Backend.ListenerState) catch return error.SystemResources;
            errdefer backend.allocator.destroy(listener);
            listener.* = .{
                .address = unix_placeholder_address,
                .unix = binding,
                .backlog = options.kernel_backlog,
            };
            return backend.createHandle(.{ .listener = listener }) catch return error.SystemResources;
        }

        /// Connects to a Unix-domain listener on this host. A missing path
        /// is `FileNotFound`; a path whose file has no listener bound to it,
        /// a stale socket file included, is `ConnectionRefused`. A full
        /// backlog also refuses, as BSD and macOS do; Linux would block.
        pub fn simNetConnectUnix(
            userdata: ?*anyopaque,
            address: *const Io.net.UnixAddress,
        ) Io.net.UnixAddress.ConnectError!SocketHandle {
            const backend = backendFromUserdata(userdata);
            try takeCancel(backend);
            if (!backend.processIsAlive()) return error.NetworkDown;
            if (address.path.len == 0) {
                backend.unmodeled("net_connect_unix_autobind");
                return error.FileNotFound;
            }
            const target: Backend.UnixBinding = if (address.path[0] == 0)
                .{ .abstract = @constCast(address.path[1..]) }
            else
                .{ .path = try file_ops.socketPathTarget(backend, address.path) };
            if (!backend.processIsAlive()) return error.NetworkDown;
            const listener_ref = backend.findUnixListener(target) orelse return error.ConnectionRefused;
            const listener_handle = listener_ref.handle;
            const listener = listener_ref.state;
            if (listener.pending.items.len >= listener.backlog) return error.ConnectionRefused;

            const client = backend.allocator.create(Backend.ConnectionState) catch return error.SystemResources;
            errdefer backend.allocator.destroy(client);
            client.* = .{ .address = unix_placeholder_address, .unix = true };
            errdefer client.inbox.deinit(backend.allocator);

            const server = backend.allocator.create(Backend.ConnectionState) catch return error.SystemResources;
            errdefer backend.allocator.destroy(server);
            server.* = .{ .address = unix_placeholder_address, .unix = true };
            errdefer server.inbox.deinit(backend.allocator);

            const client_handle = backend.createHandle(.{ .connection = client }) catch return error.SystemResources;
            errdefer _ = backend.resources.handles.pop();
            const server_handle = backend.createHandle(.{ .connection = server }) catch return error.SystemResources;
            errdefer _ = backend.resources.handles.pop();

            client.peer = .{ .backend = backend, .handle = server_handle };
            server.peer = .{ .backend = backend, .handle = client_handle };

            listener.pending.append(backend.allocator, server_handle) catch return error.SystemResources;
            // As in `simNetConnectIp`: unpublish on a failed record.
            errdefer _ = listener.pending.pop();
            backend.world.recordFields("io.net.connect_unix", &.{
                traceField("handle", .{ .uint = @intCast(client_handle) }),
                if (address.path[0] == 0)
                    traceField("abstract", .{ .text = address.path[1..] })
                else
                    traceField("path", .{ .text = address.path }),
            }) catch return error.SystemResources;
            backend.wakeListener(listener_handle, 1);
            return client_handle;
        }
    };
}
