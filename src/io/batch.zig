//! Operation dispatch and batch polling share the same stream readiness,
//! handle identity, cancellation and timeout rules.
const std = @import("std");
const Io = std.Io;
const Backend = @import("backend.zig").Backend;
const SocketHandle = Io.net.Socket.Handle;
const descriptor = @import("handles.zig");
const writev = @import("writev.zig");
const clocks_module = @import("../clocks.zig");
const futex_module = @import("futex.zig");
const pipe_module = @import("pipe.zig");
const file_ops = @import("file.zig").Ops(Backend);
const net_ops = @import("net.zig").Ops(Backend);
const net_tcp_ops = @import("net_tcp.zig").Ops(Backend);
const net_udp_ops = @import("net_udp.zig").Ops(Backend);

fn streamReadReady(backend: *Backend, handle: SocketHandle) bool {
    const connection = backend.connection(handle) orelse return true;
    if (connection.closed) return true;
    if (connection.udp) {
        const engine = backend.udpEngine().?;
        return engine.peer(descriptor.id(handle)) == null or engine.peek(descriptor.id(handle)) != null;
    }
    if (connection.tcp != null) {
        const engine = backend.tcpEngine() orelse return true;
        return net_tcp_ops.readReady(engine, connection);
    }
    if (connection.inbox.items.len > 0 or connection.read_error != null or
        connection.read_failed or connection.read_shutdown) return true;
    return connection.unix and net_ops.peerFinished(connection);
}

fn streamWriteReady(backend: *Backend, handle: SocketHandle, write: anytype) bool {
    const connection = backend.connection(handle) orelse return true;
    if (writev.length(write.header, write.data, write.splat) == 0) return true;
    if (connection.unix) return net_ops.unixWriteReady(backend, connection);
    if (connection.closed or connection.tcp == null) return true;
    const engine = backend.tcpEngine() orelse return true;
    return net_tcp_ops.writeReady(engine, connection);
}

/// File stdio can name the same stream as a network operation. Both must
/// agree about immediate errors, empty writes and socket backpressure.
fn simOperationReady(backend: *Backend, operation: Io.Operation) bool {
    return switch (operation) {
        .net_receive => |op| net_udp_ops.receiveReady(backend, op),
        .net_read => |read| streamReadReady(backend, read.socket_handle),
        .net_write => |write| write.control.len != 0 or streamWriteReady(backend, write.socket_handle, write),
        .file_read_streaming => |read| if (backend.pipeEnd(read.file.handle)) |end|
            pipe_module.readReady(end)
        else
            streamReadReady(backend, read.file.handle),
        .file_write_streaming => |write| if (backend.pipeEnd(write.file.handle)) |end|
            writev.length(write.header, write.data, write.splat) == 0 or pipe_module.writeReady(end)
        else
            streamWriteReady(backend, write.file.handle, write),
        else => true,
    };
}

fn batchHandle(operation: Io.Operation) ?SocketHandle {
    return switch (operation) {
        .net_receive => |op| op.socket_handle,
        .net_read => |read| read.socket_handle,
        .net_write => |write| write.socket_handle,
        .file_read_streaming => |read| read.file.handle,
        .file_write_streaming => |write| write.file.handle,
        else => null,
    };
}

fn completeReady(backend: *Backend, batch: *Io.Batch, concurrent: bool) Io.Cancelable!void {
    var prev_index: Io.Operation.OptionalIndex = .none;
    var index = batch.submitted.head;
    while (index != .none) {
        const storage = &batch.storage[index.toIndex()];
        const next_index = storage.submission.node.next;
        const ready = simOperationReady(backend, storage.submission.operation);
        // Without concurrency a lone operation may simply block.
        const lone = batch.completed.head == .none and next_index == .none and prev_index == .none;
        if (ready or (!concurrent and lone)) {
            const result = try simOperate(backend, storage.submission.operation);
            switch (prev_index) {
                .none => batch.submitted.head = next_index,
                else => batch.storage[prev_index.toIndex()].submission.node.next = next_index,
            }
            if (next_index == .none) batch.submitted.tail = prev_index;
            switch (batch.completed.tail) {
                .none => batch.completed.head = index,
                else => |tail_index| batch.storage[tail_index.toIndex()].completion.node.next = index,
            }
            storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
            batch.completed.tail = index;
        } else {
            prev_index = index;
        }
        index = next_index;
    }
}

// Register one key across all pending handles. Before parking, rollback can
// use the original length. After suspension, other batches may have moved
// these entries, so removal must use the key.
fn waitForChange(backend: *Backend, batch: *Io.Batch, deadline: ?*const clocks_module.Deadline) (Io.Cancelable || Io.ConcurrentError)!void {
    const wait_set = backend.futex_wait_set orelse return error.ConcurrencyUnavailable;
    const key = futex_module.waitKey(.connection, futex_module.max_wait_key_payload - backend.next_batch_key);
    const waiters = &backend.resources.batch_waiters;
    {
        const start = waiters.items.len;
        errdefer waiters.shrinkRetainingCapacity(start);
        var watched = batch.submitted.head;
        while (watched != .none) {
            const submission = &batch.storage[watched.toIndex()].submission;
            watched = submission.node.next;
            const handle = batchHandle(submission.operation) orelse return error.ConcurrencyUnavailable;
            if (backend.connection(handle)) |connection| {
                // In-memory IP streams never signal a batch.
                if (connection.tcp == null and !connection.udp and !connection.unix) return error.ConcurrencyUnavailable;
            } else if (backend.pipeEnd(handle) == null) return error.ConcurrencyUnavailable;
            waiters.append(backend.allocator, .{
                .owner = backend.taskOwner(),
                .handle = descriptor.id(handle),
                .key = key,
            }) catch return error.ConcurrencyUnavailable;
        }
    }
    backend.next_batch_key += 1;
    defer {
        var cursor: usize = 0;
        while (cursor < waiters.items.len) {
            if (waiters.items[cursor].key == key) {
                _ = waiters.swapRemove(cursor);
            } else cursor += 1;
        }
    }
    switch (wait_set.blockUntilDeadline(key, deadline, true)) {
        .woken, .timed_out => {},
        .canceled, .failed => return error.Canceled,
    }
}

fn simBatchAwait(backend: *Backend, batch: *Io.Batch, deadline: ?*const clocks_module.Deadline, concurrent: bool) (Io.Cancelable || Io.Timeout.Error || Io.ConcurrentError)!void {
    while (true) {
        if (backend.task_runtime) |runtime| {
            if (runtime.takeCancelRequest()) return error.Canceled;
        }
        try completeReady(backend, batch, concurrent);
        if (batch.completed.head != .none or batch.submitted.head == .none) return;
        if (deadline) |at| if (at.expired(backend.world.now())) return error.Timeout;
        try waitForChange(backend, batch, deadline);
        // Honor the raw deadline before consuming readiness from a rounded
        // wakeup. Keep the initial ready-operation pass above, so a zero-time
        // poll can still complete without blocking.
        if (deadline) |at| if (at.expired(backend.world.now())) return error.Timeout;
    }
}

pub fn simBatchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    const backend = Backend.fromUserdata(userdata);
    simBatchAwait(backend, batch, null, false) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout, error.ConcurrencyUnavailable => unreachable,
    };
}

pub fn simBatchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const backend = Backend.fromUserdata(userdata);
    if (timeout != .none and !Backend.supportsClock(clocks_module.baseClock(timeout))) return error.ConcurrencyUnavailable;
    if (timeout == .none) return simBatchAwait(backend, batch, null, true);
    var deadline: clocks_module.Deadline = undefined;
    backend.armDeadline(&deadline, timeout);
    defer backend.disarmDeadline(&deadline);
    try simBatchAwait(backend, batch, &deadline, true);
}

pub fn simBatchCancel(_: ?*anyopaque, _: *Io.Batch) void {
    // Operations complete synchronously once ready; none is ever pending.
}

pub fn simOperate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    return switch (operation) {
        .file_read_streaming => |read| .{
            .file_read_streaming = file_ops.simFileReadStreaming(userdata, read.file, read.data) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => @errorCast(err),
            },
        },
        .file_write_streaming => |write| .{
            .file_write_streaming = file_ops.simFileWriteStreaming(userdata, write.file, write.header, write.data, write.splat) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => @errorCast(err),
            },
        },
        .device_io_control => unreachable,
        .net_receive => |op| .{ .net_receive = try net_udp_ops.receive(Backend.fromUserdata(userdata), op) },
        .net_send => |op| .{ .net_send = try net_udp_ops.send(Backend.fromUserdata(userdata), op) },
        .net_read => |read| blk: {
            const data_len = net_ops.simNetRead(userdata, read.socket_handle, read.data) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => break :blk .{ .net_read = @errorCast(err) },
            };
            // Simulated TCP streams carry no ancillary data.
            break :blk .{ .net_read = .{ .data_len = data_len } };
        },
        .net_write => |write| blk: {
            // Do not silently discard unsupported ancillary data or send its payload.
            if (write.control.len != 0) {
                Backend.fromUserdata(userdata).unmodeled("net_write_control");
                break :blk .{ .net_write = error.Unexpected };
            }
            const written = net_ops.simNetWrite(userdata, write.socket_handle, write.header, write.data, write.splat) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => break :blk .{ .net_write = @errorCast(err) },
            };
            break :blk .{ .net_write = written };
        },
    };
}
