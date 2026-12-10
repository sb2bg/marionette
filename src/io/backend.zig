//! Deterministic `std.Io` backend coordinator for simulation worlds.
//!
//! This module owns shared handle state and the `std.Io.VTable`. File, network,
//! futex, and error-translation behavior lives in focused sibling modules.
//! What each process owns, and how it is released when the process stops,
//! follows the ownership layer in `resources.zig`. Unsupported filesystem,
//! process, and concurrency operations fail closed.

const std = @import("std");
const clocks_module = @import("../clocks.zig");

const disk_module = @import("../disk/root.zig");
const file_module = @import("file.zig");
const futex_module = @import("futex.zig");
const net_module = @import("net.zig");
const net_tcp_module = @import("net_tcp.zig");
const pipe_module = @import("pipe.zig");
const child_module = @import("child.zig");
const resources_module = @import("resources.zig");
const network_module = @import("../network/root.zig");
const World = @import("../world.zig").World;
const traceField = @import("../world.zig").traceField;

const Io = std.Io;
const SocketHandle = Io.net.Socket.Handle;
const ResourceOwner = resources_module.Owner;
const Stop = resources_module.Stop;
const Scope = resources_module.Scope;

const FileLockRegistry = struct {
    allocator: std.mem.Allocator,
    locks: std.ArrayList(LockState) = .empty,
    next_key: usize = 1,

    const LockState = struct {
        file_index: usize,
        key: usize,
        shared: usize = 0,
        exclusive: bool = false,
        reservations: usize = 0,
        waiters: std.ArrayList(*Waiter) = .empty,

        fn deinit(self: *LockState, allocator: std.mem.Allocator) void {
            for (self.waiters.items) |waiter| allocator.destroy(waiter);
            self.waiters.deinit(allocator);
            self.* = undefined;
        }
    };

    const Waiter = struct {
        owner: *anyopaque,
        task_owned: bool,
        ready: bool = false,
    };

    fn init(allocator: std.mem.Allocator) FileLockRegistry {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *FileLockRegistry) void {
        for (self.locks.items) |*lock| lock.deinit(self.allocator);
        self.locks.deinit(self.allocator);
        self.* = undefined;
    }

    fn find(self: *FileLockRegistry, file_index: usize) ?*LockState {
        const index = self.findIndex(file_index) orelse return null;
        return &self.locks.items[index];
    }

    fn findIndex(self: *FileLockRegistry, file_index: usize) ?usize {
        for (self.locks.items, 0..) |*lock, index| {
            if (lock.file_index == file_index) {
                return index;
            }
        }
        return null;
    }

    fn getOrCreate(self: *FileLockRegistry, file_index: usize) std.mem.Allocator.Error!*LockState {
        if (self.find(file_index)) |lock| return lock;
        const key = self.next_key;
        self.next_key += 1;
        try self.locks.append(self.allocator, .{
            .file_index = file_index,
            .key = key,
        });
        return &self.locks.items[self.locks.items.len - 1];
    }

    fn acquire(
        self: *FileLockRegistry,
        owner: *anyopaque,
        runtime: ?TaskRuntime,
        file_index: usize,
        lock_mode: Io.File.Lock,
        nonblocking: bool,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled })!void {
        if (lock_mode == .none) return;

        while (true) {
            const lock = try self.getOrCreate(file_index);
            const available = switch (lock_mode) {
                .none => true,
                .shared => lock.reservations == 0 and !lock.exclusive,
                .exclusive => lock.reservations == 0 and !lock.exclusive and lock.shared == 0,
            };
            if (available) {
                switch (lock_mode) {
                    .none => {},
                    .shared => lock.shared += 1,
                    .exclusive => lock.exclusive = true,
                }
                return;
            }
            if (nonblocking) return error.WouldBlock;

            const task_runtime = runtime orelse return error.WouldBlock;
            const in_task = task_runtime.inTask();
            const waiter = try self.allocator.create(Waiter);
            var waiter_owned = true;
            errdefer if (waiter_owned) self.allocator.destroy(waiter);
            waiter.* = .{
                .owner = owner,
                .task_owned = in_task,
            };
            try lock.waiters.append(self.allocator, waiter);
            waiter_owned = false;
            const key = lock.key;
            if (in_task) {
                task_runtime.blockCancelable(futex_module.waitKey(.file_lock, key)) catch |err| switch (err) {
                    error.Canceled, error.SchedulerFailed => {
                        self.removeWaiter(waiter);
                        return error.Canceled;
                    },
                };
            } else {
                task_runtime.runUntilDone(&waiter.ready) catch {
                    self.removeWaiter(waiter);
                    return error.Canceled;
                };
            }
            self.removeWaiter(waiter);
        }
    }

    fn release(
        self: *FileLockRegistry,
        runtime: ?TaskRuntime,
        file_index: usize,
        lock_mode: Io.File.Lock,
    ) void {
        if (lock_mode == .none) return;
        const lock = self.find(file_index) orelse unreachable;
        switch (lock_mode) {
            .none => {},
            .shared => {
                std.debug.assert(lock.shared > 0);
                lock.shared -= 1;
            },
            .exclusive => {
                std.debug.assert(lock.exclusive);
                lock.exclusive = false;
            },
        }
        for (lock.waiters.items) |waiter| waiter.ready = true;
        const key = lock.key;
        const empty = lock.shared == 0 and !lock.exclusive and lock.reservations == 0 and lock.waiters.items.len == 0;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(
                futex_module.waitKey(.file_lock, key),
                std.math.maxInt(usize),
            );
        }
        if (empty) {
            const index = self.findIndex(file_index) orelse unreachable;
            var removed = self.locks.orderedRemove(index);
            removed.deinit(self.allocator);
        }
    }

    fn reserveIdentity(
        self: *FileLockRegistry,
        file_index: usize,
    ) (std.mem.Allocator.Error || error{WouldBlock})!void {
        const lock = try self.getOrCreate(file_index);
        if (lock.shared != 0 or lock.exclusive or lock.reservations != 0) return error.WouldBlock;
        lock.reservations += 1;
    }

    fn releaseIdentityReservation(
        self: *FileLockRegistry,
        runtime: ?TaskRuntime,
        file_index: usize,
    ) void {
        const lock = self.find(file_index) orelse unreachable;
        std.debug.assert(lock.reservations > 0);
        lock.reservations -= 1;
        for (lock.waiters.items) |waiter| waiter.ready = true;
        const key = lock.key;
        const empty = lock.shared == 0 and !lock.exclusive and lock.reservations == 0 and lock.waiters.items.len == 0;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(
                futex_module.waitKey(.file_lock, key),
                std.math.maxInt(usize),
            );
        }
        if (empty) {
            const index = self.findIndex(file_index) orelse unreachable;
            var removed = self.locks.orderedRemove(index);
            removed.deinit(self.allocator);
        }
    }

    /// Turn a held exclusive lock into a shared one without releasing it.
    fn downgrade(self: *FileLockRegistry, runtime: ?TaskRuntime, file_index: usize) void {
        const lock = self.find(file_index) orelse unreachable;
        std.debug.assert(lock.exclusive);
        lock.exclusive = false;
        lock.shared += 1;
        for (lock.waiters.items) |waiter| waiter.ready = true;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(futex_module.waitKey(.file_lock, lock.key), std.math.maxInt(usize));
        }
    }

    fn removeWaiter(self: *FileLockRegistry, waiter: *Waiter) void {
        for (self.locks.items, 0..) |*lock, lock_index| {
            for (lock.waiters.items, 0..) |candidate, waiter_index| {
                if (candidate != waiter) continue;
                _ = lock.waiters.swapRemove(waiter_index);
                self.allocator.destroy(waiter);
                self.removeLockIfEmpty(lock_index);
                return;
            }
        }
        unreachable;
    }

    fn removeLockIfEmpty(self: *FileLockRegistry, index: usize) void {
        const lock = &self.locks.items[index];
        if (lock.shared != 0 or lock.exclusive or lock.reservations != 0 or lock.waiters.items.len != 0) {
            return;
        }
        var removed = self.locks.orderedRemove(index);
        removed.deinit(self.allocator);
    }

    fn retireWaiters(self: *FileLockRegistry, owner: *anyopaque) void {
        for (self.locks.items) |*lock| {
            var index: usize = 0;
            while (index < lock.waiters.items.len) {
                const waiter = lock.waiters.items[index];
                if (waiter.owner != owner) {
                    index += 1;
                    continue;
                }
                if (!waiter.task_owned) {
                    waiter.ready = true;
                    index += 1;
                    continue;
                }
                _ = lock.waiters.swapRemove(index);
                self.allocator.destroy(waiter);
            }
        }
    }
};

/// Coordinates pathname users with rename/delete without serializing
/// operations on unrelated files. States are separately allocated so a task
/// may safely park while the index grows.
const PathGate = struct {
    allocator: std.mem.Allocator,
    states: std.ArrayList(*State) = .empty,
    next_key: usize = 1,
    /// Names each open file description's position lock.
    next_open_id: u64 = 0,

    const key_base = @as(usize, 1) << (@bitSizeOf(usize) - 5);

    const Owner = struct {
        backend: *anyopaque,
        task_id: ?u64,

        fn eql(a: Owner, b: Owner) bool {
            return a.backend == b.backend and a.task_id == b.task_id;
        }
    };

    const Waiter = struct {
        owner: *anyopaque,
        task_owned: bool,
        ready: bool = false,
        aborted: bool = false,
    };

    const Error = std.mem.Allocator.Error || error{ ProcessKilled, Canceled };

    const State = struct {
        path: []u8,
        key: usize,
        active: std.ArrayList(Owner) = .empty,
        reservation: ?Owner = null,
        /// A mutex beside the lease set: one data writer per path, or one
        /// position user per open file description. Leases do not wait on it.
        exclusive: ?Owner = null,
        waiters: std.ArrayList(*Waiter) = .empty,

        fn deinit(state: *State, allocator: std.mem.Allocator) void {
            allocator.free(state.path);
            state.active.deinit(allocator);
            for (state.waiters.items) |waiter| allocator.destroy(waiter);
            state.waiters.deinit(allocator);
            allocator.destroy(state);
        }
    };

    fn init(allocator: std.mem.Allocator) PathGate {
        return .{ .allocator = allocator };
    }

    fn deinit(gate: *PathGate) void {
        for (gate.states.items) |state| state.deinit(gate.allocator);
        gate.states.deinit(gate.allocator);
        gate.* = undefined;
    }

    fn find(gate: *PathGate, path: []const u8) ?*State {
        for (gate.states.items) |state| {
            if (std.mem.eql(u8, state.path, path)) return state;
        }
        return null;
    }

    fn getOrCreate(gate: *PathGate, path: []const u8) std.mem.Allocator.Error!*State {
        if (gate.find(path)) |state| return state;
        const state = try gate.allocator.create(State);
        errdefer gate.allocator.destroy(state);
        const owned_path = try gate.allocator.dupe(u8, path);
        errdefer gate.allocator.free(owned_path);
        state.* = .{
            .path = owned_path,
            .key = key_base + gate.next_key,
        };
        gate.next_key += 1;
        try gate.states.append(gate.allocator, state);
        return state;
    }

    fn owner(backend: *anyopaque, runtime: ?TaskRuntime) Owner {
        return .{
            .backend = backend,
            .task_id = if (runtime) |task_runtime| task_runtime.currentTaskId() else null,
        };
    }

    fn wait(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, state: *State) Error!void {
        const task_runtime = runtime orelse @panic("pathname contention requires an attached task runtime");
        const waiter = try gate.allocator.create(Waiter);
        var waiter_owned = true;
        errdefer if (waiter_owned) gate.allocator.destroy(waiter);
        waiter.* = .{
            .owner = backend,
            .task_owned = task_runtime.inTask(),
        };
        try state.waiters.append(gate.allocator, waiter);
        waiter_owned = false;
        if (waiter.task_owned) {
            task_runtime.blockCancelable(futex_module.waitKey(.file_lock, state.key)) catch |err| switch (err) {
                error.Canceled, error.SchedulerFailed => {
                    gate.removeWaiter(waiter);
                    return error.Canceled;
                },
            };
        } else {
            task_runtime.runUntilDone(&waiter.ready) catch {
                gate.removeWaiter(waiter);
                return error.Canceled;
            };
        }
        const aborted = waiter.aborted;
        gate.removeWaiter(waiter);
        if (aborted) return error.ProcessKilled;
    }

    fn acquire(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, path: []const u8) Error!void {
        const lease_owner = owner(backend, runtime);
        while (true) {
            const state = try gate.getOrCreate(path);
            errdefer gate.removeIfEmpty(state);
            if (state.reservation == null) {
                try state.active.append(gate.allocator, lease_owner);
                return;
            }
            try gate.wait(backend, runtime, state);
        }
    }

    fn release(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, path: []const u8) void {
        const state = gate.find(path) orelse unreachable;
        const lease_owner = owner(backend, runtime);
        for (state.active.items, 0..) |candidate, index| {
            if (!candidate.eql(lease_owner)) continue;
            _ = state.active.swapRemove(index);
            gate.wake(runtime, state);
            gate.removeIfEmpty(state);
            return;
        }
        unreachable;
    }

    fn lockExclusive(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, name: []const u8) Error!void {
        const lock_owner = owner(backend, runtime);
        while (true) {
            const state = try gate.getOrCreate(name);
            errdefer gate.removeIfEmpty(state);
            if (state.exclusive == null) {
                state.exclusive = lock_owner;
                return;
            }
            try gate.wait(backend, runtime, state);
        }
    }

    fn unlockExclusive(gate: *PathGate, runtime: ?TaskRuntime, name: []const u8) void {
        const state = gate.find(name) orelse unreachable;
        state.exclusive = null;
        // Every waiter registers before it blocks. Waking none would record
        // an empty wake, so an uncontended lock leaves no trace.
        if (state.waiters.items.len != 0) gate.wake(runtime, state);
        gate.removeIfEmpty(state);
    }

    fn reserve(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, first_path: []const u8, second_path: ?[]const u8) Error!void {
        const reservation_owner = owner(backend, runtime);
        var reserved = false;
        errdefer if (reserved) gate.releaseReservation(runtime, first_path, second_path);
        while (true) {
            const first = try gate.getOrCreate(first_path);
            errdefer gate.removeIfEmpty(first);
            const second = if (second_path) |path|
                if (std.mem.eql(u8, first_path, path)) first else try gate.getOrCreate(path)
            else
                null;
            errdefer if (second) |state| if (state != first) gate.removeIfEmpty(state);
            const blocked = if (first.reservation != null)
                first
            else if (second) |state|
                if (state.reservation != null) state else null
            else
                null;
            if (blocked) |state| {
                try gate.wait(backend, runtime, state);
                continue;
            }
            first.reservation = reservation_owner;
            if (second) |state| state.reservation = reservation_owner;
            reserved = true;
            while (first.active.items.len != 0 or if (second) |state| state.active.items.len != 0 else false) {
                const state = if (first.active.items.len != 0) first else second.?;
                try gate.wait(backend, runtime, state);
            }
            return;
        }
    }

    fn releaseReservation(gate: *PathGate, runtime: ?TaskRuntime, first_path: []const u8, second_path: ?[]const u8) void {
        const first = gate.find(first_path) orelse unreachable;
        first.reservation = null;
        gate.wake(runtime, first);
        if (second_path) |path| if (!std.mem.eql(u8, first_path, path)) {
            const second = gate.find(path) orelse unreachable;
            second.reservation = null;
            gate.wake(runtime, second);
            gate.removeIfEmpty(second);
        };
        gate.removeIfEmpty(first);
    }

    fn wake(_: *PathGate, runtime: ?TaskRuntime, state: *State) void {
        for (state.waiters.items) |waiter| waiter.ready = true;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(futex_module.waitKey(.file_lock, state.key), std.math.maxInt(usize));
        }
    }

    fn removeWaiter(gate: *PathGate, waiter: *Waiter) void {
        for (gate.states.items) |state| {
            for (state.waiters.items, 0..) |candidate, index| {
                if (candidate != waiter) continue;
                _ = state.waiters.swapRemove(index);
                gate.allocator.destroy(waiter);
                gate.removeIfEmpty(state);
                return;
            }
        }
        unreachable;
    }

    fn removeIfEmpty(gate: *PathGate, state: *State) void {
        if (state.active.items.len != 0 or state.reservation != null or state.exclusive != null or state.waiters.items.len != 0) return;
        for (gate.states.items, 0..) |candidate, index| {
            if (candidate != state) continue;
            _ = gate.states.swapRemove(index);
            state.deinit(gate.allocator);
            return;
        }
        unreachable;
    }

    fn retireInactive(gate: *PathGate, backend: *anyopaque, control: ?ProcessTaskControl, runtime: ?TaskRuntime) void {
        const task_control = control orelse return;
        var state_index: usize = 0;
        while (state_index < gate.states.items.len) {
            const state = gate.states.items[state_index];
            var changed = false;
            var active_index: usize = 0;
            while (active_index < state.active.items.len) {
                const lease_owner = state.active.items[active_index];
                if (lease_owner.backend != backend or lease_owner.task_id == null or task_control.taskActive(lease_owner.task_id.?)) {
                    active_index += 1;
                    continue;
                }
                _ = state.active.swapRemove(active_index);
                changed = true;
            }
            if (state.reservation) |reservation_owner| {
                if (reservation_owner.backend == backend and reservation_owner.task_id != null and !task_control.taskActive(reservation_owner.task_id.?)) {
                    state.reservation = null;
                    changed = true;
                }
            }
            if (state.exclusive) |exclusive_owner| {
                if (exclusive_owner.backend == backend and exclusive_owner.task_id != null and !task_control.taskActive(exclusive_owner.task_id.?)) {
                    state.exclusive = null;
                    changed = true;
                }
            }
            var waiter_index: usize = 0;
            while (waiter_index < state.waiters.items.len) {
                const waiter = state.waiters.items[waiter_index];
                if (waiter.owner != backend) {
                    waiter_index += 1;
                    continue;
                }
                if (!waiter.task_owned) {
                    waiter.aborted = true;
                    changed = true;
                    waiter_index += 1;
                    continue;
                }
                _ = state.waiters.swapRemove(waiter_index);
                gate.allocator.destroy(waiter);
                changed = true;
            }
            if (changed) gate.wake(runtime, state);
            if (state.active.items.len == 0 and state.reservation == null and state.exclusive == null and state.waiters.items.len == 0) {
                _ = gate.states.swapRemove(state_index);
                state.deinit(gate.allocator);
            } else {
                state_index += 1;
            }
        }
    }
};

pub const FutexWaitResult = futex_module.FutexWaitResult;
pub const FutexWaitSet = futex_module.FutexWaitSet;
pub const ProcessId = @import("task.zig").ProcessId;
pub const ProcessTaskControl = @import("task.zig").ProcessTaskControl;
pub const TaskRuntime = @import("task.zig").TaskRuntime;

pub const FileStore = struct {
    files: std.ArrayList(*Backend.FileMeta) = .empty,
    /// Inodes that a Unix socket bind created. The kind belongs to the
    /// inode, not to a path's cached entry, so a crash that brings back a
    /// socket at a path some other file took keeps it a socket.
    socket_inodes: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn deinit(self: *FileStore, allocator: std.mem.Allocator) void {
        for (self.files.items) |meta| {
            meta.deinit(allocator);
            allocator.destroy(meta);
        }
        self.files.deinit(allocator);
        self.socket_inodes.deinit(allocator);
    }
};

pub const Backend = struct {
    allocator: std.mem.Allocator,
    world: *World,
    disk: disk_module.Disk,
    sector_size: u64,
    network_control: network_module.AnyNetworkControl = network_module.AnyNetworkControl.unavailable(),
    process_registry: ?*ProcessRegistry = null,
    process_node: ?network_module.NodeId = null,
    process_alive: bool = true,
    /// Restarts of this node's process; evidence names the incarnation.
    incarnation: u64 = 0,
    /// Index of this host's storage domain in the process registry.
    storage_domain: usize = 0,
    /// The domain's id (its lowest host) when there are several domains,
    /// so evidence can name it; null for one shared domain.
    storage_domain_id: ?u16 = null,
    next_network_node: network_module.NodeId = 0,
    futex_wait_set: ?FutexWaitSet = null,
    task_runtime: ?TaskRuntime = null,
    /// Everything this process owns, a column per kind.
    resources: Resources = .{},
    next_group_id: usize = 1,
    next_futex_key: usize = 1,
    /// File metadata, locks, and path leases of a backend that no process
    /// registry places in a storage domain.
    local_domain: DomainStorage,
    next_handle: SocketHandle = 1000,
    next_ephemeral_port: u16 = ephemeral_port_min,
    next_batch_key: usize = 1,
    /// Bytes that child processes wrote to inherited stdout and stderr.
    inherited_output: std.ArrayList(u8) = .empty,
    next_pid: i32 = 100,
    programs: []const child_module.Program = &.{},

    /// The resources one process owns, a column per kind, each entry with its
    /// owner (`resources.Owner`). Stopping, reaping, leak inventory, and deinit walk these
    /// columns in fixed orders (see `resources.zig`); exit order is
    /// trace-visible.
    pub const Resources = struct {
        /// Sockets, files, and pipe ends, in the shared handle space.
        handles: std.ArrayList(HandleEntry) = .empty,
        directory_handles: std.ArrayList(DirectoryHandle) = .empty,
        /// Future result records live until their caller awaits or cancels
        /// them, so they outlive a stopped process.
        async_futures: std.ArrayList(*AsyncFuture) = .empty,
        /// Task-only async contexts, retired when their task completes or is
        /// killed, independently of the future result record.
        async_closures: std.ArrayList(*AsyncClosure) = .empty,
        group_closures: std.ArrayList(*GroupClosure) = .empty,
        group_states: std.ArrayList(*GroupState) = .empty,
        /// Logical keys of the futexes this process's tasks wait on.
        futex_keys: std.ArrayList(FutexKeyEntry) = .empty,
        /// Operation-scoped buffers (sector scratch, path copies) held across
        /// disk-latency suspension points. A task killed while parked never
        /// runs its defers, so the reaper frees them.
        op_scratch: std.ArrayList(OpScratch) = .empty,
        /// Tasks parked in a `Batch` await, keyed by the socket and pipe
        /// handles they watch, so a readiness wake on any of them reaches
        /// the batch.
        batch_waiters: std.ArrayList(BatchWaiter) = .empty,
        /// Waits on a child's future through `waitFutureDone`. An orphaned
        /// future is freed only once none remain.
        future_waits: std.ArrayList(FutureWait) = .empty,
        children: std.ArrayList(*child_module.Child) = .empty,
        /// Children a node stop discarded, kept until their own task ends:
        /// the task that triggered the stop runs on until it suspends or
        /// returns, and its program still writes to its `Child`.
        discarded_children: std.ArrayList(*child_module.Child) = .empty,
        /// Tasks parked on a pipe end. An end is freed only once none remain.
        pipe_waits: std.ArrayList(PipeWait) = .empty,
        /// Pipe ends a node stop closed while a caller that survives the
        /// stop, such as the harness, still waited on them.
        detached_pipe_ends: std.ArrayList(DetachedPipeEnd) = .empty,
        /// Extra holders of a handle: children it was passed to as `.file`
        /// stdio or through `inherit_files` and `inherit_dirs`. A handle
        /// closes only once its last holder closes it.
        handle_holds: std.ArrayList(HandleHold) = .empty,
    };

    /// Every column's kind, in the order each phase of `resources.zig` visits
    /// them. Exit and leak order are trace-visible. A column without a kind
    /// does not compile.
    const resource_kinds = .{
        HandleKind,
        FutureKind,
        AsyncClosureKind,
        GroupClosureKind,
        ChildKind,
        GroupStateKind,
        DirectoryKind,
        FutexKeyKind,
        ScratchKind,
        BatchWaitKind,
        FutureWaitKind,
        DiscardedChildKind,
        PipeWaitKind,
        DetachedPipeEndKind,
        HandleHoldKind,
    };
    const lifecycle = resources_module.Lifecycle(Backend, Resources, resource_kinds);

    const HandleKind = struct {
        pub const field = "handles";
        pub const Entry = HandleEntry;
        pub const scope: Scope = .process;

        /// Files and pipe ends close. Listeners stop and reset their queued
        /// connections; connections close with a reset. A socket a task
        /// still waits on stays, closed, until `reap_stopped`.
        pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
            backend.exitHandles();
        }

        pub fn reap_stopped(backend: *Backend, _: *std.ArrayList(Entry)) void {
            backend.retireClosedNetHandlesAfterTaskKill();
        }

        pub fn leaks(backend: *Backend, column: *std.ArrayList(Entry), node: usize) !bool {
            var leaked = false;
            for (column.items) |entry| {
                const path: []const u8 = switch (entry.state) {
                    .file => |file_state| switch (file_state.target) {
                        .file => |index| backend.currentFilePath(backend.fileStore().files.items[index]),
                        .directory => |directory| directory.path,
                    },
                    .listener => |listener_state| if (listener_state.closed)
                        continue
                    else if (listener_state.unix) |binding| switch (binding) {
                        .path => |index| backend.currentFilePath(backend.fileStore().files.items[index]),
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
            backend.deinitHandleState(entry.state);
        }
    };

    const FutureKind = struct {
        pub const field = "async_futures";
        pub const Entry = *AsyncFuture;
        pub const scope: Scope = .collector;

        /// Unblock awaiters with a zeroed result; the record stays until
        /// collected.
        pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
            for (column.items) |future| future.cancelForKill();
        }

        pub fn deinit_entry(backend: *Backend, future: Entry) void {
            future.destroy(backend.allocator);
        }
    };

    const AsyncClosureKind = struct {
        pub const field = "async_closures";
        pub const Entry = *AsyncClosure;
        pub const scope: Scope = .task;

        pub fn release(backend: *Backend, closure: Entry) void {
            closure.destroy(backend.allocator);
        }

        pub const deinit_entry = release;
    };

    const GroupClosureKind = struct {
        pub const field = "group_closures";
        pub const Entry = *GroupClosure;
        pub const scope: Scope = .task;

        /// Detach every member from its group, completing the group.
        pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
            for (column.items) |closure| closure.cancelForKill();
        }

        /// A member still attached to its group finishes on its own path.
        pub fn reapable(closure: Entry) bool {
            return closure.state == null;
        }

        pub fn release(backend: *Backend, closure: Entry) void {
            closure.destroy(backend.allocator);
        }

        pub const deinit_entry = release;
    };

    const ChildKind = struct {
        pub const field = "children";
        pub const Entry = *child_module.Child;
        pub const scope: Scope = .process;

        /// Children die with their parent's tasks.
        pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
            child_ops.discardChildren(backend);
        }

        pub fn leaks(backend: *Backend, column: *std.ArrayList(Entry), node: usize) !bool {
            for (column.items) |child| {
                try backend.world.recordFields("resource.leak", &.{
                    traceField("node", .{ .uint = node }),
                    traceField("kind", .{ .text = "child" }),
                    traceField("handle", .{ .uint = @intCast(child.pid) }),
                    traceField("path", .{ .text = child.program.name }),
                });
            }
            return column.items.len != 0;
        }

        pub fn deinit_entry(backend: *Backend, child: Entry) void {
            child.deinit(backend.allocator);
        }
    };

    const GroupStateKind = struct {
        pub const field = "group_states";
        pub const Entry = *GroupState;
        pub const scope: Scope = .process;

        /// Release completed groups while their owning task stacks are still
        /// mapped; a task killed inside `Group.await` never resumes to
        /// release its state itself.
        pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
            backend.releaseCompletedGroupStatesForKill();
        }

        pub fn deinit_entry(backend: *Backend, state: Entry) void {
            backend.allocator.destroy(state);
        }
    };

    const DirectoryKind = struct {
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

    const FutexKeyKind = struct {
        pub const field = "futex_keys";
        pub const Entry = FutexKeyEntry;
        pub const scope: Scope = .process;

        /// Every waiter was a task of the stopped process.
        pub fn reap_stopped(_: *Backend, column: *std.ArrayList(Entry)) void {
            column.clearRetainingCapacity();
        }
    };

    const ScratchKind = struct {
        pub const field = "op_scratch";
        pub const Entry = OpScratch;
        pub const scope: Scope = .task;

        pub fn release(backend: *Backend, entry: Entry) void {
            backend.allocator.free(entry.buffer);
        }

        pub const deinit_entry = release;
    };

    const BatchWaitKind = struct {
        pub const field = "batch_waiters";
        pub const Entry = BatchWaiter;
        pub const scope: Scope = .task;

        pub fn release(_: *Backend, _: Entry) void {}
    };

    const FutureWaitKind = struct {
        pub const field = "future_waits";
        pub const Entry = FutureWait;
        pub const scope: Scope = .task;

        pub fn release(_: *Backend, _: Entry) void {}
    };

    pub const FutureWait = struct {
        owner: ResourceOwner,
        future: *AsyncFuture,
    };

    const DiscardedChildKind = struct {
        pub const field = "discarded_children";
        pub const Entry = *child_module.Child;
        pub const scope: Scope = .task;

        /// Its task ended: nothing reads the child or its future's result
        /// slot from that side any more.
        pub fn release(backend: *Backend, child: Entry) void {
            backend.orphanFuture(child.future.any_future.?);
            child.deinit(backend.allocator);
        }

        pub fn deinit_entry(backend: *Backend, child: Entry) void {
            child.deinit(backend.allocator);
        }
    };

    const PipeWaitKind = struct {
        pub const field = "pipe_waits";
        pub const Entry = PipeWait;
        pub const scope: Scope = .task;

        /// `reapEndedTasks` frees the ends left idle afterwards.
        pub fn release(_: *Backend, _: Entry) void {}
    };

    pub const PipeWait = struct {
        owner: ResourceOwner,
        end: *pipe_module.End,
    };

    const DetachedPipeEndKind = struct {
        pub const field = "detached_pipe_ends";
        pub const Entry = DetachedPipeEnd;
        pub const scope: Scope = .collector;

        pub fn deinit_entry(backend: *Backend, entry: Entry) void {
            pipe_ops.destroyEnd(backend.allocator, entry.end);
        }
    };

    pub const DetachedPipeEnd = struct {
        owner: ResourceOwner,
        end: *pipe_module.End,
    };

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

    const HandleHoldKind = struct {
        pub const field = "handle_holds";
        pub const Entry = HandleHold;
        pub const scope: Scope = .process;

        /// Every handle closes with the process, so its holds go too.
        pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
            column.clearRetainingCapacity();
        }
    };

    pub const BatchWaiter = struct {
        owner: ResourceOwner,
        handle: u64,
        key: usize,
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

    pub const FileMeta = struct {
        path: []u8,
        inode: Io.File.INode,
        len: u64 = 0,
        mtime: Io.Timestamp = .zero,
        atime: Io.Timestamp = .zero,
        mode: ?u32 = null,
        deleted: bool = false,
        /// Set when a disk crash invalidates cached state. Length, timestamps,
        /// and permissions are re-derived from disk truth on next touch.
        stale: bool = false,

        fn deinit(self: *FileMeta, allocator: std.mem.Allocator) void {
            allocator.free(self.path);
            self.* = undefined;
        }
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

    const OpScratch = struct {
        owner: ResourceOwner,
        buffer: []u8,
    };

    const FutexKeyEntry = struct {
        owner: ResourceOwner,
        address: usize,
        key: usize,
        waiters: usize = 0,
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

        fn matches(binding: UnixBinding, other: UnixBinding) bool {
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
        /// Engine connection, when a network is configured. Without one the
        /// connection is an in-memory pipe to `peer`.
        tcp: ?u64 = null,
        /// A Unix-domain stream: always an in-memory pipe, and it reports a
        /// closed peer as a host Unix socket does.
        unix: bool = false,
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

        fn deinit(self: *FileState, allocator: std.mem.Allocator) void {
            switch (self.target) {
                .file => {},
                .directory => |directory| allocator.free(directory.path),
            }
            allocator.destroy(self);
        }
    };

    pub const FileMetaRename = struct {
        entry: ?Entry = null,
        replaced: ?usize = null,

        pub const Entry = struct {
            index: usize,
            path: []u8,
        };

        pub fn deinit(self: *FileMetaRename, allocator: std.mem.Allocator) void {
            if (self.entry) |entry| allocator.free(entry.path);
            self.* = undefined;
        }
    };

    /// The storage domain this process's host belongs to.
    pub fn domainStorage(self: *Backend) *DomainStorage {
        return if (self.process_registry) |registry| &registry.domains[self.storage_domain] else &self.local_domain;
    }

    pub fn fileStore(self: *Backend) *FileStore {
        return &self.domainStorage().files;
    }

    pub fn refreshFileMeta(self: *Backend, meta: *FileMeta) void {
        if (meta.stale) return; // Crash recovery rediscovery retains its existing contract.
        if (self.disk.vtable.inspect) |inspect| {
            if (inspect(self.disk.ptr, meta.inode)) |snapshot| {
                meta.len = snapshot.size;
                meta.mtime = Io.Timestamp.fromNanoseconds(@intCast(snapshot.mtime_ns));
                meta.atime = Io.Timestamp.fromNanoseconds(@intCast(snapshot.atime_ns));
                meta.mode = snapshot.mode;
            } else {
                meta.deleted = true;
                meta.len = 0;
            }
        }
    }

    pub fn currentFilePath(self: *Backend, meta: *const FileMeta) []const u8 {
        if (self.disk.vtable.inspect) |inspect| {
            if (inspect(self.disk.ptr, meta.inode)) |snapshot| return snapshot.path;
        }
        return meta.path;
    }

    /// Correlate a fault-induced disk error with the `std.Io` error the
    /// application receives, naming the node, incarnation, operation, modeled
    /// cause, and the fault event and decision that caused it. Errors that are
    /// not fault effects pass through unrecorded.
    ///
    /// Only fired faults raise these causes: `ReadError` and `WriteError`
    /// immediately after their fault roll, and `DiskCrashed` after a crash.
    /// `NoSpaceLeft` comes from the configured capacity, not a fault, so it
    /// is excluded rather than credited to whichever fault fired last.
    pub fn faultEffect(
        self: *Backend,
        comptime operation: []const u8,
        cause: disk_module.DiskError,
        mapped: anytype,
    ) @TypeOf(mapped) {
        switch (cause) {
            error.ReadError, error.WriteError, error.DiskCrashed => {},
            else => return mapped,
        }
        // A crashed disk names its own domain's crash, not whichever fault
        // fired last anywhere in the world.
        const domain_crash = if (cause == error.DiskCrashed) self.domainStorage().crash_fault else null;
        // An error with no fired fault behind it is not a fault effect.
        const fault = domain_crash orelse self.world.last_fault orelse return mapped;
        self.world.recordFields("io.fault_effect", &.{
            traceField("node", .{ .uint = self.process_node orelse 0 }),
            traceField("incarnation", .{ .uint = self.incarnation }),
            traceField("operation", .{ .literal = operation }),
            traceField("cause", .{ .literal = @errorName(cause) }),
            traceField("error", .{ .literal = @errorName(mapped) }),
            traceField("fault_event", .{ .uint = fault.event }),
            if (fault.decision) |decision| traceField("decision", .{ .uint = decision }) else traceField("decision", .{ .literal = "none" }),
        }) catch |err| self.world.latchRecordingFailure(err);
        return mapped;
    }

    /// Note an operation the simulator does not model before failing it.
    pub fn unmodeled(self: *Backend, comptime operation: []const u8) void {
        self.world.noteUnmodeled(operation, self.process_node orelse 0, self.incarnation);
    }

    pub fn init(allocator: std.mem.Allocator, world: *World, disk: disk_module.Disk, sector_size: u64) Backend {
        return .{
            .allocator = allocator,
            .world = world,
            .disk = disk,
            .sector_size = sector_size,
            .local_domain = .init(allocator),
        };
    }

    pub fn deinit(self: *Backend) void {
        // Handles close before the domain goes: closing a file releases its
        // lock in the domain.
        lifecycle.deinit(self, &self.resources, self.allocator);
        self.local_domain.deinit(self.allocator);
        self.inherited_output.deinit(self.allocator);
        self.* = undefined;
    }

    /// The owner of a resource the whole process shares.
    pub fn processOwner(self: *const Backend) ResourceOwner {
        return .{ .incarnation = self.incarnation };
    }

    /// The owner of a resource only the calling task can release.
    pub fn taskOwner(self: *Backend) ResourceOwner {
        return .{ .incarnation = self.incarnation, .task = self.currentTaskId() };
    }

    /// Allocate an operation-scoped buffer that survives task kill without
    /// leaking. Pair with `freeOpScratch` on the normal path.
    pub fn allocOpScratch(self: *Backend, len: usize) std.mem.Allocator.Error![]u8 {
        const buffer = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(buffer);
        try self.resources.op_scratch.append(self.allocator, .{
            .owner = self.taskOwner(),
            .buffer = buffer,
        });
        return buffer;
    }

    /// Register an externally allocated operation-scoped buffer for
    /// kill-safe cleanup. On failure the caller still owns the buffer.
    pub fn registerOpScratch(self: *Backend, buffer: []u8) std.mem.Allocator.Error!void {
        try self.resources.op_scratch.append(self.allocator, .{
            .owner = self.taskOwner(),
            .buffer = buffer,
        });
    }

    pub fn freeOpScratch(self: *Backend, buffer: []const u8) void {
        self.releaseOpScratch(buffer);
        self.allocator.free(buffer);
    }

    /// Unregister a buffer whose ownership moved elsewhere (for example into
    /// `FileMeta`) without freeing it.
    pub fn releaseOpScratch(self: *Backend, buffer: []const u8) void {
        for (self.resources.op_scratch.items, 0..) |candidate, index| {
            if (candidate.buffer.ptr == buffer.ptr) {
                _ = self.resources.op_scratch.swapRemove(index);
                return;
            }
        }
        unreachable; // released a buffer that was never registered
    }

    fn currentTaskId(self: *Backend) ?u64 {
        const runtime = self.task_runtime orelse return null;
        return runtime.currentTaskId();
    }

    pub fn io(self: *Backend) Io {
        return .{
            .userdata = self,
            .vtable = &sim_vtable,
        };
    }

    /// The TCP-lite engine when the network runs `tcp_v1`.
    pub fn tcpEngine(self: *const Backend) ?*network_module.internal.TcpEngine {
        return network_module.internal.tcpEngineFromControl(self.network_control);
    }

    pub fn processIsAlive(self: *const Backend) bool {
        return self.process_alive;
    }

    pub fn attachFutexWaitSet(self: *Backend, wait_set: FutexWaitSet) void {
        self.futex_wait_set = wait_set;
    }

    /// Attach a cooperative task runtime, enabling `Io.async` and
    /// `Io.concurrent` to spawn deterministic scheduler tasks.
    pub fn attachTaskRuntime(self: *Backend, runtime: TaskRuntime) void {
        self.task_runtime = runtime;
    }

    pub fn attachNetworkControl(self: *Backend, control: network_module.AnyNetworkControl) void {
        self.network_control = control;
    }

    pub fn attachProcessRegistry(self: *Backend, registry: *ProcessRegistry, node: network_module.NodeId) void {
        self.process_registry = registry;
        self.process_node = node;
    }

    fn findFutexKeyEntry(self: *Backend, address: usize) ?usize {
        for (self.resources.futex_keys.items, 0..) |entry, index| {
            if (entry.address == address) return index;
        }
        return null;
    }

    /// Keys are numbered across the world when a registry is attached, so
    /// the keys in traces do not depend on which process waits.
    fn allocateFutexKey(self: *Backend) usize {
        const next = if (self.process_registry) |registry| &registry.next_futex_key else &self.next_futex_key;
        const key = next.*;
        next.* += 1;
        return key;
    }

    pub fn beginFutexWait(self: *Backend, ptr: *const u32) usize {
        const address = @intFromPtr(ptr);
        // Sim futexes key by pointer identity within a process. If an
        // allocator later reuses the address for a different futex after all
        // old waiters are gone, a fresh logical key is also valid: no live
        // wait can observe the old key. Raw addresses never enter traces.
        const keys = &self.resources.futex_keys;
        if (self.findFutexKeyEntry(address)) |index| {
            keys.items[index].waiters += 1;
            return futex_module.waitKey(.futex, keys.items[index].key);
        }

        const key = self.allocateFutexKey();
        keys.append(self.allocator, .{
            .owner = self.processOwner(),
            .address = address,
            .key = key,
            .waiters = 1,
        }) catch @panic("failed to allocate sim futex key");
        return futex_module.waitKey(.futex, key);
    }

    pub fn endFutexWait(self: *Backend, ptr: *const u32) void {
        const keys = &self.resources.futex_keys;
        const index = self.findFutexKeyEntry(@intFromPtr(ptr)) orelse unreachable;
        std.debug.assert(keys.items[index].waiters > 0);
        keys.items[index].waiters -= 1;
        if (keys.items[index].waiters == 0) _ = keys.swapRemove(index);
    }

    pub fn futexWakeKey(self: *Backend, ptr: *const u32) ?usize {
        const index = self.findFutexKeyEntry(@intFromPtr(ptr)) orelse return null;
        return futex_module.waitKey(.futex, self.resources.futex_keys.items[index].key);
    }

    pub fn listenerWaitKey(_: *Backend, handle: SocketHandle) usize {
        return futex_module.waitKey(.listener, @intCast(handle));
    }

    pub fn connectionWaitKey(_: *Backend, handle: SocketHandle) usize {
        return futex_module.waitKey(.connection, @intCast(handle));
    }

    pub fn sleepWaitKey(_: *Backend) usize {
        return futex_module.waitKey(.sleep, 0);
    }

    /// Wake tasks blocked on a connection handle becoming ready, if a
    /// scheduler is attached. No-op in the bare-backend case.
    pub fn wakeBatchWaiters(self: *Backend, handle: u64) void {
        const wait_set = self.futex_wait_set orelse return;
        for (self.resources.batch_waiters.items) |waiter| {
            if (waiter.handle == handle) _ = wait_set.wake(waiter.key, std.math.maxInt(usize));
        }
    }

    pub fn wakeConnection(self: *Backend, handle: SocketHandle, count: usize) void {
        if (self.futex_wait_set) |wait_set| {
            _ = wait_set.wake(self.connectionWaitKey(handle), count);
        }
    }

    /// A harness fault change (clog, unclog, fault add or heal) wakes every
    /// reader on the node so it recomputes readiness.
    pub fn wakeConnectionsForNode(self: *Backend, node: network_module.NodeId) void {
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .connection => |connection_state| {
                if (connection_state.node == node) {
                    self.wakeConnection(entry.handle, std.math.maxInt(usize));
                }
            },
            .listener, .file, .pipe => {},
        };
    }

    /// Wake tasks blocked on a listener handle becoming ready, if a
    /// scheduler is attached. No-op in the bare-backend case.
    pub fn wakeListener(self: *Backend, handle: SocketHandle, count: usize) void {
        if (self.futex_wait_set) |wait_set| {
            _ = wait_set.wake(self.listenerWaitKey(handle), count);
        }
    }

    pub fn allocateNetworkNode(self: *Backend) error{NetworkDown}!?network_module.NodeId {
        if (!self.process_alive) return error.NetworkDown;
        const process_count = network_module.internal.processCountFromControl(self.network_control) orelse return null;
        if (self.process_node) |node| {
            if (@as(usize, node) >= process_count) return error.NetworkDown;
            return node;
        }

        if (@as(usize, self.next_network_node) >= process_count) return error.NetworkDown;
        const node = self.next_network_node;
        self.next_network_node += 1;
        return node;
    }

    pub fn createHandle(self: *Backend, state: HandleEntry.State) std.mem.Allocator.Error!SocketHandle {
        const handle = self.allocateHandle();
        try self.resources.handles.append(self.allocator, .{
            .owner = self.processOwner(),
            .handle = handle,
            .state = state,
            .program = child_ops.callerPid(self),
        });
        return handle;
    }

    /// The process ID of the simulated program whose task is calling, or
    /// null outside any program.
    pub fn callerPid(self: *Backend) ?i64 {
        return child_ops.callerPid(self);
    }

    /// The program that started a task other than a program's main task,
    /// if one did.
    pub fn taskProgram(self: *Backend, task_id: u64) ?i64 {
        for (self.resources.async_futures.items) |future| {
            if (future.task_id == task_id and !future.done) return future.program;
        }
        for (self.resources.group_closures.items) |closure| {
            if (closure.task_id == task_id) return closure.program;
        }
        return null;
    }

    /// Cancels the tasks that the program with `pid` started, as its exit
    /// or a fatal signal ends its threads. The children it spawned are
    /// processes of their own and run on.
    pub fn cancelProgramTasks(self: *Backend, pid: i64) void {
        const runtime = self.task_runtime orelse return;
        futures: for (self.resources.async_futures.items) |future| {
            if (future.program != pid or future.done) continue;
            for (self.resources.children.items) |child| {
                if (child.task_id == future.task_id) continue :futures;
            }
            runtime.requestCancel(future.task_id);
        }
        for (self.resources.group_closures.items) |closure| {
            if (closure.program == pid and closure.task_id != std.math.maxInt(u64)) runtime.requestCancel(closure.task_id);
        }
    }

    /// Makes the program with `pid` the primary holder of a handle, such
    /// as a child's end of its stdio, which the parent created.
    pub fn tagProgramHandle(self: *Backend, handle: Io.File.Handle, pid: i64) void {
        const entry = self.findEntry(@intCast(handle)) orelse return;
        entry.program = pid;
    }

    /// Whether a file, pipe end, socket, or (with `directory`) directory
    /// handle is open.
    pub fn handleOpen(self: *Backend, handle: u64, directory: bool) bool {
        if (directory) {
            for (self.resources.directory_handles.items) |entry| {
                if (entry.handle == handle) return true;
            }
            return false;
        }
        return self.findEntry(@intCast(handle)) != null;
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
                if (entry.handle == handle) return &entry.program;
            }
            return null;
        }
        const entry = self.findEntry(@intCast(handle)) orelse return null;
        return &entry.program;
    }

    /// Drops `caller`'s hold on a handle. Returns whether the handle must
    /// now close: the caller held it last, or nobody shares it. A caller
    /// that does not hold a shared handle drops nothing, as closing a
    /// descriptor a process never had fails with `EBADF`.
    pub fn releaseHandleHold(self: *Backend, handle: u64, directory: bool, caller: ?i64) bool {
        if (self.findHandleHold(handle, directory, caller, false)) |index| {
            _ = self.resources.handle_holds.swapRemove(index);
            return false;
        }
        const shared = self.findHandleHold(handle, directory, null, true) orelse return true;
        const primary = self.primaryHolder(handle, directory) orelse return true;
        if (primary.* != caller) return false;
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
                if (!self.releaseHandleHold(@intCast(handle), false, pid)) continue :outer;
                entry.program = null;
                switch (entry.state) {
                    .file => self.retireFileHandle(@intCast(handle)),
                    .pipe => pipe_ops.closeHandle(self, @intCast(handle)),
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
            if (!self.releaseHandleHold(@intCast(entry.handle), true, pid)) continue;
            var removed = self.resources.directory_handles.swapRemove(index);
            removed.deinit(self.allocator);
        }
    }

    fn allocateHandle(self: *Backend) SocketHandle {
        if (self.process_registry) |registry| return registry.allocateHandle();
        const handle = self.next_handle;
        self.next_handle += 1;
        return handle;
    }

    fn allocateGroupId(self: *Backend) usize {
        if (self.process_registry) |registry| return registry.allocateGroupId();
        const id = self.next_group_id;
        self.next_group_id += 1;
        return id;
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

    fn retireHandleAt(self: *Backend, index: usize) void {
        const entry = self.resources.handles.swapRemove(index);
        self.dropHandleHolds(@intCast(entry.handle), false);
        self.deinitHandleState(entry.state);
    }

    fn closeConnectionState(
        self: *Backend,
        handle: SocketHandle,
        connection_state: *ConnectionState,
        reset_peer: bool,
    ) void {
        connection_state.closed = true;
        if (connection_state.tcp) |id| {
            if (self.tcpEngine()) |engine| engine.close(id);
            self.wakeConnection(handle, std.math.maxInt(usize));
            // Engine.close detaches the application handle before sending
            // FIN, so its notifier cannot wake batches watching this socket.
            self.wakeBatchWaiters(@intCast(handle));
            return;
        }
        self.wakeConnection(handle, std.math.maxInt(usize));
        if (connection_state.unix) self.wakeBatchWaiters(@intCast(handle));
        if (connection_state.peer) |peer| {
            // A Unix socket closed with unread data resets its peer, as
            // Linux reports ECONNRESET to the peer's next read.
            if (reset_peer or (connection_state.unix and connection_state.inbox.items.len > 0)) {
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
            if (connection_state.unix) peer.backend.wakeBatchWaiters(@intCast(peer.handle));
        }
    }

    fn closePendingConnections(self: *Backend, listener_state: *ListenerState) void {
        while (listener_state.pending.items.len > 0) {
            const pending_handle = listener_state.pending.pop().?;
            for (self.resources.handles.items, 0..) |entry, index| {
                if (entry.handle != pending_handle) continue;
                switch (entry.state) {
                    .connection => |connection_state| {
                        self.closeConnectionState(pending_handle, connection_state, true);
                        if (connection_state.waiters == 0) {
                            self.retireHandleAt(index);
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
        const socket_handle: SocketHandle = @intCast(handle);
        for (self.resources.handles.items, 0..) |entry, index| switch (entry.state) {
            .file, .pipe => if (entry.handle == socket_handle) {
                self.retireHandleAt(index);
                return;
            },
            .listener, .connection => {},
        };
    }

    pub fn pipeEnd(self: *Backend, handle: Io.File.Handle) ?*pipe_module.End {
        return switch ((self.findEntry(@intCast(handle)) orelse return null).state) {
            .listener, .connection, .file => null,
            .pipe => |end| end,
        };
    }

    /// Sends `signal` to the children that `target` selects. Returns how
    /// many it selected.
    pub fn signalChildren(self: *Backend, target: child_module.SignalTarget, signal: child_module.Signal) usize {
        return child_ops.signal(self, target, signal);
    }

    pub fn futureTaskId(_: *Backend, any_future: *Io.AnyFuture) u64 {
        const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
        return future.task_id;
    }

    /// Requests cancellation of the future's task without waiting for it.
    pub fn requestFutureCancel(_: *Backend, any_future: *Io.AnyFuture) void {
        requestCancel(@ptrCast(@alignCast(any_future)));
    }

    /// Waits until the future's task has finished, without collecting its
    /// result. Unlike `await`, a canceled wait leaves the task running.
    pub fn waitFutureDone(self: *Backend, any_future: *Io.AnyFuture, cancelable: bool) Io.Cancelable!void {
        const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
        const wait: FutureWait = .{ .owner = self.taskOwner(), .future = future };
        self.resources.future_waits.append(self.allocator, wait) catch {
            // Unregistered, the wait could outlive the record; keep it.
            future.pinned = true;
            return waitDone(future, if (cancelable) .cancelable else .uncancelable);
        };
        defer {
            for (self.resources.future_waits.items, 0..) |entry, index| {
                if (entry.future == future and std.meta.eql(entry.owner, wait.owner)) {
                    _ = self.resources.future_waits.swapRemove(index);
                    break;
                }
            }
            self.reclaimOrphanedFutures();
        }
        try waitDone(future, if (cancelable) .cancelable else .uncancelable);
    }

    /// Records that the calling task waits on `end`, and returns the wait
    /// for `endPipeWait`. Reserves room to detach every waited-on end, so a
    /// node stop never fails to keep one.
    pub fn beginPipeWait(self: *Backend, end: *pipe_module.End) std.mem.Allocator.Error!PipeWait {
        const wait: PipeWait = .{ .owner = self.taskOwner(), .end = end };
        try self.resources.pipe_waits.append(self.allocator, wait);
        errdefer _ = self.resources.pipe_waits.pop();
        try self.resources.detached_pipe_ends.ensureTotalCapacity(
            self.allocator,
            self.resources.detached_pipe_ends.items.len + self.resources.pipe_waits.items.len,
        );
        return wait;
    }

    /// Ends `wait`, and frees its end if it closed and this was the last
    /// wait on it. The wait keeps the owner it began with: a restart while
    /// a caller outside the node waits changes the node's incarnation.
    pub fn endPipeWait(self: *Backend, wait: PipeWait) void {
        const end = wait.end;
        for (self.resources.pipe_waits.items, 0..) |candidate, index| {
            if (std.meta.eql(candidate, wait)) {
                _ = self.resources.pipe_waits.swapRemove(index);
                break;
            }
        }
        self.releaseIdlePipeEnd(end);
    }

    pub fn hasPipeWait(self: *const Backend, end: *const pipe_module.End) bool {
        for (self.resources.pipe_waits.items) |wait| {
            if (wait.end == end) return true;
        }
        return false;
    }

    /// Frees `end` once it is closed and nothing waits on it, from the
    /// handle table or from the ends a node stop detached.
    fn releaseIdlePipeEnd(self: *Backend, end: *pipe_module.End) void {
        if (!end.closed or self.hasPipeWait(end)) return;
        for (self.resources.handles.items, 0..) |entry, index| switch (entry.state) {
            .pipe => |candidate| if (candidate == end) return self.retireHandleAt(index),
            .listener, .connection, .file => {},
        };
        for (self.resources.detached_pipe_ends.items, 0..) |entry, index| {
            if (entry.end != end) continue;
            _ = self.resources.detached_pipe_ends.swapRemove(index);
            pipe_ops.destroyEnd(self.allocator, end);
            return;
        }
    }

    /// Frees the closed pipe ends whose last waits belonged to killed tasks.
    fn reclaimIdlePipeEnds(self: *Backend) void {
        var index: usize = 0;
        while (index < self.resources.handles.items.len) {
            switch (self.resources.handles.items[index].state) {
                .pipe => |end| if (end.closed and !self.hasPipeWait(end)) {
                    self.retireHandleAt(index);
                    continue;
                },
                .listener, .connection, .file => {},
            }
            index += 1;
        }
        index = 0;
        while (index < self.resources.detached_pipe_ends.items.len) {
            const end = self.resources.detached_pipe_ends.items[index].end;
            if (self.hasPipeWait(end)) {
                index += 1;
                continue;
            }
            _ = self.resources.detached_pipe_ends.swapRemove(index);
            pipe_ops.destroyEnd(self.allocator, end);
        }
    }

    /// Marks a future whose collector is gone, such as the future of a
    /// child that a node stop discarded. It is freed once it is done and
    /// nothing waits on it.
    pub fn orphanFuture(_: *Backend, any_future: *Io.AnyFuture) void {
        const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
        future.orphaned = true;
    }

    fn reclaimOrphanedFutures(self: *Backend) void {
        var index: usize = 0;
        next: while (index < self.resources.async_futures.items.len) {
            const future = self.resources.async_futures.items[index];
            if (!future.orphaned or future.pinned or !future.done) {
                index += 1;
                continue;
            }
            for (self.resources.future_waits.items) |wait| {
                if (wait.future == future) {
                    index += 1;
                    continue :next;
                }
            }
            _ = self.resources.async_futures.swapRemove(index);
            future.destroy(self.allocator);
        }
    }

    pub fn retireNetHandle(self: *Backend, handle: SocketHandle) void {
        for (self.resources.handles.items, 0..) |entry, index| {
            if (entry.handle != handle) continue;
            switch (entry.state) {
                .listener => |listener_state| {
                    listener_state.closed = true;
                    if (listener_state.tcp) |id| {
                        if (self.tcpEngine()) |engine| engine.closeListener(id);
                    }
                    self.unregisterListener(handle);
                    self.wakeListener(handle, std.math.maxInt(usize));
                    self.closePendingConnections(listener_state);
                    if (listener_state.waiters != 0) return;
                    self.retireClosedNetHandleIfIdle(handle);
                    return;
                },
                .connection => |connection_state| {
                    self.closeConnectionState(handle, connection_state, false);
                    if (connection_state.waiters != 0) return;
                },
                .file, .pipe => {},
            }
            self.retireHandleAt(index);
            return;
        }
    }

    pub fn retireClosedNetHandleIfIdle(self: *Backend, handle: SocketHandle) void {
        for (self.resources.handles.items, 0..) |entry, index| {
            if (entry.handle != handle) continue;
            switch (entry.state) {
                .listener => |listener_state| {
                    if (!listener_state.closed or listener_state.waiters != 0) return;
                },
                .connection => |connection_state| {
                    if (!connection_state.closed or connection_state.waiters != 0) return;
                },
                .file, .pipe => return,
            }
            self.retireHandleAt(index);
            return;
        }
    }

    fn retireClosedNetHandlesAfterTaskKill(self: *Backend) void {
        var index: usize = 0;
        while (index < self.resources.handles.items.len) {
            switch (self.resources.handles.items[index].state) {
                .listener => |listener_state| {
                    if (listener_state.closed) {
                        self.retireHandleAt(index);
                        continue;
                    }
                },
                .connection => |connection_state| {
                    if (connection_state.closed) {
                        self.retireHandleAt(index);
                        continue;
                    }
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

    fn isUnspecifiedAddress(address: *const Io.net.IpAddress) bool {
        return switch (address.*) {
            .ip4 => |ip4| @as(u32, @bitCast(ip4.bytes)) == 0,
            .ip6 => |ip6| unspecified: {
                for (ip6.bytes) |byte| {
                    if (byte != 0) break :unspecified false;
                }
                break :unspecified true;
            },
        };
    }

    fn sameAddressFamilyAndPort(
        a: *const Io.net.IpAddress,
        b: *const Io.net.IpAddress,
    ) bool {
        if (a.getPort() != b.getPort()) return false;
        return switch (a.*) {
            .ip4 => switch (b.*) {
                .ip4 => true,
                .ip6 => false,
            },
            .ip6 => switch (b.*) {
                .ip4 => false,
                .ip6 => true,
            },
        };
    }

    fn listenerMatchesConnect(
        listener_address: *const Io.net.IpAddress,
        connect_address: *const Io.net.IpAddress,
    ) bool {
        if (!sameAddressFamilyAndPort(listener_address, connect_address)) return false;
        return isUnspecifiedAddress(listener_address) or listener_address.eql(connect_address);
    }

    fn listenerAddressesConflict(
        existing: *const Io.net.IpAddress,
        candidate: *const Io.net.IpAddress,
    ) bool {
        if (!sameAddressFamilyAndPort(existing, candidate)) return false;
        return isUnspecifiedAddress(existing) or
            isUnspecifiedAddress(candidate) or
            existing.eql(candidate);
    }

    pub fn findOpenListener(self: *Backend, address: *const Io.net.IpAddress) ?*HandleEntry {
        for (self.resources.handles.items) |*entry| switch (entry.state) {
            .listener => |listener_state| {
                if (!listener_state.closed and
                    listenerMatchesConnect(&listener_state.address, address)) return entry;
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    /// The open Unix listener on this host bound at `binding`.
    pub fn findUnixListener(self: *Backend, binding: UnixBinding) ?ListenerRef {
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .listener => |listener_state| {
                const bound = listener_state.unix orelse continue;
                if (!listener_state.closed and bound.matches(binding)) return .{
                    .backend = self,
                    .handle = entry.handle,
                    .state = listener_state,
                };
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    pub fn findOpenListenerRef(self: *Backend, address: *const Io.net.IpAddress) ?ListenerRef {
        if (self.process_registry) |registry| return registry.findOpenListener(address);
        const entry = self.findOpenListener(address) orelse return null;
        return .{
            .backend = self,
            .handle = entry.handle,
            .state = entry.state.listener,
        };
    }

    pub fn findConflictingListenerRef(self: *Backend, address: *const Io.net.IpAddress) ?ListenerRef {
        if (self.process_registry) |registry| return registry.findConflictingListener(address);
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .listener => |listener_state| {
                if (!listener_state.closed and
                    listenerAddressesConflict(&listener_state.address, address)) return .{
                    .backend = self,
                    .handle = entry.handle,
                    .state = listener_state,
                };
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    pub const ephemeral_port_min: u16 = 49152;
    pub const ephemeral_port_max: u16 = 65535;

    /// Allocate a free port from the IANA dynamic range for a bind to port 0.
    /// The cursor rotates rather than reusing the lowest free port, and is
    /// shared across process backends so concurrent binds in a multi-process
    /// world cannot converge on the same candidate.
    pub fn allocateEphemeralPort(self: *Backend, address: *const Io.net.IpAddress) error{AddressInUse}!u16 {
        const range_len = @as(u17, ephemeral_port_max - ephemeral_port_min) + 1;
        var candidate = address.*;
        var attempts: u17 = 0;
        while (attempts < range_len) : (attempts += 1) {
            const port = self.takeEphemeralPortCursor();
            candidate.setPort(port);
            if (self.findConflictingListenerRef(&candidate) == null) return port;
        }
        return error.AddressInUse;
    }

    fn takeEphemeralPortCursor(self: *Backend) u16 {
        const cursor = if (self.process_registry) |registry|
            &registry.next_ephemeral_port
        else
            &self.next_ephemeral_port;
        const port = cursor.*;
        cursor.* = if (port == ephemeral_port_max) ephemeral_port_min else port + 1;
        return port;
    }

    pub fn registerListener(self: *Backend, handle: SocketHandle, address: Io.net.IpAddress) std.mem.Allocator.Error!void {
        if (self.process_registry) |registry| {
            try registry.registerListener(self, handle, address);
        }
    }

    pub fn unregisterListener(self: *Backend, handle: SocketHandle) void {
        if (self.process_registry) |registry| registry.unregisterListener(self, handle);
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
        return switch ((self.findEntry(@intCast(handle)) orelse return null).state) {
            .listener, .connection, .pipe => null,
            .file => |state| state,
        };
    }

    pub fn fileMeta(self: *Backend, file_state: *const FileState) *FileMeta {
        const meta = self.fileStore().files.items[file_state.target.file];
        self.refreshFileMeta(meta);
        return meta;
    }

    pub fn fileDirectoryPath(file_state: *const FileState) ?[]const u8 {
        return switch (file_state.target) {
            .file => null,
            .directory => |directory| directory.path,
        };
    }

    /// The logical path a directory handle names. The cwd handle names the
    /// calling child program's working directory, or the root.
    pub fn directoryPath(self: *Backend, dir: Io.Dir) ?[]const u8 {
        if (dir.handle == Io.Dir.cwd().handle) return child_ops.callerCwd(self);
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.path;
        }
        return null;
    }

    /// The directory a handle opened, or null for the cwd handle.
    pub fn directoryHandleInode(self: *Backend, dir: Io.Dir) ?u64 {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.inode;
        }
        return null;
    }

    /// Whether the directory a handle opened has been removed, so its path
    /// is gone or names a replacement. As on a host, such a handle reaches
    /// nothing by name, and changes to the directory itself affect nothing.
    pub fn directoryHandleRemoved(self: *Backend, dir: Io.Dir) bool {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return self.directoryRemoved(handle.path, handle.inode);
        }
        return false;
    }

    pub fn fileDirectoryRemoved(self: *Backend, file_state: *const FileState) bool {
        return switch (file_state.target) {
            .file => false,
            .directory => |directory| self.directoryRemoved(directory.path, directory.inode),
        };
    }

    fn directoryRemoved(self: *Backend, path: []const u8, inode: u64) bool {
        if (std.mem.eql(u8, path, ".")) return false;
        const inspect = self.disk.vtable.inspect orelse return false;
        const snapshot = inspect(self.disk.ptr, inode) orelse return true;
        return !std.mem.eql(u8, snapshot.path, path);
    }

    pub fn resolvePathAlloc(
        self: *Backend,
        dir: Io.Dir,
        sub_path: []const u8,
        kind: disk_module.LogicalPathKind,
    ) (std.mem.Allocator.Error || error{ InvalidPath, InvalidDirHandle, DirectoryRemoved })![]u8 {
        const absolute = sub_path.len > 0 and sub_path[0] == '/';
        var first_relative: usize = 0;
        if (absolute) {
            while (first_relative < sub_path.len and sub_path[first_relative] == '/') {
                first_relative += 1;
            }
        }
        const relative = sub_path[first_relative..];

        if (relative.len == 0) {
            if (kind != .directory) return error.InvalidPath;
            return try self.allocator.dupe(u8, ".");
        }

        const base = if (absolute) "." else self.directoryPath(dir) orelse return error.InvalidDirHandle;
        if (!absolute and self.directoryHandleRemoved(dir)) return error.DirectoryRemoved;
        if (kind == .directory and std.mem.eql(u8, relative, ".")) {
            return try self.allocator.dupe(u8, base);
        }

        const resolved = if (std.mem.eql(u8, base, "."))
            try self.allocator.dupe(u8, relative)
        else
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, relative });
        errdefer self.allocator.free(resolved);
        disk_module.validateLogicalPath(resolved, kind) catch return error.InvalidPath;
        return resolved;
    }

    pub fn directoryExists(self: *Backend, path: []const u8) disk_module.DiskError!bool {
        return try self.statDirectory(path) != null;
    }

    pub fn statDirectory(self: *Backend, path: []const u8) disk_module.DiskError!?disk_module.Disk.StatDirResult {
        return self.disk.statDir(.{ .path = path }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    }

    pub fn createDirectory(self: *Backend, path: []const u8) disk_module.DiskError!void {
        try self.disk.createDir(.{ .path = path });
    }

    /// Create `path` and any missing parents. A non-null `mode` applies to
    /// every directory this call creates, as each host `mkdirat` would.
    pub fn createDirectoryPath(self: *Backend, path: []const u8, mode: ?u32) disk_module.DiskError!Io.Dir.CreatePathStatus {
        if (try self.directoryExists(path)) return .existed;

        var created = false;
        var components = std.mem.splitScalar(u8, path, '/');
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(self.allocator);
        while (components.next()) |component| {
            if (prefix.items.len != 0) try prefix.append(self.allocator, '/');
            try prefix.appendSlice(self.allocator, component);
            if (try self.directoryExists(prefix.items)) continue;
            self.createDirectory(prefix.items) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    if (try self.directoryExists(prefix.items)) continue;
                    return error.PathAlreadyExists;
                },
                else => return err,
            };
            if (mode) |requested| try self.disk.setMode(.{ .path = prefix.items, .mode = requested });
            created = true;
        }
        return if (created) .created else .existed;
    }

    pub fn openDirectoryHandle(self: *Backend, path: []const u8, iterate: bool) !Io.Dir {
        const stat = try self.disk.statDir(.{ .path = path });
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const handle: Io.Dir.Handle = @intCast(self.allocateHandle());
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
        if (!self.releaseHandleHold(@intCast(dir.handle), true, child_ops.callerPid(self))) return;
        for (self.resources.directory_handles.items, 0..) |handle, index| {
            if (handle.handle != dir.handle) continue;
            self.dropHandleHolds(@intCast(dir.handle), true);
            var removed = self.resources.directory_handles.swapRemove(index);
            removed.deinit(self.allocator);
            return;
        }
    }

    pub fn directoryHandleCanIterate(self: *const Backend, dir: Io.Dir) bool {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.iterate;
        }
        return false;
    }

    pub fn findFileMetaIndex(self: *Backend, path: []const u8) ?usize {
        for (self.fileStore().files.items, 0..) |file_meta, index| {
            self.refreshFileMeta(file_meta);
            if (file_meta.deleted) continue;
            if (std.mem.eql(u8, self.currentFilePath(file_meta), path)) return index;
        }
        return null;
    }

    /// Find a tombstoned entry whose deletion may have been rolled back by
    /// a disk crash. Only stale tombstones qualify: a live tombstone is an
    /// authoritative deletion, but after a crash the disk may have
    /// resurrected the file.
    pub fn findStaleDeletedFileMetaIndex(self: *Backend, path: []const u8) ?usize {
        for (self.fileStore().files.items, 0..) |file_meta, index| {
            if (!file_meta.deleted or !file_meta.stale) continue;
            if (std.mem.eql(u8, file_meta.path, path)) return index;
        }
        return null;
    }

    pub fn createFileMeta(self: *Backend, path: []const u8) std.mem.Allocator.Error!usize {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const inode = fileInodeForPath(path);

        // Keep tombstones allocated: a disk operation that started before a
        // delete may still hold this identity when it resumes.
        const file_meta = try self.allocator.create(FileMeta);
        errdefer self.allocator.destroy(file_meta);
        file_meta.* = .{
            .path = owned_path,
            .inode = inode,
        };
        try self.fileStore().files.append(self.allocator, file_meta);
        return self.fileStore().files.items.len - 1;
    }

    pub fn discardFileMeta(self: *Backend, index: usize) void {
        self.fileStore().files.items[index].deleted = true;
        self.fileStore().files.items[index].stale = false;
        self.fileStore().files.items[index].len = 0;
    }

    pub fn discardFileIdentity(self: *Backend, index: usize) void {
        if (self.process_registry) |registry| {
            // File indices name entries of one domain's file store; another
            // domain's same index is an unrelated file.
            for (registry.backends) |*backend| {
                if (backend.domainStorage() == self.domainStorage()) backend.closeFileHandlesForIndex(index);
            }
        } else self.closeFileHandlesForIndex(index);
        self.discardFileMeta(index);
    }

    fn fileInodeForPath(path: []const u8) Io.File.INode {
        return @intCast(std.hash.Wyhash.hash(0, path));
    }

    /// Whether `meta` is a socket file, which stats as a socket and cannot
    /// be opened.
    pub fn isSocketFile(self: *Backend, meta: *const FileMeta) bool {
        return self.fileStore().socket_inodes.contains(meta.inode);
    }

    pub fn markSocketInode(self: *Backend, inode: u64) std.mem.Allocator.Error!void {
        try self.fileStore().socket_inodes.put(self.allocator, inode, {});
    }

    /// A new regular file holds `inode`; a disk that reuses inode numbers,
    /// such as one whose crash rolled back a socket's creation, must not
    /// make it a socket.
    pub fn clearSocketInode(self: *Backend, inode: u64) void {
        _ = self.fileStore().socket_inodes.remove(inode);
    }

    pub fn nowTimestamp(self: *const Backend) Io.Timestamp {
        return Io.Timestamp.fromNanoseconds(@intCast(self.world.hostClockNow(self.clockHost(), .real)));
    }

    /// The host whose clocks this process reads.
    pub fn clockHost(self: *const Backend) usize {
        return self.process_node orelse 0;
    }

    /// With independent clocks, the true time at which this host's clock
    /// passes `timeout`, plus a drawn timer delay. Null without a clock
    /// model, so callers keep their single-clock arithmetic.
    pub fn independentDeadline(self: *Backend, timeout: Io.Timeout) ??u64 {
        if (self.world.clock_model == null) return null;
        return self.world.hostDeadline(self.clockHost(), timeout);
    }

    /// Phase 1 of `resources.zig`: stop this process. The host's TCP engine
    /// stops first, then each kind exits in `resource_kinds` order.
    pub fn exit(self: *Backend, how: Stop) void {
        self.process_alive = false;
        if (self.tcpEngine()) |engine| {
            // A process exit lets the kernel close its sockets (FIN, or RST
            // over unread data); a disk crash is a machine crash, and its
            // sockets vanish without a packet.
            const node = self.process_node orelse 0;
            switch (how) {
                .exit => engine.processExit(node),
                .crash => engine.machineCrash(node),
            }
        }
        lifecycle.exit(self, &self.resources, how);
    }

    fn exitHandles(self: *Backend) void {
        const handles = &self.resources.handles;
        var index: usize = 0;
        while (index < handles.items.len) {
            const entry = &handles.items[index];
            const handle = entry.handle;
            switch (entry.state) {
                .file => {
                    self.retireHandleAt(index);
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
                    listener_state.closed = true;
                    if (listener_state.tcp) |id| {
                        if (self.tcpEngine()) |engine| engine.closeListener(id);
                    }
                    self.unregisterListener(handle);
                    self.wakeListener(handle, std.math.maxInt(usize));
                    self.closePendingConnections(listener_state);
                    if (listener_state.waiters == 0) {
                        self.retireClosedNetHandleIfIdle(handle);
                        index = 0;
                        continue;
                    }
                },
                .connection => |connection_state| {
                    self.closeConnectionState(handle, connection_state, true);
                    if (connection_state.waiters == 0) {
                        self.retireHandleAt(index);
                        continue;
                    }
                },
            }
            index += 1;
        }
    }

    fn releaseCompletedGroupStatesForKill(self: *Backend) void {
        // `killProcessTasks` destroys suspended fibers immediately after this
        // backend teardown returns. Clear completed group tokens while their
        // owning task stacks are still mapped; a task killed inside
        // `Group.await` will never resume to release its state itself.
        var index: usize = 0;
        while (index < self.resources.group_states.items.len) {
            const state = self.resources.group_states.items[index];
            if (!state.done) {
                index += 1;
                continue;
            }
            releaseGroupState(state);
        }
    }

    /// A machine crash of a backend outside a process runtime: its storage
    /// goes stale and its process stops.
    pub fn onDiskCrash(self: *Backend) void {
        // The disk recorded its crash as the world's last fault just before.
        self.domainStorage().crash(self.world.last_fault);
        self.exit(.crash);
    }

    /// Phase 3, once the scheduler has destroyed the stopped process's tasks.
    /// Retiring its lock waits and path leases can hand them to other
    /// processes' tasks, so this runs per stopped process, in order.
    fn reapStopped(self: *Backend, task_control: ?ProcessTaskControl) void {
        self.fileLockRegistry().retireWaiters(self);
        self.pathGate().retireInactive(self, task_control, self.task_runtime);
        lifecycle.reapStopped(self, &self.resources);
    }

    /// Phase 3 for every backend. Memory only. Without task control no
    /// scheduler runs tasks, so none can have ended holding anything.
    fn reapEndedTasks(self: *Backend, task_control: ?ProcessTaskControl) void {
        const control = task_control orelse return;
        lifecycle.reapEndedTasks(self, &self.resources, control);
        // Killed waiters are gone now, so a discarded child's future, and a
        // pipe end they waited on, may be.
        self.reclaimOrphanedFutures();
        self.reclaimIdlePipeEnds();
    }

    /// Phase 4, in safe builds: the stopped incarnation holds no entry of a
    /// process-owned kind.
    fn checkReaped(self: *const Backend) void {
        if (!std.debug.runtime_safety) return;
        std.debug.assert(lifecycle.countHeld(&self.resources, self.incarnation) == 0);
    }

    /// Record a `resource.leak` for each resource the application left open.
    fn inventoryLeaks(self: *Backend, node: usize) !bool {
        return lifecycle.leaks(self, &self.resources, node);
    }

    pub fn closeFileHandlesForIndex(self: *Backend, file_index: usize) void {
        var index: usize = 0;
        while (index < self.resources.handles.items.len) {
            switch (self.resources.handles.items[index].state) {
                .file => |file_state| {
                    switch (file_state.target) {
                        .file => |target_index| if (target_index == file_index) {
                            self.retireHandleAt(index);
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

    pub fn openFileHandle(
        self: *Backend,
        file_index: usize,
        read: bool,
        write: bool,
        lock: Io.File.Lock,
        lock_nonblocking: bool,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled })!Io.File {
        try self.fileLockRegistry().acquire(self, self.task_runtime, file_index, lock, lock_nonblocking);
        errdefer self.fileLockRegistry().release(self.task_runtime, file_index, lock);
        const file_state = try self.allocator.create(FileState);
        errdefer self.allocator.destroy(file_state);
        file_state.* = .{
            .target = .{ .file = file_index },
            .read = read,
            .write = write,
            .lock = lock,
            .open_id = self.nextOpenId(),
        };

        const handle = try self.createHandle(.{ .file = file_state });
        return .{
            .handle = @intCast(handle),
            .flags = .{ .nonblocking = false },
        };
    }

    /// Change the lock a file handle holds; `.none` releases it. As with
    /// flock, a held lock is released before a different one is acquired.
    pub fn setFileLock(
        self: *Backend,
        handle: Io.File.Handle,
        lock: Io.File.Lock,
        nonblocking: bool,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled, FileLocksUnsupported, FileClosed })!void {
        const state = self.file(handle) orelse return error.FileClosed;
        if (state.closed) return error.FileClosed;
        const index = switch (state.target) {
            .file => |index| index,
            .directory => return error.FileLocksUnsupported,
        };
        if (state.lock == lock) return;
        if (state.lock != .none) {
            self.fileLockRegistry().release(self.task_runtime, index, state.lock);
            state.lock = .none;
        }
        try self.fileLockRegistry().acquire(self, self.task_runtime, index, lock, nonblocking);
        // Acquisition may block while another task closes this handle and frees
        // its state. Handles are never reused, so a fresh lookup is authoritative.
        const current = live: {
            if (self.file(handle)) |current| if (!current.closed) break :live current;
            self.fileLockRegistry().release(self.task_runtime, index, lock);
            return error.FileClosed;
        };
        // Another task may have locked this same handle during the wait. Keep
        // one lock per handle so close releases exactly what the registry holds.
        if (current.lock != .none) self.fileLockRegistry().release(self.task_runtime, index, current.lock);
        current.lock = lock;
    }

    pub fn downgradeFileLock(self: *Backend, state: *FileState) void {
        const index = switch (state.target) {
            .file => |index| index,
            .directory => return,
        };
        if (state.lock != .exclusive) return;
        self.fileLockRegistry().downgrade(self.task_runtime, index);
        state.lock = .shared;
    }

    fn releaseFileLock(self: *Backend, state: *const FileState) void {
        switch (state.target) {
            .file => |index| self.fileLockRegistry().release(self.task_runtime, index, state.lock),
            .directory => {},
        }
    }

    fn fileLockRegistry(self: *Backend) *FileLockRegistry {
        return &self.domainStorage().locks;
    }

    fn pathGate(self: *Backend) *PathGate {
        return &self.domainStorage().path_gate;
    }

    pub fn acquireFilePathLease(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().acquire(self, self.task_runtime, path);
    }

    pub fn releaseFilePathLease(self: *Backend, path: []const u8) void {
        self.pathGate().release(self, self.task_runtime, path);
    }

    /// Serializes data writes and length changes to one file, as a kernel's
    /// per-inode write lock does. Reads take only the path lease.
    pub fn lockFileWriter(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().lockExclusive(self, self.task_runtime, path);
    }

    pub fn unlockFileWriter(self: *Backend, path: []const u8) void {
        self.pathGate().unlockExclusive(self.task_runtime, path);
    }

    /// The name of an open file description's position lock. NUL cannot
    /// occur in a logical path, so it never names a file.
    pub const PositionLockName = struct {
        buffer: [32]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const PositionLockName) []const u8 {
            return self.buffer[0..self.len];
        }
    };

    fn positionLockName(open_id: u64) PositionLockName {
        var name: PositionLockName = .{};
        name.len = (std.fmt.bufPrint(&name.buffer, "\x00position:{d}", .{open_id}) catch unreachable).len;
        return name;
    }

    /// Serializes streaming reads, writes, and seeks on one open file
    /// description, as a kernel's file position lock does, so each one
    /// starts from the position the previous one left.
    pub fn lockFilePosition(self: *Backend, open_id: u64) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        const name = positionLockName(open_id);
        try self.pathGate().lockExclusive(self, self.task_runtime, name.slice());
    }

    pub fn unlockFilePosition(self: *Backend, open_id: u64) void {
        const name = positionLockName(open_id);
        self.pathGate().unlockExclusive(self.task_runtime, name.slice());
    }

    fn nextOpenId(self: *Backend) u64 {
        const gate = self.pathGate();
        gate.next_open_id += 1;
        return gate.next_open_id;
    }

    pub fn reserveFileMutationPaths(self: *Backend, first_path: []const u8, second_path: ?[]const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().reserve(self, self.task_runtime, first_path, second_path);
    }

    pub fn releaseFileMutationPaths(self: *Backend, first_path: []const u8, second_path: ?[]const u8) void {
        self.pathGate().releaseReservation(self.task_runtime, first_path, second_path);
    }

    /// Reserve the current destination identity while the pathname gate prevents
    /// new opens. Return the identity so release cannot resolve a replaced path.
    pub fn reserveFileLockPath(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{WouldBlock})!?usize {
        const index = self.findFileMetaIndex(path) orelse return null;
        try self.fileLockRegistry().reserveIdentity(index);
        return index;
    }

    pub fn releaseFileLockReservation(self: *Backend, index: ?usize) void {
        if (index) |value| self.fileLockRegistry().releaseIdentityReservation(self.task_runtime, value);
    }

    pub fn prepareFileMetaRename(self: *Backend, old_path: []const u8, new_path: []const u8) std.mem.Allocator.Error!FileMetaRename {
        const index = self.findFileMetaIndex(old_path) orelse return .{};
        return .{
            .entry = .{ .index = index, .path = try self.allocator.dupe(u8, new_path) },
            .replaced = self.findFileMetaIndex(new_path),
        };
    }

    pub fn commitFileMetaRename(self: *Backend, _: []const u8, prepared: *FileMetaRename) void {
        if (prepared.replaced) |index| self.discardFileIdentity(index);
        if (prepared.entry) |entry| {
            const meta = self.fileStore().files.items[entry.index];
            self.allocator.free(meta.path);
            meta.path = entry.path;
        }
        prepared.entry = null;
    }

    pub fn openDirectoryFileHandle(self: *Backend, path: []const u8, inode: u64) std.mem.Allocator.Error!Io.File {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const file_state = try self.allocator.create(FileState);
        errdefer self.allocator.destroy(file_state);
        file_state.* = .{
            .target = .{ .directory = .{ .path = owned_path, .inode = inode } },
            .read = true,
            .write = false,
            .open_id = self.nextOpenId(),
        };

        const handle = try self.createHandle(.{ .file = file_state });
        return .{
            .handle = @intCast(handle),
            .flags = .{ .nonblocking = false },
        };
    }
};

/// File metadata, locks, and path ownership of one storage domain. Hosts in
/// the same domain share them, as processes on one machine share a disk.
pub const DomainStorage = struct {
    files: FileStore = .{},
    locks: FileLockRegistry,
    path_gate: PathGate,
    /// The fault event of this domain's last power loss, which its later
    /// `DiskCrashed` errors are effects of.
    crash_fault: ?World.FaultRef = null,

    fn init(allocator: std.mem.Allocator) DomainStorage {
        return .{ .locks = .init(allocator), .path_gate = .init(allocator) };
    }

    /// The domain lost power. Cached metadata, tombstones included, is
    /// re-derived from disk truth on next touch: a crash can roll back an
    /// unsynced deletion, and the revived entry keeps its timestamps.
    pub fn crash(self: *DomainStorage, fault: ?World.FaultRef) void {
        for (self.files.files.items) |file_meta| file_meta.stale = true;
        self.crash_fault = fault;
    }

    fn deinit(self: *DomainStorage, allocator: std.mem.Allocator) void {
        self.files.deinit(allocator);
        self.locks.deinit();
        self.path_gate.deinit();
        self.* = undefined;
    }
};

pub const ProcessRegistry = struct {
    domains: []DomainStorage = &.{},
    allocator: std.mem.Allocator,
    backends: []Backend = &.{},
    listeners: std.ArrayList(ListenerRegistration) = .empty,
    next_futex_key: usize = 1,
    next_group_id: usize = 1,
    next_handle: SocketHandle = 1000,
    next_ephemeral_port: u16 = Backend.ephemeral_port_min,

    const ListenerRegistration = struct {
        backend: *Backend,
        handle: SocketHandle,
        address: Io.net.IpAddress,
    };

    pub fn init(allocator: std.mem.Allocator, domain_count: usize) std.mem.Allocator.Error!ProcessRegistry {
        const domains = try allocator.alloc(DomainStorage, domain_count);
        for (domains) |*domain| domain.* = .init(allocator);
        return .{
            .allocator = allocator,
            .domains = domains,
        };
    }

    pub fn deinit(self: *ProcessRegistry) void {
        for (self.domains) |*domain| domain.deinit(self.allocator);
        self.allocator.free(self.domains);
        self.listeners.deinit(self.allocator);
        self.* = undefined;
    }

    fn allocateHandle(self: *ProcessRegistry) SocketHandle {
        const handle = self.next_handle;
        self.next_handle += 1;
        return handle;
    }

    fn allocateGroupId(self: *ProcessRegistry) usize {
        const id = self.next_group_id;
        self.next_group_id += 1;
        return id;
    }

    fn registerListener(
        self: *ProcessRegistry,
        backend: *Backend,
        handle: SocketHandle,
        address: Io.net.IpAddress,
    ) std.mem.Allocator.Error!void {
        try self.listeners.append(self.allocator, .{
            .backend = backend,
            .handle = handle,
            .address = address,
        });
    }

    fn unregisterListener(self: *ProcessRegistry, backend: *Backend, handle: SocketHandle) void {
        for (self.listeners.items, 0..) |entry, index| {
            if (entry.backend == backend and entry.handle == handle) {
                _ = self.listeners.swapRemove(index);
                return;
            }
        }
    }

    fn findOpenListener(self: *ProcessRegistry, address: *const Io.net.IpAddress) ?Backend.ListenerRef {
        for (self.listeners.items) |entry| {
            if (!Backend.listenerMatchesConnect(&entry.address, address)) continue;
            const listener = entry.backend.listener(entry.handle) orelse continue;
            if (listener.closed) continue;
            return .{
                .backend = entry.backend,
                .handle = entry.handle,
                .state = listener,
            };
        }
        return null;
    }

    fn findConflictingListener(self: *ProcessRegistry, address: *const Io.net.IpAddress) ?Backend.ListenerRef {
        for (self.listeners.items) |entry| {
            if (!Backend.listenerAddressesConflict(&entry.address, address)) continue;
            const listener = entry.backend.listener(entry.handle) orelse continue;
            if (listener.closed) continue;
            return .{
                .backend = entry.backend,
                .handle = entry.handle,
                .state = listener,
            };
        }
        return null;
    }
};

/// A leaked handle, naming its node and, with several storage domains, the
/// node's domain.
fn recordLeak(world: *World, backend: *const Backend, node: anytype, kind: []const u8, handle: anytype, path: []const u8) !void {
    if (backend.storage_domain_id) |domain| {
        try world.recordFields("resource.leak", &.{
            traceField("node", .{ .uint = node }),
            traceField("domain", .{ .uint = domain }),
            traceField("kind", .{ .text = kind }),
            traceField("handle", .{ .uint = @intCast(handle) }),
            traceField("path", .{ .text = path }),
        });
    } else {
        try world.recordFields("resource.leak", &.{
            traceField("node", .{ .uint = node }),
            traceField("kind", .{ .text = kind }),
            traceField("handle", .{ .uint = @intCast(handle) }),
            traceField("path", .{ .text = path }),
        });
    }
}

pub const ProcessRuntime = struct {
    allocator: std.mem.Allocator,
    world: *World,
    disk: disk_module.Disk,
    sector_size: u64,
    registry: ProcessRegistry,
    backends: []Backend,
    task_control: ?ProcessTaskControl = null,

    /// Every process on one shared storage domain.
    pub fn init(
        self: *ProcessRuntime,
        allocator: std.mem.Allocator,
        world: *World,
        disk: disk_module.Disk,
        sector_size: u64,
        process_count: usize,
    ) std.mem.Allocator.Error!void {
        const host_disks = try allocator.alloc(disk_module.Disk, process_count);
        defer allocator.free(host_disks);
        @memset(host_disks, disk);
        const host_domains = try allocator.alloc(usize, process_count);
        defer allocator.free(host_domains);
        @memset(host_domains, 0);
        try self.initDomains(allocator, world, host_disks, host_domains, 1, sector_size);
    }

    /// One process per host, each on its host's storage domain. Hosts with
    /// the same domain index share its disk, file metadata, and locks.
    pub fn initDomains(
        self: *ProcessRuntime,
        allocator: std.mem.Allocator,
        world: *World,
        host_disks: []const disk_module.Disk,
        host_domains: []const usize,
        domain_count: usize,
        sector_size: u64,
    ) std.mem.Allocator.Error!void {
        const process_count = host_disks.len;
        std.debug.assert(process_count > 0);
        std.debug.assert(process_count <= std.math.maxInt(ProcessId) + 1);
        std.debug.assert(host_domains.len == process_count);

        const backends = try allocator.alloc(Backend, process_count);
        errdefer allocator.free(backends);
        var registry = try ProcessRegistry.init(allocator, domain_count);
        errdefer registry.deinit();

        self.* = .{
            .allocator = allocator,
            .world = world,
            .disk = host_disks[0],
            .sector_size = sector_size,
            .registry = registry,
            .backends = backends,
        };
        self.registry.backends = backends;

        for (self.backends, 0..) |*backend, index| {
            backend.* = Backend.init(allocator, world, host_disks[index], sector_size);
            backend.storage_domain = host_domains[index];
            if (domain_count > 1) {
                const lowest = std.mem.indexOfScalar(usize, host_domains, host_domains[index]).?;
                backend.storage_domain_id = @intCast(lowest);
            }
            backend.attachProcessRegistry(&self.registry, @intCast(index));
        }
    }

    pub fn deinit(self: *ProcessRuntime) void {
        for (self.backends) |*backend| backend.task_runtime = null;
        for (self.backends) |*backend| backend.deinit();
        self.allocator.free(self.backends);
        self.registry.deinit();
        self.* = undefined;
    }

    pub fn backendForNode(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!*Backend {
        if (@as(usize, node) >= self.backends.len) return error.InvalidNode;
        return &self.backends[node];
    }

    /// Inventory application-owned handles without changing their lifetime.
    pub fn checkResources(self: *ProcessRuntime) !void {
        var leaked = false;
        for (self.backends, 0..) |*backend, node| {
            if (try backend.inventoryLeaks(node)) leaked = true;
        }
        if (leaked) return error.ResourceLeak;
    }

    /// Futex keys registered across every process, for tests.
    pub fn futexKeyCount(self: *const ProcessRuntime) usize {
        var count: usize = 0;
        for (self.backends) |*backend| count += backend.resources.futex_keys.items.len;
        return count;
    }

    pub fn io(self: *ProcessRuntime, node: network_module.NodeId) error{ InvalidNode, ProcessKilled }!Io {
        const backend = try self.backendForNode(node);
        if (!backend.processIsAlive()) return error.ProcessKilled;
        return backend.io();
    }

    pub fn revive(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!void {
        const backend = try self.backendForNode(node);
        backend.process_alive = true;
        backend.incarnation += 1;
    }

    pub fn processCount(self: *const ProcessRuntime) usize {
        return self.backends.len;
    }

    pub fn attachNetworkControl(self: *ProcessRuntime, control: network_module.AnyNetworkControl) void {
        for (self.backends) |*backend| backend.attachNetworkControl(control);
    }

    pub fn attachFutexWaitSet(self: *ProcessRuntime, wait_set: FutexWaitSet) void {
        for (self.backends) |*backend| backend.attachFutexWaitSet(wait_set);
    }

    pub fn attachTaskRuntime(self: *ProcessRuntime, runtime: TaskRuntime) void {
        for (self.backends, 0..) |*backend, index| {
            var process_runtime = runtime;
            process_runtime.process_id = @intCast(index);
            backend.attachTaskRuntime(process_runtime);
        }
    }

    pub fn attachProcessTaskControl(self: *ProcessRuntime, control: ProcessTaskControl) void {
        self.task_control = control;
    }

    pub fn streamWaitObserver(self: *ProcessRuntime) network_module.internal.StreamWaitObserver {
        return .{
            .ptr = self,
            .wake = wakeNetworkWaitersOpaque,
        };
    }

    pub fn tcpNotifier(self: *ProcessRuntime) network_module.internal.TcpNotifier {
        return .{ .ptr = self, .notify = notifyTcpOpaque };
    }

    fn notifyTcpOpaque(ptr: *anyopaque, kind: network_module.internal.TcpNotifier.Kind, handle: u64) void {
        const self: *ProcessRuntime = @ptrCast(@alignCast(ptr));
        const backend = &self.backends[0];
        const key = switch (kind) {
            .connection => backend.connectionWaitKey(@intCast(handle)),
            .listener => backend.listenerWaitKey(@intCast(handle)),
        };
        if (backend.futex_wait_set) |wait_set| _ = wait_set.wake(key, std.math.maxInt(usize));
        for (self.backends) |*candidate| candidate.wakeBatchWaiters(handle);
    }

    fn wakeNetworkWaitersOpaque(ptr: *anyopaque) void {
        const self: *ProcessRuntime = @ptrCast(@alignCast(ptr));
        for (self.backends, 0..) |*backend, index| {
            backend.wakeConnectionsForNode(@intCast(index));
        }
    }

    pub fn onDiskCrash(self: *ProcessRuntime) void {
        self.onDomainCrash(null);
    }

    /// A power loss of one storage domain (or, with null, of every domain):
    /// the domain's cached state goes stale, then only its processes stop
    /// and lose their sockets.
    pub fn onDomainCrash(self: *ProcessRuntime, domain: ?usize) void {
        for (self.registry.domains, 0..) |*storage, index| {
            if (domain) |crashed| if (index != crashed) continue;
            // The domain's disk recorded its crash as the last fault.
            storage.crash(self.world.last_fault);
        }
        for (self.backends, 0..) |*backend, index| {
            if (domain) |crashed| if (backend.storage_domain != crashed) continue;
            self.stopProcess(@intCast(index), .crash);
        }
        self.reapEndedTasks();
        for (self.backends) |*backend| {
            if (domain) |crashed| if (backend.storage_domain != crashed) continue;
            backend.checkReaped();
        }
    }

    pub fn kill(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!void {
        const backend = try self.backendForNode(node);
        self.stopProcess(node, .exit);
        self.reapEndedTasks();
        backend.checkReaped();
    }

    /// Phases 1 to 3 of `resources.zig` for one process.
    fn stopProcess(self: *ProcessRuntime, node: network_module.NodeId, how: Stop) void {
        const backend = &self.backends[node];
        backend.exit(how);
        self.killProcessTasks(node);
        backend.reapStopped(self.task_control);
    }

    fn reapEndedTasks(self: *ProcessRuntime) void {
        for (self.backends) |*backend| backend.reapEndedTasks(self.task_control);
    }

    fn killProcessTasks(self: *ProcessRuntime, process_id: ProcessId) void {
        if (self.task_control) |control| control.killProcess(process_id);
    }
};

const file_ops = file_module.Ops(Backend);
const pipe_ops = pipe_module.Ops(Backend);
const child_ops = child_module.Ops(Backend);
const futex_ops = futex_module.Ops(Backend);
const net_ops = net_module.Ops(Backend);

pub fn deinitBackendOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const backend: *Backend = @ptrCast(@alignCast(ptr));
    backend.deinit();
    allocator.destroy(backend);
}

pub fn onDiskCrashOpaque(ptr: *anyopaque) void {
    const backend: *Backend = @ptrCast(@alignCast(ptr));
    backend.onDiskCrash();
}

pub fn deinitProcessRuntimeOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const runtime: *ProcessRuntime = @ptrCast(@alignCast(ptr));
    runtime.deinit();
    allocator.destroy(runtime);
}

pub fn onProcessRuntimeDiskCrashOpaque(ptr: *anyopaque) void {
    const runtime: *ProcessRuntime = @ptrCast(@alignCast(ptr));
    runtime.onDiskCrash();
}

fn simFileMemoryMapCreate(userdata: ?*anyopaque, _: Io.File, _: Io.File.MemoryMap.CreateOptions) Io.File.MemoryMap.CreateError!Io.File.MemoryMap {
    backendFromUserdata(userdata).unmodeled("memory_map");
    return error.AccessDenied;
}

/// Only stream sockets are modeled. Datagram sockets report an unsupported
/// protocol instead of the fabricated `NetworkDown` of the standard stubs.
fn simNetBindIp(userdata: ?*anyopaque, _: *const Io.net.IpAddress, _: Io.net.IpAddress.BindOptions) Io.net.IpAddress.BindError!Io.net.Socket {
    backendFromUserdata(userdata).unmodeled("net_bind_datagram");
    return error.ProtocolUnsupportedBySystem;
}

/// Zero-copy file sends are not modeled. `Unimplemented` makes the standard
/// stream writer fall back to reading the file and writing its bytes, which
/// the simulated stream does model; any other error would reach the caller as
/// a failed send.
fn simNetWriteFile(
    userdata: ?*anyopaque,
    handle: Io.net.Socket.Handle,
    header: []const u8,
    file_reader: *Io.File.Reader,
    limit: Io.Limit,
) Io.net.Stream.Writer.WriteFileError!usize {
    _ = userdata;
    _ = handle;
    _ = header;
    _ = file_reader;
    _ = limit;
    return error.Unimplemented;
}

const sim_vtable: Io.VTable = .{
    .crashHandler = Io.noCrashHandler,

    .async = simAsync,
    .concurrent = simConcurrent,
    .await = simAwait,
    .cancel = simCancel,

    .groupAsync = simGroupAsync,
    .groupConcurrent = simGroupConcurrent,
    .groupAwait = simGroupAwait,
    .groupCancel = simGroupCancel,

    .recancel = simRecancel,
    .swapCancelProtection = simSwapCancelProtection,
    .checkCancel = simCheckCancel,

    .futexWait = futex_ops.simFutexWait,
    .futexWaitUncancelable = futex_ops.simFutexWaitUncancelable,
    .futexWake = futex_ops.simFutexWake,

    .operate = simOperate,
    .batchAwaitAsync = simBatchAwaitAsync,
    .batchAwaitConcurrent = simBatchAwaitConcurrent,
    .batchCancel = simBatchCancel,

    .dirCreateDir = file_ops.simDirCreateDir,
    .dirCreateDirPath = file_ops.simDirCreateDirPath,
    .dirCreateDirPathOpen = file_ops.simDirCreateDirPathOpen,
    .dirOpenDir = file_ops.simDirOpenDir,
    .dirStat = file_ops.simDirStat,
    .dirStatFile = file_ops.simDirStatFile,
    .dirAccess = file_ops.simDirAccess,
    .dirCreateFile = file_ops.simDirCreateFile,
    .dirCreateFileAtomic = file_ops.simDirCreateFileAtomic,
    .dirOpenFile = file_ops.simDirOpenFile,
    .dirClose = file_ops.simDirClose,
    .dirRead = file_ops.simDirRead,
    .dirRealPath = file_ops.simDirRealPath,
    .dirRealPathFile = file_ops.simDirRealPathFile,
    .dirDeleteFile = file_ops.simDirDeleteFile,
    .dirDeleteDir = file_ops.simDirDeleteDir,
    .dirRename = file_ops.simDirRename,
    .dirRenamePreserve = file_ops.simDirRenamePreserve,
    .dirSymLink = file_ops.simDirSymLink,
    .dirReadLink = file_ops.simDirReadLink,
    .dirSetOwner = file_ops.simDirSetOwner,
    .dirSetFileOwner = file_ops.simDirSetFileOwner,
    .dirSetPermissions = file_ops.simDirSetPermissions,
    .dirSetFilePermissions = file_ops.simDirSetFilePermissions,
    .dirSetTimestamps = file_ops.simDirSetTimestamps,
    .dirHardLink = file_ops.simDirHardLink,

    .fileStat = file_ops.simFileStat,
    .fileLength = file_ops.simFileLength,
    .fileClose = file_ops.simFileClose,
    .fileWritePositional = file_ops.simFileWritePositional,
    .fileWriteFileStreaming = Io.noFileWriteFileStreaming,
    .fileWriteFilePositional = Io.noFileWriteFilePositional,
    .fileReadPositional = file_ops.simFileReadPositional,
    .fileSeekBy = file_ops.simFileSeekBy,
    .fileSeekTo = file_ops.simFileSeekTo,
    .fileSync = file_ops.simFileSync,
    .fileIsTty = Io.unreachableFileIsTty,
    .fileEnableAnsiEscapeCodes = Io.unreachableFileEnableAnsiEscapeCodes,
    .fileSupportsAnsiEscapeCodes = Io.unreachableFileSupportsAnsiEscapeCodes,
    .fileSetLength = file_ops.simFileSetLength,
    .fileSetOwner = file_ops.simFileSetOwner,
    .fileSetPermissions = file_ops.simFileSetPermissions,
    .fileSetTimestamps = file_ops.simFileSetTimestamps,
    .fileLock = file_ops.simFileLock,
    .fileTryLock = file_ops.simFileTryLock,
    .fileUnlock = file_ops.simFileUnlock,
    .fileDowngradeLock = file_ops.simFileDowngradeLock,
    .fileRealPath = file_ops.simFileRealPath,
    .fileHardLink = file_ops.simFileHardLink,

    .fileMemoryMapCreate = simFileMemoryMapCreate,
    .fileMemoryMapDestroy = Io.unreachableFileMemoryMapDestroy,
    .fileMemoryMapSetLength = Io.unreachableFileMemoryMapSetLength,
    .fileMemoryMapRead = Io.unreachableFileMemoryMapRead,
    .fileMemoryMapWrite = Io.unreachableFileMemoryMapWrite,

    .processExecutableOpen = Io.failingProcessExecutableOpen,
    .processExecutablePath = Io.failingProcessExecutablePath,
    .lockStderr = Io.unreachableLockStderr,
    .tryLockStderr = Io.noTryLockStderr,
    .unlockStderr = Io.unreachableUnlockStderr,
    .processCurrentPath = Io.failingProcessCurrentPath,
    .processSetCurrentDir = Io.failingProcessSetCurrentDir,
    .processSetCurrentPath = Io.failingProcessSetCurrentPath,
    .processReplace = Io.failingProcessReplace,
    .processSpawn = if (child_module.supported) child_ops.spawn else Io.failingProcessSpawn,
    .childWait = if (child_module.supported) child_ops.wait else Io.unreachableChildWait,
    .childKill = if (child_module.supported) child_ops.kill else Io.unreachableChildKill,

    .progressParentFile = Io.failingProgressParentFile,
    .inheritParentDir = Io.failingInheritParentDir,
    .inheritParentFile = Io.failingInheritParentFile,

    .random = simRandom,
    .randomSecure = simRandomSecure,

    .now = simNow,
    .clockResolution = simClockResolution,
    .sleep = simSleep,

    .netListenIp = net_ops.simNetListenIp,
    .netAccept = net_ops.simNetAccept,
    .netBindIp = simNetBindIp,
    .netConnectIp = net_ops.simNetConnectIp,
    .netListenUnix = net_ops.simNetListenUnix,
    .netConnectUnix = net_ops.simNetConnectUnix,
    .netSocketCreatePair = Io.failingNetSocketCreatePair,
    .netWriteFile = simNetWriteFile,
    .netClose = net_ops.simNetClose,
    .netShutdown = net_ops.simNetShutdown,
    .netInterfaceNameResolve = Io.failingNetInterfaceNameResolve,
    .netInterfaceName = Io.unreachableNetInterfaceName,
    .netLookup = net_ops.simNetLookup,
};

fn backendFromUserdata(userdata: ?*anyopaque) *Backend {
    return @ptrCast(@alignCast(userdata.?));
}

fn worldFromUserdata(userdata: ?*anyopaque) *World {
    return backendFromUserdata(userdata).world;
}

fn supportsClock(clock: Io.Clock) bool {
    return switch (clock) {
        .real, .awake, .boot => true,
        .cpu_process, .cpu_thread => false,
    };
}

/// Heap record backing one spawned `Io.async`/`Io.concurrent` task.
///
/// Context and result are stored out-of-line because the caller's context
/// buffer expires when the vtable call returns, while the result must
/// survive until `await`/`cancel` collects it.
const AlignedStorage = struct {
    bytes: []u8,
    alignment: std.mem.Alignment,

    fn create(
        allocator: std.mem.Allocator,
        len: usize,
        alignment: std.mem.Alignment,
    ) error{OutOfMemory}!AlignedStorage {
        if (len == 0) {
            const address = alignment.backward(std.math.maxInt(usize));
            return .{
                .bytes = @as([*]u8, @ptrFromInt(address))[0..0],
                .alignment = alignment,
            };
        }
        const ptr = allocator.rawAlloc(len, alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        return .{ .bytes = ptr[0..len], .alignment = alignment };
    }

    fn destroy(self: AlignedStorage, allocator: std.mem.Allocator) void {
        if (self.bytes.len == 0) return;
        allocator.rawFree(self.bytes, self.alignment, @returnAddress());
    }
};

const GroupState = struct {
    owner: ResourceOwner,
    backend: *Backend,
    group: *Io.Group,
    id: usize,
    pending: usize = 0,
    done: bool = false,

    fn completionKey(self: *const GroupState) usize {
        return futex_module.waitKey(.group, self.id);
    }

    fn addTask(self: *GroupState) void {
        self.pending += 1;
        self.done = false;
    }

    fn completeTask(self: *GroupState) void {
        std.debug.assert(self.pending > 0);
        self.pending -= 1;
        if (self.pending != 0) return;
        self.done = true;
        if (self.backend.task_runtime) |runtime| {
            _ = runtime.wake(self.completionKey(), std.math.maxInt(usize));
        }
    }
};

const GroupClosure = struct {
    /// The member task, once spawned.
    owner: ResourceOwner,
    backend: *Backend,
    state: ?*GroupState,
    task_id: u64 = std.math.maxInt(u64),
    /// The simulated program whose task started this one, which it
    /// belongs to as a thread belongs to its process.
    program: ?i64 = null,
    start: *const fn (context: *const anyopaque) void,
    context: AlignedStorage,

    fn create(
        backend: *Backend,
        state: *GroupState,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque) void,
    ) error{OutOfMemory}!*GroupClosure {
        const closure = try backend.allocator.create(GroupClosure);
        errdefer backend.allocator.destroy(closure);
        const context_copy = try AlignedStorage.create(
            backend.allocator,
            context.len,
            context_alignment,
        );
        errdefer context_copy.destroy(backend.allocator);
        @memcpy(context_copy.bytes, context);
        closure.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .state = state,
            .start = start,
            .context = context_copy,
        };
        return closure;
    }

    fn destroy(self: *GroupClosure, allocator: std.mem.Allocator) void {
        self.context.destroy(allocator);
        allocator.destroy(self);
    }

    fn cancelForKill(self: *GroupClosure) void {
        const state = self.state orelse return;
        self.state = null;
        state.completeTask();
    }

    fn run(raw: *anyopaque) void {
        const closure: *GroupClosure = @ptrCast(@alignCast(raw));
        closure.start(closure.context.bytes.ptr);
        if (closure.state) |state| state.completeTask();
        closure.state = null;
        releaseGroupClosure(closure);
    }
};

/// Stable result record returned through `Io.AnyFuture`.
///
/// Process kill completes the record with a zero value, but it must remain
/// valid until a caller collects it through `await` or `cancel`.
const AsyncFuture = struct {
    owner: ResourceOwner,
    backend: *Backend,
    task_id: u64 = 0,
    /// As `GroupClosure.program`.
    program: ?i64 = null,
    done: bool = false,
    result: AlignedStorage,
    cancel_acknowledged: bool = false,
    /// No caller can collect the record any more.
    orphaned: bool = false,
    /// An unregistered wait may still read the record.
    pinned: bool = false,

    fn create(
        backend: *Backend,
        result_len: usize,
        result_alignment: std.mem.Alignment,
    ) error{OutOfMemory}!*AsyncFuture {
        const future = try backend.allocator.create(AsyncFuture);
        errdefer backend.allocator.destroy(future);
        const result = try AlignedStorage.create(backend.allocator, result_len, result_alignment);
        errdefer result.destroy(backend.allocator);

        future.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .result = result,
        };
        return future;
    }

    fn destroy(self: *AsyncFuture, allocator: std.mem.Allocator) void {
        self.result.destroy(allocator);
        allocator.destroy(self);
    }

    fn completionKey(self: *const AsyncFuture) usize {
        return futex_module.waitKey(.task, @intCast(self.task_id));
    }

    /// Publish cancellation completion for a future whose task was killed.
    ///
    /// `std.Io`'s single-future ABI has no cancellation error channel here, so
    /// the least surprising simulator behavior is to unblock awaiters with a
    /// zeroed result after the owning process has been killed.
    fn cancelForKill(self: *AsyncFuture) void {
        if (self.done) return;
        @memset(self.result.bytes, 0);
        self.done = true;
        if (self.backend.task_runtime) |runtime| {
            _ = runtime.wake(self.completionKey(), std.math.maxInt(usize));
        }
    }
};

/// Execution-only state for one scheduled async task.
///
/// Unlike `AsyncFuture`, this closure is not exposed to the caller. Its copied
/// context can therefore be reclaimed as soon as the task completes or a
/// process kill retires the task before it resumes.
const AsyncClosure = struct {
    /// The task that runs it, once spawned.
    owner: ResourceOwner,
    backend: *Backend,
    future: *AsyncFuture,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    context: AlignedStorage,

    fn create(
        backend: *Backend,
        future: *AsyncFuture,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) error{OutOfMemory}!*AsyncClosure {
        const closure = try backend.allocator.create(AsyncClosure);
        errdefer backend.allocator.destroy(closure);
        const context_copy = try AlignedStorage.create(backend.allocator, context.len, context_alignment);
        errdefer context_copy.destroy(backend.allocator);
        @memcpy(context_copy.bytes, context);
        closure.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .future = future,
            .start = start,
            .context = context_copy,
        };
        return closure;
    }

    fn destroy(self: *AsyncClosure, allocator: std.mem.Allocator) void {
        self.context.destroy(allocator);
        allocator.destroy(self);
    }

    /// Task entry: run the user function, then publish completion and release
    /// the task-only closure while the future waits for collection.
    fn run(raw: *anyopaque) void {
        const closure: *AsyncClosure = @ptrCast(@alignCast(raw));
        const future = closure.future;
        const backend = closure.backend;
        closure.start(closure.context.bytes.ptr, future.result.bytes.ptr);
        const runtime = backend.task_runtime orelse unreachable;
        future.cancel_acknowledged = runtime.cancelAcknowledged();
        future.done = true;
        _ = runtime.wake(future.completionKey(), std.math.maxInt(usize));
        releaseAsyncClosure(closure);
    }
};

fn simAsync(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    const backend = backendFromUserdata(userdata);
    if (!backend.processIsAlive()) {
        @memset(result, 0);
        return null;
    }
    return simConcurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
        // No task runtime attached: run eagerly on the caller, preserving
        // `async` semantics (concurrency is optional for it).
        start(context.ptr, result.ptr);
        return null;
    };
}

const AcquiredGroupState = struct {
    state: *GroupState,
    created: bool,
};

fn acquireGroupState(backend: *Backend, group: *Io.Group) error{OutOfMemory}!AcquiredGroupState {
    if (group.token.load(.acquire)) |token| {
        return .{ .state = @ptrCast(@alignCast(token)), .created = false };
    }

    const state = try backend.allocator.create(GroupState);
    errdefer backend.allocator.destroy(state);
    state.* = .{
        .owner = backend.processOwner(),
        .backend = backend,
        .group = group,
        .id = backend.allocateGroupId(),
    };
    try backend.resources.group_states.append(backend.allocator, state);
    errdefer _ = backend.resources.group_states.pop();

    if (group.token.cmpxchgStrong(null, @ptrCast(state), .acq_rel, .acquire)) |token| {
        _ = backend.resources.group_states.pop();
        backend.allocator.destroy(state);
        return .{ .state = @ptrCast(@alignCast(token)), .created = false };
    }
    return .{ .state = state, .created = true };
}

fn releaseGroupState(state: *GroupState) void {
    const backend = state.backend;
    state.group.token.store(null, .release);
    for (backend.resources.group_states.items, 0..) |candidate, index| {
        if (candidate == state) {
            _ = backend.resources.group_states.swapRemove(index);
            break;
        }
    }
    backend.allocator.destroy(state);
}

/// Give up a group whose members cannot make further progress because the
/// scheduler has entered a terminal failure state. The closures can outlive
/// the public group token during backend teardown, so sever their pointers
/// before releasing the shared state.
fn abandonGroupState(state: *GroupState) void {
    const backend = state.backend;
    for (backend.resources.group_closures.items) |closure| {
        if (closure.state == state) closure.state = null;
    }
    releaseGroupState(state);
}

fn rollbackGroupSpawn(acquired: AcquiredGroupState) void {
    acquired.state.completeTask();
    if (acquired.created) releaseGroupState(acquired.state);
}

fn spawnGroupTask(
    backend: *Backend,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    if (!backend.processIsAlive()) return error.ConcurrencyUnavailable;
    const runtime = backend.task_runtime orelse return error.ConcurrencyUnavailable;
    const acquired = acquireGroupState(backend, group) catch return error.ConcurrencyUnavailable;
    acquired.state.addTask();
    errdefer rollbackGroupSpawn(acquired);

    const closure = GroupClosure.create(
        backend,
        acquired.state,
        context,
        context_alignment,
        start,
    ) catch return error.ConcurrencyUnavailable;
    errdefer closure.destroy(backend.allocator);

    backend.resources.group_closures.append(backend.allocator, closure) catch
        return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.group_closures.pop();

    closure.program = backend.callerPid();
    closure.task_id = try runtime.spawn(GroupClosure.run, closure);
    closure.owner.task = closure.task_id;
}

fn simGroupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    const backend = backendFromUserdata(userdata);
    if (!backend.processIsAlive()) return;
    spawnGroupTask(backend, group, context, context_alignment, start) catch {
        start(context.ptr);
    };
}

fn simGroupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    try spawnGroupTask(
        backendFromUserdata(userdata),
        group,
        context,
        context_alignment,
        start,
    );
}

fn simGroupAwait(
    userdata: ?*anyopaque,
    group: *Io.Group,
    token: *anyopaque,
) Io.Cancelable!void {
    const backend = backendFromUserdata(userdata);
    const state: *GroupState = @ptrCast(@alignCast(token));
    std.debug.assert(state.backend == backend);
    std.debug.assert(state.group == group);
    const runtime = backend.task_runtime orelse unreachable;
    var canceled = false;

    if (!state.done) {
        if (runtime.inTask()) {
            const wait_set = backend.futex_wait_set orelse unreachable;
            while (!state.done) {
                if (canceled) {
                    runtime.block(state.completionKey());
                    continue;
                }
                switch (wait_set.blockUntilCancelable(state.completionKey(), null)) {
                    .woken => {},
                    .timed_out => unreachable,
                    .failed => {
                        canceled = true;
                        requestGroupCancel(backend, state);
                    },
                    .canceled => {
                        canceled = true;
                        requestGroupCancel(backend, state);
                    },
                }
            }
        } else {
            runtime.runUntilDone(&state.done) catch {
                return error.Canceled;
            };
        }
    }
    releaseGroupState(state);
    if (canceled) return error.Canceled;
}

fn simGroupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    const backend = backendFromUserdata(userdata);
    const state: *GroupState = @ptrCast(@alignCast(token));
    std.debug.assert(state.backend == backend);
    std.debug.assert(state.group == group);

    if (!state.done) requestGroupCancel(backend, state);
    // A terminal scheduler failure is reported through Group.await's narrow
    // cancellation channel. Group.cancel itself cannot return an error, so
    // detach the unreachable members and still satisfy its token-clearing
    // contract instead of panicking while the runner reports the deadlock.
    simGroupAwait(userdata, group, token) catch {
        if (group.token.load(.acquire)) |active_token| {
            if (active_token == token) abandonGroupState(state);
        }
    };
}

/// Arm cancellation requests on every live member of `state`, in ascending
/// task order so delivery is deterministic regardless of spawn interleaving.
fn requestGroupCancel(backend: *Backend, state: *GroupState) void {
    const runtime = backend.task_runtime orelse return;

    var member_ids: std.ArrayList(u64) = .empty;
    defer member_ids.deinit(backend.allocator);
    for (backend.resources.group_closures.items) |closure| {
        if (closure.state == state) {
            member_ids.append(backend.allocator, closure.task_id) catch
                @panic("failed to collect group members for cancellation");
        }
    }
    std.mem.sort(u64, member_ids.items, {}, std.sort.asc(u64));
    for (member_ids.items) |task_id| runtime.requestCancel(task_id);
}

fn simConcurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const backend = backendFromUserdata(userdata);
    if (!backend.processIsAlive()) return error.ConcurrencyUnavailable;
    const runtime = backend.task_runtime orelse return error.ConcurrencyUnavailable;

    const future = AsyncFuture.create(
        backend,
        result_len,
        result_alignment,
    ) catch return error.ConcurrencyUnavailable;
    errdefer future.destroy(backend.allocator);

    backend.resources.async_futures.append(backend.allocator, future) catch return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.async_futures.pop();

    const closure = AsyncClosure.create(
        backend,
        future,
        context,
        context_alignment,
        start,
    ) catch return error.ConcurrencyUnavailable;
    errdefer closure.destroy(backend.allocator);

    backend.resources.async_closures.append(backend.allocator, closure) catch return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.async_closures.pop();

    // A cooperative task is a unit of concurrency in the deterministic
    // simulation: it makes progress whenever the caller suspends, which is
    // what `concurrent` requires of single-threaded executors.
    future.program = backend.callerPid();
    future.task_id = try runtime.spawn(AsyncClosure.run, closure);
    closure.owner.task = future.task_id;
    return @ptrCast(future);
}

fn simAwait(
    userdata: ?*anyopaque,
    any_future: *Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    _ = result_alignment;
    _ = backendFromUserdata(userdata);
    awaitFuture(any_future, result, true);
}

fn awaitFuture(any_future: *Io.AnyFuture, result: []u8, cancelable: bool) void {
    const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
    waitDone(future, if (cancelable) .forward else .uncancelable) catch unreachable;
    @memcpy(result, future.result.bytes[0..result.len]);
    releaseFuture(future);
}

const WaitMode = enum {
    uncancelable,
    /// Returns `error.Canceled` and leaves the task running.
    cancelable,
    /// Forwards the cancellation to the task and keeps waiting, as `await`
    /// does.
    forward,
};

fn waitDone(future: *AsyncFuture, mode: WaitMode) Io.Cancelable!void {
    if (future.done) return;
    // A future exists only when `async` or `concurrent` found a runtime.
    const runtime = future.backend.task_runtime orelse unreachable;
    if (!runtime.inTask()) {
        runtime.runUntilDone(&future.done) catch runtime.abortFailed();
        return;
    }
    var forwarded = false;
    while (!future.done) {
        if (mode == .uncancelable or forwarded) {
            runtime.block(future.completionKey());
            continue;
        }
        runtime.blockCancelable(future.completionKey()) catch |err| switch (err) {
            error.Canceled => switch (mode) {
                .cancelable => return error.Canceled,
                .forward => {
                    forwarded = true;
                    runtime.requestCancel(future.task_id);
                },
                .uncancelable => unreachable,
            },
            error.SchedulerFailed => runtime.abortFailed(),
        };
    }
    // Await transfers cancellation responsibility to the child only
    // when it acknowledges the request, matching std.Io.Threaded.
    if (forwarded and !future.cancel_acknowledged) runtime.recancel();
}

fn requestCancel(future: *AsyncFuture) void {
    if (future.done) return;
    // The task receives `error.Canceled` at its next cancellation point;
    // cooperative tasks cannot be preempted mid-run, so a task that never
    // reaches one runs to completion.
    const runtime = future.backend.task_runtime orelse unreachable;
    runtime.requestCancel(future.task_id);
}

fn simCancel(
    userdata: ?*anyopaque,
    any_future: *Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    requestCancel(@ptrCast(@alignCast(any_future)));
    _ = userdata;
    _ = result_alignment;
    // Explicit cancel joins without consuming the caller's cancellation.
    awaitFuture(any_future, result, false);
}

fn releaseFuture(future: *AsyncFuture) void {
    const backend = future.backend;
    for (backend.resources.async_futures.items, 0..) |candidate, index| {
        if (candidate == future) {
            _ = backend.resources.async_futures.swapRemove(index);
            break;
        }
    }
    future.destroy(backend.allocator);
}

fn releaseAsyncClosure(closure: *AsyncClosure) void {
    const backend = closure.backend;
    for (backend.resources.async_closures.items, 0..) |candidate, index| {
        if (candidate == closure) {
            _ = backend.resources.async_closures.swapRemove(index);
            closure.destroy(backend.allocator);
            return;
        }
    }
    unreachable;
}

fn releaseGroupClosure(closure: *GroupClosure) void {
    const backend = closure.backend;
    for (backend.resources.group_closures.items, 0..) |candidate, index| {
        if (candidate == closure) {
            _ = backend.resources.group_closures.swapRemove(index);
            break;
        }
    }
    closure.destroy(backend.allocator);
}

fn simRandom(userdata: ?*anyopaque, buffer: []u8) void {
    worldFromUserdata(userdata).randomBytes(buffer) catch |err| switch (err) {
        // The infallible std.Io ABI cannot return replay errors. The world has
        // latched the diagnostic and the runner reports it after application
        // cleanup; the generated bytes remain initialized for this call.
        error.DecisionReplayDiverged => {},
        else => @panic("failed to record simulated io random"),
    };
}

fn simRandomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    simRandom(userdata, buffer);
}

fn simRecancel(userdata: ?*anyopaque) void {
    const backend = backendFromUserdata(userdata);
    // Without a scheduler there are no cancelable tasks, so cancellation
    // checks stay inert instead of asserting.
    const runtime = backend.task_runtime orelse return;
    runtime.recancel();
}

fn simSwapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const backend = backendFromUserdata(userdata);
    const runtime = backend.task_runtime orelse return .unblocked;
    return runtime.swapCancelProtection(new);
}

fn simCheckCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const backend = backendFromUserdata(userdata);
    const runtime = backend.task_runtime orelse return;
    if (runtime.takeCancelRequest()) return error.Canceled;
}

const net_tcp_ops = net_tcp_module.Ops(Backend);

/// Whether `operation` would complete without blocking. File operations and
/// unsupported datagram operations always complete. Network streams report
/// real readiness; in-memory streams are ready only when their outcome is
/// already known.
fn simOperationReady(backend: *Backend, operation: Io.Operation) bool {
    switch (operation) {
        .net_read => |read| {
            const connection = backend.connection(read.socket_handle) orelse return true;
            if (connection.closed) return true;
            if (connection.tcp != null) {
                const engine = backend.tcpEngine() orelse return true;
                return net_tcp_ops.readReady(engine, connection);
            }
            if (connection.inbox.items.len > 0 or connection.read_error != null or
                connection.read_failed or connection.read_shutdown) return true;
            // A Unix read returns end of stream once the peer is gone.
            return connection.unix and net_ops.peerFinished(connection);
        },
        .net_write => |write| {
            const connection = backend.connection(write.socket_handle) orelse return true;
            if (connection.unix) return net_ops.unixWriteReady(backend, connection);
            if (connection.closed or connection.tcp == null) return true;
            const engine = backend.tcpEngine() orelse return true;
            return net_tcp_ops.writeReady(engine, connection);
        },
        // Files are always ready; pipe ends wait for bytes, room, or a close.
        .file_read_streaming => |read| {
            const end = backend.pipeEnd(read.file.handle) orelse return true;
            return pipe_module.readReady(end);
        },
        .file_write_streaming => |write| {
            const end = backend.pipeEnd(write.file.handle) orelse return true;
            return pipe_module.writeReady(end);
        },
        else => return true,
    }
}

fn batchHandle(operation: Io.Operation) ?u64 {
    return switch (operation) {
        .net_read => |read| @intCast(read.socket_handle),
        .net_write => |write| @intCast(write.socket_handle),
        .file_read_streaming => |read| @intCast(read.file.handle),
        .file_write_streaming => |write| @intCast(write.file.handle),
        else => null,
    };
}

fn simBatchAwait(backend: *Backend, batch: *Io.Batch, deadline: ?u64, concurrent: bool) (Io.Cancelable || Io.Timeout.Error || Io.ConcurrentError)!void {
    while (true) {
        if (backend.task_runtime) |runtime| {
            if (runtime.takeCancelRequest()) return error.Canceled;
        }
        var prev_index: Io.Operation.OptionalIndex = .none;
        var index = batch.submitted.head;
        var any_ready = false;
        while (index != .none) {
            const storage = &batch.storage[index.toIndex()];
            const next_index = storage.submission.node.next;
            const ready = simOperationReady(backend, storage.submission.operation);
            if (ready or (!concurrent and batch.completed.head == .none and !any_ready and next_index == .none and prev_index == .none)) {
                // Without concurrency a lone operation may simply block.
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
                any_ready = true;
            } else {
                prev_index = index;
            }
            index = next_index;
        }
        if (batch.completed.head != .none or batch.submitted.head == .none) return;
        if (deadline) |at| if (at <= backend.world.now()) return error.Timeout;
        const wait_set = backend.futex_wait_set orelse return error.ConcurrencyUnavailable;
        // In-memory IP streams (no network configured) never wake a batch;
        // Unix streams and pipe ends do.
        var watched = batch.submitted.head;
        while (watched != .none) {
            const storage = &batch.storage[watched.toIndex()];
            const handle = batchHandle(storage.submission.operation) orelse {
                watched = storage.submission.node.next;
                continue;
            };
            if (backend.connection(@intCast(handle))) |connection| {
                if (connection.tcp == null and !connection.unix) return error.ConcurrencyUnavailable;
            } else if (backend.pipeEnd(@intCast(handle)) == null) return error.ConcurrencyUnavailable;
            watched = storage.submission.node.next;
        }
        const key = futex_module.waitKey(.connection, futex_module.max_wait_key_payload - backend.next_batch_key);
        backend.next_batch_key += 1;
        const registered_from = backend.resources.batch_waiters.items.len;
        watched = batch.submitted.head;
        while (watched != .none) {
            const storage = &batch.storage[watched.toIndex()];
            if (batchHandle(storage.submission.operation)) |handle| {
                backend.resources.batch_waiters.append(backend.allocator, .{
                    .owner = backend.taskOwner(),
                    .handle = handle,
                    .key = key,
                }) catch {
                    backend.resources.batch_waiters.shrinkRetainingCapacity(registered_from);
                    return error.ConcurrencyUnavailable;
                };
            }
            watched = storage.submission.node.next;
        }
        const result = wait_set.blockUntilCancelable(key, deadline);
        var cursor: usize = 0;
        while (cursor < backend.resources.batch_waiters.items.len) {
            if (backend.resources.batch_waiters.items[cursor].key == key) {
                _ = backend.resources.batch_waiters.swapRemove(cursor);
            } else cursor += 1;
        }
        switch (result) {
            .woken, .timed_out => {},
            .canceled, .failed => return error.Canceled,
        }
        // Honor the raw deadline before consuming readiness from a rounded
        // wakeup. Keep the initial ready-operation pass above, so a zero-time
        // poll can still complete without blocking.
        if (deadline) |at| if (at <= backend.world.now()) return error.Timeout;
    }
}

fn simBatchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    const backend = backendFromUserdata(userdata);
    simBatchAwait(backend, batch, null, false) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout, error.ConcurrencyUnavailable => unreachable,
    };
}

fn simBatchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const backend = backendFromUserdata(userdata);
    if (timeout != .none and backend.world.clock_model != null) {
        if (!supportsClock(clocks_module.baseClock(timeout))) return error.ConcurrencyUnavailable;
        return simBatchAwait(backend, batch, backend.independentDeadline(timeout).?, true);
    }
    const deadline: ?u64 = switch (timeout) {
        .none => null,
        .duration => |duration| blk: {
            if (!supportsClock(duration.clock)) return error.ConcurrencyUnavailable;
            if (duration.raw.nanoseconds <= 0) break :blk backend.world.now();
            const delta = std.math.cast(u64, duration.raw.nanoseconds) orelse std.math.maxInt(u64);
            break :blk backend.world.now() +| delta;
        },
        .deadline => |deadline| blk: {
            if (!supportsClock(deadline.clock)) return error.ConcurrencyUnavailable;
            if (deadline.raw.nanoseconds <= 0) break :blk 0;
            break :blk std.math.cast(u64, deadline.raw.nanoseconds) orelse std.math.maxInt(u64);
        },
    };
    try simBatchAwait(backend, batch, deadline, true);
}

fn simBatchCancel(_: ?*anyopaque, _: *Io.Batch) void {
    // Operations complete synchronously once ready; none is ever pending.
}

fn simOperate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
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
        .net_receive => .{ .net_receive = .{ error.NetworkDown, 0 } },
        .net_send => .{ .net_send = .{ error.NetworkDown, 0 } },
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
            if (write.control.len != 0) break :blk .{ .net_write = error.Unexpected };
            const written = net_ops.simNetWrite(userdata, write.socket_handle, write.header, write.data, write.splat) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => break :blk .{ .net_write = @errorCast(err) },
            };
            break :blk .{ .net_write = written };
        },
    };
}

fn simNow(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    if (!supportsClock(clock)) return .zero;
    const backend = backendFromUserdata(userdata);
    return .fromNanoseconds(@intCast(backend.world.hostClockNow(backend.clockHost(), clock)));
}

fn simClockResolution(userdata: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    if (!supportsClock(clock)) return error.ClockUnavailable;
    const world = worldFromUserdata(userdata);
    return .fromNanoseconds(@intCast(world.clock().tick_ns));
}

fn simSleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const backend = backendFromUserdata(userdata);
    if (!backend.processIsAlive()) return error.Canceled;
    // A cancellation point delivers an armed request even for zero-length
    // sleeps that would return without parking.
    if (backend.task_runtime) |runtime| {
        if (runtime.takeCancelRequest()) return error.Canceled;
    }
    const world = backend.world;
    if (timeout != .none and world.clock_model != null) return independentSleep(backend, timeout);
    const deadline_ns = switch (timeout) {
        .none => return,
        .duration => |duration| b: {
            if (!supportsClock(duration.clock)) return;
            if (duration.raw.nanoseconds <= 0) return;
            const delta = std.math.cast(u64, duration.raw.nanoseconds) orelse
                @panic("simulated sleep duration exceeds clock range");
            break :b std.math.add(u64, world.now(), delta) catch
                @panic("simulated sleep deadline exceeds clock range");
        },
        .deadline => |deadline| b: {
            if (!supportsClock(deadline.clock)) return;
            const deadline_ns = std.math.cast(u64, deadline.raw.nanoseconds) orelse return;
            if (deadline_ns <= world.now()) return;
            break :b deadline_ns;
        },
    };

    if (backend.futex_wait_set) |wait_set| {
        // All sleepers share one wait key, so a wake on that key (nothing
        // issues one today) must not end a sleep early. Re-park until the
        // deadline has actually passed; the scheduler returns `timed_out`
        // immediately once it has.
        while (world.now() < deadline_ns) {
            switch (wait_set.blockUntilCancelable(backend.sleepWaitKey(), deadline_ns)) {
                // A clock fault created the clock model while this slept.
                // Every clock read true time until then, so the deadline is
                // the target reading of the sleep's base clock.
                .woken => if (world.clock_model != null)
                    return sleepUntilClock(backend, clocks_module.baseClock(timeout), deadline_ns, 0),
                .timed_out => {},
                .canceled, .failed => return error.Canceled,
            }
        }
        return;
    }

    const duration_ns = world.clock().ceilDuration(deadline_ns - world.now());
    world.runFor(duration_ns) catch @panic("failed to record simulated sleep");
}

/// Sleep until this host's clock passes `timeout`, plus a timer delay drawn
/// once. The target is a reading of the base clock, so a sleeper woken by a
/// clock jump, suspend, or drift change recomputes its true deadline; one
/// whose target the change passed fires after the delay from then.
fn independentSleep(backend: *Backend, timeout: Io.Timeout) Io.Cancelable!void {
    const world = backend.world;
    const base = clocks_module.baseClock(timeout);
    if (!supportsClock(base)) return;
    const host = backend.clockHost();
    const target: i128 = switch (timeout) {
        .none => unreachable,
        .duration => |duration| blk: {
            if (duration.raw.nanoseconds <= 0) return;
            break :blk world.hostClockNow(host, base) + duration.raw.nanoseconds;
        },
        .deadline => |deadline| deadline.raw.nanoseconds,
    };
    if (target <= world.hostClockNow(host, base)) return;
    return sleepUntilClock(backend, base, target, world.timerDelay());
}

/// Sleep until the host's `base` clock reads `target`, then `delay` more.
fn sleepUntilClock(backend: *Backend, base: Io.Clock, target: i128, delay: u64) Io.Cancelable!void {
    const world = backend.world;
    const host = backend.clockHost();
    var fire_at = world.clock_model.?.hosts[host].trueTimeAt(base, target, world.now()) +| delay;
    while (fire_at > world.now()) {
        const wait_set = backend.futex_wait_set orelse {
            world.runFor(world.clock().ceilDuration(fire_at - world.now())) catch @panic("failed to record simulated sleep");
            return;
        };
        switch (wait_set.blockUntilCancelable(backend.sleepWaitKey(), fire_at)) {
            .timed_out => return,
            .woken => {},
            .canceled, .failed => return error.Canceled,
        }
        fire_at = world.clock_model.?.hosts[host].trueTimeAt(base, target, world.now()) +| delay;
    }
}
