//! Simulated pipes for child process stdio.
//!
//! A pipe has a read end and a write end, each a file handle in the backend's
//! handle table. A read waits until bytes arrive or the write end closes, and
//! then returns `EndOfStream`. A write waits while the pipe is full and fails
//! with `BrokenPipe` once the read end closes.

const std = @import("std");
const Io = std.Io;

const futex_module = @import("futex.zig");

pub const capacity = 64 * 1024;

pub const Side = enum { read, write };

/// Where bytes written to the write end go.
pub const Sink = enum {
    /// The read end receives them.
    reader,
    /// They are discarded, as `/dev/null` does.
    discard,
    /// They are appended to the backend's inherited output.
    inherited,
};

/// The child process whose stdio a pipe carries.
pub const Owner = struct {
    /// Wide enough for the process ID type of any host.
    pid: i64,
    /// The program's name. It outlives the simulation.
    program: []const u8,
};

pub const Pipe = struct {
    buffer: std.ArrayList(u8) = .empty,
    owner: Owner,
    sink: Sink,
    read_open: bool,
    write_open: bool,
    read_handle: ?Io.File.Handle = null,
    write_handle: ?Io.File.Handle = null,
    /// Ends still in the handle table. The pipe is freed with its last end.
    ends: u2 = 0,
};

/// A pipe end. Tasks waiting on it are tracked by the backend (`PipeWait`),
/// so an end closed by a node stop outlives its handle until every caller
/// that survived the stop has stopped waiting.
pub const End = struct {
    pipe: *Pipe,
    side: Side,
    closed: bool = false,
};

/// Whether a read on `end` completes without waiting: bytes are buffered,
/// the write end has closed, or the read fails.
pub fn readReady(end: *const End) bool {
    if (end.closed or end.side != .read) return true;
    return end.pipe.buffer.items.len > 0 or !end.pipe.write_open;
}

/// Whether a write on `end` completes without waiting: the pipe has room,
/// its read end has closed, its bytes go nowhere, or the write fails.
pub fn writeReady(end: *const End) bool {
    if (end.closed or end.side != .write) return true;
    if (end.pipe.sink != .reader) return true;
    return !end.pipe.read_open or end.pipe.buffer.items.len < capacity;
}

/// Pipe ends share the handle space with sockets, so handle-keyed waits on
/// them never collide with socket waits.
pub fn waitKey(handle: Io.File.Handle) usize {
    return futex_module.waitKey(.connection, @intCast(handle));
}

pub fn Ops(comptime Backend: type) type {
    return struct {
        /// Creates a pipe and returns the handles of its ends. A side that is
        /// not `open` starts closed and gets no handle.
        pub fn create(
            backend: *Backend,
            owner: Owner,
            sink: Sink,
            read_open: bool,
            write_open: bool,
        ) std.mem.Allocator.Error!struct { read: ?Io.File, write: ?Io.File } {
            std.debug.assert(read_open or write_open);
            const pipe = try backend.allocator.create(Pipe);
            pipe.* = .{ .owner = owner, .sink = sink, .read_open = read_open, .write_open = write_open };
            var reader: ?Io.File = null;
            if (read_open) {
                reader = createEnd(backend, pipe, .read) catch |err| {
                    backend.allocator.destroy(pipe);
                    return err;
                };
                pipe.read_handle = reader.?.handle;
            }
            var writer: ?Io.File = null;
            if (write_open) {
                writer = createEnd(backend, pipe, .write) catch |err| {
                    if (reader) |file| closeHandle(backend, file.handle) else backend.allocator.destroy(pipe);
                    return err;
                };
                pipe.write_handle = writer.?.handle;
            }
            return .{ .read = reader, .write = writer };
        }

        fn createEnd(backend: *Backend, pipe: *Pipe, side: Side) std.mem.Allocator.Error!Io.File {
            const end = try backend.allocator.create(End);
            errdefer backend.allocator.destroy(end);
            end.* = .{ .pipe = pipe, .side = side };
            const handle = try backend.createHandle(.{ .pipe = end });
            pipe.ends += 1;
            return .{ .handle = @intCast(handle), .flags = .{ .nonblocking = false } };
        }

        /// Frees an end that has left the handle table, and its pipe once
        /// both ends have.
        pub fn destroyEnd(allocator: std.mem.Allocator, end: *End) void {
            const pipe = end.pipe;
            markClosed(pipe, end.side);
            allocator.destroy(end);
            pipe.ends -= 1;
            if (pipe.ends == 0) {
                pipe.buffer.deinit(allocator);
                allocator.destroy(pipe);
            }
        }

        fn markClosed(pipe: *Pipe, side: Side) void {
            switch (side) {
                .read => pipe.read_open = false,
                .write => pipe.write_open = false,
            }
        }

        /// Wakes tasks reading or writing `side`, and the batches that
        /// watch it.
        fn wakeSide(backend: *Backend, pipe: *const Pipe, side: Side) void {
            const wait_set = backend.futex_wait_set orelse return;
            const handle = switch (side) {
                .read => pipe.read_handle,
                .write => pipe.write_handle,
            } orelse return;
            _ = wait_set.wake(waitKey(handle), std.math.maxInt(usize));
            backend.wakeBatchWaiters(@intCast(handle));
        }

        /// Closes `end` and wakes everything waiting on either side of its pipe.
        pub fn close(backend: *Backend, end: *End) void {
            if (end.closed) return;
            end.closed = true;
            const pipe = end.pipe;
            markClosed(pipe, end.side);
            wakeSide(backend, pipe, .read);
            wakeSide(backend, pipe, .write);
        }

        /// Closes the end with `handle`. Does nothing if no end has it.
        pub fn closeHandle(backend: *Backend, handle: Io.File.Handle) void {
            const end = backend.pipeEnd(handle) orelse return;
            if (end.closed) return;
            close(backend, end);
            if (!backend.hasPipeWait(end)) backend.retireFileHandle(handle);
        }

        /// Waits until the other side or a close wakes `end`. The end stays
        /// alive while a task waits on it, even past a node stop that
        /// removes its handle; callers must look the handle up again after.
        fn park(backend: *Backend, handle: Io.File.Handle, end: *End) (Io.Cancelable || error{SystemResources})!void {
            const wait_set = backend.futex_wait_set orelse unreachable;
            const wait = backend.beginPipeWait(end) catch return error.SystemResources;
            const result = wait_set.blockUntilCancelable(waitKey(handle), null);
            backend.endPipeWait(wait);
            switch (result) {
                .woken => {},
                .timed_out => unreachable,
                .canceled, .failed => return error.Canceled,
            }
        }

        pub fn read(
            backend: *Backend,
            handle: Io.File.Handle,
            data: []const []u8,
        ) (Io.Operation.FileReadStreaming.Error || Io.Cancelable)!usize {
            while (true) {
                const end = backend.pipeEnd(handle) orelse return error.NotOpenForReading;
                if (end.closed or end.side != .read) return error.NotOpenForReading;
                const pipe = end.pipe;
                if (pipe.buffer.items.len > 0) {
                    var copied: usize = 0;
                    for (data) |buffer| {
                        const size = @min(buffer.len, pipe.buffer.items.len - copied);
                        @memcpy(buffer[0..size], pipe.buffer.items[copied..][0..size]);
                        copied += size;
                        if (copied == pipe.buffer.items.len) break;
                    }
                    pipe.buffer.replaceRangeAssumeCapacity(0, copied, &.{});
                    wakeSide(backend, pipe, .write);
                    return copied;
                }
                if (!pipe.write_open) return error.EndOfStream;
                if (backend.futex_wait_set == null) return error.WouldBlock;
                try park(backend, handle, end);
            }
        }

        pub fn write(
            backend: *Backend,
            handle: Io.File.Handle,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
        ) (Io.Operation.FileWriteStreaming.Error || Io.Cancelable)!usize {
            const total = header.len + total: {
                var sum: usize = 0;
                for (data[0 .. data.len - 1]) |bytes| sum += bytes.len;
                break :total sum + data[data.len - 1].len * splat;
            };
            while (true) {
                const end = backend.pipeEnd(handle) orelse return error.NotOpenForWriting;
                if (end.closed or end.side != .write) return error.NotOpenForWriting;
                const pipe = end.pipe;
                switch (pipe.sink) {
                    .discard => return total,
                    .inherited => {
                        appendAll(&backend.inherited_output, backend.allocator, header, data, splat, total) catch
                            return error.SystemResources;
                        return total;
                    },
                    .reader => {},
                }
                if (total == 0) return 0;
                if (!pipe.read_open) return error.BrokenPipe;
                const space = capacity - pipe.buffer.items.len;
                if (space > 0) {
                    const size = @min(space, total);
                    appendAll(&pipe.buffer, backend.allocator, header, data, splat, size) catch
                        return error.SystemResources;
                    wakeSide(backend, pipe, .read);
                    return size;
                }
                if (backend.futex_wait_set == null) return error.WouldBlock;
                try park(backend, handle, end);
            }
        }

        /// Appends the first `limit` bytes of `header`, `data` and the splatted
        /// last slice of `data`.
        fn appendAll(
            list: *std.ArrayList(u8),
            allocator: std.mem.Allocator,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
            limit: usize,
        ) std.mem.Allocator.Error!void {
            try list.ensureUnusedCapacity(allocator, limit);
            var left = limit;
            const append = struct {
                fn append(out: *std.ArrayList(u8), bytes: []const u8, remaining: *usize) void {
                    const size = @min(bytes.len, remaining.*);
                    out.appendSliceAssumeCapacity(bytes[0..size]);
                    remaining.* -= size;
                }
            }.append;
            append(list, header, &left);
            for (data[0 .. data.len - 1]) |bytes| append(list, bytes, &left);
            var repeat: usize = 0;
            while (repeat < splat and left > 0) : (repeat += 1) append(list, data[data.len - 1], &left);
        }
    };
}
