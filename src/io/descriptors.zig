//! Open descriptions, their holders and the lifecycle of each handle.
//! Handles live in process resource columns. A close can leave a socket
//! alive until the last parked operation has observed the close.
const std = @import("std");
const Io = std.Io;
const Backend = @import("backend.zig").Backend;
const resources = @import("resources.zig");
const ResourceOwner = resources.Owner;
const Scope = resources.Scope;
const Stop = resources.Stop;
const descriptor = @import("handles.zig");
const pipe_module = @import("pipe.zig");
const pipe_ops = pipe_module.Ops(Backend);
const child_ops = @import("child.zig").Ops(Backend);
const SocketHandle = Io.net.Socket.Handle;
const World = @import("../world.zig").World;
const traceField = @import("../world.zig").traceField;
const network_module = @import("../network/root.zig");

/// A holder of a handle besides its primary holder
/// (`HandleEntry.program` or `DirectoryHandle.program`).
pub const HandleHold = struct {
    owner: ResourceOwner,
    handle: u64,
    /// Whether `handle` names a directory handle rather than a file,
    /// pipe end, or socket.
    directory: bool,
    /// The child's process ID; null for code outside any program.
    holder: ?i64,
};

pub const HandleHoldKind = struct {
    pub const field = "handle_holds";
    pub const Entry = HandleHold;
    pub const scope: Scope = .process;

    /// Every handle closes with the process, so its holds go too.
    pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
        column.clearRetainingCapacity();
    }
};

pub const HandleEntry = struct {
    owner: ResourceOwner,
    handle: SocketHandle,
    state: State,
    /// The simulated program whose own task opened it; the handle
    /// closes when that program exits.
    program: ?i64 = null,

    pub const State = union(enum) {
        listener: *ListenerState,
        connection: *ConnectionState,
        file: *FileState,
        pipe: *pipe_module.End,
    };
};

pub const DirectoryHandle = struct {
    owner: ResourceOwner,
    handle: Io.Dir.Handle,
    path: []u8,
    /// The directory opened, which `path` stops naming once it is removed.
    inode: u64,
    iterate: bool,
    /// As `HandleEntry.program`.
    program: ?i64 = null,

    fn deinit(self: *DirectoryHandle, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const SocketRef = struct {
    backend: *Backend,
    handle: SocketHandle,
};

pub const ListenerRef = struct {
    backend: *Backend,
    handle: SocketHandle,
    state: *ListenerState,
};

/// Where a Unix listener is bound. Unix sockets connect only within
/// one host, so a binding is looked up in the host's own handles.
pub const UnixBinding = union(enum) {
    /// Index, in the host's storage domain, of the socket file `bind`
    /// created. A connect resolves its path to a file and matches the
    /// file, so an unlinked or replaced socket file refuses connections.
    path: usize,
    /// Abstract-namespace name, without its leading NUL. Owned.
    abstract: []u8,

    pub fn matches(binding: UnixBinding, other: UnixBinding) bool {
        return switch (binding) {
            .path => |index| other == .path and other.path == index,
            .abstract => |name| other == .abstract and std.mem.eql(u8, name, other.abstract),
        };
    }
};

pub const ListenerState = struct {
    address: Io.net.IpAddress,
    node: ?network_module.NodeId = null,
    /// Engine listener, when a network is configured.
    tcp: ?u64 = null,
    /// Set for a Unix-domain listener, which never uses the engine.
    unix: ?UnixBinding = null,
    backlog: u31,
    pending: std.ArrayList(SocketHandle) = .empty,
    closed: bool = false,
    waiters: usize = 0,
};

pub const ConnectionState = struct {
    address: Io.net.IpAddress,
    node: ?network_module.NodeId = null,
    /// Plain IP without an engine and Unix streams both use `peer`.
    /// Unix additionally models backpressure and reset on unread data.
    transport: union(enum) { memory, unix, tcp: u64, udp } = .memory,
    inbox: std.ArrayList(u8) = .empty,
    read_error: ?Io.net.Stream.Reader.Error = null,
    read_failed: bool = false,
    peer: ?SocketRef = null,
    read_shutdown: bool = false,
    write_shutdown: bool = false,
    closed: bool = false,
    waiters: usize = 0,
};

pub const FileState = struct {
    target: Target,
    read: bool,
    write: bool,
    lock: Io.File.Lock = .none,
    cursor: u64 = 0,
    closed: bool = false,
    /// Names this open file description's position lock.
    open_id: u64 = 0,

    pub const Target = union(enum) {
        file: usize,
        directory: Directory,
    };

    pub const Directory = struct {
        path: []u8,
        /// The directory opened, which `path` stops naming once it is removed.
        inode: u64,
    };

    pub fn deinit(self: *FileState, allocator: std.mem.Allocator) void {
        switch (self.target) {
            .file => {},
            .directory => |directory| allocator.free(directory.path),
        }
        allocator.destroy(self);
    }
};

pub const HandleKind = struct {
    pub const field = "handles";
    pub const Entry = HandleEntry;
    pub const scope: Scope = .process;

    /// Files and pipe ends close. Listeners stop and reset their queued
    /// connections; connections close with a reset. A socket a task
    /// still waits on stays, closed, until `reap_stopped`.
    pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
        exitHandles(backend);
    }

    pub fn reap_stopped(backend: *Backend, _: *std.ArrayList(Entry)) void {
        retireClosedNetHandlesAfterTaskKill(backend);
    }

    pub fn leaks(backend: *Backend, column: *std.ArrayList(Entry), node: usize) !bool {
        var leaked = false;
        for (column.items) |entry| {
            const path: []const u8 = switch (entry.state) {
                .file => |file_state| switch (file_state.target) {
                    .file => |index| backend.fileStore().files.items[index].currentPath(backend.disk),
                    .directory => |directory| directory.path,
                },
                .listener => |listener_state| if (listener_state.closed)
                    continue
                else if (listener_state.unix) |binding| switch (binding) {
                    .path => |index| backend.fileStore().files.items[index].currentPath(backend.disk),
                    .abstract => "-",
                } else "-",
                .pipe => |end| if (end.closed or child_ops.isUnreaped(backend, end.pipe.owner.pid))
                    continue
                else
                    end.pipe.owner.program,
                .connection => |connection_state| blk: {
                    if (connection_state.closed) continue;
                    // A connection waiting for accept belongs to its listener.
                    for (column.items) |owner| switch (owner.state) {
                        .listener => |listener_state| {
                            for (listener_state.pending.items) |pending| {
                                if (pending == entry.handle) break :blk "";
                            }
                        },
                        else => {},
                    };
                    break :blk "-";
                },
            };
            if (path.len == 0) continue;
            leaked = true;
            try recordLeak(backend.world, backend, node, @tagName(entry.state), entry.handle, path);
        }
        return leaked;
    }

    pub fn deinit_entry(backend: *Backend, entry: Entry) void {
        deinitHandleState(backend, entry.state);
    }
};

pub const DirectoryKind = struct {
    pub const field = "directory_handles";
    pub const Entry = DirectoryHandle;
    pub const scope: Scope = .process;

    pub fn exit(backend: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
        for (column.items) |*handle| handle.deinit(backend.allocator);
        column.clearRetainingCapacity();
    }

    pub fn leaks(backend: *Backend, column: *std.ArrayList(Entry), node: usize) !bool {
        for (column.items) |dir| try recordLeak(backend.world, backend, node, "directory", dir.handle, dir.path);
        return column.items.len != 0;
    }

    pub fn deinit_entry(backend: *Backend, entry: Entry) void {
        var handle = entry;
        handle.deinit(backend.allocator);
    }
};

pub fn createHandle(self: *Backend, state: HandleEntry.State) std.mem.Allocator.Error!SocketHandle {
    return self.createHandleFor(state, self.callerPid());
}

pub fn createHandleFor(self: *Backend, state: HandleEntry.State, program: ?i64) std.mem.Allocator.Error!SocketHandle {
    const handle = self.allocateHandle();
    try self.resources.handles.append(self.allocator, .{
        .owner = self.processOwner(),
        .handle = handle,
        .state = state,
        .program = program,
    });
    return handle;
}

pub fn listener(self: *Backend, handle: SocketHandle) ?*ListenerState {
    return switch ((self.findEntry(handle) orelse return null).state) {
        .listener => |state| state,
        .connection, .file, .pipe => null,
    };
}

pub fn connection(self: *Backend, handle: SocketHandle) ?*ConnectionState {
    return switch ((self.findEntry(handle) orelse return null).state) {
        .listener, .file, .pipe => null,
        .connection => |state| state,
    };
}

pub fn file(self: *Backend, handle: Io.File.Handle) ?*FileState {
    return switch ((self.findEntry(handle) orelse return null).state) {
        .listener, .connection, .pipe => null,
        .file => |state| state,
    };
}

pub fn openDirectoryHandle(self: *Backend, path: []const u8, iterate: bool) !Io.Dir {
    const stat = try self.disk.statDir(.{ .path = path });
    const owned_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned_path);
    const handle: Io.Dir.Handle = self.allocateHandle();
    try self.resources.directory_handles.append(self.allocator, .{
        .owner = self.processOwner(),
        .handle = handle,
        .path = owned_path,
        .inode = stat.inode,
        .iterate = iterate,
        .program = child_ops.callerPid(self),
    });
    return .{ .handle = handle };
}

pub fn closeDirectoryHandle(self: *Backend, dir: Io.Dir) void {
    if (dir.handle == Io.Dir.cwd().handle) return;
    if (!self.releaseHandleHold(descriptor.id(dir.handle), true, child_ops.callerPid(self))) return;
    for (self.resources.directory_handles.items, 0..) |handle, index| {
        if (handle.handle != dir.handle) continue;
        dropHandleHolds(self, descriptor.id(dir.handle), true);
        var removed = self.resources.directory_handles.swapRemove(index);
        removed.deinit(self.allocator);
        return;
    }
}

/// Makes the program with `pid` the primary holder of a handle, such
/// as a child's end of its stdio, which the parent created.
pub fn tagProgramHandle(self: *Backend, handle: Io.File.Handle, pid: ?i64) void {
    const entry = self.findEntry(handle) orelse return;
    entry.program = pid;
}

/// Whether a file, pipe end, socket, or (with `directory`) directory
/// handle is open.
pub fn handleOpen(self: *Backend, handle: u64, directory: bool) bool {
    return primaryHolder(self, handle, directory) != null;
}

/// Adds `holder` as a holder of an open handle.
pub fn addHandleHold(self: *Backend, handle: u64, directory: bool, holder: ?i64) std.mem.Allocator.Error!void {
    try self.resources.handle_holds.append(self.allocator, .{
        .owner = self.processOwner(),
        .handle = handle,
        .directory = directory,
        .holder = holder,
    });
}

fn findHandleHold(self: *Backend, handle: u64, directory: bool, holder: ?i64, any_holder: bool) ?usize {
    for (self.resources.handle_holds.items, 0..) |hold, index| {
        if (hold.handle != handle or hold.directory != directory) continue;
        if (any_holder or hold.holder == holder) return index;
    }
    return null;
}

fn primaryHolder(self: *Backend, handle: u64, directory: bool) ?*?i64 {
    if (directory) {
        for (self.resources.directory_handles.items) |*entry| {
            if (descriptor.id(entry.handle) == handle) return &entry.program;
        }
        return null;
    }
    const entry = self.findEntry(descriptor.fromId(handle)) orelse return null;
    return &entry.program;
}

/// Drops `caller`'s hold on a handle. Returns whether the handle must
/// now close: the caller held the last reference. A caller
/// that does not hold the handle drops nothing, as closing a
/// descriptor a process never had fails with `EBADF`.
pub fn releaseHandleHold(self: *Backend, handle: u64, directory: bool, caller: ?i64) bool {
    if (findHandleHold(self, handle, directory, caller, false)) |index| {
        _ = self.resources.handle_holds.swapRemove(index);
        return false;
    }
    const primary = primaryHolder(self, handle, directory) orelse return false;
    if (primary.* != caller) return false;
    const shared = findHandleHold(self, handle, directory, null, true) orelse return true;
    // The primary holder closed it; another holder becomes primary.
    primary.* = self.resources.handle_holds.items[shared].holder;
    _ = self.resources.handle_holds.swapRemove(shared);
    return false;
}

/// Drops every hold on a handle that has closed.
fn dropHandleHolds(self: *Backend, handle: u64, directory: bool) void {
    var index: usize = 0;
    while (index < self.resources.handle_holds.items.len) {
        const hold = self.resources.handle_holds.items[index];
        if (hold.handle == handle and hold.directory == directory) {
            _ = self.resources.handle_holds.swapRemove(index);
        } else index += 1;
    }
}

/// Closes what the program with `pid` held: every file, socket, pipe
/// end, and directory handle that it opened or was passed, releasing
/// their locks, as its exit does. A handle another process still holds
/// stays open for that process.
pub fn closeProgramHandles(self: *Backend, pid: i64) void {
    var hold_index: usize = 0;
    while (hold_index < self.resources.handle_holds.items.len) {
        if (self.resources.handle_holds.items[hold_index].holder == pid) {
            _ = self.resources.handle_holds.swapRemove(hold_index);
        } else hold_index += 1;
    }
    outer: while (true) {
        for (self.resources.handles.items) |*entry| {
            if (entry.program != pid) continue;
            const handle = entry.handle;
            if (!self.releaseHandleHold(descriptor.id(handle), false, pid)) continue :outer;
            entry.program = null;
            switch (entry.state) {
                .file => self.retireFileHandle(handle),
                .pipe => pipe_ops.closeHandle(self, handle),
                .listener, .connection => self.retireNetHandle(handle),
            }
            continue :outer;
        }
        break;
    }
    var index: usize = 0;
    while (index < self.resources.directory_handles.items.len) {
        const entry = self.resources.directory_handles.items[index];
        if (entry.program != pid) {
            index += 1;
            continue;
        }
        if (!self.releaseHandleHold(descriptor.id(entry.handle), true, pid)) continue;
        var removed = self.resources.directory_handles.swapRemove(index);
        removed.deinit(self.allocator);
    }
}

fn deinitHandleState(self: *Backend, state: HandleEntry.State) void {
    switch (state) {
        .listener => |listener_state| {
            if (listener_state.unix) |binding| switch (binding) {
                .abstract => |name| self.allocator.free(name),
                .path => {},
            };
            listener_state.pending.deinit(self.allocator);
            self.allocator.destroy(listener_state);
        },
        .connection => |connection_state| {
            connection_state.inbox.deinit(self.allocator);
            self.allocator.destroy(connection_state);
        },
        .file => |file_state| {
            self.releaseFileLock(file_state);
            file_state.deinit(self.allocator);
        },
        .pipe => |end| pipe_ops.destroyEnd(self.allocator, end),
    }
}

pub fn retireHandleAt(self: *Backend, index: usize) void {
    const entry = self.resources.handles.swapRemove(index);
    dropHandleHolds(self, descriptor.id(entry.handle), false);
    deinitHandleState(self, entry.state);
}

fn closeConnectionState(
    self: *Backend,
    handle: SocketHandle,
    connection_state: *ConnectionState,
    reset_peer: bool,
) void {
    connection_state.closed = true;
    switch (connection_state.transport) {
        .udp => self.udpEngine().?.close(descriptor.id(handle)),
        .tcp => |id| if (self.tcpEngine()) |engine| engine.close(id),
        .memory, .unix => {},
    }
    self.wakeConnection(handle, std.math.maxInt(usize));
    // TCP detaches the handle before sending FIN, so its notifier can
    // no longer wake batches watching this socket.
    if (connection_state.transport != .memory) self.wakeBatchWaiters(descriptor.id(handle));
    const unix = connection_state.transport == .unix;
    if (connection_state.peer) |peer| {
        // A Unix socket closed with unread data resets its peer, as
        // Linux reports ECONNRESET to the peer's next read.
        if (reset_peer or (unix and connection_state.inbox.items.len > 0)) {
            if (peer.backend.connection(peer.handle)) |peer_state| {
                if (!peer_state.closed) {
                    if (peer_state.read_error == null) {
                        peer_state.read_error = error.ConnectionResetByPeer;
                    }
                    peer_state.read_failed = true;
                }
            }
        }
        peer.backend.wakeConnection(peer.handle, std.math.maxInt(usize));
        if (unix) peer.backend.wakeBatchWaiters(descriptor.id(peer.handle));
    }
}

fn closeListener(self: *Backend, handle: SocketHandle, listener_state: *ListenerState) void {
    listener_state.closed = true;
    if (listener_state.tcp) |id| {
        if (self.tcpEngine()) |engine| engine.closeListener(id);
    }
    self.unregisterListener(handle);
    self.wakeListener(handle, std.math.maxInt(usize));

    while (listener_state.pending.items.len > 0) {
        const pending_handle = listener_state.pending.pop().?;
        for (self.resources.handles.items, 0..) |entry, index| {
            if (entry.handle != pending_handle) continue;
            switch (entry.state) {
                .connection => |connection_state| {
                    closeConnectionState(self, pending_handle, connection_state, true);
                    if (connection_state.waiters == 0) {
                        retireHandleAt(self, index);
                    }
                },
                .listener, .file, .pipe => {},
            }
            break;
        }
    }
}

/// Removes the file or pipe end with `handle` from the handle table.
pub fn retireFileHandle(self: *Backend, handle: Io.File.Handle) void {
    for (self.resources.handles.items, 0..) |entry, index| switch (entry.state) {
        .file, .pipe => if (entry.handle == handle) {
            retireHandleAt(self, index);
            return;
        },
        .listener, .connection => {},
    };
}

pub fn pipeEnd(self: *Backend, handle: Io.File.Handle) ?*pipe_module.End {
    return switch ((self.findEntry(handle) orelse return null).state) {
        .listener, .connection, .file => null,
        .pipe => |end| end,
    };
}

pub fn closeFileHandlesForIndex(self: *Backend, file_index: usize) void {
    var index: usize = 0;
    while (index < self.resources.handles.items.len) {
        switch (self.resources.handles.items[index].state) {
            .file => |file_state| {
                switch (file_state.target) {
                    .file => |target_index| if (target_index == file_index) {
                        retireHandleAt(self, index);
                        continue;
                    },
                    .directory => {},
                }
            },
            .listener, .connection, .pipe => {},
        }
        index += 1;
    }
}

pub fn retireNetHandle(self: *Backend, handle: SocketHandle) void {
    for (self.resources.handles.items, 0..) |entry, index| {
        if (entry.handle != handle) continue;
        switch (entry.state) {
            .listener => |listener_state| {
                closeListener(self, handle, listener_state);
                if (listener_state.waiters != 0) return;
                self.retireClosedNetHandleIfIdle(handle);
                return;
            },
            .connection => |connection_state| {
                closeConnectionState(self, handle, connection_state, false);
                if (connection_state.waiters != 0) return;
            },
            .file, .pipe => {},
        }
        retireHandleAt(self, index);
        return;
    }
}

pub fn retireClosedNetHandleIfIdle(self: *Backend, handle: SocketHandle) void {
    for (self.resources.handles.items, 0..) |entry, index| {
        if (entry.handle != handle) continue;
        switch (entry.state) {
            inline .listener, .connection => |socket| if (!socket.closed or socket.waiters != 0) return,
            .file, .pipe => return,
        }
        retireHandleAt(self, index);
        return;
    }
}

fn retireClosedNetHandlesAfterTaskKill(self: *Backend) void {
    var index: usize = 0;
    while (index < self.resources.handles.items.len) {
        switch (self.resources.handles.items[index].state) {
            inline .listener, .connection => |socket| if (socket.closed) {
                retireHandleAt(self, index);
                continue;
            },
            .file, .pipe => {},
        }
        index += 1;
    }
}

pub fn findEntry(self: *Backend, handle: SocketHandle) ?*HandleEntry {
    for (self.resources.handles.items) |*entry| {
        if (entry.handle == handle) return entry;
    }
    return null;
}

fn exitHandles(self: *Backend) void {
    const handles = &self.resources.handles;
    var index: usize = 0;
    while (index < handles.items.len) {
        const entry = &handles.items[index];
        const handle = entry.handle;
        switch (entry.state) {
            .file => {
                retireHandleAt(self, index);
                continue;
            },
            .pipe => |end| {
                // A caller outside this process, such as the harness,
                // may wait on the end and survive the stop. Wake it, and
                // keep the end until it has stopped waiting.
                _ = handles.swapRemove(index);
                pipe_ops.close(self, end);
                if (self.hasPipeWait(end)) {
                    self.resources.detached_pipe_ends.appendAssumeCapacity(.{ .owner = self.processOwner(), .end = end });
                } else {
                    pipe_ops.destroyEnd(self.allocator, end);
                }
                continue;
            },
            .listener => |listener_state| {
                closeListener(self, handle, listener_state);
                if (listener_state.waiters == 0) {
                    self.retireClosedNetHandleIfIdle(handle);
                    index = 0;
                    continue;
                }
            },
            .connection => |connection_state| {
                closeConnectionState(self, handle, connection_state, true);
                if (connection_state.waiters == 0) {
                    retireHandleAt(self, index);
                    continue;
                }
            },
        }
        index += 1;
    }
}

/// A leaked handle, naming its node and, with several storage domains, the
/// node's domain.
fn recordLeak(world: *World, backend: *const Backend, node: anytype, kind: []const u8, handle: SocketHandle, path: []const u8) !void {
    if (backend.storage_domain_id) |domain| {
        try world.recordFields("resource.leak", &.{
            traceField("node", .{ .uint = node }),
            traceField("domain", .{ .uint = domain }),
            traceField("kind", .{ .text = kind }),
            traceField("handle", .{ .uint = descriptor.id(handle) }),
            traceField("path", .{ .text = path }),
        });
    } else {
        try world.recordFields("resource.leak", &.{
            traceField("node", .{ .uint = node }),
            traceField("kind", .{ .text = kind }),
            traceField("handle", .{ .uint = descriptor.id(handle) }),
            traceField("path", .{ .text = path }),
        });
    }
}
