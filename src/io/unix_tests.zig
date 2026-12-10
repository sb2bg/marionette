//! Unix-domain stream sockets. The scenarios mirror Jig's simulated
//! Unix-socket checks (round trip, refusals, closed peer), which ran on a
//! TCP shim before Marionette modeled these sockets natively.

const std = @import("std");

const world_module = @import("../world.zig");
const World = world_module.World;
const Io = std.Io;
const fiber_supported = @import("../fiber.zig").supported;

fn read(io: Io, stream: Io.net.Stream, buffer: []u8) Io.net.Stream.Reader.Error!usize {
    var data = [_][]u8{buffer};
    return (try (try io.operate(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &data,
    } })).net_read).data_len;
}

fn write(io: Io, stream: Io.net.Stream, bytes: []const u8) Io.net.Stream.Writer.Error!usize {
    const data = [_][]const u8{bytes};
    return try (try io.operate(.{ .net_write = .{
        .socket_handle = stream.socket.handle,
        .data = &data,
    } })).net_write;
}

fn expectTrace(trace: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, trace, needle) == null) return error.TraceNeedleMissing;
}

fn expectRead(io: Io, stream: Io.net.Stream, expected: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const len = try read(io, stream, &buffer);
    try std.testing.expectEqualStrings(expected, buffer[0..len]);
}

test "unix: a round trip, then a stale socket file until it is unlinked" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C01, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "run");
    const address = try Io.net.UnixAddress.init("/run/app.sock");

    var server = try address.listen(io, .{});
    const client = try address.connect(io);
    const accepted = try server.accept(io);
    // Unix peers have no IP address; std reports a placeholder.
    try std.testing.expect(accepted.socket.address.eql(&.{ .ip4 = .loopback(0) }));

    try std.testing.expectEqual(@as(usize, 4), try write(io, client, "ping"));
    try expectRead(io, accepted, "ping");
    try std.testing.expectEqual(@as(usize, 4), try write(io, accepted, "pong"));
    try expectRead(io, client, "pong");
    try expectTrace(world.traceBytes(), "io.net.connect_unix handle=");

    // The socket file stats as a socket and cannot be opened.
    const stat = try cwd.statFile(io, "run/app.sock", .{});
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, stat.kind);
    try std.testing.expectError(error.NoDevice, cwd.openFile(io, "run/app.sock", .{}));
    {
        var run_dir = try cwd.openDir(io, "run", .{ .iterate = true });
        defer run_dir.close(io);
        var iterator = run_dir.iterate();
        const entry = (try iterator.next(io)).?;
        try std.testing.expectEqualStrings("app.sock", entry.name);
        try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, entry.kind);
    }

    accepted.close(io);
    client.close(io);
    server.deinit(io);
    try sim.control.checkResources();

    // Closing the listener leaves the file: connects are refused and a
    // second bind finds the address in use until the file is unlinked.
    try std.testing.expectError(error.ConnectionRefused, address.connect(io));
    try std.testing.expectError(error.AddressInUse, address.listen(io, .{}));
    try cwd.deleteFile(io, "run/app.sock");
    try std.testing.expectError(error.FileNotFound, address.connect(io));
    var again = try address.listen(io, .{});
    defer again.deinit(io);
    const second = try address.connect(io);
    defer second.close(io);
    const second_accepted = try again.accept(io);
    defer second_accepted.close(io);
}

test "unix: binds and connects fail as a host's do" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C02, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "dir");
    const plain = try cwd.createFile(io, "plain", .{});
    plain.close(io);

    const missing_parent = try Io.net.UnixAddress.init("absent/app.sock");
    try std.testing.expectError(error.FileNotFound, missing_parent.listen(io, .{}));
    try std.testing.expectError(error.FileNotFound, missing_parent.connect(io));
    const under_file = try Io.net.UnixAddress.init("plain/app.sock");
    try std.testing.expectError(error.NotDir, under_file.listen(io, .{}));
    try std.testing.expectError(error.NotDir, under_file.connect(io));

    // Anything already at the path is in use; nothing listens on it.
    const at_file = try Io.net.UnixAddress.init("plain");
    try std.testing.expectError(error.AddressInUse, at_file.listen(io, .{}));
    try std.testing.expectError(error.ConnectionRefused, at_file.connect(io));
    const at_dir = try Io.net.UnixAddress.init("dir");
    try std.testing.expectError(error.AddressInUse, at_dir.listen(io, .{}));
    try std.testing.expectError(error.ConnectionRefused, at_dir.connect(io));
    const missing = try Io.net.UnixAddress.init("dir/missing.sock");
    try std.testing.expectError(error.FileNotFound, missing.connect(io));

    // A listener follows its file, not its path: a file that replaced the
    // socket at the path refuses connections.
    const address = try Io.net.UnixAddress.init("dir/app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    try cwd.deleteFile(io, "dir/app.sock");
    const replacement = try cwd.createFile(io, "dir/app.sock", .{});
    replacement.close(io);
    try std.testing.expectError(error.ConnectionRefused, address.connect(io));

    // A full backlog refuses.
    try cwd.deleteFile(io, "dir/app.sock");
    const small = try Io.net.UnixAddress.init("dir/small.sock");
    var small_server = try small.listen(io, .{ .kernel_backlog = 1 });
    defer small_server.deinit(io);
    const queued = try small.connect(io);
    defer queued.close(io);
    try std.testing.expectError(error.ConnectionRefused, small.connect(io));
}

test "unix: a closed peer fails writes at once and resets on unread data" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C03, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    // A plain close: the reader drains to end of stream and the writer
    // gets EPIPE, which std reports as SocketUnconnected.
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    _ = try write(io, accepted, "bye");
    accepted.close(io);
    try expectRead(io, client, "bye");
    try expectRead(io, client, "");
    try std.testing.expectError(error.SocketUnconnected, write(io, client, "x"));

    // A close with unread data resets the peer's next read.
    const second = try address.connect(io);
    defer second.close(io);
    const second_accepted = try server.accept(io);
    _ = try write(io, second, "unread");
    second_accepted.close(io);
    var buffer: [8]u8 = undefined;
    try std.testing.expectError(error.ConnectionResetByPeer, read(io, second, &buffer));
    try std.testing.expectError(error.SocketUnconnected, write(io, second, "x"));

    // A peer that shut down its read side also fails writes.
    const third = try address.connect(io);
    defer third.close(io);
    const third_accepted = try server.accept(io);
    defer third_accepted.close(io);
    try third_accepted.shutdown(io, .recv);
    try std.testing.expectError(error.SocketUnconnected, write(io, third, "x"));
    try third.shutdown(io, .send);
    try expectRead(io, third_accepted, "");
}

test "unix: abstract names bind per host and leave no file" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C04, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("\x00marionette");

    var server = try address.listen(io, .{});
    try std.testing.expectError(error.AddressInUse, address.listen(io, .{}));
    const client = try address.connect(io);
    const accepted = try server.accept(io);
    _ = try write(io, client, "hi");
    try expectRead(io, accepted, "hi");
    try expectTrace(world.traceBytes(), "abstract=marionette");
    accepted.close(io);
    client.close(io);

    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var iterator = root.iterate();
    try std.testing.expectEqual(null, try iterator.next(io));

    // The name frees with its listener.
    server.deinit(io);
    try std.testing.expectError(error.ConnectionRefused, address.connect(io));
    var again = try address.listen(io, .{});
    again.deinit(io);
}

test "unix: hosts sharing storage cannot connect through a socket file" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C05, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .storage = .shared, .nodes = 2 } });
    const io = (try sim.envForNode(0)).io();
    const other_io = (try sim.envForNode(1)).io();
    const address = try Io.net.UnixAddress.init("shared.sock");

    // With a network configured, Unix streams still stay off the engine.
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    defer accepted.close(io);
    _ = try write(io, client, "local");
    try expectRead(io, accepted, "local");

    // The other host sees the file but no listener: sockets do not cross
    // kernels even when a disk is shared.
    const stat = try Io.Dir.cwd().statFile(other_io, "shared.sock", .{});
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, stat.kind);
    try std.testing.expectError(error.ConnectionRefused, address.connect(other_io));
}

test "unix: process kill closes sockets and leaves the socket file" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C06, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 } });
    const io = (try sim.envForNode(1)).io();
    const address = try Io.net.UnixAddress.init("app.sock");
    _ = try address.listen(io, .{});
    _ = try address.connect(io);
    const backend = try world_module.internal.ioRuntime(sim).backendForNode(1);
    try std.testing.expectEqual(@as(usize, 3), backend.resources.handles.items.len);

    try sim.control.process.kill(1);
    try std.testing.expectEqual(@as(usize, 0), backend.resources.handles.items.len);
    try sim.control.process.restart(1);
    try std.testing.expectError(error.ConnectionRefused, address.connect(io));
    try std.testing.expectError(error.AddressInUse, address.listen(io, .{}));
}

test "unix: a socket file follows the disk's crash model" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C07, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 1 } });
    const io = sim.env.io();
    const backend = try world_module.internal.ioRuntime(sim).backendForNode(0);

    // A crash that loses unsynced namespace changes loses the socket file;
    // the listener goes with the process either way.
    const lost = try Io.net.UnixAddress.init("lost.sock");
    _ = try lost.listen(io, .{});
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    try std.testing.expectEqual(@as(usize, 0), backend.resources.handles.items.len);
    try sim.control.process.restart(0);
    try std.testing.expectError(error.FileNotFound, lost.connect(io));
    var relisten = try lost.listen(io, .{});
    relisten.deinit(io);

    // A crash that keeps the file leaves a stale socket.
    const kept = try Io.net.UnixAddress.init("kept.sock");
    _ = try kept.listen(io, .{});
    try sim.control.disk.crashWith(.clean);
    try sim.control.disk.restart();
    try sim.control.process.restart(0);
    const stat = try Io.Dir.cwd().statFile(io, "kept.sock", .{});
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, stat.kind);
    try std.testing.expectError(error.ConnectionRefused, kept.connect(io));
    try std.testing.expectError(error.AddressInUse, kept.listen(io, .{}));
}

test "unix: a socket kept by a crash is a socket at its path again" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0A, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 1 } });
    const io = sim.env.io();
    const cwd = Io.Dir.cwd();

    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    const bound = try cwd.statFile(io, "app.sock", .{});
    const root = try cwd.openFile(io, ".", .{ .allow_directory = true });
    try root.sync(io);
    root.close(io);
    server.deinit(io);

    // An unsynced replacement by a regular file is lost with the crash, and
    // the socket's inode returns to the path.
    try cwd.deleteFile(io, "app.sock");
    const replacement = try cwd.createFile(io, "app.sock", .{});
    replacement.close(io);
    try std.testing.expectEqual(Io.File.Kind.file, (try cwd.statFile(io, "app.sock", .{})).kind);
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    try sim.control.process.restart(0);
    const recovered = try cwd.statFile(io, "app.sock", .{});
    try std.testing.expectEqual(bound.inode, recovered.inode);
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, recovered.kind);
    try std.testing.expectError(error.NoDevice, cwd.openFile(io, "app.sock", .{}));
}

test "unix: a local receive shutdown ends a blocked read" {
    if (!fiber_supported) return error.SkipZigTest;

    const Reader = struct {
        io: Io,
        stream: Io.net.Stream,
        len: ?usize = null,

        fn run(self: *@This()) void {
            var buffer: [8]u8 = undefined;
            self.len = read(self.io, self.stream, &buffer) catch @panic("read failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0B, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    var reader: Reader = .{ .io = io, .stream = accepted };
    var future = try Io.concurrent(io, Reader.run, .{&reader});
    try io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expectEqual(null, reader.len);
    // The peer stays open and idle; only the local shutdown ends the read.
    try accepted.shutdown(io, .recv);
    future.await(io);
    try std.testing.expectEqual(@as(?usize, 0), reader.len);
}

test "unix: a batch read wakes when the peer writes" {
    if (!fiber_supported) return error.SkipZigTest;

    const Writer = struct {
        io: Io,
        stream: Io.net.Stream,

        fn run(self: *@This()) void {
            self.io.sleep(.fromMilliseconds(1), .awake) catch return;
            _ = write(self.io, self.stream, "late") catch @panic("write failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C08, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    var writer: Writer = .{ .io = io, .stream = client };
    var future = try Io.concurrent(io, Writer.run, .{&writer});
    defer future.await(io);

    var buffer: [8]u8 = undefined;
    var data = [_][]u8{&buffer};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    _ = batch.add(.{ .net_read = .{ .socket_handle = accepted.socket.handle, .data = &data } });
    try batch.awaitConcurrent(io, .none);
    const completion = batch.next().?;
    const result = try completion.result.net_read;
    try std.testing.expectEqualStrings("late", buffer[0..result.data_len]);
}

test "unix: a leaked listener reports its socket path" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C09, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("leaky.sock");
    var server = try address.listen(io, .{});
    try std.testing.expectError(error.ResourceLeak, sim.control.checkResources());
    try expectTrace(world.traceBytes(), "kind=listener handle=");
    try expectTrace(world.traceBytes(), "path=leaky.sock");
    server.deinit(io);
    try sim.control.checkResources();
}

test "unix: one write wakes every reader its bytes satisfy" {
    if (!fiber_supported) return error.SkipZigTest;

    const Reader = struct {
        io: Io,
        stream: Io.net.Stream,
        len: ?usize = null,

        fn run(self: *@This()) void {
            var buffer: [1]u8 = undefined;
            self.len = read(self.io, self.stream, &buffer) catch @panic("read failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0C, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    var readers = [_]Reader{ .{ .io = io, .stream = accepted }, .{ .io = io, .stream = accepted } };
    var first = try Io.concurrent(io, Reader.run, .{&readers[0]});
    var second = try Io.concurrent(io, Reader.run, .{&readers[1]});
    try io.sleep(.fromMilliseconds(10), .awake);
    _ = try write(io, client, "ab");
    try io.sleep(.fromMilliseconds(10), .awake);
    // The second byte used to wait, buffered, until something else woke it.
    try std.testing.expectEqual(@as(?usize, 1), readers[0].len);
    try std.testing.expectEqual(@as(?usize, 1), readers[1].len);
    // Releases a reader the bug left parked, so the test fails cleanly.
    try accepted.shutdown(io, .recv);
    first.await(io);
    second.await(io);
}

const PendingWrite = struct {
    io: Io,
    stream: Io.net.Stream,
    bytes: []const u8,
    result: ?(Io.net.Stream.Writer.Error!usize) = null,

    fn run(self: *@This()) void {
        self.result = write(self.io, self.stream, self.bytes);
    }
};

const PendingRead = struct {
    io: Io,
    stream: Io.net.Stream,
    buffer: [16]u8 = undefined,
    len: ?usize = null,

    fn run(self: *@This()) void {
        self.len = read(self.io, self.stream, &self.buffer) catch @panic("read failed");
    }
};

const Pair = struct {
    server: Io.net.Server,
    client: Io.net.Stream,
    accepted: Io.net.Stream,

    fn open(io: Io) !Pair {
        const address = try Io.net.UnixAddress.init("app.sock");
        var server = try address.listen(io, .{});
        errdefer server.deinit(io);
        const client = try address.connect(io);
        errdefer client.close(io);
        return .{ .server = server, .client = client, .accepted = try server.accept(io) };
    }

    fn close(self: *Pair, io: Io) void {
        self.accepted.close(io);
        self.client.close(io);
        self.server.deinit(io);
    }
};

test "unix: a write takes what fits, then waits for the reader to make room" {
    if (!fiber_supported) return error.SkipZigTest;

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0D, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .unix_stream_buffer_bytes = 8 });
    const io = sim.env.io();
    var pair = try Pair.open(io);
    defer pair.close(io);

    // A write larger than the buffer returns the bytes that fit.
    try std.testing.expectEqual(@as(usize, 8), try write(io, pair.client, "0123456789"));

    var writer: PendingWrite = .{ .io = io, .stream = pair.client, .bytes = "more" };
    var future = try Io.concurrent(io, PendingWrite.run, .{&writer});
    try io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expectEqual(null, writer.result);

    // Reading makes room, and the waiting write takes it.
    var buffer: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try read(io, pair.accepted, &buffer));
    future.await(io);
    try std.testing.expectEqual(@as(usize, 3), try writer.result.?);
    var rest: [16]u8 = undefined;
    const len = try read(io, pair.accepted, &rest);
    try std.testing.expectEqualStrings("34567mor", rest[0..len]);
}

test "unix: a writer waiting for room does not take its socket's reader's wake" {
    if (!fiber_supported) return error.SkipZigTest;

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0E, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .unix_stream_buffer_bytes = 4 });
    const io = sim.env.io();
    var pair = try Pair.open(io);
    defer pair.close(io);

    // Fill the client's buffer so a write from the accepted side waits on
    // the accepted socket, where its reader waits too.
    try std.testing.expectEqual(@as(usize, 4), try write(io, pair.accepted, "full"));
    var writer: PendingWrite = .{ .io = io, .stream = pair.accepted, .bytes = "x" };
    var reader: PendingRead = .{ .io = io, .stream = pair.accepted };
    var write_future = try Io.concurrent(io, PendingWrite.run, .{&writer});
    var read_future = try Io.concurrent(io, PendingRead.run, .{&reader});
    try io.sleep(.fromMilliseconds(10), .awake);

    _ = try write(io, pair.client, "hi");
    try io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expectEqual(@as(?usize, 2), reader.len);
    try std.testing.expectEqual(null, writer.result);
    read_future.await(io);

    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try read(io, pair.client, &buffer));
    write_future.await(io);
    try std.testing.expectEqual(@as(usize, 1), try writer.result.?);
}

test "unix: a writer waiting for room fails when the peer closes" {
    if (!fiber_supported) return error.SkipZigTest;

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C0F, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .unix_stream_buffer_bytes = 4 });
    const io = sim.env.io();
    const address = try Io.net.UnixAddress.init("app.sock");
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);

    _ = try write(io, client, "full");
    var writer: PendingWrite = .{ .io = io, .stream = client, .bytes = "x" };
    var future = try Io.concurrent(io, PendingWrite.run, .{&writer});
    try io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expectEqual(null, writer.result);
    accepted.close(io);
    future.await(io);
    try std.testing.expectError(error.SocketUnconnected, writer.result.?);
}

test "unix: a batch write waits for room" {
    if (!fiber_supported) return error.SkipZigTest;

    const Drainer = struct {
        io: Io,
        stream: Io.net.Stream,

        fn run(self: *@This()) void {
            self.io.sleep(.fromMilliseconds(1), .awake) catch return;
            var buffer: [2]u8 = undefined;
            _ = read(self.io, self.stream, &buffer) catch @panic("read failed");
        }
    };

    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C10, .tick_ns = 10 });
    defer world.deinit();
    const sim = try world.simulate(.{ .unix_stream_buffer_bytes = 4 });
    const io = sim.env.io();
    var pair = try Pair.open(io);
    defer pair.close(io);

    _ = try write(io, pair.client, "full");
    var drainer: Drainer = .{ .io = io, .stream = pair.accepted };
    var future = try Io.concurrent(io, Drainer.run, .{&drainer});
    defer future.await(io);

    const data = [_][]const u8{"xyz"};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    _ = batch.add(.{ .net_write = .{ .socket_handle = pair.client.socket.handle, .data = &data } });
    try batch.awaitConcurrent(io, .none);
    const completion = batch.next().?;
    try std.testing.expectEqual(@as(usize, 2), try completion.result.net_write);
}

test "unix: a zero stream buffer is rejected" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5C11, .tick_ns = 10 });
    defer world.deinit();
    try std.testing.expectError(error.InvalidUnixStreamBuffer, world.simulate(.{ .unix_stream_buffer_bytes = 0 }));
}
